#!/usr/bin/env bats

# Tests of scripts/lib/pgp.sh, the check of upstream signatures, with real gpg and keys made once
# per file, and a mock curl that serves the answers of the keyservers

load helpers/setup.sh
bats_require_minimum_version 1.5.0

# gpg on keyring $1 in batch mode, with keys that have no passphrase
tgpg() {
  local home="$1"
  shift
  gpg --homedir "$home" --batch --no-tty --quiet --pinentry-mode loopback --passphrase '' "$@"
}

# Print the primary fingerprint of the key of user ID $2 in keyring $1
primary_fpr() {
  gpg --homedir "$1" --batch --with-colons --list-keys "$2" | awk -F: '$1 == "fpr" { print $10; exit }'
}

# End the agent of keyring $1 and remove its socket directory, which gpg makes under /run/user
end_agent() {
  gpgconf --homedir "$1" --kill all 2>/dev/null || true
  [[ "$(gpgconf --homedir "$1" --list-dirs socketdir)" == "$1" ]] ||
    gpgconf --homedir "$1" --remove-socketdir 2>/dev/null || true
}

# Key A has a signing subkey that a-old.asc lacks, and a-revoked.asc carries its revocation;
# nouid.asc is A without its user ID
setup_file() {
  local k="$BATS_FILE_TMPDIR"
  unset DISPLAY WAYLAND_DISPLAY
  mkdir -m 0700 "$k/sign" "$k/revoke"
  tgpg "$k/sign" --quick-gen-key 'Key A <a@example.invalid>' ed25519 sign never 2>/dev/null
  tgpg "$k/sign" --quick-gen-key 'Key B <b@example.invalid>' ed25519 sign never 2>/dev/null
  A_FPR=$(primary_fpr "$k/sign" a@example.invalid)
  B_FPR=$(primary_fpr "$k/sign" b@example.invalid)
  tgpg "$k/sign" --armor --export --export-options export-minimal "$A_FPR" >"$k/a-old.asc"
  tgpg "$k/sign" --quick-add-key "$A_FPR" ed25519 sign never 2>/dev/null
  tgpg "$k/sign" --armor --export --export-options export-minimal "$A_FPR" >"$k/a-new.asc"
  tgpg "$k/sign" --armor --export --export-options export-minimal "$B_FPR" >"$k/b.asc"
  tgpg "$k/sign" --armor --export --export-options export-minimal \
    --export-filter keep-uid=uid=nobody "$A_FPR" >"$k/nouid.asc"
  mkdir "$k/files" "$k/sig-a" "$k/sig-b"
  printf 'x86_64 build\n' >"$k/files/app-1.0-x86_64.tar"
  printf 'aarch64 build\n' >"$k/files/app-1.0-aarch64.tar"
  local file
  for file in app-1.0-x86_64.tar app-1.0-aarch64.tar; do
    tgpg "$k/sign" -u "$A_FPR" --detach-sign -o "$k/sig-a/$file.sig" "$k/files/$file"
    tgpg "$k/sign" -u "$B_FPR" --detach-sign -o "$k/sig-b/$file.sig" "$k/files/$file"
  done
  sed 's/^:-----/-----/' "$k/sign/openpgp-revocs.d/$A_FPR.rev" >"$k/revocation.asc"
  tgpg "$k/revoke" --import "$k/a-new.asc" "$k/revocation.asc" 2>/dev/null
  tgpg "$k/revoke" --armor --export --export-options export-minimal "$A_FPR" >"$k/a-revoked.asc"
  end_agent "$k/sign"
  end_agent "$k/revoke"
  export A_FPR B_FPR KEYS="$k"
}

setup() {
  setup_test_env
  source "$TEST_TMPDIR/scripts/lib.sh"
  RING="$TEST_TMPDIR/pgp"
  AUR="$TEST_TMPDIR/aur"
  OUT="$TEST_TMPDIR/keys"
  mkdir -p "$AUR/keys/pgp"
  KS_DIR="$TEST_TMPDIR/ks"
  mkdir -p "$KS_DIR"/{keyserver.ubuntu.com,keys.openpgp.org,openpgp.circl.lu,pgpkeys.eu}
  keyserver_stub
}

teardown() {
  local home
  pgp_end "$RING"
  for home in "$TEST_TMPDIR"/ref-* "${SIG_DIR:-/nonexistent}/ring"; do
    [[ ! -d "$home" ]] || end_agent "$home"
  done
  [[ -z "${SIG_DIR:-}" ]] || rm -rf "$SIG_DIR"
  teardown_test_env
}

# A makepkg that runs the makepkg of the system, which refuses root, as nobody under root; its
# package directories and keyrings go to SIG_DIR, which nobody can reach
use_real_makepkg() {
  SIG_DIR=$(mktemp -d /tmp/aurtomator-sig.XXXXXX)
  chmod 0755 "$SIG_DIR"
  mkdir "$SIG_DIR/home"
  cat >"$MOCK_DIR/makepkg" <<EOF
#!/usr/bin/env bash
if ((EUID == 0)); then
  exec setpriv --reuid=65534 --regid=65534 --clear-groups \
    env -u XDG_CONFIG_HOME LC_ALL=C HOME="$SIG_DIR/home" /usr/bin/makepkg "\$@"
fi
exec env -u XDG_CONFIG_HOME LC_ALL=C HOME="$SIG_DIR/home" /usr/bin/makepkg "\$@"
EOF
  chmod +x "$MOCK_DIR/makepkg"
}

# Give SIG_DIR to nobody when the tests run as root
own_sig_dir() {
  ((EUID != 0)) || chown -R 65534:65534 "$SIG_DIR"
}

# Usage: make_ring <dir> <file>...; a keyring with the keys of the files, where gpg starts no agent
make_ring() {
  mkdir -m 0700 "$1"
  printf 'no-autostart\n' >"$1/gpg.conf"
  (($# == 1)) || gpg --homedir "$1" --batch --no-tty --quiet --import "${@:2}" 2>/dev/null
}

# Usage: make_app <dir> <signature dir> <fingerprint>; package app 1.0 for x86_64 and aarch64 in <dir>,
# with the files of KEYS/files, their signatures in <signature dir> and validpgpkeys=(<fingerprint>)
make_app() {
  local file
  mkdir "$1"
  for file in app-1.0-x86_64.tar app-1.0-aarch64.tar; do
    cp "$KEYS/files/$file" "$1/"
    cp "$2/$file.sig" "$1/"
  done
  write_app_pkgbuild "$1" "$3"
}

# Write the PKGBUILD of make_app in directory $1 for validpgpkeys=($2), with the sums of its files
write_app_pkgbuild() {
  # shellcheck disable=SC2016
  printf '%s\n' 'pkgname=app' 'pkgver=1.0' 'pkgrel=1' "arch=('x86_64' 'aarch64')" "license=('MIT')" \
    "validpgpkeys=('$2')" \
    'source_x86_64=("https://example.invalid/app-${pkgver}-x86_64.tar"{,.sig})' \
    'source_aarch64=("https://example.invalid/app-${pkgver}-aarch64.tar"{,.sig})' \
    "sha256sums_x86_64=('$(sha256sum <"$1/app-1.0-x86_64.tar" | cut -d' ' -f1)' 'SKIP')" \
    "sha256sums_aarch64=('$(sha256sum <"$1/app-1.0-aarch64.tar" | cut -d' ' -f1)' 'SKIP')" \
    'package() { :; }' >"$1/PKGBUILD"
}

# Mock curl of the keyservers: answers a request for key <FPR> of host <host> from KS_DIR/<host>/<FPR>,
# and with 404 when that file is missing. A file TIMEOUT, ERROR or BIG in KS_DIR/<host> makes the
# host time out, answer 500 or pass the size limit. Logs the URL to requests and the options to args.
# Other hosts answer the source check of update-pkg.sh with a file.
keyserver_stub() {
  cat >"$MOCK_DIR/curl" <<EOF
#!/usr/bin/env bash
url="\${*: -1}" out="" prev=""
for arg; do
  [[ "\$prev" != -o ]] || out="\$arg"
  prev="\$arg"
done
host="\${url#https://}"
dir="$KS_DIR/\${host%%/*}"
if [[ ! -d "\$dir" ]]; then
  printf '200 application/octet-stream'
  exit 0
fi
printf '%s\n' "\$url" >>"$KS_DIR/requests"
printf '%s\n' "\$*" >>"$KS_DIR/args"
if [[ -e "\$dir/TIMEOUT" ]]; then
  printf '000'
  exit 28
elif [[ -e "\$dir/ERROR" ]]; then
  printf 'error\n' >"\$out"
  printf '500'
elif [[ -e "\$dir/BIG" ]]; then
  printf '200'
  exit 63
elif [[ -f "\$dir/\${url: -40}" ]]; then
  cp "\$dir/\${url: -40}" "\$out"
  printf '200'
else
  printf 'not found\n' >"\$out"
  printf '404'
fi
EOF
  chmod +x "$MOCK_DIR/curl"
}

# Usage: serve <host> <fingerprint> <file>...; the host answers the files for that fingerprint
serve() {
  cat "${@:3}" >"$KS_DIR/$1/$2"
}

# Print the export of the key of fingerprint $2 in file $1, as an empty keyring takes it
export_of() {
  local home
  home=$(mktemp -d "$TEST_TMPDIR/ref-XXXXXX")
  chmod 0700 "$home"
  printf 'no-autostart\n' >"$home/gpg.conf"
  gpg --homedir "$home" --batch --no-tty --quiet --import-options self-sigs-only --import "$1" 2>/dev/null
  gpg --homedir "$home" --batch --no-tty --armor --export --export-options export-minimal "$2"
}

# Print the primary fingerprints of the keys of keyring $1
ring_keys() {
  gpg --homedir "$1" --batch --no-tty --with-colons --list-keys 2>/dev/null |
    awk -F: '$1 == "pub" { want = 1; next } $1 == "fpr" && want { print $10; want = 0 }'
}

# Print the URL that host $1 gets for fingerprint $2
hkp() {
  printf 'https://%s/pks/lookup?op=get&options=mr&search=0x%s\n' "$1" "$2"
}
vks() {
  printf 'https://keys.openpgp.org/vks/v1/by-fingerprint/%s\n' "$1"
}

@test "pgp: takes the key of keys/pgp and asks the first keyserver once" {
  cp "$KEYS/a-new.asc" "$AUR/keys/pgp/$A_FPR.asc"
  serve keyserver.ubuntu.com "$A_FPR" "$KEYS/a-new.asc"
  run pgp_collect "$RING" "$AUR" "$OUT" "$A_FPR"
  [ "$status" -eq 0 ]
  [ "$(ring_keys "$RING")" = "$A_FPR" ]
  [ "$(cat "$KS_DIR/requests")" = "$(hkp keyserver.ubuntu.com "$A_FPR")" ]
  [[ "$(cat "$KS_DIR/args")" == *"--proto =https --proto-redir =https --max-time 15 --max-filesize 1048576 "* ]]
  [ -z "$(ls -A "$OUT")" ]
}

@test "pgp: takes a key from the third keyserver after a 404 and a timeout" {
  touch "$KS_DIR/keys.openpgp.org/TIMEOUT"
  serve openpgp.circl.lu "$B_FPR" "$KEYS/b.asc"
  serve openpgp.circl.lu "$A_FPR" "$KEYS/a-new.asc"
  run pgp_collect "$RING" "$AUR" "$OUT" "$B_FPR" "$A_FPR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"keys.openpgp.org failed for the key $B_FPR (HTTP 000, curl exit 28), so this run asks it nothing more"* ]]
  [ "$(ring_keys "$RING" | sort)" = "$(printf '%s\n' "$A_FPR" "$B_FPR" | sort)" ]
  [ "$(cat "$KS_DIR/requests")" = "$(hkp keyserver.ubuntu.com "$B_FPR")
$(vks "$B_FPR")
$(hkp openpgp.circl.lu "$B_FPR")
$(hkp keyserver.ubuntu.com "$A_FPR")
$(hkp openpgp.circl.lu "$A_FPR")" ]
  [ "$(ls "$OUT" | sort)" = "$(printf '%s.asc\n' "$A_FPR" "$B_FPR" | sort)" ]
  [ "$(cat "$OUT/$B_FPR.asc")" = "$(export_of "$KEYS/b.asc" "$B_FPR")" ]
  [ "$(cat "$OUT/$A_FPR.asc")" = "$(export_of "$KEYS/a-new.asc" "$A_FPR")" ]
}

@test "pgp: drops a server that answers 500 for the rest of the run, and keeps one that answers 404" {
  touch "$KS_DIR/keyserver.ubuntu.com/ERROR"
  serve openpgp.circl.lu "$A_FPR" "$KEYS/a-new.asc"
  serve keys.openpgp.org "$B_FPR" "$KEYS/b.asc"
  run pgp_collect "$RING" "$AUR" "$OUT" "$A_FPR" "$B_FPR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"keyserver.ubuntu.com failed for the key $A_FPR (HTTP 500, curl exit 0)"* ]]
  [ "$(cat "$KS_DIR/requests")" = "$(hkp keyserver.ubuntu.com "$A_FPR")
$(vks "$A_FPR")
$(hkp openpgp.circl.lu "$A_FPR")
$(vks "$B_FPR")" ]
  [ "$(ring_keys "$RING" | sort)" = "$(printf '%s\n' "$A_FPR" "$B_FPR" | sort)" ]
}

@test "pgp: refuses an answer that holds another key, and takes the asked key alone" {
  serve keyserver.ubuntu.com "$A_FPR" "$KEYS/b.asc"
  serve keys.openpgp.org "$A_FPR" "$KEYS/b.asc" "$KEYS/a-new.asc"
  run pgp_collect "$RING" "$AUR" "$OUT" "$A_FPR"
  [ "$status" -eq 0 ]
  [ "$(ring_keys "$RING")" = "$A_FPR" ]
  [ "$(wc -l <"$KS_DIR/requests")" -eq 2 ]
  [ "$(cat "$OUT/$A_FPR.asc")" = "$(export_of "$KEYS/a-new.asc" "$A_FPR")" ]
}

@test "pgp: refuses a key without user IDs" {
  serve keyserver.ubuntu.com "$A_FPR" "$KEYS/nouid.asc"
  serve openpgp.circl.lu "$A_FPR" "$KEYS/a-new.asc"
  run pgp_collect "$RING" "$AUR" "$OUT" "$A_FPR"
  [ "$status" -eq 0 ]
  [ "$(ring_keys "$RING")" = "$A_FPR" ]
  [ "$(cat "$KS_DIR/requests")" = "$(hkp keyserver.ubuntu.com "$A_FPR")
$(vks "$A_FPR")
$(hkp openpgp.circl.lu "$A_FPR")" ]
}

@test "pgp: merges an old AUR copy with a new server copy" {
  cp "$KEYS/a-old.asc" "$AUR/keys/pgp/$A_FPR.asc"
  serve keyserver.ubuntu.com "$A_FPR" "$KEYS/a-new.asc"
  run pgp_collect "$RING" "$AUR" "$OUT" "$A_FPR"
  [ "$status" -eq 0 ]
  [ "$(gpg --homedir "$RING" --batch --with-colons --list-keys "$A_FPR" 2>/dev/null | grep -c '^sub:')" -eq 1 ]
  [ "$(cat "$OUT/$A_FPR.asc")" = "$(export_of "$KEYS/a-new.asc" "$A_FPR")" ]
}

@test "pgp: hands over no file when the servers hold nothing newer than the AUR copy" {
  cp "$KEYS/a-new.asc" "$AUR/keys/pgp/$A_FPR.asc"
  serve keyserver.ubuntu.com "$A_FPR" "$KEYS/a-old.asc"
  run pgp_collect "$RING" "$AUR" "$OUT" "$A_FPR"
  [ "$status" -eq 0 ]
  [ "$(gpg --homedir "$RING" --batch --with-colons --list-keys "$A_FPR" 2>/dev/null | grep -c '^sub:')" -eq 1 ]
  [ -z "$(ls -A "$OUT")" ]
}

@test "pgp: takes the AUR copy alone when no server holds the key" {
  cp "$KEYS/a-new.asc" "$AUR/keys/pgp/$A_FPR.asc"
  run pgp_collect "$RING" "$AUR" "$OUT" "$A_FPR"
  [ "$status" -eq 0 ]
  [ "$(ring_keys "$RING")" = "$A_FPR" ]
  [ "$(wc -l <"$KS_DIR/requests")" -eq 4 ]
  [ -z "$(ls -A "$OUT")" ]
}

@test "pgp: a key that no source holds stops nothing" {
  run pgp_collect "$RING" "$AUR" "$OUT" "$A_FPR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"No source holds the key $A_FPR of validpgpkeys"* ]]
  [ -z "$(ring_keys "$RING")" ]
  [ -z "$(ls -A "$OUT")" ]
}

@test "pgp: skips a keys/pgp file that is a link or lies under one" {
  ln -s "$KEYS/a-new.asc" "$AUR/keys/pgp/$A_FPR.asc"
  run pgp_collect "$RING" "$AUR" "$OUT" "$A_FPR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"No source holds the key $A_FPR of validpgpkeys"* ]]
  [ -z "$(ring_keys "$RING")" ]

  mkdir -p "$TEST_TMPDIR/elsewhere/pgp"
  cp "$KEYS/a-new.asc" "$TEST_TMPDIR/elsewhere/pgp/$A_FPR.asc"
  rm -r "$AUR/keys"
  ln -s "$TEST_TMPDIR/elsewhere" "$AUR/keys"
  run pgp_collect "$RING" "$AUR" "$OUT" "$A_FPR"
  [[ "$output" == *"No source holds the key $A_FPR of validpgpkeys"* ]]
  rm "$AUR/keys"
  mkdir "$AUR/keys"
  ln -s "$TEST_TMPDIR/elsewhere/pgp" "$AUR/keys/pgp"
  run pgp_collect "$RING" "$AUR" "$OUT" "$A_FPR"
  [[ "$output" == *"No source holds the key $A_FPR of validpgpkeys"* ]]
  [ -z "$(ring_keys "$RING")" ]
}

@test "pgp: refuses a fingerprint other than 40 uppercase hex digits" {
  run pgp_collect "$RING" "$AUR" "$OUT" "$B_FPR" "${A_FPR,,}"
  [ "$status" -eq 1 ]
  [[ "$output" == *"validpgpkeys holds '${A_FPR,,}', which is no fingerprint of 40 uppercase hex digits"* ]]
  [ ! -e "$KS_DIR/requests" ]
}

@test "pgp: an answer above 1 MiB is skipped without dropping the server" {
  touch "$KS_DIR/keyserver.ubuntu.com/BIG"
  serve keys.openpgp.org "$A_FPR" "$KEYS/a-new.asc"
  serve keys.openpgp.org "$B_FPR" "$KEYS/b.asc"
  run pgp_collect "$RING" "$AUR" "$OUT" "$A_FPR" "$B_FPR"
  [ "$status" -eq 0 ]
  [ "$(cat "$KS_DIR/requests")" = "$(hkp keyserver.ubuntu.com "$A_FPR")
$(vks "$A_FPR")
$(hkp keyserver.ubuntu.com "$B_FPR")
$(vks "$B_FPR")" ]
  [ "$(ring_keys "$RING" | sort)" = "$(printf '%s\n' "$A_FPR" "$B_FPR" | sort)" ]
}

@test "pgp: the keyring starts no gpg-agent" {
  serve keyserver.ubuntu.com "$A_FPR" "$KEYS/a-new.asc"
  run pgp_collect "$RING" "$AUR" "$OUT" "$A_FPR"
  [ "$status" -eq 0 ]
  [ "$(ring_keys "$RING")" = "$A_FPR" ]
  run pgrep -u "$(id -u)" -f -- "gpg-agent --homedir $RING"
  [ "$status" -eq 1 ]
}

@test "pgp: makepkg passes the signatures of every arch" {
  use_real_makepkg
  make_app "$SIG_DIR/app" "$KEYS/sig-a" "$A_FPR"
  make_ring "$SIG_DIR/ring" "$KEYS/a-new.asc"
  own_sig_dir
  run pgp_verify_files "$SIG_DIR/app" "$SIG_DIR/ring" x86_64 aarch64
  [ "$status" -eq 0 ]
  [[ "$output" == *"app-1.0-x86_64.tar ... Passed"* ]]
  [[ "$output" == *"app-1.0-aarch64.tar ... Passed"* ]]
}

@test "pgp: makepkg fails a bad signature of the second arch" {
  use_real_makepkg
  make_app "$SIG_DIR/app" "$KEYS/sig-a" "$A_FPR"
  printf 'swapped build\n' >"$SIG_DIR/app/app-1.0-aarch64.tar"
  write_app_pkgbuild "$SIG_DIR/app" "$A_FPR"
  make_ring "$SIG_DIR/ring" "$KEYS/a-new.asc"
  own_sig_dir
  run pgp_verify_files "$SIG_DIR/app" "$SIG_DIR/ring" x86_64 aarch64
  [ "$status" -eq 1 ]
  [[ "$output" == *"app-1.0-x86_64.tar ... Passed"* ]]
  [[ "$output" == *"app-1.0-aarch64.tar ... FAILED (bad signature from public key"* ]]
}

@test "pgp: makepkg fails a key outside validpgpkeys" {
  use_real_makepkg
  make_app "$SIG_DIR/app" "$KEYS/sig-b" "$A_FPR"
  make_ring "$SIG_DIR/ring" "$KEYS/a-new.asc" "$KEYS/b.asc"
  own_sig_dir
  run pgp_verify_files "$SIG_DIR/app" "$SIG_DIR/ring" x86_64 aarch64
  [ "$status" -eq 1 ]
  [[ "$output" == *"app-1.0-x86_64.tar ... FAILED (invalid public key $B_FPR)"* ]]
}

@test "pgp: makepkg fails a revoked key" {
  use_real_makepkg
  make_app "$SIG_DIR/app" "$KEYS/sig-a" "$A_FPR"
  make_ring "$SIG_DIR/ring" "$KEYS/a-revoked.asc"
  own_sig_dir
  run pgp_verify_files "$SIG_DIR/app" "$SIG_DIR/ring" x86_64 aarch64
  [ "$status" -eq 1 ]
  [[ "$output" == *"app-1.0-x86_64.tar ... FAILED (public key "*" has been revoked)"* ]]
}

@test "pgp: makepkg fails without the key" {
  use_real_makepkg
  make_app "$SIG_DIR/app" "$KEYS/sig-a" "$A_FPR"
  make_ring "$SIG_DIR/ring" "$KEYS/a-old.asc"
  own_sig_dir
  run pgp_verify_files "$SIG_DIR/app" "$SIG_DIR/ring" x86_64 aarch64
  [ "$status" -eq 1 ]
  [[ "$output" == *"app-1.0-x86_64.tar ... FAILED (unknown public key"* ]]
}

@test "pgp: refuses to check a PKGBUILD without arches" {
  run pgp_verify_files "$TEST_TMPDIR" "$RING"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The PKGBUILD lists no arch to check the signatures of"* ]]
}

# Usage: signed_demo <arches> <fingerprints>; demo 1.0.0 on the AUR for the arches, with a source
# and its .sig for each and validpgpkeys=(<fingerprints>), a makepkg that prints the .SRCINFO of
# the PKGBUILD and logs its other calls to makepkg.log, and an updpkgsums and a namcap that pass
signed_demo() {
  local arch fpr suffix words="" keys="" old="$TEST_TMPDIR/old.PKGBUILD" sum
  sum=$(printf '1%.0s' {1..64})
  create_test_package demo github-release "upstream:
  project: owner/repo
current: '1.0.0'"
  for arch in $1; do
    words+=" '$arch'"
  done
  for fpr in $2; do
    keys+=" '$fpr'"
  done
  {
    printf '%s\n' pkgname=demo pkgver=1.0.0 pkgrel=1 'pkgdesc="demo"' "arch=(${words# })" \
      'url="https://example.com"' "license=('MIT')" "validpgpkeys=(${keys# })"
    for arch in $1; do
      suffix="_$arch"
      [[ "$arch" != any ]] || suffix=""
      # shellcheck disable=SC2016
      printf 'source%s=("https://example.com/demo-${pkgver}-%s.tar.gz" "https://example.com/demo-${pkgver}-%s.tar.gz.sig")\n' \
        "$suffix" "$arch" "$arch"
      printf "sha256sums%s=('%s' 'SKIP')\n" "$suffix" "$sum"
    done
    printf '\npackage() {\n  :\n}\n'
  } >"$old"
  cp "$TESTS_DIR/helpers/print-srcinfo.sh" "$TEST_TMPDIR/print-srcinfo.sh"
  bash "$TEST_TMPDIR/print-srcinfo.sh" "$old" >"$TEST_TMPDIR/old.SRCINFO"
  make_aur_remote demo "$old" "$TEST_TMPDIR/old.SRCINFO"
  cat >"$MOCK_DIR/makepkg" <<EOF
#!/usr/bin/env bash
if [[ " \$* " == *" --printsrcinfo "* ]]; then
  exec bash "$TEST_TMPDIR/print-srcinfo.sh" ./PKGBUILD
fi
printf '%s\n' "CARCH=\${CARCH:-} GNUPGHOME=\${GNUPGHOME:-} \$*" >>"$TEST_TMPDIR/makepkg.log"
[[ -z "\${MAKEPKG_FAIL:-}" ]]
EOF
  printf '#!/usr/bin/env bash\nexit 0\n' >"$MOCK_DIR/updpkgsums"
  printf '#!/usr/bin/env bash\nexit 0\n' >"$MOCK_DIR/namcap"
  chmod +x "$MOCK_DIR/makepkg" "$MOCK_DIR/updpkgsums" "$MOCK_DIR/namcap"
}

# Commit file $2 as keys/pgp/$1.asc to the AUR repo of demo
aur_commit_key() {
  local work="$TEST_TMPDIR/aur-work-demo"
  mkdir -p "$work/keys/pgp"
  cp "$2" "$work/keys/pgp/$1.asc"
  git -C "$work" add keys
  git -C "$work" -c user.name=aur -c user.email=aur@example.invalid \
    -c commit.gpgsign=false commit -qm "add the key $1"
  git -C "$work" push -q "$AUR_REMOTE" master
}

@test "update-pkg: checks the signatures for each arch when the PKGBUILD lists validpgpkeys" {
  signed_demo "x86_64 aarch64" "$A_FPR"
  aur_commit_key "$A_FPR" "$KEYS/a-new.asc"
  serve keyserver.ubuntu.com "$A_FPR" "$KEYS/a-new.asc"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  mapfile -t calls <"$TEST_TMPDIR/makepkg.log"
  [ "${#calls[@]}" -eq 2 ]
  [[ "${calls[0]}" =~ ^CARCH=x86_64\ GNUPGHOME=(/[^ ]+/pgp)\ --verifysource\ --ignorearch$ ]]
  local home="${BASH_REMATCH[1]}"
  [ "${calls[1]}" = "CARCH=aarch64 GNUPGHOME=$home --verifysource --ignorearch" ]
  [ ! -e "$home" ]
  [ ! -e "$TEST_TMPDIR/out/demo/keys" ]
}

@test "update-pkg: keeps --skippgpcheck without validpgpkeys" {
  signed_demo x86_64 ""
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/makepkg.log")" = "CARCH= GNUPGHOME= --verifysource --skippgpcheck" ]
  [ ! -e "$KS_DIR/requests" ]
}

@test "update-pkg: checks an any package once, with the CARCH of makepkg.conf" {
  signed_demo any "$A_FPR"
  serve keyserver.ubuntu.com "$A_FPR" "$KEYS/a-new.asc"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/makepkg.log")" =~ ^CARCH=\ GNUPGHOME=/[^\ ]+/pgp\ --verifysource$ ]]
}

@test "update-pkg: names the keys that no source holds when the check fails" {
  signed_demo x86_64 "$A_FPR $B_FPR"
  serve keyserver.ubuntu.com "$B_FPR" "$KEYS/b.asc"
  export MAKEPKG_FAIL=1
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Checksum or signature verification failed, aborting"* ]]
  [[ "$output" == *"No source holds the key $A_FPR of validpgpkeys: add keys/pgp/$A_FPR.asc to the AUR repository of demo"* ]]
  [[ "$output" != *"add keys/pgp/$B_FPR.asc"* ]]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
}

@test "update-pkg --prepare: hands over the fetched key as keys/pgp/<fingerprint>.asc" {
  signed_demo x86_64 "$A_FPR"
  serve keyserver.ubuntu.com "$A_FPR" "$KEYS/a-new.asc"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(ls "$TEST_TMPDIR/out/demo/keys/pgp")" = "$A_FPR.asc" ]
  [ "$(cat "$TEST_TMPDIR/out/demo/keys/pgp/$A_FPR.asc")" = "$(export_of "$KEYS/a-new.asc" "$A_FPR")" ]
}
