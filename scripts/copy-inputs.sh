#!/usr/bin/env bash
#
# copy-inputs.sh - Copy the inputs of builder from the checkout in the current directory and
# the directories below into WORK, which must not exist, and give WORK to builder. With
# PACKAGE set, only the files of that package, with the other YAMLs when COMPANIONS is true.
# STATUSES and HANDOFF name directories of artifacts, GITLAB_ANSWERS that of the root step of check.

set -euo pipefail

: "${WORK:?}" "${PACKAGE:=}" "${COMPANIONS:=false}" "${STATUSES:=}" "${HANDOFF:=}" "${GITLAB_ANSWERS:=}"
# Directories of an earlier step could hold files that builder chose
if [[ -e "$WORK" || -L "$WORK" ]]; then
  echo "::error::$WORK exists already"
  exit 1
fi
name_re='[a-z0-9][a-z0-9.+_-]*'
if [[ -n "$PACKAGE" && ! "$PACKAGE" =~ ^${name_re}$ ]]; then
  echo "::error::Not a package name: $PACKAGE"
  exit 1
fi
install -d -m 0700 "$WORK"
# Copies $1 to $WORK/$2 when it is a regular file of at most $3 bytes, never a link
take() {
  local size
  [[ -f "$1" && ! -L "$1" ]] || return 0
  size=$(stat -c %s -- "$1") || return 1
  if ((size > $3)); then
    echo "::warning::$2 is larger than $3 bytes, so 'builder' does not get it"
    return 0
  fi
  install -D -m 0644 "$1" "$WORK/$2"
}
# The limits of the Hand over steps
handoff_max() {
  case "$1" in
    */base) echo 64 ;;
    hosts/*) echo 256 ;;
    status/* | rules/* | */keys/pgp/*) echo 65536 ;;
    *) echo 1048576 ;;
  esac
}
results_max=16777216
# The statuses and the handoff come from the artifacts of the run alone, never from
# the checkout, so only directories that the step names count
dir_ok() { [[ -n "$1" && -d "$1" && ! -L "$1" ]]; }
if [[ -n "$PACKAGE" ]]; then
  # One package: its YAML, its status and the records check-all.sh reads
  if [[ -d packages && ! -L packages ]]; then
    take "packages/$PACKAGE.yml" "packages/$PACKAGE.yml" "$results_max"
    if [[ "$COMPANIONS" == true ]]; then
      for f in packages/*.yml; do
        [[ "${f#packages/}" =~ ^${name_re}\.yml$ ]] || continue
        take "$f" "$f" "$results_max"
      done
    fi
  fi
  if dir_ok "$STATUSES"; then
    for name in "$PACKAGE" _upstream; do
      take "$STATUSES/$name" ".status/$name" "$results_max"
    done
    # These records hold a line for each package, and PKGBUILD code of this one reads them
    for name in _arches _assets _alerts _sources; do
      [[ -f "$STATUSES/$name" && ! -L "$STATUSES/$name" ]] || continue
      install -d "$WORK/.status"
      awk -F'\t' -v p="$PACKAGE" '$1 "" == p ""' "$STATUSES/$name" >"$WORK/.status/$name"
      chmod 0644 "$WORK/.status/$name"
    done
  fi
else
  take README.md README.md "$results_max"
  if [[ -d packages && ! -L packages ]]; then
    for f in packages/*.yml; do
      [[ "${f#packages/}" =~ ^${name_re}\.yml$ ]] || continue
      # Links become links to themselves, which check-all.sh fails without reading anything
      if [[ -L "$f" ]]; then
        install -d "$WORK/packages"
        ln -s "${f#packages/}" "$WORK/$f"
      else
        take "$f" "$f" "$results_max"
      fi
    done
  fi
  # The keys whose AUR commits verify trusts; names of other entries stay out of the log
  if [[ -L maintainers ]]; then
    echo "::warning::maintainers is a link, so 'builder' gets none of its keys"
  elif [[ -d maintainers ]]; then
    others=0 keys=()
    # Variables hold no NUL, so the list goes through a file
    list=$(mktemp) || exit 1
    { find maintainers -mindepth 1 -maxdepth 1 -print0 || true; } | LC_ALL=C sort -z >"$list"
    mapfile -t -d '' entries <"$list"
    rm -f -- "$list"
    for f in "${entries[@]}"; do
      if [[ "${f#maintainers/}" =~ ^([0-9A-F]{40}|[0-9A-F]{64})\.asc$ && -f "$f" && ! -L "$f" ]]; then
        keys+=("$f")
      else
        others=$((others + 1))
      fi
    done
    # gpg reads at most 256 keys, as validate-pkg.sh --maintainers allows
    for f in "${keys[@]:0:256}"; do
      take "$f" "$f" 65536
    done
    if ((${#keys[@]} > 256)); then
      echo "::warning::maintainers holds ${#keys[@]} key files, so 'builder' gets the first 256 by name alone"
    fi
    if ((others > 0)); then
      echo "::warning::maintainers holds $others entries that are no regular file named <fingerprint>.asc, so 'builder' gets none of them"
    fi
  fi
  if dir_ok "$STATUSES"; then
    for f in "$STATUSES"/*; do
      # The records of the run, such as _upstream, start with _
      [[ "${f##*/}" =~ ^(${name_re}|_[a-z]+)$ ]] || continue
      take "$f" ".status/${f##*/}" "$results_max"
    done
  fi
  if dir_ok "$HANDOFF"; then
    # The key files of a package pass together, at most 32 of 256 KiB in all, or none of them
    declare -A key_count=() key_bytes=() keys_over=()
    list=$(mktemp) || exit 1
    (cd "$HANDOFF" && find prepared -type f -printf '%s %p\0' 2>/dev/null) >"$list" || true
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
        echo "::warning::handoff/prepared/$name/keys/pgp holds $count key files of $bytes bytes, past 32 files or 262144 bytes, so 'builder' gets none of them"
      fi
    done
    (cd "$HANDOFF" && find prepared status rules hosts -type f -print0 2>/dev/null || true) |
      while IFS= read -r -d '' f; do
        # status/_unverified lists the packages that verify did not reach, status/_moved their moved sources
        if [[ "$f" =~ ^prepared/(${name_re})/(PKGBUILD|\.SRCINFO|base|aur-log|keys/pgp/([0-9A-F]{40}|[0-9A-F]{64})\.asc)$ ]] ||
          [[ "$f" =~ ^(status/(${name_re}|_unverified|_moved)|rules/${name_re}|hosts/${name_re})$ ]]; then
          [[ "$f" != prepared/*/keys/pgp/* || -z "${keys_over[${BASH_REMATCH[1]}]:-}" ]] || continue
          max=$(handoff_max "$f") || exit 1
          take "$HANDOFF/$f" "handoff/$f" "$max"
        fi
      done
  fi
  # Each answer is named by the SHA-256 of its URL
  if dir_ok "$GITLAB_ANSWERS"; then
    for f in "$GITLAB_ANSWERS"/*; do
      [[ "${f##*/}" =~ ^[0-9a-f]{64}$ ]] || continue
      take "$f" ".gitlab/${f##*/}" "$results_max"
    done
  fi
fi
chown -R builder:builder "$WORK"
