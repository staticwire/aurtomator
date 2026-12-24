#!/usr/bin/env bats

# Tests of the GPG steps of setup.sh and of commit signing, with real gpg keys

load helpers/setup.sh
bats_require_minimum_version 1.5.0

# Print the primary fingerprint of the key of user ID $1
key_fpr() {
  gpg --batch --with-colons --list-keys "$1" | awk -F: '$1 == "fpr" { print $10; exit }'
}

# End the agent of keyring $1 and remove its socket directory, which gpg makes under /run/user
end_ring() {
  gpgconf --homedir "$1" --kill all 2>/dev/null || true
  [[ "$(gpgconf --homedir "$1" --list-dirs socketdir)" == "$1" ]] ||
    gpgconf --homedir "$1" --remove-socketdir 2>/dev/null || true
}

# The keys are generated once per file, and every test gets a copy of the
# keyring
setup_file() {
  export GNUPGHOME="$BATS_FILE_TMPDIR/gnupg"
  mkdir -m 0700 "$GNUPGHOME"
  echo "allow-loopback-pinentry" >"$GNUPGHOME/gpg-agent.conf"

  # Generate master key + signing subkey WITHOUT passphrase
  gpg --batch --gen-key <<GPGEOF
%no-protection
Key-Type: eddsa
Key-Curve: ed25519
Subkey-Type: eddsa
Subkey-Curve: ed25519
Subkey-Usage: sign
Name-Real: Test Nopass
Name-Email: nopass@test
Expire-Date: 0
GPGEOF

  NOPASS_SUBKEY_ID=$(gpg --list-secret-keys --keyid-format long 2>/dev/null | grep "^ssb" | head -1 | awk '{print $2}' | cut -d'/' -f2)
  NOPASS_MASTER_ID=$(gpg --list-secret-keys --keyid-format long 2>/dev/null | grep "^sec" | head -1 | awk '{print $2}' | cut -d'/' -f2)

  # Generate master key + signing subkey WITH passphrase
  gpg --batch --gen-key <<GPGEOF
%echo Generating passphrase-protected key
Key-Type: eddsa
Key-Curve: ed25519
Subkey-Type: eddsa
Subkey-Curve: ed25519
Subkey-Usage: sign
Name-Real: Test Withpass
Name-Email: withpass@test
Passphrase: testpass123
Expire-Date: 0
GPGEOF

  # Extract the key IDs of the withpass key by fingerprint
  local withpass_fpr
  withpass_fpr=$(gpg --list-secret-keys --keyid-format long 2>/dev/null | grep -B2 "Test Withpass" | grep "^sec" | head -1 | awk '{print $2}' | cut -d'/' -f2)
  WITHPASS_MASTER_ID="$withpass_fpr"
  WITHPASS_SUBKEY_ID=$(gpg --list-secret-keys --keyid-format long 2>/dev/null | grep -A8 "Test Withpass" | grep "^ssb" | head -1 | awk '{print $2}' | cut -d'/' -f2)
  # Keys of co-maintainers without passphrase: Other, Trusted with a signing subkey, and Revoked,
  # whose revoked.asc carries its revocation
  local key past rev="$BATS_FILE_TMPDIR/rev" exp="$BATS_FILE_TMPDIR/expired"
  for key in Other Trusted Revoked; do
    gpg --batch --passphrase '' --pinentry-mode loopback --quick-gen-key "Test $key <${key,,}@test>" ed25519 sign never 2>/dev/null
  done
  OTHER_FPR=$(key_fpr other@test)
  TRUSTED_FPR=$(key_fpr trusted@test)
  REVOKED_FPR=$(key_fpr revoked@test)
  # Vfive is a v5 key, which gpg makes under --compliance=gnupg alone
  gpg --batch --compliance=gnupg --passphrase '' --pinentry-mode loopback \
    --quick-gen-key 'Test Vfive <vfive@test>' ed25519/v5 sign never 2>/dev/null
  VFIVE_FPR=$(key_fpr vfive@test)
  gpg --batch --passphrase '' --pinentry-mode loopback --quick-add-key "$TRUSTED_FPR" ed25519 sign never 2>/dev/null
  TRUSTED_SUB=$(gpg --with-colons --list-keys "$TRUSTED_FPR" | awk -F: '$1 == "fpr" { n++ } n == 2 { print $10; exit }')
  mkdir -m 0700 "$rev"
  gpg --armor --export "$REVOKED_FPR" | gpg --homedir "$rev" --batch --quiet --import 2>/dev/null
  sed 's/^:-----/-----/' "$GNUPGHOME/openpgp-revocs.d/$REVOKED_FPR.rev" | gpg --homedir "$rev" --batch --quiet --import 2>/dev/null
  gpg --homedir "$rev" --batch --armor --export "$REVOKED_FPR" >"$BATS_FILE_TMPDIR/revoked.asc"
  end_ring "$rev"
  # Expired, made ten days ago for one day in a keyring of its own, whose gpg signs at a time it was valid
  past=$(($(date +%s) - 10 * 86400))
  mkdir -m 0700 "$exp"
  gpg --homedir "$exp" --batch --passphrase '' --pinentry-mode loopback --faked-system-time "$past" \
    --quick-gen-key 'Test Expired <expired@test>' ed25519 sign 1d 2>/dev/null
  EXPIRED_FPR=$(GNUPGHOME="$exp" key_fpr expired@test)
  gpg --homedir "$exp" --batch --armor --export "$EXPIRED_FPR" >"$BATS_FILE_TMPDIR/expired.asc"
  printf 'faked-system-time %s\n' "$((past + 3600))" >"$exp/gpg.conf"
  end_ring "$exp"
  export NOPASS_SUBKEY_ID NOPASS_MASTER_ID WITHPASS_MASTER_ID WITHPASS_SUBKEY_ID OTHER_FPR TRUSTED_FPR TRUSTED_SUB REVOKED_FPR EXPIRED_FPR VFIVE_FPR

  end_ring "$GNUPGHOME"
  # Trusted with 30 user IDs of 2000 characters in trusted-big.asc, past the 64 KiB of a key file
  local big="$BATS_FILE_TMPDIR/big" long i
  cp -a "$GNUPGHOME" "$big"
  long=$(printf 'x%.0s' {1..2000})
  for ((i = 1; i <= 30; i++)); do
    gpg --homedir "$big" --batch --passphrase '' --pinentry-mode loopback \
      --quick-add-uid "$TRUSTED_FPR" "Test Trusted $i $long <trusted$i@test>" 2>/dev/null
  done
  gpg --homedir "$big" --batch --armor --export "$TRUSTED_FPR" >"$BATS_FILE_TMPDIR/trusted-big.asc"
  end_ring "$big"
}

setup() {
  setup_test_env

  # Isolated GPG keyring for each test
  export GNUPGHOME="$TEST_TMPDIR/gnupg"
  cp -a "$BATS_FILE_TMPDIR/gnupg" "$GNUPGHOME"

  # Git repo for commit signing tests
  AUR_DIR="$TEST_TMPDIR/aur-test-pkg"
  mkdir -p "$AUR_DIR"
  git -C "$AUR_DIR" init -q
  git -C "$AUR_DIR" config user.name "test"
  git -C "$AUR_DIR" config user.email "test@test"
  git -C "$AUR_DIR" config commit.gpgsign false
  cat >"$AUR_DIR/PKGBUILD" <<'EOF'
pkgname=test-pkg
pkgver=1.0.0
pkgrel=1
pkgdesc="test"
arch=('any')
license=('MIT')
EOF
  git -C "$AUR_DIR" add . && git -C "$AUR_DIR" commit -q -m "init"

  # Git repo for setup.sh (needs origin remote)
  git -C "$TEST_TMPDIR" init -q
  git -C "$TEST_TMPDIR" remote add origin "git@github.com:test/repo.git"

  # SSH key for setup.sh
  mkdir -p "$TEST_TMPDIR/ssh"
  ssh-keygen -t ed25519 -f "$TEST_TMPDIR/ssh/aur.pem" -N "" -q

  # Mock gh and ssh: setup.sh calls them, and this test covers GPG only
  cat >"$TEST_TMPDIR/mock-bin/gh" <<'MOCKEOF'
#!/usr/bin/env bash
case "$1" in
  auth) exit 0 ;;
  api) echo "testuser"; exit 0 ;;
  secret)
    [[ "$2" == "set" ]] && { cat >/dev/null 2>&1 || true; exit 0; }
    [[ "$2" == "list" ]] && { echo "AUR_SSH_KEY Updated"; echo "AUR_GIT_NAME Updated"; echo "AUR_GIT_EMAIL Updated"; echo "GPG_SIGNING_KEY Updated"; exit 0; }
    ;;
esac
exit 0
MOCKEOF
  chmod +x "$TEST_TMPDIR/mock-bin/gh"

  cat >"$TEST_TMPDIR/mock-bin/ssh" <<'MOCKEOF'
#!/usr/bin/env bash
echo "Welcome to AUR"; exit 1
MOCKEOF
  chmod +x "$TEST_TMPDIR/mock-bin/ssh"
}

teardown() {
  local dir
  # The keyrings of the extra socket test, whose sockets gpg keeps under /run/user for a user
  [[ ! -d "$TEST_TMPDIR/split/root" ]] || gpgconf --homedir "$TEST_TMPDIR/split/root" --kill gpg-agent 2>/dev/null || true
  for dir in "$TEST_TMPDIR/split/root" "$TEST_TMPDIR/split/builder"; do
    [[ ! -d "$dir" || "$(gpgconf --homedir "$dir" --list-dirs socketdir)" == "$dir" ]] ||
      gpgconf --homedir "$dir" --remove-socketdir 2>/dev/null || true
  done
  for dir in "$TEST_TMPDIR/gnupg" "$TEST_TMPDIR/make-ring" "$TEST_TMPDIR/adopted" "$TEST_TMPDIR/expired" "$TEST_TMPDIR/sigexp" "$TEST_TMPDIR/signers" "$TEST_TMPDIR/signers.scratch"; do
    [[ ! -d "$dir" ]] || end_ring "$dir"
  done
  unset GNUPGHOME
  teardown_test_env
}

# Prints the key ID of a new subkey of the key of e-mail address $1, with algorithm $2 and usage $3;
# $4 is the passphrase of the key, if it has one
add_subkey() {
  local fpr
  fpr=$(gpg --batch --with-colons --list-secret-keys "$1" | awk -F: '$1 == "fpr" { print $10; exit }')
  env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE gpg --batch --pinentry-mode loopback \
    --passphrase "${4:-}" --quick-add-key "$fpr" "$2" "$3" never 2>/dev/null
  gpg --batch --with-colons --list-secret-keys "$1" | awk -F: '$1 == "ssb" { id = $5 } END { print id }'
}

# Prints field $3 of the last record $2 in the secret key of e-mail address $1
last_field() {
  gpg --batch --with-colons --with-keygrip --list-secret-keys "$1" |
    awk -F: -v record="$2" -v field="$3" '$1 == record { value = $field } END { print value }'
}

# Runs setup.sh with the SSH key of the test and without a display, so no dialog reaches the desktop
run_setup() {
  mkdir -p "$TEST_TMPDIR/tmp"
  run env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE TMPDIR="$TEST_TMPDIR/tmp" \
    "$TEST_TMPDIR/scripts/setup.sh" "$@" --ssh-key "$TEST_TMPDIR/ssh/aur.pem"
}

# Turns the subkey of nopass@test into the stub of a subkey on a smartcard
make_card_subkey() {
  local file
  echo disable-scdaemon >"$GNUPGHOME/gpg-agent.conf"
  file="$GNUPGHOME/private-keys-v1.d/$(last_field nopass@test grp 10).key"
  gpgconf --kill gpg-agent
  python3 -I "$BATS_TEST_DIRNAME/helpers/card-stub.py" "$file"
}

# Writes .aurtomator.conf with key ID $1
write_gpg_config() {
  printf '%s\n' "GIT_AUTHOR_NAME='Test'" "GIT_AUTHOR_EMAIL='test@test.com'" "GPG_KEY_ID='$1'" \
    "AUR_SSH_KEY='$TEST_TMPDIR/ssh/aur.pem'" >"$TEST_TMPDIR/.aurtomator.conf"
}

# The pinentry of the user answers the four dialogs of setup_gpg: the passphrase twice, no passphrase for
# the copy, and the confirmation of that
use_fake_pinentry() {
  local fake="$TEST_TMPDIR/fake-pinentry"
  cat >"$fake" <<'EOF'
#!/usr/bin/env bash
desc=""
echo "OK Pleased to meet you"
while IFS= read -r line; do
  case "$line" in
    SETDESC*) desc=$line && echo OK ;;
    GETPIN*)
      if [[ "$desc" == *[Nn]ew* ]]; then
        echo OK
      else
        printf 'D testpass123\nOK\n'
      fi
      ;;
    BYE*) echo "OK closing connection" && exit 0 ;;
    *) echo OK ;;
  esac
done
EOF
  chmod +x "$fake"
  echo "pinentry-program $fake" >>"$GNUPGHOME/gpg-agent.conf"
}

# === Passphrase strip of setup.sh ===

# Without gh, setup.sh writes the copy for the secret to a file
@test "setup gpg: makes a copy of a subkey with a passphrase that signs without one" {
  local verify="$TEST_TMPDIR/verify" file
  use_fake_pinentry
  printf '#!/bin/sh\nexit 1\n' >"$MOCK_DIR/gh"
  chmod +x "$MOCK_DIR/gh"
  ssh-keygen -q -t ed25519 -N "" -f "$TEST_TMPDIR/aur"
  mkdir "$TEST_TMPDIR/tmp"
  # Should a dialog reach /usr/bin/pinentry, it takes the curses one, which fails without a terminal
  run env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE TMPDIR="$TEST_TMPDIR/tmp" \
    "$TEST_TMPDIR/scripts/setup.sh" gpg secrets --gpg-key "$WITHPASS_SUBKEY_ID" --ssh-key "$TEST_TMPDIR/aur" <<<y
  [ "$status" -eq 0 ]
  [[ "$output" == *"passphrase-free copy created for CI"* ]]
  file=$(echo "$TEST_TMPDIR"/tmp/GPG_SIGNING_KEY.*)
  mkdir -m 0700 "$verify"
  gpg --homedir "$verify" --batch --import "$file"
  gpg --homedir "$verify" --batch --pinentry-mode error --sign --local-user "$WITHPASS_SUBKEY_ID" <<<test >/dev/null
  end_ring "$verify"
  # The key of the user keeps its passphrase
  gpgconf --kill gpg-agent
  run ! gpg --batch --pinentry-mode error --sign --local-user "$WITHPASS_SUBKEY_ID" <<<test
  gpgconf --kill gpg-agent
}

# The agent of the user can hold SSH keys and a smartcard session as well, so setup flushes its cache alone
@test "setup gpg: flushes the passphrases that the agent caches and keeps the agent running" {
  local pid
  use_fake_pinentry
  printf '#!/bin/sh\nexit 1\n' >"$MOCK_DIR/gh"
  chmod +x "$MOCK_DIR/gh"
  ssh-keygen -q -t ed25519 -N "" -f "$TEST_TMPDIR/aur"
  gpg --batch --pinentry-mode loopback --passphrase testpass123 --sign --local-user "$WITHPASS_SUBKEY_ID!" <<<test >/dev/null
  gpg --batch --pinentry-mode error --sign --local-user "$WITHPASS_SUBKEY_ID!" <<<test >/dev/null
  pid=$(gpg-connect-agent 'getinfo pid' /bye | sed -n 's/^D //p')
  [ -n "$pid" ]
  mkdir "$TEST_TMPDIR/tmp"
  run env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE TMPDIR="$TEST_TMPDIR/tmp" \
    "$TEST_TMPDIR/scripts/setup.sh" gpg secrets --gpg-key "$WITHPASS_SUBKEY_ID" --ssh-key "$TEST_TMPDIR/aur" <<<y
  [ "$status" -eq 0 ]
  [[ "$output" == *"passphrase-free copy created for CI"* ]]
  [ "$(gpg-connect-agent 'getinfo pid' /bye | sed -n 's/^D //p')" = "$pid" ]
  gpgconf --kill gpg-agent
}

# Helper: a gh that writes the value of each secret to $TEST_TMPDIR/secret-<name>
gh_keeps_secrets() {
  cat >"$MOCK_DIR/gh" <<EOF
#!/usr/bin/env bash
case "\$1" in
  auth) exit 0 ;;
  secret) [[ "\$2" != set ]] || cat >"$TEST_TMPDIR/secret-\$3" ;;
esac
exit 0
EOF
  chmod +x "$MOCK_DIR/gh"
}

# The key gets a second secret subkey without a passphrase, which gpg would export beside the copy
@test "setup gpg secrets: gh gets the secret of the named subkey alone" {
  local packets enc grip
  enc=$(add_subkey withpass@test cv25519 encr testpass123)
  use_fake_pinentry
  grip=$(gpg --batch --with-colons --with-keygrip --list-secret-keys withpass@test |
    awk -F: -v id="$enc" '$1 == "ssb" { mine = $5 == id } $1 == "grp" && mine { print $10; exit }')
  gpgconf --kill gpg-agent
  env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE gpg-connect-agent "PASSWD $grip" /bye
  [[ "$(gpg-connect-agent "KEYINFO $grip" /bye)" == "S KEYINFO $grip D - - - C "* ]]
  gpgconf --kill gpg-agent
  gh_keeps_secrets
  ssh-keygen -q -t ed25519 -N "" -f "$TEST_TMPDIR/aur"
  run env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE "$TEST_TMPDIR/scripts/setup.sh" gpg secrets \
    --gpg-key "$WITHPASS_SUBKEY_ID" --ssh-key "$TEST_TMPDIR/aur" < <(printf 'y\ny\n')
  [ "$status" -eq 0 ]
  packets=$(gpg --batch --list-packets <"$TEST_TMPDIR/secret-GPG_SIGNING_KEY")
  [ "$(grep -c '^:secret sub key packet:' <<<"$packets")" -eq 1 ]
  [[ "$(awk '/^:secret sub key packet:/ { s = 1 } s && $1 == "keyid:" { print $2; exit }' <<<"$packets")" == "$WITHPASS_SUBKEY_ID" ]]
  gpgconf --kill gpg-agent
}

# The commit carries a signature of the subkey that a new signing subkey replaces
@test "setup gpg secrets: the secret checks the signatures of earlier subkeys" {
  local verify="$TEST_TMPDIR/verify" sub
  sig_commit aurtomator aurtomator@users.noreply.github.com "1.0.0 release from github-release" "$NOPASS_SUBKEY_ID!"
  sub=$(add_subkey nopass@test ed25519 sign)
  gh_keeps_secrets
  ssh-keygen -q -t ed25519 -N "" -f "$TEST_TMPDIR/aur"
  run env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE "$TEST_TMPDIR/scripts/setup.sh" gpg secrets \
    --gpg-key "$sub" --ssh-key "$TEST_TMPDIR/aur" < <(printf 'y\ny\n')
  [ "$status" -eq 0 ]
  mkdir -m 0700 "$verify"
  gpg --homedir "$verify" --batch --import "$TEST_TMPDIR/secret-GPG_SIGNING_KEY"
  [[ "$(GNUPGHOME="$verify" git -C "$TEST_TMPDIR/others" log -1 --format=%G?)" == [GU] ]]
  end_ring "$verify"
}

# When the user cancels the dialog, gpg fails after it wrote the rest of the export
@test "setup gpg: tells a canceled first dialog from a key without a keygrip" {
  use_fake_pinentry
  sed -i "s/^    GETPIN\*)/    GETPIN*) echo 'ERR 83886179 Operation cancelled' ;;\n    NONE)/" "$TEST_TMPDIR/fake-pinentry"
  run_setup gpg --gpg-key "$WITHPASS_SUBKEY_ID" <<<y
  [ "$status" -eq 0 ]
  [[ "$output" == *"Failed to export key (wrong passphrase or cancelled)"* ]]
  grep -qx "GPG_KEY_ID=''" "$TEST_TMPDIR/.aurtomator.conf"
}

@test "setup gpg: tells a new passphrase for the copy from an export of other secrets" {
  use_fake_pinentry
  sed -i "s/^        echo OK$/        printf 'D testpass123\\\\nOK\\\\n'/" "$TEST_TMPDIR/fake-pinentry"
  run_setup gpg --gpg-key "$WITHPASS_SUBKEY_ID" <<<y
  [ "$status" -eq 0 ]
  [[ "$output" == *"Failed to export passphrase-free key"* ]]
  grep -qx "GPG_KEY_ID=''" "$TEST_TMPDIR/.aurtomator.conf"
}

# local-user in gpg.conf adds its key to each signature, and gpg stops at an option that it does not know
@test "setup gpg: takes a subkey without a passphrase under any gpg.conf" {
  echo "local-user withpass@test" >"$GNUPGHOME/gpg.conf"
  run_setup gpg --gpg-key "$NOPASS_SUBKEY_ID" --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"no passphrase, ready for CI"* ]]
  echo no-such-option >"$GNUPGHOME/gpg.conf"
  run_setup gpg --gpg-key "$NOPASS_SUBKEY_ID" --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"no passphrase, ready for CI"* ]]
  grep -qx "GPG_KEY_ID='$NOPASS_SUBKEY_ID'" "$TEST_TMPDIR/.aurtomator.conf"
}

@test "setup gpg: makes the copy of a subkey with a passphrase when gpg refuses gpg.conf" {
  use_fake_pinentry
  echo no-such-option >"$GNUPGHOME/gpg.conf"
  run_setup gpg --gpg-key "$WITHPASS_SUBKEY_ID" <<<y
  [ "$status" -eq 0 ]
  [[ "$output" == *"passphrase-free copy created for CI"* ]]
}

@test "setup gpg: refuses a primary key when gpg refuses gpg.conf" {
  echo no-such-option >"$GNUPGHOME/gpg.conf"
  run_setup gpg --gpg-key "$NOPASS_MASTER_ID" --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"$NOPASS_MASTER_ID is a primary key"* ]]
}

@test "setup secrets: sets the subkey and its public key when gpg refuses gpg.conf" {
  gh_keeps_secrets
  echo no-such-option >"$GNUPGHOME/gpg.conf"
  run_setup gpg secrets --gpg-key "$NOPASS_SUBKEY_ID" --non-interactive
  [ "$status" -eq 0 ]
  [[ "$(<"$TEST_TMPDIR/secret-GPG_SIGNING_KEY")" == *"BEGIN PGP PRIVATE KEY BLOCK"*"BEGIN PGP PUBLIC KEY BLOCK"* ]]
}

# Without a refusal, --non-interactive goes on without GPG and exit code 0
@test "setup gpg: refuses a subkey that expired or whose primary key is revoked" {
  local past=$(($(date +%s) - 864000)) fpr
  env gpg --batch --passphrase '' --pinentry-mode loopback --faked-system-time "$past" \
    --quick-gen-key 'Old <old@test>' ed25519 cert never
  env gpg --batch --passphrase '' --pinentry-mode loopback --faked-system-time "$((past + 60))" \
    --quick-add-key "$(key_fpr old@test)" ed25519 sign 1d
  run_setup gpg --gpg-key "$(last_field old@test ssb 5)" --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"has expired"* ]]
  fpr=$(key_fpr nopass@test)
  sed 's/^:-----/-----/' "$GNUPGHOME/openpgp-revocs.d/$fpr.rev" | gpg --batch --quiet --import
  run_setup gpg --gpg-key "$NOPASS_SUBKEY_ID" --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"is revoked"* ]]
}

@test "setup gpg: refuses a subkey whose secret is on a smartcard or on another machine" {
  make_card_subkey
  run_setup gpg --gpg-key "$NOPASS_SUBKEY_ID" --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"on a smartcard"* ]]
  rm "$GNUPGHOME/private-keys-v1.d/$(last_field nopass@test grp 10).key"
  gpgconf --kill gpg-agent
  run_setup gpg --gpg-key "$NOPASS_SUBKEY_ID" --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"not on this machine"* ]]
}

# gpg exports a subkey on a smartcard as a stub that names the card
@test "setup.sh gpg_export_is_subkey: takes the subkey itself and refuses the stub of one on a smartcard" {
  sed -nE '/^(user_gpg|gpg_export_is_subkey)\(\)/,/^}/p' "$TEST_TMPDIR/scripts/setup.sh" >"$TEST_TMPDIR/function.sh"
  source "$TEST_TMPDIR/function.sh"
  gpg --batch --export-secret-subkeys "$NOPASS_SUBKEY_ID!" >"$TEST_TMPDIR/own"
  run gpg_export_is_subkey <"$TEST_TMPDIR/own"
  [ "$status" -eq 0 ]
  make_card_subkey
  gpg --batch --export-secret-subkeys "$NOPASS_SUBKEY_ID!" >"$TEST_TMPDIR/stub"
  [ -s "$TEST_TMPDIR/stub" ]
  run gpg_export_is_subkey <"$TEST_TMPDIR/stub"
  [ "$status" -eq 1 ]
}

# === aur_commit_push with GPG_KEY_ID ===

# Helper: a bare remote for $AUR_DIR at $TEST_TMPDIR/aur-remote.git, and a
# staged PKGBUILD at 2.0.0
stage_aur_update() {
  git init -q --bare "$TEST_TMPDIR/aur-remote.git"
  git -C "$AUR_DIR" remote add origin "$TEST_TMPDIR/aur-remote.git"
  git -C "$AUR_DIR" push -q -u origin HEAD
  sed -i 's/pkgver=1.0.0/pkgver=2.0.0/' "$AUR_DIR/PKGBUILD"
  git -C "$AUR_DIR" add PKGBUILD
}

@test "aur_commit_push: signs the commit with GPG_KEY_ID" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  stage_aur_update
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run aur_commit_push "$AUR_DIR" 2.0.0 test
  [ "$status" -eq 0 ]
  [ "$(git -C "$TEST_TMPDIR/aur-remote.git" log -1 --format=%s)" = "2.0.0 release from test" ]
  git -C "$TEST_TMPDIR/aur-remote.git" verify-commit HEAD
}

# Helper: a key with a cert-only primary and two signing subkeys made a second apart; sets
# TWO_FPR, TWO_SUB_A, the keyid of the older subkey, and TWO_SUB_A_FPR, its fingerprint
two_signing_subkeys() {
  gpg --batch --passphrase '' --pinentry-mode loopback --quick-gen-key 'Test Two <two@test>' ed25519 cert never 2>/dev/null
  TWO_FPR=$(key_fpr two@test)
  gpg --batch --passphrase '' --pinentry-mode loopback --quick-add-key "$TWO_FPR" ed25519 sign never 2>/dev/null
  sleep 1.1
  gpg --batch --passphrase '' --pinentry-mode loopback --quick-add-key "$TWO_FPR" ed25519 sign never 2>/dev/null
  TWO_SUB_A=$(gpg --with-colons --list-keys "$TWO_FPR" | awk -F: '$1 == "sub" { n++ } $1 == "sub" && n == 1 { print $5 }')
  TWO_SUB_A_FPR=$(gpg --with-colons --list-keys "$TWO_FPR" | awk -F: '$1 == "sub" { n++ } n == 1 && $1 == "fpr" { print $10; exit }')
}

@test "aur_commit_push: signs with the subkey that GPG_KEY_ID names" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  two_signing_subkeys
  stage_aur_update
  GPG_KEY_ID="$TWO_SUB_A" run aur_commit_push "$AUR_DIR" 2.0.0 test
  [ "$status" -eq 0 ]
  [ "$(git -C "$TEST_TMPDIR/aur-remote.git" log -1 --format=%GK)" = "$TWO_SUB_A" ]
}

@test "aur_commit_push: signs with the subkey that a short GPG_KEY_ID names" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  two_signing_subkeys
  stage_aur_update
  GPG_KEY_ID="${TWO_SUB_A: -8}" run aur_commit_push "$AUR_DIR" 2.0.0 test
  [ "$status" -eq 0 ]
  [ "$(git -C "$TEST_TMPDIR/aur-remote.git" log -1 --format=%GK)" = "$TWO_SUB_A" ]
}

@test "aur_commit_push: signs with the subkey whose fingerprint GPG_KEY_ID holds" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  two_signing_subkeys
  [[ "$TWO_SUB_A_FPR" =~ ^[0-9A-F]{40}$ ]]
  stage_aur_update
  GPG_KEY_ID="$TWO_SUB_A_FPR" run aur_commit_push "$AUR_DIR" 2.0.0 test
  [ "$status" -eq 0 ]
  [ "$(git -C "$TEST_TMPDIR/aur-remote.git" log -1 --format=%GK)" = "$TWO_SUB_A" ]
}

@test "aur_commit_push: signs with the subkey that a GPG_KEY_ID with 0x names" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  two_signing_subkeys
  stage_aur_update
  GPG_KEY_ID="0x$TWO_SUB_A" run aur_commit_push "$AUR_DIR" 2.0.0 test
  [ "$status" -eq 0 ]
  [ "$(git -C "$TEST_TMPDIR/aur-remote.git" log -1 --format=%GK)" = "$TWO_SUB_A" ]
}

@test "aur_commit_push: signs with the subkey whose fingerprint GPG_KEY_ID holds with spaces" {
  local spaced
  source "$TEST_TMPDIR/scripts/lib.sh"
  two_signing_subkeys
  spaced=$(sed -E 's/.{4}/& /g; s/ $//' <<<"$TWO_SUB_A_FPR")
  stage_aur_update
  GPG_KEY_ID="$spaced" run aur_commit_push "$AUR_DIR" 2.0.0 test
  [ "$status" -eq 0 ]
  [ "$(git -C "$TEST_TMPDIR/aur-remote.git" log -1 --format=%GK)" = "$TWO_SUB_A" ]
}

# Key IDs of a v5 key are the first 64 bits of its fingerprint; the older of two signing subkeys
@test "aur_commit_push: signs with the subkey of a v5 key that GPG_KEY_ID names" {
  local fpr sub
  source "$TEST_TMPDIR/scripts/lib.sh"
  v5_gpg --quick-gen-key "Test V5 <v5@test>" ed448 cert never
  fpr=$(gpg --batch --with-colons --list-secret-keys v5@test | awk -F: '$1 == "fpr" { print $10; exit }')
  v5_gpg --quick-add-key "$fpr" ed448 sign never
  sleep 1.1
  v5_gpg --quick-add-key "$fpr" ed448 sign never
  sub=$(gpg --batch --with-colons --list-secret-keys v5@test | awk -F: '$1 == "ssb" { print $5; exit }')
  [ "$(gpg --batch --with-colons --list-secret-keys v5@test | awk -F: '$1 == "fpr" { n++ } n == 2 { print substr($10, 1, 16); exit }')" = "$sub" ]
  stage_aur_update
  GPG_KEY_ID="$sub" run aur_commit_push "$AUR_DIR" 2.0.0 test
  [ "$status" -eq 0 ]
  [ "$(git -C "$TEST_TMPDIR/aur-remote.git" log -1 --format=%GK)" = "$sub" ]
}

# The form of CI: GPG_KEY_ID names the primary key, and the keyring holds the secret of the
# exported subkey alone
@test "aur_commit_push: signs with the exported subkey when GPG_KEY_ID names the primary key" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  two_signing_subkeys
  gpg --batch --armor --export-secret-subkeys "$TWO_SUB_A!" >"$TEST_TMPDIR/sub_a.asc"
  mkdir -m 700 "$TEST_TMPDIR/ci-gnupg"
  GNUPGHOME="$TEST_TMPDIR/ci-gnupg" gpg --batch --import "$TEST_TMPDIR/sub_a.asc" 2>/dev/null
  stage_aur_update
  GNUPGHOME="$TEST_TMPDIR/ci-gnupg" GPG_KEY_ID="${TWO_FPR: -16}" run aur_commit_push "$AUR_DIR" 2.0.0 test
  end_ring "$TEST_TMPDIR/ci-gnupg"
  [ "$status" -eq 0 ]
  [ "$(git -C "$TEST_TMPDIR/aur-remote.git" log -1 --format=%GK)" = "$TWO_SUB_A" ]
}

# Helper: push a signed commit with git config $1 set to $2 by the user
signed_push_with_config() {
  source "$TEST_TMPDIR/scripts/lib.sh"
  export GIT_CONFIG_GLOBAL="$TEST_TMPDIR/gitconfig"
  git config --global "$1" "$2"
  stage_aur_update
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run aur_commit_push "$AUR_DIR" 2.0.0 test
  [ "$status" -eq 0 ]
  [[ "$(git -C "$TEST_TMPDIR/aur-remote.git" log -1 --format=%G?)" == [GU] ]]
}

@test "aur_commit_push: signs as OpenPGP when the user config sets gpg.format ssh" {
  signed_push_with_config gpg.format ssh
}

@test "aur_commit_push: signs as OpenPGP when the user config sets gpg.format x509" {
  signed_push_with_config gpg.format x509
}

@test "aur_commit_push: signs a UTF-8 commit under another i18n.commitEncoding of the user" {
  export GIT_AUTHOR_NAME=$'J\xc3\xbcrgen'
  signed_push_with_config i18n.commitEncoding ISO-8859-1
  git -C "$TEST_TMPDIR/aur-remote.git" cat-file commit HEAD >"$TEST_TMPDIR/commit"
  grep -qF "author $GIT_AUTHOR_NAME <" "$TEST_TMPDIR/commit"
  run ! grep -q '^encoding ' "$TEST_TMPDIR/commit"
}

# exec of bash expands a tilde as git does, and git alone expands %(prefix)/, which is /usr/
@test "aur_commit_push: signs with the gpg.program of the user" {
  printf '#!/bin/sh\necho "$*" >>"%s/gpg.args"\nexec gpg "$@"\n' "$TEST_TMPDIR" >"$TEST_TMPDIR/own-gpg"
  chmod +x "$TEST_TMPDIR/own-gpg"
  signed_push_with_config gpg.program "%(prefix)/..$TEST_TMPDIR/own-gpg"
  [[ "$(head -n 1 "$TEST_TMPDIR/gpg.args")" == "--no-options "*" -bsau $NOPASS_SUBKEY_ID!" ]]
}

@test "aur_commit_push: signs with the subkey that GPG_KEY_ID names when gpg refuses gpg.conf" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  two_signing_subkeys
  stage_aur_update
  echo no-such-option >"$GNUPGHOME/gpg.conf"
  GPG_KEY_ID="$TWO_SUB_A" run aur_commit_push "$AUR_DIR" 2.0.0 test
  rm "$GNUPGHOME/gpg.conf"
  [ "$status" -eq 0 ]
  [ "$(git -C "$TEST_TMPDIR/aur-remote.git" log -1 --format=%GK)" = "$TWO_SUB_A" ]
}

# Helper: push a commit signed with GPG_KEY_ID under the line local-user $1 in gpg.conf
signed_push_with_local_user() {
  source "$TEST_TMPDIR/scripts/lib.sh"
  stage_aur_update
  echo "local-user $1" >"$GNUPGHOME/gpg.conf"
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run aur_commit_push "$AUR_DIR" 2.0.0 test
  [ "$status" -eq 0 ]
  [[ "$(git -C "$TEST_TMPDIR/aur-remote.git" log -1 --format='%G? %GK')" == [GU]" $NOPASS_SUBKEY_ID" ]]
}

@test "aur_commit_push: signs with GPG_KEY_ID alone when gpg.conf sets local-user" {
  signed_push_with_local_user "$OTHER_FPR"
}

@test "aur_commit_push: asks no passphrase of the local-user of gpg.conf" {
  echo "pinentry-program /usr/bin/false" >>"$GNUPGHOME/gpg-agent.conf"
  signed_push_with_local_user withpass@test
}

# Setup GPG of publish gives builder a keyring with the public key alone, and a redirect to the
# extra socket of the agent of root
@test "aur_commit_push: signs through the extra socket of another keyring" {
  local dir="$TEST_TMPDIR/split" sock
  source "$TEST_TMPDIR/scripts/lib.sh"
  stage_aur_update
  mkdir -m 0700 "$dir" "$dir/builder"
  cp -a "$GNUPGHOME" "$dir/root"
  printf '%s\n' "extra-socket $dir/S.extra" "pinentry-program /usr/bin/false" >>"$dir/root/gpg-agent.conf"
  gpg-connect-agent --homedir "$dir/root" /bye
  printf '%s\n' no-autostart quiet >"$dir/builder/gpg.conf"
  sock=$(gpgconf --homedir "$dir/builder" --list-dirs agent-socket)
  (umask 077 && mkdir -p "${sock%/*}")
  printf '%%Assuan%%\nsocket=%s\n' "$dir/S.extra" >"$sock"
  gpg --homedir "$dir/root" --batch --export "$NOPASS_SUBKEY_ID" | gpg --homedir "$dir/builder" --batch --import
  GNUPGHOME="$dir/builder" GPG_KEY_ID="$NOPASS_SUBKEY_ID" run aur_commit_push "$AUR_DIR" 2.0.0 test
  [ "$status" -eq 0 ]
  git -C "$TEST_TMPDIR/aur-remote.git" verify-commit HEAD
  [ -z "$(ls -A "$dir/builder/private-keys-v1.d" 2>/dev/null)" ]
}

# gpg-signing.md promises a signature on every commit while a key is set
@test "aur_commit_push: pushes nothing when signing fails" {
  local before
  source "$TEST_TMPDIR/scripts/lib.sh"
  stage_aur_update
  before=$(git -C "$TEST_TMPDIR/aur-remote.git" rev-parse HEAD)
  GPG_KEY_ID=0000000000000000 run aur_commit_push "$AUR_DIR" 2.0.0 test
  [ "$status" -eq 1 ]
  [[ "$output" == *"GPG signing with key 0000000000000000 failed, nothing pushed"* ]]
  [ "$(git -C "$TEST_TMPDIR/aur-remote.git" rev-parse HEAD)" = "$before" ]
}

# === aur_others by signature ===

# Helper: commit with subject $3 to repo $TEST_TMPDIR/others as author $1 <$2>, signed by key $4
# when it is given
sig_commit() {
  [[ -d "$TEST_TMPDIR/others" ]] || git init -q -b master "$TEST_TMPDIR/others"
  git -C "$TEST_TMPDIR/others" -c user.name="$1" -c user.email="$2" -c commit.gpgsign=false \
    commit -q --allow-empty -m "$3" ${4:+"-S$4"}
}

# Helper: a commit of aurtomator signed by the subkey of GPG_KEY_ID
own_commit() {
  sig_commit aurtomator aurtomator@users.noreply.github.com "$1 release from github-release" "$NOPASS_SUBKEY_ID"
}

# Helper: maintainers/<fingerprint>.asc of the data directory for each key named
trust() {
  local fpr
  mkdir -p "$TEST_TMPDIR/maintainers"
  for fpr; do
    gpg --batch --armor --export "$fpr" >"$TEST_TMPDIR/maintainers/$fpr.asc"
  done
}

# Helper: the commits of others in $TEST_TMPDIR/others as publish lists them, with the keys of
# maintainers/ and the key of GPG_KEY_ID
publish_others() {
  local own
  rm -rf "$TEST_TMPDIR/signers"
  own=$(aur_signers "$TEST_TMPDIR/signers" "$TEST_TMPDIR/maintainers")
  aur_others "$TEST_TMPDIR/others" HEAD "$TEST_TMPDIR/signers" "$own"
}

# Helper: the lines that aur_others prints for pairs of a commit and its signature mark
lines_of() {
  while (($# > 1)); do
    git -C "$TEST_TMPDIR/others" log -1 --format="%H%x09%an%x09${2//%/%%}%x09%s" "$1"
    shift 2
  done
}

# GPG_KEY_ID names the signing subkey here, and the primary key in CI
@test "aur_others: lists the commits above the newest one signed by GPG_KEY_ID but those of maintainers/" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  own_commit 1.0.0
  sig_commit "Tess Trusted" trusted@test "Add a patch" "$TRUSTED_FPR"
  sig_commit "Co Author" co@example.invalid "Bump pkgrel" "$OTHER_FPR"
  sig_commit aurtomator aurtomator@users.noreply.github.com "1.1.0 release from github-release"
  sig_commit "Jane Doe" jane@example.invalid "Fix the desktop file"
  trust "$TRUSTED_FPR"
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run publish_others
  [ "$status" -eq 0 ]
  [ "$output" = "$(lines_of HEAD unsigned HEAD~1 unsigned HEAD~2 "unverified key ${OTHER_FPR: -16}")" ]
}

@test "aur_others: lists the commits of others below a commit of a key of maintainers/" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  own_commit 1.0.0
  sig_commit "Co Author" co@example.invalid "Bump pkgrel" "$OTHER_FPR"
  sig_commit "Tess Trusted" trusted@test "Add a patch" "$TRUSTED_FPR"
  trust "$TRUSTED_FPR"
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run publish_others
  [ "$status" -eq 0 ]
  [ "$output" = "$(lines_of HEAD~1 "unverified key ${OTHER_FPR: -16}")" ]
}

@test "aur_others: lists nothing when keys of maintainers/ signed every commit above the own one" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  own_commit 1.0.0
  sig_commit "Tess Trusted" trusted@test "Add a patch" "$TRUSTED_FPR"
  sig_commit "Tess Trusted" trusted@test "Drop the patch" "$TRUSTED_SUB"
  trust "$TRUSTED_FPR"
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run publish_others
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "aur_others: lists nothing when the v5 key of a file of maintainers/ signed the commits above the own one" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  own_commit 1.0.0
  sig_commit "Vera Five" vfive@test "Add a patch" "$VFIVE_FPR"
  trust "$VFIVE_FPR"
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run publish_others
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

@test "aur_others: takes the commits of the AUR author as own when none carries the signature" {
  local own
  source "$TEST_TMPDIR/scripts/lib.sh"
  sig_commit aurtomator aurtomator@users.noreply.github.com "1.0.0 release from github-release"
  sig_commit "Jane Doe" jane@example.invalid "Fix the desktop file"
  own=$(GPG_KEY_ID="$NOPASS_SUBKEY_ID" aur_signers "$TEST_TMPDIR/signers")
  [ "${own: -16}" = "$NOPASS_MASTER_ID" ]
  run aur_others "$TEST_TMPDIR/others" HEAD "$TEST_TMPDIR/signers" "$own"
  [ "$status" -eq 0 ]
  [ "$output" = "$(lines_of HEAD unsigned)" ]
}

@test "aur_others: takes the commits of an AUR author whose ends git drops as own" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  sig_commit 'Jane Doe ' '<jane@example.invalid>' "1.0.0 release from github-release"
  sig_commit Mallory mallory@example.invalid "Fix the desktop file"
  GIT_AUTHOR_NAME='Jane Doe ' GIT_AUTHOR_EMAIL='<jane@example.invalid>' run aur_others "$TEST_TMPDIR/others" HEAD "" ""
  [ "$status" -eq 0 ]
  [ "$output" = "$(lines_of HEAD unsigned)" ]
}

@test "aur_others: takes the commits of an AUR author outside ASCII as own under a log encoding of the user" {
  local own other
  source "$TEST_TMPDIR/scripts/lib.sh"
  sig_commit 'Jürgen Müller' juergen@example.invalid "1.0.0 release from github-release"
  own=$(git -C "$TEST_TMPDIR/others" rev-parse HEAD)
  sig_commit Mallory mallory@example.invalid "Fix the desktop file"
  other=$(git -C "$TEST_TMPDIR/others" rev-parse HEAD)
  git config --global i18n.logOutputEncoding ISO-8859-1
  GIT_AUTHOR_NAME='Jürgen Müller' GIT_AUTHOR_EMAIL=juergen@example.invalid \
    run aur_own_commit "$TEST_TMPDIR/others" HEAD ""
  [ "$status" -eq 0 ]
  [ "$output" = "$own" ]
  GIT_AUTHOR_NAME='Jürgen Müller' GIT_AUTHOR_EMAIL=juergen@example.invalid \
    run aur_others "$TEST_TMPDIR/others" HEAD "" ""
  [ "$status" -eq 0 ]
  [ "$output" = "$other	Mallory	unsigned	Fix the desktop file" ]
}

# Helper: key $1 of keyring $TEST_TMPDIR/expired, made ten days ago with a signing subkey of one day, whose gpg
# signs inside that day; prints the fingerprint of the key
expired_subkey() {
  local exp="$TEST_TMPDIR/expired" past fpr
  past=$(($(date +%s) - 10 * 86400))
  mkdir -m 0700 "$exp"
  gpg --homedir "$exp" --batch --passphrase '' --pinentry-mode loopback --faked-system-time "$past" \
    --quick-gen-key "$1" ed25519 cert never 2>/dev/null
  fpr=$(gpg --homedir "$exp" --batch --with-colons --list-keys | awk -F: '$1 == "fpr" { print $10; exit }')
  gpg --homedir "$exp" --batch --passphrase '' --pinentry-mode loopback --faked-system-time "$past" \
    --quick-add-key "$fpr" ed25519 sign 1d 2>/dev/null
  printf 'faked-system-time %s\n' "$((past + 3600))" >"$exp/gpg.conf"
  printf '%s\n' "$fpr"
}

@test "aur_others: takes a commit of an expired subkey of GPG_KEY_ID as own" {
  local fpr
  source "$TEST_TMPDIR/scripts/lib.sh"
  fpr=$(expired_subkey 'Test Own <own@test>')
  GNUPGHOME="$TEST_TMPDIR/expired" sig_commit aurtomator aurtomator@users.noreply.github.com \
    "1.0.0 release from github-release" "$fpr"
  sig_commit aurtomator aurtomator@users.noreply.github.com "1.0.5 release from github-release"
  gpg --homedir "$TEST_TMPDIR/expired" --batch --armor --export "$fpr" | gpg --batch --quiet --import 2>/dev/null
  GPG_KEY_ID="$fpr" run publish_others
  [ "$status" -eq 0 ]
  [ "$output" = "$(lines_of HEAD unsigned)" ]
}

@test "aur_others: marks a commit of an expired subkey of a key of maintainers/ as expired" {
  local fpr sub
  source "$TEST_TMPDIR/scripts/lib.sh"
  own_commit 1.0.0
  fpr=$(expired_subkey 'Test Old <old@test>')
  sub=$(gpg --homedir "$TEST_TMPDIR/expired" --batch --with-colons --list-keys "$fpr" | awk -F: '$1 == "sub" { print $5 }')
  GNUPGHOME="$TEST_TMPDIR/expired" sig_commit "Tess Old" old@test "Add a patch" "$fpr"
  mkdir "$TEST_TMPDIR/maintainers"
  gpg --homedir "$TEST_TMPDIR/expired" --batch --armor --export "$fpr" >"$TEST_TMPDIR/maintainers/$fpr.asc"
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run publish_others
  [ "$status" -eq 0 ]
  [ "$output" = "$(lines_of HEAD "key $sub expired")" ]
}

# Helper: key $1 of keyring $TEST_TMPDIR/sigexp, made ten days ago with a signing subkey, whose gpg makes
# signatures that expire after one day inside that day; prints the fingerprint of the key
expired_signature() {
  local exp="$TEST_TMPDIR/sigexp" past fpr
  past=$(($(date +%s) - 10 * 86400))
  mkdir -m 0700 "$exp"
  gpg --homedir "$exp" --batch --passphrase '' --pinentry-mode loopback --faked-system-time "$past" \
    --quick-gen-key "$1" ed25519 cert never 2>/dev/null
  fpr=$(gpg --homedir "$exp" --batch --with-colons --list-keys | awk -F: '$1 == "fpr" { print $10; exit }')
  gpg --homedir "$exp" --batch --passphrase '' --pinentry-mode loopback --faked-system-time "$past" \
    --quick-add-key "$fpr" ed25519 sign never 2>/dev/null
  printf '%s\n' "faked-system-time $((past + 3600))" 'default-sig-expire 1d' >"$exp/gpg.conf"
  printf '%s\n' "$fpr"
}

@test "aur_others: takes a commit of GPG_KEY_ID whose signature expired as own" {
  local fpr
  source "$TEST_TMPDIR/scripts/lib.sh"
  fpr=$(expired_signature 'Test Own <own@test>')
  GNUPGHOME="$TEST_TMPDIR/sigexp" sig_commit aurtomator aurtomator@users.noreply.github.com \
    "1.0.0 release from github-release" "$fpr"
  sig_commit aurtomator aurtomator@users.noreply.github.com "1.0.5 release from github-release"
  gpg --homedir "$TEST_TMPDIR/sigexp" --batch --armor --export "$fpr" | gpg --batch --quiet --import 2>/dev/null
  GPG_KEY_ID="$fpr" run publish_others
  [ "$status" -eq 0 ]
  [ "$output" = "$(lines_of HEAD unsigned)" ]
}

@test "aur_others: marks a commit of a key of maintainers/ whose signature expired as expired" {
  local fpr sub
  source "$TEST_TMPDIR/scripts/lib.sh"
  own_commit 1.0.0
  fpr=$(expired_signature 'Tess Old <old@test>')
  sub=$(gpg --homedir "$TEST_TMPDIR/sigexp" --batch --with-colons --list-keys "$fpr" | awk -F: '$1 == "sub" { print $5 }')
  GNUPGHOME="$TEST_TMPDIR/sigexp" sig_commit "Tess Old" old@test "Add a patch" "$fpr"
  mkdir "$TEST_TMPDIR/maintainers"
  gpg --homedir "$TEST_TMPDIR/sigexp" --batch --armor --export "$fpr" >"$TEST_TMPDIR/maintainers/$fpr.asc"
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run publish_others
  [ "$status" -eq 0 ]
  [ "$output" = "$(lines_of HEAD "key $sub expired")" ]
}

@test "aur_others: lists every commit when revoked subkeys of GPG_KEY_ID made all its signatures" {
  local fpr sub
  source "$TEST_TMPDIR/scripts/lib.sh"
  gpg --batch --passphrase '' --pinentry-mode loopback --quick-gen-key 'Test Own <own@test>' ed25519 cert never 2>/dev/null
  fpr=$(key_fpr own@test)
  gpg --batch --passphrase '' --pinentry-mode loopback --quick-add-key "$fpr" ed25519 sign never 2>/dev/null
  sub=$(gpg --batch --with-colons --list-keys "$fpr" | awk -F: '$1 == "sub" { print $5 }')
  sig_commit aurtomator aurtomator@users.noreply.github.com "1.0.0 release from github-release" "$fpr"
  sig_commit aurtomator aurtomator@users.noreply.github.com "1.0.5 release from github-release"
  printf '%s\n' 'key 1' revkey y 0 '' y save |
    gpg --batch --passphrase '' --pinentry-mode loopback --command-fd 0 --edit-key "$fpr" 2>/dev/null
  GPG_KEY_ID="$fpr" run publish_others
  [ "$status" -eq 0 ]
  [ "$output" = "$(lines_of HEAD unsigned HEAD~1 "key $sub revoked")" ]
  rm -rf "$TEST_TMPDIR/signers"
  GPG_KEY_ID="$fpr" run aur_log "$TEST_TMPDIR/others" HEAD "$TEST_TMPDIR/signers" "$TEST_TMPDIR/maintainers"
  [ "$status" -eq 0 ]
  [ "$output" = "$(git -C "$TEST_TMPDIR/others" rev-parse HEAD)"$'\tother\n'"$(lines_of HEAD unsigned HEAD~1 "key $sub revoked")" ]
}

@test "aur_others: trusts the keys of maintainers/ without GPG_KEY_ID" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  sig_commit aurtomator aurtomator@users.noreply.github.com "1.0.0 release from github-release"
  sig_commit "Tess Trusted" trusted@test "Add a patch" "$TRUSTED_FPR"
  sig_commit "Co Author" co@example.invalid "Bump pkgrel" "$OTHER_FPR"
  trust "$TRUSTED_FPR"
  GPG_KEY_ID="" run publish_others
  [ "$status" -eq 0 ]
  [ "$output" = "$(lines_of HEAD "unverified key ${OTHER_FPR: -16}")" ]
}

@test "aur_others: lists the commits of a revoked and of an expired key of maintainers/" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  own_commit 1.0.0
  sig_commit "Rev Oked" revoked@test "Add a patch" "$REVOKED_FPR"
  cp -a "$BATS_FILE_TMPDIR/expired" "$TEST_TMPDIR/expired"
  GNUPGHOME="$TEST_TMPDIR/expired" sig_commit "Ex Pired" expired@test "Bump pkgrel" "$EXPIRED_FPR"
  mkdir "$TEST_TMPDIR/maintainers"
  cp "$BATS_FILE_TMPDIR/revoked.asc" "$TEST_TMPDIR/maintainers/$REVOKED_FPR.asc"
  cp "$BATS_FILE_TMPDIR/expired.asc" "$TEST_TMPDIR/maintainers/$EXPIRED_FPR.asc"
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run publish_others
  [ "$status" -eq 0 ]
  [ "$output" = "$(lines_of HEAD "key ${EXPIRED_FPR: -16} expired" HEAD~1 "key ${REVOKED_FPR: -16} revoked")" ]
}

@test "aur_others: lists a commit of a key of maintainers/ whose signature does not match it" {
  local commit
  source "$TEST_TMPDIR/scripts/lib.sh"
  own_commit 1.0.0
  sig_commit "Tess Trusted" trusted@test "Add a patch" "$TRUSTED_FPR"
  commit=$(git -C "$TEST_TMPDIR/others" cat-file commit HEAD | sed 's/^Add a patch$/Add two patches/' |
    git -C "$TEST_TMPDIR/others" hash-object -t commit -w --stdin)
  git -C "$TEST_TMPDIR/others" update-ref refs/heads/master "$commit"
  trust "$TRUSTED_FPR"
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run publish_others
  [ "$status" -eq 0 ]
  [ "$output" = "$(lines_of HEAD "bad signature")" ]
}

# Commits of a side branch with old dates sort below the own commit in the order of git log
@test "aur_others: lists the commits of a merged side branch whatever their dates" {
  local dir="$TEST_TMPDIR/others" side
  source "$TEST_TMPDIR/scripts/lib.sh"
  own_commit 1.0.0
  git -C "$dir" switch -q -c side
  GIT_COMMITTER_DATE='2001-01-01T00:00:00Z' sig_commit "Mal Lory" mal@example.invalid "Add an install script"
  GIT_COMMITTER_DATE='2001-01-02T00:00:00Z' sig_commit "Mal Lory" mal@example.invalid "Run the install script"
  side=$(git -C "$dir" rev-parse HEAD)
  git -C "$dir" switch -q master
  own_commit 1.1.0
  git -C "$dir" -c user.name="Mal Lory" -c user.email=mal@example.invalid -c commit.gpgsign=false \
    merge -q --no-ff -m "Merge side" side
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run publish_others
  [ "$status" -eq 0 ]
  [ "$output" = "$(lines_of HEAD unsigned "$side" unsigned "$side~1" unsigned)" ]
}

# gpg reads the signatures of the commits above the own one, and of few below it
@test "aur_others: checks no signature far below the own commit" {
  local i
  source "$TEST_TMPDIR/scripts/lib.sh"
  for i in $(seq 40); do
    sig_commit "Co Author" co@example.invalid "Change $i" "$OTHER_FPR"
  done
  own_commit 1.0.0
  sig_commit "Jane Doe" jane@example.invalid "Fix the desktop file"
  cat >"$TEST_TMPDIR/mock-bin/gpg" <<EOF
#!/usr/bin/env bash
[[ " \$* " != *" --verify "* ]] || echo verify >>"$TEST_TMPDIR/gpg-verify"
exec /usr/bin/gpg "\$@"
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/gpg"
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run publish_others
  [ "$status" -eq 0 ]
  [ "$output" = "$(lines_of HEAD unsigned)" ]
  [ "$(wc -l <"$TEST_TMPDIR/gpg-verify")" -lt 40 ]
}

@test "aur_others: lists the commits of others when git config sets log.showSignature" {
  local expected
  source "$TEST_TMPDIR/scripts/lib.sh"
  own_commit 1.0.0
  sig_commit "Jane Doe" jane@example.invalid "Fix the desktop file"
  sig_commit "Co Author" co@example.invalid "Bump pkgrel" "$OTHER_FPR"
  expected=$(lines_of HEAD "unverified key ${OTHER_FPR: -16}" HEAD~1 unsigned)
  git -C "$TEST_TMPDIR/others" config log.showSignature true
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run --separate-stderr publish_others
  [ "$status" -eq 0 ]
  [ "$output" = "$expected" ]
}

# The keyring that aur_signers makes decides which commits are of others, not the one of the wrapper
@test "aur_others: lists the commits of others when git config names a gpg with a keyring of its own" {
  local expected
  source "$TEST_TMPDIR/scripts/lib.sh"
  own_commit 1.0.0
  sig_commit "Co Author" co@example.invalid "Bump pkgrel" "$OTHER_FPR"
  expected=$(lines_of HEAD "unverified key ${OTHER_FPR: -16}")
  printf '#!/usr/bin/env bash\nGNUPGHOME=%q exec /usr/bin/gpg "$@"\n' "$GNUPGHOME" >"$TEST_TMPDIR/own-gpg"
  chmod +x "$TEST_TMPDIR/own-gpg"
  git config --global gpg.program "$TEST_TMPDIR/own-gpg"
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run --separate-stderr publish_others
  [ "$status" -eq 0 ]
  [ "$output" = "$expected" ]
}

@test "aur_commit_time: prints the commit time of a signed commit when git config sets log.showSignature" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  GIT_COMMITTER_DATE=2026-11-12T23:30:00+00:00 own_commit 1.0.0
  git -C "$TEST_TMPDIR/others" config log.showSignature true
  run --separate-stderr aur_commit_time "$TEST_TMPDIR/others" HEAD %Y-%m-%dT%H:%M:%SZ
  [ "$status" -eq 0 ]
  [ "$output" = 2026-11-12T23:30:00Z ]
}

# The key ID that gpg reports for a key outside the keyring is the one the signature claims
@test "aur_others: marks an SSH signature and two signatures in one block as unverified" {
  local dir="$TEST_TMPDIR/others" commit
  source "$TEST_TMPDIR/scripts/lib.sh"
  own_commit 1.0.0
  git -C "$dir" -c user.name="Co Author" -c user.email=co@example.invalid -c gpg.format=ssh \
    -c user.signingkey="$TEST_TMPDIR/ssh/aur.pem" commit -q --allow-empty -S -m "Bump pkgrel"
  sig_commit "Mal Lory" mal@example.invalid "Add an install script"
  git -C "$dir" cat-file commit HEAD >"$BATS_TEST_TMPDIR/payload"
  gpg --batch --armor --detach-sign -u "$OTHER_FPR" -u "$TRUSTED_FPR" -o "$BATS_TEST_TMPDIR/sig" "$BATS_TEST_TMPDIR/payload"
  commit=$(awk -v sig="$BATS_TEST_TMPDIR/sig" '!done && $0 == "" {
      lead = "gpgsig "
      while ((getline l < sig) > 0) { print lead l; lead = " " }
      done = 1
    } { print }' "$BATS_TEST_TMPDIR/payload" | git -C "$dir" hash-object -t commit -w --stdin)
  git -C "$dir" update-ref refs/heads/master "$commit"
  sig_commit "Co Author" co@example.invalid "Fix the desktop file" "$OTHER_FPR"
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run --separate-stderr publish_others
  # bats prints this when an assertion below fails
  printf 'status %s\nstdout:\n%s\nstderr:\n%s\n' "$status" "$output" "$stderr"
  [ "$status" -eq 0 ]
  [ "$output" = "$(lines_of HEAD "unverified key ${OTHER_FPR: -16}" HEAD~1 "unverified signature" HEAD~2 "unverified signature")" ]
  [ -z "$stderr" ]
}

# git writes the commit to the stdin of the SSH check, and a commit larger than a pipe holds fills it
@test "aur_others: marks an SSH-signed commit larger than a pipe as unverified" {
  local dir="$TEST_TMPDIR/others"
  source "$TEST_TMPDIR/scripts/lib.sh"
  own_commit 1.0.0
  { echo "Bump pkgrel" && echo && head -c 100000 /dev/zero | tr '\0' x && echo; } >"$BATS_TEST_TMPDIR/message"
  git -C "$dir" -c user.name="Co Author" -c user.email=co@example.invalid -c gpg.format=ssh \
    -c user.signingkey="$TEST_TMPDIR/ssh/aur.pem" commit -q --allow-empty -S -F "$BATS_TEST_TMPDIR/message"
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run --separate-stderr publish_others
  [ "$status" -eq 0 ]
  [ "$output" = "$(lines_of HEAD "unverified signature")" ]
}

# git verifies a signature that opens with this header with gpgsm, which trusts the certificate in it
@test "aur_others: lists a commit with an X.509 signature and runs no X.509 verifier" {
  local dir="$TEST_TMPDIR/others" commit
  source "$TEST_TMPDIR/scripts/lib.sh"
  cat >"$TEST_TMPDIR/mock-bin/gpgsm" <<EOF
#!/usr/bin/env bash
touch "$TEST_TMPDIR/gpgsm-ran"
printf '[GNUPG:] NEWSIG\n[GNUPG:] GOODSIG 0123456789ABCDEF Leaf\n[GNUPG:] TRUST_UNDEFINED 0 shell\n'
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/gpgsm"
  own_commit 1.0.0
  commit=$(printf '%s\n' "tree $(git -C "$dir" rev-parse 'HEAD^{tree}')" "parent $(git -C "$dir" rev-parse HEAD)" \
    'author Mal Lory <mal@example.invalid> 1700000000 +0000' 'committer Mal Lory <mal@example.invalid> 1700000000 +0000' \
    'gpgsig -----BEGIN SIGNED MESSAGE-----' ' MIIBAA==' ' -----END SIGNED MESSAGE-----' '' 'Add an install script' |
    git -C "$dir" hash-object -t commit -w --stdin)
  git -C "$dir" update-ref refs/heads/master "$commit"
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run publish_others
  [ "$status" -eq 0 ]
  [ "$output" = "$(lines_of HEAD unsigned)" ]
  [ ! -e "$TEST_TMPDIR/gpgsm-ran" ]
}

@test "aur_others: lists the commits of a key whose file of maintainers/ verify refuses" {
  local dir="$TEST_TMPDIR/maintainers" elsewhere="$BATS_TEST_TMPDIR/elsewhere" kind
  source "$TEST_TMPDIR/scripts/lib.sh"
  own_commit 1.0.0
  sig_commit "Tess Trusted" trusted@test "Add a patch" "$TRUSTED_FPR"
  sig_commit "Co Author" co@example.invalid "Bump pkgrel" "$OTHER_FPR"
  trust "$OTHER_FPR"
  mkdir "$elsewhere"
  gpg --batch --armor --export "$TRUSTED_FPR" >"$elsewhere/trusted.asc"
  gpg --batch --pinentry-mode loopback --passphrase '' --armor --export-secret-keys "$TRUSTED_FPR" >"$elsewhere/secret.asc"
  gpg --batch --export "$TRUSTED_FPR" >"$elsewhere/trusted.gpg"
  for kind in other second subkey link big secret mixed binary trail; do
    case $kind in
      other) cp "$dir/$OTHER_FPR.asc" "$dir/$TRUSTED_FPR.asc" ;;
      second) cat "$elsewhere/trusted.asc" "$dir/$OTHER_FPR.asc" >"$dir/$TRUSTED_FPR.asc" ;;
      subkey) cp "$elsewhere/trusted.asc" "$dir/$TRUSTED_SUB.asc" ;;
      link) ln -s "$elsewhere/trusted.asc" "$dir/$TRUSTED_FPR.asc" ;;
      big) cp "$BATS_FILE_TMPDIR/trusted-big.asc" "$dir/$TRUSTED_FPR.asc" ;;
      secret) cp "$elsewhere/secret.asc" "$dir/$TRUSTED_FPR.asc" ;;
      mixed) cat "$elsewhere/trusted.asc" "$elsewhere/secret.asc" "$elsewhere/trusted.asc" >"$dir/$TRUSTED_FPR.asc" ;;
      binary) cp "$elsewhere/trusted.gpg" "$dir/$TRUSTED_FPR.asc" ;;
      trail) { cat "$elsewhere/trusted.asc" && echo trailing; } >"$dir/$TRUSTED_FPR.asc" ;;
    esac
    GPG_KEY_ID="$NOPASS_SUBKEY_ID" run --separate-stderr publish_others
    [ "$status" -eq 0 ]
    [ "$output" = "$(lines_of HEAD~1 "unverified key ${TRUSTED_SUB: -16}")" ]
    if [[ "$kind" == link ]]; then
      [[ "$stderr" == *"maintainers/ holds 1 entries that are no regular file named <fingerprint>.asc"* ]]
    else
      [[ "$stderr" == *"maintainers/$TRUSTED_FPR.asc: "* || "$stderr" == *"maintainers/$TRUSTED_SUB.asc: "* ]]
    fi
    rm -f "$dir/$TRUSTED_FPR.asc" "$dir/$TRUSTED_SUB.asc"
  done
  [ "$(stat -c %s "$BATS_FILE_TMPDIR/trusted-big.asc")" -gt 65536 ]
}

@test "aur_others: lists the commits of the keys of maintainers/ when it is a link or no directory" {
  local elsewhere="$BATS_TEST_TMPDIR/elsewhere"
  source "$TEST_TMPDIR/scripts/lib.sh"
  own_commit 1.0.0
  sig_commit "Tess Trusted" trusted@test "Add a patch" "$TRUSTED_FPR"
  trust "$TRUSTED_FPR"
  mv "$TEST_TMPDIR/maintainers" "$elsewhere"
  ln -s "$elsewhere" "$TEST_TMPDIR/maintainers"
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run --separate-stderr publish_others
  [ "$status" -eq 0 ]
  [ "$output" = "$(lines_of HEAD "unverified key ${TRUSTED_SUB: -16}")" ]
  [ -n "$stderr" ]
  rm "$TEST_TMPDIR/maintainers"
  cp "$elsewhere/$TRUSTED_FPR.asc" "$TEST_TMPDIR/maintainers"
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run --separate-stderr publish_others
  [ "$status" -eq 0 ]
  [ "$output" = "$(lines_of HEAD "unverified key ${TRUSTED_SUB: -16}")" ]
  [ -n "$stderr" ]
}

# Key files of fingerprints 0...1 to 0...100 in hex and the entries of other kinds sort before the key, and
# find lists them in reverse order of names; run-as-builder hands publish the first 256 key files alone
@test "aur_signers: takes the keys of the first 256 key files of maintainers/ by name" {
  local i dir="$TEST_TMPDIR/maintainers"
  source "$TEST_TMPDIR/scripts/lib.sh"
  printf '#!/bin/sh\n/usr/bin/find "$@" | LC_ALL=C sort -rz\n' >"$TEST_TMPDIR/mock-bin/find"
  chmod +x "$TEST_TMPDIR/mock-bin/find"
  own_commit 1.0.0
  sig_commit "Tess Trusted" trusted@test "Add a patch" "$TRUSTED_FPR"
  trust "$TRUSTED_FPR"
  for ((i = 1; i < 256; i++)); do
    printf 'key\n' >"$dir/$(printf '%040X' "$i").asc"
  done
  mkdir "$dir/.1" "$dir/.2"
  ln -s "$TRUSTED_FPR.asc" "$dir/$(printf '%040X' 0).asc"
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run --separate-stderr publish_others
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [[ "$stderr" == *"maintainers/ holds 3 entries that are no regular file named <fingerprint>.asc"* ]]
  printf 'key\n' >"$dir/$(printf '%040X' 256).asc"
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run --separate-stderr publish_others
  [ "$status" -eq 0 ]
  [ "$output" = "$(lines_of HEAD "unverified key ${TRUSTED_SUB: -16}")" ]
  [[ "$stderr" == *"maintainers/ holds 257 key files"* ]]
}

@test "aur_signers: prints no key when the keyring lacks the key of GPG_KEY_ID" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  GPG_KEY_ID=0000000000000000 run --separate-stderr aur_signers "$TEST_TMPDIR/signers"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
  [ -n "$stderr" ]
}

@test "aur_signers: prints no key when GPG_KEY_ID matches more than one key" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  GPG_KEY_ID="test" run --separate-stderr aur_signers "$TEST_TMPDIR/signers"
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# Helper: succeeds when a commit that GPG_KEY_ID signed under another author name is own with line $1 in gpg.conf
own_head_with_gpg_conf() {
  source "$TEST_TMPDIR/scripts/lib.sh"
  stage_aur_update
  GIT_AUTHOR_NAME=Old GPG_KEY_ID="$NOPASS_SUBKEY_ID" run aur_commit_push "$AUR_DIR" 2.0.0 test
  [ "$status" -eq 0 ]
  echo "$1" >"$GNUPGHOME/gpg.conf"
  GPG_KEY_ID="$NOPASS_SUBKEY_ID" run aur_log "$AUR_DIR" HEAD "$TEST_TMPDIR/signers" "$TEST_TMPDIR/none"
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\town'* ]]
}

@test "aur_log: takes a commit of GPG_KEY_ID as own when gpg.conf names a second keyring with the key" {
  mkdir -m 0700 "$TEST_TMPDIR/make-ring"
  gpg --batch --export "$NOPASS_MASTER_ID" | gpg --homedir "$TEST_TMPDIR/make-ring" --batch --import 2>/dev/null
  own_head_with_gpg_conf "keyring $TEST_TMPDIR/make-ring/pubring.kbx"
}

@test "aur_log: takes a commit of GPG_KEY_ID as own when gpg refuses gpg.conf" {
  own_head_with_gpg_conf no-such-option
}

# === setup.sh GPG step with real keys ===

@test "gpg-real: setup.sh refuses a master key" {
  run "$TEST_TMPDIR/scripts/setup.sh" gpg \
    --gpg-key "$NOPASS_MASTER_ID" --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"$NOPASS_MASTER_ID is a primary key"* ]]
}

@test "gpg-real: setup.sh refuses a master key with a passphrase" {
  run "$TEST_TMPDIR/scripts/setup.sh" gpg \
    --gpg-key "$WITHPASS_MASTER_ID" --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"is a primary key"* ]]
  [[ "$output" != *"Cannot remove passphrase"* ]]
}

# gpg selects the primary key for its e-mail address and for its fingerprint with spaces
@test "gpg-real: setup.sh refuses the primary key by its fingerprint with spaces and by e-mail" {
  local fpr
  fpr=$(gpg --list-secret-keys --with-colons "$NOPASS_MASTER_ID" | awk -F: '$1 == "fpr" { print $10; exit }')
  run env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE "$TEST_TMPDIR/scripts/setup.sh" gpg \
    --gpg-key "$(sed -E 's/(.{4})/\1 /g' <<<"$fpr")" --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"$fpr is a primary key"* ]]
  run env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE "$TEST_TMPDIR/scripts/setup.sh" gpg \
    --gpg-key nopass@test --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"nopass@test is no key ID or fingerprint in hex"* ]]
}

# Runs gpg with the options of the v5 tests, again while it fails with No secret key: gpg 2.4.9
# with libgcrypt 1.12.4 reads a leading 0x02, 0x03 or 0x40 of a new ed448 point as a prefix
v5_gpg() {
  local err="$TEST_TMPDIR/v5-gpg.err"
  for _ in 1 2 3 4 5; do
    if env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE gpg --batch --compliance=gnupg \
      --pinentry-mode loopback --passphrase '' "$@" 2>"$err"; then
      return 0
    fi
    grep -q 'No secret key' "$err" || break
  done
  cat "$err" >&2
  return 1
}

# gpg makes v5 keys for ed448, and their key IDs are the first 64 bits of the fingerprint
@test "gpg-real: setup.sh refuses the primary key of a v5 key by its key IDs" {
  local keys fpr id
  v5_gpg --quick-gen-key "Test V5 <v5@test>" ed448 sign never
  keys=$(gpg --batch --with-colons --list-secret-keys v5@test)
  fpr=$(awk -F: '$1 == "fpr" { print $10; exit }' <<<"$keys")
  id=$(awk -F: '$1 == "sec" { print $5; exit }' <<<"$keys")
  [ "${#fpr}" -eq 64 ]
  [ "$id" = "${fpr:0:16}" ]
  for id in "$id" "${id:0:8}"; do
    run env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE "$TEST_TMPDIR/scripts/setup.sh" gpg \
      --gpg-key "$id" --non-interactive
    [ "$status" -eq 1 ]
    [[ "$output" == *"$id is a primary key"* ]]
  done
}

@test "gpg-real: setup.sh takes a signing subkey of a v5 key by its key IDs" {
  local fpr id
  v5_gpg --quick-gen-key "Test V5 <v5@test>" ed448 cert never
  fpr=$(gpg --batch --with-colons --list-secret-keys v5@test | awk -F: '$1 == "fpr" { print $10; exit }')
  v5_gpg --quick-add-key "$fpr" ed448 sign never
  id=$(gpg --batch --with-colons --list-secret-keys v5@test | awk -F: '$1 == "ssb" { print $5; exit }')
  for id in "$id" "${id:0:8}"; do
    run env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE "$TEST_TMPDIR/scripts/setup.sh" gpg \
      --gpg-key "$id" --non-interactive
    [ "$status" -eq 0 ]
    [[ "$output" == *"GPG key: $id"*" (no passphrase, ready for CI)"* ]]
  done
}

# gpg finds no subkey by its ID when one of the primary key and the subkey is v4 and the other v5, and
# exports no v5 subkey by 8 digits
@test "gpg-real: setup.sh writes the secret of a subkey of v4 and v5 keys by each ID that gpg lists" {
  local primary sub user id file verify="$TEST_TMPDIR/verify"
  printf '#!/bin/sh\nexit 1\n' >"$MOCK_DIR/gh"
  for primary in ed25519 ed25519/v5; do
    for sub in ed25519 ed25519/v5; do
      user="${primary//\//}-${sub//\//}@test"
      v5_gpg --quick-gen-key "Test <$user>" "$primary" cert never
      v5_gpg --quick-add-key "$(key_fpr "$user")" "$sub" sign never
      id=$(last_field "$user" ssb 5)
      # Short IDs are the end of a v4 fingerprint and the start of a v5 one
      if [[ "$sub" == */v5 ]]; then
        set -- "$id" "${id:0:8}"
      else
        set -- "$id" "${id: -8}"
      fi
      for id in "$@"; do
        run_setup gpg secrets --gpg-key "$id" --non-interactive
        [ "$status" -eq 0 ]
        file=$(echo "$TEST_TMPDIR"/tmp/GPG_SIGNING_KEY.*)
        mkdir -m 0700 "$verify"
        gpg --homedir "$verify" --batch --import "$file"
        gpg --homedir "$verify" --batch --pinentry-mode error --sign --local-user "$(last_field "$user" fpr 10)!" <<<test >/dev/null
        end_ring "$verify"
        rm -r "$verify" "$file"
      done
    done
  done
}

# gpg signs with another subkey of the key when the ID without ! names a subkey that cannot sign
@test "gpg-real: setup.sh refuses an encryption or authentication subkey" {
  local usage algo id
  for usage in encr auth; do
    algo=ed25519
    [[ "$usage" != encr ]] || algo=cv25519
    id=$(add_subkey nopass@test "$algo" "$usage")
    run env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE "$TEST_TMPDIR/scripts/setup.sh" gpg \
      --gpg-key "$id" --non-interactive
    [ "$status" -eq 1 ]
    [[ "$output" == *"$id cannot sign"* ]]
    [[ "$output" != *"ready for CI"* ]]
  done
}

# secrets alone takes the key ID that the gpg step of an earlier run saved
@test "gpg-real: setup.sh secrets refuses a saved primary key or subkey that cannot sign" {
  local id
  id=$(add_subkey nopass@test cv25519 encr)
  cat >"$MOCK_DIR/gh" <<EOF
#!/usr/bin/env bash
if [[ "\$1 \$2" == "secret set" ]]; then
  echo "\$3" >>"$TEST_TMPDIR/secrets-set"
  cat >/dev/null
fi
exit 0
EOF
  chmod +x "$MOCK_DIR/gh"

  write_gpg_config "$id"
  run env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"$id cannot sign"* ]]
  write_gpg_config "$NOPASS_MASTER_ID"
  run env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"$NOPASS_MASTER_ID is a primary key"* ]]
  [ ! -e "$TEST_TMPDIR/secrets-set" ]
}

@test "gpg-real: setup.sh verify signs with the saved subkey alone" {
  local id
  id=$(add_subkey nopass@test cv25519 encr)
  write_gpg_config "$id"
  run env -u DISPLAY -u WAYLAND_DISPLAY -u XDG_SESSION_TYPE "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [[ "$output" == *"GPG: cannot sign with $id"* ]]
  [[ "$output" != *"GPG: signing works"* ]]
}

@test "gpg-real: setup.sh verify signs with the saved subkey when gpg.conf names a key with a passphrase" {
  echo "pinentry-program /usr/bin/false" >>"$GNUPGHOME/gpg-agent.conf"
  echo "local-user withpass@test" >"$GNUPGHOME/gpg.conf"
  write_gpg_config "$NOPASS_SUBKEY_ID"
  run_setup verify --non-interactive
  [[ "$output" == *"GPG: signing works with $NOPASS_SUBKEY_ID"* ]]
}

@test "gpg-real: setup.sh rejects nonexistent key" {
  run "$TEST_TMPDIR/scripts/setup.sh" gpg \
    --gpg-key "0000000000000999" --non-interactive
  [ "$status" -ne 0 ]
  [[ "$output" == *"Key not found"* ]]
}

# === Full setup.sh run with real keys ===

@test "gpg-real: full setup with no-passphrase key" {
  cat >"$TEST_TMPDIR/.aurtomator.conf" <<EOF
GIT_AUTHOR_NAME='Test'
GIT_AUTHOR_EMAIL='test@test.com'
AUR_SSH_KEY='$TEST_TMPDIR/ssh/aur.pem'
EOF

  run "$TEST_TMPDIR/scripts/setup.sh" gpg \
    --gpg-key "$NOPASS_SUBKEY_ID" --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"no passphrase, ready for CI"* ]]
  grep -qx "GPG_KEY_ID='$NOPASS_SUBKEY_ID'" "$TEST_TMPDIR/.aurtomator.conf"
}

@test "gpg-real: config clears GPG_KEY_ID when passphrase key skipped" {
  cat >"$TEST_TMPDIR/.aurtomator.conf" <<EOF
GIT_AUTHOR_NAME='Test'
GIT_AUTHOR_EMAIL='test@test.com'
AUR_SSH_KEY='$TEST_TMPDIR/ssh/aur.pem'
EOF

  run "$TEST_TMPDIR/scripts/setup.sh" gpg \
    --gpg-key "$WITHPASS_SUBKEY_ID" --non-interactive
  [ "$status" -eq 0 ]
  grep -qx "GPG_KEY_ID=''" "$TEST_TMPDIR/.aurtomator.conf"
}

@test "aur_own_commit: fails on a ref that names no commit" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  stage_aur_update
  run aur_own_commit "$AUR_DIR" 0123456789abcdef0123456789abcdef01234567 ""
  [ "$status" -eq 1 ]
  run aur_own_commit "$AUR_DIR" "HEAD^{tree}" ""
  [ "$status" -eq 1 ]
}

@test "aur_own_commit: fails when git log fails on the authors of the AUR clone" {
  source "$TEST_TMPDIR/scripts/lib.sh"
  stage_aur_update
  fail_git '--format=%H%x00%an%x00%ae'
  run aur_own_commit "$AUR_DIR" HEAD ""
  [ "$status" -eq 1 ]
}

# C holds the primary key of A as a subkey of the same creation time, so with the same fingerprint, and stands
# before A in the keyring, where gpg lists the keys in the order of their import
@test "gpg-real: setup.sh refuses a primary key that another key holds as a subkey" {
  local a_fpr c_fpr created grip id make="$TEST_TMPDIR/make-ring"
  mkdir -m 0700 "$make" "$TEST_TMPDIR/adopted"
  GNUPGHOME="$make"
  v5_gpg --quick-gen-key 'Key A <a@test>' ed25519 sign never
  a_fpr=$(key_fpr a@test)
  gpg --batch --export-secret-keys "$a_fpr" >"$TEST_TMPDIR/a.sec"
  created=$(last_field a@test sec 6)
  grip=$(last_field a@test grp 10)
  v5_gpg --faked-system-time "$((created - 100))!" --quick-gen-key 'Key C <c@test>' ed25519 cert never
  c_fpr=$(key_fpr c@test)
  printf '%s\n' addkey 13 "$grip" Q 0 save |
    v5_gpg --no-tty --expert --faked-system-time "$created!" --command-fd 0 --edit-key "$c_fpr"
  gpg --batch --export-secret-keys "$c_fpr" >"$TEST_TMPDIR/c.sec"
  end_ring "$make"
  GNUPGHOME="$TEST_TMPDIR/adopted"
  gpg --batch --quiet --import "$TEST_TMPDIR/c.sec" 2>/dev/null
  gpg --batch --quiet --import "$TEST_TMPDIR/a.sec" 2>/dev/null
  [ "$(gpg --batch --with-colons --list-secret-keys "$a_fpr" | awk -F: '$1 == "fpr" { print $10; exit }')" = "$c_fpr" ]
  for id in "$a_fpr" "${a_fpr: -16}" "${a_fpr: -8}"; do
    run_setup gpg --gpg-key "$id" --non-interactive
    [ "$status" -eq 1 ]
    [[ "$output" == *"is a primary key"* ]]
  done
}
