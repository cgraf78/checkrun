#!/usr/bin/env bash
# autoformat implementation — auto-format files by extension.
# Requires yq, which should be installed by the host bootstrap path.
# No-ops gracefully if a formatter is not installed.
# Respects per-repo config files; uses Checkrun's XDG config root when absent.
#
# Usage: autoformat [-h|--help] <file> [file...]

set -u

# shellcheck source=common.sh
CHECKRUN_LIB_DIR="${BASH_SOURCE[0]%/*}"
[[ "$CHECKRUN_LIB_DIR" == "${BASH_SOURCE[0]}" ]] && CHECKRUN_LIB_DIR=.
. "$CHECKRUN_LIB_DIR/common.sh"
# shellcheck source=mise-paths.sh
. "$CHECKRUN_LIB_DIR/mise-paths.sh"

_autoformat_usage() {
  printf '%s\n' \
    "Usage: autoformat [-h|--help] <file> [file...]" \
    "" \
    "Auto-format files by extension. Unsupported files, missing files, ignored" \
    "files, and files whose formatter is not installed are skipped." \
    "" \
    "Supported file types:" \
    "  Build:     .bzl, BUCK, BUILD, CMakeLists.txt, .cmake" \
    "  C/C++:     .c, .cc, .cpp, .cxx, .h, .hpp, .hxx" \
    "  Config:    .toml, .yaml, .yml" \
    "  Container: Dockerfile, Containerfile" \
    "  Docs/text: .md" \
    "  Go:        .go" \
    "  Java:      .java" \
    "  Lua:       .lua" \
    "  Nix:       .nix" \
    "  PHP:       .php" \
    "  Protobuf:  .proto" \
    "  Python:    .py, extensionless files with a Python shebang" \
    "  Ruby:      .rb" \
    "  Rust:      .rs" \
    "  Shell:     .sh, .bash, .zsh, .fish, extensionless files with a shell shebang, .bashrc, .zshrc, .profile, .envrc" \
    "  Web/data:  .css, .scss, .less, .js, .cjs, .mjs, .jsx, .ts, .cts, .mts, .tsx, .json, .jsonc, .html, .htm" \
    "" \
    "Options:" \
    "  -h, --help  Show this help and exit."
}

# Run a formatter, buffering stderr so successful runs stay silent.
# Several formatters chat on stderr even on success (prettier emits
# "path 12ms", clang-format and shfmt occasionally warn on benign
# input); that noise drowns out the edit-hook output on every save.
# If the formatter fails we surface the buffered stderr so real
# problems still land in the user's console.
_run_fmt() {
  local err rc
  # If mktemp fails (full disk, read-only $TMPDIR) we still want the
  # formatter to run — just skip the stderr buffering and let the
  # caller see whatever chatter the tool produces. Worse UX but still
  # correct output.
  if ! err=$(mktemp 2>/dev/null); then
    "$@"
    return $?
  fi
  "$@" 2>"$err"
  rc=$?
  # `cat` on an empty file is harmless and one fewer stat per invocation than
  # gating with `[ -s ]`. On real tool errors there's almost always something
  # in the stderr buffer; on empty buffers cat is a no-op.
  [ "$rc" -ne 0 ] && cat "$err" >&2
  rm -f "$err"
  return "$rc"
}

# Try a multi-file formatter invocation without surfacing its diagnostic. A
# failed batch is retried through the existing per-file path so one malformed
# file cannot prevent valid siblings from being formatted.
_try_fmt_batch() {
  local err rc
  err=$(mktemp 2>/dev/null) || return 1
  "$@" 2>"$err"
  rc=$?
  rm -f "$err"
  return "$rc"
}

# Dispatch sh/bash/zsh through a single shfmt invocation. Exists
# purely to dedupe the three extension branches plus the extensionless
# shebang path; `lang` is the `-ln` value ("" for default bash parsing,
# "zsh" for zsh scripts).
_format_sh() {
  local file="$1" dir="$2" lang="${3:-}" config_source="${4:-}" config_path="${5:-}"
  local args=() v_indent="" v_sci=""
  command -v shfmt &>/dev/null || return 0

  [ -n "$lang" ] && args+=("-ln=$lang")

  # shfmt reads EditorConfig on its own. Only translate the fallback
  # TOML into CLI flags when the repo has no .editorconfig, otherwise
  # the explicit flags would override the repo's local style.
  if [ "$config_source" = "fallback" ] && [ -f "$config_path" ]; then
    {
      read -r v_indent
      read -r v_sci
    } < <(
      _toml_read_keys "$config_path" indent switch_case_indent
    )
    [ -n "$v_indent" ] && args+=(-i "$v_indent")
    [ "$v_sci" = "true" ] && args+=(-ci)
  fi

  _run_fmt shfmt ${args[@]+"${args[@]}"} -w "$file"
}

_format_sh_batch() {
  local lang="$1" config_source="$2" config_path="$3" file dir
  local args=() v_indent="" v_sci=""
  shift 3
  command -v shfmt &>/dev/null || return 0

  [ -n "$lang" ] && args+=("-ln=$lang")
  if [ "$config_source" = "fallback" ] && [ -f "$config_path" ]; then
    {
      read -r v_indent
      read -r v_sci
    } < <(
      _toml_read_keys "$config_path" indent switch_case_indent
    )
    [ -n "$v_indent" ] && args+=(-i "$v_indent")
    [ "$v_sci" = "true" ] && args+=(-ci)
  fi

  if _try_fmt_batch shfmt ${args[@]+"${args[@]}"} -w "$@"; then
    return 0
  fi
  for file in "$@"; do
    _checkrun_path_dir dir "$file"
    _format_sh "$file" "$dir" "$lang" "$config_source" "$config_path" || true
  done
}

_format_cmake() {
  local file="$1" dir="$2" config_source="${3:-}" config_path="${4:-}" args=()
  command -v cmake-format &>/dev/null || return 0

  [ -n "$config_path" ] && args=(--config-files "$config_path")
  _run_fmt cmake-format -i ${args[@]+"${args[@]}"} "$file"
}

_format_ruby() {
  local file="$1" dir="$2" config_source="${3:-}" config_path="${4:-}" args=()
  command -v rubocop &>/dev/null || return 0

  [ -n "$config_path" ] && args=(--config "$config_path")
  # Limit autoformat to RuboCop's Layout department. Full RuboCop
  # autocorrect can rewrite code semantics; layout-only keeps save-time
  # formatting predictable while autolint handles broader diagnostics.
  _run_fmt rubocop --autocorrect --only Layout --format quiet \
    ${args[@]+"${args[@]}"} "$file"
}

_format_php() {
  local file="$1" dir="$2" config_source="${3:-}" config_path="${4:-}" args=()
  command -v php-cs-fixer &>/dev/null || return 0

  [ -n "$config_path" ] && args=(--config "$config_path")
  _run_fmt php-cs-fixer fix --quiet --using-cache=no ${args[@]+"${args[@]}"} "$file"
}

_format_java() {
  # Positional contract from _format_dispatch is (file, dir, config_source,
  # config_path). google-java-format has no per-dir or config knob, so the rest
  # are named-ignored to keep the dispatch contract visible at the call site.
  local file="$1" _dir="${2:-}" _config_source="${3:-}" _config_path="${4:-}"
  command -v google-java-format &>/dev/null || return 0
  _run_fmt google-java-format -i "$file"
}

_format_ruff() {
  local file="$1" dir="$2" config_source="${3:-}" config_path="${4:-}" args=()
  command -v ruff &>/dev/null || return 0

  # The registry already decided whether project policy or fallback policy
  # applies. Only force Ruff's config for the fallback case: project-local
  # pyproject/ruff.toml discovery is Ruff's native behavior and keeps relative
  # config includes interpreted the way Ruff expects.
  [ "$config_source" = "fallback" ] && [ -n "$config_path" ] && args=(--config "$config_path")
  _run_fmt _checkrun_ruff "$file" format --quiet ${args[@]+"${args[@]}"} "$file"
  # Also sort imports (`I` rule) as a format-adjacent fix. The full lint rule
  # set runs via autolint --fix; scoping here to imports-only keeps
  # autoformat-on-save deterministic and avoids broad lint rewrites.
  _run_fmt _checkrun_ruff "$file" check --quiet --fix --select=I ${args[@]+"${args[@]}"} "$file"
}

_format_ruff_batch() {
  local config_source="$1" config_path="$2" file dir
  local args=()
  shift 2
  command -v ruff &>/dev/null || return 0

  [ "$config_source" = "fallback" ] && [ -n "$config_path" ] && args=(--config "$config_path")
  if _try_fmt_batch _checkrun_ruff "$1" format --quiet ${args[@]+"${args[@]}"} "$@" &&
    _try_fmt_batch _checkrun_ruff "$1" check --quiet --fix --select=I \
      ${args[@]+"${args[@]}"} "$@"; then
    return 0
  fi

  for file in "$@"; do
    _checkrun_path_dir dir "$file"
    _format_ruff "$file" "$dir" "$config_source" "$config_path" || true
  done
}

_format_goimports() {
  # Positional contract from _format_dispatch is (file, dir, config_source,
  # config_path). goimports has no config knob — the rest are named-ignored so
  # the dispatch contract stays readable.
  local file="$1" _dir="${2:-}" _config_source="${3:-}" _config_path="${4:-}"
  command -v goimports &>/dev/null || return 0
  _run_fmt goimports -w "$file"
}

_format_gofumpt() {
  # Same positional contract as _format_goimports — gofumpt has no project-aware
  # knobs, so dir / config_source / config_path are named-ignored.
  local file="$1" _dir="${2:-}" _config_source="${3:-}" _config_path="${4:-}"
  command -v gofumpt &>/dev/null || return 0
  _run_fmt gofumpt -w "$file"
}

_format_sh_zsh() {
  _format_sh "$1" "$2" "zsh" "${3:-}" "${4:-}"
}

# Print mode and name of each file. GNU and BusyBox first, then BSD.
_file_modes() {
  stat -L -c '%a %n' "$@" 2>/dev/null || stat -L -f '%Lp %N' "$@" 2>/dev/null
}

# Run COMMAND... -- FILE... without the `--`, and give the files their modes back:
# `clang-format -i` replaces a changed file by a new one with the default mode,
# so a script would lose its executable bit and a private file its privacy.
_keep_modes() {
  local command=() files=() modes line mode="" default rc
  while [ "$1" != -- ]; do
    command+=("$1")
    shift
  done
  shift
  modes=$(_file_modes "$@")
  "${command[@]}" "$@"
  rc=$?
  # A needless chmod would make Git read clean files again.
  [ "$modes" != "$(_file_modes "$@")" ] || return "$rc"
  printf -v default '%o' "$((0666 & ~0$(umask)))"
  # One chmod for neighbours with the same mode, none for the default one.
  while IFS= read -r line; do
    if [ "${line%% *}" != "$mode" ]; then
      [ "${#files[@]}" -eq 0 ] || chmod "$mode" "${files[@]}" 2>/dev/null
      files=()
      mode=${line%% *}
    fi
    [ -z "$mode" ] || [ "$mode" = "$default" ] || files+=("${line#* }")
  done <<<"$modes"
  [ "${#files[@]}" -eq 0 ] || chmod "$mode" "${files[@]}" 2>/dev/null
  return "$rc"
}

_format_clang() {
  local file="$1" dir="$2" config_source="${3:-}" config_path="${4:-}" args=()
  command -v clang-format &>/dev/null || return 0

  # clang-format walks for project `.clang-format` files by itself, but it does
  # not know about the personal fallback file. The registry tells us when the
  # fallback is the selected policy, and only that case needs an explicit style.
  if [ "$config_source" = "fallback" ] && [ -n "$config_path" ]; then
    args=(-style="file:$config_path")
  fi
  _keep_modes _run_fmt clang-format -i ${args[@]+"${args[@]}"} -- "$file"
}

_format_clang_batch() {
  local config_source="$1" config_path="$2" file dir
  local args=()
  shift 2
  command -v clang-format &>/dev/null || return 0

  if [ "$config_source" = "fallback" ] && [ -n "$config_path" ]; then
    args=(-style="file:$config_path")
  fi
  if _keep_modes _try_fmt_batch clang-format -i ${args[@]+"${args[@]}"} -- "$@"; then
    return 0
  fi

  for file in "$@"; do
    _checkrun_path_dir dir "$file"
    _format_clang "$file" "$dir" "$config_source" "$config_path" || true
  done
}

# Store the text of file $2 in variable $1, without a process: normal files take
# half a millisecond. A variable cannot hold a NUL byte, so the text of a file with
# one is empty.
_read_text() {
  local LC_ALL=C content=""
  IFS= read -r -d '' content 2>/dev/null <"$2" && content=""
  printf -v "$1" '%s' "$content"
}

# Count the words that begin a last statement. Replacing them in a variable takes
# many times longer than StyLua when the text is large.
_count_last_words() {
  LC_ALL=C grep -oE 'return|break|continue' | wc -l
}

# Run COMMAND... -- FILE... without the `--`, where COMMAND is StyLua, and put a
# file back that lost code. When a file ends in two last statements, such as
# `return x` and `return 7` while someone tries something out, StyLua deletes the
# second one and reports success, also with `--verify`:
# https://github.com/Kampfkarren/full-moon/issues/298
# No formatter removes such a word, not even from a comment, so fewer of them are
# the sign. This fails when it put a file back. It does not see the loss in a file
# with a NUL byte.
_keep_last_statements() {
  local command=() texts=() file text lost i=0 rc
  while [ "$1" != -- ]; do
    command+=("$1")
    shift
  done
  shift
  for file in "$@"; do
    _read_text text "$file"
    texts+=("$text")
  done
  "${command[@]}" "$@"
  rc=$?
  for file in "$@"; do
    _read_text text "$file"
    if [ "$text" != "${texts[i]}" ] &&
      [ "$(_count_last_words <"$file")" -lt "$(printf '%s' "${texts[i]}" | _count_last_words)" ]; then
      # Someone else may have saved the file in the meantime. It is StyLua's work
      # only if it is what StyLua makes of the old text. The dot keeps newlines at
      # the end.
      lost=$(printf '%s' "${texts[i]}" | "${command[@]}" --stdin-filepath "$file" - 2>/dev/null && echo .)
      _read_text text "$file"
      if [ "$text." = "$lost" ]; then
        rc=1
        # Written in place, which keeps mode and links.
        if printf '%s' "${texts[i]}" >"$file"; then
          echo "autoformat: $file: not formatted: StyLua would delete the statement after the last \`return\` or \`break\`" >&2
        else
          echo "autoformat: $file: StyLua deleted the statement after the last \`return\` or \`break\`, and the old text cannot be written back" >&2
        fi
      fi
    fi
    i=$((i + 1))
  done
  return "$rc"
}

_format_stylua() {
  local file="$1" dir="$2" config_source="${3:-}" config_path="${4:-}" args=()
  command -v stylua &>/dev/null || return 0

  # stylua treats stylua.toml and .editorconfig as project style sources. Pass
  # only the fallback explicitly so project policy remains native and local.
  if [ "$config_source" = "fallback" ] && [ -n "$config_path" ]; then
    args=(--config-path "$config_path")
  fi
  _run_fmt _keep_last_statements _checkrun_in_root "$file" \
    stylua ${args[@]+"${args[@]}"} -- "$file"
}

_format_stylua_batch() {
  local config_source="$1" config_path="$2" file dir
  local args=()
  shift 2
  command -v stylua &>/dev/null || return 0

  if [ "$config_source" = "fallback" ] && [ -n "$config_path" ]; then
    args=(--config-path "$config_path")
  fi
  if _try_fmt_batch _keep_last_statements _checkrun_in_root "$1" \
    stylua ${args[@]+"${args[@]}"} -- "$@"; then
    return 0
  fi

  for file in "$@"; do
    _checkrun_path_dir dir "$file"
    _format_stylua "$file" "$dir" "$config_source" "$config_path" || true
  done
}

# Print those of the Rust files that may declare a module in a file of its own:
# `mod name;`, but not `mod name {`. A comment that looks like one does no harm.
_rust_module_parents() {
  grep -lE '(^|[^[:alnum:]_])mod[[:space:]]*($|/|[[:space:]][[:space:]]*[^[:space:];{/]+[[:space:]]*($|[;/]))' \
    -- "$@" 2>/dev/null
}

# Whether two files have the same text. `cmp` is one process instead of four, but
# some systems do not have it.
_same_text() {
  if command -v cmp >/dev/null 2>&1; then
    cmp -s -- "$1" "$2"
    return
  fi
  # The dot keeps newlines at the end, which a command substitution would drop.
  [ "$(cat -- "$1" && echo .)" = "$(cat -- "$2" && echo .)" ]
}

# Format Rust file $1, which declares modules, and no other; the other arguments
# are for rustfmt. Given a path, rustfmt also rewrites the files of the modules,
# which another agent may be editing or `format-ignore` may exclude, and it fails
# when one of them is missing or half written. On standard input it takes the file
# alone. It then looks for rustfmt.toml from its working directory.
_rustfmt_parent() {
  local file="$1" dir work="" err rc=0
  shift
  if ! work=$(mktemp -d 2>/dev/null) || ! cp -- "$file" "$work/in" 2>/dev/null; then
    [ -z "$work" ] || rm -rf "$work"
    _run_fmt rustfmt "$@" "$file"
    return
  fi
  _checkrun_path_dir dir "$file"
  _checkrun_in "$dir" rustfmt "$@" <"$work/in" >"$work/out" 2>"$work/err" || rc=$?
  if [ "$rc" -ne 0 ]; then
    err=$(cat "$work/err")
    printf '%s\n' "${err//<stdin>/"$file"}" >&2
  elif [ -s "$work/out" ] && ! _same_text "$work/in" "$work/out" && _same_text "$work/in" "$file"; then
    # Written in place, which keeps mode and links. A file that was saved again
    # in the meantime stays as it is, and so does one that came back empty.
    if ! cp -- "$work/out" "$file"; then
      rc=1
      # Read-only files are untouched. When the disk is full, the old text needs
      # no more room than before.
      if ! _same_text "$work/in" "$file" && ! cp -- "$work/in" "$file"; then
        echo "autoformat: $file is damaged; its text is in $work/in" >&2
        return 1
      fi
    fi
  fi
  rm -rf "$work"
  return "$rc"
}

_format_rustfmt() {
  local file="$1" dir="$2" config_source="${3:-}" config_path="${4:-}"
  local args=() cargo_edition
  command -v rustfmt &>/dev/null || return 0

  # Cargo owns parser edition, while rustfmt.toml owns style. Keeping edition
  # inference in the adapter avoids turning the registry into a project model.
  cargo_edition=$(_find_cargo_edition "$dir" 2>/dev/null || true)
  [ -n "$cargo_edition" ] && args+=(--edition "$cargo_edition")
  if [ "$config_source" = "fallback" ] && [ -n "$config_path" ]; then
    args+=(--config-path "$config_path")
  fi
  if _rust_module_parents "$file" >/dev/null; then
    _rustfmt_parent "$file" ${args[@]+"${args[@]}"}
  else
    _run_fmt rustfmt ${args[@]+"${args[@]}"} "$file"
  fi
}

_format_rustfmt_batch() {
  local config_source="$1" config_path="$2" file dir
  local args=() plain=() parents logs count=0 i cargo_edition
  shift 2
  command -v rustfmt &>/dev/null || return 0

  # Precondition: the planner's batch_scope groups rustfmt files by directory,
  # so the first file's Cargo edition applies to every path in this invocation.
  file="$1"
  _checkrun_path_dir dir "$file"
  cargo_edition=$(_find_cargo_edition "$dir" 2>/dev/null || true)
  [ -n "$cargo_edition" ] && args+=(--edition "$cargo_edition")
  if [ "$config_source" = "fallback" ] && [ -n "$config_path" ]; then
    args+=(--config-path "$config_path")
  fi

  # Files that declare modules need a process each, eight at a time; their messages
  # keep the order. The others share one process.
  parents=$'\n'$(_rust_module_parents "$@")$'\n'
  if [ "$parents" != $'\n\n' ]; then
    logs=$(mktemp -d 2>/dev/null) || logs=""
    for file in "$@"; do
      if [[ "$parents" == *$'\n'"$file"$'\n'* ]]; then
        if [ -z "$logs" ]; then
          _rustfmt_parent "$file" ${args[@]+"${args[@]}"} || true
          continue
        fi
        _rustfmt_parent "$file" ${args[@]+"${args[@]}"} 2>"$logs/$count" &
        count=$((count + 1))
        [ $((count % 8)) -ne 0 ] || wait
      else
        plain+=("$file")
      fi
    done
    wait
    for ((i = 0; i < count; i++)); do
      cat "$logs/$i" >&2
    done
    [ -z "$logs" ] || rm -rf "$logs"
    [ "${#plain[@]}" -gt 0 ] || return 0
    set -- "${plain[@]}"
  fi
  if _try_fmt_batch rustfmt ${args[@]+"${args[@]}"} "$@"; then
    return 0
  fi

  for file in "$@"; do
    _checkrun_path_dir dir "$file"
    _format_rustfmt "$file" "$dir" "$config_source" "$config_path" || true
  done
}

_format_taplo() {
  local file="$1" dir="$2" config_source="${3:-}" config_path="${4:-}" args=()
  command -v taplo &>/dev/null || return 0

  # taplo's config discovery starts from process cwd, so both project and
  # fallback selections from the registry are passed explicitly.
  [ -n "$config_path" ] && args=(--config "$config_path")
  # Patterns such as `exclude` count from where taplo starts.
  _run_fmt _checkrun_in_root "$file" taplo fmt ${args[@]+"${args[@]}"} "$file"
}

_format_biome() {
  local file="$1" dir="$2" config_source="${3:-}" config_path="${4:-}" args=() start
  command -v biome &>/dev/null || return 0

  # Biome accepts a config root directory, not the config file. The registry's
  # self-config guard returns `native` for the config file itself so we avoid
  # handing Biome the same root twice and triggering nested-root errors.
  if [ "$config_source" != "native" ] && [ -n "$config_path" ]; then
    args=(--config-path "$(dirname "$config_path")")
  fi
  _checkrun_biome_start_into start "$file" "$config_source"
  # `biome check --write --linter-enabled=false` runs formatter + assist
  # (organize imports etc.) but skips lint fixes. Autolint owns lint fixes so
  # save-time formatting never applies broader behavior-changing rewrites.
  # Biome skips lock files such as package-lock.json by itself, and calls it an
  # error when no other file is left.
  _run_fmt _checkrun_in "$start" biome check --write --linter-enabled=false --no-errors-on-unmatched \
    ${args[@]+"${args[@]}"} "$file"
}

_format_superhtml() {
  # Positional contract from _format_dispatch is (file, dir, config_source,
  # config_path). superhtml has no config knob — the rest are named-ignored so
  # the dispatch contract is visible.
  local file="$1" _dir="${2:-}" _config_source="${3:-}" _config_path="${4:-}"
  command -v superhtml &>/dev/null || return 0
  _run_fmt superhtml fmt "$file"
}

_format_buildifier() {
  # Same positional contract — buildifier has no per-dir/config knob.
  local file="$1" _dir="${2:-}" _config_source="${3:-}" _config_path="${4:-}"
  command -v buildifier &>/dev/null || return 0
  _run_fmt buildifier "$file"
}

_format_dockerfmt() {
  # Same positional contract — dockerfmt has no per-dir/config knob.
  local file="$1" _dir="${2:-}" _config_source="${3:-}" _config_path="${4:-}"
  command -v dockerfmt &>/dev/null || return 0
  _run_fmt dockerfmt -w "$file"
}

_format_nixfmt() {
  # Same positional contract — nixfmt has no config knob; it formats in place.
  local file="$1" _dir="${2:-}" _config_source="${3:-}" _config_path="${4:-}"
  command -v nixfmt &>/dev/null || return 0
  _run_fmt nixfmt "$file"
}

_format_buf() {
  # Same positional contract — buf discovers buf.yaml from the file's directory
  # tree automatically; no explicit config path is needed.
  local file="$1" _dir="${2:-}" _config_source="${3:-}" _config_path="${4:-}"
  command -v buf &>/dev/null || return 0
  _run_fmt buf format -w "$file"
}

_format_yamlfmt() {
  local file="$1" dir="$2" config_source="${3:-}" config_path="${4:-}" args=()
  command -v yamlfmt &>/dev/null || return 0

  # yamlfmt does not walk upward from the target file. The registry walk gives
  # us a cwd-independent config path, so pass project and fallback policies.
  [ -n "$config_path" ] && args=(-conf "$config_path")
  _run_fmt yamlfmt ${args[@]+"${args[@]}"} "$file"
}

_format_fish() {
  command -v fish_indent &>/dev/null || return 0
  _run_fmt fish_indent --write "$1"
}

_format_rumdl() {
  local file="$1" dir="$2" config_source="${3:-}" config_path="${4:-}" args=()
  command -v rumdl &>/dev/null || return 0

  # rumdl --fix doubles as a formatter: it auto-fixes markdown rule violations
  # without becoming a prose reflower. Keep project config native but point at
  # the fallback when the registry selected personal policy.
  if [ "$config_source" = "fallback" ] && [ -n "$config_path" ]; then
    args=(--config "$config_path")
  fi
  _run_fmt rumdl check --fix ${args[@]+"${args[@]}"} "$file"
}

_format_dispatch() {
  local adapter="$1" file="$2" filetype="$3" config_source="$4" config_path="$5"
  local dir
  _checkrun_path_dir dir "$file"

  # Adapter ids are the stable boundary between the registry and shell. This
  # case statement intentionally dispatches by adapter id only; filetype,
  # extension, basename, path-scope, and ignore decisions have already happened
  # inside the registry interpreter.
  case "$adapter" in
    biome-format) _format_biome "$file" "$dir" "$config_source" "$config_path" ;;
    buf-format) _format_buf "$file" "$dir" "$config_source" "$config_path" ;;
    buildifier-format) _format_buildifier "$file" "$dir" "$config_source" "$config_path" ;;
    clang-format) _format_clang "$file" "$dir" "$config_source" "$config_path" ;;
    cmake-format) _format_cmake "$file" "$dir" "$config_source" "$config_path" ;;
    dockerfmt) _format_dockerfmt "$file" "$dir" "$config_source" "$config_path" ;;
    fish-indent) _format_fish "$file" ;;
    gofumpt) _format_gofumpt "$file" "$dir" "$config_source" "$config_path" ;;
    goimports) _format_goimports "$file" "$dir" "$config_source" "$config_path" ;;
    google-java-format) _format_java "$file" "$dir" "$config_source" "$config_path" ;;
    nixfmt) _format_nixfmt "$file" "$dir" "$config_source" "$config_path" ;;
    php-cs-fixer) _format_php "$file" "$dir" "$config_source" "$config_path" ;;
    rubocop-format) _format_ruby "$file" "$dir" "$config_source" "$config_path" ;;
    ruff-format) _format_ruff "$file" "$dir" "$config_source" "$config_path" ;;
    rumdl-format) _format_rumdl "$file" "$dir" "$config_source" "$config_path" ;;
    rustfmt) _format_rustfmt "$file" "$dir" "$config_source" "$config_path" ;;
    shfmt) _format_sh "$file" "$dir" "" "$config_source" "$config_path" ;;
    shfmt-zsh) _format_sh_zsh "$file" "$dir" "$config_source" "$config_path" ;;
    stylua) _format_stylua "$file" "$dir" "$config_source" "$config_path" ;;
    superhtml-format) _format_superhtml "$file" "$dir" "$config_source" "$config_path" ;;
    taplo-format) _format_taplo "$file" "$dir" "$config_source" "$config_path" ;;
    yamlfmt) _format_yamlfmt "$file" "$dir" "$config_source" "$config_path" ;;
    *)
      echo "autoformat: unknown formatter adapter: $adapter" >&2
      return 125
      ;;
  esac
}

_format_one_with_plan() {
  # Dispatch a pre-built plan file. Split out of _format_one so the parent
  # process can pre-plan many files in a single Python call (see
  # _autoformat_pre_plan). The source file path is carried inside each plan
  # record, so this helper only needs the plan location.
  #
  # An empty plan file means "no formatter steps" (unsupported / ignored) —
  # return cleanly so missing-tool hosts can still save-on-edit those files.
  local plan_file="$1"
  local path filetype _phase adapter config_source config_path dispatch_rc

  [ -s "$plan_file" ] || return 0

  while IFS= read -r -d '' path &&
    IFS= read -r -d '' filetype &&
    IFS= read -r -d '' _phase &&
    IFS= read -r -d '' adapter &&
    IFS= read -r -d '' config_source &&
    IFS= read -r -d '' config_path; do
    # Formatter failures are advisory by design: `_run_fmt` surfaces useful
    # stderr, and the save hook continues with exit 0. Unknown adapter ids are
    # different from backend failures: they mean Checkrun's registry and shell
    # boundary drifted. Use a private sentinel instead of 127 so a missing
    # backend command cannot be mistaken for a broken registry.
    _format_dispatch "$adapter" "$path" "$filetype" "$config_source" "$config_path"
    dispatch_rc=$?
    if [ "$dispatch_rc" -eq 125 ]; then
      break
    fi
  done <"$plan_file"

  [ "${dispatch_rc:-0}" -eq 125 ] && return "$dispatch_rc"
  return 0
}

_format_one() {
  # Plan one file inline (one Python invocation per call) and dispatch. Used
  # when _autoformat_pre_plan is unavailable (mktemp/tmpdir broken) or as the
  # explicit single-file API. Successful pre-planning uses the same dispatcher
  # for one file and the bounded multi-file runner for larger inputs.
  local file="$1" plan_file rc

  [ -z "$file" ] && return 0

  # Planning is the one place where filename, extension, shebang, path scope,
  # ignore files, and config-policy discovery are allowed to interact. Keeping
  # that work out of shell dispatch prevents the old metadata-vs-execution
  # drift from returning in a second table.
  plan_file=$(_checkrun_tempfile) || {
    echo "autoformat: could not create registry plan temp file" >&2
    return 1
  }
  _checkrun_registry shell-plan --phase format -- "$file" >"$plan_file"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    _checkrun_remove "$plan_file"
    return "$rc"
  fi

  _format_one_with_plan "$plan_file"
  rc=$?
  _checkrun_remove "$plan_file"
  return "$rc"
}

_format_batch_group() {
  local adapter="$1" filetype="$2" config_source="$3" config_path="$4" dispatch_rc
  shift 4

  if [ "$#" -eq 1 ]; then
    _format_dispatch "$adapter" "$1" "$filetype" "$config_source" "$config_path"
    dispatch_rc=$?
    [ "$dispatch_rc" -eq 125 ] && return "$dispatch_rc"
    return 0
  fi

  case "$adapter" in
    clang-format) _format_clang_batch "$config_source" "$config_path" "$@" ;;
    ruff-format) _format_ruff_batch "$config_source" "$config_path" "$@" ;;
    rustfmt) _format_rustfmt_batch "$config_source" "$config_path" "$@" ;;
    shfmt) _format_sh_batch "" "$config_source" "$config_path" "$@" ;;
    shfmt-zsh) _format_sh_batch zsh "$config_source" "$config_path" "$@" ;;
    stylua) _format_stylua_batch "$config_source" "$config_path" "$@" ;;
    *)
      for file in "$@"; do
        _format_dispatch "$adapter" "$file" "$filetype" "$config_source" "$config_path"
        dispatch_rc=$?
        [ "$dispatch_rc" -eq 125 ] && return "$dispatch_rc"
      done
      ;;
  esac
}

_autoformat_run_preplanned() {
  local plan_dir="$1" plan_count="$2" idx=0 rc=0 dispatch_rc
  local path filetype adapter config_source config_path record_count
  local record_path record_filetype _record_phase record_adapter record_source record_config
  local candidate_scope=""
  # Batchable plans are grouped by (adapter, config, scope) across the
  # whole input instead of batching consecutive runs only: sorted VCS order
  # interleaves adapters, so consecutive batching degrades to one dispatch per
  # file on mixed changes. Buckets dispatch in first-seen order with the same
  # 64-file chunks and the same rc merge; formatting is per-file independent,
  # so only dispatch grouping changes, never file results. Indexed arrays with
  # a linear key search keep this compatible with Bash 3.2 (no assoc arrays).
  local -a _af_adapter=() _af_filetype=() _af_source=() _af_config=()
  local -a _af_scope=() _af_path=() _af_bucket=()
  local -a _bucket_adapter=() _bucket_filetype=() _bucket_source=()
  local -a _bucket_config=() _bucket_scope=() _bucket_done=()
  local -a _bucket_files=() _bucket_chunk=()
  local bucket candidate member start

  # Pass 1: read every plan once and assign buckets. A -1 bucket dispatches
  # through the established per-file path in input position; -2 skips an empty
  # plan exactly like the historical loop did.
  while [ "$idx" -lt "$plan_count" ]; do
    if [ ! -s "$plan_dir/$idx.plan" ]; then
      _af_bucket[idx]="-2"
      idx=$((idx + 1))
      continue
    fi
    path="" adapter="" record_count=0
    while IFS= read -r -d '' record_path &&
      IFS= read -r -d '' record_filetype &&
      IFS= read -r -d '' _record_phase &&
      IFS= read -r -d '' record_adapter &&
      IFS= read -r -d '' record_source &&
      IFS= read -r -d '' record_config; do
      record_count=$((record_count + 1))
      if [ "$record_count" -eq 1 ]; then
        path="$record_path"
        filetype="$record_filetype"
        adapter="$record_adapter"
        config_source="$record_source"
        config_path="$record_config"
      fi
    done <"$plan_dir/$idx.plan"

    candidate_scope=""
    case "$adapter" in
      rustfmt) _checkrun_path_dir candidate_scope "$path" ;;
      # These start in the root of their files, so one start serves one root.
      ruff-format | stylua) _checkrun_root_into candidate_scope "$path" ;;
    esac
    _af_adapter[idx]="$adapter"
    _af_filetype[idx]="$filetype"
    _af_source[idx]="$config_source"
    _af_config[idx]="$config_path"
    _af_scope[idx]="$candidate_scope"
    _af_path[idx]="$path"
    if [[ "$adapter" =~ ^(clang-format|ruff-format|rustfmt|shfmt|shfmt-zsh|stylua)$ ]] &&
      [ "$record_count" -eq 1 ]; then
      bucket=-1
      for ((candidate = 0; candidate < ${#_bucket_adapter[@]}; candidate++)); do
        if [ "$adapter" = "${_bucket_adapter[candidate]}" ] &&
          [ "$config_source" = "${_bucket_source[candidate]}" ] &&
          [ "$config_path" = "${_bucket_config[candidate]}" ] &&
          [ "$candidate_scope" = "${_bucket_scope[candidate]}" ]; then
          bucket=$candidate
          break
        fi
      done
      if [ "$bucket" -eq -1 ]; then
        bucket=${#_bucket_adapter[@]}
        _bucket_adapter[bucket]="$adapter"
        _bucket_filetype[bucket]="$filetype"
        _bucket_source[bucket]="$config_source"
        _bucket_config[bucket]="$config_path"
        _bucket_scope[bucket]="$candidate_scope"
        _bucket_done[bucket]=0
      fi
      _af_bucket[idx]="$bucket"
    else
      _af_bucket[idx]="-1"
    fi
    idx=$((idx + 1))
  done

  # Pass 2: dispatch each bucket once at first sight, keeping singletons in
  # input position. Members stay in input order inside every 64-file chunk.
  idx=0
  while [ "$idx" -lt "$plan_count" ]; do
    bucket="${_af_bucket[idx]}"
    if [ "$bucket" = "-2" ]; then
      idx=$((idx + 1))
      continue
    fi
    if [ "$bucket" = "-1" ]; then
      _format_one_with_plan "$plan_dir/$idx.plan" || {
        dispatch_rc=$?
        rc=$dispatch_rc
      }
      idx=$((idx + 1))
      continue
    fi
    if [ "${_bucket_done[bucket]}" -eq 0 ]; then
      _bucket_done[bucket]=1
      _bucket_files=()
      for ((member = 0; member < plan_count; member++)); do
        if [ "${_af_bucket[member]}" = "$bucket" ]; then
          _bucket_files+=("${_af_path[member]}")
        fi
      done
      start=0
      while [ "$start" -lt "${#_bucket_files[@]}" ]; do
        _bucket_chunk=("${_bucket_files[@]:$start:64}")
        _format_batch_group "${_bucket_adapter[bucket]}" "${_bucket_filetype[bucket]}" \
          "${_bucket_source[bucket]}" "${_bucket_config[bucket]}" \
          "${_bucket_chunk[@]}" || rc=$?
        start=$((start + 64))
      done
    fi
    idx=$((idx + 1))
  done
  return "$rc"
}

_autoformat_pre_plan() {
  # Plan many files in a single Python invocation. Writes `<index>.plan` per
  # input file into a fresh dir whose path is echoed on stdout for the caller
  # to capture. Returns non-zero (and removes the dir) if the planner itself
  # fails — empty per-file plans are legitimate skips, not failures.
  local out_dir rc
  out_dir=$(mktemp -d "${TMPDIR:-/tmp}/autoformat-plans.XXXXXX") || return 125
  _checkrun_registry shell-plan --output-dir "$out_dir" --phase format -- "$@"
  rc=$?
  if [ "$rc" -ne 0 ]; then
    rm -rf "$out_dir"
    return "$rc"
  fi
  printf '%s\n' "$out_dir"
}

_autoformat_main() {
  local arg rc=0

  for arg in "$@"; do
    case "$arg" in
      -h | --help)
        _autoformat_usage
        return 0
        ;;
    esac
  done

  # `--` only separates options from files. Left in, it counts as a second file.
  [ "${1:-}" = "--" ] && shift
  # The variable names one file, so it cannot be about several.
  [ "$#" -eq 1 ] || unset CHECKRUN_FORMAT_AS

  # Zero file args is a successful no-op — exit before checking yq so a host
  # missing Python or yq doesn't error on commands that wouldn't have run anything
  # anyway (e.g. `autoformat $(get-changed-files)` with an empty result).
  [ "$#" -eq 0 ] && return 0

  _checkrun_use_mise_paths

  if ! command -v yq >/dev/null 2>&1; then
    # Preserve path-policy error precedence on this exceptional path. Normal
    # edit-hook calls let the registry planner resolve it without a duplicate
    # interpreter startup.
    _checkrun_config_dir >/dev/null || return
    echo "autoformat: yq is required" >&2
    return 1
  fi

  # Pre-plan all files in one Python invocation, then dispatch each file from
  # its pre-built plan. Most adapters remain sequential because some operate on
  # shared project caches. Equivalent shfmt, Stylua, Ruff, and clang-format
  # plans use bounded multi-file invocations grouped across the whole input;
  # Stylua and Ruff files must also share a root, and rustfmt files a source
  # directory, so that one Cargo edition applies to the whole batch. Buckets
  # dispatch in first-seen order and every other ordering boundary is retained.
  # If the batch scratch directory cannot be created, fall back to per-file
  # planning. A registry failure is authoritative and must not be retried just
  # to repeat its diagnostic. We can pass "$@" directly because any -h/--help
  # arg returned above.
  local plan_dir="" plan_rc=0
  plan_dir=$(_autoformat_pre_plan "$@") || plan_rc=$?
  if [ "$plan_rc" -eq 0 ]; then
    if [ "$#" -eq 1 ]; then
      _format_one_with_plan "$plan_dir/0.plan" || rc=$?
    else
      _autoformat_run_preplanned "$plan_dir" "$#" || rc=$?
    fi
    _checkrun_report_missing "$plan_dir" >&2
    rm -rf "$plan_dir"
  elif [ "$plan_rc" -eq 125 ]; then
    for file in "$@"; do
      _format_one "$file" || rc=$?
    done
  else
    rc=$plan_rc
  fi

  return "$rc"
}
