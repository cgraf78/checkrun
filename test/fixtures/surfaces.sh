#!/usr/bin/env bash
# Write a repository of samples that every surface has to treat alike: the
# commands from any folder, an edit hook, a commit gate, CI and an editor.
#
# usage: surfaces.sh DIRECTORY
#
# DIRECTORY/repo is the repository. Each file is a case in which surfaces once
# differed, or a language with a linter of its own.
#
# DIRECTORY/findings names what `lint` finds, one line per finding: path, line,
# source and code, sorted, separated by tabs.
#
# DIRECTORY/config can be the shared config. It has no schemas, so do not set
# CHECKRUN_SCHEMA_POLICY_REQUIRED with it.
#
# A script writes the samples because no commit gate lets such files pass.

set -euo pipefail

[ "$#" -eq 1 ] || {
  printf 'usage: surfaces.sh DIRECTORY\n' >&2
  exit 2
}
mkdir -p "$1/repo" "$1/config"
# A shared config, for a caller that has none of its own.
printf '[lint]\nselect = ["E", "F", "I"]\n' >"$1/config/ruff.toml"
cd "$1/repo"
set -- "$(cd .. && pwd)"
git init --quiet

write() {
  mkdir -p "$(dirname "$1")"
  cat >"$1"
}

# A project's own config lies in the root, the file does not.
write stylua.toml <<'EOF'
indent_type = "Spaces"
indent_width = 3
EOF
write lua/deep/indent.lua <<'EOF'
local x = 1
if x then
print(1)
end
EOF
write .taplo.toml <<'EOF'
exclude = ["vendor/**"]
EOF
write vendor/kept.toml <<'EOF'
a   =   1
EOF
write conf/changed.toml <<'EOF'
a   =   1
EOF

# `own` is a package of this repository only for a Ruff that starts in the root.
write own/__init__.py </dev/null
write python/deep/imports.py <<'EOF'
import os
import sys

import own

print(os, sys, own)
EOF
write python/deep/finding.py <<'EOF'
import os

x = 1
if x == None:
    pass
EOF

# Programs without an extension.
write bin/python-program <<'EOF'
#!/usr/bin/env -S python3 -I
import os
x=1
EOF
write bin/shell-program <<'EOF'
#!/usr/bin/env sh
if [ -n "$1" ]; then
echo $1
fi
EOF

# The sourced file is named from the root, and the project wants it followed.
write .shellcheckrc <<'EOF'
external-sources=true
EOF
write shell/lib/names.sh <<'EOF'
# shellcheck shell=bash
name=value
export name
EOF
write shell/deep/sources.sh <<'EOF'
#!/usr/bin/env bash
# shellcheck source=shell/lib/names.sh
. "$1"
echo $2
EOF

# Both lists of accepted words apply. In two pieces, so that this script has no
# misspelled word itself.
own_word=te_h wrong_word=recie_ve
write .typos.toml <<EOF
[default.extend-words]
${own_word/_/} = "${own_word/_/}"
EOF
write words.txt <<EOF
${own_word/_/}
${wrong_word/_/}
EOF

# Languages whose editors have a server or a linter of their own.
write conf/duplicate.yaml <<'EOF'
name: one
name: two
EOF
write .github/workflows/fault.yml <<'EOF'
name: Fault
on: push
permissions: {}
jobs:
  fault:
    runs-on: ubuntu-24.04
    steps:
      - run: echo "$VALUE"
        env:
          VALUE: ${{ nothing.here }}
EOF
write web/finding.js <<'EOF'
export function stop() {
  debugger;
}
EOF
write web/finding.css <<'EOF'
a {
  color: red;
  color: blue;
}
EOF
write docker/Dockerfile <<'EOF'
FROM debian:latest
EOF
write lua/deep/finding.lua <<'EOF'
print(missing_name)
EOF

# A name that looks like a build file.
write BUILD.md <<'EOF'
# Build
Run it.
EOF

LC_ALL=C sort >"$1/findings" <<EOF
.github/workflows/fault.yml	10	actionlint	expression
BUILD.md	1	rumdl	MD022
bin/python-program	2	ruff	F401
bin/python-program	2	ruff	I001
bin/shell-program	3	shellcheck	SC2086
conf/duplicate.yaml	2	yamllint	key-duplicates
docker/Dockerfile	1	hadolint	DL3007
lua/deep/finding.lua	1	selene	undefined_variable
python/deep/finding.py	1	ruff	F401
python/deep/finding.py	4	ruff	E711
shell/deep/sources.sh	4	shellcheck	SC2086
web/finding.css	3	biome	lint/suspicious/noDuplicateProperties
web/finding.js	2	biome	lint/suspicious/noDebugger
words.txt	2	typos	${wrong_word/_/}
EOF
