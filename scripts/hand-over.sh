#!/usr/bin/env bash
#
# hand-over.sh - Copy what builder wrote in WORK as data, once no process of builder runs:
# the handoff into DATA/upload, the statuses into DATA/statuses, the YAMLs into DATA/packages, and
# the README, the push keys of those YAMLs over the YAMLs of the checkout and the table pages into
# RESULTS. With PACKAGE set, only the handoff of that package.

set -euo pipefail

mkdir "$DATA/upload" "$DATA/statuses"
install -d -m 0700 "$RESULTS" "$RESULTS/packages"
[[ -d "$WORK" && ! -L "$WORK" ]] || exit 0
# Copies $WORK/$1 to $2 when it is a regular file of at most $3 bytes. builder reads it,
# so a link reaches only what builder can read, and head stops one byte past the limit.
take() {
  local size
  [[ -f "$WORK/$1" && ! -L "$WORK/$1" ]] || return 0
  mkdir -p "${2%/*}"
  # The redirect is root's on purpose
  # shellcheck disable=SC2024
  sudo -u builder head -c "$(($3 + 1))" -- "$WORK/$1" >"$2"
  size=$(stat -c %s -- "$2") || return 1
  if ((size > $3)); then
    rm -f -- "$2"
    echo "::warning::$1 is larger than $3 bytes, so 'Hand over' skips it"
  fi
}
# No real file comes near these sizes: the AUR takes no blob above 256,000 bytes, base and hosts/ hold
# one commit id or host, a status keeps at most 3900 bytes of an error, and keys are export-minimal
handoff_max() {
  case "$1" in
    */base) echo 64 ;;
    hosts/*) echo 256 ;;
    status/* | */keys/pgp/*) echo 65536 ;;
    *) echo 1048576 ;;
  esac
}
results_max=16777216
# Package names never start with a dot, so . and .. do not match
name_re='[a-z0-9][a-z0-9.+_-]*'
if [[ -d "$WORK/handoff" && ! -L "$WORK/handoff" ]]; then
  # The key files of a package pass together, at most 32 of 256 KiB in all, or none of them
  declare -A key_count=() key_bytes=() keys_over=()
  # Variables hold no NUL, so the list goes through a file
  list=$(mktemp) || exit 1
  (cd "$WORK/handoff" && find prepared -type f -printf '%s %p\0' 2>/dev/null) >"$list" || true
  while IFS=' ' read -r -d '' size f; do
    [[ "$f" =~ ^prepared/(${name_re})/keys/pgp/([0-9A-F]{40}|[0-9A-F]{64})\.asc$ ]] || continue
    name=${BASH_REMATCH[1]}
    key_count[$name]=$((${key_count[$name]:-0} + 1))
    key_bytes[$name]=$((${key_bytes[$name]:-0} + size))
  done <"$list"
  rm -f -- "$list"
  for name in "${!key_count[@]}"; do
    count=${key_count[$name]} bytes=${key_bytes[$name]}
    if ((count > 32 || bytes > 262144)); then
      keys_over[$name]=1
      echo "::warning::handoff/prepared/$name/keys/pgp holds $count key files of $bytes bytes, past 32 files or 262144 bytes, so 'Hand over' takes none of them"
    fi
  done
  # find follows no link. It fails on a missing prepared/, status/ or hosts/, and the step goes on.
  (cd "$WORK/handoff" && find prepared status hosts -type f -print0 2>/dev/null || true) |
    while IFS= read -r -d '' f; do
      # status/_unverified lists the packages that verify did not reach, status/_moved their moved sources
      if [[ "$f" =~ ^prepared/(${name_re})/(PKGBUILD|\.SRCINFO|base|aur-log|keys/pgp/([0-9A-F]{40}|[0-9A-F]{64})\.asc)$ ]] ||
        [[ "$f" =~ ^status/(${name_re}|_unverified|_moved)$ ]] || [[ "$f" =~ ^hosts/(${name_re})$ ]]; then
        # Packages of prepare hand over their own files alone
        [[ -z "${PACKAGE:-}" || "${BASH_REMATCH[1]}" == "$PACKAGE" ]] || continue
        # PKGBUILD code runs in prepare, so verify alone says who signed the AUR commits
        [[ -z "${PACKAGE:-}" || "$f" != */aur-log ]] || continue
        [[ "$f" != prepared/*/keys/pgp/* || -z "${keys_over[${BASH_REMATCH[1]}]:-}" ]] || continue
        max=$(handoff_max "$f") || exit 1
        take "handoff/$f" "$DATA/upload/$f" "$max"
      fi
    done
fi
# prepare-batch.sh uploads the handoff alone, and other copies would fill the disk of the batch
[[ -z "${PACKAGE:-}" ]] || exit 0
if [[ -d "$WORK/.status" && ! -L "$WORK/.status" ]]; then
  for f in "$WORK"/.status/*; do
    name=${f##*/}
    # The records of the run, such as _upstream, start with _
    [[ "$name" =~ ^(${name_re}|_[a-z]+)$ ]] || continue
    take ".status/$name" "$DATA/statuses/$name" "$results_max"
  done
fi
take README.md "$RESULTS/README.md" "$results_max"
pushed='"current", "current_asset", "current_source", "last_updated", "arch_wait", "arch_out"'
# Writes to $3 the package YAML $2 with the values of the keys that a push writes, and the removal of
# accept_moved, from the YAML $1 of builder, and $2 itself when those values are the same
push_keys() {
  local marks new old
  # Publish writes no anchor or alias, and JSON output would expand the aliases of builder
  marks=$(yq "[.[$pushed] | .. | select(kind == \"alias\" or anchor != \"\")] | length" "$1") || return 1
  [[ "$marks" == 0 ]] || return 1
  new=$(yq -o json -I0 "[.[$pushed], has(\"accept_moved\")]" "$1") || return 1
  old=$(yq -o json -I0 "[.[$pushed], has(\"accept_moved\")]" "$2") || return 1
  cp -- "$2" "$3" || return 1
  [[ "$new" != "$old" ]] || return 0
  # shellcheck disable=SC2016 # yq variables
  BUILDER_YML=$1 yq -i "(load(strenv(BUILDER_YML)) | ... comments = \"\") as \$b |
    (\$b | keys | .[] | select(. == ($pushed))) as \$k ireduce (.; .[\$k] = \$b[\$k]) |
    ($pushed, \"accept_moved\") as \$k ireduce (.; del(.[\$k] | select(\$b | has(\$k) | not)))" "$3"
}
refused=""
if [[ -d "$WORK/packages" && ! -L "$WORK/packages" ]]; then
  for f in "$WORK"/packages/*.yml; do
    name=${f##*/}
    [[ "$name" =~ ^${name_re}\.yml$ ]] || continue
    take "packages/$name" "$DATA/packages/$name" "$results_max"
    # The commit takes the YAMLs of the checkout alone
    [[ -f "$DATA/packages/$name" && -f "packages/$name" && ! -L "packages/$name" ]] || continue
    if ! "${BASH_SOURCE[0]%/*}/state-only.sh" "$DATA/packages/$name" "packages/$name" ||
      ! push_keys "$DATA/packages/$name" "packages/$name" "$RESULTS/packages/$name"; then
      rm -f -- "$RESULTS/packages/$name"
      echo "::error::builder changed packages/$name past the keys that a push writes, so 'Hand over' refuses it"
      refused=1
    fi
  done
fi
# Past its limit, the README leaves the package table to a page for each first letter
if [[ -d "$WORK/table" && ! -L "$WORK/table" ]]; then
  for f in "$WORK"/table/*.md; do
    name=${f##*/}
    [[ "$name" =~ ^(0-9|[a-z])(-[1-9][0-9]*)?\.md$ ]] || continue
    take "table/$name" "$RESULTS/table/$name" "$results_max"
  done
fi
[[ -z "$refused" ]]
