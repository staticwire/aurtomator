#!/usr/bin/env bash
# archpkg - Print the pkgver of an official Arch package, see
# https://aurtomator.dev/strategies/#archpkg

set -euo pipefail

readonly NAME="${1:?Usage: archpkg.sh <package-name>}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

# shellcheck source=../scripts/lib/common.sh
source "${SCRIPT_DIR}/../scripts/lib/common.sh"

pkg_file=$(pkg_file "$NAME")
archpkg_name=$(pkg_get "$pkg_file" '.upstream.archpkg // .name')
repos=(core extra multilib)
testing=$(pkg_bool "$pkg_file" .upstream.testing) || exit 1
if [[ "$testing" == true ]]; then
  repos+=(core-testing extra-testing multilib-testing)
fi

# The server reads a + in the query as a space, so it goes as %2B
search_url="https://archlinux.org/api/v1/packages/search/?name=${archpkg_name//+/%2B}"
# One line per entry: repo, epoch and pkgver
entries=$(http_get_json "$search_url" | yq -p json -o csv '.results[] | [.repo, .epoch, .pkgver]') || {
  echo "Failed to fetch Arch package info for ${archpkg_name}" >&2
  exit 1
}

# The newest entry of those repos by vercmp, which reads the epoch. The
# API promises no order of the entries.
found=false newest="" version=""
while IFS=, read -r repo epoch pkgver; do
  [[ " ${repos[*]} " == *" ${repo} "* ]] || continue
  found=true
  # Linux gives one argument 128 KiB at most
  cmp=$(vercmp "${epoch}:${pkgver}" "$newest" 2>/dev/null) || {
    echo "vercmp cannot compare the versions of ${archpkg_name}" >&2
    exit 1
  }
  if [[ "$cmp" == 1 ]]; then
    newest="${epoch}:${pkgver}"
    version="$pkgver"
  fi
done <<<"$entries"

if [[ "$found" == false ]]; then
  list="${repos[*]}"
  echo "Package not found in ${list// /, }: ${archpkg_name}" >&2
  exit 1
fi

if [[ -z "$version" ]]; then
  echo "No version found for ${archpkg_name}" >&2
  exit 1
fi

echo "$version"
