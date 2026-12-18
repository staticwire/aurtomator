#!/usr/bin/env bash
# state-only.sh [--branch] <new-yaml> <old-yaml> - Succeed when the package YAMLs differ only in the keys that a push
# writes, and in accept_moved only by its removal, which --branch counts only with a new current or current_source

set -euo pipefail

branch=""
if [[ "${1:-}" == --branch ]]; then
  branch=1
  shift
fi
drop='del(.current, .current_asset, .current_source, .last_updated, .arch_wait, .arch_out)'
pushed='[.current, .current_source]'
# Removals of accept_moved on the branch alone are the maintainer taking the accept back
has_accept=$(yq 'has("accept_moved")' "$1")
if [[ "$has_accept" != true ]]; then
  new_pushed=""
  old_pushed=""
  if [[ -n "$branch" ]]; then
    new_pushed=$(yq -o json -I0 "$pushed" "$1")
    old_pushed=$(yq -o json -I0 "$pushed" "$2")
  fi
  [[ -n "$branch" && "$new_pushed" == "$old_pushed" ]] || drop+=' | del(.accept_moved)'
fi
new=$(yq "$drop | ... comments=\"\"" "$1")
old=$(yq "$drop | ... comments=\"\"" "$2")
[[ "$new" == "$old" ]]
