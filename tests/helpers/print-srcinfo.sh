#!/usr/bin/env bash
# Prints the lines of a .SRCINFO that the tests of signatures read for PKGBUILD $1: pkgver,
# pkgrel, the arches, the sources of each arch and validpgpkeys
# shellcheck disable=SC2154

# shellcheck source=/dev/null
source "$1"
printf 'pkgbase = %s\n\tpkgver = %s\n\tpkgrel = %s\n' "$pkgname" "$pkgver" "$pkgrel"
printf '\tarch = %s\n' "${arch[@]}"
for name in "${arch[@]}"; do
  array="source_$name"
  [[ "$name" != any ]] || array=source
  declare -n entries="$array"
  for entry in "${entries[@]}"; do
    printf '\t%s = %s\n' "$array" "$entry"
  done
done
[[ -z "${validpgpkeys[*]}" ]] || printf '\tvalidpgpkeys = %s\n' "${validpgpkeys[@]}"
printf '\npkgname = %s\n' "$pkgname"
