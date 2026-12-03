#!/usr/bin/env bash
#
# publish-pkg.sh - Push an update that update-pkg.sh --prepare made, after checking the prepared
# files against the AUR copy; it never sources the PKGBUILD or runs makepkg
#
# Usage: ./scripts/publish-pkg.sh <package-name> <version> <prepared-dir> [--asset <value>] [--arch-out <arches>] [--rebuild] [--source <commit> <assets>] [--dry-run]
# Exit codes: 0 pushed, 1 failed, 2 the AUR already has the version, 3 the AUR moved since the prepare,
# 4 an earlier attempt of the run pushed the prepared files. <prepared-dir>/others lists the commits of
# others in the AUR under a push

set -euo pipefail
# shellcheck source=lib.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
require_cmd yq

readonly PKG_NAME="${1:?Usage: publish-pkg.sh <package-name> <version> <prepared-dir> [--asset <value>] [--arch-out <arches>] [--rebuild] [--source <commit> <assets>] [--dry-run]}"
readonly VERSION="${2:?Usage: publish-pkg.sh <package-name> <version> <prepared-dir> [--asset <value>] [--arch-out <arches>] [--rebuild] [--source <commit> <assets>] [--dry-run]}"
readonly PREPARED="${3:?Usage: publish-pkg.sh <package-name> <version> <prepared-dir> [--asset <value>] [--arch-out <arches>] [--rebuild] [--source <commit> <assets>] [--dry-run]}"
shift 3
DRY_RUN=""
ASSET=""
ARCH_EDIT=""
ARCH_OUT=""
SOURCE=""
SOURCE_COMMIT=""
SOURCE_ASSETS=""
REBUILD=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --rebuild)
      REBUILD=1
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
    --dry-run)
      DRY_RUN="--dry-run"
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
readonly DRY_RUN ASSET ARCH_EDIT ARCH_OUT SOURCE SOURCE_COMMIT SOURCE_ASSETS REBUILD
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

strategy=$(pkg_get "$PKG_FILE" .strategy)

base=$(prepared_base "$PREPARED") || exit 1

# Write to <prepared-dir>/others the commits of others under a push on base, at pkgrel $1, which
# check-all.sh hands to the issue of the run
write_others() {
  local others line own
  own=$(aur_signers "${tmp_dir}/signers" "${AURTOMATOR_DATA_DIR}/maintainers") || return 1
  others=$(aur_others "$aur_dir" "$base" "${tmp_dir}/signers" "$own") || return 1
  rm -f -- "${PREPARED}/others"
  [[ -n "$others" ]] || return 0
  log_warn "The AUR repo of $PKG_NAME has commits by others since the last push of aurtomator"
  while IFS= read -r line; do
    printf '%s-%s\t%s\n' "$VERSION" "$1" "$line"
  done <<<"$others" >"${PREPARED}/others"
}

# === CLONE AUR REPO ===

tmp_dir=$(mktemp -d)
trap 'pgp_end "$tmp_dir/pgp"; pgp_end "$tmp_dir/held/pgp"; pgp_end "$tmp_dir/signers"; rm -rf "$tmp_dir"' EXIT

aur_dir="${tmp_dir}/aur-${PKG_NAME}"
log_info "Cloning AUR repo: $PKG_NAME"
aur_clone "ssh://aur@aur.archlinux.org/${PKG_NAME}.git" "$aur_dir" --no-checkout || exit 1
aur_reanchor "$aur_dir" --no-checkout

head=$(git -C "$aur_dir" rev-parse HEAD)
# Such a head goes on to the path of the version the AUR has, which writes current
if [[ "$head" != "$base" ]] && ! head_holds_prepared "$aur_dir" "$PREPARED" "${tmp_dir}/held"; then
  log_warn "The AUR repo of $PKG_NAME moved from $base to $head since the update was prepared. The next run prepares it again."
  exit 3
fi

# === CHECK AND PUSH ===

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
# The arches of the update, when arch=() is a line of plain names
final_words=$(pkgbuild_arch_words "${PREPARED}/PKGBUILD" | tr '\n' ' ') || final_words=""
if ((handed_rc == 0)); then
  log_ok "$PKG_NAME already at $VERSION on AUR, nothing to do"
  [[ "$DRY_RUN" != "--dry-run" ]] || exit 2
  # The AUR got this version without a commit of this YAML, so the cooldown of the
  # next version starts today
  if [[ "$(pkg_get "$PKG_FILE" '.current // ""')" != "$VERSION" ]]; then
    pkg_set "$PKG_FILE" .last_updated "\"$(date -u +%Y-%m-%d)\""
  fi
  pkg_set_current "$PKG_FILE" "$VERSION" "$ASSET"
  [[ -z "$SOURCE" ]] || source_record_write "$PKG_FILE" "$SOURCE_COMMIT" "$SOURCE_ASSETS" "${PREPARED}/.SRCINFO" \
    "$(pkg_get "$PKG_FILE" '.upstream.project // ""')"
  # The arch_wait of this version stays when the YAML commit of the push that took arches out
  # was lost: the arches it waits for that the head lacks go to arch_out with its commit
  lost_out=()
  if [[ -n "$final_words" && "$(pkg_get "$PKG_FILE" '.arch_wait.version // ""')" == "$VERSION" ]]; then
    mapfile -t lost_out < <(wait_out "$PKG_FILE" "$aur_dir" "$final_words" "${PREPARED}/PKGBUILD")
  fi
  arch_state_after "$PKG_FILE" "$final_words" "${lost_out[0]:-}" "${lost_out[1]:-}" "${PREPARED}/PKGBUILD"
  [[ "$head" != "$base" ]] || exit 2
  # Heads past base hold the push of an earlier attempt, whose status job may not have run, so the
  # YAML takes what the push writes
  [[ -n "$SOURCE" ]] || yq -i 'del(.current_source)' "$PKG_FILE"
  yq -i 'del(.accept_moved)' "$PKG_FILE"
  [[ -z "$REBUILD" ]] || pkg_set "$PKG_FILE" .last_updated "\"$(date -u +%Y-%m-%d)\""
  write_others "$(sed -n 's/^pkgrel=//p' "${PREPARED}/PKGBUILD" | head -1)" || exit 1
  exit 4
fi
((handed_rc == 2)) || exit 1

prepared_ver=$(sed -n 's/^pkgver=//p' "${PREPARED}/PKGBUILD" | head -1)
if [[ "$prepared_ver" != "$VERSION" ]]; then
  log_err "Prepared 'PKGBUILD' has pkgver=${prepared_ver}, expected ${VERSION}"
  exit 1
fi
check_prepared_files "$aur_files" "$PREPARED" "$VERSION" "$(pkgver_dash "$PKG_FILE")" \
  "$(pkg_get "$PKG_FILE" '.pkgver_format // ""')" "$ASSET_VAR" "$ASSET" "$arch_words" "${tmp_dir}/ref" "$REBUILD" || exit 1

# The index takes the tree of HEAD, and the prepared files enter it byte for byte: git add would pass
# them through the attributes of the AUR repo or the git config, where UTF-7 turns a comment into code
git -C "$aur_dir" read-tree HEAD || exit 1
for file in PKGBUILD .SRCINFO; do
  blob=$(git -C "$aur_dir" hash-object -w --stdin --no-filters <"${PREPARED}/${file}") || exit 1
  git -C "$aur_dir" update-index --add --cacheinfo "100644,${blob},${file}" || exit 1
done

# The keys that update-pkg.sh fetched for validpgpkeys go beside them, each merged with its AUR copy,
# so a revocation or a subkey of the AUR stays
if [[ -L "${PREPARED}/keys" || -L "${PREPARED}/keys/pgp" ]]; then
  log_err "The prepared keys/ or keys/pgp/ is a link"
  exit 1
fi
mapfile -t listed_keys < <(sed -n 's/^[[:space:]]*validpgpkeys = //p' "${PREPARED}/.SRCINFO")
for file in "${PREPARED}/keys/pgp"/*; do
  [[ -e "$file" || -L "$file" ]] || continue
  name=${file##*/}
  if [[ -L "$file" || ! -f "$file" || ! "$name" =~ ^[0-9A-F]{40}\.asc$ ]]; then
    log_err "The prepared keys/pgp/$name is no regular file named by a fingerprint of 40 uppercase hex digits"
    exit 1
  fi
  fpr=${name%.asc}
  if [[ " ${listed_keys[*]} " != *" $fpr "* ]]; then
    log_err "The prepared keys/pgp/$name is no key of validpgpkeys"
    exit 1
  fi
  aur_copy=""
  if pgp_aur_copy "$aur_dir" "$fpr" "${tmp_dir}/aur-$name"; then
    aur_copy="${tmp_dir}/aur-$name"
  fi
  if ! pgp_publish_key "${tmp_dir}/pgp" "$fpr" "$file" "$aur_copy" >"${tmp_dir}/key-$name"; then
    log_err "The prepared keys/pgp/$name is not the key $fpr alone"
    exit 1
  fi
  log_info "Committing the key $fpr as keys/pgp/$name"
  blob=$(git -C "$aur_dir" hash-object -w --stdin --no-filters <"${tmp_dir}/key-$name") || exit 1
  git -C "$aur_dir" update-index --add --cacheinfo "100644,${blob},keys/pgp/${name}" || exit 1
done

if [[ "$DRY_RUN" == "--dry-run" ]]; then
  log_warn "[DRY RUN] Would push $PKG_NAME $VERSION to AUR"
  log_info "PKGBUILD diff:"
  git -C "$aur_dir" diff --cached -- PKGBUILD || true
  exit 0
fi

taken_out=""
put_back=""
if [[ -n "$arch_words" ]]; then
  aur_arches=$(pkgbuild_arch_words "$aur_files/PKGBUILD" | tr '\n' ' ')
  taken_out=$(srcinfo_built "$aur_files/.SRCINFO" "$(arch_minus "$aur_arches" "$arch_words")")
  # Arches put back at the pkgver and pkgrel of the AUR make no new release
  aur_release="$(_plain_value "$aur_files/PKGBUILD" pkgver)-$(_plain_value "$aur_files/PKGBUILD" pkgrel)"
  if [[ "$aur_release" == "$VERSION-$(_plain_value "${PREPARED}/PKGBUILD" pkgrel)" ]]; then
    put_back=$(arch_minus "$arch_words" "$aur_arches")
  fi
fi

# The checks above hold pkgrel to 1, to the AUR pkgrel plus one for a rebuild,
# or to the AUR pkgrel for arches put back
pkgrel=$(sed -n 's/^pkgrel=//p' "${PREPARED}/PKGBUILD" | head -1)
write_others "$pkgrel" || exit 1
aur_commit_push "$aur_dir" "$VERSION" "$strategy" "$pkgrel" "$put_back" || exit 1
log_ok "Pushed $PKG_NAME $VERSION to AUR"

pkg_set_current "$PKG_FILE" "$VERSION" "$ASSET"
# A push of other sources ends the record of the old ones, and the accept of a moved source with it
if [[ -n "$SOURCE" ]]; then
  source_record_write "$PKG_FILE" "$SOURCE_COMMIT" "$SOURCE_ASSETS" "${PREPARED}/.SRCINFO" \
    "$(pkg_get "$PKG_FILE" '.upstream.project // ""')"
else
  yq -i 'del(.current_source)' "$PKG_FILE"
fi
yq -i 'del(.accept_moved)' "$PKG_FILE"
[[ -n "$put_back" ]] || pkg_set "$PKG_FILE" .last_updated "\"$(date -u +%Y-%m-%d)\""
arch_state_after "$PKG_FILE" "$final_words" "$taken_out" "$base" "${PREPARED}/PKGBUILD"
log_ok "Updated $PKG_FILE with current: $VERSION"
