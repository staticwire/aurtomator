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
# nouid.asc is A without its user ID; key V is a v5 key, and keys M5 and M4 mix v4 and v5 parts
setup_file() {
  local k="$BATS_FILE_TMPDIR"
  unset DISPLAY WAYLAND_DISPLAY
  mkdir -m 0700 "$k/sign" "$k/revoke"
  tgpg "$k/sign" --quick-gen-key 'Key A <a@example.invalid>' ed25519 sign never 2>/dev/null
  tgpg "$k/sign" --quick-gen-key 'Key B <b@example.invalid>' ed25519 sign never 2>/dev/null
  A_FPR=$(primary_fpr "$k/sign" a@example.invalid)
  B_FPR=$(primary_fpr "$k/sign" b@example.invalid)
  # Key V is a v5 key; M5 has a v5 primary key and a v4 signing subkey, M4 a v4 primary key and
  # a v5 signing subkey. gpg makes v5 keys under --compliance=gnupg alone.
  tgpg "$k/sign" --compliance=gnupg --quick-gen-key 'Key V <v@example.invalid>' ed25519/v5 sign never 2>/dev/null
  tgpg "$k/sign" --compliance=gnupg --quick-gen-key 'Key M5 <m5@example.invalid>' ed25519/v5 cert never 2>/dev/null
  tgpg "$k/sign" --quick-gen-key 'Key M4 <m4@example.invalid>' ed25519 cert never 2>/dev/null
  V_FPR=$(primary_fpr "$k/sign" v@example.invalid)
  M5_FPR=$(primary_fpr "$k/sign" m5@example.invalid)
  M4_FPR=$(primary_fpr "$k/sign" m4@example.invalid)
  tgpg "$k/sign" --quick-add-key "$M5_FPR" ed25519 sign never 2>/dev/null
  tgpg "$k/sign" --compliance=gnupg --quick-add-key "$M4_FPR" ed25519/v5 sign never 2>/dev/null
  tgpg "$k/sign" --armor --export --export-options export-minimal "$V_FPR" >"$k/v.asc"
  tgpg "$k/sign" --armor --export --export-options export-minimal "$M5_FPR" >"$k/m5.asc"
  tgpg "$k/sign" --armor --export --export-options export-minimal "$M4_FPR" >"$k/m4.asc"
  tgpg "$k/sign" --armor --export --export-options export-minimal "$A_FPR" >"$k/a-old.asc"
  tgpg "$k/sign" --quick-add-key "$A_FPR" ed25519 sign never 2>/dev/null
  tgpg "$k/sign" --armor --export --export-options export-minimal "$A_FPR" >"$k/a-new.asc"
  tgpg "$k/sign" --armor --export --export-options export-minimal "$B_FPR" >"$k/b.asc"
  tgpg "$k/sign" --armor --export --export-options export-minimal \
    --export-filter keep-uid=uid=nobody "$A_FPR" >"$k/nouid.asc"
  mkdir "$k/files" "$k/sig-a" "$k/sig-b" "$k/sig-v" "$k/sig-m5" "$k/sig-m4"
  printf 'x86_64 build\n' >"$k/files/app-1.0-x86_64.tar"
  printf 'aarch64 build\n' >"$k/files/app-1.0-aarch64.tar"
  local file
  for file in app-1.0-x86_64.tar app-1.0-aarch64.tar; do
    tgpg "$k/sign" -u "$A_FPR" --detach-sign -o "$k/sig-a/$file.sig" "$k/files/$file"
    tgpg "$k/sign" -u "$B_FPR" --detach-sign -o "$k/sig-b/$file.sig" "$k/files/$file"
    tgpg "$k/sign" -u "$V_FPR" --detach-sign -o "$k/sig-v/$file.sig" "$k/files/$file"
    tgpg "$k/sign" -u "$M5_FPR" --detach-sign -o "$k/sig-m5/$file.sig" "$k/files/$file"
    tgpg "$k/sign" -u "$M4_FPR" --detach-sign -o "$k/sig-m4/$file.sig" "$k/files/$file"
  done
  # Tags of the upstream repository: v1.1.0 signed by A, b-1.1.0 by B, unsigned-1.1.0 without
  # a signature, plain-1.1.0 a lightweight tag
  ugit() {
    GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GNUPGHOME="$k/sign" \
      git -c user.name=up -c user.email=up@example.invalid -c commit.gpgsign=false "$@"
  }
  ugit init -q -b main "$k/up"
  printf 'upstream\n' >"$k/up/file"
  ugit -C "$k/up" add file
  ugit -C "$k/up" commit -q -m upstream
  ugit -C "$k/up" tag -s -u "$A_FPR" -m 'release 1.1.0' v1.1.0
  ugit -C "$k/up" tag -s -u "$B_FPR" -m 'release 1.1.0' b-1.1.0
  ugit -C "$k/up" tag -a -m 'release 1.1.0' unsigned-1.1.0
  ugit -C "$k/up" tag plain-1.1.0
  # bad-1.1.0 holds the signature of v1.1.0 over another message
  ugit -C "$k/up" cat-file tag v1.1.0 | sed 's/^release 1.1.0$/release 9.9.9/' >"$k/bad.tag"
  ugit -C "$k/up" update-ref refs/tags/bad-1.1.0 "$(ugit -C "$k/up" mktag <"$k/bad.tag")"
  # x509-1.1.0 carries a signature under the header of X.509, which git hands to gpgsm
  printf '%s\n' "object $(ugit -C "$k/up" rev-parse HEAD)" 'type commit' 'tag x509-1.1.0' \
    'tagger up <up@example.invalid> 1700000000 +0000' '' 'release 1.1.0' '-----BEGIN SIGNED MESSAGE-----' \
    'MIIBAA==' '-----END SIGNED MESSAGE-----' >"$k/x509.tag"
  ugit -C "$k/up" update-ref refs/tags/x509-1.1.0 "$(ugit -C "$k/up" mktag <"$k/x509.tag")"
  # The tag named by the id of the commit is signed by A, and git reads that name as the commit first
  ugit -C "$k/up" tag -s -u "$A_FPR" -m 'release 1.1.0' "$(ugit -C "$k/up" rev-parse HEAD)"
  # forged-1.1.0 points at the tag object of v1.1.0
  ugit -C "$k/up" update-ref refs/tags/forged-1.1.0 "$(ugit -C "$k/up" rev-parse v1.1.0)"
  ugit -C "$k/up" config uploadpack.allowFilter true
  sed 's/^:-----/-----/' "$k/sign/openpgp-revocs.d/$A_FPR.rev" >"$k/revocation.asc"
  tgpg "$k/revoke" --import "$k/a-new.asc" "$k/revocation.asc" 2>/dev/null
  tgpg "$k/revoke" --armor --export --export-options export-minimal "$A_FPR" >"$k/a-revoked.asc"
  # c-holds-a.asc is key C, which carries the primary key of A as a subkey of the same creation
  # time, so its subkey has the fingerprint of A. C is older than that subkey.
  local created grip c_fpr
  mkdir -m 0700 "$k/adopt"
  tgpg "$k/sign" --export-secret-keys "$A_FPR" | tgpg "$k/adopt" --import 2>/dev/null
  created=$(tgpg "$k/adopt" --with-colons --list-keys "$A_FPR" | awk -F: '$1 == "pub" { print $6; exit }')
  grip=$(tgpg "$k/adopt" --with-colons --with-keygrip --list-keys "$A_FPR" | awk -F: '$1 == "grp" { print $10; exit }')
  tgpg "$k/adopt" --faked-system-time "$((created - 100))!" \
    --quick-gen-key 'Key C <c@example.invalid>' ed25519 sign never 2>/dev/null
  c_fpr=$(primary_fpr "$k/adopt" c@example.invalid)
  printf '%s\n' addkey 13 "$grip" Q 0 save |
    tgpg "$k/adopt" --expert --faked-system-time "$created!" --command-fd 0 --edit-key "$c_fpr" 2>/dev/null
  tgpg "$k/adopt" --armor --export --export-options export-minimal "$c_fpr" >"$k/c-holds-a.asc"
  # a-certified.asc is A with the certification of B and two self-signatures of its user ID
  cp -a "$k/sign" "$k/certify"
  tgpg "$k/certify" -u "$B_FPR" --quick-sign-key "$A_FPR" >/dev/null 2>&1
  tgpg "$k/certify" --quick-set-expire "$A_FPR" 10y 2>/dev/null
  mkdir -m 0700 "$k/merge"
  tgpg "$k/certify" --armor --export "$A_FPR" | cat - "$k/a-new.asc" | tgpg "$k/merge" --import 2>/dev/null
  tgpg "$k/merge" --armor --export "$A_FPR" >"$k/a-certified.asc"
  end_agent "$k/sign"
  end_agent "$k/revoke"
  end_agent "$k/adopt"
  end_agent "$k/certify"
  end_agent "$k/merge"
  export A_FPR B_FPR V_FPR M5_FPR M4_FPR KEYS="$k"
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
  for home in "$TEST_TMPDIR"/ref-* "${SIG_DIR:-/nonexistent}"/ring*; do
    [[ ! -d "$home" ]] || end_agent "$home"
  done
  [[ -z "${SIG_DIR:-}" ]] || rm -rf "$SIG_DIR"
  teardown_test_env
}

# Runs the makepkg of the system as nobody under root, which makepkg refuses, without the nounset
# of bashcov and with a TMPDIR that nobody can write; its files and keyrings go to SIG_DIR
use_real_makepkg() {
  SIG_DIR=$(mktemp -d /tmp/aurtomator-sig.XXXXXX)
  chmod 0755 "$SIG_DIR"
  mkdir "$SIG_DIR/home" "$SIG_DIR/tmp"
  cat >"$MOCK_DIR/makepkg" <<EOF
#!/usr/bin/env bash
clean=(env -u SHELLOPTS -u BASH_ENV -u XDG_CONFIG_HOME LC_ALL=C HOME="$SIG_DIR/home" TMPDIR="$SIG_DIR/tmp")
if ((EUID == 0)); then
  exec setpriv --reuid=65534 --regid=65534 --clear-groups "\${clean[@]}" /usr/bin/makepkg "\$@"
fi
exec "\${clean[@]}" /usr/bin/makepkg "\$@"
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
  [[ "$output" == *"keys.openpgp.org failed for the key $B_FPR (HTTP 000, curl exit 28), so the update of this package asks it nothing more"* ]]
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

# Print the key IDs of the signatures of user IDs in key file $1
uid_signers() {
  gpg --homedir "$RING" --batch --list-packets "$1" |
    awk '/^:signature packet:/ { key = $NF } /sigclass 0x1[0-3]/ { print key }'
}

@test "pgp: hands a key with the newest self-signature of its user ID alone" {
  serve keyserver.ubuntu.com "$A_FPR" "$KEYS/a-certified.asc"
  run pgp_collect "$RING" "$AUR" "$OUT" "$A_FPR"
  [ "$status" -eq 0 ]
  [ "$(ring_keys "$RING")" = "$A_FPR" ]
  [ "$(uid_signers "$KEYS/a-certified.asc" | sort)" = "$(printf '%s\n' "${A_FPR: -16}" "${A_FPR: -16}" "${B_FPR: -16}" | sort)" ]
  [ "$(uid_signers "$OUT/$A_FPR.asc")" = "${A_FPR: -16}" ]
}

@test "pgp: refuses an answer that holds another key or a second key" {
  serve keyserver.ubuntu.com "$A_FPR" "$KEYS/b.asc"
  serve keys.openpgp.org "$A_FPR" "$KEYS/b.asc" "$KEYS/a-new.asc"
  serve openpgp.circl.lu "$A_FPR" "$KEYS/a-new.asc"
  run pgp_collect "$RING" "$AUR" "$OUT" "$A_FPR"
  [ "$status" -eq 0 ]
  [ "$(ring_keys "$RING")" = "$A_FPR" ]
  [ "$(wc -l <"$KS_DIR/requests")" -eq 3 ]
  [ "$(cat "$OUT/$A_FPR.asc")" = "$(export_of "$KEYS/a-new.asc" "$A_FPR")" ]
}

# gpg lists and exports key C for the fingerprint of A, which C holds as a subkey
@test "pgp: refuses an answer with a key that holds the fingerprint as a subkey" {
  serve keyserver.ubuntu.com "$A_FPR" "$KEYS/c-holds-a.asc"
  serve keys.openpgp.org "$A_FPR" "$KEYS/c-holds-a.asc" "$KEYS/a-new.asc"
  serve openpgp.circl.lu "$A_FPR" "$KEYS/a-new.asc"
  run pgp_collect "$RING" "$AUR" "$OUT" "$A_FPR"
  [ "$status" -eq 0 ]
  [ "$(ring_keys "$RING")" = "$A_FPR" ]
  [ "$(wc -l <"$KS_DIR/requests")" -eq 3 ]
  [ "$(cat "$OUT/$A_FPR.asc")" = "$(export_of "$KEYS/a-new.asc" "$A_FPR")" ]
}

@test "pgp: names a key as missing when the keyring holds its fingerprint as a subkey of another key" {
  _pgp_ring "$RING"
  gpg --homedir "$RING" --batch --quiet --import "$KEYS/c-holds-a.asc" 2>/dev/null
  run pgp_missing "$RING" "$A_FPR"
  [ "$status" -eq 0 ]
  [ "$output" = "$A_FPR" ]
}

# The gpg stub exits 0 on an import into the keyring and imports nothing
@test "pgp: refuses a key that the import into the keyring leaves out" {
  printf '%s\n' '#!/usr/bin/env bash' \
    "[[ \" \$* \" != *\" --homedir $RING \"*\" --import \"* ]] || { cat >/dev/null; exit 0; }" \
    'exec /usr/bin/gpg "$@"' >"$MOCK_DIR/gpg"
  chmod +x "$MOCK_DIR/gpg"
  _pgp_ring "$RING"
  run pgp_take "$RING" "$A_FPR" "$KEYS/a-new.asc" "$RING.scratch"
  [ "$status" -eq 1 ]
  [ -z "$(ring_keys "$RING")" ]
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

@test "pgp: names a keys/pgp file from which gpg reads no key of its name alone" {
  local file
  printf 'no key\n' >"$TEST_TMPDIR/broken.asc"
  serve keyserver.ubuntu.com "$A_FPR" "$KEYS/a-new.asc"
  for file in "$TEST_TMPDIR/broken.asc" "$KEYS/b.asc"; do
    cp "$file" "$AUR/keys/pgp/$A_FPR.asc"
    run pgp_collect "$RING" "$AUR" "$OUT" "$A_FPR"
    [ "$status" -eq 0 ]
    [[ "$output" == *"keys/pgp/$A_FPR.asc"* ]]
    [ "$(ring_keys "$RING")" = "$A_FPR" ]
  done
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

@test "pgp: refuses a fingerprint other than 40 or 64 uppercase hex digits" {
  local fpr
  for fpr in "${A_FPR,,}" "${V_FPR:0:50}" "${V_FPR,,}"; do
    run pgp_collect "$RING" "$AUR" "$OUT" "$B_FPR" "$fpr"
    [ "$status" -eq 1 ]
    [[ "$output" == *"validpgpkeys holds '$fpr', which is no fingerprint of 40 or 64 uppercase hex digits"* ]]
  done
  [ ! -e "$KS_DIR/requests" ]
}

@test "pgp: takes the key of a 64-digit fingerprint from keys/pgp alone" {
  cp "$KEYS/v.asc" "$AUR/keys/pgp/$V_FPR.asc"
  run pgp_collect "$RING" "$AUR" "$OUT" "$V_FPR"
  [ "$status" -eq 0 ]
  [ "$(ring_keys "$RING")" = "$V_FPR" ]
  [ ! -e "$KS_DIR/requests" ]
  [ -z "$(ls -A "$OUT")" ]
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
  # Under root, bashcov-bats.sh exports a TMPDIR of root, where nobody writes no status file
  TMPDIR=/nonexistent run verify_sources "$SIG_DIR/app" "$SIG_DIR/ring" x86_64 aarch64
  [ "$status" -eq 0 ]
  [[ "$output" == *"app-1.0-x86_64.tar ... Passed"* ]]
  [[ "$output" == *"app-1.0-aarch64.tar ... Passed"* ]]
}

@test "pgp: makepkg passes the signatures of a v5 key and of keys that mix v4 and v5 parts" {
  local key fpr
  use_real_makepkg
  for key in V M5 M4; do
    fpr=${key}_FPR
    make_app "$SIG_DIR/app-$key" "$KEYS/sig-${key,,}" "${!fpr}"
    make_ring "$SIG_DIR/ring-$key" "$KEYS/${key,,}.asc"
  done
  own_sig_dir
  for key in V M5 M4; do
    TMPDIR=/nonexistent run verify_sources "$SIG_DIR/app-$key" "$SIG_DIR/ring-$key" x86_64 aarch64
    [ "$status" -eq 0 ]
    [[ "$output" == *"app-1.0-aarch64.tar ... Passed"* ]]
  done
}

# makepkg looks for the GPGKEY of a BUILDENV with sign in GNUPGHOME, which is the keyring of the check
@test "pgp: makepkg checks the signatures for a user whose makepkg.conf signs packages" {
  use_real_makepkg
  printf 'BUILDENV=(!distcc color !ccache check sign)\nGPGKEY=%s\n' "$B_FPR" >"$SIG_DIR/home/.makepkg.conf"
  make_app "$SIG_DIR/app" "$KEYS/sig-a" "$A_FPR"
  make_ring "$SIG_DIR/ring" "$KEYS/a-new.asc"
  own_sig_dir
  TMPDIR=/nonexistent run verify_sources "$SIG_DIR/app" "$SIG_DIR/ring" x86_64 any
  [ "$status" -eq 0 ]
  [[ "$output" == *"app-1.0-x86_64.tar ... Passed"* ]]
}

@test "pgp: makepkg fails a bad signature of the second arch" {
  use_real_makepkg
  make_app "$SIG_DIR/app" "$KEYS/sig-a" "$A_FPR"
  printf 'swapped build\n' >"$SIG_DIR/app/app-1.0-aarch64.tar"
  write_app_pkgbuild "$SIG_DIR/app" "$A_FPR"
  make_ring "$SIG_DIR/ring" "$KEYS/a-new.asc"
  own_sig_dir
  run verify_sources "$SIG_DIR/app" "$SIG_DIR/ring" x86_64 aarch64
  [ "$status" -eq 1 ]
  [[ "$output" == *"app-1.0-x86_64.tar ... Passed"* ]]
  [[ "$output" == *"app-1.0-aarch64.tar ... FAILED (bad signature from public key"* ]]
}

@test "pgp: makepkg fails a key outside validpgpkeys" {
  use_real_makepkg
  make_app "$SIG_DIR/app" "$KEYS/sig-b" "$A_FPR"
  make_ring "$SIG_DIR/ring" "$KEYS/a-new.asc" "$KEYS/b.asc"
  own_sig_dir
  run verify_sources "$SIG_DIR/app" "$SIG_DIR/ring" x86_64 aarch64
  [ "$status" -eq 1 ]
  [[ "$output" == *"app-1.0-x86_64.tar ... FAILED (invalid public key $B_FPR)"* ]]
}

@test "pgp: makepkg fails a revoked key" {
  use_real_makepkg
  make_app "$SIG_DIR/app" "$KEYS/sig-a" "$A_FPR"
  make_ring "$SIG_DIR/ring" "$KEYS/a-revoked.asc"
  own_sig_dir
  run verify_sources "$SIG_DIR/app" "$SIG_DIR/ring" x86_64 aarch64
  [ "$status" -eq 1 ]
  [[ "$output" == *"app-1.0-x86_64.tar ... FAILED (public key "*" has been revoked)"* ]]
}

@test "pgp: makepkg fails without the key" {
  use_real_makepkg
  make_app "$SIG_DIR/app" "$KEYS/sig-a" "$A_FPR"
  make_ring "$SIG_DIR/ring" "$KEYS/a-old.asc"
  own_sig_dir
  run verify_sources "$SIG_DIR/app" "$SIG_DIR/ring" x86_64 aarch64
  [ "$status" -eq 1 ]
  [[ "$output" == *"app-1.0-x86_64.tar ... FAILED (unknown public key"* ]]
}

@test "pgp: refuses to check a PKGBUILD without arches" {
  run verify_sources "$TEST_TMPDIR" "$RING"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The 'PKGBUILD' lists no arch to check the signatures of"* ]]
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
  demo_remote "$old"
}

# Usage: tagged_demo <source>...; demo 1.0.0 on the AUR for any arch, with the sources, all with
# SKIP, and validpgpkeys=(<A>); its tools are those of signed_demo
tagged_demo() {
  local old="$TEST_TMPDIR/old.PKGBUILD" entry
  create_test_package demo github-release "upstream:
  project: owner/repo
current: '1.0.0'"
  {
    printf '%s\n' pkgname=demo pkgver=1.0.0 pkgrel=1 'pkgdesc="demo"' "arch=('any')" \
      'url="https://example.com"' "license=('MIT')" "validpgpkeys=('$A_FPR')" 'source=('
    for entry; do
      printf '  "%s"\n' "$entry"
    done
    printf ')\nsha256sums=(%s)\n\npackage() {\n  :\n}\n' "$(printf "'SKIP' %.0s" "$@")"
  } >"$old"
  demo_remote "$old"
}

# Put PKGBUILD $1 of demo on the AUR with its .SRCINFO, and write the tools of signed_demo
demo_remote() {
  cp "$TESTS_DIR/helpers/print-srcinfo.sh" "$TEST_TMPDIR/print-srcinfo.sh"
  bash "$TEST_TMPDIR/print-srcinfo.sh" "$1" >"$TEST_TMPDIR/old.SRCINFO"
  make_aur_remote demo "$1" "$TEST_TMPDIR/old.SRCINFO"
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
  [[ "${calls[0]}" =~ ^CARCH=x86_64\ GNUPGHOME=(/[^ ]+/pgp)\ --verifysource\ --nosign\ --ignorearch$ ]]
  local home="${BASH_REMATCH[1]}"
  [ "${calls[1]}" = "CARCH=aarch64 GNUPGHOME=$home --verifysource --nosign --ignorearch" ]
  [ ! -e "$home" ]
  [ ! -e "$TEST_TMPDIR/out/demo/keys" ]
}

# makepkg refuses a PKGBUILD whose arches leave out that of the machine, and the update builds nothing
@test "update-pkg: takes --skippgpcheck and any arch without validpgpkeys" {
  signed_demo x86_64 ""
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/makepkg.log")" = "CARCH= GNUPGHOME= --verifysource --nosign --skippgpcheck --ignorearch" ]
  [ ! -e "$KS_DIR/requests" ]
}

@test "update-pkg: checks an any package once, with the CARCH of makepkg.conf" {
  signed_demo any "$A_FPR"
  serve keyserver.ubuntu.com "$A_FPR" "$KEYS/a-new.asc"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/makepkg.log")" =~ ^CARCH=\ GNUPGHOME=/[^\ ]+/pgp\ --verifysource\ --nosign$ ]]
}

@test "update-pkg: names the keys that no source holds when the check fails" {
  signed_demo x86_64 "$A_FPR $B_FPR $V_FPR"
  serve keyserver.ubuntu.com "$B_FPR" "$KEYS/b.asc"
  export MAKEPKG_FAIL=1
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Checksum or signature verification failed, aborting"* ]]
  [[ "$output" == *"No source holds the key $A_FPR of validpgpkeys: add keys/pgp/$A_FPR.asc to the AUR repository of demo"* ]]
  [[ "$output" == *"add keys/pgp/$V_FPR.asc to the AUR repository of demo"* ]]
  [[ "$output" != *"add keys/pgp/$B_FPR.asc"* ]]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
}

@test "update-pkg: names the keys/pgp file from which gpg reads no key when the check fails" {
  signed_demo x86_64 "$A_FPR"
  printf 'no key\n' >"$TEST_TMPDIR/broken.asc"
  aur_commit_key "$A_FPR" "$TEST_TMPDIR/broken.asc"
  export MAKEPKG_FAIL=1
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" != *"add keys/pgp/$A_FPR.asc"* ]]
  grep -q "^❌ .*keys/pgp/$A_FPR\.asc" <<<"$output"
}

@test "update-pkg: checks the signatures with the key of a 64-digit fingerprint from keys/pgp" {
  signed_demo x86_64 "$V_FPR"
  aur_commit_key "$V_FPR" "$KEYS/v.asc"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [[ "$(cat "$TEST_TMPDIR/makepkg.log")" == *"--verifysource"* ]]
  [[ "$(cat "$TEST_TMPDIR/makepkg.log")" != *"--skippgpcheck"* ]]
  [ ! -e "$TEST_TMPDIR/out/demo/keys" ]
}

@test "update-pkg --prepare: hands over the fetched key as keys/pgp/<fingerprint>.asc" {
  signed_demo x86_64 "$A_FPR"
  serve keyserver.ubuntu.com "$A_FPR" "$KEYS/a-new.asc"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ "$(ls "$TEST_TMPDIR/out/demo/keys/pgp")" = "$A_FPR.asc" ]
  [ "$(cat "$TEST_TMPDIR/out/demo/keys/pgp/$A_FPR.asc")" = "$(export_of "$KEYS/a-new.asc" "$A_FPR")" ]
}

# A git that fetches https://example.com/up.git from KEYS/up and logs the GIT_ALLOW_PROTOCOL and the
# arguments of each such fetch to tag-fetches; other calls go to the git of make_aur_remote, if any
upstream_git() {
  [[ ! -e "$MOCK_DIR/git" ]] || mv "$MOCK_DIR/git" "$MOCK_DIR/git-aur"
  # Each such fetch also logs its options of git -c, its file size limit in KiB, GIT_ALLOC_LIMIT,
  # 1 when SIGXFSZ is ignored, which is bit 24 of SigIgn, and its stall limits to tag-fetch-limits
  cat >"$MOCK_DIR/git" <<EOF
#!/usr/bin/env bash
configs=()
while [[ "\${1:-}" == -c && \$# -ge 2 ]]; do
  configs+=(-c "\$2")
  shift 2
done
if [[ " \$* " == *" fetch "* && " \$* " == *" https://example.com/up.git "* ]]; then
  printf '%s %s\n' "\${GIT_ALLOW_PROTOCOL:-unset}" "\$*" >>"$TEST_TMPDIR/tag-fetches"
  ignored=\$(awk '/^SigIgn:/ { print \$2 }' /proc/\$\$/status)
  echo "\${configs[*]} files=\$(ulimit -f) alloc=\${GIT_ALLOC_LIMIT:-unset} xfsz=\$(((0x\$ignored >> 24) & 1)) stall=\${GIT_HTTP_LOW_SPEED_LIMIT-},\${GIT_HTTP_LOW_SPEED_TIME-}" >>"$TEST_TMPDIR/tag-fetch-limits"
  if [[ -e "$TEST_TMPDIR/shallow-error" && " \$* " == *" --depth "* ]]; then
    cat "$TEST_TMPDIR/shallow-error" >&2
    exit 128
  fi
  if [[ -e "$TEST_TMPDIR/dumb-http" && " \$* " == *" --depth "* ]]; then
    if [[ "\${LC_ALL:-}" == C ]]; then
      echo 'fatal: dumb http transport does not support shallow capabilities' >&2
    else
      echo 'fatal: the refusal of dumb http in the language of the user' >&2
    fi
    exit 128
  fi
  # A whole fetch can write 500 objects of one byte, or wait 10 s, as a server that sends without end
  if [[ -e "$TEST_TMPDIR/whole-fetch" && " \$* " != *" --depth "* ]]; then
    if [[ "\$(cat "$TEST_TMPDIR/whole-fetch")" == flood ]]; then
      for i in {1..500}; do
        printf x >"$TEST_TMPDIR/tag/clone/objects/flood-\$i"
        sleep 0.01
      done
    else
      sleep 10
    fi
    exit 1
  fi
  args=()
  for arg; do
    [[ "\$arg" != https://example.com/up.git ]] || arg="file://$KEYS/up"
    args+=("\$arg")
  done
  GIT_ALLOW_PROTOCOL=file exec /usr/bin/git "\${configs[@]}" "\${args[@]}"
fi
set -- "\${configs[@]}" "\$@"
[[ ! -x "$MOCK_DIR/git-aur" ]] || exec "$MOCK_DIR/git-aur" "\$@"
exec /usr/bin/git "\$@"
EOF
  chmod +x "$MOCK_DIR/git"
}

@test "pgp: lists the signed git sources and the signature files of a .SRCINFO" {
  printf '%s\n' 'pkgbase = demo' \
    $'\tsource = git+https://example.com/a.git#tag=v1?signed' \
    $'\tsource = b::git+https://example.com/b.git?signed#tag=v2' \
    $'\tsource = git+https://example.com/c.git#tag=v3' \
    $'\tsource_aarch64 = git://example.com/d.git#tag=v4?signed' \
    $'\tsource = https://example.com/e.tar.gz?signed' \
    $'\tsource = https://example.com/f.tar.gz.sig' \
    $'\tsource = g.tar.gz.asc::https://example.com/g' \
    $'\tsource_x86_64 = https://example.com/h.tar.gz.sign' \
    '' 'pkgname = demo' >"$TEST_TMPDIR/.SRCINFO"
  run pgp_signed_sources "$TEST_TMPDIR/.SRCINFO"
  [ "$status" -eq 0 ]
  [ "$output" = "git+https://example.com/a.git#tag=v1?signed
b::git+https://example.com/b.git?signed#tag=v2
git://example.com/d.git#tag=v4?signed" ]
  run pgp_signature_files "$TEST_TMPDIR/.SRCINFO"
  [ "$status" -eq 0 ]
  [ "$output" = "https://example.com/f.tar.gz.sig
g.tar.gz.asc::https://example.com/g
https://example.com/h.tar.gz.sign" ]
}

@test "pgp: verifies a signed tag through a fetch without blobs" {
  upstream_git
  make_ring "$RING" "$KEYS/a-new.asc"
  export GIT_HTTP_LOW_SPEED_LIMIT=0 GIT_HTTP_LOW_SPEED_TIME=0
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=v1.1.0?signed" "$B_FPR" "$A_FPR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"The tag v1.1.0 of https://example.com/up.git has a good signature of the key $A_FPR"* ]]
  [ "$(cat "$TEST_TMPDIR/tag-fetches")" = "https -C $TEST_TMPDIR/tag/clone fetch --quiet --depth 1 --filter=blob:none --no-tags -- https://example.com/up.git +refs/tags/v1.1.0:refs/tags/v1.1.0" ]
  # A server can send any pack whatever the filter asks, so the fetch takes the limits of verify
  [ "$(cat "$TEST_TMPDIR/tag-fetch-limits")" = "-c pack.threads=1 -c core.bigFileThreshold=16m -c fetch.unpackLimit=1 files=2097152 alloc=2147483648 xfsz=1 stall=102400,60" ]
  [ "$(git -C "$TEST_TMPDIR/tag/clone" cat-file -t v1.1.0)" = tag ]
  git -C "$TEST_TMPDIR/tag/clone" cat-file --batch-all-objects --batch-check 2>/dev/null >"$TEST_TMPDIR/objects"
  [ "$(awk '$2 == "commit"' "$TEST_TMPDIR/objects" | wc -l)" -eq 1 ]
  [ -z "$(awk '$2 == "blob"' "$TEST_TMPDIR/objects")" ]
}

# Helper: a reference-transaction hook in directory $1 that fails every change of a ref
failing_hook() {
  mkdir -p "$1"
  printf '#!/bin/sh\nexit 1\n' >"$1/reference-transaction"
  chmod +x "$1/reference-transaction"
}

@test "pgp: verifies a signed tag past the git config of the user in GIT_CONFIG_COUNT" {
  upstream_git
  make_ring "$RING" "$KEYS/a-new.asc"
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=url.file:///nonexistent/.insteadOf GIT_CONFIG_VALUE_0=file:// \
    run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=v1.1.0?signed" "$A_FPR"
  [ "$status" -eq 0 ]
}

@test "pgp: runs no hook that GIT_CONFIG_COUNT names in the fetch of a signed tag" {
  upstream_git
  make_ring "$RING" "$KEYS/a-new.asc"
  failing_hook "$TEST_TMPDIR/hooks"
  GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0="$TEST_TMPDIR/hooks" \
    run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=v1.1.0?signed" "$A_FPR"
  [ "$status" -eq 0 ]
}

# git hands the options of git -c to the command of an alias in this variable
@test "pgp: runs no hook that GIT_CONFIG_PARAMETERS names in the fetch of a signed tag" {
  upstream_git
  make_ring "$RING" "$KEYS/a-new.asc"
  failing_hook "$TEST_TMPDIR/hooks"
  GIT_CONFIG_PARAMETERS="'core.hooksPath'='$TEST_TMPDIR/hooks'" \
    run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=v1.1.0?signed" "$A_FPR"
  [ "$status" -eq 0 ]
}

@test "pgp: runs no hook of GIT_TEMPLATE_DIR in the fetch of a signed tag" {
  upstream_git
  make_ring "$RING" "$KEYS/a-new.asc"
  failing_hook "$TEST_TMPDIR/template/hooks"
  export GIT_TEMPLATE_DIR="$TEST_TMPDIR/template"
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=v1.1.0?signed" "$A_FPR"
  [ "$status" -eq 0 ]
  # The fetch of the whole tag goes into a new repository
  : >"$TEST_TMPDIR/dumb-http"
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=v1.1.0?signed" "$A_FPR"
  [ "$status" -eq 0 ]
}

@test "pgp: fetches the whole tag when the server has no shallow fetch" {
  upstream_git
  : >"$TEST_TMPDIR/dumb-http"
  make_ring "$RING" "$KEYS/a-new.asc"
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=v1.1.0?signed" "$A_FPR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"The tag v1.1.0 of https://example.com/up.git has a good signature of the key $A_FPR"* ]]
  [ "$(wc -l <"$TEST_TMPDIR/tag-fetch-limits")" -eq 2 ]
  [ "$(sort -u "$TEST_TMPDIR/tag-fetch-limits" | wc -l)" -eq 1 ]
  [[ "$(tail -n 1 "$TEST_TMPDIR/tag-fetches")" != *"--depth"* ]]
}

# git translates its errors, and the user locale names another language
@test "pgp: finds the refusal of dumb http under a locale of the user" {
  upstream_git
  : >"$TEST_TMPDIR/dumb-http"
  make_ring "$RING" "$KEYS/a-new.asc"
  LC_ALL=C.UTF-8 run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=v1.1.0?signed" "$A_FPR"
  [ "$status" -eq 0 ]
  [ "$(wc -l <"$TEST_TMPDIR/tag-fetches")" -eq 2 ]
}

@test "pgp: fetches no whole history after another failure of the shallow fetch" {
  upstream_git
  echo 'fatal: unable to access the server' >"$TEST_TMPDIR/shallow-error"
  make_ring "$RING" "$KEYS/a-new.asc"
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=v1.1.0?signed" "$A_FPR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Could not fetch the tag v1.1.0 of https://example.com/up.git"* ]]
  [ "$(wc -l <"$TEST_TMPDIR/tag-fetches")" -eq 1 ]
}

# Dumb http writes a file per object, which takes a block of the disk, and ulimit -f caps each file alone
@test "pgp: stops the whole fetch when the repository passes the limit of one source" {
  local count
  upstream_git
  : >"$TEST_TMPDIR/dumb-http"
  echo flood >"$TEST_TMPDIR/whole-fetch"
  make_ring "$RING" "$KEYS/a-new.asc"
  SOURCE_FILE_MAX=65536 run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=v1.1.0?signed" "$A_FPR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The fetch of the tag v1.1.0 of https://example.com/up.git passes the limit of 2 GiB of one source"* ]]
  count=$(find "$TEST_TMPDIR/tag/clone/objects" -name 'flood-*' | wc -l)
  [ "$count" -lt 500 ]
  sleep 0.5
  [ "$(find "$TEST_TMPDIR/tag/clone/objects" -name 'flood-*' | wc -l)" -eq "$count" ]
}

@test "pgp: verifies the tag of a SHA-1 repository under a SHA-256 default of the user" {
  upstream_git
  make_ring "$RING" "$KEYS/a-new.asc"
  export GIT_DEFAULT_HASH=sha256
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=v1.1.0?signed" "$A_FPR"
  [ "$status" -eq 0 ]
  # The fetch of the whole tag goes into a new repository
  : >"$TEST_TMPDIR/dumb-http"
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=v1.1.0?signed" "$A_FPR"
  [ "$status" -eq 0 ]
}

@test "pgp: stops the whole fetch at its time limit" {
  upstream_git
  : >"$TEST_TMPDIR/dumb-http"
  echo stall >"$TEST_TMPDIR/whole-fetch"
  make_ring "$RING" "$KEYS/a-new.asc"
  SECONDS=0
  GIT_FETCH_SECONDS=1 run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=v1.1.0?signed" "$A_FPR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The fetch timed out after 1 s"* ]]
  [ "$SECONDS" -lt 10 ]
}

@test "pgp: verifies a signed tag when upstream has a branch of the same name" {
  local up="$TEST_TMPDIR/same-up" ug=(/usr/bin/git -c user.name=up -c user.email=up@example.invalid -c commit.gpgsign=false)
  /usr/bin/git clone -q --bare "$KEYS/up" "$up"
  "${ug[@]}" clone -q "$up" "$TEST_TMPDIR/same-work"
  GNUPGHOME="$KEYS/sign" "${ug[@]}" -C "$TEST_TMPDIR/same-work" tag -s -u "$A_FPR" -m 'release same' same
  end_agent "$KEYS/sign"
  "${ug[@]}" -C "$TEST_TMPDIR/same-work" commit -q --allow-empty -m 'branch commit'
  "${ug[@]}" -C "$TEST_TMPDIR/same-work" push -q origin HEAD:refs/heads/same refs/tags/same
  /usr/bin/git -C "$up" config uploadpack.allowFilter true
  # Every git call reads the local upstream for the https remote
  [[ ! -e "$MOCK_DIR/git" ]] || mv "$MOCK_DIR/git" "$MOCK_DIR/git-aur"
  cat >"$MOCK_DIR/git" <<EOF
#!/usr/bin/env bash
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$up.insteadOf" GIT_CONFIG_VALUE_0=https://example.com/up.git
[[ -z "\${GIT_ALLOW_PROTOCOL:-}" ]] || export GIT_ALLOW_PROTOCOL="\$GIT_ALLOW_PROTOCOL:file"
[[ ! -x "$MOCK_DIR/git-aur" ]] || exec "$MOCK_DIR/git-aur" "\$@"
exec /usr/bin/git "\$@"
EOF
  chmod +x "$MOCK_DIR/git"
  make_ring "$RING" "$KEYS/a-new.asc"
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=same?signed" "$A_FPR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"The tag same of https://example.com/up.git has a good signature of the key $A_FPR"* ]]
}

@test "pgp: reads the signed tag of both forms of a source" {
  upstream_git
  make_ring "$RING" "$KEYS/a-new.asc"
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "up::git+https://example.com/up.git?signed#tag=v1.1.0" "$A_FPR"
  [ "$status" -eq 0 ]
  [[ "$output" == *"The tag v1.1.0 of https://example.com/up.git has a good signature"* ]]
}

@test "pgp: fails a tag signed by a key outside validpgpkeys" {
  upstream_git
  make_ring "$RING" "$KEYS/a-new.asc" "$KEYS/b.asc"
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=b-1.1.0?signed" "$A_FPR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The tag b-1.1.0 of https://example.com/up.git fails the signature check: invalid public key $B_FPR"* ]]
}

@test "pgp: fails a tag without a signature" {
  upstream_git
  make_ring "$RING" "$KEYS/a-new.asc"
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=unsigned-1.1.0?signed" "$A_FPR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The tag unsigned-1.1.0 of https://example.com/up.git fails the signature check: no signature found"* ]]
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=plain-1.1.0?signed" "$A_FPR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The tag plain-1.1.0 of https://example.com/up.git fails the signature check: no signature found"* ]]
}

@test "pgp: fails a tag whose signature does not match it" {
  upstream_git
  make_ring "$RING" "$KEYS/a-new.asc"
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=bad-1.1.0?signed" "$A_FPR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The tag bad-1.1.0 of https://example.com/up.git fails the signature check: bad signature from public key "* ]]
}

@test "pgp: fails a tag named by the id of a commit, which makepkg reads as the commit" {
  local id
  upstream_git
  make_ring "$RING" "$KEYS/a-new.asc"
  id=$(git -C "$KEYS/up" rev-parse HEAD)
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=$id?signed" "$A_FPR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The tag $id of https://example.com/up.git fails the signature check"* ]]
}

@test "pgp: fails a signed tag whose object names another tag" {
  upstream_git
  make_ring "$RING" "$KEYS/a-new.asc"
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=forged-1.1.0?signed" "$A_FPR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The tag forged-1.1.0 of https://example.com/up.git holds the tag v1.1.0"* ]]
  [[ "$output" != *"good signature"* ]]
}

@test "pgp: fails a tag with an X.509 signature and runs no X.509 verifier" {
  upstream_git
  make_ring "$RING" "$KEYS/a-new.asc"
  cat >"$MOCK_DIR/gpgsm" <<EOF
#!/usr/bin/env bash
touch "$TEST_TMPDIR/gpgsm-ran"
printf '[GNUPG:] NEWSIG\n[GNUPG:] GOODSIG 0123456789ABCDEF Leaf\n[GNUPG:] VALIDSIG $A_FPR\n'
EOF
  chmod +x "$MOCK_DIR/gpgsm"
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=x509-1.1.0?signed" "$A_FPR"
  [ "$status" -eq 1 ]
  [ ! -e "$TEST_TMPDIR/gpgsm-ran" ]
}

@test "pgp: refuses an empty tag and one that git would read as an option" {
  upstream_git
  make_ring "$RING" "$KEYS/a-new.asc"
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=?signed" "$A_FPR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"git+https://example.com/up.git#tag=?signed names no tag that git can fetch"* ]]
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=-v1.1.0?signed" "$A_FPR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"names no tag that git can fetch"* ]]
  [ ! -e "$TEST_TMPDIR/tag-fetches" ]
}

@test "pgp: fails a tag of a revoked key" {
  upstream_git
  make_ring "$RING" "$KEYS/a-revoked.asc"
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=v1.1.0?signed" "$A_FPR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"fails the signature check: public key "*" has been revoked"* ]]
}

@test "pgp: names an unknown key of a tag" {
  upstream_git
  make_ring "$RING"
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=v1.1.0?signed" "$A_FPR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"fails the signature check: unknown public key "* ]]
}

@test "pgp: stops at a signed commit, branch or default branch" {
  upstream_git
  make_ring "$RING" "$KEYS/a-new.asc"
  local id
  id=$(git -C "$KEYS/up" rev-parse HEAD)
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#commit=$id?signed" "$A_FPR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"git+https://example.com/up.git#commit=$id?signed: aurtomator checks the signatures of tags alone, not of commit=$id"* ]]
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#branch=main?signed" "$A_FPR"
  [[ "$output" == *"not of branch=main"* ]]
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git?signed" "$A_FPR"
  [[ "$output" == *"not of the default branch"* ]]
  [ ! -e "$TEST_TMPDIR/tag-fetches" ]
}

@test "pgp: fetches a signed tag over https alone" {
  upstream_git
  make_ring "$RING" "$KEYS/a-new.asc"
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git://example.com/up.git#tag=v1.1.0?signed" "$A_FPR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"git://example.com/up.git#tag=v1.1.0?signed: aurtomator fetches git tags over https alone"* ]]
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+file://$KEYS/up#tag=v1.1.0?signed" "$A_FPR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"aurtomator fetches git tags over https alone"* ]]
  [ ! -e "$TEST_TMPDIR/tag-fetches" ]
}

@test "pgp: reports a tag that the fetch does not find" {
  upstream_git
  make_ring "$RING" "$KEYS/a-new.asc"
  run pgp_verify_tag "$RING" "$TEST_TMPDIR/tag" "git+https://example.com/up.git#tag=v9.9.9?signed" "$A_FPR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Could not fetch the tag v9.9.9 of https://example.com/up.git"* ]]
}

@test "update-pkg: checks a signed tag in a PKGBUILD whose checksums are all SKIP" {
  # shellcheck disable=SC2016
  tagged_demo 'git+https://example.com/up.git#tag=v${pkgver}?signed'
  upstream_git
  serve keyserver.ubuntu.com "$A_FPR" "$KEYS/a-new.asc"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [[ "$output" == *"The tag v1.1.0 of https://example.com/up.git has a good signature of the key $A_FPR"* ]]
  [ "$(wc -l <"$TEST_TMPDIR/tag-fetches")" -eq 1 ]
  [ ! -e "$TEST_TMPDIR/makepkg.log" ]
  [ "$(ls "$TEST_TMPDIR/out/demo/keys/pgp")" = "$A_FPR.asc" ]
}

@test "update-pkg: stops at a tag that fails its signature check" {
  # shellcheck disable=SC2016
  tagged_demo 'git+https://example.com/up.git#tag=v${pkgver}?signed'
  upstream_git
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The tag v1.1.0 of https://example.com/up.git fails the signature check: unknown public key"* ]]
  [[ "$output" == *"No source holds the key $A_FPR of validpgpkeys: add keys/pgp/$A_FPR.asc to the AUR repository of demo"* ]]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
}

@test "update-pkg: stops at signature files in a PKGBUILD whose checksums are all SKIP" {
  # shellcheck disable=SC2016
  tagged_demo 'git+https://example.com/up.git#tag=v${pkgver}' 'https://example.com/demo-${pkgver}.tar.gz.sig'
  upstream_git
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"demo has signature files and 'SKIP' checksums alone, which aurtomator checks only beside real checksums: run 'updpkgsums' and push the 'PKGBUILD' with its checksums to the AUR"* ]]
  [ ! -e "$TEST_TMPDIR/tag-fetches" ]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
}

@test "update-pkg: asks no keyserver for a SKIP PKGBUILD without signed sources" {
  # shellcheck disable=SC2016
  tagged_demo 'git+https://example.com/up.git#tag=v${pkgver}'
  upstream_git
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$KS_DIR/requests" ]
  [ "$(wc -l <"$TEST_TMPDIR/tag-fetches")" -eq 1 ]
}

# Usage: git_demo <source> <sha256sum> [<line>]; demo 1.0.0 on the AUR for any arch, with the git source, its
# checksum and the line; its tools are those of signed_demo
git_demo() {
  local old="$TEST_TMPDIR/old.PKGBUILD"
  create_test_package demo github-release "upstream:
  project: owner/repo
current: '1.0.0'"
  printf '%s\n' pkgname=demo pkgver=1.0.0 pkgrel=1 'pkgdesc="demo"' "arch=('any')" \
    'url="https://example.com"' "license=('MIT')" ${3:+"$3"} "source=(\"$1\")" \
    "sha256sums=('$2')" '' 'package() {' '  :' '}' >"$old"
  demo_remote "$old"
}

# Usage: hashed_tag_demo <source> [<line>]; git_demo with a real checksum; updpkgsums clones the source
# into SRCDEST as makepkg does, and makepkg passes
hashed_tag_demo() {
  git_demo "$1" "$(printf '1%.0s' {1..64})" "${2:-}"
  serve keyserver.ubuntu.com "$A_FPR" "$KEYS/a-new.asc"
  cat >"$MOCK_DIR/updpkgsums" <<EOF
#!/usr/bin/env bash
exec /usr/bin/git clone -q --mirror "file://$KEYS/up" "\$SRCDEST/up"
EOF
}

@test "update-pkg: pushes a signed git tag beside a real checksum" {
  # shellcheck disable=SC2016
  hashed_tag_demo 'git+https://example.com/up.git#tag=v${pkgver}?signed' "validpgpkeys=('$A_FPR')"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" log -1 --format=%s)" = "1.1.0 release from github-release" ]
}

# makepkg --verifysource passes such a tag, and the build stops at it
@test "update-pkg: stops at a signed tag of another name beside a real checksum" {
  # shellcheck disable=SC2016
  hashed_tag_demo 'git+https://example.com/up.git#tag=forged-${pkgver}?signed' "validpgpkeys=('$A_FPR')"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"The tag forged-1.1.0 of https://example.com/up.git holds the tag v1.1.0"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "update-pkg: stops at an unsigned source whose tag object names another tag" {
  # shellcheck disable=SC2016
  hashed_tag_demo 'src::git+https://example.com/up.git#tag=forged-${pkgver}'
  sed -i 's,SRCDEST/up",SRCDEST/src",' "$MOCK_DIR/updpkgsums"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"The tag forged-1.1.0 of https://example.com/up.git holds the tag v1.1.0"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "update-pkg: finds the clone of a git source whose URL ends in a slash" {
  # shellcheck disable=SC2016
  hashed_tag_demo 'git+https://example.com/up.git/#tag=v${pkgver}'
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" log -1 --format=%s)" = "1.1.0 release from github-release" ]
}

@test "update-pkg: stops at a git source whose clone it cannot read" {
  # shellcheck disable=SC2016
  hashed_tag_demo 'git+https://example.com/up.git#tag=v${pkgver}'
  printf '#!/usr/bin/env bash\nexit 0\n' >"$MOCK_DIR/updpkgsums"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"Could not read the tag v1.1.0 of https://example.com/up.git"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "update-pkg: pushes a SKIP source whose tag object names its tag" {
  # shellcheck disable=SC2016
  git_demo 'git+https://example.com/up.git#tag=v${pkgver}' SKIP
  upstream_git
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" log -1 --format=%s)" = "1.1.0 release from github-release" ]
}

@test "update-pkg: stops at a SKIP source whose tag object names another tag" {
  # shellcheck disable=SC2016
  git_demo 'git+https://example.com/up.git#tag=forged-${pkgver}' SKIP
  upstream_git
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  [ "$status" -eq 1 ]
  [[ "$output" == *"The tag forged-1.1.0 of https://example.com/up.git holds the tag v1.1.0"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$AUR_BASE" ]
}

@test "pgp: git_tag_check fetches nothing from a silent host" {
  upstream_git
  keep_host_memory example.com
  run git_tag_check 'git+https://example.com/up.git#tag=v1.1.0' "$TEST_TMPDIR/tag"
  [ "$status" -eq 1 ]
  [[ "$output" == *"example.com did not answer earlier in this run"* ]]
  [ ! -e "$TEST_TMPDIR/tag-fetches" ]
}

@test "pgp: git_tag_check records a failed fetch in the host memory" {
  upstream_git
  keep_host_memory
  run git_tag_check 'git+https://example.com/up.git#tag=v9.9.9' "$TEST_TMPDIR/tag"
  [ "$status" -eq 1 ]
  [ "$(cat "$AURTOMATOR_HOSTS_DIR/failed")" = https://example.com/up.git ]
  [ ! -s "$AURTOMATOR_HOSTS_DIR/request" ]
}

@test "update-pkg --prepare: hands over no SKIP source whose tag object names another tag" {
  # shellcheck disable=SC2016
  git_demo 'git+https://example.com/up.git#tag=forged-${pkgver}' SKIP
  upstream_git
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The tag forged-1.1.0 of https://example.com/up.git holds the tag v1.1.0"* ]]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
}

@test "update-pkg --prepare: checks the tag name of a signed SKIP source without validpgpkeys" {
  # shellcheck disable=SC2016
  git_demo 'git+https://example.com/up.git#tag=forged-${pkgver}?signed' SKIP
  upstream_git
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The tag forged-1.1.0 of https://example.com/up.git holds the tag v1.1.0"* ]]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
}

@test "update-pkg --prepare: stops at a SKIP source at a tag over another protocol than https" {
  # shellcheck disable=SC2016
  git_demo 'git://example.com/up.git#tag=v${pkgver}' SKIP
  upstream_git
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 1 ]
  [[ "$output" == *"git://example.com/up.git#tag=v1.1.0: aurtomator fetches git tags over https alone, so use an https URL"* ]]
  [ ! -e "$TEST_TMPDIR/out/demo" ]
}

@test "update-pkg --prepare: fetches nothing for a SKIP source without a tag" {
  git_demo 'git://example.com/up.git#branch=main' SKIP
  upstream_git
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/tag-fetches" ]
}

# Prepares demo 1.1.0 of signed_demo into PREPARED, with the key of A that keyserver.ubuntu.com
# serves as file $1
prepare_signed() {
  serve keyserver.ubuntu.com "$A_FPR" "$1"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  PREPARED="$TEST_TMPDIR/out/demo"
}

# Print the colon listing of the key of fingerprint $2 that file $1 holds
listed_key() {
  local home
  home=$(mktemp -d "$TEST_TMPDIR/ref-XXXXXX")
  chmod 0700 "$home"
  printf 'no-autostart\n' >"$home/gpg.conf"
  gpg --homedir "$home" --batch --no-tty --quiet --import "$1" 2>/dev/null
  gpg --homedir "$home" --batch --no-tty --with-colons --list-keys "$2" 2>/dev/null
}

@test "publish-pkg: commits the handed over key beside PKGBUILD" {
  signed_demo x86_64 "$A_FPR"
  prepare_signed "$KEYS/a-new.asc"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [[ "$output" == *"Committing the key $A_FPR as keys/pgp/$A_FPR.asc"* ]]
  [ "$(git -C "$AUR_REMOTE" log -1 --format=%s)" = "1.1.0 release from github-release" ]
  [ "$(git -C "$AUR_REMOTE" diff-tree --no-commit-id --name-only -r HEAD | LC_ALL=C sort)" = ".SRCINFO
PKGBUILD
keys/pgp/$A_FPR.asc" ]
  [ "$(git -C "$AUR_REMOTE" show "HEAD:keys/pgp/$A_FPR.asc")" = "$(export_of "$KEYS/a-new.asc" "$A_FPR")" ]
  [ "$(git -C "$AUR_REMOTE" ls-tree HEAD -- "keys/pgp/$A_FPR.asc" | cut -d' ' -f1)" = 100644 ]
}

@test "publish-pkg: refuses a key file whose fingerprint is not in validpgpkeys" {
  signed_demo x86_64 "$A_FPR"
  prepare_signed "$KEYS/a-new.asc"
  local head
  head=$(git -C "$AUR_REMOTE" rev-parse HEAD)
  cp "$KEYS/b.asc" "$PREPARED/keys/pgp/$B_FPR.asc"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The prepared keys/pgp/$B_FPR.asc is no key of validpgpkeys"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$head" ]
}

@test "publish-pkg: commits the key files byte for byte without gpg" {
  signed_demo x86_64 "$A_FPR"
  prepare_signed "$KEYS/a-new.asc"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$@" >>%q\nexit 2\n' "$TEST_TMPDIR/gpg-args" >"$MOCK_DIR/gpg"
  chmod +x "$MOCK_DIR/gpg"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse "HEAD:keys/pgp/$A_FPR.asc")" = "$(git hash-object "$PREPARED/keys/pgp/$A_FPR.asc")" ]
  [ ! -e "$TEST_TMPDIR/gpg-args" ]
}

@test "verify-pkg: refuses a key file that is not its key of validpgpkeys alone" {
  signed_demo x86_64 "$A_FPR"
  prepare_signed "$KEYS/a-new.asc"
  cp "$KEYS/b.asc" "$PREPARED/keys/pgp/$A_FPR.asc"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The prepared keys/pgp/$A_FPR.asc is not the key $A_FPR alone"* ]]
  cat "$KEYS/c-holds-a.asc" "$KEYS/a-new.asc" >"$PREPARED/keys/pgp/$A_FPR.asc"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The prepared keys/pgp/$A_FPR.asc is not the key $A_FPR alone"* ]]
  cp "$KEYS/a-new.asc" "$PREPARED/keys/pgp/$A_FPR.asc"
  cp "$KEYS/b.asc" "$PREPARED/keys/pgp/$B_FPR.asc"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The prepared keys/pgp/$B_FPR.asc is no key of validpgpkeys"* ]]
}

@test "publish-pkg: refuses a prepared key file of another name, a link, or under a link" {
  signed_demo x86_64 "$A_FPR"
  prepare_signed "$KEYS/a-new.asc"
  local head keys="$PREPARED/keys/pgp"
  head=$(git -C "$AUR_REMOTE" rev-parse HEAD)
  cp "$keys/$A_FPR.asc" "$TEST_TMPDIR/a.asc"
  mv "$keys/$A_FPR.asc" "$keys/${A_FPR,,}.asc"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The prepared keys/pgp/${A_FPR,,}.asc is no regular file named by a fingerprint of 40 or 64 uppercase hex digits"* ]]
  rm "$keys/${A_FPR,,}.asc"
  ln -s "$TEST_TMPDIR/a.asc" "$keys/$A_FPR.asc"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The prepared keys/pgp/$A_FPR.asc is no regular file named by a fingerprint"* ]]
  rm "$keys/$A_FPR.asc"
  mkdir "$TEST_TMPDIR/elsewhere"
  cp "$TEST_TMPDIR/a.asc" "$TEST_TMPDIR/elsewhere/$A_FPR.asc"
  rmdir "$keys"
  ln -s "$TEST_TMPDIR/elsewhere" "$keys"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The prepared keys/ or keys/pgp/ is a link"* ]]
  [ "$(git -C "$AUR_REMOTE" rev-parse HEAD)" = "$head" ]
}

@test "verify-pkg: hands publish-pkg each key merged with its AUR copy" {
  signed_demo x86_64 "$A_FPR"
  aur_commit_key "$A_FPR" "$KEYS/a-revoked.asc"
  prepare_signed "$KEYS/a-new.asc"
  # The AUR copy holds all that the server has, and a hostile prepare hands over the key without
  # its revocation, which the next attempt of the run takes again
  [ ! -e "$PREPARED/keys" ]
  mkdir -p "$PREPARED/keys/pgp"
  cp "$KEYS/a-new.asc" "$PREPARED/keys/pgp/$A_FPR.asc"
  cp -R "$PREPARED" "$TEST_TMPDIR/next"
  # The .SRCINFO of this fixture lists no checksums, so verify stops at them after the keys
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  listed_key "$PREPARED/keys/pgp/$A_FPR.asc" "$A_FPR" >"$TEST_TMPDIR/listed"
  [ "$(awk -F: '$1 == "pub" { print $2 }' "$TEST_TMPDIR/listed")" = r ]
  [ "$(grep -c '^sub:' "$TEST_TMPDIR/listed")" -eq 1 ]
  run "$TEST_TMPDIR/scripts/publish-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse "HEAD:keys/pgp/$A_FPR.asc")" = "$(git hash-object "$PREPARED/keys/pgp/$A_FPR.asc")" ]
  # The head holds the merge, which verify hands over for the publish of the next attempt
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$TEST_TMPDIR/next"
  [[ "$output" == *"The AUR has demo 1.1.0 already"* ]]
  run "$TEST_TMPDIR/scripts/publish-pkg.sh" demo 1.1.0 "$TEST_TMPDIR/next"
  [ "$status" -eq 4 ]
}

@test "publish-pkg: sees an earlier attempt that pushed the key" {
  signed_demo x86_64 "$A_FPR"
  prepare_signed "$KEYS/a-new.asc"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 4 ]

  # A head without the key holds another state than the prepared files
  local work="$TEST_TMPDIR/aur-work-demo"
  git -C "$work" fetch -q "$AUR_REMOTE" master
  git -C "$work" reset -q --hard FETCH_HEAD
  git -C "$work" rm -q "keys/pgp/$A_FPR.asc"
  git -C "$work" -c user.name=aur -c user.email=aur@example.invalid \
    -c commit.gpgsign=false commit -qm "drop the key"
  git -C "$work" push -q "$AUR_REMOTE" master
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 3 ]
  [[ "$output" == *"The AUR repo of demo moved from"* ]]
}

@test "verify-pkg: sees an earlier attempt that pushed the key" {
  signed_demo x86_64 "$A_FPR"
  prepare_signed "$KEYS/a-new.asc"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  # The head holds the prepared files, so verify goes on to the checksums of the version the AUR has
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [[ "$output" != *"unbound variable"* ]]
  [[ "$output" != *"moved from"* ]]
  [[ "$output" == *"The AUR has demo 1.1.0 already"* ]]

  local work="$TEST_TMPDIR/aur-work-demo" blob
  blob=$(git -C "$AUR_REMOTE" rev-parse "HEAD:keys/pgp/$A_FPR.asc")
  git -C "$work" fetch -q "$AUR_REMOTE" master
  git -C "$work" reset -q --hard FETCH_HEAD
  git -C "$work" rm -q "keys/pgp/$A_FPR.asc"
  git -C "$work" -c user.name=aur -c user.email=aur@example.invalid \
    -c commit.gpgsign=false commit -qm "drop the key"
  git -C "$work" push -q "$AUR_REMOTE" master
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 3 ]
  [[ "$output" == *"The AUR repo of demo moved from"* ]]

  # A link whose target is the bytes of the key holds another state than the prepared files
  git -C "$work" update-index --add --cacheinfo "120000,$blob,keys/pgp/$A_FPR.asc"
  git -C "$work" -c user.name=aur -c user.email=aur@example.invalid \
    -c commit.gpgsign=false commit -qm "link the key"
  git -C "$work" push -q "$AUR_REMOTE" master
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 3 ]
  [[ "$output" == *"The AUR repo of demo moved from"* ]]
}

# update-pkg hands over no key of 64 digits, since such keys come from keys/pgp alone
@test "publish-pkg and verify-pkg: take a prepared key file of a 64-digit fingerprint" {
  signed_demo x86_64 "$V_FPR"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0 --prepare "$TEST_TMPDIR/out"
  [ "$status" -eq 0 ]
  PREPARED="$TEST_TMPDIR/out/demo"
  mkdir -p "$PREPARED/keys/pgp"
  cp "$KEYS/v.asc" "$PREPARED/keys/pgp/$V_FPR.asc"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  [ "$(git -C "$AUR_REMOTE" rev-parse "HEAD:keys/pgp/$V_FPR.asc")" = "$(git hash-object "$PREPARED/keys/pgp/$V_FPR.asc")" ]
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [[ "$output" != *"moved from"* ]]
  [[ "$output" == *"The AUR has demo 1.1.0 already"* ]]
}

@test "verify-pkg: sees no earlier attempt in prepared keys/ or keys/pgp/ that is a link" {
  signed_demo x86_64 "$A_FPR"
  prepare_signed "$KEYS/a-new.asc"
  run publish_pkg demo 1.1.0 "$PREPARED"
  [ "$status" -eq 0 ]
  cp -R "$PREPARED" "$TEST_TMPDIR/second"
  mv "$PREPARED/keys/pgp" "$TEST_TMPDIR/pgp"
  ln -s "$TEST_TMPDIR/pgp" "$PREPARED/keys/pgp"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$PREPARED"
  [ "$status" -eq 3 ]
  [[ "$output" == *"The AUR repo of demo moved from"* ]]
  mv "$TEST_TMPDIR/second/keys" "$TEST_TMPDIR/keys"
  ln -s "$TEST_TMPDIR/keys" "$TEST_TMPDIR/second/keys"
  run "$TEST_TMPDIR/scripts/verify-pkg.sh" demo 1.1.0 "$TEST_TMPDIR/second"
  [ "$status" -eq 3 ]
  [[ "$output" == *"The AUR repo of demo moved from"* ]]
}

@test "update-pkg: commits the fetched key in a local push" {
  signed_demo x86_64 "$A_FPR"
  serve keyserver.ubuntu.com "$A_FPR" "$KEYS/a-new.asc"
  run "$TEST_TMPDIR/scripts/update-pkg.sh" demo 1.1.0
  [ "$status" -eq 0 ]
  [[ "$output" == *"Committing the key $A_FPR as keys/pgp/$A_FPR.asc"* ]]
  [ "$(git -C "$AUR_REMOTE" diff-tree --no-commit-id --name-only -r HEAD | LC_ALL=C sort)" = ".SRCINFO
PKGBUILD
keys/pgp/$A_FPR.asc" ]
  [ "$(git -C "$AUR_REMOTE" show "HEAD:keys/pgp/$A_FPR.asc")" = "$(export_of "$KEYS/a-new.asc" "$A_FPR")" ]
}

# Writes of gpg past 1 KiB fail, as on a full disk
@test "pgp: ends with the error of gpg and asks no keyserver when gpg cannot write a keyring" {
  printf '%s\n' '#!/usr/bin/env bash' "trap '' XFSZ" 'ulimit -f 1' 'exec /usr/bin/gpg "$@"' >"$MOCK_DIR/gpg"
  chmod +x "$MOCK_DIR/gpg"
  cp "$KEYS/a-new.asc" "$AUR/keys/pgp/$A_FPR.asc"
  serve keyserver.ubuntu.com "$A_FPR" "$KEYS/a-new.asc"
  run pgp_collect "$RING" "$AUR" "$OUT" "$A_FPR"
  [ "$status" -eq 1 ]
  [[ "$output" == *"File too large"* ]]
  [ ! -s "$KS_DIR/requests" ]
}
