#!/usr/bin/env bash
#
# source.sh - The tag of a version and the fingerprint of its release assets, for moved sources
#
# Sourced by lib.sh, after common.sh.

# Print a line of the tag and its pkgver, split by a tab, for each tag name on stdin that the
# tag_version_regex of package file $1 takes, turned as check-update.sh turns the version of the strategy
tag_pkgvers() {
  local file="$1" regex replace dash format tag pkgvers i
  local -a all_tags taken=() all_pkgvers
  regex=$(pkg_get "$file" '.upstream.tag_version_regex // ""') || return 1
  replace=$(pkg_get "$file" '.upstream.tag_version_replace // ""') || return 1
  dash=$(pkgver_dash "$file") || return 1
  format=$(pkg_get "$file" '.pkgver_format // ""') || return 1
  mapfile -t all_tags
  for tag in "${all_tags[@]}"; do
    [[ -n "$regex" && ! "$tag" =~ $regex ]] || taken+=("$tag")
  done
  # tag_versions prints one line for each tag that the regex takes, so one call reads them all
  pkgvers=$(printf '%s\n' "${taken[@]}" | tag_versions "$regex" "$replace" |
    while IFS= read -r version; do to_pkgver "$version" "$dash" "$format"; done) || return 1
  mapfile -t all_pkgvers <<<"$pkgvers"
  for i in "${!taken[@]}"; do
    printf '%s\t%s\n' "${taken[i]}" "${all_pkgvers[i]:-}"
  done
}

# Print the tag among the tag names on stdin whose version gives pkgver $2 for package file $1, or
# fail with the reason; tags of one commit all print, one per line, in the order of stdin
version_tag() {
  local file="$1" pkgver="$2" project pairs tag version sha one=""
  local -a found=()
  local -A wanted=() shas=()
  project=$(pkg_get "$file" '.upstream.project // ""')
  pairs=$(tag_pkgvers "$file") || return 1
  while IFS=$'\t' read -r tag version; do
    [[ "$version" != "$pkgver" ]] || found+=("$tag")
  done <<<"$pairs"
  if ((${#found[@]} == 0)); then
    log_err "No tag of ${project} gives version ${pkgver}"
    return 1
  fi
  # Tags of one commit in the lines commit<TAB>name of $3 give one source
  if ((${#found[@]} > 1)) && [[ -n "${3:-}" ]]; then
    for tag in "${found[@]}"; do
      wanted[$tag]=1
    done
    while IFS=$'\t' read -r sha tag; do
      [[ -z "${wanted[$tag]:-}" ]] || shas[$sha]=1
    done <<<"$3"
    ((${#shas[@]} != 1)) || one=1
  fi
  if ((${#found[@]} > 1)) && [[ -z "$one" ]]; then
    log_err "Tags ${found[*]} of ${project} all give version ${pkgver}; set 'upstream.tag_version_regex' to match one of them"
    return 1
  fi
  printf '%s\n' "${found[@]}"
}

# Succeed when source entry $1 of a .SRCINFO downloads from a GitHub release a file of one of the asset names $2,
# split by slashes; GitHub redirects www, latest/download and the old names of a renamed project
release_asset_source() {
  local url="${1#*::}" file name="" byte
  [[ "${url,,}" =~ ^https://(www\.)?github\.com/[^/]+/[^/]+/releases/(latest/)?download/ ]] || return 1
  file=${url%%[?#]*}
  file=${file##*/}
  # GitHub decodes the URL and ignores case before it looks up the name
  while [[ "$file" =~ ^([^%]*)%([0-9A-Fa-f]{2})(.*)$ ]]; do
    printf -v byte %b "\\x${BASH_REMATCH[2]}"
    name+=${BASH_REMATCH[1]}$byte
    file=${BASH_REMATCH[3]}
  done
  name+=$file
  [[ -n "$name" && "$name" != */* && "/${2,,}/" == *"/${name,,}/"* ]]
}

# Succeed when .SRCINFO $1 downloads one of the release assets of names $2, split by slashes
release_assets_used() {
  local entry entries
  [[ -n "$2" ]] || return 1
  entries=$(sed -n 's/^[[:space:]]*source\(_[A-Za-z0-9_]*\)\{0,1\} = //p' "$1") || return 1
  while IFS= read -r entry; do
    ! release_asset_source "$entry" "$2" || return 0
  done <<<"$entries"
  return 1
}

# Print the tag that holds every version of package file $1, of github-asset and of github-nightly
# on a fixed tag; exit code 1 for other packages, and 2 when yq fails
fixed_tag() {
  local tag strategy regex channel
  strategy=$(pkg_get "$1" '.strategy // ""') || return 2
  case "$strategy" in
    github-asset) tag=$(pkg_get "$1" '.upstream.tag // ""') || return 2 ;;
    github-nightly)
      regex=$(pkg_get "$1" '.upstream.nightly_tag_regex // ""') || return 2
      channel=$(pkg_get "$1" '.upstream.channel // ""') || return 2
      [[ -z "$regex" && -z "$channel" ]] || return 1
      tag=$(pkg_get "$1" '.upstream.nightly_tag // "nightly"') || return 2
      [[ "$tag" != latest && "$tag" != *-* ]] || return 1
      ;;
    *) return 1 ;;
  esac
  [[ -n "$tag" ]] || return 1
  printf '%s\n' "$tag"
}

# Print yes when package file $1 keeps its versions on a fixed tag, and no otherwise; fails when yq fails
fixed_tag_used() {
  local rc=0
  fixed_tag "$1" >/dev/null || rc=$?
  case $rc in
    0) echo yes ;;
    1) echo no ;;
    *) return 1 ;;
  esac
}

# Write current_source of package file $1 with commit $2, and with assets $3 where .SRCINFO $4 downloads
# one of the release assets of names $5; fixed tags move with each upload
source_record_write() {
  local commit=$2 assets="" fixed=no
  [[ -z "$3" ]] || fixed=$(fixed_tag_used "$1") || return 1
  if [[ "$fixed" == yes ]]; then
    commit="" assets=$3
  elif release_assets_used "$4" "$5"; then
    assets=$3
  fi
  C=$commit A=$assets yq -i '.current_source = ({"commit": strenv(C), "assets": strenv(A)} |
    with_entries(select(.value != "")))' "$1"
}

# Print the sha256 of the lines name<TAB>digest on stdin in byte order, or nothing for no line
# or a line without digest
source_fingerprint() {
  local lines sum
  local -x LC_ALL=C
  lines=$(sort) || return 1
  [[ -n "$lines" ]] || return 0
  ! grep -qvE $'^[^\t]+\t[^\t]+$' <<<"$lines" || return 0
  sum=$(printf '%s\n' "$lines" | sha256sum) || return 1
  printf '%s\n' "${sum%% *}"
}
