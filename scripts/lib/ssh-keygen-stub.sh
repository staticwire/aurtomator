#!/usr/bin/env bash
#
# ssh-keygen-stub.sh - The gpg.ssh.program of pgp_git: fails each SSH signature check and prints nothing.
# git gets SIGPIPE unless check-novalidate and verify read the commit; find-principals has the stdin of git.

set -euo pipefail
case "${2:-}" in
  check-novalidate | verify) cat >/dev/null ;;
esac
exit 1
