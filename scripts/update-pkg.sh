#!/usr/bin/env bash
#
# update-pkg.sh - Update an existing AUR package to a new version
#
# Usage: ./scripts/update-pkg.sh <package-name> <new-version> [--asset <value>] [--arch-out <arches>] [--rebuild] [--dry-run] [--prepare <dir>]

set -euo pipefail
SCRIPT_DIR=${BASH_SOURCE[0]%/*}
[[ "$SCRIPT_DIR" != "${BASH_SOURCE[0]}" ]] || SCRIPT_DIR=.
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
require_cmd yq

# The other options are those of the CI jobs
if [[ -z "${1:-}" || -z "${2:-}" ]]; then
  usage_line update-pkg "<package-name> <new-version> [--dry-run]" \
    "<package-name> <new-version> [--asset <value>] [--arch-out <arches>] [--rebuild] [--dry-run] [--prepare <dir>]" >&2
  exit 1
fi
PKG_NAME=$(package_arg "$1") || exit 1
readonly PKG_NAME
readonly NEW_VERSION="$2"
shift 2
DRY_RUN=""
PREPARE_DIR=""
ASSET=""
ARCH_EDIT=""
ARCH_OUT=""
REBUILD=""
while [[ $# -gt 0 ]]; do
  case "$1" in
    --dry-run)
      DRY_RUN="--dry-run"
      shift
      ;;
    --rebuild)
      REBUILD=1
      shift
      ;;
    --prepare)
      if [[ -z "${2:-}" ]]; then
        log_err "'--prepare' needs a directory"
        exit 1
      fi
      PREPARE_DIR="$2"
      shift 2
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
readonly DRY_RUN PREPARE_DIR ASSET ARCH_EDIT ARCH_OUT REBUILD
validate_pkgver "$NEW_VERSION" || exit 1
if ! arch_list_ok "$ARCH_OUT"; then
  log_err "'--arch-out' must name arches other than 'x86_64', separated by single spaces: ${ARCH_OUT@Q}"
  exit 1
fi
# Only publish-pkg.sh records in arch_out the arches an update left out
if [[ -n "$ARCH_EDIT" && -z "$PREPARE_DIR" ]]; then
  log_err "'--arch-out' needs '--prepare'"
  exit 1
fi
PKG_FILE="$(pkg_file "$PKG_NAME")"
readonly PKG_FILE
ASSET_VAR=$(pkg_asset_var "$PKG_FILE") || exit 1
readonly ASSET_VAR
check_asset_option "$ASSET_VAR" "$ASSET" || exit 1

load_config

strategy=$(pkg_get "$PKG_FILE" .strategy)

AUR_SSH_LINK_DIR=""
# Relative TMPDIR paths name other directories in the clone, where git runs its children
[[ -z "${TMPDIR:-}" || "$TMPDIR" == /* ]] || export TMPDIR="$PWD/$TMPDIR"
tmp_dir=$(mktemp -d)
trap 'pgp_end "$tmp_dir/pgp"; pgp_end "$tmp_dir/signers"; rm -rf "$tmp_dir" ${AUR_SSH_LINK_DIR:+"$AUR_SSH_LINK_DIR"}; [[ -z "$YML" ]] || rm -f -- "$YML"' EXIT

aur_dir="${tmp_dir}/aur-${PKG_NAME}"
# makepkg takes a file of the same name, or resumes a .part, from the SRCDEST of the user, and
# leaves a directory of the package in their BUILDDIR
export SRCDEST="$aur_dir" BUILDDIR="${tmp_dir}/build"
# Conditions of makepkg.conf see the two variables here as in the runs of makepkg below
makepkg_conf_silent || exit 1
# Prepared and dry runs push nothing, and the job that prepares an update has no SSH key
if [[ -n "$PREPARE_DIR" || -n "$DRY_RUN" ]]; then
  aur_url="https://aur.archlinux.org/${PKG_NAME}.git"
else
  aur_url="ssh://aur@aur.archlinux.org/${PKG_NAME}.git"
  aur_git_ssh || exit 1
fi
log_info "Cloning AUR repo: $PKG_NAME"
aur_clone "$aur_url" "$aur_dir" --no-checkout || exit 1
# The work tree takes the bytes of the AUR, past the attributes of the repo and the git config
mkdir -p "$aur_dir/.git/info" || exit 1
printf '%s\n' '* -text -ident -filter -working-tree-encoding' >"$aur_dir/.git/info/attributes" || exit 1
if git -C "$aur_dir" rev-parse --verify --quiet HEAD >/dev/null; then
  git -C "$aur_dir" checkout -q HEAD -- . || exit 1
fi

if [[ ! -f "${aur_dir}/PKGBUILD" ]]; then
  log_err "No 'PKGBUILD' found in AUR repo"
  exit 1
fi

aur_reanchor "$aur_dir"
aur_base=$(git -C "$aur_dir" rev-parse HEAD)
aur_srcinfo_current "$aur_dir" || exit 1

# Copy PKGBUILD, .SRCINFO, the fetched keys and the AUR base commit for publish-pkg.sh
hand_over() {
  local dest="${PREPARE_DIR}/${PKG_NAME}" key
  mkdir -p "$dest"
  cp "${aur_dir}/PKGBUILD" "${aur_dir}/.SRCINFO" "$dest/"
  for key in "${tmp_dir}/keys"/*.asc; do
    [[ -f "$key" ]] || continue
    mkdir -p "$dest/keys/pgp"
    cp -- "$key" "$dest/keys/pgp/"
  done
  echo "$aur_base" >"$dest/base"
  log_ok "Prepared $PKG_NAME $NEW_VERSION in $dest"
}

# Hand over the files of the AUR, which has the update, or write current, then exit 2
already_on_aur() {
  local day
  log_ok "$PKG_NAME already at $NEW_VERSION on AUR, nothing to do"
  if [[ -n "$PREPARE_DIR" ]]; then
    hand_over
  elif [[ -z "$DRY_RUN" ]]; then
    yml_begin || exit 1
    # The AUR holds this version without a commit of this YAML: the cooldown of the next version
    # starts at the day of the own head, and current_source and accept_moved belong to another version
    yml_current=$(pkg_get "$YML" '.current // ""') || exit 1
    if [[ "$yml_current" != "$NEW_VERSION" ]]; then
      day=$(aur_head_day "$aur_dir" HEAD "${tmp_dir}/signers" "${AURTOMATOR_DATA_DIR}/maintainers") || exit 1
      pkg_set "$YML" .last_updated "$day" || exit 1
      yq -i 'del(.current_source) | del(.accept_moved)' "$YML" || exit 1
    fi
    pkg_set_current "$YML" "$NEW_VERSION" "$ASSET" || exit 1
    yml_end
  fi
  exit 2
}

# Hand a rebuild over to the files of the AUR when its PKGBUILD equals theirs apart from pkgrel
same_rebuild() {
  git -C "$aur_dir" cat-file blob HEAD:PKGBUILD >"${tmp_dir}/PKGBUILD.aur" || exit 1
  sed 's/^pkgrel=.*/pkgrel=/' "${tmp_dir}/PKGBUILD.aur" >"${tmp_dir}/PKGBUILD.aur.cmp" || exit 1
  sed 's/^pkgrel=.*/pkgrel=/' "${aur_dir}/PKGBUILD" >"${tmp_dir}/PKGBUILD.new.cmp" || exit 1
  if cmp -s "${tmp_dir}/PKGBUILD.aur.cmp" "${tmp_dir}/PKGBUILD.new.cmp"; then
    cat "${tmp_dir}/PKGBUILD.aur" >"${aur_dir}/PKGBUILD"
    already_on_aur
  fi
}

# Write the .SRCINFO of the updated PKGBUILD to signers.SRCINFO, and read its validpgpkeys and
# arches into pgp_keys and pgp_arches
pgp_keys=()
pgp_arches=()
signed_sources=()
tagged_sources=()
read_signers() {
  if ! (cd "$aur_dir" && makepkg --printsrcinfo) >"${tmp_dir}/signers.SRCINFO"; then
    log_err "'makepkg --printsrcinfo' failed"
    exit 1
  fi
  output_lines pgp_keys sed -n 's/^[[:space:]]*validpgpkeys = //p' "${tmp_dir}/signers.SRCINFO" || exit 1
  output_lines pgp_arches awk '/^pkgname = / { exit } sub(/^[[:space:]]*arch = /, "")' "${tmp_dir}/signers.SRCINFO" || exit 1
}

# Name the keys of validpgpkeys that no source holds, after a failed check of signatures
name_missing_keys() {
  local fpr version
  local -a fprs
  output_lines fprs pgp_missing "${tmp_dir}/pgp" "${pgp_keys[@]}" || return 1
  for fpr in "${fprs[@]}"; do
    if pgp_aur_key_file "$aur_dir" "$fpr" >/dev/null; then
      version=$(pgp_version) || return 1
      log_err "gpg $version reads no key $fpr alone from keys/pgp/$fpr.asc of the AUR repository of $PKG_NAME"
    elif ((${#fpr} == 64)); then
      log_err "No source holds the key $fpr of validpgpkeys: add keys/pgp/$fpr.asc to the AUR repository of $PKG_NAME, since keyservers hold no keys of 64-digit fingerprints"
    else
      log_err "No source holds the key $fpr of validpgpkeys: add keys/pgp/$fpr.asc to the AUR repository of $PKG_NAME"
    fi
  done
}

# check-all.sh compares with current, which lags the AUR after a push by hand, or with nothing,
# so the rules of downgrades, version jumps and held alerts compare with the AUR pkgver here
aur_version_ok "$PKG_NAME" "$PKG_FILE" "${aur_dir}/.SRCINFO" "$NEW_VERSION" held || exit 1
aur_pkgver_literal "$aur_dir" "$NEW_VERSION" || exit 1

warn_maintainer_line "${aur_dir}/PKGBUILD"

audit_rc=0
audit_pkgbuild "${aur_dir}/PKGBUILD" "$strategy" || audit_rc=$?
if [[ "$audit_rc" -eq 1 ]]; then
  log_err "PKGBUILD audit failed, aborting update"
  exit 1
fi
version_dash=$(pkgver_dash "$PKG_FILE") || exit 1
version_format=$(pkg_get "$PKG_FILE" '.pkgver_format // ""') || exit 1
audit_version_parts "$aur_dir" "${tmp_dir}/probe" "$version_dash" \
  "$version_format" "$ASSET_VAR"

log_info "Updating pkgver to $NEW_VERSION"
pkgrel=$(_update_pkgrel "${aur_dir}/PKGBUILD" "$NEW_VERSION")
if [[ -n "$ASSET_VAR" ]]; then
  pkgrel=$(_asset_pkgrel "${aur_dir}/PKGBUILD" "$ASSET_VAR" "$NEW_VERSION" "$ASSET") || exit 1
fi
# Accepted moved sources rebuild the version the AUR has from the sources upstream gives
if [[ -n "$REBUILD" ]]; then
  pkgrel=$(_rebuild_pkgrel "${aur_dir}/PKGBUILD" "$NEW_VERSION") || exit 1
fi

# --arch-out takes its arches out of arch=() and puts back each arch of arch_out
# it does not list, at the place it had in the commit that arch_out records
arch_words=()
new_words=()
back=""
if [[ -n "$ARCH_EDIT" ]]; then
  if ! arch_text=$(pkgbuild_arch_words "${aur_dir}/PKGBUILD"); then
    log_err "'--arch-out' needs one 'arch=(...)' line of plain arch names in the 'PKGBUILD', see https://aurtomator.dev/features/missing-arches/#the-pkgbuild"
    exit 1
  fi
  mapfile -t arch_words <<<"$arch_text"
  back=$(arch_refs "$aur_dir" "${arch_words[*]}" "$PKG_FILE" "$ARCH_OUT" "${tmp_dir}/ref") || exit 1
  [[ -z "$back" ]] || log_info "Putting $back back in arch=()"
  update_words=$(arch_update_words "${arch_words[*]}" "$ARCH_OUT" "" "$back" "${tmp_dir}/ref") || exit 1
  read -ra new_words <<<"$update_words"
fi

# The AUR already has the update when pkgver and pkgrel, as bash reads them,
# and arch=() hold its values; a new asset value raises pkgrel
aur_pkgver=$(_plain_value "${aur_dir}/PKGBUILD" pkgver) || exit 1
aur_pkgrel=$(_plain_value "${aur_dir}/PKGBUILD" pkgrel) || exit 1
if [[ "$aur_pkgver" == "$NEW_VERSION" && "$aur_pkgrel" == "$pkgrel" && "${new_words[*]}" == "${arch_words[*]}" ]]; then
  already_on_aur
fi

parts=$(_pkgbuild_parts "${aur_dir}/PKGBUILD" "$ASSET_VAR") || exit 1
_edit_parts_ok "$parts" "AUR 'PKGBUILD'" || exit 1
# pkgrel goes into a sed replacement
if ! (LC_ALL=C && [[ "$pkgrel" =~ ^[0-9]+([.][0-9]+)?$ ]]); then
  log_err "The AUR 'PKGBUILD' has 'pkgrel' ${pkgrel@Q}, which 'makepkg' does not take"
  exit 1
fi
if [[ -n "$ASSET_VAR" ]]; then
  sed -i "s/^${ASSET_VAR}=.*/${ASSET_VAR}=${ASSET}/" "${aur_dir}/PKGBUILD"
fi
sed -i "s/^pkgver=.*/pkgver=${NEW_VERSION}/" "${aur_dir}/PKGBUILD"
sed -i "s/^pkgrel=.*/pkgrel=${pkgrel}/" "${aur_dir}/PKGBUILD"

# check-arch.sh built its URLs from the AUR .SRCINFO, so an arch of --arch-out
# stays in arch=() when its archives answer at the URLs of the new PKGBUILD
skip_arches=""
if [[ -n "$ARCH_EDIT" ]]; then
  read -ra listed <<<"$ARCH_OUT"
  kept=""
  for arch in "${listed[@]}"; do
    [[ " ${arch_words[*]} " == *" $arch "* ]] || continue
    if arch_answers "${aur_dir}/PKGBUILD" "$arch"; then
      log_info "The archives of $arch answer, so it stays in arch=()"
      kept+="${kept:+ }$arch"
    fi
  done
  update_words=$(arch_update_words "${arch_words[*]}" "$ARCH_OUT" "$kept" "$back" "${tmp_dir}/ref") || exit 1
  read -ra new_words <<<"$update_words"
  for arch in "${listed[@]}"; do
    [[ " ${new_words[*]} " == *" $arch "* ]] || skip_arches+="${skip_arches:+ }$arch"
  done
  if ((${#new_words[@]} == 0)); then
    log_err "'--arch-out' would leave no arch in 'arch=()'"
    exit 1
  fi
  if [[ "${new_words[*]}" != "${arch_words[*]}" ]]; then
    if ! old_line=$(grep -m1 '^arch=(' "${aur_dir}/PKGBUILD"); then
      log_err "The AUR 'PKGBUILD' has no 'arch=(...)' line that could be read"
      exit 1
    fi
    NEW_LINE=$(arch_line "$old_line" "${new_words[@]}") || exit 1
    NEW_LINE="$NEW_LINE" awk 'index($0, "arch=(") == 1 && !done { print ENVIRON["NEW_LINE"]; done = 1; next } { print }' \
      "${aur_dir}/PKGBUILD" >"${tmp_dir}/PKGBUILD.arch"
    cat "${tmp_dir}/PKGBUILD.arch" >"${aur_dir}/PKGBUILD"
    log_info "$PKG_NAME $NEW_VERSION builds for ${new_words[*]}"
  fi
fi

# Downloads with a SKIP checksum are checked too: no later step fetches them,
# so URLs that answer 404 or with an HTML page would reach the AUR
if ! validate_source_urls "${aur_dir}/PKGBUILD" "$skip_arches"; then
  log_err "Source URL validation failed, aborting"
  exit 1
fi

# makepkg -g clones a VCS source, so updpkgsums runs only for a remote hash;
# audit_pkgbuild blocks a SKIP beside one that updpkgsums would turn into a hash
if has_skip_checksums "${aur_dir}/PKGBUILD" && ! has_remote_hash "${aur_dir}/PKGBUILD"; then
  log_info "VCS package, skipping checksums"
  # makepkg -g writes the arrays of arch=() alone: those of an arch that goes out go,
  # and an arch that comes back takes those of its commit
  gone=$(arch_minus "${arch_words[*]}" "${new_words[*]}")
  if [[ -n "$gone$back" ]]; then
    # The arrays move by their lines, which only the leading assignments keep apart from code
    parts=$(_pkgbuild_parts "${aur_dir}/PKGBUILD") || exit 1
    _sum_parts_ok "$parts" "AUR 'PKGBUILD'" || exit 1
    back_sums=""
    for arch in $back; do
      parts=$(_pkgbuild_parts "${tmp_dir}/ref/$arch/PKGBUILD") || exit 1
      _sum_parts_ok "$parts" "PKGBUILD of arch_out.$arch" || exit 1
      back_sums+=$(arch_sum_lines "${tmp_dir}/ref/$arch/PKGBUILD" "$arch" keep)$'\n'
    done
    arch_sum_lines "${aur_dir}/PKGBUILD" "$gone" drop "$back_sums" >"${tmp_dir}/PKGBUILD.sums"
    cat "${tmp_dir}/PKGBUILD.sums" >"${aur_dir}/PKGBUILD"
  fi
  # Fixed tags rebuild for new assets, and a SKIP takes each asset as it is
  if [[ -n "$REBUILD" ]]; then
    tag_fixed=$(fixed_tag_used "$PKG_FILE") || exit 1
    [[ "$tag_fixed" != yes ]] || same_rebuild
  fi
  # makepkg checks no source here, so the signed git tags of validpgpkeys are checked alone
  read_signers
  output_lines signed_sources pgp_signed_sources "${tmp_dir}/signers.SRCINFO" || exit 1
  signature_files=$(pgp_signature_files "${tmp_dir}/signers.SRCINFO") || exit 1
  if ((${#pgp_keys[@]} > 0)) && [[ -n "$signature_files" ]]; then
    log_err "$PKG_NAME has signature files and 'SKIP' checksums alone, which aurtomator checks only beside real checksums: run 'updpkgsums' and push the 'PKGBUILD' with its checksums to the AUR"
    exit 1
  fi
  declare -A tag_checked=()
  if ((${#pgp_keys[@]} > 0 && ${#signed_sources[@]} > 0)); then
    log_info "Verifying the signed git tags of validpgpkeys"
    pgp_collect "${tmp_dir}/pgp" "$aur_dir" "${tmp_dir}/keys" "${pgp_keys[@]}" || exit 1
    for entry in "${signed_sources[@]}"; do
      if ! pgp_verify_tag "${tmp_dir}/pgp" "${tmp_dir}/tag" "$entry" "${pgp_keys[@]}"; then
        name_missing_keys
        exit 1
      fi
      tag_checked[$entry]=1
    done
  fi
  output_lines tagged_sources git_tagged_sources "${tmp_dir}/signers.SRCINFO" || exit 1
  for entry in "${tagged_sources[@]}"; do
    [[ -z "${tag_checked[$entry]+set}" ]] || continue
    git_tag_check "$entry" "${tmp_dir}/tag" || exit 1
    tag_checked[$entry]=1
  done
else
  require_cmd updpkgsums
  parts=$(_updpkgsums_cuts "${aur_dir}/PKGBUILD") || exit 1
  _sum_parts_ok "$parts" "AUR 'PKGBUILD'" || exit 1
  log_info "Updating checksums"
  (cd "$aur_dir" && updpkgsums) || {
    log_err "'updpkgsums' failed, refusing to push stale checksums"
    exit 1
  }
  # Rebuilds whose sources all keep the real checksums of the AUR change pkgrel alone; fixed tags
  # rebuild for new assets, whose checksums are real beside a SKIP
  if [[ -n "$REBUILD" ]]; then
    tag_fixed=$(fixed_tag_used "$PKG_FILE") || exit 1
    if ! has_skip_checksums "${aur_dir}/PKGBUILD" || [[ "$tag_fixed" == yes ]]; then
      same_rebuild
    fi
  fi
  read_signers
  if ((${#pgp_keys[@]} == 0)); then
    log_info "Verifying checksums"
    (cd "$aur_dir" && makepkg --verifysource --nosign --skippgpcheck --ignorearch) || {
      log_err "Checksum verification failed, aborting"
      exit 1
    }
  else
    log_info "Verifying checksums and the signatures of validpgpkeys"
    pgp_collect "${tmp_dir}/pgp" "$aur_dir" "${tmp_dir}/keys" "${pgp_keys[@]}" || exit 1
    if ! verify_sources "$aur_dir" "${tmp_dir}/pgp" "${pgp_arches[@]}"; then
      log_err "Checksum or signature verification failed, aborting"
      name_missing_keys
      exit 1
    fi
  fi
  git_tag_names_ok "${tmp_dir}/signers.SRCINFO" "$aur_dir" || exit 1
fi

if command -v namcap &>/dev/null; then
  log_info "Running namcap lint"
  namcap_rc=0
  # bash warns of a locale that is missing, and python prints more under its own variables
  namcap_env=(LC_ALL=C.UTF-8)
  for name in "${!PYTHON@}"; do
    namcap_env=(-u "$name" "${namcap_env[@]}")
  done
  namcap_out=$(env "${namcap_env[@]}" namcap "${aur_dir}/PKGBUILD" 2>&1) || namcap_rc=$?
  if ((namcap_rc != 0)); then
    log_err "namcap exited with code $namcap_rc:"
    printf '%s\n' "$namcap_out" >&2
    exit 1
  fi
  # namcap prints each finding as <file> (<package>) E:, W: or I: and the text, and exits 0
  # on a file it cannot read
  namcap_other=$(grep -vE '^[^ ]+ \([^)]+\) [EWI]: ' <<<"$namcap_out" || true)
  if [[ -n "$namcap_other" ]]; then
    log_err "namcap printed lines that are no findings:"
    printf '%s\n' "$namcap_other" >&2
    exit 1
  fi
  if grep -q " E: " <<<"$namcap_out"; then
    log_err "namcap found errors:"
    grep " E: " <<<"$namcap_out" >&2
    exit 1
  fi
  if grep -q " W: " <<<"$namcap_out"; then
    log_warn "namcap warnings (non-fatal):"
    grep " W: " <<<"$namcap_out" >&2
  fi
fi

log_info "Generating '.SRCINFO'"
(cd "$aur_dir" && makepkg --printsrcinfo >.SRCINFO) || {
  log_err "'makepkg --printsrcinfo' failed"
  exit 1
}
log_ok ".SRCINFO generated"

if [[ -n "$PREPARE_DIR" ]]; then
  hand_over
  exit 0
fi

# Run the checks of publish-pkg.sh on the update, against the files at the clone's HEAD
aur_files="${tmp_dir}/aur-files"
aur_export "$aur_dir" "$aur_files" || exit 1
check_prepared_files "$aur_files" "$aur_dir" "$NEW_VERSION" "$version_dash" \
  "$version_format" "$ASSET_VAR" "$ASSET" "" "" "$REBUILD" || exit 1

# Warn of the commits of others under the push, which publish lists in the notice of a run
warn_others() {
  local own others hash author mark subject n=0
  own=$(aur_signers "${tmp_dir}/signers" "${AURTOMATOR_DATA_DIR}/maintainers") || return 1
  others=$(aur_others "$aur_dir" HEAD "${tmp_dir}/signers" "$own") || return 1
  [[ -n "$others" ]] || return 0
  log_warn "The AUR repo of $PKG_NAME has commits by others since the last push of aurtomator, and this push builds on them:"
  # Tabs are IFS whitespace and drop an empty author name, and aur_others leaves no \037 in a field
  while IFS=$'\037' read -r hash author mark subject; do
    log_warn "  ${hash:0:12} $author, $mark: $subject"
    n=$((n + 1))
  done <<<"${others//$'\t'/$'\037'}"
  ((n < AUR_OTHERS_MAX)) || log_warn "  The list holds the newest $AUR_OTHERS_MAX commits at most"
}
warn_others || exit 1

if [[ "$DRY_RUN" == "--dry-run" ]]; then
  log_warn "[DRY RUN] Would push $PKG_NAME $NEW_VERSION to AUR"
  log_info "PKGBUILD diff:"
  (cd "$aur_dir" && git diff PKGBUILD) || true
  exit 0
fi

# The checked files enter the index byte for byte, as publish-pkg.sh stages them: git add would pass
# them through the attributes of the AUR repo or the git config
git -C "$aur_dir" read-tree HEAD || exit 1
for file in PKGBUILD .SRCINFO; do
  blob=$(git -C "$aur_dir" hash-object -w --stdin --no-filters <"${aur_dir}/${file}") || exit 1
  git -C "$aur_dir" update-index --add --cacheinfo "100644,${blob},${file}" || exit 1
done
# The fetched keys hold the AUR copy already, merged in the keyring of the check
for key in "${tmp_dir}/keys"/*.asc; do
  [[ -f "$key" ]] || continue
  log_info "Committing the key $(basename "$key" .asc) as keys/pgp/${key##*/}"
  blob=$(git -C "$aur_dir" hash-object -w --stdin --no-filters <"$key") || exit 1
  git -C "$aur_dir" update-index --add --cacheinfo "100644,${blob},keys/pgp/${key##*/}" || exit 1
done
push_day=$(date -u +%Y-%m-%d) || exit 1
aur_commit_push "$aur_dir" "$NEW_VERSION" "$strategy" "$pkgrel" || exit 1
log_ok "Pushed $PKG_NAME $NEW_VERSION to AUR"

log_info "Updating package YAML"
yml_begin || exit 1
pkg_set_current "$YML" "$NEW_VERSION" "$ASSET" || exit 1
# The record of the sources and the accept of a moved source belong to the version before; the next check
# writes the record of the pushed sources
yq -i 'del(.current_source) | del(.accept_moved)' "$YML" || exit 1
pkg_set "$YML" .last_updated "$push_day" || exit 1
yml_end
log_ok "Updated $PKG_FILE with current: $NEW_VERSION"
