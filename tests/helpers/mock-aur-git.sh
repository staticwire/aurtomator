#!/usr/bin/env bash
# Mock git for the bats tests: AUR clones and ls-remote get the repo of aur_srcinfo_remote for the name, or the
# empty repo that the AUR serves for a package it lacks, and ls-remote fails while aur-ls-remote.fail exists

url=""
if [[ "${1:-}" == clone ]] && (($# >= 3)); then
  url=${*: -2:1}
elif [[ "${1:-}" == ls-remote ]] && (($# >= 2)); then
  url=$2
fi
if [[ "$url" == https://aur.archlinux.org/* ]]; then
  name=${url#https://aur.archlinux.org/}
  remote="$TEST_TMPDIR/aur-remote/${name%.git}.git"
  if [[ "$name" == */* || ! -d "$remote" ]]; then
    remote="$TEST_TMPDIR/aur-empty.git"
    [[ -d "$remote" ]] || /usr/bin/git init -q --bare -b master "$remote" || exit 128
  fi
  if [[ "$1" == clone ]]; then
    exec /usr/bin/git clone "${@:2:$#-3}" "file://$remote" "${@: -1}"
  fi
  if [[ -e "$TEST_TMPDIR/aur-ls-remote.fail" ]]; then
    echo "fatal: unable to access '$url': Could not resolve host: aur.archlinux.org" >&2
    exit 128
  fi
  exec /usr/bin/git ls-remote "file://$remote" "${@:3}"
fi
exec /usr/bin/git "$@"
