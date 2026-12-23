#!/usr/bin/env bash
#
# verify-pkg.sh - Check the checksums of an update that update-pkg.sh --prepare made against its
# sources, after the checks of publish-pkg.sh; it never sources the PKGBUILD or runs makepkg
#
# Usage: ./scripts/verify-pkg.sh <package-name> <version> <prepared-dir> [--asset <value>] [--arch-out <arches>] [--rebuild] [--sources] [--source <commit> <assets>] [--source-tag <tag>]
# Exit codes: 0 verified, 1 failed or upstream gives other sources than --source, 3 the AUR moved since the
# prepare, 4 the AUR has the version, and a source of it has another checksum, which <prepared-dir>/moved names

set -euo pipefail
SCRIPT_DIR=${BASH_SOURCE[0]%/*}
[[ "$SCRIPT_DIR" != "${BASH_SOURCE[0]}" ]] || SCRIPT_DIR=.
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
require_cmd yq
require_cmd curl

readonly PKG_NAME="${1:?Usage: verify-pkg.sh <package-name> <version> <prepared-dir> [--asset <value>] [--arch-out <arches>] [--rebuild] [--sources] [--source <commit> <assets>] [--source-tag <tag>]}"
readonly VERSION="${2:?Usage: verify-pkg.sh <package-name> <version> <prepared-dir> [--asset <value>] [--arch-out <arches>] [--rebuild] [--sources] [--source <commit> <assets>] [--source-tag <tag>]}"
readonly PREPARED="${3:?Usage: verify-pkg.sh <package-name> <version> <prepared-dir> [--asset <value>] [--arch-out <arches>] [--rebuild] [--sources] [--source <commit> <assets>] [--source-tag <tag>]}"
shift 3
ASSET=""
ARCH_EDIT=""
ARCH_OUT=""
SOURCES=""
SOURCE=""
SOURCE_COMMIT=""
SOURCE_ASSETS=""
SOURCE_TAG=""
REBUILD=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --sources)
      SOURCES=1
      shift
      ;;
    --source)
      if [[ $# -lt 3 || ! "$2" =~ ^[0-9a-f]{40}$ || ! "$3" =~ ^([0-9a-f]{64})?$ ]]; then
        log_err "'--source' needs a commit of 40 lowercase hex digits and assets of 64 or none"
        exit 1
      fi
      SOURCE=1
      SOURCE_COMMIT="$2"
      SOURCE_ASSETS="$3"
      shift 3
      ;;
    --source-tag)
      if [[ -z "${2:-}" || "$2" == *$'\t'* ]] || has_control "$2"; then
        log_err "'--source-tag' needs a tag without control characters"
        exit 1
      fi
      SOURCE_TAG="$2"
      shift 2
      ;;
    --rebuild)
      REBUILD=1
      shift
      ;;
    --asset)
      if [[ -z "${2:-}" ]]; then
        log_err "'--asset' needs a value"
        exit 1
      fi
      ASSET="$2"
      shift 2
      ;;
    --arch-out)
      if [[ $# -lt 2 ]]; then
        log_err "'--arch-out' needs a list of arches, which may be empty"
        exit 1
      fi
      ARCH_EDIT=1
      ARCH_OUT="$2"
      shift 2
      ;;
    *)
      log_err "Unknown option: $1"
      exit 1
      ;;
  esac
done
readonly ASSET ARCH_EDIT ARCH_OUT SOURCES SOURCE SOURCE_COMMIT SOURCE_ASSETS SOURCE_TAG REBUILD
validate_pkgver "$VERSION" || exit 1
if ! arch_list_ok "$ARCH_OUT"; then
  log_err "'--arch-out' must name arches other than 'x86_64', separated by single spaces: ${ARCH_OUT@Q}"
  exit 1
fi
PKG_FILE="$(pkg_file "$PKG_NAME")"
readonly PKG_FILE
ASSET_VAR=$(pkg_asset_var "$PKG_FILE") || exit 1
readonly ASSET_VAR
check_asset_option "$ASSET_VAR" "$ASSET" || exit 1

load_config

base=$(prepared_base "$PREPARED") || exit 1
rm -f -- "${PREPARED}/aur-log"

# Relative TMPDIR paths name other directories in the clone, where git runs gpg
[[ -z "${TMPDIR:-}" || "$TMPDIR" == /* ]] || export TMPDIR="$PWD/$TMPDIR"
tmp_dir=$(mktemp -d)
trap 'pgp_end "$tmp_dir/keys/pgp"; pgp_end "$tmp_dir/signers"; rm -rf "$tmp_dir"' EXIT
key_dir="${tmp_dir}/keys"
mkdir "$key_dir"

# publish-pkg.sh commits the key files byte for byte and runs no gpg, so each gets its merge with
# the AUR copy in its place
hand_keys() {
  local key
  for key in "$key_dir"/key-*.asc; do
    [[ -e "$key" ]] || continue
    cp -- "$key" "${PREPARED}/keys/pgp/${key##*/key-}" || return 1
  done
}

aur_dir="${tmp_dir}/aur-${PKG_NAME}"
log_info "Cloning AUR repo: $PKG_NAME"
aur_clone "https://aur.archlinux.org/${PKG_NAME}.git" "$aur_dir" --no-checkout || exit 1
aur_reanchor "$aur_dir" --no-checkout

head=$(git -C "$aur_dir" rev-parse HEAD)
# Such a head goes on to the path of the version the AUR has, which checks its checksums
if [[ "$head" != "$base" ]]; then
  if ! head_holds_prepared "$aur_dir" "$PREPARED" "$key_dir"; then
    log_warn "The AUR repo of $PKG_NAME moved from $base to $head since the update was prepared. The next run prepares it again."
    exit 3
  fi
  hand_keys || exit 1
fi

# publish-pkg.sh takes the signers of the AUR commits from this file, so no gpg reads their signatures beside the
# agents of its keys
aur_log "$aur_dir" "$head" "${tmp_dir}/signers" "${AURTOMATOR_DATA_DIR}/maintainers" >"${PREPARED}/aur-log" || exit 1

aur_files="${tmp_dir}/aur-files"
aur_export "$aur_dir" "$aur_files" || exit 1

arch_words=""
if [[ -n "$ARCH_EDIT" ]]; then
  arch_words=$(prepared_arch_words "$aur_dir" "$aur_files/PKGBUILD" "$PREPARED/PKGBUILD" "$PKG_FILE" \
    "$ARCH_OUT" "${tmp_dir}/ref") || exit 1
fi

handed_rc=0
# Heads past base hold the rebuild that an earlier attempt pushed
rebuild_at_base=$REBUILD
[[ "$head" == "$base" ]] || rebuild_at_base=""
check_handed_aur_files "$aur_files" "$PREPARED" "$VERSION" "$ASSET_VAR" "$ASSET" "$arch_words" "$rebuild_at_base" || handed_rc=$?
if ((handed_rc == 0)); then
  # Versions pushed by hand reach the AUR without verify, so their checksums are checked here
  mkdir "${tmp_dir}/downloads"
  rm -f -- "$PREPARED/moved"
  if ! verify_prepared_sums "$aur_files" "$PREPARED" "${tmp_dir}/downloads" "${tmp_dir}/moved"; then
    log_err "The AUR has $PKG_NAME $VERSION already, and the check of its checksums against its sources failed"
    [[ -s "${tmp_dir}/moved" ]] || exit 1
    # The issue of the moved source names the release that the AUR has, and its head, which later checks compare
    aur_rel=$(_plain_value "$aur_files/PKGBUILD" pkgrel) || exit 1
    moved=$(<"${tmp_dir}/moved") || exit 1
    printf '%s\t%s\t%s\n' "$aur_rel" "$moved" "$head" >"$PREPARED/moved"
    exit 4
  fi
  log_ok "The prepared files of $PKG_NAME are those of the AUR, and their checksums match the sources"
  exit 0
fi
((handed_rc == 2)) || exit 1
# A check of the sources of current publishes nothing
if [[ -n "$SOURCES" ]]; then
  log_err "The prepared files of $PKG_NAME are not those of the AUR, and '--sources' checks the files of the AUR alone"
  exit 1
fi

# The PKGBUILD code that prepare runs can write the prepared files, so the rules of the update compare
# with the AUR pkgver again, without the requires rules, which download and parse releases
aur_version_ok "$PKG_NAME" "$PKG_FILE" "$aur_files/.SRCINFO" "$VERSION" offline || exit 1
version_dash=$(pkgver_dash "$PKG_FILE") || exit 1
version_format=$(pkg_get "$PKG_FILE" '.pkgver_format // ""') || exit 1
check_prepared_files "$aur_files" "$PREPARED" "$VERSION" "$version_dash" \
  "$version_format" "$ASSET_VAR" "$ASSET" "$arch_words" "${tmp_dir}/ref" "$REBUILD" || exit 1
prepared_keys "$aur_dir" "$PREPARED" "$key_dir" || exit 1
hand_keys || exit 1
mkdir "${tmp_dir}/downloads"
verify_prepared_sums "$aur_files" "$PREPARED" "${tmp_dir}/downloads" || exit 1
# Upstream can move the sources between the check and the downloads, and a rebuild publishes only accepted ones
if [[ -n "$SOURCE" ]]; then
  now=$("$SCRIPT_DIR/check-source.sh" "$PKG_NAME" "$VERSION" ${SOURCE_TAG:+"$SOURCE_TAG"}) || exit 1
  # Tabs are IFS whitespace, so read would hand the tag to an empty fingerprint
  now_commit=${now%%$'\t'*} rest=${now#*$'\t'}
  now_assets=${rest%%$'\t'*} rest=${rest#*$'\t'}
  # The tag stands before the asset names
  now_names=""
  [[ "$rest" != *$'\t'* ]] || now_names=${rest#*$'\t'}
  release_assets_used "${PREPARED}/.SRCINFO" "$now_names" || now_assets=$SOURCE_ASSETS
  if [[ "$now_commit" != "$SOURCE_COMMIT" || "$now_assets" != "$SOURCE_ASSETS" ]]; then
    log_err "Upstream gives commit $now_commit and assets ${now_assets:-none} for $PKG_NAME $VERSION, and the check run took commit $SOURCE_COMMIT and assets ${SOURCE_ASSETS:-none}"
    exit 1
  fi
fi
log_ok "Checksums of $PKG_NAME $VERSION match the sources"
