# shellcheck shell=bash
# shellcheck disable=SC2154
# Config, schema, and data-file lint adapters.
#
# Adapter helpers read the current invocation's dynamically scoped `json` flag.

_lint_crontab() {
  local file="$1" out tool_rc msg
  command -v crontab &>/dev/null || return 0

  out=$(crontab -T "$file" 2>&1)
  tool_rc=$?
  if [ "$tool_rc" -ne 0 ] &&
    printf '%s\n' "$out" | grep -qiE 'invalid option|illegal option|usage:'; then
    return 0
  fi
  if [ "$tool_rc" -ne 0 ]; then
    if [ "$json" -eq 1 ]; then
      msg=$(printf '%s\n' "$out" | sed -n '1p')
      _emit_synth_error "$file" "${msg:-"crontab check failed"}" "crontab"
    elif [ -n "$out" ]; then
      printf '%s\n' "$out"
    fi
  fi
  return "$tool_rc"
}

_lint_tmux_config() {
  local file="$1" out tool_rc msg socket_dir=""
  command -v tmux &>/dev/null || return 0

  out=$(
    exec 2>&1
    trap '
      if [[ -n $socket_dir ]]; then
        if [[ -S $socket_dir/s ]]; then
          tmux -S "$socket_dir/s" kill-server >/dev/null 2>&1 || :
        fi
        rm -rf -- "$socket_dir"
      fi
    ' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    # A short path fits the Unix socket limit even when macOS or the caller
    # provides a long TMPDIR. Android can lack /tmp and use its native TMPDIR.
    socket_dir=$(mktemp -d /tmp/checkrun-tmux.XXXXXX 2>/dev/null ||
      mktemp -d "${TMPDIR:-/tmp}/checkrun-tmux.XXXXXX") || exit 1
    # Defer parsing source-file until the private server starts. On versions
    # without -n, parsing the whole queue in the client prevents startup and
    # hides the unsupported flag behind a connection error.
    # shellcheck disable=SC2016 # tmux expands the filename from its environment.
    CHECKRUN_TMUX_LINT_FILE="$file" tmux -S "$socket_dir/s" -f /dev/null \
      start-server \; if-shell -F 1 'source-file -n -- "$CHECKRUN_TMUX_LINT_FILE"'
  )
  tool_rc=$?
  if [ "$tool_rc" -ne 0 ] &&
    printf '%s\n' "$out" | grep -qiE 'unknown flag -n|invalid option|^usage: source-file '; then
    return 0
  fi
  if [ "$tool_rc" -ne 0 ]; then
    if [ "$json" -eq 1 ]; then
      msg=$(printf '%s\n' "$out" | sed -n '1p')
      _emit_synth_error "$file" "${msg:-"tmux check failed"}" "tmux"
    elif [ -n "$out" ]; then
      printf '%s\n' "$out"
    fi
  fi
  return "$tool_rc"
}

_lint_git_config() {
  local file="$1"
  command -v git &>/dev/null || return 0
  _lint_text_command "git config" "$file" git config --file "$file" --list
}

_lint_yaml() {
  local file="$1" out tool_rc diagnostics
  command -v yamllint &>/dev/null || return 0
  # yamlfmt owns layout. Opt into duplicate keys alongside parser errors
  # without loading yamllint's default style or YAML 1.1 truthiness rules.
  # Stdin gives the diagnostic a stable label even for paths with newlines.
  out=$(yamllint -d '{rules: {key-duplicates: enable}}' -f parsable - 2>&1 <"$file")
  tool_rc=$?
  [ "$tool_rc" -eq 0 ] && return 0
  if [ "$json" -ne 1 ]; then
    printf '%s\n' "${out:-yamllint could not check the file}" | while IFS= read -r line; do
      printf '%s:%s\n' "$file" "${line#stdin:}"
    done
  elif [ "$tool_rc" -eq 1 ]; then
    diagnostics=$(printf '%s\n' "$out" | jq -Rc --arg path "$file" '
      capture("^stdin:(?<line>[0-9]+):(?<col>[0-9]+): \\[(?<severity>[^]]+)\\] (?<message>.*) \\((?<code>[^()]+)\\)$")
      | {path: $path, line: (.line | tonumber), col: (.col | tonumber),
         severity, message, code, source: "yamllint"}
    ')
    if [ -n "$diagnostics" ]; then
      printf '%s\n' "$diagnostics"
    else
      _emit_synth_error "$file" "yamllint failed without a recognized diagnostic" yamllint
      return 2
    fi
  else
    _emit_synth_error "$file" "yamllint could not check the file" yamllint
  fi
  [ "$tool_rc" -eq 1 ] && return 1
  return 2
}

_lint_roff() {
  local file="$1" out tool_rc line found=0
  # Groff 1.22 adds a space before the input label. Newer versions omit it.
  local diagnostic='^troff:[[:blank:]]*<standard input>:([0-9]+): (warning|error): (.*)$'
  command -v groff &>/dev/null || return 0
  # Keep safer mode on and suppress rendering. Groff reports undefined
  # requests and even some input errors on stderr while returning zero.
  # preconv keeps valid UTF-8 from being interpreted in the C locale.
  out=$(LC_ALL=C groff -S -k -Tutf8 -z -ww -man 2>&1 <"$file")
  tool_rc=$?
  [ -n "$out" ] || [ "$tool_rc" -ne 0 ] || return 0
  # Groff can also emit document text via .tm. Only the parser's
  # source-located diagnostics are Checkrun findings.
  while IFS= read -r line; do
    [[ "$line" =~ $diagnostic ]] || continue
    found=1
    if [ "$json" -eq 1 ]; then
      jq -cn --arg path "$file" --arg line "${BASH_REMATCH[1]}" \
        --arg severity "${BASH_REMATCH[2]}" --arg message "${BASH_REMATCH[3]}" \
        '{path: $path, line: ($line | tonumber), col: 1,
          severity: $severity, message: $message, source: "groff"}'
    else
      printf '%s:%s: %s: %s\n' "$file" "${BASH_REMATCH[@]:1:3}"
    fi
  done <<<"$out"
  if [ "$found" -eq 1 ]; then
    return 1
  fi
  if [ "$tool_rc" -ne 0 ]; then
    if [ "$json" -eq 1 ]; then
      _emit_synth_error "$file" "groff could not check the file" groff
    else
      printf '%s: groff could not check the file\n' "$file"
    fi
    return 2
  fi
}

# Memoize the resolved editorconfig-checker binary per shell process. The probe
# walks every PATH entry and runs `--version` on every candidate, which is
# noticeable when the same shell lints many files. The sentinel "__none__"
# distinguishes "not yet probed" from "probed and not found" so we don't repeat
# the walk just because the tool is missing.
_CHECKRUN_EC_CHECKER_CMD_CACHE=""

_editorconfig_checker_cmd() {
  if [ -n "$_CHECKRUN_EC_CHECKER_CMD_CACHE" ]; then
    [ "$_CHECKRUN_EC_CHECKER_CMD_CACHE" = "__none__" ] && return 1
    echo "$_CHECKRUN_EC_CHECKER_CMD_CACHE"
    return 0
  fi

  local candidate name path_dir

  # Version-manager shims can exist before the tool is configured. Probe every
  # candidate so a stale shim cannot mask a working binary later on PATH.
  local IFS=:
  for path_dir in $PATH; do
    [ -n "$path_dir" ] || path_dir=.
    for name in editorconfig-checker ec; do
      candidate="$path_dir/$name"
      [ -x "$candidate" ] || continue
      "$candidate" --version >/dev/null 2>&1 || continue
      _CHECKRUN_EC_CHECKER_CMD_CACHE="$candidate"
      echo "$candidate"
      return 0
    done
  done

  _CHECKRUN_EC_CHECKER_CMD_CACHE="__none__"
  return 1
}

_lint_editorconfig() {
  local file="$1" cmd
  cmd=$(_editorconfig_checker_cmd) || return 0
  # From a relative PATH entry, and it does not start here.
  [[ "$cmd" != */* || "$cmd" == /* ]] || cmd=$PWD/$cmd

  # -config is for editorconfig-checker's JSON config, not the .editorconfig
  # rules file being linted, so pass the target file positionally.
  _lint_text_command "editorconfig-checker" "$file" _checkrun_in_root "$file" "$cmd" "$file"
}

_lint_systemd_unit() {
  # `systemd-analyze verify` is a host-local load check: it tries to resolve the
  # unit's dependencies on THIS machine. Third-party units edited on a dev box
  # often produce false-positive errors about missing dependent units. The
  # adapter still surfaces real syntax problems; treat dependency-resolution
  # complaints as informational rather than ground truth.
  local file="$1"
  command -v systemd-analyze &>/dev/null || return 0
  _lint_text_command "systemd-analyze" "$file" systemd-analyze verify "$file"
}

_lint_schema() {
  local file="$1" validator="${CHECKRUN_SCHEMA_LINT:-${CHECKRUN_LIB_DIR:-}/schemas/schema-lint.py}"
  [ -x "$validator" ] || return 0
  command -v python3 &>/dev/null || return 0

  if [ "$json" -eq 1 ]; then
    "$validator" --json "$file"
  else
    "$validator" "$file"
  fi
}

_lint_taplo() {
  # Positional contract from _lint_dispatch: $1 file, $2 dir, $3 config_source,
  # $4 config_path. taplo wants config_source ("none" triggers --no-schema), so
  # dir is the only named-ignored local here.
  local file="$1" _dir="$2" config_source="${3:-}" config_path="${4:-}" rc=0 err tool_rc
  local args=()

  command -v taplo &>/dev/null || return 0
  # Three-tier: per-repo .taplo.toml -> $CHECKRUN_CONFIG_DIR/taplo.toml -> --no-schema.
  # --no-schema avoids taplo fetching the remote schema catalog on locked-down
  # hosts and on TOMLs that do not declare a schema anyway. The registry tells us
  # which tier applied; the adapter only spells the taplo CLI flags.
  if [ -n "$config_path" ]; then
    args=(--config "$config_path")
  elif [ "$config_source" = "none" ]; then
    args=(--no-schema)
  fi

  if [ "$json" -eq 1 ]; then
    err=$(
      RUST_LOG=error _checkrun_in_root "$file" taplo check --colors never \
        ${args[@]+"${args[@]}"} "$file" 2>&1 1>/dev/null
    )
    tool_rc=$?
    if [ "$tool_rc" -ne 0 ]; then
      if ! _taplo_json_diagnostics "$file" "$err"; then
        _emit_synth_error "$file" "${err:-"taplo check failed"}" "taplo"
      fi
      rc=$tool_rc
    fi
  else
    RUST_LOG=error _checkrun_in_root "$file" taplo check ${args[@]+"${args[@]}"} "$file" || rc=$?
  fi

  return "$rc"
}

_taplo_json_diagnostics() {
  local file="$1" output="$2" emitted=0 diag loc line col rest msg

  # Taplo prints rich annotated text but no machine format. Anchor on its
  # location lines after `--colors never`; if the format changes, callers still
  # fall back to the synthesized file-level diagnostic in _lint_taplo.
  msg="taplo check failed"
  while IFS= read -r diag; do
    if [[ "$diag" == error:* ]]; then
      msg=${diag#error: }
      continue
    fi
    [[ "$diag" == *"$file":* ]] || continue
    loc=${diag#*"$file":}
    line=${loc%%:*}
    rest=${loc#*:}
    col=${rest%%[^0-9]*}
    case "$line:$col" in
      *[!0-9:]* | :* | *:) continue ;;
    esac
    jq -cn \
      --arg p "$file" \
      --argjson l "$line" \
      --argjson c "$col" \
      --arg m "$msg" \
      '{
        path: $p,
        line: $l,
        col: $c,
        severity: "error",
        message: $m,
        source: "taplo"
      }'
    emitted=1
  done <<<"$output"

  [ "$emitted" -eq 1 ]
}
