#!/usr/bin/env bash
# state-only.sh <new-yaml> <old-yaml> - Succeed when the package YAMLs differ only in the keys that
# a push writes, and in accept_moved only by its removal

set -euo pipefail

drop='del(.current, .current_asset, .current_source, .last_updated, .arch_wait, .arch_out)'
new=$(yq 'has("accept_moved")' "$1")
[[ "$new" == true ]] || drop+=' | del(.accept_moved)'
new=$(yq "$drop | ... comments=\"\"" "$1")
old=$(yq "$drop | ... comments=\"\"" "$2")
[[ "$new" == "$old" ]]
