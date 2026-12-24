#!/usr/bin/env bash
#
# gpg-sign-stub.sh - The gpg.openpgp.program of the signed amend of aur_commit_push: runs the gpg of the user
# without gpg.conf, so that the key git names is the one signer.

set -euo pipefail
exec "${AUR_GPG_PROGRAM:-gpg}" --no-options "$@"
