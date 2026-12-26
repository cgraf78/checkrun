# shellcheck shell=bash
# shellcheck disable=SC2154
# Web and markup lint adapters.
#
# Adapter helpers read the current invocation's dynamically scoped `fix`/`json`
# flags instead of maintaining their own global option state.

_lint_biome() {
  local file="$1" config_source="${3:-}" config_path="${4:-}"
  command -v biome &>/dev/null || return 0

  # Biome handles format and lint from one config. Pass the selected root
  # explicitly because discovery starts from the process cwd, not from $file.
  # The registry has already decided project vs fallback vs self-config-native;
  # re-walking here would make `checkrun plan` and execution disagree again.
  # Biome skips lock files such as package-lock.json by itself, and calls it an
  # error when no other file is left.
  local args=(--no-errors-on-unmatched) start
  if [ "$config_source" != "native" ] && [ -n "$config_path" ]; then
    args+=(--config-path "$(dirname "$config_path")")
  fi
  _checkrun_biome_start_into start "$file" "$config_source"
  if [ "$json" -eq 1 ]; then
    local out tool_rc
    out=$(_checkrun_in "$start" biome lint --reporter=json "${args[@]}" "$file" 2>/dev/null)
    tool_rc=$?
    if [ -n "$out" ]; then
      printf '%s' "$out" | jq -c --arg path "$file" "$_JQ_SEVLIB"'
        .diagnostics[]? | {
          path: $path,
          line: .location.start.line,
          col: .location.start.column,
          end_line: .location.end.line,
          end_col: .location.end.column,
          severity: sev(.severity),
          code: .category,
          message: .message,
          source: "biome"
        }'
    fi
    return "$tool_rc"
  fi
  if [ "$fix" -eq 1 ]; then
    _checkrun_in "$start" biome lint --write "${args[@]}" "$file"
  else
    _checkrun_in "$start" biome lint "${args[@]}" "$file"
  fi
}

_lint_superhtml() {
  local file="$1" rc=0 err tool_rc diag line col msg

  command -v superhtml &>/dev/null || return 0
  if [ "$json" -eq 1 ]; then
    # superhtml check writes `file:line:col: message` to stderr, followed by
    # context and caret lines. Only parse the leading diagnostic records.
    err=$(superhtml check "$file" 2>&1 1>/dev/null)
    tool_rc=$?
    if [ "$tool_rc" -ne 0 ] && [ -n "$err" ]; then
      printf '%s\n' "$err" |
        sed $'s/\x1b\\[[0-9;]*m//g' |
        grep -E '^[^[:space:]].*:[0-9]+:[0-9]+:' |
        while IFS= read -r diag; do
          line=$(printf '%s' "$diag" | cut -d: -f2)
          col=$(printf '%s' "$diag" | cut -d: -f3)
          msg=$(printf '%s' "$diag" | cut -d: -f4- | sed 's/^ //')
          jq -cn --arg p "$file" --argjson l "$line" --argjson c "$col" --arg m "$msg" '{
            path: $p, line: $l, col: $c, severity: "error",
            message: $m, source: "superhtml"
          }'
        done
      rc=$tool_rc
    fi
  else
    superhtml check "$file" || rc=$?
  fi

  return "$rc"
}
