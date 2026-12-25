#!/usr/bin/env bash
#
# publish-pkg.sh - Push an update that update-pkg.sh --prepare made, after checking the prepared
# files against the AUR copy; it never sources the PKGBUILD or runs makepkg
#
# Usage: ./scripts/publish-pkg.sh <package-name> <version> <prepared-dir> [--asset <value>] [--arch-out <arches>] [--rebuild] [--source <commit> <assets>] [--dry-run]
# Exit codes: 0 pushed, 1 failed, 2 the AUR already has the version, 3 the AUR moved since the prepare,
# 4 an earlier attempt of the run or an own push whose YAML commit is missing pushed the update,
# 5 the YAML takes an own push of another version or asset value whose YAML commit is missing, and nothing is pushed.
# <prepared-dir>/others lists the commits of others in the AUR under a push
# and <prepared-dir>/synced the commit time of an own head whose YAML commit is missing, on exit codes 4 and 5

set -euo pipefail
SCRIPT_DIR=${BASH_SOURCE[0]%/*}
[[ "$SCRIPT_DIR" != "${BASH_SOURCE[0]}" ]] || SCRIPT_DIR=.
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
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
# check-all.sh takes --source from the line of the package in _sources, which holds the asset names of the release too
SOURCE_NAMES=""
if [[ -n "$SOURCE" && -f "${AURTOMATOR_DATA_DIR}/.status/_sources" ]]; then
  SOURCE_NAMES=$(_line_field "${AURTOMATOR_DATA_DIR}/.status/_sources" "$PKG_NAME" 9) || {
    log_err "Failed to read the asset names of '$PKG_NAME' from _sources"
    exit 1
  }
fi
readonly SOURCE_NAMES
ASSET_VAR=$(pkg_asset_var "$PKG_FILE") || exit 1
readonly ASSET_VAR
check_asset_option "$ASSET_VAR" "$ASSET" || exit 1

load_config

strategy=$(pkg_get "$PKG_FILE" .strategy) || exit 1

base=$(prepared_base "$PREPARED") || exit 1
rm -f -- "${PREPARED}/synced"

# Write to <prepared-dir>/others the commits of others under the push on the AUR head, at pkgrel $1 of version $3
# or of the update, for the issue of the run; with $2, under an own head alone, setting own_head
own_head=""
write_others() {
  local line parent version=${3:-$VERSION}
  rm -f -- "${PREPARED}/others"
  if [[ -n "$head_own" ]]; then
    # Own heads right on base are the push of an earlier attempt, and with $2 the push of a run that
    # lost its YAML commit; both list the commits under their parent
    parent=$(git -C "$aur_dir" rev-parse -q --verify "$head^") || return 0
    [[ -n "${2:-}" || "$parent" == "$base" ]] || return 0
    own_head=1
  elif [[ -n "${2:-}" ]]; then
    return 0
  fi
  [[ -n "$others" ]] || return 0
  log_warn "The AUR repo of $PKG_NAME has commits by others since the last push of aurtomator"
  while IFS= read -r line; do
    printf '%s-%s\t%s\n' "$version" "$1" "$line"
  done <<<"$others" >"${PREPARED}/others"
}

# === CLONE AUR REPO ===

AUR_SSH_LINK_DIR=""
# Relative TMPDIR paths name other directories in the clone, where git runs its children
[[ -z "${TMPDIR:-}" || "$TMPDIR" == /* ]] || export TMPDIR="$PWD/$TMPDIR"
tmp_dir=$(mktemp -d)
# Failed writes of the YAML leave it unchanged, so the next run finds the push
trap 'rm -rf "$tmp_dir" ${AUR_SSH_LINK_DIR:+"$AUR_SSH_LINK_DIR"}; [[ -z "$YML" ]] || rm -f -- "$YML"' EXIT

aur_dir="${tmp_dir}/aur-${PKG_NAME}"
aur_git_ssh || exit 1
log_info "Cloning AUR repo: $PKG_NAME"
aur_clone "ssh://aur@aur.archlinux.org/${PKG_NAME}.git" "$aur_dir" --no-checkout || exit 1
aur_reanchor "$aur_dir" --no-checkout

# End as an update whose AUR repo has another head than the jobs before publish found, $1 or base
aur_moved() {
  log_warn "The AUR repo of $PKG_NAME moved from ${1:-$base} to $head since the update was prepared. The next run prepares it again."
  exit 3
}

head=$(git -C "$aur_dir" rev-parse HEAD)
# Heads past base with the tree that a push of an earlier attempt commits go on to the path of the
# version the AUR has, which writes current
if [[ "$head" != "$base" ]]; then
  tree=""
  if git -C "$aur_dir" cat-file -e "$base^{commit}" 2>/dev/null; then
    tree=$(prepared_tree "$aur_dir" "$PREPARED" "$base") || exit 1
  fi
  head_tree=$(git -C "$aur_dir" rev-parse "$head^{tree}") || exit 1
  [[ "$tree" == "$head_tree" ]] || aur_moved
fi

# aur-log of verify-pkg.sh says whose commit the head is and lists the commits of others: gpg reads no signature of
# the AUR where the agents of the push run
seen=""
if [[ -f "${PREPARED}/aur-log" && ! -L "${PREPARED}/aur-log" ]]; then
  seen=$(head -n 1 -- "${PREPARED}/aur-log") || exit 1
  others=$(tail -n +2 -- "${PREPARED}/aur-log") || exit 1
fi
if [[ ! "$seen" =~ ^[0-9a-f]{40}$'\t'(own|other)$ ]]; then
  log_err "Prepared aur-log is missing or its first line names no AUR commit with own or other"
  exit 1
fi
head_own=""
[[ "$seen" != *$'\t'own ]] || head_own=1
seen=${seen%$'\t'*}
if [[ "$head" != "$seen" ]]; then
  # Commits right on that head with the prepared files by the author of the runs are the push of an earlier attempt.
  # Runs push on base alone, and prepare can write any commit there, so base has to be the head that verify found.
  [[ "$base" == "$seen" ]] || aur_moved "$seen"
  parent=$(git -C "$aur_dir" rev-parse -q --verify "$head^") || parent=""
  [[ "$parent" == "$seen" ]] || aur_moved
  by_author=$(aur_by_author "$aur_dir" "$head") || exit 1
  [[ -n "$by_author" ]] || aur_moved
  [[ -z "$head_own" ]] || others=""
  head_own=1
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
words_rc=0
final_words=$(pkgbuild_arch_words "${PREPARED}/PKGBUILD") || words_rc=$?
((words_rc < 2)) || exit 1
final_words=${final_words//$'\n'/ }
# Write to last_updated the UTC day of an own commit at the head, today at the latest, as the cooldown of the next
# version counts from the day its version reached the AUR; pushers of the AUR repo set the dates of their commits
date_by_head() {
  local day
  day=$(aur_commit_day "$aur_dir" "$head" "$head_own") || return 1
  pkg_set "$YML" .last_updated "$day"
}
if ((handed_rc == 0)); then
  log_ok "$PKG_NAME already at $VERSION on AUR, nothing to do"
  [[ "$DRY_RUN" != "--dry-run" ]] || exit 2
  yml_begin || exit 1
  # The AUR holds this version without a commit of this YAML
  lags=""
  yml_current=$(pkg_get "$YML" '.current // ""') || exit 1
  # YAML files without current_asset get it with no report of a push
  yml_asset=""
  [[ -z "$ASSET" ]] || yml_asset=$(pkg_get "$YML" '.current_asset // ""') || exit 1
  # Own heads other than the head of the accepted move are its rebuild
  moved_at=""
  [[ -z "$REBUILD" || -z "$head_own" ]] || moved_at=$(pkg_get "$YML" '.accept_moved.aur // ""') || exit 1
  if [[ "$yml_current" != "$VERSION" ]] || [[ -n "$yml_asset" && "$yml_asset" != "$ASSET" ]] ||
    [[ "$moved_at" =~ ^[0-9a-f]{40}$ && "$head" != "$moved_at" ]]; then
    lags=1
    date_by_head || exit 1
  fi
  # Pushes that put an arch of arch_out back keep last_updated, so that arch alone shows a lost YAML commit
  came_back=""
  out_keys=$(pkg_get "$YML" '.arch_out // {} | keys | .[]') || exit 1
  while IFS= read -r arch; do
    [[ -z "$arch" || " $final_words " != *" $arch "* ]] || came_back=1
  done <<<"$out_keys"
  pkg_set_current "$YML" "$VERSION" "$ASSET"
  [[ -z "$SOURCE" ]] || source_record_write "$YML" "$SOURCE_COMMIT" "$SOURCE_ASSETS" "${PREPARED}/.SRCINFO" \
    "$SOURCE_NAMES"
  # Pushes that the YAML lacks end the record of its sources and the accept of its moved source, as a push
  # does, and verify found the sources of the rebuild behind the checksums of the AUR
  [[ -n "$SOURCE" || -z "$lags" ]] || yq -i 'del(.current_source)' "$YML"
  [[ -z "$REBUILD$lags" ]] || yq -i 'del(.accept_moved)' "$YML"
  # The arch_wait of this version stays when the YAML commit of the push that took arches out
  # was lost: the arches it waits for that the head lacks go to arch_out with its commit
  lost_out=()
  wait_version=$(pkg_get "$YML" '.arch_wait.version // ""') || exit 1
  if [[ -n "$final_words" && "$wait_version" == "$VERSION" ]]; then
    lost=$(wait_out "$YML" "$aur_dir" "$final_words" "${PREPARED}/PKGBUILD") || exit 1
    [[ -z "$lost" ]] || mapfile -t lost_out <<<"$lost"
  fi
  arch_state_after "$YML" "$final_words" "${lost_out[0]:-}" "${lost_out[1]:-}" "${PREPARED}/PKGBUILD"
  prepared_rel=$(sed -n 's/^pkgrel=//p' "${PREPARED}/PKGBUILD" | head -1) || exit 1
  if [[ "$head" == "$base" ]]; then
    # The run of an own push on the head can end before its YAML commit and its notice, so
    # the sync reports that push, as exit code 4 reports the push of an earlier attempt
    [[ -z "$lags$came_back" ]] || write_others "$prepared_rel" lost || exit 1
    if [[ -n "$own_head" ]]; then
      # The notice of the run of that push, created after its commit, holds back the notice of the sync
      aur_commit_time "$aur_dir" "$head" %Y-%m-%dT%H:%M:%SZ >"${PREPARED}/synced"
      yml_end
      exit 4
    fi
    yml_end
    exit 2
  fi
  # Heads past base hold the push of an earlier attempt, whose status job may not have run, so the
  # YAML takes what the push writes
  [[ -n "$SOURCE" ]] || yq -i 'del(.current_source)' "$YML"
  yq -i 'del(.accept_moved)' "$YML"
  [[ -z "$REBUILD" ]] || date_by_head || exit 1
  write_others "$prepared_rel" || exit 1
  yml_end
  exit 4
fi
((handed_rc == 2)) || exit 1

# Write the state of the own push of version $1 at the head, whose YAML commit is missing
sync_lost_push() {
  local asset="" words wait_version keep="" lost order rc=0
  local -a lost_out=()
  # Pushers of the AUR repo write the asset line, so a value that no run writes leaves current_asset unset
  if [[ -n "$ASSET_VAR" ]]; then
    asset=$(_plain_value "$aur_files/PKGBUILD" "$ASSET_VAR")
    validate_asset_value "$asset" 2>/dev/null || asset=""
  fi
  pkg_set_current "$YML" "$1" "$asset"
  [[ -n "$asset" ]] || yq -i 'del(.current_asset)' "$YML"
  # The run read no sources of the version of that push
  date_by_head || return 1
  yq -i 'del(.current_source) | del(.accept_moved)' "$YML"
  words=$(pkgbuild_arch_words "$aur_files/PKGBUILD") || rc=$?
  ((rc < 2)) || return 1
  words=${words//$'\n'/ }
  wait_version=$(pkg_get "$YML" '.arch_wait.version // ""') || return 1
  if [[ -n "$words" && "$wait_version" == "$1" ]]; then
    lost=$(wait_out "$YML" "$aur_dir" "$words" "$aur_files/PKGBUILD") || return 1
    [[ -z "$lost" ]] || mapfile -t lost_out <<<"$lost"
  fi
  # Later runs can start the wait of a later version
  if [[ -n "$wait_version" ]] && validate_pkgver "$wait_version" 2>/dev/null; then
    order=$(vercmp "$wait_version" "$1") || return 1
    ((order <= 0)) || keep=1
  fi
  arch_state_after "$YML" "$words" "${lost_out[0]:-}" "${lost_out[1]:-}" "$aur_files/PKGBUILD" "$keep"
}

# Own heads at another version than current or another asset value than a set current_asset hold a push whose YAML
# commit is missing. The YAML takes the state of that push, and the next run checks the update against it.
aur_version=$(srcinfo_pkgver "$aur_files/.SRCINFO" 2>/dev/null) || aur_version=""
yml_current=$(pkg_get "$PKG_FILE" '.current // ""') || exit 1
asset_lags=""
if [[ -n "$ASSET_VAR" ]]; then
  yml_asset=$(pkg_get "$PKG_FILE" '.current_asset // ""') || exit 1
  aur_asset=$(_plain_value "$aur_files/PKGBUILD" "$ASSET_VAR") || exit 1
  if [[ -n "$yml_asset" && "$aur_asset" != "$yml_asset" ]] && validate_asset_value "$aur_asset" 2>/dev/null; then
    asset_lags=1
  fi
fi
if [[ "$head" == "$base" && "$DRY_RUN" != "--dry-run" ]] &&
  [[ "$aur_version" != "$yml_current" || -n "$asset_lags" ]] &&
  validate_pkgver "$aur_version" 2>/dev/null; then
  aur_rel=$(_plain_value "$aur_files/PKGBUILD" pkgrel) || exit 1
  write_others "$aur_rel" lost "$aur_version" || exit 1
  if [[ -n "$own_head" ]]; then
    # Runs push the versions that upstream gives, so an own head above the update and not at current is of no run
    aur_order=$(vercmp "$aur_version" "$VERSION") || exit 1
    if ((aur_order > 0)) && [[ "$aur_version" != "$yml_current" ]]; then
      log_err "The AUR head of $PKG_NAME holds $aur_version under the author of the runs, above $VERSION, so the run pushes nothing"
      exit 1
    fi
    yml_begin || exit 1
    sync_lost_push "$aur_version"
    log_warn "The AUR has the push of $PKG_NAME $aur_version without its YAML commit, so the YAML takes it, and the next run checks $VERSION against it"
    aur_commit_time "$aur_dir" "$head" %Y-%m-%dT%H:%M:%SZ >"${PREPARED}/synced"
    yml_end
    exit 5
  fi
fi

# Succeeds when the head, other than accept_moved.aur of the move, is an own commit at the pkgver of its parent with
# another pkgrel and the prepared PKGBUILD apart from pkgrel: the rebuild of a run whose YAML commit is missing
rebuild_pushed() {
  local seen parent parent_ver parent_rel aur_rel
  [[ -n "$head_own" ]] || return 1
  seen=$(pkg_get "$PKG_FILE" '.accept_moved.aur // ""') || exit 1
  [[ "$seen" =~ ^[0-9a-f]{40}$ && "$head" != "$seen" && "$aur_version" == "$VERSION" ]] || return 1
  parent=$(git -C "$aur_dir" rev-parse -q --verify "$head^") || return 1
  git -C "$aur_dir" cat-file blob "$parent:PKGBUILD" >"${tmp_dir}/PKGBUILD.parent" 2>/dev/null || return 1
  parent_ver=$(_plain_value "${tmp_dir}/PKGBUILD.parent" pkgver) || exit 1
  parent_rel=$(_plain_value "${tmp_dir}/PKGBUILD.parent" pkgrel) || exit 1
  aur_rel=$(_plain_value "$aur_files/PKGBUILD" pkgrel) || exit 1
  [[ "$parent_ver" == "$VERSION" && "$parent_rel" != "$aur_rel" ]] || return 1
  sed 's/^pkgrel=.*/pkgrel=/' "$aur_files/PKGBUILD" >"${tmp_dir}/PKGBUILD.aur" || exit 1
  sed 's/^pkgrel=.*/pkgrel=/' "${PREPARED}/PKGBUILD" >"${tmp_dir}/PKGBUILD.new" || exit 1
  cmp -s "${tmp_dir}/PKGBUILD.aur" "${tmp_dir}/PKGBUILD.new"
}
if [[ -n "$REBUILD" && "$head" == "$base" ]] && rebuild_pushed; then
  log_ok "The AUR head of $PKG_NAME is the rebuild of the move that accept_moved names, nothing to do"
  [[ "$DRY_RUN" != "--dry-run" ]] || exit 2
  yml_begin || exit 1
  [[ -z "$SOURCE" ]] || source_record_write "$YML" "$SOURCE_COMMIT" "$SOURCE_ASSETS" "${PREPARED}/.SRCINFO" \
    "$SOURCE_NAMES"
  yq -i 'del(.accept_moved)' "$YML"
  date_by_head || exit 1
  # The run of that rebuild can end before its notice, so this run reports it
  aur_rel=$(_plain_value "$aur_files/PKGBUILD" pkgrel) || exit 1
  write_others "$aur_rel" lost || exit 1
  aur_commit_time "$aur_dir" "$head" %Y-%m-%dT%H:%M:%SZ >"${PREPARED}/synced"
  yml_end
  exit 4
fi

prepared_ver=$(sed -n 's/^pkgver=//p' "${PREPARED}/PKGBUILD" | head -1) || exit 1
if [[ "$prepared_ver" != "$VERSION" ]]; then
  log_err "Prepared 'PKGBUILD' has pkgver=${prepared_ver}, expected ${VERSION}"
  exit 1
fi
# As in verify-pkg.sh, the rules of the update compare with the AUR pkgver again
aur_version_ok "$PKG_NAME" "$PKG_FILE" "$aur_files/.SRCINFO" "$VERSION" offline || exit 1
version_dash=$(pkgver_dash "$PKG_FILE") || exit 1
version_format=$(pkg_get "$PKG_FILE" '.pkgver_format // ""') || exit 1
check_prepared_files "$aur_files" "$PREPARED" "$VERSION" "$version_dash" \
  "$version_format" "$ASSET_VAR" "$ASSET" "$arch_words" "${tmp_dir}/ref" "$REBUILD" || exit 1

# The keys that update-pkg.sh fetched for validpgpkeys go beside the prepared files, as verify-pkg.sh
# merged them with their AUR copy: gpg parses none of them where the agents of the push run
key_files=$(prepared_key_files "$PREPARED") || exit 1
while IFS= read -r file; do
  [[ -z "$file" ]] || log_info "Committing the key $(basename "$file" .asc) as keys/pgp/${file##*/}"
done <<<"$key_files"
tree=$(prepared_tree "$aur_dir" "$PREPARED" HEAD) || exit 1
git -C "$aur_dir" read-tree "$tree" || exit 1

if [[ "$DRY_RUN" == "--dry-run" ]]; then
  log_warn "[DRY RUN] Would push $PKG_NAME $VERSION to AUR"
  log_info "PKGBUILD diff:"
  git -C "$aur_dir" diff --cached -- PKGBUILD || true
  exit 0
fi

taken_out=""
put_back=""
if [[ -n "$arch_words" ]]; then
  aur_arches=$(pkgbuild_arch_words "$aur_files/PKGBUILD") || exit 1
  aur_arches=${aur_arches//$'\n'/ }
  gone=$(arch_minus "$aur_arches" "$arch_words") || exit 1
  taken_out=$(srcinfo_built "$aur_files/.SRCINFO" "$gone") || exit 1
  # Arches put back at the pkgver and pkgrel of the AUR make no new release
  aur_ver=$(_plain_value "$aur_files/PKGBUILD" pkgver) || exit 1
  aur_rel=$(_plain_value "$aur_files/PKGBUILD" pkgrel) || exit 1
  new_rel=$(_plain_value "${PREPARED}/PKGBUILD" pkgrel) || exit 1
  if [[ "$aur_ver-$aur_rel" == "$VERSION-$new_rel" ]]; then
    put_back=$(arch_minus "$arch_words" "$aur_arches")
  fi
fi

# The checks above hold pkgrel to 1, to the AUR pkgrel plus one for a rebuild,
# or to the AUR pkgrel for arches put back
pkgrel=$(sed -n 's/^pkgrel=//p' "${PREPARED}/PKGBUILD" | head -1) || exit 1
write_others "$pkgrel" || exit 1
push_day=$(date -u +%Y-%m-%d) || exit 1
yml_begin || exit 1
aur_commit_push "$aur_dir" "$VERSION" "$strategy" "$pkgrel" "$put_back" || exit 1
log_ok "Pushed $PKG_NAME $VERSION to AUR"

pkg_set_current "$YML" "$VERSION" "$ASSET"
# Pushes of other sources end the record of the old ones, and the accept of a moved source with it
if [[ -n "$SOURCE" ]]; then
  source_record_write "$YML" "$SOURCE_COMMIT" "$SOURCE_ASSETS" "${PREPARED}/.SRCINFO" \
    "$SOURCE_NAMES"
else
  yq -i 'del(.current_source)' "$YML"
fi
yq -i 'del(.accept_moved)' "$YML"
[[ -n "$put_back" ]] || pkg_set "$YML" .last_updated "$push_day"
arch_state_after "$YML" "$final_words" "$taken_out" "$base" "${PREPARED}/PKGBUILD"
yml_end
log_ok "Updated $PKG_FILE with current: $VERSION"
