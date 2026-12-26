#!/usr/bin/env python3
"""Validate config files with the shared Checkrun schema policy."""

from __future__ import annotations

import argparse
import importlib.util
import json
import os
import shutil
import subprocess
import sys
import traceback
from collections.abc import Iterator
from dataclasses import dataclass
from datetime import date
from json import JSONDecodeError
from pathlib import Path
from typing import Any

import schema_policy

# The Compose Specification names itself like this. Its files need Compose's rules
# for YAML; the tools behind the other schemas read YAML as PyYAML does.
COMPOSE_SCHEMA_ID = "compose_spec.json"

# Added to this script's own exit status when uv started it. uv itself exits 1 or
# 2 as well when it fails, which must not read as a finding in the file.
UV_STATUS_OFFSET = 100

# The first download, about 1 MB. Later runs need no network. Edit hooks allow a
# whole lint about 20 seconds, so that is the default bound on the download. A
# caller that is not an edit hook -- a test suite or commit gate validating many
# files on a cold cache under parallel load -- may raise it with
# CHECKRUN_SCHEMA_LINT_UV_FETCH_TIMEOUT_SECONDS; the bound covers the whole
# rerun, validation included, not just the download.
UV_FETCH_TIMEOUT_SECONDS = 15

# Grace for one last try from the cache after the download fails or times out.
# Parallel cold-cache runs race for the same download: the loser can spend its
# whole bound waiting on the winner, by which time the cache is filled and an
# offline run succeeds at once. The grace stays short so the rescue cannot
# stretch an edit hook far past its bound.
UV_CACHE_RETRY_TIMEOUT_SECONDS = 5


class CheckError(Exception):
    """The check could not run, which says nothing about the files."""


@dataclass(frozen=True)
class Diagnostic:
    path: str
    message: str
    source: str = "json-schema"
    severity: str = "error"
    code: str | None = None
    line: int = 1
    col: int = 1

    def as_json(self) -> str:
        data: dict[str, Any] = {
            "path": self.path,
            "line": self.line,
            "col": self.col,
            "severity": self.severity,
            "message": self.message,
            "source": self.source,
        }
        if self.code:
            data["code"] = self.code
        return json.dumps(data, separators=(",", ":"))

    def as_text(self) -> str:
        return f"{self.path}:{self.line}:{self.col}: {self.message}"


class SkipValidation(Exception):
    """Raised when optional parser dependencies are unavailable."""


def _missing_optional_deps() -> list[str]:
    missing: list[str] = []
    if importlib.util.find_spec("jsonschema") is None:
        missing.append("jsonschema")
    if importlib.util.find_spec("yaml") is None:
        missing.append("PyYAML")
    if importlib.util.find_spec("tomllib") is None and importlib.util.find_spec("tomli") is None:
        missing.append("tomli")
    return missing


def _ensure_optional_deps() -> None:
    missing = _missing_optional_deps()
    if not missing or os.environ.get("CHECKRUN_SCHEMA_LINT_UV_BOOTSTRAP") in ("1", "uv"):
        return

    uv = shutil.which("uv")
    if uv is None:
        # Without uv we cannot self-bootstrap; without the optional deps we also
        # cannot validate. Emit a stderr notice instead of silently producing
        # zero diagnostics — a "schema-lint passes" result on a lean host
        # previously looked indistinguishable from a real green run.
        #
        # schema-lint runs as a separate process per linted file, so this fires
        # once per invocation, not once per session. That's noisy on truly
        # lean hosts but is preferable to silent green: a user who can't
        # install uv or jsonschema gets a clear, repeated signal that the
        # phase is unenforced. Future batching of schema-lint would naturally
        # collapse the notice the same way the planner batching does.
        #
        # A host that requires its schema policy also requires enforcement, so
        # there the same condition exits 2 ("could not run"), which commit
        # gates treat as a failure rather than a clean pass.
        if schema_policy.policy_required():
            print(
                "schema-lint: optional dependencies missing and uv unavailable; "
                "schema validation is required (CHECKRUN_SCHEMA_POLICY_REQUIRED=1) "
                f"but cannot run (missing: {', '.join(missing)})",
                file=sys.stderr,
            )
            raise SystemExit(2)
        print(
            "schema-lint: optional dependencies missing and uv unavailable; "
            f"schema validation skipped (missing: {', '.join(missing)})",
            file=sys.stderr,
        )
        return

    raise SystemExit(_run_with_uv(uv, missing))


def _uv_fetch_timeout_seconds() -> float:
    """Return the bound on the uv download, from the caller or the default.

    Anything but a positive finite number falls back to the default, so a
    typo in the environment can neither hang an edit hook nor remove the
    bound that keeps it responsive.
    """

    raw = os.environ.get("CHECKRUN_SCHEMA_LINT_UV_FETCH_TIMEOUT_SECONDS")
    if raw is None:
        return float(UV_FETCH_TIMEOUT_SECONDS)
    try:
        timeout = float(raw)
    except ValueError:
        return float(UV_FETCH_TIMEOUT_SECONDS)
    if not 0 < timeout < float("inf"):
        return float(UV_FETCH_TIMEOUT_SECONDS)
    return timeout


def _run_with_uv(uv: str, missing: list[str]) -> int:
    """Run this script again with its dependencies from uv; return its status.

    --no-project: uv would otherwise treat the folder it starts in as a project,
    create `.venv` and `uv.lock` there, and run the project's build backend.

    The cache comes first. Without --offline uv asks the package index again
    after a few minutes, and an edit hook would wait for the network each time.
    When the download fails or times out, the cache gets one last try: a
    parallel run may have filled it while this one waited. That rescue keeps
    the download's failure as the reported reason when it fails too, since
    "not in the cache" explains nothing the download failure does not.
    """

    env = os.environ.copy()
    # "1", set by a caller, only means: do not use uv.
    env["CHECKRUN_SCHEMA_LINT_UV_BOOTSTRAP"] = "uv"
    fetch_timeout = _uv_fetch_timeout_seconds()
    attempts: list[tuple[bool, float | None]] = [(True, None), (False, fetch_timeout)]
    reason = ""
    while attempts:
        offline, timeout = attempts.pop(0)
        command = [uv, "run", "--quiet", "--no-project"]
        if offline:
            command.append("--offline")
        for package in ("jsonschema", "PyYAML", "tomli"):
            command += ["--with", package]
        command += ["python", str(Path(__file__).resolve()), *sys.argv[1:]]
        try:
            result = subprocess.run(
                command, env=env, stderr=subprocess.PIPE, timeout=timeout, check=False
            )
        except subprocess.TimeoutExpired:
            failure = f"no answer in {timeout:g} seconds"
        else:
            status = result.returncode - UV_STATUS_OFFSET
            if status in (0, 1, 2):
                sys.stderr.buffer.write(result.stderr)
                return status
            failure = result.stderr.decode("utf-8", "replace").strip()
        if offline:
            # A cache-only try failing is expected on a cold cache;
            # only the download's failure is worth reporting or rescuing.
            continue
        reason = failure
        attempts.append((True, min(fetch_timeout, UV_CACHE_RETRY_TIMEOUT_SECONDS)))

    raise CheckError(
        f"uv could not provide {', '.join(missing)}, so the check could not run: {reason}"
    )


def _is_compose_schema(schema_path: Path) -> bool:
    try:
        schema = schema_policy.load_json(schema_path)
    except (OSError, ValueError):
        return False  # Reported when the file is validated.
    return isinstance(schema, dict) and schema.get("$id") == COMPOSE_SCHEMA_ID


def _parse(path: Path, fmt: str, *, compose: bool) -> list[Any]:
    """Return the documents of a file. Only a Compose file may have several."""

    if fmt == "json":
        return [schema_policy.load_json(path)]
    if fmt == "yaml":
        try:
            import yaml  # type: ignore[import-not-found]
        except ModuleNotFoundError as exc:
            raise SkipValidation from exc
        try:
            with path.open("r", encoding="utf-8") as file:
                if compose:
                    import compose_yaml

                    return compose_yaml.load_documents(file)
                return [yaml.safe_load(file)]
        except yaml.YAMLError as exc:
            raise ValueError(exc) from exc
    if fmt == "toml":
        try:
            import tomllib
        except ModuleNotFoundError as exc:
            try:
                import tomli as tomllib  # type: ignore[import-not-found,no-redef]
            except ModuleNotFoundError:
                raise SkipValidation from exc

        return [tomllib.loads(path.read_text(encoding="utf-8"))]
    raise ValueError(f"unsupported schema format: {fmt}")


def _json_path(error: Any) -> str:
    parts = [str(part) for part in error.absolute_path]
    return ".".join(parts) if parts else "<root>"


def _date_error(error: Any) -> Any:
    """Return the error about an unquoted date that alone causes this one, or None."""

    if isinstance(error.instance, date) and error.validator == "type":
        return error if "string" in error.validator_value else None
    # One of several alternatives had to match. Blame a date only where nothing
    # else is wrong with the alternative.
    alternatives: dict[Any, list[Any]] = {}
    for cause in error.context or ():
        alternatives.setdefault(cause.schema_path[0], []).append(_date_error(cause))
    return next((found[0] for found in alternatives.values() if all(found)), None)


def _error_message(error: Any) -> str:
    about_date = _date_error(error)
    if about_date is None:
        return f"{_json_path(error)}: {error.message}"
    return f"{_json_path(about_date)}: {about_date.instance} is a date, not text; quote it"


def _odd_keys(data: Any, seen: set[int]) -> Iterator[Any]:
    """Yield the mapping keys that are not text. Anchors can make data recursive."""

    if not isinstance(data, (dict, list)) or id(data) in seen:
        return
    seen.add(id(data))
    if isinstance(data, dict):
        yield from (key for key in data if not isinstance(key, str))
        data = list(data.values())
    for item in data:
        yield from _odd_keys(item, seen)


def _accept_switch_words(validator_cls: Any) -> Any:
    """Let a plain `no` pass as a boolean too, which Compose converts."""

    import compose_yaml
    import jsonschema  # type: ignore[import-not-found]

    checker = validator_cls.TYPE_CHECKER.redefine(
        "boolean", lambda _checker, value: isinstance(value, (bool, compose_yaml.SwitchWord))
    )
    return jsonschema.validators.extend(validator_cls, type_checker=checker)


def _vendored_registry(schema_path: Path) -> Any:
    """Return a reference registry that resolves remote `$ref`s offline.

    `checkrun schema refresh` stores each payload's remote references beside it
    (see schema_policy._vendored_ref_path); this registry serves only those
    copies and never fetches, so validation stays offline and deterministic. A
    reference that was never vendored raises Unresolvable, reported as a
    diagnostic that names the fix. Returns None for jsonschema releases before
    the `referencing` library existed (4.18); their own resolver still fetches
    remote references, so offline validation needs a current jsonschema.
    """

    try:
        from referencing import Registry, Resource
        from referencing.exceptions import NoSuchResource
        from referencing.jsonschema import DRAFT7
    except ModuleNotFoundError:
        return None

    def retrieve(uri: str) -> Any:
        target = schema_policy._vendored_ref_path(schema_path, uri)
        if target is None or not target.is_file():
            raise NoSuchResource(ref=uri)
        # Vendored documents normally declare their own `$schema`; Draft 7 is
        # only the fallback dialect for the few that do not.
        return Resource.from_contents(schema_policy.load_json(target), default_specification=DRAFT7)

    return Registry(retrieve=retrieve)


def _unresolvable_types() -> tuple[type[BaseException], ...]:
    try:
        from referencing.exceptions import Unresolvable
    except ModuleNotFoundError:
        return ()
    return (Unresolvable,)


def _validate_with_schema(
    path: Path,
    data: Any,
    schema_path: Path,
    name: str,
    *,
    compose: bool = False,
) -> list[Diagnostic]:
    # Normal file validation and policy bootstrap validation both need the
    # same jsonschema error shaping. Keeping that in one helper prevents the
    # self-schema path from drifting from ordinary association validation.
    try:
        import jsonschema  # type: ignore[import-not-found]
    except ModuleNotFoundError:
        return []

    diagnostics: list[Diagnostic] = []
    if not schema_path.is_file():
        return [
            Diagnostic(
                path=str(path),
                code=name,
                message=f"{name}: schema file not found: {schema_path}",
            )
        ]
    try:
        schema = schema_policy.load_json(schema_path)
        validator_cls = jsonschema.validators.validator_for(schema)
        validator_cls.check_schema(schema)
        if compose:
            validator_cls = _accept_switch_words(validator_cls)
        registry = _vendored_registry(schema_path)
        validator = (
            validator_cls(schema) if registry is None else validator_cls(schema, registry=registry)
        )
        for error in sorted(validator.iter_errors(data), key=lambda item: list(item.path)):
            diagnostics.append(
                Diagnostic(
                    path=str(path),
                    code=name,
                    message=f"{name}: {_error_message(error)}",
                )
            )
    except jsonschema.exceptions.SchemaError as exc:
        diagnostics.append(
            Diagnostic(
                path=str(path),
                code=name,
                message=f"{name}: invalid schema {schema_path}: {exc.message}",
            )
        )
    except _unresolvable_types() as exc:
        diagnostics.append(
            Diagnostic(
                path=str(path),
                code=name,
                message=(
                    f"{name}: schema reference is not vendored ({exc}); "
                    "run `checkrun schema refresh` to fetch it"
                ),
            )
        )
    except TypeError:
        # The validator matches keys against patterns and takes only text.
        keys = list(_odd_keys(data, set()))
        if not keys:
            raise
        diagnostics.append(
            Diagnostic(
                path=str(path),
                code=name,
                message=f"{name}: the key {keys[0]} is not text in YAML; quote it",
            )
        )
    except (JSONDecodeError, OSError, RuntimeError, ValueError) as exc:
        diagnostics.append(
            Diagnostic(
                path=str(path),
                code=name,
                message=f"{name}: {exc}",
            )
        )
    return diagnostics


def _validate(policy: dict[str, Any], path: Path) -> list[Diagnostic]:
    diagnostics: list[Diagnostic] = []
    for association in schema_policy.matching_associations(policy, path):
        name = str(association.get("name", "schema"))
        fmt = str(association.get("format", "")).lower()
        schema_path = schema_policy.schema_path(policy, association)
        try:
            compose = fmt == "yaml" and _is_compose_schema(schema_path)
            for data in _parse(path, fmt, compose=compose):
                diagnostics.extend(
                    _validate_with_schema(path, data, schema_path, name, compose=compose)
                )
        except SkipValidation:
            continue
        except (JSONDecodeError, OSError, RuntimeError, ValueError) as exc:
            diagnostics.append(
                Diagnostic(
                    path=str(path),
                    code=name,
                    message=f"{name}: {exc}",
                )
            )
    return diagnostics


def _is_same_file(left: Path, right: Path) -> bool:
    # Callers can pass the policy path as relative, absolute, or expanded from
    # HOME. Resolve both sides so the bootstrap check cannot be bypassed by
    # spelling the same file differently.
    try:
        return left.resolve() == right.resolve()
    except (OSError, RuntimeError):
        return left == right


def _validate_policy_file(
    policy_path: Path,
    policy: Any,
    path: Path,
) -> list[Diagnostic]:
    if not _is_same_file(path, policy_path):
        return []

    # A policy file registers itself for editor visibility, but the validator
    # cannot rely on that entry when the file itself is being edited. A damaged
    # association list would otherwise disable the very check meant to catch
    # policy-shape mistakes. The policy instance may live in an integration or
    # app repo; checkrun owns the schema for the document shape.
    schema_path = schema_policy.policy_schema_path()
    return _validate_with_schema(path, policy, schema_path, "Checkrun schema association policy")


def _run(files: list[str], *, json_output: bool) -> int:
    policy_path = schema_policy.policy_path()
    resolved_files = []
    for file_arg in files:
        path = Path(file_arg)
        resolved_files.append(path if path.is_absolute() else Path.cwd() / path)

    policy_requested = any(
        path.is_file() and _is_same_file(path, policy_path) for path in resolved_files
    )
    diagnostics: list[Diagnostic] = []

    if policy_requested:
        try:
            raw_policy = schema_policy._load_policy_document(policy_path)
        except schema_policy.SchemaPolicyError as exc:
            diagnostic = Diagnostic(path=str(policy_path), message=f"schema policy: {exc}")
            print(diagnostic.as_json() if json_output else diagnostic.as_text())
            return 1
        _ensure_optional_deps()
        for path in resolved_files:
            if path.is_file() and _is_same_file(path, policy_path):
                diagnostics.extend(_validate_policy_file(policy_path, raw_policy, path))
        if diagnostics:
            for diagnostic in diagnostics:
                print(diagnostic.as_json() if json_output else diagnostic.as_text())
            return 1
        try:
            policy = schema_policy.validate_policy(raw_policy, path=policy_path)
        except schema_policy.SchemaPolicyError as exc:
            diagnostic = Diagnostic(path=str(policy_path), message=f"schema policy: {exc}")
            print(diagnostic.as_json() if json_output else diagnostic.as_text())
            return 1
    else:
        try:
            policy = schema_policy.load_policy(policy_path)
        except schema_policy.SchemaPolicyError as exc:
            diagnostic = Diagnostic(path=str(policy_path), message=f"schema policy: {exc}")
            print(diagnostic.as_json() if json_output else diagnostic.as_text())
            return 1
        if policy is None:
            return 0
        if files:
            _ensure_optional_deps()

    for path in resolved_files:
        if path.is_file():
            if _is_same_file(path, policy_path):
                continue
            diagnostics.extend(_validate(policy, path))

    for diagnostic in diagnostics:
        print(diagnostic.as_json() if json_output else diagnostic.as_text())
    return 1 if diagnostics else 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--json", action="store_true", help="emit unified JSON diagnostics")
    parser.add_argument("files", nargs="*")
    args = parser.parse_args(argv)

    try:
        return _run(args.files, json_output=args.json)
    except schema_policy.PathPolicyError as exc:
        diagnostic = Diagnostic(path="", message=f"schema policy: {exc}")
        print(diagnostic.as_json() if args.json else diagnostic.as_text())
        return 1
    except CheckError as exc:
        # Not a finding in a file, so never exit 1. JSON callers still need a
        # record, because silence would read as a file without problems.
        print(f"schema-lint: {exc}", file=sys.stderr)
        if args.json:
            for file_arg in args.files:
                print(Diagnostic(path=file_arg, message=f"schema-lint: {exc}").as_json())
        return 2


def _main_for_uv() -> int:
    """Return a status that uv itself never exits with, also after a crash."""

    try:
        return main() + UV_STATUS_OFFSET
    except Exception:
        traceback.print_exc()
        return 1 + UV_STATUS_OFFSET


if __name__ == "__main__":
    _from_uv = os.environ.get("CHECKRUN_SCHEMA_LINT_UV_BOOTSTRAP") == "uv"
    raise SystemExit(_main_for_uv() if _from_uv else main())
