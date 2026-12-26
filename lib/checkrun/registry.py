#!/usr/bin/env python3
"""Internal interpreter for Checkrun's tooling registry.

Public contract:
  - `checkrun registry --json`
  - `checkrun capabilities --json`
  - `checkrun editor-metadata --json`
  - `checkrun explain [--json] FILE...`
  - `checkrun plan --json [--phase format|lint] FILE...`

This module is intentionally not a general-purpose library API. A tiny Python
facade is kept documented for repo tests and future Checkrun-owned callers, but
downstream integrations should consume the CLI JSON contracts instead. Keeping
that boundary explicit prevents helper functions from becoming accidental public
API just because they live in a sourceable dependency checkout.
"""

from __future__ import annotations

import fnmatch
import json
import os
import re
import stat
import sys
import tomllib
from json import JSONDecodeError
from pathlib import Path
from typing import TYPE_CHECKING, Any, NamedTuple

_MODULE_DIR = Path(__file__).resolve().parent
if str(_MODULE_DIR) not in sys.path:
    sys.path.insert(0, str(_MODULE_DIR))

import checkrun_paths  # noqa: E402  # Direct-file facade loads sibling policy.

if TYPE_CHECKING:
    import argparse

__all__ = [
    "RegistryError",
    "load_registry",
    "plan",
    "capabilities",
    "editor_metadata",
    "explain_items",
    "resolve_config",
]

_CHECKRUN_ROOT = Path(__file__).resolve().parents[2]
_REGISTRY_PATH = _CHECKRUN_ROOT / "share/checkrun/registry.json"
_REGISTRY_SCHEMA_PATH = _CHECKRUN_ROOT / "share/checkrun/schemas/registry.schema.json"
_LINTER_ADAPTER_DIR = _CHECKRUN_ROOT / "lib/checkrun/linters"

# Keep phase names centralized because the registry is now the contract shared by
# shell hooks, CLI explainability, and editor integrations. If a new phase is
# introduced in only one caller, drift comes back immediately.
_PHASES = {"format", "lint", "spell", "schema", "tool"}
_PLAN_PHASES = {"format", "lint"}
_SHELL_PLAN_OPTIONS = {"--phase", "--output-dir", "--files0-from"}
_AUTOMATIC_LINT_SCOPES = {"file"}
_DOWNSTREAM_KEYS = {"sley", "nvim"}
_PHASE_IGNORE_FILES = {
    "format": "format-ignore",
    "lint": "lint-ignore",
    "spell": "spell-ignore",
    "schema": "schema-ignore",
    "tool": "tool-ignore",
}
_SHELL_ADAPTER_SOURCES = (
    _CHECKRUN_ROOT / "lib/checkrun/autoformat.sh",
    _CHECKRUN_ROOT / "lib/checkrun/autolint.sh",
    _CHECKRUN_ROOT / "lib/checkrun/common.sh",
)
_SHELL_DISPATCH = {
    "format": (_CHECKRUN_ROOT / "lib/checkrun/autoformat.sh", "_format_dispatch()"),
    "lint": (_CHECKRUN_ROOT / "lib/checkrun/autolint.sh", "_lint_dispatch()"),
}
_SchemaMatchers = list[tuple[dict[str, Any], list[str]]]
_SchemaContext = tuple[Any, dict[str, Any] | None, _SchemaMatchers | None]
_INVALID_CONFIG_DOCUMENT = object()


# A start folder, and per probe its file name and what it must contain.
_ConfigWalk = tuple[Path, tuple[tuple[str, ...], ...]]


class _PlanningContext:
    """Filesystem snapshots shared only by one top-level planning operation.

    A large file set commonly asks the same questions thousands of times: which
    config is visible from this directory, what does that config contain, and
    which ignore patterns apply. Reusing those answers within one plan removes
    repeated filesystem walks and parses. Keeping the context operation-scoped
    is the correctness boundary: library callers can create, remove, or replace
    config files between calls and the next plan must observe that new state.
    """

    def __init__(self) -> None:
        self.config_walks: dict[_ConfigWalk, tuple[Path, dict[str, Any]] | None] = {}
        self.config_documents: dict[tuple[Path, str], Any] = {}
        self.ignore_patterns: dict[Path, list[str] | None] = {}
        self._config_root: Path | None = None

    def config_root(self) -> Path:
        # Resolve path policy lazily: exported resolve_config callers with a
        # project-local hit must not require HOME or XDG fallback state.
        if self._config_root is None:
            self._config_root = _config_root()
        return self._config_root


class RegistryError(RuntimeError):
    """Raised when the registry cannot be loaded or validated."""


def _shell_functions() -> set[str]:
    """Return shell functions available to registry-declared adapters."""

    # Adapter existence is an interpreter invariant, not just a test nicety:
    # once the registry drives execution, a typo in `adapters.*.function` would
    # otherwise make metadata look valid while shell dispatch can never run it.
    # A small static scan is enough here because Checkrun adapters are ordinary
    # top-level shell functions, and scanning avoids sourcing hook code during
    # registry load.
    functions: set[str] = set()
    pattern = re.compile(r"^\s*(?:function\s+)?([A-Za-z_][A-Za-z0-9_]*)\s*(?:\(\))?\s*\{")
    # Top-level entry libraries are explicit, while linter domains are globbed
    # so adding a new `linters/*.sh` file does not create a second maintenance
    # point in the registry validator.
    sources = sorted((*_SHELL_ADAPTER_SOURCES, *_LINTER_ADAPTER_DIR.glob("*.sh")))
    for source in sources:
        try:
            lines = source.read_text(encoding="utf-8").splitlines()
        except OSError as exc:
            raise RegistryError(f"adapter source unavailable: {source}: {exc}") from exc
        for line in lines:
            # Most lines hold no brace, and this runs for every plan.
            match = pattern.match(line) if "{" in line else None
            if match:
                functions.add(match.group(1))
    return functions


def _shell_dispatch_functions(phase: str) -> dict[str, str]:
    """Return adapter ids and shell functions accepted by one dispatcher."""

    # The registry can only be authoritative if a selected adapter is known to
    # cross the Python-to-shell boundary. Function existence alone is not enough:
    # a custom registry can point at a real helper such as `_lint_ruff`, but the
    # shell entrypoint still needs an adapter arm that calls that same helper with
    # the right arguments.
    #
    # WHY THIS PARSES SHELL: deriving control flow (the case -> function mapping)
    # by scraping shell source is inherently coupled to how that source is
    # formatted, and this runs on EVERY registry load — so a purely cosmetic edit
    # to the dispatchers could otherwise brick all format/lint/plan. The durable
    # fix is to make the dispatch mapping data the registry owns (declared in
    # registry.json, validated by presence) rather than re-derived from shell;
    # until then this scanner is deliberately tolerant of the benign reformats a
    # shell formatter or a human introduces without changing behavior:
    #   - the handler on the same line as the pattern:   `ruff-format) _f ... ;;`
    #   - the handler on the following line(s):          `ruff-format)\n  _f ...`
    #   - an indented `esac`/closing brace.
    # It intentionally does NOT understand alternation (`a|b)`) or stacked bare
    # labels sharing one handler; Checkrun's dispatchers use one adapter id per
    # arm, and such a rewrite fails LOUDLY (empty/short table below) rather than
    # mapping an arm to the wrong function. Anything it genuinely cannot read
    # likewise fails loud rather than dropping arms silently, and is covered by
    # regression tests.
    try:
        source, function = _SHELL_DISPATCH[phase]
    except KeyError as exc:
        raise RegistryError(f"unknown dispatch phase: {phase}") from exc
    try:
        lines = source.read_text(encoding="utf-8").splitlines()
    except OSError as exc:
        raise RegistryError(f"dispatch source unavailable: {source}: {exc}") from exc

    in_function = False
    dispatch: dict[str, str] = {}
    pending: list[str] = []  # case patterns whose handler is on a later line
    inline = re.compile(r"^\s*([A-Za-z0-9_.+-]+)\)\s+([A-Za-z_][A-Za-z0-9_]*)\b")
    label = re.compile(r"^\s*([A-Za-z0-9_.+-]+)\)\s*$")
    command = re.compile(r"^\s*([A-Za-z_][A-Za-z0-9_]*)\b")
    for line in lines:
        if not in_function:
            stripped = line.strip()
            if stripped.startswith(function) or stripped.startswith(
                function.replace("()", "") + "()"
            ):
                in_function = True
            continue
        stripped = line.strip()
        if stripped == "":
            continue  # blank line: any pending pattern keeps waiting for its handler
        # Arms live only inside the case block, so stop at its end (or the
        # function's) regardless of indentation.
        if stripped in ("}", "esac"):
            break
        match = inline.match(line)
        if match:
            pending = []  # a new arm supersedes any orphaned label above it
            if match.group(1) != "*":
                dispatch[match.group(1)] = match.group(2)
            continue
        match = label.match(line)
        if match:
            pending = [match.group(1)] if match.group(1) != "*" else []
            continue
        if pending:
            match = command.match(line)
            if match:
                for adapter_id in pending:
                    dispatch[adapter_id] = match.group(1)
                pending = []
    if not dispatch:
        raise RegistryError(f"{phase}: dispatch adapter table could not be read")
    return dispatch


def _load_json(path: Path) -> Any:
    try:
        with path.open("r", encoding="utf-8") as file:
            return json.load(file)
    except FileNotFoundError as exc:
        raise RegistryError(f"registry file not found: {path}") from exc
    except JSONDecodeError as exc:
        raise RegistryError(f"{path}: invalid JSON: {exc}") from exc
    except OSError as exc:
        raise RegistryError(f"{path}: {exc}") from exc


def _schema_ref(schema: dict[str, Any], ref: str) -> dict[str, Any]:
    # Runtime validation must stay dependency-free for editor and hook latency.
    # The registry schema intentionally uses only a small JSON Schema subset, so
    # a compact local walker is enough for production while tests can still run
    # the full jsonschema package when it is installed.
    prefix = "#/$defs/"
    if not ref.startswith(prefix):
        raise RegistryError(f"unsupported schema reference: {ref}")
    node: Any = schema
    for part in ref[len("#/") :].split("/"):
        if not isinstance(node, dict) or part not in node:
            raise RegistryError(f"unresolved schema reference: {ref}")
        node = node[part]
    if not isinstance(node, dict):
        raise RegistryError(f"schema reference does not point to an object: {ref}")
    return node


def _type_name(value: Any) -> str:
    if value is None:
        return "null"
    if isinstance(value, bool):
        return "boolean"
    if isinstance(value, int) and not isinstance(value, bool):
        return "integer"
    if isinstance(value, str):
        return "string"
    if isinstance(value, list):
        return "array"
    if isinstance(value, dict):
        return "object"
    return type(value).__name__


def _validate_schema_node(
    value: Any,
    node: dict[str, Any],
    full_schema: dict[str, Any],
    path: str,
) -> None:
    # This is not a general-purpose JSON Schema engine. It is deliberately a
    # narrow validator for the schema constructs Checkrun owns: type, const,
    # enum, required, properties, additionalProperties, items, and local $defs.
    # Keeping the subset explicit prevents optional Python dependencies from
    # becoming part of the hot-path contract by accident.
    if "$ref" in node:
        _validate_schema_node(value, _schema_ref(full_schema, str(node["$ref"])), full_schema, path)
        return

    if "const" in node and value != node["const"]:
        raise RegistryError(f"{path}: expected {node['const']!r}")

    if "enum" in node and value not in node["enum"]:
        expected = ", ".join(repr(item) for item in node["enum"])
        raise RegistryError(f"{path}: expected one of {expected}")

    expected_type = node.get("type")
    if expected_type is not None:
        type_ok = (
            expected_type == "object"
            and isinstance(value, dict)
            or expected_type == "array"
            and isinstance(value, list)
            or expected_type == "string"
            and isinstance(value, str)
            or expected_type == "integer"
            and isinstance(value, int)
            and not isinstance(value, bool)
            or expected_type == "boolean"
            and isinstance(value, bool)
        )
        if not type_ok:
            raise RegistryError(f"{path}: expected {expected_type}, got {_type_name(value)}")

    if isinstance(value, dict):
        required = node.get("required", [])
        for key in required:
            if key not in value:
                raise RegistryError(f"{path}: missing required key {key!r}")

        properties = node.get("properties", {})
        additional = node.get("additionalProperties", True)
        for key, item in value.items():
            child_path = f"{path}.{key}" if path else key
            if key in properties:
                _validate_schema_node(item, properties[key], full_schema, child_path)
            elif additional is False:
                raise RegistryError(f"{child_path}: unknown key")
            elif isinstance(additional, dict):
                _validate_schema_node(item, additional, full_schema, child_path)

    if isinstance(value, list) and isinstance(node.get("items"), dict):
        for index, item in enumerate(value):
            _validate_schema_node(item, node["items"], full_schema, f"{path}[{index}]")


def _validate_shape(registry: dict[str, Any], schema: dict[str, Any]) -> None:
    _validate_schema_node(registry, schema, schema, "registry")


def _validate_invariants(registry: dict[str, Any]) -> None:
    # JSON Schema can prove the document shape, but not the cross-object
    # relationships that make the registry trustworthy as a source of truth.
    # These checks are the drift guard: metadata cannot advertise an adapter,
    # config policy, or filetype that execution cannot understand.
    if _DOWNSTREAM_KEYS.intersection(registry):
        keys = ", ".join(sorted(_DOWNSTREAM_KEYS.intersection(registry)))
        raise RegistryError(f"downstream-specific registry keys are not allowed: {keys}")

    declared_filetypes = _declared_filetypes(registry)
    _validate_editor_language_ids(registry, declared_filetypes)

    adapters = registry["adapters"]
    config_policies = registry["configPolicies"]
    dispatch_functions = {phase: _shell_dispatch_functions(phase) for phase in _PLAN_PHASES}
    dispatch_adapter_ids = {
        adapter_id for dispatch in dispatch_functions.values() for adapter_id in dispatch
    }
    unknown_dispatch = dispatch_adapter_ids.difference(adapters)
    if unknown_dispatch:
        names = ", ".join(sorted(unknown_dispatch))
        raise RegistryError(f"shell dispatch references unknown registry adapters: {names}")
    # Dispatch arms are executable shell behavior. If the registry marks an
    # adapter as internal-only, allowing a shell arm for it would create a hidden
    # second source of truth even when no selector currently chooses that adapter.
    non_shell_dispatch = {
        adapter_id
        for adapter_id in dispatch_adapter_ids
        if adapters[adapter_id].get("kind") != "shell-function"
    }
    if non_shell_dispatch:
        names = ", ".join(sorted(non_shell_dispatch))
        raise RegistryError(f"shell dispatch references non-shell adapters: {names}")

    implemented_functions = _shell_functions()
    for adapter_id, adapter in adapters.items():
        if adapter.get("kind") == "shell-function" and not adapter.get("function"):
            raise RegistryError(f"{adapter_id}: shell-function adapter requires function")
        if (
            adapter.get("kind") == "shell-function"
            and adapter["function"] not in implemented_functions
        ):
            raise RegistryError(
                f"{adapter_id}: shell-function adapter is not implemented: {adapter['function']}"
            )
        for phase, dispatch in dispatch_functions.items():
            if adapter_id in dispatch and adapter.get("kind") == "shell-function":
                dispatch_function = dispatch[adapter_id]
                if adapter["function"] != dispatch_function:
                    raise RegistryError(
                        f"{adapter_id}: adapter dispatch function mismatch in {phase}: "
                        f"registry declares {adapter['function']}, "
                        f"shell dispatch calls {dispatch_function}"
                    )

    selectors_seen: set[str] = set()
    selected_adapters: set[str] = set()
    for selector in registry["selectors"]:
        selector_id = selector["id"]
        if selector_id in selectors_seen:
            raise RegistryError(f"duplicate selector id: {selector_id}")
        selectors_seen.add(selector_id)
        if _DOWNSTREAM_KEYS.intersection(selector):
            keys = ", ".join(sorted(_DOWNSTREAM_KEYS.intersection(selector)))
            raise RegistryError(f"{selector_id}: downstream-specific keys are not allowed: {keys}")
        if not selector.get("filetypes"):
            raise RegistryError(f"{selector_id}: selector requires at least one filetype")
        for filetype in selector.get("filetypes", []):
            if filetype not in declared_filetypes:
                raise RegistryError(f"{selector_id}: undeclared filetype: {filetype}")
        for phase in ("format", "lint"):
            for step in selector.get(phase, []):
                selected_adapters.add(step["adapter"])
                _validate_step(
                    step,
                    phase,
                    selector_id,
                    adapters,
                    config_policies,
                    dispatch_functions[phase],
                    {"format"} if phase == "format" else {"lint", "tool"},
                )

    for phase, steps in registry.get("crossCutting", {}).items():
        if phase not in _PLAN_PHASES:
            raise RegistryError(f"unknown cross-cutting phase: {phase}")
        for step in steps:
            step_phase = str(step.get("phase", phase))
            if step_phase not in _PHASES:
                raise RegistryError(f"unknown step phase: {step_phase}")
            if "pathPatterns" in step:
                raise RegistryError(
                    f"crossCutting.{phase}: pathPatterns are selector-only; "
                    "cross-cutting steps apply to every lintable file"
                )
            selected_adapters.add(step["adapter"])
            _validate_step(
                step,
                phase,
                f"crossCutting.{phase}",
                adapters,
                config_policies,
                dispatch_functions[phase],
                {"spell", "schema"},
            )

    unused_adapters = {
        adapter_id
        for adapter_id, adapter in adapters.items()
        if adapter.get("kind") != "internal" and adapter_id not in selected_adapters
    }
    if unused_adapters:
        names = ", ".join(sorted(unused_adapters))
        raise RegistryError(f"unused shell-function adapters are not allowed: {names}")


def _declared_filetypes(registry: dict[str, Any]) -> set[str]:
    """Return filetypes that Checkrun can infer directly from a file."""

    filetypes = registry["filetypes"]
    declared = set(filetypes["extension"].values())
    declared.update(filetypes["filename"].values())
    declared.update(item["filetype"] for item in filetypes["patterns"])
    declared.update(item["filetype"] for item in filetypes["shebangs"])
    return declared


def _validate_editor_language_ids(
    registry: dict[str, Any],
    declared_filetypes: set[str],
) -> None:
    """Validate editor language aliases against Checkrun's normalized filetypes."""

    # Editor language IDs are aliases for Checkrun's own filetypes, not a second
    # inference layer. Validating them here keeps VS Code, Neovim, hooks, and
    # CLI output on one vocabulary even as individual editors spell a few
    # languages differently.
    for editor, aliases in registry["editorLanguageIds"].items():
        for filetype, language_ids in aliases.items():
            if filetype not in declared_filetypes:
                raise RegistryError(f"editorLanguageIds.{editor}: undeclared filetype: {filetype}")
            duplicates = sorted(
                language_id
                for language_id in set(language_ids)
                if language_ids.count(language_id) > 1
            )
            if duplicates:
                names = ", ".join(duplicates)
                raise RegistryError(
                    f"editorLanguageIds.{editor}.{filetype}: duplicate language ids: {names}"
                )


def _validate_step(
    step: dict[str, Any],
    phase: str,
    owner: str,
    adapters: dict[str, Any],
    config_policies: dict[str, Any],
    dispatch_functions: dict[str, str],
    allowed_step_phases: set[str],
) -> None:
    adapter = step["adapter"]
    step_phase = str(step.get("phase", phase))
    if adapter not in adapters:
        raise RegistryError(f"{owner}.{phase}: unknown adapter: {adapter}")
    if adapters[adapter].get("kind") != "shell-function":
        raise RegistryError(
            f"{owner}.{phase}: adapter is not executable by shell dispatch: {adapter}"
        )
    if adapter not in dispatch_functions:
        raise RegistryError(
            f"{owner}.{phase}: adapter is not dispatched by shell entrypoint: {adapter}"
        )
    declared_function = str(adapters[adapter]["function"])
    dispatch_function = dispatch_functions[adapter]
    if declared_function != dispatch_function:
        raise RegistryError(
            f"{owner}.{phase}: adapter dispatch function mismatch for {adapter}: "
            f"registry declares {declared_function}, shell dispatch calls {dispatch_function}"
        )
    if "config" in step and step["config"] not in config_policies:
        raise RegistryError(f"{owner}.{phase}: unknown config policy: {step['config']}")
    if step.get("requiresConfigMatch") is True and "config" not in step:
        raise RegistryError(f"{owner}.{phase}: requiresConfigMatch requires a config policy")
    if step_phase not in _PHASES:
        raise RegistryError(f"{owner}.{phase}: unknown phase: {step.get('phase')}")
    if step_phase not in allowed_step_phases:
        expected = ", ".join(sorted(allowed_step_phases))
        raise RegistryError(
            f"{owner}.{phase}: invalid step phase {step_phase!r}; expected one of {expected}"
        )
    if phase == "lint":
        execution_scope = adapters[adapter].get("executionScope")
        if execution_scope not in _AUTOMATIC_LINT_SCOPES:
            expected = ", ".join(sorted(_AUTOMATIC_LINT_SCOPES))
            actual = execution_scope if isinstance(execution_scope, str) else "missing"
            raise RegistryError(
                f"{owner}.{phase}: automatic lint adapter {adapter} has "
                f"executionScope {actual!r}; expected one of {expected}"
            )


def load_registry(path: Path | None = None) -> dict[str, Any]:
    """Load and validate a Checkrun tooling registry.

    This is the small Python facade used by Checkrun's own tests and CLIs. It is
    intentionally stricter than JSON Schema alone because registry correctness
    depends on cross-object facts: selectors must reference declared filetypes,
    selected adapters must exist in shell dispatch, and downstream-specific keys
    must never become policy.
    """

    registry_path = path or Path(os.environ.get("CHECKRUN_REGISTRY", _REGISTRY_PATH))
    if not registry_path.is_absolute():
        registry_path = Path.cwd() / registry_path
    registry = _load_json(registry_path)
    schema = _load_json(_REGISTRY_SCHEMA_PATH)
    if not isinstance(registry, dict):
        raise RegistryError("registry root must be an object")
    if not isinstance(schema, dict):
        raise RegistryError("registry schema root must be an object")
    # Surface downstream ownership mistakes with a direct message before generic
    # additionalProperties validation turns them into a bland "unknown key".
    if _DOWNSTREAM_KEYS.intersection(registry):
        keys = ", ".join(sorted(_DOWNSTREAM_KEYS.intersection(registry)))
        raise RegistryError(f"downstream-specific registry keys are not allowed: {keys}")
    _validate_shape(registry, schema)
    _validate_invariants(registry)
    return registry


def _extension(path: Path) -> str:
    name = path.name
    if "." not in name or name.startswith(".") and name.count(".") == 1:
        return ""
    return name.rsplit(".", 1)[1]


def _abs_path(path: str) -> Path:
    return Path(path).expanduser().resolve(strict=False)


def _same_resolved_path(left: Path, right: Path) -> bool:
    try:
        return left.resolve(strict=False) == right.resolve(strict=False)
    except (OSError, RuntimeError):
        # Elision is only an optimization; uncertain identity must retain the
        # schema check so policy self-validation cannot fail open.
        return True


def _read_prefix(path: Path) -> bytes | None:
    """Read the bounded prefix used for shebang and binary detection."""
    try:
        with path.open("rb") as file:
            return file.read(1024)
    except OSError:
        return None


def _has_binary_prefix(path: Path) -> bool:
    """Detect common binary files without reading the whole file."""
    chunk = _read_prefix(path)
    if chunk is None:
        # Leave I/O errors to the adapter so they surface as tool failures.
        return False
    if chunk.startswith((b"\xff\xfe\0\0", b"\0\0\xfe\xff")):
        return True
    # Typos recognizes UTF-16 with a byte-order mark. Its zero bytes don't
    # indicate a binary asset.
    return b"\0" in chunk and not chunk.startswith((b"\xff\xfe", b"\xfe\xff"))


def _infer_filetype(
    path: Path, registry: dict[str, Any], *, content: Path | None = None
) -> str | None:
    """Infer the filetype of `path`, whose text may be in another file, `content`."""

    # Exact filenames win first, then narrow glob patterns, then generic
    # extensions. That lets editor-style associations such as
    # `*color-theme.json` override the broad `.json` language without weakening
    # stable exact names such as CMakeLists.txt and Dockerfile.
    filetypes = registry["filetypes"]
    name = path.name
    ext = _extension(path)

    if name in filetypes["filename"]:
        return str(filetypes["filename"][name])

    path_candidates = _path_pattern_candidates(path)
    for item in filetypes["patterns"]:
        if item.get("extensionlessOnly") is True and ext:
            continue
        # Most custom filetype patterns are basename globs, but a few safe
        # config syntaxes are identified by a narrow path shape rather than a
        # unique basename. Reusing the same candidate forms as path-scoped tool
        # matching keeps inference, explain, plan, and dispatch aligned.
        if _path_pattern_matches(path, [item["pattern"]], candidates=path_candidates):
            return str(item["filetype"])

    if ext and ext in filetypes["extension"]:
        return str(filetypes["extension"][ext])

    # Shebang probing is intentionally last and text-only. Extensionless binary
    # files should remain unknown without leaking null bytes or warnings through
    # shell command substitution in hook paths.
    content = content or path
    if ext or not content.is_file():
        return None
    chunk = _read_prefix(content)
    if chunk is None or b"\0" in chunk:
        return None
    try:
        first = content.read_text(encoding="utf-8", errors="ignore").splitlines()[0]
    except (IndexError, OSError):
        return None
    if not first.startswith("#!"):
        return None
    # The first known program decides, so one behind `env`, `sudo` or another
    # wrapper counts as well.
    for program in _shebang_programs(first):
        for item in filetypes["shebangs"]:
            if any(fnmatch.fnmatchcase(program, pattern) for pattern in item["programs"]):
                return str(item["filetype"])
    return None


def _shebang_programs(line: str) -> list[str]:
    """Return the names in the first line `line` that may be its program.

    Only whole names count: `/sh` is also in `/usr/share/app/bin/python3`. Options,
    variables, and the values of those options of `env` that take a name are none.
    """

    programs = []
    words = iter(line.removeprefix("#!").split())
    for word in words:
        # `env -S` may touch what follows, also as `-vS`.
        split = re.match(r"-[A-Za-z]*S|--split-string=", word)
        if split:
            word = word[split.end() :]
        word = word.strip("\"'")
        if word in ("-u", "--unset", "-C", "--chdir", "-a", "--argv0"):
            next(words, None)
        elif word and not word.startswith("-") and "=" not in word:
            programs.append(word.rsplit("/", 1)[-1])
    return programs


def _path_pattern_candidates(path: Path) -> set[str]:
    # Keep path-scoped tools identical between explain, plan, and execution.
    # Checking absolute, cwd-relative, and basename forms preserves old explain
    # behavior while letting shell callers pass either absolute or relative args.
    candidates = {path.as_posix(), path.name}
    try:
        candidates.add(path.relative_to(Path.cwd()).as_posix())
    except ValueError:
        pass
    return candidates


def _path_pattern_matches(
    path: Path, patterns: list[str], *, candidates: set[str] | None = None
) -> bool:
    if not patterns:
        return True
    if candidates is None:
        candidates = _path_pattern_candidates(path)
    return any(
        fnmatch.fnmatchcase(candidate, pattern) for candidate in candidates for pattern in patterns
    )


def _selector_matches(path: Path, filetype: str | None, selector: dict[str, Any]) -> bool:
    # Filetype inference is the only path-to-language decision point. Selectors
    # intentionally consume that normalized answer instead of carrying their own
    # filename/extension/pattern matchers, which would let execution drift from
    # editor capabilities and `checkrun explain`.
    return bool(filetype and filetype in selector.get("filetypes", []))


def _skipped_record(step: dict[str, Any], reason: str, **details: Any) -> dict[str, Any]:
    # Renamed from `_skip` to read as a record constructor instead of a verb. No
    # side effects: returns a fresh dict tagged as skipped, preserving the
    # original step's fields so explain/plan output stays explainable.
    skipped = dict(step)
    skipped["skipped"] = True
    skipped["reason"] = reason
    skipped.update(details)
    return skipped


def _config_root() -> Path:
    # Resolving roots before adapter execution protects tools that cd or
    # discover config from process cwd. Shell entrypoints export their resolved
    # value so planning and execution agree; direct `checkrun plan/explain`
    # callers use the same default here.
    return checkrun_paths.config_dir()


def _lookup_path(data: Any, query: list[str]) -> Any:
    node = data
    for part in query:
        if not isinstance(node, dict) or part not in node:
            return None
        node = node[part]
    return node


def _probe_contains(path: Path, contains: dict[str, Any], context: _PlanningContext) -> bool:
    # Some policy files are multiplexed. A bare pyproject.toml should not disable
    # the Ruff fallback unless it actually contains Ruff policy.
    document_format = str(contains["format"])
    # Config walks return resolved paths, so the path is already a stable key.
    key = (path, document_format)
    if key not in context.config_documents:
        try:
            if document_format == "toml":
                data = tomllib.loads(path.read_text(encoding="utf-8"))
            elif document_format == "json":
                data = json.loads(path.read_text(encoding="utf-8"))
            else:
                data = _INVALID_CONFIG_DOCUMENT
        except (OSError, UnicodeDecodeError, JSONDecodeError, tomllib.TOMLDecodeError):
            data = _INVALID_CONFIG_DOCUMENT
        context.config_documents[key] = data
    data = context.config_documents[key]
    if data is _INVALID_CONFIG_DOCUMENT:
        return False
    return _lookup_path(data, [str(item) for item in contains["query"]]) is not None


def _nearest_config(
    probes: list[dict[str, Any]], file_dir: Path, context: _PlanningContext
) -> tuple[Path, dict[str, Any]] | None:
    """Return the first of the config files `probes` in the nearest folder that
    has any of them, starting at `file_dir`, and its probe.

    Project-local policy must win over personal fallback policy. Walking from the
    target file's directory also avoids long-lived editor/agent cwd leaking into
    config selection.

    NOTE: the walk is intentionally unbounded: it ascends to the filesystem root.
    That mirrors how project tools (ruff, biome, ...) discover their own configs,
    but it also means a stray config file at $HOME (e.g. ~/.shellcheckrc) will be
    picked up by ANY file under $HOME that has no closer project config. If you
    want personal fallback policy, prefer putting it under $CHECKRUN_CONFIG_DIR so
    the registry can make the source explicit instead of relying on the walk's
    accidental reach.
    """

    # Policies of one tool share their probes, and files share their folders.
    # Without this, a large file set repeats the same few walks for every file.
    names = tuple(
        (probe["file"], *probe["contains"]["query"]) if "contains" in probe else (probe["file"],)
        for probe in probes
    )
    key = (file_dir, names)
    if key in context.config_walks:
        return context.config_walks[key]
    found = None
    start = file_dir.resolve(strict=False)
    for folder in (start, *start.parents):
        for probe in probes:
            candidate = folder / probe["file"]
            if not candidate.is_file():
                continue
            candidate = candidate.resolve(strict=False)
            if "contains" not in probe or _probe_contains(candidate, probe["contains"], context):
                found = (candidate, probe)
                break
        if found:
            break
    context.config_walks[key] = found
    return found


def _resolve_config(
    registry: dict[str, Any],
    policy_name: str | None,
    path: Path,
    context: _PlanningContext,
) -> dict[str, Any]:
    # The registry decides which config source applies; adapters still decide
    # how to spell that source on each tool's CLI. This keeps the JSON model
    # small while preventing format/lint explainability from drifting.
    if not policy_name:
        return {"source": "native"}
    policy = registry["configPolicies"][policy_name]
    file_dir = path.parent
    fallback = policy.get("fallback")
    probes = policy.get("project", [])
    if policy.get("nameBeforePlace") is True:
        walks = (_nearest_config([probe], file_dir, context) for probe in probes)
        match = next((walk for walk in walks if walk), None)
    else:
        match = _nearest_config(probes, file_dir, context)
    if match:
        found, probe = match
        if policy.get("selfConfigGuard") is True and found == path:
            return {"policy": policy_name, "source": "native", "path": str(found)}
        project = {"policy": policy_name, "source": "project", "path": str(found)}
        if policy.get("addsFallback") is True and "contains" in probe:
            # A table in another program's file is for the tool to find.
            project["source"] = "native"
        if not (fallback and policy.get("addsFallback") is True):
            return project
        # The tool reads the project's config itself and adds the one that it is
        # given, so passing the fallback applies both.
        try:
            candidate = (context.config_root() / fallback["file"]).resolve(strict=False)
        except checkrun_paths.PathPolicyError:
            # A project's own config must work without a home directory.
            return project
        if not candidate.is_file():
            return project
        return {
            "policy": policy_name,
            "source": "fallback",
            "path": str(candidate),
            "project": str(found),
        }

    if fallback:
        root = context.config_root()
        candidate = (root / fallback["file"]).resolve(strict=False)
        if candidate.is_file():
            if policy.get("selfConfigGuard") is True and candidate == path:
                return {
                    "policy": policy_name,
                    "source": "native",
                    "path": str(candidate),
                }
            return {"policy": policy_name, "source": "fallback", "path": str(candidate)}

    if policy.get("native") == "none":
        return {"policy": policy_name, "source": "none"}
    return {"policy": policy_name, "source": "native"}


def resolve_config(
    registry: dict[str, Any],
    policy_name: str,
    file: Path | str,
) -> dict[str, Any]:
    """Resolve one registry config policy for a Checkrun-owned caller.

    `verify.py` runs project-scope tools outside the automatic lint plan, but
    those tools should still share the same project-vs-fallback config policy
    vocabulary. Keeping this small facade here avoids a second config walk just
    because the execution phase is verify instead of lint.
    """

    return _resolve_config(registry, policy_name, _abs_path(str(file)), _PlanningContext())


def _load_ignore_patterns(source: Path, context: _PlanningContext) -> list[str] | None:
    # Sentinel None means "probed and absent/unreadable". The containing context
    # is intentionally fresh for every plan so a later call sees config changes.
    # config_root is operation-stable and absolute. Keep this key lexical so a
    # stale or looping symlink retains the historical absent/unreadable result.
    key = source
    if key in context.ignore_patterns:
        return context.ignore_patterns[key]
    if not source.is_file():
        context.ignore_patterns[key] = None
        return None
    try:
        lines = source.read_text(encoding="utf-8").splitlines()
    except OSError:
        context.ignore_patterns[key] = None
        return None
    patterns: list[str] = []
    for raw in lines:
        pattern = raw.strip()
        if not pattern or pattern.startswith("#"):
            continue
        patterns.append(pattern)
    context.ignore_patterns[key] = patterns
    return patterns


def _ignore_match(
    path: Path, config: Path, phase: str, context: _PlanningContext
) -> dict[str, Any]:
    # Two filenames per phase: the shared "ignore" applies to every phase,
    # plus the phase-specific override (e.g. "lint-ignore"). Order matches the
    # original implementation so a generic `ignore` match still wins over a
    # phase-specific one for the same pattern, but reporting now uses the cache
    # rather than re-reading files.
    str_path = str(path)
    for filename in ("ignore", _PHASE_IGNORE_FILES.get(phase, f"{phase}-ignore")):
        source = config / filename
        patterns = _load_ignore_patterns(source, context)
        if patterns is None:
            continue
        for pattern in patterns:
            if fnmatch.fnmatchcase(str_path, pattern):
                return {"ignored": True, "source": str(source), "pattern": pattern}
    return {"ignored": False}


def _load_schema_policy(*, prepare_matches: bool = False) -> _SchemaContext:
    # Schema association policy remains outside the tooling registry. The plan
    # reports matching associations for explainability, but the association file
    # itself is still owned by dotfiles/project policy.
    schemas_dir = _CHECKRUN_ROOT / "lib/checkrun/schemas"
    sys.path.insert(0, str(schemas_dir))
    try:
        import schema_policy  # type: ignore
    except ImportError as exc:
        raise RegistryError(f"cannot load schema policy interpreter: {exc}") from exc

    policy_path = schema_policy.policy_path()
    try:
        policy = schema_policy.load_policy(policy_path)
    except schema_policy.SchemaPolicyError as exc:
        raise RegistryError(str(exc)) from exc
    prepared = (
        schema_policy._prepare_matching_associations(policy)
        if policy is not None and prepare_matches
        else None
    )
    return schema_policy, policy, prepared


def _schema_associations(
    path: Path,
    schema_context: _SchemaContext,
) -> list[dict[str, Any]]:
    schema_policy, policy, prepared = schema_context
    if policy is None:
        return []

    result = []
    for association in schema_policy.matching_associations(policy, path, prepared=prepared):
        result.append(
            {
                "name": association.get("name"),
                "format": association.get("format"),
                "schema": str(schema_policy.schema_path(policy, association)),
                "source": schema_policy.schema_url(policy, association, prefer_source=True),
                "enforce": association.get("enforce") is True,
            }
        )
    return result


def _step_key(step: dict[str, Any], default_phase: str) -> tuple[Any, ...]:
    # A missing `phase` means "the phase of the selector that contained this
    # step." Dedupe has to compare that normalized meaning, not the raw JSON
    # spelling, otherwise an explicit `"phase": "lint"` copy can run beside an
    # implicit lint step.
    return (
        str(step.get("phase", default_phase)),
        step.get("tool"),
        step.get("adapter"),
        step.get("config"),
        step.get("requiresConfigMatch") is True,
        tuple(step.get("pathPatterns", [])),
    )


def _planned_step(
    registry: dict[str, Any],
    path: Path,
    step: dict[str, Any],
    default_phase: str,
    context: _PlanningContext,
) -> dict[str, Any]:
    phase = str(step.get("phase", default_phase))
    planned = {
        "phase": phase,
        "tool": step["tool"],
        "adapter": step["adapter"],
        "config": _resolve_config(registry, step.get("config"), path, context),
    }
    if step.get("requiresConfigMatch") is True:
        planned["requiresConfigMatch"] = True
    if "pathPatterns" in step:
        planned["pathPatterns"] = list(step["pathPatterns"])
    return planned


def _collect_steps(
    registry: dict[str, Any],
    path: Path,
    filetype: str | None,
    phase: str,
    context: _PlanningContext,
    *,
    config_path: Path | None = None,
) -> tuple[list[dict[str, Any]], list[dict[str, Any]]]:
    """Return the planned and the skipped steps of one phase for `path`.

    Configs are looked up from `config_path`, when that is another place.
    """

    # Cross-cutting lint steps intentionally precede backend tool lint so
    # spelling/schema behavior remains independent of language-specific ignores.
    # Exact duplicate dedupe lets overlapping selectors compose without running
    # the same adapter twice, while distinct steps remain visible in order.
    steps: list[dict[str, Any]] = []
    skipped: list[dict[str, Any]] = []
    seen: set[tuple[Any, ...]] = set()
    if phase == "lint":
        for step in registry.get("crossCutting", {}).get("lint", []):
            key = _step_key(step, "lint")
            if key not in seen:
                steps.append(_planned_step(registry, path, step, "lint", context))
                seen.add(key)
    for selector in registry["selectors"]:
        if not _selector_matches(path, filetype, selector):
            continue
        for step in selector.get(phase, []):
            planned = _planned_step(registry, config_path or path, step, phase, context)
            if not _path_pattern_matches(path, step.get("pathPatterns", [])):
                skipped.append(
                    _skipped_record(
                        planned,
                        "path-pattern",
                        patterns=list(step.get("pathPatterns", [])),
                    )
                )
                continue
            if (
                step.get("requiresConfigMatch") is True
                and planned["config"].get("source") == "none"
            ):
                # Some tools are useful only after a config policy has found
                # real project metadata. Keeping that gate in the planner makes
                # `plan`, `explain`, and shell execution describe the same
                # skip instead of hiding it inside one adapter.
                skipped.append(_skipped_record(planned, "missing-config"))
                continue
            key = _step_key(step, phase)
            if key in seen:
                continue
            steps.append(planned)
            seen.add(key)
    return steps, skipped


def _plan_file(
    registry: dict[str, Any],
    file_arg: str,
    phase: str | None = None,
    *,
    schema_context: _SchemaContext,
    planning_context: _PlanningContext,
    format_as: str | None = None,
) -> dict[str, Any]:
    # Planning inspects local files and config only; it never executes tools.
    # Shell entrypoints consume this as their policy answer and keep adapter
    # invocation separate.
    path = _abs_path(file_arg)
    # A copy is formatted by the rules of the file that it stands for: what its
    # name and place mean, and whether it is ignored. Only the config comes from
    # the place of the copy, because that is where the tools themselves look.
    named = _abs_path(format_as) if format_as else path
    filetype = _infer_filetype(named, registry, content=path)
    phases = [phase] if phase else ["format", "lint"]
    item: dict[str, Any] = {
        "path": str(path),
        "exists": path.is_file(),
        "filetype": filetype,
    }
    for plan_phase in phases:
        if plan_phase == "format":
            config = planning_context.config_root()
            ignored = _ignore_match(named, config, "format", planning_context)
            candidate_steps, skipped = (
                _collect_steps(
                    registry, named, filetype, "format", planning_context, config_path=path
                )
                if path.is_file()
                else ([], [])
            )
            if ignored["ignored"]:
                steps = []
                skipped.extend(
                    _skipped_record(step, "phase-ignore", ignore=ignored)
                    for step in candidate_steps
                )
            else:
                steps = candidate_steps
            item["format"] = {
                "ignored": ignored["ignored"],
                "ignore": ignored if ignored["ignored"] else None,
                "steps": steps,
                "skipped": skipped,
                "configDir": str(config),
            }
        elif plan_phase == "lint":
            config = planning_context.config_root()
            lint_ignore = _ignore_match(path, config, "lint", planning_context)
            spell_ignore = _ignore_match(path, config, "spell", planning_context)
            schema_ignore = _ignore_match(path, config, "schema", planning_context)
            tool_ignore = _ignore_match(path, config, "tool", planning_context)
            all_steps, skipped = (
                _collect_steps(registry, path, filetype, "lint", planning_context)
                if path.is_file()
                else ([], [])
            )
            steps = []
            for step in all_steps:
                if lint_ignore["ignored"]:
                    skipped.append(_skipped_record(step, "lint-ignore", ignore=lint_ignore))
                elif step["phase"] == "spell" and spell_ignore["ignored"]:
                    skipped.append(_skipped_record(step, "phase-ignore", ignore=spell_ignore))
                elif step["phase"] == "spell" and _has_binary_prefix(path):
                    # Typos scans binaries when passed explicit paths, even in
                    # write mode. Leave discovery of other lint phases alone.
                    skipped.append(_skipped_record(step, "binary-file"))
                elif step["phase"] == "schema" and schema_ignore["ignored"]:
                    skipped.append(_skipped_record(step, "phase-ignore", ignore=schema_ignore))
                elif step["phase"] in {"lint", "tool"} and tool_ignore["ignored"]:
                    skipped.append(_skipped_record(step, "phase-ignore", ignore=tool_ignore))
                else:
                    steps.append(step)
            schemas = (
                []
                if schema_ignore["ignored"] or lint_ignore["ignored"] or not path.is_file()
                else _schema_associations(path, schema_context)
            )
            item["lint"] = {
                "ignored": lint_ignore["ignored"],
                "ignore": lint_ignore if lint_ignore["ignored"] else None,
                "phases": {
                    "spell": {
                        "ignored": spell_ignore["ignored"],
                        "ignore": spell_ignore if spell_ignore["ignored"] else None,
                    },
                    "schema": {
                        "ignored": schema_ignore["ignored"],
                        "ignore": schema_ignore if schema_ignore["ignored"] else None,
                    },
                    "tool": {
                        "ignored": tool_ignore["ignored"],
                        "ignore": tool_ignore if tool_ignore["ignored"] else None,
                    },
                },
                "steps": steps,
                "skipped": skipped,
                "schemas": schemas,
                "configDir": str(config),
            }
    return item


def plan(registry: dict[str, Any], files: list[str], phase: str | None = None) -> dict[str, Any]:
    """Return the versioned public plan JSON payload for `files`.

    Downstream callers should normally obtain this through
    `checkrun plan --json`; keeping the same builder available here lets tests
    verify the CLI and interpreter without maintaining a second expected shape.
    """

    if phase is not None and phase not in _PLAN_PHASES:
        expected = ", ".join(sorted(_PLAN_PHASES))
        raise RegistryError(f"unknown plan phase {phase!r}; expected one of {expected}")
    schema_context = _load_schema_policy(prepare_matches=True)
    planning_context = _PlanningContext()
    return {
        "version": 1,
        "files": [
            _plan_file(
                registry,
                file,
                phase,
                schema_context=schema_context,
                planning_context=planning_context,
            )
            for file in files
        ],
    }


def capabilities(registry: dict[str, Any]) -> dict[str, Any]:
    """Return the versioned public capabilities JSON projection."""

    # Capabilities are an integration projection, not another policy source.
    # Neovim maps these generic filetypes to its local formatter/linter names.
    #
    # Lint key presence is intentional here. A selector may use `lint: []` to
    # declare "cross-cutting-only" lint support for a filetype, such as plain
    # text spell checking, without inventing a synthetic no-op adapter. Formatting
    # still requires real steps because there is no cross-cutting formatter phase.
    format_filetypes: set[str] = set()
    lint_filetypes: set[str] = set()
    for selector in registry["selectors"]:
        selector_filetypes = set(selector.get("filetypes", []))
        if selector.get("format"):
            format_filetypes.update(selector_filetypes)
        if "lint" in selector:
            lint_filetypes.update(selector_filetypes)
    custom = registry["filetypes"]
    return {
        "version": 2,
        "editorLanguageIds": {
            editor: {
                filetype: list(language_ids) for filetype, language_ids in sorted(aliases.items())
            }
            for editor, aliases in sorted(registry["editorLanguageIds"].items())
        },
        "filetypes": {
            "format": sorted(format_filetypes),
            "lint": sorted(lint_filetypes),
            "custom": {
                "filename": dict(sorted(custom["filename"].items())),
                "extension": dict(sorted(custom["extension"].items())),
                "patterns": sorted(custom["patterns"], key=lambda item: item["pattern"]),
            },
        },
    }


def _config_fallbacks(registry: dict[str, Any]) -> dict[str, str]:
    """Name the config file that each policy falls back to, where it exists.

    An editor that starts a tool of its own can so give it the same fallback.
    HOME stays a placeholder, as everywhere in the editor metadata.
    """

    try:
        root = _config_root()
    except checkrun_paths.PathPolicyError:
        return {}
    try:
        home = checkrun_paths.home_dir()
    except checkrun_paths.PathPolicyError:
        home = None
    fallbacks = {}
    for name, policy in sorted(registry["configPolicies"].items()):
        fallback = policy.get("fallback")
        if not fallback:
            continue
        # The same path as in a plan: dotfiles link single files, and a config
        # can name another one beside the real file.
        candidate = (root / fallback["file"]).resolve(strict=False)
        try:
            if not candidate.is_file():
                continue
        except OSError:
            # Before Python 3.14, a folder that cannot be read raises.
            continue
        if home is not None and candidate.is_relative_to(home):
            fallbacks[name] = f"$HOME/{candidate.relative_to(home).as_posix()}"
        else:
            fallbacks[name] = str(candidate)
    return fallbacks


def editor_metadata(registry: dict[str, Any]) -> dict[str, Any]:
    """Return portable, versioned metadata for editor configuration generation."""

    schema_policy, policy, _ = _load_schema_policy()
    schemas = (
        {"json": [], "yaml": {}, "toml": {}}
        if policy is None
        else schema_policy._portable_lsp_schema_config(policy)
    )
    return {
        "version": 1,
        "capabilities": capabilities(registry),
        "configFallbacks": _config_fallbacks(registry),
        "schemas": schemas,
    }


def explain_items(
    registry: dict[str, Any], files: list[str], *, availability: bool = False
) -> list[dict[str, Any]]:
    """Return the public JSON payload used by `checkrun explain --json`."""

    lookup = None
    if availability:
        from availability import Lookup

        lookup = Lookup()

    def tools(steps: list[dict[str, Any]], *, include_phase: bool = False) -> list[dict[str, Any]]:
        """Project selected steps without changing the execution plan."""
        result = []
        for step in steps:
            tool = {"tool": step["tool"], "adapter": step["adapter"], "config": step.get("config")}
            if include_phase:
                tool["phase"] = step["phase"]
            if lookup is not None:
                tool["availability"] = lookup.adapter(step["tool"], step["adapter"])
            result.append(tool)
        return result

    items = []
    schema_context = _load_schema_policy(prepare_matches=True)
    planning_context = _PlanningContext()
    for file in files:
        item = _plan_file(
            registry,
            file,
            schema_context=schema_context,
            planning_context=planning_context,
        )
        fmt = item["format"]
        lint = item["lint"]
        items.append(
            {
                "path": item["path"],
                "exists": item["exists"],
                "filetype": item["filetype"],
                "format": {
                    "ignored": fmt["ignored"],
                    "ignore": fmt["ignore"],
                    "skipped": fmt["skipped"],
                    "tools": tools(fmt["steps"]),
                    "configDir": fmt["configDir"],
                },
                "lint": {
                    "ignored": lint["ignored"],
                    "ignore": lint["ignore"],
                    "phases": lint["phases"],
                    "skipped": lint["skipped"],
                    "tools": tools(
                        [step for step in lint["steps"] if step["phase"] in {"lint", "tool"}],
                        include_phase=True,
                    ),
                    "schemas": lint["schemas"],
                    "configDir": lint["configDir"],
                },
            }
        )
        if lookup is not None:
            items[-1]["lint"]["crossCuttingTools"] = tools(
                [step for step in lint["steps"] if step["phase"] in {"spell", "schema"}],
                include_phase=True,
            )
    return items


def _print_human(items: list[dict[str, Any]], *, availability: bool = False) -> None:
    for item in items:
        print(item["path"])
        print(f"  exists: {str(item['exists']).lower()}")
        print(f"  filetype: {item.get('filetype') or 'unknown'}")
        fmt = item["format"]
        if fmt["ignored"]:
            ignore = fmt["ignore"]
            print(f"  format: ignored by {ignore['source']} ({ignore['pattern']})")
        else:
            tools = ", ".join(tool["tool"] for tool in fmt["tools"]) or "none"
            print(f"  format: {tools}")
        lint = item["lint"]
        if lint["ignored"]:
            ignore = lint["ignore"]
            print(f"  lint: ignored by {ignore['source']} ({ignore['pattern']})")
        else:
            tools = ", ".join(tool["tool"] for tool in lint["tools"]) or "none"
            schema_names = (
                ", ".join(str(schema.get("name")) for schema in lint["schemas"]) or "none"
            )
            print(f"  lint tools: {tools}")
            print(f"  schemas: {schema_names}")
        if availability:
            from availability import describe

            for phase, tool_list in (
                ("format", fmt["tools"]),
                ("lint", lint["tools"] + lint["crossCuttingTools"]),
            ):
                for tool in tool_list:
                    print(
                        f"  {tool.get('phase', phase)} {tool['tool']}: "
                        f"{describe(tool['availability'])}"
                    )


def _shell_plan_items(
    registry: dict[str, Any], phase: str, files: list[str]
) -> list[list[list[str]]]:
    """Return structured per-input-file records for the shell protocol.

    One item per input file, in the same order as `files`. Each record is one
    executable plan step; an empty item means "no steps planned for this file"
    (ignored / unsupported / no matching selectors). Keeping this structured
    until the transport boundary lets the output-dir path compare plans without
    parsing its own serialized bytes.
    """

    schema_context = _load_schema_policy(prepare_matches=True)
    planning_context = _PlanningContext()
    schema_policy, _, _ = schema_context
    policy_path = schema_policy.policy_path() if phase == "lint" else None
    # Editors format a copy beside the file. The variable reaches this through
    # any program between.
    format_as = os.environ.get("CHECKRUN_FORMAT_AS") if phase == "format" else None
    planned_files = [
        _plan_file(
            registry,
            file,
            phase,
            schema_context=schema_context,
            planning_context=planning_context,
            format_as=format_as,
        )
        for file in files
    ]
    items: list[list[list[str]]] = []
    for item in planned_files:
        records: list[list[str]] = []
        phase_data = item[phase]
        if not phase_data["ignored"]:
            for step in phase_data["steps"]:
                if (
                    phase == "lint"
                    and step["adapter"] == "schema-lint"
                    and not phase_data["schemas"]
                    and policy_path is not None
                    and not _same_resolved_path(Path(item["path"]), policy_path)
                ):
                    continue
                config = step.get("config", {})
                records.append(
                    [
                        str(item["path"]),
                        str(item.get("filetype") or ""),
                        str(step["phase"]),
                        str(step["adapter"]),
                        str(config.get("source", "")),
                        str(config.get("path", "")),
                    ]
                )
        items.append(records)
    return items


def _encode_shell_plan(records: list[list[str]]) -> list[bytes]:
    """Encode structured records as the private NUL-delimited transport."""

    chunks: list[bytes] = []
    for fields in records:
        # NUL-delimited because paths may legally contain spaces, tabs, or
        # newlines. Shell callers read from a temp file rather than command
        # substitution since Bash variables cannot safely carry NUL bytes.
        for field in fields:
            chunks.append(field.encode("utf-8", "surrogateescape"))
            chunks.append(b"\0")
    return chunks


def _shell_plan_records(
    registry: dict[str, Any], phase: str, files: list[str]
) -> list[list[bytes]]:
    """Return per-input-file NUL-record blobs for the shell protocol."""

    return [_encode_shell_plan(records) for records in _shell_plan_items(registry, phase, files)]


def _print_shell_plan(registry: dict[str, Any], phase: str, files: list[str]) -> None:
    for blob in _shell_plan_records(registry, phase, files):
        for chunk in blob:
            sys.stdout.buffer.write(chunk)


def _missing_tools(
    registry: dict[str, Any], phase: str, files: list[str], plan_items: list[list[list[str]]]
) -> list[tuple[str, int]]:
    """Return each planned tool that is not on PATH, with its number of files.

    Adapters skip a missing tool without a word, so that hosts without it keep
    working. Naming it once per run is what tells an unchecked file from a clean
    one. A lint run names missing formatters too: hook callers drop the output
    of a format run, because every save would repeat it.
    """

    from availability import Lookup

    lookup = Lookup()
    labels: dict[str, str] = {}
    formatters: dict[str, list[str]] = {}
    for selector in registry["selectors"]:
        for step in (*selector.get("format", []), *selector.get("lint", [])):
            labels[step["adapter"]] = step["tool"]
        for filetype in selector["filetypes"]:
            adapters = [step["adapter"] for step in selector.get("format", [])]
            formatters.setdefault(filetype, []).extend(adapters)
    for steps in registry.get("crossCutting", {}).values():
        labels.update((step["adapter"], step["tool"]) for step in steps)

    # Look up only what these files need: this runs on every edit.
    known: dict[str, bool] = {}

    def is_missing(adapter: str) -> bool:
        if adapter not in known:
            report = lookup.adapter(labels.get(adapter, ""), adapter)
            known[adapter] = report["status"] == "unavailable"
        return known[adapter]

    planned = [record for records in plan_items for record in records]
    if phase == "lint":
        # Only a plan of the format phase knows its ignore rules.
        targets = [
            file
            for file, records in zip(files, plan_items, strict=True)
            if records and any(is_missing(name) for name in formatters.get(records[0][1], []))
        ]
        if targets:
            for records in _shell_plan_items(registry, "format", targets):
                planned.extend(records)

    paths: dict[str, set[str]] = {}
    for path, _filetype, _phase, adapter, _source, _config in planned:
        if is_missing(adapter):
            tool = labels[adapter].split(maxsplit=1)[0]
            paths.setdefault(tool, set()).add(path)
    return [(tool, len(found)) for tool, found in paths.items()]


def _write_shell_plan_dir(
    registry: dict[str, Any], phase: str, files: list[str], out_dir: Path
) -> None:
    """Write per-file plans into `out_dir` as `<index>.plan`.

    Files are numbered by input order so Bash callers know the mapping without
    a side manifest. Empty plans (no steps for that file) still produce a
    zero-byte `<index>.plan`; callers check `[ -s "$plan" ]` to short-circuit
    the dispatch loop the same way they do with the single-file protocol.

    `missing` lists planned tools that are not on PATH, one `tool<TAB>files`
    line each. It exists only when there are some.
    """

    out_dir.mkdir(parents=True, exist_ok=True)
    plan_items = _shell_plan_items(registry, phase, files)
    for index, records in enumerate(plan_items):
        target = out_dir / f"{index}.plan"
        with target.open("wb") as handle:
            for chunk in _encode_shell_plan(records):
                handle.write(chunk)

    # Advice only: whatever goes wrong here must not stop the run itself.
    try:
        missing = _missing_tools(registry, phase, files, plan_items)
    except Exception:
        missing = []
    if missing:
        lines = "".join(f"{tool}\t{count}\n" for tool, count in missing)
        (out_dir / "missing").write_text(lines)

    # Read-only lint may speculatively batch. Group every step across all
    # files by (adapter, config source, config path) in first-seen order, with
    # files in input order inside each group, so the shell can batch all typos
    # steps, all ruff steps, and so on in one backend invocation per group
    # while dispatching non-batchable groups per file. The grouping key omits
    # filetype and phase because the batch backends provably ignore both (see
    # _autolint_run_clean_batch_step); keep that contract if batching grows.
    # batch.count carries the total record count so the shell can refuse a
    # truncated or mismatched manifest instead of silently skipping steps.
    if phase == "lint" and len(plan_items) > 1:
        groups: dict[tuple[str, str, str], list[list[str]]] = {}
        for records in plan_items:
            for record in records:
                key = (record[3], record[4], record[5])
                groups.setdefault(key, []).append(record)
        if groups:
            total = 0
            with (out_dir / "batch.plan").open("wb") as handle:
                for grouped in groups.values():
                    for record in grouped:
                        for chunk in _encode_shell_plan([record]):
                            handle.write(chunk)
                        total += 1
            (out_dir / "batch.count").write_text(f"{total}\n")


def _read_files0(path_arg: str) -> list[str]:
    """Read one regular-file NUL manifest without losing filesystem bytes."""

    path = Path(path_arg)
    fd = -1
    try:
        # O_NONBLOCK makes a mistakenly supplied FIFO safe to inspect rather
        # than hanging a commit hook before fstat can reject its file type.
        fd = os.open(path, os.O_RDONLY | os.O_NONBLOCK)
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise RegistryError(f"--files0-from requires a regular file: {path}")
        with os.fdopen(fd, "rb") as handle:
            fd = -1
            payload = handle.read()
    except OSError as exc:
        raise RegistryError(f"cannot read --files0-from manifest {path}: {exc}") from exc
    finally:
        if fd >= 0:
            os.close(fd)

    if not payload:
        return []
    if not payload.endswith(b"\0"):
        raise RegistryError(f"--files0-from manifest must end with NUL: {path}")
    records = payload[:-1].split(b"\0")
    if any(not record for record in records):
        raise RegistryError(f"--files0-from manifest contains an empty path: {path}")
    # os.fsdecode uses the interpreter's filesystem encoding and surrogateescape,
    # matching argv decoding so raw non-UTF-8 names retain their original bytes.
    return [os.fsdecode(record) for record in records]


class _ShellPlanRequest(NamedTuple):
    """One validated request of the private shell transport."""

    phase: str
    output_dir: str | None
    files0_from: str | None
    files: list[str]


def _shell_plan_request(argv: list[str]) -> _ShellPlanRequest | None:
    """Read the exact argument shapes that Checkrun's own shell callers send.

    Every save in an editor and every edit hook plans one file, and importing
    and building argparse costs more there than the planning itself. Only the
    plain `--option value ... [-- FILE...]` form is read here. Everything else,
    including every invalid request, returns None so that argparse stays the
    one owner of abbreviations, `--option=value`, usage text and errors.
    """

    if argv[:1] != ["shell-plan"]:
        return None
    options: dict[str, str] = {}
    index = 1
    while index < len(argv) and argv[index] != "--":
        name = argv[index]
        if name not in _SHELL_PLAN_OPTIONS or name in options:
            return None
        # argparse decides whether a dashed word can be a value.
        if index + 1 == len(argv) or argv[index + 1].startswith("-"):
            return None
        options[name] = argv[index + 1]
        index += 2
    files = argv[index + 1 :]
    # Python versions disagree about a second `--`.
    if "--" in files:
        return None
    phase = options.get("--phase")
    files0_from = options.get("--files0-from")
    if phase not in _PLAN_PHASES or (files0_from is not None and files):
        return None
    return _ShellPlanRequest(phase, options.get("--output-dir"), files0_from, files)


def _run_shell_plan(request: _ShellPlanRequest) -> int:
    """Answer one shell transport request and return its exit code."""

    files = request.files if request.files0_from is None else _read_files0(request.files0_from)
    registry = load_registry()
    try:
        if request.output_dir:
            _write_shell_plan_dir(registry, request.phase, files, Path(request.output_dir))
        else:
            _print_shell_plan(registry, request.phase, files)
    except checkrun_paths.PathPolicyError as exc:
        # Direct autoformat/autolint callers historically use exit 1 for an
        # unusable HOME/XDG policy. Keep that shell-entrypoint contract while
        # public plan/explain commands retain structural exit 2 below.
        print(f"checkrun: {exc}", file=sys.stderr)
        return 1
    return 0


def _build_parser() -> argparse.ArgumentParser:
    """Return the parser for every command, public and private."""

    import argparse

    parser = argparse.ArgumentParser(description=__doc__)
    subparsers = parser.add_subparsers(dest="command", required=True)

    raw_parser = subparsers.add_parser("registry")
    raw_parser.add_argument("--json", action="store_true", help="emit registry JSON")

    cap_parser = subparsers.add_parser("capabilities")
    cap_parser.add_argument("--json", action="store_true", help="emit capabilities JSON")

    editor_parser = subparsers.add_parser("editor-metadata")
    editor_parser.add_argument("--json", action="store_true", help="emit editor metadata JSON")

    explain_parser = subparsers.add_parser("explain")
    explain_parser.add_argument("--json", action="store_true", help="emit JSON")
    explain_parser.add_argument(
        "--availability", action="store_true", help="report local executable availability"
    )
    explain_parser.add_argument("files", nargs="*")

    plan_parser = subparsers.add_parser("plan")
    plan_parser.add_argument("--json", action="store_true", help="emit JSON")
    plan_parser.add_argument("--phase", choices=sorted(_PLAN_PHASES))
    plan_parser.add_argument("files", nargs="*")

    # Private execution transport for Bash callers. `bin/checkrun` does not
    # expose this command; integrations should use the versioned JSON from
    # `checkrun plan --json`.
    shell_parser = subparsers.add_parser(
        "shell-plan",
        help="private shell transport for Checkrun entrypoints",
    )
    shell_parser.add_argument("--phase", choices=sorted(_PLAN_PHASES), required=True)
    # --output-dir batches multiple files into one Python invocation. The
    # planner writes `<index>.plan` per input file (input order) into the
    # directory; the single-stream stdout path stays unchanged so existing
    # single-file callers do not have to migrate.
    shell_parser.add_argument("--output-dir")
    shell_parser.add_argument(
        "--files0-from",
        action="append",
        metavar="FILE",
        help="read private NUL-delimited file input from FILE",
    )
    shell_parser.add_argument("files", nargs="*")
    return parser


def main(argv: list[str] | None = None) -> int:
    if argv is None:
        argv = sys.argv[1:]
    request = _shell_plan_request(argv)
    if request is not None:
        return _run_shell_plan(request)

    parser = _build_parser()
    args = parser.parse_args(argv)
    if args.command == "shell-plan":
        files0_from: list[str] = args.files0_from or []
        if len(files0_from) > 1:
            parser.error("shell-plan --files0-from may be provided only once")
        if files0_from and args.files:
            parser.error("shell-plan positional files are not allowed with --files0-from")
        return _run_shell_plan(
            _ShellPlanRequest(
                args.phase, args.output_dir, files0_from[0] if files0_from else None, args.files
            )
        )
    registry = load_registry()

    if args.command == "registry":
        if not args.json:
            parser.error("registry requires --json")
        print(json.dumps(registry, indent=2, sort_keys=True))
        return 0
    if args.command == "capabilities":
        if not args.json:
            parser.error("capabilities requires --json")
        print(json.dumps(capabilities(registry), indent=2, sort_keys=True))
        return 0
    if args.command == "editor-metadata":
        if not args.json:
            parser.error("editor-metadata requires --json")
        print(json.dumps(editor_metadata(registry), indent=2, sort_keys=True))
        return 0
    if args.command == "explain":
        if not args.files:
            parser.error("at least one file is required")
        items = explain_items(registry, args.files, availability=args.availability)
        if args.json:
            print(json.dumps(items, separators=(",", ":"), sort_keys=True))
        else:
            _print_human(items, availability=args.availability)
        return 0
    if args.command == "plan":
        if not args.json:
            parser.error("plan requires --json")
        print(
            json.dumps(
                plan(registry, args.files, args.phase), separators=(",", ":"), sort_keys=True
            )
        )
        return 0
    raise AssertionError(args.command)


def run() -> int:
    """Run the command line and turn expected failures into exit 2."""

    try:
        return main()
    except (RegistryError, checkrun_paths.PathPolicyError) as exc:
        print(f"checkrun registry: {exc}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    raise SystemExit(run())
