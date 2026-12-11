#!/usr/bin/env bash
#
# lib.sh - Sources the files of lib/ for the scripts; strategies source lib/common.sh, and
# pypi.sh lib/pep440.sh and lib/requires.sh too, rubygems.sh lib/gemver.sh
#
# Usage: source "$SCRIPT_DIR/lib.sh"; it sets SCRIPT_DIR to its own directory

set -euo pipefail

SCRIPT_DIR=${BASH_SOURCE[0]%/*}
[[ "$SCRIPT_DIR" != "${BASH_SOURCE[0]}" ]] || SCRIPT_DIR=.

# shellcheck source=lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
# shellcheck source=lib/pep440.sh
source "$SCRIPT_DIR/lib/pep440.sh"
# shellcheck source=lib/gemver.sh
source "$SCRIPT_DIR/lib/gemver.sh"
# shellcheck source=lib/requires.sh
source "$SCRIPT_DIR/lib/requires.sh"
# shellcheck source=lib/config.sh
source "$SCRIPT_DIR/lib/config.sh"
# shellcheck source=lib/pkgbuild.sh
source "$SCRIPT_DIR/lib/pkgbuild.sh"
# shellcheck source=lib/aur.sh
source "$SCRIPT_DIR/lib/aur.sh"
# shellcheck source=lib/prepared.sh
source "$SCRIPT_DIR/lib/prepared.sh"
# shellcheck source=lib/arch.sh
source "$SCRIPT_DIR/lib/arch.sh"
# shellcheck source=lib/archdb.sh
source "$SCRIPT_DIR/lib/archdb.sh"
# shellcheck source=lib/pyrules.sh
source "$SCRIPT_DIR/lib/pyrules.sh"
# shellcheck source=lib/rbrules.sh
source "$SCRIPT_DIR/lib/rbrules.sh"
# shellcheck source=lib/sums.sh
source "$SCRIPT_DIR/lib/sums.sh"
# shellcheck source=lib/source.sh
source "$SCRIPT_DIR/lib/source.sh"
# shellcheck source=lib/pgp.sh
source "$SCRIPT_DIR/lib/pgp.sh"
# shellcheck source=lib/issue.sh
source "$SCRIPT_DIR/lib/issue.sh"
# shellcheck source=lib/status.sh
source "$SCRIPT_DIR/lib/status.sh"
# shellcheck source=lib/stats.sh
source "$SCRIPT_DIR/lib/stats.sh"
# shellcheck source=lib/alerts.sh
source "$SCRIPT_DIR/lib/alerts.sh"
# shellcheck source=lib/version.sh
source "$SCRIPT_DIR/lib/version.sh"
