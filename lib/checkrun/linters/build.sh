# shellcheck shell=bash
# shellcheck disable=SC2016,SC2154  # jq programs in single quotes; caller's flags
# Build-system and container lint adapters.
#
# Adapter helpers read the current invocation's dynamically scoped `fix`/`json`
# flags instead of maintaining their own global option state.

_lint_buildifier() {
  local file="$1"
  command -v buildifier &>/dev/null || return 0
  if [ "$json" -eq 1 ]; then
    local out err rc=0 tool_rc
    _capture_into out err buildifier --lint=warn --format=json --mode=check "$file" || rc=$?
    # With `--format=json` buildifier returns 0 whatever it finds. Take the status
    # from the report: 1 for a file that it cannot parse, 4 for warnings, as in
    # text mode. Missing formatting alone has no record; that is the formatter's.
    tool_rc=$rc
    if [ "$rc" -eq 0 ] && [ -n "$out" ]; then
      if printf '%s' "$out" | jq -e 'any(.files[]?; .valid == false)' >/dev/null 2>&1; then
        rc=1
        # Only standard error says where: `FILE:LINE:COL: message`.
        if [[ "$err" =~ :([0-9]+):([0-9]+):\ ([^$'\n']+) ]]; then
          jq -cn --arg path "$file" --arg message "${BASH_REMATCH[3]}" \
            --argjson line "${BASH_REMATCH[1]}" --argjson col "${BASH_REMATCH[2]}" \
            '{$path, $line, $col, severity: "error", $message, source: "buildifier"}'
          return 1
        fi
      elif printf '%s' "$out" | jq -e 'any(.files[]?; .warnings | length > 0)' >/dev/null 2>&1; then
        rc=4
      fi
    fi
    _lint_json_report buildifier "$file" "$rc" "$out" "$err" '
      .files[]?.warnings[]? | {
        path: $path,
        line: .start.line,
        col: .start.column,
        end_line: .end.line,
        end_col: .end.column,
        severity: "warning",
        code: .category,
        message: .message,
        source: "buildifier"
      }'
    # Warnings must not hide that it failed as well.
    if [ "$tool_rc" -ne 0 ] && [[ "$out" == *'"category"'* ]]; then
      _emit_tool_failure buildifier "$file" "$tool_rc" "$err"
    fi
    return "$rc"
  fi
  if [ "$fix" -eq 1 ]; then
    buildifier --lint=fix "$file"
  else
    buildifier --lint=warn --mode=check "$file"
  fi
}

# Run checkmake in the Makefile's directory $1 so include paths and target names
# match a developer's manual invocation. The registry has resolved config paths
# before. A project there can have its own mise versions, so let the shim decide.
_checkmake_in() (
  cd "$1" || exit
  shift
  PATH=${CHECKRUN_SHIM_PATH:-$PATH} checkmake "$@"
)

_lint_checkmake() {
  # Dispatch passes (file, dir, config_source, config_path) to every lint
  # adapter so the contract stays uniform. checkmake has no project-vs-fallback
  # distinction in its policy, so $3 is named-and-ignored rather than skipped
  # with `${4:-}` — that keeps the positional contract readable against
  # _lint_dispatch.
  local file="$1" dir="$2" _config_source="$3" config_path="${4:-}"
  command -v checkmake &>/dev/null || return 0

  local args=()
  [ -n "$config_path" ] && args=(--config "$config_path")

  if [ "$json" -eq 1 ]; then
    _lint_json_command checkmake "$file" '
      .[]? | {
        path: $path,
        line: (.line_number // 1),
        col: 1,
        severity: "warning",
        code: .rule,
        message: .violation,
        source: "checkmake"
      }' \
      _checkmake_in "$dir" --output json ${args[@]+"${args[@]}"} "$file"
    return
  fi

  _checkmake_in "$dir" ${args[@]+"${args[@]}"} "$file"
}

_lint_cmake() {
  # Positional contract from _lint_dispatch: $1 file, $2 dir, $3 config_source,
  # $4 config_path. cmake-lint accepts a single config file regardless of
  # source, so dir and config_source are taken as named-ignored locals instead
  # of being skipped via `${4:-}`.
  local file="$1" _dir="$2" _config_source="$3" config_path="${4:-}" args=()
  command -v cmake-lint &>/dev/null || return 0

  [ -n "$config_path" ] && args=(--config-files "$config_path")
  _lint_text_command "cmake-lint" "$file" cmake-lint ${args[@]+"${args[@]}"} "$file"
}

_lint_dockerfile() {
  # Positional contract from _lint_dispatch: $1 file, $2 dir, $3 config_source,
  # $4 config_path. hadolint reads its config from -c regardless of source.
  local file="$1" _dir="$2" _config_source="$3" config_path="${4:-}" rc=0
  local args=()

  command -v hadolint &>/dev/null || return 0
  # hadolint does not look in the global fallback directory on its own, but a
  # repo .hadolint.yaml should always win over the personal fallback. The
  # registry owns that choice now; the adapter only translates it to hadolint's
  # CLI flag.
  [ -n "$config_path" ] && args=(-c "$config_path")

  if [ "$json" -eq 1 ]; then
    _lint_json_command hadolint "$file" '
      .[]? | {
        path: $path,
        line: .line,
        col: .column,
        severity: sev(.level),
        code: .code,
        message: .message,
        source: "hadolint"
      }' \
      hadolint --format=json ${args[@]+"${args[@]}"} "$file" || rc=$?
  else
    hadolint ${args[@]+"${args[@]}"} "$file" || rc=$?
  fi

  return "$rc"
}
