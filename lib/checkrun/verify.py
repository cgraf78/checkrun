#!/usr/bin/env python3
"""Explicit project verification checks for Checkrun.

`autolint` is the save-time/editor surface. This module is intentionally not
part of the registry lint plan: checks here may run at module or project scope,
touch vulnerability databases, or take long enough that editor diagnostics would
be noisy. The public entry point is `checkrun verify`.
"""

from __future__ import annotations

import argparse
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import time
from collections.abc import Callable
from dataclasses import dataclass
from pathlib import Path
from typing import Any

import registry as tooling_registry
from availability import Availability, Lookup, describe

_DEFAULT_PATHS = ["."]
_SKIP_WALK_DIRS = {
    ".git",
    ".hg",
    ".svn",
    ".tox",
    ".venv",
    "node_modules",
    "target",
    "vendor",
}
_CPP_FILETYPES = {"c", "cpp"}
_GOLANGCI_JSON_ARGS: list[str] | None = None
_CANCEL_SIGNAL: int | None = None
_MANAGED_SIGNALS = (signal.SIGHUP, signal.SIGINT, signal.SIGTERM)


class _VerificationCancelled(Exception):
    """Carry Checkrun's signal exit status past normal diagnostic processing."""


def _remember_signal(signum: int, _frame: object) -> None:
    """Latch the first cancellation without interrupting child registration."""
    global _CANCEL_SIGNAL
    if _CANCEL_SIGNAL is None:
        _CANCEL_SIGNAL = signum


def _raise_if_cancelled() -> None:
    if _CANCEL_SIGNAL is not None:
        raise _VerificationCancelled(128 + _CANCEL_SIGNAL)


def _darwin_group_is_inert(group: int) -> bool:
    """Check that Darwin's ambiguous EPERM has no live group members."""
    try:
        snapshot = subprocess.run(
            ["/bin/ps", "-A", "-o", "pgid=", "-o", "stat="],
            capture_output=True,
            check=True,
            text=True,
            timeout=1,
        )
    except (OSError, subprocess.SubprocessError):
        return False
    # The unreaped leader stays in Darwin's census with its original PGID.
    # A snapshot missing that group cannot demonstrate that it is inert.
    found = False
    for member in snapshot.stdout.splitlines():
        fields = member.split()
        if len(fields) != 2 or not fields[0].isdigit():
            return False
        if int(fields[0]) == group:
            if not fields[1].startswith("Z"):
                return False
            found = True
    return found


def _stop_command(child: subprocess.Popen[str], signum: int) -> None:
    """Signal a private group while its unreaped leader pins the group ID."""
    # communicate() only reaps on successful completion. During cancellation
    # keep the leader unreaped until after escalation, even if it exits while
    # a descendant ignores the first signal. Wait does not need pipe EOF.
    for delivery in (signum, signal.SIGKILL):
        try:
            os.killpg(child.pid, delivery)
        except ProcessLookupError:
            break
        except PermissionError:
            # XNU skips zombies when signaling a group and uses EPERM if it
            # finds no recipients. The unreaped leader still pins the PGID.
            if sys.platform != "darwin" or not _darwin_group_is_inert(child.pid):
                raise
            break
        if delivery != signal.SIGKILL:
            time.sleep(0.2)
    child.wait()


def _run_command(
    args: list[str],
    *,
    cwd: Path | None = None,
    stdout: int | None = None,
    stderr: int | None = None,
) -> subprocess.CompletedProcess[str]:
    """Run a verifier child with interruptible waiting and owned teardown."""
    _raise_if_cancelled()
    # A private session prevents terminal signals from racing our forwarding
    # and preserves inherited standard streams for interactive reporting.
    with subprocess.Popen(
        args, cwd=cwd, stdout=stdout, stderr=stderr, text=True, start_new_session=True
    ) as child:
        while True:
            if _CANCEL_SIGNAL is not None:
                _stop_command(child, _CANCEL_SIGNAL)
                _raise_if_cancelled()
            try:
                out, err = child.communicate(timeout=0.05)
            except subprocess.TimeoutExpired:
                continue
            _raise_if_cancelled()
            return subprocess.CompletedProcess(args, child.returncode, out, err)


@dataclass(frozen=True)
class VerifyTool:
    """@brief Registry entry for one explicit project verification backend."""

    name: str
    discover: Callable[[list[str]], list[Path]]
    run: Callable[[list[Path], bool], int]
    executables: tuple[str, ...]
    runtime_probe: Callable[[], bool] | None = None
    eligible: Callable[[Path], bool] | None = None


def _abs(path: str) -> Path:
    return Path(path).expanduser().resolve(strict=False)


def _nearest_project_root(start: Path, required_files: tuple[str, ...]) -> Path | None:
    current = start if start.is_dir() else start.parent
    previous: Path | None = None
    while current != previous:
        if all((current / name).is_file() for name in required_files):
            return current.resolve(strict=False)
        if current.parent == current:
            break
        previous = current
        current = current.parent
    return None


def _walk_project_roots(root: Path, required_files: tuple[str, ...]) -> list[Path]:
    roots: list[Path] = []
    if not root.is_dir():
        return roots

    # Directory arguments should mean "verify projects under here", while file
    # arguments mean "verify the nearest owning project". `os.walk` lets us skip
    # dependency/cache trees without depending on `fd` or GNU find at runtime.
    for dir_path, dir_names, file_names in os.walk(root):
        dir_names[:] = [name for name in dir_names if name not in _SKIP_WALK_DIRS]
        if all(name in file_names for name in required_files):
            roots.append(Path(dir_path).resolve(strict=False))
    return roots


def _nearest_existing_dir(path: Path) -> Path | None:
    current = path if path.is_dir() else path.parent
    previous: Path | None = None
    while current != previous:
        if current.is_dir():
            return current.resolve(strict=False)
        if current.parent == current:
            break
        previous = current
        current = current.parent
    return None


def _git_root(start: Path) -> Path | None:
    if shutil.which("git") is None:
        return None
    result = _run_command(
        ["git", "-C", str(start), "rev-parse", "--show-toplevel"],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
    )
    if result.returncode != 0:
        return None
    root = result.stdout.strip()
    return Path(root).resolve(strict=False) if root else None


def _project_candidates(
    path: Path,
    *,
    walk_roots: Callable[[Path], list[Path]],
    nearest_root: Callable[[Path], Path | None],
    missing_scope: Callable[[Path], bool],
) -> list[Path]:
    if path.is_dir():
        candidates = walk_roots(path)
        if candidates:
            return candidates
        nearest = nearest_root(path)
    else:
        # Commit hooks can pass deleted/renamed files that no longer exist in
        # the worktree. Those paths are still useful scope hints: a deleted Go
        # or Rust file should verify the surviving module/crate that owned it.
        if not path.exists() and not missing_scope(path):
            return []
        nearest = nearest_root(path.parent)
    return [nearest] if nearest else []


def _go_scope_path(path: Path) -> bool:
    return path.suffix == ".go" or path.name in {"go.mod", "go.sum"}


def _rust_scope_path(path: Path) -> bool:
    return path.suffix == ".rs" or path.name in {"Cargo.toml", "Cargo.lock"}


def _cpp_extensions(registry: dict[str, Any]) -> set[str]:
    return {
        f".{extension}"
        for extension, filetype in registry["filetypes"]["extension"].items()
        if filetype in _CPP_FILETYPES
    }


def _cpp_file(path: Path, registry: dict[str, Any]) -> bool:
    return path.suffix in _cpp_extensions(registry)


def _walk_cpp_files(root: Path, registry: dict[str, Any]) -> list[Path]:
    files: list[Path] = []
    if not root.is_dir():
        return files
    for dir_path, dir_names, file_names in os.walk(root):
        dir_names[:] = [name for name in dir_names if name not in _SKIP_WALK_DIRS]
        directory = Path(dir_path)
        for name in file_names:
            candidate = directory / name
            if _cpp_file(candidate, registry):
                files.append(candidate.resolve(strict=False))
    return files


def _cpp_context_for_missing(path: Path, registry: dict[str, Any]) -> list[Path]:
    if not _cpp_file(path, registry):
        return []
    context = _nearest_existing_dir(path.parent)
    if context is None:
        return []
    # A deleted C/C++ file cannot be linted directly. Walking the nearest
    # surviving directory keeps commit-time verification tied to the changed
    # area without promoting clang-tidy to an unconditional repo-wide scan.
    # If the only surviving context is the repo or invocation root, a no-op is
    # safer than making hook-time verification depend on unrelated C++ files.
    if context.parent == context:
        return []
    git_root = _git_root(context)
    invocation_root = Path.cwd().resolve(strict=False)
    if context == git_root or context == invocation_root:
        return []
    return _walk_cpp_files(context, registry)


def _nearest_go_module(start: Path) -> Path | None:
    return _nearest_project_root(start, ("go.mod",))


def _walk_go_modules(root: Path) -> list[Path]:
    return _walk_project_roots(root, ("go.mod",))


def _nearest_cargo_project(start: Path) -> Path | None:
    return _nearest_project_root(start, ("Cargo.toml",))


def _walk_cargo_projects(root: Path) -> list[Path]:
    return _walk_project_roots(root, ("Cargo.toml",))


def _nearest_cargo_audit_project(start: Path) -> Path | None:
    return _nearest_project_root(start, ("Cargo.toml", "Cargo.lock"))


def _walk_cargo_audit_projects(root: Path) -> list[Path]:
    return _walk_project_roots(root, ("Cargo.toml", "Cargo.lock"))


def _go_module_path(module: Path) -> str | None:
    try:
        content = (module / "go.mod").read_text(encoding="utf-8")
    except OSError:
        return None
    match = re.search(r"(?m)^\s*module\s+([^\s]+)", content)
    if match:
        return match.group(1)
    return None


def discover_go_modules(paths: list[str]) -> list[Path]:
    modules: list[Path] = []
    seen: set[str] = set()

    for raw_path in paths or _DEFAULT_PATHS:
        path = _abs(raw_path)
        candidates = _project_candidates(
            path,
            walk_roots=_walk_go_modules,
            nearest_root=_nearest_go_module,
            missing_scope=_go_scope_path,
        )

        for module in candidates:
            key = str(module)
            if key not in seen:
                seen.add(key)
                modules.append(module)

    return modules


def discover_cargo_audit_projects(paths: list[str]) -> list[Path]:
    projects: list[Path] = []
    seen: set[str] = set()

    for raw_path in paths or _DEFAULT_PATHS:
        path = _abs(raw_path)
        candidates = _project_candidates(
            path,
            walk_roots=_walk_cargo_audit_projects,
            nearest_root=_nearest_cargo_audit_project,
            missing_scope=_rust_scope_path,
        )

        for project in candidates:
            key = str(project)
            if key not in seen:
                seen.add(key)
                projects.append(project)

    return projects


def discover_cargo_projects(paths: list[str]) -> list[Path]:
    projects: list[Path] = []
    seen: set[str] = set()

    for raw_path in paths or _DEFAULT_PATHS:
        path = _abs(raw_path)
        candidates = _project_candidates(
            path,
            walk_roots=_walk_cargo_projects,
            nearest_root=_nearest_cargo_project,
            missing_scope=_rust_scope_path,
        )

        for project in candidates:
            key = str(project)
            if key not in seen:
                seen.add(key)
                projects.append(project)

    return projects


def discover_cpp_files(paths: list[str]) -> list[Path]:
    try:
        registry = tooling_registry.load_registry()
    except tooling_registry.RegistryError:
        return []

    files: list[Path] = []
    seen: set[str] = set()
    for raw_path in paths or _DEFAULT_PATHS:
        path = _abs(raw_path)
        candidates: list[Path]
        if path.is_dir():
            candidates = _walk_cpp_files(path, registry)
        elif path.is_file() and _cpp_file(path, registry):
            candidates = [path.resolve(strict=False)]
        elif not path.exists():
            candidates = _cpp_context_for_missing(path, registry)
        else:
            candidates = []

        for candidate in candidates:
            key = str(candidate)
            if key not in seen:
                seen.add(key)
                files.append(candidate)
    return files


def _position_from_trace(
    module: Path,
    module_path: str | None,
    finding: dict[str, Any],
) -> tuple[str, int, int]:
    for frame in finding.get("trace", []) or []:
        if not isinstance(frame, dict):
            continue
        # govulncheck trace positions are relative to the enclosing frame's
        # module, and traces start at the vulnerable dependency before walking
        # back to the user's entry point. Only resolve positions from the module
        # we scanned; dependency positions would otherwise become fake paths
        # under this repository.
        frame_module = frame.get("module")
        if (
            module_path
            and isinstance(frame_module, str)
            and frame_module
            and frame_module != module_path
        ):
            continue
        position = frame.get("position")
        if not isinstance(position, dict):
            continue
        filename = position.get("filename") or position.get("file")
        if not filename:
            continue
        path = Path(str(filename))
        if not path.is_absolute():
            path = module / path
        line = position.get("line") or position.get("line_start") or 1
        col = position.get("column") or position.get("col") or 1
        return str(path.resolve(strict=False)), int(line), int(col)
    return str((module / "go.mod").resolve(strict=False)), 1, 1


def _finding_id(finding: dict[str, Any]) -> str:
    osv = finding.get("osv")
    if isinstance(osv, str):
        return osv
    if isinstance(osv, dict) and isinstance(osv.get("id"), str):
        return str(osv["id"])
    for key in ("osv_id", "id"):
        if isinstance(finding.get(key), str):
            return str(finding[key])
    return "govulncheck"


def _finding_message(finding: dict[str, Any], osv: dict[str, dict[str, Any]]) -> str:
    vuln_id = _finding_id(finding)
    summary = osv.get(vuln_id, {}).get("summary")
    if isinstance(summary, str) and summary:
        return summary
    message = finding.get("message")
    if isinstance(message, str) and message:
        return message
    fixed = finding.get("fixed_version")
    if isinstance(fixed, str) and fixed:
        return f"{vuln_id} fixed in {fixed}"
    return vuln_id


def _json_error(path: Path, source: str, message: str) -> dict[str, Any]:
    return {
        "path": str(path.resolve(strict=False)),
        "line": 1,
        "col": 1,
        "severity": "error",
        "code": None,
        "message": message,
        "source": source,
    }


def _severity(value: Any) -> str:
    text = str(value or "").lower()
    if text in {"error", "warning", "info", "hint"}:
        return text
    if text in {"fatal", "failure"}:
        return "error"
    return "info"


def _golangci_config(module: Path) -> list[str]:
    try:
        registry = tooling_registry.load_registry()
        config = tooling_registry.resolve_config(
            registry,
            "golangci-lint",
            module / "go.mod",
        )
    except tooling_registry.RegistryError:
        return []

    path = config.get("path")
    if isinstance(path, str) and path:
        return ["--config", path]
    return []


def _golangci_json_args() -> list[str]:
    """Return JSON-output flags for the installed golangci-lint CLI."""

    global _GOLANGCI_JSON_ARGS
    if _GOLANGCI_JSON_ARGS is not None:
        return list(_GOLANGCI_JSON_ARGS)

    try:
        result = _run_command(
            ["golangci-lint", "run", "--help"],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
        )
    except OSError:
        _GOLANGCI_JSON_ARGS = ["--out-format", "json"]
        return list(_GOLANGCI_JSON_ARGS)

    if "--output.json.path" in result.stdout:
        # golangci-lint v2 replaced the old output-format flag family. The
        # stats line is stdout by default, so disable it to keep stdout valid
        # JSON for Checkrun's diagnostic parser.
        _GOLANGCI_JSON_ARGS = [
            "--output.json.path",
            "stdout",
            "--output.text.path",
            "stderr",
            "--show-stats=false",
        ]
    else:
        _GOLANGCI_JSON_ARGS = ["--out-format", "json"]
    return list(_GOLANGCI_JSON_ARGS)


def _parse_golangci_lint_json(module: Path, stdout: str) -> list[dict[str, Any]]:
    if not stdout.strip():
        return []
    try:
        payload = json.loads(stdout)
    except json.JSONDecodeError:
        return []
    if not isinstance(payload, dict):
        return []

    diagnostics: list[dict[str, Any]] = []
    for issue in payload.get("Issues", []) or []:
        if not isinstance(issue, dict):
            continue
        position = issue.get("Pos")
        if not isinstance(position, dict):
            position = {}
        filename = position.get("Filename")
        if not isinstance(filename, str) or not filename:
            continue
        path = Path(filename)
        if not path.is_absolute():
            path = module / filename.removeprefix("./")
        diagnostics.append(
            {
                "path": str(path.resolve(strict=False)),
                "line": int(position.get("Line") or 1),
                "col": int(position.get("Column") or 1),
                "severity": _severity(issue.get("Severity") or "error"),
                "code": str(issue.get("FromLinter") or "golangci-lint"),
                "message": str(issue.get("Text") or "golangci-lint finding"),
                "source": "golangci-lint",
            }
        )
    return diagnostics


def _parse_cargo_clippy_json(project: Path, stdout: str) -> list[dict[str, Any]]:
    diagnostics: list[dict[str, Any]] = []
    for raw in stdout.splitlines():
        if not raw.strip():
            continue
        try:
            event = json.loads(raw)
        except json.JSONDecodeError:
            continue
        if not isinstance(event, dict) or event.get("reason") != "compiler-message":
            continue
        message = event.get("message")
        if not isinstance(message, dict):
            continue
        spans = message.get("spans")
        if not isinstance(spans, list):
            continue
        primary = next(
            (span for span in spans if isinstance(span, dict) and span.get("is_primary") is True),
            None,
        )
        if not isinstance(primary, dict):
            continue
        filename = primary.get("file_name")
        if not isinstance(filename, str) or not filename:
            continue
        path = Path(filename)
        if not path.is_absolute():
            path = project / path
        code = message.get("code")
        if isinstance(code, dict):
            code = code.get("code")
        diagnostics.append(
            {
                "path": str(path.resolve(strict=False)),
                "line": int(primary.get("line_start") or 1),
                "col": int(primary.get("column_start") or 1),
                "end_line": int(primary.get("line_end") or primary.get("line_start") or 1),
                "end_col": int(primary.get("column_end") or primary.get("column_start") or 1),
                "severity": _severity(message.get("level")),
                "code": str(code) if isinstance(code, str) and code else None,
                "message": str(message.get("message") or "clippy finding"),
                "source": "clippy",
            }
        )
    return diagnostics


def _clang_tidy_args(file: Path) -> list[str] | None:
    try:
        registry = tooling_registry.load_registry()
        config = tooling_registry.resolve_config(registry, "clang-tidy", file)
    except tooling_registry.RegistryError:
        return None
    if config.get("source") == "none":
        return None

    clang_config = _nearest_project_root(file, (".clang-tidy",))
    compile_db = _nearest_project_root(file, ("compile_commands.json",))
    compile_flags = _nearest_project_root(file, ("compile_flags.txt",))
    if not compile_db and not compile_flags:
        return None

    args = ["--quiet"]
    if clang_config:
        args.append(f"--config-file={clang_config / '.clang-tidy'}")
    if compile_db:
        args.append(f"-p={compile_db}")
    elif compile_flags:
        args.append(f"-p={compile_flags}")
    return args


def _clang_tidy_eligible(file: Path) -> bool:
    """Apply the same compilation metadata gate as the analyzer."""
    return _clang_tidy_args(file) is not None


def _parse_clang_tidy_text(file: Path, output: str) -> list[dict[str, Any]]:
    diagnostics: list[dict[str, Any]] = []
    path_text = str(file)
    pattern = re.compile(
        rf"{re.escape(path_text)}:(\d+):(\d+):\s+([^:]+):\s+(.*?)(?:\s+\[([^\]]+)\])?$"
    )
    for line in output.splitlines():
        match = pattern.search(line)
        if not match:
            continue
        severity = match.group(3).strip()
        if severity not in {"warning", "error"}:
            continue
        diagnostics.append(
            {
                "path": path_text,
                "line": int(match.group(1)),
                "col": int(match.group(2)),
                "severity": _severity(severity),
                "code": match.group(5),
                "message": match.group(4).strip(),
                "source": "clang-tidy",
            }
        )
    return diagnostics


def _cargo_audit_package_text(record: dict[str, Any], advisory: dict[str, Any]) -> str | None:
    package = record.get("package")
    if not isinstance(package, dict):
        package = {}

    name = package.get("name") or advisory.get("package") or record.get("Crate")
    version = package.get("version") or record.get("Version")
    if not isinstance(name, str) or not name:
        return None

    text = name
    if isinstance(version, str) and version:
        text += f" {version}"
    return text


def _parse_govulncheck_json(module: Path, stdout: str) -> list[dict[str, Any]]:
    osv: dict[str, dict[str, Any]] = {}
    findings: list[dict[str, Any]] = []
    diagnostics: list[dict[str, Any]] = []

    for line in stdout.splitlines():
        if not line.strip():
            continue
        try:
            event = json.loads(line)
        except json.JSONDecodeError:
            continue
        if not isinstance(event, dict):
            continue
        osv_event = event.get("osv")
        if isinstance(osv_event, dict) and isinstance(osv_event.get("id"), str):
            osv[str(osv_event["id"])] = osv_event
            continue
        finding = event.get("finding")
        if not isinstance(finding, dict):
            continue
        findings.append(finding)

    # govulncheck emits a stream, not a sorted document. Buffer findings until
    # all OSV records are known so summaries survive whichever order the tool
    # chooses for a particular run or future protocol version.
    module_path = _go_module_path(module)
    for finding in findings:
        path, line_no, col = _position_from_trace(module, module_path, finding)
        vuln_id = _finding_id(finding)
        diagnostics.append(
            {
                "path": path,
                "line": line_no,
                "col": col,
                "severity": "error",
                "code": vuln_id,
                "message": _finding_message(finding, osv),
                "source": "govulncheck",
            }
        )

    return diagnostics


def _cargo_audit_message(vulnerability: dict[str, Any]) -> str:
    advisory = vulnerability.get("advisory")
    if not isinstance(advisory, dict):
        advisory = {}
    versions = vulnerability.get("versions")
    if not isinstance(versions, dict):
        versions = {}

    vuln_id = str(advisory.get("id") or vulnerability.get("ID") or "cargo-audit")
    title = advisory.get("title") or vulnerability.get("Title")
    parts: list[str] = []
    if isinstance(title, str) and title:
        parts.append(title)
    package_text = _cargo_audit_package_text(vulnerability, advisory)
    if package_text:
        parts.append(package_text)
    patched = versions.get("patched")
    if isinstance(patched, list):
        patched_versions = [str(item) for item in patched if str(item)]
        if patched_versions:
            parts.append("patched in " + ", ".join(patched_versions))
    if parts:
        return f"{vuln_id}: " + "; ".join(parts)
    return vuln_id


def _cargo_audit_warning_message(kind: str, warning: dict[str, Any]) -> str:
    advisory = warning.get("advisory")
    if not isinstance(advisory, dict):
        advisory = {}

    warning_id = str(advisory.get("id") or f"cargo-audit:{kind}")
    title = advisory.get("title")
    parts = [kind]
    if isinstance(title, str) and title:
        parts.append(title)
    package_text = _cargo_audit_package_text(warning, advisory)
    if package_text:
        parts.append(package_text)
    return f"{warning_id}: " + "; ".join(parts)


def _cargo_audit_vulnerability_list(payload: dict[str, Any]) -> list[Any]:
    vulnerabilities = payload.get("vulnerabilities")
    if isinstance(vulnerabilities, dict):
        vuln_list = vulnerabilities.get("list")
    else:
        vuln_list = vulnerabilities
    return vuln_list if isinstance(vuln_list, list) else []


def _cargo_audit_warning_items(payload: dict[str, Any]) -> list[tuple[str, dict[str, Any]]]:
    warnings = payload.get("warnings")
    items: list[tuple[str, dict[str, Any]]] = []
    if isinstance(warnings, dict):
        for kind, records in warnings.items():
            if not isinstance(records, list):
                continue
            for warning in records:
                if not isinstance(warning, dict):
                    continue
                warning_kind = warning.get("kind")
                if not isinstance(warning_kind, str) or not warning_kind:
                    warning_kind = str(kind)
                items.append((warning_kind, warning))
    elif isinstance(warnings, list):
        for warning in warnings:
            if not isinstance(warning, dict):
                continue
            warning_kind = warning.get("kind")
            if not isinstance(warning_kind, str) or not warning_kind:
                warning_kind = "warning"
            items.append((warning_kind, warning))
    return items


def _parse_cargo_audit_json(project: Path, stdout: str) -> list[dict[str, Any]]:
    if not stdout.strip():
        return []
    try:
        payload = json.loads(stdout)
    except json.JSONDecodeError:
        return []
    if not isinstance(payload, dict):
        return []

    # cargo-audit has kept the useful report data structured, but older examples
    # and downstream wrappers differ on whether `vulnerabilities` is the list
    # itself or an object containing `list`. Accept both so Checkrun's contract
    # is tied to vulnerability records, not one cargo-audit release's wrapper.
    vuln_list = _cargo_audit_vulnerability_list(payload)

    diagnostics: list[dict[str, Any]] = []
    lockfile = project / "Cargo.lock"
    for vulnerability in vuln_list:
        if not isinstance(vulnerability, dict):
            continue
        advisory = vulnerability.get("advisory")
        if not isinstance(advisory, dict):
            advisory = {}
        code = advisory.get("id") or vulnerability.get("ID")
        diagnostics.append(
            {
                "path": str(lockfile.resolve(strict=False)),
                "line": 1,
                "col": 1,
                "severity": "error",
                "code": str(code) if isinstance(code, str) and code else "cargo-audit",
                "message": _cargo_audit_message(vulnerability),
                "source": "cargo-audit",
            }
        )
    # cargo-audit also fails when warnings are denied by policy, but those
    # records are serialized under stdout's `warnings` map rather than stderr.
    # Emitting them keeps Checkrun's JSON contract useful for every failing
    # cargo-audit report, while preserving their native warning severity.
    for kind, warning in _cargo_audit_warning_items(payload):
        advisory = warning.get("advisory")
        if not isinstance(advisory, dict):
            advisory = {}
        code = advisory.get("id")
        diagnostics.append(
            {
                "path": str(lockfile.resolve(strict=False)),
                "line": 1,
                "col": 1,
                "severity": "warning",
                "code": str(code) if isinstance(code, str) and code else f"cargo-audit:{kind}",
                "message": _cargo_audit_warning_message(kind, warning),
                "source": "cargo-audit",
            }
        )
    return diagnostics


def _merge_rc(current: int, incoming: int) -> int:
    # Mirror autolint's _autolint_merge_rc severity policy: ordinary findings
    # exit 1, but structural failures use stronger codes (2, or the private
    # unknown-adapter sentinel 125) that must survive later plain findings so a
    # failing multi-tool run points at the broken Checkrun contract rather than
    # an ordinary diagnostic. Without this the first non-zero code wins and a
    # later 125/2 would be masked by an earlier 1.
    if incoming == 0:
        return current
    if current == 0:
        return incoming
    if 125 in (current, incoming):
        return 125
    if 2 in (current, incoming):
        return 2
    return current


def _has_error_diagnostic(diagnostics: list[dict[str, Any]]) -> bool:
    return any(diagnostic.get("severity") == "error" for diagnostic in diagnostics)


def _run_project_tool(
    projects: list[Path],
    *,
    human_command: list[str] | Callable[[Path], list[str]],
    json_command: list[str] | Callable[[Path], list[str]],
    parse_json: Callable[[Path, str], list[dict[str, Any]]],
    error_path: Callable[[Path], Path],
    source: str,
    json_mode: bool,
) -> int:
    """Run a project-scoped verifier and normalize its JSON diagnostics."""
    rc = 0
    for project in projects:
        human_args = human_command(project) if callable(human_command) else human_command
        json_args = json_command(project) if callable(json_command) else json_command
        if json_mode:
            proc = _run_command(
                json_args,
                cwd=project,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )
            diagnostics = parse_json(project, proc.stdout)
            if proc.returncode != 0 and not diagnostics:
                # A non-zero verifier with no parsable diagnostics must never
                # fail silently. govulncheck/cargo-audit stream structured JSON
                # once scanning reaches findings, but transport/setup failures
                # (and outright crashes) can leave nothing parsable. Surface one
                # synthetic diagnostic: prefer the last stderr line, then the
                # last stdout line, then a generic exit-status message, so a
                # failing run always carries a reason.
                stderr = proc.stderr.strip()
                stdout = proc.stdout.strip()
                if stderr:
                    message = stderr.splitlines()[-1]
                elif stdout:
                    message = stdout.splitlines()[-1]
                else:
                    message = (
                        f"{source} exited with status {proc.returncode} and produced no diagnostics"
                    )
                diagnostics = [
                    _json_error(
                        error_path(project),
                        source,
                        message,
                    )
                ]
            for diagnostic in diagnostics:
                print(json.dumps(diagnostic, separators=(",", ":"), sort_keys=True))
            if proc.returncode != 0:
                rc = _merge_rc(rc, proc.returncode)
            elif _has_error_diagnostic(diagnostics):
                # Some verifiers can report advisory warnings while exiting 0.
                # Keep those visible in JSON without overriding the tool's own
                # pass/fail policy; error diagnostics still fail defensive
                # parsers that found actionable records despite a clean exit.
                rc = _merge_rc(rc, 1)
        else:
            proc = _run_command(human_args, cwd=project)
            rc = _merge_rc(rc, proc.returncode)
    return rc


def run_golangci_lint(modules: list[Path], json_mode: bool) -> int:
    return _run_project_tool(
        modules,
        human_command=lambda module: ["golangci-lint", "run", *_golangci_config(module), "./..."],
        json_command=lambda module: [
            "golangci-lint",
            "run",
            *_golangci_json_args(),
            *_golangci_config(module),
            "./...",
        ],
        parse_json=_parse_golangci_lint_json,
        error_path=lambda module: module / "go.mod",
        source="golangci-lint",
        json_mode=json_mode,
    )


def _probe_cargo_clippy() -> bool:
    """Cargo alone does not prove that the active toolchain supplies Clippy."""
    return (
        _run_command(
            ["cargo", "clippy", "--version"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL
        ).returncode
        == 0
    )


def run_cargo_clippy(projects: list[Path], json_mode: bool) -> int:
    def human_command(project: Path) -> list[str]:
        return [
            "cargo",
            "clippy",
            "--manifest-path",
            str(project / "Cargo.toml"),
            "--all-targets",
            "--",
            "-D",
            "warnings",
        ]

    def json_command(project: Path) -> list[str]:
        return [
            "cargo",
            "clippy",
            "--message-format=json",
            "--manifest-path",
            str(project / "Cargo.toml"),
            "--all-targets",
            "--",
            "-D",
            "warnings",
        ]

    return _run_project_tool(
        projects,
        human_command=human_command,
        json_command=json_command,
        parse_json=_parse_cargo_clippy_json,
        error_path=lambda project: project / "Cargo.toml",
        source="clippy",
        json_mode=json_mode,
    )


def run_clang_tidy(files: list[Path], json_mode: bool) -> int:
    rc = 0
    for file in files:
        args = _clang_tidy_args(file)
        if not args:
            continue
        # Without rules that enable a check, `clang-tidy` 23 fails with its usage text.
        # That names the option for this case, which versions before 17 do not have.
        # Compiler messages are still reported. Keep in step with `_lint_clang_tidy`.
        for option in ([], ["--allow-no-checks"]):
            proc = _run_command(
                ["clang-tidy", *option, *args, str(file)],
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
            )
            output = "\n".join(item for item in (proc.stdout, proc.stderr) if item)
            no_checks = "no checks enabled" in output and "--allow-no-checks" in output
            if proc.returncode == 0 or not no_checks:
                break
        diagnostics = _parse_clang_tidy_text(file, output)
        if json_mode:
            for diagnostic in diagnostics:
                print(json.dumps(diagnostic, separators=(",", ":"), sort_keys=True))
            if proc.returncode != 0 and not diagnostics and output.strip():
                print(
                    json.dumps(
                        _json_error(file, "clang-tidy", output.strip().splitlines()[-1]),
                        separators=(",", ":"),
                        sort_keys=True,
                    )
                )
        elif output:
            print(output)

        if proc.returncode != 0:
            rc = _merge_rc(rc, proc.returncode)
        elif diagnostics:
            rc = _merge_rc(rc, 1)
    return rc


def run_govulncheck(modules: list[Path], json_mode: bool) -> int:
    return _run_project_tool(
        modules,
        human_command=["govulncheck", "./..."],
        json_command=["govulncheck", "-json", "./..."],
        parse_json=_parse_govulncheck_json,
        error_path=lambda module: module / "go.mod",
        source="govulncheck",
        json_mode=json_mode,
    )


def run_cargo_audit(projects: list[Path], json_mode: bool) -> int:
    return _run_project_tool(
        projects,
        human_command=["cargo", "audit"],
        json_command=["cargo", "audit", "--json"],
        parse_json=_parse_cargo_audit_json,
        error_path=lambda project: project / "Cargo.lock",
        source="cargo-audit",
        json_mode=json_mode,
    )


# Keep the public tool names, default verify set, discovery, and dispatch in one
# contract. Broad analyzers are easy to add incrementally, and this prevents a
# future tool from being advertised but silently omitted from automatic verify.
VERIFY_TOOLS = (
    # Cargo discovers cargo-audit as an external subcommand at runtime.
    VerifyTool(
        "cargo-audit", discover_cargo_audit_projects, run_cargo_audit, ("cargo", "cargo-audit")
    ),
    VerifyTool(
        "cargo-clippy", discover_cargo_projects, run_cargo_clippy, ("cargo",), _probe_cargo_clippy
    ),
    VerifyTool(
        "clang-tidy",
        discover_cpp_files,
        run_clang_tidy,
        ("clang-tidy",),
        eligible=_clang_tidy_eligible,
    ),
    VerifyTool("golangci-lint", discover_go_modules, run_golangci_lint, ("golangci-lint",)),
    VerifyTool("govulncheck", discover_go_modules, run_govulncheck, ("govulncheck",)),
)
VERIFY_TOOL_NAMES = [tool.name for tool in VERIFY_TOOLS]


def _selected_tools(names: list[str] | None) -> list[VerifyTool]:
    if not names:
        return list(VERIFY_TOOLS)
    selected = set(names)
    return [tool for tool in VERIFY_TOOLS if tool.name in selected]


def _availability(tools: list[VerifyTool], paths: list[str], *, json_mode: bool) -> None:
    """Report scopes and executable lookup without invoking an analyzer or shim."""
    lookup = Lookup()
    rows = []
    for tool in tools:
        targets = tool.discover(paths)
        if tool.eligible is not None:
            targets = [target for target in targets if tool.eligible(target)]
        if targets:
            report = lookup.report(tool.executables, runtime_probe=tool.runtime_probe is not None)
        else:
            report = Availability(
                status="not-applicable", reason="no-eligible-targets", executables=[]
            )
        rows.append(
            {"tool": tool.name, "targets": [str(p) for p in targets], "availability": report}
        )
        if not json_mode:
            print(f"{tool.name}: {describe(report)}")
            for target in targets:
                print(f"  {target}")
    if json_mode:
        print(json.dumps({"version": 1, "tools": rows}, separators=(",", ":"), sort_keys=True))


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(
        prog="checkrun verify",
        description="Run explicit project verification checks.",
    )
    parser.add_argument("--json", action="store_true", help="emit unified JSON diagnostics")
    parser.add_argument(
        "--availability", action="store_true", help="report eligible targets and local executables"
    )
    parser.add_argument(
        "--tool",
        action="append",
        choices=VERIFY_TOOL_NAMES,
        help="limit verification to one tool; may be repeated",
    )
    parser.add_argument("paths", nargs="*", help="files or directories to verify")
    args = parser.parse_args(argv)

    paths = args.paths or _DEFAULT_PATHS
    tools = _selected_tools(args.tool)
    if args.availability:
        _availability(tools, paths, json_mode=args.json)
        return 0

    rc = 0
    for tool in tools:
        targets = tool.discover(paths)
        if not targets or any(shutil.which(name) is None for name in tool.executables):
            continue
        if tool.runtime_probe is not None and not tool.runtime_probe():
            continue
        rc = _merge_rc(rc, tool.run(targets, args.json))
    return rc


if __name__ == "__main__":
    for managed_signal in _MANAGED_SIGNALS:
        if signal.getsignal(managed_signal) != signal.SIG_IGN:
            signal.signal(managed_signal, _remember_signal)
    try:
        status = main()
        _raise_if_cancelled()
    except _VerificationCancelled as cancelled:
        status = cancelled.args[0]
    raise SystemExit(status)
