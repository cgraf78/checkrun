# shellcheck shell=bash
# shellcheck disable=SC2016,SC2154  # jq programs in single quotes; caller's flags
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
    _lint_json_command biome "$file" '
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
      }' \
      _checkrun_in "$start" biome lint --reporter=json "${args[@]}" "$file"
    return
  fi
  if [ "$fix" -eq 1 ]; then
    _checkrun_in "$start" biome lint --write "${args[@]}" "$file"
  else
    _checkrun_in "$start" biome lint "${args[@]}" "$file"
  fi
}

_lint_superhtml() {
  local file="$1" rc=0

  command -v superhtml &>/dev/null || return 0
  if [ "$json" -eq 1 ]; then
    # superhtml check writes `file:line:col: message` to stderr, followed by
    # context and caret lines. Only the leading lines are records.
    local _out err lines=""
    _capture_into _out err superhtml check "$file" || rc=$?
    [ "$rc" -eq 0 ] || lines=$(printf '%s\n' "$err" | sed $'s/\x1b\\[[0-9;]*m//g' | jq -R .)
    _lint_json_report superhtml "$file" "$rc" "$lines" "$err" '
      capture("^[^[:space:]].*?:(?<line>[0-9]+):(?<col>[0-9]+): ?(?<message>.*)$") | {
        path: $path,
        line: (.line | tonumber),
        col: (.col | tonumber),
        severity: "error",
        message: .message,
        source: "superhtml"
      }' || rc=$?
  else
    superhtml check "$file" || rc=$?
  fi

  return "$rc"
}
