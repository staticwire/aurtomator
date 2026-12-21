#!/usr/bin/env bash
# Mock git: AUR clones and ls-remote get the repo of aur_srcinfo_remote or the empty one, and ls-remote fails
# with aur-ls-remote.fail and logs its URL to aur-ls-remote.log and waits 20 s with aur-ls-remote.stall

# Options of git -c come before the command and go on to real git
configs=()
while [[ "${1:-}" == -c && $# -ge 2 ]]; do
  configs+=(-c "$2")
  shift 2
done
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
    exec /usr/bin/git "${configs[@]}" clone "${@:2:$#-3}" "file://$remote" "${@: -1}"
  fi
  if [[ -e "$TEST_TMPDIR/aur-ls-remote.fail" ]]; then
    echo "fatal: unable to access '$url': Could not resolve host: aur.archlinux.org" >&2
    exit 128
  fi
  if [[ -e "$TEST_TMPDIR/aur-ls-remote.stall" ]]; then
    echo "$url" >>"$TEST_TMPDIR/aur-ls-remote.log"
    exec sleep 20
  fi
  exec /usr/bin/git "${configs[@]}" ls-remote "file://$remote" "${@:3}"
fi
exec /usr/bin/git "${configs[@]}" "$@"
