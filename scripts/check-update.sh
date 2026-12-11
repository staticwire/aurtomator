#!/usr/bin/env bash
#
# check-update.sh - Check a single package for upstream updates
#
# Usage: ./scripts/check-update.sh <package-name>

set -euo pipefail
SCRIPT_DIR=${BASH_SOURCE[0]%/*}
[[ "$SCRIPT_DIR" != "${BASH_SOURCE[0]}" ]] || SCRIPT_DIR=.
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
require_cmd yq
require_cmd vercmp

if [[ -z "${1:-}" ]]; then
  usage_line check-update "<package-name>" >&2
  exit 1
fi
PKG_NAME=$(package_arg "$1") || exit 1
readonly PKG_NAME
PKG_FILE="$(pkg_file "$PKG_NAME")"
readonly PKG_FILE

FLAGS=(.allow_downgrade .allow_version_jump .allow_missing_arch)
declare -A flag_tags=() flag_values=()
strategy="" current="" format="" dash_tag="" dash="" max_mb=""
reads=(strategy .strategy current '.current // ""' format '.pkgver_format // ""'
  dash_tag '.pkgver_dash | tag' dash .pkgver_dash max_mb '.upstream.max_answer_mb // ""')
for flag in "${FLAGS[@]}"; do
  reads+=("flag_tags[$flag]" "explode(.) | $flag | tag" "flag_values[$flag]" "explode(.) | $flag")
done
pkg_read "$PKG_FILE" "${reads[@]}" || exit 1
# The strategy names a script under strategies/, and a / or a . would leave it
if ! (LC_ALL=C && [[ "$strategy" =~ ^[A-Za-z0-9_][A-Za-z0-9_-]*$ ]]); then
  log_err "$PKG_NAME: strategy must be a plain name: ${strategy@Q}"
  exit 1
fi
# The run reads a flag that is no boolean as its default, true for allow_missing_arch
for flag in "${FLAGS[@]}"; do
  bool_from "$PKG_FILE" "$flag" "${flag_tags[$flag]}" "${flag_values[$flag]}" >/dev/null || exit 1
done
dash=$(dash_from "$dash_tag" "$dash")
# The strategy runs in a process of its own and reads the limit from here
MAX_ANSWER_MB=$(answer_mb_from "$max_mb") || exit 1
export MAX_ANSWER_MB

strategy_script="${AURTOMATOR_DIR}/strategies/${strategy}.sh"
if [[ ! -x "$strategy_script" ]]; then
  log_err "Strategy not found or not executable: $strategy_script"
  exit 1
fi

log_info "Checking $PKG_NAME (strategy: $strategy, current: ${current:-none})"

# The tokens outlive the run, and the other strategies parse answers of upstreams that they are no business of;
# GITLAB_TOKEN of a shell names no host, and gitlab-tag reads the token of its host
unset GITLAB_TOKEN
[[ "$strategy" == gitlab-tag ]] || unset "${!GITLAB_TOKEN_@}"
latest=$("$strategy_script" "$PKG_NAME") || {
  log_err "Strategy failed for $PKG_NAME"
  exit 1
}

if [[ -z "$latest" ]]; then
  log_err "Strategy returned empty version"
  exit 1
fi

latest=$(to_pkgver "$latest" "$dash" "$format")
if ! validate_pkgver "$latest"; then
  # to_pkgver leaves a dash only without pkgver_dash
  if [[ "$latest" == *-* ]]; then
    log_err "The version holds a dash: set 'pkgver_dash', or 'tag_version_regex' to leave such tags out"
  fi
  exit 1
fi

if [[ "$latest" == "$current" ]]; then
  log_ok "$PKG_NAME is up to date ($current)"
  exit 0
fi

if [[ -z "$current" ]]; then
  log_warn "$PKG_NAME: no current version set, latest is $latest"
else
  # vercmp prints -1, 0 or 1 and exits 0
  cmp=$(vercmp "$current" "$latest")
  if [[ "$cmp" -gt 0 ]]; then
    log_warn "$PKG_NAME: DOWNGRADE $current → $latest"
  else
    log_new "$PKG_NAME: update available $current → $latest"
  fi
fi

# stdout holds the version alone
echo "$latest"
