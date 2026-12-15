#!/usr/bin/env bash
#
# check-asset.sh - Print the value that a release asset name holds for a version, see
# https://aurtomator.dev/features/asset-values/
#
# Usage: ./scripts/check-asset.sh <package-name> <pkgver>
# Exit codes: 0 the value is on stdout, 1 failed, 3 pending

set -euo pipefail
SCRIPT_DIR=${BASH_SOURCE[0]%/*}
[[ "$SCRIPT_DIR" != "${BASH_SOURCE[0]}" ]] || SCRIPT_DIR=.
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
require_cmd yq

readonly PKG_NAME="${1:?Usage: check-asset.sh <package-name> <pkgver>}"
readonly PKGVER="${2:?Usage: check-asset.sh <package-name> <pkgver>}"
PKG_FILE="$(pkg_file "$PKG_NAME")"
readonly PKG_FILE

# How long a release or an asset may be missing, in seconds
readonly ASSET_WAIT=$((24 * 3600))

project=$(pkg_get "$PKG_FILE" '.upstream.project // ""')
asset_regex=$(pkg_get "$PKG_FILE" '.upstream.asset_regex // ""')
MAX_ANSWER_MB=$(max_answer_mb "$PKG_FILE") || exit 1

if [[ -z "$asset_regex" ]]; then
  log_err "$PKG_NAME has no 'upstream.asset_regex'"
  exit 1
fi

readonly API_DATE='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$'

# Exit with 3 while date $1 of the GitHub API lies less than ASSET_WAIT back, and with 1 after
# that or more than ASSET_WAIT ahead, with the reason on stderr; $2 names what is missing
wait_or_fail() {
  local now at
  if [[ ! "$1" =~ $API_DATE ]]; then
    log_err "Unexpected date from the GitHub API: ${1@Q}"
    exit 1
  fi
  now=$(date -u +%s)
  at=$(date -u -d "$1" +%s)
  if ((at - now > ASSET_WAIT)); then
    log_err "$PKG_NAME $PKGVER: $2, and its date $1 is more than $((ASSET_WAIT / 3600)) h ahead of now"
    exit 1
  fi
  if ((now - at < ASSET_WAIT)); then
    log_warn "$PKG_NAME $PKGVER: $2, pending for $((ASSET_WAIT / 3600)) h from $1"
    exit 3
  fi
  log_err "$PKG_NAME $PKGVER: $2, $((ASSET_WAIT / 3600)) h after $1"
  exit 1
}

tags=$(github_tags "$project") || {
  log_err "Failed to fetch tags for ${project}"
  exit 1
}
tag=$(version_tag "$PKG_FILE" "$PKGVER" <<<"$tags") || exit 1

api="https://api.github.com/repos/${project}"
err_file=$(mktemp)
trap 'rm -f "$err_file"' EXIT

# Print the release of tag $1; fail with 2 for a tag without a release and for a draft, which GitHub
# answers with 404, and http_get adds its message
release_of() {
  local not_found='returned error: 404(, .*)?$'
  github_api "${api}/releases/tags/$(url_path "$1")" 2>"$err_file" && return 0
  [[ "$(<"$err_file")" =~ $not_found ]] && return 2
  cat "$err_file" >&2
  log_err "Failed to read the release of tag $1 of ${project}"
  return 1
}

# Print the date of tag $1; commits/<ref> would also take a branch of that name, and annotated tags
# point at a tag object, which carries the time of the tag
tag_date() {
  local object="" date="" ref commit
  if ref=$(github_api "${api}/git/ref/tags/$(url_path "$1")"); then
    object=$(yq -p json -r '.object.type + " " + .object.sha' <<<"$ref")
    if [[ "$object" =~ ^tag\ ([0-9a-f]{40})$ ]] && ref=$(github_api "${api}/git/tags/${BASH_REMATCH[1]}"); then
      object=$(yq -p json -r '.object.type + " " + .object.sha' <<<"$ref")
      date=$(yq -p json -r '.tagger.date // ""' <<<"$ref")
    fi
  fi
  if [[ ! "$object" =~ ^commit\ ([0-9a-f]{40})$ ]]; then
    log_err "Failed to read the commit of tag $1 of ${project}"
    return 1
  fi
  if [[ -z "$date" ]]; then
    if ! commit=$(github_api "${api}/git/commits/${BASH_REMATCH[1]}"); then
      log_err "Failed to read the commit of tag $1 of ${project}"
      return 1
    fi
    date=$(yq -p json -r '.committer.date // ""' <<<"$commit")
  fi
  printf '%s\n' "$date"
}

# Set START to date $1 of PKGVER, or to the earlier date of the oldest version after current that
# the strategy takes, as upstream can publish versions less than ASSET_WAIT apart
wait_start() {
  local current strategy taken pairs tag pkgver line first release rc date=""
  local -a after=()
  START=$1
  current=$(pkg_get "$PKG_FILE" '.current // ""')
  [[ -n "$current" ]] || return 0
  strategy=$(pkg_get "$PKG_FILE" '.strategy // ""')
  taken=$tags
  if [[ "$strategy" == github-tag && -z "$(pkg_get "$PKG_FILE" '.upstream.tag_version_regex // ""')" ]]; then
    taken=$(release_tags "$tags")
  fi
  pairs=$(tag_pkgvers "$PKG_FILE" <<<"$taken") || return 1
  while IFS=$'\t' read -r tag pkgver; do
    [[ -n "$pkgver" ]] || continue
    (($(vercmp "$pkgver" "$current") > 0)) || continue
    (($(vercmp "$pkgver" "$PKGVER") < 0)) || continue
    after+=("$tag"$'\t'"$pkgver")
  done <<<"$pairs"
  # github-release takes no pre-release, and no tag without a release
  while ((${#after[@]} > 0)); do
    first=${after[0]}
    for line in "${after[@]}"; do
      (($(vercmp "${line#*$'\t'}" "${first#*$'\t'}") >= 0)) || first=$line
    done
    rc=0
    release=$(release_of "${first%%$'\t'*}") || rc=$?
    ((rc != 1)) || return 1
    if ((rc == 0)) && [[ "$strategy" != github-release || "$(yq -p json -r '.prerelease' <<<"$release")" != true ]]; then
      date=$(yq -p json -r '.published_at // ""' <<<"$release")
      break
    elif ((rc == 2)) && [[ "$strategy" != github-release ]]; then
      date=$(tag_date "${first%%$'\t'*}") || return 1
      break
    fi
    mapfile -t after < <(printf '%s\n' "${after[@]}" | grep -vxF -e "$first")
  done
  [[ -n "$date" ]] || return 0
  if [[ ! "$date" =~ $API_DATE ]]; then
    log_err "Unexpected date from the GitHub API: ${date@Q}"
    return 1
  fi
  [[ "$date" > "$START" ]] || START=$date
}

rc=0
release=$(release_of "$tag") || rc=$?
((rc != 1)) || exit 1
if ((rc == 2)); then
  date=$(tag_date "$tag") || exit 1
  wait_start "$date" || exit 1
  wait_or_fail "$START" "tag ${tag} has no release"
fi

published=$(yq -p json -r '.published_at // ""' <<<"$release")
mapfile -t names < <(yq -p json -r '.assets[].name' <<<"$release")
matches=()
values=()
for name in "${names[@]}"; do
  if [[ "$name" =~ $asset_regex ]]; then
    matches+=("$name")
    values+=("${BASH_REMATCH[1]}")
  fi
done
if ((${#matches[@]} > 1)); then
  log_err "${#matches[@]} assets of release ${tag} match 'upstream.asset_regex', expected one: ${matches[*]}"
  exit 1
fi
if ((${#matches[@]} == 0)); then
  wait_start "$published" || exit 1
  wait_or_fail "$START" "no asset of release ${tag} matches 'upstream.asset_regex'; its assets: ${names[*]}"
fi
validate_asset_value "${values[0]}" || exit 1
printf '%s\n' "${values[0]}"
