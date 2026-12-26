# shellcheck shell=bash
# shellcheck disable=SC2154
# GitHub Actions lint adapters.
#
# Adapter helpers read the current invocation's dynamically scoped `json` flag.

_lint_zizmor() {
  local file="$1"
  command -v zizmor &>/dev/null || return 0

  if [ "$json" -eq 1 ]; then
    local out tool_rc
    out=$(zizmor --offline --no-progress --quiet --format json "$file" 2>/dev/null)
    tool_rc=$?
    if [ -n "$out" ]; then
      printf '%s' "$out" | jq -c --arg path "$file" "$_JQ_SEVLIB"'
        def one_based($v): if $v == null then null else ($v + 1) end;
        (if type == "array" then .[] else .findings[]? end) as $finding |
        ($finding.locations[0].concrete.location // {}) as $loc |
        (($loc.span // $finding.locations[0].span // {}) as $span |
        {
          path: $path,
          line: ($span.start.line // one_based($loc.start_point.row) // $finding.line // 1),
          col: ($span.start.column // one_based($loc.start_point.column) // $finding.column // 1),
          end_line: ($span.end.line // one_based($loc.end_point.row) // $finding.end_line),
          end_col: ($span.end.column // one_based($loc.end_point.column) // $finding.end_column),
          severity: sev($finding.severity // $finding.determinations.severity),
          code: ($finding.ident // $finding.kind // $finding.code // "zizmor"),
          message: ($finding.desc // $finding.message // "GitHub Actions security finding"),
          source: "zizmor"
        })'
    elif [ "$tool_rc" -ne 0 ]; then
      # Input validation can fail before zizmor emits a JSON report. Editors
      # still need a diagnostic for an action that could not be audited.
      _emit_synth_error "$file" "zizmor could not audit this file (exit $tool_rc)" zizmor
    fi
    return "$tool_rc"
  fi

  local out tool_rc
  out=$(zizmor --offline --no-progress --quiet "$file" 2>&1)
  tool_rc=$?
  if [ "$tool_rc" -ne 0 ] && [ -n "$out" ]; then
    printf '%s\n' "$out"
  fi
  return "$tool_rc"
}

# Run actionlint with ARGS, the last of which is the file, but do not let it
# hang. Notes go to FD 3, so that a caller can drop actionlint's own stderr and
# still show them.
#
# actionlint writes an embedded script to a pipe before it starts the program
# that reads it. Linux gives a user who already holds many pipes small new ones,
# and a longer script then blocks that write for ever: a commit hook or editor
# never returns. After the limit, check the file without its embedded scripts
# and say so. A normal run takes well under a second, and edit hooks allow the
# whole lint about 20, so the limit is short. Elsewhere pipes keep their size,
# so only Linux pays for the guard, and only where `timeout` can stay in our
# process group and be cancelled.
_run_actionlint() {
  # A test hook. Anything but a number would make `timeout` fail the lint.
  local limit=${CHECKRUN_INTERNAL_ACTIONLINT_TIMEOUT:-} rc=0
  [[ "$limit" =~ ^[0-9]+([.][0-9]+)?$ ]] || limit=5

  if [[ "${OSTYPE:-}" != linux* ]] ||
    ! timeout --foreground 5 true 2>/dev/null; then
    _checkrun_in_root "${*: -1}" actionlint "$@"
    return
  fi
  _checkrun_in_root "${*: -1}" timeout --foreground "$limit" actionlint "$@" || rc=$?
  [ "$rc" -eq 124 ] || return "$rc"
  printf 'checkrun: actionlint did not finish in %s s; checking without embedded scripts: %s\n' \
    "$limit" "${*: -1}" >&3
  _checkrun_in_root "${*: -1}" actionlint -shellcheck= -pyflakes= "$@"
}

_lint_actionlint() {
  local file="$1" out tool_rc
  command -v actionlint &>/dev/null || return 0

  if [ "$json" -eq 1 ]; then
    out=$(_run_actionlint -format '{{json .}}' "$file" 3>&2 2>/dev/null)
    tool_rc=$?
    if [ -n "$out" ]; then
      printf '%s' "$out" | jq -c --arg path "$file" "$_JQ_SEVLIB"'
        .[]? | {
          path: $path,
          line: .line,
          col: .column,
          end_col: .end_column,
          severity: "error",
          code: .kind,
          message: .message,
          source: "actionlint"
        }'
    fi
    return "$tool_rc"
  fi

  _run_actionlint "$file" 3>&2
}
