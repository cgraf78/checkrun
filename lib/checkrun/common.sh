# shellcheck shell=bash
# Shared helpers for autoformat/autolint dispatch.
#
# Kept minimal: the helpers must stay safe to source under `set -u`
# (the defaults used by both callers) and must not define any globals
# beyond the helper functions and the memo of `_checkrun_root_into`.
#
# The `_toml_*` helpers require `yq` on PATH. Callers enforce that
# before invoking any helper that can parse TOML; this file does not
# re-check at source time because that would run on every edit-hook
# fire even for no-op paths.

# Resolve an existing directory relative to the caller's current cwd.
# Callers use this once for fallback config roots so every later
# `--config` argument survives tools that `cd` before execution.
_abs_dir_into() {
  local output_name="$1" dir="$2" value
  [ -d "$dir" ] || return 1
  # An explicit relative path bypasses CDPATH lookup and the special cd -.
  [[ $dir == /* ]] || dir="./$dir"
  # The sentinel protects a directory name ending in newline from command
  # substitution trimming. `PWD` is already an absolute spelling after cd, so
  # a second `pwd` invocation is unnecessary and would add work per file.
  value=$(cd -- "$dir" && printf '%s_' "$PWD") || return 1
  value=${value%_}
  printf -v "$output_name" '%s' "$value"
}

_abs_dir() {
  local result
  _abs_dir_into result "$1" || return 1
  printf '%s\n' "$result"
}

# Resolve a path without requiring GNU `readlink -f` and without
# canonicalizing symlinks. These scripts treat the user-provided file
# path as the identity surfaced in diagnostics, so only the directory
# prefix is made cwd-independent.
_abs_path_into() {
  local output_name="$1" path="$2" dir base absdir value

  case "$path" in
    */*)
      dir="${path%/*}"
      base="${path##*/}"
      [ -n "$dir" ] || dir=/
      ;;
    *)
      dir=.
      base="$path"
      ;;
  esac

  _abs_dir_into absdir "$dir" || return 1
  if [ "$absdir" = "/" ]; then
    value=/$base
  else
    value=$absdir/$base
  fi
  printf -v "$output_name" '%s' "$value"
}

_abs_path() {
  local result
  _abs_path_into result "$1" || return 1
  printf '%s\n' "$result"
}

_checkrun_path_dir() {
  local output_name="$1" path="$2" value

  # Registry plan paths are normalized absolute file paths. This deliberately
  # avoids dirname's extra normalization rules for trailing or doubled slashes,
  # which cannot occur at this private dispatch boundary.
  case "$path" in
    */*)
      value=${path%/*}
      [ -n "$value" ] || value=/
      ;;
    *) value=. ;;
  esac
  printf -v "$output_name" '%s' "$value"
}

# Store in variable $1 the root of file $2: the nearest directory above it that
# holds a repository, or nothing without one. The planner has resolved links
# before. Builtins only: this runs for every edit.
_CHECKRUN_ROOT_DIR="" _CHECKRUN_ROOT=""
_checkrun_root_into() {
  local own above marker
  _checkrun_path_dir own "$2"
  if [ "$own" != "$_CHECKRUN_ROOT_DIR" ]; then
    _CHECKRUN_ROOT_DIR=$own _CHECKRUN_ROOT="" above=$own
    # Only an absolute path gets shorter until it is empty.
    while [[ "$own" == /* ]]; do
      for marker in .git .sl .hg .jj; do
        if [ -e "$above/$marker" ]; then
          _CHECKRUN_ROOT=${above:-/}
          break 2
        fi
      done
      [ -n "$above" ] || break
      above=${above%/*}
    done
  fi
  printf -v "$1" '%s' "$_CHECKRUN_ROOT"
}

# Run a tool in directory $1, or where we are if that is empty. All paths in the
# arguments must be absolute.
_checkrun_in() {
  local folder="$1" entry entries=""
  shift
  if [ -z "$folder" ] || [ "$folder" = "$PWD" ]; then
    "$@"
    return
  fi
  (
    # A relative PATH entry means a directory below the one that we leave.
    if [[ ":$PATH:" =~ :([^/:]|:) ]]; then
      while IFS= read -r -d : entry; do
        [[ "$entry" == /* ]] || entry=$PWD/$entry
        entries+=${entries:+:}$entry
      done <<<"$PATH:"
      PATH=$entries
    fi
    CDPATH='' cd -- "$folder" 2>/dev/null || :
    exec "$@"
  )
}

# Run a tool in the root of file $1. Some tools look for settings, modules or
# sourced files from where they start. Without this, the same file would have
# other results from an editor, an edit hook and a commit gate. Without a
# repository nothing tells where a project begins, so the caller decides.
_checkrun_in_root() {
  local root
  _checkrun_root_into root "$1"
  shift
  _checkrun_in "$root" "$@"
}

# Run Ruff with the other arguments in the root of file $1. With the shared
# config it keeps its cache where it starts, and fails when it cannot.
_checkrun_ruff() {
  local root start
  _checkrun_root_into root "$1"
  shift
  start=${root:-$PWD}
  if [ -z "${RUFF_CACHE_DIR:-}" ] &&
    { [ ! -w "$start" ] || { [ -e "$start/.ruff_cache" ] && [ ! -w "$start/.ruff_cache" ]; }; }; then
    set -- "$@" --no-cache
  fi
  _checkrun_in "$root" ruff "$@"
}

# Store in variable $1 where Biome starts for file $2 with config source $3: in
# the root of the file, or beside the project's config if that lies below the
# root, because Biome refuses such a one as a "nested root". The config is looked
# up again because the planner has resolved links, and a linked one counts where
# the link is.
_checkrun_biome_start_into() {
  local root folder name
  _checkrun_root_into root "$2"
  if [ "$3" != "fallback" ]; then
    # The names in the order of the registry.
    for name in biome.json biome.jsonc; do
      _checkrun_path_dir folder "$2"
      # Outside a repository the walk ends at the top.
      while [ -n "$folder" ] && [ "$folder" != "$root" ]; do
        if [ -f "$folder/$name" ]; then
          printf -v "$1" '%s' "$folder"
          return
        fi
        folder=${folder%/*}
      done
      [ ! -f "$folder/$name" ] || break
    done
  fi
  printf -v "$1" '%s' "$root"
}

_checkrun_resolve_config_dir() {
  local destination="$1" python value
  python=$(_checkrun_python 'import sys') || {
    printf 'checkrun: python3 is required to resolve the config directory\n' >&2
    return 127
  }
  # Append a non-newline sentinel inside the substitution, then remove only
  # that byte. Ordinary command substitution would discard trailing newline
  # bytes from an otherwise-valid explicit override or XDG base path.
  value=$(
    "$python" "$CHECKRUN_LIB_DIR/checkrun_paths.py" config || exit
    printf x
  ) || return
  value="${value%x}"
  printf -v "$destination" '%s' "$value"
}

_checkrun_config_dir() {
  local resolved
  _checkrun_resolve_config_dir resolved || return
  printf '%s\n' "$resolved"
}

_checkrun_python_usable() {
  local python="$1" probe="${2:-import tomllib}"

  # Callers choose the import probe that matches their dependency floor. The
  # registry needs stdlib `tomllib`, while maintenance helpers that only use
  # older stdlib modules should not reject otherwise-good Python 3 installs.
  [ -x "$python" ] || return 1
  "$python" -c "$probe" >/dev/null 2>&1
}

_checkrun_python_candidates() {
  local candidate duplicate emitted resolved
  local -a candidates=("") emitted_candidates=("")

  # Hooks and tests often constrain PATH to prove missing formatter/linter
  # behavior. Python entry points still need an interpreter in those
  # environments, so do not rely solely on `/usr/bin/env python3` from script
  # shebangs.
  if [ -n "${CHECKRUN_PYTHON:-}" ] && [ -x "$CHECKRUN_PYTHON" ]; then
    candidates+=("$CHECKRUN_PYTHON")
  fi

  for candidate in python3 /usr/bin/python3 /opt/homebrew/bin/python3 /usr/local/bin/python3; do
    case "$candidate" in
      */*)
        [ -x "$candidate" ] || continue
        candidates+=("$candidate")
        ;;
      *)
        if command -v "$candidate" >/dev/null 2>&1; then
          resolved=$(command -v "$candidate")
          [ -x "$resolved" ] || continue
          candidates+=("$resolved")
        fi
        ;;
    esac
  done

  for candidate in "${candidates[@]}"; do
    [ -n "$candidate" ] || continue
    duplicate=0
    for emitted in "${emitted_candidates[@]}"; do
      if [ "$candidate" = "$emitted" ]; then
        duplicate=1
        break
      fi
    done
    [ "$duplicate" -eq 0 ] || continue
    printf '%s\n' "$candidate"
    emitted_candidates+=("$candidate")
  done
}

_checkrun_python() {
  local python probe="${1:-import tomllib}"

  while IFS= read -r python; do
    _checkrun_python_usable "$python" "$probe" || continue
    printf '%s\n' "$python"
    return 0
  done < <(_checkrun_python_candidates)

  return 1
}

# Run registry-backed commands while testing tomllib and executing the command
# in the same interpreter process. A side-channel marker separates
# interpreter startup failures from registry exits without reserving an exit
# code that the registry itself may return.
_checkrun_registry_exec() {
  local python rc ready

  while IFS= read -r -u 9 python; do
    # Isolate unusable candidates from caller streams. The bootstrap restores
    # all three standard descriptors after imports succeed, then publishes READY.
    {
      ready=$("$python" -c '
import sys

ready_fd = int(sys.argv.pop(1))
stdin_fd = int(sys.argv.pop(1))
stdout_fd = int(sys.argv.pop(1))
stderr_fd = int(sys.argv.pop(1))
script_dir = sys.argv.pop(1)
script = sys.argv.pop(1)
sys.path[0] = script_dir

import os

try:
    import tomllib  # noqa: F401
except ImportError:
    raise SystemExit(1)

try:
    os.dup2(stdin_fd, 0)
    os.dup2(stdout_fd, 1)
    os.dup2(stderr_fd, 2)
    os.close(stdin_fd)
    os.close(stdout_fd)
    os.close(stderr_fd)
    os.write(ready_fd, b"READY\n")
    os.close(ready_fd)
except OSError:
    raise SystemExit(1)

# Import the registry instead of running it as a script: Python keeps compiled
# bytecode only for imported modules, and compiling it again on every edit
# costs more than planning one file. script_dir comes first on sys.path.
sys.argv[0] = script
import registry

raise SystemExit(registry.run())
' 3 6 4 5 "$CHECKRUN_LIB_DIR" "$CHECKRUN_LIB_DIR/registry.py" "$@" 3>&1 9<&- </dev/null >/dev/null 2>/dev/null)
      rc=$?
    } 6<&0 4>&1 5>&2
    [ "$ready" = READY ] && return "$rc"
  done 9< <(_checkrun_python_candidates)

  echo "checkrun: python3 with tomllib is required for registry planning" >&2
  return 127
}

_checkrun_registry() {
  # Edit hooks use the same bootstrap as public plan commands so interpreter
  # compatibility probing and registry execution share one Python process.
  _checkrun_registry_exec "$@"
}

_checkrun_tempfile() {
  local tmp i

  if command -v mktemp >/dev/null 2>&1; then
    mktemp "${TMPDIR:-/tmp}/checkrun-plan.XXXXXX"
    return $?
  fi

  # Some tests and hook launchers deliberately constrain PATH to only the tool
  # being exercised. Registry execution still needs a scratch file so callers
  # can capture Python's exit status before reading the NUL-delimited plan. Use
  # Bash's noclobber mode as a mktemp fallback instead of making minimal PATHs
  # fail only because the temp-file helper is missing.
  for i in {1..20}; do
    tmp="${TMPDIR:-/tmp}/checkrun-plan.$$.$RANDOM.$i"
    if (
      set -C
      : >"$tmp"
    ) 2>/dev/null; then
      printf '%s\n' "$tmp"
      return 0
    fi
  done

  return 1
}

# Name the planned tools that were not found, in one line. $1 is a plan
# directory. Their files were not checked, which looks like a clean result
# otherwise. It never changes the result: some hosts lack a tool on purpose.
_checkrun_report_missing() {
  local tool count names=""
  [ -s "$1/missing" ] || return 0
  while IFS=$'\t' read -r tool count; do
    if [ "$count" -eq 1 ]; then count="1 file"; else count="$count files"; fi
    names="$names${names:+, }$tool ($count)"
  done <"$1/missing"
  printf 'checkrun: not found, so not run: %s\n' "$names"
}

_checkrun_remove() {
  # Cleanup should never become user-visible lint noise. Minimal PATH tests may
  # omit `rm` on purpose, and a stale private temp file is less harmful than
  # printing an infrastructure error after a deliberately skipped lint plan.
  if command -v rm >/dev/null 2>&1; then
    rm -f "$@"
  fi
}

# Walk up from the file's directory looking for a config file and print its
# absolute path on success. `$root` is an inclusive stop point: configs at
# `$root/$name` still count. Tracks `prev` so the loop terminates even when
# `dir` is relative (e.g. "."), where dirname would otherwise never shrink
# toward root. The absolute output is intentional: some callers run the tool
# from a different cwd after resolving the config.
_find_config() {
  local dir="$1" name="$2" root="${3:-/}" prev=""
  while [ "$dir" != "$prev" ]; do
    if [ -f "$dir/$name" ]; then
      _abs_path "$dir/$name"
      return 0
    fi
    [ "$dir" = "$root" ] && break
    prev="$dir"
    dir=$(dirname "$dir")
  done
  return 1
}

_find_cargo_edition() {
  local dir="$1" manifest edition workspace_edition prev=""

  # Walk from the formatted file's directory toward the filesystem root and
  # return the first Cargo edition that can be trusted. This intentionally
  # mirrors how a source file belongs to the nearest crate/workspace instead of
  # relying on the editor or shell cwd, which can point at a parent project or a
  # long-lived agent's unrelated working directory.
  while [ "$dir" != "$prev" ]; do
    manifest="$dir/Cargo.toml"
    if [ -f "$manifest" ]; then
      # Rust edition is language context, not formatter style. The global
      # rustfmt fallback config should own width/indent policy, while Cargo owns
      # the parser/edition choice so direct rustfmt matches `cargo fmt`.
      edition=$(yq -p toml -r '.package.edition // ""' "$manifest" 2>/dev/null) || edition=""
      case "$edition" in
        2015 | 2018 | 2021 | 2024)
          printf '%s\n' "$edition"
          return 0
          ;;
      esac
      # Workspace-inherited editions are common in multi-crate repos. If a
      # member manifest says `edition.workspace = true`, keep walking upward
      # until the workspace root exposes `[workspace.package].edition`.
      if [ "$edition" = "workspace" ] ||
        [ "$(yq -p toml -r '.package.edition.workspace // ""' "$manifest" 2>/dev/null)" = "true" ]; then
        workspace_edition=$(
          yq -p toml -r '.workspace.package.edition // ""' "$manifest" 2>/dev/null
        ) || workspace_edition=""
        case "$workspace_edition" in
          2015 | 2018 | 2021 | 2024)
            printf '%s\n' "$workspace_edition"
            return 0
            ;;
        esac
      fi
    fi

    # Missing/unsupported edition is not fatal: rustfmt can still run with its
    # own default edition, and autoformat should not block non-standard or
    # partial Cargo manifests just because we could not infer this extra context.
    [ "$dir" = "/" ] && break
    prev="$dir"
    dir=$(dirname "$dir")
  done
  return 1
}

# Classify an extensionless file by dotfile-name or shebang. Prints one
# of: zsh | bash | skip | unknown. Callers decide what to do with each.
# `.profile` and direnv files are classified as bash because shfmt has
# no POSIX default mode that differs meaningfully, and direnv evaluates
# `.envrc` with bash.
_classify_shell() {
  local file="$1" base first
  base="${file##*/}"

  case "$base" in
    .zshenv | .zshrc | .zprofile | .zlogin | .zlogout)
      printf 'zsh\n'
      return 0
      ;;
    .bashrc | .bash_profile | .profile | .envrc | envrc | envrc-*)
      printf 'bash\n'
      return 0
      ;;
    Makefile | Dockerfile)
      printf 'skip\n'
      return 0
      ;;
  esac

  # Skip binary files before reading — otherwise `head -n1` on a
  # binary (e.g. `.gif` that fell through to the extensionless path)
  # leaks null bytes through command substitution, and bash warns.
  # `grep -I` returns non-zero when $file is detected as binary.
  if ! grep -Iq '' "$file" 2>/dev/null; then
    printf 'unknown\n'
    return 0
  fi

  first=$(head -n1 "$file" 2>/dev/null) || true
  if printf '%s\n' "$first" | grep -qE '^#!.*\bzsh\b'; then
    printf 'zsh\n'
  elif printf '%s\n' "$first" | grep -qE '^#!.*\b(bash|sh)\b'; then
    printf 'bash\n'
  else
    printf 'unknown\n'
  fi
}

# Read multiple keys from a TOML file in a single `yq` invocation.
# Prints one line per requested key, in order; missing/null keys print
# as an empty line so callers can parse with sequential `read` calls.
# Collapsing N lookups into 1 subprocess matters for hook latency.
_toml_read_keys() {
  local file="$1"
  shift
  local expr="" k
  for k in "$@"; do
    [ -n "$expr" ] && expr="$expr, "
    expr="$expr.$k // \"\""
  done
  yq -p toml "$expr" "$file" 2>/dev/null
}

# Check whether a file is listed in an ignore file. Returns 0 (ignored) if any
# non-blank non-comment line is a bash glob pattern that matches the file path.
# Returns 1 otherwise, including when the ignore file doesn't exist.
#
# Pattern semantics: plain bash globs — `*`, `?`, `[...]` — matched
# against the absolute file path. No `**`, no negations, no
# gitignore-style directory anchoring. Basename-only ignores should
# use a leading directory glob, e.g. `*/generated.py`.
_ignored() {
  local file="$1" ignorefile="$2" pattern
  [ -f "$ignorefile" ] || return 1
  while IFS= read -r pattern || [ -n "$pattern" ]; do
    case "$pattern" in
      '' | \#*) continue ;;
    esac
    # shellcheck disable=SC2053  # pattern is intentionally unquoted for glob
    [[ "$file" == $pattern ]] && return 0
  done <"$ignorefile"
  return 1
}

# Phase-specific ignore files let policy say "do not format", "do not
# spellcheck", or "do not run the language/backend linter" without accidentally
# suppressing schema validation. The legacy `ignore` file remains an all-phase
# skip for compatibility with existing installs and test fixtures.
_ignored_for() {
  local phase="$1" file="$2" config_dir="$3" phase_file

  _ignored "$file" "$config_dir/ignore" && return 0

  case "$phase" in
    format) phase_file="format-ignore" ;;
    lint) phase_file="lint-ignore" ;;
    spell) phase_file="spell-ignore" ;;
    schema) phase_file="schema-ignore" ;;
    tool) phase_file="tool-ignore" ;;
    *) phase_file="$phase-ignore" ;;
  esac

  _ignored "$file" "$config_dir/$phase_file"
}
