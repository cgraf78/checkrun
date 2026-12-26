# shellcheck shell=bash
# Start tools that mise manages without going through mise.
#
# A mise shim is a link to mise itself, which looks up the tool's version and
# then starts it. mise is a file of several hundred megabytes, and macOS can
# take over 0.1 seconds to start one that large, much longer than the formatters
# behind it need. An edit hook runs one or two of them on every save.
#
# So ask mise once where its tools are, keep the answer, and put those
# directories before the shims on PATH, as `mise activate` does.
#
# This must never pick another version than the shim. It does not repeat mise's
# rules for that: wherever anything but a plain global `config.toml` and its lock
# file could have a say, the shims stay in charge.

# Succeed when mise may take settings from the environment.
_checkrun_mise_environment() {
  local name
  for name in ${!MISE_@}; do
    # `mise activate` sets this one, and it changes no version.
    [[ $name == MISE_SHELL ]] || return 0
  done
  return 1
}

# Succeed when there are global settings beside config.toml and mise.lock in $1.
_checkrun_mise_more_settings() {
  local global=$1 file
  for file in /etc/mise "$global"/conf.d "$global"/*.toml "$global"/*.lock; do
    [[ $file == "$global/config.toml" || $file == "$global/mise.lock" || ! -e $file ]] || return 0
  done
  return 1
}

# Succeed when a directory from the current one up to the root may configure
# mise for the tools that start there. $1 is the global configuration directory,
# which a walk up through $HOME passes too.
#
# This tests fixed names only: a pattern would list every directory on the way,
# which is slow. Files named for an environment, as `mise.ci.toml`, count only
# with MISE_ENV or a `.miserc.toml`.
_checkrun_mise_project() {
  local global=$1 dir candidate
  # mise sees the physical directory, whatever link led here.
  dir=$(pwd -P) || return 0
  while :; do
    for candidate in "$dir"/{.tool-versions,.mise} "$dir"/{,.config/}{,.}miserc{,.local}.toml \
      "$dir"/{,.,.config/}mise{,.local}.toml "$dir"/mise/{config,mise}{,.local}.toml \
      "$dir"/mise/conf.d; do
      [[ ! -e $candidate ]] || return 0
    done
    candidate=$dir/.config/mise
    [[ ! -e $candidate || $candidate -ef $global ]] || return 0
    [[ -n $dir && $dir != / ]] || return 1
    dir=${dir%/*}
  done
}

# Succeed when file $1 is newer than everything that the answer depends on: the
# settings in directory $2 and the versions in $3. Needs no process.
_checkrun_mise_newer() {
  local file=$1 global=$2 installs=$3 input
  for input in "$global"{,/config.toml,/mise.lock} "$installs" "$installs"/*; do
    [[ ! -e $input || $file -nt $input ]] || return 1
  done
}

# Ask mise and keep the answer in $1: the line $2, which says what it is for,
# and then one directory per line. Without directories, also when mise fails,
# the shims stay in charge until something changes, so that no save asks again
# in vain. Fails when no new answer could be kept.
_checkrun_mise_ask() {
  local kept=$1 identity=$2 global=$3 installs=$4 temporary stamp paths="" variables="" files="" rc=1
  local mise shim
  # Off PATH, a shim says where mise is: it is a link to it. An empty answer
  # because mise was not found would slow down everyone who can find it.
  mise=$(command -v mise) || {
    for shim in "${installs%/*}"/shims/*; do
      [[ -L $shim && -x $shim ]] && mise=$(readlink "$shim") && break
    done
    [[ $mise == /* ]] || return 1
  }
  mkdir -p "${kept%/*}" 2>/dev/null || return 1
  # As old as the question: a change while mise answers must count as newer.
  stamp=$(mktemp "$kept.XXXXXX" 2>/dev/null) || return 1
  # With a file from the future, no answer could be kept.
  if _checkrun_mise_newer "$stamp" "$global" "$installs" &&
    temporary=$(mktemp "$kept.XXXXXX" 2>/dev/null); then
    # A shim uses what is installed too, and does not ask the network first.
    paths=$(MISE_OFFLINE=1 "$mise" bin-paths 2>/dev/null) &&
      variables=$(MISE_OFFLINE=1 "$mise" env -s bash 2>/dev/null) &&
      files=$(MISE_OFFLINE=1 "$mise" settings get idiomatic_version_file_enable_tools 2>/dev/null) ||
      paths=
    # A shim also sets the variables that the settings name, versions can come
    # from files such as `.python-version`, and a template can read anything.
    # Only the shims know those.
    while IFS= read -r variables; do
      [[ -z $variables || $variables == "export PATH="* ]] || paths=
    done <<<"$variables"
    [[ $files == "[]" ]] || paths=
    files=$(cat "$global/config.toml" 2>/dev/null)
    [[ $files != *"{{"* && $files != *"{%"* && $files != *"_.path"* ]] || paths=
    printf '%s\n' "$identity" ${paths:+"$paths"} >"$temporary" &&
      touch -r "$stamp" "$temporary" && mv -f "$temporary" "$kept" && rc=0
    rm -f "$temporary"
  fi
  rm -f "$stamp"
  return "$rc"
}

# Put directories $1, each with a colon after it, on PATH: after the caller's own
# directories and before the first one of the system, as in a login shell.
_checkrun_add_tool_paths() {
  local rest=$PATH before="" dir
  while [[ -n $rest ]]; do
    dir=${rest%%:*}
    case $dir in
      /bin | /sbin | /usr/bin | /usr/sbin | /usr/local/bin | /usr/local/sbin | \
        /opt/homebrew/bin | /opt/homebrew/sbin) break ;;
    esac
    before+=$dir:
    [[ $rest == *:* ]] || rest=""
    rest=${rest#*:}
  done
  dir=$before$1$rest
  PATH=${dir%:}
}

# Put the directories of mise's tools before its shims on PATH. A process that no
# login shell started, such as an app server or a timer, has no shims there: all
# of these tools would be missing, or be old ones of the system. It gets the
# directories alone. They hold only what is installed, while a shim whose tool is
# gone would fail, and block where a missing tool must not. CHECKRUN_SHIM_PATH
# keeps the PATH from before, for tools that start in another directory.
_checkrun_use_mise_paths() {
  local data=${XDG_DATA_HOME:-${HOME:-}/.local/share}/mise
  local global=${XDG_CONFIG_HOME:-${HOME:-}/.config}/mise
  local shims=$data/shims kept line="" direct="" identity="" have_shims=1

  # Without PATH in the environment, only this shell would know its default.
  export PATH
  # shellcheck disable=SC2034 # linters/build.sh reads it.
  CHECKRUN_SHIM_PATH=$PATH
  # Whoever needs HOME reports that it is missing.
  [[ -n ${HOME:-} && $shims == /* ]] || return 0
  if [[ ":$PATH:" != *":$shims:"* ]]; then
    [[ -d $shims ]] || return 0
    have_shims=0
  fi
  ! _checkrun_mise_environment || return 0
  ! _checkrun_mise_more_settings "$global" || return 0
  ! _checkrun_mise_project "$global" || return 0

  kept=${XDG_CACHE_HOME:-$HOME/.cache}/checkrun/mise-paths
  [[ ! -f $kept || ! -O $kept ]] || {
    IFS= read -r identity
    IFS= read -r line
  } <"$kept"
  # An answer without tools can come from a failure. Only shims make up for that.
  [[ $have_shims -eq 1 || -n $line ]] || identity=""
  if [[ $identity != "$shims $global" ]] ||
    ! _checkrun_mise_newer "$kept" "$global" "$data/installs"; then
    _checkrun_mise_ask "$kept" "$shims $global" "$global" "$data/installs" || return 0
    [[ -f $kept && -O $kept ]] || return 0
  fi
  {
    IFS= read -r identity
    [[ $identity == "$shims $global" ]] || return 0
    while IFS= read -r line; do
      [[ $line == /* && $line != *:* && -d $line ]] || return 0
      direct+=$line:
    done
  } <"$kept"
  line=":$PATH:"
  if [[ $have_shims -eq 0 ]]; then
    [[ -z $direct || $line == *":$direct"* ]] || _checkrun_add_tool_paths "$direct"
    # shellcheck disable=SC2034 # linters/build.sh reads it.
    CHECKRUN_SHIM_PATH=$PATH
    return 0
  fi
  # Nothing to add, or a command that already runs below another one of these.
  [[ -n $direct && $line != *":$direct$shims:"* ]] || return 0
  line=${line/":$shims:"/":$direct$shims:"}
  line=${line#:}
  PATH=${line%:}
}
