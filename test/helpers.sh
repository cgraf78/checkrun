#!/usr/bin/env bash
# helpers.sh — shared test framework for checkrun tests.
#
# Source this file from test scripts to get assertion helpers,
# temp directory management, and a summary reporter.
#
# Usage:
#   . "./test/helpers.sh"
#   _assert_eq "description" "expected" "actual"
#   ...
#   _test_summary  # prints results, exits 0 or 1

# Bash sources BASH_ENV before it runs a non-interactive script, so a suite
# run directly, rather than through test/checkrun-test, starts with the
# developer's startup file already applied to this very shell: options such
# as noclobber or errexit, traps and functions would then shape every
# assertion. Unsetting BASH_ENV protects only child shells, so restart the
# suite once without it. Variables that file exported still reach the suite;
# run `env -u BASH_ENV` to rule those out too. ENV matters only in POSIX mode,
# but child `sh` fixtures read it, so drop it as well.
if [[ -n "${BASH_ENV:-}" ]]; then
  unset BASH_ENV ENV
  if [[ -f "$0" ]]; then
    [[ "$-" != *x* ]] || exec "$BASH" -x "$0" "$@"
    exec "$BASH" "$0" "$@"
  fi
fi
unset ENV

# A suite can start inside a Git hook. Repository selectors also override
# git -C, and injected config can override a fixture's hooks or init setup.
# Cases that exercise these settings set them explicitly after setup.
unset GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR GIT_DIR GIT_GRAFT_FILE
unset GIT_IMPLICIT_WORK_TREE GIT_INDEX_FILE GIT_NAMESPACE GIT_OBJECT_DIRECTORY
unset GIT_NO_REPLACE_OBJECTS GIT_PREFIX GIT_REPLACE_REF_BASE GIT_SHALLOW_FILE GIT_WORK_TREE
unset GIT_CONFIG GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS GIT_CONFIG_SYSTEM GIT_TEMPLATE_DIR
# Keep the caller's config files out of Git commands too. Fixtures that need
# a writable global config can still opt in through _mock_home.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

PASS=0
FAIL=0
SKIP=0
CLEANUP_DIRS=()

# Mark every suite, including suites run directly, so code that can reach
# outside the mock HOME can avoid touching the real host during WSL tests.
export REPO_TEST=1

# The repo test runner may set TEST_STYLE=1 for child suites when styled output is
# appropriate. Individual suites keep exporting NO_COLOR for deterministic tool
# output, so this opt-in is separate from NO_COLOR and only affects our harness
# status lines.
_TEST_PRETTY=false
[[ "${TEST_STYLE:-0}" = 1 ]] && _TEST_PRETTY=true

_test_style() {
  local color="$1"
  shift
  if $_TEST_PRETTY; then
    local sgr
    case "$color" in
      green) sgr='38;2;63;185;80' ;;
      red) sgr='38;2;248;81;73' ;;
      yellow) sgr='38;2;210;153;34' ;;
      dim) sgr='38;2;139;148;158' ;;
      bold) sgr='1' ;;
      *) sgr='0' ;;
    esac
    printf '\033[%sm%s\033[0m\n' "$sgr" "$*"
  else
    echo "$*"
  fi
}

# ---------------------------------------------------------------------------
# Assertions
# ---------------------------------------------------------------------------

_pass() {
  PASS=$((PASS + 1))
  if $_TEST_PRETTY; then
    _test_style green "  ✓ $1"
  else
    echo "  PASS: $1"
  fi
}
# Record a case the host cannot exercise. It counts toward neither total, so
# a skipped assertion can never read as a pass.
_skip() {
  SKIP=$((SKIP + 1))
  if $_TEST_PRETTY; then
    _test_style yellow "  - $1"
  else
    echo "  SKIP: $1"
  fi
}
_fail() {
  FAIL=$((FAIL + 1))
  if $_TEST_PRETTY; then
    _test_style red "  ✗ $1" >&2
  else
    echo "  FAIL: $1" >&2
  fi
}

_assert_eq() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" == "$actual" ]]; then
    _pass "$desc"
  else
    _fail "$desc (expected '$expected', got '$actual')"
  fi
}

_assert_contains() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$actual" == *"$expected"* ]]; then
    _pass "$desc"
  else
    _fail "$desc (expected to contain '$expected', got '$actual')"
  fi
}

_canonical_test_path() {
  local path="$1" dir base absdir

  # macOS temp paths can be reported through either `/var/...` or the
  # canonical `/private/var/...` spelling depending on whether a shell helper,
  # Python pathlib, or the invoked tool touched the path. Tests care that the
  # same file was routed, not which spelling an OS layer chose.
  if [[ -d "$path" ]]; then
    (cd "$path" && pwd -P)
    return
  fi

  case "$path" in
    */*)
      dir="${path%/*}"
      base="${path##*/}"
      [[ -n "$dir" ]] || dir=/
      ;;
    *)
      dir=.
      base="$path"
      ;;
  esac

  absdir=$(cd "$dir" && pwd -P) || return 1
  if [[ "$absdir" == "/" ]]; then
    printf '/%s\n' "$base"
  else
    printf '%s/%s\n' "$absdir" "$base"
  fi
}

_assert_contains_path_arg() {
  local desc="$1" prefix="$2" path="$3" actual="$4"
  local expected canonical

  expected="${prefix}${path}"
  canonical="${prefix}$(_canonical_test_path "$path")"

  if [[ "$actual" == *"$expected"* || "$actual" == *"$canonical"* ]]; then
    _pass "$desc"
  else
    _fail "$desc (expected to contain '$expected' or '$canonical', got '$actual')"
  fi
}

_assert_contains_path_arg_suffix() {
  local desc="$1" prefix="$2" path="$3" suffix="$4" actual="$5"
  local expected canonical

  expected="${prefix}${path}${suffix}"
  canonical="${prefix}$(_canonical_test_path "$path")${suffix}"

  if [[ "$actual" == *"$expected"* || "$actual" == *"$canonical"* ]]; then
    _pass "$desc"
  else
    _fail "$desc (expected to contain '$expected' or '$canonical', got '$actual')"
  fi
}

_assert_not_contains_path_arg() {
  local desc="$1" prefix="$2" path="$3" actual="$4"
  local unexpected canonical

  unexpected="${prefix}${path}"
  canonical="${prefix}$(_canonical_test_path "$path")"

  if [[ "$actual" != *"$unexpected"* && "$actual" != *"$canonical"* ]]; then
    _pass "$desc"
  else
    _fail "$desc (should not contain '$unexpected' or '$canonical')"
  fi
}

_assert_not_contains() {
  local desc="$1" unexpected="$2" actual="$3"
  if [[ "$actual" != *"$unexpected"* ]]; then
    _pass "$desc"
  else
    _fail "$desc (should not contain '$unexpected')"
  fi
}

_assert_colon_list_values_aligned() {
  local desc="$1" content="$2" marker="$3"
  local in_list=0 expected_col="" row_count=0
  local line label after_colon spaces col

  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" == "$marker" ]]; then
      in_list=1
      continue
    fi

    [[ "$in_list" -eq 1 ]] || continue
    [[ -n "$line" ]] || break

    if [[ "$line" != "  "*:* ]]; then
      _fail "$desc (unexpected list row '$line')"
      return
    fi

    label=${line%%:*}
    after_colon=${line#*:}
    spaces=${after_colon%%[! ]*}

    if [[ -z "$spaces" || "$spaces" == "$after_colon" ]]; then
      _fail "$desc (missing list spacing after '$label:')"
      return
    fi

    col=$((${#label} + 1 + ${#spaces}))
    if [[ -z "$expected_col" ]]; then
      expected_col=$col
    elif [[ "$col" -ne "$expected_col" ]]; then
      _fail "$desc (list starts at column $col, expected $expected_col: '$line')"
      return
    fi

    row_count=$((row_count + 1))
  done <<<"$content"

  if [[ "$row_count" -eq 0 ]]; then
    _fail "$desc (no rows found after '$marker')"
  else
    _pass "$desc"
  fi
}

_assert_exit() {
  local desc="$1" expected="$2" actual="$3"
  if [[ "$expected" -eq "$actual" ]]; then
    _pass "$desc"
  else
    _fail "$desc (expected exit $expected, got $actual)"
  fi
}

_assert_file_exists() {
  local desc="$1" path="$2"
  if [[ -f "$path" ]]; then
    _pass "$desc"
  else
    _fail "$desc (file not found: $path)"
  fi
}

_assert_file_missing() {
  local desc="$1" path="$2"
  if [[ ! -f "$path" ]]; then
    _pass "$desc"
  else
    _fail "$desc (file should not exist: $path)"
  fi
}

_assert_file_content() {
  local desc="$1" expected="$2" path="$3"
  if [[ -f "$path" ]]; then
    local actual
    actual=$(cat "$path")
    if [[ "$actual" == "$expected" ]]; then
      _pass "$desc"
    else
      _fail "$desc (expected content '$expected', got '$actual')"
    fi
  else
    _fail "$desc (file not found: $path)"
  fi
}

# ---------------------------------------------------------------------------
# Temp directory management
# ---------------------------------------------------------------------------

# Fixture commands only shadow host tools when their directory is one PATH entry.
if [[ ${TMPDIR:-} == *:* ]]; then
  printf '%s\n' 'test fixtures: TMPDIR must not contain a colon' >&2
  exit 1
fi

_TEST_TMP_ROOT=$(mktemp -d) || {
  echo "failed to create test temp root" >&2
  exit 1
}
if [[ -z "$_TEST_TMP_ROOT" || ! -d "$_TEST_TMP_ROOT" ]]; then
  echo "mktemp returned invalid test temp root: $_TEST_TMP_ROOT" >&2
  exit 1
fi
CLEANUP_DIRS+=("$_TEST_TMP_ROOT")

# clean-env.sh leaves a HOME below which nothing can exist, and uv and mise fail
# there. Suites that need more than an empty one call _mock_home.
if [[ $HOME == /dev/null/* ]]; then
  export HOME=$_TEST_TMP_ROOT/home
  mkdir "$HOME" || exit 1
fi
# Schema checks take their Python modules from uv. With the cache that is already
# there, they start without a download. Always name one: without HOME, which some
# cases take away, uv asks the account for its home.
if [[ -z ${UV_CACHE_DIR:-} ]]; then
  UV_CACHE_DIR=$_TEST_TMP_ROOT/uv-cache
  [[ ! -d ${TEST_HOST_HOME:-/nonexistent}/.cache/uv ]] || UV_CACHE_DIR=$TEST_HOST_HOME/.cache/uv
fi
export UV_CACHE_DIR
# `nvim` on PATH can be a launcher that needs the home of whoever runs this, which
# no test has. Prefer the editor that it starts.
if [[ -x ${TEST_HOST_HOME:-/nonexistent}/.local/share/neovim/neovim/bin/nvim ]]; then
  PATH=$TEST_HOST_HOME/.local/share/neovim/neovim/bin:$PATH
fi

_tmpdir() {
  local d
  d=$(mktemp -d "$_TEST_TMP_ROOT/tmp.XXXXXX") || {
    echo "failed to create test temp directory" >&2
    exit 1
  }
  if [[ -z "$d" || "$d" != "$_TEST_TMP_ROOT"/* || ! -d "$d" ]]; then
    echo "mktemp returned invalid test temp directory: $d" >&2
    exit 1
  fi
  echo "$d"
}

_checkrun_default_config_dir() {
  local dir
  dir=$(_tmpdir)

  # These fixtures model checkrun's fallback contract without depending on a
  # developer's real host config when CI runs with HOME set to the checkout.
  cat >"$dir/shfmt.toml" <<'EOF'
indent = 2
switch_case_indent = true
EOF
  cat >"$dir/clang-format" <<'EOF'
---
AllowShortBlocksOnASingleLine: Never
AllowShortFunctionsOnASingleLine: Empty
IndentWidth: 2
PointerAlignment: Left
UseTab: Never
...
EOF
  cat >"$dir/ruff.toml" <<'EOF'
indent-width = 4
line-length = 100

[lint]
select = ["E", "F", "I", "UP", "B"]
EOF
  cat >"$dir/stylua.toml" <<'EOF'
indent_type = "Spaces"
indent_width = 2
column_width = 100
EOF
  cat >"$dir/rustfmt.toml" <<'EOF'
max_width = 100
tab_spaces = 4
hard_tabs = false
EOF
  cat >"$dir/taplo.toml" <<'EOF'
[formatting]
align_entries = false
indent_string = "  "
reorder_keys = false
trailing_newline = true
EOF
  cat >"$dir/biome.json" <<'EOF'
{
  "formatter": {
    "enabled": true,
    "indentStyle": "space",
    "indentWidth": 2,
    "lineWidth": 100,
    "lineEnding": "lf"
  },
  "javascript": {
    "formatter": {
      "quoteStyle": "double"
    }
  },
  "linter": {
    "enabled": true,
    "rules": {
      "recommended": true
    }
  }
}
EOF
  cat >"$dir/shellcheckrc" <<'EOF'
disable=SC1091
EOF
  cat >"$dir/selene.toml" <<'EOF'
[rules]
unused_variable = "warn"
bad_string_escape = "allow"
EOF
  cat >"$dir/rumdl.toml" <<'EOF'
[global]
disable = ["MD013", "MD033", "MD038", "MD042"]
EOF
  cat >"$dir/hadolint.yaml" <<'EOF'
{}
EOF
  cat >"$dir/checkmake.ini" <<'EOF'
[minphony]
disabled = true
EOF
  cat >"$dir/typos.toml" <<'EOF'
[default]
extend-ignore-re = []
EOF

  printf '%s\n' "$dir"
}

_cleanup() {
  for d in "${CLEANUP_DIRS[@]+"${CLEANUP_DIRS[@]}"}"; do
    rm -rf "$d"
  done
}
trap _cleanup EXIT

# ---------------------------------------------------------------------------
# Common test setup
# ---------------------------------------------------------------------------

# Pin Checkrun's user config to an empty invocation-owned directory. Without
# this, any suite that runs a public command without its own override reads
# the developer's live ~/.config/checkrun (ignore lists, tool fallbacks,
# associations.json), so local results depend on dotfiles state that CI
# runners never have. Caller overrides are dropped so an exported value from the
# developer's shell cannot leak in either. Suites that exercise HOME/XDG
# resolution itself opt out per command with CHECKRUN_CONFIG_DIR=''.
# _tmpdir's exit only leaves the substitution subshell; an empty value would
# silently fall back to the live config, so fail the suite here instead.
CHECKRUN_CONFIG_DIR=$(_tmpdir) || exit 1
export CHECKRUN_CONFIG_DIR
# Drop the other behavior knobs a developer's shell may export, too. An
# exported CHECKRUN_REGISTRY points every planner at a different registry, and
# CHECKRUN_AUTOLINT_REPORT makes each autolint run truncate the developer's
# report file, and an exported CHECKRUN_SCHEMA_POLICY_REQUIRED (a host that
# ships a policy sets it) fails every fixture that runs without one. Suites
# that test a knob set it per command. CHECKRUN_PYTHON is kept: like PATH, it
# only selects an interpreter the host may need.
unset CHECKRUN_SCHEMA_ASSOCIATIONS CHECKRUN_REGISTRY CHECKRUN_AUTOLINT_JOBS \
  CHECKRUN_FORMAT_AS \
  CHECKRUN_AUTOLINT_REPORT CHECKRUN_SCHEMA_LINT \
  CHECKRUN_SCHEMA_LINT_UV_BOOTSTRAP CHECKRUN_SCHEMA_POLICY_REQUIRED \
  CHECKRUN_SCHEMA_LINT_UV_FETCH_TIMEOUT_SECONDS

# Create a mock HOME, saving the original. Sets TEST_HOME, REAL_HOME, HOME.
_mock_home() {
  # shellcheck disable=SC2034  # REAL_HOME is used by callers
  REAL_HOME="$HOME"
  TEST_HOME=$(_tmpdir)
  export HOME="$TEST_HOME"
  # Isolate tests from the real global git config (e.g. core.fsmonitor
  # would spawn daemons watching temp work-trees and hang).  Use an
  # empty file, not /dev/null, so git config --global writes succeed.
  export GIT_CONFIG_GLOBAL="$TEST_HOME/.gitconfig-test"
  touch "$GIT_CONFIG_GLOBAL"
}

# Create a temp bin directory for mock commands. Returns the path.
# IMPORTANT: callers must also run `export PATH="$dir:$PATH"` since
# $() runs in a subshell and the export here won't affect the caller.
_mock_bin() {
  local d
  d=$(_tmpdir)
  echo "$d"
}

_mock_checkrun_infra_bin() {
  local d tool found

  d=$(_mock_bin)
  for tool in bash dirname mktemp python3 rm yq; do
    found=$(command -v "$tool") || {
      echo "required test infrastructure tool not found: $tool" >&2
      exit 1
    }
    ln -s "$found" "$d/$tool"
  done
  echo "$d"
}

# ---------------------------------------------------------------------------
# Portable timeout wrapper — `timeout` is GNU coreutils and is absent on
# macOS by default. Falls back to `gtimeout` (installed by `brew install
# coreutils`), then Python's portable subprocess timeout. Never run an
# explicitly bounded test without a working timeout backend.
# ---------------------------------------------------------------------------

_with_timeout() {
  local secs="$1"
  shift
  if command -v timeout &>/dev/null; then
    timeout "$secs" "$@"
  elif command -v gtimeout &>/dev/null; then
    gtimeout "$secs" "$@"
  elif command -v python3 &>/dev/null; then
    python3 -c '
import errno
import os
import signal
import subprocess
import sys
import time


libc_waitid = None


def leader_exited():
    """Observe completion without releasing the PID that reserves the group."""
    required = ("waitid", "P_PID", "WEXITED", "WNOHANG", "WNOWAIT")
    if all(hasattr(os, name) for name in required):
        try:
            result = os.waitid(
                os.P_PID, process.pid, os.WEXITED | os.WNOHANG | os.WNOWAIT
            )
        except InterruptedError:
            return False
        observed = result.si_pid if result is not None else 0
    elif sys.platform == "darwin":
        # Stock macOS Python omits waitid. Darwin libc exposes the same operation.
        # Darwin siginfo_t is 128 bytes with si_pid at byte 12, and wait.h defines
        # P_PID=1, WEXITED=4, WNOHANG=1, WNOWAIT=32.
        import ctypes

        global libc_waitid
        if libc_waitid is None:
            libc_waitid = ctypes.CDLL(None, use_errno=True).waitid
            libc_waitid.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p, ctypes.c_int]
            libc_waitid.restype = ctypes.c_int
        info = (ctypes.c_uint64 * 16)()
        if libc_waitid(1, process.pid, info, 4 | 1 | 32) != 0:
            error = ctypes.get_errno()
            if error == errno.EINTR:
                return False
            raise OSError(error, os.strerror(error))
        observed = ctypes.c_int32.from_buffer(info, 12).value
    else:
        raise RuntimeError("non-reaping waitid is required for the Python timeout")
    if observed not in (0, process.pid):
        raise RuntimeError("waitid returned a different child")
    return observed == process.pid


def kill_group(signum):
    try:
        os.killpg(process.pid, signum)
    except ProcessLookupError:
        pass


def group_has_live_members():
    """Check the exact group while its unreaped leader still reserves its ID."""
    result = subprocess.run(
        ["/bin/ps", "-axo", "pgid=,stat="],
        check=True,
        capture_output=True,
        text=True,
        timeout=2,
    )
    for row in result.stdout.splitlines():
        group, status = row.split()
        if int(group) == process.pid and not status.startswith("Z"):
            return True
    return False


def cleanup(signum):
    try:
        try:
            kill_group(signum)
        except PermissionError:
            # Darwin may report EPERM during exit before the group is waitable.
            # Keep ownership through final escalation before judging that race.
            if sys.platform != "darwin":
                raise
        time.sleep(0.2)
        try:
            kill_group(signal.SIGKILL)
        except PermissionError:
            if sys.platform != "darwin" or group_has_live_members():
                raise
        process.wait(timeout=1)
    except (OSError, ValueError, subprocess.SubprocessError):
        try:
            process.kill()
            process.wait(timeout=0.2)
        except (OSError, subprocess.TimeoutExpired):
            pass
        print("test: cannot terminate timed command process group", file=sys.stderr)
        raise SystemExit(125)


def quiesce_signals():
    signal.pthread_sigmask(signal.SIG_BLOCK, handled_signals)
    for handled in handled_signals:
        signal.signal(handled, signal.SIG_IGN)


def forward(signum, _frame):
    global interrupted_signum
    if interrupted_signum is None:
        interrupted_signum = signum

seconds = float(sys.argv[1])
handled_signals = (signal.SIGHUP, signal.SIGINT, signal.SIGQUIT, signal.SIGTERM)
interrupted_signum = None
wrapper_pid_file = os.environ.pop("_TEST_TIMEOUT_WRAPPER_PID_FILE", None)
old_mask = signal.pthread_sigmask(signal.SIG_BLOCK, handled_signals)


def restore_child_mask():
    signal.pthread_sigmask(signal.SIG_SETMASK, old_mask)


try:
    process = subprocess.Popen(
        sys.argv[2:], start_new_session=True, preexec_fn=restore_child_mask
    )
except OSError as error:
    signal.pthread_sigmask(signal.SIG_SETMASK, old_mask)
    raise SystemExit(127 if error.errno == errno.ENOENT else 126)

for handled in handled_signals:
    signal.signal(handled, forward)

if wrapper_pid_file:
    try:
        with open(wrapper_pid_file, "x", encoding="ascii") as wrapper_file:
            wrapper_file.write(str(os.getpid()))
    except OSError:
        quiesce_signals()
        cleanup(signal.SIGTERM)
        print("test: cannot publish timeout wrapper pid", file=sys.stderr)
        raise SystemExit(125)

deadline = time.monotonic() + seconds
exited = False
interval = 0.001
try:
    signal.pthread_sigmask(signal.SIG_SETMASK, old_mask)
    while interrupted_signum is None:
        exited = leader_exited()
        remaining = deadline - time.monotonic()
        if exited or remaining <= 0:
            break
        time.sleep(min(interval, remaining))
        interval = min(0.05, interval * 2)
except BaseException:
    quiesce_signals()
    cleanup(signal.SIGTERM)
    raise

quiesce_signals()

if interrupted_signum is not None:
    cleanup(interrupted_signum)
    raise SystemExit(128 + interrupted_signum)
if not exited:
    cleanup(signal.SIGTERM)
    raise SystemExit(124)

return_code = process.wait()
raise SystemExit(128 - return_code if return_code < 0 else return_code)
' "$secs" "$@"
  else
    printf '%s\n' "test: timeout, gtimeout, or python3 is required" >&2
    return 125
  fi
}

# ---------------------------------------------------------------------------
# Platform checks
# ---------------------------------------------------------------------------

# Check if prebuilt tool binaries will work on this platform. macOS
# ships native binaries; the concern is musl-based Linux (Alpine)
# where glibc-linked binaries fail.
_has_compatible_libc() {
  [[ "$(uname -s)" != "Linux" ]] && return 0
  # Do not use `grep -q` here: with pipefail enabled, grep can exit early
  # after a match and make verbose `ldd` implementations fail with SIGPIPE.
  ldd --version 2>&1 | grep -iE 'glibc|gnu libc' >/dev/null 2>&1
}
# Skip the entire test suite only on Linux libc variants that cannot run the
# prebuilt tools used by these fixtures. macOS remains in coverage.
_require_compatible_libc() {
  if ! _has_compatible_libc; then
    echo "SKIP: $1 (requires glibc-compatible Linux libc)"
    exit 0
  fi
}

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------

_test_summary() {
  local results="$PASS passed, $FAIL failed"
  [[ $SKIP -eq 0 ]] || results="$results, $SKIP skipped"
  echo ""
  if $_TEST_PRETTY; then
    local summary_color=green
    [[ $FAIL -ne 0 ]] && summary_color=red
    _test_style "$summary_color" "────────────────────────────────"
    if [[ $FAIL -eq 0 ]]; then
      _test_style green "✓ Results: $results"
    else
      _test_style red "✗ Results: $results"
    fi
    _test_style "$summary_color" "────────────────────────────────"
  else
    echo "================================"
    echo "Results: $results"
    echo "================================"
  fi
  [[ $FAIL -eq 0 ]] && exit 0 || exit 1
}
