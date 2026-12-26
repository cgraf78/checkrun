# shellcheck shell=bash
# shellcheck disable=SC2154
# Core helpers shared by linter adapters.
#
# Adapter helpers are called below `_autolint_main`, so Bash dynamic scoping lets
# them read the current invocation's local `json` flag without global state.

# Severity normalizer shared by jq filters below: maps each tool's native level
# spelling onto {error, warning, info, hint}. Unknown values fall back to warning
# so a missing severity never silently drops a diagnostic.
# shellcheck disable=SC2016  # single quotes intentional: this is a jq program
_JQ_SEVLIB='def sev($v):
  ({
    "error":"error","err":"error","fatal":"error",
    "warning":"warning","warn":"warning",
    "info":"info","information":"info","note":"info",
    "hint":"hint","style":"hint"
  })[($v // "warning") | ascii_downcase] // "warning";'

_lintable_path_into() {
  local output_name="$1" file="$2" normalized

  [ -z "$file" ] && return 1
  [ -f "$file" ] || return 1

  # Normalize before planning so editor, hook, and CLI callers all apply the
  # same absolute-path policy even when they pass relative filenames. Ignore
  # decisions live in the registry planner now; keeping them out of this prefilter
  # lets lint-ignore, spell-ignore, schema-ignore, and tool-ignore share one
  # source of truth with `checkrun plan` and `checkrun explain`.
  _abs_path_into normalized "$file" || return 1

  printf -v "$output_name" '%s' "$normalized"
}

_lintable_path() {
  local result
  _lintable_path_into result "$1" || return 1
  printf '%s\n' "$result"
}

# Emit a synthesized error-level diagnostic for tools with no structured output.
# This keeps JSON mode useful even when a backend can only report file-level
# failure details.
_emit_synth_error() {
  local path="$1" message="$2" source_="$3"
  jq -cn --arg p "$path" --arg m "$message" --arg s "$source_" '{
    path: $p, line: 1, col: 1, severity: "error", message: $m, source: $s
  }'
}

# Report that tool $1 failed on file $2 with status $3 and named no finding. The
# other arguments are what the tool printed, best first; the first one with text
# is shown, shortened, because it usually names the cause, such as a broken config.
_emit_tool_failure() {
  local source_="$1" file="$2" status="$3" text message=""
  shift 3
  for text in "$@"; do
    message=$(printf '%s\n' "$text" | sed $'s/\x1b\\[[0-9;]*m//g' |
      awk 'NF && n < 5 { print substr($0, 1, 200); n++ }')
    [ -z "$message" ] || break
  done
  _emit_synth_error "$file" \
    "$source_ failed (exit $status)${message:+: $message}" "$source_"
}

# Run COMMAND and store what it writes in two variables:
# _capture_into OUT_NAME ERR_NAME COMMAND... Returns its status.
_capture_into() {
  # Both streams come back in one string: output, newline, standard error, and
  # the length of the latter in 20 digits. A temporary file would cost two more
  # processes and stay behind after an interruption. Cut by position: a search
  # with `%` or `#` takes minutes on the megabytes that some linters write, and
  # counting bytes takes half the time of counting characters.
  local _capture_out_name="$1" _capture_err_name="$2" _capture_both _capture_err
  local _capture_rc _capture_length
  shift 2
  _capture_both=$(
    exec 4>&1
    _capture_err=$("$@" 2>&1 >&4 4>&-)
    _capture_rc=$?
    LC_ALL=C
    printf '\n%s%020d' "$_capture_err" "${#_capture_err}"
    exit "$_capture_rc"
  )
  _capture_rc=$?
  local LC_ALL=C
  _capture_length=${_capture_both: -20}
  case "$_capture_length" in
    # Killed before it could write the length.
    '' | *[!0-9]*) _capture_length=0 _capture_both+=$'\n' ;;
    *)
      _capture_length=$((10#$_capture_length))
      _capture_both=${_capture_both:0:${#_capture_both}-20}
      ;;
  esac
  printf -v "$_capture_err_name" '%s' \
    "${_capture_both:${#_capture_both}-_capture_length}"
  printf -v "$_capture_out_name" '%s' \
    "${_capture_both:0:${#_capture_both}-_capture_length-1}"
  return "$_capture_rc"
}

# Turn a linter's result into records:
# _lint_json_report SOURCE FILE STATUS OUT ERR FILTER. The jq program FILTER
# reads OUT; `$path` is FILE there. Returns STATUS, and a failure always leaves a
# record, because JSON callers would take silence for a file without problems.
_lint_json_report() {
  local source_="$1" file="$2" status="$3" out="$4" err="$5" filter="$6" records=""

  if [ -n "$out" ]; then
    records=$(jq -c --arg path "$file" "$_JQ_SEVLIB$filter" <<<"$out")
  fi
  if [ -n "$records" ]; then
    printf '%s\n' "$records"
  elif [ "$status" -ne 0 ]; then
    _emit_tool_failure "$source_" "$file" "$status" "$err" "$out"
  fi
  return "$status"
}

# Run a linter that prints JSON: _lint_json_command SOURCE FILE FILTER COMMAND...
_lint_json_command() {
  local source_="$1" file="$2" filter="$3" out err rc=0
  shift 3
  _capture_into out err "$@" || rc=$?
  _lint_json_report "$source_" "$file" "$rc" "$out" "$err" "$filter"
}

_lint_text_command() {
  local source_="$1" file="$2"
  shift 2

  local out tool_rc msg
  out=$("$@" 2>&1)
  tool_rc=$?
  if [ "$tool_rc" -ne 0 ]; then
    if [ "$json" -eq 1 ]; then
      msg=$(printf '%s\n' "$out" | sed -n '1p')
      _emit_synth_error "$file" "${msg:-"$source_ check failed"}" "$source_"
    elif [ -n "$out" ]; then
      printf '%s\n' "$out"
    fi
  fi
  return "$tool_rc"
}
