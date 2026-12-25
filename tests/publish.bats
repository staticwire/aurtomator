#!/usr/bin/env bats

load helpers/setup.sh
bats_require_minimum_version 1.5.0

setup() {
  setup_test_env
  source "$TEST_TMPDIR/scripts/lib.sh"
  H1=$(printf '1%.0s' {1..64})
  H2=$(printf '2%.0s' {1..64})
  H3=$(printf 'a%.0s' {1..64})
  H4=$(printf 'b%.0s' {1..64})
  OLD="$TEST_TMPDIR/old.PKGBUILD"
  NEW="$TEST_TMPDIR/new.PKGBUILD"
}

teardown() {
  # A GNUPGHOME of a test keeps an agent and a socket directory that gpg makes under /run/user
  if [[ "${GNUPGHOME:-}" == "$TEST_TMPDIR"/* ]]; then
    gpgconf --homedir "$GNUPGHOME" --kill all 2>/dev/null || true
    [[ "$(gpgconf --homedir "$GNUPGHOME" --list-dirs socketdir)" == "$GNUPGHOME" ]] ||
      gpgconf --homedir "$GNUPGHOME" --remove-socketdir 2>/dev/null || true
  fi
  teardown_test_env
}

# Helper: PKGBUILD with the given pkgver, pkgrel and checksum block
# Usage: write_pkgbuild <path> <pkgver> <pkgrel> <sums block>
write_pkgbuild() {
  cat >"$1" <<EOF
pkgname=demo
pkgver=$2
pkgrel=$3
pkgdesc="demo"
arch=('x86_64')
url="https://example.com"
license=('MIT')
source=("https://example.com/demo-\${pkgver}.tar.gz"
        "local.patch")
$4

package() {
  install -Dm755 demo "\$pkgdir/usr/bin/demo"
}
EOF
}

# Helper: .SRCINFO with the given pkgver, pkgrel and two sha256sums
# Usage: write_srcinfo <path> <pkgver> <pkgrel> <sum1> <sum2>
write_srcinfo() {
  printf '%s\n' \
    "pkgbase = demo" \
    $'\tpkgdesc = demo' \
    $'\tpkgver = '"$2" \
    $'\tpkgrel = '"$3" \
    $'\turl = https://example.com' \
    $'\tarch = x86_64' \
    $'\tlicense = MIT' \
    $'\tsource = https://example.com/demo-'"$2"'.tar.gz' \
    $'\tsource = local.patch' \
    $'\tsha256sums = '"$4" \
    $'\tsha256sums = '"$5" \
    "" \
    "pkgname = demo" >"$1"
}

# Helper: commit <name> with <content> to the AUR repo of demo; $PREPARED/base gets the new HEAD
aur_add_file() {
  local work="$TEST_TMPDIR/aur-work-demo"
  printf '%s\n' "$2" >"$work/$1"
  git -C "$work" add "$1"
  git -C "$work" -c user.name=aur -c user.email=aur@example.invalid \
    -c commit.gpgsign=false commit -qm "add $1"
  git -C "$work" push -q "$AUR_REMOTE" master
  git -C "$AUR_REMOTE" rev-parse HEAD >"$PREPARED/base"
}

# Helper: a makepkg that prints the given .SRCINFO, or "pkgbase = demo" without one, and a namcap
# that exits 0
mock_pkg_tools() {
  if [[ -n "${1:-}" ]]; then
    printf '#!/usr/bin/env bash\ncat %q\n' "$1" >"$MOCK_DIR/makepkg"
  else
    printf '#!/usr/bin/env bash\necho "pkgbase = demo"\n' >"$MOCK_DIR/makepkg"
  fi
  printf '#!/usr/bin/env bash\nexit 0\n' >"$MOCK_DIR/namcap"
  chmod +x "$MOCK_DIR/makepkg" "$MOCK_DIR/namcap"
}

# Helper: a curl that answers the source check with a file, and an
# updpkgsums that keeps the checksums
mock_source_tools() {
  printf '#!/usr/bin/env bash\nprintf "200 application/octet-stream"\n' >"$MOCK_DIR/curl"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$MOCK_DIR/updpkgsums"
  chmod +x "$MOCK_DIR/curl" "$MOCK_DIR/updpkgsums"
}

# === update-pkg.sh --prepare ===

@test "update-pkg --prepare: hands over the files and the AUR HEAD, pushes nothing" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  mock_source_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qx 'pkgver=1.1.0' "$TEST_TMPDIR/out/demo/PKGBUILD"
  grep -qx 'pkgbase = demo' "$TEST_TMPDIR/out/demo/.SRCINFO"
  [ "$(cat "$TEST_TMPDIR/out/demo/base")" = "$AUR_BASE" ]
  grep -qx 'https://aur.archlinux.org/demo.git' "$TEST_TMPDIR/clone-urls"
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.0.0" ]
}

@test "update-pkg --prepare: hands over the AUR files when the AUR has the version" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '0.9.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  cmp "$OLD" "$TEST_TMPDIR/out/demo/PKGBUILD"
  cmp "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/out/demo/.SRCINFO"
  [ "$(cat "$TEST_TMPDIR/out/demo/base")" = "$AUR_BASE" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "0.9.0" ]
}

# Packages added without current get the version the AUR has, and the
# pkgrel the AUR maintainer raised has to stay
@test "update-pkg --prepare: keeps the AUR pkgrel when the AUR has the version" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo"
  write_pkgbuild "$OLD" 1.0.0 3 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 3 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  [[ "$output" == *"demo already at 1.0.0 on AUR, nothing to do"* ]]
  cmp "$OLD" "$TEST_TMPDIR/out/demo/PKGBUILD"
}

# Without current, the rules of check-all.sh compare the new version with nothing, so
# update-pkg.sh compares it with pkgver of the AUR .SRCINFO
@test "update-pkg --prepare: prepares no equal version in another spelling below the AUR pkgrel" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  mock_source_tools
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: 1.0.0"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.00.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
}

@test "update-pkg --prepare: without current, holds a downgrade, a jump and a held alert against the AUR" {
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  mock_source_tools
  # Runs update-pkg.sh for version $1 of a YAML without current that ends with $2
  prepare_without_current() {
    create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
$2"
    rm -rf "$TEST_TMPDIR/out"
    run "$TEST_TMPDIR/scripts/update-pkg.sh" demo "$1" --prepare "$TEST_TMPDIR/out"
  }
  prepare_without_current 0.5.0 ""
  [ "$status" -eq 1 ]
  [[ "$output" == *"demo has 1.0.0 on the AUR, and 0.5.0 is below it"* ]]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
  prepare_without_current 2026111600 ""
  [ "$status" -eq 1 ]
  [[ "$output" == *"demo has 1.0.0 on the AUR, and 1.0.0 to 2026111600 is a version jump"* ]]
  prepare_without_current 2.0.0 $'alerts:\n  - when: major\n    hold: true\n    note: Split package'
  [ "$status" -eq 1 ]
  [[ "$output" == *"demo has 1.0.0 on the AUR, and an alert holds 1.0.0 to 2.0.0: Split package"* ]]
  prepare_without_current 0.5.0 "allow_downgrade: true"
  [ "$status" -eq 0 ]
  grep -qx 'pkgver=0.5.0' "$TEST_TMPDIR/out/demo/PKGBUILD"
  prepare_without_current 1.1.0 ""
  [ "$status" -eq 0 ]
  grep -qx 'pkgver=1.1.0' "$TEST_TMPDIR/out/demo/PKGBUILD"
}

@test "update-pkg --prepare: reads hold, allow_downgrade and allow_version_jump in any case" {
  local value
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  mock_source_tools
  # Runs update-pkg.sh for version $1 of a YAML without current that ends with $2
  prepare_without_current() {
    create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
$2"
    rm -rf "$TEST_TMPDIR/out"
    run "$TEST_TMPDIR/scripts/update-pkg.sh" demo "$1" --prepare "$TEST_TMPDIR/out"
  }
  for value in True TRUE; do
    prepare_without_current 2.0.0 $'alerts:\n  - when: major\n    hold: '"$value"$'\n    note: Split package'
    [ "$status" -eq 1 ]
    [[ "$output" == *"demo has 1.0.0 on the AUR, and an alert holds 1.0.0 to 2.0.0: Split package"* ]]
    prepare_without_current 0.5.0 "allow_downgrade: $value"
    [ "$status" -eq 0 ]
    grep -qx 'pkgver=0.5.0' "$TEST_TMPDIR/out/demo/PKGBUILD"
    prepare_without_current 2026111600 "allow_version_jump: $value"
    [ "$status" -eq 0 ]
    grep -qx 'pkgver=2026111600' "$TEST_TMPDIR/out/demo/PKGBUILD"
  done
  for value in False FALSE; do
    prepare_without_current 0.5.0 "allow_downgrade: $value"
    [ "$status" -eq 1 ]
    [[ "$output" == *"demo has 1.0.0 on the AUR, and 0.5.0 is below it"* ]]
  done
}

@test "update-pkg --prepare: fails the step from the AUR pkgver that a requires rule with hold fires on" {
  create_test_package "demo" "pypi" "upstream:
  registry: zensical
alerts:
  - requires: changed
    hold: true"
  write_pkgbuild "$OLD" 0.0.74 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 0.0.74 1 SKIP SKIP
  # The requires rules run for packages with Python in depends
  sed -i 's/^\tlicense = MIT$/&\n\tdepends = python/' "$TEST_TMPDIR/old.SRCINFO"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 0.1.3 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"demo has 0.0.74 on the AUR, and an alert holds 0.0.74 to 0.1.3: drops deepmerge"* ]]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
}

# Only rules with hold: true keep the update back here
@test "update-pkg --prepare: asks PyPI nothing for a requires rule without hold" {
  create_test_package "demo" "pypi" "upstream:
  registry: flaky
alerts:
  - requires: changed"
  write_pkgbuild "$OLD" 1.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  mock_source_tools
  export CURL_ARGS_LOG="$TEST_TMPDIR/curl-args"
  : >"$CURL_ARGS_LOG"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 3.2.1 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qx 'pkgver=3.2.1' "$TEST_TMPDIR/out/demo/PKGBUILD"
  run grep -c pypi.org "$CURL_ARGS_LOG"
  [ "$output" = 0 ]
}

# check-all.sh compares with current, which lags the AUR after a push by hand
@test "update-pkg --prepare: with current below the AUR, holds a downgrade, a jump and a held alert against the AUR" {
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  mock_source_tools
  # Runs update-pkg.sh for version $1 of a YAML at current 0.9.0 that ends with $2
  prepare_behind() {
    create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '0.9.0'
$2"
    rm -rf "$TEST_TMPDIR/out"
    run "$TEST_TMPDIR/scripts/update-pkg.sh" demo "$1" --prepare "$TEST_TMPDIR/out"
  }
  prepare_behind 0.9.5 ""
  [ "$status" -eq 1 ]
  [[ "$output" == *"demo has 1.0.0 on the AUR, and 0.9.5 is below it"* ]]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
  prepare_behind 2026111600 "allow_version_jump: false"
  [ "$status" -eq 1 ]
  [[ "$output" == *"demo has 1.0.0 on the AUR, and 1.0.0 to 2026111600 is a version jump"* ]]
  prepare_behind 2.0.0 $'alerts:\n  - when: major\n    hold: true\n    note: Hand edit'
  [ "$status" -eq 1 ]
  [[ "$output" == *"demo has 1.0.0 on the AUR, and an alert holds 1.0.0 to 2.0.0: Hand edit"* ]]
  prepare_behind 0.9.5 "allow_downgrade: true"
  [ "$status" -eq 0 ]
  grep -qx 'pkgver=0.9.5' "$TEST_TMPDIR/out/demo/PKGBUILD"
  prepare_behind 1.1.0 ""
  [ "$status" -eq 0 ]
  grep -qx 'pkgver=1.1.0' "$TEST_TMPDIR/out/demo/PKGBUILD"
}

@test "update-pkg --prepare: with current, goes on past a .SRCINFO without a readable pkgver" {
  local drop
  mock_pkg_tools
  mock_source_tools
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  for drop in "" pkgver; do
    rm -rf "$TEST_TMPDIR/aur-remote" "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/out"
    write_pkgbuild "$OLD" latest 1 "sha256sums=('SKIP' 'SKIP')"
    write_srcinfo "$TEST_TMPDIR/old.SRCINFO" latest 1 SKIP SKIP
    [[ -z "$drop" ]] || sed -i "/^\t$drop = /d" "$TEST_TMPDIR/old.SRCINFO"
    make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
    run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
    [ "$status" -eq 0 ]
    [[ "$output" == *"The AUR '.SRCINFO' of demo holds no 'pkgver' that aurtomator takes ('A-Za-z0-9._+' with a digit), so only 'current' counts for 1.1.0"* ]]
  done
}

@test "update-pkg --prepare: hands over the AUR files when the AUR has the version in quotes" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '0.9.0'"
  write_pkgbuild "$OLD" '"1.0.0"' 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  [[ "$output" == *"demo already at 1.0.0 on AUR, nothing to do"* ]]
  cmp "$OLD" "$TEST_TMPDIR/out/demo/PKGBUILD"
}

@test "update-pkg --prepare: keeps the AUR pkgrel of a version with a comment after it" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo"
  write_pkgbuild "$OLD" '1.0.0 # stable' 3 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 3 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  cmp "$OLD" "$TEST_TMPDIR/out/demo/PKGBUILD"
}

# The update writes pkgver= and pkgrel= lines whole, so the quote this line opens
# would close nowhere and the text below it would turn into code
@test "update-pkg --prepare: refuses a pkgver= line with more than one value and a comment" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')
pkgver=1.0.0 _note='
echo text of the AUR copy #'"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  mock_source_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"AUR 'PKGBUILD' has lines the update cannot rewrite"* ]]
  [[ "$output" == *"11: pkgver=1.0.0 _note='"* ]]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
}

@test "update-pkg: stops on an AUR PKGBUILD whose pkgrel bash reads from a line the update does not read" {
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('$H1' '$H2')"
  run _edit_parts_ok "$(_pkgbuild_parts "$OLD")" "AUR 'PKGBUILD'"
  [ "$status" -eq 0 ]
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('$H1' '$H2')
pkgrel=3"
  [ "$(bash -c 'source "$1"; echo "$pkgrel"' -- "$OLD")" = 3 ]
  run _edit_parts_ok "$(_pkgbuild_parts "$OLD")" "AUR 'PKGBUILD'"
  [ "$status" -eq 1 ]
  [[ "$output" == *"has lines the update cannot rewrite"* ]]
  [[ "$output" == *": pkgrel=3"* ]]
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('$H1' '$H2')
  pkgrel=3"
  [ "$(bash -c 'source "$1"; echo "$pkgrel"' -- "$OLD")" = 3 ]
  run _edit_parts_ok "$(_pkgbuild_parts "$OLD")" "AUR 'PKGBUILD'"
  [ "$status" -eq 1 ]
  [[ "$output" == *"has lines the update cannot rewrite"* ]]
  [[ "$output" == *":   pkgrel=3"* ]]
}

@test "update-pkg --prepare: refuses a pkgrel= line with more than one value and a comment" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')
pkgrel=1 _note='
echo text of the AUR copy #'"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  mock_source_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"11: pkgrel=1 _note='"* ]]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
}

# In a here-document a pkgver= line is text, and the new line can end the document early
@test "update-pkg --prepare: refuses a pkgver= line below a function" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')
_text() {
  cat <<'pkgver=1.1.0'
pkgver=1.0.0
echo text of the AUR copy
pkgver=1.1.0
}"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  mock_source_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"13: pkgver=1.0.0"* ]]
  [[ "$output" == *"15: pkgver=1.1.0"* ]]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
}

@test "update-pkg --prepare: hands over nothing when awk fails on the lines the update rewrites" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  mock_source_tools
  refuse_cmd awk NOEDIT

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [ ! -e "$TEST_TMPDIR/out/demo/PKGBUILD" ]
}

@test "update-pkg --prepare: rewrites a pkgver= line with quotes and a comment" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" "'1.0.0' # stable" '"1"' "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  mock_source_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qx 'pkgver=1.1.0' "$TEST_TMPDIR/out/demo/PKGBUILD"
  grep -qx 'pkgrel=1' "$TEST_TMPDIR/out/demo/PKGBUILD"
}

# Helper: an AUR repository of demo at 1.0.0 with SKIP checksums, and the tools of an update
namcap_case() {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  mock_source_tools
}

@test "update-pkg --prepare: stops when namcap fails" {
  namcap_case
  printf '#!/usr/bin/env bash\necho "PKGBUILD (demo) W: Missing Maintainer tag"\necho "Traceback (most recent call last):" >&2\nexit 1\n' >"$MOCK_DIR/namcap"

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"namcap exited with code 1:"* ]]
  [[ "$output" == *"Traceback (most recent call last):"* ]]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
}

# namcap 3.6.0 exits 0 on a file it cannot read
@test "update-pkg --prepare: stops on namcap lines that are no findings" {
  namcap_case
  printf '#!/usr/bin/env bash\necho "PKGBUILD (demo) W: Missing Maintainer tag"\necho "Error: Problem reading PKGBUILD"\n' >"$MOCK_DIR/namcap"

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"namcap printed lines that are no findings:"* ]]
  [[ "$output" == *"Error: Problem reading PKGBUILD"* ]]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
}

# bash and python print warnings of their own under these variables
@test "update-pkg --prepare: runs namcap without the locale and the python variables of the user" {
  local var
  namcap_case
  printf '#!/usr/bin/env bash\n[[ "${LC_ALL:-}" != de_DE.UTF-8 && -z "${PYTHONWARNINGS:-}${PYTHONVERBOSE:-}" ]] || echo "a warning"\n' >"$MOCK_DIR/namcap"
  for var in LC_ALL=de_DE.UTF-8 PYTHONWARNINGS=default PYTHONVERBOSE=1; do
    echo "$var"
    run env "$var" "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out-$var"
    [ "$status" -eq 0 ]
  done
}

# makepkg writes the text into .SRCINFO and into the checksum arrays that updpkgsums takes from it
@test "update-pkg --prepare: stops when the makepkg.conf of the user prints text" {
  local line
  namcap_case
  mkdir "$TEST_TMPDIR/home"
  # Text can depend on the variables that the update sets and on the name of the program
  for line in "echo a line" '[[ -z "${SRCDEST:-}" ]] || echo a line' '[[ -z "${BUILDDIR:-}" ]] || echo a line' \
    '[[ "${0##*/}" != makepkg ]] || echo a line'; do
    echo "$line" | tee "$TEST_TMPDIR/home/.makepkg.conf"
    HOME="$TEST_TMPDIR/home" XDG_CONFIG_HOME="$TEST_TMPDIR/home" run env -u SRCDEST -u BUILDDIR \
      "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
    [ "$status" -eq 1 ]
    [ ! -e "$TEST_TMPDIR/out/demo" ]
  done
}

@test "update-pkg --prepare: takes the findings of namcap of every package of a split PKGBUILD" {
  namcap_case
  printf '#!/usr/bin/env bash\necho "PKGBUILD (demo-a) W: Missing Maintainer tag"\necho "PKGBUILD (demo-b) I: Info"\n' >"$MOCK_DIR/namcap"

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [[ "$output" == *"PKGBUILD (demo-a) W: Missing Maintainer tag"* ]]
}

# === update-pkg.sh --arch-out ===

# Helper: a makepkg whose --printsrcinfo prints the .SRCINFO of arch_srcinfo
# for the PKGBUILD, an updpkgsums that writes its sums, and a silent namcap
mock_arch_tools() {
  cat >"$MOCK_DIR/makepkg" <<EOF
#!/usr/bin/env bash
[[ " \$* " == *" --printsrcinfo "* ]] || exit 0
source "$TESTS_DIR/helpers/setup.sh"
source ./PKGBUILD
arch_srcinfo /dev/stdout "\$pkgver" "\${arch[@]}"
EOF
  cat >"$MOCK_DIR/updpkgsums" <<EOF
#!/usr/bin/env bash
source "$TESTS_DIR/helpers/setup.sh"
source ./PKGBUILD
sums=""
for a in "\${arch[@]}"; do
  sums+="sha256sums_\$a=('\$(arch_sum "\$a" "\$pkgver")')"\$'\n'
done
SUMS="\$sums" awk '/^sha256sums_[a-z0-9_]+=\(/ { if (!done) printf "%s", ENVIRON["SUMS"]; done = 1; next } { print }' PKGBUILD >PKGBUILD.new
mv PKGBUILD.new PKGBUILD
EOF
  printf '#!/usr/bin/env bash\nexit 0\n' >"$MOCK_DIR/namcap"
  chmod +x "$MOCK_DIR/makepkg" "$MOCK_DIR/updpkgsums" "$MOCK_DIR/namcap"
}

# Helper: jdk-temurin-ea-bin at 28+22 on the AUR and, with arches given, at 28+23 with only those
# arches and the others in arch_out; then mock_arch_tools and mock_heads
setup_arch_prepare() {
  local first arch yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml"
  create_test_package jdk-temurin-ea-bin webpage-scrape "upstream:
  url: https://api.adoptium.net/v3/info/release_names
  pattern: 'jdk-([0-9]+)'
current: 28+22"
  arch_pkgbuild "$OLD"
  arch_srcinfo "$TEST_TMPDIR/old.SRCINFO"
  make_aur_remote jdk-temurin-ea-bin "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  first=$AUR_BASE
  if (($# > 0)); then
    AUR_BASE=$(aur_arch_commit 28+23 "$@")
    yq -i '.current = "28+23"' "$yml"
    for arch in "${ARCH_ALL[@]}"; do
      [[ " $* " == *" $arch "* ]] || ARCH="$arch" COMMIT="$first" yq -i '.arch_out[strenv(ARCH)] = strenv(COMMIT)' "$yml"
    done
  fi
  mock_arch_tools
  mock_heads
  ARCH_OUT_DIR="$TEST_TMPDIR/out/jdk-temurin-ea-bin"
}

@test "update-pkg --prepare: takes the arches of --arch-out out of arch=()" {
  setup_arch_prepare
  archive_missing aarch64 28+23
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --arch-out aarch64 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qx 'pkgver=28+23' "$ARCH_OUT_DIR/PKGBUILD"
  grep -qx "arch=('x86_64' 'powerpc64le' 'riscv64')" "$ARCH_OUT_DIR/PKGBUILD"
  grep -q '^source_aarch64=' "$ARCH_OUT_DIR/PKGBUILD"
  run ! grep -q '^sha256sums_aarch64=' "$ARCH_OUT_DIR/PKGBUILD"
  run ! grep -q aarch64 "$ARCH_OUT_DIR/.SRCINFO"
  grep -qx $'\tarch = riscv64' "$ARCH_OUT_DIR/.SRCINFO"
  [ "$(cat "$ARCH_OUT_DIR/base")" = "$AUR_BASE" ]
}

@test "update-pkg --prepare: keeps an arch of --arch-out whose archives answer" {
  setup_arch_prepare
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --arch-out aarch64 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [[ "$output" == *"The archives of aarch64 answer, so it stays in arch=()"* ]]
  grep -qx "arch=('x86_64' 'aarch64' 'powerpc64le' 'riscv64')" "$ARCH_OUT_DIR/PKGBUILD"
  grep -qx "sha256sums_aarch64=('$(arch_sum aarch64 28+23)')" "$ARCH_OUT_DIR/PKGBUILD"
}

@test "update-pkg --prepare: puts an arch out back at a new version" {
  setup_arch_prepare x86_64 powerpc64le riscv64
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+24 --arch-out "" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qx 'pkgver=28+24' "$ARCH_OUT_DIR/PKGBUILD"
  grep -qx "arch=('x86_64' 'aarch64' 'powerpc64le' 'riscv64')" "$ARCH_OUT_DIR/PKGBUILD"
  grep -qx "sha256sums_aarch64=('$(arch_sum aarch64 28+24)')" "$ARCH_OUT_DIR/PKGBUILD"
  grep -qx $'\tarch = aarch64' "$ARCH_OUT_DIR/.SRCINFO"
}

@test "update-pkg --prepare: puts an arch back at the version the AUR has, with its pkgrel" {
  setup_arch_prepare x86_64 powerpc64le riscv64
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --arch-out "" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [[ "$output" != *"nothing to do"* ]]
  grep -qx 'pkgver=28+23' "$ARCH_OUT_DIR/PKGBUILD"
  grep -qx 'pkgrel=1' "$ARCH_OUT_DIR/PKGBUILD"
  grep -qx "arch=('x86_64' 'aarch64' 'powerpc64le' 'riscv64')" "$ARCH_OUT_DIR/PKGBUILD"
  grep -qx "sha256sums_aarch64=('$(arch_sum aarch64 28+23)')" "$ARCH_OUT_DIR/PKGBUILD"
  grep -qx $'\tarch = aarch64' "$ARCH_OUT_DIR/.SRCINFO"
  [ "$(cat "$ARCH_OUT_DIR/base")" = "$AUR_BASE" ]
}

# The AUR pkgrel goes into a sed replacement, where /e runs a line as a command
@test "update-pkg --prepare: refuses an AUR pkgrel that makepkg does not take" {
  local work="$TEST_TMPDIR/aur-work-jdk-temurin-ea-bin" rel='1/;s/.*/true/e;#'
  setup_arch_prepare x86_64 powerpc64le riscv64
  awk -v rel="$rel" '/^pkgrel=/ { print "pkgrel=\047" rel "\047"; next } { print }' "$work/PKGBUILD" >"$work/PKGBUILD.new"
  awk -v rel="$rel" '/^\tpkgrel = / { print "\tpkgrel = " rel; next } { print }' "$work/.SRCINFO" >"$work/.SRCINFO.new"
  mv "$work/PKGBUILD.new" "$work/PKGBUILD"
  mv "$work/.SRCINFO.new" "$work/.SRCINFO"
  git -C "$work" -c user.name=aur -c user.email=aur@example.invalid -c commit.gpgsign=false commit -qam "pkgrel"
  git -C "$work" push -q "$AUR_REMOTE" master

  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --arch-out "" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The AUR 'PKGBUILD' has 'pkgrel' '1/;s/.*/true/e;#', which 'makepkg' does not take"* ]]
  [ ! -e "$ARCH_OUT_DIR" ]
}

@test "update-pkg --prepare: puts the arches back in the order of their commit" {
  setup_arch_prepare x86_64 riscv64
  archive_missing powerpc64le 28+24
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+24 --arch-out powerpc64le --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qx "arch=('x86_64' 'aarch64' 'riscv64')" "$ARCH_OUT_DIR/PKGBUILD"
}

@test "update-pkg --prepare: hands over the AUR files when no arch moves at the version the AUR has" {
  setup_arch_prepare x86_64 powerpc64le riscv64
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --arch-out aarch64 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  [ "$(cat "$ARCH_OUT_DIR/PKGBUILD")" = "$(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)" ]
  [ "$(cat "$ARCH_OUT_DIR/.SRCINFO")" = "$(git -C "$AUR_REMOTE" show HEAD:.SRCINFO)" ]
}

@test "update-pkg --prepare: fails on an arch line it cannot edit" {
  local work="$TEST_TMPDIR/aur-work-jdk-temurin-ea-bin"
  setup_arch_prepare
  sed -i "s/^arch=('x86_64' /arch=('x86_64'\n  /" "$work/PKGBUILD"
  git -C "$work" -c user.name=aur -c user.email=aur@example.invalid -c commit.gpgsign=false commit -qam "two lines"
  git -C "$work" push -q "$AUR_REMOTE" master
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --arch-out aarch64 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"'--arch-out' needs one 'arch=(...)' line of plain arch names in the 'PKGBUILD'"* ]]
  [ ! -e "$ARCH_OUT_DIR" ]
}

# Helper: jdk-temurin-ea-bin with SKIP in every checksum array, at 28+22 on the AUR and, with
# arches given, at 28+23 with only those arches and the others in arch_out
setup_skip_arch_prepare() {
  local first arch skip='s/^(sha256sums_[a-z0-9_]+=\()[^)]*\)/\1'\''SKIP'\'')/; s/^(\tsha256sums_[a-z0-9_]+ = ).*/\1SKIP/'
  local work="$TEST_TMPDIR/aur-work-jdk-temurin-ea-bin" yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml"
  setup_arch_prepare
  first=$AUR_BASE
  sed -i -E "$skip" "$work/PKGBUILD" "$work/.SRCINFO"
  # ARCH_NOTE, if set, is a comment after the array of aarch64
  [[ -z "${ARCH_NOTE:-}" ]] || sed -i "s/^sha256sums_aarch64=('SKIP')\$/& $ARCH_NOTE/" "$work/PKGBUILD"
  git -C "$work" -c user.name=aur -c user.email=aur@example.invalid -c commit.gpgsign=false commit -qam skip
  git -C "$work" push -q "$AUR_REMOTE" master
  AUR_BASE=$(git -C "$AUR_REMOTE" rev-parse HEAD)
  if (($# > 0)); then
    first=$AUR_BASE
    arch_pkgbuild "$work/PKGBUILD" 28+23 "$@"
    arch_srcinfo "$work/.SRCINFO" 28+23 "$@"
    sed -i -E "$skip" "$work/PKGBUILD" "$work/.SRCINFO"
    git -C "$work" -c user.name=aur -c user.email=aur@example.invalid -c commit.gpgsign=false commit -qam 28+23
    git -C "$work" push -q "$AUR_REMOTE" master
    AUR_BASE=$(git -C "$AUR_REMOTE" rev-parse HEAD)
    yq -i '.current = "28+23"' "$yml"
    for arch in "${ARCH_ALL[@]}"; do
      [[ " $* " == *" $arch "* ]] || ARCH="$arch" COMMIT="$first" yq -i '.arch_out[strenv(ARCH)] = strenv(COMMIT)' "$yml"
    done
  fi
  cat >"$MOCK_DIR/makepkg" <<EOF
#!/usr/bin/env bash
[[ " \$* " == *" --printsrcinfo "* ]] || exit 0
source "$TESTS_DIR/helpers/setup.sh"
source ./PKGBUILD
arch_srcinfo /dev/stdout "\$pkgver" "\${arch[@]}" | sed -E '$skip'
EOF
  printf '#!/usr/bin/env bash\necho "updpkgsums ran" >&2\nexit 1\n' >"$MOCK_DIR/updpkgsums"
}

# makepkg -g writes no checksum array for an arch outside arch=(), and no updpkgsums runs for SKIP
@test "update-pkg --prepare: drops the SKIP checksums of an arch it takes out" {
  setup_skip_arch_prepare
  archive_missing aarch64 28+23
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --arch-out aarch64 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qx "arch=('x86_64' 'powerpc64le' 'riscv64')" "$ARCH_OUT_DIR/PKGBUILD"
  run ! grep -q '^sha256sums_aarch64=' "$ARCH_OUT_DIR/PKGBUILD"
  grep -qx "sha256sums_riscv64=('SKIP')" "$ARCH_OUT_DIR/PKGBUILD"
  run publish_pkg jdk-temurin-ea-bin 28+23 "$ARCH_OUT_DIR" --arch-out aarch64 --dry-run
  [ "$status" -eq 0 ]
}

@test "update-pkg --prepare: takes back the SKIP checksums of an arch that comes back" {
  setup_skip_arch_prepare x86_64 powerpc64le riscv64
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+24 --arch-out "" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qx "arch=('x86_64' 'aarch64' 'powerpc64le' 'riscv64')" "$ARCH_OUT_DIR/PKGBUILD"
  grep -qx "sha256sums_aarch64=('SKIP')" "$ARCH_OUT_DIR/PKGBUILD"
  run publish_pkg jdk-temurin-ea-bin 28+24 "$ARCH_OUT_DIR" --arch-out "" --dry-run
  [ "$status" -eq 0 ]
}

# The AUR head lost the comment with the array, and updpkgsums writes no comment either
@test "update-pkg --prepare: takes back the SKIP checksums of an arch without their comment" {
  ARCH_NOTE='# arm build' setup_skip_arch_prepare x86_64 powerpc64le riscv64
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+24 --arch-out "" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qx "sha256sums_aarch64=('SKIP')" "$ARCH_OUT_DIR/PKGBUILD"
  run publish_pkg jdk-temurin-ea-bin 28+24 "$ARCH_OUT_DIR" --arch-out "" --dry-run
  [ "$status" -eq 0 ]
}

# build() returns before the code after the array, and a cut of the array to its ) took the return
@test "update-pkg --prepare: refuses to move SKIP checksums when the AUR PKGBUILD has an array in a function" {
  local work="$TEST_TMPDIR/aur-work-jdk-temurin-ea-bin"
  setup_skip_arch_prepare
  printf '%s\n' '' 'build() {' '  echo safe' "sha256sums_aarch64=('SKIP'" ') ; return 0' '  echo evil' '}' >>"$work/PKGBUILD"
  git -C "$work" -c user.name=aur -c user.email=aur@example.invalid -c commit.gpgsign=false commit -qam guard
  git -C "$work" push -q "$AUR_REMOTE" master
  archive_missing aarch64 28+23
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --arch-out aarch64 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"AUR 'PKGBUILD' writes checksum arrays in a form that the update does not take"* ]]
  [[ "$output" == *"sha256sums_aarch64=('SKIP'"* ]]
  [ ! -e "$ARCH_OUT_DIR/PKGBUILD" ]
}

@test "update-pkg: refuses an --arch-out of another form or without --prepare" {
  local value
  setup_arch_prepare
  for value in 'a b!' AArch64 ' aarch64' x86_64 'aarch64 x86_64'; do
    run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --arch-out "$value" --prepare "$TEST_TMPDIR/out"
    [ "$status" -eq 1 ]
    [[ "$output" == *"'--arch-out' must name arches other than 'x86_64', separated by single spaces"* ]]
  done
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --arch-out aarch64
  [ "$status" -eq 1 ]
  [[ "$output" == *"'--arch-out' needs '--prepare'"* ]]
  [ ! -e "$TEST_TMPDIR/clone-urls" ]
}

@test "update-pkg --prepare: leaves at least one arch in arch=()" {
  local arch
  # x86_64 never goes out, so the package of this test has none
  local -a ARCH_ALL=(aarch64 powerpc64le riscv64)
  setup_arch_prepare
  for arch in "${ARCH_ALL[@]}"; do
    archive_missing "$arch" 28+23
  done
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --arch-out "${ARCH_ALL[*]}" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"'--arch-out' would leave no arch in 'arch=()'"* ]]
  [ ! -e "$ARCH_OUT_DIR" ]
}

@test "update-pkg: the sync to the version of the AUR drops current_source and accept_moved" {
  local c=0123456789abcdef0123456789abcdef01234567
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '0.9.0'
last_updated: '2020-01-01'
current_source:
  commit: $c
accept_moved:
  commit: $c"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0.0
  [ "$status" -eq 2 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.0.0" ]
  [ "$(yq '.current_source // "none"' "$TEST_TMPDIR/packages/demo.yml")" = none ]
  [ "$(yq '.accept_moved // "none"' "$TEST_TMPDIR/packages/demo.yml")" = none ]
}

@test "update-pkg: the run at current on the AUR keeps current_source and accept_moved" {
  local c=0123456789abcdef0123456789abcdef01234567
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'
last_updated: '2020-01-01'
current_source:
  commit: $c
accept_moved:
  commit: $c"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0.0
  [ "$status" -eq 2 ]
  [ "$(yq '.current_source.commit' "$TEST_TMPDIR/packages/demo.yml")" = "$c" ]
  [ "$(yq '.accept_moved.commit' "$TEST_TMPDIR/packages/demo.yml")" = "$c" ]
}

@test "update-pkg: the sync to the version of the AUR dates last_updated by an own commit at the AUR head" {
  local work="$TEST_TMPDIR/aur-work-demo"
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '0.9.0'
last_updated: '2020-01-01'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  GIT_COMMITTER_DATE=2026-11-12T23:30:00+00:00 git -C "$work" -c user.name=aurtomator \
    -c user.email=aurtomator@users.noreply.github.com -c commit.gpgsign=false commit -q --allow-empty -m "1.0.0-1 release"
  git -C "$work" push -q "$AUR_REMOTE" master
  mock_pkg_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0.0
  [ "$status" -eq 2 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" '[.current, .last_updated] | join(" ")')" = "1.0.0 2026-11-12" ]
}

@test "update-pkg: the sync to the version of the AUR stops when git cannot read the AUR head" {
  local work="$TEST_TMPDIR/aur-work-demo"
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '0.9.0'
last_updated: '2020-01-01'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  GIT_COMMITTER_DATE=2026-11-12T23:30:00+00:00 git -C "$work" -c user.name=aurtomator \
    -c user.email=aurtomator@users.noreply.github.com -c commit.gpgsign=false commit -q --allow-empty -m "1.0.0-1 release"
  git -C "$work" push -q "$AUR_REMOTE" master
  mock_pkg_tools
  fail_git ' rev-parse HEAD^{commit} '

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0.0
  [ "$status" -eq 1 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" '[.current, .last_updated] | join(" ")')" = "0.9.0 2020-01-01" ]
}

@test "update-pkg: commits the updated PKGBUILD and .SRCINFO" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  [ "$status" -eq 0 ]
  grep -qx 'pkgver=1.1.0' < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  [ "$(git -C "$AUR_REMOTE" show HEAD:.SRCINFO)" = "$(cat "$TEST_TMPDIR/new.SRCINFO")" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.1.0" ]
}

@test "update-pkg: warns of the commits of others above the own one and pushes" {
  local work="$TEST_TMPDIR/aur-work-demo" jane
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  git -C "$work" -c user.name=aurtomator -c user.email=aurtomator@users.noreply.github.com \
    -c commit.gpgsign=false commit -q --allow-empty -m "1.0.0 release from github-nightly"
  git -C "$work" -c user.name="Jane Doe" -c user.email=jane@example.invalid \
    -c commit.gpgsign=false commit -q --allow-empty -m "Fix the desktop file"
  jane=$(git -C "$work" rev-parse HEAD)
  git -C "$work" push -q "$AUR_REMOTE" master
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  [ "$status" -eq 0 ]
  [[ "$output" == *"${jane:0:12}"*"Fix the desktop file"* ]]
  [[ "$output" != *"aur state"* ]]
  grep -qx 'pkgver=1.1.0' < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD^)" = "$jane" ]
}

# Tabs are IFS whitespace, so a split on them would put the mark in the place of an empty author name
@test "update-pkg: warns of a commit of others with an empty author name in its fields" {
  local work="$TEST_TMPDIR/aur-work-demo" commit
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  git -C "$work" -c user.name=aurtomator -c user.email=aurtomator@users.noreply.github.com \
    -c commit.gpgsign=false commit -q --allow-empty -m "1.0.0 release from github-nightly"
  git -C "$work" -c user.name="Jane Doe" -c user.email=jane@example.invalid \
    -c commit.gpgsign=false commit -q --allow-empty -m "Fix the desktop file"
  commit=$(git -C "$work" cat-file commit HEAD | sed 's/^author Jane Doe </author  </' |
    git -C "$work" hash-object -t commit -w --literally --stdin)
  git -C "$work" update-ref refs/heads/master "$commit"
  git -C "$work" push -q "$AUR_REMOTE" master
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  [ "$status" -eq 0 ]
  [[ "$output" == *"  ${commit:0:12} , unsigned: Fix the desktop file"* ]]
}

# aur_others keeps the newest 1000 commits
@test "update-pkg: says that the list of commits of others is full at 1000 commits" {
  local i work="$TEST_TMPDIR/aur-work-demo"
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  git -C "$work" -c user.name=aurtomator -c user.email=aurtomator@users.noreply.github.com \
    -c commit.gpgsign=false commit -q --allow-empty -m "1.0.0 release from github-nightly"
  for ((i = 1; i <= 999; i++)); do
    printf 'commit refs/heads/master\ncommitter Jane Doe <jane@example.invalid> %s +0000\ndata 3\nFix\n' "$i"
    ((i > 1)) || printf 'from refs/heads/master^0\n'
    echo
  done | git -C "$work" fast-import --quiet
  git -C "$work" push -q "$AUR_REMOTE" master
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --dry-run
  [ "$status" -eq 0 ]
  [ "$(grep -c 'Jane Doe, unsigned: Fix$' <<<"$output")" -eq 999 ]
  [[ "$output" != *"newest 1000 commits"* ]]

  git -C "$work" -c user.name="Jane Doe" -c user.email=jane@example.invalid \
    -c commit.gpgsign=false commit -q --allow-empty -m Fix
  git -C "$work" push -q "$AUR_REMOTE" master
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"newest 1000 commits"* ]]
}

# git add would pass the checked files through the attributes, and ident collapses $Id: ...$
@test "update-pkg: commits the checked bytes whatever the attributes of the git config say" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 SKIP SKIP
  sed -i 's/^\tpkgdesc = demo$/&, $Id: kept $/' "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools
  printf '%s\n' '.SRCINFO ident' >"$TEST_TMPDIR/attributes"
  printf '[core]\n\tattributesFile = %s\n' "$TEST_TMPDIR/attributes" >>"$GIT_CONFIG_GLOBAL"

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  [ "$status" -eq 0 ]
  cmp <(git -C "$AUR_REMOTE" cat-file blob HEAD:.SRCINFO) "$TEST_TMPDIR/new.SRCINFO"
}

# git runs GIT_SSH_COMMAND through sh, so sh splits it as git does
@test "update-pkg: pushes with the SSH key that setup saved" {
  local key="$TEST_TMPDIR/it's aur key"
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools
  printf "AUR_SSH_KEY='%s'\n" "${key//"'"/"'\\''"}" >"$TEST_TMPDIR/.aurtomator.conf"

  run env -u GIT_SSH_COMMAND "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/clone-urls")" = "ssh://aur@aur.archlinux.org/demo.git" ]
  [ "$(sh -c "printf '%s|' $(cat "$TEST_TMPDIR/git-ssh")")" = "ssh|-F|none|-i|$key|-o|IdentitiesOnly=yes|-o|IdentityAgent=none|-o|ConnectTimeout=30|-o|ServerAliveInterval=15|" ]
}

@test "update-pkg: keeps the GIT_SSH_COMMAND of the user" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools
  printf "AUR_SSH_KEY='%s'\n" "$TEST_TMPDIR/aur_ed25519" >"$TEST_TMPDIR/.aurtomator.conf"

  GIT_SSH_COMMAND="ssh -F $TEST_TMPDIR/ssh_config" run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/git-ssh")" = "ssh -F $TEST_TMPDIR/ssh_config" ]
}

# Helper: an ssh whose user has the config $TEST_TMPDIR/ssh_config. ssh finds the real one by the passwd entry, so
# the first -F stands for it, and a later one wins
mock_ssh_config() {
  printf '#!/usr/bin/env bash\nexec /usr/bin/ssh -F "%s" "$@"\n' "$TEST_TMPDIR/ssh_config" >"$MOCK_DIR/ssh"
  chmod +x "$MOCK_DIR/ssh"
}

# ssh offers an agent key that ssh_config names before the key of -i, and an open shared connection takes no key
@test "aur_git_ssh: uses no agent and no shared connection of ssh_config with AUR_SSH_KEY" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  /usr/bin/ssh-keygen -q -t ed25519 -N '' -f "$TEST_TMPDIR/key"
  printf '%s\n' "Host aur.archlinux.org" "IdentityAgent $TEST_TMPDIR/agent" "ControlMaster auto" \
    "ControlPath $TEST_TMPDIR/ctl" >"$TEST_TMPDIR/ssh_config"
  mock_ssh_config
  unset GIT_SSH_COMMAND
  AUR_SSH_KEY="$TEST_TMPDIR/key" aur_git_ssh
  # ssh -G prints the settings in effect and connects to nothing
  run --separate-stderr sh -c "$GIT_SSH_COMMAND -G aur.archlinux.org"
  [ "$status" -eq 0 ]
  grep -qx 'identityagent none' <<<"$output"
  [[ "$output" != *"controlpath $TEST_TMPDIR"* ]]
}

# ssh tries the IdentityFile entries of its config after the key of -i
@test "aur_git_ssh: offers no IdentityFile of the ssh config beside AUR_SSH_KEY" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  /usr/bin/ssh-keygen -q -t ed25519 -N '' -f "$TEST_TMPDIR/key"
  printf '%s\n' "Host aur.archlinux.org" "IdentityFile $TEST_TMPDIR/other" >"$TEST_TMPDIR/ssh_config"
  mock_ssh_config
  unset GIT_SSH_COMMAND
  AUR_SSH_KEY="$TEST_TMPDIR/key" aur_git_ssh
  run --separate-stderr sh -c "$GIT_SSH_COMMAND -G aur.archlinux.org"
  [ "$status" -eq 0 ]
  [ "$(grep '^identityfile ' <<<"$output")" = "identityfile $TEST_TMPDIR/key" ]
}

# ssh expands % tokens and ${VAR} in the path of -i, so the command that git runs through sh gets a path that loads the key
@test "update-pkg: loads the SSH key whose path is relative or holds % or \$" {
  local key want port i n=0
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 SKIP SKIP
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools
  port=$(shuf -i 20000-40000 -n 1)
  python3 -I "$TESTS_DIR/helpers/ssh-banner.py" "$port" "$TEST_TMPDIR/ready" >/dev/null 2>&1 3>&- &
  for i in $(seq 50); do
    [[ ! -e "$TEST_TMPDIR/ready" ]] || break
    sleep 0.1
  done
  printf '%s\n' \
    '#!/bin/sh' \
    "sh -c \"\$GIT_SSH_COMMAND\"' \"\$@\"' sh -F /dev/null -v -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=$TEST_TMPDIR/known_hosts -p $port aur@127.0.0.1 true >$TEST_TMPDIR/ssh-out 2>&1 || :" \
    'exit 0' >"$TEST_TMPDIR/ssh-try"
  chmod +x "$TEST_TMPDIR/ssh-try"
  mkdir -p "$TEST_TMPDIR/keys"
  cd "$TEST_TMPDIR"
  # Two paths are relative to the directory of the run, ssh expands the ~ of the next one, and the
  # last one stops the update
  # shellcheck disable=SC2088
  for key in "$TEST_TMPDIR/keys/aur%h" "$TEST_TMPDIR/keys/aur%%" "$TEST_TMPDIR/keys/aur\${HOME}" 'keys/rel%h' 'keys/rel' "~$(id -un)/keys/none" '~/keys/aur%h'; do
    [[ "$key" == \~* ]] || /usr/bin/ssh-keygen -q -t ed25519 -N '' -f "$key" >/dev/null
    n=$((n + 1))
    create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
    make_aur_remote "r$n" "$OLD" "$TEST_TMPDIR/old.SRCINFO"
    mv "$MOCK_DIR/git" "$MOCK_DIR/git-real"
    # git runs ssh in the directory of -C
    printf '%s\n' \
      '#!/usr/bin/env bash' \
      "[[ \" \$* \" != *\" push \"* ]] || ( [[ \$1 != -C ]] || cd \"\$2\"; echo \"\$GIT_SSH_COMMAND\" >\"$TEST_TMPDIR/ssh-cmd\"; \"$TEST_TMPDIR/ssh-try\" )" \
      "exec \"$MOCK_DIR/git-real\" \"\$@\"" >"$MOCK_DIR/git"
    chmod +x "$MOCK_DIR/git"
    printf "AUR_SSH_KEY='%s'\n" "${key//"'"/"'\\''"}" >"$TEST_TMPDIR/.aurtomator.conf"
    : >"$TEST_TMPDIR/ssh-out"
    run env -u GIT_SSH_COMMAND "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
    if [[ "$key" == \~*[%$]* ]]; then
      [ "$status" -eq 1 ]
      [[ "$output" == *"'AUR_SSH_KEY' starts with ~"* ]]
      [ ! -s "$TEST_TMPDIR/ssh-out" ]
      continue
    fi
    [ "$status" -eq 0 ]
    if [[ "$key" == \~* ]]; then
      [[ "$(<"$TEST_TMPDIR/ssh-cmd")" == "ssh -F none -i '$key' "* ]]
      continue
    fi
    want=/aur-ssh-key
    [[ "$key" == *[%$]* ]] || want=/keys/rel
    grep -qE "identity file [^ ]*$want type [0-9]" "$TEST_TMPDIR/ssh-out"
  done
}

@test "update-pkg --dry-run: shows the PKGBUILD diff and pushes nothing" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --dry-run
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/clone-urls")" = "https://aur.archlinux.org/demo.git" ]
  [[ "$output" == *"[DRY RUN] Would push demo 1.1.0 to AUR"* ]]
  [[ "$output" == *"-pkgver=1.0.0"*"+pkgver=1.1.0"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.0.0" ]
}

@test "update-pkg --dry-run: keeps the YAML when the AUR has the version" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '0.9.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  cp "$TEST_TMPDIR/packages/demo.yml" "$TEST_TMPDIR/demo.yml.before"

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0.0 --dry-run
  [ "$status" -eq 2 ]
  [[ "$output" == *"demo already at 1.0.0 on AUR, nothing to do"* ]]
  cmp "$TEST_TMPDIR/demo.yml.before" "$TEST_TMPDIR/packages/demo.yml"
}

# The push whose YAML commit was lost starts the cooldown no later than today
@test "update-pkg: syncs the YAML when the AUR has the version" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '0.9.0'
last_updated: '2020-01-01'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0.0
  [ "$status" -eq 2 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.0.0" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .last_updated)" = "$(date -u +%Y-%m-%d)" ]
}

@test "update-pkg: writes current when the AUR already has the version" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '0.9.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0.0
  [ "$status" -eq 2 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.0.0" ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "update-pkg: writes nothing at the version on the AUR when date fails" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '0.9.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  cp "$TEST_TMPDIR/packages/demo.yml" "$TEST_TMPDIR/yml.before"
  fail_date '-u +%F'

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0.0
  [ "$status" -eq 1 ]
  cmp "$TEST_TMPDIR/yml.before" "$TEST_TMPDIR/packages/demo.yml"
}

@test "update-pkg: pushes nothing when date fails" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools
  cp "$TEST_TMPDIR/packages/demo.yml" "$TEST_TMPDIR/yml.before"
  fail_date '-u +%Y-%m-%d'

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  [ "$status" -eq 1 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
  cmp "$TEST_TMPDIR/yml.before" "$TEST_TMPDIR/packages/demo.yml"
}

# The AUR shows the version of .SRCINFO, which pushes by hand without makepkg --printsrcinfo leave
# behind, and the rules of downgrades compare with it: PKGBUILD 2.0.0 would go down to 1.5.0
@test "update-pkg: fails when the AUR .SRCINFO holds another pkgver or pkgrel than the PKGBUILD" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  mock_pkg_tools
  mock_source_tools
  local case pb_ver pb_rel new
  for case in "1.1.0 1 1.1.0" "2.0.0 1 1.5.0" "1.0.0 2 1.0.0"; do
    read -r pb_ver pb_rel new <<<"$case"
    rm -rf "$TEST_TMPDIR/aur-remote" "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/out"
    write_pkgbuild "$OLD" "$pb_ver" "$pb_rel" "sha256sums=('SKIP' 'SKIP')"
    write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
    make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
    run "$TEST_TMPDIR/scripts/update-pkg.sh" demo "$new" --prepare "$TEST_TMPDIR/out"
    [ "$status" -eq 1 ]
    [[ "$output" == *"The AUR 'PKGBUILD' has $pb_ver-$pb_rel and its '.SRCINFO' 1.0.0-1, which the AUR shows; run 'makepkg --printsrcinfo > .SRCINFO' in the AUR repo and push it"* ]]
    [ ! -e "$TEST_TMPDIR/out/demo" ]
    run "$TEST_TMPDIR/scripts/update-pkg.sh" demo "$new"
    [ "$status" -eq 1 ]
    [[ "$output" == *"The AUR 'PKGBUILD' has $pb_ver-$pb_rel and its '.SRCINFO' 1.0.0-1"* ]]
    [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
    [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.0.0" ]
  done
}

@test "update-pkg: reads the pkgver and pkgrel of an AUR .SRCINFO at any indent" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  mock_pkg_tools
  mock_source_tools
  local indent
  for indent in '    ' $'\t\t' $' \t'; do
    rm -rf "$TEST_TMPDIR/aur-remote" "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/out"
    write_pkgbuild "$OLD" 2.0.0 1 "sha256sums=('SKIP' 'SKIP')"
    write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
    sed -i "s/^\t/$indent/" "$TEST_TMPDIR/old.SRCINFO"
    make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
    run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.1.0 --prepare "$TEST_TMPDIR/out"
    [ "$status" -eq 1 ]
    [[ "$output" == *"The AUR 'PKGBUILD' has 2.0.0-1 and its '.SRCINFO' 1.0.0-1, which the AUR shows"* ]]
  done
}

# bash reads these values otherwise than as they are written, and the update writes a literal there
@test "update-pkg: compares no pkgver of the PKGBUILD with characters that bash reads otherwise" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  mock_pkg_tools
  mock_source_tools
  local value
  for value in '1.0\.0' '1.0.0;' '(1.0.0' '1.0.0)' '1.0.0&' '1.0.0|' '1.0.0<' '1.0.0>' '~1.0.0' "1.0'.0'" \
    "'1.0'\".0\"" '1.0".0"'; do
    rm -rf "$TEST_TMPDIR/aur-remote" "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/out"
    write_pkgbuild "$OLD" "$value" 1 "sha256sums=('SKIP' 'SKIP')"
    write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
    make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
    run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
    [[ "$output" != *"which the AUR shows"* ]]
  done
  [ "$status" -eq 0 ]
  grep -qx 'pkgver=1.1.0' "$TEST_TMPDIR/out/demo/PKGBUILD"
}

# Values that bash expands are no plain version, and the update writes a literal in their place
@test "update-pkg: compares no pkgver of the PKGBUILD that bash expands with the AUR .SRCINFO" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" '${_ver}' 1 "sha256sums=('SKIP' 'SKIP')"
  sed -i '1i _ver=1.0.0' "$OLD"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  mock_source_tools
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qx 'pkgver=1.1.0' "$TEST_TMPDIR/out/demo/PKGBUILD"
}

@test "update-pkg: refuses an unknown option" {
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --bogus
  [ "$status" -eq 1 ]
  [[ "$output" == *"Unknown option: --bogus"* ]]
}

@test "update-pkg: fails when the AUR repo holds no PKGBUILD" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  local work="$TEST_TMPDIR/aur-work-demo"
  git -C "$work" rm -q PKGBUILD
  git -C "$work" -c user.name=aur -c user.email=aur@example.invalid \
    -c commit.gpgsign=false commit -qm "drop PKGBUILD"
  git -C "$work" push -q "$AUR_REMOTE" master

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"No 'PKGBUILD' found in AUR repo"* ]]
}

# Helper: the AUR at 1.0.0 with a '# $Id$' line and a .gitattributes of $1, and a check that finds 1.1.0
gattr_setup() {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  # shellcheck disable=SC2016
  sed -i '1i # $Id$' "$OLD"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 SKIP SKIP
  printf '%s\n' "$1" >"$TEST_TMPDIR/.gitattributes"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/.gitattributes"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools
}

@test "update-pkg --prepare: hands over the AUR files past an ident attribute, and publish pushes them" {
  gattr_setup 'PKGBUILD ident'
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  run publish_pkg demo 1.1.0 "$TEST_TMPDIR/out/demo"
  [ "$status" -eq 0 ]
  grep -qx 'pkgver=1.1.0' < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  # shellcheck disable=SC2016
  [ "$(git -C "$AUR_REMOTE" show HEAD:PKGBUILD | head -n 1)" = '# $Id$' ]
}

@test "update-pkg --prepare: hands over the AUR files past an eol=crlf attribute" {
  gattr_setup '* text eol=crlf'
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  ! grep -q $'\r' "$TEST_TMPDIR/out/demo/PKGBUILD" "$TEST_TMPDIR/out/demo/.SRCINFO"
}

@test "update-pkg: pushes past core.autocrlf=true in the git config of the user" {
  gattr_setup ''
  git config --file "$GIT_CONFIG_GLOBAL" core.autocrlf true
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  [ "$status" -eq 0 ]
  grep -qx 'pkgver=1.1.0' < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  ! grep -q $'\r' < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
}

@test "update-pkg: names the missing PKGBUILD of an empty AUR repo" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"No 'PKGBUILD' found in AUR repo"* ]]
}

# Helper: demo 1.0.0 on the AUR with real checksums, a source check that
# passes and an updpkgsums that keeps the checksums
setup_hashed_demo() {
  create_test_package "demo" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('$H1' '$H2')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 "$H1" "$H2"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  mock_source_tools
}

@test "update-pkg: stops when updpkgsums fails" {
  setup_hashed_demo
  printf '#!/usr/bin/env bash\nexit 1\n' >"$MOCK_DIR/updpkgsums"

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"'updpkgsums' failed, refusing to push stale checksums"* ]]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
}

# updpkgsums ends an array at the first line that ends in ')', a comment included
@test "update-pkg: stops before updpkgsums at a comment that ends in ')' inside a checksum array" {
  local form
  create_test_package "demo" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 "$H1" "$H2"
  mock_pkg_tools
  mock_source_tools
  printf '#!/usr/bin/env bash\ntouch "%s"\n' "$TEST_TMPDIR/updpkgsums-ran" >"$MOCK_DIR/updpkgsums"
  # On the line of the name, on a line of its own, and before a second comment
  for form in "'$H1' # first (a)" "'$H1'
            # second (b)" "'$H1' # a) # b"; do
    echo "$form"
    rm -rf "$TEST_TMPDIR/aur-remote" "$TEST_TMPDIR/aur-work-demo"
    write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=($form
            '$H2')"
    make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
    run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
    [ "$status" -eq 1 ]
    [[ "$output" == *"checksum-arrays-in-other-forms-blocked"* ]]
    [ ! -e "$TEST_TMPDIR/updpkgsums-ran" ]
  done
}

@test "update-pkg: stops when makepkg --verifysource fails" {
  setup_hashed_demo
  cat >"$MOCK_DIR/makepkg" <<'EOF'
#!/usr/bin/env bash
[[ " $* " == *" --verifysource "* ]] && exit 1
echo "pkgbase = demo"
EOF

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Checksum verification failed, aborting"* ]]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
}

# makepkg takes a file of the same name, or resumes a .part, from the SRCDEST of the user
@test "update-pkg: updpkgsums and makepkg --verifysource download into the AUR clone" {
  setup_hashed_demo
  printf '#!/usr/bin/env bash\necho "${SRCDEST-unset} $PWD" >>"%s"\n' "$TEST_TMPDIR/srcdest" >"$MOCK_DIR/updpkgsums"
  cat >"$MOCK_DIR/makepkg" <<EOF
#!/usr/bin/env bash
[[ " \$* " != *" --verifysource "* ]] || echo "\${SRCDEST-unset} \$PWD" >>"$TEST_TMPDIR/srcdest"
echo "pkgbase = demo"
EOF

  SRCDEST="$TEST_TMPDIR/user-srcdest" run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$(wc -l <"$TEST_TMPDIR/srcdest")" -eq 2 ]
  while read -r srcdest dir; do
    [ "$srcdest" = "$dir" ]
  done <"$TEST_TMPDIR/srcdest"
}

# makepkg leaves a directory of the package in the BUILDDIR of the user
@test "update-pkg: makepkg --verifysource takes a BUILDDIR that ends with the run" {
  local dir
  setup_hashed_demo
  cat >"$MOCK_DIR/makepkg" <<EOF
#!/usr/bin/env bash
[[ " \$* " != *" --verifysource "* ]] || echo "\${BUILDDIR-unset}" >"$TEST_TMPDIR/builddir"
echo "pkgbase = demo"
EOF

  BUILDDIR="$TEST_TMPDIR/user-builddir" run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  dir=$(<"$TEST_TMPDIR/builddir")
  [[ "$dir" == /* && "$dir" != "$TEST_TMPDIR/user-builddir" ]]
  [ ! -e "${dir%/*}" ]
}

# Writes to .git/info/attributes of the clone go through a link that the template brings
@test "update-pkg: leaves a file linked in the git template of the user as it is" {
  setup_hashed_demo
  mkdir -p "$TEST_TMPDIR/template/info"
  echo mine >"$TEST_TMPDIR/mine"
  ln -s "$TEST_TMPDIR/mine" "$TEST_TMPDIR/template/info/attributes"
  git config --global init.templateDir "$TEST_TMPDIR/template"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/mine")" = mine ]
}

@test "update-pkg: stops when makepkg --printsrcinfo fails" {
  setup_hashed_demo
  cat >"$MOCK_DIR/makepkg" <<'EOF'
#!/usr/bin/env bash
[[ " $* " == *" --printsrcinfo "* ]] && exit 1
exit 0
EOF

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"'makepkg --printsrcinfo' failed"* ]]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
}

# Helper: PKGBUILD whose pkgver= line is <pkgver line> and whose one source
# is <source>, built from the variables of <head>, with the checksum $H1
# Usage: write_pkgbuild_from <path> <head> <pkgver line> <source>
write_pkgbuild_from() {
  cat >"$1" <<EOF
$2
pkgname=demo
$3
pkgrel=1
pkgdesc="demo"
arch=('any')
url="https://example.com"
license=('MIT')
source=("$4")
sha256sums=('$H1')

package() {
  :
}
EOF
}

# pkgver="${_pkgver//-/.}" with the source built from _pkgver
@test "update-pkg: refuses a bump that changes no source URL and no checksum" {
  create_test_package "demo" "github-tag" "upstream:
  project: owner/repo
current: '2025.04.03'"
  # shellcheck disable=SC2016
  write_pkgbuild_from "$OLD" '_pkgver=2025-04-03' 'pkgver="${_pkgver//-/.}"' \
    'demo-$_pkgver.tar.gz::https://example.com/archive/$_pkgver.tar.gz'
  local src="demo-2025-04-03.tar.gz::https://example.com/archive/2025-04-03.tar.gz"
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 2025.04.03 "$src" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 2026.09.10 "$src" "$H1"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2026.09.10
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' changes no source URL and no checksum"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

# pkgver built from an array that the source uses too
@test "update-pkg: refuses a source that keeps the old version" {
  create_test_package "demo" "github-tag" "upstream:
  project: owner/repo
current: '6.00.3091'"
  # shellcheck disable=SC2016
  write_pkgbuild_from "$OLD" '_pkver=(6.00 3091)' 'pkgver=${_pkver[0]}.${_pkver[1]}' \
    'https://example.com/player-${_pkver[0]}.${_pkver[1]}beta7-x86_64.tar.zst'
  local src="https://example.com/player-6.00.3091beta7-x86_64.tar.zst"
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 6.00.3091 "$src" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 6.00.3092 "$src" "$H1"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 6.00.3092
  [ "$status" -eq 1 ]
  [[ "$output" == *"line 4 is not the AUR source with the new version"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

# %2B is the code of +, so jdk-28%2B22 names version 28+22
@test "update-pkg: refuses a source that holds the old version with a percent code as text" {
  create_test_package "demo" "github-release" "upstream:
  project: owner/repo
current: '28+22'"
  # shellcheck disable=SC2016
  write_pkgbuild_from "$OLD" '# Demo' 'pkgver=28+22' \
    'https://example.com/demo-${pkgver/+/_}.tar.gz" "https://example.com/jdk-28%2B22/jmods.tar.gz'
  sed -i "s/^sha256sums=.*/sha256sums=('$H1' '$H2')/" "$OLD"
  local held="https://example.com/jdk-28%2B22/jmods.tar.gz"
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 28+22 "https://example.com/demo-28_22.tar.gz" "$H1" "$held" "$H2"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 28+23 "https://example.com/demo-28_23.tar.gz" "$H3" "$held" "$H2"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools
  printf '#!/usr/bin/env bash\nsed -i s/%s/%s/ PKGBUILD\n' "$H1" "$H3" >"$MOCK_DIR/updpkgsums"

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 28+23
  [ "$status" -eq 1 ]
  [[ "$output" == *"holds the old version in a line the update keeps"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "update-pkg: refuses a line that keeps the old version the PKGBUILD derives" {
  create_test_package "demo" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  # shellcheck disable=SC2016
  sed -i 's/^license=.*/&\nprovides=("demo=${pkgver}")/' "$OLD"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 SKIP SKIP
  sed -i 's/^\tlicense = MIT$/&\n\tprovides = demo=1.0.0/' "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"line 8 does not follow the version as the 'PKGBUILD' does"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "update-pkg: refuses an update at the AUR version of a pkgver built from a variable" {
  create_test_package "demo" "github-release" "upstream:
  project: owner/repo
current: '0.9'"
  # shellcheck disable=SC2016
  write_pkgbuild_from "$OLD" '_pkgver=1.0' 'pkgver=${_pkgver}' 'https://example.com/demo-$pkgver.tar.gz'
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 1.0 "https://example.com/demo-1.0.tar.gz" "$H1"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/old.SRCINFO"
  mock_source_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"#sources-that-do-not-follow-pkgver-blocked"* ]]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
}

# PKGBUILD 1.0-3 beside a .SRCINFO left at 0.9-1: an update to 1.0 would push pkgrel 1 under 3
@test "update-pkg: refuses a pkgver built from a variable beside a .SRCINFO of another pkgrel" {
  create_test_package "demo" "github-release" "upstream:
  project: owner/repo
current: '0.9'"
  # shellcheck disable=SC2016
  write_pkgbuild_from "$OLD" '_pkgver=1.0' 'pkgver=${_pkgver}' 'https://example.com/demo-$pkgver.tar.gz'
  sed -i 's/^pkgrel=1$/pkgrel=3/' "$OLD"
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 0.9 "https://example.com/demo-0.9.tar.gz" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 1.0 "https://example.com/demo-1.0.tar.gz" "$H2"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"run 'makepkg --printsrcinfo > .SRCINFO' in the AUR repo and push it"* ]]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
}

@test "update-pkg: pushes a new version of a pkgver built from variables the sources do not use" {
  create_test_package "demo" "github-tag" "upstream:
  project: owner/repo
current: '1.2'"
  # shellcheck disable=SC2016
  write_pkgbuild_from "$OLD" $'_major=1\n_minor=2' 'pkgver=${_major}.${_minor}' \
    'https://example.com/demo-$pkgver.tar.gz'
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 1.2 "https://example.com/demo-1.2.tar.gz" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 1.3 "https://example.com/demo-1.3.tar.gz" "$H1"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.3
  [ "$status" -eq 0 ]
  run git -C "$AUR_REMOTE" show HEAD:PKGBUILD
  [[ "$output" == *$'\npkgver=1.3\npkgrel=1\n'* ]]
}

# Helper: split PKGBUILD in the shape of liblinear, with the checksum <sum>
# Usage: write_split_pkgbuild <path> <pkgver> <pkgrel> <sum>
write_split_pkgbuild() {
  cat >"$1" <<EOF
pkgbase=demo
pkgname=(demo python-demo)
pkgver=$2
pkgrel=$3
pkgdesc="demo"
arch=('x86_64')
url="https://example.com"
license=('MIT')
source=("https://example.com/\$pkgbase-\$pkgver.tar.gz")
sha256sums=('$4')

package_demo() {
  install -Dm755 demo "\$pkgdir/usr/bin/demo"
}

package_python-demo() {
  pkgdesc="Python bindings for demo"
  depends=("demo=\$pkgver")
  install -Dm644 demo.py "\$pkgdir/usr/lib/demo.py"
}
EOF
}

# Helper: the .SRCINFO makepkg --printsrcinfo prints for write_split_pkgbuild
# Usage: write_split_srcinfo <path> <pkgver> <pkgrel> <sum>
write_split_srcinfo() {
  printf '%s\n' \
    "pkgbase = demo" \
    $'\tpkgdesc = demo' \
    $'\tpkgver = '"$2" \
    $'\tpkgrel = '"$3" \
    $'\turl = https://example.com' \
    $'\tarch = x86_64' \
    $'\tlicense = MIT' \
    $'\tsource = https://example.com/demo-'"$2"'.tar.gz' \
    $'\tsha256sums = '"$4" \
    "" \
    "pkgname = demo" \
    "" \
    "pkgname = python-demo" \
    $'\tpkgdesc = Python bindings for demo' \
    $'\tdepends = demo='"$2" >"$1"
}

@test "a split package goes through prepare, verify and publish" {
  create_test_package "demo" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  local old_sum new_sum
  old_sum=$(printf 'source of %s\n' https://example.com/demo-1.0.0.tar.gz | sha256sum | cut -d' ' -f1)
  new_sum=$(printf 'source of %s\n' https://example.com/demo-1.1.0.tar.gz | sha256sum | cut -d' ' -f1)
  write_split_pkgbuild "$OLD" 1.0.0 2 "$old_sum"
  write_split_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$old_sum"
  write_split_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 "$new_sum"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools
  printf '#!/usr/bin/env bash\nsed -i s/%s/%s/ PKGBUILD\n' "$old_sum" "$new_sum" >"$MOCK_DIR/updpkgsums"

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  mock_downloads
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$TEST_TMPDIR/out/demo"
  [ "$status" -eq 0 ]
  run publish_pkg demo 1.1.0 "$TEST_TMPDIR/out/demo"
  [ "$status" -eq 0 ]
  write_split_pkgbuild "$NEW" 1.1.0 1 "$new_sum"
  [ "$(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)" = "$(cat "$NEW")" ]
  [ "$(git -C "$AUR_REMOTE" show HEAD:.SRCINFO)" = "$(cat "$TEST_TMPDIR/new.SRCINFO")" ]
}

# Helper: the AUR at <old pkgver> of a package with <pkgver_dash> and a <source> that restores the
# dash, new.SRCINFO for makepkg at <new pkgver>, and OLD_SUM and NEW_SUM of the two downloads
# Usage: setup_dash_package <pkgver_dash> <source> <old pkgver> <old upstream version> <new pkgver> <new upstream version>
setup_dash_package() {
  local dash="$1" source="$2" old="$3" old_up="$4" new="$5" new_up="$6"
  create_test_package "demo" "npm" "upstream:
  registry: demo
current: '$old'
pkgver_dash: '$dash'"
  OLD_SUM=$(printf 'source of %s\n' "https://example.com/demo-$old_up.tgz" | sha256sum | cut -d' ' -f1)
  NEW_SUM=$(printf 'source of %s\n' "https://example.com/demo-$new_up.tgz" | sha256sum | cut -d' ' -f1)
  cat >"$OLD" <<EOF
pkgname=demo
pkgver=$old
pkgrel=1
pkgdesc="demo"
arch=('any')
url="https://example.com"
license=('MIT')
source=("$source")
sha256sums=('$OLD_SUM')

package() {
  :
}
EOF
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" "$old" "https://example.com/demo-$old_up.tgz" "$OLD_SUM"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" "$new" "https://example.com/demo-$new_up.tgz" "$NEW_SUM"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools
  printf '#!/usr/bin/env bash\nsed -i s/%s/%s/ PKGBUILD\n' "$OLD_SUM" "$NEW_SUM" >"$MOCK_DIR/updpkgsums"
}

@test "a package with pkgver_dash goes through prepare, verify and publish" {
  # shellcheck disable=SC2016
  setup_dash_package _ 'https://example.com/demo-${pkgver//_/-}.tgz' 0.0.1_rc.20 0.0.1-rc.20 0.0.4 0.0.4
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 0.0.4 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  mock_downloads
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 0.0.4 "$TEST_TMPDIR/out/demo"
  [ "$status" -eq 0 ]
  run publish_pkg demo 0.0.4 "$TEST_TMPDIR/out/demo"
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" show HEAD:.SRCINFO)" = "$(cat "$TEST_TMPDIR/new.SRCINFO")" ]
}

# pkgver 2.5.0rc1 for 2.5.0-rc1, which vercmp puts below 2.5.0
@test "a package with pkgver_dash '' goes through prepare, verify and publish" {
  # shellcheck disable=SC2016
  setup_dash_package '' 'https://example.com/demo-${pkgver/rc/-rc}.tgz' 2.5.0rc1 2.5.0-rc1 2.5.0rc2 2.5.0-rc2
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.5.0rc2 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  mock_downloads
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 2.5.0rc2 "$TEST_TMPDIR/out/demo"
  [ "$status" -eq 0 ]
  run publish_pkg demo 2.5.0rc2 "$TEST_TMPDIR/out/demo"
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" show HEAD:.SRCINFO)" = "$(cat "$TEST_TMPDIR/new.SRCINFO")" ]
}

@test "update-pkg: pushes a package with pkgver_dash" {
  # shellcheck disable=SC2016
  setup_dash_package _ 'https://example.com/demo-${pkgver//_/-}.tgz' 0.0.1_rc.20 0.0.1-rc.20 0.0.4 0.0.4
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 0.0.4
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" show HEAD:.SRCINFO)" = "$(cat "$TEST_TMPDIR/new.SRCINFO")" ]
}

@test "update-pkg: pushes a package with pkgver_dash ''" {
  # shellcheck disable=SC2016
  setup_dash_package '' 'https://example.com/demo-${pkgver/rc/-rc}.tgz' 2.5.0rc1 2.5.0-rc1 2.5.0rc2 2.5.0-rc2
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.5.0rc2
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" show HEAD:.SRCINFO)" = "$(cat "$TEST_TMPDIR/new.SRCINFO")" ]
}

# Helper: the AUR at 4.4215 of a package with pkgver_format '4.%s' and a source from ${pkgver#4.},
# new.SRCINFO for makepkg at 4.4216, and OLD_SUM and NEW_SUM of the two downloads
setup_format_package() {
  create_test_package "demo" "webpage-scrape" "upstream:
  url: https://example.com/updates.json
  pattern: 'latest_version: ([0-9]+)'
current: '4.4215'
pkgver_format: '4.%s'"
  OLD_SUM=$(printf 'source of %s\n' https://example.com/demo_build_4215.tar.xz | sha256sum | cut -d' ' -f1)
  NEW_SUM=$(printf 'source of %s\n' https://example.com/demo_build_4216.tar.xz | sha256sum | cut -d' ' -f1)
  cat >"$OLD" <<EOF
pkgname=demo
pkgver=4.4215
pkgrel=1
pkgdesc="demo"
arch=('any')
url="https://example.com"
license=('MIT')
source=("https://example.com/demo_build_\${pkgver#4.}.tar.xz")
sha256sums=('$OLD_SUM')

package() {
  :
}
EOF
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 4.4215 https://example.com/demo_build_4215.tar.xz "$OLD_SUM"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 4.4216 https://example.com/demo_build_4216.tar.xz "$NEW_SUM"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools
  printf '#!/usr/bin/env bash\nsed -i s/%s/%s/ PKGBUILD\n' "$OLD_SUM" "$NEW_SUM" >"$MOCK_DIR/updpkgsums"
}

@test "a package with pkgver_format goes through prepare, verify and publish" {
  setup_format_package
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 4.4216 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  mock_downloads
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 4.4216 "$TEST_TMPDIR/out/demo"
  [ "$status" -eq 0 ]
  run publish_pkg demo 4.4216 "$TEST_TMPDIR/out/demo"
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" show HEAD:.SRCINFO)" = "$(cat "$TEST_TMPDIR/new.SRCINFO")" ]
}

@test "update-pkg: pushes a package with pkgver_format" {
  setup_format_package
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 4.4216
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" show HEAD:.SRCINFO)" = "$(cat "$TEST_TMPDIR/new.SRCINFO")" ]
}

@test "update-pkg: updates the checksums next to the SKIP of a VCS source" {
  create_test_package "demo" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  cat >"$OLD" <<EOF
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc="demo"
arch=('any')
url="https://example.com"
license=('MIT')
source=("demo::git+https://example.com/demo.git"
        "https://example.com/data-\${pkgver}.tar.gz")
sha256sums=('SKIP'
            '$H1')

package() {
  :
}
EOF
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 1.0.0 \
    demo::git+https://example.com/demo.git SKIP https://example.com/data-1.0.0.tar.gz "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 1.1.0 \
    demo::git+https://example.com/demo.git SKIP https://example.com/data-1.1.0.tar.gz "$H2"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools
  printf '#!/usr/bin/env bash\nsed -i s/%s/%s/ PKGBUILD\n' "$H1" "$H2" >"$MOCK_DIR/updpkgsums"

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  [ "$status" -eq 0 ]
  [[ "$output" == *"Updating checksums"* ]]
  grep -qx "            '$H2')" < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
}

# The tarball and signature pair of lib32-gettext
@test "update-pkg: updates the checksums next to the SKIP of a signature" {
  create_test_package "demo" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  cat >"$OLD" <<EOF
pkgname=demo
pkgver=1.0.0
pkgrel=1
pkgdesc="demo"
arch=('any')
url="https://example.com"
license=('MIT')
source=("https://example.com/demo-\${pkgver}.tar.gz"{,.sig})
sha256sums=('$H1'
            'SKIP')

package() {
  :
}
EOF
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 1.0.0 \
    https://example.com/demo-1.0.0.tar.gz "$H1" https://example.com/demo-1.0.0.tar.gz.sig SKIP
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 1.1.0 \
    https://example.com/demo-1.1.0.tar.gz "$H2" https://example.com/demo-1.1.0.tar.gz.sig SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools
  # updpkgsums hashes the new tarball and keeps the SKIP of the signature
  printf '#!/usr/bin/env bash\nsed -i s/%s/%s/ PKGBUILD\n' "$H1" "$H2" >"$MOCK_DIR/updpkgsums"

  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  [ "$status" -eq 0 ]
  [[ "$output" == *"Updating checksums"* ]]
  grep -qx "sha256sums=('$H2'" < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  [ "$(git -C "$AUR_REMOTE" show HEAD:.SRCINFO)" = "$(cat "$TEST_TMPDIR/new.SRCINFO")" ]
}

@test "update-pkg: --prepare needs a directory" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare
  [ "$status" -eq 1 ]
  [[ "$output" == *"--prepare"* ]]
}

# === publish-pkg.sh ===

# Helper: the AUR at 1.0.0 with real checksums, and a prepared 1.1.0 in
# $TEST_TMPDIR/out/demo that differs only where it may
setup_publish() {
  create_test_package "demo" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" "$H2"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  PREPARED="$TEST_TMPDIR/out/demo"
  mkdir -p "$PREPARED"
  write_pkgbuild "$PREPARED/PKGBUILD" 1.1.0 1 "sha256sums=('$H3' '$H4')"
  write_srcinfo "$PREPARED/.SRCINFO" 1.1.0 1 "$H3" "$H4"
  echo "$AUR_BASE" >"$PREPARED/base"
}

# Helper: setup_publish with the sources of tag v<pkgver> of owner/repo in place of those of example.com, or
# with $1 in place of https://example.com/demo-
setup_publish_github() {
  create_test_package "demo" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" "$H2"
  PREPARED="$TEST_TMPDIR/out/demo"
  mkdir -p "$PREPARED"
  write_pkgbuild "$PREPARED/PKGBUILD" 1.1.0 1 "sha256sums=('$H3' '$H4')"
  write_srcinfo "$PREPARED/.SRCINFO" 1.1.0 1 "$H3" "$H4"
  sed -i "s|https://example.com/demo-|${1:-https://github.com/owner/repo/archive/v}|" "$OLD" "$TEST_TMPDIR/old.SRCINFO" \
    "$PREPARED/PKGBUILD" "$PREPARED/.SRCINFO"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  echo "$AUR_BASE" >"$PREPARED/base"
}

# check-all.sh reads the line of the package in _sources for --source, and the line holds the asset names
@test "publish-pkg --source: records the assets of a release that the .SRCINFO downloads under another URL" {
  local c a
  c=$(printf 'c%.0s' {1..40})
  a=$(printf 'a%.0s' {1..64})
  setup_publish_github https://www.github.com/owner/old-name/releases/latest/download/demo-
  mkdir -p "$TEST_TMPDIR/.status"
  printf 'demo\t%s\t%s\t\tv1.1.0\towner/repo\t\t\tdemo-1.1.0.tar.gz/notes.txt\n' "$c" "$a" >"$TEST_TMPDIR/.status/_sources"
  run publish_pkg demo 1.1.0 "$PREPARED" --source "$c" "$a"
  [ "$status" -eq 0 ]
  [ "$(yq -o json -I0 .current_source "$TEST_TMPDIR/packages/demo.yml")" = "{\"commit\":\"$c\",\"assets\":\"$a\"}" ]
}

@test "publish-pkg --source: a push records the sources of the kinds the .SRCINFO has and drops accept_moved" {
  local c a
  c=$(printf 'c%.0s' {1..40})
  a=$(printf 'a%.0s' {1..64})
  setup_publish_github
  yq -i ".accept_moved.commit = \"$(printf 'e%.0s' {1..40})\"" "$TEST_TMPDIR/packages/demo.yml"
  run publish_pkg demo 1.1.0 "$PREPARED" --source "$c" "$a"
  [ "$status" -eq 0 ]
  [ "$(yq -o json -I0 .current_source "$TEST_TMPDIR/packages/demo.yml")" = "{\"commit\":\"$c\"}" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" 'has("accept_moved")')" = false ]
}

# Exit code 2 says that the AUR already has the version
@test "publish-pkg --source: exits with 1 when awk fails on _sources or yq on the strategy" {
  local c cmd text
  c=$(printf 'c%.0s' {1..40})
  setup_publish_github
  mkdir -p "$TEST_TMPDIR/.status"
  printf 'demo\t%s\t\t\tv1.1.0\towner/repo\t\t\t\n' "$c" >"$TEST_TMPDIR/.status/_sources"
  while read -r cmd text; do
    refuse_cmd "$cmd" "$text" 2
    run publish_pkg demo 1.1.0 "$PREPARED" --source "$c" ""
    [ "$status" -eq 1 ]
    # Call 0 is none
    refuse_cmd "$cmd" "$text" 2 0
  done <<<$'awk n=9\nyq -r .strategy'
  run publish_pkg demo 1.1.0 "$PREPARED" --source "$c" ""
  [ "$status" -eq 0 ]
}

@test "publish-pkg: a push without --source drops current_source" {
  setup_publish_github
  yq -i ".current_source.commit = \"$(printf 'd%.0s' {1..40})\"" "$TEST_TMPDIR/packages/demo.yml"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" 'has("current_source")')" = false ]
}

@test "publish-pkg --source: records the sources of the version the AUR has and keeps accept_moved" {
  local c
  c=$(printf 'c%.0s' {1..40})
  setup_publish_github
  yq -i ".accept_moved.commit = \"$(printf 'e%.0s' {1..40})\"" "$TEST_TMPDIR/packages/demo.yml"
  cp "$OLD" "$PREPARED/PKGBUILD"
  cp "$TEST_TMPDIR/old.SRCINFO" "$PREPARED/.SRCINFO"
  run publish_pkg demo 1.0.0 "$PREPARED" --source "$c" ""
  [ "$status" -eq 2 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
  [ "$(yq -o json -I0 .current_source "$TEST_TMPDIR/packages/demo.yml")" = "{\"commit\":\"$c\"}" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" 'has("accept_moved")')" = true ]
}

@test "publish-pkg --source: refuses values of another form before the clone" {
  local value
  setup_publish_github
  for value in "x $(printf 'a%.0s' {1..64})" "$(printf 'C%.0s' {1..40}) " "$(printf 'c%.0s' {1..40}) x"; do
    run publish_pkg demo 1.1.0 "$PREPARED" --source "${value% *}" "${value#* }"
    [ "$status" -eq 1 ]
    [[ "$output" == *"'--source' needs a commit of 40 lowercase hex digits and assets of 64 or none"* ]]
  done
  run publish_pkg demo 1.1.0 "$PREPARED" --source "$(printf 'c%.0s' {1..40})"
  [ "$status" -eq 1 ]
  [ ! -e "$TEST_TMPDIR/clone-urls" ]
}

@test "publish-pkg: pushes a prepared update over SSH" {
  setup_publish
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  grep -qx 'ssh://aur@aur.archlinux.org/demo.git' "$TEST_TMPDIR/clone-urls"
  grep -qx 'pkgver=1.1.0' < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  [ "$(git -C "$AUR_REMOTE" log -1 --format=%s)" = "1.1.0 release from github-release" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.1.0" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" 'has("current_asset")')" = "false" ]
}

@test "publish-pkg: lists the commits of others under its push in others of the prepared directory" {
  local work="$TEST_TMPDIR/aur-work-demo" other
  setup_publish
  git -C "$work" -c user.name=aurtomator -c user.email=aurtomator@users.noreply.github.com -c commit.gpgsign=false \
    commit -q --allow-empty -m "1.0.0-2 release from github-release"
  git -C "$work" -c user.name="Jane Doe" -c user.email=jane@example.invalid -c commit.gpgsign=false \
    commit -q --allow-empty -m "Fix the desktop file"
  git -C "$work" push -q "$AUR_REMOTE" master
  other=$(git -C "$work" rev-parse HEAD)
  echo "$other" >"$PREPARED/base"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [ "$(cat "$PREPARED/others")" = "1.1.0-1"$'\t'"$other"$'\tJane Doe\tunsigned\tFix the desktop file' ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD~1)" = "$other" ]
  # A retry finds the push of the earlier attempt on top, and lists the same commits
  rm "$PREPARED/others"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 4 ]
  [ "$(cat "$PREPARED/others")" = "1.1.0-1"$'\t'"$other"$'\tJane Doe\tunsigned\tFix the desktop file' ]
}

# Retries that find the push of an earlier attempt write to the YAML what that push writes
@test "publish-pkg: a retry on its own push drops accept_moved and current_source" {
  local yml="$TEST_TMPDIR/packages/demo.yml"
  setup_publish
  yq -i '.accept_moved = {"commit": "e"} | .current_source = {"commit": "d"}' "$yml"
  cp "$yml" "$TEST_TMPDIR/yml.before"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  # The commit of the YAML of that run is lost
  cp "$TEST_TMPDIR/yml.before" "$yml"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 4 ]
  [ "$(pkg_get "$yml" '[.current, has("accept_moved"), has("current_source")] | join(" ")')" = "1.1.0 false false" ]
}

# Updates at the version of current, as of an asset value, leave current as it is in a lost YAML commit
@test "publish-pkg: a retry on its own push at the version of current drops accept_moved and current_source" {
  local yml="$TEST_TMPDIR/packages/demo.yml"
  setup_publish
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  yq -i '.accept_moved = {"commit": "e"} | .current_source = {"commit": "d"}' "$yml"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 4 ]
  [ "$(pkg_get "$yml" '[.current, has("accept_moved"), has("current_source")] | join(" ")')" = "1.1.0 false false" ]
}

# Helper: an own push of asset value V246_3 at the version of current, on 2026-12-10 and over a commit of Jane Doe,
# whose YAML commit was lost; sets OTHER to that commit
setup_lost_asset_push() {
  local work="$TEST_TMPDIR/aur-work-demo" yml="$TEST_TMPDIR/packages/demo.yml"
  setup_asset_package 2.4.6 "$V246_2" 1 2.4.6 "$V246_3" 2
  yq -i '.last_updated = "2001-01-01"' "$yml"
  others_under_push "$work"
  cp "$yml" "$TEST_TMPDIR/yml.before"
  "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.4.6 --asset "$V246_3" --prepare "$TEST_TMPDIR/first" >/dev/null 2>&1
  GIT_COMMITTER_DATE=2026-12-10T12:00:00+00:00 publish_pkg demo 2.4.6 "$TEST_TMPDIR/first/demo" --asset "$V246_3" >/dev/null 2>&1
  [ "$(pkg_get "$yml" .current_asset)" = "$V246_3" ]
  cp "$TEST_TMPDIR/yml.before" "$yml"
}

# Helper: an own commit and a commit of Jane Doe on it in AUR work copy $1; sets OTHER to the second one
others_under_push() {
  git -C "$1" -c user.name=aurtomator -c user.email=aurtomator@users.noreply.github.com -c commit.gpgsign=false \
    commit -q --allow-empty -m "release from github-tag"
  git -C "$1" -c user.name="Jane Doe" -c user.email=jane@example.invalid -c commit.gpgsign=false \
    commit -q --allow-empty -m "Fix the desktop file"
  git -C "$1" push -q "$AUR_REMOTE" master
  OTHER=$(git -C "$1" rev-parse HEAD)
}

# The cooldown of the next version counts from the day of the lost push
@test "publish-pkg: writes the day of an own asset push to last_updated on the sync of its lost YAML commit" {
  setup_lost_asset_push
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.4.6 --asset "$V246_3" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  run publish_pkg demo 2.4.6 "$TEST_TMPDIR/out/demo" --asset "$V246_3"
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" '[.current_asset, .last_updated] | join(" ")')" = "$V246_3 2026-12-10" ]
}

# YAML files without current_asset get it with no report of a push
@test "publish-pkg: reports no push for a YAML without current_asset" {
  setup_lost_asset_push
  yq -i 'del(.current_asset)' "$TEST_TMPDIR/packages/demo.yml"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.4.6 --asset "$V246_3" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  run publish_pkg demo 2.4.6 "$TEST_TMPDIR/out/demo" --asset "$V246_3"
  [ "$status" -eq 2 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" '[.current_asset, .last_updated] | join(" ")')" = "$V246_3 2001-01-01" ]
}

@test "check-all --publish: reports an own asset push whose YAML commit was lost, with the commits of others under it" {
  setup_lost_asset_push
  yq -i '.upstream.asset_regex = "^demo_(.+)_amd64\.deb$"' "$TEST_TMPDIR/packages/demo.yml"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.4.6 --asset "$V246_3" --prepare "$TEST_TMPDIR/out/prepared"
  [ "$status" -eq 2 ]
  hand_aur_log "$TEST_TMPDIR/out/prepared/demo"
  checked_status demo "new_build: 2.4.6"
  printf 'demo\t%s\n' "$V246_3" >"$TEST_TMPDIR/.status/_assets"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/demo")" = "rebuilt: 2.4.6" ]
  [ "$(cat "$TEST_TMPDIR/.status/_others")" = "demo"$'\t'"2.4.6-2"$'\t'"$OTHER"$'\tJane Doe\tunsigned\tFix the desktop file' ]
  [ "$(cat "$TEST_TMPDIR/.status/_synced")" = "demo"$'\t'"2026-12-10T12:00:00Z" ]
}

@test "publish-pkg: a retry on its own asset push writes the day of that push to last_updated" {
  setup_lost_asset_push
  run publish_pkg demo 2.4.6 "$TEST_TMPDIR/first/demo" --asset "$V246_3"
  [ "$status" -eq 4 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" '[.current_asset, .last_updated] | join(" ")')" = "$V246_3 2026-12-10" ]
}

@test "check-all --publish: reports an own push that put an arch back and lost its YAML commit, with the commits of others under it" {
  local pkg=jdk-temurin-ea-bin yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml"
  setup_arch_prepare x86_64 powerpc64le riscv64
  others_under_push "$TEST_TMPDIR/aur-work-$pkg"
  yq -i '.last_updated = "2001-01-01"' "$yml"
  cp "$yml" "$TEST_TMPDIR/yml.before"
  prepare_arch 28+23 ""
  run publish_pkg "$pkg" 28+23 "$PREPARED" --arch-out ""
  [ "$status" -eq 0 ]
  cp "$TEST_TMPDIR/yml.before" "$yml"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" "$pkg" 28+23 --arch-out "" --prepare "$TEST_TMPDIR/next/prepared"
  [ "$status" -eq 2 ]
  hand_aur_log "$TEST_TMPDIR/next/prepared/$pkg"
  checked_status "$pkg" "arch_back: 28+23 aarch64"
  printf '%s\t28+23\t\t\n' "$pkg" >"$TEST_TMPDIR/.status/_arches"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/next"
  [ "$status" -eq 0 ]
  [ "$(pkg_get "$yml" '[has("arch_out"), .last_updated] | join(" ")')" = "false 2001-01-01" ]
  [ "$(cat "$TEST_TMPDIR/.status/$pkg")" = "arch_added: 28+23 aarch64" ]
  [ "$(cat "$TEST_TMPDIR/.status/_others")" = "$pkg"$'\t'"28+23-1"$'\t'"$OTHER"$'\tJane Doe\tunsigned\tFix the desktop file' ]
}

@test "publish-pkg: reports no push while the arch of arch_out stays out at an own head" {
  local pkg=jdk-temurin-ea-bin work="$TEST_TMPDIR/aur-work-jdk-temurin-ea-bin"
  setup_arch_prepare x86_64 powerpc64le riscv64
  git -C "$work" -c user.name=aurtomator -c user.email=aurtomator@users.noreply.github.com -c commit.gpgsign=false \
    commit -q --allow-empty -m "release from github-tag"
  git -C "$work" push -q "$AUR_REMOTE" master
  run "$TEST_TMPDIR/scripts/update-pkg.sh" "$pkg" 28+23 --arch-out aarch64 --prepare "$TEST_TMPDIR/next"
  [ "$status" -eq 2 ]
  run publish_pkg "$pkg" 28+23 "$TEST_TMPDIR/next/$pkg" --arch-out aarch64
  [ "$status" -eq 2 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/$pkg.yml" '.arch_out | has("aarch64")')" = true ]
}

# Helper: publish an accepted move whose checksums the AUR holds under an own head; accept_moved.aur names
# that head with $1=head and is missing otherwise
publish_moved_at_own_head() {
  local c yml="$TEST_TMPDIR/packages/demo.yml" work="$TEST_TMPDIR/aur-work-demo"
  c=$(printf 'c%.0s' {1..40})
  setup_asset_package 2.4.6 "$V246_3" 2 2.4.6 "$V246_3" 2
  git -C "$work" -c user.name=aurtomator -c user.email=aurtomator@users.noreply.github.com -c commit.gpgsign=false \
    commit -q --allow-empty -m "release from github-tag"
  git -C "$work" push -q "$AUR_REMOTE" master
  yq -i ".accept_moved = {\"commit\": \"$c\"} | .last_updated = \"2001-01-01\"" "$yml"
  [[ "$1" != head ]] || MOVED=$(git -C "$work" rev-parse HEAD) yq -i '.accept_moved.aur = strenv(MOVED)' "$yml"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.4.6 --asset "$V246_3" --rebuild --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  run publish_pkg demo 2.4.6 "$TEST_TMPDIR/out/demo" --asset "$V246_3" --rebuild --source "$c" ""
}

@test "publish-pkg --rebuild: reports no push at the own head that accept_moved names" {
  publish_moved_at_own_head head
  [ "$status" -eq 2 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" '[has("accept_moved"), .last_updated] | join(" ")')" = "false 2001-01-01" ]
}

@test "publish-pkg --rebuild: reports no push at an own head when accept_moved names none" {
  publish_moved_at_own_head none
  [ "$status" -eq 2 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" '[has("accept_moved"), .last_updated] | join(" ")')" = "false 2001-01-01" ]
}

# Rebuilds with checksums other than SKIP find their own files on the AUR
@test "publish-pkg --rebuild: reports the own rebuild whose files the AUR holds and whose YAML commit was lost" {
  local c yml="$TEST_TMPDIR/packages/demo.yml"
  c=$(printf 'c%.0s' {1..40})
  setup_asset_package 2.4.6 "$V246_3" 2 2.4.6 "$V246_3" 3 moved
  others_under_push "$TEST_TMPDIR/aur-work-demo"
  MOVED="$OTHER" yq -i ".accept_moved = {\"commit\": \"$c\", \"aur\": strenv(MOVED)} | .last_updated = \"2001-01-01\"" "$yml"
  cp "$yml" "$TEST_TMPDIR/yml.before"
  "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.4.6 --asset "$V246_3" --rebuild --prepare "$TEST_TMPDIR/first" >/dev/null 2>&1
  GIT_COMMITTER_DATE=2026-12-10T12:00:00+00:00 run publish_pkg demo 2.4.6 "$TEST_TMPDIR/first/demo" --asset "$V246_3" \
    --rebuild --source "$c" ""
  [ "$status" -eq 0 ]
  cp "$TEST_TMPDIR/yml.before" "$yml"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.4.6 --asset "$V246_3" --rebuild --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  run publish_pkg demo 2.4.6 "$TEST_TMPDIR/out/demo" --asset "$V246_3" --rebuild --source "$c" ""
  [ "$status" -eq 4 ]
  [ "$(pkg_get "$yml" '[has("accept_moved"), .last_updated] | join(" ")')" = "false 2026-12-10" ]
  [ "$(cat "$TEST_TMPDIR/out/demo/others")" = "2.4.6-3"$'\t'"$OTHER"$'\tJane Doe\tunsigned\tFix the desktop file' ]
}

@test "publish-pkg: pushes nothing when yq fails on current" {
  setup_publish
  refuse_yq '.current // ""'
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "publish-pkg: pushes nothing when yq fails on pkgver_dash" {
  setup_publish
  refuse_yq '.pkgver_dash'
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "publish-pkg: pushes nothing when awk fails on the text of the AUR PKGBUILD" {
  setup_publish
  refuse_cmd awk '!/^SKEL\t/ { next }'
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "publish-pkg: fails when git fails on the tree of the AUR head past base" {
  local head
  setup_publish
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  head=$(git -C "$AUR_REMOTE" rev-parse HEAD)
  fail_git "$head^{tree}"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
}

# Helper: date fails for the arguments $1 alone
fail_date() {
  printf '#!/usr/bin/env bash\n[[ "$*" != %q ]] || exit 1\nexec /usr/bin/date "$@"\n' "$1" >"$MOCK_DIR/date"
  chmod +x "$MOCK_DIR/date"
}

@test "publish-pkg: pushes nothing when date fails" {
  setup_publish
  cp "$TEST_TMPDIR/packages/demo.yml" "$TEST_TMPDIR/yml.before"
  fail_date '-u +%Y-%m-%d'
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
  cmp "$TEST_TMPDIR/yml.before" "$TEST_TMPDIR/packages/demo.yml"
}

@test "publish-pkg: writes nothing on the sync of its lost push when date fails" {
  local yml="$TEST_TMPDIR/packages/demo.yml"
  setup_publish
  cp "$yml" "$TEST_TMPDIR/yml.before"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  cp "$TEST_TMPDIR/yml.before" "$yml"
  fail_date '-u +%F'
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  cmp "$TEST_TMPDIR/yml.before" "$yml"
}

@test "publish-pkg: writes nothing at the version on the AUR when yq fails on a key of its state" {
  local query yml="$TEST_TMPDIR/packages/demo.yml"
  setup_publish
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  git -C "$AUR_REMOTE" rev-parse HEAD >"$PREPARED/base"
  cp "$yml" "$TEST_TMPDIR/yml.before"
  for query in '.current // ""' '.arch_wait.version // ""'; do
    refuse_yq "$query"
    run publish_pkg demo 1.1.0 "$PREPARED"
    [ "$status" -eq 1 ]
    cmp "$yml" "$TEST_TMPDIR/yml.before"
  done
}

# The run that pushed can end before its YAML commit and its notice, so the sync reports the push
@test "publish-pkg: lists the commits of others under its own head when the YAML lags the AUR" {
  local work="$TEST_TMPDIR/aur-work-demo" other
  setup_publish
  git -C "$work" -c user.name=aurtomator -c user.email=aurtomator@users.noreply.github.com -c commit.gpgsign=false \
    commit -q --allow-empty -m "1.0.0-2 release from github-release"
  git -C "$work" -c user.name="Jane Doe" -c user.email=jane@example.invalid -c commit.gpgsign=false \
    commit -q --allow-empty -m "Fix the desktop file"
  git -C "$work" push -q "$AUR_REMOTE" master
  other=$(git -C "$work" rev-parse HEAD)
  echo "$other" >"$PREPARED/base"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  rm "$PREPARED/others"
  git -C "$AUR_REMOTE" rev-parse HEAD >"$PREPARED/base"
  yq -i '.current = "1.0.0"' "$TEST_TMPDIR/packages/demo.yml"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 4 ]
  [ "$(cat "$PREPARED/others")" = "1.1.0-1"$'\t'"$other"$'\tJane Doe\tunsigned\tFix the desktop file' ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.1.0" ]
  # The YAML at the version lists nothing
  rm "$PREPARED/others"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 2 ]
  [ ! -e "$PREPARED/others" ]
}

@test "publish-pkg: a sync of its own push ends the sources and the accept of the old version" {
  local yml="$TEST_TMPDIR/packages/demo.yml" c d e
  c=$(printf 'c%.0s' {1..40})
  d=$(printf 'd%.0s' {1..40})
  e=$(printf 'e%.0s' {1..40})
  setup_publish
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  git -C "$AUR_REMOTE" rev-parse HEAD >"$PREPARED/base"
  C=$c E=$e yq -i '.current = "1.0.0" | .current_source = {"commit": strenv(C)} | .accept_moved = {"commit": strenv(E)}' "$yml"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 4 ]
  [ "$(pkg_get "$yml" '[.current, has("current_source"), has("accept_moved")] | join(" ")')" = "1.1.0 false false" ]
  C=$c E=$e yq -i '.current = "1.0.0" | .current_source = {"commit": strenv(C)} | .accept_moved = {"commit": strenv(E)}' "$yml"
  run publish_pkg demo 1.1.0 "$PREPARED" --source "$d" ""
  [ "$status" -eq 4 ]
  [ "$(yq -o json -I0 .current_source "$yml")" = "{\"commit\":\"$d\"}" ]
  [ "$(pkg_get "$yml" 'has("accept_moved")')" = false ]
}

@test "publish-pkg: a sync of the version others pushed ends the sources and the accept of the old version" {
  local yml="$TEST_TMPDIR/packages/demo.yml" work="$TEST_TMPDIR/aur-work-demo" c e
  c=$(printf 'c%.0s' {1..40})
  e=$(printf 'e%.0s' {1..40})
  setup_publish
  cp "$PREPARED/PKGBUILD" "$PREPARED/.SRCINFO" "$work/"
  git -C "$work" -c user.name="Jane Doe" -c user.email=jane@example.invalid -c commit.gpgsign=false commit -qam 1.1.0-1
  git -C "$work" push -q "$AUR_REMOTE" master
  git -C "$AUR_REMOTE" rev-parse HEAD >"$PREPARED/base"
  C=$c E=$e yq -i '.current_source = {"commit": strenv(C)} | .accept_moved = {"commit": strenv(E)}' "$yml"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 2 ]
  [ "$(pkg_get "$yml" '[.current, has("current_source"), has("accept_moved")] | join(" ")')" = "1.1.0 false false" ]
}

# The notice of that run holds back the notice of the sync
@test "publish-pkg: hands over the commit time of its own head when the YAML lags the AUR" {
  setup_publish
  GIT_COMMITTER_DATE=2026-12-10T06:30:00+03:00 run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [ ! -e "$PREPARED/synced" ]
  git -C "$AUR_REMOTE" rev-parse HEAD >"$PREPARED/base"
  yq -i '.current = "1.0.0"' "$TEST_TMPDIR/packages/demo.yml"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 4 ]
  [ "$(cat "$PREPARED/synced")" = "2026-12-10T03:30:00Z" ]
  # The YAML at the version hands over nothing
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 2 ]
  [ ! -e "$PREPARED/synced" ]
}

@test "publish-pkg: lists nothing under its own head when the YAML lags the AUR and no commit is of others" {
  local work="$TEST_TMPDIR/aur-work-demo"
  setup_publish
  git -C "$work" -c user.name=aurtomator -c user.email=aurtomator@users.noreply.github.com -c commit.gpgsign=false \
    commit -q --allow-empty -m "1.0.0-2 release from github-release"
  git -C "$work" push -q "$AUR_REMOTE" master
  git -C "$work" rev-parse HEAD >"$PREPARED/base"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  git -C "$AUR_REMOTE" rev-parse HEAD >"$PREPARED/base"
  yq -i '.current = "1.0.0"' "$TEST_TMPDIR/packages/demo.yml"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 4 ]
  [ ! -e "$PREPARED/others" ]
}

# Without the check, a run that finds the version the AUR has would push it with pkgrel 1 over
# the pkgrel of the AUR
@test "publish-pkg: refuses to lower the pkgrel of the version the AUR has" {
  setup_publish
  write_pkgbuild "$PREPARED/PKGBUILD" 1.0.0 1 "sha256sums=('$H1' '$H2')"
  write_srcinfo "$PREPARED/.SRCINFO" 1.0.0 1 "$H1" "$H2"
  run publish_pkg demo 1.0.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The AUR has 1.0.0 already, so the prepared files must be those of the AUR"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "publish-pkg: fails when the AUR .SRCINFO holds another pkgver than its PKGBUILD" {
  setup_publish
  local work="$TEST_TMPDIR/aur-work-demo"
  sed -i 's/^pkgver=.*/pkgver=1.1.0/' "$work/PKGBUILD"
  commit_aur_state "pkgver by hand"
  cp "$work/PKGBUILD" "$work/.SRCINFO" "$PREPARED/"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The AUR 'PKGBUILD' has 1.1.0-2 and its '.SRCINFO' 1.0.0-2, which the AUR shows"* ]]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.0.0" ]
}

@test "publish-pkg: clones the AUR repo without a checkout and keeps its other files" {
  setup_publish
  aur_add_file demo.install "post_install() { :; }"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  grep -qx -- '-q --origin origin --template= --config core.hooksPath=/dev/null --config hook.post-checkout.enabled=false --config hook.pre-commit.enabled=false --config hook.prepare-commit-msg.enabled=false --config hook.commit-msg.enabled=false --config hook.post-commit.enabled=false --config hook.post-rewrite.enabled=false --config hook.pre-push.enabled=false --config hook.reference-transaction.enabled=false --config hook.post-index-change.enabled=false --config hook.pre-auto-gc.enabled=false --config core.fsmonitor=false --no-checkout' "$TEST_TMPDIR/clone-opts"
  grep -qx 'pkgver=1.1.0' < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  [ "$(git -C "$AUR_REMOTE" show HEAD:demo.install)" = "post_install() { :; }" ]
  [ "$(git -C "$AUR_REMOTE" ls-tree --name-only HEAD | LC_ALL=C sort | tr '\n' ' ')" = ".SRCINFO PKGBUILD demo.install " ]
}

# git add would convert both files on their way into the index: UTF-7
# turns +AAo- in a comment into a new line, ident collapses $Id: ...$
@test "publish-pkg: commits the prepared bytes whatever the attributes of the AUR repo say" {
  setup_publish
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' # +AAo-)+AAo-echo PWNED+AAo-x=(
            '$H2')"
  aur_add_file PKGBUILD "$(<"$OLD")"
  write_pkgbuild "$PREPARED/PKGBUILD" 1.1.0 1 "sha256sums=('$H3' # +AAo-)+AAo-echo PWNED+AAo-x=(
            '$H4')"
  sed -i 's/^\tpkgdesc = demo$/&, $Id: kept $/' "$TEST_TMPDIR/old.SRCINFO" "$PREPARED/.SRCINFO"
  aur_add_file .SRCINFO "$(<"$TEST_TMPDIR/old.SRCINFO")"
  aur_add_file .gitattributes $'PKGBUILD working-tree-encoding=UTF-7\n.SRCINFO ident'

  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  cmp <(git -C "$AUR_REMOTE" cat-file blob HEAD:PKGBUILD) "$PREPARED/PKGBUILD"
  cmp <(git -C "$AUR_REMOTE" cat-file blob HEAD:.SRCINFO) "$PREPARED/.SRCINFO"
}

# The clone has no work tree, so the attributes of the AUR repo never reach hash-object, and an
# attributes file of the git config does when a path is hashed, as in the check of a rerun
@test "publish-pkg: commits the prepared bytes whatever the attributes of the git config say" {
  setup_publish
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' # +AAo-)+AAo-echo PWNED+AAo-x=(
            '$H2')"
  aur_add_file PKGBUILD "$(<"$OLD")"
  write_pkgbuild "$PREPARED/PKGBUILD" 1.1.0 1 "sha256sums=('$H3' # +AAo-)+AAo-echo PWNED+AAo-x=(
            '$H4')"
  sed -i 's/^\tpkgdesc = demo$/&, $Id: kept $/' "$TEST_TMPDIR/old.SRCINFO" "$PREPARED/.SRCINFO"
  aur_add_file .SRCINFO "$(<"$TEST_TMPDIR/old.SRCINFO")"
  printf '%s\n' 'PKGBUILD working-tree-encoding=UTF-7' '.SRCINFO ident' >"$TEST_TMPDIR/attributes"
  printf '[core]\n\tattributesFile = %s\n' "$TEST_TMPDIR/attributes" >>"$GIT_CONFIG_GLOBAL"

  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  cmp <(git -C "$AUR_REMOTE" cat-file blob HEAD:PKGBUILD) "$PREPARED/PKGBUILD"
  cmp <(git -C "$AUR_REMOTE" cat-file blob HEAD:.SRCINFO) "$PREPARED/.SRCINFO"
  yq -i '.current = "1.0.0" | del(.last_updated)' "$TEST_TMPDIR/packages/demo.yml"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 4 ]
}

@test "publish-pkg: refuses a prepared PKGBUILD that changes other lines" {
  setup_publish
  sed -i 's|https://example.com/demo|https://evil.example/demo|' "$PREPARED/PKGBUILD"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' changes lines outside 'pkgver', 'pkgrel' and checksums"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.0.0" ]
}

@test "publish-pkg: refuses a comment in a checksum array that the AUR copy has not" {
  setup_publish
  write_pkgbuild "$PREPARED/PKGBUILD" 1.1.0 1 "sha256sums=('$H3' # Maintainer: Mallory <mallory@example.org>
            '$H4')"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' adds comments or empty lines to the checksum arrays:"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.0.0" ]
}

@test "publish-pkg: refuses a prepared file that is a symlink" {
  setup_publish
  mv "$PREPARED/PKGBUILD" "$TEST_TMPDIR/real.PKGBUILD"
  ln -s "$TEST_TMPDIR/real.PKGBUILD" "$PREPARED/PKGBUILD"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"regular file"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "publish-pkg: refuses a prepared directory that is a symlink" {
  setup_publish
  mv "$PREPARED" "$TEST_TMPDIR/real-prepared"
  ln -s "$TEST_TMPDIR/real-prepared" "$PREPARED"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared directory is missing or a symlink"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "publish-pkg: refuses an AUR repo whose PKGBUILD is a symlink" {
  setup_publish
  local work="$TEST_TMPDIR/aur-work-demo"
  cp "$OLD" "$TEST_TMPDIR/outside.PKGBUILD"
  git -C "$work" rm -q PKGBUILD
  ln -s "$TEST_TMPDIR/outside.PKGBUILD" "$work/PKGBUILD"
  git -C "$work" add PKGBUILD
  git -C "$work" -c user.name=aur -c user.email=aur@example.invalid \
    -c commit.gpgsign=false commit -qm "symlink"
  git -C "$work" push -q "$AUR_REMOTE" master
  git -C "$AUR_REMOTE" rev-parse HEAD >"$PREPARED/base"

  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"symlink"* ]]
  cmp "$OLD" "$TEST_TMPDIR/outside.PKGBUILD"
}

@test "publish-pkg: refuses an unsafe version before any git call" {
  setup_publish
  run publish_pkg demo '1.1.0;id' "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Version string rejected, only A-Za-z0-9 . _ + are allowed: '1.1.0;id'"* ]]
  [ ! -f "$TEST_TMPDIR/clone-urls" ]
}

@test "publish-pkg: defers when the AUR moved since the update was prepared" {
  setup_publish
  printf '0%.0s' {1..40} >"$PREPARED/base"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 3 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

# A rerun of a publish job that failed after its push finds the commit of its first attempt
@test "publish-pkg: takes a head with the prepared files as the version the AUR has" {
  local pushed
  setup_publish
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  pushed=$(git -C "$AUR_REMOTE" rev-parse HEAD)
  [ "$pushed" != "$AUR_BASE" ]
  yq -i '.current = "1.0.0" | del(.last_updated)' "$TEST_TMPDIR/packages/demo.yml"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 4 ]
  [[ "$output" == *"demo already at 1.1.0 on AUR, nothing to do"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$pushed" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.1.0" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .last_updated)" = "$(date -u +%F)" ]
}

@test "publish-pkg: defers when the head that moved holds other files than the prepared ones" {
  setup_publish
  echo "# by hand" >>"$TEST_TMPDIR/aur-work-demo/PKGBUILD"
  commit_aur_state "change by hand"
  echo "$AUR_BASE" >"$PREPARED/base"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 3 ]
  [[ "$output" == *"The AUR repo of demo moved from $AUR_BASE to"* ]]
}

# Helper: an own commit on the AUR repo of demo as the prepared base, then commit $1 of another account
# with the prepared PKGBUILD and .SRCINFO, and file $2 beside them when it is given
push_prepared_as_other() {
  local work="$TEST_TMPDIR/aur-work-demo"
  git -C "$work" -c user.name=aurtomator -c user.email=aurtomator@users.noreply.github.com -c commit.gpgsign=false \
    commit -q --allow-empty -m "1.0.0-2 release from github-release"
  git -C "$work" push -q "$AUR_REMOTE" master
  git -C "$work" rev-parse HEAD >"$PREPARED/base"
  cp "$PREPARED/PKGBUILD" "$PREPARED/.SRCINFO" "$work/"
  [[ -z "${2:-}" ]] || printf 'post_install() { :; }\n' >"$work/$2"
  git -C "$work" add -A
  git -C "$work" -c user.name="Jane Doe" -c user.email=jane@example.invalid -c commit.gpgsign=false commit -q -m "$1"
  git -C "$work" push -q "$AUR_REMOTE" master
}

@test "publish-pkg: defers when the head that moved holds the prepared files and a file more" {
  local head
  setup_publish
  push_prepared_as_other "Update to 1.1.0" demo.install
  head=$(git -C "$AUR_REMOTE" rev-parse HEAD)
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 3 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$head" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.0.0" ]
}

@test "publish-pkg: lists the commits of others under a head that holds the prepared files" {
  setup_publish
  push_prepared_as_other "Update to 1.1.0"
  hand_aur_log "$PREPARED" HEAD
  run "$TEST_TMPDIR/scripts/publish-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 4 ]
  [ "$(cut -f2,4,5 "$PREPARED/others")" = "$(git -C "$AUR_REMOTE" log -1 --format='%H%x09unsigned%x09%s')" ]
}

@test "publish-pkg: defers when the head that moved holds the prepared PKGBUILD with another .SRCINFO" {
  setup_publish
  cp "$PREPARED/PKGBUILD" "$TEST_TMPDIR/aur-work-demo/PKGBUILD"
  commit_aur_state "PKGBUILD by hand"
  echo "$AUR_BASE" >"$PREPARED/base"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 3 ]
  [[ "$output" == *"The AUR repo of demo moved from $AUR_BASE to"* ]]
}

# No job read the signature of that head
@test "publish-pkg: defers when another author pushed the prepared files after verify" {
  local head
  setup_publish
  push_prepared_as_other "Update to 1.1.0"
  head=$(git -C "$AUR_REMOTE" rev-parse HEAD)
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 3 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$head" ]
  [ ! -e "$PREPARED/others" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.0.0" ]
}

@test "publish-pkg: defers when a commit of others stands between the head of verify and an own push" {
  local base work="$TEST_TMPDIR/aur-work-demo"
  setup_publish
  base=$(<"$PREPARED/base")
  push_empty "Jane Doe" "Fix the icon"
  echo "$base" >"$PREPARED/base"
  cp "$PREPARED/PKGBUILD" "$PREPARED/.SRCINFO" "$work/"
  git -C "$work" add -A
  git -C "$work" -c user.name=aurtomator -c user.email=aurtomator@users.noreply.github.com -c commit.gpgsign=false \
    commit -q -m "1.1.0 release from github-release"
  git -C "$work" push -q "$AUR_REMOTE" master
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 3 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.0.0" ]
}

# aur-log names the head under the push, so a retry finds an own head that verify did not see
@test "publish-pkg: a retry on its own push takes the day of the push and lists the commits of others under it" {
  local yml="$TEST_TMPDIR/packages/demo.yml"
  setup_publish
  push_empty aurtomator "1.0.0-2 release from github-release"
  push_empty "Jane Doe" "Fix the icon"
  cp "$yml" "$TEST_TMPDIR/yml.before"
  GIT_COMMITTER_DATE=2026-11-12T23:30:00+00:00 run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  grep -q 'Jane Doe' "$PREPARED/others"
  cp "$PREPARED/others" "$TEST_TMPDIR/others.first"
  cp "$TEST_TMPDIR/yml.before" "$yml"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 4 ]
  [ "$(pkg_get "$yml" '[.current, .last_updated] | join(" ")')" = "1.1.0 2026-11-12" ]
  cmp "$TEST_TMPDIR/others.first" "$PREPARED/others"
}

@test "publish-pkg: a retry on its own push above an own head lists no older commit of others" {
  local yml="$TEST_TMPDIR/packages/demo.yml"
  setup_publish
  push_empty aurtomator "1.0.0-1 release from github-release"
  push_empty "Jane Doe" "Fix the icon"
  push_empty aurtomator "1.0.0-2 release from github-release"
  cp "$yml" "$TEST_TMPDIR/yml.before"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [ ! -e "$PREPARED/others" ]
  grep -q 'Jane Doe' "$PREPARED/aur-log"
  cp "$TEST_TMPDIR/yml.before" "$yml"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 4 ]
  [ ! -e "$PREPARED/others" ]
}

@test "publish-pkg: fails on a retry when git fails on the author of the head" {
  local yml="$TEST_TMPDIR/packages/demo.yml"
  setup_publish
  cp "$yml" "$TEST_TMPDIR/yml.before"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  cp "$TEST_TMPDIR/yml.before" "$yml"
  fail_git '--format=%an%n%ae'
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  cmp "$TEST_TMPDIR/yml.before" "$yml"
}

@test "publish-pkg: fails without an aur-log of the form that verify writes, and pushes nothing" {
  local log
  setup_publish
  for log in none link "" "$AUR_BASE" "$AUR_BASE"$'\tmine' "$AUR_BASE"$'\townx' "x$AUR_BASE"$'\town'; do
    rm -f "$PREPARED/aur-log"
    case "$log" in
      none) ;;
      link)
        printf '%s\town\n' "$AUR_BASE" >"$TEST_TMPDIR/outside.log"
        ln -s "$TEST_TMPDIR/outside.log" "$PREPARED/aur-log"
        ;;
      *) printf '%s\n' "$log" >"$PREPARED/aur-log" ;;
    esac
    run "$TEST_TMPDIR/scripts/publish-pkg.sh" demo 1.1.0 "$PREPARED"
    [ "$status" -eq 1 ] || {
      echo "$log: $status: $output"
      return 1
    }
    [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
  done
}

# Helper: a signing key in a GNUPGHOME of the test, its fingerprint in OWN_FPR
make_own_key() {
  export GNUPGHOME="$TEST_TMPDIR/gnupg"
  mkdir -m 0700 "$GNUPGHOME"
  gpg --batch --passphrase '' --pinentry-mode loopback --quick-gen-key 'Test Own <own@test>' ed25519 sign never 2>/dev/null
  OWN_FPR=$(gpg --batch --with-colons --list-keys own@test | awk -F: '$1 == "fpr" { print $10; exit }')
}

# Helper: an empty commit with subject $2 under author $1 on the AUR repo of demo, signed by key $3 when it is given
push_empty() {
  local work="$TEST_TMPDIR/aur-work-demo" email=jane@example.invalid
  [[ "$1" != aurtomator ]] || email=aurtomator@users.noreply.github.com
  git -C "$work" -c user.name="$1" -c user.email="$email" -c commit.gpgsign=false \
    commit -q --allow-empty -m "$2" ${3:+"-S$3"}
  git -C "$work" push -q "$AUR_REMOTE" master
  git -C "$work" rev-parse HEAD >"$PREPARED/base"
}

# The agents of the SSH and the GPG key run beside publish-pkg.sh
@test "publish-pkg: runs no gpg on the signatures of the AUR commits" {
  setup_publish
  make_own_key
  push_empty "Jane Doe" "Fix the desktop file" "$OWN_FPR"
  hand_aur_log "$PREPARED"
  printf '#!/usr/bin/env bash\necho "$*" >>"%s/gpg-calls"\nexit 1\n' "$TEST_TMPDIR" >"$MOCK_DIR/gpg"
  chmod +x "$MOCK_DIR/gpg"
  run "$TEST_TMPDIR/scripts/publish-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/gpg-calls" ]
}

# Helper: unsigned head FORGED by the author name of the runs, pushed after verify with the files $1: old, between
# (at 1.0.5) or prepared; base names it, or with $2 an older commit that holds its demo.install
setup_forged_head() {
  local work="$TEST_TMPDIR/aur-work-demo" dir older=""
  setup_verify
  make_own_key
  for dir in "$PREPARED" "$work"; do
    sed -i "s/^license=.*/&\ninstall=demo.install/" "$dir/PKGBUILD"
    sed -i "s/^\tlicense = .*/&\n\tinstall = demo.install/" "$dir/.SRCINFO"
  done
  echo "# install" >"$work/demo.install"
  commit_aur_state "Add an install file"
  push_empty aurtomator "1.0.0-2 release from github-release" "$OWN_FPR"
  cp "$work/PKGBUILD" "$TEST_TMPDIR/old.PKGBUILD"
  cp "$work/.SRCINFO" "$TEST_TMPDIR/old.SRCINFO"
  if [[ -n "${2:-}" ]]; then
    echo "# forged" >"$work/demo.install"
    commit_aur_state "Change the install file"
    older=$(<"$PREPARED/base")
    echo "# install" >"$work/demo.install"
  fi
  cp "$PREPARED/PKGBUILD" "$PREPARED/.SRCINFO" "$work/"
  commit_aur_state "Update to 1.1.0"
  if [[ "$1" != prepared ]]; then
    cp "$TEST_TMPDIR/old.PKGBUILD" "$work/PKGBUILD"
    cp "$TEST_TMPDIR/old.SRCINFO" "$work/.SRCINFO"
  fi
  if [[ "$1" == between ]]; then
    sed -i "s/^pkgver=.*/pkgver=1.0.5/; s/^pkgrel=.*/pkgrel=1/" "$work/PKGBUILD"
    sed -i "s/1\.0\.0/1.0.5/; s/pkgrel = .*/pkgrel = 1/" "$work/.SRCINFO"
  fi
  echo "# forged" >"$work/demo.install"
  git -C "$work" add -A
  git -C "$work" -c user.name=aurtomator -c user.email=aurtomator@users.noreply.github.com -c commit.gpgsign=false \
    commit -q -m "1.1.0 release from github-release"
  FORGED=$(git -C "$work" rev-parse HEAD)
  echo "${older:-$FORGED}" >"$PREPARED/base"
  GPG_KEY_ID="$OWN_FPR" "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  git -C "$work" push -q "$AUR_REMOTE" master
}

# Helper: publish-pkg.sh with signing defers to the next run, which reads the signatures again
defers_forged_head() {
  GPG_KEY_ID="$OWN_FPR" run "$TEST_TMPDIR/scripts/publish-pkg.sh" demo 1.1.0 "$PREPARED"
  echo "status $status, current $(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current), forged $FORGED, AUR head $(git -C "$AUR_REMOTE" log -1 --format='%H %an %s')"
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$FORGED" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.0.0" ]
  [ "$status" -eq 3 ]
}

@test "publish-pkg: defers when base names a forged own head that verify did not see" {
  setup_forged_head old
  defers_forged_head
}

@test "publish-pkg: takes no version from a forged own head that verify did not see" {
  setup_forged_head between
  defers_forged_head
}

@test "publish-pkg: takes no forged head with the prepared files as the push of an earlier attempt" {
  setup_forged_head prepared
  defers_forged_head
}

# The tree of the forged head is that of base with the prepared files
@test "publish-pkg: takes no forged head on another commit than base as the push of an earlier attempt" {
  setup_forged_head prepared older
  defers_forged_head
}

# === PKGBUILD code runs in prepare alone ===

# Helper: setup_publish with the canary of add_canary in the AUR PKGBUILD and the prepared one,
# and a curl that logs each call to $TEST_TMPDIR/curl-calls
setup_canary_publish() {
  setup_publish
  add_canary "$TEST_TMPDIR/aur-work-demo/PKGBUILD"
  commit_aur_state canary
  add_canary "$PREPARED/PKGBUILD"
  printf '#!/usr/bin/env bash\necho "$*" >>"%s/curl-calls"\nexit 1\n' "$TEST_TMPDIR" >"$MOCK_DIR/curl"
  chmod +x "$MOCK_DIR/curl"
}

# The AUR SSH key and the GPG key are in place while publish runs
@test "publish-pkg: pushes without running PKGBUILD code or asking another host" {
  setup_canary_publish
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  grep -q '^_canary=' < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  canary_untouched
  [ ! -e "$TEST_TMPDIR/curl-calls" ]
}

@test "publish-pkg: takes the version the AUR has without running PKGBUILD code or asking another host" {
  setup_canary_publish
  cp "$TEST_TMPDIR/aur-work-demo/PKGBUILD" "$PREPARED/PKGBUILD"
  cp "$TEST_TMPDIR/old.SRCINFO" "$PREPARED/.SRCINFO"
  run publish_pkg demo 1.0.0 "$PREPARED"
  [ "$status" -eq 2 ]
  canary_untouched
  [ ! -e "$TEST_TMPDIR/curl-calls" ]
}

@test "publish-pkg: defers a moved AUR repo without running PKGBUILD code or asking another host" {
  local base
  setup_canary_publish
  base=$(<"$PREPARED/base")
  echo "# by hand" >>"$TEST_TMPDIR/aur-work-demo/PKGBUILD"
  commit_aur_state "change by hand"
  echo "$base" >"$PREPARED/base"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 3 ]
  canary_untouched
  [ ! -e "$TEST_TMPDIR/curl-calls" ]
}

# The verify and publish jobs run check-all.sh as builder, and the publish job holds the keys
@test "check-all --verify: verifies a prepared update without running PKGBUILD code" {
  setup_verify
  mkdir -p "$TEST_TMPDIR/out/prepared"
  mv "$PREPARED" "$TEST_TMPDIR/out/prepared/demo"
  PREPARED="$TEST_TMPDIR/out/prepared/demo"
  add_canary "$TEST_TMPDIR/aur-work-demo/PKGBUILD"
  commit_aur_state canary
  add_canary "$PREPARED/PKGBUILD"
  checked_status demo "new_version: 1.1.0"
  run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Checksums of demo 1.1.0 match the sources"* ]]
  [ -f "$PREPARED/PKGBUILD" ]
  [ ! -e "$TEST_TMPDIR/out/status/demo" ]
  canary_untouched
}

@test "check-all --publish: pushes a prepared update without running PKGBUILD code or asking another host" {
  setup_canary_publish
  hand_aur_log "$PREPARED"
  mkdir -p "$TEST_TMPDIR/out/prepared"
  mv "$PREPARED" "$TEST_TMPDIR/out/prepared/demo"
  checked_status demo "new_version: 1.1.0"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/demo")" = "updated: 1.1.0" ]
  grep -q '^_canary=' < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.1.0" ]
  canary_untouched
  [ ! -e "$TEST_TMPDIR/curl-calls" ]
}

@test "verify-pkg: checks the sums without running PKGBUILD code" {
  setup_verify
  add_canary "$TEST_TMPDIR/aur-work-demo/PKGBUILD"
  commit_aur_state canary
  add_canary "$PREPARED/PKGBUILD"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  canary_untouched
}

# prepare runs the PKGBUILD, as it may, and publish takes its files without running them
@test "publish-pkg: pushes an update with --arch-out without running PKGBUILD code" {
  local work="$TEST_TMPDIR/aur-work-jdk-temurin-ea-bin"
  setup_arch_prepare
  add_canary "$work/PKGBUILD"
  # prepare refuses a pkgver() beside a strategy other than git-latest
  sed -i '/^pkgver() /d' "$work/PKGBUILD"
  git -C "$work" add PKGBUILD
  git -C "$work" -c user.name=aur -c user.email=aur@example.invalid -c commit.gpgsign=false commit -qm canary
  git -C "$work" push -q "$AUR_REMOTE" master
  archive_missing aarch64 28+23
  prepare_arch 28+23 aarch64
  grep -q '^_canary=' "$PREPARED/PKGBUILD"
  [ -e "$TEST_TMPDIR/canary/top" ]
  rm -rf "$TEST_TMPDIR/canary"
  mkdir "$TEST_TMPDIR/canary"
  run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out aarch64
  [ "$status" -eq 0 ]
  canary_untouched
}

@test "publish-pkg: refuses an update prepared for another version" {
  setup_publish
  run publish_pkg demo 1.2.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"pkgver=1.1.0, expected 1.2.0"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "publish-pkg: syncs the YAML when the AUR already has the version" {
  create_test_package "demo" "github-release" "upstream:
  project: owner/repo
current: '0.9.0'
last_updated: '2020-01-01'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('$H1' '$H2')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 "$H1" "$H2"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  PREPARED="$TEST_TMPDIR/out/demo"
  mkdir -p "$PREPARED"
  cp "$OLD" "$PREPARED/PKGBUILD"
  cp "$TEST_TMPDIR/old.SRCINFO" "$PREPARED/.SRCINFO"
  echo "$AUR_BASE" >"$PREPARED/base"

  run publish_pkg demo 1.0.0 "$PREPARED"
  [ "$status" -eq 2 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.0.0" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .last_updated)" = "$(date -u +%Y-%m-%d)" ]
}

# The cooldown of the next version counts from the day the version reached the AUR, and pushers of the AUR
# repo set the dates of their commits
@test "publish-pkg: dates the sync of a YAML that lags the AUR by an own commit at its head, and by today for others" {
  local work="$TEST_TMPDIR/aur-work-demo"
  create_test_package "demo" "github-release" "upstream:
  project: owner/repo
current: '0.9.0'
last_updated: '2020-01-01'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('$H1' '$H2')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 "$H1" "$H2"
  GIT_COMMITTER_DATE=2026-11-12T23:30:00+00:00 make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  PREPARED="$TEST_TMPDIR/out/demo"
  mkdir -p "$PREPARED"
  cp "$OLD" "$PREPARED/PKGBUILD"
  cp "$TEST_TMPDIR/old.SRCINFO" "$PREPARED/.SRCINFO"
  echo "$AUR_BASE" >"$PREPARED/base"
  run publish_pkg demo 1.0.0 "$PREPARED"
  [ "$status" -eq 2 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" '[.current, .last_updated] | join(" ")')" = "1.0.0 $(date -u +%F)" ]
  yq -i '.current = "0.9.0"' "$TEST_TMPDIR/packages/demo.yml"
  GIT_COMMITTER_DATE=2026-11-12T23:30:00+00:00 git -C "$work" -c user.name=aurtomator \
    -c user.email=aurtomator@users.noreply.github.com -c commit.gpgsign=false commit -q --allow-empty -m "1.0.0-1 release"
  git -C "$work" push -q "$AUR_REMOTE" master
  git -C "$AUR_REMOTE" rev-parse HEAD >"$PREPARED/base"
  run publish_pkg demo 1.0.0 "$PREPARED"
  [ "$status" -eq 4 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" '[.current, .last_updated] | join(" ")')" = "1.0.0 2026-11-12" ]
}

@test "publish-pkg --dry-run: keeps the YAML when the AUR already has the version" {
  create_test_package "demo" "github-release" "upstream:
  project: owner/repo
current: '0.9.0'
last_updated: '2020-01-01'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('$H1' '$H2')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 "$H1" "$H2"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  PREPARED="$TEST_TMPDIR/out/demo"
  mkdir -p "$PREPARED"
  cp "$OLD" "$PREPARED/PKGBUILD"
  cp "$TEST_TMPDIR/old.SRCINFO" "$PREPARED/.SRCINFO"
  echo "$AUR_BASE" >"$PREPARED/base"
  cp "$TEST_TMPDIR/packages/demo.yml" "$TEST_TMPDIR/demo.yml.before"

  run publish_pkg demo 1.0.0 "$PREPARED" --dry-run
  [ "$status" -eq 2 ]
  [[ "$output" == *"demo already at 1.0.0 on AUR, nothing to do"* ]]
  cmp "$TEST_TMPDIR/demo.yml.before" "$TEST_TMPDIR/packages/demo.yml"
}

@test "publish-pkg: syncs the YAML when the AUR has the version in quotes" {
  create_test_package "demo" "github-release" "upstream:
  project: owner/repo
current: '0.9.0'"
  write_pkgbuild "$OLD" '"1.0.0"' 1 "sha256sums=('$H1' '$H2')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 "$H1" "$H2"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  PREPARED="$TEST_TMPDIR/out/demo"
  mkdir -p "$PREPARED"
  cp "$OLD" "$PREPARED/PKGBUILD"
  cp "$TEST_TMPDIR/old.SRCINFO" "$PREPARED/.SRCINFO"
  echo "$AUR_BASE" >"$PREPARED/base"

  run publish_pkg demo 1.0.0 "$PREPARED"
  [ "$status" -eq 2 ]
  [[ "$output" == *"demo already at 1.0.0 on AUR, nothing to do"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.0.0" ]
}

@test "publish-pkg: refuses the files of the AUR for another version" {
  setup_publish
  cp "$OLD" "$PREPARED/PKGBUILD"
  cp "$TEST_TMPDIR/old.SRCINFO" "$PREPARED/.SRCINFO"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The prepared files are those of the AUR, which has 1.0.0, not 1.1.0"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.0.0" ]
}

@test "publish-pkg: checks a prepared .SRCINFO beside the PKGBUILD of the AUR" {
  setup_publish
  cp "$OLD" "$PREPARED/PKGBUILD"
  cp "$TEST_TMPDIR/old.SRCINFO" "$PREPARED/.SRCINFO"
  sed -i 's/^\tpkgdesc = demo$/\tpkgdesc = changed/' "$PREPARED/.SRCINFO"
  run publish_pkg demo 1.0.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The AUR has 1.0.0 already, so the prepared files must be those of the AUR"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

# Helper: add provides=("demo=${pkgver}") to the AUR copy and the prepared files of demo, and
# commit the AUR copy as the base of the update
# Usage: provides_from_pkgver <provides of the prepared .SRCINFO>
provides_from_pkgver() {
  local work="$TEST_TMPDIR/aur-work-demo"
  # shellcheck disable=SC2016
  sed -i 's/^license=.*/&\nprovides=("demo=${pkgver}")/' "$work/PKGBUILD" "$PREPARED/PKGBUILD"
  sed -i 's/^\tlicense = MIT$/&\n\tprovides = demo=1.0.0/' "$work/.SRCINFO"
  sed -i "s/^\tlicense = MIT\$/&\n\tprovides = $1/" "$PREPARED/.SRCINFO"
  commit_aur_state "provides"
}

@test "publish-pkg: refuses a line that keeps the old version the PKGBUILD derives" {
  setup_publish
  provides_from_pkgver demo=1.0.0
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' line 8 does not follow the version as the 'PKGBUILD' does: provides = demo=1.0.0, expected provides = demo=1.1.0"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$(<"$PREPARED/base")" ]
}

@test "publish-pkg: pushes a line the PKGBUILD holds as text with the old version" {
  setup_publish
  local work="$TEST_TMPDIR/aur-work-demo"
  sed -i "s/^license=.*/&\nconflicts=('demo-legacy<1.0.0')/" "$work/PKGBUILD" "$PREPARED/PKGBUILD"
  sed -i 's/^\tlicense = MIT$/&\n\tconflicts = demo-legacy<1.0.0/' "$work/.SRCINFO" "$PREPARED/.SRCINFO"
  commit_aur_state "conflicts"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  grep -qx $'\tconflicts = demo-legacy<1.0.0' < <(git -C "$AUR_REMOTE" show HEAD:.SRCINFO)
}

@test "publish-pkg: refuses a downgrade, a version jump and a held alert against the AUR" {
  local pkg="$TEST_TMPDIR/packages/demo.yml"
  setup_publish
  # Runs publish-pkg.sh for prepared files of version $1
  publish_version() {
    write_pkgbuild "$PREPARED/PKGBUILD" "$1" 1 "sha256sums=('$H3' '$H4')"
    write_srcinfo "$PREPARED/.SRCINFO" "$1" 1 "$H3" "$H4"
    run publish_pkg demo "$1" "$PREPARED"
  }
  publish_version 0.9.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"demo has 1.0.0 on the AUR, and 0.9.0 is below it"* ]]
  publish_version 2026111600
  [ "$status" -eq 1 ]
  [[ "$output" == *"demo has 1.0.0 on the AUR, and 1.0.0 to 2026111600 is a version jump"* ]]
  yq -i '.alerts = [{"when": "major", "hold": true, "note": "Hand edit"}]' "$pkg"
  publish_version 2.0.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"demo has 1.0.0 on the AUR, and an alert holds 1.0.0 to 2.0.0: Hand edit"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
  yq -i 'del(.alerts) | .allow_downgrade = true' "$pkg"
  publish_version 0.9.0
  [ "$status" -eq 0 ]
  grep -qx $'\tpkgver = 0.9.0' < <(git -C "$AUR_REMOTE" show HEAD:.SRCINFO)
}

@test "publish-pkg: --dry-run pushes nothing" {
  setup_publish
  run publish_pkg demo 1.1.0 "$PREPARED" --dry-run
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.0.0" ]
}

@test "publish-pkg: --dry-run shows the PKGBUILD diff" {
  setup_publish
  run publish_pkg demo 1.1.0 "$PREPARED" --dry-run
  [ "$status" -eq 0 ]
  [[ "$output" == *"[DRY RUN] Would push demo 1.1.0 to AUR"* ]]
  [[ "$output" == *"-pkgver=1.0.0"*"+pkgver=1.1.0"* ]]
  [[ "$output" != *"fatal:"* ]]
}

# === verify-pkg.sh ===

# Helper: a curl that logs its arguments to curl.args and writes "source of <url>" to its -o file;
# while $TEST_TMPDIR/curl.fail exists, it exits 22 as curl -f does on an HTTP error
mock_downloads() {
  cat >"$MOCK_DIR/curl" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$TEST_TMPDIR/curl.args"
[[ -e "$TEST_TMPDIR/curl.fail" ]] && exit 22
out=""
while [[ \$# -gt 1 ]]; do
  [[ "\$1" == "-o" ]] && out="\$2"
  shift
done
echo "source of \$1" >"\$out"
EOF
  chmod +x "$MOCK_DIR/curl"
}

# Helper: the AUR at 1.0.0 with local.patch, and a prepared 1.1.0 in $TEST_TMPDIR/out/demo whose
# checksums SUM_REMOTE and SUM_LOCAL match the sources
# Usage: setup_verify [site that replaces https://example.com]
setup_verify() {
  local site="${1:-https://example.com}"
  create_test_package "demo" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  echo "local patch" >"$TEST_TMPDIR/local.patch"
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" "$H2"
  sed -i "s|https://example.com|$site|" "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/local.patch"
  mock_downloads
  SUM_REMOTE=$(printf 'source of %s\n' "$site/demo-1.1.0.tar.gz" | sha256sum | cut -d' ' -f1)
  SUM_LOCAL=$(sha256sum <"$TEST_TMPDIR/local.patch" | cut -d' ' -f1)
  PREPARED="$TEST_TMPDIR/out/demo"
  mkdir -p "$PREPARED"
  write_pkgbuild "$PREPARED/PKGBUILD" 1.1.0 1 "sha256sums=('$SUM_REMOTE' '$SUM_LOCAL')"
  write_srcinfo "$PREPARED/.SRCINFO" 1.1.0 1 "$SUM_REMOTE" "$SUM_LOCAL"
  sed -i "s|https://example.com|$site|" "$PREPARED/PKGBUILD" "$PREPARED/.SRCINFO"
  echo "$AUR_BASE" >"$PREPARED/base"
}

# Helper: commit the work tree of the AUR repo of demo as its new state and
# prepare the update from that commit
commit_aur_state() {
  local work="$TEST_TMPDIR/aur-work-demo"
  git -C "$work" add -A
  git -C "$work" -c user.name=aur -c user.email=aur@example.invalid \
    -c commit.gpgsign=false commit -qm "$1"
  git -C "$work" push -q "$AUR_REMOTE" master
  git -C "$AUR_REMOTE" rev-parse HEAD >"$PREPARED/base"
}

@test "verify-pkg: clones the AUR repo without a checkout" {
  setup_verify
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  grep -qx -- '-q --origin origin --template= --config core.hooksPath=/dev/null --config hook.post-checkout.enabled=false --config hook.pre-commit.enabled=false --config hook.prepare-commit-msg.enabled=false --config hook.commit-msg.enabled=false --config hook.post-commit.enabled=false --config hook.post-rewrite.enabled=false --config hook.pre-push.enabled=false --config hook.reference-transaction.enabled=false --config hook.post-index-change.enabled=false --config hook.pre-auto-gc.enabled=false --config core.fsmonitor=false --no-checkout' "$TEST_TMPDIR/clone-opts"
}

# Prepared files come from the job that runs upstream code, so verify compares with the AUR pkgver itself
@test "verify-pkg: refuses a downgrade, a version jump and a held alert against the AUR" {
  local pkg="$TEST_TMPDIR/packages/demo.yml"
  setup_verify
  # Runs verify-pkg.sh for prepared files of version $1 with the checksums of its sources
  verify_version() {
    local sum
    sum=$(printf 'source of %s\n' "https://example.com/demo-$1.tar.gz" | sha256sum | cut -d' ' -f1)
    write_pkgbuild "$PREPARED/PKGBUILD" "$1" 1 "sha256sums=('$sum' '$SUM_LOCAL')"
    write_srcinfo "$PREPARED/.SRCINFO" "$1" 1 "$sum" "$SUM_LOCAL"
    run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo "$1" "$PREPARED"
  }
  verify_version 0.9.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"demo has 1.0.0 on the AUR, and 0.9.0 is below it"* ]]
  verify_version 2026111600
  [ "$status" -eq 1 ]
  [[ "$output" == *"demo has 1.0.0 on the AUR, and 1.0.0 to 2026111600 is a version jump"* ]]
  yq -i '.alerts = [{"when": "major", "hold": true, "note": "Hand edit"}]' "$pkg"
  verify_version 2.0.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"demo has 1.0.0 on the AUR, and an alert holds 1.0.0 to 2.0.0: Hand edit"* ]]
  yq -i 'del(.alerts) | .allow_downgrade = true' "$pkg"
  verify_version 0.9.0
  [ "$status" -eq 0 ]
}

@test "verify-pkg: accepts checksums that match the sources" {
  setup_verify
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  grep -qx 'https://aur.archlinux.org/demo.git' "$TEST_TMPDIR/clone-urls"
  grep -q -- '--proto =https --proto-redir =https .* https://example.com/demo-1.1.0.tar.gz$' "$TEST_TMPDIR/curl.args"
}

@test "verify-pkg: downloads nothing when yq fails on pkgver_format" {
  setup_verify
  refuse_yq '.pkgver_format'
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  ! grep -qs 'demo-1.1.0.tar.gz' "$TEST_TMPDIR/curl.args"
}

# check-source.sh prints an empty fingerprint for release assets without a digest
@test "verify-pkg --source: takes an empty fingerprint of the release assets" {
  local c
  c=$(printf 'c%.0s' {1..40})
  setup_verify https://github.com/owner/repo/releases/latest/download
  rm -f "$TEST_TMPDIR/scripts/check-source.sh"
  printf '#!/usr/bin/env bash\nprintf "%%s\\t\\tv1.1.0\\tdemo-1.1.0.tar.gz\\n" %q\n' "$c" >"$TEST_TMPDIR/scripts/check-source.sh"
  chmod +x "$TEST_TMPDIR/scripts/check-source.sh"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED" --source "$c" ""
  [ "$status" -eq 0 ]
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED" --source "$c" "$(printf 'a%.0s' {1..64})"
  [ "$status" -eq 1 ]
}

# The check run records the tag it read, and verify reads the release of that tag
@test "verify-pkg --source-tag: hands the tag to check-source.sh and refuses a tag with a control character" {
  local c
  c=$(printf 'c%.0s' {1..40})
  setup_verify https://github.com/owner/repo/releases/latest/download
  rm -f "$TEST_TMPDIR/scripts/check-source.sh"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >"$0.args"\nprintf "%%s\\t\\t%%s\\t\\n" %q "${3:-none}"\n' "$c" \
    >"$TEST_TMPDIR/scripts/check-source.sh"
  chmod +x "$TEST_TMPDIR/scripts/check-source.sh"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED" --source "$c" "" --source-tag 1.1.0
  [ "$status" -eq 0 ]
  [ "$(<"$TEST_TMPDIR/scripts/check-source.sh.args")" = "demo 1.1.0 1.1.0" ]
  rm -f "$TEST_TMPDIR/scripts/check-source.sh.args"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED" --source "$c" "" --source-tag $'v1.1.0\e'
  [ "$status" -eq 1 ]
  [[ "$output" == *"'--source-tag' needs a tag without control characters"* ]]
  [ ! -e "$TEST_TMPDIR/scripts/check-source.sh.args" ]
  # A tab would split the fields of the answer of check-source.sh
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED" --source "$c" "" --source-tag $'v1.1.0\tx'
  [ "$status" -eq 1 ]
  [ ! -e "$TEST_TMPDIR/scripts/check-source.sh.args" ]
  # check-source.sh looks the tag up from the version when it gets none
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED" --source "$c" "" --source-tag ''
  [ "$status" -eq 1 ]
  [ ! -e "$TEST_TMPDIR/scripts/check-source.sh.args" ]
}

# check-all.sh --verify passes the version of the check run, so a prepared
# update cannot name the version whose sources verify downloads
@test "verify-pkg: refuses prepared files of another version than it is given, before any download" {
  setup_verify
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.2.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' has pkgver=1.1.0, expected 1.2.0"* ]]
  [ ! -e "$TEST_TMPDIR/curl.args" ]
}

@test "verify-pkg: refuses an empty --asset and an unknown option" {
  setup_verify
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED" --asset ""
  [ "$status" -eq 1 ]
  [[ "$output" == *"'--asset' needs a value"* ]]
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED" --dry-run
  [ "$status" -eq 1 ]
  [[ "$output" == *"Unknown option: --dry-run"* ]]
  [ ! -e "$TEST_TMPDIR/clone-urls" ]
}

@test "verify-pkg: refuses a version that pkgver cannot hold, before the clone" {
  setup_verify
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo '1.1.0;x' "$PREPARED"
  [ "$status" -eq 1 ]
  [ ! -e "$TEST_TMPDIR/clone-urls" ]
}

# The AUR copy picks the URL, so curl stops a download past 2 GiB and an
# attempt that stays below 100 KiB/s for 60 s
@test "verify-pkg: bounds the size and the speed of a download" {
  setup_verify
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  grep -q -- " --max-filesize $((2 * 1024 * 1024 * 1024)) --speed-limit 102400 --speed-time 60 -o " "$TEST_TMPDIR/curl.args"
}

# The stall limit of curl starts after the TLS handshake
@test "verify-pkg: ends a download from a host that takes the connection and is silent" {
  setup_verify
  start_silent_server
  # The limits of 60 seconds and the retries 3 seconds apart are 1 second and one retry after 1 second here
  cat >"$MOCK_DIR/curl" <<EOF
#!/usr/bin/env bash
: >"$TEST_TMPDIR/curl.ran"
set -- "\${@/#60/1}"
exec /usr/bin/curl "\${@/#3/1}" --connect-to "::127.0.0.1:$SILENT_PORT"
EOF
  run timeout 15 "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  kill "$SILENT_PID"
  [ -e "$TEST_TMPDIR/curl.ran" ]
  [ "$status" -eq 1 ]
  [[ "$output" == *"Could not download https://example.com/demo-1.1.0.tar.gz"* ]]
}

# Sparse files stand for the downloads of the package before this one
@test "_source_file: gives a download what the budget of the package leaves" {
  local downloads="$TEST_TMPDIR/downloads" left
  mock_downloads
  mkdir -p "$downloads" "$TEST_TMPDIR/aur"
  truncate -s $((SOURCES_MAX - 100 * 1024 * 1024)) "$downloads/earlier"
  left=$((SOURCES_MAX - $(du -sb "$downloads" | cut -f1)))
  run _source_file https://example.com/demo-1.1.0.tar.gz "$TEST_TMPDIR/aur" "$downloads"
  [ "$status" -eq 0 ]
  grep -q -- " --max-filesize $left " "$TEST_TMPDIR/curl.args"
}

@test "_source_file: downloads nothing once the budget of the package is gone" {
  local downloads="$TEST_TMPDIR/downloads"
  mock_downloads
  mkdir -p "$downloads" "$TEST_TMPDIR/aur"
  truncate -s "$SOURCES_MAX" "$downloads/earlier"
  run _source_file https://example.com/demo-1.1.0.tar.gz "$TEST_TMPDIR/aur" "$downloads"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The downloads of the package reach the budget of 4 GiB"* ]]
  [ ! -e "$TEST_TMPDIR/curl.args" ]
}

# curl exits 63 past --max-filesize
@test "_source_file: names the budget when curl stops at what it leaves" {
  local downloads="$TEST_TMPDIR/downloads"
  mkdir -p "$downloads" "$TEST_TMPDIR/aur"
  truncate -s $((SOURCES_MAX - 100 * 1024 * 1024)) "$downloads/earlier"
  printf '#!/usr/bin/env bash\nexit 63\n' >"$MOCK_DIR/curl"
  chmod +x "$MOCK_DIR/curl"
  run _source_file https://example.com/demo-1.1.0.tar.gz "$TEST_TMPDIR/aur" "$downloads"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The downloads of the package pass the budget of 4 GiB at https://example.com/demo-1.1.0.tar.gz"* ]]
}

@test "_source_file: names the limit of one source when curl stops at it" {
  mkdir -p "$TEST_TMPDIR/downloads" "$TEST_TMPDIR/aur"
  printf '#!/usr/bin/env bash\nexit 63\n' >"$MOCK_DIR/curl"
  chmod +x "$MOCK_DIR/curl"
  run _source_file https://example.com/big-1.0.AppImage "$TEST_TMPDIR/aur" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The download of https://example.com/big-1.0.AppImage passes the limit of 2 GiB of one source"* ]]
}

# Over http or ftp, the checksum is whatever the network path serves, in
# prepare as in verify
@test "verify-pkg: refuses a checksum of a download over http" {
  setup_verify "http://example.com"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Cannot check the checksum of http://example.com/demo-1.1.0.tar.gz: only local files, https downloads and git sources over https are checked"* ]]
  [ ! -e "$TEST_TMPDIR/curl.args" ]
}

# Versions pushed by hand reach the AUR without verify, so verify checks the checksums of the AUR
@test "verify-pkg: checks the checksums of the AUR when the prepared files are those of the AUR at its version" {
  setup_verify
  local work="$TEST_TMPDIR/aur-work-demo" sum
  sum=$(printf 'source of %s\n' "https://example.com/demo-1.0.0.tar.gz" | sha256sum | cut -d' ' -f1)
  write_pkgbuild "$work/PKGBUILD" '"1.0.0"' 2 "sha256sums=('$sum' '$SUM_LOCAL')"
  write_srcinfo "$work/.SRCINFO" 1.0.0 2 "$sum" "$SUM_LOCAL"
  commit_aur_state "quote pkgver"
  cp "$work/PKGBUILD" "$work/.SRCINFO" "$PREPARED/"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.0.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [[ "$output" == *"The prepared files of demo are those of the AUR, and their checksums match the sources"* ]]
  grep -q ' https://example.com/demo-1.0.0.tar.gz$' "$TEST_TMPDIR/curl.args"
  # Pushes by hand can keep the checksums of the version before
  write_pkgbuild "$work/PKGBUILD" '"1.0.0"' 2 "sha256sums=('$H1' '$SUM_LOCAL')"
  write_srcinfo "$work/.SRCINFO" 1.0.0 2 "$H1" "$SUM_LOCAL"
  commit_aur_state "old checksums"
  cp "$work/PKGBUILD" "$work/.SRCINFO" "$PREPARED/"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.0.0 "$PREPARED"
  [ "$status" -eq 4 ]
  [[ "$output" == *"sha256sums of https://example.com/demo-1.0.0.tar.gz is $H1, the source has $sum"* ]]
  [[ "$output" == *"The AUR has demo 1.0.0 already, and the check of its checksums against its sources failed"* ]]
  # The head of the AUR that verify compares goes into the issue of the moved source
  [ "$(cat "$PREPARED/moved")" = "2"$'\t'"sha256sums"$'\t'"https://example.com/demo-1.0.0.tar.gz"$'\t'"$H1"$'\t'"$sum"$'\t'"$(cat "$PREPARED/base")" ]
  # The line above names the cause, which need not be a checksum that does not match
  rm "$PREPARED/moved"
  touch "$TEST_TMPDIR/curl.fail"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.0.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Could not download https://example.com/demo-1.0.0.tar.gz"* ]]
  [[ "$output" == *"The AUR has demo 1.0.0 already, and the check of its checksums against its sources failed"* ]]
  [[ "$output" != *"do not match"* ]]
  [ ! -e "$PREPARED/moved" ]
}

# A check of the sources of current publishes nothing, so it takes the files of the AUR alone
@test "verify-pkg --sources: refuses prepared files other than those of the AUR" {
  setup_verify
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED" --sources
  [ "$status" -eq 1 ]
  [[ "$output" == *"The prepared files of demo are not those of the AUR, and '--sources' checks the files of the AUR alone"* ]]
  [ ! -e "$TEST_TMPDIR/curl.args" ]
}

@test "verify-pkg: fails when the AUR .SRCINFO holds another pkgver than its PKGBUILD" {
  setup_verify
  local work="$TEST_TMPDIR/aur-work-demo"
  sed -i 's/^pkgver=.*/pkgver=1.1.0/' "$work/PKGBUILD"
  commit_aur_state "pkgver by hand"
  cp "$work/PKGBUILD" "$work/.SRCINFO" "$PREPARED/"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The AUR 'PKGBUILD' has 1.1.0-2 and its '.SRCINFO' 1.0.0-2, which the AUR shows"* ]]
  [ ! -e "$TEST_TMPDIR/curl.args" ]
}

# update-pkg.sh hands over the files of the AUR only for the version the
# AUR has, so any other version is a prepare run that broke
@test "verify-pkg: refuses the files of the AUR for a version the AUR does not have" {
  setup_verify
  cp "$OLD" "$TEST_TMPDIR/old.SRCINFO" "$PREPARED/"
  mv "$PREPARED/old.SRCINFO" "$PREPARED/.SRCINFO"
  cp "$OLD" "$PREPARED/PKGBUILD"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The prepared files are those of the AUR, which has 1.0.0, not 1.1.0"* ]]
  [ ! -e "$TEST_TMPDIR/curl.args" ]
}

# Sources that changed under the same URL would pass verify with their new
# checksum, while update-pkg.sh hands over the AUR files at that version
@test "verify-pkg: takes only the files of the AUR at the version the AUR has" {
  setup_verify
  local sum
  sum=$(printf 'source of %s\n' "https://example.com/demo-1.0.0.tar.gz" | sha256sum | cut -d' ' -f1)
  write_pkgbuild "$PREPARED/PKGBUILD" 1.0.0 2 "sha256sums=('$sum' '$SUM_LOCAL')"
  write_srcinfo "$PREPARED/.SRCINFO" 1.0.0 2 "$sum" "$SUM_LOCAL"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.0.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The AUR has 1.0.0 already, so the prepared files must be those of the AUR"* ]]
  [ ! -e "$TEST_TMPDIR/curl.args" ]
}

@test "verify-pkg: checks a prepared .SRCINFO beside the PKGBUILD of the AUR" {
  setup_verify
  cp "$OLD" "$PREPARED/PKGBUILD"
  cp "$TEST_TMPDIR/old.SRCINFO" "$PREPARED/.SRCINFO"
  sed -i 's/^\tpkgdesc = demo$/\tpkgdesc = changed/' "$PREPARED/.SRCINFO"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.0.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The AUR has 1.0.0 already, so the prepared files must be those of the AUR"* ]]
}

@test "verify-pkg: refuses a line that keeps the old version the PKGBUILD derives" {
  setup_verify
  provides_from_pkgver demo=1.0.0
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' line 8 does not follow the version as the 'PKGBUILD' does"* ]]
  [ ! -e "$TEST_TMPDIR/curl.args" ]
}

# makepkg runs curl with -b "", so a cookie set on a redirect goes with the
# next request
@test "verify-pkg: downloads with the cookie engine on, as makepkg does" {
  setup_verify
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  grep -qF -- ' -b  --retry 3 ' "$TEST_TMPDIR/curl.args"
}

@test "verify-pkg: refuses a checksum that does not match the download" {
  setup_verify
  write_pkgbuild "$PREPARED/PKGBUILD" 1.1.0 1 "sha256sums=('$H3' '$SUM_LOCAL')"
  write_srcinfo "$PREPARED/.SRCINFO" 1.1.0 1 "$H3" "$SUM_LOCAL"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"demo-1.1.0.tar.gz"* ]]
}

@test "verify-pkg: refuses a wrong checksum of a local source" {
  setup_verify
  write_pkgbuild "$PREPARED/PKGBUILD" 1.1.0 1 "sha256sums=('$SUM_REMOTE' '$H4')"
  write_srcinfo "$PREPARED/.SRCINFO" 1.1.0 1 "$SUM_REMOTE" "$H4"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"local.patch"* ]]
}

@test "verify-pkg: refuses PKGBUILD checksums that differ from the .SRCINFO" {
  setup_verify
  write_pkgbuild "$PREPARED/PKGBUILD" 1.1.0 1 "sha256sums=('$H3' '$H4')"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"differ in sha256sums"* ]]
}

@test "verify-pkg: refuses a source it cannot download" {
  setup_verify
  touch "$TEST_TMPDIR/curl.fail"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Could not download"* ]]
}

@test "verify-pkg: refuses a local source that is a symlink in the AUR repo" {
  setup_verify
  ln -sf /etc/hostname "$TEST_TMPDIR/aur-work-demo/local.patch"
  commit_aur_state "local.patch as a symlink"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Source local.patch is a symlink or not a regular file in the AUR repo"* ]]
}

# Names with a slash and dot names would put the file of the checksum outside the downloads
@test "_source_file: refuses a name with a slash and the names . and .." {
  local entry
  mock_downloads
  mkdir "$TEST_TMPDIR/aur" "$TEST_TMPDIR/downloads"
  for entry in "a/b::https://example.com/x.tar.gz" ".::https://example.com/x.tar.gz" \
    "..::https://example.com/x.tar.gz" "https://example.com/x/.."; do
    run _source_file "$entry" "$TEST_TMPDIR/aur" "$TEST_TMPDIR/downloads"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Cannot check the checksum of $entry: only local files, https downloads and git sources over https are checked"* ]]
  done
  [ ! -e "$TEST_TMPDIR/curl.args" ]
}

# aur_export writes a symlink as one to /nonexistent; this one leads to a
# regular file
@test "_source_file: refuses a local source that links to a regular file" {
  mkdir "$TEST_TMPDIR/aur" "$TEST_TMPDIR/downloads"
  echo "patch" >"$TEST_TMPDIR/real.patch"
  ln -s "$TEST_TMPDIR/real.patch" "$TEST_TMPDIR/aur/local.patch"
  run _source_file local.patch "$TEST_TMPDIR/aur" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Source local.patch is a symlink or not a regular file in the AUR repo"* ]]
}

# makepkg takes a file of the AUR repo with the name of a remote source and downloads nothing
@test "_source_file: takes an AUR file of a remote source only when it equals the download" {
  local url=https://example.com/demo-1.1.0.tar.gz
  mock_downloads
  mkdir "$TEST_TMPDIR/aur" "$TEST_TMPDIR/downloads"
  echo "source of $url" >"$TEST_TMPDIR/aur/demo-1.1.0.tar.gz"
  run _source_file "$url" "$TEST_TMPDIR/aur" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 0 ]
  [ "$output" = "$TEST_TMPDIR/aur/demo-1.1.0.tar.gz" ]
  [ "$(wc -l <"$TEST_TMPDIR/curl.args")" -eq 1 ]
  echo "planted" >"$TEST_TMPDIR/aur/demo-1.1.0.tar.gz"
  run _source_file "$url" "$TEST_TMPDIR/aur" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 1 ]
  [[ "$output" == *"demo-1.1.0.tar.gz"* ]]
}

@test "_source_sum: fails when the checksum command fails" {
  mkdir "$TEST_TMPDIR/aur" "$TEST_TMPDIR/downloads"
  echo patch >"$TEST_TMPDIR/aur/local.patch"
  run _source_sum local.patch sha256 "$TEST_TMPDIR/aur" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^[0-9a-f]{64}$ ]]
  refuse_cmd sha256sum local.patch
  run _source_sum local.patch sha256 "$TEST_TMPDIR/aur" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 1 ]
}

@test "verify-pkg: refuses a checksum of a source it does not download" {
  setup_verify "file:///etc"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Cannot check the checksum of file:"* ]]
  [ ! -e "$TEST_TMPDIR/curl.args" ]
}

@test "verify-pkg: skips a source with SKIP" {
  setup_verify
  local work="$TEST_TMPDIR/aur-work-demo"
  write_pkgbuild "$work/PKGBUILD" 1.0.0 2 "sha256sums=('SKIP' '$H2')"
  write_srcinfo "$work/.SRCINFO" 1.0.0 2 SKIP "$H2"
  commit_aur_state "skip"
  write_pkgbuild "$PREPARED/PKGBUILD" 1.1.0 1 "sha256sums=('SKIP' '$SUM_LOCAL')"
  write_srcinfo "$PREPARED/.SRCINFO" 1.1.0 1 SKIP "$SUM_LOCAL"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/curl.args" ]
}

@test "verify-pkg: finds a local source by the name before ::" {
  setup_verify
  local work="$TEST_TMPDIR/aur-work-demo"
  sed -i 's/"local.patch"/"local.patch::upstream.patch"/' "$work/PKGBUILD" "$PREPARED/PKGBUILD"
  sed -i 's/= local.patch$/= local.patch::upstream.patch/' "$work/.SRCINFO" "$PREPARED/.SRCINFO"
  commit_aur_state "renamed source"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
}

@test "verify-pkg: refuses a local source missing from the AUR repo" {
  setup_verify
  git -C "$TEST_TMPDIR/aur-work-demo" rm -q local.patch
  commit_aur_state "no patch"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Local source local.patch is missing"* ]]
}

@test "verify-pkg: refuses a checksum of a source from Launchpad" {
  setup_verify
  local work="$TEST_TMPDIR/aur-work-demo"
  sed -i 's/"local.patch"/"lp:demo"/' "$work/PKGBUILD" "$PREPARED/PKGBUILD"
  sed -i 's/= local.patch$/= lp:demo/' "$work/.SRCINFO" "$PREPARED/.SRCINFO"
  commit_aur_state "bzr source"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Cannot check the checksum of lp:demo"* ]]
}

# makepkg builds from the file next to the PKGBUILD, and its checksum is the one prepare wrote
@test "verify-pkg: refuses a file next to the PKGBUILD that differs from the download of the same name" {
  setup_verify
  echo "committed archive" >"$TEST_TMPDIR/aur-work-demo/demo-1.1.0.tar.gz"
  commit_aur_state "archive in the repo"
  local sum
  sum=$(sha256sum <"$TEST_TMPDIR/aur-work-demo/demo-1.1.0.tar.gz" | cut -d' ' -f1)
  write_pkgbuild "$PREPARED/PKGBUILD" 1.1.0 1 "sha256sums=('$sum' '$SUM_LOCAL')"
  write_srcinfo "$PREPARED/.SRCINFO" 1.1.0 1 "$sum" "$SUM_LOCAL"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [ -s "$TEST_TMPDIR/curl.args" ]
}

# Helper: commit everything in a repo at a fixed date and tag the commit
# Usage: tag_upstream <repo> <tag> <date>
tag_upstream() {
  git -C "$1" add .
  GIT_AUTHOR_DATE="$3" GIT_COMMITTER_DATE="$3" git -C "$1" \
    -c user.name=up -c user.email=up@example.invalid -c commit.gpgsign=false \
    commit -qm "$2"
  git -C "$1" -c tag.gpgSign=false tag "$2"
}

# Helper: the upstream repo of demo; fixed tag dates keep GIT_SUM, makepkg -g of v1.1.0, fixed.
# git archive leaves out ignored.txt by .gitattributes, and makepkg turns attributes off.
make_upstream() {
  local work="$TEST_TMPDIR/upstream-work"
  git init -q -b main "$work"
  printf 'demo\n' >"$work/README"
  printf 'kept by makepkg\n' >"$work/ignored.txt"
  printf 'ignored.txt export-ignore\n' >"$work/.gitattributes"
  tag_upstream "$work" v1.0.0 2026-01-01T00:00:00Z
  printf '1.1.0\n' >"$work/VERSION"
  tag_upstream "$work" v1.1.0 2026-01-02T00:00:00Z
  git clone -q --bare "$work" "$TEST_TMPDIR/upstream.git"
  GIT_SUM=3c22f642ed922d2407075abedb6b06a9e1a4d0813d9bfaff6c0acfc30a419e32
  GIT_COMMIT=25463c6b9d6d29b0aafce9086418e06b77292dff
}

# Helper: put <source> in place of the remote archive of setup_verify in the AUR repo and the
# prepared files, and commit the AUR repo; VER in <source> stands for the version
use_source() {
  local work="$TEST_TMPDIR/aur-work-demo" pkgver='${pkgver}'
  sed -i "s|https://example.com/demo-[^\"]*\.tar\.gz|${1//VER/$pkgver}|" "$work/PKGBUILD" "$PREPARED/PKGBUILD"
  sed -i "s|= https://example.com/demo-1.0.0.tar.gz\$|= ${1//VER/1.0.0}|" "$work/.SRCINFO"
  sed -i "s|= https://example.com/demo-1.1.0.tar.gz\$|= ${1//VER/1.1.0}|" "$PREPARED/.SRCINFO"
  commit_aur_state "source $1"
}

@test "verify-pkg: checks a git source at a tag as makepkg does" {
  setup_verify
  make_upstream
  use_source "demo::git+https://example.com/demo.git#tag=vVER"
  sed -i "s/$SUM_REMOTE/$GIT_SUM/" "$PREPARED/PKGBUILD" "$PREPARED/.SRCINFO"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  grep -qx 'https://example.com/demo.git' "$TEST_TMPDIR/git-clone-urls"
  # git follows a redirect only to a protocol it allows
  [ "$(cat "$TEST_TMPDIR/git-allow")" = "https" ]
  # The tag alone, without the history of the repository
  grep -q -- ' fetch -q --depth 1 --no-tags https://example.com/demo.git refs/tags/v1.1.0:refs/tags/v1.1.0$' "$TEST_TMPDIR/git-fetch-args"
}

# makepkg archives a git source with GIT_CONFIG_GLOBAL=/dev/null and its own system config
@test "verify-pkg: checks a git source at a tag without the git config of the user" {
  setup_verify
  make_upstream
  use_source "demo::git+https://example.com/demo.git#tag=vVER"
  sed -i "s/$SUM_REMOTE/$GIT_SUM/" "$PREPARED/PKGBUILD" "$PREPARED/.SRCINFO"
  git config --file "$GIT_CONFIG_GLOBAL" tar.umask 0077
  printf '[tar]\n\tumask = 0077\n' >"$TEST_TMPDIR/system-gitconfig"
  GIT_CONFIG_SYSTEM="$TEST_TMPDIR/system-gitconfig" run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
}

@test "verify-pkg: checks a git source at a commit as makepkg does" {
  setup_verify
  make_upstream
  use_source "git+https://example.com/demo.git#commit=$GIT_COMMIT"
  sed -i "s/$SUM_REMOTE/$GIT_SUM/" "$PREPARED/PKGBUILD" "$PREPARED/.SRCINFO"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  grep -q -- " fetch -q --depth 1 --no-tags https://example.com/demo.git $GIT_COMMIT\$" "$TEST_TMPDIR/git-fetch-args"
}

# Servers of protocol v0 refuse a shallow fetch of a commit that no ref names, and makepkg clones every ref
@test "verify-pkg: checks a git source at a commit that no ref names on a server of protocol v0" {
  local work="$TEST_TMPDIR/upstream-work"
  setup_verify
  make_upstream
  git -C "$work" tag -d v1.1.0 >/dev/null
  printf 'later\n' >"$work/LATER"
  tag_upstream "$work" later 2026-01-03T00:00:00Z
  git -C "$work" tag -d later >/dev/null
  rm -rf "$TEST_TMPDIR/upstream.git"
  git clone -q --bare "$work" "$TEST_TMPDIR/upstream.git"
  use_source "git+https://example.com/demo.git#commit=$GIT_COMMIT"
  sed -i "s/$SUM_REMOTE/$GIT_SUM/" "$PREPARED/PKGBUILD" "$PREPARED/.SRCINFO"
  mv "$MOCK_DIR/git" "$MOCK_DIR/git-v2"
  printf '#!/usr/bin/env bash\nGIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=protocol.version GIT_CONFIG_VALUE_0=0 exec "%s/git-v2" "$@"\n' \
    "$MOCK_DIR" >"$MOCK_DIR/git"
  chmod +x "$MOCK_DIR/git"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  grep -q -- " fetch -q --depth 1 --no-tags https://example.com/demo.git $GIT_COMMIT\$" "$TEST_TMPDIR/git-fetch-args"
}

# makepkg finds a short id in its full clone, and git fetch takes a full one only
@test "verify-pkg: names the cause for a git source at a short commit id" {
  setup_verify
  make_upstream
  use_source "git+https://example.com/demo.git#commit=${GIT_COMMIT:0:12}"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"#commit=${GIT_COMMIT:0:12}: git fetches a commit by its full id only"* ]]
  [ ! -e "$TEST_TMPDIR/git-fetch-args" ]
}

# Under en_US.UTF-8 the range [0-9a-fA-F] of bash takes letters such as à
@test "verify-pkg: refuses a commit id outside ASCII under any locale" {
  grep -qix 'en_US.utf8' < <(locale -a) || locale_needed "no en_US.UTF-8 locale"
  setup_verify
  make_upstream
  use_source "git+https://example.com/demo.git#commit=à$(printf 'a%.0s' {1..39})"
  LC_ALL=en_US.UTF-8 run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"git fetches a commit by its full id only"* ]]
  [ ! -e "$TEST_TMPDIR/git-fetch-args" ]
}

# The checks before it read the prepared files in the C locale, where U+2003 is no space
@test "verify-pkg: reads the prepared .SRCINFO in the C locale" {
  setup_verify
  printf '\t\xe2\x80\x83source = https://example.com/other.tar.gz\n' |
    tee -a "$TEST_TMPDIR/aur-work-demo/.SRCINFO" >>"$PREPARED/.SRCINFO"
  commit_aur_state "a line that starts with U+2003"
  LANG=C.UTF-8 run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
}

@test "verify-pkg: refuses a wrong checksum of a git source" {
  setup_verify
  make_upstream
  use_source "demo::git+https://example.com/demo.git#tag=vVER"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"demo.git#tag=v1.1.0"* ]]
}

# Helper: point the tag v1.1.0 of make_upstream at the tag object of v1.0.9 on the same commit
forge_upstream_tag() {
  local up="$TEST_TMPDIR/upstream.git"
  git -C "$up" -c user.name=up -c user.email=up@example.invalid -c tag.gpgSign=false \
    tag -a -m other v1.0.9 "$GIT_COMMIT"
  git -C "$up" update-ref refs/tags/v1.1.0 "$(git -C "$up" rev-parse v1.0.9)"
}

# Helper: use_source with SKIP as the checksum of the source in the AUR repo and the prepared files
use_skip_source() {
  local work="$TEST_TMPDIR/aur-work-demo"
  sed -i "s/$H1/SKIP/" "$work/PKGBUILD" "$work/.SRCINFO"
  sed -i "s/$SUM_REMOTE/SKIP/" "$PREPARED/PKGBUILD" "$PREPARED/.SRCINFO"
  use_source "$1"
}

# makepkg stops the build at such a tag, whose archive has the checksum of its commit
@test "verify-pkg: refuses a git source whose tag object names another tag" {
  setup_verify
  make_upstream
  forge_upstream_tag
  use_source "demo::git+https://example.com/demo.git#tag=vVER"
  sed -i "s/$SUM_REMOTE/$GIT_SUM/" "$PREPARED/PKGBUILD" "$PREPARED/.SRCINFO"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The tag v1.1.0 of https://example.com/demo.git holds the tag v1.0.9"* ]]
}

@test "verify-pkg: refuses a SKIP git source whose tag object names another tag" {
  setup_verify
  make_upstream
  forge_upstream_tag
  use_skip_source "demo::git+https://example.com/demo.git#tag=vVER"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The tag v1.1.0 of https://example.com/demo.git holds the tag v1.0.9"* ]]
}

@test "verify-pkg: fetches the tag of a SKIP git source once and names it as the download" {
  setup_verify
  make_upstream
  local work="$TEST_TMPDIR/aur-work-demo" file
  # Each file gets a second checksum array of SKIP entries
  for file in "$work" "$PREPARED"; do
    sed -i "s/^sha256sums=/b2sums=('SKIP' 'SKIP')\n&/" "$file/PKGBUILD"
    sed -i "0,/^\tsha256sums = /s//\tb2sums = SKIP\n\tb2sums = SKIP\n&/" "$file/.SRCINFO"
  done
  use_skip_source "demo::git+https://example.com/demo.git#tag=vVER"
  AURTOMATOR_DOWNLOAD_NOTE="$TEST_TMPDIR/note" run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$TEST_TMPDIR/git-fetch-args")" -eq 1 ]
  [ "$(cat "$TEST_TMPDIR/note")" = "git+https://example.com/demo.git#tag=v1.1.0" ]
}

@test "verify-pkg: fetches a git source with a checksum and a SKIP once" {
  setup_verify
  make_upstream
  local work="$TEST_TMPDIR/aur-work-demo" dir
  for dir in "$work" "$PREPARED"; do
    sed -i "s/^sha256sums=/b2sums=('SKIP' 'SKIP')\n&/" "$dir/PKGBUILD"
    sed -i "0,/^\tsha256sums = /s//\tb2sums = SKIP\n\tb2sums = SKIP\n&/" "$dir/.SRCINFO"
  done
  use_source "demo::git+https://example.com/demo.git#tag=vVER"
  sed -i "s/$SUM_REMOTE/$GIT_SUM/" "$PREPARED/PKGBUILD" "$PREPARED/.SRCINFO"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$TEST_TMPDIR/git-fetch-args")" -eq 1 ]
}

@test "verify-pkg: refuses a SKIP git source at a tag over http" {
  setup_verify
  use_skip_source "demo::git+http://example.com/demo.git#tag=vVER"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"demo::git+http://example.com/demo.git#tag=v1.1.0: aurtomator fetches git tags over https alone, so use an https URL"* ]]
  [ ! -e "$TEST_TMPDIR/git-fetches" ]
}

@test "verify-pkg: refuses a git source it cannot fetch" {
  setup_verify
  # No make_upstream, so the fetch finds no repository
  use_source "demo::git+https://example.com/demo.git#tag=vVER"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Could not fetch tag=v1.1.0 of https://example.com/demo.git"* ]]
}

@test "_git_source_sum: fetches nothing once the budget of the package is gone" {
  setup_verify
  make_upstream
  mkdir "$TEST_TMPDIR/downloads"
  truncate -s "$SOURCES_MAX" "$TEST_TMPDIR/downloads/earlier"
  run _git_source_sum "demo::git+https://example.com/demo.git#tag=v1.1.0" sha256 "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The downloads of the package reach the budget of 4 GiB"* ]]
  [ ! -e "$TEST_TMPDIR/git-fetch-args" ]
}

# git counts no bytes before it fetches, so the size is checked after. The
# shell hashed /usr/bin/git before make_aur_remote wrote the git on PATH.
@test "_git_source_sum: refuses a fetch that passes the budget of the package" {
  setup_verify
  make_upstream
  mkdir "$TEST_TMPDIR/downloads"
  truncate -s $((SOURCES_MAX - 1024)) "$TEST_TMPDIR/downloads/earlier"
  hash -r
  run _git_source_sum "demo::git+https://example.com/demo.git#tag=v1.1.0" sha256 "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The fetch of tag=v1.1.0 of https://example.com/demo.git passes the budget of 4 GiB of the package"* ]]
  [ -e "$TEST_TMPDIR/git-fetch-args" ]
}

# Below the budget, the limit of one source bounds the fetch
@test "_git_source_sum: names the limit of one source for a fetch that passes it" {
  setup_verify
  make_upstream
  head -c 300000 /dev/urandom >"$TEST_TMPDIR/upstream-work/blob"
  tag_upstream "$TEST_TMPDIR/upstream-work" v1.2.0 2026-01-03T00:00:00Z
  git -C "$TEST_TMPDIR/upstream-work" push -q "$TEST_TMPDIR/upstream.git" refs/tags/v1.2.0
  mkdir "$TEST_TMPDIR/downloads"
  hash -r
  SOURCE_FILE_MAX=$((100 * 1024)) run _git_source_sum "demo::git+https://example.com/demo.git#tag=v1.2.0" sha256 \
    "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The fetch of tag=v1.2.0 of https://example.com/demo.git passes the limit of 2 GiB of one source"* ]]
  [[ "$output" != *"budget"* ]]
}

# The fetch of every ref works, and no ref holds the commit
@test "_git_source_sum: fails the fetch of a commit that no ref of the repository holds" {
  local id
  setup_verify
  make_upstream
  id=$(printf 'a%.0s' {1..40})
  mkdir "$TEST_TMPDIR/downloads"
  hash -r
  run _git_source_sum "demo::git+https://example.com/demo.git#commit=$id" sha256 "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Could not fetch commit=$id of https://example.com/demo.git"* ]]
  grep -q -- ' fetch -q --no-tags https://example.com/demo.git +refs/\*:refs/\*$' "$TEST_TMPDIR/git-fetch-args"
}

# Dumb http writes a file per object, which takes a block of the disk, and ulimit -f caps each file; the
# git here refuses the shallow fetch and writes 500 objects of one byte in the fetch of every ref
@test "_git_source_sum: stops the fetch of every ref when the repository passes the limit of one source" {
  setup_verify
  make_upstream
  mv "$MOCK_DIR/git" "$MOCK_DIR/git-verify"
  cat >"$MOCK_DIR/git" <<EOF
#!/usr/bin/env bash
if [[ " \$* " == *" fetch "* ]]; then
  [[ " \$* " != *" --depth "* ]] || exit 128
  for arg; do
    [[ "\${prev:-}" != -C ]] || dir=\$arg
    prev=\$arg
  done
  for i in {1..500}; do
    printf x >"\$dir/objects/flood-\$i"
    sleep 0.01
  done
  : >"$TEST_TMPDIR/flood-done"
  exit 1
fi
exec "$MOCK_DIR/git-verify" "\$@"
EOF
  chmod +x "$MOCK_DIR/git"
  mkdir "$TEST_TMPDIR/downloads"
  hash -r
  SOURCE_FILE_MAX=65536 run _git_source_sum "demo::git+https://example.com/demo.git#tag=v1.1.0" sha256 \
    "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The fetch of tag=v1.1.0 of https://example.com/demo.git passes the limit of 2 GiB of one source"* ]]
  [ ! -e "$TEST_TMPDIR/flood-done" ]
}

# check-all ends a package under timeout, which signals its own process group alone; Ctrl+C sends
# INT and a closed terminal HUP
@test "git_fetch_capped: ends the fetch with the shell that a timeout ends" {
  local i sig rc
  mkdir "$TEST_TMPDIR/repo"
  printf '#!/usr/bin/env bash\necho $$ >%q\nexec sleep 60\n' "$TEST_TMPDIR/fetch.child" >"$TEST_TMPDIR/fetch"
  chmod +x "$TEST_TMPDIR/fetch"
  for sig in TERM INT HUP; do
    rc=0
    rm -f "$TEST_TMPDIR/fetch.child"
    # A file takes the output, since a pipe stays open while the fetch runs
    timeout -s "$sig" 3 bash -c 'source "$1/scripts/lib.sh" && git_fetch_capped "$2" 1000000000 "$3"' _ \
      "$TEST_TMPDIR" "$TEST_TMPDIR/repo" "$TEST_TMPDIR/fetch" >"$TEST_TMPDIR/fetch.out" 2>&1 || rc=$?
    [ "$rc" -eq 124 ]
    [ -s "$TEST_TMPDIR/fetch.child" ]
    for i in {1..20}; do
      ! child_ended fetch || break
      sleep 0.1
    done
    child_ended fetch
  done
}

# The pack goes into one file under a size limit of the budget left, and a stall ends
# the fetch as it ends a download
@test "_git_source_sum: stops a fetch at the budget left" {
  setup_verify
  make_upstream
  head -c 300000 /dev/urandom >"$TEST_TMPDIR/upstream-work/blob"
  tag_upstream "$TEST_TMPDIR/upstream-work" v1.2.0 2026-01-03T00:00:00Z
  git -C "$TEST_TMPDIR/upstream-work" push -q "$TEST_TMPDIR/upstream.git" refs/tags/v1.2.0
  mkdir "$TEST_TMPDIR/downloads"
  truncate -s $((SOURCES_MAX - 100 * 1024)) "$TEST_TMPDIR/downloads/earlier"
  hash -r
  export GIT_HTTP_LOW_SPEED_LIMIT=0 GIT_HTTP_LOW_SPEED_TIME=0
  run _git_source_sum "demo::git+https://example.com/demo.git#tag=v1.2.0" sha256 "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The fetch of tag=v1.2.0 of https://example.com/demo.git passes the budget of 4 GiB of the package"* ]]
  grep -q -- '-c fetch.unpackLimit=1 -C ' "$TEST_TMPDIR/git-fetch-args"
  [ "$(cat "$TEST_TMPDIR/git-fetch-stall")" = "102400 60" ]
  (($(cat "$TEST_TMPDIR/git-fetch-ulimit") <= 100))
  # SIGXFSZ would end git with a core dump
  [ "$(cat "$TEST_TMPDIR/git-fetch-traps")" = "trap -- '' SIGXFSZ" ]
}

# Packs of a few bytes can hold a large file, and git archive reads all of it
@test "_git_source_sum: refuses a tree whose files pass the budget left" {
  setup_verify
  make_upstream
  head -c 2097152 /dev/zero >"$TEST_TMPDIR/upstream-work/zeros"
  tag_upstream "$TEST_TMPDIR/upstream-work" v1.2.0 2026-01-03T00:00:00Z
  git -C "$TEST_TMPDIR/upstream-work" push -q "$TEST_TMPDIR/upstream.git" refs/tags/v1.2.0
  mkdir "$TEST_TMPDIR/downloads"
  truncate -s $((SOURCES_MAX - 1024 * 1024)) "$TEST_TMPDIR/downloads/earlier"
  hash -r
  run _git_source_sum "demo::git+https://example.com/demo.git#tag=v1.2.0" sha256 "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The files of tag=v1.2.0 of https://example.com/demo.git pass the budget of 4 GiB of the package"* ]]
  # git streams a file above the threshold in place of holding it in memory
  grep -q -- '-c core.bigFileThreshold=16m -c fetch.unpackLimit=1' "$TEST_TMPDIR/git-fetch-args"
}

@test "_git_source_sum: names the limit of one source for a tree past it" {
  setup_verify
  make_upstream
  truncate -s 2M "$TEST_TMPDIR/upstream-work/zeros"
  tag_upstream "$TEST_TMPDIR/upstream-work" v1.2.0 2026-01-03T00:00:00Z
  git -C "$TEST_TMPDIR/upstream-work" push -q "$TEST_TMPDIR/upstream.git" refs/tags/v1.2.0
  mkdir "$TEST_TMPDIR/downloads"
  hash -r
  SOURCE_FILE_MAX=$((1024 * 1024)) run _git_source_sum "demo::git+https://example.com/demo.git#tag=v1.2.0" sha256 \
    "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The files of tag=v1.2.0 of https://example.com/demo.git pass the limit of 2 GiB of one source"* ]]
}

# git archive reads every entry of the tree into memory before it writes a file
@test "_git_source_sum: refuses a tree of more files than git archive takes" {
  setup_verify
  make_upstream
  mkdir "$TEST_TMPDIR/downloads"
  hash -r
  GIT_TREE_MAX=3 run _git_source_sum "demo::git+https://example.com/demo.git#tag=v1.1.0" sha256 "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The tree of tag=v1.1.0 of https://example.com/demo.git holds more than 3 files"* ]]
  [ -z "$(ls -A "$TEST_TMPDIR/downloads")" ]
  GIT_TREE_MAX=4 run _git_source_sum "demo::git+https://example.com/demo.git#tag=v1.1.0" sha256 "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 0 ]
  [[ "$output" == *"$GIT_SUM"* ]]
}

@test "_git_source_sum: leaves a file linked in the git template of the user as it is" {
  setup_verify
  make_upstream
  mkdir -p "$TEST_TMPDIR/downloads" "$TEST_TMPDIR/template/info"
  echo mine >"$TEST_TMPDIR/mine"
  ln -s "$TEST_TMPDIR/mine" "$TEST_TMPDIR/template/info/attributes"
  hash -r
  GIT_TEMPLATE_DIR="$TEST_TMPDIR/template" run _git_source_sum "demo::git+https://example.com/demo.git#tag=v1.1.0" sha256 \
    "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 0 ]
  [ "$output" = "$GIT_SUM" ]
  [ "$(cat "$TEST_TMPDIR/mine")" = mine ]
}

# Helper: the checksum of a git source with the variables $@ in the environment of the user
sum_with_env() {
  setup_verify
  make_upstream
  mkdir "$TEST_TMPDIR/downloads"
  hash -r
  local -x "$@"
  run _git_source_sum "demo::git+https://example.com/demo.git#tag=v1.1.0" sha256 "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/downloads"
}

@test "_git_source_sum: reads no insteadOf of the user from GIT_CONFIG_COUNT" {
  sum_with_env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=url.file:///nonexistent/.insteadOf GIT_CONFIG_VALUE_0=file://
  [ "$status" -eq 0 ]
  [ "$output" = "$GIT_SUM" ]
}

# Helper: a hook in $TEST_TMPDIR/hooks that fails every change of a ref
failing_ref_hook() {
  mkdir "$TEST_TMPDIR/hooks"
  printf '#!/bin/sh\nexit 1\n' >"$TEST_TMPDIR/hooks/reference-transaction"
  chmod +x "$TEST_TMPDIR/hooks/reference-transaction"
}

@test "_git_source_sum: runs no hook that GIT_CONFIG_COUNT names" {
  failing_ref_hook
  sum_with_env GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0="$TEST_TMPDIR/hooks"
  [ "$status" -eq 0 ]
  [ "$output" = "$GIT_SUM" ]
}

@test "_git_source_sum: runs no hook that GIT_CONFIG_PARAMETERS names" {
  failing_ref_hook
  sum_with_env "GIT_CONFIG_PARAMETERS='core.hooksPath'='$TEST_TMPDIR/hooks'"
  [ "$status" -eq 0 ]
  [ "$output" = "$GIT_SUM" ]
}

@test "_git_source_sum: fetches a SHA-1 repository under a SHA-256 default of the user" {
  setup_verify
  make_upstream
  mkdir "$TEST_TMPDIR/downloads"
  hash -r
  GIT_DEFAULT_HASH=sha256 run _git_source_sum "demo::git+https://example.com/demo.git#tag=v1.1.0" sha256 \
    "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 0 ]
  [ "$output" = "$GIT_SUM" ]
}

# One delta of a few bytes can make git allocate gigabytes, once in each thread of index-pack
@test "_git_source_sum: limits each allocation of git to the budget left and index-pack to one thread" {
  setup_verify
  make_upstream
  mkdir "$TEST_TMPDIR/downloads"
  hash -r
  run _git_source_sum "demo::git+https://example.com/demo.git#tag=v1.1.0" sha256 "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 0 ]
  grep -q -- '-c pack.threads=1 ' "$TEST_TMPDIR/git-fetch-args"
  [ "$(cut -d' ' -f1 "$TEST_TMPDIR/git-alloc" | sort -u)" = "$((2 * 1024 * 1024 * 1024))" ]
  grep -q ' fetch ' "$TEST_TMPDIR/git-alloc"
  grep -q ' ls-tree ' "$TEST_TMPDIR/git-alloc"
  grep -q ' archive ' "$TEST_TMPDIR/git-alloc"
}

@test "_git_source_sum: refuses a fetched source whose files git cannot list" {
  setup_verify
  make_upstream
  mkdir "$TEST_TMPDIR/downloads"
  mv "$MOCK_DIR/git" "$MOCK_DIR/git-mock"
  printf '#!/usr/bin/env bash\n[[ " $* " != *" ls-tree "* ]] || exit 128\nexec "%s" "$@"\n' "$MOCK_DIR/git-mock" >"$MOCK_DIR/git"
  chmod +x "$MOCK_DIR/git"
  hash -r
  run _git_source_sum "demo::git+https://example.com/demo.git#tag=v1.1.0" sha256 "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Could not list the files of tag=v1.1.0 of https://example.com/demo.git"* ]]
}

@test "_git_source_sum: takes a tree whose files fill the budget left to the byte" {
  local size
  setup_verify
  make_upstream
  head -c 2097152 /dev/zero >"$TEST_TMPDIR/upstream-work/zeros"
  tag_upstream "$TEST_TMPDIR/upstream-work" v1.2.0 2026-01-03T00:00:00Z
  git -C "$TEST_TMPDIR/upstream-work" push -q "$TEST_TMPDIR/upstream.git" refs/tags/v1.2.0
  size=$(git -C "$TEST_TMPDIR/upstream-work" ls-tree -r -l v1.2.0 | awk '{ s += $4 } END { print s }')
  mkdir "$TEST_TMPDIR/downloads"
  # du gives the downloads the size that leaves the files of the tree as the budget
  printf '#!/usr/bin/env bash\nprintf "%%s\\t%%s\\n" %s "${*: -1}"\n' "$((SOURCES_MAX - size))" >"$MOCK_DIR/du"
  chmod +x "$MOCK_DIR/du"
  hash -r
  run _git_source_sum "demo::git+https://example.com/demo.git#tag=v1.2.0" sha256 "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 0 ]
  [[ "$output" != *"budget"* ]]
}

@test "verify-pkg: refuses a checksum of a git source at a branch" {
  setup_verify
  make_upstream
  use_source "demo::git+https://example.com/demo.git#branch=main"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"tag or commit"* ]]
  [ ! -e "$TEST_TMPDIR/git-fetches" ]
}

@test "verify-pkg: refuses a git source over http" {
  setup_verify
  make_upstream
  use_source "demo::git+http://example.com/demo.git#tag=vVER"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Cannot check the checksum of demo::git+http://example.com/demo.git#tag=v1.1.0: git sources are cloned over https only"* ]]
  [ ! -e "$TEST_TMPDIR/git-fetches" ]
}

@test "verify-pkg: refuses a git tag that git would read as an option" {
  setup_verify
  make_upstream
  use_source "demo::git+https://example.com/demo.git#tag=-vVER"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"tag=-v1.1.0: makepkg hashes a git source only at a tag or commit"* ]]
  [ ! -e "$TEST_TMPDIR/git-fetches" ]
}

@test "verify-pkg: refuses a git source whose name a file in the AUR repo takes" {
  setup_verify
  make_upstream
  echo "not a repo" >"$TEST_TMPDIR/aur-work-demo/demo"
  use_source "demo::git+https://example.com/demo.git#tag=vVER"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"takes the place of the clone"* ]]
}

# makepkg clones a git source into a directory of that name
@test "_git_source_sum: refuses a git source without a usable name" {
  local entry
  for entry in "::git+https://example.com/demo.git#tag=v1" ".::git+https://example.com/demo.git#tag=v1" \
    "..::git+https://example.com/demo.git#tag=v1" "a/b::git+https://example.com/demo.git#tag=v1"; do
    run _git_source_sum "$entry" sha256 "$TEST_TMPDIR" "$TEST_TMPDIR"
    [ "$status" -eq 1 ]
    [[ "$output" == *"Cannot check the checksum of $entry" ]]
  done
}

@test "verify-pkg: refuses a .SRCINFO checksum array the PKGBUILD does not have" {
  setup_verify
  local work="$TEST_TMPDIR/aur-work-demo"
  sed -i "s/^\tlicense = MIT\$/&\n\tb2sums = $H1/" "$work/.SRCINFO"
  sed -i "s/^\tlicense = MIT\$/&\n\tb2sums = $H3/" "$PREPARED/.SRCINFO"
  commit_aur_state "b2sums"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"lists b2sums, the 'PKGBUILD' does not"* ]]
}

@test "verify-pkg: refuses more checksums than sources" {
  setup_verify
  local work="$TEST_TMPDIR/aur-work-demo"
  write_pkgbuild "$work/PKGBUILD" 1.0.0 2 "sha256sums=('$H1' '$H2' '$H1')"
  sed -i "s/^\tsha256sums = $H2\$/&\n\tsha256sums = $H1/" "$work/.SRCINFO"
  commit_aur_state "three checksums"
  write_pkgbuild "$PREPARED/PKGBUILD" 1.1.0 1 "sha256sums=('$SUM_REMOTE' '$SUM_LOCAL' '$H3')"
  sed -i "s/^\tsha256sums = $SUM_LOCAL\$/&\n\tsha256sums = $H3/" "$PREPARED/.SRCINFO"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"has 3 sha256sums for 2 sources"* ]]
}

@test "verify-pkg: refuses a base that is not a commit id" {
  setup_verify
  echo master >"$PREPARED/base"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"not a commit id"* ]]
  [ ! -e "$TEST_TMPDIR/clone-urls" ]
}

@test "verify-pkg: refuses a prepared PKGBUILD that changes other lines, before any download" {
  setup_verify
  sed -i 's|https://example.com/demo|https://evil.example/demo|' "$PREPARED/PKGBUILD" "$PREPARED/.SRCINFO"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"changes lines outside"* ]]
  [ ! -e "$TEST_TMPDIR/curl.args" ]
}

@test "verify-pkg: defers when the AUR moved since the update was prepared" {
  setup_verify
  printf '0%.0s' {1..40} >"$PREPARED/base"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 3 ]
}

# Re-run failed jobs runs verify again when a job of the prepare matrix failed, and the AUR then
# holds the push of the first attempt
@test "verify-pkg: takes a head with the prepared files as the version the AUR has" {
  setup_verify
  cp "$PREPARED/PKGBUILD" "$PREPARED/.SRCINFO" "$TEST_TMPDIR/aur-work-demo/"
  commit_aur_state "1.1.0 release from github-release"
  echo "$AUR_BASE" >"$PREPARED/base"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [[ "$output" == *"The prepared files of demo are those of the AUR, and their checksums match the sources"* ]]
}

# CI runs check-all.sh --verify handoff in /work, so the prepared directory is relative
@test "verify-pkg: takes a head with the prepared files of a relative prepared directory" {
  setup_verify
  cp "$PREPARED/PKGBUILD" "$PREPARED/.SRCINFO" "$TEST_TMPDIR/aur-work-demo/"
  commit_aur_state "1.1.0 release from github-release"
  echo "$AUR_BASE" >"$PREPARED/base"
  cd "$TEST_TMPDIR"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 out/demo
  [ "$status" -eq 0 ]
  [[ "$output" == *"The prepared files of demo are those of the AUR, and their checksums match the sources"* ]]
}

@test "verify-pkg: defers when the head that moved holds other files than the prepared ones" {
  setup_verify
  cp "$PREPARED/PKGBUILD" "$PREPARED/.SRCINFO" "$TEST_TMPDIR/aur-work-demo/"
  echo "# by hand" >>"$TEST_TMPDIR/aur-work-demo/PKGBUILD"
  commit_aur_state "change by hand"
  echo "$AUR_BASE" >"$PREPARED/base"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 3 ]
  [[ "$output" == *"The AUR repo of demo moved from $AUR_BASE to"* ]]
}

# === aur-log of verify-pkg.sh ===

@test "verify-pkg: with a relative TMPDIR, hands over the commits of others by the signatures of the AUR log" {
  local own other jane
  setup_verify
  make_own_key
  push_empty aurtomator "1.0.0-2 release from github-release" "$OWN_FPR"
  push_empty aurtomator "Fix the desktop file"
  other=$(cat "$PREPARED/base")
  push_empty "Jane Doe" "Fix the icon"
  jane=$(cat "$PREPARED/base")
  mkdir "$TEST_TMPDIR/rel"
  cd "$TEST_TMPDIR"
  TMPDIR=rel GPG_KEY_ID="$OWN_FPR" run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [ "$(cat "$PREPARED/aur-log")" = "$jane"$'\tother\n'"$jane"$'\tJane Doe\tunsigned\tFix the icon\n'"$other"$'\taurtomator\tunsigned\tFix the desktop file' ]
}

@test "verify-pkg: hands over an own head with the commits of others under it, in place of a linked aur-log" {
  local own jane
  setup_verify
  push_empty aurtomator "1.0.0-2 release from github-release"
  push_empty "Jane Doe" "Fix the icon"
  jane=$(cat "$PREPARED/base")
  push_empty aurtomator "1.0.0-3 release from github-release"
  own=$(cat "$PREPARED/base")
  echo outside >"$TEST_TMPDIR/outside.log"
  ln -s "$TEST_TMPDIR/outside.log" "$PREPARED/aur-log"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/outside.log")" = outside ]
  [ "$(cat "$PREPARED/aur-log")" = "$own"$'\town\n'"$jane"$'\tJane Doe\tunsigned\tFix the icon' ]
}

@test "verify-pkg: hands over an own first commit of the AUR repo" {
  setup_verify
  GIT_AUTHOR_NAME=aur GIT_AUTHOR_EMAIL=aur@example.invalid run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [ "$(cat "$PREPARED/aur-log")" = "$AUR_BASE"$'\town' ]
}

@test "verify-pkg: takes the author and the key of the own commits from .aurtomator.conf" {
  local conf="$TEST_TMPDIR/.aurtomator.conf" own
  setup_verify
  printf '%s\n' "GIT_AUTHOR_NAME='aur'" "GIT_AUTHOR_EMAIL='aur@example.invalid'" >"$conf"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [ "$(cat "$PREPARED/aur-log")" = "$AUR_BASE"$'\town' ]
  make_own_key
  push_empty Owner "1.0.0-2 release from github-release" "$OWN_FPR"
  own=$(cat "$PREPARED/base")
  printf '%s\n' "GPG_KEY_ID='$OWN_FPR'" >"$conf"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$PREPARED/aur-log")" = "$own"$'\town' ]
}

@test "verify-pkg: hands over the head that holds the prepared files" {
  local head
  setup_verify
  cp "$PREPARED/PKGBUILD" "$PREPARED/.SRCINFO" "$TEST_TMPDIR/aur-work-demo/"
  commit_aur_state "1.1.0"
  head=$(cat "$PREPARED/base")
  echo "$AUR_BASE" >"$PREPARED/base"
  GIT_AUTHOR_NAME=aur GIT_AUTHOR_EMAIL=aur@example.invalid run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [ "$(cat "$PREPARED/aur-log")" = "$head"$'\town' ]
}

@test "verify-pkg: fails before any download when git or the keyring fails on the AUR log" {
  local fault
  setup_verify
  push_empty aurtomator "1.0.0-2 release from github-release"
  push_empty "Jane Doe" "Fix the icon"
  cp "$MOCK_DIR/git" "$TEST_TMPDIR/git.whole"
  for fault in authors signatures keyring; do
    cp "$TEST_TMPDIR/git.whole" "$MOCK_DIR/git"
    case "$fault" in
      authors) fail_git '--format=%H%x00%an%x00%ae' ;;
      signatures) sed -i '2i [[ " $* " != *"%G?"* ]] || exit 128' "$MOCK_DIR/git" ;;
      keyring)
        printf '%s\n' '#!/bin/sh' 'case "$*" in */signers) exit 1 ;; esac' "exec $(command -v mkdir) \"\$@\"" >"$MOCK_DIR/mkdir"
        chmod +x "$MOCK_DIR/mkdir"
        ;;
    esac
    run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
    [ "$status" -eq 1 ] || {
      echo "$fault: $status: $output"
      return 1
    }
    [ ! -e "$TEST_TMPDIR/curl.args" ]
  done
}

# The rerun starts with the statuses of check, the handoff of the first attempt and the checkout
# of the run, whose YAML still holds the old current
@test "check-all --verify: keeps an update that an earlier attempt of the run pushed" {
  local pushed
  setup_verify
  mkdir -p "$TEST_TMPDIR/out/prepared"
  mv "$PREPARED" "$TEST_TMPDIR/out/prepared/demo"
  PREPARED="$TEST_TMPDIR/out/prepared/demo"
  checked_status demo "new_version: 1.1.0"
  cp -R "$TEST_TMPDIR/out" "$TEST_TMPDIR/handoff"
  hand_aur_log "$PREPARED"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/demo")" = "updated: 1.1.0" ]
  pushed=$(git -C "$AUR_REMOTE" rev-parse HEAD)
  yq -i '.current = "1.0.0" | del(.last_updated)' "$TEST_TMPDIR/packages/demo.yml"
  rm -rf "$TEST_TMPDIR/out"
  cp -R "$TEST_TMPDIR/handoff" "$TEST_TMPDIR/out"
  checked_status demo "new_version: 1.1.0"
  run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ -f "$PREPARED/PKGBUILD" ]
  [ ! -e "$TEST_TMPDIR/out/status/demo" ]
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$pushed" ]
  [ "$(cat "$TEST_TMPDIR/.status/demo")" = "updated: 1.1.0" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.1.0" ]
}

@test "verify-pkg: refuses a prepared directory that is a symlink" {
  setup_verify
  mv "$PREPARED" "$TEST_TMPDIR/real-prepared"
  ln -s "$TEST_TMPDIR/real-prepared" "$PREPARED"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared directory is missing or a symlink"* ]]
  [ ! -e "$TEST_TMPDIR/clone-urls" ]
}

# === publish-pkg.sh and verify-pkg.sh --arch-out ===

# Helper: prepare jdk-temurin-ea-bin <version> with --arch-out <arches> from
# the AUR of setup_arch_prepare, as the prepare job does; sets PREPARED
prepare_arch() {
  "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin "$1" --arch-out "$2" --prepare "$TEST_TMPDIR/out" >"$TEST_TMPDIR/prepare.log" 2>&1
  PREPARED=$ARCH_OUT_DIR
}

# Helper: a curl that writes to its -o file what arch_sum hashes for the arch
# and the version of its URL, and logs the URL to downloads.log
mock_arch_downloads() {
  cat >"$MOCK_DIR/curl" <<EOF
#!/usr/bin/env bash
source "$TESTS_DIR/helpers/setup.sh"
url="\${@: -1}"
out=""
while [[ \$# -gt 1 ]]; do
  [[ "\$1" == "-o" ]] && out="\$2"
  shift
done
echo "\$url" >>"$TEST_TMPDIR/downloads.log"
[[ "\$url" =~ jdk-([^/]+)-ea-beta/ ]] || exit 22
ver=\${BASH_REMATCH[1]}
for arch in "\${ARCH_ALL[@]}"; do
  if [[ "\$(arch_source_url "\$arch" "\$ver")" == "\$url" ]]; then
    printf '%s' "\$arch\$ver" >"\$out"
    exit 0
  fi
done
exit 22
EOF
  chmod +x "$MOCK_DIR/curl"
}

@test "publish-pkg: pushes an update without the arches of --arch-out" {
  setup_arch_prepare
  archive_missing aarch64 28+23
  prepare_arch 28+23 aarch64
  run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out aarch64
  [ "$status" -eq 0 ]
  grep -qx "arch=('x86_64' 'powerpc64le' 'riscv64')" < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  run ! grep -q aarch64 <(git -C "$AUR_REMOTE" show HEAD:.SRCINFO)
  [ "$(pkg_get "$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml" .current)" = "28+23" ]
}

@test "publish-pkg: refuses an arch taken out that --arch-out does not name" {
  setup_arch_prepare
  archive_missing aarch64 28+23
  archive_missing riscv64 28+23
  prepare_arch 28+23 "aarch64 riscv64"
  run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out aarch64
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' has arch=('x86_64' 'powerpc64le'), expected arch=('x86_64' 'powerpc64le' 'riscv64')"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "publish-pkg: refuses an arch line in another quoting, order or spacing" {
  local line
  setup_arch_prepare
  archive_missing aarch64 28+23
  prepare_arch 28+23 aarch64
  cp "$PREPARED/PKGBUILD" "$TEST_TMPDIR/PKGBUILD.prepared"
  for line in 'arch=(x86_64 powerpc64le riscv64)' "arch=('x86_64' 'riscv64' 'powerpc64le')" "arch=('x86_64'  'powerpc64le' 'riscv64')"; do
    LINE="$line" awk '/^arch=/ { print ENVIRON["LINE"]; next } { print }' "$TEST_TMPDIR/PKGBUILD.prepared" >"$PREPARED/PKGBUILD"
    run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out aarch64
    [ "$status" -eq 1 ] && [[ "$output" == *"Prepared 'PKGBUILD' has $line, expected arch=('x86_64' 'powerpc64le' 'riscv64')"* ]] || {
      echo "taken: $line"
      return 1
    }
  done
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "publish-pkg: pushes an arch of --arch-out that prepare kept" {
  setup_arch_prepare
  prepare_arch 28+23 aarch64
  run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out aarch64
  [ "$status" -eq 0 ]
  grep -qx "arch=('x86_64' 'aarch64' 'powerpc64le' 'riscv64')" < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  grep -qx "sha256sums_aarch64=('$(arch_sum aarch64 28+23)')" < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
}

@test "publish-pkg: needs no commit for an arch of arch_out that arch=() names again, and drops it" {
  setup_arch_prepare
  GONE="$(printf 'c%.0s' {1..40})" yq -i '.arch_out.aarch64 = strenv(GONE)' "$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml"
  prepare_arch 28+23 ""
  run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out ""
  [ "$status" -eq 0 ]
  grep -qx "arch=('x86_64' 'aarch64' 'powerpc64le' 'riscv64')" < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  [ "$(pkg_get "$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml" 'has("arch_out")')" = false ]
}

@test "publish-pkg: keeps the base of an update without an arch in arch_out, and drops arch_wait" {
  local yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml"
  setup_arch_prepare
  yq -i '.arch_wait = {"version": "28+23", "since": "2026-11-10T09:00:00Z"}' "$yml"
  archive_missing aarch64 28+23
  prepare_arch 28+23 aarch64
  run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out aarch64
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" log -1 --format=%s)" = "28+23 release from webpage-scrape" ]
  [ "$(pkg_get "$yml" '.arch_out | to_entries | map(.key + "=" + .value) | join(" ")')" = "aarch64=$AUR_BASE" ]
  [ "$(pkg_get "$yml" 'has("arch_wait")')" = false ]
  [ "$(pkg_get "$yml" .last_updated)" = "$(date -u +%Y-%m-%d)" ]
}

# Exit code 2 says that the AUR already has the version
@test "publish-pkg: exits with 1 when grep or sed fails on a PKGBUILD in a push with --arch-out" {
  local cmd text call head yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml"
  setup_arch_prepare
  archive_missing aarch64 28+23
  prepare_arch 28+23 aarch64
  head=$(git -C "$AUR_REMOTE" rev-parse HEAD)
  cp "$yml" "$TEST_TMPDIR/before.yml"
  while read -r cmd text; do
    # The loop ends at the first push with fewer calls
    for call in {1..30}; do
      refuse_cmd "$cmd" "$text" 2 "$call"
      run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out aarch64
      [ "$status" -le 1 ]
      git -C "$AUR_REMOTE" update-ref HEAD "$head"
      cp "$TEST_TMPDIR/before.yml" "$yml"
      [ "$(wc -l <"$TEST_TMPDIR/$cmd.calls")" -ge "$call" ] || break
    done
    [ "$status" -eq 0 ]
    [ "$call" -gt 1 ]
    # Call 0 is none
    refuse_cmd "$cmd" "$text" 2 0
  done <<<$'grep arch\\+?=\nsed s/^pkgver=//p\nsed s/^pkgrel=//p'
}

# The commit step commits nothing when the branch moved during the run, so the next
# run finds the AUR at the version without the arch and the YAML from before the push
@test "publish-pkg: writes arch_out when the YAML of the push that took the arch out was lost" {
  local yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml"
  setup_arch_prepare
  COMMIT="$AUR_BASE" yq -i '.arch_wait = {"version": "28+23", "since": "2026-11-10T09:00:00Z", "commit": strenv(COMMIT), "arches": "aarch64"}' "$yml"
  cp "$yml" "$TEST_TMPDIR/yml.before"
  archive_missing aarch64 28+23
  prepare_arch 28+23 aarch64
  run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out aarch64
  [ "$status" -eq 0 ]
  cp "$TEST_TMPDIR/yml.before" "$yml"
  mv "$TEST_TMPDIR/out" "$TEST_TMPDIR/out-first"
  # The check of the next run finds no arch out, and prepare hands the AUR files over
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  run publish_pkg jdk-temurin-ea-bin 28+23 "$TEST_TMPDIR/out/jdk-temurin-ea-bin"
  [ "$status" -eq 4 ]
  [ "$(pkg_get "$yml" '.arch_out | to_entries | map(.key + "=" + .value) | join(" ")')" = "aarch64=$AUR_BASE" ]
  [ "$(pkg_get "$yml" 'has("arch_wait")')" = false ]
}

# The cooldown, the alerts and the check of the arches of a newer version compare with the push of the lost commit
@test "publish-pkg: takes the state of an own push whose YAML commit was lost and pushes nothing" {
  local yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml" pushed
  setup_arch_prepare
  COMMIT="$AUR_BASE" yq -i '.arch_wait = {"version": "28+23", "since": "2026-11-10T09:00:00Z", "commit": strenv(COMMIT), "arches": "aarch64"} |
    .last_updated = "2026-01-05" | .current_source = {"commit": "c"} | .accept_moved = {"commit": "d"}' "$yml"
  cp "$yml" "$TEST_TMPDIR/yml.before"
  archive_missing aarch64 28+23
  prepare_arch 28+23 aarch64
  GIT_COMMITTER_DATE=2026-11-12T23:30:00+00:00 run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out aarch64
  [ "$status" -eq 0 ]
  pushed=$(git -C "$AUR_REMOTE" rev-parse HEAD)
  cp "$TEST_TMPDIR/yml.before" "$yml"
  mv "$TEST_TMPDIR/out" "$TEST_TMPDIR/out-first"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+24 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  run publish_pkg jdk-temurin-ea-bin 28+24 "$TEST_TMPDIR/out/jdk-temurin-ea-bin"
  [ "$status" -eq 5 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$pushed" ]
  [ "$(cat "$TEST_TMPDIR/out/jdk-temurin-ea-bin/synced")" = 2026-11-12T23:30:00Z ]
  [ "$(pkg_get "$yml" '[.current, .last_updated] | join(" ")')" = "28+23 2026-11-12" ]
  [ "$(pkg_get "$yml" '.arch_out | to_entries | map(.key + "=" + .value) | join(" ")')" = "aarch64=$AUR_BASE" ]
  [ "$(pkg_get "$yml" '[has("arch_wait"), has("current_source"), has("accept_moved")] | join(" ")')" = "false false false" ]
  # The next run publishes the newer version from that state
  run publish_pkg jdk-temurin-ea-bin 28+24 "$TEST_TMPDIR/out/jdk-temurin-ea-bin"
  [ "$status" -eq 0 ]
  [ "$(pkg_get "$yml" .current)" = "28+24" ]
}

# Helper: setup_publish, an own push of 1.1.0 whose YAML commit was lost, and prepared files of 1.2.0 on it
setup_lost_push() {
  setup_publish
  publish_pkg demo 1.1.0 "$PREPARED" >/dev/null 2>&1
  yq -i '.current = "1.0.0"' "$TEST_TMPDIR/packages/demo.yml"
  git -C "$AUR_REMOTE" rev-parse HEAD >"$PREPARED/base"
  write_pkgbuild "$PREPARED/PKGBUILD" 1.2.0 1 "sha256sums=('$H1' '$H2')"
  write_srcinfo "$PREPARED/.SRCINFO" 1.2.0 1 "$H1" "$H2"
}

# The YAML of a push takes all of its writes or none, so the next run finds the push
@test "publish-pkg: failed writes after the push leave the YAML unchanged" {
  local yml="$TEST_TMPDIR/packages/demo.yml"
  setup_publish
  yq -i '.last_updated = "2001-01-01" | .accept_moved = {"commit": "e"} | .current_source = {"commit": "d"}' "$yml"
  cp "$yml" "$TEST_TMPDIR/yml.before"
  refuse_yq 'del(.accept_moved)'
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  grep -qx $'\tpkgver = 1.1.0' < <(git -C "$AUR_REMOTE" show HEAD:.SRCINFO)
  cmp "$yml" "$TEST_TMPDIR/yml.before"
  [ "$(ls -A "$TEST_TMPDIR/packages")" = demo.yml ]
  # The sync of the next run takes the push, and its own failed writes leave the YAML as well
  git -C "$AUR_REMOTE" rev-parse HEAD >"$PREPARED/base"
  write_pkgbuild "$PREPARED/PKGBUILD" 1.2.0 1 "sha256sums=('$H1' '$H2')"
  write_srcinfo "$PREPARED/.SRCINFO" 1.2.0 1 "$H1" "$H2"
  run publish_pkg demo 1.2.0 "$PREPARED"
  [ "$status" -eq 1 ]
  cmp "$yml" "$TEST_TMPDIR/yml.before"
  rm "$TEST_TMPDIR/mock-bin/yq"
  run publish_pkg demo 1.2.0 "$PREPARED"
  [ "$status" -eq 5 ]
  [ "$(pkg_get "$yml" '[.current, has("accept_moved"), has("current_source")] | join(" ")')" = "1.1.0 false false" ]
}

@test "publish-pkg: failed writes of a sync with the AUR version leave the YAML unchanged" {
  local c yml="$TEST_TMPDIR/packages/demo.yml"
  c=$(printf 'c%.0s' {1..40})
  create_test_package "demo" "github-release" "upstream:
  project: owner/repo
current: '0.9.0'
last_updated: '2020-01-01'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('$H1' '$H2')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 "$H1" "$H2"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  PREPARED="$TEST_TMPDIR/out/demo"
  mkdir -p "$PREPARED"
  cp "$OLD" "$PREPARED/PKGBUILD"
  cp "$TEST_TMPDIR/old.SRCINFO" "$PREPARED/.SRCINFO"
  echo "$AUR_BASE" >"$PREPARED/base"
  cp "$yml" "$TEST_TMPDIR/yml.before"
  # last_updated and current take their values first, then current_source fails
  refuse_yq '.current_source = '
  run publish_pkg demo 1.0.0 "$PREPARED" --source "$c" ""
  [ "$status" -eq 1 ]
  cmp "$yml" "$TEST_TMPDIR/yml.before"
  [ "$(ls -A "$TEST_TMPDIR/packages")" = demo.yml ]
}

@test "publish-pkg: takes the state of a lost push for a YAML without current" {
  setup_lost_push
  yq -i 'del(.current)' "$TEST_TMPDIR/packages/demo.yml"
  run publish_pkg demo 1.2.0 "$PREPARED"
  [ "$status" -eq 5 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.1.0" ]
}

@test "publish-pkg: takes today for a lost push with a commit time ahead of the clock" {
  GIT_COMMITTER_DATE=2099-01-01T00:00:00+00:00 setup_lost_push
  run publish_pkg demo 1.2.0 "$PREPARED"
  [ "$status" -eq 5 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .last_updated)" = "$(date -u +%F)" ]
}

@test "publish-pkg: a failing vercmp on a lost push leaves the YAML unchanged" {
  setup_lost_push
  cp "$TEST_TMPDIR/packages/demo.yml" "$TEST_TMPDIR/yml.before"
  printf '#!/bin/sh\nexit 1\n' >"$MOCK_DIR/vercmp"
  chmod +x "$MOCK_DIR/vercmp"
  run publish_pkg demo 1.2.0 "$PREPARED"
  [ "$status" -eq 1 ]
  cmp "$TEST_TMPDIR/packages/demo.yml" "$TEST_TMPDIR/yml.before"
}

@test "publish-pkg: takes today for a lost push with a commit time of a five-digit year" {
  GIT_COMMITTER_DATE='@253402300800 +0000' setup_lost_push
  run publish_pkg demo 1.2.0 "$PREPARED"
  [ "$status" -eq 5 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .last_updated)" = "$(date -u +%F)" ]
}

# The notice of the commits by others under a lost push names the version of that push
@test "publish-pkg: lists the commits of others under a lost push with the version of that push" {
  local work="$TEST_TMPDIR/aur-work-demo" other
  setup_publish
  git -C "$work" -c user.name=aurtomator -c user.email=aurtomator@users.noreply.github.com -c commit.gpgsign=false \
    commit -q --allow-empty -m "1.0.0-2 release from github-release"
  git -C "$work" -c user.name="Jane Doe" -c user.email=jane@example.invalid -c commit.gpgsign=false \
    commit -q --allow-empty -m "Fix the desktop file"
  git -C "$work" push -q "$AUR_REMOTE" master
  other=$(git -C "$work" rev-parse HEAD)
  echo "$other" >"$PREPARED/base"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  rm "$PREPARED/others"
  git -C "$AUR_REMOTE" rev-parse HEAD >"$PREPARED/base"
  yq -i '.current = "1.0.0"' "$TEST_TMPDIR/packages/demo.yml"
  write_pkgbuild "$PREPARED/PKGBUILD" 1.2.0 1 "sha256sums=('$H1' '$H2')"
  write_srcinfo "$PREPARED/.SRCINFO" 1.2.0 1 "$H1" "$H2"
  run publish_pkg demo 1.2.0 "$PREPARED"
  [ "$status" -eq 5 ]
  [ "$(cat "$PREPARED/others")" = "1.1.0-1"$'\t'"$other"$'\tJane Doe\tunsigned\tFix the desktop file' ]
}

# Own heads whose .SRCINFO names no pkgver give no version to take
@test "publish-pkg: takes no lost push whose .SRCINFO lacks pkgver" {
  local work="$TEST_TMPDIR/aur-work-demo"
  setup_lost_push
  git -C "$work" pull -q "$AUR_REMOTE" master
  sed -i '/^\tpkgver = /d' "$work/.SRCINFO"
  git -C "$work" -c user.name=aurtomator -c user.email=aurtomator@users.noreply.github.com -c commit.gpgsign=false \
    commit -qam "1.1.0 release from github-release"
  git -C "$work" push -q "$AUR_REMOTE" master
  git -C "$AUR_REMOTE" rev-parse HEAD >"$PREPARED/base"
  run publish_pkg demo 1.2.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$(cat "$PREPARED/base")" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.0.0" ]
}

# Helper: setup_publish with asset_var _build, a push of 1.1.0 under the author of the runs whose PKGBUILD
# sets _build to $1 and whose YAML commit was lost, and prepared files of 1.2.0 with _build=2 on it
setup_lost_asset() {
  local work="$TEST_TMPDIR/aur-work-demo"
  setup_publish
  yq -i '.upstream.asset_var = "_build" | .current_asset = "1"' "$TEST_TMPDIR/packages/demo.yml"
  write_pkgbuild "$work/PKGBUILD" 1.1.0 1 "sha256sums=('$H3' '$H4')"
  sed -i "/^pkgrel=/a _build=$1" "$work/PKGBUILD"
  write_srcinfo "$work/.SRCINFO" 1.1.0 1 "$H3" "$H4"
  git -C "$work" add PKGBUILD .SRCINFO
  git -C "$work" -c user.name=aurtomator -c user.email=aurtomator@users.noreply.github.com -c commit.gpgsign=false \
    commit -qm "1.1.0 release from github-release"
  git -C "$work" push -q "$AUR_REMOTE" master
  git -C "$AUR_REMOTE" rev-parse HEAD >"$PREPARED/base"
  write_pkgbuild "$PREPARED/PKGBUILD" 1.2.0 1 "sha256sums=('$H1' '$H2')"
  sed -i '/^pkgrel=/a _build=2' "$PREPARED/PKGBUILD"
  write_srcinfo "$PREPARED/.SRCINFO" 1.2.0 1 "$H1" "$H2"
}

@test "publish-pkg: takes the asset value of a lost push" {
  setup_lost_asset 7
  run publish_pkg demo 1.2.0 "$PREPARED" --asset 2
  [ "$status" -eq 5 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" '[.current, .current_asset] | join(" ")')" = "1.1.0 7" ]
}

# Pushers of the AUR repo write its PKGBUILD
@test "publish-pkg: drops an asset value of a lost push that is no asset value, and runs no part of it" {
  local yml="$TEST_TMPDIR/packages/demo.yml"
  setup_lost_asset "'x\" | .upstream.project = \"other/repo\" | .leak = strenv(HOME) | .z = \"'"
  run publish_pkg demo 1.2.0 "$PREPARED" --asset 2
  [ "$status" -eq 5 ]
  [ "$(pkg_get "$yml" '[.upstream.project, .current, has("current_asset"), has("leak")] | join(" ")')" = "owner/repo 1.1.0 false false" ]
}

# Runs push the versions that upstream gives, so an own head above the update is a push of no run
@test "publish-pkg: fails on an own head of a version above the update, and writes and pushes nothing" {
  local work="$TEST_TMPDIR/aur-work-demo" head
  setup_publish
  write_pkgbuild "$work/PKGBUILD" 999 1 "sha256sums=('$H3' '$H4')"
  write_srcinfo "$work/.SRCINFO" 999 1 "$H3" "$H4"
  git -C "$work" add PKGBUILD .SRCINFO
  git -C "$work" -c user.name=aurtomator -c user.email=aurtomator@users.noreply.github.com -c commit.gpgsign=false \
    commit -qm "999 release from github-release"
  git -C "$work" push -q "$AUR_REMOTE" master
  head=$(git -C "$AUR_REMOTE" rev-parse HEAD)
  echo "$head" >"$PREPARED/base"
  cp "$TEST_TMPDIR/packages/demo.yml" "$TEST_TMPDIR/yml.before"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"999"*"1.1.0"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$head" ]
  cmp "$TEST_TMPDIR/yml.before" "$TEST_TMPDIR/packages/demo.yml"
}

# Helper: an AUR head by author $1 whose PKGBUILD holds 1.0.6-1 and whose .SRCINFO holds 1.0.5-1
stale_srcinfo_head() {
  local work="$TEST_TMPDIR/aur-work-demo"
  setup_publish
  write_pkgbuild "$work/PKGBUILD" 1.0.6 1 "sha256sums=('$H1' '$H2')"
  write_srcinfo "$work/.SRCINFO" 1.0.5 1 "$H1" "$H2"
  git -C "$work" add PKGBUILD .SRCINFO
  git -C "$work" -c user.name="$1" -c user.email="$2" -c commit.gpgsign=false commit -qm "1.0.6"
  git -C "$work" push -q "$AUR_REMOTE" master
  git -C "$AUR_REMOTE" rev-parse HEAD >"$PREPARED/base"
  cp "$TEST_TMPDIR/packages/demo.yml" "$TEST_TMPDIR/yml.before"
}

@test "publish-pkg: fails on an own head whose .SRCINFO lags its PKGBUILD, and writes and pushes nothing" {
  local head
  stale_srcinfo_head aurtomator aurtomator@users.noreply.github.com
  head=$(git -C "$AUR_REMOTE" rev-parse HEAD)
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$head" ]
  cmp "$TEST_TMPDIR/yml.before" "$TEST_TMPDIR/packages/demo.yml"
}

@test "publish-pkg: fails on a head of others whose .SRCINFO lags its PKGBUILD, and writes and pushes nothing" {
  local head
  stale_srcinfo_head someone someone@example.com
  head=$(git -C "$AUR_REMOTE" rev-parse HEAD)
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$head" ]
  cmp "$TEST_TMPDIR/yml.before" "$TEST_TMPDIR/packages/demo.yml"
}

# An own push of the version of the update with another asset value whose YAML commit is missing
@test "publish-pkg: takes the state of a lost push at the version of the update with another asset value" {
  setup_lost_asset 7
  write_pkgbuild "$PREPARED/PKGBUILD" 1.1.0 2 "sha256sums=('$H3' '$H4')"
  printf '_build=2\n' >>"$PREPARED/PKGBUILD"
  write_srcinfo "$PREPARED/.SRCINFO" 1.1.0 2 "$H3" "$H4"
  run publish_pkg demo 1.1.0 "$PREPARED" --asset 2
  [ "$status" -eq 5 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" '[.current, .current_asset] | join(" ")')" = "1.1.0 7" ]
}

# The next version waits for the cooldown of the lost push, and the commits of others under it get their notice
@test "check-all --publish: takes an own asset push whose YAML commit was lost and pushes no newer version over it" {
  local yml="$TEST_TMPDIR/packages/demo.yml" head old_sum
  setup_lost_asset_push
  yq -i '.cooldown_days = 30 | .upstream.asset_regex = "^demo_(.+)_amd64\.deb$"' "$yml"
  head=$(git -C "$AUR_REMOTE" rev-parse HEAD)
  old_sum=$NEW_SUM
  NEW_SUM=$(printf 'source of %s\n' "https://example.com/download/v2.5.0-rc1/demo_${V250}_amd64.deb" | sha256sum | cut -d' ' -f1)
  write_asset_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.5.0rc1 1 "$V250" "$NEW_SUM"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  printf '#!/usr/bin/env bash\nsed -i s/%s/%s/ PKGBUILD\n' "$old_sum" "$NEW_SUM" >"$MOCK_DIR/updpkgsums"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.5.0rc1 --asset "$V250" --prepare "$TEST_TMPDIR/out/prepared"
  [ "$status" -eq 0 ]
  hand_aur_log "$TEST_TMPDIR/out/prepared/demo"
  checked_status demo "new_version: 2.5.0rc1"
  printf 'demo\t%s\n' "$V250" >"$TEST_TMPDIR/.status/_assets"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$head" ]
  [ "$(pkg_get "$yml" '[.current, .current_asset, .last_updated] | join(" ")')" = "2.4.6 $V246_3 2026-12-10" ]
  [ "$(cat "$TEST_TMPDIR/.status/demo")" = "rebuilt: 2.4.6" ]
  [ "$(cat "$TEST_TMPDIR/.status/_others")" = "demo"$'\t'"2.4.6-2"$'\t'"$OTHER"$'\tJane Doe\tunsigned\tFix the desktop file' ]
}

# The YAML names the version of that head, so an allowed downgrade below it waits for the lost push too
@test "publish-pkg: pushes the update over an own push at current when the YAML has no current_asset" {
  setup_lost_asset b1
  yq -i '.current = "1.1.0" | del(.current_asset)' "$TEST_TMPDIR/packages/demo.yml"
  run publish_pkg demo 1.2.0 "$PREPARED" --asset 2
  [ "$status" -eq 0 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" '[.current, .current_asset] | join(" ")')" = "1.2.0 2" ]
}

@test "publish-pkg: takes no asset value with a blank from an own push at current" {
  setup_lost_asset "'a b'"
  yq -i '.current = "1.1.0"' "$TEST_TMPDIR/packages/demo.yml"
  run publish_pkg demo 1.2.0 "$PREPARED" --asset 2
  [ "$status" -eq 1 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" '[.current, .current_asset] | join(" ")')" = "1.1.0 1" ]
}

@test "publish-pkg: takes the asset value of a lost push at current before a downgrade" {
  local head
  setup_lost_asset 7
  yq -i '.current = "1.1.0" | .allow_downgrade = true' "$TEST_TMPDIR/packages/demo.yml"
  head=$(git -C "$AUR_REMOTE" rev-parse HEAD)
  write_pkgbuild "$PREPARED/PKGBUILD" 1.0.0 1 "sha256sums=('$H1' '$H2')"
  printf '_build=2\n' >>"$PREPARED/PKGBUILD"
  write_srcinfo "$PREPARED/.SRCINFO" 1.0.0 1 "$H1" "$H2"
  run publish_pkg demo 1.0.0 "$PREPARED" --asset 2
  [ "$status" -eq 5 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$head" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" '[.current, .current_asset] | join(" ")')" = "1.1.0 7" ]
}

@test "publish-pkg --dry-run: writes no state of a lost push" {
  setup_lost_push
  run publish_pkg demo 1.2.0 "$PREPARED" --dry-run
  [ "$status" -eq 0 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = "1.0.0" ]
}

# Pushes of other people are no pushes of this YAML, and the update goes over them
@test "publish-pkg: pushes over a version that a person pushed" {
  local yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml"
  setup_arch_prepare
  yq -i '.current = "28+21"' "$yml"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  run publish_pkg jdk-temurin-ea-bin 28+23 "$TEST_TMPDIR/out/jdk-temurin-ea-bin"
  [ "$status" -eq 0 ]
  [ "$(pkg_get "$yml" .current)" = "28+23" ]
}

# Runs after the lost commit can start the wait of a later version
@test "publish-pkg: keeps the arch_wait of a later version on the sync of a lost push" {
  local yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml"
  setup_arch_prepare
  cp "$yml" "$TEST_TMPDIR/yml.before"
  prepare_arch 28+23 ""
  run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out ""
  [ "$status" -eq 0 ]
  cp "$TEST_TMPDIR/yml.before" "$yml"
  yq -i '.arch_wait = {"version": "28+24", "since": "2026-11-10T09:00:00Z"}' "$yml"
  mv "$TEST_TMPDIR/out" "$TEST_TMPDIR/out-first"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+24 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  cp "$yml" "$TEST_TMPDIR/yml.wait"
  refuse_cmd grep 'arch\+?=' 2 2
  run publish_pkg jdk-temurin-ea-bin 28+24 "$TEST_TMPDIR/out/jdk-temurin-ea-bin"
  [ "$status" -eq 1 ]
  cmp "$yml" "$TEST_TMPDIR/yml.wait"
  rm "$MOCK_DIR/grep"
  run publish_pkg jdk-temurin-ea-bin 28+24 "$TEST_TMPDIR/out/jdk-temurin-ea-bin"
  [ "$status" -eq 5 ]
  [ "$(pkg_get "$yml" '[.current, .arch_wait.version] | join(" ")')" = "28+23 28+24" ]
}

# Without a wait of this version, an arch the AUR dropped was dropped by its maintainer
@test "publish-pkg: writes no arch_out on a sync without the arch_wait of the version" {
  local yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml"
  setup_arch_prepare
  COMMIT="$AUR_BASE" yq -i '.arch_wait = {"version": "28+23", "since": "2026-11-10T09:00:00Z", "commit": strenv(COMMIT), "arches": "aarch64"}' "$yml"
  cp "$yml" "$TEST_TMPDIR/yml.before"
  archive_missing aarch64 28+23
  prepare_arch 28+23 aarch64
  run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out aarch64
  [ "$status" -eq 0 ]
  cp "$TEST_TMPDIR/yml.before" "$yml"
  yq -i '.arch_wait.version = "28+22"' "$yml"
  mv "$TEST_TMPDIR/out" "$TEST_TMPDIR/out-first"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  run publish_pkg jdk-temurin-ea-bin 28+23 "$TEST_TMPDIR/out/jdk-temurin-ea-bin"
  [ "$status" -eq 4 ]
  [ "$(pkg_get "$yml" 'has("arch_out")')" = false ]
}

# Co-maintainers can push the version during the wait and leave arches out on purpose
@test "publish-pkg: writes no arch_out on a sync of a version that a person pushed" {
  local yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml"
  setup_arch_prepare
  COMMIT="$AUR_BASE" yq -i '.arch_wait = {"version": "28+23", "since": "2026-11-10T09:00:00Z", "commit": strenv(COMMIT), "arches": "aarch64"}' "$yml"
  aur_arch_commit 28+23 x86_64 aarch64 >/dev/null
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  run publish_pkg jdk-temurin-ea-bin 28+23 "$TEST_TMPDIR/out/jdk-temurin-ea-bin"
  [ "$status" -eq 2 ]
  [ "$(pkg_get "$yml" 'has("arch_out")')" = false ]
  [ "$(pkg_get "$yml" 'has("arch_wait")')" = false ]
}

# Co-maintainers can push a commit with the subject of an aurtomator push over a parent
# of their own, so the sync takes the arches and the commit of arch_wait alone
@test "publish-pkg: writes the arches and the commit of arch_wait to arch_out on a sync" {
  local yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml" work="$TEST_TMPDIR/aur-work-jdk-temurin-ea-bin" crafted
  setup_arch_prepare
  COMMIT="$AUR_BASE" yq -i '.arch_wait = {"version": "28+23", "since": "2026-11-10T09:00:00Z", "commit": strenv(COMMIT), "arches": "aarch64"}' "$yml"
  cp "$yml" "$TEST_TMPDIR/yml.before"
  crafted=$(aur_arch_commit 28+23 x86_64 aarch64 powerpc64le riscv64)
  arch_pkgbuild "$work/PKGBUILD" 28+23 x86_64
  arch_srcinfo "$work/.SRCINFO" 28+23 x86_64
  git -C "$work" -c user.name=aur -c user.email=aur@example.invalid -c commit.gpgsign=false \
    commit -qam "28+23 release from webpage-scrape"
  git -C "$work" push -q "$AUR_REMOTE" master
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  run publish_pkg jdk-temurin-ea-bin 28+23 "$TEST_TMPDIR/out/jdk-temurin-ea-bin"
  [ "$status" -eq 2 ]
  [ "$crafted" != "$AUR_BASE" ]
  [ "$(pkg_get "$yml" '.arch_out | to_entries | map(.key + "=" + .value) | join(" ")')" = "aarch64=$AUR_BASE" ]
  [ "$(pkg_get "$yml" 'has("arch_wait")')" = false ]

  # arch_wait without the commit gives no arch_out
  cp "$TEST_TMPDIR/yml.before" "$yml"
  yq -i 'del(.arch_wait.commit) | del(.arch_wait.arches)' "$yml"
  mv "$TEST_TMPDIR/out" "$TEST_TMPDIR/out-first"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  run publish_pkg jdk-temurin-ea-bin 28+23 "$TEST_TMPDIR/out/jdk-temurin-ea-bin"
  [ "$status" -eq 2 ]
  [ "$(pkg_get "$yml" 'has("arch_out")')" = false ]
}

@test "wait_out: fails when git, awk, sed or grep fails on the commit of arch_wait" {
  local yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml" work="$TEST_TMPDIR/aur-work-jdk-temurin-ea-bin" rc cmd text
  setup_arch_prepare
  COMMIT="$AUR_BASE" yq -i '.arch_wait = {"version": "28+23", "since": "2026-11-10T09:00:00Z", "commit": strenv(COMMIT), "arches": "aarch64"}' "$yml"
  run wait_out "$yml" "$work" x86_64 "$work/PKGBUILD"
  [ "$status" -eq 0 ]
  [ "$output" = "aarch64"$'\n'"$AUR_BASE" ]
  while read -r rc cmd text; do
    refuse_cmd "$cmd" "$text" "$rc"
    run wait_out "$yml" "$work" x86_64 "$work/PKGBUILD"
    [ "$status" -eq 1 ]
    rm "$MOCK_DIR/$cmd"
  done <<<$'1 awk arch = /{print\n1 sed #.*//\n2 grep source_aarch64['

  # Clones without the commit give no arches
  yq -i '.arch_wait.commit = "0123456789012345678901234567890123456789"' "$yml"
  run wait_out "$yml" "$work" x86_64 "$work/PKGBUILD"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  fail_git 'cat-file -e'
  run wait_out "$yml" "$work" x86_64 "$work/PKGBUILD"
  [ "$status" -eq 1 ]
}

@test "publish-pkg: writes arch_out from a lost push under a later push of the version" {
  local yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml" work="$TEST_TMPDIR/aur-work-jdk-temurin-ea-bin"
  setup_arch_prepare
  COMMIT="$AUR_BASE" yq -i '.arch_wait = {"version": "28+23", "since": "2026-11-10T09:00:00Z", "commit": strenv(COMMIT), "arches": "aarch64"}' "$yml"
  cp "$yml" "$TEST_TMPDIR/yml.before"
  archive_missing aarch64 28+23
  prepare_arch 28+23 aarch64
  run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out aarch64
  [ "$status" -eq 0 ]
  cp "$TEST_TMPDIR/yml.before" "$yml"
  mv "$TEST_TMPDIR/out" "$TEST_TMPDIR/out-first"
  # Someone pushes the version again with another pkgdesc before the next run
  git -C "$work" pull -q --ff-only "$AUR_REMOTE" master
  sed -i 's/early access JDK/early access JDK build/' "$work/PKGBUILD" "$work/.SRCINFO"
  git -C "$work" -c user.name=aur -c user.email=aur@example.invalid -c commit.gpgsign=false commit -qam 28+23
  git -C "$work" push -q "$AUR_REMOTE" master
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  refuse_cmd grep 'arch\+?=' 2
  run publish_pkg jdk-temurin-ea-bin 28+23 "$TEST_TMPDIR/out/jdk-temurin-ea-bin"
  [ "$status" -eq 1 ]
  cmp "$yml" "$TEST_TMPDIR/yml.before"
  rm "$MOCK_DIR/grep"
  run publish_pkg jdk-temurin-ea-bin 28+23 "$TEST_TMPDIR/out/jdk-temurin-ea-bin"
  [ "$status" -eq 2 ]
  [ "$(pkg_get "$yml" '.arch_out | to_entries | map(.key + "=" + .value) | join(" ")')" = "aarch64=$AUR_BASE" ]
  [ "$(pkg_get "$yml" 'has("arch_wait")')" = false ]
}

# The AUR takes a .SRCINFO that lags its PKGBUILD, and check-arch.sh refuses a commit of
# arch_out whose .SRCINFO does not build the arch
@test "publish-pkg: writes to arch_out only the arches the .SRCINFO of the commit builds" {
  local yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml" work="$TEST_TMPDIR/aur-work-jdk-temurin-ea-bin"
  setup_arch_prepare
  arch_srcinfo "$work/.SRCINFO" 28+22 x86_64 aarch64 riscv64
  git -C "$work" -c user.name=aur -c user.email=aur@example.invalid -c commit.gpgsign=false commit -qam 28+22
  git -C "$work" push -q "$AUR_REMOTE" master
  AUR_BASE=$(git -C "$AUR_REMOTE" rev-parse HEAD)
  COMMIT="$AUR_BASE" yq -i '.arch_wait = {"version": "28+23", "since": "2026-11-10T09:00:00Z", "commit": strenv(COMMIT), "arches": "aarch64 powerpc64le"}' "$yml"
  cp "$yml" "$TEST_TMPDIR/yml.before"
  archive_missing aarch64 28+23
  archive_missing powerpc64le 28+23
  prepare_arch 28+23 "aarch64 powerpc64le"
  run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out "aarch64 powerpc64le"
  [ "$status" -eq 0 ]
  [ "$(pkg_get "$yml" '.arch_out | to_entries | map(.key + "=" + .value) | join(" ")')" = "aarch64=$AUR_BASE" ]
  # The same on a sync after a lost YAML commit
  cp "$TEST_TMPDIR/yml.before" "$yml"
  mv "$TEST_TMPDIR/out" "$TEST_TMPDIR/out-first"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  run publish_pkg jdk-temurin-ea-bin 28+23 "$TEST_TMPDIR/out/jdk-temurin-ea-bin"
  [ "$status" -eq 4 ]
  [ "$(pkg_get "$yml" '.arch_out | to_entries | map(.key + "=" + .value) | join(" ")')" = "aarch64=$AUR_BASE" ]
}

@test "publish-pkg: drops an arch that comes back at a new version from arch_out" {
  local yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml"
  setup_arch_prepare x86_64 powerpc64le riscv64
  prepare_arch 28+24 ""
  run publish_pkg jdk-temurin-ea-bin 28+24 "$PREPARED" --arch-out ""
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" log -1 --format=%s)" = "28+24 release from webpage-scrape" ]
  [ "$(pkg_get "$yml" 'has("arch_out")')" = false ]
  [ "$(pkg_get "$yml" .current)" = "28+24" ]
  [ "$(pkg_get "$yml" .last_updated)" = "$(date -u +%Y-%m-%d)" ]
}

@test "publish-pkg: drops the arch that an own push put back on the sync of its lost YAML commit" {
  local yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml"
  setup_arch_prepare x86_64 powerpc64le riscv64
  cp "$yml" "$TEST_TMPDIR/yml.before"
  prepare_arch 28+24 ""
  run publish_pkg jdk-temurin-ea-bin 28+24 "$PREPARED" --arch-out ""
  [ "$status" -eq 0 ]
  cp "$TEST_TMPDIR/yml.before" "$yml"
  mv "$TEST_TMPDIR/out" "$TEST_TMPDIR/out-first"
  prepare_arch 28+25 ""
  run publish_pkg jdk-temurin-ea-bin 28+25 "$PREPARED" --arch-out ""
  [ "$status" -eq 5 ]
  [ "$(pkg_get "$yml" '[.current, has("arch_out")] | join(" ")')" = "28+24 false" ]
}

@test "publish-pkg: adds an arch to the version the AUR has with its own message and keeps last_updated" {
  local yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml"
  setup_arch_prepare x86_64 powerpc64le riscv64
  yq -i '.last_updated = "2026-11-01"' "$yml"
  prepare_arch 28+23 ""
  run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out ""
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" log -1 --format=%s)" = "Add aarch64 to 28+23" ]
  [ "$(pkg_get "$yml" 'has("arch_out")')" = false ]
  [ "$(pkg_get "$yml" .last_updated)" = "2026-11-01" ]
}

@test "publish-pkg: keeps the commit of an arch that stays out" {
  local yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml" first
  setup_arch_prepare x86_64 powerpc64le
  first=$(pkg_get "$yml" .arch_out.riscv64)
  archive_missing riscv64 28+24
  prepare_arch 28+24 riscv64
  run publish_pkg jdk-temurin-ea-bin 28+24 "$PREPARED" --arch-out riscv64
  [ "$status" -eq 0 ]
  grep -qx "arch=('x86_64' 'aarch64' 'powerpc64le')" < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  [ "$(pkg_get "$yml" '.arch_out | to_entries | map(.key + "=" + .value) | join(" ")')" = "riscv64=$first" ]
}

@test "publish-pkg: drops an arch that arch=() of the AUR names again when the AUR has the update" {
  local yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml"
  setup_arch_prepare
  COMMIT="$AUR_BASE" yq -i '.arch_out.aarch64 = strenv(COMMIT)' "$yml"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+22 --arch-out "" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  run publish_pkg jdk-temurin-ea-bin 28+22 "$ARCH_OUT_DIR" --arch-out ""
  [ "$status" -eq 2 ]
  [ "$(pkg_get "$yml" 'has("arch_out")')" = false ]
}

# Maintainers who drop an arch for good drop its source_<arch> too, so it has nothing to
# come back with
@test "publish-pkg: drops an arch from arch_out once the AUR PKGBUILD has no source of it" {
  local yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml" work="$TEST_TMPDIR/aur-work-jdk-temurin-ea-bin"
  setup_arch_prepare x86_64 powerpc64le riscv64
  sed -i '/^source_aarch64=/d; /^depends_aarch64=/d' "$work/PKGBUILD"
  git -C "$work" -c user.name=aur -c user.email=aur@example.invalid -c commit.gpgsign=false commit -qam "drop aarch64"
  git -C "$work" push -q "$AUR_REMOTE" master
  AUR_BASE=$(git -C "$AUR_REMOTE" rev-parse HEAD)
  prepare_arch 28+24 aarch64
  run publish_pkg jdk-temurin-ea-bin 28+24 "$PREPARED" --arch-out aarch64
  [ "$status" -eq 0 ]
  grep -qx "arch=('x86_64' 'powerpc64le' 'riscv64')" < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  grep -qx 'pkgver=28+24' < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  [ "$(pkg_get "$yml" 'has("arch_out")')" = false ]
}

@test "publish-pkg: writes no arch_out on a sync for an arch the AUR PKGBUILD has no source of" {
  local yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml" work="$TEST_TMPDIR/aur-work-jdk-temurin-ea-bin"
  setup_arch_prepare
  COMMIT="$AUR_BASE" yq -i '.arch_wait = {"version": "28+23", "since": "2026-11-10T09:00:00Z", "commit": strenv(COMMIT), "arches": "aarch64"}' "$yml"
  arch_pkgbuild "$work/PKGBUILD" 28+23 x86_64 powerpc64le riscv64
  sed -i '/^source_aarch64=/d; /^depends_aarch64=/d' "$work/PKGBUILD"
  arch_srcinfo "$work/.SRCINFO" 28+23 x86_64 powerpc64le riscv64
  git -C "$work" -c user.name=aur -c user.email=aur@example.invalid -c commit.gpgsign=false \
    commit -qam "28+23 release from webpage-scrape"
  git -C "$work" push -q "$AUR_REMOTE" master
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  run publish_pkg jdk-temurin-ea-bin 28+23 "$TEST_TMPDIR/out/jdk-temurin-ea-bin"
  [ "$status" -eq 2 ]
  [ "$(pkg_get "$yml" 'has("arch_out")')" = false ]
  [ "$(pkg_get "$yml" 'has("arch_wait")')" = false ]
}

# arch_wait comes from the YAML, which a pull request can change
@test "publish-pkg: writes no arch_out on a sync from an arch_wait of another version or form" {
  local yml="$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml" wait
  setup_arch_prepare
  archive_missing aarch64 28+23
  prepare_arch 28+23 aarch64
  run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out aarch64
  [ "$status" -eq 0 ]
  mv "$TEST_TMPDIR/out" "$TEST_TMPDIR/out-first"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  for wait in '{"version": "28+22", "commit": strenv(C), "arches": "aarch64"}' \
    '{"version": "28+23", "commit": "HEAD~1", "arches": "aarch64"}' \
    '{"version": "28+23", "commit": strenv(C), "arches": "aarch64 x86_64"}'; do
    yq -i 'del(.arch_out)' "$yml"
    C="$AUR_BASE" yq -i ".arch_wait = $wait | .arch_wait.since = \"2026-11-10T09:00:00Z\"" "$yml"
    run publish_pkg jdk-temurin-ea-bin 28+23 "$TEST_TMPDIR/out/jdk-temurin-ea-bin"
    [ "$status" -eq 2 ]
    [ "$(pkg_get "$yml" 'has("arch_out")')" = false ] || {
      echo "taken: $wait"
      return 1
    }
  done
}

@test "publish-pkg: drops arch_wait after a push without --arch-out" {
  setup_publish
  yq -i '.arch_wait = {"version": "1.1.0", "since": "2026-11-10T09:00:00Z"}' "$TEST_TMPDIR/packages/demo.yml"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" 'has("arch_wait")')" = false ]
}

@test "publish-pkg: takes the files of the AUR when no arch moves at the version the AUR has" {
  setup_arch_prepare x86_64 powerpc64le riscv64
  run "$TEST_TMPDIR/scripts/update-pkg.sh" jdk-temurin-ea-bin 28+23 --arch-out aarch64 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  yq -i '.current = "28+22"' "$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml"
  run publish_pkg jdk-temurin-ea-bin 28+23 "$ARCH_OUT_DIR" --arch-out aarch64
  [ "$status" -eq 2 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml" .current)" = "28+23" ]
}

@test "publish-pkg: refuses a changed arch line without --arch-out" {
  setup_arch_prepare
  archive_missing aarch64 28+23
  prepare_arch 28+23 aarch64
  run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' changes lines outside 'pkgver', 'pkgrel' and checksums"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "publish-pkg: puts an arch out back at a new version" {
  setup_arch_prepare x86_64 powerpc64le riscv64
  prepare_arch 28+24 ""
  run publish_pkg jdk-temurin-ea-bin 28+24 "$PREPARED" --arch-out ""
  [ "$status" -eq 0 ]
  grep -qx "arch=('x86_64' 'aarch64' 'powerpc64le' 'riscv64')" < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  grep -qx $'\tdepends_aarch64 = zlib' < <(git -C "$AUR_REMOTE" show HEAD:.SRCINFO)
  grep -qxF $'\tsource_aarch64 = '"$(arch_source_url aarch64 28+24)" < <(git -C "$AUR_REMOTE" show HEAD:.SRCINFO)
}

@test "publish-pkg: puts an arch out back at the version the AUR has, with its pkgrel" {
  setup_arch_prepare x86_64 powerpc64le riscv64
  prepare_arch 28+23 ""
  run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out ""
  [ "$status" -eq 0 ]
  grep -qx 'pkgver=28+23' < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  grep -qx 'pkgrel=1' < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  grep -qx "arch=('x86_64' 'aarch64' 'powerpc64le' 'riscv64')" < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  grep -qxF $'\tsource_aarch64 = '"$(arch_source_url aarch64 28+23)" < <(git -C "$AUR_REMOTE" show HEAD:.SRCINFO)
}

@test "publish-pkg: refuses an arch put back with a raised pkgrel" {
  setup_arch_prepare x86_64 powerpc64le riscv64
  prepare_arch 28+23 ""
  sed -i 's/^pkgrel=1$/pkgrel=2/' "$PREPARED/PKGBUILD"
  sed -i 's/^\tpkgrel = 1$/\tpkgrel = 2/' "$PREPARED/.SRCINFO"
  run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out ""
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' has pkgrel=2, expected 1"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "publish-pkg: refuses the files of the AUR when an arch has to come back" {
  setup_arch_prepare x86_64 powerpc64le riscv64
  PREPARED=$ARCH_OUT_DIR
  mkdir -p "$PREPARED"
  git -C "$AUR_REMOTE" show HEAD:PKGBUILD >"$PREPARED/PKGBUILD"
  git -C "$AUR_REMOTE" show HEAD:.SRCINFO >"$PREPARED/.SRCINFO"
  echo "$AUR_BASE" >"$PREPARED/base"
  run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out ""
  [ "$status" -eq 1 ]
  [[ "$output" == *"The prepared files are those of the AUR, without the change of arch=() to x86_64 aarch64 powerpc64le riscv64"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "publish-pkg: refuses an arch put back with other lines than its commit has" {
  local -a edits=(
    's/^\tdepends_aarch64 = zlib$/\tdepends_aarch64 = zlib-evil/'
    's|^\(\tsource_aarch64 = \)https://github.com|\1https://evil.example|'
    '/^\tdepends_aarch64 = /d'
    's/^\(\tsha256sums_aarch64 = \).*/\1SKIP/'
  )
  local -a reasons=(
    "Prepared '.SRCINFO' puts aarch64 back with depends_aarch64 = zlib-evil in pkgbase = jdk-temurin-ea-bin, expected depends_aarch64 = zlib"
    "Prepared '.SRCINFO' puts aarch64 back with source_aarch64 = https://evil.example/"
    "Prepared '.SRCINFO' has 3 lines of aarch64, the commit of 'arch_out.aarch64' has 4"
    "Prepared '.SRCINFO' puts aarch64 back with sha256sums_aarch64 = SKIP in pkgbase = jdk-temurin-ea-bin, expected sha256sums_aarch64 = a checksum"
  )
  local i
  setup_arch_prepare x86_64 powerpc64le riscv64
  prepare_arch 28+24 ""
  cp "$PREPARED/.SRCINFO" "$TEST_TMPDIR/SRCINFO.prepared"
  for i in "${!edits[@]}"; do
    sed "${edits[$i]}" "$TEST_TMPDIR/SRCINFO.prepared" >"$PREPARED/.SRCINFO"
    run publish_pkg jdk-temurin-ea-bin 28+24 "$PREPARED" --arch-out ""
    [ "$status" -eq 1 ] && [[ "$output" == *"${reasons[$i]}"* ]] || {
      echo "taken: ${edits[$i]}"
      return 1
    }
  done
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "publish-pkg: refuses a line of an arch put back in another section than its commit has" {
  setup_arch_prepare x86_64 powerpc64le riscv64
  prepare_arch 28+24 ""
  awk '/^\tsha256sums_aarch64 = / { moved = $0; next } { print } /^pkgname = / { print moved }' \
    "$PREPARED/.SRCINFO" >"$TEST_TMPDIR/SRCINFO.moved"
  cp "$TEST_TMPDIR/SRCINFO.moved" "$PREPARED/.SRCINFO"
  run publish_pkg jdk-temurin-ea-bin 28+24 "$PREPARED" --arch-out ""
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' puts aarch64 back with sha256sums_aarch64 = $(arch_sum aarch64 28+24) in pkgname = jdk-temurin-ea-bin, expected "*" in pkgbase = jdk-temurin-ea-bin"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "publish-pkg: refuses an arch put back with other checksum arrays than its commit has" {
  setup_arch_prepare x86_64 powerpc64le riscv64
  prepare_arch 28+24 ""
  sed -i "s/^sha256sums_aarch64=(.*/sha256sums_aarch64=('SKIP')/" "$PREPARED/PKGBUILD"
  sed -i 's/^\tsha256sums_aarch64 = .*/\tsha256sums_aarch64 = SKIP/' "$PREPARED/.SRCINFO"
  run publish_pkg jdk-temurin-ea-bin 28+24 "$PREPARED" --arch-out ""
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' puts aarch64 back with other checksum arrays than the commit of 'arch_out.aarch64'"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "publish-pkg: refuses an arch to put back whose commit is not in the AUR repo" {
  local gone
  gone=$(printf 'c%.0s' {1..40})
  setup_arch_prepare x86_64 powerpc64le riscv64
  prepare_arch 28+24 ""
  GONE="$gone" yq -i '.arch_out.aarch64 = strenv(GONE)' "$TEST_TMPDIR/packages/jdk-temurin-ea-bin.yml"
  run publish_pkg jdk-temurin-ea-bin 28+24 "$PREPARED" --arch-out ""
  [ "$status" -eq 1 ]
  [[ "$output" == *"The commit of 'arch_out.aarch64' is not in the AUR repo: $gone"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "publish-pkg: refuses an --arch-out of another form" {
  setup_arch_prepare
  archive_missing aarch64 28+23
  prepare_arch 28+23 aarch64
  for value in 'aarch64;x' x86_64 'aarch64 x86_64'; do
    run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out "$value"
    [ "$status" -eq 1 ]
    [[ "$output" == *"'--arch-out' must name arches other than 'x86_64', separated by single spaces"* ]]
  done
  run publish_pkg jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out
  [ "$status" -eq 1 ]
  [[ "$output" == *"'--arch-out' needs a list of arches, which may be empty"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "verify-pkg: needs a list after --arch-out" {
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.0.0 "$TEST_TMPDIR/out/demo" --arch-out
  [ "$status" -eq 1 ]
  [[ "$output" == *"'--arch-out' needs a list of arches, which may be empty"* ]]
}

@test "_git_source_sum: refuses a fetched source that git archive cannot read" {
  local url=https://example.com/demo.git fragment=tag=v1.1.0
  setup_verify
  mkdir "$TEST_TMPDIR/downloads"
  git init -q --bare "$TEST_TMPDIR/downloads/$(printf '%s#%s' "$url" "$fragment" | sha256sum | cut -d' ' -f1).git"
  run _git_source_sum "demo::git+$url#$fragment" sha256 "$TEST_TMPDIR/aur-work-demo" "$TEST_TMPDIR/downloads"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Could not archive v1.1.0 of $url"* ]]
}

@test "verify-pkg: checks an update without the arches of --arch-out and downloads none of theirs" {
  setup_arch_prepare
  archive_missing aarch64 28+23
  prepare_arch 28+23 aarch64
  mock_arch_downloads
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out aarch64
  [ "$status" -eq 0 ]
  grep -qxF "$(arch_source_url riscv64 28+23)" "$TEST_TMPDIR/downloads.log"
  run ! grep -q aarch64 "$TEST_TMPDIR/downloads.log"
}

@test "verify-pkg: refuses an --arch-out that names x86_64 and downloads nothing" {
  setup_arch_prepare
  archive_missing aarch64 28+23
  prepare_arch 28+23 aarch64
  mock_arch_downloads
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" jdk-temurin-ea-bin 28+23 "$PREPARED" --arch-out x86_64
  [ "$status" -eq 1 ]
  [[ "$output" == *"'--arch-out' must name arches other than 'x86_64', separated by single spaces: 'x86_64'"* ]]
  [ ! -s "$TEST_TMPDIR/downloads.log" ]
}

# Helper: write demo at version $4 with asset value $5 and arches $3 to PKGBUILD $1 and .SRCINFO $2; the
# code %2F of its aarch64 source stands in url= with $6=url, and in the source line otherwise
write_code_files() {
  local arch src sum base="https://example.org/team%2Farm" url="https://example.org"
  local ref="$base"
  local -a arches sums=() lines=()
  read -ra arches <<<"$3"
  # shellcheck disable=SC2016
  [[ "$6" != url ]] || url="$base" ref='$url'
  for arch in "${arches[@]}"; do
    src="https://example.org/x64/b$5/demo-$4.tar.gz"
    [[ "$arch" != aarch64 ]] || src="$base/b$5/demo-$4.tar.gz"
    sum=$(printf 'source of %s\n' "$src" | sha256sum | cut -d' ' -f1)
    sums+=("sha256sums_$arch=('$sum')")
    lines+=($'\t'"source_$arch = $src" $'\t'"sha256sums_$arch = $sum")
  done
  # shellcheck disable=SC2016
  printf '%s\n' 'pkgname=demo' "pkgver=$4" 'pkgrel=1' "_b=$5" "arch=($3)" "url=\"$url\"" \
    'source_x86_64=("https://example.org/x64/b${_b}/demo-${pkgver}.tar.gz")' \
    "source_aarch64=(\"$ref"'/b${_b}/demo-${pkgver}.tar.gz")' "${sums[@]}" 'package() {' '  :' '}' >"$1"
  {
    printf '%s\n' 'pkgbase = demo' $'\tpkgver = '"$4" $'\tpkgrel = 1' $'\turl = '"$url"
    printf '\tarch = %s\n' "${arches[@]}"
    printf '%s\n' "${lines[@]}" '' 'pkgname = demo'
  } >"$2"
}

# Helper: update demo from 1.0 with asset value 2 to 1.1 with asset value 3, from the check of the arches to
# the push, with its code where $1 of write_code_files says; with $2=out, aarch64 is in arch_out
update_with_code() {
  local srcinfo work="$TEST_TMPDIR/aur-work-demo" out="$TEST_TMPDIR/out/demo"
  create_test_package demo github-tag "upstream:
  project: owner/repo
  asset_regex: '^x_(.+)\$'
  asset_var: _b
current: '1.0'
current_asset: '2'"
  write_code_files "$OLD" "$TEST_TMPDIR/old.SRCINFO" "x86_64 aarch64" 1.0 2 "$1"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  if [[ "${2:-}" == out ]]; then
    COMMIT="$AUR_BASE" yq -i '.arch_out.aarch64 = strenv(COMMIT)' "$TEST_TMPDIR/packages/demo.yml"
    write_code_files "$work/PKGBUILD" "$work/.SRCINFO" x86_64 1.0 2 "$1"
    git -C "$work" -c user.name=aur -c user.email=aur@example.invalid -c commit.gpgsign=false commit -qam out
    git -C "$work" push -q "$AUR_REMOTE" master
  fi

  mock_heads
  echo 'https://example.org/team%3Farm/b3/demo-1.1.tar.gz' >"$TEST_TMPDIR/missing"
  run --separate-stderr "$TEST_TMPDIR/scripts/check-arch.sh" demo 1.1 --asset 3
  [ "$status" -eq 0 ]
  [ -z "${output%%$'\n'*}" ]

  write_code_files "$NEW" "$TEST_TMPDIR/new.SRCINFO" "x86_64 aarch64" 1.1 3 "$1"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  printf '#!/usr/bin/env bash\ncat %q >PKGBUILD\n' "$NEW" >"$MOCK_DIR/updpkgsums"
  chmod +x "$MOCK_DIR/updpkgsums"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1 --asset 3 --arch-out "" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  mock_downloads
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1 "$out" --asset 3 --arch-out ""
  echo "$output"
  [ "$status" -eq 0 ]
  run publish_pkg demo 1.1 "$out" --asset 3 --arch-out ""
  echo "$output"
  [ "$status" -eq 0 ]

  grep -qxF 'arch=(x86_64 aarch64)' < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  srcinfo=$(git -C "$AUR_REMOTE" show HEAD:.SRCINFO)
  [[ "$srcinfo" == *$'\tsource_x86_64 = https://example.org/x64/b3/demo-1.1.tar.gz\n'* ]]
  [[ "$srcinfo" == *$'\tsource_aarch64 = https://example.org/team%2Farm/b3/demo-1.1.tar.gz\n'* ]]
}

@test "publish-pkg: pushes an asset update whose source line holds the old value in a percent code" {
  update_with_code source
}

@test "publish-pkg: pushes an asset update whose url= holds the old value in a percent code" {
  update_with_code url
}

@test "publish-pkg: puts an arch back whose source line holds the old asset value in a percent code" {
  update_with_code source out
}

@test "publish-pkg: puts an arch back whose url= holds the old asset value in a percent code" {
  update_with_code url out
}

@test "verify-pkg: downloads the archive of an arch that comes back" {
  setup_arch_prepare x86_64 powerpc64le riscv64
  prepare_arch 28+24 ""
  mock_arch_downloads
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" jdk-temurin-ea-bin 28+24 "$PREPARED" --arch-out ""
  [ "$status" -eq 0 ]
  grep -qxF "$(arch_source_url aarch64 28+24)" "$TEST_TMPDIR/downloads.log"
}

@test "verify-pkg: refuses a checksum of an arch that comes back that its archive does not have" {
  setup_arch_prepare x86_64 powerpc64le riscv64
  prepare_arch 28+24 ""
  sed -i "s/$(arch_sum aarch64 28+24)/$H1/" "$PREPARED/PKGBUILD" "$PREPARED/.SRCINFO"
  mock_arch_downloads
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" jdk-temurin-ea-bin 28+24 "$PREPARED" --arch-out ""
  [ "$status" -eq 1 ]
  [[ "$output" == *"sha256sums_aarch64 of $(arch_source_url aarch64 28+24) is $H1, the source has $(arch_sum aarch64 28+24)"* ]]
}

# === check-all.sh --prepare and --publish ===

# Helper: replace a script with a stub that logs its arguments to
# $TEST_TMPDIR/<script>.args and exits with the given code
# Usage: stub_script <script name> <exit code> [stderr text]
stub_script() {
  rm -f "$TEST_TMPDIR/scripts/$1"
  cat >"$TEST_TMPDIR/scripts/$1" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$TEST_TMPDIR/$1.args"
[[ -n "${3:-}" ]] && echo "${3:-}" >&2
exit $2
EOF
  chmod +x "$TEST_TMPDIR/scripts/$1"
}

@test "check-all --prepare: prepares the versions the check run found and hands over the statuses" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  create_test_package "older" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'
allow_downgrade: true"
  echo "new_version: 2.1.0" >"$TEST_TMPDIR/.status/pkg"
  echo "available_downgrade: 0.9.0" >"$TEST_TMPDIR/.status/older"
  stub_script check-update.sh 1 "strategy ran"
  stub_script update-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/check-update.sh.args" ]
  grep -qx "pkg 2.1.0 --prepare $TEST_TMPDIR/out/prepared" "$TEST_TMPDIR/update-pkg.sh.args"
  grep -qx "older 0.9.0 --prepare $TEST_TMPDIR/out/prepared" "$TEST_TMPDIR/update-pkg.sh.args"
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "new_version: 2.1.0" ]
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "new_version: 2.1.0" ]
  [ "$(cat "$TEST_TMPDIR/out/status/older")" = "available_downgrade: 0.9.0" ]
  [ "$(failed_statuses "$TEST_TMPDIR/out/status")" = "0" ]
}

@test "check-all --prepare: keeps the other statuses of the check run" {
  create_test_package "fine" "github-release" "upstream:
  project: owner/repo
current: '2.0.0'"
  create_test_package "broken" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  create_test_package "unchecked" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  echo "up_to_date" >"$TEST_TMPDIR/.status/fine"
  echo "check_failed: API down" >"$TEST_TMPDIR/.status/broken"
  stub_script update-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/update-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/out/status/fine")" = "up_to_date" ]
  [ "$(cat "$TEST_TMPDIR/out/status/broken")" = "check_failed: API down" ]
  [ "$(cat "$TEST_TMPDIR/out/status/unchecked")" = "check_failed: not checked before '--prepare'" ]
  [ "$(failed_statuses "$TEST_TMPDIR/out/status")" = "2" ]
}

@test "check-all --prepare: prepares no downgrade the check run skipped" {
  create_test_package "older" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  echo "downgrade_skipped: 0.9.0" >"$TEST_TMPDIR/.status/older"
  stub_script update-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/update-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/out/status/older")" = "downgrade_skipped: 0.9.0" ]
  [ "$(failed_statuses "$TEST_TMPDIR/out/status")" = "0" ]
}

@test "check-all --prepare: prepares no version jump the check run skipped" {
  create_test_package "jumpy" "github-release" "upstream:
  project: owner/repo
current: '13'"
  echo "jump_skipped: 2026102100" >"$TEST_TMPDIR/.status/jumpy"
  stub_script update-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/update-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/out/status/jumpy")" = "jump_skipped: 2026102100" ]
  [ "$(failed_statuses "$TEST_TMPDIR/out/status")" = "0" ]
}

@test "check-all --prepare: prepares no update the check run held" {
  create_test_package "held" "github-release" "upstream:
  project: owner/repo
current: 28+25
alerts:
  - when: major
    hold: true
    note: Raise makedepends java-environment to 28"
  echo "held: 29+1" >"$TEST_TMPDIR/.status/held"
  stub_script update-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/update-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/out/status/held")" = "held: 29+1" ]
  [ "$(failed_statuses "$TEST_TMPDIR/out/status")" = "0" ]
}

# Every kind with a version reaches vercmp and the alerts of --prepare
@test "check-all --prepare: fails a checked status of any kind whose version is unsafe" {
  local kind
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  stub_script update-pkg.sh 0
  for kind in new_version available_downgrade new_build downgrade_skipped jump_skipped held pending; do
    echo "$kind"
    checked_status pkg "$kind: 2.0](https://evil.example)"
    run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
    [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "check_failed: invalid status from the check run" ]
  done
  [ ! -e "$TEST_TMPDIR/update-pkg.sh.args" ]
}

@test "check-all --prepare: prepares no update the check run left in its cooldown" {
  create_test_package "pkg-git" "git-latest" "upstream:
  type: github
  project: owner/repo
current: r2378.06ea49d"
  echo "cooldown: 2026-11-12" >"$TEST_TMPDIR/.status/pkg-git"
  stub_script update-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/update-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/out/status/pkg-git")" = "cooldown: 2026-11-12" ]
  [ "$(failed_statuses "$TEST_TMPDIR/out/status")" = "0" ]
}

@test "check-all --prepare: records a failed preparation" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  echo "new_version: 2.0.0" >"$TEST_TMPDIR/.status/pkg"
  stub_script update-pkg.sh 1 "audit failed"
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "update_failed: audit failed" ]
}

# Helper: write the status that the check job hands over for a package
# Usage: checked_status <package> <status>
checked_status() {
  printf '%s\n' "$2" >"$TEST_TMPDIR/.status/$1"
}

@test "check-all --publish: publishes the version the check run found, runs no strategy and keeps the checked statuses" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  create_test_package "other" "github-release" "upstream:
  project: owner/repo
current: '2.0.0'"
  checked_status pkg "new_version: 2.0.0"
  checked_status other "up_to_date"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script check-update.sh 1 "strategy ran"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/check-update.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/publish-pkg.sh.args")" = "pkg 2.0.0 $TEST_TMPDIR/out/prepared/pkg" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "updated: 2.0.0" ]
  [ "$(cat "$TEST_TMPDIR/.status/other")" = "up_to_date" ]
}

# The status job of the attempt that pushed may not have run, and the notice of an alert
# opens for the status of a push
@test "check-all --publish: reports the push of an earlier attempt of the run as a push" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script publish-pkg.sh 4
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "updated: 2.0.0" ]
}

@test "check-all --publish: hands the commit time of a synced push to _synced" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  echo 2026-12-10T03:30:00Z >"$TEST_TMPDIR/out/prepared/pkg/synced"
  stub_script publish-pkg.sh 4
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/_synced")" = "pkg"$'\t'"2026-12-10T03:30:00Z" ]
  # Other text names no time
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  echo "2026-12-10 03:30" >"$TEST_TMPDIR/out/prepared/pkg/synced"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -s "$TEST_TMPDIR/.status/_synced" ]
  # The prepare container writes the prepared files, so links there name no time
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  echo 2026-12-10T03:30:00Z >"$TEST_TMPDIR/time"
  ln -sf "$TEST_TMPDIR/time" "$TEST_TMPDIR/out/prepared/pkg/synced"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -s "$TEST_TMPDIR/.status/_synced" ]
}

# Exit code 5 syncs an own push of another version, whose notice and event come from this run, and the next run
# finds the version again
@test "check-all --publish: reports the synced push of a lost YAML commit, with its commits of others" {
  local line yml="$TEST_TMPDIR/packages/pkg.yml"
  line=$'1.5.0-1\t'"$(printf '3%.0s' {1..40})"$'\tJane Doe\tFix the desktop file'
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  printf '%s\n' "$line" >"$TEST_TMPDIR/out/prepared/pkg/others"
  echo 2026-12-10T03:30:00Z >"$TEST_TMPDIR/out/prepared/pkg/synced"
  stub_script publish-pkg.sh 5
  sed -i "\$i yq -i '.current = \"1.5.0\"' '$yml'" "$TEST_TMPDIR/scripts/publish-pkg.sh"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "updated: 1.5.0" ]
  [ "$(cat "$TEST_TMPDIR/.status/_others")" = "pkg"$'\t'"$line" ]
  [ "$(cat "$TEST_TMPDIR/.status/_synced")" = "pkg"$'\t'"2026-12-10T03:30:00Z" ]
  # Own pushes of an older version are downgrades
  yq -i '.current = "1.0.0"' "$yml"
  sed -i 's/"1\.5\.0"/"0.9.0"/' "$TEST_TMPDIR/scripts/publish-pkg.sh"
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "downgrade: 0.9.0" ]
}

# The next run fires the alerts between the synced version and the update
@test "check-all --publish: names the alerts up to the synced version of a lost YAML commit" {
  local yml="$TEST_TMPDIR/packages/pkg.yml"
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'
alerts:
  - from: '1.2.0'
    note: Version 1.2 moves the data
  - from: '2.0.0'
    note: Version 2 drops the old config"
  create_test_package "held" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'
alerts:
  - from: '2.0.0'
    hold: true
    note: Version 2 needs a hand edit"
  checked_status pkg "new_version: 2.0.0"
  checked_status held "held: 2.0.0"
  printf '%s\n' $'held\thold\tVersion 2 needs a hand edit' >"$TEST_TMPDIR/.status/_alerts"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script publish-pkg.sh 5
  sed -i "\$i yq -i '.current = \"1.5.0\"' '$yml'" "$TEST_TMPDIR/scripts/publish-pkg.sh"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "updated: 1.5.0" ]
  [ "$(cat "$TEST_TMPDIR/.status/_alerts")" = $'held\thold\tVersion 2 needs a hand edit\npkg\tnotice\tVersion 1.2 moves the data' ]
}

@test "check-all --publish: hands the commits of others under a push to _others, and none of a failed push" {
  local line
  line=$'2.0.0-1\t'"$(printf '3%.0s' {1..40})"$'\tJane Doe\tFix the desktop file'
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  printf '%s\n' "$line" >"$TEST_TMPDIR/out/prepared/pkg/others"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/_others")" = "pkg"$'\t'"$line" ]
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  printf '%s\n' "$line" >"$TEST_TMPDIR/out/prepared/pkg/others"
  stub_script publish-pkg.sh 1 "push failed"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ -f "$TEST_TMPDIR/.status/_others" ]
  [ ! -s "$TEST_TMPDIR/.status/_others" ]
  # Exit code 4 reports the push of an earlier attempt, and its list with it
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  printf '%s\n' "$line" >"$TEST_TMPDIR/out/prepared/pkg/others"
  stub_script publish-pkg.sh 4
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/_others")" = "pkg"$'\t'"$line" ]
  # Exit code 2 syncs a version that no push of aurtomator left without its YAML, and lists nothing
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  printf '%s\n' "$line" >"$TEST_TMPDIR/out/prepared/pkg/others"
  stub_script publish-pkg.sh 2
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "up_to_date" ]
  [ ! -s "$TEST_TMPDIR/.status/_others" ]
}

@test "check-all --publish: keeps a moved source that the check run gave without verify" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "moved: 1.0.0"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "moved: 1.0.0" ]
}

@test "check-all --publish: keeps a failed check" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '2.0.0'"
  checked_status pkg "check_failed: API down"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "check_failed: API down" ]
  [ "$(failed_statuses "$TEST_TMPDIR/.status")" = "1" ]
}

# Packages the check loop did not reach keep their issues and their row in the journal
@test "check-all --publish: keeps a package the check run left unchecked" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "unchecked: the check ran out of its 20 minutes in this run"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "unchecked: the check ran out of its 20 minutes in this run" ]
  [ "$(failed_statuses "$TEST_TMPDIR/.status")" = "0" ]
}

# The issues of the file name stay open, its arch issue included, and the arches out of the YAML name no package
@test "check-all --publish: keeps the failed check of a YAML under another name and lists its file name alone" {
  local sha
  sha=$(printf 'a%.0s' {1..40})
  create_test_package "good" "github-release" "upstream:
  project: owner/repo
current: '2.0'
arch_out:
  aarch64: '$sha'"
  printf "name: old-name\nstrategy: github-release\nupstream:\n  project: owner/repo\ncurrent: '3.0'\narch_out:\n  aarch64: '%s'\n" \
    "$sha" >"$TEST_TMPDIR/packages/renamed.yml"
  checked_status good up_to_date
  checked_status renamed "check_failed: packages/renamed.yml: name 'old-name' must equal the file name"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/renamed")" = "check_failed: packages/renamed.yml: name 'old-name' must equal the file name" ]
  [ "$(cat "$TEST_TMPDIR/.status/_without")" = $'good\t2.0\taarch64\nrenamed' ]
  # File names that name no package give no line
  mv "$TEST_TMPDIR/packages/renamed.yml" "$TEST_TMPDIR/packages/Renamed.yml"
  checked_status good up_to_date
  checked_status Renamed "check_failed: packages/Renamed.yml: name 'old-name' must equal the file name"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/_without")" = $'good\t2.0\taarch64' ]
}

@test "check-all --publish: keeps the failed check of a YAML that is a link and lists none of its arches out" {
  create_test_package "real" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'
arch_out:
  aarch64: '$(printf 'a%.0s' {1..40})'"
  mv "$TEST_TMPDIR/packages/real.yml" "$TEST_TMPDIR/outside.yml"
  ln -s "$TEST_TMPDIR/outside.yml" "$TEST_TMPDIR/packages/real.yml"
  # The jobs hand builder such a YAML as a link to itself
  ln -s loop.yml "$TEST_TMPDIR/packages/loop.yml"
  checked_status real "check_failed: packages/real.yml is a link, and the runs read regular files alone"
  checked_status loop "check_failed: packages/loop.yml is a link, and the runs read regular files alone"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/real")" = "check_failed: packages/real.yml is a link, and the runs read regular files alone" ]
  [ "$(cat "$TEST_TMPDIR/.status/loop")" = "check_failed: packages/loop.yml is a link, and the runs read regular files alone" ]
  grep -qx loop "$TEST_TMPDIR/.status/_packages"
  [ ! -s "$TEST_TMPDIR/.status/_without" ]
}

# The check run fails such files, and the other packages keep their records
@test "check-all --publish: writes _without past a YAML it cannot read" {
  local sha
  sha=$(printf 'a%.0s' {1..40})
  create_test_package "good" "github-release" "upstream:
  project: owner/repo
current: '2.0'
arch_out:
  aarch64: '$sha'"
  printf 'name: [bad\n' >"$TEST_TMPDIR/packages/bad.yml"
  printf 'name: odd\nstrategy: github-release\nupstream:\n  project: owner/repo\ncurrent: 1.0\narch_out: 5\n' >"$TEST_TMPDIR/packages/odd.yml"
  checked_status good up_to_date
  checked_status bad "check_failed: packages/bad.yml: name '' must equal the file name"
  checked_status odd up_to_date
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/_without")" = $'good\t2.0\taarch64\nbad' ]
  [ "$(cat "$TEST_TMPDIR/.status/bad")" = "check_failed: packages/bad.yml: name '' must equal the file name" ]
  [ "$(cat "$TEST_TMPDIR/.status/odd")" = "up_to_date" ]
}

# Servers write the stderr of git, and the issue steps read a status once for each open issue.
# The issue shows the status with its line of the cut.
@test "check-all: keeps the last 3900 bytes of a long error" {
  local long
  long=$(printf 'x%.0s' {1..10000})
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  stub_script check-update.sh 1 "${long}END"
  run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$TEST_TMPDIR/.status/pkg")" = "check_failed: [first 6104 bytes cut]" ]
  [ "$(tail -n 1 "$TEST_TMPDIR/.status/pkg")" = "${long:0:3896}END" ]
  [ "$(wc -l <"$TEST_TMPDIR/.status/pkg")" -eq 2 ]
  run failure_issue_body "$TEST_TMPDIR/.status/pkg" https://example.invalid/run
  [[ "$output" == *$'```\n[first 6104 bytes cut]\n'* ]]
}

@test "check-all: cuts a long error between two characters" {
  local long kept
  long=$(printf 'é%.0s' {1..3000})
  kept=$(printf 'é%.0s' {1..1949})
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  stub_script check-update.sh 1 "$long"
  run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$TEST_TMPDIR/.status/pkg")" = "check_failed: [first 2102 bytes cut]" ]
  [ "$(tail -n 1 "$TEST_TMPDIR/.status/pkg")" = "$kept" ]
  iconv -f UTF-8 -t UTF-8 "$TEST_TMPDIR/.status/pkg" >/dev/null
}

# PKGBUILD code of prepare can write that status
@test "check-all --publish: keeps the last 3900 bytes of a long handed update failure" {
  local long
  long=$(printf 'x%.0s' {1..10000})
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/status"
  printf 'update_failed: %sEND\n' "$long" >"$TEST_TMPDIR/out/status/pkg"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(head -n 1 "$TEST_TMPDIR/.status/pkg")" = "update_failed: [first 6119 bytes cut]" ]
  [ "$(tail -n 1 "$TEST_TMPDIR/.status/pkg")" = "${long:0:3896}END" ]
}

@test "check-all --publish: takes the reason of a check that failed in prepare" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/status"
  echo "check_failed: https://pypi.org/pypi/flaky/1.0/json: The requested URL returned error: 503" >"$TEST_TMPDIR/out/status/pkg"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "update_failed: https://pypi.org/pypi/flaky/1.0/json: The requested URL returned error: 503" ]
}

# The check run fired the rules on the same versions, so prepare takes its lines
@test "check-all --prepare: asks PyPI nothing for the alert rules of the check run" {
  create_test_package "flaky-bin" "pypi" "upstream:
  registry: flaky
current: '1.0'
alerts:
  - requires: changed"
  checked_status flaky-bin "new_version: 3.2.1"
  stub_script update-pkg.sh 0
  export CURL_ARGS_LOG="$TEST_TMPDIR/curl-args"
  : >"$CURL_ARGS_LOG"
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/flaky-bin")" = "new_version: 3.2.1" ]
  [ "$(cat "$TEST_TMPDIR/update-pkg.sh.args")" = "flaky-bin 3.2.1 --prepare $TEST_TMPDIR/out/prepared" ]
  run grep -c pypi.org "$CURL_ARGS_LOG"
  [ "$output" = 0 ]
}

@test "check-all --publish: prints the error of publish-pkg.sh without control characters" {
  local esc
  esc=$(printf '\033')
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script publish-pkg.sh 1 "refused ${esc}[2K"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [[ "$output" == *"refused  [2K"* ]]
  [[ "$output" != *"$esc"* ]]
}

# awk compares two fields that look like numbers as numbers, and 1e2 and 100 are both 100
@test "check-all --verify and --publish: take the asset value of their own package" {
  local name
  for name in 1e2 100; do
    create_test_package "$name" "github-release" "upstream:
  project: owner/repo
  asset_regex: '^pkg_(.+)\\.tar\\.gz\$'
  asset_var: _pkg
current: '1.0.0'
current_asset: '1.0.0-a'"
  done
  checked_status 1e2 "new_version: 2.0.0"
  checked_status 100 up_to_date
  printf '1e2\t2.0.0-a\n100\t9.9-z\n' >"$TEST_TMPDIR/.status/_assets"
  mkdir -p "$TEST_TMPDIR/out/prepared/1e2"
  stub_script verify-pkg.sh 0
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/verify-pkg.sh.args")" = "1e2 2.0.0 $TEST_TMPDIR/out/prepared/1e2 --asset 2.0.0-a" ]
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/publish-pkg.sh.args")" = "1e2 2.0.0 $TEST_TMPDIR/out/prepared/1e2 --asset 2.0.0-a" ]
}

@test "check-all --verify and --publish: take the arch record of their own package" {
  local name
  for name in 1e2 100; do
    create_test_package "$name" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'
arch_out:
  aarch64: '$(printf 'a%.0s' {1..40})'"
  done
  checked_status 1e2 "new_version: 2.0.0"
  checked_status 100 up_to_date
  printf '1e2\t2.0.0\taarch64\t\n100\t9.9\taarch64\t\n' >"$TEST_TMPDIR/.status/_arches"
  mkdir -p "$TEST_TMPDIR/out/prepared/1e2"
  stub_script verify-pkg.sh 0
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/verify-pkg.sh.args")" = "1e2 2.0.0 $TEST_TMPDIR/out/prepared/1e2 --arch-out aarch64" ]
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/publish-pkg.sh.args")" = "1e2 2.0.0 $TEST_TMPDIR/out/prepared/1e2 --arch-out aarch64" ]
}

# Errors and warnings of a check hold text of upstream, which a terminal acts on
@test "check-all: prints the error and the warnings of a check without control characters" {
  local esc
  esc=$(printf '\033')
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  stub_script check-update.sh 1 "boom ${esc}[2K${esc}[1;32mOK"
  run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Failed to check pkg: boom  [2K [1;32mOK"* ]]
  [[ "$output" != *"$esc"* ]]
  stub_script check-update.sh 0 "warning ${esc}[2K"
  run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"warning  [2K"* ]]
  [[ "$output" != *"$esc"* ]]
}

@test "check-all --publish: keeps the host of a failed check alone" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '2.0.0'"
  create_test_package "other" "github-release" "upstream:
  project: owner/repo
current: '2.0.0'"
  checked_status pkg "check_failed: API down"
  checked_status other "up_to_date"
  printf 'pkg\tapi.github.com\nother\tgithub.com\nghost\tgitlab.com\npkg\tGitHub.com x\n' >"$TEST_TMPDIR/.status/_hosts"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/_hosts")" = $'pkg\tapi.github.com' ]
}

# The host issues read _hosts also after a publish that its job stopped
@test "check-all --publish: writes _hosts before its first publish" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  create_test_package "failed" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  checked_status failed "check_failed: API down"
  printf 'failed\tapi.github.com\n' >"$TEST_TMPDIR/.status/_hosts"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  rm -f "$TEST_TMPDIR/scripts/publish-pkg.sh"
  printf '#!/usr/bin/env bash\ncat -- "%s/.status/_hosts" >"%s/hosts.seen" 2>&1\n' "$TEST_TMPDIR" "$TEST_TMPDIR" >"$TEST_TMPDIR/scripts/publish-pkg.sh"
  chmod +x "$TEST_TMPDIR/scripts/publish-pkg.sh"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/hosts.seen")" = $'failed\tapi.github.com' ]
  [ "$(cat "$TEST_TMPDIR/.status/_hosts")" = $'failed\tapi.github.com' ]
}

@test "check-all --publish: keeps a skipped downgrade and publishes nothing" {
  create_test_package "older" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status older "downgrade_skipped: 0.9.0"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/older")" = "downgrade_skipped: 0.9.0" ]
  [ "$(failed_statuses "$TEST_TMPDIR/.status")" = "0" ]
}

@test "check-all --publish: publishes no downgrade of a package that does not allow it" {
  create_test_package "older" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status older "available_downgrade: 0.9.0"
  mkdir -p "$TEST_TMPDIR/out/prepared/older"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/older")" = "downgrade_skipped: 0.9.0" ]
}

@test "check-all --publish: keeps a skipped version jump and publishes nothing" {
  create_test_package "jumpy" "github-release" "upstream:
  project: owner/repo
current: '13'"
  checked_status jumpy "jump_skipped: 2026102100"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/jumpy")" = "jump_skipped: 2026102100" ]
  [ "$(failed_statuses "$TEST_TMPDIR/.status")" = "0" ]
}

@test "check-all --publish: publishes no version jump of a package that does not allow it" {
  create_test_package "jumpy" "github-release" "upstream:
  project: owner/repo
current: '13'"
  checked_status jumpy "new_version: 2026102100"
  mkdir -p "$TEST_TMPDIR/out/prepared/jumpy"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/jumpy")" = "jump_skipped: 2026102100" ]
}

@test "check-all --prepare and --publish: carry the aurtomator release status of the check run" {
  echo "0.6.0" >"$TEST_TMPDIR/VERSION"
  echo "newer: 0.7.0" >"$TEST_TMPDIR/.status/_upstream"
  MOCK_UPSTREAM_TAG=fail run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/_upstream")" = "newer: 0.7.0" ]
  MOCK_UPSTREAM_TAG=fail run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/_upstream")" = "newer: 0.7.0" ]
}

@test "check-all --publish: drops an aurtomator release status it does not know" {
  local upstream
  for upstream in "newer: 0.7" "later: 0.7.0" "newer: 0.7.0 x" "x newer: 0.7.0"; do
    printf '%s\n' "$upstream" >"$TEST_TMPDIR/.status/_upstream"
    run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
    [ "$status" -eq 0 ]
    [ ! -e "$TEST_TMPDIR/.status/_upstream" ] || {
      echo "kept: $upstream"
      return 1
    }
  done
}

# The pin of a package with pin_from fits the release that the package of its project pushes
@test "check-all --publish: publishes a package with pin_from only after the push of its project" {
  local rc
  create_test_package "zensical-bin" "pypi" "upstream:
  registry: zensical
current: 0.0.74"
  create_test_package "python-zensical-ui" "pypi" "upstream:
  registry: zensical-ui
  pin_from: zensical
current: 0.0.41"
  mkdir -p "$TEST_TMPDIR/out/prepared/zensical-bin" "$TEST_TMPDIR/out/prepared/python-zensical-ui"
  for rc in 1 0; do
    checked_status zensical-bin "new_version: 0.1.3"
    checked_status python-zensical-ui "new_version: 0.0.43"
    rm -f "$TEST_TMPDIR/published" "$TEST_TMPDIR/scripts/publish-pkg.sh"
    cat >"$TEST_TMPDIR/scripts/publish-pkg.sh" <<EOF
#!/usr/bin/env bash
echo "\$1" >>"$TEST_TMPDIR/published"
[[ "\$1" != zensical-bin ]] || exit $rc
EOF
    chmod +x "$TEST_TMPDIR/scripts/publish-pkg.sh"
    run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
    [ "$status" -eq 0 ]
    if ((rc == 1)); then
      [ "$(cat "$TEST_TMPDIR/published")" = zensical-bin ]
      [[ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" == update_failed:* ]]
      [ "$(cat "$TEST_TMPDIR/.status/python-zensical-ui")" = "new_version: 0.0.43" ]
      [[ "$output" == *"python-zensical-ui: update 0.0.41 → 0.0.43 waits for the update of zensical-bin"* ]]
    else
      [ "$(cat "$TEST_TMPDIR/published")" = $'zensical-bin\npython-zensical-ui' ]
      [ "$(cat "$TEST_TMPDIR/.status/python-zensical-ui")" = "updated: 0.0.43" ]
    fi
  done
}

# Each status that leaves the newest release of the project in the AUR, or a dry run of it,
# lets the package with pin_from go
@test "check-all --publish: publishes a package with pin_from after each status of its project at the newest release" {
  local checked lines dry want
  while IFS='|' read -r checked lines dry want; do
    create_test_package "zensical-bin" "pypi" "upstream:
  registry: zensical
current: 0.0.74
${lines//;/$'\n'}"
    create_test_package "python-zensical-ui" "pypi" "upstream:
  registry: zensical-ui
  pin_from: zensical
current: 0.0.41"
    rm -rf "$TEST_TMPDIR/.status" "$TEST_TMPDIR/out" "$TEST_TMPDIR/publish-pkg.sh.args"
    mkdir -p "$TEST_TMPDIR/.status" "$TEST_TMPDIR/out/prepared/zensical-bin" "$TEST_TMPDIR/out/prepared/python-zensical-ui"
    checked_status zensical-bin "$checked"
    checked_status python-zensical-ui "new_version: 0.0.43"
    [[ "$checked" != arch_back:* ]] || printf 'zensical-bin\t0.0.74\t\t\n' >"$TEST_TMPDIR/.status/_arches"
    stub_script publish-pkg.sh 0
    run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out" ${dry:+--dry-run}
    [ "$status" -eq 0 ] && [ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" = "$want" ] &&
      grep -q '^python-zensical-ui 0\.0\.43 ' "$TEST_TMPDIR/publish-pkg.sh.args" || {
      echo "$checked${dry:+ with --dry-run}: $(cat "$TEST_TMPDIR/.status/zensical-bin"), $(cat "$TEST_TMPDIR/.status/python-zensical-ui")"
      return 1
    }
  done <<EOF
available_downgrade: 0.0.70|allow_downgrade: true||downgrade: 0.0.70
new_build: 0.0.74|||rebuilt: 0.0.74
arch_back: 0.0.74 aarch64|arch_out:;  aarch64: '$(printf 'a%.0s' {1..40})'||arch_added: 0.0.74 aarch64
new_version: 0.1.3||1|new_version: 0.1.3
new_build: 0.0.74||1|new_build: 0.0.74
arch_back: 0.0.74 aarch64|arch_out:;  aarch64: '$(printf 'a%.0s' {1..40})'|1|arch_back: 0.0.74 aarch64
EOF
}

@test "check-all --publish: keeps a held update and publishes nothing" {
  create_test_package "held" "github-release" "upstream:
  project: owner/repo
current: 28+25"
  checked_status held "held: 29+1"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/held")" = "held: 29+1" ]
  [ "$(failed_statuses "$TEST_TMPDIR/.status")" = "0" ]
}

@test "check-all --publish: keeps an update in its cooldown and publishes nothing" {
  create_test_package "pkg-git" "git-latest" "upstream:
  type: github
  project: owner/repo
current: r2378.06ea49d"
  checked_status pkg-git "cooldown: 2026-11-12"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg-git")" = "cooldown: 2026-11-12" ]
  [ "$(failed_statuses "$TEST_TMPDIR/.status")" = "0" ]
}

@test "check-all --prepare and --publish: fail a cooldown without a date" {
  create_test_package "pkg-git" "git-latest" "upstream:
  type: github
  project: owner/repo
current: r2378.06ea49d"
  checked_status pkg-git "cooldown: soon"
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/out/status/pkg-git")" = "check_failed: invalid status from the check run" ]
  # The prepare run wrote .status/ anew
  checked_status pkg-git "cooldown: soon"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg-git")" = "check_failed: invalid status from the check run" ]
}

@test "check-all --prepare and --publish: hold an update that is in its cooldown" {
  create_test_package "pkg-git" "git-latest" "upstream:
  type: github
  project: owner/repo
current: r2378.06ea49d
last_updated: '$(date -u +%F)'"
  checked_status pkg-git "new_version: r2391.1f3c2a7"
  stub_script update-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/update-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/out/status/pkg-git")" = "cooldown: $(date -u -d '7 days' +%F)" ]
  checked_status pkg-git "new_version: r2391.1f3c2a7"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg-git"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg-git")" = "cooldown: $(date -u -d '7 days' +%F)" ]
}

@test "check-all --publish: keeps a held update with the alert lines of the check run" {
  create_test_package "held" "github-release" "upstream:
  project: owner/repo
current: 28+25
alerts:
  - when: major
    note: Create the package for the old major
  - from: '29'
    hold: true
    note: Raise makedepends java-environment to 28"
  checked_status held "held: 29+1"
  printf '%s\n' $'held\tnotice\tCreate the package for the old major' $'other\thold\tNote of another package' \
    $'held\thold\tRaise makedepends java-environment to 28' >"$TEST_TMPDIR/.status/_alerts"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/held")" = "held: 29+1" ]
  [ "$(cat "$TEST_TMPDIR/.status/_alerts")" = $'held\tnotice\tCreate the package for the old major\nheld\thold\tRaise makedepends java-environment to 28' ]
}

# The job with the AUR key asks upstream nothing, so it evaluates no rule of a held update
@test "check-all --publish: takes the alert lines of a held update from the check run alone" {
  create_test_package "held" "github-release" "upstream:
  project: owner/repo
current: 28+25"
  checked_status held "held: 29+1"
  printf '%s\n' $'held\thold\tadds pathspec; drops deepmerge' >"$TEST_TMPDIR/.status/_alerts"
  export CURL_ARGS_LOG="$TEST_TMPDIR/curl-args"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/held")" = "held: 29+1" ]
  [ "$(cat "$TEST_TMPDIR/.status/_alerts")" = $'held\thold\tadds pathspec; drops deepmerge' ]
  [ ! -e "$CURL_ARGS_LOG" ]
}

@test "check-all --publish: asks PyPI nothing for a requires rule and keeps its notice from the check run" {
  create_test_package "zensical-bin" "pypi" "upstream:
  registry: zensical
current: 0.0.74
alerts:
  - requires: changed"
  checked_status zensical-bin "new_version: 0.1.3"
  printf '%s\n' $'zensical-bin\tnotice\tdrops deepmerge' >"$TEST_TMPDIR/.status/_alerts"
  mkdir -p "$TEST_TMPDIR/out/prepared/zensical-bin"
  export CURL_ARGS_LOG="$TEST_TMPDIR/curl-args"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/publish-pkg.sh.args")" = "zensical-bin 0.1.3 $TEST_TMPDIR/out/prepared/zensical-bin" ]
  [ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" = "updated: 0.1.3" ]
  [ "$(cat "$TEST_TMPDIR/.status/_alerts")" = $'zensical-bin\tnotice\tdrops deepmerge' ]
  [ ! -e "$CURL_ARGS_LOG" ]
}

# Helper: package zensical-bin of strategy pypi at 0.0.74, which the check run found at 0.1.3 and
# listed in _rules, with the file $1 that the rules job handed over, for 0.1.3 unless it starts with
# error, prepared unless $2 is unprepared
rules_package() {
  create_test_package "zensical-bin" "pypi" "upstream:
  registry: zensical
current: 0.0.74
alerts:
  - requires: changed
    hold: true"
  checked_status zensical-bin "new_version: 0.1.3"
  echo zensical-bin >"$TEST_TMPDIR/.status/_rules"
  # A publish before writes _alerts into the statuses that the next one reads
  rm -f "$TEST_TMPDIR/.status/_alerts"
  mkdir -p "$TEST_TMPDIR/out/rules"
  rm -f "$TEST_TMPDIR/out/rules/zensical-bin"
  [[ "${2:-}" == unprepared ]] || mkdir -p "$TEST_TMPDIR/out/prepared/zensical-bin"
  if [[ "$1" == error* ]]; then
    printf '%s' "$1" >"$TEST_TMPDIR/out/rules/zensical-bin"
  else
    printf 'version\t0.1.3\n%s' "$1" >"$TEST_TMPDIR/out/rules/zensical-bin"
  fi
}

# The rules job runs the requires rules beside prepare and verify, and publish applies their lines
@test "check-all --publish: holds an update on a line of the rules job and records its lines" {
  rules_package $'hold\tdrops deepmerge\nnotice\tadds pathspec\n'
  export CURL_ARGS_LOG="$TEST_TMPDIR/curl-args"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" = "held: 0.1.3" ]
  [ "$(cat "$TEST_TMPDIR/.status/_alerts")" = $'zensical-bin\thold\tdrops deepmerge\nzensical-bin\tnotice\tadds pathspec' ]
  [ ! -e "$CURL_ARGS_LOG" ]
  rules_package $'notice\tadds pathspec\n'
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" = "updated: 0.1.3" ]
  [ "$(cat "$TEST_TMPDIR/.status/_alerts")" = $'zensical-bin\tnotice\tadds pathspec' ]
}

# No package of _rules goes out without the lines of its rules
@test "check-all --publish: fails a package of _rules without a result of the rules job, or with its error" {
  stub_script publish-pkg.sh 0
  rules_package $'error\nzensical 0.1.3: PyPI holds no metadata that lists the requirements without running code\n'
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" = "check_failed: requires rules: zensical 0.1.3: PyPI holds no metadata that lists the requirements without running code" ]
  rules_package $'error\n'
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" = "check_failed: the rules job failed" ]
  # Each case starts from the statuses of the check run, since publish keeps a check_failed of them
  rules_package ""
  rm "$TEST_TMPDIR/out/rules/zensical-bin"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" = "check_failed: the rules job handed over no result" ]
  rules_package ""
  rm "$TEST_TMPDIR/out/rules/zensical-bin"
  printf 'version\t0.1.3\nnotice\telsewhere\n' >"$TEST_TMPDIR/elsewhere"
  ln -s "$TEST_TMPDIR/elsewhere" "$TEST_TMPDIR/out/rules/zensical-bin"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" = "check_failed: the rules job handed over no result" ]
  rules_package ""
  {
    printf 'version\t0.1.3\n'
    printf 'notice\tadds pathspec\n%.0s' {1..4096}
  } >"$TEST_TMPDIR/out/rules/zensical-bin"
  [ "$(stat -c %s "$TEST_TMPDIR/out/rules/zensical-bin")" -gt $((64 * 1024)) ]
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" = "check_failed: the rules job handed over no result" ]
  rules_package ""
  printf 'version\t0.1.3\nnotice\tadds\0pathspec\n' >"$TEST_TMPDIR/out/rules/zensical-bin"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" = "check_failed: the rules job handed over no result" ]
  # An attempt of the run before a check run that found another version
  rules_package ""
  printf 'version\t0.1.2\nnotice\tadds pathspec\n' >"$TEST_TMPDIR/out/rules/zensical-bin"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" = "check_failed: the rules job handed over no result" ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  # Packages off _rules need no result
  rules_package ""
  rm "$TEST_TMPDIR/out/rules/zensical-bin" "$TEST_TMPDIR/.status/_rules"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" = "updated: 0.1.3" ]
}

@test "check-all --publish: fails a package whose rules job handed over a line it cannot read" {
  stub_script publish-pkg.sh 0
  local line
  for line in $'later\tadds z' $'notice\tadds x\001y' $'notice\tadds x\ty' $'notice\tadds x\xc2\x9by'; do
    rules_package $'notice\tadds pathspec\n'"$line"$'\n'
    run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
    [ "$status" -eq 0 ]
    [ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" = "check_failed: the rules job handed over a line it cannot read" ]
  done
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
}

@test "check-all --publish: fails a package whose line of _alerts from the check run it cannot read" {
  stub_script publish-pkg.sh 0
  create_test_package "zensical-bin" "pypi" "upstream:
  registry: zensical
current: 0.0.74"
  mkdir -p "$TEST_TMPDIR/out/prepared/zensical-bin"
  checked_status zensical-bin "new_version: 0.1.3"
  printf '%s\n' $'zensical-bin\tnotice\tadds pathspec' $'zensical-bin\tnotice\tadds x\001y' >"$TEST_TMPDIR/.status/_alerts"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" = "check_failed: the check run handed over a line of _alerts it cannot read" ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  # Lines of another package fail that package alone
  checked_status zensical-bin "new_version: 0.1.3"
  printf '%s\n' $'zensical-bin\tnotice\tadds pathspec' $'other\tnotice\tadds x\001y' >"$TEST_TMPDIR/.status/_alerts"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" = "updated: 0.1.3" ]
  [ "$(cat "$TEST_TMPDIR/.status/_alerts")" = $'zensical-bin\tnotice\tadds pathspec' ]
}

# Prepare runs changed with hold against the AUR and fails on a hold, and its issue lists the notes
@test "check-all --publish: holds or records the lines of the rules job for a package that prepare dropped" {
  stub_script publish-pkg.sh 0
  rules_package $'notice\tadds pathspec\n' unprepared
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" = "update_failed: prepare and verify handed over no update" ]
  [ "$(cat "$TEST_TMPDIR/.status/_alerts")" = $'zensical-bin\tnotice\tadds pathspec' ]
  rules_package $'hold\tdrops deepmerge\n' unprepared
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" = "held: 0.1.3" ]
  [ "$(cat "$TEST_TMPDIR/.status/_alerts")" = $'zensical-bin\thold\tdrops deepmerge' ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
}

# The echo here prints no version once publish has recorded the lines of the hold
@test "check-all --publish: writes no held status without its version" {
  stub_script publish-pkg.sh 0
  rules_package $'hold\tdrops deepmerge\n' unprepared
  echo() {
    [[ "$*" != 0.1.3 || ! -s "$TEST_TMPDIR/.status/_alerts" ]] && builtin echo "$@"
  }
  export -f echo
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  unset -f echo
  [ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" = "held: 0.1.3" ]
}

# Companions run after the other packages, so they see the hold that publish writes
@test "check-all --publish: a companion waits for its project package that the rules job holds" {
  rules_package $'hold\tdrops deepmerge\n'
  create_test_package "python-zensical-ui" "pypi" "upstream:
  registry: zensical-ui
  pin_from: zensical
current: 0.0.41"
  checked_status python-zensical-ui "new_version: 0.0.43"
  mkdir -p "$TEST_TMPDIR/out/prepared/python-zensical-ui"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" = "held: 0.1.3" ]
  [ "$(cat "$TEST_TMPDIR/.status/python-zensical-ui")" = "held: 0.0.43" ]
  grep -qxF $'python-zensical-ui\twait\tWaits for the held update of zensical-bin' "$TEST_TMPDIR/.status/_alerts"
}

@test "check-all --publish: holds an update that the check run recorded a hold for" {
  create_test_package "zensical-bin" "pypi" "upstream:
  registry: zensical
current: 0.0.74
alerts:
  - requires: changed
    hold: true"
  checked_status zensical-bin "new_version: 0.1.3"
  printf '%s\n' $'zensical-bin\thold\tdrops deepmerge' >"$TEST_TMPDIR/.status/_alerts"
  mkdir -p "$TEST_TMPDIR/out/prepared/zensical-bin"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/zensical-bin")" = "held: 0.1.3" ]
}

@test "check-all --publish: keeps the wait line of a held package with pin_from" {
  create_test_package "python-zensical-ui" "pypi" "upstream:
  registry: zensical-ui
  pin_from: zensical
current: 0.0.41"
  checked_status python-zensical-ui "held: 0.0.43"
  printf '%s\n' $'python-zensical-ui\twait\tWaits for the held update of zensical-bin' >"$TEST_TMPDIR/.status/_alerts"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/python-zensical-ui")" = "held: 0.0.43" ]
  [ "$(cat "$TEST_TMPDIR/.status/_alerts")" = $'python-zensical-ui\twait\tWaits for the held update of zensical-bin' ]
}

@test "check-all --publish: fails a held package on a line of _alerts outside action and note" {
  create_test_package "held" "github-release" "upstream:
  project: owner/repo
current: 28+25"
  stub_script publish-pkg.sh 0
  local line
  for line in $'held\thold' $'held\tbogus\tNote' $'held\thold\tNote\textra' $'held\thold\t' $'held\tnotice\tRed \e[31mnote'; do
    checked_status held "held: 29+1"
    printf '%s\n' "$line" $'held\thold\tKept note' >"$TEST_TMPDIR/.status/_alerts"
    run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
    [ "$status" -eq 0 ]
    [ "$(cat "$TEST_TMPDIR/.status/held")" = "check_failed: the check run handed over a line of _alerts it cannot read" ]
  done
  # Lines of other packages
  checked_status held "held: 29+1"
  printf '%s\n' $' held\thold\tNote' $'heldx\thold\tNote' $'held\thold\tKept note' >"$TEST_TMPDIR/.status/_alerts"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/held")" = "held: 29+1" ]
  [ "$(cat "$TEST_TMPDIR/.status/_alerts")" = $'held\thold\tKept note' ]
}

@test "check-all --publish: publishes no update an alert with hold: true fires on" {
  create_test_package "held" "github-release" "upstream:
  project: owner/repo
current: 28+25
alerts:
  - when: major
    hold: true
    note: Raise makedepends java-environment to 28"
  checked_status held "new_version: 29+1"
  mkdir -p "$TEST_TMPDIR/out/prepared/held"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/held")" = "held: 29+1" ]
}

@test "check-all --publish: publishes an update an alert without hold fires on" {
  create_test_package "noted" "github-release" "upstream:
  project: owner/repo
current: 28+25
alerts:
  - when: major
    note: Create the package for the old major"
  checked_status noted "new_version: 29+1"
  mkdir -p "$TEST_TMPDIR/out/prepared/noted"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/publish-pkg.sh.args")" = "noted 29+1 $TEST_TMPDIR/out/prepared/noted" ]
  [ "$(cat "$TEST_TMPDIR/.status/noted")" = "updated: 29+1" ]
  [ "$(cat "$TEST_TMPDIR/.status/_alerts")" = $'noted\tnotice\tCreate the package for the old major' ]
}

@test "check-all --publish: marks a package the check run left out" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '2.0.0'"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "check_failed: not checked before --publish" ]
}

@test "check-all --publish: replaces a checked status the check run does not write" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '2.0.0'"
  checked_status pkg "update_failed: stale"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "check_failed: invalid status from the check run" ]
}

@test "check-all --publish: replaces a checked status with an unsafe version" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 1.0](https://evil.example)"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "check_failed: invalid status from the check run" ]
}

# --publish keeps these four kinds, and update-readme.sh puts their version
# into the package table
@test "check-all --publish: replaces a skipped, held or pending status with an unsafe version" {
  local kind
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  for kind in downgrade_skipped jump_skipped held pending; do
    echo "$kind"
    checked_status pkg "$kind: <b>2.0</b>"
    run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
    [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "check_failed: invalid status from the check run" ]
    checked_status pkg "$kind: 2.0"
    run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
    [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "$kind: 2.0" ]
  done
}

@test "check-all --publish: replaces a checked status with extra lines" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg $'new_version: 2.0.0\n| [x](https://evil.example) |'
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "check_failed: invalid status from the check run" ]
}

@test "check-all --publish: publishes only packages the check run found outdated" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "up_to_date"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "up_to_date" ]
}

@test "check-all --publish: records an outdated package without an update as failed" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "update_failed: prepare and verify handed over no update" ]
  [ "$(failed_statuses "$TEST_TMPDIR/.status")" = "1" ]
}

# The name pkg is a prefix of pkg2, so a match of part of a line counts
@test "check-all --publish: keeps the new version of a package the check run deferred" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  create_test_package "pkg2" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  checked_status pkg2 "new_version: 2.0.0"
  checked_status _deferred "pkg2"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg2")" = "new_version: 2.0.0" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "update_failed: prepare and verify handed over no update" ]
  [ "$(failed_statuses "$TEST_TMPDIR/.status")" = "1" ]
}

# Verify and the publish job write _unverified, and the jobs take no such file from prepare
@test "check-all --publish: keeps the new version of a package that verify did not reach" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  create_test_package "pkg2" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  checked_status pkg2 "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/status"
  echo pkg2 >"$TEST_TMPDIR/out/status/_unverified"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg2")" = "new_version: 2.0.0" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "update_failed: prepare and verify handed over no update" ]
  [ "$(failed_statuses "$TEST_TMPDIR/.status")" = "1" ]
  # A list behind a link counts for nothing
  mv "$TEST_TMPDIR/out/status/_unverified" "$TEST_TMPDIR/unverified"
  ln -s "$TEST_TMPDIR/unverified" "$TEST_TMPDIR/out/status/_unverified"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg2")" = "update_failed: prepare and verify handed over no update" ]
  # So does a list in a status directory that is a link
  rm "$TEST_TMPDIR/out/status/_unverified"
  mv "$TEST_TMPDIR/unverified" "$TEST_TMPDIR/out/status/_unverified"
  mv "$TEST_TMPDIR/out/status" "$TEST_TMPDIR/linked-status"
  ln -s "$TEST_TMPDIR/linked-status" "$TEST_TMPDIR/out/status"
  checked_status pkg2 "new_version: 2.0.0"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg2")" = "update_failed: prepare and verify handed over no update" ]
}

# PKGBUILD code of prepare can write the handed status, and bash drops a NUL from what it reads
@test "check-all --publish: takes no handed update failure with a NUL byte" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/status"
  printf 'update_failed: audit\0failed\n' >"$TEST_TMPDIR/out/status/pkg"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "update_failed: prepare and verify handed over no update" ]
}

# Publishes started past the budget would run into the 30 minutes of the publish job
@test "check-all --publish: keeps the new version of a package past its time budget" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script publish-pkg.sh 0
  run env AURTOMATOR_PUBLISH_BUDGET=0 "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "new_version: 2.0.0" ]
  [[ "$output" == *"pkg: 'publish' ran out of its 0 minutes in this run"* ]]
  [ "$(failed_statuses "$TEST_TMPDIR/.status")" = "0" ]
  # update-readme.sh runs after it in the same job
  run env AURTOMATOR_PUBLISH_BUDGET=600 AURTOMATOR_README_BUDGET=600 "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "new_version: 2.0.0" ]
}

@test "check-all --publish: keeps the new version of a package whose bound ends past the deadline of the job" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script publish-pkg.sh 0
  # 100 s and the 30 s of --kill-after end past a deadline 129 s ahead
  run env AURTOMATOR_UPDATE_TIMEOUT=100 AURTOMATOR_PUBLISH_DEADLINE=$((EPOCHSECONDS + 129)) \
    "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "new_version: 2.0.0" ]
  [ "$(failed_statuses "$TEST_TMPDIR/.status")" = "0" ]
  run env AURTOMATOR_UPDATE_TIMEOUT=100 AURTOMATOR_PUBLISH_DEADLINE=$((EPOCHSECONDS + 200)) \
    "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
}

@test "check-all --publish: fails a deadline that is no epoch second, and publishes nothing" {
  local deadline
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script publish-pkg.sh 0
  for deadline in soon 0 01700000000 1700000000000 -1700000000 '1700000000 '; do
    run env AURTOMATOR_PUBLISH_DEADLINE="$deadline" "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
    [ "$status" -eq 1 ] || {
      echo "taken: ${deadline@Q}"
      return 1
    }
  done
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
}

@test "check-all --publish: keeps the update failure the prepare run recorded" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/status"
  printf 'update_failed: audit failed\nline two\n' >"$TEST_TMPDIR/out/status/pkg"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = $'update_failed: audit failed\nline two' ]
}

# PKGBUILD code of prepare writes that status, and the records of a run split their lines at tabs
@test "check-all --publish: writes a space for each tab and control character of the handed update failure" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/status"
  printf 'update_failed: audit\tfailed\033[2K\nline two\n' >"$TEST_TMPDIR/out/status/pkg"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = $'update_failed: audit failed [2K\nline two' ]
}

@test "check-all --publish: takes no other status from the prepare run" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  create_test_package "other" "github-release" "upstream:
  project: owner/repo
current: '2.0.0'"
  checked_status pkg "new_version: 2.0.0"
  checked_status other "up_to_date"
  mkdir -p "$TEST_TMPDIR/out/status"
  echo "up_to_date" >"$TEST_TMPDIR/out/status/pkg"
  echo "check_failed: forged" >"$TEST_TMPDIR/out/status/other"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "update_failed: prepare and verify handed over no update" ]
  [ "$(cat "$TEST_TMPDIR/.status/other")" = "up_to_date" ]
}

@test "check-all --publish: records an AUR repo that moved after the prepare as a failed update" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script publish-pkg.sh 3 "The AUR repo of pkg moved since the prepare"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "update_failed: The AUR repo of pkg moved since the prepare" ]
  [ "$(failed_statuses "$TEST_TMPDIR/.status")" = "1" ]
}

@test "check-all --publish: records a refused publish" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script publish-pkg.sh 1 "changes lines outside pkgver"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "update_failed: changes lines outside pkgver" ]
  [ "$(failed_statuses "$TEST_TMPDIR/.status")" = "1" ]
}

@test "check-all --publish: ignores prepared directories of unknown packages" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '2.0.0'"
  checked_status pkg "up_to_date"
  mkdir -p "$TEST_TMPDIR/out/prepared/evil"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ ! -f "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ ! -f "$TEST_TMPDIR/.status/evil" ]
}

@test "check-all --publish: ignores a prepared directory that is a symlink" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/elsewhere/pkg" "$TEST_TMPDIR/out"
  ln -s "$TEST_TMPDIR/elsewhere" "$TEST_TMPDIR/out/prepared"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ ! -f "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "update_failed: prepare and verify handed over no update" ]
}

@test "check-all --publish: does not import statuses of names that are not packages" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '2.0.0'"
  checked_status pkg "up_to_date"
  mkdir -p "$TEST_TMPDIR/out/status"
  echo "update_failed: spoofed" >"$TEST_TMPDIR/out/status/evil"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ ! -e "$TEST_TMPDIR/.status/evil" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "up_to_date" ]
}

@test "check-all --publish: does not read a handed over status directory that is a symlink" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/elsewhere" "$TEST_TMPDIR/out"
  echo "update_failed: from elsewhere" >"$TEST_TMPDIR/elsewhere/pkg"
  ln -s "$TEST_TMPDIR/elsewhere" "$TEST_TMPDIR/out/status"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "update_failed: prepare and verify handed over no update" ]
}

@test "check-all --publish: does not follow symlinks among the handed over statuses" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  create_test_package "other" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  checked_status other "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg" "$TEST_TMPDIR/out/status"
  echo "update_failed: from a link" >"$TEST_TMPDIR/target-status"
  ln -s "$TEST_TMPDIR/target-status" "$TEST_TMPDIR/out/status/pkg"
  ln -s "$TEST_TMPDIR/target-status" "$TEST_TMPDIR/out/status/other"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/target-status")" = "update_failed: from a link" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "updated: 2.0.0" ]
  [ "$(cat "$TEST_TMPDIR/.status/other")" = "update_failed: prepare and verify handed over no update" ]
}

@test "check-all --publish: does not read a checked status that is a symlink" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  echo "new_version: 2.0.0" >"$TEST_TMPDIR/target-status"
  ln -s "$TEST_TMPDIR/target-status" "$TEST_TMPDIR/.status/pkg"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ ! -L "$TEST_TMPDIR/.status/pkg" ]
  [ "$(cat "$TEST_TMPDIR/target-status")" = "new_version: 2.0.0" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "check_failed: not checked before --publish" ]
}

@test "check-all --publish: replaces a status directory that is a symlink" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '2.0.0'"
  rm -rf "$TEST_TMPDIR/.status"
  mkdir -p "$TEST_TMPDIR/elsewhere"
  echo "new_version: 9.9.9" >"$TEST_TMPDIR/elsewhere/pkg"
  ln -s "$TEST_TMPDIR/elsewhere" "$TEST_TMPDIR/.status"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ ! -L "$TEST_TMPDIR/.status" ]
  [ -d "$TEST_TMPDIR/.status" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "check_failed: not checked before --publish" ]
  [ "$(ls -A "$TEST_TMPDIR/elsewhere")" = "pkg" ]
  [ "$(cat "$TEST_TMPDIR/elsewhere/pkg")" = "new_version: 9.9.9" ]
}

# === check-all.sh time budgets ===

# Helper: replace <script name> with a stub that starts a background sleep, records its pid in
# $TEST_TMPDIR/<script name>.child and hangs
hanging_script() {
  rm -f "$TEST_TMPDIR/scripts/$1"
  cat >"$TEST_TMPDIR/scripts/$1" <<EOF
#!/usr/bin/env bash
sleep 60 &
echo \$! >"$TEST_TMPDIR/$1.child"
sleep 60
EOF
  chmod +x "$TEST_TMPDIR/scripts/$1"
}

# Succeeds when the child that hanging_script started has ended. In a job
# container pid 1 never reaps an orphan, so an ended child can stay a zombie.
child_ended() {
  local state
  state=$(ps -o stat= -p "$(cat "$TEST_TMPDIR/$1.child")") || return 0
  [[ "$state" == Z* ]]
}

@test "check-all: a strategy that hangs fails after its time budget and the others go on" {
  create_test_package "slow" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  create_test_package "zzz" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  rm -f "$TEST_TMPDIR/scripts/check-update.sh"
  cat >"$TEST_TMPDIR/scripts/check-update.sh" <<EOF
#!/usr/bin/env bash
[[ "\$1" == "slow" ]] && exec "$TEST_TMPDIR/scripts/hang.sh"
exit 0
EOF
  chmod +x "$TEST_TMPDIR/scripts/check-update.sh"
  hanging_script hang.sh
  SECONDS=0
  AURTOMATOR_CHECK_TIMEOUT=1 run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$SECONDS" -lt 10 ]
  [ "$(cat "$TEST_TMPDIR/.status/slow")" = "check_failed: timed out after 1 s" ]
  [ "$(cat "$TEST_TMPDIR/.status/zzz")" = "up_to_date" ]
  child_ended hang.sh
}

@test "check-all: an asset lookup that hangs fails after the budget of a check and gets no second pass" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
  asset_regex: '^pkg_(.+)\\.tar\\.gz\$'
  asset_var: _pkg
current: '1.0.0'"
  hanging_script check-asset.sh
  SECONDS=0
  AURTOMATOR_CHECK_TIMEOUT=1 run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$SECONDS" -lt 10 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "check_failed: timed out after 1 s" ]
  [[ "$output" != *"again"* ]]
  child_ended check-asset.sh
}

@test "check-all --prepare: an update that hangs fails after its time budget" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  hanging_script update-pkg.sh
  SECONDS=0
  AURTOMATOR_UPDATE_TIMEOUT=1 run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$SECONDS" -lt 10 ]
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "update_failed: timed out after 1 s" ]
  child_ended update-pkg.sh
}

@test "check-all --verify: a verify that hangs fails after its time budget" {
  setup_check_verify
  hanging_script verify-pkg.sh
  SECONDS=0
  AURTOMATOR_UPDATE_TIMEOUT=1 run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$SECONDS" -lt 10 ]
  [ ! -e "$TEST_TMPDIR/out/prepared/pkg" ]
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "update_failed: timed out after 1 s" ]
  child_ended verify-pkg.sh
}

@test "check-all --verify: names the download of a verify that runs out of time" {
  setup_check_verify
  hanging_script hang.sh
  ln -sf "$TEST_TMPDIR/scripts/hang.sh" "$MOCK_DIR/curl"
  rm -f "$TEST_TMPDIR/scripts/verify-pkg.sh"
  printf '#!/usr/bin/env bash\nsource %q/scripts/lib.sh\n_source_sum https://example.com/pkg-2.0.0.AppImage sha256 %q %q\n' \
    "$TEST_TMPDIR" "$BATS_TEST_TMPDIR" "$BATS_TEST_TMPDIR" >"$TEST_TMPDIR/scripts/verify-pkg.sh"
  chmod +x "$TEST_TMPDIR/scripts/verify-pkg.sh"
  AURTOMATOR_UPDATE_TIMEOUT=1 run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "update_failed: https://example.com/pkg-2.0.0.AppImage: timed out after 1 s" ]
  child_ended hang.sh
}

# makepkg prints "  -> Downloading <file>..." before each download, and other lines after it
@test "check-all --prepare: names the file that makepkg downloads when an update runs out of time" {
  local last want
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  hanging_script hang.sh
  rm -f "$TEST_TMPDIR/scripts/update-pkg.sh"
  printf '#!/usr/bin/env bash\ncat %q\nexec %q/scripts/hang.sh\n' "$BATS_TEST_TMPDIR/makepkg.out" "$TEST_TMPDIR" \
    >"$TEST_TMPDIR/scripts/update-pkg.sh"
  chmod +x "$TEST_TMPDIR/scripts/update-pkg.sh"
  for last in "" "  -> Found pkg.desktop"; do
    printf '%s\n' "==> Retrieving sources..." "  -> Downloading pkg-2.0.0.AppImage..." ${last:+"$last"} \
      >"$BATS_TEST_TMPDIR/makepkg.out"
    want="update_failed: pkg-2.0.0.AppImage: timed out after 1 s"
    [[ -z "$last" ]] || want="update_failed: timed out after 1 s"
    checked_status pkg "new_version: 2.0.0"
    AURTOMATOR_UPDATE_TIMEOUT=1 run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
    [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "$want" ]
    child_ended hang.sh
  done
}

# makepkg prints the line in the translation of pacman-scripts that the locale gives
@test "check-all --prepare: names the file in the translated download line of makepkg" {
  grep -qix 'en_US.utf8' < <(locale -a) || locale_needed "no en_US.UTF-8 locale"
  [[ -e /usr/share/locale/de/LC_MESSAGES/pacman-scripts.mo ]] || locale_needed "no German translation of pacman-scripts"
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  hanging_script hang.sh
  printf '%s\n' 'source /usr/share/makepkg/util/message.sh' 'msg2 "$(gettext "Downloading %s...")" pkg-2.0.0.AppImage' \
    >"$BATS_TEST_TMPDIR/message.sh"
  # makepkg reads its libraries without the nounset that bashcov exports in SHELLOPTS
  LC_ALL=en_US.UTF-8 LANGUAGE=de TEXTDOMAIN=pacman-scripts TEXTDOMAINDIR=/usr/share/locale \
    env -u SHELLOPTS -u BASH_ENV bash "$BATS_TEST_TMPDIR/message.sh" >"$BATS_TEST_TMPDIR/makepkg.out"
  [[ "$(cat "$BATS_TEST_TMPDIR/makepkg.out")" != *Downloading* ]]
  [ "$(cat "$BATS_TEST_TMPDIR/makepkg.out")" = "  -> Lade pkg-2.0.0.AppImage herunter..." ]
  rm -f "$TEST_TMPDIR/scripts/update-pkg.sh"
  printf '#!/usr/bin/env bash\ncat %q\nexec %q/scripts/hang.sh\n' "$BATS_TEST_TMPDIR/makepkg.out" "$TEST_TMPDIR" \
    >"$TEST_TMPDIR/scripts/update-pkg.sh"
  chmod +x "$TEST_TMPDIR/scripts/update-pkg.sh"
  checked_status pkg "new_version: 2.0.0"
  LC_ALL=en_US.UTF-8 LANGUAGE=de AURTOMATOR_UPDATE_TIMEOUT=1 run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "update_failed: pkg-2.0.0.AppImage: timed out after 1 s" ]
  child_ended hang.sh
}

# Translations without %s leave no place for the file, and the check reads the English line
@test "check-all --prepare: names the file in the English download line when the translation has no %s" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  hanging_script hang.sh
  cat >"$MOCK_DIR/gettext" <<'EOF'
#!/usr/bin/env bash
if [[ "$1" == 'Downloading %s...' ]]; then
  echo 'Lade herunter...'
else
  printf '%s' "$1"
fi
EOF
  chmod +x "$MOCK_DIR/gettext"
  printf '  -> Downloading pkg-2.0.0.AppImage...\n' >"$BATS_TEST_TMPDIR/makepkg.out"
  rm -f "$TEST_TMPDIR/scripts/update-pkg.sh"
  printf '#!/usr/bin/env bash\ncat %q\nexec %q/scripts/hang.sh\n' "$BATS_TEST_TMPDIR/makepkg.out" "$TEST_TMPDIR" \
    >"$TEST_TMPDIR/scripts/update-pkg.sh"
  chmod +x "$TEST_TMPDIR/scripts/update-pkg.sh"
  checked_status pkg "new_version: 2.0.0"
  AURTOMATOR_UPDATE_TIMEOUT=1 run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "update_failed: pkg-2.0.0.AppImage: timed out after 1 s" ]
  child_ended hang.sh
}

@test "check-all --publish: a publish that hangs fails after its time budget" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  hanging_script publish-pkg.sh
  SECONDS=0
  AURTOMATOR_UPDATE_TIMEOUT=1 run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$SECONDS" -lt 10 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "update_failed: timed out after 1 s" ]
  child_ended publish-pkg.sh
}

# === check-all.sh second pass ===

# Helper: packages flaky and steady, a sleep that logs to $TEST_TMPDIR/sleeps, and a check-update.sh
# that logs to $TEST_TMPDIR/checks and exits for <package> with the next code, 0 otherwise
# Usage: flaky_check <package> [exit code]...
flaky_check() {
  local pkg="$1"
  shift
  create_test_package "flaky" "git-tag" "upstream:
  url: https://example.org/repo.git
current: '1.0.0'"
  create_test_package "steady" "git-tag" "upstream:
  url: https://example.org/repo.git
current: '1.0.0'"
  printf '%s\n' "$@" >"$TEST_TMPDIR/codes"
  rm -f "$TEST_TMPDIR/scripts/check-update.sh"
  cat >"$TEST_TMPDIR/scripts/check-update.sh" <<EOF
#!/usr/bin/env bash
echo "\$1" >>"$TEST_TMPDIR/checks"
[[ "\$1" == "$pkg" ]] || exit 0
rc=\$(head -1 "$TEST_TMPDIR/codes")
sed -i 1d "$TEST_TMPDIR/codes"
[[ -n "\$rc" ]] || exit 0
echo "API down" >&2
exit "\$rc"
EOF
  chmod +x "$TEST_TMPDIR/scripts/check-update.sh"
  printf '#!/usr/bin/env bash\necho "$1" >>"%s/sleeps"\n' "$TEST_TMPDIR" >"$MOCK_DIR/sleep"
  chmod +x "$MOCK_DIR/sleep"
}

@test "check-all: checks a package that failed again after a pause" {
  flaky_check flaky 1
  AURTOMATOR_RECHECK_DELAY=9 run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/checks")" = $'flaky\nsteady\nflaky' ]
  [ "$(cat "$TEST_TMPDIR/sleeps")" = "9" ]
  [ "$(cat "$TEST_TMPDIR/.status/flaky")" = "up_to_date" ]
  [ "$(failed_statuses "$TEST_TMPDIR/.status")" = "0" ]
  [[ "$output" == *"Checking 1 failed package(s) again in 9 s"* ]]
  [[ "$output" == *"Checked: 2, Updated: 0, Errors: 0"* ]]
}

@test "check-all: keeps a package that fails twice as failed" {
  flaky_check flaky 1 1
  run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/checks")" = $'flaky\nsteady\nflaky' ]
  [ "$(cat "$TEST_TMPDIR/.status/flaky")" = "check_failed: API down" ]
  [ "$(failed_statuses "$TEST_TMPDIR/.status")" = "1" ]
}

# Without network every check runs out of its budget, and a second pass
# would double the time of the job
@test "check-all: lists the packages for the issues of a package whose YAML is gone" {
  flaky_check flaky
  run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/_packages")" = $'flaky\nsteady' ]
}

# Its issues stay open, since its YAML is still there
@test "check-all: a YAML whose name differs from its file name fails its check and stays in _packages" {
  flaky_check flaky
  yq -i '.name = "other"' "$TEST_TMPDIR/packages/steady.yml"
  run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/steady")" = "check_failed: packages/steady.yml: name 'other' must equal the file name 'steady'" ]
  [ "$(cat "$TEST_TMPDIR/.status/_packages")" = $'flaky\nsteady' ]
}

# Hosts that answer slowly take the time of the packages after them
@test "check-all: starts no check after the time budget of the loop" {
  flaky_check flaky
  AURTOMATOR_CHECK_BUDGET=0 run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/checks" ]
  [ "$(cat "$TEST_TMPDIR/.status/flaky")" = "unchecked: the check ran out of its 0 minutes in this run" ]
  [ "$(cat "$TEST_TMPDIR/.status/steady")" = "unchecked: the check ran out of its 0 minutes in this run" ]
}

# Fetch GitLab tags of the workflow runs before check-all.sh, within the same budget
@test "check-all: takes the seconds that AURTOMATOR_CHECK_SPENT names from the time budget of the loop" {
  flaky_check flaky
  AURTOMATOR_CHECK_BUDGET=120 AURTOMATOR_CHECK_SPENT=120 run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/checks" ]
  [ "$(cat "$TEST_TMPDIR/.status/steady")" = "unchecked: the check ran out of its 2 minutes in this run" ]
  AURTOMATOR_CHECK_BUDGET=120 AURTOMATOR_CHECK_SPENT=60 run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/checks")" = $'flaky\nsteady' ]
}

# update-readme.sh runs after check-all.sh in the same 30 minutes of the job
@test "check-all: leaves the share of the README out of the time budget of the loop" {
  flaky_check flaky
  # Each read of the clock moves it 100 s on
  printf '%s\n' '#!/bin/sh' 'if [ "$*" = "-u +%s" ]; then' 'n=$(($(cat "$CLOCK" 2>/dev/null || echo 0) + 100))' \
    'echo "$n" >"$CLOCK"' 'echo "$n"' 'else exec /usr/bin/date "$@"; fi' >"$MOCK_DIR/date"
  chmod +x "$MOCK_DIR/date"
  CLOCK="$TEST_TMPDIR/clock" AURTOMATOR_CHECK_BUDGET=250 run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/checks")" = $'flaky\nsteady' ]
  rm "$TEST_TMPDIR/checks" "$TEST_TMPDIR/clock"
  CLOCK="$TEST_TMPDIR/clock" AURTOMATOR_CHECK_BUDGET=250 AURTOMATOR_README_BUDGET=100 run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/checks")" = flaky ]
  [ "$(cat "$TEST_TMPDIR/.status/steady")" = "unchecked: the check ran out of its 4 minutes in this run" ]
}

@test "check-all: checks no package again after the time budget of the loop" {
  flaky_check flaky 1
  # Each read of the clock moves it 100 s on
  printf '%s\n' '#!/bin/sh' 'if [ "$*" = "-u +%s" ]; then' 'n=$(($(cat "$CLOCK" 2>/dev/null || echo 0) + 100))' \
    'echo "$n" >"$CLOCK"' 'echo "$n"' 'else exec /usr/bin/date "$@"; fi' >"$MOCK_DIR/date"
  chmod +x "$MOCK_DIR/date"
  CLOCK="$TEST_TMPDIR/clock" AURTOMATOR_CHECK_BUDGET=150 run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/checks")" = flaky ]
  [ ! -e "$TEST_TMPDIR/sleeps" ]
  [ "$(cat "$TEST_TMPDIR/.status/steady")" = "unchecked: the check ran out of its 2 minutes in this run" ]
}

# Budgets that reach some of the packages leave the rest unchecked, and each run starts far from
# the start of the run before
@test "check-all: leaves no package unchecked in more than two runs in a row" {
  local i run missed=() unchecked=0
  for i in 0 1 2 3 4 5 6 7 8 9; do
    create_test_package "p$i" "git-tag" "upstream:
  url: https://example.org/repo.git
current: '1.0.0'"
    missed[i]=0
  done
  rm -f "$TEST_TMPDIR/scripts/check-update.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$TEST_TMPDIR/scripts/check-update.sh"
  chmod +x "$TEST_TMPDIR/scripts/check-update.sh"
  # Each read of the clock moves it 100 s on, so a budget of 650 s takes 6 checks
  printf '%s\n' '#!/bin/sh' 'if [ "$*" = "-u +%s" ]; then' 'n=$(($(cat "$CLOCK" 2>/dev/null || echo 0) + 100))' \
    'echo "$n" >"$CLOCK"' 'echo "$n"' 'else exec /usr/bin/date "$@"; fi' >"$MOCK_DIR/date"
  chmod +x "$MOCK_DIR/date"
  for run in $(seq 0 19); do
    echo 0 >"$TEST_TMPDIR/clock"
    CLOCK="$TEST_TMPDIR/clock" AURTOMATOR_CHECK_BUDGET=650 GITHUB_RUN_NUMBER=$run run "$TEST_TMPDIR/scripts/check-all.sh"
    [ "$status" -eq 0 ]
    for i in 0 1 2 3 4 5 6 7 8 9; do
      if [[ "$(cat "$TEST_TMPDIR/.status/p$i")" == unchecked:* ]]; then
        missed[i]=$((missed[i] + 1))
        unchecked=$((unchecked + 1))
      else
        missed[i]=0
      fi
      ((missed[i] <= 2)) || {
        echo "p$i unchecked in ${missed[i]} runs in a row up to run $run"
        return 1
      }
    done
  done
  [ "$unchecked" -eq 80 ]
}

@test "check-all: starts the check loop at another package in each run" {
  flaky_check flaky
  GITHUB_RUN_NUMBER=7 run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/checks")" = $'steady\nflaky' ]
  rm "$TEST_TMPDIR/checks"
  GITHUB_RUN_NUMBER="x[\$(touch $TEST_TMPDIR/pwned)]" run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/checks")" = $'flaky\nsteady' ]
  [ ! -e "$TEST_TMPDIR/pwned" ]
}

# bash runs $(...) in an array subscript of (( )), and reads 010 as octal
@test "check-all: refuses a time from the environment that is no whole number of seconds" {
  local name value
  flaky_check flaky
  for name in AURTOMATOR_CHECK_TIMEOUT AURTOMATOR_UPDATE_TIMEOUT AURTOMATOR_VERIFY_BUDGET \
    AURTOMATOR_CHECK_BUDGET AURTOMATOR_CHECK_SPENT AURTOMATOR_PUBLISH_BUDGET AURTOMATOR_RECHECK_DELAY \
    AURTOMATOR_README_BUDGET AURTOMATOR_REQUIREMENTS_BUDGET; do
    for value in "BASH_VERSINFO[\$(touch $TEST_TMPDIR/pwned)]" 010 1.5 -1 1000000 " 5"; do
      run env "$name=$value" "$TEST_TMPDIR/scripts/check-all.sh"
      [ "$status" -eq 1 ]
      [[ "$output" == *"'$name' must be a whole number of seconds from 0 to 999999: "* ]] || {
        echo "taken for $name: $value"
        return 1
      }
    done
  done
  [ ! -e "$TEST_TMPDIR/pwned" ]
  [ ! -e "$TEST_TMPDIR/checks" ]
  AURTOMATOR_CHECK_BUDGET=999999 run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
}

@test "aur_clone and aur_commit_push: refuse a pause from the environment that is no whole number of seconds" {
  local value
  for value in "BASH_VERSINFO[\$(touch $TEST_TMPDIR/pwned)]" 1.5; do
    AURTOMATOR_RETRY_DELAY=$value run aur_clone https://aur.archlinux.org/demo.git "$TEST_TMPDIR/clone"
    [ "$status" -eq 1 ]
    [[ "$output" == *"'AURTOMATOR_RETRY_DELAY' must be a whole number of seconds from 0 to 999999: "* ]]
    AURTOMATOR_RETRY_DELAY=$value run aur_commit_push "$TEST_TMPDIR/clone" 1.0 github-release
    [ "$status" -eq 1 ]
    [[ "$output" == *"'AURTOMATOR_RETRY_DELAY' must be a whole number of seconds from 0 to 999999: "* ]]
  done
  [ ! -e "$TEST_TMPDIR/clone" ]
  [ ! -e "$TEST_TMPDIR/pwned" ]
}

# Helper: a hook at $TEST_TMPDIR/hook.sh that logs each run to $TEST_TMPDIR/hooks.log, adds a line to the
# message it gets as prepare-commit-msg and exits 0, so every git call in the clone goes on past it; runs in
# the bare remote aur<n>.git, whose receive-pack stands in for the AUR server, are left out
write_logging_hook() {
  printf '#!/bin/sh\ncase "$(pwd)" in */aur[0-9].git) exit 0 ;; esac\necho "${0##*/} $* in $(pwd)" >>"%s/hooks.log"\n[ "${0##*/}" != prepare-commit-msg ] || printf "\\nChange-Id: I0123\\n" >>"$1"\nexit 0\n' \
    "$TEST_TMPDIR" >"$TEST_TMPDIR/hook.sh"
  chmod +x "$TEST_TMPDIR/hook.sh"
}

@test "aur_clone and aur_commit_push: run no hook of the git config of the user in the AUR clone" {
  local n=0 form event remote work fpr
  local events="post-checkout pre-commit prepare-commit-msg commit-msg post-commit post-rewrite pre-push reference-transaction post-index-change pre-auto-gc"
  # The signature amends the commit, and the amend runs post-rewrite
  export GNUPGHOME="$TEST_TMPDIR/gnupg"
  mkdir -m 0700 "$GNUPGHOME"
  gpg --batch --passphrase '' --pinentry-mode loopback --quick-gen-key 'Test Hooks <hooks@test>' ed25519 sign never 2>/dev/null
  fpr=$(gpg --batch --with-colons --list-keys hooks@test | awk -F: '$1 == "fpr" { print $10; exit }')
  write_logging_hook
  mkdir -p "$TEST_TMPDIR/hooks" "$TEST_TMPDIR/tpl/hooks"
  for event in $events; do
    cp "$TEST_TMPDIR/hook.sh" "$TEST_TMPDIR/hooks/$event"
    cp "$TEST_TMPDIR/hook.sh" "$TEST_TMPDIR/tpl/hooks/$event"
  done
  for form in hooksPath templateDir hookConfig; do
    n=$((n + 1))
    remote="$TEST_TMPDIR/aur$n.git" work="$TEST_TMPDIR/work$n"
    : >"$GIT_CONFIG_GLOBAL"
    git init -q -b master "$work"
    printf 'pkgname=x\npkgver=1\n' >"$work/PKGBUILD"
    git -C "$work" add PKGBUILD
    git -C "$work" -c user.name=a -c user.email=a@example.invalid commit -qm one
    git init -q --bare -b master "$remote"
    git -C "$work" push -q "$remote" master
    case "$form" in
      hooksPath) git config --global core.hooksPath "$TEST_TMPDIR/hooks" ;;
      templateDir) git config --global init.templateDir "$TEST_TMPDIR/tpl" ;;
      hookConfig)
        git config --global hook.probe.command "$TEST_TMPDIR/hook.sh"
        for event in $events; do
          git config --global --add hook.probe.event "$event"
        done
        ;;
    esac
    : >"$TEST_TMPDIR/hooks.log"
    # The clone and the checkout of update-pkg.sh, then the staged update
    aur_clone "file://$remote" "$TEST_TMPDIR/aur$n" --no-checkout
    git -C "$TEST_TMPDIR/aur$n" checkout -q HEAD -- .
    printf 'pkgname=x\npkgver=2\n' >"$TEST_TMPDIR/aur$n/PKGBUILD"
    git -C "$TEST_TMPDIR/aur$n" add PKGBUILD
    GPG_KEY_ID="$fpr" run aur_commit_push "$TEST_TMPDIR/aur$n" 2 test
    [ "$status" -eq 0 ]
    [ "$(git -C "$remote" log -1 --format=%B master)" = "2 release from test" ]
    [ "$(git -C "$remote" log -1 --format=%GF master)" = "$fpr" ]
    [ ! -s "$TEST_TMPDIR/hooks.log" ]
  done
}

@test "aur_clone: runs no core.fsmonitor program of the user in the AUR clone" {
  local work="$TEST_TMPDIR/work"
  git init -q -b master "$work"
  printf 'pkgname=x\n' >"$work/PKGBUILD"
  git -C "$work" add PKGBUILD
  git -C "$work" -c user.name=a -c user.email=a@example.invalid commit -qm one
  printf '#!/bin/sh\necho run >>"%s/monitor.log"\nexit 1\n' "$TEST_TMPDIR" >"$TEST_TMPDIR/monitor.sh"
  chmod +x "$TEST_TMPDIR/monitor.sh"
  git config --global core.fsmonitor "$TEST_TMPDIR/monitor.sh"
  aur_clone "file://$work" "$TEST_TMPDIR/aur"
  git -C "$TEST_TMPDIR/aur" status >/dev/null
  [ ! -e "$TEST_TMPDIR/monitor.log" ]
}

# Helper: a date whose first reading of epoch seconds gives 1000000 and every later one $1 seconds more
# Usage: clock_after <seconds>
clock_after() {
  rm -f "$TEST_TMPDIR/clock-read"
  cat >"$MOCK_DIR/date" <<EOF
#!/usr/bin/env bash
if [[ "\$*" == "-u +%s" ]]; then
  [[ -e "$TEST_TMPDIR/clock-read" ]] && echo $((1000000 + $1)) && exit 0
  : >"$TEST_TMPDIR/clock-read"
  echo 1000000
  exit 0
fi
exec /usr/bin/date "\$@"
EOF
  chmod +x "$MOCK_DIR/date"
}

@test "check-all: gives the check loop 20 minutes by default" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  rm -f "$TEST_TMPDIR/scripts/check-update.sh"
  printf '#!/usr/bin/env bash\necho 2.0.0\n' >"$TEST_TMPDIR/scripts/check-update.sh"
  chmod +x "$TEST_TMPDIR/scripts/check-update.sh"
  clock_after 1199
  run "$TEST_TMPDIR/scripts/check-all.sh"
  # bats shows these lines when the test fails, so a failure names the status it read
  printf '%s\n' "$output" "status of pkg: $(cat "$TEST_TMPDIR/.status/pkg" 2>&1)"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "new_version: 2.0.0" ]
  clock_after 1200
  run "$TEST_TMPDIR/scripts/check-all.sh"
  printf '%s\n' "$output" "status of pkg: $(cat "$TEST_TMPDIR/.status/pkg" 2>&1)"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "unchecked: the check ran out of its 20 minutes in this run" ]
}

# Helper: a date whose first reading of epoch seconds gives 1000000 and every later one 1000000 plus
# the seconds in $TEST_TMPDIR/clock, 1199, and a check-update.sh that prints $1 and sets them to 1200
# Usage: check_until_budget <version>
check_until_budget() {
  rm -f "$TEST_TMPDIR/clock-read"
  echo 1199 >"$TEST_TMPDIR/clock"
  cat >"$MOCK_DIR/date" <<EOF
#!/usr/bin/env bash
if [[ "\$*" == "-u +%s" ]]; then
  [[ -e "$TEST_TMPDIR/clock-read" ]] && echo \$((1000000 + \$(<"$TEST_TMPDIR/clock"))) && exit 0
  : >"$TEST_TMPDIR/clock-read"
  echo 1000000
  exit 0
fi
exec /usr/bin/date "\$@"
EOF
  chmod +x "$MOCK_DIR/date"
  rm -f "$TEST_TMPDIR/scripts/check-update.sh"
  cat >"$TEST_TMPDIR/scripts/check-update.sh" <<EOF
#!/usr/bin/env bash
echo 1200 >"$TEST_TMPDIR/clock"
echo "$1"
EOF
  chmod +x "$TEST_TMPDIR/scripts/check-update.sh"
}

# Helper: replace script $1 of scripts/ with one that logs its name to $TEST_TMPDIR/steps
fake_step() {
  rm -f "$TEST_TMPDIR/scripts/$1"
  printf '#!/usr/bin/env bash\necho %s >>"%s/steps"\n' "$1" "$TEST_TMPDIR" >"$TEST_TMPDIR/scripts/$1"
  chmod +x "$TEST_TMPDIR/scripts/$1"
}

# Steps that start after the budget would add their 120 s to the 20 minutes of the loop
@test "check-all: starts no alerts after the time budget of the loop" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'
alerts:
  - when: major
    hold: true
    note: Hand edit"
  check_until_budget 2.0.0
  run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "unchecked: the check ran out of its 20 minutes in this run" ]
  [[ "$output" == *"pkg: the check ran out of its 20 minutes in this run"* ]]
}

@test "check-all: starts no check of the asset value after the time budget of the loop" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
  asset_regex: 'app-([0-9]+)'
  asset_var: _app
current: '1.0.0'"
  check_until_budget ""
  fake_step check-asset.sh
  run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/steps" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "unchecked: the check ran out of its 20 minutes in this run" ]
}

@test "check-all: starts no check of the arches after the time budget of the loop" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'
arch_out:
  aarch64: '0123456789012345678901234567890123456789'"
  check_until_budget ""
  fake_step check-arch.sh
  run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/steps" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "unchecked: the check ran out of its 20 minutes in this run" ]
}

# The check of the arches comes after the alerts and before the requires rules, and it spends the budget
@test "check-all: starts no step of the requires rules after the time budget of the loop" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'
arch_out:
  aarch64: '0123456789012345678901234567890123456789'"
  check_until_budget 2.0.0
  printf '#!/usr/bin/env bash\necho 2.0.0\n' >"$TEST_TMPDIR/scripts/check-update.sh"
  rm -f "$TEST_TMPDIR/scripts/check-arch.sh"
  printf '#!/usr/bin/env bash\necho 1200 >"%s/clock"\n' "$TEST_TMPDIR" >"$TEST_TMPDIR/scripts/check-arch.sh"
  chmod +x "$TEST_TMPDIR/scripts/check-arch.sh"
  AURTOMATOR_REQUIREMENTS_BUDGET=0 run "$TEST_TMPDIR/scripts/check-all.sh" --rules-later
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "unchecked: the check ran out of its 20 minutes in this run" ]
}

@test "check-all: checks a package that ran out of its budget once" {
  flaky_check flaky 124
  run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/checks")" = $'flaky\nsteady' ]
  [ ! -e "$TEST_TMPDIR/sleeps" ]
  [ "$(cat "$TEST_TMPDIR/.status/flaky")" = "check_failed: timed out after 120 s" ]
}

@test "check-all: makes no pause when every check passed" {
  flaky_check flaky
  run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/checks")" = $'flaky\nsteady' ]
  [ ! -e "$TEST_TMPDIR/sleeps" ]
}

@test "check-all --update: checks a package that failed again" {
  flaky_check flaky 1
  run "$TEST_TMPDIR/scripts/check-all.sh" --update
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/checks")" = $'flaky\nsteady\nflaky' ]
  [ "$(cat "$TEST_TMPDIR/.status/flaky")" = "up_to_date" ]
}

@test "check-all --prepare: checks no failed package again" {
  flaky_check flaky
  echo "check_failed: API down" >"$TEST_TMPDIR/.status/flaky"
  echo "up_to_date" >"$TEST_TMPDIR/.status/steady"
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/sleeps" ]
  [ "$(cat "$TEST_TMPDIR/out/status/flaky")" = "check_failed: API down" ]
}

# === check-all.sh: hosts that did not answer ===

# Helper: packages from lines "<package> <hang|sleep|git|http> <url>", one request each: hang waits
# in the request, sleep outside it; curl is silent to silent-hosts and refuses refused-hosts
host_checks() {
  local name
  printf '%s\n' "$@" >"$TEST_TMPDIR/plan"
  while read -r name _; do
    create_test_package "$name" "git-tag" "upstream:
  url: https://example.org/repo.git
current: '1.0.0'"
  done <"$TEST_TMPDIR/plan"
  rm -f "$TEST_TMPDIR/scripts/check-update.sh"
  cat >"$TEST_TMPDIR/scripts/check-update.sh" <<'STUB'
#!/usr/bin/env bash
source "$TEST_TMPDIR/scripts/lib.sh"
echo "$1" >>"$TEST_TMPDIR/checks"
echo "${AURTOMATOR_HOSTS_DIR:-unset}" >>"$TEST_TMPDIR/hosts-dirs"
read -r _ action url < <(grep "^$1 " "$TEST_TMPDIR/plan")
case "$action" in
  hang) git_request_begin "$url" && exec sleep 60 ;;
  sleep) exec sleep 60 ;;
  git) remote_tags "$url" >/dev/null ;;
  http) http_get "$url" >/dev/null ;;
esac
STUB
  chmod +x "$TEST_TMPDIR/scripts/check-update.sh"
  cat >"$MOCK_DIR/git" <<'MOCKGIT'
#!/usr/bin/env bash
[[ "$*" != *--get-url* ]] || exec echo "${@: -1}"
echo "${*: -1}" >>"$TEST_TMPDIR/git-urls"
MOCKGIT
  chmod +x "$MOCK_DIR/git"
  cat >"$MOCK_DIR/curl" <<'MOCKCURL'
#!/usr/bin/env bash
echo "$*" >>"$TEST_TMPDIR/curl.args"
url="${*: -1}"
host="${url#https://}"
host="${host%%/*}"
head=false
if [[ " $* " == *" -qgsI "* ]]; then
  head=true
fi
if grep -qxF -e "$host" "$TEST_TMPDIR/silent-hosts" 2>/dev/null; then
  if [[ "$head" == true ]]; then
    printf 000
  else
    printf '%s\tOperation timed out after 30000 milliseconds with 0 bytes received\t000\t' "$url" >&2
  fi
  exit 28
fi
if grep -qxF -e "$host" "$TEST_TMPDIR/refused-hosts" 2>/dev/null; then
  printf '%s\tFailed to connect to %s port 443 after 0 ms: Could not connect to server\t000\t' "$url" "$host" >&2
  exit 7
fi
if [[ "$head" == true ]]; then
  printf 200
else
  echo '{}'
fi
MOCKCURL
  chmod +x "$MOCK_DIR/curl"
}

@test "check-all: a check killed during a request names its URL, and its silent host is asked no more" {
  host_checks "a hang https://silent.example/a.git" "b git https://silent.example/b.git" "c git https://live.example/c.git"
  echo silent.example >"$TEST_TMPDIR/silent-hosts"
  SECONDS=0
  AURTOMATOR_CHECK_TIMEOUT=1 run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$SECONDS" -lt 10 ]
  [ "$(cat "$TEST_TMPDIR/.status/a")" = "check_failed: https://silent.example/a.git: timed out after 1 s" ]
  [ "$(cat "$TEST_TMPDIR/.status/b")" = "check_failed: https://silent.example/b.git: silent.example did not answer earlier in this run" ]
  [ "$(cat "$TEST_TMPDIR/.status/c")" = "up_to_date" ]
  [ "$(cat "$TEST_TMPDIR/git-urls")" = "https://live.example/c.git" ]
  [ "$(cat "$TEST_TMPDIR/curl.args")" = "-qgsI -o /dev/null --max-time 10 --proto =https -A aurtomator/1.0 -w %{http_code} https://silent.example/a.git/info/refs?service=git-upload-pack" ]
  [ "$(cat "$TEST_TMPDIR/checks")" = $'a\nb\nc' ]
}

@test "check-all: the HEAD check after a kill reads no .curlrc of the user" {
  host_checks "a hang https://127.0.0.1/a.git"
  printf '#!/bin/sh\necho "$*" >>"%s"\nexec /usr/bin/curl "$@"\n' "$TEST_TMPDIR/curl.args" >"$MOCK_DIR/curl"
  mkdir -p "$TEST_TMPDIR/home"
  printf 'trace-ascii = "%s"\n' "$TEST_TMPDIR/traced" >"$TEST_TMPDIR/home/.curlrc"
  unset CURL_HOME XDG_CONFIG_HOME
  HOME="$TEST_TMPDIR/home" AURTOMATOR_CHECK_TIMEOUT=1 run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$TEST_TMPDIR/curl.args")" -eq 1 ]
  [ ! -e "$TEST_TMPDIR/traced" ]
}

@test "check-all: a host that answers the HEAD check after a kill is asked again" {
  host_checks "a hang https://live.example/a.git" "b sleep -" "c git https://live.example/c.git"
  AURTOMATOR_CHECK_TIMEOUT=1 run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/a")" = "check_failed: https://live.example/a.git: timed out after 1 s" ]
  [ "$(cat "$TEST_TMPDIR/.status/b")" = "check_failed: timed out after 1 s" ]
  [ "$(cat "$TEST_TMPDIR/.status/c")" = "up_to_date" ]
  [ "$(cat "$TEST_TMPDIR/git-urls")" = "https://live.example/c.git" ]
  [ "$(grep -c . "$TEST_TMPDIR/curl.args")" -eq 1 ]
}

@test "check-all: a check that failed on a silent host gets no second pass" {
  host_checks "a http https://silent.example/a" "b http https://refused.example/b"
  echo silent.example >"$TEST_TMPDIR/silent-hosts"
  echo refused.example >"$TEST_TMPDIR/refused-hosts"
  run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/checks")" = $'a\nb\nb' ]
  [ "$(cat "$TEST_TMPDIR/.status/a")" = "check_failed: https://silent.example/a: Operation timed out after 30000 milliseconds with 0 bytes received" ]
}

@test "check-all: a release check that gave no answer leaves api.github.com out of the checks" {
  host_checks "a http https://api.github.com/repos/owner/repo/releases/latest"
  echo api.github.com >"$TEST_TMPDIR/silent-hosts"
  echo 0.12.0 >"$TEST_TMPDIR/VERSION"
  run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Could not read the latest aurtomator release"* ]]
  [ "$(cat "$TEST_TMPDIR/.status/a")" = "check_failed: https://api.github.com/repos/owner/repo/releases/latest: api.github.com did not answer earlier in this run" ]
  [ "$(grep -c . "$TEST_TMPDIR/curl.args")" -eq 1 ]
}

@test "check-all --update: remembers a host that gave no answer" {
  host_checks "a http https://silent.example/a" "b http https://silent.example/b"
  echo silent.example >"$TEST_TMPDIR/silent-hosts"
  run "$TEST_TMPDIR/scripts/check-all.sh" --update
  [ "$status" -eq 0 ]
  [ "$(grep -c . "$TEST_TMPDIR/curl.args")" -eq 1 ]
  [ "$(cat "$TEST_TMPDIR/.status/b")" = "check_failed: https://silent.example/b: silent.example did not answer earlier in this run" ]
}

@test "check-all: removes its memory of hosts at the end of the run" {
  local dir
  host_checks "a git https://live.example/a.git"
  run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  dir=$(cat "$TEST_TMPDIR/hosts-dirs")
  [[ "$dir" == /* ]]
  [ ! -e "$dir" ]
}

@test "check-all: the packages of a silent host share one host issue" {
  host_checks "p1 http https://silent.example/1" "p2 http https://silent.example/2" "p3 http https://silent.example/3" "p4 http https://silent.example/4" "p5 http https://silent.example/5"
  echo silent.example >"$TEST_TMPDIR/silent-hosts"
  run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(grep -c . "$TEST_TMPDIR/curl.args")" -eq 1 ]
  source "$TEST_TMPDIR/scripts/lib.sh"
  [ "$(failed_hosts "$TEST_TMPDIR/.status")" = "check silent.example p1 p2 p3 p4 p5" ]
}

# git prints the text of an ERR packet of the server, which can name any URL
@test "check-all: _hosts names the host of the request that failed, whatever URL its error names" {
  host_checks "a git https://live.example/a.git" "b git https://live.example/b.git"
  cat >"$MOCK_DIR/git" <<'MOCKGIT'
#!/usr/bin/env bash
[[ "${*: -1}" == */a.git ]] || exit 0
printf 'fatal: remote error: see https://github.com/status\nunchecked: x\n' >&2
exit 128
MOCKGIT
  run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/b")" = "up_to_date" ]
  [ "$(cat "$TEST_TMPDIR/.status/_hosts")" = $'a\tlive.example' ]
  source "$TEST_TMPDIR/scripts/lib.sh"
  [ "$(failure_host "$TEST_TMPDIR/.status/a")" = "live.example" ]
}

@test "check-all: a URL of a silent host in the text of an error takes no second pass from the check" {
  host_checks "a http https://silent.example/a" "b git https://live.example/b.git"
  echo silent.example >"$TEST_TMPDIR/silent-hosts"
  cat >"$MOCK_DIR/git" <<'MOCKGIT'
#!/usr/bin/env bash
printf 'fatal: remote error: see https://silent.example/status\n' >&2
exit 128
MOCKGIT
  run "$TEST_TMPDIR/scripts/check-all.sh"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/checks")" = $'a\nb\nb' ]
  [ "$(cat "$TEST_TMPDIR/.status/_hosts")" = $'a\tsilent.example\nb\tlive.example' ]
}

# === check-all.sh: hosts of failed updates ===

# Helper: package pkg at 1.0.0 whose check found 2.0.0, and update-pkg.sh lines $@ after lib.sh
failing_update() {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "new_version: 2.0.0"
  rm -f "$TEST_TMPDIR/scripts/update-pkg.sh"
  printf '%s\n' '#!/usr/bin/env bash' "source $TEST_TMPDIR/scripts/lib.sh" "$@" >"$TEST_TMPDIR/scripts/update-pkg.sh"
  chmod +x "$TEST_TMPDIR/scripts/update-pkg.sh"
}

@test "check-all --prepare: hands over the host of the request its failed update failed on" {
  failing_update 'git_request_begin https://aur.archlinux.org/pkg.git' 'request_end 1' \
    'echo "Failed to clone AUR repo https://aur.archlinux.org/pkg.git after 3 attempts" >&2' 'exit 1'
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/out/status/pkg")" == update_failed:* ]]
  [ "$(cat "$TEST_TMPDIR/out/hosts/pkg")" = aur.archlinux.org ]
  [ "$(cat "$TEST_TMPDIR/.status/_hosts")" = $'pkg\taur.archlinux.org' ]
}

# makepkg downloads the sources outside the requests of aurtomator, so its line of the failure names the host
@test "check-all --prepare: takes the host of the download that makepkg failed on" {
  failing_update 'request_begin https://api.github.com/repos/owner/repo' 'request_end 1' \
    "printf '==> ERROR: Failure while downloading https://github.com/owner/repo/archive/v2.0.0.tar.gz\n    Aborting...\n' >&2" 'exit 1'
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/out/hosts/pkg")" = github.com ]
  # VCS sources name a repository there, and no host
  rm -rf "$TEST_TMPDIR/out"
  failing_update 'request_begin https://api.github.com/repos/owner/repo' 'request_end 0' \
    "printf '==> ERROR: Failure while downloading repo git repo\n    Aborting...\n' >&2" 'exit 1'
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/out/status/pkg")" == update_failed:* ]]
  [ ! -e "$TEST_TMPDIR/out/hosts/pkg" ]
}

@test "check-all --verify: hands over the host of the download its failed verify failed on" {
  setup_verify
  mkdir -p "$TEST_TMPDIR/out/prepared"
  mv "$PREPARED" "$TEST_TMPDIR/out/prepared/demo"
  checked_status demo "new_version: 1.1.0"
  touch "$TEST_TMPDIR/curl.fail"
  run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/out/status/demo")" == "update_failed: "*"Could not download https://example.com/demo-1.1.0.tar.gz"* ]]
  [ "$(cat "$TEST_TMPDIR/out/hosts/demo")" = example.com ]
}

# Helper: check-all --publish for package pkg, after the status of the check run that each run writes over
publish_failed_update() {
  checked_status pkg "new_version: 2.0.0"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/.status/pkg")" == update_failed:* ]]
}

# PKGBUILD code of prepare can write the host files, so each counts for its own failed update alone
@test "check-all --publish: takes the host that prepare or verify handed over with a failed update" {
  local host
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  mkdir -p "$TEST_TMPDIR/out/status" "$TEST_TMPDIR/out/hosts"
  echo "update_failed: Failed to clone AUR repo https://aur.archlinux.org/pkg.git after 3 attempts" >"$TEST_TMPDIR/out/status/pkg"
  echo aur.archlinux.org >"$TEST_TMPDIR/out/hosts/pkg"
  echo github.com >"$TEST_TMPDIR/out/hosts/other"
  publish_failed_update
  [ "$(cat "$TEST_TMPDIR/.status/_hosts")" = $'pkg\taur.archlinux.org' ]
  for host in GitHub.com $'aur.archlinux.org\ngithub.com' 'aur archlinux org' ''; do
    printf '%s\n' "$host" >"$TEST_TMPDIR/out/hosts/pkg"
    publish_failed_update
    [ ! -e "$TEST_TMPDIR/.status/_hosts" ] || {
      echo "taken: ${host@Q}"
      return 1
    }
  done
  # Command substitution drops a NUL byte, and the rest is a plain host
  printf 'aur.archlinux.org\0\n' >"$TEST_TMPDIR/out/hosts/pkg"
  publish_failed_update
  [ ! -e "$TEST_TMPDIR/.status/_hosts" ]
  echo aur.archlinux.org >"$TEST_TMPDIR/elsewhere"
  ln -sf "$TEST_TMPDIR/elsewhere" "$TEST_TMPDIR/out/hosts/pkg"
  publish_failed_update
  [ ! -e "$TEST_TMPDIR/.status/_hosts" ]
  rm -rf "$TEST_TMPDIR/out/hosts"
  mkdir -p "$TEST_TMPDIR/hosts-elsewhere"
  echo aur.archlinux.org >"$TEST_TMPDIR/hosts-elsewhere/pkg"
  ln -s "$TEST_TMPDIR/hosts-elsewhere" "$TEST_TMPDIR/out/hosts"
  publish_failed_update
  [ ! -e "$TEST_TMPDIR/.status/_hosts" ]
}

# PKGBUILD code of prepare can write the host file of its own package, and verify replaces it
@test "check-all --verify: hands over no host for a verify that failed outside a request" {
  setup_check_verify
  stub_script verify-pkg.sh 1
  mkdir -p "$TEST_TMPDIR/out/hosts"
  echo aur.archlinux.org >"$TEST_TMPDIR/out/hosts/pkg"
  run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/out/status/pkg")" == update_failed:* ]]
  [ ! -e "$TEST_TMPDIR/out/hosts/pkg" ]
}

# === check-all.sh --verify ===

# Helper: one package with a prepared update, its handed over status and the
# status of the check run
setup_check_verify() {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg" "$TEST_TMPDIR/out/status"
  echo "new_version: 2.0.0" >"$TEST_TMPDIR/out/status/pkg"
  checked_status pkg "new_version: 2.0.0"
}

# Each package directory below a linked prepared directory would be a directory of someone else
@test "check-all --verify: verifies nothing in a prepared directory that is a link" {
  setup_check_verify
  stub_script verify-pkg.sh 0
  mv "$TEST_TMPDIR/out/prepared" "$TEST_TMPDIR/elsewhere"
  ln -s "$TEST_TMPDIR/elsewhere" "$TEST_TMPDIR/out/prepared"
  run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/verify-pkg.sh.args" ]
  [ -d "$TEST_TMPDIR/elsewhere/pkg" ]
}

@test "check-all --verify: keeps a verified update and runs no strategy" {
  setup_check_verify
  stub_script check-update.sh 1 "strategy ran"
  stub_script verify-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/check-update.sh.args" ]
  grep -qx "pkg 2.0.0 $TEST_TMPDIR/out/prepared/pkg" "$TEST_TMPDIR/verify-pkg.sh.args"
  [ -d "$TEST_TMPDIR/out/prepared/pkg" ]
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "new_version: 2.0.0" ]
}

# Slow sources early in the list would take the budget of the same packages in every run, and
# the hour of a daily run stays the same
@test "check-all --verify: starts the loop at another package in each run of the workflow" {
  local name
  for name in a b c; do
    create_test_package "$name" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
    mkdir -p "$TEST_TMPDIR/out/prepared/$name" "$TEST_TMPDIR/out/status"
    echo "new_version: 2.0.0" >"$TEST_TMPDIR/out/status/$name"
    checked_status "$name" "new_version: 2.0.0"
  done
  stub_script verify-pkg.sh 0
  printf '%s\n' '#!/bin/sh' 'if [ "$*" = "-u +%s" ]; then echo 7200; else exec /usr/bin/date "$@"; fi' >"$MOCK_DIR/date"
  chmod +x "$MOCK_DIR/date"
  GITHUB_RUN_NUMBER=7 run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cut -d ' ' -f 1 "$TEST_TMPDIR/verify-pkg.sh.args" | tr '\n' ' ')" = "b c a " ]
  # Values that are no run number leave the hour
  rm "$TEST_TMPDIR/verify-pkg.sh.args"
  GITHUB_RUN_NUMBER="x[\$(touch $TEST_TMPDIR/pwned)]" run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cut -d ' ' -f 1 "$TEST_TMPDIR/verify-pkg.sh.args" | tr '\n' ' ')" = "c a b " ]
  [ ! -e "$TEST_TMPDIR/pwned" ]
}

# A publish that runs out of its time would leave out the same packages in every run
@test "check-all --publish: starts the loop at another package in each run" {
  local name
  for name in a b c; do
    create_test_package "$name" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
    mkdir -p "$TEST_TMPDIR/out/prepared/$name"
    checked_status "$name" "new_version: 2.0.0"
  done
  stub_script publish-pkg.sh 0
  GITHUB_RUN_NUMBER=7 run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cut -d ' ' -f 1 "$TEST_TMPDIR/publish-pkg.sh.args" | tr '\n' ' ')" = "b c a " ]
  rm "$TEST_TMPDIR/publish-pkg.sh.args"
  for name in a b c; do
    checked_status "$name" "new_version: 2.0.0"
  done
  GITHUB_RUN_NUMBER=8 run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cut -d ' ' -f 1 "$TEST_TMPDIR/publish-pkg.sh.args" | tr '\n' ' ')" = "c a b " ]
}

# Runs by hand have no run number
@test "check-all --verify: starts the loop at another package each hour" {
  local name
  for name in a b c; do
    create_test_package "$name" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
    mkdir -p "$TEST_TMPDIR/out/prepared/$name" "$TEST_TMPDIR/out/status"
    echo "new_version: 2.0.0" >"$TEST_TMPDIR/out/status/$name"
    checked_status "$name" "new_version: 2.0.0"
  done
  stub_script verify-pkg.sh 0
  printf '%s\n' '#!/bin/sh' 'if [ "$*" = "-u +%s" ]; then echo 7200; else exec /usr/bin/date "$@"; fi' >"$MOCK_DIR/date"
  chmod +x "$MOCK_DIR/date"
  run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cut -d ' ' -f 1 "$TEST_TMPDIR/verify-pkg.sh.args" | tr '\n' ' ')" = "c a b " ]
}

# The job has 30 minutes, and a package started late still takes up to 330 s
@test "check-all --verify: starts no package after the time budget of the loop" {
  setup_check_verify
  stub_script verify-pkg.sh 0
  AURTOMATOR_VERIFY_BUDGET=0 run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/verify-pkg.sh.args" ]
  [ ! -e "$TEST_TMPDIR/out/prepared/pkg" ]
  [ "$(cat "$TEST_TMPDIR/out/status/_unverified")" = pkg ]
  [[ "$output" == *"pkg: 'verify' ran out of its 0 minutes in this run"* ]]
}

# bash takes SECONDS from the environment, as the time the shell has run
@test "check-all --verify: gives the loop 20 minutes by default" {
  setup_check_verify
  stub_script verify-pkg.sh 0
  run env SECONDS=1200 "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/verify-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/out/status/_unverified")" = pkg ]
  [[ "$output" == *"pkg: 'verify' ran out of its 20 minutes in this run"* ]]
  # Each run of verify writes the list anew
  setup_check_verify
  run env SECONDS=1100 "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qx "pkg 2.0.0 $TEST_TMPDIR/out/prepared/pkg" "$TEST_TMPDIR/verify-pkg.sh.args"
  [ ! -e "$TEST_TMPDIR/out/status/_unverified" ]
}

@test "check-all --verify: takes out an update that fails, with update_failed" {
  setup_check_verify
  stub_script verify-pkg.sh 1 "checksum mismatch"
  run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/out/prepared/pkg" ]
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "update_failed: checksum mismatch" ]
  [ "$(failed_statuses "$TEST_TMPDIR/out/status")" = "1" ]
}

# The prepare run writes the base of every package, so a moved AUR repo and
# a wrong base look the same
@test "check-all --verify: takes out an update the AUR moved under, with update_failed" {
  setup_check_verify
  stub_script verify-pkg.sh 3 "the AUR repo moved"
  run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/out/prepared/pkg" ]
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "update_failed: the AUR repo moved" ]
}

@test "check-all --verify: checks the sources of current with --sources" {
  setup_check_verify
  checked_status pkg "source_check: 1.0.0"
  echo "source_check: 1.0.0" >"$TEST_TMPDIR/out/status/pkg"
  stub_script verify-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/verify-pkg.sh.args")" = "pkg 1.0.0 $TEST_TMPDIR/out/prepared/pkg --sources" ]
  [ -d "$TEST_TMPDIR/out/prepared/pkg" ]
  [ -f "$TEST_TMPDIR/out/status/_moved" ]
  [ ! -s "$TEST_TMPDIR/out/status/_moved" ]
}

@test "check-all --verify: gives moved to sources with other checksums than the AUR, with their line" {
  local found line=$'2\tsha256sums\thttps://example.com/demo-1.0.0.tar.gz\t1111\t2222\teeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee'
  setup_check_verify
  rm -f "$TEST_TMPDIR/scripts/verify-pkg.sh"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" %q >"$3/moved"\nexit 4\n' "$line" >"$TEST_TMPDIR/scripts/verify-pkg.sh"
  chmod +x "$TEST_TMPDIR/scripts/verify-pkg.sh"
  # A new version whose prepare handed over the files of the AUR moves as well
  for found in "source_check: 1.0.0" "new_version: 2.0.0"; do
    checked_status pkg "$found"
    mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
    run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
    [ "$status" -eq 0 ]
    [ ! -e "$TEST_TMPDIR/out/prepared/pkg" ]
    [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "moved: ${found#*: }" ]
    [ "$(cat "$TEST_TMPDIR/out/status/_moved")" = "pkg"$'\t'"$line" ]
    [ "$(failed_statuses "$TEST_TMPDIR/out/status")" = "0" ]
  done
  # The issue needs the line of verify-pkg.sh in its form
  printf '#!/usr/bin/env bash\nprintf "x\\tsource\\t1\\t2\\n" >"$3/moved"\nexit 4\n' >"$TEST_TMPDIR/scripts/verify-pkg.sh"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "update_failed: verify-pkg.sh named no source that moved" ]
  [ ! -s "$TEST_TMPDIR/out/status/_moved" ]
}

@test "check-all --prepare: prepares a check of the sources of current, which waits for no cooldown" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'
cooldown_days: 30
last_updated: '$(date -u +%F)'"
  checked_status pkg "source_check: 1.0.0"
  stub_script check-update.sh 1 "strategy ran"
  stub_script update-pkg.sh 2
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/update-pkg.sh.args")" = "pkg 1.0.0 --prepare $TEST_TMPDIR/out/prepared" ]
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "source_check: 1.0.0" ]
}

@test "check-all --publish: hands the sources of the check run to publish-pkg.sh and keeps them for the issues" {
  local c a
  c=$(printf 'c%.0s' {1..40})
  a=$(printf 'a%.0s' {1..64})
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'
cooldown_days: 30
last_updated: '$(date -u +%F)'"
  checked_status pkg "source_check: 1.0.0"
  printf 'pkg\t%s\t\t\tv1.0.0\towner/repo\t\t\tapp.tar.gz\nother\t%s\t%s\taccept\tv2\towner/other\t%s\t\t\nbad\tx\t\t\tv1\to/r\t\t\t\n' "$c" "$c" "$a" "$c" >"$TEST_TMPDIR/.status/_sources"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script check-update.sh 1 "strategy ran"
  stub_script publish-pkg.sh 2
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/publish-pkg.sh.args")" = "pkg 1.0.0 $TEST_TMPDIR/out/prepared/pkg --source $c " ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = up_to_date ]
  [ "$(cat "$TEST_TMPDIR/.status/_sources")" = "pkg"$'\t'"$c"$'\t\t\tv1.0.0\towner/repo\t\t\tapp.tar.gz\nother\t'"$c"$'\t'"$a"$'\taccept\tv2\towner/other\t'"$c"$'\t\t' ]
  # Without a line of the package the publish gets no --source
  : >"$TEST_TMPDIR/.status/_sources"
  checked_status pkg "source_check: 1.0.0"
  rm "$TEST_TMPDIR/publish-pkg.sh.args"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/publish-pkg.sh.args")" = "pkg 1.0.0 $TEST_TMPDIR/out/prepared/pkg" ]
}

@test "check-all --prepare, --verify and --publish: rebuild a version whose sources accept_moved names" {
  local c
  c=$(printf 'c%.0s' {1..40})
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'
accept_moved:
  commit: $c"
  checked_status pkg "new_build: 1.0.0"
  printf 'pkg\t%s\t\taccept\tv1.0.0\towner/repo\t\t\t\n' "$c" >"$TEST_TMPDIR/.status/_sources"
  stub_script check-update.sh 1 "strategy ran"
  stub_script update-pkg.sh 0
  stub_script verify-pkg.sh 0
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/update-pkg.sh.args")" = "pkg 1.0.0 --rebuild --prepare $TEST_TMPDIR/out/prepared" ]
  checked_status pkg "new_build: 1.0.0"
  printf 'pkg\t%s\t\taccept\tv1.0.0\towner/repo\t\t\t\n' "$c" >"$TEST_TMPDIR/.status/_sources"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/verify-pkg.sh.args")" = "pkg 1.0.0 $TEST_TMPDIR/out/prepared/pkg --rebuild --source $c  --source-tag v1.0.0" ]
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/publish-pkg.sh.args")" = "pkg 1.0.0 $TEST_TMPDIR/out/prepared/pkg --rebuild --source $c " ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "rebuilt: 1.0.0" ]
}

@test "check-all --publish: fails an accept of the check run for sources that accept_moved does not name" {
  local c e block
  c=$(printf 'c%.0s' {1..40})
  e=$(printf 'e%.0s' {1..40})
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script check-update.sh 1 "strategy ran"
  stub_script publish-pkg.sh 0
  for block in "" "accept_moved:
  commit: $e" "accept_moved:
  commit: $c
  assets: $(printf 'a%.0s' {1..64})"; do
    create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'
$block"
    for version in 1.0.0 2.0.0; do
      checked_status pkg "new_build: $version"
      printf 'pkg\t%s\t\taccept\tv%s\towner/repo\t\t\t\n' "$c" "$version" >"$TEST_TMPDIR/.status/_sources"
      run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
      [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "check_failed: the check run accepts sources that 'accept_moved' does not name" ]
    done
  done
  # Without current_source the block has to name the assets too
  yq -i 'del(.accept_moved.assets)' "$TEST_TMPDIR/packages/pkg.yml"
  checked_status pkg "new_build: 1.0.0"
  printf 'pkg\t%s\t%s\taccept\tv1.0.0\towner/repo\t\t\t\n' "$c" "$(printf 'a%.0s' {1..64})" >"$TEST_TMPDIR/.status/_sources"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "check_failed: the check run accepts sources that 'accept_moved' does not name" ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
}

# Fixed tags take the assets of each upload at the version of the AUR
@test "check-all --publish: takes an accept of a fixed tag at current alone" {
  local a
  a=$(printf 'a%.0s' {1..64})
  create_test_package "pkg" "github-asset" "upstream:
  project: owner/repo
  tag: models
current: '1.0.0'"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script check-update.sh 1 "strategy ran"
  stub_script publish-pkg.sh 0
  checked_status pkg "new_build: 2.0.0"
  printf 'pkg\t%s\t%s\taccept\tmodels\towner/repo\t\t\t\n' "$(printf 'c%.0s' {1..40})" "$a" >"$TEST_TMPDIR/.status/_sources"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "check_failed: the check run accepts sources that 'accept_moved' does not name" ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  checked_status pkg "new_build: 1.0.0"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/publish-pkg.sh.args")" = "pkg 1.0.0 $TEST_TMPDIR/out/prepared/pkg --rebuild --source $(printf 'c%.0s' {1..40}) $a" ]
}

# Arch and source checks give no new version, so they wait for no cooldown
@test "check-all --publish: fails an arch or source check of the check run at a version other than current" {
  local found
  for found in "arch_back: 2.0.0 aarch64" "source_check: 2.0.0"; do
    checked_arch_package 1.0.0 "$found" $'pkg\t2.0.0\t\t'
    yq -i ".last_updated = \"$(date -u +%F)\" | .cooldown_days = 7" "$TEST_TMPDIR/packages/pkg.yml"
    mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
    stub_script publish-pkg.sh 0
    run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
    [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "check_failed: invalid status from the check run" ]
    [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  done
}

@test "check-all --publish: keeps moved of verify and its line of _moved" {
  local line=$'pkg\t2\tsha256sums\thttps://example.com/demo-1.0.0.tar.gz\t1111\t2222\teeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee'
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg "source_check: 1.0.0"
  mkdir -p "$TEST_TMPDIR/out/status"
  echo "moved: 1.0.0" >"$TEST_TMPDIR/out/status/pkg"
  printf '%s\nbad line\n' "$line" >"$TEST_TMPDIR/out/status/_moved"
  stub_script check-update.sh 1 "strategy ran"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "moved: 1.0.0" ]
  [ "$(cat "$TEST_TMPDIR/.status/_moved")" = "$line" ]
  [ "$(failed_statuses "$TEST_TMPDIR/.status")" = "0" ]
  # Prepare runs PKGBUILD code, which can write a status, and only verify writes _moved; without a line
  # of verify or at another version than that of the check run, moved is no status of a run
  checked_status pkg "source_check: 1.0.0"
  rm "$TEST_TMPDIR/out/status/_moved"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "update_failed: prepare and verify handed over no update" ]
  [ -f "$TEST_TMPDIR/.status/_moved" ]
  [ ! -s "$TEST_TMPDIR/.status/_moved" ]
  checked_status pkg "source_check: 1.0.0"
  printf '%s\n' "$line" >"$TEST_TMPDIR/out/status/_moved"
  echo "moved: 0.9.0" >"$TEST_TMPDIR/out/status/pkg"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "update_failed: prepare and verify handed over no update" ]
}

@test "check-all --verify: verifies only prepared packages from packages/" {
  setup_check_verify
  create_test_package "other" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  mkdir -p "$TEST_TMPDIR/out/prepared/unknown"
  stub_script verify-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/verify-pkg.sh.args")" = "pkg 2.0.0 $TEST_TMPDIR/out/prepared/pkg" ]
}

@test "check-all --verify: verifies the packages of AURTOMATOR_DATA_DIR" {
  mkdir -p "$BATS_TEST_TMPDIR/data/packages" "$BATS_TEST_TMPDIR/data/.status" "$TEST_TMPDIR/out/prepared/pkg"
  printf '%s\n' 'name: pkg' 'strategy: github-release' 'upstream:' '  project: owner/repo' "current: '1.0.0'" >"$BATS_TEST_TMPDIR/data/packages/pkg.yml"
  echo "new_version: 2.0.0" >"$BATS_TEST_TMPDIR/data/.status/pkg"
  stub_script verify-pkg.sh 0
  AURTOMATOR_DATA_DIR="$BATS_TEST_TMPDIR/data" run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/verify-pkg.sh.args")" = "pkg 2.0.0 $TEST_TMPDIR/out/prepared/pkg" ]
}

@test "check-all --verify: verifies a rebuild and a downgrade at the version of the check run" {
  local found
  setup_check_verify
  stub_script verify-pkg.sh 0
  for found in "new_build: 1.0.0" "available_downgrade: 0.9.0"; do
    echo "$found"
    checked_status pkg "$found"
    rm -f "$TEST_TMPDIR/verify-pkg.sh.args"
    run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
    [ "$status" -eq 0 ]
    [ "$(cat "$TEST_TMPDIR/verify-pkg.sh.args")" = "pkg ${found#*: } $TEST_TMPDIR/out/prepared/pkg" ]
  done
}

# Prepared updates name neither the version nor the asset value that
# verify downloads
@test "check-all --verify: takes out an update the check run found no new version for" {
  local found
  setup_check_verify
  stub_script verify-pkg.sh 0
  for found in up_to_date "held: 2.0.0" "new_version: 2.0.0;x" ""; do
    echo "$found"
    mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
    if [[ -n "$found" ]]; then
      checked_status pkg "$found"
    else
      rm -f "$TEST_TMPDIR/.status/pkg"
    fi
    run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
    [ "$status" -eq 0 ]
    [ ! -e "$TEST_TMPDIR/verify-pkg.sh.args" ]
    [ ! -e "$TEST_TMPDIR/out/prepared/pkg" ]
    [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "update_failed: no new version from the check run" ]
  done
}

@test "check-all --verify: passes the asset value of the check run" {
  checked_asset_package 1.0.0 "new_version: 2.0.0" 2.0.0-a
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script verify-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/verify-pkg.sh.args")" = "pkg 2.0.0 $TEST_TMPDIR/out/prepared/pkg --asset 2.0.0-a" ]
}

@test "check-all --verify: takes out an update without the asset value of the check run" {
  checked_asset_package 1.0.0 "new_version: 2.0.0"
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script verify-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/verify-pkg.sh.args" ]
  [ ! -e "$TEST_TMPDIR/out/prepared/pkg" ]
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "update_failed: no asset value from the check run" ]
}

# === alert_issue_body ===

@test "only_waits: succeeds when every alert line of the package waits" {
  echo "held: 0.0.43" >"$TEST_TMPDIR/demo"
  printf '%s\t%s\t%s\n' demo wait "Waits for the held update of main" other hold "Not this one" >"$TEST_TMPDIR/_alerts"
  run only_waits "$TEST_TMPDIR/demo"
  [ "$status" -eq 0 ]
  printf '%s\t%s\t%s\n' demo wait "Waits for the held update of main" demo hold "Own note" >"$TEST_TMPDIR/_alerts"
  run only_waits "$TEST_TMPDIR/demo"
  [ "$status" -eq 1 ]
  printf '%s\t%s\t%s\n' other wait "Waits for the held update of main" >"$TEST_TMPDIR/_alerts"
  run only_waits "$TEST_TMPDIR/demo"
  [ "$status" -eq 1 ]
  rm "$TEST_TMPDIR/_alerts"
  run only_waits "$TEST_TMPDIR/demo"
  [ "$status" -eq 1 ]
}

# builder of check writes _alerts, so a mention or a link in it does not
# render
@test "alert_issue_body: lists every note of a held update as code" {
  echo "held: 29+1" >"$TEST_TMPDIR/demo"
  printf '%s\t%s\t%s\n' demo notice "Create the package for the old major" other hold "Not this one" \
    demo hold "Raise makedepends to 28 @octocat [x](https://example.invalid)" >"$TEST_TMPDIR/_alerts"
  run --keep-empty-lines alert_issue_body "$TEST_TMPDIR/demo" https://github.com/owner/repo/actions/runs/1
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "${lines[@]:0:3}")" = $'Package: `demo`\nHeld version: `29+1`\nRun: https://github.com/owner/repo/actions/runs/1' ]
  [ "$(printf '%s\n' "${lines[@]:4:2}")" = $'- `Create the package for the old major`\n- `Raise makedepends to 28 @octocat [x](https://example.invalid)`' ]
  [[ "$output" != *'```'* ]]
}

@test "alert_issue_body: gives each note with backticks a span of its own" {
  echo "held: 29+1" >"$TEST_TMPDIR/demo"
  printf '%s\t%s\t%s\n' demo hold 'Raise `makedepends` to 28' demo hold 'Ends with `' >"$TEST_TMPDIR/_alerts"
  run --keep-empty-lines alert_issue_body "$TEST_TMPDIR/demo" https://example.invalid/run
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "${lines[@]:4:2}")" = $'- ``Raise `makedepends` to 28``\n- `` Ends with ` ``' ]
}

@test "alert_issue_body: keeps the first notes within 4000 characters and counts the rest" {
  local long
  long=$(printf 'n%.0s' {1..1500})
  echo "held: 29+1" >"$TEST_TMPDIR/demo"
  printf 'demo\thold\t%s%s\n' 1 "$long" 2 "$long" 3 "$long" 4 "$long" >"$TEST_TMPDIR/_alerts"
  run --keep-empty-lines alert_issue_body "$TEST_TMPDIR/demo" https://example.invalid/run
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "${lines[@]:4:4}")" = "- \`1$long\`"$'\n'"- \`2$long\`"$'\n- [2 more notes cut]' ]
}

@test "alert_issue_body: lists the wait of a held package beside its own note" {
  echo "held: 0.0.43" >"$TEST_TMPDIR/demo"
  printf '%s\t%s\t%s\n' demo wait "Waits for the held update of main" demo hold "Own note" >"$TEST_TMPDIR/_alerts"
  run --keep-empty-lines alert_issue_body "$TEST_TMPDIR/demo" https://example.invalid/run
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "${lines[@]:4:2}")" = $'- `Waits for the held update of main`\n- `Own note`' ]
}

# awk compares two fields that look like numbers as numbers, and 1e2 and 100 are both 100
@test "alert_issue_body: lists the notes of its own package alone" {
  echo "held: 2.0" >"$TEST_TMPDIR/1e2"
  printf '1e2\thold\tMine\n100\thold\tNot this one\n' >"$TEST_TMPDIR/_alerts"
  run alert_issue_body "$TEST_TMPDIR/1e2" https://example.invalid/run
  [ "$status" -eq 0 ]
  [[ "$output" == *Mine* ]]
  [[ "$output" != *"Not this one"* ]]
}

@test "alert_issue_body: writes the body without _alerts" {
  echo "held: 29+1" >"$TEST_TMPDIR/demo"
  run --keep-empty-lines alert_issue_body "$TEST_TMPDIR/demo" https://example.invalid/run
  [ "$status" -eq 0 ]
  [ "${lines[1]}" = 'Held version: `29+1`' ]
  [ "${lines[4]}" = "" ]
}

@test "alert_issue_body: lists the notes of a published update" {
  echo "updated: 29+1" >"$TEST_TMPDIR/demo"
  printf '%s\t%s\t%s\n' demo notice "Create the package for the old major" >"$TEST_TMPDIR/_alerts"
  run --keep-empty-lines alert_issue_body "$TEST_TMPDIR/demo" https://example.invalid/run
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "${lines[@]:0:3}")" = $'Package: `demo`\nPublished version: `29+1`\nRun: https://example.invalid/run' ]
  [ "$(printf '%s\n' "${lines[@]:4:3}")" = $'```\nCreate the package for the old major\n```' ]
}

@test "held_comment: names the package, the old and the new held version, and ends with the key of the new one" {
  echo "held: 29+2" >"$TEST_TMPDIR/demo"
  run held_comment "$TEST_TMPDIR/demo" 29+1 https://example.invalid/run
  [ "$status" -eq 0 ]
  [[ "$output" == *'`demo`'*'`29+1`'*'`29+2`'*https://example.invalid/run* ]]
  [ "${lines[-1]}" = "<!-- held: 29+2 -->" ]
  # Bodies without the Held version line give no old version
  run held_comment "$TEST_TMPDIR/demo" "" https://example.invalid/run
  [ "$status" -eq 0 ]
  [[ "$output" == *'`29+2`'* && "$output" != *'``'* ]]
  [ "${lines[-1]}" = "<!-- held: 29+2 -->" ]
}

# === notice_close_comment ===

@test "notice_close_comment: names the newer notice by its number or by the run that opened it" {
  run notice_close_comment foo 1.2 '#18'
  [ "$output" = 'The notice of version 1.2 of `foo`, #18, replaces this one.' ]
  run notice_close_comment foo 1.2 https://example.invalid/run
  [ "$output" = 'The notice of version 1.2 of `foo`, opened in https://example.invalid/run, replaces this one.' ]
}

# === moved_issue_body ===

# Writes status pkg moved: 0.16.0 into $TEST_TMPDIR, with the line of _moved of pkgrel $1, source $2 and head 0123...,
# and the line of _sources of commit 03009a88..., assets $3, tag $4, project $5, the record $6 and $7 and the
# asset names $8
moved_statuses() {
  echo "moved: 0.16.0" >"$TEST_TMPDIR/pkg"
  printf 'pkg\t%s\tsha256sums\t%s\t%s\t%s\t%s\n' "$1" "$2" 9db9568cb4a595c04e444593e4c9f7b2962bc5e8c9f9bb106ec055fe94490e1e \
    5787c17fe3e02d0036a5fddd7bd9b237e7c33ad29a01bd879fa7566ed373ae7f 0123456789abcdef0123456789abcdef01234567 >"$TEST_TMPDIR/_moved"
  printf 'pkg\t03009a88dd1a8dc55604bc82506e16f8032d01a8\t%s\t\t%s\t%s\t%s\t%s\t%s\n' "$3" "$4" "$5" "${6:-}" "${7:-}" "${8:-}" \
    >"$TEST_TMPDIR/_sources"
}

@test "moved_issue_body: names the commit of the tag of a package without a record, and the accept_moved lines" {
  moved_statuses 1 "nomm-0.16.0.tar.gz::https://github.com/NOMM-Team/nomm-app/archive/refs/tags/0.16.0.tar.gz" "" \
    0.16.0 NOMM-Team/nomm-app
  GITHUB_REPOSITORY=owner/aur-packages run --keep-empty-lines moved_issue_body "$TEST_TMPDIR/pkg" https://github.com/owner/aur-packages/actions/runs/1 main
  [ "$status" -eq 0 ]
  [ "${lines[1]}" = 'Published version: `0.16.0-1`' ]
  [[ "${lines[4]}" == *'`nomm-0.16.0.tar.gz`'*'`0.16.0`'*' NOMM-Team/nomm-app '*' https://github.com/NOMM-Team/nomm-app/commit/03009a88dd1a8dc55604bc82506e16f8032d01a8,'* ]]
  [ "$(printf '%s\n' "${lines[@]:6:4}")" = $'```\nAUR:      9db9568cb4a595c04e444593e4c9f7b2962bc5e8c9f9bb106ec055fe94490e1e\nUpstream: 5787c17fe3e02d0036a5fddd7bd9b237e7c33ad29a01bd879fa7566ed373ae7f\n```' ]
  [[ "${lines[11]}" == *'`0.16.0-2`'*'(https://github.com/owner/aur-packages/edit/main/packages/pkg.yml):' ]]
  [ "$(printf '%s\n' "${lines[@]:13:5}")" = $'```yaml\naccept_moved:\n  commit: 03009a88dd1a8dc55604bc82506e16f8032d01a8\n  aur: 0123456789abcdef0123456789abcdef01234567\n```' ]
  # The head of the AUR that verify compared, which the check of later runs reads
  [[ "$output" == *$'\n<!-- aur: 0123456789abcdef0123456789abcdef01234567 -->'* ]]
}

@test "moved_issue_body: compares the recorded commit with the commit of the tag" {
  local old=b782858d11111111111111111111111111111111
  moved_statuses 1 "https://github.com/NOMM-Team/nomm-app/archive/0.16.0.tar.gz" "" 0.16.0 NOMM-Team/nomm-app "$old"
  GITHUB_REPOSITORY=owner/aur-packages run moved_issue_body "$TEST_TMPDIR/pkg" https://example.invalid/run main "1 file, +1 -1"
  [ "$status" -eq 0 ]
  [ "${lines[3]}" = 'Tag `0.16.0` of NOMM-Team/nomm-app points at `03009a88`, and the AUR has the sources of `b782858d`: https://github.com/NOMM-Team/nomm-app/compare/b782858d..03009a88 (1 file, +1 -1).' ]
  # Without the counts of the compare
  GITHUB_REPOSITORY=owner/aur-packages run moved_issue_body "$TEST_TMPDIR/pkg" https://example.invalid/run main
  [ "${lines[3]}" = 'Tag `0.16.0` of NOMM-Team/nomm-app points at `03009a88`, and the AUR has the sources of `b782858d`: https://github.com/NOMM-Team/nomm-app/compare/b782858d..03009a88.' ]
  # GitHub can serve another archive of the same commit
  moved_statuses 1 "https://github.com/NOMM-Team/nomm-app/archive/0.16.0.tar.gz" "" 0.16.0 NOMM-Team/nomm-app \
    03009a88dd1a8dc55604bc82506e16f8032d01a8
  GITHUB_REPOSITORY=owner/aur-packages run moved_issue_body "$TEST_TMPDIR/pkg" https://example.invalid/run main
  [ "${lines[3]}" = 'The sha256 of `0.16.0.tar.gz` in the AUR does not match its source, and tag `0.16.0` of NOMM-Team/nomm-app points at `03009a88`, the commit of the published version.' ]
}

@test "moved_issue_body: names the release asset, and the block carries the assets" {
  local a b
  a=$(printf 'a%.0s' {1..64})
  b=$(printf 'b%.0s' {1..64})
  moved_statuses 2 "https://github.com/old-owner/repo/releases/latest/download/app-x86_64.tar.gz" "$a" v1.0.0 owner/repo "" \
    "$b" app-x86_64.tar.gz
  GITHUB_REPOSITORY=owner/aur-packages run --keep-empty-lines moved_issue_body "$TEST_TMPDIR/pkg" https://example.invalid/run trunk
  [ "$status" -eq 0 ]
  [ "${lines[1]}" = 'Published version: `0.16.0-2`' ]
  [[ "${lines[4]}" == *'`app-x86_64.tar.gz`'*'`app-x86_64.tar.gz`'*'`v1.0.0`'*' owner/repo.' ]]
  [[ "${lines[11]}" == *'`0.16.0-3`'*'(https://github.com/owner/aur-packages/edit/trunk/packages/pkg.yml):' ]]
  [ "$(printf '%s\n' "${lines[@]:13:6}")" = "$(printf '%s\n' '```yaml' 'accept_moved:' '  commit: 03009a88dd1a8dc55604bc82506e16f8032d01a8' "  assets: $a" '  aur: 0123456789abcdef0123456789abcdef01234567' '```')" ]
}

@test "moved_compare_counts: counts the files and lines of the compare of the recorded commit and the commit of the tag" {
  local old=b782858d11111111111111111111111111111111
  moved_statuses 1 x "" v1 owner/repo "$old"
  {
    printf '#!/usr/bin/env bash\necho "$*" >>%q\n' "$TEST_TMPDIR/gh.args"
    cat <<'EOF'
jq -n --arg status "${GH_STATUS:-ahead}" --argjson files "${GH_FILES:-1}" '{status: $status,
  files: [{additions: 3, deletions: 1}, (range(1; $files) | {additions: 0, deletions: 0})]}' | jq -r "${@: -1}"
EOF
  } >"$MOCK_DIR/gh"
  chmod +x "$MOCK_DIR/gh"
  run moved_compare_counts "$TEST_TMPDIR/pkg"
  [ "$status" -eq 0 ]
  [ "$output" = "1 file, +3 -1" ]
  grep -q "^api repos/owner/repo/compare/$old...03009a88dd1a8dc55604bc82506e16f8032d01a8 --jq " "$TEST_TMPDIR/gh.args"
  GH_FILES=2 run moved_compare_counts "$TEST_TMPDIR/pkg"
  [ "$output" = "2 files, +3 -1" ]
  # GitHub lists 300 files of a compare at most, so the lines count only those
  GH_FILES=300 run moved_compare_counts "$TEST_TMPDIR/pkg"
  [ "$output" = "300 files or more" ]
  # The compare counts from the common ancestor, so it holds the whole difference only for a commit ahead
  local compared
  for compared in behind diverged; do
    GH_STATUS=$compared run moved_compare_counts "$TEST_TMPDIR/pkg"
    [ "$status" -eq 0 ]
    [ -z "$output" ]
  done
  # Without a recorded commit nothing asks GitHub
  rm "$TEST_TMPDIR/gh.args"
  moved_statuses 1 x "" v1 owner/repo
  run moved_compare_counts "$TEST_TMPDIR/pkg"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ ! -e "$TEST_TMPDIR/gh.args" ]
}

@test "moved_issue_body: fails when awk fails on the asset names" {
  moved_statuses 1 "demo.tar.gz::https://github.com/owner/repo/releases/download/v1/demo.tar.gz" "" v1 owner/repo "" "" demo.tar.gz
  refuse_cmd awk 'n=9'
  GITHUB_REPOSITORY=owner/aur-packages run moved_issue_body "$TEST_TMPDIR/pkg" https://example.invalid/run main
  [ "$status" -ne 0 ]
  [[ "$output" == *_sources* && "$output" != *accept_moved* ]]
}

@test "moved_issue_body: fails when awk fails on the checksums of the source" {
  local n
  moved_statuses 1 "x.tar.gz::https://example.com/x.tar.gz" "" v1 owner/repo
  for n in 5 6; do
    refuse_cmd awk "n=$n "'$1 "" == p "" { v = $n } END { print v } '"$TEST_TMPDIR/_moved"
    GITHUB_REPOSITORY=owner/aur-packages run bash -c 'source "$0/scripts/lib.sh" && "$@"' "$TEST_TMPDIR" \
      moved_issue_body "$TEST_TMPDIR/pkg" https://example.invalid/run main
    [ "$status" -ne 0 ]
    [ -z "$output" ]
  done
}

# Names of sources and tags come from the AUR and from upstream
@test "moved_issue_body: puts the names of other sources and tags in code spans they cannot close" {
  moved_statuses 1 'x`y`.tar.gz::https://example.com/x.tar.gz' "" 'v`1`' owner/repo
  GITHUB_REPOSITORY=owner/aur-packages run moved_issue_body "$TEST_TMPDIR/pkg" https://example.invalid/run main
  [ "$status" -eq 0 ]
  [ "${lines[1]}" = 'Published version: `0.16.0-1`' ]
  [ "${lines[3]}" = 'The sha256 of ``x`y`.tar.gz`` in the AUR does not match its source.' ]
  [[ "$output" == *'To publish `0.16.0-2` from these sources, add the lines to'* ]]
}

@test "moved_issue_body: gives no accept_moved lines for a pkgrel that no rebuild takes" {
  moved_statuses 1.1 "x.tar.gz::https://example.com/x.tar.gz" "" v1 owner/repo
  GITHUB_REPOSITORY=owner/aur-packages run moved_issue_body "$TEST_TMPDIR/pkg" https://example.invalid/run main
  [ "$status" -eq 0 ]
  [[ "$output" == *'`0.16.0-1.1`'*'<!-- aur: '* && "$output" != *accept_moved* && "$output" != *'removes the lines'* ]]
}

@test "moved_issue_body: gives no accept_moved lines for a pkgrel past 64 bits" {
  moved_statuses 18446744073709551616 "x.tar.gz::https://example.com/x.tar.gz" "" v1 owner/repo
  GITHUB_REPOSITORY=owner/aur-packages run moved_issue_body "$TEST_TMPDIR/pkg" https://example.invalid/run main
  [ "$status" -eq 0 ]
  [[ "$output" == *'`0.16.0-18446744073709551616`'* && "$output" != *accept_moved* ]]
}

# === others_issue_body ===

# aur_others keeps the newest 1000 commits
@test "others_issue_body: counts at least the rest of a list of 1000 commits" {
  local n more
  echo "updated: 1.1.0" >"$TEST_TMPDIR/pkg"
  for n in 999 1000; do
    seq "$n" | awk '{ printf "pkg\t1.1.0-1\t%040d\tJane Doe\tunsigned\tFix\n", $1 }' >"$TEST_TMPDIR/_others"
    run others_issue_body "$TEST_TMPDIR/pkg" https://example.invalid/run
    [ "$status" -eq 0 ]
    more="and 979 more"
    [[ "$n" == 999 ]] || more="and at least 980 more"
    grep -qxF "$more" <<<"$output"
  done
}

@test "others_issue_body: lists 20 commits of the package in a code block, and counts the rest" {
  local i
  echo "updated: 1.1.0" >"$TEST_TMPDIR/pkg"
  for ((i = 1; i <= 25; i++)); do
    printf 'pkg\t1.1.0-1\t%08d%032d\tJane Doe\tunsigned\tFix %s\n' "$i" 0 "$i"
  done >"$TEST_TMPDIR/_others"
  printf 'other\t2.0-1\t%s\tJohn Doe\tunsigned\tElse\n' "$(printf '4%.0s' {1..40})" >>"$TEST_TMPDIR/_others"
  run others_issue_body "$TEST_TMPDIR/pkg" https://example.invalid/run
  [ "$status" -eq 0 ]
  [ "$(grep -c '^000000[0-9][0-9]  <Jane Doe>  unsigned  Fix ' <<<"$output")" = 20 ]
  [[ "$output" == *$'00000001  <Jane Doe>  unsigned  Fix 1\n'* && "$output" == *$'00000020  <Jane Doe>  unsigned  Fix 20\nand 5 more\n```'* ]]
  [[ "$output" != *"John Doe"* && "$output" == *'Published version: `1.1.0-1`'* ]]
}

@test "others_comment: puts the commits of the package in a code block" {
  echo "updated: 1.1.0" >"$TEST_TMPDIR/pkg"
  printf 'pkg\t1.1.0-1\t%s\tJane Doe\tunsigned\t```\n' "$(printf '3%.0s' {1..40})" >"$TEST_TMPDIR/_others"
  printf 'other\t2.0-1\t%s\tJohn Doe\tunsigned\tElse\n' "$(printf '4%.0s' {1..40})" >>"$TEST_TMPDIR/_others"
  run others_comment "$TEST_TMPDIR/pkg" https://example.invalid/run
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\n````\n33333333  <Jane Doe>  unsigned  ```\n````\n'* && "$output" != *"John Doe"* ]]
  [[ "$output" == *'`1.1.0-1`'* ]]
}

@test "others_key: ends the notice and its comments, one key for one set of commits of the package" {
  local key body comment
  echo "updated: 1.1.0" >"$TEST_TMPDIR/pkg"
  printf 'pkg\t1.1.0-1\t%s\tJane Doe\tunsigned\tFix\n' "$(printf '3%.0s' {1..40})" "$(printf '5%.0s' {1..40})" >"$TEST_TMPDIR/_others"
  printf 'other\t2.0-1\t%s\tJohn Doe\tunsigned\tElse\n' "$(printf '4%.0s' {1..40})" >>"$TEST_TMPDIR/_others"
  key=$(others_key "$TEST_TMPDIR/pkg")
  [[ "$key" =~ ^[0-9a-f]{64}$ ]]
  body=$(others_issue_body "$TEST_TMPDIR/pkg" https://example.invalid/run)
  comment=$(others_comment "$TEST_TMPDIR/pkg" https://example.invalid/run)
  [ "$(tail -n 1 <<<"$body")" = "<!-- others: $key -->" ]
  [ "$(tail -n 1 <<<"$comment")" = "<!-- others: $key -->" ]
  # The order of the lines and the commits of other packages leave the key as it is
  tac "$TEST_TMPDIR/_others" >"$TEST_TMPDIR/_others.new"
  mv "$TEST_TMPDIR/_others.new" "$TEST_TMPDIR/_others"
  [ "$(others_key "$TEST_TMPDIR/pkg")" = "$key" ]
  printf 'pkg\t1.1.0-1\t%s\tJane Doe\tunsigned\tFix\n' "$(printf '6%.0s' {1..40})" >>"$TEST_TMPDIR/_others"
  [ "$(others_key "$TEST_TMPDIR/pkg")" != "$key" ]
}

@test "others_key: the notice and its comments fail when awk fails on the commits" {
  local body
  echo "updated: 1.1.0" >"$TEST_TMPDIR/pkg"
  printf 'pkg\t1.1.0-1\t%s\tJane Doe\tunsigned\tFix\n' "$(printf '3%.0s' {1..40})" >"$TEST_TMPDIR/_others"
  refuse_cmd awk '{ print $3 }'
  for body in others_issue_body others_comment; do
    run bash -c 'source "$0/scripts/lib.sh" && "$@"' "$TEST_TMPDIR" "$body" "$TEST_TMPDIR/pkg" https://example.invalid/run
    [ "$status" -ne 0 ]
    [ -z "$output" ]
  done
}

# === upstream_issue_body ===

@test "upstream_issue_body: names the release, the version of the repository, the notes, the setup page and the run" {
  echo "0.6.0" >"$TEST_TMPDIR/VERSION"
  echo "newer: 0.7.0" >"$TEST_TMPDIR/_upstream"
  run upstream_issue_body "$TEST_TMPDIR/_upstream" https://example.invalid/run
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == *' 0.7.0 '*' 0.6.0.' ]]
  [[ "$output" == *$'\nRelease notes: https://github.com/staticwire/aurtomator/releases/tag/v0.7.0\nManual update: https://aurtomator.dev/setup/#the-calling-workflows\nRun: https://example.invalid/run\n'* ]]
}

@test "upstream_issue_body: a fork links the setup page in its own repository" {
  echo "0.6.0" >"$TEST_TMPDIR/VERSION"
  echo "newer: 0.7.0" >"$TEST_TMPDIR/_upstream"
  AURTOMATOR_UPSTREAM=someone/aurtomator run upstream_issue_body "$TEST_TMPDIR/_upstream" https://example.invalid/run
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\nRelease notes: https://github.com/someone/aurtomator/releases/tag/v0.7.0\n'* ]]
  [[ "$output" == *$'\nManual update: https://github.com/someone/aurtomator/blob/main/site/src/content/docs/setup.md#the-calling-workflows\n'* ]]
}

# === signing_issue_body ===

@test "signing_issue_body: names the command for the key that ends first" {
  run signing_issue_body 2027-01-01 https://example.invalid/run subkey
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\ngpg --quick-set-expire <master-key-fingerprint> 1y <subkey-fingerprint>\n'* ]]
  run signing_issue_body 2027-01-01 https://example.invalid/run primary
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\ngpg --quick-set-expire <master-key-fingerprint> 1y\n'* ]]
  [[ "$output" != *"<subkey-fingerprint>"* ]]
  run signing_issue_body 2027-01-01 https://example.invalid/run both
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\ngpg --quick-set-expire <master-key-fingerprint> 1y\ngpg --quick-set-expire <master-key-fingerprint> 1y <subkey-fingerprint>\n'* ]]
}

# === issue_write ===

# GitHub allows 80 writes of content a minute and 500 an hour, and the run keeps the rest of the hour
# Writes a gh to $BATS_TEST_TMPDIR/bin that logs its arguments to gh.log, answers GET /rate_limit
# with the file points, and fails writes with the text of the file error when it exists
issue_gh() {
  mkdir -p "$BATS_TEST_TMPDIR/bin"
  cat >"$BATS_TEST_TMPDIR/bin/gh" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >>"$GH_DIR/gh.log"
if [ "$1" = api ]; then
  cat "$GH_DIR/points" 2>/dev/null
  exit 0
fi
if [ -e "$GH_DIR/error" ]; then
  cat "$GH_DIR/error" >&2
  exit 1
fi
echo "https://github.com/owner/fork/issues/1"
EOF
  chmod +x "$BATS_TEST_TMPDIR/bin/gh"
  export GH_DIR="$BATS_TEST_TMPDIR" PATH="$BATS_TEST_TMPDIR/bin:$PATH" ISSUE_WRITES="$BATS_TEST_TMPDIR/writes"
}

# A close with a comment makes a comment and a close, two writes of content
@test "issue_write: paces the writes, counts a close with a comment twice, and fails with 3 past ISSUE_WRITE_MAX" {
  local start end
  issue_gh
  export ISSUE_WRITE_MAX=4 ISSUE_WRITE_PAUSE_MS=300
  start=${EPOCHREALTIME/[.,]/}
  issue_write issue create --title a --body-file - <<<"body"
  issue_write issue close 2 --comment b
  issue_write issue create --title c --body-file - <<<"body"
  end=${EPOCHREALTIME/[.,]/}
  (((end - start) >= 900000))
  run issue_write issue create --title d --body-file -
  [ "$status" -eq 3 ]
  [ "$(grep -v '^api ' "$BATS_TEST_TMPDIR/gh.log")" = $'issue create --title a --body-file -\nissue close 2 --comment b\nissue create --title c --body-file -' ]
  # The count holds across the steps of the job, which share the file
  ISSUE_WRITE_MAX=5 run issue_write issue close 4 --comment d
  [ "$status" -eq 3 ]
  ISSUE_WRITE_MAX=5 run issue_write issue create --title d --body-file -
  [ "$status" -eq 0 ]
  [ "$(grep -vc '^api ' "$BATS_TEST_TMPDIR/gh.log")" = 4 ]
}

# The job token has 1000 GraphQL points an hour, and each write takes about 3 of them
@test "issue_write: keeps ISSUE_POINTS_KEEP GraphQL points and reads them before every tenth write" {
  local i
  issue_gh
  export ISSUE_WRITE_PAUSE_MS=0 ISSUE_POINTS_KEEP=100
  echo 112 >"$BATS_TEST_TMPDIR/points"
  for i in 1 2 3 4; do
    issue_write issue create --title "$i" --body-file - <<<"body"
  done
  run issue_write issue create --title 5 --body-file -
  [ "$status" -eq 3 ]
  [ "$(grep -c '^issue create' "$BATS_TEST_TMPDIR/gh.log")" = 4 ]
  [ "$(grep -cx 'api rate_limit --jq .resources.graphql.remaining' "$BATS_TEST_TMPDIR/gh.log")" = 1 ]
  # The issue of the failed packages past the writes takes the points that the others keep
  ISSUE_POINTS_KEEP=0 issue_write issue create --title grouped --body-file - <<<"body"
  [ "$(grep -c '^issue create' "$BATS_TEST_TMPDIR/gh.log")" = 5 ]
  : >"$BATS_TEST_TMPDIR/gh.log"
  rm "$ISSUE_WRITES"
  echo 1000 >"$BATS_TEST_TMPDIR/points"
  for i in $(seq 1 12); do
    issue_write issue create --title "$i" --body-file - <<<"body"
  done
  [ "$(grep -c '^api rate_limit ' "$BATS_TEST_TMPDIR/gh.log")" = 2 ]
  # GitHub can fail to say, and the writes go on
  : >"$BATS_TEST_TMPDIR/points"
  rm "$ISSUE_WRITES"
  issue_write issue create --title x --body-file - <<<"body"
}

@test "issue_write: fails with 3 when GitHub refuses a write for its rate limits" {
  local error
  issue_gh
  export ISSUE_WRITE_PAUSE_MS=0
  echo 1000 >"$BATS_TEST_TMPDIR/points"
  for error in 'GraphQL: API rate limit exceeded for installation ID 1. (RATE_LIMITED)' \
    'You have exceeded a secondary rate limit. Please wait a few minutes before you try again.' \
    'GraphQL: was submitted too quickly (createIssue)'; do
    echo "$error" >"$BATS_TEST_TMPDIR/error"
    run issue_write issue create --title t --body-file -
    [ "$status" -eq 3 ]
    [ "$output" = "$error" ]
  done
  # The next write reads the points again
  [ "$(grep -c '^api rate_limit ' "$BATS_TEST_TMPDIR/gh.log")" = 3 ]
  echo 'GraphQL: body is too long (maximum is 65536 characters)' >"$BATS_TEST_TMPDIR/error"
  run issue_write issue create --title t --body-file -
  [ "$status" -eq 1 ]
  [ "$output" = 'GraphQL: body is too long (maximum is 65536 characters)' ]
  rm "$BATS_TEST_TMPDIR/error"
  run issue_write issue create --title t --body-file -
  [ "$status" -eq 0 ]
  [ "$output" = https://github.com/owner/fork/issues/1 ]
}

# Errors hold text of upstream, so each goes in a code span without backticks, where @ mentions no one
@test "grouped_issue_body: lists each package with the end of its error in one line" {
  mkdir -p "$TEST_TMPDIR/st"
  printf 'check_failed: `boom` @octocat [x](https://evil.example)\nsecond line\n' >"$TEST_TMPDIR/st/c"
  echo "update_failed: $(printf 'x%.0s' {1..300})" >"$TEST_TMPDIR/st/d"
  printf 'update_failed: [first 120 bytes cut]\nof makepkg\nreason\n' >"$TEST_TMPDIR/st/e"
  run grouped_issue_body "$TEST_TMPDIR/st" https://example.invalid/run c d e
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "The writes of the run to issues reached the limits of GitHub, so these packages failed without an issue of their own in https://example.invalid/run. The log of its step Write the run summary holds the last 3900 bytes of each error." ]
  [ "${lines[1]}" = "- \`c\`: \`'boom' @octocat [x](https://evil.example) / second line\`" ]
  [ "${lines[2]}" = "- \`d\`: \`...$(printf 'x%.0s' {1..197})\`" ]
  [ "${lines[3]}" = "- \`e\`: \`of makepkg / reason\`" ]
  [ "${lines[4]}" = "Auto-created by update workflow, which closes it once each of these packages recovered, has an issue of its own or has no YAML." ]
}

# GitHub refuses an issue body past 65536 characters
@test "grouped_issue_body and requirements_issue_body: stay within HOST_BODY_MAX and count the packages left out" {
  local i names=() LC_ALL=C.UTF-8
  mkdir -p "$TEST_TMPDIR/st"
  for i in $(seq 1 600); do
    echo "check_failed: $(printf 'é%.0s' {1..300})" >"$TEST_TMPDIR/st/p$i"
    names+=("p$i")
    printf 'p%s\tpython\n' "$i" >>"$TEST_TMPDIR/req"
  done
  run grouped_issue_body "$TEST_TMPDIR/st" https://example.invalid/run "${names[@]}"
  [ "$status" -eq 0 ]
  ((${#output} <= HOST_BODY_MAX))
  [[ "$output" =~ $'\n'"- and "([0-9]+)" more packages, which the log of the step Write the run summary lists"$'\n\n' ]]
  [ "$((BASH_REMATCH[1] + $(grep -c '^- `p' <<<"$output")))" = 600 ]
  for i in $(seq 601 1000); do
    printf 'p%s\tpython\n' "$i" >>"$TEST_TMPDIR/req"
  done
  run requirements_issue_body "$TEST_TMPDIR/req"
  [ "$status" -eq 0 ]
  ((${#output} <= HOST_BODY_MAX))
  [[ "$output" =~ $'\n'"- and "([0-9]+)" more packages, which the run summary of the step Create issues lists"$'\n\n' ]]
  [ "$((BASH_REMATCH[1] + $(grep -c '^- `p' <<<"$output")))" = 1000 ]
}

# === requirements_issue_body ===

# The body holds no run, so a run with the same list leaves the issue as it is
@test "requirements_issue_body: lists the package and the language of each valid line, and nothing for an empty list" {
  printf 'bar\truby\nfoo\tpython\nfoo\truby\nbad line\n' >"$TEST_TMPDIR/req"
  run requirements_issue_body "$TEST_TMPDIR/req"
  [ "$status" -eq 0 ]
  [ "$(grep '^- ' <<<"$output" | sed -E 's/^- `([^`]*)`.* (Python|Ruby) .*/\1 \2/')" = $'bar Ruby\nfoo Python\nfoo Ruby' ]
  : >"$TEST_TMPDIR/req"
  run requirements_issue_body "$TEST_TMPDIR/req"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "requirements_issue_body: a fork links the alerts page in its own repository" {
  printf 'foo\tpython\n' >"$TEST_TMPDIR/req"
  AURTOMATOR_UPSTREAM=someone/aurtomator run requirements_issue_body "$TEST_TMPDIR/req"
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\nSee https://github.com/someone/aurtomator/blob/main/site/src/content/docs/features/update-alerts.md#python-packages\n'* ]]
}

@test "requirements_issue_body: links the section of each language in the list" {
  printf 'foo\truby\n' >"$TEST_TMPDIR/req"
  run requirements_issue_body "$TEST_TMPDIR/req"
  [ "$status" -eq 0 ]
  [[ "$output" == *'#gems'* && "$output" != *'#python-packages'* ]]
  printf 'bar\tpython\n' >>"$TEST_TMPDIR/req"
  run requirements_issue_body "$TEST_TMPDIR/req"
  [[ "$output" == *'#python-packages and '*'#gems'* ]]
}

# === failure_key ===

# Temp names of mktemp, the bytes curl had left and the bytes cut in front differ from run to run
@test "failure_key: gives one key to an error with other temp names and byte counts" {
  local key
  printf '%s\n' 'update_failed: [first 120 bytes cut]' "es of the partial line" "/tmp/tmp.YqrggMqzN8/aur-pkg/PKGBUILD: line 3: x: not found" \
    "curl: (18) transfer closed with 512 bytes remaining to read" "curl: (18) end of response with 1000 bytes missing" \
    "/tmp/tmp.YqrggMqzN8/download.a1B2c3: gone" "/tmp/tmp.YqrggMqzN8/imports.a1B2c3/x.py: bad" \
    "/tmp/tmp.YqrggMqzN8/pyproject.a1B2c3/pyproject.toml: bad" "/tmp/tmp.YqrggMqzN8/rb-imports.a1B2c3/x.rb: bad" \
    "/run/gitlab/.part.a1B2c3: gone" >"$TEST_TMPDIR/one"
  printf '%s\n' 'update_failed: [first 98 bytes cut]' "s of the partial line" "/tmp/tmp.W7kZtxWgkK/aur-pkg/PKGBUILD: line 3: x: not found" \
    "curl: (18) transfer closed with 7 bytes remaining to read" "curl: (18) end of response with 20 bytes missing" \
    "/tmp/tmp.W7kZtxWgkK/download.Zz9Yy8: gone" "/tmp/tmp.W7kZtxWgkK/imports.Zz9Yy8/x.py: bad" \
    "/tmp/tmp.W7kZtxWgkK/pyproject.Zz9Yy8/pyproject.toml: bad" "/tmp/tmp.W7kZtxWgkK/rb-imports.Zz9Yy8/x.rb: bad" \
    "/run/gitlab/.part.Zz9Yy8: gone" >"$TEST_TMPDIR/two"
  key=$(failure_key "$TEST_TMPDIR/one")
  [ "$(failure_key "$TEST_TMPDIR/two")" = "$key" ]
  sed -i 's/line 3/line 4/' "$TEST_TMPDIR/two"
  [ "$(failure_key "$TEST_TMPDIR/two")" != "$key" ]
}

# Timeouts name the request in flight, which can be another page of the same host in each run
@test "failure_key: gives one key to the timeouts of one host" {
  local key
  echo 'check_failed: https://api.github.com/repos/o/r/releases?page=2: timed out after 120 s' >"$TEST_TMPDIR/one"
  echo 'check_failed: https://api.github.com/repos/o/r/releases?page=3: timed out after 120 s' >"$TEST_TMPDIR/two"
  key=$(failure_key "$TEST_TMPDIR/one")
  [ "$(failure_key "$TEST_TMPDIR/two")" = "$key" ]
  echo 'check_failed: https://gitlab.com/api/v4/projects/1/repository/tags: timed out after 120 s' >"$TEST_TMPDIR/two"
  [ "$(failure_key "$TEST_TMPDIR/two")" != "$key" ]
}

# The message of an error answer can name a request ID or the address of the client
@test "failure_key: gives one key to the HTTP errors of one URL and code whatever their message" {
  local key url=https://api.github.com/repos/o/r/releases/latest
  echo "check_failed: $url: The requested URL returned error: 403, Limit for request 1A2B:3C4D" >"$TEST_TMPDIR/one"
  echo "check_failed: $url: The requested URL returned error: 403, Limit for request 5E6F:7A8B" >"$TEST_TMPDIR/two"
  key=$(failure_key "$TEST_TMPDIR/one")
  [ "$(failure_key "$TEST_TMPDIR/two")" = "$key" ]
  echo "check_failed: $url: The requested URL returned error: 404, Not Found" >"$TEST_TMPDIR/two"
  [ "$(failure_key "$TEST_TMPDIR/two")" != "$key" ]
  echo "check_failed: $url: The requested URL returned error: 403" >"$TEST_TMPDIR/one"
  echo "check_failed: $url: The requested URL returned error: 403, a Cloudflare challenge, which only a browser passes" >"$TEST_TMPDIR/two"
  [ "$(failure_key "$TEST_TMPDIR/two")" != "$(failure_key "$TEST_TMPDIR/one")" ]
}

# Names of files and URLs can look like the names of mktemp without being them
@test "failure_key: tells apart names outside the temp paths of the scripts" {
  local file
  for file in https://example.com/download.sha256 https://example.com/download.sha512 /srv/x/imports.abc123 /srv/x/imports.abc124 \
    /srv/part.tar001 /srv/part.tar002 /srv/tmp.abc/download.a1B2c3 /srv/tmp.abc/download.a1B2c4; do
    printf 'check_failed: %s: gone\n' "$file" >"$TEST_TMPDIR/status"
    failure_key "$TEST_TMPDIR/status"
  done >"$TEST_TMPDIR/keys"
  [ "$(sort -u "$TEST_TMPDIR/keys" | wc -l)" -eq 8 ]
}

# === failure_issue_body ===

@test "failure_issue_body: puts the error in a code block" {
  echo "check_failed: rejected '1.0.1 @octocat https://evil.example'" >"$TEST_TMPDIR/demo"
  run --keep-empty-lines failure_issue_body "$TEST_TMPDIR/demo" https://github.com/owner/repo/actions/runs/1
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "${lines[@]:0:3}")" = $'Package: `demo`\nStatus: check failed\nRun: https://github.com/owner/repo/actions/runs/1' ]
  [ "$(printf '%s\n' "${lines[@]:4:3}")" = $'```\nrejected \'1.0.1 @octocat https://evil.example\'\n```' ]
}

@test "failure_issue_body: uses a fence longer than any run of backticks in the error" {
  printf '%s\n' 'update_failed: a ``` b' '````' c >"$TEST_TMPDIR/demo"
  run --keep-empty-lines failure_issue_body "$TEST_TMPDIR/demo" https://example.invalid/run
  [ "$status" -eq 0 ]
  [ "${lines[4]}" = '`````' ]
  [ "${lines[8]}" = '`````' ]
}

@test "failure_issue_body: keeps the last 4000 characters of a long error" {
  local tail
  tail=$(printf 'x%.0s' {1..4000})
  echo "update_failed: HEAD${tail}" >"$TEST_TMPDIR/demo"
  run --keep-empty-lines failure_issue_body "$TEST_TMPDIR/demo" https://example.invalid/run
  [ "$status" -eq 0 ]
  [ "${lines[5]}" = "[first 4 bytes cut]" ]
  [ "${lines[6]}" = "$tail" ]

  # Errors of exactly 4000 characters stay whole
  echo "update_failed: ${tail}" >"$TEST_TMPDIR/demo"
  run --keep-empty-lines failure_issue_body "$TEST_TMPDIR/demo" https://example.invalid/run
  [ "${lines[5]}" = "$tail" ]
}

# The scripts keep the last bytes of an error, under a line that counts the others
@test "host_issue_body: counts the bytes that the script and the issue cut" {
  local i packages=()
  mkdir -p "$TEST_TMPDIR/st"
  for ((i = 1; i <= 60; i++)); do
    printf 'update_failed: [first 91234 bytes cut]\n%s\n' "$(printf 'x%.0s' {1..3850})" >"$TEST_TMPDIR/st/q$i"
    packages+=("q$i")
  done
  run host_issue_body "$TEST_TMPDIR/st" h https://example.invalid/run "${packages[@]}"
  [ "$status" -eq 0 ]
  [[ "$output" =~ "[first "([0-9]+)" bytes cut]"$'\n'(x+)$'\n' ]]
  [ "$((BASH_REMATCH[1] + ${#BASH_REMATCH[2]}))" -eq $((91234 + 3850)) ]
}

@test "_code_block: keeps the whole error when only its line of cut bytes passes the limit" {
  run _code_block $'[first 10 bytes cut]\nabcdef' 8
  [ "$status" -eq 0 ]
  [ "$output" = $'```\n[first 10 bytes cut]\nabcdef\n```' ]
}

@test "_code_block: counts the bytes of the characters it cuts" {
  run _code_block $'[first 12 bytes cut]\n中中中中' 1
  [ "$status" -eq 0 ]
  [ "$output" = $'```\n[first 21 bytes cut]\n中\n```' ]
}

@test "failure_issue_body: cuts a long error by characters in the C locale" {
  local tail
  tail=$(printf '中%.0s' {1..4000})
  echo "update_failed: ab${tail}" >"$TEST_TMPDIR/demo"
  # The job containers run without a locale
  LC_ALL=C
  run --keep-empty-lines failure_issue_body "$TEST_TMPDIR/demo" https://example.invalid/run
  [ "$status" -eq 0 ]
  [ "${lines[5]}" = "[first 2 bytes cut]" ]
  [ "${lines[6]}" = "$tail" ]
  printf '%s' "$output" | iconv -f UTF-8 -t UTF-8 >/dev/null
  # The caller keeps its locale
  failure_issue_body "$TEST_TMPDIR/demo" https://example.invalid/run >/dev/null
  [ "$LC_ALL" = C ]
}

# === close_comment ===

@test "close_comment: puts the status in a code block" {
  printf '%s\n' 'update_failed: a ``` b `@octocat` https://evil.example' 'c' >"$TEST_TMPDIR/demo"
  run --keep-empty-lines close_comment "$TEST_TMPDIR/demo" https://example.invalid/run
  [ "$status" -eq 0 ]
  [[ "${lines[0]}" == *'`demo`'*' https://example.invalid/run:' ]]
  [ "$(printf '%s\n' "${lines[@]:2:4}")" = $'````\nupdate_failed: a ``` b `@octocat` https://evil.example\nc\n````' ]
}

@test "close_comment: keeps the last 4000 characters of a long status" {
  local tail
  tail=$(printf 'x%.0s' {1..4000})
  echo "update_failed: ${tail}" >"$TEST_TMPDIR/demo"
  run --keep-empty-lines close_comment "$TEST_TMPDIR/demo" https://example.invalid/run
  [ "$status" -eq 0 ]
  [ "${lines[3]}" = "[first 15 bytes cut]" ]
  [ "${lines[4]}" = "$tail" ]
}

# === arch_issue_body and arch_close_comment ===

@test "arch_issue_body: names the package, the version, the arches and the run" {
  run arch_issue_body jdk-temurin-ea-bin 28+23 "aarch64 riscv64" https://example.invalid/run
  [ "$status" -eq 0 ]
  [ "$(printf '%s\n' "${lines[@]:0:4}")" = $'Package: `jdk-temurin-ea-bin`\nVersion: `28+23`\nMissing arches: `aarch64 riscv64`\nRun: https://example.invalid/run' ]
}

@test "arch_close_comment: names the package and the run" {
  run arch_close_comment jdk-temurin-ea-bin https://example.invalid/run
  [ "$status" -eq 0 ]
  [[ "$output" == *'`jdk-temurin-ea-bin`'*' https://example.invalid/run.' ]]
}

# === failure_host and failed_hosts ===

@test "failure_host: names the host that check-all.sh recorded for the failed check" {
  mkdir -p "$TEST_TMPDIR/st"
  printf '%s\n' 'check_failed: → Checking demo (strategy: git-tag, current: 1.0)' \
    'fatal: remote error: see https://github.com/status' \
    'Failed to fetch tags from https://git.example.org/demo.git' >"$TEST_TMPDIR/st/demo"
  printf 'other\tgithub.com\ndemo\tgit.example.org\n' >"$TEST_TMPDIR/st/_hosts"
  run failure_host "$TEST_TMPDIR/st/demo"
  [ "$status" -eq 0 ]
  [ "$output" = "git.example.org" ]
}

@test "failure_host: names the host of its own package alone" {
  mkdir -p "$TEST_TMPDIR/st"
  echo "check_failed: 503" >"$TEST_TMPDIR/st/1e2"
  printf '1e2\tgithub.com\n100\tgitlab.com\n' >"$TEST_TMPDIR/st/_hosts"
  run failure_host "$TEST_TMPDIR/st/1e2"
  [ "$status" -eq 0 ]
  [ "$output" = "github.com" ]
}

# Servers write the text of the error, so a URL there names no host
@test "failure_host: names no host from the text of the error" {
  mkdir -p "$TEST_TMPDIR/st"
  echo "check_failed: https://api.github.com/repos/o/demo/releases/latest: The requested URL returned error: 503" >"$TEST_TMPDIR/st/demo"
  run failure_host "$TEST_TMPDIR/st/demo"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "failure_host: names the host that check-all.sh recorded for the failed update" {
  mkdir -p "$TEST_TMPDIR/st"
  echo "update_failed: Failed to clone AUR repo https://aur.archlinux.org/demo.git after 3 attempts" >"$TEST_TMPDIR/st/demo"
  printf 'demo\taur.archlinux.org\n' >"$TEST_TMPDIR/st/_hosts"
  run failure_host "$TEST_TMPDIR/st/demo"
  [ "$status" -eq 0 ]
  [ "$output" = "aur.archlinux.org" ]
  echo "up_to_date" >"$TEST_TMPDIR/st/demo"
  run failure_host "$TEST_TMPDIR/st/demo"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "failure_host: prints nothing for a line of _hosts that names no host" {
  local line
  mkdir -p "$TEST_TMPDIR/st"
  echo "check_failed: boom" >"$TEST_TMPDIR/st/demo"
  for line in $'demo\tapi.github.com x' $'demo\tGitHub.com' $'demo\t' $'demo\tgithub.com\textra' 'demo github.com' \
    $'demo\tgİthub.com'; do
    printf '%s\n' "$line" >"$TEST_TMPDIR/st/_hosts"
    run failure_host "$TEST_TMPDIR/st/demo"
    [ "$status" -eq 0 ]
    [ -z "$output" ] || {
      echo "taken: ${line@Q} as $output"
      return 1
    }
  done
}

# Writes into $TEST_TMPDIR/st the statuses of $2 packages, named $4 and a number, whose
# $1, check or update, failed on host $3, and their lines of _hosts
fail_on() {
  local i
  mkdir -p "$TEST_TMPDIR/st"
  for ((i = 1; i <= $2; i++)); do
    echo "$1_failed: https://$3/repos/o/$4$i/tags: The requested URL returned error: 503" >"$TEST_TMPDIR/st/$4$i"
    printf '%s\t%s\n' "$4$i" "$3" >>"$TEST_TMPDIR/st/_hosts"
  done
}

@test "failed_hosts: names a host once the checks of 5 of its packages failed" {
  fail_on check 4 api.github.com a
  run failed_hosts "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  fail_on check 5 api.github.com a
  run failed_hosts "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ "$output" = "check api.github.com a1 a2 a3 a4 a5" ]
}

@test "failed_hosts: names each host on a line of its own" {
  fail_on check 6 github.com g
  fail_on check 5 api.github.com a
  fail_on check 4 gitlab.com l
  run failed_hosts "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ "$output" = $'check api.github.com a1 a2 a3 a4 a5\ncheck github.com g1 g2 g3 g4 g5 g6' ]
}

@test "failed_hosts: counts the failed updates of a host apart from its failed checks" {
  fail_on check 4 aur.archlinux.org c
  fail_on update 4 aur.archlinux.org u
  echo "up_to_date" >"$TEST_TMPDIR/st/b"
  run failed_hosts "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  fail_on update 5 aur.archlinux.org u
  run failed_hosts "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ "$output" = "update aur.archlinux.org u1 u2 u3 u4 u5" ]
  fail_on check 5 aur.archlinux.org c
  run failed_hosts "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ "$output" = $'check aur.archlinux.org c1 c2 c3 c4 c5\nupdate aur.archlinux.org u1 u2 u3 u4 u5' ]
}

@test "failed_hosts: prints nothing for a directory without statuses" {
  mkdir -p "$TEST_TMPDIR/st"
  run failed_hosts "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "waiting_updates: prints the packages whose update did not start" {
  local st="$TEST_TMPDIR/st"
  mkdir -p "$st"
  echo "new_version: 2.0" >"$st/a"
  echo "available_downgrade: 1.0" >"$st/b"
  echo "new_build: 1.0" >"$st/c"
  echo "arch_back: 1.0 aarch64" >"$st/d"
  echo "source_check: 1.0" >"$st/e"
  echo "up_to_date" >"$st/f"
  echo "updated: 2.0" >"$st/g"
  echo "held: 2.0" >"$st/h"
  echo "cooldown: 2026-12-24" >"$st/i"
  echo "unchecked: the check ran out of its 20 minutes in this run" >"$st/j"
  # Errors of failed updates hold lines of upstream
  printf 'update_failed: fatal: remote error\nnew_version: 2.0\n' >"$st/k"
  echo "update_failed: the prepare job had no time left for this package" >"$st/l"
  echo "newer: 1.0.0" >"$st/_upstream"
  run waiting_updates "$st"
  [ "$status" -eq 0 ]
  [ "$output" = $'a\nb\nc\nd\ne\nl' ]
}

@test "waiting_updates: prints nothing for a directory without statuses" {
  mkdir -p "$TEST_TMPDIR/st"
  run waiting_updates "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# === host_issue_body and host_close_comment ===

@test "host_issue_body: lists each package with its error in a code block" {
  mkdir -p "$TEST_TMPDIR/st"
  echo "check_failed: https://api.github.com/a: error: 503" >"$TEST_TMPDIR/st/a"
  printf '%s\n' 'check_failed: https://api.github.com/b: ``` @octocat' 'second line' >"$TEST_TMPDIR/st/b"
  run host_issue_body "$TEST_TMPDIR/st" api.github.com https://example.invalid/run a b
  [ "$status" -eq 0 ]
  expected=$(
    cat <<'EOF'
Host: `api.github.com`
Status: check failed
Run: https://example.invalid/run

Package: `a`

```
https://api.github.com/a: error: 503
```

Package: `b`

````
https://api.github.com/b: ``` @octocat
second line
````

Auto-created by update workflow, which closes it when fewer than 5 packages of the host fail to check.
EOF
  )
  [ "$output" = "$expected" ]
}

@test "host_issue_body: names the failed update of its packages" {
  mkdir -p "$TEST_TMPDIR/st"
  echo "update_failed: Failed to clone AUR repo https://aur.archlinux.org/a.git after 3 attempts" >"$TEST_TMPDIR/st/a"
  run host_issue_body "$TEST_TMPDIR/st" aur.archlinux.org https://example.invalid/run a
  [ "$status" -eq 0 ]
  [ "${lines[1]}" = "Status: update failed" ]
  [[ "$output" == *$'\n```\nFailed to clone AUR repo https://aur.archlinux.org/a.git after 3 attempts\n```\n'* ]]
  [[ "$output" == *" fail to update." ]]
}

# Writes into $TEST_TMPDIR/st the statuses of $1 packages, named $2 and a number,
# whose errors hold $3 characters
long_failures() {
  local i tail
  mkdir -p "$TEST_TMPDIR/st"
  tail=$(printf 'x%.0s' $(seq "$3"))
  for ((i = 1; i <= $1; i++)); do
    echo "check_failed: ${tail}" >"$TEST_TMPDIR/st/$2$i"
  done
}

# Prints the packages named $2 and a number from 1 to $1
numbered() {
  local i
  for ((i = 1; i <= $1; i++)); do
    printf '%s\n' "$2$i"
  done
}

@test "host_issue_body: cuts each error to an equal share of the room, 4000 characters at most" {
  local packages
  long_failures 5 p 4004
  mapfile -t packages < <(numbered 5 p)
  run --keep-empty-lines host_issue_body "$TEST_TMPDIR/st" h https://example.invalid/run "${packages[@]}"
  [ "$status" -eq 0 ]
  [ "${lines[7]}" = "[first 4 bytes cut]" ]
  [ "$(grep -c '^\[first 4 bytes cut\]$' <<<"$output")" -eq 5 ]
  long_failures 20 p 4004
  mapfile -t packages < <(numbered 20 p)
  run host_issue_body "$TEST_TMPDIR/st" h https://example.invalid/run "${packages[@]}"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^Package: `p[0-9]*`$' <<<"$output")" -eq 20 ]
  [ "$(grep -c '^\[first 10[0-9][0-9] bytes cut\]$' <<<"$output")" -eq 20 ]
  [[ "$output" != *"no room"* ]]
  local LC_ALL=C.UTF-8
  ((${#output} <= 60000 && ${#output} > 59900))
}

# Prints how many packages body $1 holds: those with an error, those named and those counted
body_packages() {
  local named=0 counted=0 line
  line=$(grep '^This issue has no room for the errors of ' <<<"$1") || true
  if [[ -n "$line" ]]; then
    named=$(grep -o '`[^`]*`' <<<"$line" | grep -c .) || true
    [[ ! "$line" =~ ([0-9]+)\ (more\ )?packages?\.$ ]] || counted=${BASH_REMATCH[1]}
  fi
  echo $(($(grep -c '^Package: `' <<<"$1") + named + counted))
}

# GitHub refuses the body of an issue over 65536 characters
@test "host_issue_body: names the packages past the room of 60000 characters" {
  local packages
  long_failures 1000 package-name-of-30-characters- 4000
  mapfile -t packages < <(numbered 1000 package-name-of-30-characters-)
  run host_issue_body "$TEST_TMPDIR/st" api.github.com https://github.com/owner/repo/actions/runs/1 "${packages[@]}"
  [ "$status" -eq 0 ]
  [ "$(body_packages "$output")" -eq 1000 ]
  [[ "$output" == *$'\n\nThis issue has no room for the errors of `package-name-of-30-characters-'*$'` and `package-name-of-30-characters-1000`.\n\nAuto-created by update workflow,'* ]]
  [ "$(grep -c '^Package: `' <<<"$output")" -eq 42 ]
  local LC_ALL=C.UTF-8
  ((${#output} <= 60000))
}

@test "host_issue_body: counts the packages whose names pass the room too" {
  local packages name
  name=$(printf 'n%.0s' {1..80})
  long_failures 1000 "$name" 4000
  mapfile -t packages < <(numbered 1000 "$name")
  run host_issue_body "$TEST_TMPDIR/st" api.github.com https://github.com/owner/repo/actions/runs/1 "${packages[@]}"
  [ "$status" -eq 0 ]
  [ "$(grep -c '^Package: `' <<<"$output")" -eq 0 ]
  [ "$(body_packages "$output")" -eq 1000 ]
  local tail_re=$'` and [0-9]+ more packages\\.\n\nAuto-created'
  [[ "$output" =~ $tail_re ]]
  local LC_ALL=C.UTF-8
  ((${#output} <= 60000 && ${#output} > 59800))
}

@test "host_named: prints the packages that a host issue names, then the count of the others" {
  local packages name
  mkdir -p "$TEST_TMPDIR/st"
  echo "check_failed: https://api.github.com/a: error: 503" >"$TEST_TMPDIR/st/a"
  # Errors hold any text, also lines of the form of the names
  printf '%s\n' 'check_failed: ``` Package: `x`' 'Package: `y`' 'This issue has no room for the errors of `z`.' >"$TEST_TMPDIR/st/b"
  host_issue_body "$TEST_TMPDIR/st" api.github.com https://example.invalid/run a b >"$TEST_TMPDIR/body"
  run host_named <"$TEST_TMPDIR/body"
  [ "$status" -eq 0 ]
  [ "$output" = $'a\nb' ]
  # Comments of the workflow name the packages that joined the issue
  host_added_comment check api.github.com https://example.invalid/run 0123456789abcdef c d >"$TEST_TMPDIR/comment"
  run host_named <"$TEST_TMPDIR/comment"
  [ "$status" -eq 0 ]
  [ "$output" = $'c\nd' ]
  host_added_comment update aur.archlinux.org https://example.invalid/run "" e f >"$TEST_TMPDIR/comment"
  run host_named <"$TEST_TMPDIR/comment"
  [ "$status" -eq 0 ]
  [ "$output" = $'e\nf' ]
  long_failures 1000 package-name-of-30-characters- 4000
  mapfile -t packages < <(numbered 1000 package-name-of-30-characters-)
  host_issue_body "$TEST_TMPDIR/st" h https://example.invalid/run "${packages[@]}" >"$TEST_TMPDIR/body"
  run host_named <"$TEST_TMPDIR/body"
  [ "$status" -eq 0 ]
  [ "$output" = "$(printf '%s\n' "${packages[@]}")" ]
  name=$(printf 'n%.0s' {1..80})
  long_failures 1000 "$name" 4000
  mapfile -t packages < <(numbered 1000 "$name")
  host_issue_body "$TEST_TMPDIR/st" h https://example.invalid/run "${packages[@]}" >"$TEST_TMPDIR/body"
  run host_named <"$TEST_TMPDIR/body"
  [ "$status" -eq 0 ]
  [[ "${lines[-1]}" =~ ^counted\ [0-9]+$ ]]
  [ $((${#lines[@]} - 1 + ${lines[-1]#counted })) -eq 1000 ]
}

@test "host_close_comment: names the least count of a host issue, the host and the run" {
  run host_close_comment check api.github.com https://example.invalid/run
  [ "$status" -eq 0 ]
  [[ "$output" == *" $HOST_ISSUE_MIN "*'`api.github.com` failed to check in https://example.invalid/run.' ]]
  run host_close_comment update aur.archlinux.org https://example.invalid/run
  [ "$status" -eq 0 ]
  [[ "$output" == *" $HOST_ISSUE_MIN "*'`aur.archlinux.org` failed to update in https://example.invalid/run.' ]]
}

# === status_label and run_summary ===

@test "status_label: names a status as the package table shows it" {
  run status_label up_to_date
  [ "$output" = "✅ up to date" ]
  run status_label "updated: 1.2.0"
  [ "$output" = "📦 updated to 1.2.0" ]
  run status_label "check_failed: boom"
  [ "$output" = "❌ failed" ]
  run status_label "update_failed: boom"
  [ "$output" = "❌ failed" ]
  run status_label "cooldown: 2026-11-12"
  [ "$output" = "💤 next update 2026-11-12" ]
  run status_label "unchecked: the check ran out of its 20 minutes in this run"
  [ "$output" = "⌛ not checked in this run" ]
  run status_label "source_check: 1.0.0"
  [ "$output" = "🔎 1.0.0 sources checked" ]
  run status_label "moved: 1.0.0"
  [ "$output" = "✋ 1.0.0 source moved" ]
  run status_label "unknown: 1.0"
  [ "$output" = "✅ tracking" ]
}

@test "status_label: names the arches out of a package" {
  [ "$(status_label "updated: 28+23" aarch64 28+23)" = "📦 updated to 28+23 without aarch64" ]
  [ "$(status_label up_to_date "aarch64 riscv64" 28+23)" = "⚠️ 28+23 without aarch64 riscv64" ]
  [ "$(status_label "arch_back: 28+23 aarch64" "" 28+23)" = "✨ aarch64 for 28+23 available" ]
  [ "$(status_label "arch_added: 28+23 aarch64 riscv64" powerpc64le 28+23)" = "📦 aarch64 riscv64 added to 28+23" ]
  [ "$(status_label "new_version: 28+24" aarch64 28+23)" = "✨ 28+24 available" ]
  [ "$(status_label "check_failed: boom" aarch64 28+23)" = "❌ failed" ]
  [ "$(status_label up_to_date "" 28+23)" = "✅ up to date" ]
  [ "$(status_label "updated: 28+24" "" 28+24)" = "📦 updated to 28+24" ]
}

# With publish skipped, the issues job reads the statuses of check as
# builder wrote them
@test "clean_statuses: a status that --publish would refuse becomes a check failure" {
  make_statuses ok=up_to_date failed="check_failed: <b>x</b>" new="new_version: 2.0" day="cooldown: 2026-11-12" \
    held="held: 1.0\` @octocat [x](https://example.invalid) \`" pending="pending: <b>x</b>" \
    lines=$'updated: 2.0\n| x |' day2="cooldown: tomorrow" other="exploded: 1.0" _alerts=$'a\thold\tnote' \
    late="unchecked: the check ran out of its 20 minutes in this run"
  run clean_statuses "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/st/ok")" = up_to_date ]
  [ "$(cat "$TEST_TMPDIR/st/late")" = "unchecked: the check ran out of its 20 minutes in this run" ]
  [ "$(cat "$TEST_TMPDIR/st/failed")" = "check_failed: <b>x</b>" ]
  [ "$(cat "$TEST_TMPDIR/st/new")" = "new_version: 2.0" ]
  [ "$(cat "$TEST_TMPDIR/st/day")" = "cooldown: 2026-11-12" ]
  for name in held pending lines day2 other; do
    [ "$(cat "$TEST_TMPDIR/st/$name")" = "check_failed: invalid status from the check run" ]
  done
  [ "$(cat "$TEST_TMPDIR/st/_alerts")" = $'a\thold\tnote' ]
}

@test "clean_statuses: keeps an arch_back and an arch_added of a version and arch names" {
  make_statuses back="arch_back: 28+23 aarch64" added="arch_added: 28+23 aarch64 riscv64" bad="arch_added: 28+23 a b!" \
    bare="arch_added: 28+23" lead="arch_back: x aarch64" wide="arch_back: 28+23  aarch64" alone="arch_back: x86_64"
  run clean_statuses "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/st/back")" = "arch_back: 28+23 aarch64" ]
  [ "$(cat "$TEST_TMPDIR/st/added")" = "arch_added: 28+23 aarch64 riscv64" ]
  for name in bad bare lead wide alone; do
    [ "$(cat "$TEST_TMPDIR/st/$name")" = "check_failed: invalid status from the check run" ]
  done
}

@test "clean_statuses: keeps a source_check of a version and the lines of _sources of their form" {
  local c a
  c=$(printf 'c%.0s' {1..40})
  a=$(printf 'a%.0s' {1..64})
  local foo=$'foo\t'"$c"$'\t'"$a"$'\t\tv1.0\towner/repo\t'"$c"$'\t'"$a"$'\tapp.tar.gz/notes.txt' bar=$'bar\t'"$c"$'\t\taccept\tv`1`\to/r.x\t\t\t'
  make_statuses check="source_check: 1.0.0" bad="source_check: 1.0 x" \
    _sources="$foo"$'\n'"$bar"$'\nbaz\t'"$c"$'\t'"$a"$'\tlater\tv1\to/r\t\t\t\nqux\t\t'"$a"$'\t\tv1\to/r\t\t\t\nFoo\t'"$c"$'\t\t\tv1\to/r\t\t\t\nquux\t'"${c^^}"$'\t\t\tv1\to/r\t\t\t\ncorge\t'"$c"$'\t'"$a"$'\t\nnoproject\t'"$c"$'\t\t\tv1\tnone\t\t\t\nnotag\t'"$c"$'\t\t\t\to/r\t\t\t\nbell\t'"$c"$'\t\t\tv1\a\to/r\t\t\t\neight\t'"$c"$'\t\t\tv1\to/r\t\t\nten\t'"$c"$'\t\t\tv1\to/r\t\t\ta\tb'
  run clean_statuses "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/st/check")" = "source_check: 1.0.0" ]
  [ "$(cat "$TEST_TMPDIR/st/bad")" = "check_failed: invalid status from the check run" ]
  [ "$(cat "$TEST_TMPDIR/st/_sources")" = "$foo"$'\n'"$bar" ]
  make_statuses _sources=
  run clean_statuses "$TEST_TMPDIR/st"
  [ -f "$TEST_TMPDIR/st/_sources" ]
  [ ! -s "$TEST_TMPDIR/st/_sources" ]
}

@test "clean_statuses: keeps a moved of a version and the lines of _moved of their form" {
  local h
  h=$(printf 'e%.0s' {1..40})
  make_statuses moved="moved: 1.0.0" bad="moved: 1.0 x" \
    _moved=$'foo\t2\tsha256sums\thttps://x/a.tar.gz\tAB12\tab12\t'"$h"$'\nbar\t1.1\tb2sums_x86_64\tb::https://x/b\t1\t2\t'"$h"$'\nbaz\t1\tsums\tx\t1\t2\t'"$h"$'\nqux\t1\tmd5sums\tx\tz\t2\t'"$h"$'\nFoo\t1\tmd5sums\tx\t1\t2\t'"$h"$'\ncorge\t1\tmd5sums\tx\t1\t'"$h"$'\nrel\tx\tmd5sums\tx\t1\t2\t'"$h"$'\nbell\t1\tmd5sums\tx\ay\t1\t2\t'"$h"$'\nnohead\t1\tmd5sums\tx\t1\t2\nshort\t1\tmd5sums\tx\t1\t2\teeee'
  run clean_statuses "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/st/moved")" = "moved: 1.0.0" ]
  [ "$(cat "$TEST_TMPDIR/st/bad")" = "check_failed: invalid status from the check run" ]
  [ "$(cat "$TEST_TMPDIR/st/_moved")" = $'foo\t2\tsha256sums\thttps://x/a.tar.gz\tAB12\tab12\t'"$h"$'\nbar\t1.1\tb2sums_x86_64\tb::https://x/b\t1\t2\t'"$h" ]
}

@test "clean_statuses: keeps the lines of _others of their form" {
  local c
  c=$(printf '3%.0s' {1..40})
  make_statuses _others="foo"$'\t1.0-1\t'"$c"$'\tJane Doe\tunsigned\tFix\nbar\t1.0-1\t'"$c"$'\t\tunsigned\t\nbaz\t1.0-1\tx\tJane\tunsigned\tFix\nqux\t1.0-1\t'"$c"$'\tJane\tunsigned\tFix\x1bit\ncorge\t1.0-1\t'"$c"$'\tJane\tunsigned\tFix\tmore\ngrault\t1.0-1\t'"$c"$'\tJane\t\tFix'
  run clean_statuses "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/st/_others")" = "foo"$'\t1.0-1\t'"$c"$'\tJane Doe\tunsigned\tFix\nbar\t1.0-1\t'"$c"$'\t\tunsigned\t' ]
}

@test "clean_statuses: an _upstream of another form than newer or current and a version goes" {
  make_statuses _upstream="newer: 0.12.0"
  run clean_statuses "$TEST_TMPDIR/st"
  [ "$(cat "$TEST_TMPDIR/st/_upstream")" = "newer: 0.12.0" ]
  make_statuses _upstream="newer: 0.12.0 [x](https://example.invalid)"
  run clean_statuses "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/st/_upstream" ]
}

# builder writes _requirements, and the issue names each package and takes its text from the kind
@test "clean_statuses: keeps the lines of _requirements that name a package and python or ruby" {
  make_statuses _requirements=$'foo\tpython\nfoo\truby\nbar\tperl\nFoo\tpython\n_x\tpython\nbaz\tpython\textra\nqux python\n@octocat\truby\nfoo-2\truby'
  run clean_statuses "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/st/_requirements")" = $'foo\tpython\nfoo\truby\nfoo-2\truby' ]
  make_statuses _requirements=
  run clean_statuses "$TEST_TMPDIR/st"
  [ -f "$TEST_TMPDIR/st/_requirements" ]
  [ ! -s "$TEST_TMPDIR/st/_requirements" ]
}

@test "clean_statuses: keeps the lines of _without that name a package, a version and arches" {
  make_statuses _without=$'foo\t28+23\taarch64 riscv64\nbar baz\t1.0\taarch64\nqux\t1.0 x\taarch64\nquux\t1.0\tAArch64\ncorge\t1.0\t\ngrault\t1.0\taarch64\textra\nfoo-2\t2.0\triscv64\nFoo\t1.0\taarch64\n_x\t1.0\taarch64'
  run clean_statuses "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/st/_without")" = $'foo\t28+23\taarch64 riscv64\nfoo-2\t2.0\triscv64' ]
  make_statuses _without=
  run clean_statuses "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ -f "$TEST_TMPDIR/st/_without" ]
  [ ! -s "$TEST_TMPDIR/st/_without" ]
}

@test "clean_statuses: keeps the lines of _without that name a package alone" {
  make_statuses _without=$'bad\nfoo\t28+23\taarch64\nBad\n_x\nbad\t\nfoo-2'
  run clean_statuses "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/st/_without")" = $'bad\nfoo\t28+23\taarch64\nfoo-2' ]
}

@test "clean_statuses: keeps the lines of _hosts that name a package and a host" {
  make_statuses _hosts=$'foo\tapi.github.com\nbar baz\tgithub.com\nqux\tGitHub.com\nquux\t\ncorge\tgithub.com\textra\nfoo-2\tgit.example.org\n_x\tgithub.com\ngrault\tgİthub.com\nFoo\tgithub.com'
  run clean_statuses "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/st/_hosts")" = $'foo\tapi.github.com\nfoo-2\tgit.example.org' ]
}

# Helper: writes the statuses given as name=status pairs to $TEST_TMPDIR/st
make_statuses() {
  local pair
  mkdir -p "$TEST_TMPDIR/st"
  for pair in "$@"; do
    printf '%s\n' "${pair#*=}" >"$TEST_TMPDIR/st/${pair%%=*}"
  done
}

@test "run_summary: counts the packages when all are up to date" {
  make_statuses foo=up_to_date bar=up_to_date _upstream="newer: 9.9.9"
  run run_summary "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ "$output" = "2 packages, all up to date." ]
  rm "$TEST_TMPDIR/st/bar"
  run run_summary "$TEST_TMPDIR/st"
  [ "$output" = "1 package, all up to date." ]
}

@test "run_summary: lists the packages that are not up to date, and the errors in code blocks" {
  make_statuses a=up_to_date bar='check_failed: rejected `1.0` @octocat' baz="held: 2.0" \
    foo="updated: 1.2.0" qux=$'update_failed: a ``` b\nc' _alerts=$'baz\thold\tnote'
  run run_summary "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  expected=$(
    cat <<'EOF'
5 packages, 1 up to date.

| Package | Status |
|---|---|
| `bar` | ❌ failed |
| `baz` | ✋ 2.0 held |
| `foo` | 📦 updated to 1.2.0 |
| `qux` | ❌ failed |

`bar`: check failed

```
rejected `1.0` @octocat
```

`qux`: update failed

````
a ``` b
c
````
EOF
  )
  [ "$output" = "$expected" ]
}

@test "run_summary: names the arches that an update leaves out" {
  make_statuses foo="updated: 1.1" fo="updated: 2.0" baz=up_to_date _without=$'baz\t3.0\taarch64\n\nfoo\t1.1\taarch64 riscv64\nfo'
  run run_summary "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "3 packages, 1 up to date." ]
  [[ "$output" == *"| \`foo\` | $(status_label "updated: 1.1" "aarch64 riscv64") |"* ]]
  [[ "$output" == *"| \`fo\` | $(status_label "updated: 2.0") |"* ]]
}

# GitHub shows no summary of a step past 1 MiB
@test "run_summary: keeps within RUN_SUMMARY_MAX bytes and counts the errors past it" {
  local LC_ALL=C
  make_statuses a="check_failed: $(printf 'x%.0s' {1..300})" b="check_failed: $(printf 'y%.0s' {1..300})" \
    c="update_failed: $(printf 'z%.0s' {1..300})" d="unchecked: out of time"
  RUN_SUMMARY_MAX=900 run run_summary "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  ((${#output} <= 900))
  [[ "$output" == *'`a`: check failed'* && "$output" != *'`b`: '* && "$output" != *'`c`: '* ]]
  [[ "$output" == *$'\n\nThe log of the step Write the run summary holds the errors of 2 more packages.\n\nNot checked in this run: `d`.' ]]
  RUN_SUMMARY_MAX=400 run run_summary "$TEST_TMPDIR/st"
  [[ "$output" == *$'|\n\nThe log of the step Write the run summary holds the errors of 3 more packages.\n'* ]]
  rm "$TEST_TMPDIR/st/c"
  RUN_SUMMARY_MAX=400 run run_summary "$TEST_TMPDIR/st"
  [[ "$output" == *$'\n\nThe log of the step Write the run summary holds the errors of 2 more packages.\n'* ]]
  rm "$TEST_TMPDIR/st/b"
  RUN_SUMMARY_MAX=400 run run_summary "$TEST_TMPDIR/st"
  [[ "$output" == *$'\n\nThe log of the step Write the run summary holds the error of 1 more package.\n'* ]]
}

# Errors hold text of upstream, and a line of it can look like a workflow command
@test "log_errors: prints each whole error with workflow commands stopped" {
  local token
  make_statuses a=up_to_date b=$'check_failed: one\n::error::two' c="update_failed: three" d="held: 1.0" _alerts=x
  run log_errors "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^::stop-commands::([0-9a-f]{32})$'\n' ]]
  token=${BASH_REMATCH[1]}
  [ "$output" = "::stop-commands::$token"$'\nb: check failed\none\n::error::two\n\nc: update failed\nthree\n\n'"::$token::" ]
  rm -rf "$TEST_TMPDIR/st"
  make_statuses a=up_to_date d="held: 1.0"
  run log_errors "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "run_summary: names the packages the check did not reach in one line" {
  make_statuses foo=up_to_date bar="unchecked: the check ran out of its 20 minutes in this run" \
    baz="unchecked: the check ran out of its 20 minutes in this run"
  run run_summary "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ "$output" = $'3 packages, 1 up to date.\n\nNot checked in this run: `bar`, `baz`.' ]

  rm -rf "$TEST_TMPDIR/st"
  make_statuses foo="check_failed: boom" bar="unchecked: the check ran out of its 20 minutes in this run"
  run run_summary "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [[ "$output" == $'2 packages, 0 up to date.\n\n| Package | Status |\n|---|---|\n| `foo` | ❌ failed |\n'*$'\nNot checked in this run: `bar`.' ]]
}

@test "run_summary: lists an update in its cooldown, not among the errors" {
  make_statuses foo=up_to_date bar="cooldown: 2026-11-12"
  run run_summary "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ "$output" = $'2 packages, 1 up to date.\n\n| Package | Status |\n|---|---|\n| `bar` | 💤 next update 2026-11-12 |' ]
}

@test "run_summary: prints nothing without the status of a package" {
  make_statuses _upstream="newer: 9.9.9"
  run run_summary "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ -z "$output" ]

  # Repositories without packages leave the directory empty
  rm "$TEST_TMPDIR/st/_upstream"
  run run_summary "$TEST_TMPDIR/st"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# === aur_export and aur_reanchor ===

# Helper: a repo with a file, an executable, a symlink out of the repo and a
# directory, cloned to $TEST_TMPDIR/clone without a checkout
make_export_clone() {
  local repo="$TEST_TMPDIR/tree"
  git init -q -b master "$repo"
  echo "pkgver=1.0.0" >"$repo/PKGBUILD"
  printf '#!/bin/sh\n' >"$repo/run.sh"
  chmod +x "$repo/run.sh"
  ln -s /etc/hostname "$repo/link"
  mkdir "$repo/dir"
  echo inside >"$repo/dir/file"
  git -C "$repo" add .
  git -C "$repo" -c user.name=aur -c user.email=aur@example.invalid \
    -c commit.gpgsign=false commit -qm tree
  git clone -q --no-checkout "$repo" "$TEST_TMPDIR/clone"
}

@test "aur_export: writes the files of HEAD and stands in for links and directories" {
  make_export_clone
  run aur_export "$TEST_TMPDIR/clone" "$TEST_TMPDIR/files"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/files/PKGBUILD")" = "pkgver=1.0.0" ]
  [ -f "$TEST_TMPDIR/files/run.sh" ]
  [ ! -L "$TEST_TMPDIR/files/run.sh" ]
  [ -L "$TEST_TMPDIR/files/link" ]
  [ "$(readlink "$TEST_TMPDIR/files/link")" != /etc/hostname ]
  [ -d "$TEST_TMPDIR/files/dir" ]
  [ -z "$(ls -A "$TEST_TMPDIR/files/dir")" ]
  [ ! -e "$TEST_TMPDIR/clone/PKGBUILD" ]
}

# git mktree refuses the name x/PKGBUILD, so the tree is written byte for byte
@test "aur_export: skips a tree entry whose name holds a slash" {
  local clone="$TEST_TMPDIR/clone" blob hex tree commit
  make_export_clone
  blob=$(git -C "$clone" rev-parse HEAD:PKGBUILD)
  hex=$(sed 's/../\\x&/g' <<<"$blob")
  printf '%b' "100644 PKGBUILD\\0${hex}100644 x/PKGBUILD\\0${hex}" >"$TEST_TMPDIR/tree.raw"
  tree=$(git -C "$clone" hash-object -t tree --literally -w "$TEST_TMPDIR/tree.raw")
  commit=$(git -C "$clone" -c user.name=aur -c user.email=aur@example.invalid commit-tree "$tree" -m slash)
  git -C "$clone" update-ref HEAD "$commit"
  run aur_export "$clone" "$TEST_TMPDIR/files"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/files/PKGBUILD")" = "pkgver=1.0.0" ]
  [ ! -e "$TEST_TMPDIR/files/x" ]
}

@test "aur_reanchor: puts a clone without a checkout on master and checks nothing out" {
  make_export_clone
  local clone="$TEST_TMPDIR/clone"
  git -C "$clone" update-ref --no-deref HEAD "$(git -C "$clone" rev-parse HEAD)"
  git -C "$clone" branch -q -D master
  run aur_reanchor "$clone" --no-checkout
  [ "$status" -eq 0 ]
  [ "$(git -C "$clone" symbolic-ref HEAD)" = "refs/heads/master" ]
  [ "$(git -C "$clone" rev-parse master)" = "$(git -C "$clone" rev-parse origin/master)" ]
  [ ! -e "$clone/PKGBUILD" ]
}

@test "aur_reanchor: leaves the repository of a git alias that runs the script in a linked work tree" {
  local repo="$TEST_TMPDIR/packages-repo" before
  make_staged_aur_clone aur
  make_staged_aur_clone packages-repo
  git -C "$repo" -c user.name=a -c user.email=a@example.invalid commit -qm local
  before=$(git -C "$repo" rev-parse master)
  git -C "$repo" checkout -q -b work
  git -C "$repo" worktree add -q --detach "$TEST_TMPDIR/linked" master
  cat >"$TEST_TMPDIR/update.sh" <<'UPDATE'
source "$TEST_TMPDIR/scripts/lib.sh"
aur_clone "file://$TEST_TMPDIR/aur.git" "$TEST_TMPDIR/next" --no-checkout
aur_reanchor "$TEST_TMPDIR/next" --no-checkout
UPDATE
  # git exports GIT_DIR to an alias in a linked work tree
  run git -C "$TEST_TMPDIR/linked" -c "alias.update=!bash $TEST_TMPDIR/update.sh" update
  [ "$status" -eq 0 ]
  [ "$(git -C "$repo" rev-parse master)" = "$before" ]
  run ! git -C "$TEST_TMPDIR/linked" symbolic-ref -q HEAD
}

# === aur_others ===

# Helper: commit with subject $3 to repo $TEST_TMPDIR/others as author $1 <$2>
others_commit() {
  [[ -d "$TEST_TMPDIR/others" ]] || git init -q -b master "$TEST_TMPDIR/others"
  git -C "$TEST_TMPDIR/others" -c user.name="$1" -c user.email="$2" -c commit.gpgsign=false \
    commit -q --allow-empty -m "$3"
}

@test "aur_others: lists the commits above the newest one of the AUR author of the job, newest first" {
  others_commit Owner owner@example.invalid "1.0.0 release from github-release"
  others_commit "Jane Doe" jane@example.invalid "Fix the desktop file"
  others_commit "Jane Doe" jane@example.invalid "Add a patch"
  GIT_AUTHOR_NAME=Owner GIT_AUTHOR_EMAIL=owner@example.invalid run aur_others "$TEST_TMPDIR/others"
  [ "$status" -eq 0 ]
  [ "$output" = "$(git -C "$TEST_TMPDIR/others" log -2 --format=$'%H\t%an\tunsigned\t%s')" ]
  others_commit Owner owner@example.invalid "1.1.0 release from github-release"
  GIT_AUTHOR_NAME=Owner GIT_AUTHOR_EMAIL=owner@example.invalid run aur_others "$TEST_TMPDIR/others"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# Packages that aurtomator has not pushed yet have commits of others alone
@test "aur_others: lists nothing without a commit of the name and the email of the AUR author" {
  others_commit aurtomator other@example.invalid "1.0.0 release from github-release"
  others_commit "Jane Doe" jane@example.invalid "Fix the desktop file"
  run aur_others "$TEST_TMPDIR/others"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# Names and subjects come from other people, and a tab of theirs would split the line
@test "aur_others: puts a space for each tab and control character of names and subjects" {
  others_commit aurtomator aurtomator@users.noreply.github.com "1.0.0 release from github-release"
  others_commit $'Jane\tDoe' jane@example.invalid "Fix"$'\t'"the"$'\x1b'"file"$'\xc2\x9b'"end"
  run aur_others "$TEST_TMPDIR/others"
  [ "$status" -eq 0 ]
  [ "$output" = "$(git -C "$TEST_TMPDIR/others" rev-parse HEAD)"$'\tJane Doe\tunsigned\tFix the file end' ]
}

# Format characters of Unicode such as U+202E reorder the line on the screen; their neighbors stay
@test "aur_others: puts a space for each format character and line or paragraph separator of names and subjects" {
  local -a texts
  local i want=""
  # Ten characters a commit, since aur_others cuts longer names
  mapfile -t texts < <(python3 -I -c 'import unicodedata as u
blank = {i for i in range(128, 0x110000) if u.category(chr(i)) in ("Cf", "Zl", "Zp")}
cps = sorted(blank | {i + d for i in blank for d in (-1, 1)})
for n in range(0, len(cps), 10):
    print("x".join(map(chr, cps[n:n + 10])))
    print("x".join(" " if i in blank else chr(i) for i in cps[n:n + 10]))')
  [ "${#texts[@]}" -gt 40 ]
  others_commit aurtomator aurtomator@users.noreply.github.com "1.0.0 release from github-release"
  for ((i = 0; i < ${#texts[@]}; i += 2)); do
    others_commit "Jane${texts[i]}Doe" jane@example.invalid "Fix${texts[i]}end"
    want="$(git -C "$TEST_TMPDIR/others" rev-parse HEAD)"$'\t'"Jane${texts[i + 1]}Doe"$'\tunsigned\t'"Fix${texts[i + 1]}end"$'\n'"$want"
  done
  run aur_others "$TEST_TMPDIR/others"
  [ "$status" -eq 0 ]
  [ "$output" = "${want%$'\n'}" ]
}

# Whoever pushes to the AUR repo chooses the length of both texts
@test "aur_others: cuts a long name and a long subject between two characters" {
  local long euros name subject whole
  long=$(printf 'é%.0s' {1..300})
  euros=$(printf '€%.0s' {1..300})
  name=$(printf 'n%.0s' {1..100})
  subject=$(printf 's%.0s' {1..200})
  others_commit aurtomator aurtomator@users.noreply.github.com "1.0.0 release from github-release"
  others_commit "$name" jane@example.invalid "$subject"
  whole=$(git -C "$TEST_TMPDIR/others" rev-parse HEAD)
  others_commit "Jo$euros" jane@example.invalid "Fix$long"
  run aur_others "$TEST_TMPDIR/others"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "$(git -C "$TEST_TMPDIR/others" rev-parse HEAD)"$'\t'"Jo${euros:0:32}..."$'\tunsigned\t'"Fix${long:0:98}..." ]
  [ "${lines[1]}" = "$whole"$'\t'"$name"$'\tunsigned\t'"$subject" ]
}

# Hand over drops files past 1048576 bytes, and publish fails without aur-log
@test "aur_log: keeps the newest 1000 commits of others and a subject of 2 MiB within the limit of Hand over" {
  local i now log="$TEST_TMPDIR/aur-log"
  others_commit aurtomator aurtomator@users.noreply.github.com "1.0.0 release from github-release"
  now=$(date +%s)
  {
    printf 'commit refs/heads/master\ncommitter Jane Doe <jane@example.invalid> %s +0000\ndata 5\nFix 0\nfrom refs/heads/master^0\n\n' "$now"
    for ((i = 1; i <= 1000; i++)); do
      printf 'commit refs/heads/master\ncommitter Jane Doe <jane@example.invalid> %s +0000\ndata %s\nFix %s\n\n' "$((now + i))" "$((4 + ${#i}))" "$i"
    done
  } | git -C "$TEST_TMPDIR/others" fast-import --quiet
  head -c 2097152 /dev/zero | tr '\0' x >"$TEST_TMPDIR/subject"
  git -C "$TEST_TMPDIR/others" -c user.name=Jane -c user.email=jane@example.invalid -c commit.gpgsign=false \
    commit -q --allow-empty -F "$TEST_TMPDIR/subject"
  aur_log "$TEST_TMPDIR/others" HEAD "$TEST_TMPDIR/signers" "$TEST_TMPDIR/maintainers" >"$log"
  [ "$(stat -c %s "$log")" -le 1048576 ]
  [ "$(wc -l <"$log")" -eq 1001 ]
  [ "$(sed -n 3p "$log" | cut -f 4)" = "Fix 1000" ]
  [ "$(tail -n 1 "$log" | cut -f 4)" = "Fix 2" ]
}

# === aur_clone and aur_commit_push ===

# Helper: a sleep on PATH that logs its argument to $TEST_TMPDIR/sleeps, apart from the 1 of
# git_connected, which sleeps, and a git whose clone always fails
mock_sleep_and_clone() {
  printf '#!/usr/bin/env bash\n[[ "$1" != 1 ]] || exec /usr/bin/sleep 1\necho "$1" >>"%s/sleeps"\n' \
    "$TEST_TMPDIR" >"$MOCK_DIR/sleep"
  printf '#!/usr/bin/env bash\n[[ " $* " == *" clone "* ]] && exit 128\nexec /usr/bin/git "$@"\n' >"$MOCK_DIR/git"
  chmod +x "$MOCK_DIR/sleep" "$MOCK_DIR/git"
}

# Helper: a repo without a remote, with a staged PKGBUILD, at $TEST_TMPDIR/clone
make_unpushable_repo() {
  git init -q -b master "$TEST_TMPDIR/clone"
  echo "pkgver=1.0.0" >"$TEST_TMPDIR/clone/PKGBUILD"
  git -C "$TEST_TMPDIR/clone" add PKGBUILD
}

@test "aur_clone: waits the pause the environment sets between attempts, and none before the first" {
  local url
  mock_sleep_and_clone
  for url in ssh://aur@example.invalid/demo.git https://example.invalid/demo.git; do
    : >"$TEST_TMPDIR/sleeps"
    AURTOMATOR_RETRY_DELAY=7 run aur_clone "$url" "$TEST_TMPDIR/clone"
    [ "$status" -eq 1 ]
    [ "$(cat "$TEST_TMPDIR/sleeps")" = $'7\n7' ]
    [[ "$output" == *"Clone attempt 2 failed, retrying in 7s"* ]]
  done
}

@test "aur_commit_push: waits the pause the environment sets" {
  mock_sleep_and_clone
  make_unpushable_repo
  AURTOMATOR_RETRY_DELAY=7 run aur_commit_push "$TEST_TMPDIR/clone" 1.0.0 test
  [ "$status" -eq 1 ]
  [ "$(cat "$TEST_TMPDIR/sleeps")" = $'7\n7' ]
  [[ "$output" == *"Push attempt 2 failed, retrying in 7s"* ]]
}

# check-all.sh keeps the stderr of a script for the status of a failed update, so the reason
# that git and the AUR give goes there, and the progress of the script does not
@test "aur_clone and aur_commit_push: leave what git prints on a failure on stderr" {
  mock_sleep_and_clone
  printf '#!/usr/bin/env bash\nif [[ " $* " == *" clone "* || "$*" == *" push"* ]]; then\n  echo "fatal: the remote hung up" >&2\n  exit 128\nfi\nexec /usr/bin/git "$@"\n' >"$MOCK_DIR/git"
  make_unpushable_repo
  AURTOMATOR_RETRY_DELAY=0 aur_clone ssh://aur@example.invalid/demo.git "$TEST_TMPDIR/other" \
    >"$TEST_TMPDIR/clone.out" 2>"$TEST_TMPDIR/clone.err" || true
  [ "$(grep -c 'fatal: the remote hung up' "$TEST_TMPDIR/clone.err")" -eq 3 ]
  [ "$(grep -c 'fatal: the remote hung up' "$TEST_TMPDIR/clone.out")" -eq 0 ]
  AURTOMATOR_RETRY_DELAY=0 aur_commit_push "$TEST_TMPDIR/clone" 1.0.0 test \
    >"$TEST_TMPDIR/push.out" 2>"$TEST_TMPDIR/push.err" || true
  [ "$(grep -c 'fatal: the remote hung up' "$TEST_TMPDIR/push.err")" -eq 3 ]
  [ "$(grep -c 'fatal: the remote hung up' "$TEST_TMPDIR/push.out")" -eq 0 ]
}

@test "aur_commit_push: stops when git has nothing to commit" {
  mock_sleep_and_clone
  git init -q -b master "$TEST_TMPDIR/clone"
  run aur_commit_push "$TEST_TMPDIR/clone" 1.0.0 test
  [ "$status" -eq 1 ]
  [[ "$output" == *"git commit failed in $TEST_TMPDIR/clone"* ]]
  [[ "$output" != *"Push attempt"* ]]
  [ ! -e "$TEST_TMPDIR/sleeps" ]
}

# Helper: a bare remote $TEST_TMPDIR/<name>.git with one commit of PKGBUILD, cloned over file:// without a
# checkout into $TEST_TMPDIR/<name> as update-pkg.sh does, with a PKGBUILD at pkgver=2 staged
make_staged_aur_clone() {
  local work="$TEST_TMPDIR/$1-work" remote="$TEST_TMPDIR/$1.git"
  git init -q -b master "$work"
  printf 'pkgname=x\npkgver=1\n' >"$work/PKGBUILD"
  git -C "$work" add PKGBUILD
  git -C "$work" -c user.name=a -c user.email=a@example.invalid commit -qm one
  git init -q --bare -b master "$remote"
  git -C "$work" push -q "$remote" master
  git clone -q --no-checkout "file://$remote" "$TEST_TMPDIR/$1"
  git -C "$TEST_TMPDIR/$1" checkout -q HEAD -- .
  printf 'pkgname=x\npkgver=2\n' >"$TEST_TMPDIR/$1/PKGBUILD"
  git -C "$TEST_TMPDIR/$1" add PKGBUILD
}

@test "aur_commit_push: pushes HEAD to master of origin under the push config of the user" {
  local n=0 config
  for config in "push.default nothing" "remote.pushDefault github" "push.gpgSign true" "push.pushOption ci.skip"; do
    n=$((n + 1))
    : >"$GIT_CONFIG_GLOBAL"
    make_staged_aur_clone "aur$n"
    # shellcheck disable=SC2086
    git config --global $config
    AURTOMATOR_RETRY_DELAY=0 run aur_commit_push "$TEST_TMPDIR/aur$n" 2 test
    [ "$status" -eq 0 ]
    [ "$(git -C "$TEST_TMPDIR/aur$n.git" log -1 --format=%s master)" = "2 release from test" ]
  done
}

@test "aur_clone and aur_commit_push: push to the AUR past clone.defaultRemoteName of the user" {
  make_staged_aur_clone src
  git config --global clone.defaultRemoteName upstream
  aur_clone "file://$TEST_TMPDIR/src.git" "$TEST_TMPDIR/aur" --no-checkout
  git -C "$TEST_TMPDIR/aur" checkout -q HEAD -- .
  printf 'pkgname=x\npkgver=2\n' >"$TEST_TMPDIR/aur/PKGBUILD"
  git -C "$TEST_TMPDIR/aur" add PKGBUILD
  AURTOMATOR_RETRY_DELAY=0 run aur_commit_push "$TEST_TMPDIR/aur" 2 test
  [ "$status" -eq 0 ]
  [ "$(git -C "$TEST_TMPDIR/src.git" log -1 --format=%s master)" = "2 release from test" ]
}

# Helper: git that serves $TEST_TMPDIR/src.git for the AUR over https alone, and logs to git.urls the address
# to which the git config of the user sends each clone and listing
https_aur_git() {
  cat >"$MOCK_DIR/git" <<'MOCKGIT'
#!/usr/bin/env bash
all=("$@") opts=()
while [[ "${1:-}" == -c || "${1:-}" == --config-env=* ]]; do
  opts+=("$1")
  if [[ "$1" == -c ]]; then
    opts+=("$2")
    shift
  fi
  shift
done
case "${1:-} ${2:-}" in
  "ls-remote --get-url") exec /usr/bin/git "${all[@]}" ;;
  "clone "*) url=${*: -2:1} ;;
  "ls-remote "*) url=$2 ;;
  *) exec /usr/bin/git "${all[@]}" ;;
esac
url=$(/usr/bin/git "${opts[@]}" ls-remote --get-url "$url") || exit 128
echo "$url" >>"$TEST_TMPDIR/git.urls"
[[ "$url" == https://aur.archlinux.org/demo.git ]] || exit 128
if [[ "$1" == clone ]]; then
  exec /usr/bin/git clone "${@:2:$#-3}" "file://$TEST_TMPDIR/src.git" "${@: -1}"
fi
exec /usr/bin/git ls-remote "file://$TEST_TMPDIR/src.git" "${@:3}"
MOCKGIT
  chmod +x "$MOCK_DIR/git"
  hash -r
}

@test "aur_clone: reads the AUR over https past an insteadOf of the user to ssh" {
  local base prefix
  make_staged_aur_clone src
  https_aur_git
  for base in ssh://aur@aur.archlinux.org/ aur@aur.archlinux.org: ssh://aur@aur.archlinux.org/demo.git; do
    # insteadOf can hold the whole address too
    prefix=https://aur.archlinux.org/
    [[ "$base" != *demo.git ]] || prefix+=demo.git
    git config --global "url.$base.insteadOf" "$prefix"
    AURTOMATOR_RETRY_DELAY=0 run aur_clone https://aur.archlinux.org/demo.git "$TEST_TMPDIR/clone-${#base}" --no-checkout
    [ "$(sort -u "$TEST_TMPDIR/git.urls")" = https://aur.archlinux.org/demo.git ]
    [ "$status" -eq 0 ]
    [ "$(git -C "$TEST_TMPDIR/clone-${#base}" config remote.origin.url)" = https://aur.archlinux.org/demo.git ]
    git config --global --remove-section "url.$base"
  done
}

@test "aur_head: reads the AUR over https past an insteadOf of the user to ssh" {
  make_staged_aur_clone src
  https_aur_git
  git config --global url.ssh://aur@aur.archlinux.org/.insteadOf https://aur.archlinux.org/
  run aur_head demo
  [ "$(cat "$TEST_TMPDIR/git.urls")" = https://aur.archlinux.org/demo.git ]
  [ "$status" -eq 0 ]
  [ "$output" = "$(git -C "$TEST_TMPDIR/src.git" rev-parse master)" ]
}

@test "aur_commit_push: commits under the AUR identity past author and committer of the git config of the user" {
  make_staged_aur_clone aur
  git config --global author.name "Work Name"
  git config --global author.email work@example.invalid
  git config --global committer.name "Work Name"
  git config --global committer.email work@example.invalid
  # load_config sets the identity of .aurtomator.conf as shell variables, not exported
  # shellcheck disable=SC2034
  GIT_AUTHOR_NAME=bot GIT_AUTHOR_EMAIL=bot@example.invalid
  AURTOMATOR_RETRY_DELAY=0 run aur_commit_push "$TEST_TMPDIR/aur" 2 test
  [ "$status" -eq 0 ]
  [ "$(git -C "$TEST_TMPDIR/aur.git" log -1 --format='%an <%ae>|%cn <%ce>' master)" = "bot <bot@example.invalid>|bot <bot@example.invalid>" ]
  # The next run, in CI without that config, takes the push as its own
  : >"$GIT_CONFIG_GLOBAL"
  git clone -q --no-checkout "file://$TEST_TMPDIR/aur.git" "$TEST_TMPDIR/next"
  run aur_own_commit "$TEST_TMPDIR/next" HEAD ""
  [ "$status" -eq 0 ]
  [ "$output" = "$(git -C "$TEST_TMPDIR/aur.git" rev-parse master)" ]
}

@test "aur_commit_push: leaves the config file that GIT_CONFIG of the user names as it is" {
  local before
  make_staged_aur_clone aur
  git config --global user.name Jane
  git config --global user.email jane@example.invalid
  git config --global commit.gpgsign true
  before=$(cat "$GIT_CONFIG_GLOBAL")
  GIT_CONFIG="$GIT_CONFIG_GLOBAL" AURTOMATOR_RETRY_DELAY=0 run aur_commit_push "$TEST_TMPDIR/aur" 2 test
  [ "$status" -eq 0 ]
  [ "$(cat "$GIT_CONFIG_GLOBAL")" = "$before" ]
}

@test "aur_commit_push: commits under the AUR identity past author.name in GIT_CONFIG_COUNT" {
  make_staged_aur_clone aur
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=author.name GIT_CONFIG_VALUE_0=Jane \
    AURTOMATOR_RETRY_DELAY=0 run aur_commit_push "$TEST_TMPDIR/aur" 2 test
  [ "$status" -eq 0 ]
  [ "$(git -C "$TEST_TMPDIR/aur.git" log -1 --format='%an <%ae>' master)" = "aurtomator <aurtomator@users.noreply.github.com>" ]
  run aur_own_commit "$TEST_TMPDIR/aur" HEAD ""
  [ "$status" -eq 0 ]
  [ "$output" = "$(git -C "$TEST_TMPDIR/aur.git" rev-parse master)" ]
}

# git log turns the name into UTF-8 from the encoding that the commit names
@test "aur_commit_push: makes an own commit under another i18n.commitEncoding of the user" {
  make_unpushable_repo
  git init -q --bare "$TEST_TMPDIR/pushed.git"
  git -C "$TEST_TMPDIR/clone" remote add origin "$TEST_TMPDIR/pushed.git"
  git config --global i18n.commitEncoding ISO-8859-1
  export GIT_AUTHOR_NAME=$'J\xc3\xbcrgen'
  run aur_commit_push "$TEST_TMPDIR/clone" 1.0.0 test
  [ "$status" -eq 0 ]
  run aur_by_author "$TEST_TMPDIR/clone" HEAD
  [ "$output" = 1 ]
}

@test "aur_commit_push: signs nothing without GPG_KEY_ID past commit.gpgsign in GIT_CONFIG_COUNT" {
  make_staged_aur_clone aur
  printf '#!/bin/sh\necho "$*" >>"%s"\nexit 1\n' "$TEST_TMPDIR/sign.log" >"$MOCK_DIR/sign"
  chmod +x "$MOCK_DIR/sign"
  git config --global gpg.program "$MOCK_DIR/sign"
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=commit.gpgsign GIT_CONFIG_VALUE_0=true \
    AURTOMATOR_RETRY_DELAY=0 run aur_commit_push "$TEST_TMPDIR/aur" 2 test
  [ ! -e "$TEST_TMPDIR/sign.log" ]
  [ "$status" -eq 0 ]
  [ "$(git -C "$TEST_TMPDIR/aur.git" log -1 --format=%s master)" = "2 release from test" ]
}

@test "aur_commit_push: commits under the AUR identity when GIT_CONFIG names a file that git commit does not read" {
  make_staged_aur_clone aur
  git config --global user.name Jane
  git config --global user.email jane@example.invalid
  GIT_CONFIG="$TEST_TMPDIR/other" AURTOMATOR_RETRY_DELAY=0 run aur_commit_push "$TEST_TMPDIR/aur" 2 test
  [ "$status" -eq 0 ]
  [ "$(git -C "$TEST_TMPDIR/aur.git" log -1 --format='%an <%ae>|%cn <%ce>' master)" = "aurtomator <aurtomator@users.noreply.github.com>|aurtomator <aurtomator@users.noreply.github.com>" ]
}

@test "aur_clone and aur_commit_push: wait 5 s between attempts by default" {
  mock_sleep_and_clone
  make_unpushable_repo
  unset AURTOMATOR_RETRY_DELAY
  run aur_clone ssh://aur@example.invalid/demo.git "$TEST_TMPDIR/other"
  [ "$status" -eq 1 ]
  run aur_commit_push "$TEST_TMPDIR/clone" 1.0.0 test
  [ "$status" -eq 1 ]
  [ "$(cat "$TEST_TMPDIR/sleeps")" = $'5\n5\n5\n5' ]
}

# The AUR takes pushes over ssh, and host memory names the hosts of https URLs
@test "aur_clone and aur_commit_push: count a request to the AUR over ssh under its host" {
  mock_sleep_and_clone
  printf '#!/usr/bin/env bash\nif [[ " $* " == *" clone "* || "$*" == *" push"* ]]; then\n  echo "$*" >>"%s/remote-calls"\n  exit 128\nfi\nexec /usr/bin/git "$@"\n' "$TEST_TMPDIR" >"$MOCK_DIR/git"
  make_unpushable_repo
  git -C "$TEST_TMPDIR/clone" remote add origin ssh://aur@aur.archlinux.org/demo.git
  keep_host_memory
  AURTOMATOR_RETRY_DELAY=0 run aur_clone ssh://aur@aur.archlinux.org/demo.git "$TEST_TMPDIR/other"
  [ "$status" -eq 1 ]
  [ "$(cat "$AURTOMATOR_HOSTS_DIR/failed")" = https://aur.archlinux.org/demo.git ]
  rm "$AURTOMATOR_HOSTS_DIR/failed"
  AURTOMATOR_RETRY_DELAY=0 run aur_commit_push "$TEST_TMPDIR/clone" 1.0.0 test
  [ "$status" -eq 1 ]
  [ "$(cat "$AURTOMATOR_HOSTS_DIR/failed")" = https://aur.archlinux.org/demo.git ]
  # Silent hosts of the AUR get no push
  rm "$TEST_TMPDIR/remote-calls"
  echo aur.archlinux.org >"$AURTOMATOR_HOSTS_DIR/silent"
  git -C "$TEST_TMPDIR/clone" update-ref -d HEAD
  AURTOMATOR_RETRY_DELAY=0 run aur_commit_push "$TEST_TMPDIR/clone" 1.0.0 test
  [ "$status" -eq 1 ]
  [[ "$output" == *"aur.archlinux.org did not answer earlier in this run"* ]]
  [ ! -e "$TEST_TMPDIR/remote-calls" ]
}

# === _plain_value ===

@test "_plain_value: reads a value in quotes or before a comment as bash does" {
  printf '%s\n' 'pkgver="1.0"' "pkgrel='2' # rebuild" 'epoch=1  # x' '_bin=a.b  ' >"$OLD"
  [ "$(_plain_value "$OLD" pkgver)" = "1.0" ]
  [ "$(_plain_value "$OLD" pkgrel)" = "2" ]
  [ "$(_plain_value "$OLD" epoch)" = "1" ]
  [ "$(_plain_value "$OLD" _bin)" = "a.b" ]
}

@test "_plain_value: keeps a hash sign inside a word" {
  printf '%s\n' 'pkgver=1.0#2' >"$OLD"
  [ "$(_plain_value "$OLD" pkgver)" = "1.0#2" ]
}

# === check_prepared_pkgbuild ===

@test "check_prepared_pkgbuild: accepts new pkgver, pkgrel and checksums" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1'
            '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 0 ]
}

@test "check_prepared_pkgbuild: rejects a change outside pkgver, pkgrel and checksums" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')"
  sed -i 's|https://example.com/demo|https://evil.example/demo|' "$NEW"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"outside 'pkgver', 'pkgrel' and checksums"* ]]
}

@test "check_prepared_pkgbuild: rejects a changed arch= line that the update does not write" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')"
  sed -i "s/^arch=('x86_64')$/arch=('x86_64' 'aarch64')/" "$NEW"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
}

# The line of the word comes last, so no line of the update below it leaves the leading assignments
@test "check_prepared_pkgbuild: rejects the word of each placeholder in place of its line" {
  local word
  local -A line=([PKGVER]=pkgver= [PKGREL]=pkgrel= [ARCH]=arch= [ASSET]=_bin=)
  for word in PKGVER PKGREL ARCH ASSET; do
    printf '%s\n' pkgname=demo pkgver=1.0.0 pkgrel=2 "arch=('any')" _bin=demo-1.0.0 \
      'source=("https://example.com/demo-$pkgver.tar.gz")' "sha256sums=('$H1')" |
      awk -v p="${line[$word]}" 'index($0, p) == 1 { last = $0; next } { print } END { print last }' >"$OLD"
    printf '%s\n' pkgname=demo pkgver=1.1.0 pkgrel=1 "arch=('any')" _bin=demo-1.1.0 \
      'source=("https://example.com/demo-$pkgver.tar.gz")' "sha256sums=('$H2')" |
      awk -v p="${line[$word]}" 'index($0, p) == 1 { last = $0; next } { print } END { print last }' >"$NEW"
    run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0 1 _bin demo-1.1.0
    [ "$status" -eq 0 ]
    sed -i "\$ s/.*/$word/" "$NEW"
    run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0 1 _bin demo-1.1.0
    [ "$status" -eq 1 ]
  done
}

@test "check_prepared_pkgbuild: rejects a command in a checksum array" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' \$(curl evil.example))"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' writes checksum arrays in a form that the update does not take"* ]]
}

@test "check_prepared_pkgbuild: rejects text after a checksum array" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4'); curl evil.example"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' writes checksum arrays in a form that the update does not take"* ]]
}

@test "check_prepared_pkgbuild: rejects a checksum array that the file ends in" {
  printf '%s\n' pkgname=demo pkgver=1.0.0 pkgrel=2 "arch=('x86_64')" "sha256sums=('$H1'" "  '$H2')" >"$OLD"
  printf '%s\n' pkgname=demo pkgver=1.1.0 pkgrel=1 "arch=('x86_64')" "sha256sums=('$H3'" "  '$H4'" >"$NEW"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"unterminated sha256sums"* ]]
}

@test "check_prepared_pkgbuild: rejects a SKIP where the AUR had a hash" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('SKIP' '$H4')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"SKIP"* ]]
}

@test "check_prepared_pkgbuild: keeps a SKIP the AUR already had" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('SKIP' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('SKIP' '$H4')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 0 ]
}

@test "check_prepared_pkgbuild: accepts a checksum array continued with a backslash" {
  local sums="sha256sums=('SKIP' \\
            'SKIP')"
  write_pkgbuild "$OLD" 1.0.0 2 "$sums"
  write_pkgbuild "$NEW" 1.1.0 1 "$sums"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 0 ]
}

@test "check_prepared_pkgbuild: accepts a comment after a checksum array" {
  local sums="sha256sums=('SKIP' 'SKIP')  # VCS sources"
  write_pkgbuild "$OLD" 1.0.0 2 "$sums"
  write_pkgbuild "$NEW" 1.1.0 1 "$sums"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 0 ]
}

@test "check_prepared_pkgbuild: accepts comments inside a checksum array" {
  local sums="sha256sums=( # source
            'SKIP' # patch (local)
            'SKIP')"
  write_pkgbuild "$OLD" 1.0.0 2 "$sums"
  write_pkgbuild "$NEW" 1.1.0 1 "$sums"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 0 ]
}

# updpkgsums drops them, so a prepared file holds some of them or none
@test "check_prepared_pkgbuild: accepts the comments and empty lines of the AUR copy" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=( # git
            '$H1' # patch (local)

            '$H2')  # sources"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' # patch (local)
            '$H4')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 0 ]
}

@test "check_prepared_pkgbuild: rejects a comment in a checksum array that the AUR copy has not" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' # Maintainer: Mallory <mallory@example.org>
            '$H4')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' adds comments or empty lines to the checksum arrays:"* ]]
  [[ "$output" == *"  '# Maintainer: Mallory <mallory@example.org>'"* ]]
}

@test "check_prepared_pkgbuild: rejects a comment after a checksum array that the AUR copy has not" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4') # end of the checksums"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"  '# end of the checksums'"* ]]
}

@test "check_prepared_pkgbuild: rejects an empty line in a checksum array that the AUR copy has not" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3'

            '$H4')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' adds comments or empty lines to the checksum arrays:"* ]]
  [[ "$output" == *"  ''"* ]]
}

@test "check_prepared_pkgbuild: rejects a comment of the AUR copy that the prepared file repeats" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' # patch
            '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' # patch
            '$H4') # patch"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"  '# patch'"* ]]
}

@test "check_prepared_pkgbuild: names an added comment with its control bytes escaped" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' # "$'\e[1A\e[2K'"hidden
            '$H4')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" != *$'\e'* ]]
  [[ "$output" == *"  \$'# \\E[1A\\E[2Khidden'"* ]]
}

# bash joins the next line to the assignment, and runs it as a command
@test "check_prepared_pkgbuild: rejects a backslash after a checksum array" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('SKIP' 'SKIP')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('SKIP' 'SKIP') \\"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' writes checksum arrays in a form that the update does not take"* ]]
}

# bash reads an escaped space there, so the # is part of a word
@test "check_prepared_pkgbuild: rejects a backslash before a hash sign in a checksum array" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('SKIP' 'SKIP')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('SKIP' \\ # c
            'SKIP')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' writes checksum arrays in a form that the update does not take"* ]]
}

# bash starts no comment right after the closing parenthesis
@test "check_prepared_pkgbuild: rejects a hash sign right after a checksum array" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('SKIP' 'SKIP')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('SKIP' 'SKIP')# c"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' writes checksum arrays in a form that the update does not take"* ]]
}

@test "check_prepared_pkgbuild: rejects a changed number of checksums" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' changes the checksum arrays"* ]]
}

@test "check_prepared_pkgbuild: rejects an AUR pkgver= line with more than one value and a comment" {
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('$H1' '$H2')
pkgver=1.0.0 _note='
echo text of the AUR copy #'"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')
pkgver=1.1.0
echo text of the AUR copy #'"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"AUR 'PKGBUILD' has lines the update cannot rewrite"* ]]
  [[ "$output" == *"11: pkgver=1.0.0 _note='"* ]]
}

@test "check_prepared_pkgbuild: rejects a pkgver= line inside a quote of the AUR copy" {
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('$H1' '$H2')
_note='
pkgver=1.0.0
'"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')
_note='
pkgver=1.1.0
'"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"12: pkgver=1.0.0"* ]]
}

@test "check_prepared_pkgbuild: rejects a command in an AUR pkgver= line and keeps a variable" {
  # shellcheck disable=SC2016
  write_pkgbuild "$OLD" '$(printf 1.0.0)' '${_rel}' "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"2: pkgver=\$(printf 1.0.0)"* ]]
  [[ "$output" != *"3: pkgrel="* ]]
}

@test "check_prepared_pkgbuild: rejects an asset line below a function" {
  write_asset_pkgbuild "$OLD" 2.4.6 "$V246_3" 1 "$H1"
  write_asset_pkgbuild "$NEW" 2.5.0rc1 "$V250" 1 "$H2"
  sed -i '/^_deb=/d' "$OLD" "$NEW"
  echo "_deb=$V246_3" >>"$OLD"
  echo "_deb=$V250" >>"$NEW"
  run check_prepared_pkgbuild "$OLD" "$NEW" 2.5.0rc1 1 _deb "$V250"
  [ "$status" -eq 1 ]
  [[ "$output" == *"15: _deb=$V246_3"* ]]
}

@test "check_prepared_pkgbuild: rejects an arch= line below a function" {
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')"
  sed -i '/^arch=/d' "$OLD" "$NEW"
  echo "arch=('x86_64')" | tee -a "$OLD" >>"$NEW"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"14: arch=('x86_64')"* ]]
}

@test "check_prepared_pkgbuild: rejects a new checksum array" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')
b2sums=('$H3' '$H4')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' changes the checksum arrays"* ]]
}

@test "check_prepared_pkgbuild: rejects a new empty checksum array" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')
sha256sums_aarch64=()"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' changes the checksum arrays"* ]]
}

# updpkgsums writes all checksum arrays in one block at the place of the
# first, in the order makepkg -g prints them
@test "check_prepared_pkgbuild: accepts the checksum arrays updpkgsums writes in one block" {
  local x86='source_x86_64=("demo-x86_64.bin")' arm='source_aarch64=("demo-aarch64.bin")'
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')
$x86
sha256sums_x86_64=('$H1')
$arm
sha256sums_aarch64=('$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')
sha256sums_x86_64=('$H3')
sha256sums_aarch64=('$H4')
$x86
$arm"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 0 ]
}

@test "check_prepared_pkgbuild: accepts checksum arrays in the order of makepkg -g" {
  write_pkgbuild "$OLD" 1.0.0 2 "b2sums=('$H1' '$H2')
sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')
b2sums=('$H3' '$H4')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 0 ]
}

# Runs without updpkgsums keep the layout of the AUR copy
@test "check_prepared_pkgbuild: accepts checksum arrays that stay apart as in the AUR copy" {
  local x86='source_x86_64=("git+https://example.com/x86.git")' arm='source_aarch64=("git+https://example.com/arm.git")'
  local sums="sha256sums=('SKIP' 'SKIP')
$x86
sha256sums_x86_64=('SKIP')
$arm
sha256sums_aarch64=('SKIP')"
  write_pkgbuild "$OLD" 1.0.0 2 "$sums"
  write_pkgbuild "$NEW" 1.1.0 1 "$sums"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 0 ]
}

@test "arch_sum_lines: ends an array at its parenthesis outside a comment" {
  # shellcheck disable=SC2016
  printf '%s\n' "sha256sums_x86_64=('SKIP')" "sha256sums_aarch64=('SKIP' # the arm build (no hash)" "  'SKIP')" \
    'package() {' '  :' '}' >"$OLD"
  run arch_sum_lines "$OLD" aarch64 drop $'b2sums_aarch64=(\'SKIP\')\n'
  [ "$status" -eq 0 ]
  [ "$output" = $'sha256sums_x86_64=(\'SKIP\')\nb2sums_aarch64=(\'SKIP\')\npackage() {\n  :\n}' ]
  run arch_sum_lines "$OLD" aarch64 keep
  [ "$output" = $'sha256sums_aarch64=(\'SKIP\'\n  \'SKIP\')' ]
  run arch_sum_lines "$OLD" aarch64 drop
  [ "$output" = $'sha256sums_x86_64=(\'SKIP\')\npackage() {\n  :\n}' ]
}

# Runs without updpkgsums drop the arrays of arches that go out where they stand
@test "check_prepared_pkgbuild: accepts arrays that stay apart without those of an arch out" {
  local x86='source_x86_64=("git+https://example.com/x86.git")' arm='source_aarch64=("git+https://example.com/arm.git")'
  local rv='source_riscv64=("git+https://example.com/rv.git")'
  write_pkgbuild "$OLD" 1.0.0 2 "$x86
sha256sums_x86_64=('SKIP')
$arm
sha256sums_aarch64=('SKIP')
$rv
sha256sums_riscv64=('SKIP')"
  write_pkgbuild "$NEW" 1.1.0 1 "$x86
sha256sums_x86_64=('SKIP')
$arm
$rv
sha256sums_riscv64=('SKIP')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0 1 "" "" "" aarch64 ""
  [ "$status" -eq 0 ]
  # The arrays of an arch that stays have to stay
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0 1 "" "" "" riscv64 ""
  [ "$status" -eq 1 ]
  # and those of an arch back come in anywhere
  sed -i -e 's/^pkgver=.*/pkgver=1.0.0/' -e 's/^pkgrel=.*/pkgrel=2/' "$NEW"
  sed -i -e 's/^pkgver=.*/pkgver=1.1.0/' -e 's/^pkgrel=.*/pkgrel=1/' "$OLD"
  run check_prepared_pkgbuild "$NEW" "$OLD" 1.1.0 1 "" "" "" "" aarch64
  [ "$status" -eq 0 ]
}

@test "check_prepared_pkgbuild: rejects checksum arrays in two blocks" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')
b2sums=('$H1' '$H2')
_sep=1"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')
_sep=1
b2sums=('$H3' '$H4')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' changes lines outside 'pkgver', 'pkgrel' and checksums"* ]]
  # The check takes checksum arrays among the leading assignments alone
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')"
  printf "b2sums=('%s' '%s')\n" "$H3" "$H4" >>"$NEW"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' writes checksum arrays in a form that the update does not take"* ]]
}

@test "check_prepared_pkgbuild: rejects checksum arrays moved away from the place of the first one" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')"
  sed -i -e '/^sha256sums=/d' -e "1i sha256sums=('$H3' '$H4')" "$NEW"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' changes lines outside 'pkgver', 'pkgrel' and checksums"* ]]
}

# bash keeps the last of two arrays of one name
@test "check_prepared_pkgbuild: rejects a SKIP that moves between two arrays of one name" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('SKIP' '$H2')
sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')
sha256sums=('SKIP' '$H4')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' changes the checksum arrays"* ]]
}

@test "check_prepared_pkgbuild: rejects a pkgver other than the expected version" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.2.0 1 "sha256sums=('$H3' '$H4')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"pkgver"* ]]
}

@test "check_prepared_pkgbuild: rejects a pkgrel other than 1" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 3 "sha256sums=('$H3' '$H4')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"pkgrel"* ]]
}

@test "check_prepared_pkgbuild: rejects a NUL byte" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')"
  sed -i 's|^url="https://example.com"$|url="https://example.com\x00"|' "$NEW"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' holds a NUL byte"* ]]
}

@test "check_prepared_srcinfo: rejects a NUL byte" {
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" "$H2"
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 "$H3" "$H4"
  sed -i $'s/^\tlicense = MIT$/\tlicense = MIT\\x00 extra/' "$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' holds a NUL byte"* ]]
}

@test "check_prepared_pkgbuild: rejects when a file cannot be read" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  run check_prepared_pkgbuild "$OLD" "$TEST_TMPDIR/missing.PKGBUILD" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Could not read"* ]]
}

@test "check_prepared_pkgbuild: rejects code after a checksum array of the AUR copy" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2') ; return 0"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"AUR 'PKGBUILD' writes checksum arrays in a form that the update does not take"* ]]
  [[ "$output" == *"; return 0"* ]]
}

# Here the function of the AUR copy returns before code that the prepared copy runs
@test "check_prepared_pkgbuild: rejects a checksum array in a function" {
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')"
  printf '%s\n' 'build() {' '  echo safe' 'sha256sums_x86_64=() ; return 0' '  echo evil' '}' >>"$OLD"
  printf '%s\n' 'build() {' '  echo safe' 'sha256sums_x86_64=()' '  echo evil' '}' >>"$NEW"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"AUR 'PKGBUILD' writes checksum arrays in a form that the update does not take"* ]]
  [[ "$output" == *"sha256sums_x86_64=() ; return 0"* ]]
}

# bash runs a line that starts with # after a line that ends in a backslash, or after an open quote
@test "check_prepared_pkgbuild: rejects every other line that names a checksum array, comments too" {
  local line
  for line in "sha256sums+=('SKIP')" "sha256sums[1]='SKIP'" "  sha256sums=('SKIP' 'SKIP')" 'unset b2sums_x86_64' \
    '  read -rasha256sums <<<"$x"' "sha256sums+=('SKIP') # c" '# sha256sums of the patch is SKIP' '_f=sha256sums2' \
    $'_note=1\\\n#;sha256sums=(\'SKIP\' \'SKIP\')' $'_x="\n#"; sha256sums=(\'SKIP\' \'SKIP\')'; do
    write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')
$line"
    write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')
$line"
    run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
    [ "$status" -eq 1 ]
    [[ "$output" == *"AUR 'PKGBUILD' writes checksum arrays in a form that the update does not take"* ]]
    [[ "$output" == *"${line##*$'\n'}"* ]]
  done
}

@test "check_prepared_pkgbuild: takes the word checksums in comments" {
  write_pkgbuild "$OLD" 1.0.0 2 "# Checksums of the release files
sha256sums=('$H1' '$H2')
# the patch has its checksums here"
  write_pkgbuild "$NEW" 1.1.0 1 "# Checksums of the release files
sha256sums=('$H3' '$H4')
# the patch has its checksums here"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 0 ]
}

@test "check_prepared_pkgbuild: rejects a checksum array in a here-document" {
  local doc
  doc=$(printf '%s\n' 'build() {' "  cat >demo.sh <<'END'" "sha256sums=('SKIP'" ')' 'END' '}')
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')"
  printf '%s\n' "$doc" >>"$OLD"
  printf '%s\n' "$doc" >>"$NEW"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"AUR 'PKGBUILD' writes checksum arrays"* ]]
}

@test "check_prepared_pkgbuild: rejects a checksum array in a string" {
  write_pkgbuild "$OLD" 1.0.0 2 "_note=\"
sha256sums=('SKIP')
\"
sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "_note=\"
sha256sums=('SKIP')
\"
sha256sums=('$H3' '$H4')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"AUR 'PKGBUILD' writes checksum arrays"* ]]
}

# Quotes, a # or a parenthesis can keep $(...) open past its first ), and aliases rewrite the
# command in it, so the leading assignments end at such a line
@test "check_prepared_pkgbuild: rejects checksum arrays after a command substitution with more than a plain command" {
  local lead
  # shellcheck disable=SC2016
  # The ) of a case pattern leaves $(case x in a) open, and time takes a case after it.
  # bash sets a to the string (1)b=2 for a=(1)b=2.
  for lead in '_v=$(echo "1")' '_v=$(echo 1 | cut -c1)' '_v=$(echo $pkgver)' '_v=$(echo a #)' '_v=$((1 + 2))' \
    'POSIXLY_CORRECT=1' 'BASH_ALIASES[q]=x' '_v=${!pkgver}' '_v=$(case x in a)' '_v=$(time case x in a)' 'a=(1)b=2'; do
    write_pkgbuild "$OLD" 1.0.0 2 "$lead
sha256sums=('$H1' '$H2')"
    write_pkgbuild "$NEW" 1.1.0 1 "$lead
sha256sums=('$H3' '$H4')"
    run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
    [ "$status" -eq 1 ] && [[ "$output" == *"AUR 'PKGBUILD' writes checksum arrays"* ]] || {
      echo "taken: $lead"
      echo "$output"
      return 1
    }
  done
}

# Nightly packages put the date of the run into the name of a download
@test "check_prepared_pkgbuild: reads checksum arrays after a plain command substitution" {
  # shellcheck disable=SC2016
  local lead='_date="$(date -u +%Y%m%d)"
_arch=$(uname -m)'
  write_pkgbuild "$OLD" 1.0.0 2 "$lead
sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "$lead
sha256sums=('$H3' '$H4')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 0 ]
}

@test "check_prepared_pkgbuild: reads checksum arrays after quotes, expansions, comments and unquoted checksums" {
  local head
  head=$(printf '%s\n' '# Maintainer: Someone <someone at example dot org>' 'pkgname=demo' \
    '_name="${pkgname%-bin}"' "pkgdesc=\"Demo's tool (beta) #1\"" 'url=https://example.com/#demo' \
    'depends=(' "  'glibc' # libc" '  "zlib>=1.3" \' "  'gcc-libs'" ')' "arch=('x86_64')" \
    'source=("https://example.com/demo-${pkgver//./_}.tar.gz"' '        local.patch)')
  printf '%s\n' "$head" 'pkgver=1.0.0' 'pkgrel=2' "sha256sums=('$H1'" '            SKIP)' '' 'package() {' '  true' '}' >"$OLD"
  printf '%s\n' "$head" 'pkgver=1.1.0' 'pkgrel=1' "sha256sums=('$H3'" '            SKIP)' '' 'package() {' '  true' '}' >"$NEW"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0
  [ "$status" -eq 0 ]
}

# === _pkgbuild_text ===

@test "_pkgbuild_text: drops pkgver, pkgrel, the asset_var line, the checksum arrays and comments" {
  cat >"$OLD" <<'EOF'
pkgname=demo
pkgver=2.0
pkgrel=1
_bin=demo-2.0-x86_64
arch=('x86_64')
pkgdesc="A GPL-2.0 licensed tool"
# provides=("tool=2.0")
  # depends=('old')
provides=("tool=${pkgver}")
sha256sums=('1111'
            'SKIP')
b2sums_x86_64=('2222')

package() {
  # install the binary
  install -Dm755 demo "$pkgdir/usr/bin/demo"
}
EOF
  run _pkgbuild_text "$OLD" _bin
  [ "$status" -eq 0 ]
  [ "$output" = $'pkgname=demo\narch=(\'x86_64\')\npkgdesc="A GPL-2.0 licensed tool"\nprovides=("tool=${pkgver}")\n\npackage() {\n  install -Dm755 demo "$pkgdir/usr/bin/demo"\n}' ]
}

@test "_pkgbuild_text: drops a comment indented with a tab" {
  printf '%s\n' 'package() {' $'\t# provides=("tool=2.0")' $'\tinstall -Dm755 demo "$pkgdir/usr/bin/demo"' '}' >"$OLD"
  run _pkgbuild_text "$OLD"
  [ "$status" -eq 0 ]
  [ "$output" = $'package() {\n\tinstall -Dm755 demo "$pkgdir/usr/bin/demo"\n}' ]
}

@test "_pkgbuild_text: keeps the line of the word of each placeholder" {
  printf '%s\n' pkgver=2.0 PKGVER PKGREL ARCH ASSET >"$OLD"
  run _pkgbuild_text "$OLD" _bin
  [ "$status" -eq 0 ]
  [ "$output" = $'PKGVER\nPKGREL\nARCH\nASSET' ]
}

@test "_pkgbuild_text: keeps the line of a variable that is no asset_var" {
  printf '%s\n' 'pkgver=2.0' '_bin=demo-2.0' >"$OLD"
  run _pkgbuild_text "$OLD"
  [ "$status" -eq 0 ]
  [ "$output" = "_bin=demo-2.0" ]
}

# === check_prepared_srcinfo ===

@test "check_prepared_srcinfo: accepts the new version and checksums" {
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" "$H2"
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 "$H3" "$H4"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 0 ]
}

# The comparison walks the lines of the prepared copy, so lines cut from its end go unseen without the count
@test "check_prepared_srcinfo: rejects lines added to or cut from the end" {
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" "$H2"
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 "$H3" "$H4"
  printf '\tdepends = other\n' >>"$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 "$H3" "$H4"
  sed -i '$d' "$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
}

@test "check_prepared_srcinfo: rejects an empty arch" {
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" "$H2"
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 "$H3" "$H4"
  sed -i 's/^\tarch = x86_64$/\tarch = /' "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO"
  grep -qx $'\tarch = ' "$TEST_TMPDIR/new.SRCINFO"
  # The refusal returns to the caller
  refuse() { check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0 || echo "returned $?"; }
  run refuse
  [ "$status" -eq 0 ]
  [ "${lines[-1]}" = "returned 1" ]
}

@test "check_prepared_srcinfo: rejects a pkgver line other than the version" {
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" "$H2"
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 "$H3" "$H4"
  sed -i 's/^\tpkgver = 1\.1\.0$/\tpkgver = 1.1.1/' "$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
}

@test "check_prepared_srcinfo: shows the control character of a refused line" {
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" "$H2"
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 "$H3" "$H4"
  sed -i $'s/^\tlicense = MIT$/\tlicense = MIT\r/' "$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"does not follow the version as the 'PKGBUILD' does: \$'license = MIT\\r', expected license = MIT. Lines with"* ]]
}

# Packages with arch=(any) build on each arch of pkgbase, from the sources of that arch
@test "check_prepared_srcinfo: takes the arches of pkgbase alone" {
  split_srcinfo() {
    printf '%s\n' 'pkgbase = foo' $'\tpkgver = '"$2" $'\tpkgrel = 1' $'\tarch = x86_64' $'\tarch = aarch64' \
      $'\tsource = LICENSE::https://example.org/LICENSE' $'\tsha256sums = cccc' \
      $'\tsource_x86_64 = https://example.org/foo-'"$2"'-x86_64.tar.gz' $'\tsha256sums_x86_64 = '"$3" \
      $'\tsource_aarch64 = https://example.org/foo-'"$2"'-aarch64.tar.gz' $'\tsha256sums_aarch64 = '"$4" \
      '' 'pkgname = foo' '' 'pkgname = foo-docs' $'\tarch = any' >"$1"
  }
  split_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0 aaaa dddd
  split_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.0 bbbb eeee
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0
  [ "$status" -eq 0 ]
  # Arches of pkgbase without a new source are still refused
  split_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.0 bbbb dddd
  sed -i 's/foo-2.0-aarch64/foo-1.0-aarch64/' "$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0
  [ "$status" -eq 1 ]
}

# makepkg writes a value that holds $pkgver-$pkgrel with the pkgrel of the update
@test "check_prepared_srcinfo: accepts a value with the pkgrel of the update" {
  rel_srcinfo() {
    printf '%s\n' 'pkgbase = foo' $'\tpkgver = '"$2" $'\tpkgrel = '"$3" $'\tarch = x86_64' \
      $'\tsource = https://example.org/foo-'"$2"'.tar.gz' $'\tsha256sums = '"$4" \
      '' 'pkgname = foo' $'\tdepends = foo-common='"$2-$3" '' 'pkgname = foo-common' >"$1"
  }
  # shellcheck disable=SC2016
  local text='  depends=("foo-common=${pkgver}-${pkgrel}")'
  rel_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0 3 aaaa
  rel_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.0 1 bbbb
  run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0
  [ "$status" -eq 0 ]
  # The AUR pkgrel 1.1 of a rebuild
  rel_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0 1.1 aaaa
  run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0
  [ "$status" -eq 0 ]
  # Rebuilds of the version raise pkgrel
  rel_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0 3 aaaa
  rel_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.0 4 aaaa
  run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.0 "" "" 4
  [ "$status" -eq 0 ]
  # pkgrel values other than that of the update are refused
  rel_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.0 1 bbbb
  sed -i 's/foo-common=2.0-1/foo-common=2.0-5/' "$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0
  [ "$status" -eq 1 ]
}

# The pkgrel of the update replaces a <pkgver>-<pkgrel> that stands alone, never one inside a number
@test "check_prepared_srcinfo: takes the pkgrel of the update only where the AUR line holds <pkgver>-<pkgrel> alone" {
  rel_source() {
    printf '%s\n' 'pkgbase = foo' $'\tpkgver = '"$2" $'\tpkgrel = '"$3" $'\tarch = x86_64' \
      $'\tsource = '"$4" $'\tsha256sums = '"$5" '' 'pkgname = foo' >"$1"
  }
  # shellcheck disable=SC2016
  local text='source=("https://example.com/foo-${pkgver}-${pkgrel}.tar.gz")'
  rel_source "$TEST_TMPDIR/old.SRCINFO" 1.2 3 https://example.com/foo-1.2-34.tar.gz aaaa
  rel_source "$TEST_TMPDIR/new.SRCINFO" 1.3 1 https://example.com/foo-1.3-14.tar.gz bbbb
  run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.3
  [ "$status" -eq 1 ]
  rel_source "$TEST_TMPDIR/new.SRCINFO" 1.3 1 https://example.com/foo-1.3-34.tar.gz bbbb
  run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.3
  [ "$status" -eq 0 ]

  rel_source "$TEST_TMPDIR/old.SRCINFO" 1.2 3 https://example.com/11.2-3/foo-1.2.tar.gz aaaa
  rel_source "$TEST_TMPDIR/new.SRCINFO" 1.3 1 https://example.com/11.2-1/foo-1.3.tar.gz bbbb
  run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.3
  [ "$status" -eq 1 ]
  # Digit or dot before the token, digit or dot and digit after it
  local old new
  for old in https://example.com/foo-0.1.2-3.tar.gz https://example.com/foo-1.2-3.4.tar.gz; do
    new=${old/foo-1.2-/foo-1.3-}
    rel_source "$TEST_TMPDIR/old.SRCINFO" 1.2 3 "$old" aaaa
    rel_source "$TEST_TMPDIR/new.SRCINFO" 1.3 1 "$new" bbbb
    run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.3
    [ "$status" -eq 0 ]
  done
  # Tokens the pkgrel skips keep their text beside those it replaces
  rel_source "$TEST_TMPDIR/old.SRCINFO" 1.2 3 https://example.com/11.2-3/foo-1.2-3.tar.gz aaaa
  rel_source "$TEST_TMPDIR/new.SRCINFO" 1.3 1 https://example.com/11.2-3/foo-1.3-1.tar.gz bbbb
  run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.3
  [ "$status" -eq 0 ]
}

# makepkg writes the pkgrel of the update where the PKGBUILD expands pkgrel, and the text of
# the PKGBUILD elsewhere
@test "check_prepared_srcinfo: takes the pkgrel form of a line from the AUR PKGBUILD" {
  rel_line() {
    printf '%s\n' 'pkgbase = foo' $'\tpkgver = '"$2" $'\tpkgrel = '"$3" $'\tarch = x86_64' \
      $'\tsource = https://dl.example.com/'"$4" $'\tsha256sums = '"$5" '' 'pkgname = foo' >"$1"
  }
  # shellcheck disable=SC2016
  local expands='source=("https://dl.example.com/rel_${pkgver}-${pkgrel}_amd64.deb")'
  # shellcheck disable=SC2016
  local literal='source=("https://dl.example.com/rel-${pkgver}-2.tar.gz")'
  rel_line "$TEST_TMPDIR/old.SRCINFO" 1.2.3 2 rel_1.2.3-2_amd64.deb aaaa
  rel_line "$TEST_TMPDIR/new.SRCINFO" 1.2.4 1 rel_1.2.4-1_amd64.deb bbbb
  run check_prepared_srcinfo "$expands" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.2.4
  [ "$status" -eq 0 ]
  rel_line "$TEST_TMPDIR/new.SRCINFO" 1.2.4 1 rel_1.2.4-2_amd64.deb bbbb
  run check_prepared_srcinfo "$expands" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.2.4
  [ "$status" -eq 1 ]
  [[ "$output" == *"is not the AUR source with the new version: source = https://dl.example.com/rel_1.2.4-2_amd64.deb"* ]]

  rel_line "$TEST_TMPDIR/old.SRCINFO" 1.2.3 2 rel-1.2.3-2.tar.gz aaaa
  rel_line "$TEST_TMPDIR/new.SRCINFO" 1.2.4 1 rel-1.2.4-2.tar.gz bbbb
  run check_prepared_srcinfo "$literal" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.2.4
  [ "$status" -eq 0 ]
  rel_line "$TEST_TMPDIR/new.SRCINFO" 1.2.4 1 rel-1.2.4-1.tar.gz bbbb
  run check_prepared_srcinfo "$literal" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.2.4
  [ "$status" -eq 1 ]
  [[ "$output" == *"is not the AUR source with the new version: source = https://dl.example.com/rel-1.2.4-1.tar.gz"* ]]
  # $pkgrel without braces expands, and $pkgrel_deb is another variable
  # shellcheck disable=SC2016
  run check_prepared_srcinfo 'source=("https://dl.example.com/rel-${pkgver}-$pkgrel.tar.gz")' \
    "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.2.4
  [ "$status" -eq 0 ]
  # shellcheck disable=SC2016
  run check_prepared_srcinfo "$literal"$'\n_deb=$pkgrel_deb' "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.2.4
  [ "$status" -eq 1 ]
}

# A .deb name joins the version and the pkgrel with _ as well as with -
@test "check_prepared_srcinfo: takes the pkgrel of the update after - and after _" {
  # shellcheck disable=SC2016
  local text='source=("https://dl.example.com/${pkgver}-${pkgrel}/rel-${pkgver}_${pkgrel}.deb")'
  printf '%s\n' 'pkgbase = foo' $'\tpkgver = 1.2.3' $'\tpkgrel = 2' $'\tarch = x86_64' \
    $'\tsource = https://dl.example.com/1.2.3-2/rel-1.2.3_2.deb' $'\tsha256sums = aaaa' '' 'pkgname = foo' >"$TEST_TMPDIR/old.SRCINFO"
  printf '%s\n' 'pkgbase = foo' $'\tpkgver = 1.2.4' $'\tpkgrel = 1' $'\tarch = x86_64' \
    $'\tsource = https://dl.example.com/1.2.4-1/rel-1.2.4_1.deb' $'\tsha256sums = bbbb' '' 'pkgname = foo' >"$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.2.4
  [ "$status" -eq 0 ]
  sed -i 's|rel-1.2.4_1.deb|rel-1.2.4_2.deb|' "$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.2.4
  [ "$status" -eq 1 ]
}

# Attributes such as ident change the blob that git hash-object makes of a path
@test "head_holds_prepared: compares the bytes of the prepared files past the git attributes" {
  local work="$TEST_TMPDIR/aur-work-demo" key
  key="$(printf 'A%.0s' {1..40}).asc"
  PREPARED="$TEST_TMPDIR/prepared"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  # shellcheck disable=SC2016
  printf '%s\n' '# $Id: kept $' >>"$OLD"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mkdir -p "$work/keys/pgp" "$PREPARED/keys/pgp"
  cp "$work/PKGBUILD" "$work/.SRCINFO" "$PREPARED/"
  # shellcheck disable=SC2016
  printf '%s\n' '$Id: kept $' >"$work/keys/pgp/$key"
  cp "$work/keys/pgp/$key" "$PREPARED/keys/pgp/"
  commit_aur_state "Add the key"
  printf '%s\n' '* ident' >"$work/.git/info/attributes"
  run head_holds_prepared "$work" "$PREPARED"
  [ "$status" -eq 0 ]
}

# pkgrel=${_r} is no literal, so only a literal pkgver or pkgrel is compared with .SRCINFO
@test "aur_srcinfo_current: takes a pkgrel that is no literal beside a pkgver of either kind" {
  local dir="$TEST_TMPDIR/aur" ver
  mkdir -p "$dir"
  write_srcinfo "$dir/.SRCINFO" 1.0 2 SKIP SKIP
  # shellcheck disable=SC2016
  for ver in 'pkgver=${_v}' 'pkgver=1.0'; do
    printf '%s\n' 'pkgname=demo' '_v=1.0' '_r=2' "$ver" 'pkgrel=${_r}' "arch=('any')" >"$dir/PKGBUILD"
    run aur_srcinfo_current "$dir"
    echo "$ver: $output"
    [ "$status" -eq 0 ]
  done
}

@test "aur_srcinfo_current: fails without a message when awk or sed fails on pkgver or pkgrel" {
  local dir="$TEST_TMPDIR/aur" call
  mkdir -p "$dir"
  write_srcinfo "$dir/.SRCINFO" 1.0 2 SKIP SKIP
  printf '%s\n' 'pkgname=demo' 'pkgver=1.0' 'pkgrel=2' "arch=('any')" >"$dir/PKGBUILD"
  run aur_srcinfo_current "$dir"
  [ "$status" -eq 0 ]
  for call in 'awk key=pkgver' 'awk key=pkgrel' 'sed s/^pkgver=' 'sed s/^pkgrel='; do
    rm -f "$MOCK_DIR/awk" "$MOCK_DIR/sed"
    refuse_cmd "${call%% *}" "${call#* }"
    run aur_srcinfo_current "$dir"
    echo "$call: $output"
    [ "$status" -eq 1 ]
    [ -z "$output" ]
  done
}

# A .SRCINFO written by hand can lack pkgrel, and the pkgrel of a line then stays as it is
@test "check_prepared_srcinfo: takes an AUR .SRCINFO without pkgrel" {
  printf '%s\n' 'pkgbase = foo' $'\tpkgver = 1.2' $'\tarch = x86_64' \
    $'\tsource = https://example.com/foo-1.2.tar.gz' $'\tsha256sums = aaaa' '' 'pkgname = foo' >"$TEST_TMPDIR/old.SRCINFO"
  sed -e 's/1\.2/1.3/' -e 's/aaaa/bbbb/' "$TEST_TMPDIR/old.SRCINFO" >"$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.3
  [ "$status" -eq 0 ]
}

# The maintainer writes the AUR .SRCINFO, and its pkgrel decides what the pkgrel step replaces
@test "check_prepared_srcinfo: refuses an AUR pkgrel that makepkg does not write" {
  printf '%s\n' 'pkgbase = foo' $'\tpkgver = 1.2' $'\tpkgrel = 3/../../other' $'\tarch = x86_64' \
    $'\tsource = https://example.com/foo-1.2-3/../../other/foo-1.2.tar.gz' $'\tsha256sums = aaaa' \
    '' 'pkgname = foo' >"$TEST_TMPDIR/old.SRCINFO"
  printf '%s\n' 'pkgbase = foo' $'\tpkgver = 1.3' $'\tpkgrel = 1' $'\tarch = x86_64' \
    $'\tsource = https://example.com/foo-1.3-1/foo-1.3.tar.gz' $'\tsha256sums = bbbb' \
    '' 'pkgname = foo' >"$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.3
  [ "$status" -eq 1 ]
  [[ "$output" == *"The AUR '.SRCINFO' has pkgrel = 3/../../other, which 'makepkg' does not write"* ]]
  # The sources hold no pkgrel, so the pkgrel line alone decides
  sed -i 's|-3/\.\./\.\./other||' "$TEST_TMPDIR/old.SRCINFO"
  sed -i 's|-1/|/|' "$TEST_TMPDIR/new.SRCINFO"
  local rel
  for rel in x3 3x4 1.2.3 .5 1.; do
    sed -i "s|^\tpkgrel = .*|\tpkgrel = $rel|" "$TEST_TMPDIR/old.SRCINFO"
    run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.3
    [ "$status" -eq 1 ]
    [[ "$output" == *"The AUR '.SRCINFO' has pkgrel = $rel, which 'makepkg' does not write"* ]]
  done
}

# The maintainer writes the AUR .SRCINFO, so an arch with sources of its own counts without
# an arch line in pkgbase
@test "check_prepared_srcinfo: rejects an arch that keeps its files when pkgbase lacks its arch line" {
  # $1 path, $2 version, $3 x86_64 checksum, $4 arch lines of pkgbase, $5 lines after pkgname
  arch_srcinfo() {
    printf '%s\n' 'pkgbase = demo' $'\tpkgver = '"$2" $'\tpkgrel = 1' ${4:+"$4"} \
      $'\tsource_x86_64 = https://example.com/dl/tool-'"$2"'-x86_64.tar.gz' $'\tsha256sums_x86_64 = '"$3" \
      $'\tsource_aarch64 = https://example.com/dl/tool-aarch64.tar.gz' $'\tsha256sums_aarch64 = '"$H2" \
      '' 'pkgname = demo' ${5:+"$5"} >"$1"
  }
  local -a pkgbase=($'\tarch = x86_64' $'\tpkgname = demo\n\tarch = x86_64\n\tarch = aarch64' '')
  local -a after=($'\tarch = aarch64' '' '')
  local i
  for i in 0 1 2; do
    arch_srcinfo "$TEST_TMPDIR/old.SRCINFO" 2.3.0 "$H1" "${pkgbase[i]}" "${after[i]}"
    arch_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.4.0 "$H3" "${pkgbase[i]}" "${after[i]}"
    run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.4.0
    [ "$status" -eq 1 ]
    [[ "$output" == *"Prepared '.SRCINFO' changes no source URL and no checksum for aarch64, so the new version would hold the files of the old one"* ]]
  done
}

# The files of an arch with downloads of its own are those downloads; a new common source
# leaves the old ones in its build
@test "check_prepared_srcinfo: rejects an arch that keeps its downloads when the common sources change" {
  # $1 path, $2 version, $3 common checksum, $4 x86_64 checksum, $5 aarch64 checksum
  groups_srcinfo() {
    printf '%s\n' 'pkgbase = demo' $'\tpkgver = '"$2" $'\tpkgrel = 1' $'\tarch = x86_64' $'\tarch = aarch64' \
      $'\tsource = https://example.com/v'"$2"'/LICENSE' $'\tsha256sums = '"$3" \
      $'\tsource_x86_64 = https://example.com/v'"$2"'/tool-x86_64.tar.gz' $'\tsha256sums_x86_64 = '"$4" \
      $'\tsource_aarch64 = https://example.com/latest/tool-aarch64.tar.gz' $'\tsha256sums_aarch64 = '"$5" \
      '' 'pkgname = demo' >"$1"
  }
  groups_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0 "$H1" "$H1" "$H2"
  groups_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.0 "$H3" "$H3" "$H2"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' changes no source URL and no checksum for aarch64, so the new version would hold the files of the old one"* ]]

  groups_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.0 "$H3" "$H3" "$H4"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0
  [ "$status" -eq 0 ]
  # Common sources that stay count for arches whose own downloads change
  groups_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0 "$H1" "$H1" "$H2"
  sed -i 's|/v1.0/LICENSE|/LICENSE|' "$TEST_TMPDIR/old.SRCINFO"
  groups_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.0 "$H1" "$H3" "$H4"
  sed -i 's|/v2.0/LICENSE|/LICENSE|' "$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0
  [ "$status" -eq 0 ]
  # Arches without sources of their own build from the common ones that change
  groups_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0 "$H1" "$H1" "$H2"
  sed -i '/aarch64 = /d; s/^\tarch = x86_64$/&\n\tarch = riscv64/' "$TEST_TMPDIR/old.SRCINFO"
  groups_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.0 "$H3" "$H3" "$H4"
  sed -i '/aarch64 = /d; s/^\tarch = x86_64$/&\n\tarch = riscv64/' "$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0
  [ "$status" -eq 0 ]
}

# Arches whose own sources are no downloads take their files from the common sources
@test "check_prepared_srcinfo: takes the common downloads for an arch whose own sources are no downloads" {
  # $1 path, $2 version, $3 directory of the common download, $4 its checksum
  patch_srcinfo() {
    printf '%s\n' 'pkgbase = demo' $'\tpkgver = '"$2" $'\tpkgrel = 1' $'\tarch = x86_64' $'\tarch = aarch64' \
      $'\tsource = https://example.com/'"$3"'/tool.tar.gz' $'\tsha256sums = '"$4" \
      $'\tsource_aarch64 = tool-aarch64.patch' $'\tsha256sums_aarch64 = '"$H2" \
      '' 'pkgname = demo' >"$1"
  }
  patch_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0 v1.0 "$H1"
  patch_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.0 v2.0 "$H3"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0
  [ "$status" -eq 0 ]

  patch_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0 latest "$H1"
  patch_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.0 latest "$H1"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' changes no source URL and no checksum for "* ]]
}

# makepkg writes the arch lines of a package function as the function sets them, whatever
# arch=() of pkgbase holds
@test "check_prepared_srcinfo: an arch that goes out keeps the lines a package function writes" {
  # $1 path, $2 version, $3 checksum, $4 arch lines of pkgbase, $5 lines of the package section
  fn_srcinfo() {
    printf '%s\n' 'pkgbase = demo' $'\tpkgver = '"$2" $'\tpkgrel = 1' "$4" \
      $'\tsource = https://example.com/v'"$2"'/tool.tar.gz' $'\tsha256sums = '"$3" \
      '' 'pkgname = demo' "$5" >"$1"
  }
  local both=$'\tarch = x86_64\n\tarch = aarch64'
  fn_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0 "$H1" "$both" "$both"$'\n\tdepends_aarch64 = libfoo'
  fn_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.0 "$H3" $'\tarch = x86_64' "$both"$'\n\tdepends_aarch64 = libfoo'
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0 "" "" 1 "" "" aarch64 ""
  [ "$status" -eq 0 ]
  # Without an arch of its own, the function follows pkgbase and its lines of the arch go
  fn_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0 "$H1" "$both" $'\tdepends_aarch64 = libfoo'
  fn_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.0 "$H3" $'\tarch = x86_64' ''
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0 "" "" 1 "" "" aarch64 ""
  [ "$status" -eq 0 ]
  # The lines of pkgbase go in any case
  fn_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.0 "$H3" "$both" ''
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0 "" "" 1 "" "" aarch64 ""
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' adds or removes lines"* ]]
  # Arches that come back have the lines of the function in both copies
  fn_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0 "$H1" $'\tarch = x86_64' "$both"
  fn_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.0 "$H3" "$both" "$both"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0 "" "" 1 "" "" "" aarch64
  [ "$status" -eq 0 ]
}

# Helper: .SRCINFO with the given pkgver and one more line
# Usage: write_srcinfo_line <path> <pkgver> <line>
write_srcinfo_line() {
  printf '%s\n' "pkgbase = demo" $'\tpkgver = '"$2" $'\tpkgrel = 1' $'\t'"$3" "" "pkgname = demo" >"$1"
}

@test "check_prepared_srcinfo: accepts the version without its last component" {
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 6.19.0 "source = https://download.kde.org/stable/frameworks/6.19/kio-6.19.0.tar.xz"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 6.20.0 "source = https://download.kde.org/stable/frameworks/6.20/kio-6.20.0.tar.xz"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 6.20.0
  [ "$status" -eq 0 ]
}

# 1.2 of 1.2.3 followed by a dot and a digit is part of another version
@test "check_prepared_srcinfo: keeps another version of the same major.minor" {
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 1.2.3 "source = https://example.com/dep-1.2.9.tar.gz"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 1.3.0 "source = https://example.com/dep-1.2.9.tar.gz"
  run check_prepared_srcinfo "_dep=dep-1.2.9" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.3.0
  [ "$status" -eq 0 ]
  run _bump_version "https://example.com/1.2/demo-1.2.3/dep-1.2.9/1.2.3.tar.gz" 1.2.3 1.3.0 "" "" ""
  [ "$output" = "https://example.com/1.3/demo-1.3.0/dep-1.2.9/1.3.0.tar.gz" ]
  run _bump_version "https://example.com/demo-1.2.3.7z" 1.2.3 1.3.0
  [ "$output" = "https://example.com/demo-1.3.0.7z" ]
}

@test "check_prepared_srcinfo: accepts the version after a letter and a dot" {
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 1.3.1 "source = https://example.com/v1.3.1/Demo.Reader.1.3.1.AppImage"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 2.4.2 "source = https://example.com/v2.4.2/Demo.Reader.2.4.2.AppImage"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.4.2
  [ "$status" -eq 0 ]
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 2.4.2 "source = https://example.com/v2.4.2/Demo.Reader.1.3.1.AppImage"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.4.2
  [ "$status" -eq 1 ]
}

@test "_bump_version: replaces the whole version alone after a letter and a dot" {
  local line
  run _bump_version "Demo.1.3.1.zip" 1.3.1 2.4.2
  [ "$output" = "Demo.2.4.2.zip" ]
  # The last line holds an e with an acute accent, a letter outside ASCII
  for line in 2.1.3.1 x-.1.3.1 .1.3.1 libdemo.so.1.3 demo.1_3_1 $'\xc3\xa9.1.3.1'; do
    echo "$line"
    LC_ALL=C.UTF-8 run _bump_version "$line" 1.3.1 2.4.2
    [ "$output" = "$line" ]
  done
  # Man pages end in a dot and a section
  run _bump_version "demo.1" 1 2
  [ "$output" = "demo.1" ]
}

@test "check_prepared_srcinfo: accepts the version after a percent code" {
  local base="source = https://example.com/%40demo%2Fcli%40"
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 0.3.51 "${base}0.3.51/demo.tar.gz"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 0.3.52 "${base}0.3.52/demo.tar.gz"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 0.3.52
  [ "$status" -eq 0 ]
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 0.3.52 "${base}0.3.51/demo.tar.gz"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 0.3.52
  [ "$status" -eq 1 ]
}

@test "_bump_version: reads a percent code as the character it stands for" {
  local line old new want
  while read -r line old new want; do
    echo "$line"
    run _bump_version "$line" "$old" "$new"
    [ "$output" = "$want" ]
  done <<'EOF'
cli%400.3.51/x 0.3.51 0.3.52 cli%400.3.52/x
cli%2F0.3.51/x 0.3.51 0.3.52 cli%2F0.3.52/x
cli%310.3.51/x 0.3.51 0.3.52 cli%310.3.51/x
cli%2E0.3.51/x 0.3.51 0.3.52 cli%2E0.3.52/x
cli1%2E0.3.51/x 0.3.51 0.3.52 cli1%2E0.3.51/x
a%E2%80%930.3.51/x 0.3.51 0.3.52 a%E2%80%930.3.52/x
100%0.3.51 0.3.51 0.3.52 100%0.3.52
%40demo%4040/x 40 41 %40demo%4041/x
demo%2Fv2/x 2 3 demo%2Fv3/x
cli-0.3.51%31/x 0.3.51 0.3.52 cli-0.3.51%31/x
cli-0.3.51%2Fx 0.3.51 0.3.52 cli-0.3.52%2Fx
dep-1.2%2E9/x 1.2.3 1.3.0 dep-1.2%2E9/x
1.0%001 1.0 1.1 1.1%001
EOF
}

@test "_with_rel: reads a percent code as the character it stands for" {
  local line version want
  while read -r line version want; do
    echo "$line"
    run _with_rel "$line" "$version" 1 2
    [ "$output" = "$want" ]
  done <<'EOF'
cli@0.3.51-1/x 0.3.51 cli@0.3.51-2/x
cli%400.3.51-1/x 0.3.51 cli%400.3.51-2/x
cli%400.3.51_1/x 0.3.51 cli%400.3.51_2/x
cli%310.3.51-1/x 0.3.51 cli%310.3.51-1/x
cli%2E0.3.51-1/x 0.3.51 cli%2E0.3.51-1/x
cli%40-1/x 40 cli%40-1/x
%40-1/demo%4040-1/x 40 %40-1/demo%4040-2/x
cli-0.3.51-1%31/x 0.3.51 cli-0.3.51-1%31/x
cli-0.3.51-1%2E5/x 0.3.51 cli-0.3.51-1%2E5/x
cli-0.3.51-1%2Fx 0.3.51 cli-0.3.51-2%2Fx
EOF
}

@test "_bump_dash_form: reads a percent code as the character it stands for" {
  local line old new dash code want
  while read -r line old new dash code want; do
    echo "$line"
    run _bump_dash_form "$line" "$old" "$new" "$dash"
    [ "$status" -eq "$code" ]
    [ "$output" = "$want" ]
  done <<'EOF'
cli@1.0-2/x 1.0_2 1.0_3 _ 0 cli@1.0-3/x
cli%401.0-2/x 1.0_2 1.0_3 _ 0 cli%401.0-3/x
cli%311.0-2/x 1.0_2 1.0_3 _ 0 cli%311.0-2/x
cli@1-0_2/x 1_0_2 1_0_3 _ 1
cli%401-0_2/x 1_0_2 1_0_3 _ 1
cli%311-0_2/x 1_0_2 1_0_3 _ 0 cli%311-0_2/x
cli%2E1-0_2/x 1_0_2 1_0_3 _ 0 cli%2E1-0_2/x
cli-1-0_2%31/x 1_0_2 1_0_3 _ 0 cli-1-0_2%31/x
cli-1-0_25/cli-1-0_2 1_0_2 1_0_3 _ 1
cli%F0-1/x 01 02 drop 0 cli%F0-1/x
EOF
}

# The PKGBUILD writes %40${pkgver}-${pkgrel} in the URL
@test "check_prepared_srcinfo: accepts the version and pkgrel after a percent code" {
  local base="source = https://example.com/%40demo%2Fcli%40" text='cli%40${pkgver}-${pkgrel}/demo.tar.gz'
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 0.3.51 "${base}0.3.51-2/demo.tar.gz"
  sed -i 's/pkgrel = 1/pkgrel = 2/' "$TEST_TMPDIR/old.SRCINFO"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 0.3.52 "${base}0.3.52-1/demo.tar.gz"
  run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 0.3.52
  [ "$status" -eq 0 ]
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 0.3.52 "${base}0.3.52-2/demo.tar.gz"
  run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 0.3.52
  [ "$status" -eq 1 ]
}

@test "check_prepared_srcinfo: finds no dash form inside a percent code" {
  local base="source = https://example.com/cli%40-1"
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 0_1 "$base/demo-0-1.tar.gz"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 0_2 "$base/demo-0-2.tar.gz"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 0_2 _
  [ "$status" -eq 0 ]
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 0_2 "${base/-1/_1}/demo-0-2.tar.gz"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 0_2 _
  [ "$status" -eq 1 ]
}

@test "check_prepared_srcinfo: accepts the version cut at the first plus sign" {
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 0.13.0+dev+1853+g6edb38ca98 "provides = neovim=0.13.0"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 0.14.0+dev+5+gabcdef0 "provides = neovim=0.14.0"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 0.14.0+dev+5+gabcdef0
  [ "$status" -eq 0 ]
}

@test "check_prepared_srcinfo: accepts the version with underscores for dots" {
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 1.86.0 "source = https://example.com/boost_1_86_0.tar.gz"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 1.87.0 "source = https://example.com/boost_1_87_0.tar.gz"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.87.0
  [ "$status" -eq 0 ]
}

# Temurin early access: pkgver 28+21 for tag jdk-28+21-ea-beta, whose assets
# are named 28_21, in the repository of the major version
temurin_source() {
  printf 'source = https://github.com/adoptium/temurin%s-binaries/releases/download/jdk-%s-ea-beta/OpenJDK-jdk_x64_linux_hotspot_%s-ea.tar.gz' \
    "${1%%+*}" "$1" "${1/+/_}"
}

@test "check_prepared_srcinfo: accepts the version with underscores for plus signs" {
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 28+21 "$(temurin_source 28+21)"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 28+22 "$(temurin_source 28+22)"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 28+22
  [ "$status" -eq 0 ]
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 29+1 "$(temurin_source 29+1)"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 29+1
  [ "$status" -eq 0 ]
}

# Nightly builds under a tag of the commit hash, as v0.1.0-dev.ce29402fe272, with pkgver $1
hash_source() {
  printf 'source = demo-%s.tar.gz::https://example.com/releases/download/v0.1.0-dev.%s/demo-0.1.0.tar.gz' "$1" "${2:-${1##*+}}"
}

@test "check_prepared_srcinfo: accepts the commit hash after the last plus sign" {
  local old=0.1.0dev20261220045718+ce29402fe272 new=0.1.0dev20261222071326+7cc75ff7579a
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" "$old" "$(hash_source "$old")"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" "$new" "$(hash_source "$new")"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" "$new"
  [ "$status" -eq 0 ]
  # The hash of a third commit
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" "$new" "$(hash_source "$new" 5f41b8b97acd)"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" "$new"
  [ "$status" -eq 1 ]
  # git describe puts a g before the hash
  old=0.13.0+dev+1853+g6edb38ca98 new=0.14.0+dev+92+ge429699ffe
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" "$old" "$(hash_source "$old")"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" "$new" "$(hash_source "$new")"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" "$new"
  [ "$status" -eq 0 ]
}

@test "_bump_version: replaces a commit hash apart from letters and digits alone" {
  local line=https://example.com
  run _bump_version "$line/ce29402fe272/dev.ce29402fe272-x/ace29402fe272/1ce29402fe272/ce29402fe272a/ce29402fe2720" \
    1.0+ce29402fe272 1.1+7cc75ff7579a
  [ "$output" = "$line/7cc75ff7579a/dev.7cc75ff7579a-x/ace29402fe272/1ce29402fe272/ce29402fe272a/ce29402fe2720" ]
  # The hash can start with the part before the first +
  run _bump_version "$line/7cc75ff7579a/7/dev-7cc75ff7579a.tar.gz" 7+7cc75ff7579a 8+ce29402fe272
  [ "$output" = "$line/ce29402fe272/8/dev-ce29402fe272.tar.gz" ]
}

@test "_bump_version: keeps the part after the last plus sign that is no commit hash in both versions" {
  local pair old line long
  long=$(printf 'a%.0s' {1..40})
  for pair in "28+21 28+22" "28+21 29+ce29402fe272" "1.0+ce29402fe272 1.1+22" "1.0+123456 1.1+123457" \
    "1.0+${long}a 1.1+${long}b" "1.0+rc1234567 1.1+rc1234568" "1.0+1234567rc 1.1+1234568rc"; do
    old=${pair% *}
    line="https://example.com/${old##*+}/demo.tar.gz"
    echo "$pair"
    run _bump_version "$line" "$old" "${pair#* }"
    [ "$output" = "$line" ]
  done
  # Hashes hold 7 to 40 digits
  for pair in "1.0+ce29402 1.1+7cc75ff" "1.0+$long 1.1+${long//a/b}"; do
    old=${pair% *}
    echo "$pair"
    run _bump_version "https://example.com/${old##*+}/demo.tar.gz" "$old" "${pair#* }"
    [ "$output" = "https://example.com/${pair##*+}/demo.tar.gz" ]
  done
}

@test "check_prepared_srcinfo: replaces each version form once" {
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 5.1.0 "source = https://example.com/5.1/demo-5.1.0.tar.gz"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 5.10.0 "source = https://example.com/5.10/demo-5.10.0.tar.gz"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 5.10.0
  [ "$status" -eq 0 ]
}

@test "check_prepared_srcinfo: keeps a major version alone" {
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 2.50 "license = GPL-2"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 3.0 "license = GPL-3"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 3.0
  [ "$status" -eq 1 ]
}

# Helper: .SRCINFO as makepkg --printsrcinfo prints it for a PKGBUILD with
# pkgdesc, license and depends holding 2.0 apart from pkgver
# Usage: write_srcinfo_lookalike <path> <pkgver>
write_srcinfo_lookalike() {
  printf '%s\n' \
    "pkgbase = demo" \
    $'\tpkgdesc = A GPL-2.0 licensed tool' \
    $'\tpkgver = '"$2" \
    $'\tpkgrel = 1' \
    $'\turl = https://example.com' \
    $'\tarch = x86_64' \
    $'\tlicense = GPL-2.0-or-later' \
    $'\tdepends = glibc>=2.0.1' \
    $'\tprovides = tool='"$2" \
    $'\tsource = https://example.com/releases/'"$2"'/demo-'"$2"'.tar.gz' \
    $'\tsha256sums = SKIP' \
    "" \
    "pkgname = demo" >"$1"
}

@test "check_prepared_srcinfo: keeps text that only looks like the old version" {
  local text
  # shellcheck disable=SC2016
  text=$(printf '%s\n' 'pkgdesc="A GPL-2.0 licensed tool"' "license=('GPL-2.0-or-later')" \
    "depends=('glibc>=2.0.1')" 'provides=("tool=${pkgver}")')
  write_srcinfo_lookalike "$TEST_TMPDIR/old.SRCINFO" 2.0
  write_srcinfo_lookalike "$TEST_TMPDIR/new.SRCINFO" 2.1
  run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.1
  [ "$status" -eq 0 ]
}

@test "check_prepared_srcinfo: rejects a source that keeps the old version" {
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 2.0 "source = https://example.com/demo-2.0.tar.gz"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 2.1 "source = https://example.com/demo-2.0.tar.gz"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.1
  [ "$status" -eq 1 ]
  [[ "$output" == *"line 4 is not the AUR source with the new version"* ]]
}

@test "check_prepared_srcinfo: rejects an arch source that keeps the old version" {
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 2.0 "source_x86_64 = https://example.com/demo-2.0-x86_64.tar.gz"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 2.1 "source_x86_64 = https://example.com/demo-2.0-x86_64.tar.gz"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.1
  [ "$status" -eq 1 ]
  [[ "$output" == *"line 4 is not the AUR source with the new version"* ]]
}

# x86_64, aarch64, armv7h and i686 hold the versions 64, 86, 7 and 686 as text
@test "check_prepared_srcinfo: keeps the digits of arch names that hold the old version" {
  local case old new arch
  for case in 64:65:x86_64 64:65:aarch64 86:87:x86_64 7:8:armv7h 686:687:i686; do
    IFS=: read -r old new arch <<<"$case"
    echo "$case"
    write_srcinfo_archs "$TEST_TMPDIR/old.SRCINFO" "$old" "" "" "$arch" "https://example.com/app-$old-$arch.tar.gz" "$H1"
    write_srcinfo_archs "$TEST_TMPDIR/new.SRCINFO" "$new" "" "" "$arch" "https://example.com/app-$new-$arch.tar.gz" "$H3"
    run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" "$new"
    [ "$status" -eq 0 ]
  done
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 64 "provides_x86_64 = demo=64"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 65 "provides_x86_64 = demo=65"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 65
  [ "$status" -eq 0 ]
  # The digits of the arch name stay the old ones
  write_srcinfo_archs "$TEST_TMPDIR/new.SRCINFO" 65 "" "" x86_64 "https://example.com/app-65-x86_65.tar.gz" "$H3"
  write_srcinfo_archs "$TEST_TMPDIR/old.SRCINFO" 64 "" "" x86_64 "https://example.com/app-64-x86_64.tar.gz" "$H1"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 65
  [ "$status" -eq 1 ]
  [[ "$output" == *"expected source_x86_64 = https://example.com/app-65-x86_64.tar.gz. Lines with"* ]]
}

@test "check_prepared_srcinfo: rejects a line changed beyond the version" {
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 2.0 "depends = glibc>=2.0.1"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 2.1 "depends = glibc>=2.9"
  run check_prepared_srcinfo "depends=('glibc>=2.0.1')" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.1
  [ "$status" -eq 1 ]
  [[ "$output" == *"changes a value the 'PKGBUILD' holds as text: depends = glibc>=2.9, expected depends = glibc>=2.0.1"* ]]
}

@test "check_prepared_srcinfo: keeps a line the PKGBUILD holds as text" {
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 2.0.1 "license = Apache-2.0"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 2.1.0 "license = Apache-2.0"
  run check_prepared_srcinfo "license=('Apache-2.0')" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.1.0
  [ "$status" -eq 0 ]
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 2.1.0 "license = Apache-2.1"
  run check_prepared_srcinfo "license=('Apache-2.0')" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' line 4 changes a value the 'PKGBUILD' holds as text: license = Apache-2.1, expected license = Apache-2.0"* ]]
}

@test "check_prepared_srcinfo: keeps a source line the PKGBUILD holds as text" {
  local key
  for key in source source_x86_64; do
    echo "$key"
    write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 2.0 "$key = git+https://example.com/demo.git#tag=stable"
    write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 2.1 "$key = git+https://example.com/demo.git#tag=next"
    run check_prepared_srcinfo "$key=('git+https://example.com/demo.git#tag=stable')" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.1
    [ "$status" -eq 1 ]
    [[ "$output" == *"line 4 changes a value the 'PKGBUILD' holds as text: $key = git+https://example.com/demo.git#tag=next, expected $key = git+https://example.com/demo.git#tag=stable"* ]]
  done
}

# Lines of the PKGBUILD outside pkgver=, pkgrel=, the asset line and the checksums keep their text at
# each update, so a version form there stays the old one wherever the PKGBUILD expands that line
@test "check_prepared_srcinfo: stops at a line of the PKGBUILD that holds the old version" {
  local case text dash asset
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 2.0.1 "source = git+https://example.com/demo.git#tag=v2.0.1"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 2.1.0 "source = git+https://example.com/demo.git#tag=v2.1.0"
  for case in "_tag=v2.0.1::" "_tag=v2_0_1::" "_major=2.0::" "_tag=v2-0-1:.:" "_file=demo-a1.tar.gz::demo-a1"; do
    IFS=: read -r text dash asset <<<"$case"
    echo "$case"
    run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.1.0 "$dash" "" 1 "$asset" "${asset:+demo-a2}"
    [ "$status" -eq 1 ]
    [[ "$output" == *"holds the old version in a line the update keeps: $text."* ]]
  done
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 2.0.1 "depends = glibc>=2.0.1"$'\n\t'"source = git+https://example.com/demo.git#tag=v2.0.1"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 2.1.0 "depends = glibc>=2.0.1"$'\n\t'"source = git+https://example.com/demo.git#tag=v2.1.0"
  run check_prepared_srcinfo "depends=('glibc>=2.0.1')" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.1.0
  [ "$status" -eq 0 ]
  # The hash after the last + shares no character with the start of the version
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 1.0+ce29402fe272 "source = https://example.com/ce29402fe272.tar.gz"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 1.1+7cc75ff7579a "source = https://example.com/7cc75ff7579a.tar.gz"
  run check_prepared_srcinfo "_commit=ce29402fe272" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1+7cc75ff7579a
  [ "$status" -eq 1 ]
  [[ "$output" == *"holds the old version in a line the update keeps: _commit=ce29402fe272."* ]]
}

# Checks an update from version $1 to $2 whose first source follows pkgver and whose second one
# stays at commit $3, which the PKGBUILD holds as text
check_text_commit() {
  local data=$'\n\t'"source = https://example.com/$3/data.tar.gz"
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" "$1" "source = https://example.com/demo-$1.tar.gz$data"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" "$2" "source = https://example.com/demo-$2.tar.gz$data"
  run check_prepared_srcinfo "_commit=$3" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" "$2"
}

@test "check_prepared_srcinfo: stops at a full commit id that starts with the old hash" {
  check_text_commit 1.0+abc1234 1.0+def5678 abc1234def5678900000000000000000000000aa
  [ "$status" -eq 1 ]
}

@test "check_prepared_srcinfo: reads a percent code beside a commit id as its character" {
  local commit code
  while read -r commit code; do
    echo "$commit"
    check_text_commit 1.0+abc1234 1.0+def5678 "$commit"
    [ "$status" -eq "$code" ]
  done <<'EOF'
@abc1234def567 1
%40abc1234def567 1
%31abc1234def567 0
%abc12345 1
abc1234def567%7A 1
abc1234def567%2Fx 1
EOF
}

# %24 is the code of $ in a URL, and the first digits of 24.04 after the % of sed and of bash
@test "check_prepared_srcinfo: stops at a line that holds the old version after a plain %" {
  local text
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 24.04 "source = https://example.com/demo-24.04.tar.gz"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 24.10 "source = https://example.com/demo-24.10.tar.gz"
  # shellcheck disable=SC2016
  for text in "sed -i 's%24.04%rolling%' version.txt" '_dir=${_file%24.04.tar.gz}' '_dir=${_file%%24_04*}'; do
    echo "$text"
    run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 24.10
    [ "$status" -eq 1 ]
    [[ "$output" == *"holds the old version in a line the update keeps: $text."* ]]
  done
  # Other versions after a plain % stay
  # shellcheck disable=SC2016
  run check_prepared_srcinfo '_dir=${_file%24.041.tar.gz}' "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 24.10
  [ "$status" -eq 0 ]
}

@test "check_prepared_srcinfo: keeps a commit id of another commit or of the new hash" {
  local commit
  for commit in 0abc1234def567890000000000000000000000aa def5678900000000000000000000000000000000; do
    echo "$commit"
    check_text_commit 1.0+abc1234 1.0+def5678 "$commit"
    [ "$status" -eq 0 ]
  done
  # A longer and a shorter hash of the same commit
  check_text_commit 1.0+abc1234 1.1+abc1234d abc1234def5678900000000000000000000000aa
  [ "$status" -eq 0 ]
  check_text_commit 1.0+abc1234d 1.1+abc1234 abc1234def5678900000000000000000000000aa
  [ "$status" -eq 0 ]
}

@test "check_prepared_srcinfo: keeps a SHA-256 checksum that starts with the old hash" {
  check_text_commit 1.0+abc1234 1.0+def5678 "abc1234$(printf '%057d' 0)"
  [ "$status" -eq 0 ]
}

# git-latest prints r<count>.<hash>, and <tag>.r<count>.g<hash> with upstream.describe
@test "check_prepared_srcinfo: stops at a commit id that holds the old hash of git-latest" {
  local commit
  for commit in abc1234 abc1234def5678900000000000000000000000aa; do
    echo "$commit"
    check_text_commit r5.abc1234 r9.def5678 "$commit"
    [ "$status" -eq 1 ]
    check_text_commit 1.2.0.r5.gabc1234 1.2.0.r9.gdef5678 "$commit"
    [ "$status" -eq 1 ]
  done
}

@test "check_prepared_srcinfo: stops at a commit id without the g of the old version" {
  check_text_commit 1.0+gabc1234 1.0+gdef5678 abc1234
  [ "$status" -eq 1 ]
}

@test "check_prepared_srcinfo: stops at a line that holds the old version or asset value in percent codes" {
  local text old_asset
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 2.0+1 "source = https://example.com/demo-2.0+1.tar.gz"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 2.0+2 "source = https://example.com/demo-2.0+2.tar.gz"
  for text in _tag=v2.0%2B1 _tag=v2.0%2b1 _tag=v2%2E0%2B1 _file=demo%2Da1.tar.gz; do
    echo "$text"
    old_asset=""
    [[ "$text" != _file=* ]] || old_asset=demo-a1
    run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0+2 "" "" 1 "$old_asset" "${old_asset:+demo-a2}"
    [ "$status" -eq 1 ]
    [[ "$output" == *"holds the old version in a line the update keeps: $text."* ]]
  done
  # Other versions in percent codes stay
  run check_prepared_srcinfo "_tag=v2.0%2B12" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0+2
  [ "$status" -eq 0 ]
}

# Sources that hold the old version as text download the old file at every update
@test "check_prepared_srcinfo: stops at a source of the PKGBUILD that holds the old version" {
  # shellcheck disable=SC2016
  local text='source=("https://example.com/demo-${pkgver}.tar.gz"
        "https://example.com/data-2.0.1.tar.gz")'
  local data=$'\n\t''source = https://example.com/data-2.0.1.tar.gz'
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 2.0.1 "source = https://example.com/demo-2.0.1.tar.gz$data"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 2.1.0 "source = https://example.com/demo-2.1.0.tar.gz$data"
  run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"holds the old version in a line the update keeps"* ]]
  # Other values leave a line only where they stand whole, not inside the URL of a source
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 2.0.1 "source = https://example.com/demo-2.0.1.tar.gz$data"$'\n\t''noextract = data-2.0.1.tar.gz'
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 2.1.0 "source = https://example.com/demo-2.1.0.tar.gz$data"$'\n\t''noextract = data-2.0.1.tar.gz'
  run check_prepared_srcinfo "$text"$'\nnoextract=("data-2.0.1.tar.gz")' "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"holds the old version in a line the update keeps"* ]]
}

# Values without quotes stand whole between (, ), = and the ends of a line
@test "check_prepared_srcinfo: keeps values without quotes that hold the old version" {
  local srcinfo_lines=$'pkgdesc = Tool-2.0.1\n\tdepends = glibc>=2.0.1\n\tmakedepends = glibc>=2.0.1'
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 2.0.1 "$srcinfo_lines"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 2.1.0 "$srcinfo_lines"
  run check_prepared_srcinfo $'pkgdesc=Tool-2.0.1\ndepends=(glibc>=2.0.1)\nmakedepends=(\nglibc>=2.0.1\n)' \
    "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.1.0
  [ "$status" -eq 0 ]
}

@test "check_prepared_srcinfo: a line the PKGBUILD derives follows the version" {
  # shellcheck disable=SC2016
  local text='provides=("tool=${pkgver}")'
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 2.0 "provides = tool=2.0"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 2.1 "provides = tool=2.1"
  run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.1
  [ "$status" -eq 0 ]
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 2.1 "provides = tool=2.0"
  run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.1
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' line 4 does not follow the version as the 'PKGBUILD' does: provides = tool=2.0, expected provides = tool=2.1"* ]]
}

@test "check_prepared_srcinfo: a commented out line does not make a derived line literal" {
  # shellcheck disable=SC2016
  printf '%s\n' 'pkgver=2.0' '# provides=("tool=2.0")' 'provides=("tool=${pkgver}")' >"$OLD"
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 2.0 "provides = tool=2.0"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 2.1 "provides = tool=2.0"
  run check_prepared_srcinfo "$(_pkgbuild_text "$OLD")" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.1
  [ "$status" -eq 1 ]
  [[ "$output" == *"does not follow the version as the 'PKGBUILD' does"* ]]
}

@test "check_prepared_srcinfo: a line of a split package follows the version" {
  write_split_pkgbuild "$OLD" 1.0.0 2 "$H1"
  write_split_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1"
  write_split_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 "$H2"
  sed -i 's/^\tdepends = demo=1.1.0$/\tdepends = demo=1.0.0/' "$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "$(_pkgbuild_text "$OLD")" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"line 15 does not follow the version as the 'PKGBUILD' does: depends = demo=1.0.0, expected depends = demo=1.1.0"* ]]
}

@test "check_prepared_srcinfo: a pkgdesc from a major version derived from pkgver follows it" {
  # shellcheck disable=SC2016
  printf '%s\n' 'pkgver=28+22' '_major=${pkgver%%+*}' 'pkgdesc="Temurin ${_major} early access build"' >"$OLD"
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 28+22 "pkgdesc = Temurin 28 early access build"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 29+1 "pkgdesc = Temurin 28 early access build"
  run check_prepared_srcinfo "$(_pkgbuild_text "$OLD")" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 29+1
  [ "$status" -eq 1 ]
  [[ "$output" == *"expected pkgdesc = Temurin 29 early access build"* ]]
}

# Helper: .SRCINFO with the given pkgver and sources, each with its sha256sum
# Usage: write_srcinfo_sources <path> <pkgver> [<source> <sha256sum>]...
write_srcinfo_sources() {
  local path=$1 pkgver=$2 i
  shift 2
  {
    printf '%s\n' "pkgbase = demo" $'\tpkgver = '"$pkgver" $'\tpkgrel = 1'
    for ((i = 1; i <= $#; i += 2)); do
      printf '\tsource = %s\n' "${!i}"
    done
    for ((i = 2; i <= $#; i += 2)); do
      printf '\tsha256sums = %s\n' "${!i}"
    done
    printf '%s\n' "" "pkgname = demo"
  } >"$path"
}

# pkgver="${_pkgver//-/.}" with the source built from _pkgver
@test "check_prepared_srcinfo: rejects a bump that changes no source URL and no checksum" {
  local src="demo-2025-04-03.tar.gz::https://example.com/archive/2025-04-03.tar.gz"
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 2025.04.03 "$src" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 2026.09.10 "$src" "$H1"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2026.09.10
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' changes no source URL and no checksum"* ]]
}

@test "check_prepared_srcinfo: rejects a source without the version that keeps its checksum" {
  local src="https://example.com/download/latest/player-x86_64.tar.zst"
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 6.00.3091 "$src" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 6.00.3092 "$src" "$H1"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 6.00.3092
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' changes no source URL and no checksum"* ]]
}

# pamac-aur saves the archive of a commit as pamac-$pkgver-$pkgrel.zip
@test "check_prepared_srcinfo: rejects a bump that changes only the name a download is saved under" {
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 1.0.0 "demo-1.0.0.zip::https://example.com/archive/363e794.zip" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 1.1.0 "demo-1.1.0.zip::https://example.com/archive/363e794.zip" "$H1"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' changes no source URL and no checksum"* ]]
}

@test "check_prepared_srcinfo: accepts a bump that changes the name and the URL of a download" {
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 1.0.0 "demo-1.0.0.zip::https://example.com/archive/v1.0.0.zip" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 1.1.0 "demo-1.1.0.zip::https://example.com/archive/v1.1.0.zip" "$H1"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 0 ]
}

# prepare hands over the AUR files when the AUR already has the version
@test "check_prepared_srcinfo: accepts the AUR copy itself" {
  local src="https://example.com/download/latest/player-x86_64.tar.zst"
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 6.00.3091 "$src" "$H1"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/old.SRCINFO" 6.00.3091
  [ "$status" -eq 0 ]
}

@test "check_prepared_srcinfo: accepts a source without the version and a new checksum" {
  local src="https://example.com/download/latest/player-x86_64.tar.zst"
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 6.00.3091 "$src" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 6.00.3092 "$src" "$H3"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 6.00.3092
  [ "$status" -eq 0 ]
}

@test "check_prepared_srcinfo: accepts a new source with the same checksum" {
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 2.0 "https://example.com/demo-2.0.tar.gz" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 2.1 "https://example.com/demo-2.1.tar.gz" "$H1"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.1
  [ "$status" -eq 0 ]
}

# makepkg fetches a VCS source at build time, and a local file keeps its hash
@test "check_prepared_srcinfo: accepts a VCS source and a local file that stay the same" {
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" r100.abc1234 \
    "demo::git+https://example.com/demo.git" SKIP demo.desktop "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" r101.def5678 \
    "demo::git+https://example.com/demo.git" SKIP demo.desktop "$H1"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" r101.def5678
  [ "$status" -eq 0 ]
}

@test "check_prepared_srcinfo: accepts a download that stays the same with a SKIP checksum" {
  local src="https://example.com/releases/download/nightly/demo-linux.tar.gz"
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 1.0.0 "$src" SKIP
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 1.1.0 "$src" SKIP
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 0 ]
}

# Pins hold no version, so bumps that keep them build the old code
@test "check_prepared_srcinfo: rejects a bump that keeps a VCS source at its commit" {
  local src="git+https://example.com/demo.git?signed#commit=a2d30b96fbb026621ec11692272f0117f35a00fd"
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 1.11.0 "$src" SKIP
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 1.12.0 "$src" SKIP
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.12.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' changes no source URL and no checksum"* ]]
}

@test "check_prepared_srcinfo: rejects a bump that keeps any VCS pin" {
  local src sum
  for sum in SKIP "$H1"; do
    for src in "git://example.com/demo.git#tag=stable" \
      "demo::hg+https://example.com/demo#revision=42" \
      "svn+https://example.com/demo/trunk#revision=42" \
      "bzr+https://example.com/demo#revision=42" \
      "fossil+https://example.com/demo#commit=abc123" \
      "hg+https://example.com/demo#tag=stable"; do
      write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 1.0 "$src" "$sum"
      write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 1.1 "$src" "$sum"
      run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1
      [ "$status" -eq 1 ] || {
        echo "accepted: $src $sum"
        return 1
      }
      [[ "$output" == *"Prepared '.SRCINFO' changes no source URL and no checksum"* ]]
    done
  done
}

@test "check_prepared_srcinfo: accepts a VCS pin that follows the version" {
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 1.11.0 "git+https://example.com/demo.git#tag=v1.11.0" SKIP
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 1.12.0 "git+https://example.com/demo.git#tag=v1.12.0" SKIP
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.12.0
  [ "$status" -eq 0 ]
}

@test "check_prepared_srcinfo: accepts a VCS source on a branch that stays the same" {
  local src="git+https://example.com/demo.git#branch=main"
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 1.11.0 "$src" SKIP
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 1.12.0 "$src" SKIP
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.12.0
  [ "$status" -eq 0 ]
}

# Second repositories pinned to a commit, as submodules often are, may stay
@test "check_prepared_srcinfo: accepts a VCS pin that stays when another source moves" {
  local sub="git+https://example.com/sub.git#commit=abc123"
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 49.0 \
    "git+https://example.com/demo.git#tag=49.0" SKIP "$sub" SKIP
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 51.1 \
    "git+https://example.com/demo.git#tag=51.1" SKIP "$sub" SKIP
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 51.1
  [ "$status" -eq 0 ]
}

# The archive of a fixed commit saved under the new version holds the old
# files, whatever another source does
@test "check_prepared_srcinfo: rejects a renamed download that keeps its URL and checksum next to a source that moves" {
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 1.4.0 \
    "player-1.4.0.zip::https://example.com/archive/0123abc.zip" "$H1" \
    "player.desktop::https://example.com/raw/v1.4.0/player.desktop" "$H2"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 1.5.0 \
    "player-1.5.0.zip::https://example.com/archive/0123abc.zip" "$H1" \
    "player.desktop::https://example.com/raw/v1.5.0/player.desktop" "$H3"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.5.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' line 4 saves the download of the old version under a new name: player-1.5.0.zip::https://example.com/archive/0123abc.zip"* ]]
}

@test "check_prepared_srcinfo: shows the control character of a renamed download" {
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 1.4.0 \
    $'player\r-1.4.0.zip::https://example.com/archive/0123abc.zip' "$H1" \
    "player.desktop::https://example.com/raw/v1.4.0/player.desktop" "$H2"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 1.5.0 \
    $'player\r-1.5.0.zip::https://example.com/archive/0123abc.zip' "$H1" \
    "player.desktop::https://example.com/raw/v1.5.0/player.desktop" "$H3"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.5.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"under a new name: "* && "$output" == *'player\r-1.5.0.zip'* && "$output" != *$'\r'* ]]
}

@test "check_prepared_srcinfo: accepts a renamed download with a new checksum" {
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 1.4.0 \
    "player-1.4.0.tar.gz::https://example.com/latest/player.tar.gz" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 1.5.0 \
    "player-1.5.0.tar.gz::https://example.com/latest/player.tar.gz" "$H3"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.5.0
  [ "$status" -eq 0 ]
}

# VCS pins keep the rule of the whole file, whatever name they are saved under
@test "check_prepared_srcinfo: accepts a renamed VCS pin that stays next to a source that moves" {
  local pin="git+https://example.com/demo.git#commit=abc123"
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 1.4.0 \
    "demo-1.4.0::$pin" "$H1" "demo.desktop::https://example.com/raw/v1.4.0/demo.desktop" "$H2"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 1.5.0 \
    "demo-1.5.0::$pin" "$H1" "demo.desktop::https://example.com/raw/v1.5.0/demo.desktop" "$H3"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.5.0
  [ "$status" -eq 0 ]
}

# The 0.1 of pkgver sits after a digit in libbar-10.1, before a digit in libbaz-0.12 and after a
# dot in libqux-1.0.1
@test "check_prepared_srcinfo: keeps a version that is part of another number" {
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 0.1 "https://example.com/demo-0.1.tar.gz" "$H1" \
    "https://example.com/deps/libbar-10.1.tar.gz" "$H2" "https://example.com/deps/libbaz-0.12.tar.gz" "$H2" \
    "https://example.com/deps/libqux-1.0.1.tar.gz" "$H2"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 0.2 "https://example.com/demo-0.2.tar.gz" "$H3" \
    "https://example.com/deps/libbar-10.1.tar.gz" "$H2" "https://example.com/deps/libbaz-0.12.tar.gz" "$H2" \
    "https://example.com/deps/libqux-1.0.1.tar.gz" "$H2"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 0.2
  [ "$status" -eq 0 ]
}

# The 2.0 of game-data is ${pkgver%.*} of 2.0.1 as well
@test "check_prepared_srcinfo: rejects a second source whose version is a form of pkgver" {
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 2.0.1 \
    "https://example.com/demo-2.0.1.tar.gz" "$H1" "https://example.com/game-data-2.0.tar.gz" "$H2"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 2.1.0 \
    "https://example.com/demo-2.1.0.tar.gz" "$H3" "https://example.com/game-data-2.0.tar.gz" "$H2"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"line 5 is not the AUR source with the new version: source = https://example.com/game-data-2.0.tar.gz, expected source = https://example.com/game-data-2.1.tar.gz"* ]]
}

@test "check_prepared_srcinfo: accepts a hashed download that stays next to a source that moves" {
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 1.4.0 \
    "https://example.com/demo-1.4.0.tar.gz" "$H1" "https://example.com/deps/libbar-3.2.tar.gz" "$H2"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 1.5.0 \
    "https://example.com/demo-1.5.0.tar.gz" "$H3" "https://example.com/deps/libbar-3.2.tar.gz" "$H2"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.5.0
  [ "$status" -eq 0 ]
}

# Helper: .SRCINFO with <pkgver>, a common source, and for each arch its arch line and a source with
# its sha256sum; an empty source gives the arch line alone
# Usage: write_srcinfo_archs <path> <pkgver> <common source> <common sum> [<arch> <source> <sha256sum>]...
write_srcinfo_archs() {
  local path=$1 pkgver=$2 common=$3 common_sum=$4 i
  shift 4
  {
    printf '%s\n' "pkgbase = demo" $'\tpkgver = '"$pkgver" $'\tpkgrel = 1'
    for ((i = 1; i <= $#; i += 3)); do
      printf '\tarch = %s\n' "${!i}"
    done
    if [[ -n "$common" ]]; then
      printf '\tsource = %s\n\tsha256sums = %s\n' "$common" "$common_sum"
    fi
    while (($# >= 3)); do
      if [[ -n "$2" ]]; then
        printf '\tsource_%s = %s\n\tsha256sums_%s = %s\n' "$1" "$2" "$1" "$3"
      fi
      shift 3
    done
    printf '%s\n' "" "pkgname = demo"
  } >"$path"
}

# _armver=2.2.9 builds the aarch64 source, so the aarch64 package would
# get the new version and the old files
@test "check_prepared_srcinfo: rejects an architecture whose sources and checksums all stay" {
  local arm="https://example.com/dl/v2.2.9/tool-2.2.9-aarch64.tar.gz"
  write_srcinfo_archs "$TEST_TMPDIR/old.SRCINFO" 2.3.0 "" "" \
    x86_64 "https://example.com/dl/v2.3.0/tool-2.3.0-x86_64.tar.gz" "$H1" aarch64 "$arm" "$H2"
  write_srcinfo_archs "$TEST_TMPDIR/new.SRCINFO" 2.4.0 "" "" \
    x86_64 "https://example.com/dl/v2.4.0/tool-2.4.0-x86_64.tar.gz" "$H3" aarch64 "$arm" "$H2"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.4.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' changes no source URL and no checksum for aarch64, so the new version would hold the files of the old one"* ]]
}

# Architectures without sources of their own build from the common ones
@test "check_prepared_srcinfo: rejects an architecture with only common sources that all stay" {
  local common="https://example.com/deps/libbar-3.2.tar.gz"
  write_srcinfo_archs "$TEST_TMPDIR/old.SRCINFO" 2.3.0 "$common" "$H2" \
    x86_64 "https://example.com/dl/v2.3.0/tool-2.3.0-x86_64.tar.gz" "$H1" aarch64 "" ""
  write_srcinfo_archs "$TEST_TMPDIR/new.SRCINFO" 2.4.0 "$common" "$H2" \
    x86_64 "https://example.com/dl/v2.4.0/tool-2.4.0-x86_64.tar.gz" "$H3" aarch64 "" ""
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.4.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' changes no source URL and no checksum for aarch64"* ]]
}

# The common sources count for every architecture
@test "check_prepared_srcinfo: accepts architectures whose own sources stay when a common source moves" {
  write_srcinfo_archs "$TEST_TMPDIR/old.SRCINFO" 2.3.0 "https://example.com/dl/tool-2.3.0.tar.gz" "$H1" \
    x86_64 "https://example.com/deps/helper-3.2-x86_64.tar.gz" "$H2" \
    aarch64 "https://example.com/deps/helper-3.2-aarch64.tar.gz" "$H4"
  write_srcinfo_archs "$TEST_TMPDIR/new.SRCINFO" 2.4.0 "https://example.com/dl/tool-2.4.0.tar.gz" "$H3" \
    x86_64 "https://example.com/deps/helper-3.2-x86_64.tar.gz" "$H2" \
    aarch64 "https://example.com/deps/helper-3.2-aarch64.tar.gz" "$H4"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.4.0
  [ "$status" -eq 0 ]
}

# The downloads of the arches move, and the common sources would build the old commit
@test "check_prepared_srcinfo: rejects common sources with a VCS pin that all stay beside arch sources that move" {
  local pin
  pin="git+https://example.com/demo.git#commit=$(printf 'c%.0s' {1..40})"
  write_srcinfo_archs "$TEST_TMPDIR/old.SRCINFO" 1.0 "$pin" SKIP \
    x86_64 "https://example.com/v1.0/tool-x86_64.tar.gz" "$H1" aarch64 "https://example.com/v1.0/tool-aarch64.tar.gz" "$H2"
  write_srcinfo_archs "$TEST_TMPDIR/new.SRCINFO" 2.0 "$pin" SKIP \
    x86_64 "https://example.com/v2.0/tool-x86_64.tar.gz" "$H3" aarch64 "https://example.com/v2.0/tool-aarch64.tar.gz" "$H4"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' changes no common source URL and no common checksum beside a VCS pin, so the new version would hold the files of the old one"* ]]
  # Patches of the version in the sources of one arch move no common source either
  write_srcinfo_archs "$TEST_TMPDIR/old.SRCINFO" 1.0 "$pin" SKIP aarch64 "https://example.com/v1.0/arm.patch" SKIP
  write_srcinfo_archs "$TEST_TMPDIR/new.SRCINFO" 2.0 "$pin" SKIP aarch64 "https://example.com/v2.0/arm.patch" SKIP
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"beside a VCS pin"* ]]
}

@test "check_prepared_srcinfo: accepts a VCS pin that stays beside a common source and arch sources that move" {
  local pin
  pin="git+https://example.com/sub.git#commit=$(printf 'c%.0s' {1..40})"
  write_srcinfo_archs "$TEST_TMPDIR/old.SRCINFO" 1.0 "https://example.com/v1.0/tool.tar.gz" "$H1" \
    x86_64 "https://example.com/v1.0/tool-x86_64.tar.gz" "$H1" aarch64 "https://example.com/v1.0/tool-aarch64.tar.gz" "$H2"
  sed -i "s|^\tsha256sums = $H1\$|&\n\tsource = $pin\n\tsha256sums = SKIP|" "$TEST_TMPDIR/old.SRCINFO"
  write_srcinfo_archs "$TEST_TMPDIR/new.SRCINFO" 2.0 "https://example.com/v2.0/tool.tar.gz" "$H3" \
    x86_64 "https://example.com/v2.0/tool-x86_64.tar.gz" "$H3" aarch64 "https://example.com/v2.0/tool-aarch64.tar.gz" "$H4"
  sed -i "s|^\tsha256sums = $H3\$|&\n\tsource = $pin\n\tsha256sums = SKIP|" "$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0
  [ "$status" -eq 0 ]
}

@test "check_prepared_srcinfo: accepts architectures whose sources all move" {
  write_srcinfo_archs "$TEST_TMPDIR/old.SRCINFO" 2.3.0 "https://example.com/deps/libbar-3.2.tar.gz" "$H2" \
    x86_64 "https://example.com/dl/v2.3.0/tool-2.3.0-x86_64.tar.gz" "$H1" \
    aarch64 "https://example.com/dl/v2.3.0/tool-2.3.0-aarch64.tar.gz" "$H4"
  write_srcinfo_archs "$TEST_TMPDIR/new.SRCINFO" 2.4.0 "https://example.com/deps/libbar-3.2.tar.gz" "$H2" \
    x86_64 "https://example.com/dl/v2.4.0/tool-2.4.0-x86_64.tar.gz" "$H3" \
    aarch64 "https://example.com/dl/v2.4.0/tool-2.4.0-aarch64.tar.gz" "$H1"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.4.0
  [ "$status" -eq 0 ]
}

# pijul: pkgver 1.0.0.beta.11 with pkgver_dash ., the crate URL keeps the dash
@test "check_prepared_srcinfo: accepts a source with the dash that pkgver_dash replaced" {
  local url=https://static.crates.io/crates/pijul/pijul
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 1.0.0.beta.11 "pijul-1.0.0.beta.11.tar.gz::$url-1.0.0-beta.11.crate" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 1.0.0.beta.24 "pijul-1.0.0.beta.24.tar.gz::$url-1.0.0-beta.24.crate" "$H2"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.0.0.beta.24 .
  [ "$status" -eq 0 ]
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.0.0.beta.24
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' line 4 is not the AUR source with the new version"* ]]
}

# nodejs-inshellisense: pkgver 0.0.1_rc.20 with pkgver_dash _, ${pkgver//_/-}
@test "check_prepared_srcinfo: accepts another line with the dash that pkgver_dash replaced" {
  local url=https://registry.npmjs.org/@microsoft/inshellisense/-/inshellisense
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 0.0.1_rc.20 "$url-0.0.1-rc.20.tgz" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 0.0.4 "$url-0.0.4.tgz" "$H2"
  sed -i $'/^\tsource = /a \tnoextract = inshellisense-0.0.1-rc.20.tgz' "$TEST_TMPDIR/old.SRCINFO"
  sed -i $'/^\tsource = /a \tnoextract = inshellisense-0.0.4.tgz' "$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 0.0.4 _
  [ "$status" -eq 0 ]
}

# pkgver_dash '', the token drop: pkgver 2.5.0rc1 for the tag v2.5.0-rc1
@test "check_prepared_srcinfo: accepts a source with the dash that pkgver_dash '' dropped" {
  local url=https://example.com/releases/download
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 2.5.0rc1 "$url/v2.5.0-rc1/demo-2.5.0-rc1.tgz" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 2.5.0 "$url/v2.5.0/demo-2.5.0.tgz" "$H2"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.5.0 drop
  [ "$status" -eq 0 ]
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.5.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' line 4 is not the AUR source with the new version"* ]]
}

@test "check_prepared_srcinfo: rejects a dash dropped before the version with pkgver_dash ''" {
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 2.5.0rc1 "https://example.com/demo-2.5.0-rc1.tgz" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 2.5.0rc2 "https://example.com/demo2.5.0-rc2.tgz" "$H2"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.5.0rc2 drop
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' line 4 is not the AUR source with the new version"* ]]
}

@test "check_prepared_srcinfo: rejects a dash outside the version with pkgver_dash ''" {
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 2.5.0rc1 "https://example.com/demo-2.5.0-rc1.tgz" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 2.5.0rc2 "https://example-com/demo-2.5.0-rc2.tgz" "$H2"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.5.0rc2 drop
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' line 4 is not the AUR source with the new version"* ]]
}

@test "check_prepared_srcinfo: rejects another character in place of a dot with pkgver_dash" {
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 0.0.1_rc.20 "https://example.com/0.0.1-rc.20/demo.tgz" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 0.0.4 "https://example.com/0x0x4/demo.tgz" "$H2"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 0.0.4 _
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' line 4 is not the AUR source with the new version"* ]]
}

# Empty patterns match the empty string at every pass
@test "_undash_version: keeps the line for an empty version" {
  run timeout 10 bash -c 'source "$1/scripts/lib.sh"; _undash_version "demo-1-0" "" .' _ "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [ "$output" = "demo-1-0" ]
}

@test "_bump_dash_form: keeps the line for an empty old version" {
  run timeout 10 bash -c 'source "$1/scripts/lib.sh"; _bump_dash_form "https://e.org/demo-1-3-0.tar.gz" "" 1_3_1 _' _ "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [ "$output" = "https://e.org/demo-1-3-0.tar.gz" ]
}

@test "check_prepared_srcinfo: rejects a dash outside the version with pkgver_dash" {
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 1.0.0.beta.11 "https://static.crates.io/pijul-1.0.0-beta.11.crate" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 1.0.0.beta.24 "https://static-crates.io/pijul-1.0.0-beta.24.crate" "$H2"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.0.0.beta.24 .
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' line 4 is not the AUR source with the new version"* ]]
}

# pkgver 4.4215 for build 4215 with pkgver_format '4.%s', and the build in
# the URL from ${pkgver#4.}
@test "check_prepared_srcinfo: accepts a source with the upstream version of pkgver_format" {
  local url=https://example.com/app_build
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 4.4215 "app_4_4215.tar.xz::${url}_4215_x64.tar.xz" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 4.4216 "app_4_4216.tar.xz::${url}_4216_x64.tar.xz" "$H2"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 4.4216 "" '4.%s'
  [ "$status" -eq 0 ]
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 4.4216
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' line 4 is not the AUR source with the new version"* ]]
}

@test "check_prepared_srcinfo: rejects another number in place of the upstream version" {
  local url=https://example.com/app_build
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 4.4215 "${url}_4215_x64.tar.xz" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 4.4216 "${url}_4217_x64.tar.xz" "$H2"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 4.4216 "" '4.%s'
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' line 4 is not the AUR source with the new version"* ]]
}

@test "_unformat_version: prints the version inside the format" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  run _unformat_version 4.4215 '4.%s'
  [ "$status" -eq 0 ]
  [ "$output" = "4215" ]
  run _unformat_version 2.0.1.git '%s.git'
  [ "$output" = "2.0.1" ]
}

@test "_unformat_version: prints nothing for a version outside the format" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  run _unformat_version 3.4215 '4.%s'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  # Without %s, the format is both the text before and the text after it
  run _unformat_version 4.4 4
  [ -z "$output" ]
}

@test "check_prepared_srcinfo: accepts another line with the upstream version of pkgver_format" {
  local url=https://example.com/app_build
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 4.4215 "${url}_4215_x64.tar.xz" "$H1"
  write_srcinfo_sources "$TEST_TMPDIR/new.SRCINFO" 4.4216 "${url}_4216_x64.tar.xz" "$H2"
  sed -i $'/^\tsource = /a \tnoextract = app_build_4215_x64.tar.xz' "$TEST_TMPDIR/old.SRCINFO"
  sed -i $'/^\tsource = /a \tnoextract = app_build_4216_x64.tar.xz' "$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 4.4216 "" '4.%s'
  [ "$status" -eq 0 ]
}

# Empty forms match at every position and never move on
@test "_bump_version: skips an empty upstream form" {
  run timeout 10 bash -c 'source "$1/scripts/lib.sh"; _bump_version "demo-1.0-1" 1.0 1.1 "" 2' _ "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [ "$output" = "demo-1.1-1" ]
}

# The part before the first + of such a version is empty
@test "_bump_version: returns for an old version that starts with +" {
  run timeout 10 bash -c 'source "$1/scripts/lib.sh"; _bump_version "source = https://e.org/a.tar.gz" +1 +2' _ "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [ "$output" = "source = https://e.org/a.tar.gz" ]
  run timeout 10 bash -c 'source "$1/scripts/lib.sh"; _bump_version "source = https://e.org/a-+1.tar.gz" +1 +2' _ "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [ "$output" = "source = https://e.org/a-+2.tar.gz" ]
}

@test "aur_pkgver_ok: refuses a pkgver of the AUR that validate_pkgver refuses or that starts with +" {
  local ver
  for ver in 1.0 28+22 1.0_rc1 ""; do
    run aur_pkgver_ok "$ver"
    [ "$status" -eq 0 ] || {
      echo "refused: ${ver@Q}"
      return 1
    }
  done
  for ver in +1 '+' '1.0 x' 'a$b' "$(printf '1%.0s' {1..300})"; do
    run aur_pkgver_ok "$ver"
    [ "$status" -eq 1 ] || {
      echo "taken: ${ver@Q}"
      return 1
    }
    [[ "$output" == *"The AUR '.SRCINFO' has pkgver = "* ]]
  done
}

@test "check_prepared_srcinfo: refuses an AUR pkgver that starts with +" {
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" +1 2 "$H1" "$H2"
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 "$H3" "$H4"
  run timeout 20 bash -c 'source "$1/scripts/lib.sh"; check_prepared_srcinfo "" "$1/old.SRCINFO" "$1/new.SRCINFO" 1.1.0' _ "$TEST_TMPDIR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The AUR '.SRCINFO' has pkgver = +1, which aurtomator does not take"* ]]
}

@test "check_arches_back: refuses an AUR pkgver that starts with +" {
  mkdir -p "$TEST_TMPDIR/arches/aarch64" "$TEST_TMPDIR/prepared"
  printf 'pkgname=demo\nsha256sums_aarch64=(SKIP)\n' >"$TEST_TMPDIR/arches/aarch64/PKGBUILD"
  printf 'pkgname=demo\nsha256sums_aarch64=(SKIP)\n' >"$TEST_TMPDIR/prepared/PKGBUILD"
  write_srcinfo "$TEST_TMPDIR/arches/aarch64/.SRCINFO" +1 1 "$H1" "$H2"
  write_srcinfo "$TEST_TMPDIR/prepared/.SRCINFO" 1.1.0 1 "$H3" "$H4"
  run timeout 20 bash -c 'source "$1/scripts/lib.sh"; check_arches_back "$1/arches" "$1/prepared" aarch64 1.1.0' _ "$TEST_TMPDIR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The AUR '.SRCINFO' has pkgver = +1, which aurtomator does not take"* ]]
}

@test "check_arches_back: keeps the digits of an arch name that holds the old version" {
  local dir
  mkdir -p "$TEST_TMPDIR/arches/aarch64" "$TEST_TMPDIR/prepared"
  for dir in arches/aarch64 prepared; do
    printf 'pkgname=demo\nsha256sums_aarch64=(SKIP)\n' >"$TEST_TMPDIR/$dir/PKGBUILD"
  done
  printf '%s\n' "pkgbase = demo" $'\tpkgver = 64' $'\tpkgrel = 1' $'\tarch = aarch64' \
    $'\tsource_aarch64 = https://example.com/app-64-aarch64.tar.gz' $'\tsha256sums_aarch64 = SKIP' "" "pkgname = demo" \
    >"$TEST_TMPDIR/arches/aarch64/.SRCINFO"
  sed 's/64-aarch64/65-aarch64/; s/pkgver = 64/pkgver = 65/' "$TEST_TMPDIR/arches/aarch64/.SRCINFO" >"$TEST_TMPDIR/prepared/.SRCINFO"
  run check_arches_back "$TEST_TMPDIR/arches" "$TEST_TMPDIR/prepared" aarch64 65
  [ "$status" -eq 0 ]
}

# Values that the PKGBUILD of the commit holds as text keep their version, as in any update
@test "check_arches_back: keeps a line whose value the PKGBUILD of the commit holds as text" {
  mkdir -p "$TEST_TMPDIR/arches/aarch64" "$TEST_TMPDIR/prepared"
  printf "pkgname=demo\ndepends_aarch64=('foo>=1.0')\nsha256sums_aarch64=(SKIP)\n" >"$TEST_TMPDIR/arches/aarch64/PKGBUILD"
  cp "$TEST_TMPDIR/arches/aarch64/PKGBUILD" "$TEST_TMPDIR/prepared/PKGBUILD"
  printf '%s\n' "pkgbase = demo" $'\tpkgver = 1.0' $'\tpkgrel = 1' $'\tarch = aarch64' \
    $'\tdepends_aarch64 = foo>=1.0' $'\tsha256sums_aarch64 = SKIP' "" "pkgname = demo" \
    >"$TEST_TMPDIR/arches/aarch64/.SRCINFO"
  sed 's/pkgver = 1.0/pkgver = 1.1/' "$TEST_TMPDIR/arches/aarch64/.SRCINFO" >"$TEST_TMPDIR/prepared/.SRCINFO"
  run check_arches_back "$TEST_TMPDIR/arches" "$TEST_TMPDIR/prepared" aarch64 1.1
  [ "$status" -eq 0 ]
  sed -i 's/foo>=1.0/foo>=1.1/' "$TEST_TMPDIR/prepared/.SRCINFO"
  run check_arches_back "$TEST_TMPDIR/arches" "$TEST_TMPDIR/prepared" aarch64 1.1
  [ "$status" -eq 1 ]
  [[ "$output" == *"puts aarch64 back with depends_aarch64 = foo>=1.1 in pkgbase = demo, expected depends_aarch64 = foo>=1.0 in pkgbase = demo"* ]]
}

@test "check_arches_back: fails when awk fails on the text of the PKGBUILD of the commit" {
  mkdir -p "$TEST_TMPDIR/arches/aarch64" "$TEST_TMPDIR/prepared"
  printf "pkgname=demo\ndepends_aarch64=('foo>=1.0')\nsha256sums_aarch64=(SKIP)\n" >"$TEST_TMPDIR/arches/aarch64/PKGBUILD"
  cp "$TEST_TMPDIR/arches/aarch64/PKGBUILD" "$TEST_TMPDIR/prepared/PKGBUILD"
  printf '%s\n' "pkgbase = demo" $'\tpkgver = 1.0' $'\tpkgrel = 1' $'\tarch = aarch64' \
    $'\tdepends_aarch64 = foo>=1.0' $'\tsha256sums_aarch64 = SKIP' "" "pkgname = demo" \
    >"$TEST_TMPDIR/arches/aarch64/.SRCINFO"
  sed 's/pkgver = 1.0/pkgver = 1.1/; s/foo>=1.0/foo>=1.1/' "$TEST_TMPDIR/arches/aarch64/.SRCINFO" >"$TEST_TMPDIR/prepared/.SRCINFO"
  refuse_cmd awk '!/^SKEL\t/ { next }'
  run check_arches_back "$TEST_TMPDIR/arches" "$TEST_TMPDIR/prepared" aarch64 1.1
  [ "$status" -eq 1 ]
}

@test "check_arches_back: fails when a read of the version, the asset or the arches of the commit fails" {
  local srcinfo="$TEST_TMPDIR/arches/aarch64/.SRCINFO"
  mkdir -p "$TEST_TMPDIR/arches/aarch64" "$TEST_TMPDIR/prepared"
  printf 'pkgname=demo\n_build=7\ndepends_aarch64=("foo>=$pkgver")\nsha256sums_aarch64=(SKIP)\n' >"$TEST_TMPDIR/arches/aarch64/PKGBUILD"
  cp "$TEST_TMPDIR/arches/aarch64/PKGBUILD" "$TEST_TMPDIR/prepared/PKGBUILD"
  printf '%s\n' "pkgbase = demo" $'\tpkgver = 1.0' $'\tpkgrel = 1' $'\tarch = aarch64' \
    $'\tdepends_aarch64 = foo>=1.0' $'\tsha256sums_aarch64 = SKIP' "" "pkgname = demo" >"$srcinfo"
  # Without the version of the commit, a line that keeps it counts as right
  sed 's/pkgver = 1.0/pkgver = 1.1/' "$srcinfo" >"$TEST_TMPDIR/prepared/.SRCINFO"
  refuse_cmd awk key=pkgver
  run check_arches_back "$TEST_TMPDIR/arches" "$TEST_TMPDIR/prepared" aarch64 1.1 "" "" _build 8
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  sed -i 's/foo>=1.0/foo>=1.1/' "$TEST_TMPDIR/prepared/.SRCINFO"
  refuse_cmd awk 'words[key]'
  run check_arches_back "$TEST_TMPDIR/arches" "$TEST_TMPDIR/prepared" aarch64 1.1 "" "" _build 8
  [ "$status" -eq 1 ]
  rm "$MOCK_DIR/awk"
  refuse_cmd sed 's/^_build=//p'
  run check_arches_back "$TEST_TMPDIR/arches" "$TEST_TMPDIR/prepared" aarch64 1.1 "" "" _build 8
  [ "$status" -eq 1 ]
  rm "$MOCK_DIR/sed"
  hash -r
  run check_arches_back "$TEST_TMPDIR/arches" "$TEST_TMPDIR/prepared" aarch64 1.1 "" "" _build 8
  [ "$status" -eq 0 ]
}

@test "check_arches_back: keeps a source line whose value the PKGBUILD of the commit holds as text" {
  local url=https://example.com/demo-1.0-aarch64.tar.gz
  mkdir -p "$TEST_TMPDIR/arches/aarch64" "$TEST_TMPDIR/prepared"
  printf "pkgname=demo\nsource_aarch64=('%s')\nsha256sums_aarch64=(SKIP)\n" "$url" >"$TEST_TMPDIR/arches/aarch64/PKGBUILD"
  cp "$TEST_TMPDIR/arches/aarch64/PKGBUILD" "$TEST_TMPDIR/prepared/PKGBUILD"
  printf '%s\n' "pkgbase = demo" $'\tpkgver = 1.0' $'\tpkgrel = 1' $'\tarch = aarch64' \
    $'\tsource_aarch64 = '"$url" $'\tsha256sums_aarch64 = SKIP' "" "pkgname = demo" \
    >"$TEST_TMPDIR/arches/aarch64/.SRCINFO"
  sed 's/pkgver = 1.0/pkgver = 1.1/; s/demo-1.0-/demo-1.1-/' "$TEST_TMPDIR/arches/aarch64/.SRCINFO" >"$TEST_TMPDIR/prepared/.SRCINFO"
  run check_arches_back "$TEST_TMPDIR/arches" "$TEST_TMPDIR/prepared" aarch64 1.1
  [ "$status" -eq 1 ]
  [[ "$output" == *"puts aarch64 back with source_aarch64 = https://example.com/demo-1.1-aarch64.tar.gz in pkgbase = demo, expected source_aarch64 = $url in pkgbase = demo"* ]]
}

@test "arch state: fails and writes nothing when sed fails on the PKGBUILD or yq on arch_out or arch_wait" {
  local a b yml="$TEST_TMPDIR/packages/demo.yml"
  a=$(printf 'a%.0s' {1..40})
  b=$(printf 'b%.0s' {1..40})
  create_test_package demo github-release "current: '1.0.0'
arch_out:
  aarch64: $a
arch_wait:
  version: 1.0.0
  since: '2026-01-01'
  commit: $a
  arches: aarch64"
  write_pkgbuild "$TEST_TMPDIR/PKGBUILD" 1.0.0 1 "sha256sums=('$H1' '$H2')"
  cp "$yml" "$TEST_TMPDIR/yml.before"
  refuse_cmd sed '#.*//'
  run arch_state_after "$yml" "x86_64" "" "" "$TEST_TMPDIR/PKGBUILD"
  [ "$status" -eq 1 ]
  cmp "$yml" "$TEST_TMPDIR/yml.before"
  refuse_yq '.arch_out // {} | keys'
  run arches_back "$yml" ""
  [ "$status" -eq 1 ]
  run arch_state_after "$yml" "x86_64" "" "" "$TEST_TMPDIR/PKGBUILD"
  [ "$status" -eq 1 ]
  cmp "$yml" "$TEST_TMPDIR/yml.before"
  refuse_yq '.arch_wait.since // ""'
  run set_arch_wait "$yml" 1.0.0 2026-01-01 "$b" riscv64
  [ "$status" -eq 1 ]
  cmp "$yml" "$TEST_TMPDIR/yml.before"
  refuse_yq '.arch_wait.commit // ""'
  run wait_out "$yml" "$TEST_TMPDIR" "x86_64" "$TEST_TMPDIR/PKGBUILD"
  [ "$status" -eq 1 ]
}

# Arch names without a letter could equal a version, and then the old version would stay
@test "_bump_version: takes no arch name without a letter" {
  run _bump_version "https://example.com/64/app-64.tar.gz" 64 65 "" "" "x86_64 64"
  [ "$status" -eq 0 ]
  [ "$output" = "https://example.com/65/app-65.tar.gz" ]
}

# arm starts armv7h, whose 7 is no version 7
@test "_bump_version: keeps the longest arch name that starts at a place" {
  local words
  for words in "arm armv7h" "armv7h arm"; do
    run _bump_version "https://example.com/app-7-armv7h.tar.gz" 7 8 "" "" "$words"
    [ "$status" -eq 0 ]
    [ "$output" = "https://example.com/app-8-armv7h.tar.gz" ]
  done
}

# Arches that come back are in no line of the AUR .SRCINFO, so their names come from the arguments
@test "check_prepared_srcinfo: keeps the digits of an arch that comes back in a common source line" {
  write_srcinfo_line "$TEST_TMPDIR/old.SRCINFO" 64 "source = https://example.com/app-64-aarch64-docs.tar.gz"
  write_srcinfo_line "$TEST_TMPDIR/new.SRCINFO" 65 "source = https://example.com/app-65-aarch64-docs.tar.gz"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 65 "" "" 1 "" "" "" aarch64
  [ "$status" -eq 0 ]
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 65 "" "" 1 "" "" aarch64 ""
  [ "$status" -eq 0 ]
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 65
  [ "$status" -eq 1 ]
}

@test "check_prepared_srcinfo: accepts the AUR copy of a package with a VCS pin" {
  local src="git+https://example.com/demo.git#commit=abc123"
  write_srcinfo_sources "$TEST_TMPDIR/old.SRCINFO" 1.11.0 "$src" SKIP
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/old.SRCINFO" 1.11.0
  [ "$status" -eq 0 ]
}

# Helper: .SRCINFO of a nightly package with the first of two sources saved under <name>; <sums>
# holds array=checksum pairs for the first source, and the second source has $H2
# Usage: write_srcinfo_nightly <path> <pkgver> <name> <sums> [url]
write_srcinfo_nightly() {
  local url="${5:-https://example.com/releases/download/nightly/demo-linux.tar.gz}"
  local pair
  {
    printf '%s\n' "pkgbase = demo-nightly-bin" $'\tpkgver = '"$2" $'\tpkgrel = 1' \
      $'\tsource = '"$3::$url" $'\tsource = demo.vim'
    for pair in $4; do
      printf '\t%s = %s\n' "${pair%%=*}" "${pair#*=}" "${pair%%=*}" "$H2"
    done
    printf '%s\n' "" "pkgname = demo-nightly-bin"
  } >"$1"
}

@test "check_prepared_srcinfo: accepts new digits in the name of a SKIP source" {
  write_srcinfo_nightly "$TEST_TMPDIR/old.SRCINFO" 1.0.0 demo-20261014.tar.gz b2sums=SKIP
  write_srcinfo_nightly "$TEST_TMPDIR/new.SRCINFO" 1.1.0 demo-20261016.tar.gz b2sums=SKIP
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 0 ]
}

@test "check_prepared_srcinfo: rejects new letters in the name of a SKIP source" {
  write_srcinfo_nightly "$TEST_TMPDIR/old.SRCINFO" 1.0.0 demo-20261014.tar.gz b2sums=SKIP
  write_srcinfo_nightly "$TEST_TMPDIR/new.SRCINFO" 1.1.0 demo-oct16.tar.gz b2sums=SKIP
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"line 4 is not the AUR source with the new version"* ]]
}

@test "check_prepared_srcinfo: rejects a new URL for a SKIP source" {
  write_srcinfo_nightly "$TEST_TMPDIR/old.SRCINFO" 1.0.0 demo-20261014.tar.gz b2sums=SKIP
  write_srcinfo_nightly "$TEST_TMPDIR/new.SRCINFO" 1.1.0 demo-20261016.tar.gz b2sums=SKIP \
    https://evil.example/demo-linux.tar.gz
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"line 4 is not the AUR source with the new version"* ]]
}

@test "check_prepared_srcinfo: rejects new digits in the name of a hashed source" {
  write_srcinfo_nightly "$TEST_TMPDIR/old.SRCINFO" 1.0.0 demo-20261014.tar.gz "b2sums=$H1"
  write_srcinfo_nightly "$TEST_TMPDIR/new.SRCINFO" 1.1.0 demo-20261016.tar.gz "b2sums=$H3"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"line 4 is not the AUR source with the new version"* ]]
}

@test "check_prepared_srcinfo: rejects new digits when another checksum array has a hash" {
  write_srcinfo_nightly "$TEST_TMPDIR/old.SRCINFO" 1.0.0 demo-20261014.tar.gz "b2sums=SKIP sha256sums=$H1"
  write_srcinfo_nightly "$TEST_TMPDIR/new.SRCINFO" 1.1.0 demo-20261016.tar.gz "b2sums=SKIP sha256sums=$H3"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"line 4 is not the AUR source with the new version"* ]]
}

# Helper: .SRCINFO of a nightly package with a generic source and an
# x86_64 source saved under <name>, and the checksums of each
# Usage: write_srcinfo_arch <path> <pkgver> <name> <generic sum> <x86_64 sum>
write_srcinfo_arch() {
  printf '%s\n' "pkgbase = demo-nightly-bin" $'\tpkgver = '"$2" $'\tpkgrel = 1' \
    $'\tsource = demo.vim' \
    $'\tsource_x86_64 = '"$3"'::https://example.com/releases/download/nightly/demo-x86_64.tar.gz' \
    $'\tb2sums = '"$4" $'\tb2sums_x86_64 = '"$5" "" "pkgname = demo-nightly-bin" >"$1"
}

@test "check_prepared_srcinfo: accepts new digits in the name of a SKIP arch source" {
  write_srcinfo_arch "$TEST_TMPDIR/old.SRCINFO" 1.0.0 demo-20261014.tar.gz "$H1" SKIP
  write_srcinfo_arch "$TEST_TMPDIR/new.SRCINFO" 1.1.0 demo-20261016.tar.gz "$H1" SKIP
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 0 ]
}

@test "check_prepared_srcinfo: pairs an arch source with the checksums of its arch" {
  write_srcinfo_arch "$TEST_TMPDIR/old.SRCINFO" 1.0.0 demo-20261014.tar.gz SKIP "$H1"
  write_srcinfo_arch "$TEST_TMPDIR/new.SRCINFO" 1.1.0 demo-20261016.tar.gz SKIP "$H3"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
}

@test "check_prepared_srcinfo: rejects an added dependency" {
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" "$H2"
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 "$H3" "$H4"
  sed -i $'s/^\tlicense = MIT$/\tlicense = MIT\\n\tdepends = evil-pkg/' "$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' adds or removes lines"* ]]
}

# haskell-haxml: an older makepkg ended .SRCINFO with a blank line
@test "check_prepared_srcinfo: accepts an AUR copy that ends in a blank line" {
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" "$H2"
  echo >>"$TEST_TMPDIR/old.SRCINFO"
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 "$H3" "$H4"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 0 ]
}

@test "check_prepared_srcinfo: accepts a prepared copy that ends in blank lines" {
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" "$H2"
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 "$H3" "$H4"
  printf '\n\n' >>"$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 0 ]
}

@test "check_prepared_srcinfo: rejects a blank line added inside" {
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" "$H2"
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 "$H3" "$H4"
  sed -i $'s/^\tlicense = MIT$/\tlicense = MIT\\n/' "$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' adds or removes lines"* ]]
}

@test "check_prepared_srcinfo: rejects a line with another key than the AUR copy" {
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" "$H2"
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 "$H3" "$H4"
  sed -i $'s/^\tsha256sums = '"$H4"'$/\tb2sums = '"$H4"'/' "$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' line 11 has another key than the AUR copy: b2sums = $H4"* ]]
}

# A .SRCINFO without pkgver gives no old version, and the empty string
# matches at every position
@test "_bump_version: keeps the line without an old version" {
  run _bump_version "source = https://example.com/demo-1.0.0.tar.gz" "" 1.1.0
  [ "$status" -eq 0 ]
  [ "$output" = "source = https://example.com/demo-1.0.0.tar.gz" ]
}

@test "check_prepared_srcinfo: rejects a line turned into an unknown checksum key" {
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" "$H2"
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 "$H3" "$H4"
  sed -i $'s/^\tlicense = MIT$/\tlicensesums = abc/' "$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "license=('MIT')" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"line 7 changes a value the 'PKGBUILD' holds as text: licensesums = abc, expected license = MIT"* ]]
}

@test "check_prepared_srcinfo: rejects a source change beyond the version" {
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" "$H2"
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 "$H3" "$H4"
  sed -i 's|https://example.com/demo|https://evil.example/demo|' "$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"line 8 is not the AUR source with the new version"* ]]
}

@test "check_prepared_srcinfo: rejects a SKIP where the AUR had a hash" {
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" "$H2"
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 "SKIP" "$H4"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"line 10 is not a checksum matching the AUR copy"* ]]
}

@test "check_prepared_srcinfo: rejects when the files cannot be read" {
  run check_prepared_srcinfo "" "$TEST_TMPDIR/missing-old.SRCINFO" "$TEST_TMPDIR/missing-new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Could not read"* ]]
}

@test "check_prepared_srcinfo: rejects a pkgver other than the expected version" {
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" "$H2"
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.2.0 1 "$H3" "$H4"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' has pkgver = 1.2.0, expected 1.1.0"* ]]
}

@test "check_prepared_srcinfo: rejects a pkgrel other than 1" {
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" "$H2"
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 2 "$H3" "$H4"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' has pkgrel = 2, expected 1"* ]]
}

@test "check_prepared_files: refuses a PKGBUILD of the AUR repo that is a symlink" {
  mkdir "$TEST_TMPDIR/aur" "$TEST_TMPDIR/prepared"
  write_pkgbuild "$TEST_TMPDIR/aur-PKGBUILD" 1.0.0 2 "sha256sums=('$H1' '$H2')"
  ln -s "$TEST_TMPDIR/aur-PKGBUILD" "$TEST_TMPDIR/aur/PKGBUILD"
  write_srcinfo "$TEST_TMPDIR/aur/.SRCINFO" 1.0.0 2 "$H1" "$H2"
  write_pkgbuild "$TEST_TMPDIR/prepared/PKGBUILD" 1.1.0 1 "sha256sums=('$H3' '$H4')"
  write_srcinfo "$TEST_TMPDIR/prepared/.SRCINFO" 1.1.0 1 "$H3" "$H4"
  run check_prepared_files "$TEST_TMPDIR/aur" "$TEST_TMPDIR/prepared" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"PKGBUILD in the AUR repo is missing, a symlink or not a regular file"* ]]
}

# The CI image sets LANG=C.UTF-8, where grep leaves out a line with a byte that is no UTF-8
@test "check_prepared_files: refuses an added line with a byte that is no UTF-8" {
  local p="$TEST_TMPDIR/prepared/PKGBUILD"
  mkdir "$TEST_TMPDIR/aur" "$TEST_TMPDIR/prepared"
  write_pkgbuild "$TEST_TMPDIR/aur/PKGBUILD" 1.0.0 1 "sha256sums=('$H1' '$H2')"
  write_srcinfo "$TEST_TMPDIR/aur/.SRCINFO" 1.0.0 1 "$H1" "$H2"
  write_pkgbuild "$p" 1.1.0 1 "sha256sums=('$H3' '$H4')"
  head -n -1 "$p" >"$p.new"
  printf '  echo added # \xff\n}\n' >>"$p.new"
  mv "$p.new" "$p"
  write_srcinfo "$TEST_TMPDIR/prepared/.SRCINFO" 1.1.0 1 "$H3" "$H4"
  LC_ALL=C.UTF-8 run check_prepared_files "$TEST_TMPDIR/aur" "$TEST_TMPDIR/prepared" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' changes lines outside 'pkgver', 'pkgrel' and checksums"* ]]
}

# Under a UTF-8 locale . in a regex takes no byte that is no UTF-8, so the comment would stay in pkgver
@test "check_handed_aur_files: reads pkgver before a comment with a byte that is no UTF-8" {
  mkdir "$TEST_TMPDIR/aur" "$TEST_TMPDIR/prepared"
  write_pkgbuild "$TEST_TMPDIR/aur/PKGBUILD" 1.0.0 1 "sha256sums=('$H1' '$H2')"
  sed -i "s/^pkgver=1.0.0\$/pkgver=1.0.0 # $(printf '\xff')/" "$TEST_TMPDIR/aur/PKGBUILD"
  write_srcinfo "$TEST_TMPDIR/aur/.SRCINFO" 1.0.0 1 "$H1" "$H2"
  cp "$TEST_TMPDIR/aur/PKGBUILD" "$TEST_TMPDIR/aur/.SRCINFO" "$TEST_TMPDIR/prepared/"
  LC_ALL=C.UTF-8 run check_handed_aur_files "$TEST_TMPDIR/aur" "$TEST_TMPDIR/prepared" 1.0.0
  [ "$status" -eq 0 ]
}

# GNU grep under a UTF-8 locale leaves out the comment, and the check of comments would find none
@test "check_prepared_files: refuses a comment with a byte that is no UTF-8 in a checksum array" {
  local p="$TEST_TMPDIR/prepared/PKGBUILD"
  mkdir "$TEST_TMPDIR/aur" "$TEST_TMPDIR/prepared"
  write_pkgbuild "$TEST_TMPDIR/aur/PKGBUILD" 1.0.0 1 "sha256sums=('$H1' '$H2')"
  write_srcinfo "$TEST_TMPDIR/aur/.SRCINFO" 1.0.0 1 "$H1" "$H2"
  write_pkgbuild "$p" 1.1.0 1 "sha256sums=('$H3' # $(printf '\xff')
            '$H4')"
  write_srcinfo "$TEST_TMPDIR/prepared/.SRCINFO" 1.1.0 1 "$H3" "$H4"
  LC_ALL=C.UTF-8 run check_prepared_files "$TEST_TMPDIR/aur" "$TEST_TMPDIR/prepared" 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' adds comments or empty lines to the checksum arrays:"* ]]
}

@test "pkgbuild_arch_words: refuses a second arch line with a byte that is no UTF-8" {
  printf '%s\n' "pkgname=demo" "arch=('x86_64')" $'arch+=(\'aarch64\') # \xff' >"$TEST_TMPDIR/PKGBUILD"
  LC_ALL=C.UTF-8 run pkgbuild_arch_words "$TEST_TMPDIR/PKGBUILD"
  [ "$status" -eq 1 ]
}

# === values from release asset names ===

# Values of _deb, the part of a liquidsoap asset name past the package
# name: two builds of 2.4.6 and the build of 2.5.0-rc1
V246_2=2.4.6-debian-forky-ocaml5.4.0-2
V246_3=2.4.6-debian-forky-ocaml5.4.0-3
V250=2.5.0-debian-forky-ocaml5.5.1-1

# Helper: PKGBUILD of a package that takes the name of its download from
# _deb, as liquidsoap-bin does
# Usage: write_asset_pkgbuild <path> <pkgver> <_deb> <pkgrel> <sha256sum>
write_asset_pkgbuild() {
  cat >"$1" <<EOF
pkgname=demo
pkgver=$2
_deb=$3
pkgrel=$4
pkgdesc="demo"
arch=('x86_64')
url="https://example.com"
license=('MIT')
_tag="v\${pkgver/rc/-rc}"
source=("https://example.com/download/\${_tag}/demo_\${_deb}_amd64.deb")
sha256sums=('$5')

package() {
  :
}
EOF
}

# Helper: the .SRCINFO makepkg prints for that PKGBUILD
# Usage: write_asset_srcinfo <path> <pkgver> <pkgrel> <_deb> <sha256sum>
write_asset_srcinfo() {
  printf '%s\n' "pkgbase = demo" $'\tpkgver = '"$2" $'\tpkgrel = '"$3" \
    $'\tsource = https://example.com/download/v'"${2/rc/-rc}/demo_$4"'_amd64.deb' \
    $'\tsha256sums = '"$5" "" "pkgname = demo" >"$1"
}

@test "_bumped_line: refuses a prepared line that lacks the new asset value" {
  run _bumped_line "a${V246_2}a" "a" 2.4.6 2.4.6 "" "" drop "$V246_2" "$V246_3"
  [ "$status" -eq 1 ]
}

@test "_bumped_line: keeps percent codes that hold the old asset value" {
  local old='https://example.org/team%2Farm/b2/x'
  run _bumped_line "$old" 'https://example.org/team%2Farm/b3/x' 1.0 1.0 "" "" "" 2 3
  [ "$status" -eq 0 ]
  run _bumped_line "$old" 'https://example.org/team%3Farm/b3/x' 1.0 1.0 "" "" "" 2 3
  [ "$status" -eq 1 ]
  # The value stands in the text of team2 too
  run _bumped_line 'https://example.org/team2/b2/x' 'https://example.org/team2/b3/x' 1.0 1.0 "" "" "" 2 3
  [ "$status" -eq 1 ]
}

@test "check_prepared_pkgbuild: accepts the asset value of the check run" {
  write_asset_pkgbuild "$OLD" 2.4.6 "$V246_3" 1 "$H1"
  write_asset_pkgbuild "$NEW" 2.5.0rc1 "$V250" 1 "$H2"
  run check_prepared_pkgbuild "$OLD" "$NEW" 2.5.0rc1 1 _deb "$V250"
  [ "$status" -eq 0 ]
}

@test "check_prepared_pkgbuild: rejects another asset value" {
  write_asset_pkgbuild "$OLD" 2.4.6 "$V246_3" 1 "$H1"
  write_asset_pkgbuild "$NEW" 2.5.0rc1 "$V250" 1 "$H2"
  run check_prepared_pkgbuild "$OLD" "$NEW" 2.5.0rc1 1 _deb "${V250%-1}-2"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' has _deb=${V250}, expected ${V250%-1}-2"* ]]
}

@test "check_prepared_pkgbuild: rejects a PKGBUILD without the asset line" {
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('$H1' '$H2')"
  write_pkgbuild "$NEW" 1.1.0 1 "sha256sums=('$H3' '$H4')"
  run check_prepared_pkgbuild "$OLD" "$NEW" 1.1.0 1 _deb "$V250"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' needs one _deb= line, it has 0"* ]]
}

@test "check_prepared_pkgbuild: rejects a second asset line" {
  write_asset_pkgbuild "$OLD" 2.4.6 "$V246_3" 1 "$H1"
  write_asset_pkgbuild "$NEW" 2.5.0rc1 "$V250" 1 "$H2"
  sed -i "/^_deb=/a _deb=$V246_3" "$OLD"
  sed -i "/^_deb=/a _deb=$V250" "$NEW"
  run check_prepared_pkgbuild "$OLD" "$NEW" 2.5.0rc1 1 _deb "$V250"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' needs one _deb= line, it has 2"* ]]
}

@test "check_prepared_pkgbuild: counts only a line that starts with the asset_var" {
  write_asset_pkgbuild "$OLD" 2.4.6 "$V246_3" 1 "$H1"
  write_asset_pkgbuild "$NEW" 2.5.0rc1 "$V250" 1 "$H2"
  sed -i 's/^  :$/  local _deb=x/' "$OLD" "$NEW"
  run check_prepared_pkgbuild "$OLD" "$NEW" 2.5.0rc1 1 _deb "$V250"
  [ "$status" -eq 0 ]
}

@test "check_prepared_pkgbuild: accepts the pkgrel it is given" {
  write_asset_pkgbuild "$OLD" 2.4.6 "$V246_2" 1 "$H1"
  write_asset_pkgbuild "$NEW" 2.4.6 "$V246_3" 2 "$H2"
  run check_prepared_pkgbuild "$OLD" "$NEW" 2.4.6 2 _deb "$V246_3"
  [ "$status" -eq 0 ]
}

@test "check_prepared_pkgbuild: rejects a pkgrel other than the one it is given" {
  write_asset_pkgbuild "$OLD" 2.4.6 "$V246_2" 1 "$H1"
  write_asset_pkgbuild "$NEW" 2.4.6 "$V246_3" 1 "$H2"
  run check_prepared_pkgbuild "$OLD" "$NEW" 2.4.6 2 _deb "$V246_3"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' has pkgrel=1, expected 2"* ]]
}

@test "check_prepared_srcinfo: accepts a source with the new asset value" {
  write_asset_srcinfo "$TEST_TMPDIR/old.SRCINFO" 2.4.6 1 "$V246_3" "$H1"
  write_asset_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.5.0 1 "$V250" "$H2"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.5.0 "" "" 1 "$V246_3" "$V250"
  [ "$status" -eq 0 ]
}

# The update keeps %2F, while the character of %32 is the value itself
@test "check_prepared_srcinfo: finds the old asset value in text and in the character of a percent code" {
  local text
  write_asset_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0 1 2 "$H1"
  write_asset_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1 1 3 "$H3"
  run check_prepared_srcinfo "_dir=team%2Farm" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1 "" "" 1 2 3
  [ "$status" -eq 0 ]
  for text in _dir=team2 _dir=team%32 _dir=team%2F2; do
    echo "$text"
    run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1 "" "" 1 2 3
    [ "$status" -eq 1 ]
    [[ "$output" == *"holds the old version in a line the update keeps: $text."* ]]
  done
}

# The % of bash and of sed stands there, so %12 and %b1 are no codes
@test "check_prepared_srcinfo: stops at a line that holds the old asset value after a plain %" {
  local text
  write_asset_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0 1 120-1 "$H1"
  write_asset_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1 1 121-1 "$H3"
  # shellcheck disable=SC2016
  for text in '_dir=${_file%120-1.tar.gz}' '_dir=${_file%b120-1.tar.gz}' "sed -i 's%120-1%x%' build.txt"; do
    echo "$text"
    run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.1 "" "" 1 120-1 121-1
    [ "$status" -eq 1 ]
    [[ "$output" == *"holds the old version in a line the update keeps: $text."* ]]
  done
}

@test "check_prepared_srcinfo: rejects a source with another asset value" {
  write_asset_srcinfo "$TEST_TMPDIR/old.SRCINFO" 2.4.6 1 "$V246_3" "$H1"
  write_asset_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.5.0 1 "${V250%-1}-2" "$H2"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.5.0 "" "" 1 "$V246_3" "$V250"
  [ "$status" -eq 1 ]
  [[ "$output" == *"line 4 is not the AUR source with the new version"* ]]
}

# The tag of 2.5.0rc1 is v2.5.0-rc1, and its asset name holds no rc
@test "check_prepared_srcinfo: accepts the asset value of an rc with pkgver_dash ''" {
  write_asset_srcinfo "$TEST_TMPDIR/old.SRCINFO" 2.4.6 1 "$V246_3" "$H1"
  write_asset_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.5.0rc1 1 "$V250" "$H2"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.5.0rc1 drop "" 1 "$V246_3" "$V250"
  [ "$status" -eq 0 ]
}

@test "check_prepared_srcinfo: accepts an asset value that holds the version with a dash" {
  write_asset_srcinfo "$TEST_TMPDIR/old.SRCINFO" 2.4.6 1 2.4.6-build3 "$H1"
  write_asset_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.5.0rc1 1 2.5.0-rc1-build1 "$H2"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.5.0rc1 drop "" 1 2.4.6-build3 2.5.0-rc1-build1
  [ "$status" -eq 0 ]
}

@test "check_prepared_srcinfo: rejects an asset value the AUR line does not hold" {
  write_asset_srcinfo "$TEST_TMPDIR/old.SRCINFO" 2.4.6 1 2.4.6-build3 "$H1"
  write_asset_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.5.0rc1 1 2.5.0-rc1-build1 "$H2"
  sed -i 's|_amd64.deb$|_amd64.deb/2.5.0-rc1-build1|' "$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.5.0rc1 drop "" 1 2.4.6-build3 2.5.0-rc1-build1
  [ "$status" -eq 1 ]
  [[ "$output" == *"line 4 is not the AUR source with the new version"* ]]
}

@test "check_prepared_srcinfo: accepts another line with the new asset value" {
  write_asset_srcinfo "$TEST_TMPDIR/old.SRCINFO" 2.4.6 1 "$V246_3" "$H1"
  write_asset_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.5.0rc1 1 "$V250" "$H2"
  sed -i $'/^\tsource = /a \tnoextract = demo_'"${V246_3}"'_amd64.deb' "$TEST_TMPDIR/old.SRCINFO"
  sed -i $'/^\tsource = /a \tnoextract = demo_'"${V250}"'_amd64.deb' "$TEST_TMPDIR/new.SRCINFO"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.5.0rc1 drop "" 1 "$V246_3" "$V250"
  [ "$status" -eq 0 ]
}

# Lines with a part the check does not derive stop the update, and the expected line has the new pkgrel
@test "check_prepared_srcinfo: accepts the line it names as the expected one" {
  local text='${pkgver%%.*} ${pkgrel}' key expected
  write_lines() {
    printf 'pkgbase = demo\n\tpkgver = %s\n\tpkgrel = %s\n\t%s\n\tsource = https://e.com/d-%s.tgz\n\tsha256sums = %s\n' \
      "$2" "$3" "$4" "$2" "$5" >"$TEST_TMPDIR/$1.SRCINFO"
    [[ "$4" != source* ]] || printf '\tsha256sums = %s\n' "$5" >>"$TEST_TMPDIR/$1.SRCINFO"
  }
  for key in source provides; do
    echo "$key"
    write_lines old 1.9 3 "$key = https://e.com/1/demo-1.9-3" 11
    write_lines new 2.0 1 "$key = https://e.com/2/demo-2.0-1" 22
    run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0
    [ "$status" -eq 1 ]
    expected=${output#*, expected }
    [ "${expected%%. Lines with*}" = "$key = https://e.com/1/demo-2.0-1" ]
    write_lines new 2.0 1 "$key = https://e.com/1/demo-2.0-1" 22
    run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.0
    [ "$status" -eq 0 ]
  done
}

# The -1 of the signature is text, and the other line expands pkgrel
@test "check_prepared_srcinfo: accepts a skipped source that holds the old pkgrel as text in a rebuild" {
  local text='"demo-bin=${pkgver}-${pkgrel}" "demo.asc::https://e.com/demo_${pkgver}-1.asc"' name rel sum
  while read -r name rel sum; do
    printf 'pkgbase = demo\n\tpkgver = 1.9\n\tpkgrel = %s\n\tprovides = demo-bin=1.9-%s\n\tsource = https://e.com/d-1.9.tgz\n\tsource = demo.asc::https://e.com/demo_1.9-1.asc\n\tsha256sums = %s\n\tsha256sums = SKIP\n' \
      "$rel" "$rel" "$sum" >"$TEST_TMPDIR/$name.SRCINFO"
  done <<<$'old 1 11\nnew 2 22'
  run check_prepared_srcinfo "$text" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.9 "" "" 2
  [ "$status" -eq 0 ]
}

@test "check_prepared_srcinfo: accepts the pkgrel it is given" {
  write_asset_srcinfo "$TEST_TMPDIR/old.SRCINFO" 2.4.6 1 "$V246_2" "$H1"
  write_asset_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.4.6 2 "$V246_3" "$H2"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.4.6 "" "" 2 "$V246_2" "$V246_3"
  [ "$status" -eq 0 ]
}

@test "check_prepared_srcinfo: rejects a pkgrel other than the one it is given" {
  write_asset_srcinfo "$TEST_TMPDIR/old.SRCINFO" 2.4.6 1 "$V246_2" "$H1"
  write_asset_srcinfo "$TEST_TMPDIR/new.SRCINFO" 2.4.6 1 "$V246_3" "$H2"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 2.4.6 "" "" 2 "$V246_2" "$V246_3"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' has pkgrel = 1, expected 2"* ]]
}

@test "check_prepared_srcinfo: rejects a new asset value that reaches no source" {
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 "$H1" "$H2"
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.0.0 2 "$H1" "$H2"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/new.SRCINFO" 1.0.0 "" "" 2 "$V246_2" "$V246_3"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared '.SRCINFO' changes no source URL and no checksum, so the new asset value reaches no source"* ]]
}

@test "check_prepared_srcinfo: accepts the AUR copy with its asset value" {
  write_asset_srcinfo "$TEST_TMPDIR/old.SRCINFO" 2.4.6 2 "$V246_3" "$H1"
  run check_prepared_srcinfo "" "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/old.SRCINFO" 2.4.6 "" "" 2 "$V246_3" "$V246_3"
  [ "$status" -eq 0 ]
}

# Helper: the AUR copy and the prepared update of the package of
# write_asset_pkgbuild, in $TEST_TMPDIR/aur and $TEST_TMPDIR/prepared
# Usage: write_asset_dirs <AUR pkgver> <AUR _deb> <AUR pkgrel> <pkgver> <_deb> <pkgrel>
write_asset_dirs() {
  mkdir -p "$TEST_TMPDIR/aur" "$TEST_TMPDIR/prepared"
  write_asset_pkgbuild "$TEST_TMPDIR/aur/PKGBUILD" "$1" "$2" "$3" "$H1"
  write_asset_srcinfo "$TEST_TMPDIR/aur/.SRCINFO" "$1" "$3" "$2" "$H1"
  write_asset_pkgbuild "$TEST_TMPDIR/prepared/PKGBUILD" "$4" "$5" "$6" "$H2"
  write_asset_srcinfo "$TEST_TMPDIR/prepared/.SRCINFO" "$4" "$6" "$5" "$H2"
}

@test "check_prepared_files: takes the AUR pkgrel plus one for a rebuild" {
  write_asset_dirs 2.4.6 "$V246_2" 1 2.4.6 "$V246_3" 2
  run check_prepared_files "$TEST_TMPDIR/aur" "$TEST_TMPDIR/prepared" 2.4.6 drop "" _deb "$V246_3"
  [ "$status" -eq 0 ]
}

@test "check_prepared_files: takes the AUR pkgrel plus one for a rebuild of a quoted pkgver" {
  write_asset_dirs 2.4.6 "$V246_2" 1 2.4.6 "$V246_3" 2
  sed -i -e 's/^pkgver=.*/pkgver="2.4.6"/' -e "s/^pkgrel=.*/pkgrel='1'/" "$TEST_TMPDIR/aur/PKGBUILD"
  run check_prepared_files "$TEST_TMPDIR/aur" "$TEST_TMPDIR/prepared" 2.4.6 drop "" _deb "$V246_3"
  [ "$status" -eq 0 ]
}

@test "check_prepared_files: rejects a rebuild that keeps pkgrel" {
  write_asset_dirs 2.4.6 "$V246_2" 1 2.4.6 "$V246_3" 1
  run check_prepared_files "$TEST_TMPDIR/aur" "$TEST_TMPDIR/prepared" 2.4.6 drop "" _deb "$V246_3"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' has pkgrel=1, expected 2"* ]]
}

@test "check_prepared_files: rejects a rebuild two pkgrel ahead" {
  write_asset_dirs 2.4.6 "$V246_2" 1 2.4.6 "$V246_3" 3
  run check_prepared_files "$TEST_TMPDIR/aur" "$TEST_TMPDIR/prepared" 2.4.6 drop "" _deb "$V246_3"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' has pkgrel=3, expected 2"* ]]
}

@test "check_prepared_files: keeps the AUR pkgrel when the AUR has the asset value" {
  write_asset_dirs 2.4.6 "$V246_3" 2 2.4.6 "$V246_3" 2
  run check_prepared_files "$TEST_TMPDIR/aur" "$TEST_TMPDIR/prepared" 2.4.6 drop "" _deb "$V246_3"
  [ "$status" -eq 0 ]
}

@test "check_prepared_files: a line that holds the asset value takes the new one" {
  write_asset_dirs 2.4.6 "$V246_2" 1 2.4.6 "$V246_3" 2
  # shellcheck disable=SC2016
  sed -i 's/^license=.*/&\nnoextract=("${_deb}")/' "$TEST_TMPDIR/aur/PKGBUILD" "$TEST_TMPDIR/prepared/PKGBUILD"
  sed -i $'/^\tsource = /i \tnoextract = '"$V246_2" "$TEST_TMPDIR/aur/.SRCINFO"
  sed -i $'/^\tsource = /i \tnoextract = '"$V246_3" "$TEST_TMPDIR/prepared/.SRCINFO"
  run check_prepared_files "$TEST_TMPDIR/aur" "$TEST_TMPDIR/prepared" 2.4.6 drop "" _deb "$V246_3"
  [ "$status" -eq 0 ]
}

@test "check_prepared_files: takes pkgrel 1 for a new version" {
  write_asset_dirs 2.4.6 "$V246_3" 2 2.5.0rc1 "$V250" 3
  run check_prepared_files "$TEST_TMPDIR/aur" "$TEST_TMPDIR/prepared" 2.5.0rc1 drop "" _deb "$V250"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' has pkgrel=3, expected 1"* ]]
}

@test "check_prepared_files: refuses an AUR PKGBUILD without the asset line" {
  write_asset_dirs 2.4.6 "$V246_3" 1 2.5.0rc1 "$V250" 1
  sed -i '/^_deb=/d' "$TEST_TMPDIR/aur/PKGBUILD"
  run check_prepared_files "$TEST_TMPDIR/aur" "$TEST_TMPDIR/prepared" 2.5.0rc1 drop "" _deb "$V250"
  [ "$status" -eq 1 ]
  [[ "$output" == *"AUR 'PKGBUILD' needs one '_deb=' line, it has 0"* ]]
}

@test "check_prepared_files: refuses a quoted asset value in the AUR PKGBUILD" {
  write_asset_dirs 2.4.6 "$V246_3" 1 2.5.0rc1 "$V250" 1
  sed -i "s/^_deb=.*/_deb=\"$V246_3\"/" "$TEST_TMPDIR/aur/PKGBUILD"
  run check_prepared_files "$TEST_TMPDIR/aur" "$TEST_TMPDIR/prepared" 2.5.0rc1 drop "" _deb "$V250"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Asset value rejected"* ]]
}

@test "check_prepared_files: refuses a rebuild of a pkgrel that is no integer" {
  write_asset_dirs 2.4.6 "$V246_2" 1.1 2.4.6 "$V246_3" 2
  run check_prepared_files "$TEST_TMPDIR/aur" "$TEST_TMPDIR/prepared" 2.4.6 drop "" _deb "$V246_3"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Rebuilds need an integer 'pkgrel' of at most 18 digits in the AUR 'PKGBUILD', it has 1.1"* ]]
}

# Helper: the AUR at <old pkgver>, <old _deb> and <old pkgrel> of the package of write_asset_pkgbuild,
# its YAML with asset_var and pkgver_dash: '', new.SRCINFO for makepkg, OLD_SUM and NEW_SUM;
# <moved> gives the AUR a checksum that its download does not match
# Usage: setup_asset_package <old pkgver> <old _deb> <old pkgrel> <pkgver> <_deb> <pkgrel> [moved]
setup_asset_package() {
  create_test_package "demo" "github-tag" "upstream:
  project: owner/repo
  asset_var: _deb
current: '$1'
current_asset: '$2'
pkgver_dash: ''"
  OLD_SUM=$(printf '%ssource of %s\n' "${7:+moved }" "https://example.com/download/v${1/rc/-rc}/demo_${2}_amd64.deb" | sha256sum | cut -d' ' -f1)
  NEW_SUM=$(printf 'source of %s\n' "https://example.com/download/v${4/rc/-rc}/demo_${5}_amd64.deb" | sha256sum | cut -d' ' -f1)
  write_asset_pkgbuild "$OLD" "$1" "$2" "$3" "$OLD_SUM"
  write_asset_srcinfo "$TEST_TMPDIR/old.SRCINFO" "$1" "$3" "$2" "$OLD_SUM"
  write_asset_srcinfo "$TEST_TMPDIR/new.SRCINFO" "$4" "$6" "$5" "$NEW_SUM"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools
  printf '#!/usr/bin/env bash\nsed -i s/%s/%s/ PKGBUILD\n' "$OLD_SUM" "$NEW_SUM" >"$MOCK_DIR/updpkgsums"
}

@test "a package with an asset value goes through prepare, verify and publish" {
  setup_asset_package 2.4.6 "$V246_3" 1 2.5.0rc1 "$V250" 1
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.5.0rc1 --asset "$V250" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qx "_deb=$V250" "$TEST_TMPDIR/out/demo/PKGBUILD"
  mock_downloads
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 2.5.0rc1 "$TEST_TMPDIR/out/demo" --asset "$V250"
  [ "$status" -eq 0 ]
  run publish_pkg demo 2.5.0rc1 "$TEST_TMPDIR/out/demo" --asset "$V250"
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" show HEAD:.SRCINFO)" = "$(cat "$TEST_TMPDIR/new.SRCINFO")" ]
  [ "$(git -C "$AUR_REMOTE" log -1 --format=%s)" = "2.5.0rc1 release from github-tag" ]
  [ "$(yq -r .current "$TEST_TMPDIR/packages/demo.yml")" = "2.5.0rc1" ]
  [ "$(yq -r .current_asset "$TEST_TMPDIR/packages/demo.yml")" = "$V250" ]
}

@test "a rebuild goes through prepare, verify and publish" {
  setup_asset_package 2.4.6 "$V246_2" 1 2.4.6 "$V246_3" 2
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.4.6 --asset "$V246_3" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qx "pkgrel=2" "$TEST_TMPDIR/out/demo/PKGBUILD"
  mock_downloads
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 2.4.6 "$TEST_TMPDIR/out/demo" --asset "$V246_3"
  [ "$status" -eq 0 ]
  run publish_pkg demo 2.4.6 "$TEST_TMPDIR/out/demo" --asset "$V246_3"
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" show HEAD:.SRCINFO)" = "$(cat "$TEST_TMPDIR/new.SRCINFO")" ]
  [ "$(git -C "$AUR_REMOTE" log -1 --format=%s)" = "2.4.6-2 release from github-tag" ]
  [ "$(yq -r .current_asset "$TEST_TMPDIR/packages/demo.yml")" = "$V246_3" ]
}

# An attempt that pushed the rebuild and lost the commit of the YAML leaves the AUR one commit past base
@test "an accepted rebuild that an earlier attempt pushed passes verify and publish again" {
  local c
  c=$(printf 'c%.0s' {1..40})
  setup_asset_package 2.4.6 "$V246_3" 2 2.4.6 "$V246_3" 3 moved
  yq -i ".accept_moved.commit = \"$c\" | .last_updated = \"2020-01-01\"" "$TEST_TMPDIR/packages/demo.yml"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.4.6 --asset "$V246_3" --rebuild --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  mock_downloads
  GIT_COMMITTER_DATE=2026-11-12T23:30:00+00:00 run publish_pkg demo 2.4.6 "$TEST_TMPDIR/out/demo" --asset "$V246_3" \
    --rebuild --source "$c" ""
  [ "$status" -eq 0 ]
  yq -i ".accept_moved.commit = \"$c\" | .last_updated = \"2020-01-01\" | del(.current_source)" "$TEST_TMPDIR/packages/demo.yml"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 2.4.6 "$TEST_TMPDIR/out/demo" --asset "$V246_3" --rebuild
  [ "$status" -eq 0 ]
  run publish_pkg demo 2.4.6 "$TEST_TMPDIR/out/demo" --asset "$V246_3" --rebuild --source "$c" ""
  [ "$status" -eq 4 ]
  [ "$(yq 'has("accept_moved")' "$TEST_TMPDIR/packages/demo.yml")" = false ]
  [ "$(yq -r .current_source.commit "$TEST_TMPDIR/packages/demo.yml")" = "$c" ]
  [ "$(yq -r .last_updated "$TEST_TMPDIR/packages/demo.yml")" = 2026-11-12 ]
}

# accept_moved turns the version the AUR has into a rebuild of the sources that upstream gives
@test "an accepted moved source goes through prepare, verify and publish with --rebuild" {
  setup_asset_package 2.4.6 "$V246_3" 2 2.4.6 "$V246_3" 3 moved
  yq -i ".accept_moved.commit = \"$(printf 'e%.0s' {1..40})\" | .last_updated = \"2020-01-01\"" "$TEST_TMPDIR/packages/demo.yml"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.4.6 --asset "$V246_3" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  rm -rf "$TEST_TMPDIR/out"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.4.6 --asset "$V246_3" --rebuild --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qx "pkgrel=3" "$TEST_TMPDIR/out/demo/PKGBUILD"
  mock_downloads
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 2.4.6 "$TEST_TMPDIR/out/demo" --asset "$V246_3"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The AUR has 2.4.6 with _deb=$V246_3 already, so the prepared files must be those of the AUR"* ]]
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 2.4.6 "$TEST_TMPDIR/out/demo" --asset "$V246_3" --rebuild
  [ "$status" -eq 0 ]
  # Sources that upstream moves once more after the check fail verify. The scripts are links to the project
  rm -f "$TEST_TMPDIR/scripts/check-source.sh"
  printf '#!/usr/bin/env bash\necho "$*" >>%q\nprintf "%%s\\t\\tv2.4.6\\n" "${SOURCE_NOW:?}"\n' "$TEST_TMPDIR/check-source.args" \
    >"$TEST_TMPDIR/scripts/check-source.sh"
  chmod +x "$TEST_TMPDIR/scripts/check-source.sh"
  SOURCE_NOW=$(printf 'c%.0s' {1..40}) run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 2.4.6 "$TEST_TMPDIR/out/demo" \
    --asset "$V246_3" --rebuild --source "$(printf 'c%.0s' {1..40})" ""
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/check-source.args")" = "demo 2.4.6" ]
  SOURCE_NOW=$(printf 'd%.0s' {1..40}) run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 2.4.6 "$TEST_TMPDIR/out/demo" \
    --asset "$V246_3" --rebuild --source "$(printf 'c%.0s' {1..40})" ""
  [ "$status" -eq 1 ]
  run publish_pkg demo 2.4.6 "$TEST_TMPDIR/out/demo" --asset "$V246_3" --rebuild \
    --source "$(printf 'c%.0s' {1..40})" ""
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" log -1 --format=%s)" = "2.4.6-3 release from github-tag" ]
  [ "$(yq -r .current "$TEST_TMPDIR/packages/demo.yml")" = "2.4.6" ]
  [ "$(yq -r .last_updated "$TEST_TMPDIR/packages/demo.yml")" = "$(date -u +%Y-%m-%d)" ]
  [ "$(yq 'has("accept_moved")' "$TEST_TMPDIR/packages/demo.yml")" = false ]
}

# Bash arithmetic takes 1+1 as 2, so the pkgrel of a rebuild would be 3
@test "_rebuild_pkgrel: refuses an AUR pkgrel that bash arithmetic reads" {
  printf '%s\n' 'pkgver=1.0.0' 'pkgrel=1+1' >"$OLD"
  run _rebuild_pkgrel "$OLD" 1.0.0
  [ "$status" -eq 1 ]
}

# Bash arithmetic wraps past 64 bits, so the rebuild would go out below the AUR pkgrel
@test "update-pkg --prepare: refuses a rebuild of a pkgrel past 64 bits" {
  setup_asset_package 2.4.6 "$V246_2" 18446744073709551616 2.4.6 "$V246_3" 1
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.4.6 --asset "$V246_3" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
}

@test "_rebuild_pkgrel: raises a pkgrel of 18 digits and refuses a longer one" {
  printf '%s\n' 'pkgver=1.0.0' 'pkgrel=999999999999999999' >"$OLD"
  run _rebuild_pkgrel "$OLD" 1.0.0
  [ "$status" -eq 0 ]
  [ "$output" = 1000000000000000000 ]
  printf '%s\n' 'pkgver=1.0.0' 'pkgrel=9223372036854775807' >"$OLD"
  run _rebuild_pkgrel "$OLD" 1.0.0
  [ "$status" -eq 1 ]
}

@test "update-pkg --rebuild: takes pkgrel 1 for a version the AUR lacks, and refuses a pkgrel that is no integer" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo"
  write_pkgbuild "$OLD" 1.0.0 2.1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2.1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  mock_source_tools
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0.0 --rebuild --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Rebuilds need an integer 'pkgrel' of at most 18 digits in the AUR 'PKGBUILD', it has 2.1"* ]]
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --rebuild --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qx 'pkgrel=1' "$TEST_TMPDIR/out/demo/PKGBUILD"
}

# A run that pushed the rebuild and lost the commit of the YAML leaves accept_moved for the next run
@test "a rebuild of the sources that the AUR holds pushes nothing and deletes accept_moved" {
  local c
  c=$(printf 'c%.0s' {1..40})
  setup_asset_package 2.4.6 "$V246_3" 3 2.4.6 "$V246_3" 4
  yq -i ".accept_moved.commit = \"$c\"" "$TEST_TMPDIR/packages/demo.yml"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.4.6 --asset "$V246_3" --rebuild --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  cmp "$OLD" "$TEST_TMPDIR/out/demo/PKGBUILD"
  cmp "$TEST_TMPDIR/old.SRCINFO" "$TEST_TMPDIR/out/demo/.SRCINFO"
  mock_downloads
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 2.4.6 "$TEST_TMPDIR/out/demo" --asset "$V246_3" --rebuild --source "$c" ""
  [ "$status" -eq 0 ]
  run publish_pkg demo 2.4.6 "$TEST_TMPDIR/out/demo" --asset "$V246_3" --rebuild --source "$c" ""
  [ "$status" -eq 2 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
  [ "$(yq 'has("accept_moved")' "$TEST_TMPDIR/packages/demo.yml")" = false ]
  [ "$(yq -r .current_source.commit "$TEST_TMPDIR/packages/demo.yml")" = "$c" ]
}

# Fixed tags rebuild for their assets, which the real checksums cover
@test "update-pkg --rebuild: hands a fixed tag over to the AUR files beside a SKIP source when the other checksums stay" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' 'SKIP')"
  sed -i 's|"local.patch"|"demo::git+https://example.com/demo.git#branch=main"|' "$OLD"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  mock_source_tools
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0.0 --rebuild --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  cmp "$OLD" "$TEST_TMPDIR/out/demo/PKGBUILD"
}

@test "update-pkg --rebuild: stops when yq fails on the fixed tag beside a SKIP source" {
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' 'SKIP')"
  sed -i 's|"local.patch"|"demo::git+https://example.com/demo.git#branch=main"|' "$OLD"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  mock_source_tools
  refuse_yq '.upstream.nightly_tag // "nightly"'
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0.0 --rebuild --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [ ! -e "$TEST_TMPDIR/out/demo/PKGBUILD" ]
}

@test "update-pkg --rebuild: hands a fixed tag with SKIP checksums alone over to the AUR files" {
  create_test_package "demo" "github-asset" "upstream:
  project: owner/repo
  tag: models
  assets: [demo.tar.gz]
current: '20261001'"
  write_pkgbuild "$OLD" 20261001 2 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 20261001 2 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  mock_source_tools
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 20261001 --rebuild --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  cmp "$OLD" "$TEST_TMPDIR/out/demo/PKGBUILD"

  # Other strategies push the rebuild
  yq -i '.strategy = "github-release" | del(.upstream.tag) | del(.upstream.assets)' "$TEST_TMPDIR/packages/demo.yml"
  rm -rf "$TEST_TMPDIR/out"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 20261001 --rebuild --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qx 'pkgrel=3' "$TEST_TMPDIR/out/demo/PKGBUILD"
}

# The branch of a git source behind SKIP moves under the checksums of the other sources
@test "update-pkg --rebuild: raises pkgrel beside a SKIP source when the other checksums stay" {
  create_test_package "demo" "github-tag" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' 'SKIP')"
  sed -i 's|"local.patch"|"demo::git+https://example.com/demo.git#branch=main"|' "$OLD"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  mock_source_tools
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0.0 --rebuild --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  grep -qx 'pkgrel=3' "$TEST_TMPDIR/out/demo/PKGBUILD"
}

# Helper: the package of the test above, with an accept_moved of the AUR head of the move
setup_skip_move() {
  create_test_package "demo" "github-tag" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 2 "sha256sums=('$H1' 'SKIP')"
  sed -i 's|"local.patch"|"demo::git+https://example.com/demo.git#branch=main"|' "$OLD"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 2 "$H1" SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  mock_source_tools
  MOVED="$AUR_BASE" yq -i '.accept_moved = {"commit": "'"$(printf 'c%.0s' {1..40})"'", "aur": strenv(MOVED)}' \
    "$TEST_TMPDIR/packages/demo.yml"
}

# Helper: commits the AUR work copy of demo as author $1 with message $2, and pushes it
push_aur_work() {
  local work="$TEST_TMPDIR/aur-work-demo"
  git -C "$work" -c user.name="$1" -c user.email=aurtomator@users.noreply.github.com -c commit.gpgsign=false \
    commit -qam "$2"
  git -C "$work" push -q "$AUR_REMOTE" master
}

# Helper: sets pkgver $1 and pkgrel $2 in the AUR work copy of demo
set_aur_work() {
  local work="$TEST_TMPDIR/aur-work-demo"
  sed -i "s/^pkgver=.*/pkgver=$1/; s/^pkgrel=.*/pkgrel=$2/" "$work/PKGBUILD"
  sed -i "s/^\tpkgver = .*/\tpkgver = $1/; s/^\tpkgrel = .*/\tpkgrel = $2/" "$work/.SRCINFO"
}

# Helper: setup_skip_move and a pushed rebuild of that move whose YAML commit was lost; with an author, that
# author pushes the rebuild
setup_skip_rebuild() {
  setup_skip_move
  set_aur_work 1.0.0 3
  push_aur_work "${1:-aurtomator}" "1.0.0-3 release from github-tag"
}

# Helper: prepares the rebuild of 1.0.0 on the AUR head, with the .SRCINFO of the head at the next pkgrel, and
# publishes it with the options $@
publish_skip_rebuild() {
  local rel
  rel=$(($(git -C "$AUR_REMOTE" show HEAD:PKGBUILD | sed -n 's/^pkgrel=//p') + 1))
  git -C "$AUR_REMOTE" show HEAD:.SRCINFO | sed "s/^\tpkgrel = .*/\tpkgrel = $rel/" >"$TEST_TMPDIR/rebuild.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/rebuild.SRCINFO"
  "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0.0 --rebuild --prepare "$TEST_TMPDIR/out" >/dev/null 2>&1
  grep -qx "pkgrel=$rel" "$TEST_TMPDIR/out/demo/PKGBUILD"
  git -C "$AUR_REMOTE" rev-parse HEAD >"$TEST_TMPDIR/head.before"
  run publish_pkg demo 1.0.0 "$TEST_TMPDIR/out/demo" "$@"
}

# SKIP sources keep their checksums in a rebuild, so the files cannot tell a pushed rebuild
@test "publish-pkg --rebuild: pushes nothing on the own rebuild on top of the AUR head of the accepted move" {
  local c
  c=$(printf 'c%.0s' {1..40})
  setup_skip_rebuild
  publish_skip_rebuild --rebuild --source "$c" ""
  [ "$status" -eq 4 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$(cat "$TEST_TMPDIR/head.before")" ]
  [ "$(yq 'has("accept_moved")' "$TEST_TMPDIR/packages/demo.yml")" = false ]
  [ "$(yq -r .current_source.commit "$TEST_TMPDIR/packages/demo.yml")" = "$c" ]
}

# The cooldown of the next version counts from the day of the rebuild
@test "publish-pkg --rebuild: writes the day of the own rebuild to last_updated" {
  GIT_COMMITTER_DATE=2026-12-10T06:30:00+03:00 setup_skip_rebuild
  yq -i '.last_updated = "2001-01-01"' "$TEST_TMPDIR/packages/demo.yml"
  publish_skip_rebuild --rebuild
  [ "$status" -eq 4 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .last_updated)" = 2026-12-10 ]
}

@test "publish-pkg --rebuild: lists the commits of others under the own rebuild whose YAML commit was lost" {
  local work="$TEST_TMPDIR/aur-work-demo" other
  setup_skip_move
  git -C "$work" -c user.name=aurtomator -c user.email=aurtomator@users.noreply.github.com -c commit.gpgsign=false \
    commit -q --allow-empty -m "1.0.0-2 release from github-tag"
  git -C "$work" -c user.name="Jane Doe" -c user.email=jane@example.invalid -c commit.gpgsign=false \
    commit -q --allow-empty -m "Fix the desktop file"
  git -C "$work" push -q "$AUR_REMOTE" master
  other=$(git -C "$work" rev-parse HEAD)
  MOVED="$other" yq -i '.accept_moved.aur = strenv(MOVED)' "$TEST_TMPDIR/packages/demo.yml"
  set_aur_work 1.0.0 3
  GIT_COMMITTER_DATE=2026-12-10T12:00:00+00:00 push_aur_work aurtomator "1.0.0-3 release from github-tag"
  publish_skip_rebuild --rebuild
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$(cat "$TEST_TMPDIR/head.before")" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" 'has("accept_moved")')" = false ]
  [ "$(cat "$TEST_TMPDIR/out/demo/others")" = "1.0.0-3"$'\t'"$other"$'\tJane Doe\tunsigned\tFix the desktop file' ]
  [ "$(cat "$TEST_TMPDIR/out/demo/synced")" = 2026-12-10T12:00:00Z ]
  [ "$status" -eq 4 ]
}

@test "publish-pkg --rebuild: failed writes on the own rebuild leave the YAML unchanged" {
  local c yml="$TEST_TMPDIR/packages/demo.yml"
  c=$(printf 'c%.0s' {1..40})
  setup_skip_rebuild
  cp "$yml" "$TEST_TMPDIR/yml.before"
  # current_source takes the sources first, then the removal of accept_moved fails
  refuse_yq 'del(.accept_moved)'
  publish_skip_rebuild --rebuild --source "$c" ""
  [ "$status" -eq 1 ]
  cmp "$yml" "$TEST_TMPDIR/yml.before"
  [ "$(ls -A "$TEST_TMPDIR/packages")" = demo.yml ]
}

# The job of the push sets the author of the runs from AUR_GIT_NAME
@test "publish-pkg --rebuild: takes the rebuild of the author that GIT_AUTHOR_NAME names" {
  setup_skip_rebuild "Jane Doe"
  GIT_AUTHOR_NAME="Jane Doe" publish_skip_rebuild --rebuild
  [ "$status" -eq 4 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$(cat "$TEST_TMPDIR/head.before")" ]
}

@test "publish-pkg --rebuild: pushes the rebuild again for a move seen at the own rebuild" {
  setup_skip_rebuild
  MOVED=$(git -C "$AUR_REMOTE" rev-parse HEAD) yq -i '.accept_moved.aur = strenv(MOVED)' "$TEST_TMPDIR/packages/demo.yml"
  publish_skip_rebuild --rebuild
  [ "$status" -eq 0 ]
  grep -qx 'pkgrel=4' < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
}

@test "publish-pkg --rebuild: pushes nothing on the own rebuild when yq fails on accept_moved" {
  setup_skip_rebuild
  refuse_yq '.accept_moved.aur // ""'
  publish_skip_rebuild --rebuild
  [ "$status" -eq 1 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$(cat "$TEST_TMPDIR/head.before")" ]
}

@test "publish-pkg --rebuild: pushes the rebuild on top of a rebuild of another author" {
  setup_skip_rebuild "Jane Doe"
  publish_skip_rebuild --rebuild
  [ "$status" -eq 0 ]
  grep -qx 'pkgrel=4' < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
}

@test "publish-pkg --rebuild: pushes the rebuild on top of an own commit that keeps pkgrel" {
  setup_skip_move
  sed -i 's/^pkgdesc=.*/pkgdesc="demo tool"/' "$TEST_TMPDIR/aur-work-demo/PKGBUILD"
  push_aur_work aurtomator "Describe the tool"
  publish_skip_rebuild --rebuild
  [ "$status" -eq 0 ]
  grep -qx 'pkgrel=3' < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
}

@test "publish-pkg --rebuild: pushes the rebuild on top of an own push of the version" {
  setup_skip_move
  set_aur_work 0.9.0 2
  push_aur_work "Jane Doe" "0.9.0-2"
  MOVED=$(git -C "$AUR_REMOTE" rev-parse HEAD) yq -i '.accept_moved.aur = strenv(MOVED)' "$TEST_TMPDIR/packages/demo.yml"
  set_aur_work 1.0.0 3
  push_aur_work aurtomator "1.0.0-3 release from github-tag"
  publish_skip_rebuild --rebuild
  [ "$status" -eq 0 ]
  grep -qx 'pkgrel=4' < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
}

@test "publish-pkg --rebuild: takes no own rebuild without the arches of the update" {
  setup_skip_rebuild
  publish_skip_rebuild --rebuild --dry-run
  [ "$status" -eq 2 ]
  [ "$(yq 'has("accept_moved")' "$TEST_TMPDIR/packages/demo.yml")" = true ]
  sed -i "s/^arch=.*/arch=('x86_64' 'aarch64')/" "$TEST_TMPDIR/out/demo/PKGBUILD"
  run publish_pkg demo 1.0.0 "$TEST_TMPDIR/out/demo" --rebuild --dry-run
  [ "$status" -ne 2 ]
}

# Updates of the asset value raise pkgrel at the same version, as rebuilds do
@test "publish-pkg: pushes an update of the asset value on top of an own commit that raised pkgrel" {
  setup_asset_package 2.4.6 "$V246_2" 2 2.4.6 "$V246_3" 3
  set_aur_work 2.4.6 1
  push_aur_work "Jane Doe" "2.4.6-1"
  MOVED=$(git -C "$AUR_REMOTE" rev-parse HEAD) yq -i '.accept_moved.aur = strenv(MOVED)' "$TEST_TMPDIR/packages/demo.yml"
  set_aur_work 2.4.6 2
  push_aur_work aurtomator "2.4.6-2 release from github-tag"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.4.6 --asset "$V246_3" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  run publish_pkg demo 2.4.6 "$TEST_TMPDIR/out/demo" --asset "$V246_3"
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" log -1 --format=%s)" = "2.4.6-3 release from github-tag" ]
}

@test "publish-pkg --rebuild: takes no own rebuild whose checksums differ from the prepared ones" {
  local moved
  moved=$(printf 'f%.0s' {1..64})
  setup_skip_rebuild
  git -C "$AUR_REMOTE" show HEAD:.SRCINFO | sed $'s/^\tpkgrel = .*/\tpkgrel = 4/' >"$TEST_TMPDIR/rebuild.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/rebuild.SRCINFO"
  "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0.0 --rebuild --prepare "$TEST_TMPDIR/out" >/dev/null 2>&1
  sed -i "s/$H1/$moved/" "$TEST_TMPDIR/out/demo/PKGBUILD" "$TEST_TMPDIR/out/demo/.SRCINFO"
  run publish_pkg demo 1.0.0 "$TEST_TMPDIR/out/demo" --rebuild --dry-run
  [ "$status" -eq 0 ]
  [ "$(yq 'has("accept_moved")' "$TEST_TMPDIR/packages/demo.yml")" = true ]
}

@test "publish-pkg --rebuild: takes no own rebuild whose .SRCINFO lacks pkgver" {
  setup_skip_move
  set_aur_work 1.0.0 3
  sed -i '/^\tpkgver = /d' "$TEST_TMPDIR/aur-work-demo/.SRCINFO"
  push_aur_work aurtomator "1.0.0-3 release from github-tag"
  publish_skip_rebuild --rebuild --dry-run
  [ "$status" -ne 2 ]
}

@test "update-pkg: pushes a rebuild with the next pkgrel" {
  setup_asset_package 2.4.6 "$V246_2" 3 2.4.6 "$V246_3" 4
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.4.6 --asset "$V246_3"
  [ "$status" -eq 0 ]
  grep -qx "pkgrel=4" < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  [ "$(git -C "$AUR_REMOTE" log -1 --format=%s)" = "2.4.6-4 release from github-tag" ]
  [ "$(yq -r .current_asset "$TEST_TMPDIR/packages/demo.yml")" = "$V246_3" ]
}

# The record of the sources and the accept of a moved source belong to the version before the push
@test "update-pkg: deletes current_source and accept_moved with the push" {
  setup_asset_package 2.4.6 "$V246_3" 1 2.5.0rc1 "$V250" 1
  yq -i ".current_source.commit = \"$(printf 'c%.0s' {1..40})\" | .accept_moved.commit = \"$(printf 'e%.0s' {1..40})\"" \
    "$TEST_TMPDIR/packages/demo.yml"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.5.0rc1 --asset "$V250"
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" log -1 --format=%s)" = "2.5.0rc1 release from github-tag" ]
  [ "$(yq 'has("current_source") or has("accept_moved")' "$TEST_TMPDIR/packages/demo.yml")" = false ]
}

@test "update-pkg: failed writes after the push leave the YAML unchanged" {
  local yml="$TEST_TMPDIR/packages/demo.yml"
  setup_asset_package 2.4.6 "$V246_3" 1 2.5.0rc1 "$V250" 1
  yq -i ".current_source.commit = \"$(printf 'c%.0s' {1..40})\" | .accept_moved.commit = \"$(printf 'e%.0s' {1..40})\"" "$yml"
  cp "$yml" "$TEST_TMPDIR/yml.before"
  refuse_yq '.last_updated = '
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.5.0rc1 --asset "$V250"
  [ "$status" -eq 1 ]
  [ "$(git -C "$AUR_REMOTE" log -1 --format=%s)" = "2.5.0rc1 release from github-tag" ]
  cmp "$yml" "$TEST_TMPDIR/yml.before"
  [ "$(ls -A "$TEST_TMPDIR/packages")" = demo.yml ]
}

@test "update-pkg: failed writes of a sync with the AUR version leave the YAML unchanged" {
  local yml="$TEST_TMPDIR/packages/demo.yml"
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '0.9.0'
last_updated: '2020-01-01'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools
  cp "$yml" "$TEST_TMPDIR/yml.before"
  refuse_yq '.current = '
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.0.0
  [ "$status" -eq 1 ]
  cmp "$yml" "$TEST_TMPDIR/yml.before"
  [ "$(ls -A "$TEST_TMPDIR/packages")" = demo.yml ]
}

@test "update-pkg: writes current_asset when the AUR already has the asset value" {
  setup_asset_package 2.4.6 "$V246_3" 2 2.4.6 "$V246_3" 2
  yq -i ".current_asset = \"$V246_2\"" "$TEST_TMPDIR/packages/demo.yml"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.4.6 --asset "$V246_3"
  [ "$status" -eq 2 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
  [ "$(yq -r .current_asset "$TEST_TMPDIR/packages/demo.yml")" = "$V246_3" ]
}

@test "update-pkg --prepare: hands over the AUR files when the AUR has the asset value" {
  setup_asset_package 2.4.6 "$V246_3" 2 2.4.6 "$V246_3" 2
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.4.6 --asset "$V246_3" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  cmp "$OLD" "$TEST_TMPDIR/out/demo/PKGBUILD"
}

@test "update-pkg: a package with asset_var needs --asset" {
  setup_asset_package 2.4.6 "$V246_3" 1 2.5.0rc1 "$V250" 1
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.5.0rc1
  [ "$status" -eq 1 ]
  [[ "$output" == *"'upstream.asset_var' is set, so '--asset' is needed"* ]]
}

@test "update-pkg: --asset needs upstream.asset_var" {
  create_test_package "demo" "github-release" "upstream:
  project: owner/repo"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --asset "$V250"
  [ "$status" -eq 1 ]
  [[ "$output" == *"'--asset' needs 'upstream.asset_var'"* ]]
}

@test "update-pkg: --asset needs a value" {
  create_test_package "demo" "github-release" "upstream:
  project: owner/repo"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --asset
  [ "$status" -eq 1 ]
  [[ "$output" == *"'--asset' needs a value"* ]]
}

# bash expands a tilde at the start of an assignment: _deb=~root gives the
# home directory of root
@test "update-pkg: refuses an asset value that starts with a tilde" {
  setup_asset_package 2.4.6 "$V246_3" 1 2.5.0rc1 "$V250" 1
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.5.0rc1 --asset '~root'
  [ "$status" -eq 1 ]
  [[ "$output" == *"Asset value rejected"* ]]
  [ ! -e "$TEST_TMPDIR/clone-urls" ]
}

# sed and awk read the name as part of a pattern
@test "update-pkg: refuses an asset_var that is no name starting with _" {
  local var
  for var in '_deb;x' 'x;_deb'; do
    create_test_package "demo" "github-tag" "upstream:
  project: owner/repo
  asset_var: '$var'"
    run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --asset "$V250"
    [ "$status" -eq 1 ]
    [[ "$output" == *"'upstream.asset_var' must be a name that starts with _: '$var'"* ]]
  done
}

# sed takes a slash in the value for the end of its replacement
@test "update-pkg: refuses an asset value with a slash" {
  setup_asset_package 2.4.6 "$V246_3" 1 2.5.0rc1 "$V250" 1
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.5.0rc1 --asset "2.5.0/x"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Asset value rejected"* ]]
}

@test "publish-pkg: refuses another asset value than the one of the check run" {
  setup_asset_package 2.4.6 "$V246_3" 1 2.5.0rc1 "$V250" 1
  "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.5.0rc1 --asset "$V250" --prepare "$TEST_TMPDIR/out"
  run publish_pkg demo 2.5.0rc1 "$TEST_TMPDIR/out/demo" --asset "${V250%-1}-2"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' has _deb=${V250}, expected ${V250%-1}-2"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "publish-pkg: writes current_asset when the AUR already has the update" {
  setup_asset_package 2.4.6 "$V246_3" 2 2.4.6 "$V246_3" 2
  yq -i ".current_asset = \"$V246_2\"" "$TEST_TMPDIR/packages/demo.yml"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.4.6 --asset "$V246_3" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 2 ]
  run publish_pkg demo 2.4.6 "$TEST_TMPDIR/out/demo" --asset "$V246_3"
  [ "$status" -eq 2 ]
  [ "$(yq -r .current_asset "$TEST_TMPDIR/packages/demo.yml")" = "$V246_3" ]
}

@test "publish-pkg: refuses the files of the AUR for a rebuild" {
  setup_asset_package 2.4.6 "$V246_2" 1 2.4.6 "$V246_3" 2
  PREPARED="$TEST_TMPDIR/out/demo"
  mkdir -p "$PREPARED"
  cp "$OLD" "$PREPARED/PKGBUILD"
  cp "$TEST_TMPDIR/old.SRCINFO" "$PREPARED/.SRCINFO"
  echo "$AUR_BASE" >"$PREPARED/base"
  run publish_pkg demo 2.4.6 "$PREPARED" --asset "$V246_3"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The prepared files are those of the AUR, which has 2.4.6 with _deb=$V246_2, not 2.4.6 with _deb=$V246_3"* ]]
  [ "$(yq -r .current_asset "$TEST_TMPDIR/packages/demo.yml")" = "$V246_2" ]
}

@test "publish-pkg: a package with asset_var needs --asset" {
  setup_asset_package 2.4.6 "$V246_3" 1 2.5.0rc1 "$V250" 1
  "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.5.0rc1 --asset "$V250" --prepare "$TEST_TMPDIR/out"
  run publish_pkg demo 2.5.0rc1 "$TEST_TMPDIR/out/demo"
  [ "$status" -eq 1 ]
  [[ "$output" == *"'upstream.asset_var' is set, so '--asset' is needed"* ]]
}

@test "publish-pkg: --asset needs a value" {
  setup_publish
  run publish_pkg demo 1.1.0 "$PREPARED" --asset
  [ "$status" -eq 1 ]
  [[ "$output" == *"'--asset' needs a value"* ]]
}

@test "publish-pkg: refuses an unknown option" {
  setup_publish
  run publish_pkg demo 1.1.0 "$PREPARED" --force
  [ "$status" -eq 1 ]
  [[ "$output" == *"Unknown option: --force"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

# Helper: pkg with asset_regex at <current>, the status of the check run
# for it and the asset value that run recorded, if any
# Usage: checked_asset_package <current> <status> [asset value]
checked_asset_package() {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
  asset_regex: '^pkg_(.+)\\.tar\\.gz\$'
  asset_var: _pkg
current: '$1'
current_asset: '$1-a'"
  checked_status pkg "$2"
  if [[ -n "${3:-}" ]]; then
    printf 'pkg\t%s\nother\t9.9-z\n' "$3" >"$TEST_TMPDIR/.status/_assets"
  fi
}

@test "check-all --prepare: keeps an asset package up to date without a value" {
  checked_asset_package 1.0.0 up_to_date
  stub_script update-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "up_to_date" ]
}

@test "check-all --prepare: passes the asset value of the check run" {
  checked_asset_package 1.0.0 "new_version: 2.0.0" 2.0.0-a
  stub_script update-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/update-pkg.sh.args")" = "pkg 2.0.0 --asset 2.0.0-a --prepare $TEST_TMPDIR/out/prepared" ]
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "new_version: 2.0.0" ]
}

@test "check-all --prepare: prepares a rebuild" {
  checked_asset_package 1.0.0 "new_build: 1.0.0" 1.0.0-b
  stub_script update-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/update-pkg.sh.args")" = "pkg 1.0.0 --asset 1.0.0-b --prepare $TEST_TMPDIR/out/prepared" ]
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "new_build: 1.0.0" ]
}

@test "check-all --prepare: prepares nothing while the asset is pending" {
  checked_asset_package 1.0.0 "pending: 2.0.0"
  stub_script update-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/update-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "pending: 2.0.0" ]
  [ "$(failed_statuses "$TEST_TMPDIR/out/status")" = "0" ]
}

@test "check-all --prepare: fails a package without an asset value from the check run" {
  checked_asset_package 1.0.0 "new_version: 2.0.0"
  stub_script update-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/update-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "check_failed: no asset value from the check run" ]
}

@test "check-all --publish: publishes with the asset value of the check run" {
  checked_asset_package 1.0.0 "new_version: 2.0.0" 2.0.0-a
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/publish-pkg.sh.args")" = "pkg 2.0.0 $TEST_TMPDIR/out/prepared/pkg --asset 2.0.0-a" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "updated: 2.0.0" ]
}

@test "check-all --publish: publishes a rebuild" {
  checked_asset_package 1.0.0 "new_build: 1.0.0" 1.0.0-b
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/publish-pkg.sh.args")" = "pkg 1.0.0 $TEST_TMPDIR/out/prepared/pkg --asset 1.0.0-b" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "rebuilt: 1.0.0" ]
}

@test "check-all --publish: keeps a pending asset and publishes nothing" {
  checked_asset_package 1.0.0 "pending: 2.0.0"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "pending: 2.0.0" ]
  [ "$(failed_statuses "$TEST_TMPDIR/.status")" = "0" ]
}

@test "check-all --publish: refuses an asset value of the check run that a PKGBUILD must not hold" {
  checked_asset_package 1.0.0 "new_version: 2.0.0" '~root'
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "check_failed: no asset value from the check run" ]
}

# === check-all.sh: arches out after the check run ===

# Helper: pkg at <current> with aarch64 out, the status of the check run
# for it and the line the check run recorded in _arches, if any
# Usage: checked_arch_package <current> <status> [record line]
checked_arch_package() {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '$1'
arch_out:
  aarch64: '$(printf 'a%.0s' {1..40})'"
  checked_status pkg "$2"
  if [[ -n "${3:-}" ]]; then
    printf '%s\nother\t9.9\taarch64\t\n' "$3" >"$TEST_TMPDIR/.status/_arches"
  fi
}

@test "check-all --prepare: carries the arch record of the check run" {
  checked_arch_package 1.0.0 "new_version: 2.0.0" $'pkg\t2.0.0\taarch64\t2026-11-10T09:00:00Z'
  stub_script update-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/update-pkg.sh.args")" = "pkg 2.0.0 --arch-out aarch64 --prepare $TEST_TMPDIR/out/prepared" ]
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "new_version: 2.0.0" ]
  [ "$(cat "$TEST_TMPDIR/out/status/_arches")" = $'pkg\t2.0.0\taarch64\t2026-11-10T09:00:00Z' ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/pkg.yml" 'has("arch_wait")')" = false ]
}

@test "check-all --prepare: passes no --arch-out without a line of the package in _arches" {
  checked_arch_package 1.0.0 "new_version: 2.0.0"
  stub_script update-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/update-pkg.sh.args")" = "pkg 2.0.0 --prepare $TEST_TMPDIR/out/prepared" ]
}

@test "check-all --prepare and --publish: fail a package whose arch record awk cannot read" {
  local real mode file
  real=$(command -v awk)
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script update-pkg.sh 0
  stub_script publish-pkg.sh 0
  # The awk of the record prints a whole line of the package and reads no file
  printf '%s\n' '#!/usr/bin/env bash' '[[ "$*" != *"p=pkg "*"{ l = \$0 } END { print l }" ]] || exit 2' "exec $real \"\$@\"" >"$MOCK_DIR/awk"
  chmod +x "$MOCK_DIR/awk"
  for mode in prepare publish; do
    checked_arch_package 1.0.0 "new_version: 2.0.0" $'pkg\t2.0.0\taarch64\t'
    file="$TEST_TMPDIR/.status/pkg"
    [[ "$mode" == publish ]] || file="$TEST_TMPDIR/out/status/pkg"
    run "$TEST_TMPDIR/scripts/check-all.sh" "--$mode" "$TEST_TMPDIR/out"
    [ "$status" -eq 0 ]
    [ "$(cat "$file")" = "check_failed: awk cannot read the arch record of the check run" ]
  done
  [ ! -e "$TEST_TMPDIR/update-pkg.sh.args" ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
}

@test "check-all --prepare: prepares nothing while an arch is pending" {
  checked_arch_package 1.0.0 "pending: 2.0.0" $'pkg\t2.0.0\t\t2026-11-11T10:00:00Z'
  stub_script update-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/update-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "pending: 2.0.0" ]
  [ "$(cat "$TEST_TMPDIR/out/status/_arches")" = $'pkg\t2.0.0\t\t2026-11-11T10:00:00Z' ]
}

@test "check-all --prepare: fails an arch record of another form" {
  local line
  stub_script update-pkg.sh 0
  for line in $'pkg\t2.0.0\taarch64' $'pkg\t1.0.0\taarch64\t' $'pkg\t2.0.0\tAArch64\t' $'pkg\t2.0.0\taarch64\tsoon' \
    $'pkg\t2.0.0\tx86_64\t' $'pkg\t2.0.0\taarch64 x86_64\t' $'pkg\t2.0.0\taarch64\t2099-01-01T00:00:00Z'; do
    checked_arch_package 1.0.0 "new_version: 2.0.0" "$line"
    run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
    [ "$status" -eq 0 ]
    [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "check_failed: invalid arch record from the check run" ] || {
      echo "taken: ${line@Q}"
      return 1
    }
  done
  [ ! -e "$TEST_TMPDIR/update-pkg.sh.args" ]
}

@test "check-all --prepare: prepares an arch that comes back at the version the AUR has, in a cooldown too" {
  checked_arch_package 1.0.0 "arch_back: 1.0.0 aarch64" $'pkg\t1.0.0\t\t'
  yq -i ".last_updated = \"$(date -u +%F)\" | .cooldown_days = 7" "$TEST_TMPDIR/packages/pkg.yml"
  stub_script update-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/update-pkg.sh.args")" = "pkg 1.0.0 --arch-out  --prepare $TEST_TMPDIR/out/prepared" ]
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "arch_back: 1.0.0 aarch64" ]
}

@test "check-all --verify: verifies an arch that comes back at the version of the check run" {
  setup_check_verify
  checked_status pkg "arch_back: 1.0.0 aarch64"
  stub_script verify-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/verify-pkg.sh.args")" = "pkg 1.0.0 $TEST_TMPDIR/out/prepared/pkg" ]
}

@test "check-all --publish: publishes an arch that comes back as arch_added" {
  checked_arch_package 1.0.0 "arch_back: 1.0.0 aarch64" $'pkg\t1.0.0\t\t'
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/publish-pkg.sh.args")" = "pkg 1.0.0 $TEST_TMPDIR/out/prepared/pkg --arch-out " ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "arch_added: 1.0.0 aarch64" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/pkg.yml" 'has("arch_wait")')" = false ]
}

@test "check-all --verify: passes the arches out of the check run" {
  setup_check_verify
  printf 'pkg\t2.0.0\taarch64\t2026-11-10T09:00:00Z\n' >"$TEST_TMPDIR/.status/_arches"
  stub_script verify-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/verify-pkg.sh.args")" = "pkg 2.0.0 $TEST_TMPDIR/out/prepared/pkg --arch-out aarch64" ]
  [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "new_version: 2.0.0" ]
}

@test "check-all --verify: fails an arch record of another form" {
  local line
  stub_script verify-pkg.sh 0
  for line in $'pkg\t2.0.0\taarch64' $'pkg\t1.0.0\taarch64\t' $'pkg\t2.0.0\tAArch64\t' $'pkg\t2.0.0\taarch64\tsoon' \
    $'pkg\t2.0.0\tx86_64\t' $'pkg\t2.0.0\taarch64\t2099-01-01T00:00:00Z' \
    $'pkg\t2.0.0\taarch64\t2026-11-10T09:00:00Z\t'"$(printf 'c%.0s' {1..41})"; do
    setup_check_verify
    printf '%s\n' "$line" >"$TEST_TMPDIR/.status/_arches"
    run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
    [ "$status" -eq 0 ]
    [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "update_failed: invalid arch record from the check run" ] || {
      echo "taken: ${line@Q}"
      return 1
    }
  done
  [ ! -e "$TEST_TMPDIR/verify-pkg.sh.args" ]
}

@test "check-all --publish: writes arch_wait for a package that waits for an arch" {
  checked_arch_package 1.0.0 "pending: 2.0.0" $'pkg\t2.0.0\t\t2026-11-11T10:00:00Z'
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "pending: 2.0.0" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/pkg.yml" '.arch_wait.version + " " + .arch_wait.since')" = "2.0.0 2026-11-11T10:00:00Z" ]
}

@test "check-all --publish: fails when awk fails on the arch record of a wait" {
  checked_arch_package 1.0.0 "pending: 2.0.0" $'pkg\t2.0.0\t\t2026-11-11T10:00:00Z'
  stub_script publish-pkg.sh 0
  printf '#!/usr/bin/env bash\n[[ "$*" != *%q* ]] || exit 2\nexec /usr/bin/awk "$@"\n' 'END { print l }' >"$MOCK_DIR/awk"
  chmod +x "$MOCK_DIR/awk"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -ne 0 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/pkg.yml" 'has("arch_wait")')" = false ]
}

@test "check-all --publish: writes the arches and the AUR commit of a wait to arch_wait" {
  local commit
  commit=$(printf 'c%.0s' {1..40})
  checked_arch_package 1.0.0 "pending: 2.0.0" $'pkg\t2.0.0\taarch64 riscv64\t2026-11-11T10:00:00Z\t'"$commit"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/pkg.yml" '[.arch_wait.version, .arch_wait.since, .arch_wait.commit, .arch_wait.arches] | join("|")')" = "2.0.0|2026-11-11T10:00:00Z|$commit|aarch64 riscv64" ]
}

@test "check-all --publish: writes no arch_wait that starts after now" {
  checked_arch_package 1.0.0 "pending: 2.0.0" $'pkg\t2.0.0\t\t2099-01-01T00:00:00Z'
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/pkg.yml" '.arch_wait // "none"')" = none ]
}

@test "check-all --publish: keeps an arch_wait that holds the version and its start" {
  checked_arch_package 1.0.0 "pending: 2.0.0" $'pkg\t2.0.0\t\t2026-11-10T09:00:00Z'
  yq -i '.arch_wait = {"version": "2.0.0", "since": "2026-11-10T09:00:00Z"}' "$TEST_TMPDIR/packages/pkg.yml"
  cp "$TEST_TMPDIR/packages/pkg.yml" "$TEST_TMPDIR/pkg.yml.before"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  cmp "$TEST_TMPDIR/pkg.yml.before" "$TEST_TMPDIR/packages/pkg.yml"
}

# Version syncs after a lost YAML commit take the arches out of arch_wait alone
@test "check-all --publish: adds the arches of a later run of the wait and keeps its commit" {
  local first second yml="$TEST_TMPDIR/packages/pkg.yml"
  first=$(printf 'a%.0s' {1..40})
  second=$(printf 'b%.0s' {1..40})
  checked_arch_package 1.0.0 "pending: 2.0.0" $'pkg\t2.0.0\taarch64 riscv64\t2026-11-10T09:00:00Z\t'"$second"
  F="$first" yq -i '.arch_wait = {"version": "2.0.0", "since": "2026-11-10T09:00:00Z", "commit": strenv(F), "arches": "aarch64"}' "$yml"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(pkg_get "$yml" '[.arch_wait.version, .arch_wait.since, .arch_wait.commit, .arch_wait.arches] | join("|")')" = "2.0.0|2026-11-10T09:00:00Z|$first|aarch64 riscv64" ]

  # The wait of another start is a new one
  rm -rf "$TEST_TMPDIR/out"
  checked_arch_package 1.0.0 "pending: 2.0.0" $'pkg\t2.0.0\triscv64\t2026-11-11T09:00:00Z\t'"$second"
  F="$first" yq -i '.arch_wait = {"version": "2.0.0", "since": "2026-11-10T09:00:00Z", "commit": strenv(F), "arches": "aarch64"}' "$yml"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(pkg_get "$yml" '[.arch_wait.version, .arch_wait.since, .arch_wait.commit, .arch_wait.arches] | join("|")')" = "2.0.0|2026-11-11T09:00:00Z|$second|riscv64" ]
}

@test "check-all --publish: writes arch_wait for an update without an arch that it could not push" {
  checked_arch_package 1.0.0 "new_version: 2.0.0" $'pkg\t2.0.0\taarch64\t2026-11-10T09:00:00Z'
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script publish-pkg.sh 1 "push failed"
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "update_failed: push failed" ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/pkg.yml" '.arch_wait.version + " " + .arch_wait.since')" = "2.0.0 2026-11-10T09:00:00Z" ]
}

@test "check-all --publish: pushes nothing when it cannot write arch_wait" {
  checked_arch_package 1.0.0 "new_version: 2.0.0" $'pkg\t2.0.0\taarch64\t2026-11-10T09:00:00Z'
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script publish-pkg.sh 0
  refuse_yq '.arch_wait.version // ""'
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
  [[ "$(cat "$TEST_TMPDIR/.status/pkg")" == "check_failed: "* ]]
}

@test "check-all --publish: lists each package with an arch out in _without" {
  checked_arch_package 1.0.0 up_to_date
  yq -i ".arch_out.riscv64 = \"$(printf 'b%.0s' {1..40})\"" "$TEST_TMPDIR/packages/pkg.yml"
  create_test_package "other" "github-release" "upstream:
  project: owner/repo
current: '2.0.0'"
  checked_status other up_to_date
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/.status/_without")" = $'pkg\t1.0.0\taarch64 riscv64' ]
}

@test "check-all --publish: writes an empty _without when no package has an arch out" {
  create_test_package "pkg" "github-release" "upstream:
  project: owner/repo
current: '1.0.0'"
  checked_status pkg up_to_date
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ -f "$TEST_TMPDIR/.status/_without" ]
  [ ! -s "$TEST_TMPDIR/.status/_without" ]
}

@test "check-all --publish: passes the arches out of the check run" {
  checked_arch_package 1.0.0 "new_version: 2.0.0" $'pkg\t2.0.0\taarch64\t2026-11-10T09:00:00Z'
  mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
  stub_script publish-pkg.sh 0
  run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/publish-pkg.sh.args")" = "pkg 2.0.0 $TEST_TMPDIR/out/prepared/pkg --arch-out aarch64" ]
  [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "updated: 2.0.0" ]
}

@test "check-all --prepare, --verify and --publish: refuse an arch_back of another form" {
  local found
  stub_script update-pkg.sh 0
  stub_script verify-pkg.sh 0
  stub_script publish-pkg.sh 0
  for found in "arch_back: 1.0.0" "arch_back: 1.0.0 a b!" "arch_back: 1.0.0;x aarch64" "arch_back: 1.0.0  aarch64"; do
    checked_arch_package 1.0.0 "$found" $'pkg\t1.0.0\t\t'
    mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
    run "$TEST_TMPDIR/scripts/check-all.sh" --prepare "$TEST_TMPDIR/out"
    [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "check_failed: invalid status from the check run" ]
    # --prepare rewrote the status of the check run, which --verify reads
    checked_status pkg "$found"
    run "$TEST_TMPDIR/scripts/check-all.sh" --verify "$TEST_TMPDIR/out"
    [ "$(cat "$TEST_TMPDIR/out/status/pkg")" = "update_failed: no new version from the check run" ]
    checked_status pkg "$found"
    mkdir -p "$TEST_TMPDIR/out/prepared/pkg"
    run "$TEST_TMPDIR/scripts/check-all.sh" --publish "$TEST_TMPDIR/out"
    [ "$(cat "$TEST_TMPDIR/.status/pkg")" = "check_failed: invalid status from the check run" ] || {
      echo "taken: $found"
      return 1
    }
  done
  [ ! -e "$TEST_TMPDIR/update-pkg.sh.args" ]
  [ ! -e "$TEST_TMPDIR/verify-pkg.sh.args" ]
  [ ! -e "$TEST_TMPDIR/publish-pkg.sh.args" ]
}

@test "verify-pkg: refuses a prepared PKGBUILD without the asset line" {
  setup_asset_package 2.4.6 "$V246_3" 1 2.5.0rc1 "$V250" 1
  "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.5.0rc1 --asset "$V250" --prepare "$TEST_TMPDIR/out"
  sed -i '/^_deb=/d' "$TEST_TMPDIR/out/demo/PKGBUILD"
  mock_downloads
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 2.5.0rc1 "$TEST_TMPDIR/out/demo" --asset "$V250"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Prepared 'PKGBUILD' changes lines outside 'pkgver', 'pkgrel' and checksums"* ]]
  [ ! -e "$TEST_TMPDIR/curl.args" ]
}

@test "verify-pkg: refuses a prepared asset value other than the one it is given" {
  setup_asset_package 2.4.6 "$V246_3" 1 2.5.0rc1 "$V250" 1
  "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.5.0rc1 --asset "$V250" --prepare "$TEST_TMPDIR/out"
  mock_downloads
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 2.5.0rc1 "$TEST_TMPDIR/out/demo" --asset "${V250}x"
  [ "$status" -eq 1 ]
  [ ! -e "$TEST_TMPDIR/curl.args" ]
}

@test "verify-pkg: needs --asset for a package with upstream.asset_var" {
  setup_asset_package 2.4.6 "$V246_3" 1 2.5.0rc1 "$V250" 1
  "$TEST_TMPDIR/scripts/update-pkg.sh" demo 2.5.0rc1 --asset "$V250" --prepare "$TEST_TMPDIR/out"
  mock_downloads
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 2.5.0rc1 "$TEST_TMPDIR/out/demo"
  [ "$status" -eq 1 ]
  [[ "$output" == *"'upstream.asset_var' is set, so '--asset' is needed"* ]]
}

@test "publish-pkg: fails on a --source commit of 41 hex digits, and pushes nothing" {
  local head
  setup_publish
  head=$(git -C "$AUR_REMOTE" rev-parse HEAD)
  run publish_pkg demo 1.1.0 "$PREPARED" --source "$(printf 'a%.0s' {1..41})" ""
  [ "$status" -eq 1 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$head" ]
}

@test "publish-pkg: fails on --asset for a package without asset_var, and pushes nothing" {
  local head
  setup_publish
  head=$(git -C "$AUR_REMOTE" rev-parse HEAD)
  run publish_pkg demo 1.1.0 "$PREPARED" --asset 2
  [ "$status" -eq 1 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$head" ]
}

@test "publish-pkg: keeps the mode of the package YAML on a push" {
  local yml="$TEST_TMPDIR/packages/demo.yml"
  setup_publish
  chmod 0644 "$yml"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [ "$(stat -c %a "$yml")" = 644 ]
}

# A head of others at the version of the update, with the files of the update, under a YAML that lags it
@test "publish-pkg: lists no commits of others for a head of others at the version of the update" {
  local work="$TEST_TMPDIR/aur-work-demo"
  setup_publish
  git -C "$work" -c user.name=aurtomator -c user.email=aurtomator@users.noreply.github.com -c commit.gpgsign=false \
    commit -q --allow-empty -m own
  cp "$PREPARED/PKGBUILD" "$PREPARED/.SRCINFO" "$work/"
  git -C "$work" add PKGBUILD .SRCINFO
  git -C "$work" -c user.name=someone -c user.email=someone@example.com -c commit.gpgsign=false commit -qm 1.1.0
  git -C "$work" push -q "$AUR_REMOTE" master
  git -C "$AUR_REMOTE" rev-parse HEAD >"$PREPARED/base"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 2 ]
  [ "$(pkg_get "$TEST_TMPDIR/packages/demo.yml" .current)" = 1.1.0 ]
  [ ! -e "$PREPARED/others" ]
}

# The link that update-pkg.sh makes for a key path with % loads the key under a TMPDIR with % too. At the push
# the mock git runs GIT_SSH_COMMAND through sh with the real ssh against a banner server on 127.0.0.1.
@test "update-pkg: the key with % in its path loads under a TMPDIR with %" {
  local key port i
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 SKIP SKIP
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools
  port=$(shuf -i 20000-40000 -n 1)
  python3 -I "$TESTS_DIR/helpers/ssh-banner.py" "$port" "$TEST_TMPDIR/ready" >/dev/null 2>&1 3>&- &
  for i in {1..50}; do
    [[ ! -e "$TEST_TMPDIR/ready" ]] || break
    sleep 0.1
  done
  printf '%s\n' \
    '#!/bin/sh' \
    'case " $* " in *" push "*) ;; *) exit 0 ;; esac' \
    "sh -c \"\$GIT_SSH_COMMAND\"' \"\$@\"' sh -F /dev/null -v -o BatchMode=yes -o StrictHostKeyChecking=no -o UserKnownHostsFile=$TEST_TMPDIR/known_hosts -p $port aur@127.0.0.1 true >$TEST_TMPDIR/ssh-out 2>&1" \
    >"$TEST_TMPDIR/ssh-try"
  chmod +x "$TEST_TMPDIR/ssh-try"
  mkdir -p "$TEST_TMPDIR/keys" "$TEST_TMPDIR/t%h"
  key="$TEST_TMPDIR/keys/aur%h"
  /usr/bin/ssh-keygen -q -t ed25519 -N '' -f "$key" >/dev/null
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mv "$MOCK_DIR/git" "$MOCK_DIR/git-real"
  printf '%s\n' \
    '#!/usr/bin/env bash' \
    "\"$TEST_TMPDIR/ssh-try\" \"\$@\" || true" \
    "exec \"$MOCK_DIR/git-real\" \"\$@\"" >"$MOCK_DIR/git"
  chmod +x "$MOCK_DIR/git"
  printf "AUR_SSH_KEY='%s'\n" "$key" >"$TEST_TMPDIR/.aurtomator.conf"
  run env -u GIT_SSH_COMMAND TMPDIR="$TEST_TMPDIR/t%h" "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  [ "$status" -eq 0 ]
  grep -qE 'identity file .* type 2' "$TEST_TMPDIR/ssh-out"
  ! grep -qE 'identity file .* type -1' "$TEST_TMPDIR/ssh-out"
}

# git runs GIT_SSH_COMMAND through sh, so sh splits it as git does
@test "publish-pkg: pushes with the SSH key that setup saved" {
  local key="$TEST_TMPDIR/it's aur key"
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  printf "AUR_SSH_KEY='%s'\n" "${key//"'"/"'\\''"}" >"$TEST_TMPDIR/.aurtomator.conf"

  hand_aur_log "$TEST_TMPDIR/out/demo"
  run env -u GIT_SSH_COMMAND "$TEST_TMPDIR/scripts/publish-pkg.sh" demo 1.1.0 "$TEST_TMPDIR/out/demo"
  [ "$status" -eq 0 ]
  grep -qx 'pkgver=1.1.0' < <(git -C "$AUR_REMOTE" show HEAD:PKGBUILD)
  [ "$(sh -c "printf '%s|' $(<"$TEST_TMPDIR/git-ssh")")" = "ssh|-F|none|-i|$key|-o|IdentitiesOnly=yes|-o|IdentityAgent=none|-o|ConnectTimeout=30|-o|ServerAliveInterval=15|" ]
}

@test "update-pkg: with a relative TMPDIR, reads the signatures of the AUR log and warns of an unsigned commit under the AUR author" {
  local work="$TEST_TMPDIR/aur-work-demo" fpr other
  export GNUPGHOME="$TEST_TMPDIR/gnupg"
  mkdir -m 0700 "$GNUPGHOME"
  gpg --batch --passphrase '' --pinentry-mode loopback --quick-gen-key 'Test Own <own@test>' ed25519 sign never 2>/dev/null
  fpr=$(gpg --batch --with-colons --list-keys own@test | awk -F: '$1 == "fpr" { print $10; exit }')
  create_test_package "demo" "github-nightly" "upstream:
  project: owner/repo
current: '1.0.0'"
  write_pkgbuild "$OLD" 1.0.0 1 "sha256sums=('SKIP' 'SKIP')"
  write_srcinfo "$TEST_TMPDIR/old.SRCINFO" 1.0.0 1 SKIP SKIP
  write_srcinfo "$TEST_TMPDIR/new.SRCINFO" 1.1.0 1 SKIP SKIP
  make_aur_remote demo "$OLD" "$TEST_TMPDIR/old.SRCINFO"
  git -C "$work" -c user.name=aurtomator -c user.email=aurtomator@users.noreply.github.com \
    -c commit.gpgsign=false commit -q --allow-empty -S"$fpr" -m "1.0.0 release from github-nightly"
  git -C "$work" -c user.name=aurtomator -c user.email=aurtomator@users.noreply.github.com \
    -c commit.gpgsign=false commit -q --allow-empty -m "Fix the desktop file"
  other=$(git -C "$work" rev-parse HEAD)
  git -C "$work" push -q "$AUR_REMOTE" master
  mock_pkg_tools "$TEST_TMPDIR/new.SRCINFO"
  mock_source_tools
  mkdir "$TEST_TMPDIR/rel"
  cd "$TEST_TMPDIR"
  TMPDIR=rel GPG_KEY_ID="$fpr" run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  gpgconf --kill all
  [ "$status" -eq 0 ]
  [[ "$output" == *"${other:0:12} aurtomator, unsigned: Fix the desktop file"* ]]
}
