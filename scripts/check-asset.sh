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

refs=$(github_tags "$project" commits) || {
  log_err "Failed to fetch tags for ${project}"
  exit 1
}
tags=$(cut -f2 <<<"$refs")
listed=$(version_tag "$PKG_FILE" "$PKGVER" "$refs" <<<"$tags") || exit 1
mapfile -t twins <<<"$listed"
tag=${twins[0]}

api="https://api.github.com/repos/${project}"
err_file=$(mktemp)
trap 'rm -f "$err_file"' EXIT

# Print the release of tag $1; fail with 2 for a tag without a release and for a draft, which GitHub
# answers with 404, and http_get adds its message
release_of() {
  local not_found='returned error: 404(, .*)?$' err path
  path=$(url_path "$1") || return 1
  github_api "${api}/releases/tags/$path" 2>"$err_file" && return 0
  err=$(<"$err_file") || err=""
  [[ "$err" =~ $not_found ]] && return 2
  cat "$err_file" >&2
  log_err "Failed to read the release of tag $1 of ${project}"
  return 1
}

# Print the date of tag $1; commits/<ref> would also take a branch of that name, and annotated tags
# point at a tag object, which carries the time of the tag
tag_date() {
  local object="" date="" ref commit path
  path=$(url_path "$1") || return 1
  if ref=$(github_api "${api}/git/ref/tags/$path"); then
    object=$(yq -p json -r '.object.type + " " + .object.sha' <<<"$ref")
    if [[ "$object" =~ ^tag\ ([0-9a-f]{40})$ ]] && ref=$(github_api "${api}/git/tags/${BASH_REMATCH[1]}"); then
      object=$(yq -p json -r '.object.type + " " + .object.sha' <<<"$ref")
      date=$(yq -p json -r '.tagger.date // ""' <<<"$ref") || return 1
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
    date=$(yq -p json -r '.committer.date // ""' <<<"$commit") || return 1
  fi
  printf '%s\n' "$date"
}

# Set START to date $1 of PKGVER, or to the earlier date of the oldest version after the newest one with
# its asset that the strategy takes, as upstream can publish versions less than ASSET_WAIT apart
wait_start() {
  local current strategy regex="" taken pairs tag pkgver line newest releases release prerelease name date now dated="" cmp epoch
  local -a after=() rest names=()
  START=$1
  current=$(pkg_get "$PKG_FILE" '.current // ""') || return 1
  [[ -n "$current" ]] || return 0
  strategy=$(pkg_get "$PKG_FILE" '.strategy // ""') || return 1
  taken=$tags
  [[ "$strategy" != github-tag ]] || regex=$(pkg_get "$PKG_FILE" '.upstream.tag_version_regex // ""') || return 1
  if [[ "$strategy" == github-tag && -z "$regex" ]]; then
    taken=$(release_tags "$tags") || return 1
  fi
  pairs=$(tag_pkgvers "$PKG_FILE" <<<"$taken") || return 1
  while IFS=$'\t' read -r tag pkgver; do
    [[ -n "$pkgver" ]] || continue
    cmp=$(vercmp "$pkgver" "$current") || return 1
    ((cmp > 0)) || continue
    cmp=$(vercmp "$pkgver" "$PKGVER") || return 1
    ((cmp < 0)) || continue
    after+=("$tag"$'\t'"$pkgver")
  done <<<"$pairs"
  ((${#after[@]} > 0)) || return 0
  # One list of the newest 100 releases and one tag date at most keep the REST_PER_CHECK of check-all.sh
  releases=$(github_api "${api}/releases?per_page=100") || {
    log_err "Failed to read the releases of ${project}"
    return 1
  }
  now=$(date -u +%s)
  # Newest first; github-release takes no pre-release, and no tag without a release
  while ((${#after[@]} > 0)); do
    newest=${after[0]}
    for line in "${after[@]}"; do
      cmp=$(vercmp "${line#*$'\t'}" "${newest#*$'\t'}") || return 1
      ((cmp <= 0)) || newest=$line
    done
    rest=()
    for line in "${after[@]}"; do
      [[ "$line" == "$newest" ]] || rest+=("$line")
    done
    after=("${rest[@]}")
    tag=${newest%%$'\t'*}
    date=""
    release=$(TAG=$tag yq -p json -o json -I0 'map(select(.tag_name == strenv(TAG) and .draft != true)) | .[0]' \
      <<<"$releases") || return 1
    prerelease=""
    if [[ "$release" != null && "$strategy" == github-release ]]; then
      prerelease=$(yq -p json -r '.prerelease' <<<"$release") || return 1
    fi
    if [[ "$release" != null && "$prerelease" != true ]]; then
      output_lines names yq -p json -r '.assets[].name' <<<"$release" || return 1
      for name in "${names[@]}"; do
        [[ ! "$name" =~ $asset_regex ]] || return 0
      done
      date=$(yq -p json -r '.published_at // ""' <<<"$release") || return 1
    elif [[ "$release" == null && "$strategy" != github-release && -z "$dated" ]]; then
      dated=1
      date=$(tag_date "$tag") || return 1
    fi
    [[ -n "$date" ]] || continue
    if [[ ! "$date" =~ $API_DATE ]]; then
      log_err "Unexpected date from the GitHub API: ${date@Q}"
      return 1
    fi
    [[ "$date" > "$START" ]] || START=$date
    # Older versions cannot shorten a wait that has run out
    epoch=$(date -u -d "$date" +%s) || return 1
    ((now - epoch < ASSET_WAIT)) || return 0
  done
}

# Tags of one commit give the first of them with a release, or the first, as in check-source.sh
for name in "${twins[@]}"; do
  rc=0
  release=$(release_of "$name") || rc=$?
  ((rc != 1)) || exit 1
  ((rc == 2)) || {
    tag=$name
    break
  }
done
if ((rc == 2)); then
  date=$(tag_date "$tag") || exit 1
  wait_start "$date" || exit 1
  wait_or_fail "$START" "tag ${tag} has no release"
fi

published=$(yq -p json -r '.published_at // ""' <<<"$release")
output_lines names yq -p json -r '.assets[].name' <<<"$release" || exit 1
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
