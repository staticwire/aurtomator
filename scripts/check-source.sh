#!/usr/bin/env bash
#
# check-source.sh - Print the commit of the tag of a version, of a fixed tag or of the given tag, and the
# fingerprint of its release assets, see https://aurtomator.dev/features/moved-sources/
#
# Usage: ./scripts/check-source.sh <package-name> <pkgver> [<tag>]
# Exit codes: 0 commit<TAB>assets<TAB>tag<TAB>names on stdout, assets empty for no fingerprint, names the asset
#   names of the release split by slashes, 1 failed

set -euo pipefail
SCRIPT_DIR=${BASH_SOURCE[0]%/*}
[[ "$SCRIPT_DIR" != "${BASH_SOURCE[0]}" ]] || SCRIPT_DIR=.
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
require_cmd yq

readonly PKG_NAME="${1:?Usage: check-source.sh <package-name> <pkgver> [<tag>]}"
readonly PKGVER="${2:?Usage: check-source.sh <package-name> <pkgver> [<tag>]}"
# verify gives the tag that the check run read, so both read one release
readonly GIVEN_TAG="${3:-}"
PKG_FILE="$(pkg_file "$PKG_NAME")"
readonly PKG_FILE

project="" regex="" replace="" dash_tag="" dash="" format="" max_mb="" strategy=""
pkg_read "$PKG_FILE" project '.upstream.project // ""' regex '.upstream.tag_version_regex // ""' \
  replace '.upstream.tag_version_replace // ""' dash_tag '.pkgver_dash | tag' dash .pkgver_dash \
  format '.pkgver_format // ""' max_mb '.upstream.max_answer_mb // ""' strategy '.strategy // ""' || exit 1
dash=$(dash_from "$dash_tag" "$dash")
MAX_ANSWER_MB=$(answer_mb_from "$max_mb") || exit 1
api="https://api.github.com/repos/${project}"
tag="" commit="" release="" twins=()
# Fixed tags give no version
fixed_rc=0
fixed_name=$(fixed_tag "$PKG_FILE") || fixed_rc=$?
((fixed_rc < 2)) || exit 1

# github_prefetch keeps the latest release of github-release packages with the commit of its tag
cached_file=""
if [[ -z "$fixed_name" && -z "$GIVEN_TAG" && -n "${AURTOMATOR_RUN_CACHE:-}" ]]; then
  cached_file=$(_github_cached "${api}/releases/latest")
fi
if [[ -n "$cached_file" && -f "$cached_file" ]]; then
  cached=$(<"$cached_file")
  tag=$(yq -p json -r '.tag_name // ""' <<<"$cached")
  if [[ -n "$tag" ]] && version=$(tag_versions "$regex" "$replace" <<<"$tag") && [[ -n "$version" ]] &&
    cached_pkgver=$(to_pkgver "$version" "$dash" "$format") && [[ "$cached_pkgver" == "$PKGVER" ]]; then
    commit=$(yq -p json -r '.tag_commit // ""' <<<"$cached")
    assets_tag=$(yq -p json -r '.assets | tag' <<<"$cached")
    [[ "$assets_tag" != "!!seq" ]] || release=$cached
  fi
fi

if [[ -z "$commit" ]]; then
  refs=$(github_tags "$project" commits) || {
    log_err "Failed to fetch tags for ${project}"
    exit 1
  }
  tag=${GIVEN_TAG:-$fixed_name}
  if [[ -z "$tag" ]]; then
    listed=$(cut -f2 <<<"$refs" | version_tag "$PKG_FILE" "$PKGVER" "$refs") || exit 1
    mapfile -t twins <<<"$listed"
    tag=${twins[0]}
  fi
  while IFS=$'\t' read -r sha name; do
    [[ "$name" != "$tag" ]] || commit=$sha
  done <<<"$refs"
  release=""
fi
if [[ ! "$commit" =~ ^[0-9a-f]{40}$ ]]; then
  log_err "Failed to read the commit of tag ${tag} of ${project}"
  exit 1
fi

if [[ -z "$release" ]]; then
  err_file=$(mktemp)
  trap 'rm -f "$err_file"' EXIT
  # GitHub answers 404 for a tag without a release and for a draft, and http_get adds its message
  not_found='returned error: 404(, .*)?$'
  ((${#twins[@]} > 0)) || twins=("$tag")
  release='{"assets": []}'
  # Tags of one commit give the first of them with a release, or the first, as in check-asset.sh
  for name in "${twins[@]}"; do
    path=$(url_path "$name") || exit 1
    if answer=$(github_api "${api}/releases/tags/$path" 2>"$err_file"); then
      release=$answer tag=$name
      break
    fi
    err=$(<"$err_file") || err=""
    if [[ ! "$err" =~ $not_found ]]; then
      cat "$err_file" >&2
      log_err "Failed to read the release of tag ${name} of ${project}"
      exit 1
    fi
  done
fi

# Print the lines name<TAB>digest of the assets of the release; github-asset follows the listed assets alone,
# and assets of fixed tags uploaded without a digest give their upload time
asset_lines() {
  local name line
  local -a listed
  if [[ -z "$fixed_name" ]]; then
    yq -p json -r '.assets[] | [.name, .digest // ""] | @tsv' <<<"$release"
    return
  elif [[ "$strategy" != github-asset ]]; then
    yq -p json -r '.assets[] | [.name, .digest // .updated_at // ""] | @tsv' <<<"$release"
    return
  fi
  output_lines listed pkg_get "$PKG_FILE" '.upstream.assets // [] | .[]' || return 1
  for name in "${listed[@]}"; do
    line=$(NAME=$name yq -p json -r '.assets[] | select(.name == strenv(NAME)) | [.name, .digest // .updated_at // ""] | @tsv' \
      <<<"$release") || return 1
    if [[ -z "$line" ]]; then
      log_err "Asset '${name}' not found in release '${tag}' of ${project}"
      return 1
    fi
    printf '%s\n' "$line"
  done
}

fingerprint=$(asset_lines | source_fingerprint) || {
  log_err "Failed to read the assets of release ${tag} of ${project}"
  exit 1
}
# Slashes split the names, so names with a slash or a control character stay out
asset_names=$(yq -p json -r '[.assets[].name | select(tag == "!!str") | select(test("^[^/[:cntrl:]]+$"))] | sort | join("/")' <<<"$release") || {
  log_err "Failed to read the asset names of release ${tag} of ${project}"
  exit 1
}
printf '%s\t%s\t%s\t%s\n' "$commit" "$fingerprint" "$tag" "$asset_names"
