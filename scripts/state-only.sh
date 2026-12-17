#!/usr/bin/env bash
# state-only.sh <new-yaml> <old-yaml> - Succeed when the package YAMLs differ only in the keys that
# a push writes, and in accept_moved only by its removal along with a new current or current_source

set -euo pipefail

drop='del(.current, .current_asset, .current_source, .last_updated, .arch_wait, .arch_out)'
pushed='[.current, .current_source]'
# Removals of accept_moved alone are the maintainer taking the accept back
if [[ "$(yq 'has("accept_moved")' "$1")" != true &&
"$(yq -o json -I0 "$pushed" "$1")" != "$(yq -o json -I0 "$pushed" "$2")" ]]; then
  drop+=' | del(.accept_moved)'
fi
new=$(yq "$drop | ... comments=\"\"" "$1")
old=$(yq "$drop | ... comments=\"\"" "$2")
[[ "$new" == "$old" ]]
