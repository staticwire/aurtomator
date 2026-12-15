#!/usr/bin/env bash
# pypi - Print the latest stable version of a package on PyPI, or the version that the newest
# release of upstream.pin_from pins it to, see https://aurtomator.dev/strategies/#pypi

set -euo pipefail

readonly NAME="${1:?Usage: pypi.sh <package-name>}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

# shellcheck source=../scripts/lib/common.sh
source "${SCRIPT_DIR}/../scripts/lib/common.sh"
# shellcheck source=../scripts/lib/pep440.sh
source "${SCRIPT_DIR}/../scripts/lib/pep440.sh"
# shellcheck source=../scripts/lib/requires.sh
source "${SCRIPT_DIR}/../scripts/lib/requires.sh"

# Print the version that PyPI gives for project $1, which names a yanked release when every release is yanked
pypi_version() {
  local fields version yanked
  fields=$(http_get_json "https://pypi.org/pypi/$1/json" | yq -p json -r '[.info.yanked // false, .info.version // ""] | @tsv') || {
    echo "Failed to fetch PyPI info for $1" >&2
    return 1
  }
  IFS=$'\t' read -r yanked version <<<"$fields"
  if [[ "$yanked" == true ]]; then
    echo "Every release of $1 on PyPI is yanked" >&2
    return 1
  fi
  printf '%s\n' "$version"
}

pkg_file=$(pkg_file "$NAME")
registry=$(pkg_get "$pkg_file" .upstream.registry)
pin_from=$(pkg_get "$pkg_file" '.upstream.pin_from // ""')

if [[ -n "$pin_from" ]]; then
  newest=$(pypi_version "$pin_from") || exit 1
  if [[ ! "$newest" =~ ^[A-Za-z0-9._+!-]+$ ]]; then
    echo "No version found on PyPI for ${pin_from}" >&2
    exit 1
  fi
  # The check job parses no release archive, so pin_from reads the metadata of a wheel alone
  headers=$(pypi_metadata "$pin_from" "$newest" wheels) || exit 1
  requires_pin "$headers" "$pin_from" "$registry"
  exit 0
fi

version=$(pypi_version "$registry") || exit 1

if [[ -z "$version" || "$version" == "null" ]]; then
  echo "No version found on PyPI for ${registry}" >&2
  exit 1
fi

echo "$version"
