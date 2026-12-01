#!/usr/bin/env bash
#
# source.sh - The tag of a version and the fingerprint of its release assets, for moved sources
#
# Sourced by lib.sh, after common.sh.

# Print the tag among the tag names on stdin whose version gives pkgver $2 for package file $1, turned
# as check-update.sh turns the version of the strategy, or fail with the reason
version_tag() {
  local file="$1" pkgver="$2" project regex replace dash format tag pkgvers i
  local -a all_tags taken=() all_pkgvers found=()
  project=$(pkg_get "$file" '.upstream.project // ""')
  regex=$(pkg_get "$file" '.upstream.tag_version_regex // ""')
  replace=$(pkg_get "$file" '.upstream.tag_version_replace // ""')
  dash=$(pkgver_dash "$file")
  format=$(pkg_get "$file" '.pkgver_format // ""')
  mapfile -t all_tags
  for tag in "${all_tags[@]}"; do
    [[ -n "$regex" && ! "$tag" =~ $regex ]] || taken+=("$tag")
  done
  # tag_versions prints one line for each tag that the regex takes, so one call reads them all
  pkgvers=$(printf '%s\n' "${taken[@]}" | tag_versions "$regex" "$replace" |
    while IFS= read -r version; do to_pkgver "$version" "$dash" "$format"; done) || return 1
  mapfile -t all_pkgvers <<<"$pkgvers"
  for i in "${!taken[@]}"; do
    [[ "${all_pkgvers[i]:-}" != "$pkgver" ]] || found+=("${taken[i]}")
  done
  if ((${#found[@]} == 0)); then
    log_err "No tag of ${project} gives version ${pkgver}"
    return 1
  fi
  if ((${#found[@]} > 1)); then
    log_err "Tags ${found[*]} of ${project} all give version ${pkgver}; set 'upstream.tag_version_regex' to match one of them"
    return 1
  fi
  printf '%s\n' "${found[0]}"
}

# Print the sha256 of the lines name<TAB>digest on stdin in byte order, or nothing for no line
# or a line without digest
source_fingerprint() {
  local lines sum LC_ALL=C
  lines=$(sort) || return 1
  [[ -n "$lines" ]] || return 0
  ! grep -qvE $'^[^\t]+\t[^\t]+$' <<<"$lines" || return 0
  sum=$(printf '%s\n' "$lines" | sha256sum) || return 1
  printf '%s\n' "${sum%% *}"
}
