#!/usr/bin/env bats

load helpers/setup.sh
bats_require_minimum_version 1.5.0

setup() {
  setup_test_env

  # Create mock GPG key list output
  MOCK_DIR="$TEST_TMPDIR/mock-bin"

  # Mock gpg: accepts specific key IDs, with or without "!", and logs its
  # arguments to $TEST_TMPDIR/gpg.args; its exports hold one secret subkey
  cat >"$MOCK_DIR/gpg" <<'MOCKEOF'
#!/usr/bin/env bash
echo "$*" >>"$TEST_TMPDIR/gpg.args"
[[ "${1:-}" != --no-options ]] || shift
if [[ "$*" == *"--list-packets"* ]]; then
  if grep -q mocked; then
    printf ':secret key packet:\n\tgnu-dummy, algo: 0, simple checksum, hash: 0\n\tkeyid: ABCDEF1234567890\n'
    printf ':secret sub key packet:\n\tkeyid: 5B00000000000002\n'
  fi
  exit 0
fi
if [[ "$*" == "--batch --list-secret-keys --with-colons" ]]; then
  for key in ABCDEF1234567890:5B00000000000002:600D000000000123 A000000000000001 FEDCBA0987654321:9A55000000000003; do
    echo "sec:u:255:22:${key%%:*}:1767225600:::u:::scESC:::+::ed25519:::0:"
    echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFF${key%%:*}:"
    [[ "$key" != *:* ]] || for sub in $(tr : ' ' <<<"${key#*:}"); do
      echo "ssb:u:255:22:$sub:1767225600::::::s:::+::ed25519::"
      echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFF$sub:"
    done
  done
  exit 0
fi
if [[ "$*" == *"--export --export-options export-clean"* ]]; then
  printf '%s\n' "-----BEGIN PGP PUBLIC KEY BLOCK-----" "mocked-public ${*: -1}" "-----END PGP PUBLIC KEY BLOCK-----"
  exit 0
fi
for arg in "$@"; do
  case "$arg" in
    600D000000000123|5B00000000000002|600D000000000123!|5B00000000000002!)
      if [[ "$*" == *"--with-colons"* ]]; then
        echo "sec:u:255:22:ABCDEF1234567890:1767225600:::u:::scESC:::+::ed25519:::0:"
        echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFFABCDEF1234567890:"
        echo "ssb:u:255:22:5B00000000000002:1767225600::::::s:::+::ed25519::"
        echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFF5B00000000000002:"
        echo "ssb:u:255:22:600D000000000123:1767225600::::::s:::+::ed25519::"
        echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFF600D000000000123:"
        exit 0
      fi
      if [[ "$*" == *"--list-secret-keys"* ]]; then
        echo "sec   ed25519/MASTERAAA 2026-01-01 [SC]"
        echo "      ABCDEF1234567890"
        echo "uid           [ultimate] Test User <test@test>"
        echo "ssb   ed25519/5B00000000000002 2026-01-01 [S]"
        exit 0
      fi
      if [[ "$*" == *"--sign"* || "$*" == *"--batch"*"--sign"* ]]; then
        echo "-----BEGIN PGP SIGNATURE-----"
        echo "mocked"
        echo "-----END PGP SIGNATURE-----"
        exit 0
      fi
      if [[ "$*" == *"--export-secret-subkeys"* ]]; then
        echo "-----BEGIN PGP PRIVATE KEY BLOCK-----"
        echo "mocked-clean"
        echo "-----END PGP PRIVATE KEY BLOCK-----"
        exit 0
      fi
      exit 0
      ;;
    A000000000000001|FFFFFFFFFFFFFFFFFFFFFFFFA000000000000001)
      if [[ "$*" == *"--list-secret-keys"* && "$*" == *"--with-colons"* ]]; then
        echo "sec:u:255:22:A000000000000001:1767225600:::u:::scESC:::+:::23::0:"
        echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFFA000000000000001:"
        exit 0
      fi
      if [[ "$*" == *"--list-secret-keys"* ]]; then
        echo "sec   ed25519/A000000000000001 2026-01-01 [SC]"
        echo "      1234567890ABCDEF"
        echo "uid           [ultimate] Master User <master@test>"
        exit 0
      fi
      if [[ "$*" == *"--sign"* || "$*" == *"--batch"*"--sign"* ]]; then
        echo "-----BEGIN PGP SIGNATURE-----"
        echo "mocked"
        echo "-----END PGP SIGNATURE-----"
        exit 0
      fi
      if [[ "$*" == *"--export-secret-subkeys"* ]]; then
        echo "-----BEGIN PGP PRIVATE KEY BLOCK-----"
        echo "mocked-master"
        echo "-----END PGP PRIVATE KEY BLOCK-----"
        exit 0
      fi
      exit 0
      ;;
    9A55000000000003|9A55000000000003!)
      if [[ "$*" == *"--with-colons"* ]]; then
        echo "sec:u:255:22:FEDCBA0987654321:1767225600:::u:::scESC:::+::ed25519:::0:"
        echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFFFEDCBA0987654321:"
        echo "ssb:u:255:22:9A55000000000003:1767225600::::::s:::+::ed25519::"
        echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFF9A55000000000003:"
        exit 0
      fi
      if [[ "$*" == *"--list-secret-keys"* ]]; then
        echo "sec   ed25519/MASTERXXX 2026-01-01 [SC]"
        echo "      FEDCBA0987654321"
        echo "uid           [ultimate] Pass User <pass@test>"
        echo "ssb   ed25519/9A55000000000003 2026-01-01 [S]"
        exit 0
      fi
      if [[ "$*" == *"--batch"*"--sign"* ]]; then
        echo "gpg: signing failed: No secret key" >&2
        exit 2
      fi
      if [[ "$*" == *"--export-secret-subkeys"* ]]; then
        echo "-----BEGIN PGP PRIVATE KEY BLOCK-----"
        echo "mocked-encrypted"
        echo "-----END PGP PRIVATE KEY BLOCK-----"
        exit 0
      fi
      if [[ "$*" == *"--edit-key"* ]]; then
        exit 0
      fi
      exit 0
      ;;
    BAD0000000000999)
      if [[ "$*" == *"--list-secret-keys"* ]]; then
        echo "gpg: error reading key: No public key" >&2
        exit 2
      fi
      ;;
  esac
done
# Default: pass through for unrecognized calls
exit 0
MOCKEOF
  chmod +x "$MOCK_DIR/gpg"

  # Mock gpgconf (for the reload of the agent)
  cat >"$MOCK_DIR/gpgconf" <<'MOCKEOF'
#!/usr/bin/env bash
exit 0
MOCKEOF
  chmod +x "$MOCK_DIR/gpgconf"

  # Mock ssh
  cat >"$MOCK_DIR/ssh" <<'MOCKEOF'
#!/usr/bin/env bash
if [[ "$*" == *"aur.archlinux.org"* ]]; then
  echo "Welcome to AUR! Your SSH key is working."
  exit 1  # AUR always exits 1 even on success
fi
exit 1
MOCKEOF
  chmod +x "$MOCK_DIR/ssh"

  # Mock gh that is logged in and answers from $GH_HAS_ISSUES, $GH_WORKFLOWS, $GH_SECRETS, $GH_ISSUES
  # (the JSON of the open issues of label auto-update) and $GH_LATEST; $GH_API_FAIL fails its reads
  cat >"$MOCK_DIR/gh" <<'MOCKEOF'
#!/usr/bin/env bash
case "$1" in
  auth)
    echo "Logged in to github.com as testuser"
    exit 0
    ;;
  api)
    case "$*" in
      "api repos/"*" --jq .has_issues")
        [[ -z "${GH_API_FAIL:-}" ]] || exit 1
        echo "${GH_HAS_ISSUES-true}"
        ;;
      "api repos/"*'/actions/workflows --jq .workflows[] | "\(.path) \(.state)"')
        [[ -z "${GH_API_FAIL:-}" ]] || exit 1
        printf '%s\n' "${GH_WORKFLOWS-$'.github/workflows/check-updates.yml active\n.github/workflows/validate.yml active'}"
        ;;
      "api repos/staticwire/aurtomator/releases/latest --jq .tag_name")
        [[ -n "${GH_LATEST:-}" ]] || exit 1
        echo "$GH_LATEST"
        ;;
      "api user --jq "*) jq -r "${*: -1}" <<<'{"login": "testuser"}' ;;
      "api repos/"*"/issues?labels=auto-update&state=open&per_page=100 --paginate --jq "*)
        jq -r "${*: -1}" <<<"${GH_ISSUES:-[]}"
        ;;
    esac
    exit 0
    ;;
  # gh issue list --label searches, and a search stops at 1000 issues
  issue) exit 2 ;;
  secret)
    if [[ "$2" == "set" ]]; then
      cat > /dev/null 2>&1 || true  # drain stdin (piped secrets)
      if [[ " ${GH_SET_FAIL:-} " == *" $3 "* ]]; then
        echo "HTTP 403: Resource not accessible by integration" >&2
        exit 1
      fi
      echo "✓ Set Actions secret $3 for test/repo"
      exit 0
    fi
    if [[ "$2" == "list" ]]; then
      printf '%s\n' "${GH_SECRETS-$'AUR_SSH_KEY    Updated 2026-03-26\nAUR_GIT_NAME   Updated 2026-03-26\nAUR_GIT_EMAIL  Updated 2026-03-26\nGPG_SIGNING_KEY    Updated 2026-03-26'}"
      exit 0
    fi
    ;;
esac
exit 0
MOCKEOF
  chmod +x "$MOCK_DIR/gh"

  # Create real SSH key (no passphrase)
  mkdir -p "$TEST_TMPDIR/ssh"
  ssh-keygen -t ed25519 -f "$TEST_TMPDIR/ssh/aur.pem" -N "" -q

  # Init git repo with origin (for secrets step)
  git -C "$TEST_TMPDIR" init -q
  git -C "$TEST_TMPDIR" remote add origin "git@github.com:test/repo.git"
}

teardown() {
  teardown_test_env
}

# Helper: pre-populate full config for steps that need it
write_full_config() {
  cat >"$TEST_TMPDIR/.aurtomator.conf" <<EOF
GIT_AUTHOR_NAME='Test User'
GIT_AUTHOR_EMAIL='test@test.com'
GPG_KEY_ID='${1:-}'
AUR_SSH_KEY='$TEST_TMPDIR/ssh/aur.pem'
EOF
}

# Helper: gh that fails auth, so the secrets step prints manual instructions
mock_gh_unavailable() {
  cat >"$TEST_TMPDIR/mock-bin/gh" <<'EOF'
#!/usr/bin/env bash
exit 1
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/gh"
}

# Helper: ssh that the AUR refuses, as for a key missing from the account
mock_ssh_denied() {
  cat >"$TEST_TMPDIR/mock-bin/ssh" <<'EOF'
#!/usr/bin/env bash
echo "aur@aur.archlinux.org: Permission denied (publickey)." >&2
exit 255
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/ssh"
}

# Helper: ssh that runs the bash line $1
mock_ssh() {
  printf '#!/usr/bin/env bash\n%s\n' "$1" >"$MOCK_DIR/ssh"
}

# Helper: gpg for the passphrase strip of 9A55000000000003; the main keyring exports the key with its
# passphrase, and the temporary keyring (--homedir) exports the copy and lists its keys as GPG_KEYGRIPS has them
mock_gpg_strip_flow() {
  cat >"$TEST_TMPDIR/mock-bin/gpg" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *--with-keygrip*)
    if [[ -n "${GPG_KEYGRIPS:-}" ]]; then
      printf '%s\n' "$GPG_KEYGRIPS"
      exit 0
    fi
    echo "ssb   ed25519/9A55000000000003 2026-01-01 [S]"
    echo "      Keygrip = 0123456789ABCDEF0123456789ABCDEF01234567"
    ;;
  *"--export --export-options export-clean"*) printf '%s\n' "-----BEGIN PGP PUBLIC KEY BLOCK-----" mocked-public "-----END PGP PUBLIC KEY BLOCK-----" ;;
  *--homedir*--export-secret-subkeys*)
    echo "-----BEGIN PGP PRIVATE KEY BLOCK-----"
    echo "mocked-passphrase-free"
    echo "-----END PGP PRIVATE KEY BLOCK-----"
    ;;
  *--export-secret-subkeys*)
    echo "-----BEGIN PGP PRIVATE KEY BLOCK-----"
    echo "mocked-encrypted"
    echo "-----END PGP PRIVATE KEY BLOCK-----"
    ;;
  *--import*) cat >/dev/null ;;
  *--list-packets*)
    printf ':secret key packet:\n\tgnu-dummy, algo: 0, simple checksum, hash: 0\n'
    printf ':secret sub key packet:\n\tkeyid: 9A55000000000003\n'
    ;;
  *--with-colons*)
    echo "sec:u:255:22:FEDCBA0987654321:1767225600:::u:::scESC:::+::ed25519:::0:"
    echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFFFEDCBA0987654321:"
    echo "ssb:u:255:22:9A55000000000003:1767225600::::::s:::+::ed25519::"
    echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFF9A55000000000003:"
    ;;
  *--list-secret-keys*)
    echo "sec   ed25519/MASTERXXX 2026-01-01 [SC]"
    echo "ssb   ed25519/9A55000000000003 2026-01-01 [S]"
    ;;
  *--sign*) exit 2 ;;
esac
exit 0
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/gpg"
  cat >"$TEST_TMPDIR/mock-bin/gpg-connect-agent" <<'EOF'
#!/usr/bin/env bash
echo "OK"
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/gpg-connect-agent"
}

# === Argument parsing ===

@test "setup: --help exits 0" {
  run "$TEST_TMPDIR/scripts/setup.sh" --help
  [ "$status" -eq 0 ]
  [[ "$output" == *"setup.sh"* ]]
}

@test "setup: an option without its value names the option" {
  local option
  for option in --git-name --git-email --gpg-key --ssh-key; do
    run "$TEST_TMPDIR/scripts/setup.sh" identity "$option"
    [ "$status" -eq 1 ]
    [ "$output" = "$option needs a value (see '$TEST_TMPDIR/scripts/setup.sh --help')" ]
  done
}

@test "setup: unknown flag exits 1" {
  run "$TEST_TMPDIR/scripts/setup.sh" --bogus-flag
  [ "$status" -eq 1 ]
  [[ "$output" == *"Unknown option"* ]]
}

# === Identity step ===

@test "setup identity: sets git author via CLI flags" {
  run "$TEST_TMPDIR/scripts/setup.sh" identity \
    --git-name "Jane Doe" --git-email "jane@example.com" \
    --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"Git author: Jane Doe"* ]]
  grep -qx "GIT_AUTHOR_NAME='Jane Doe'" "$TEST_TMPDIR/.aurtomator.conf"
  grep -qx "GIT_AUTHOR_EMAIL='jane@example.com'" "$TEST_TMPDIR/.aurtomator.conf"
}

@test "setup identity: writes nothing through a .aurtomator.conf link to a missing file" {
  mkdir "$TEST_TMPDIR/outside"
  ln -s outside/created "$TEST_TMPDIR/.aurtomator.conf"
  run "$TEST_TMPDIR/scripts/setup.sh" identity \
    --git-name "Jane Doe" --git-email "jane@example.com" \
    --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *".aurtomator.conf is a symbolic link"* ]]
  [ ! -e "$TEST_TMPDIR/outside/created" ]
}

# ${value@Q} writes $'...' for a letter outside ASCII under the C locale, which load_config refuses
@test "setup identity: saves a name that load_config reads back under the C locale" {
  LC_ALL=C run "$TEST_TMPDIR/scripts/setup.sh" identity \
    --git-name "José O'Neil" --git-email "jose@example.com" --non-interactive
  [ "$status" -eq 0 ]
  grep -qxF "GIT_AUTHOR_NAME='José O'\''Neil'" "$TEST_TMPDIR/.aurtomator.conf"
  run bash -c 'source "$1/scripts/lib.sh" && load_config && printf "%s\n" "$GIT_AUTHOR_NAME"' _ "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [ "$output" = "José O'Neil" ]
}

@test "setup identity: refuses a name with a control character" {
  run "$TEST_TMPDIR/scripts/setup.sh" identity \
    --git-name $'Jane\tDoe' --git-email "jane@example.com" --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"'GIT_AUTHOR_NAME' holds a control character, which '.aurtomator.conf' cannot keep"* ]]
  [ ! -e "$TEST_TMPDIR/.aurtomator.conf" ]
}

# load_config refuses such a value under a UTF-8 locale
@test "setup identity: refuses a value with a byte that is no UTF-8 in every locale" {
  local locale
  for locale in C C.UTF-8; do
    LC_ALL=$locale run "$TEST_TMPDIR/scripts/setup.sh" identity \
      --git-name $'Jos\xe9' --git-email "jane@example.com" --non-interactive
    [ "$status" -eq 1 ]
    [[ "$output" == *"'GIT_AUTHOR_NAME' holds a byte that is no UTF-8, which '.aurtomator.conf' cannot keep"* ]]
    [ ! -e "$TEST_TMPDIR/.aurtomator.conf" ]
  done
}

@test "setup identity: fails without git name in non-interactive" {
  # Override HOME to prevent git config --global detection
  HOME="$TEST_TMPDIR/emptyhome" run "$TEST_TMPDIR/scripts/setup.sh" identity \
    --git-email "jane@example.com" \
    --non-interactive
  [ "$status" -ne 0 ]
  [[ "$output" == *"Git author name is required"* ]]
}

@test "setup identity: fails without git email in non-interactive" {
  HOME="$TEST_TMPDIR/emptyhome" run "$TEST_TMPDIR/scripts/setup.sh" identity \
    --git-name "Jane Doe" \
    --non-interactive
  [ "$status" -ne 0 ]
  [[ "$output" == *"Valid email is required (must contain @)"* ]]
}

@test "setup identity: fails on invalid email" {
  run "$TEST_TMPDIR/scripts/setup.sh" identity \
    --git-name "Jane Doe" --git-email "invalid" \
    --non-interactive
  [ "$status" -ne 0 ]
  [[ "$output" == *"must contain @"* ]]
}

# === GPG step ===

@test "setup gpg: skip when no key in non-interactive" {
  run "$TEST_TMPDIR/scripts/setup.sh" gpg --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"GPG signing skipped"* ]]
}

# The ! keeps gpg on this subkey, where another subkey of the key could sign without a passphrase
@test "setup gpg: subkey without passphrase accepted" {
  run "$TEST_TMPDIR/scripts/setup.sh" gpg --gpg-key 5B00000000000002 --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"no passphrase, ready for CI"* ]]
  grep -qx -- '--no-options --batch --pinentry-mode error --sign --local-user 5B00000000000002!' "$TEST_TMPDIR/gpg.args"
}

@test "setup gpg: refuses a primary key" {
  run "$TEST_TMPDIR/scripts/setup.sh" gpg --gpg-key A000000000000001 --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"A000000000000001 is a primary key"* ]]
  [[ "$output" == *"gpg --quick-add-key"* ]]
  run ! grep -q 'export-secret' "$TEST_TMPDIR/gpg.args"
}

@test "setup gpg: saves a key ID with 0x and lower case letters as its hex digits in upper case" {
  run "$TEST_TMPDIR/scripts/setup.sh" gpg --gpg-key 0x600d000000000123 --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"GPG key: 600D000000000123"* ]]
  grep -qx "GPG_KEY_ID='600D000000000123'" "$TEST_TMPDIR/.aurtomator.conf"
}

# gpg also takes e-mail addresses, names and IDs with !, which can select the primary key
@test "setup gpg: refuses a key ID other than 8, 16, 40 or 64 hex digits" {
  local id
  for id in nopass@test 600D00000000012 '600D000000000123!' 600D00000000012G; do
    run "$TEST_TMPDIR/scripts/setup.sh" gpg --gpg-key "$id" --non-interactive
    [ "$status" -eq 1 ]
    [[ "$output" == *"$id is no key ID or fingerprint in hex"* ]]
    [[ "$output" == *"gpg --list-secret-keys --keyid-format long"* ]]
  done
}

# === SSH step ===

@test "setup ssh: accepts a key of each type that ssh-keygen makes without a security key" {
  local type
  for type in ed25519 ecdsa rsa; do
    echo "$type"
    ssh-keygen -t "$type" -f "$TEST_TMPDIR/ssh/$type" -N "" -q
    run "$TEST_TMPDIR/scripts/setup.sh" ssh --ssh-key "$TEST_TMPDIR/ssh/$type" --non-interactive
    [ "$status" -eq 0 ]
    [[ "$output" == *"SSH key: $TEST_TMPDIR/ssh/$type"* ]]
  done
}

# CI signs with no security key at hand
@test "setup ssh: tells a key file with an open mode or without the right to read from an invalid key" {
  chmod 644 "$TEST_TMPDIR/ssh/aur.pem"
  run "$TEST_TMPDIR/scripts/setup.sh" ssh --ssh-key "$TEST_TMPDIR/ssh/aur.pem" --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *$'\n'"    chmod 600 $TEST_TMPDIR/ssh/aur.pem"* ]]
  [[ "$output" != *"Not a valid private key"* ]]
  # root reads a file of any mode, so ssh-keygen is a mock here
  printf '#!/usr/bin/env bash\necho "Load key \\"$3\\": Permission denied" >&2\nexit 255\n' >"$MOCK_DIR/ssh-keygen"
  chmod +x "$MOCK_DIR/ssh-keygen"
  run "$TEST_TMPDIR/scripts/setup.sh" ssh --ssh-key "$TEST_TMPDIR/ssh/aur.pem" --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" != *"Not a valid private key"* ]]
}

@test "setup ssh: refuses a key that needs a security key" {
  printf '#!/usr/bin/env bash\necho "sk-ssh-ed25519@openssh.com AAAAGnNrLXNzaC1lZDI1NTE5QG9wZW5zc2guY29t aur"\n' >"$MOCK_DIR/ssh-keygen"
  chmod +x "$MOCK_DIR/ssh-keygen"
  run "$TEST_TMPDIR/scripts/setup.sh" ssh --ssh-key "$TEST_TMPDIR/ssh/aur.pem" --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"SSH key needs a security key, which CI does not have: $TEST_TMPDIR/ssh/aur.pem"* ]]
}

# Scripts that run the setup read its exit code
@test "setup secrets: exits 1 when gh sets a secret but not all" {
  write_full_config
  GH_SET_FAIL=AUR_SSH_KEY run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"AUR_GIT_NAME"* ]]
  [[ "$output" == *"AUR_SSH_KEY"* ]]
  run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 0 ]
}

@test "setup secrets: ends the login check of a GitHub that gives no answer" {
  local call
  write_full_config
  mv "$MOCK_DIR/gh" "$MOCK_DIR/gh-mock"
  printf '#!/usr/bin/env bash\necho "$*" >>"%s/gh.args"\n[[ "$1 $2" != "$GH_STALL" ]] || exec sleep 10\nexec "%s/gh-mock" "$@"\n' \
    "$TEST_TMPDIR" "$MOCK_DIR" >"$MOCK_DIR/gh"
  # The time limit of 20 seconds is 1 second here
  printf '#!/usr/bin/env bash\nexec /usr/bin/timeout "${@/#20/1}"\n' >"$MOCK_DIR/timeout"
  chmod +x "$MOCK_DIR/gh" "$MOCK_DIR/timeout"
  for call in "api rate_limit" "api user"; do
    : >"$TEST_TMPDIR/gh.args"
    SECONDS=0
    GH_STALL="$call" run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
    [ "$SECONDS" -lt 8 ]
    [ "$status" -eq 0 ]
    grep -q "^$call" "$TEST_TMPDIR/gh.args"
    # Without a login check no secret is set, and without the name of the login all are
    if [[ "$call" == "api rate_limit" ]]; then
      run ! grep -q '^secret set ' "$TEST_TMPDIR/gh.args"
    else
      [ "$(grep -c '^secret set ' "$TEST_TMPDIR/gh.args")" -eq 3 ]
    fi
  done
}

@test "setup ssh: expands tilde in path" {
  # Create real key in fake home
  mkdir -p "$TEST_TMPDIR/fakehome/keys"
  ssh-keygen -t ed25519 -f "$TEST_TMPDIR/fakehome/keys/aur.pem" -N "" -q

  HOME="$TEST_TMPDIR/fakehome" run "$TEST_TMPDIR/scripts/setup.sh" ssh \
    --ssh-key \~/keys/aur.pem \
    --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"SSH key:"* ]]
}

# The home directory of another user is not $HOME
@test "setup ssh: leaves a tilde with a user name as it is" {
  HOME="$TEST_TMPDIR/fakehome" run "$TEST_TMPDIR/scripts/setup.sh" ssh \
    --ssh-key "~nobody/keys/aur.pem" \
    --non-interactive
  [ "$status" -ne 0 ]
  [[ "$output" == *"SSH key not found: ~nobody/keys/aur.pem"* ]]
}

# The scripts run from any directory, so the saved key path does not depend
# on the one the setup ran in
@test "setup ssh: saves a relative key path as an absolute one" {
  cd "$TEST_TMPDIR/ssh"
  run "$TEST_TMPDIR/scripts/setup.sh" ssh --ssh-key aur.pem --non-interactive
  [ "$status" -eq 0 ]
  grep -qx "AUR_SSH_KEY='$TEST_TMPDIR/ssh/aur.pem'" "$TEST_TMPDIR/.aurtomator.conf"
  rm "$TEST_TMPDIR/.aurtomator.conf"

  run "$TEST_TMPDIR/scripts/setup.sh" ssh <<<"./aur.pem"
  [ "$status" -eq 0 ]
  grep -qx "AUR_SSH_KEY='$TEST_TMPDIR/ssh/./aur.pem'" "$TEST_TMPDIR/.aurtomator.conf"

  cd "$TEST_TMPDIR"
  run "$TEST_TMPDIR/scripts/setup.sh" ssh --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"SSH key: $TEST_TMPDIR/ssh/./aur.pem"* ]]

  # The secrets step alone saves the key as well
  cd "$TEST_TMPDIR/ssh"
  run "$TEST_TMPDIR/scripts/setup.sh" secrets --ssh-key aur.pem --non-interactive
  [ "$status" -eq 0 ]
  grep -qx "AUR_SSH_KEY='$TEST_TMPDIR/ssh/aur.pem'" "$TEST_TMPDIR/.aurtomator.conf"
}

@test "setup ssh: nonexistent key rejected" {
  run "$TEST_TMPDIR/scripts/setup.sh" ssh \
    --ssh-key "/nonexistent/path/key.pem" \
    --non-interactive
  [ "$status" -ne 0 ]
  [[ "$output" == *"SSH key not found"* ]]
}

# === Config persistence ===

@test "setup: second run loads saved config" {
  # First run: save GPG key
  "$TEST_TMPDIR/scripts/setup.sh" gpg --gpg-key 600D000000000123 --non-interactive 2>/dev/null

  # The second run takes the saved key without --gpg-key
  run "$TEST_TMPDIR/scripts/setup.sh" gpg --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"GPG key: 600D000000000123"* ]]
}

@test "setup: saved values with shell characters come back unchanged" {
  local name="x\"; touch $TEST_TMPDIR/injected; :\""
  local email="j\`touch $TEST_TMPDIR/injected\`@example.com"
  local gpg_key="\$(touch $TEST_TMPDIR/injected)"
  local ssh_key="/keys/it's a \$key\\path"
  "$TEST_TMPDIR/scripts/setup.sh" identity \
    --git-name "$name" --git-email "$email" \
    --gpg-key "$gpg_key" --ssh-key "$ssh_key" \
    --non-interactive

  run "$TEST_TMPDIR/scripts/setup.sh" identity --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"Git author: $name <$email>"* ]]

  # update-pkg.sh and publish-pkg.sh read the file with lib.sh
  run bash -c 'source "$1/scripts/lib.sh" && load_config && printf "%s\n" "$GIT_AUTHOR_NAME" "$GIT_AUTHOR_EMAIL" "$GPG_KEY_ID" "$AUR_SSH_KEY"' \
    _ "$TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [ "${lines[0]}" = "$name" ]
  [ "${lines[1]}" = "$email" ]
  [ "${lines[2]}" = "$gpg_key" ]
  [ "${lines[3]}" = "$ssh_key" ]
  [ ! -e "$TEST_TMPDIR/injected" ]
}

@test "setup: stops on a config line that is no saved value and runs nothing" {
  printf '%s\n' "GPG_KEY_ID='KEY1'" "touch $TEST_TMPDIR/injected" >"$TEST_TMPDIR/.aurtomator.conf"

  run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 1 ]
  [ "$output" = "$TEST_TMPDIR/.aurtomator.conf: line 2 is not NAME='value' for 'GIT_AUTHOR_NAME', 'GIT_AUTHOR_EMAIL', 'GPG_KEY_ID' or 'AUR_SSH_KEY'" ]
  [ ! -e "$TEST_TMPDIR/injected" ]
}

@test "setup identity: CLI flags override saved config" {
  write_full_config

  run "$TEST_TMPDIR/scripts/setup.sh" identity \
    --git-name "Jane Doe" --git-email "jane@example.com" \
    --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"Git author: Jane Doe <jane@example.com>"* ]]
  grep -qx "GIT_AUTHOR_NAME='Jane Doe'" "$TEST_TMPDIR/.aurtomator.conf"
  grep -qx "GIT_AUTHOR_EMAIL='jane@example.com'" "$TEST_TMPDIR/.aurtomator.conf"
}

@test "setup gpg: --gpg-key overrides saved key" {
  write_full_config "BAD0000000000999"

  run "$TEST_TMPDIR/scripts/setup.sh" gpg --gpg-key 600D000000000123 --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"GPG key: 600D000000000123"* ]]
  grep -qx "GPG_KEY_ID='600D000000000123'" "$TEST_TMPDIR/.aurtomator.conf"
}

@test "setup ssh: --ssh-key overrides saved path" {
  cat >"$TEST_TMPDIR/.aurtomator.conf" <<EOF
AUR_SSH_KEY='/nonexistent/path/key.pem'
EOF

  run "$TEST_TMPDIR/scripts/setup.sh" ssh \
    --ssh-key "$TEST_TMPDIR/ssh/aur.pem" \
    --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"SSH key: $TEST_TMPDIR/ssh/aur.pem"* ]]
  grep -qx "AUR_SSH_KEY='$TEST_TMPDIR/ssh/aur.pem'" "$TEST_TMPDIR/.aurtomator.conf"
}

# === Verify step ===

@test "setup verify: all green with valid config" {
  write_full_config "600D000000000123"

  run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"Identity:"* ]]
  [[ "$output" == *"SSH:"*"accessible"* ]]
  [[ "$output" == *"GPG:"*"signing works"* ]]
  [[ "$output" == *"Ready."* ]]
}

# CI holds this key alone, so another key in the agent or in the ssh
# config must not answer for it
@test "setup verify: offers the AUR the saved key alone" {
  write_full_config ""
  cat >"$TEST_TMPDIR/mock-bin/ssh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$@" >"$TEST_TMPDIR/ssh.args"
echo "Welcome to AUR! Your SSH key is working."
exit 1
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/ssh"

  run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 0 ]
  run tr '\n' ' ' <"$TEST_TMPDIR/ssh.args"
  [ "$output" = "-F /dev/null -o IdentitiesOnly=yes -o IdentityAgent=none -o BatchMode=yes -o ConnectTimeout=5 -i $TEST_TMPDIR/ssh/aur.pem aur@aur.archlinux.org " ]
}

@test "setup verify: works without GPG configured" {
  write_full_config ""

  run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"GPG: skipped"* ]]
  [[ "$output" == *"Ready."* ]]
}

@test "setup verify: runs every check after a failed one" {
  write_full_config "600D000000000123"
  mock_ssh_denied

  run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌  SSH: cannot connect to aur.archlinux.org"* ]]
  [[ "$output" == *"✅  GPG: signing works with 600D000000000123"* ]]
  [[ "$output" == *"✅  Secrets: 4/4 configured"* ]]
  [[ "$output" == *"1 issue(s) found."* ]]
  [[ "$output" == *"$TEST_TMPDIR/scripts/setup.sh verify"* ]]
}

# Unknown host keys, refused keys and the network fail the same check
@test "setup verify: takes the greeting of the AUR on stderr" {
  write_full_config
  mock_ssh 'echo "Welcome to AUR, test!" >&2; exit 1'
  run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 0 ]
}

# Banners and paths can hold the word of the greeting
@test "setup verify: takes no welcome of a failed ssh for the greeting of the AUR" {
  local line
  write_full_config
  for line in "Welcome to this server" "Add correct host key in /home/welcome/.ssh/known_hosts to get rid of this message."; do
    mock_ssh "printf '%s\n' '$line' 'aur@aur.archlinux.org: Permission denied (publickey).' >&2; exit 255"
    run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
    [ "$status" -eq 1 ]
    [[ "$output" == *"❌  SSH: cannot connect to aur.archlinux.org"* ]]
  done
}

@test "setup verify: ends an ssh that gets no answer" {
  write_full_config
  mock_ssh 'echo "Welcome to this server" >&2; exec sleep 10'
  # The time limit of 20 seconds is 1 second here
  printf '#!/usr/bin/env bash\nexec /usr/bin/timeout "${@/#20/1}"\n' >"$MOCK_DIR/timeout"
  chmod +x "$MOCK_DIR/timeout"
  SECONDS=0
  run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 1 ]
  [ "$SECONDS" -lt 8 ]
  [[ "$output" == *"❌  SSH: cannot connect to aur.archlinux.org"* ]]
}

# ssh goes on without a key file that it cannot use, and the AUR then refuses the login
@test "setup verify: shows the lines of ssh on the key file" {
  local line
  write_full_config
  for line in 'Load key "/keys/aur": bad permissions' "Warning: Identity file /keys/aur not accessible: No such file or directory."; do
    mock_ssh "printf '%s\n' '$line' 'aur@aur.archlinux.org: Permission denied (publickey).' >&2; exit 255"
    run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
    [ "$status" -eq 1 ]
    [[ "$output" == *$'\n'"    $line"$'\n'"    aur@aur.archlinux.org: Permission denied (publickey)."$'\n'* ]]
  done
}

@test "setup verify: shows why ssh failed" {
  write_full_config "600D000000000123"
  cat >"$TEST_TMPDIR/mock-bin/ssh" <<'EOF'
#!/usr/bin/env bash
echo "No ED25519 host key is known for aur.archlinux.org and you have requested strict checking." >&2
echo "Host key verification failed." >&2
exit 255
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/ssh"

  run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌  SSH: cannot connect to aur.archlinux.org"$'\n'"    Host key verification failed."$'\n'* ]]
}

@test "setup verify: names draft.sh of the clone with AURTOMATOR_DATA_DIR" {
  write_full_config ""
  mkdir -p "$BATS_TEST_TMPDIR/data"
  cp "$TEST_TMPDIR/.aurtomator.conf" "$BATS_TEST_TMPDIR/data/"
  git -C "$BATS_TEST_TMPDIR/data" init -q
  git -C "$BATS_TEST_TMPDIR/data" remote add origin "git@github.com:owner/data.git"

  AURTOMATOR_DATA_DIR="$BATS_TEST_TMPDIR/data" run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *$'\n'"    AURTOMATOR_DATA_DIR=$BATS_TEST_TMPDIR/data $TEST_TMPDIR/scripts/draft.sh <name>"$'\n'* ]]
}

@test "setup verify: counts every failed check" {
  cat >"$TEST_TMPDIR/.aurtomator.conf" <<EOF
AUR_SSH_KEY='$TEST_TMPDIR/ssh/aur.pem'
EOF
  mock_ssh_denied

  run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌  Identity: git author name/email not configured"* ]]
  [[ "$output" == *"❌  SSH: cannot connect to aur.archlinux.org"* ]]
  [[ "$output" == *"2 issue(s) found."* ]]
}

@test "setup: full setup saves the config when verify finds an issue" {
  mock_ssh_denied

  run "$TEST_TMPDIR/scripts/setup.sh" \
    --git-name "Jane Doe" --git-email "jane@example.com" \
    --ssh-key "$TEST_TMPDIR/ssh/aur.pem" --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"1 issue(s) found."* ]]
  grep -qx "GIT_AUTHOR_NAME='Jane Doe'" "$TEST_TMPDIR/.aurtomator.conf"
  grep -qx "AUR_SSH_KEY='$TEST_TMPDIR/ssh/aur.pem'" "$TEST_TMPDIR/.aurtomator.conf"
}

# Full setup runs every step in one go, and failed steps end it
@test "setup: full setup keeps the identity when the ssh step fails" {
  mkdir -p "$TEST_TMPDIR/ssh-pass"
  ssh-keygen -t ed25519 -f "$TEST_TMPDIR/ssh-pass/key" -N "testpass" -q

  run "$TEST_TMPDIR/scripts/setup.sh" \
    --git-name "Jane Doe" --git-email "jane@example.com" \
    --ssh-key "$TEST_TMPDIR/ssh-pass/key" --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"SSH key has a passphrase"* ]]
  grep -qx "GIT_AUTHOR_NAME='Jane Doe'" "$TEST_TMPDIR/.aurtomator.conf"
}

@test "setup secrets: ends a secret that GitHub does not answer and sets the others" {
  local name
  write_full_config "600D000000000123"
  mv "$MOCK_DIR/gh" "$MOCK_DIR/gh-mock"
  printf '#!/usr/bin/env bash\necho "$*" >>"%s/gh.args"\n[[ "$1 $2 $3" != "secret set $GH_STALL" ]] || exec sleep 10\nexec "%s/gh-mock" "$@"\n' \
    "$TEST_TMPDIR" "$MOCK_DIR" >"$MOCK_DIR/gh"
  # The time limit of 60 seconds is 1 second here
  printf '#!/usr/bin/env bash\nexec /usr/bin/timeout "${@/#60/1}"\n' >"$MOCK_DIR/timeout"
  chmod +x "$MOCK_DIR/gh" "$MOCK_DIR/timeout"
  for name in AUR_GIT_NAME AUR_GIT_EMAIL AUR_SSH_KEY GPG_SIGNING_KEY; do
    : >"$TEST_TMPDIR/gh.args"
    SECONDS=0
    GH_STALL="$name" run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
    [ "$SECONDS" -lt 8 ]
    [ "$status" -eq 1 ]
    [ "$(grep -c '^secret set ' "$TEST_TMPDIR/gh.args")" -eq 4 ]
  done
}

# === Secrets step ===

@test "setup secrets: sets all secrets via gh" {
  write_full_config "600D000000000123"
  log_gh_calls

  run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"gh CLI authenticated (testuser)"* ]]
  [[ "$output" == *"AUR_GIT_NAME"* ]]
  [[ "$output" == *"AUR_GIT_EMAIL"* ]]
  [[ "$output" == *"AUR_SSH_KEY"* ]]
  [[ "$output" == *"GPG_SIGNING_KEY"* ]]
  grep -qx 'secret set AUR_SSH_KEY -R test/repo' "$TEST_TMPDIR/gh.args"
}

@test "setup secrets: stops on a .aurtomator.conf that git tracks and sets nothing" {
  write_full_config "600D000000000123"
  git -C "$TEST_TMPDIR" add -f .aurtomator.conf
  log_gh_calls

  run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"$TEST_TMPDIR/.aurtomator.conf is tracked by 'git'"* ]]
  [ ! -e "$TEST_TMPDIR/gh.args" ]
}

# The values can come from a file a commit changed, so they show before the
# question, a key path as the file it names
# gh auth status checks the login of every host, such as that of a GitHub Enterprise server
@test "setup secrets: sets the secrets when the login of another host fails" {
  write_full_config ""
  log_gh_calls
  mv "$MOCK_DIR/gh" "$MOCK_DIR/gh-login"
  printf '#!/usr/bin/env bash\n[[ "$*" != "auth status" ]] || exit 1\nexec "%s/gh-login" "$@"\n' "$MOCK_DIR" >"$MOCK_DIR/gh"
  chmod +x "$MOCK_DIR/gh"

  run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 0 ]
  grep -qx 'secret set AUR_SSH_KEY -R test/repo' "$TEST_TMPDIR/gh.args"
}

# Helper: a gh that fails for each host but github.com, where GH_HOST of the user names the default host
gh_of_github_alone() {
  mv "$MOCK_DIR/gh" "$MOCK_DIR/gh-github"
  printf '#!/usr/bin/env bash\n[[ "${GH_HOST:-github.com}" == github.com ]] || exit 1\nexec "%s/gh-github" "$@"\n' "$MOCK_DIR" >"$MOCK_DIR/gh"
  chmod +x "$MOCK_DIR/gh"
}

@test "setup secrets: sets the secrets on github.com when GH_HOST names another host" {
  write_full_config ""
  log_gh_calls
  gh_of_github_alone

  GH_HOST=ghe.example.com run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 0 ]
  grep -qx 'secret set AUR_SSH_KEY -R test/repo' "$TEST_TMPDIR/gh.args"
}

@test "setup secrets: sets nothing through gh when GitHub refuses its login" {
  write_full_config ""
  log_gh_calls
  mv "$MOCK_DIR/gh" "$MOCK_DIR/gh-login"
  # gh prints the saved token without a request, and its other reads fail
  printf '#!/usr/bin/env bash\n[[ "$1 $2" == "auth token" || "$1" == secret ]] || exit 1\nexec "%s/gh-login" "$@"\n' "$MOCK_DIR" >"$MOCK_DIR/gh"
  chmod +x "$MOCK_DIR/gh"

  run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"Contents of: $TEST_TMPDIR/ssh/aur.pem"* ]]
  [[ ! -f "$TEST_TMPDIR/gh.args" || "$(<"$TEST_TMPDIR/gh.args")" != *"secret set"* ]]
}

@test "setup secrets: shows each value and the key file before it sets them" {
  write_full_config "600D000000000123"
  sed -i "s|^AUR_SSH_KEY=.*|AUR_SSH_KEY='ssh/../ssh/aur.pem'|" "$TEST_TMPDIR/.aurtomator.conf"
  cd "$TEST_TMPDIR"

  run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"  AUR_GIT_NAME: Test User"$'\n'"  AUR_GIT_EMAIL: test@test.com"$'\n'"  AUR_SSH_KEY: the key in $(realpath "$TEST_TMPDIR/ssh/aur.pem")"$'\n'"  GPG_SIGNING_KEY: GPG key 600D000000000123"$'\n'*"Setting secrets on test/repo:"* ]]
}

# On a terminal gh prints a line of its own for each secret
@test "setup secrets: prints one line per secret" {
  write_full_config "600D000000000123"

  run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" != *"Set Actions secret"* ]]
  [[ "$output" == *"  ✅  AUR_GIT_NAME"* ]]
  [[ "$output" == *"  ✅  AUR_GIT_EMAIL"* ]]
  [[ "$output" == *"  ✅  AUR_SSH_KEY"* ]]
  [[ "$output" == *"  ✅  GPG_SIGNING_KEY"* ]]
}

@test "setup secrets: shows the error of a failed gh" {
  write_full_config "600D000000000123"
  # gh that is logged in and refuses every secret
  cat >"$TEST_TMPDIR/mock-bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  api) echo "testuser" ;;
  secret) cat >/dev/null; echo "failed to set secret \"$3\": HTTP 403" >&2; exit 1 ;;
esac
exit 0
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/gh"

  run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *'failed to set secret "AUR_SSH_KEY": HTTP 403'* ]]
  [[ "$output" == *"❌  AUR_SSH_KEY"* ]]
}

@test "setup secrets: shows manual instructions without gh" {
  mock_gh_unavailable
  write_full_config ""

  run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"Set these secrets"* ]]
  [[ "$output" == *"AUR_GIT_NAME"* ]]
  [[ "$output" == *"AUR_GIT_EMAIL"* ]]
  [[ "$output" == *"AUR_SSH_KEY"* ]]
}

@test "setup secrets: skips GPG_SIGNING_KEY for a passphrase key without a copy" {
  write_full_config "9A55000000000003"

  run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"has a passphrase"* ]]
  [[ "$output" == *"Run $TEST_TMPDIR/scripts/setup.sh gpg secrets"* ]]
  [[ "$output" != *"Set Actions secret GPG_SIGNING_KEY"* ]]
}

@test "setup secrets: manual path omits a passphrase key without a copy" {
  mock_gh_unavailable
  write_full_config "9A55000000000003"

  run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"has a passphrase"* ]]
  [[ "$output" != *"gpg --export-secret-subkeys"* ]]
}

@test "setup secrets: manual path writes the key without passphrase to a file of mode 600" {
  mock_gh_unavailable
  write_full_config "600D000000000123"
  mkdir "$TEST_TMPDIR/tmp"

  TMPDIR="$TEST_TMPDIR/tmp" run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" != *"has a passphrase"* ]]
  [[ "$output" != *"mocked-clean"* ]]
  grep -q -- '--export-secret-subkeys --armor 600D000000000123!$' "$TEST_TMPDIR/gpg.args"
  local file
  file=$(echo "$TEST_TMPDIR"/tmp/GPG_SIGNING_KEY.*)
  [[ "$output" == *"$file"* ]]
  [ "$(stat -c %a "$file")" = 600 ]
  [[ "$(cat "$file")" == *"mocked-clean"* ]]
}

@test "setup secrets: gh stores only the signing subkey" {
  write_full_config "600D000000000123"
  cat >"$TEST_TMPDIR/mock-bin/gh" <<EOF
#!/usr/bin/env bash
case "\$1" in
  api) echo "testuser" ;;
  secret) cat >"$TEST_TMPDIR/secret-\$3" ;;
esac
exit 0
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/gh"

  run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 0 ]
  grep -q 'mocked-clean' "$TEST_TMPDIR/secret-GPG_SIGNING_KEY"
  grep -q -- '--export-secret-subkeys --armor 600D000000000123!$' "$TEST_TMPDIR/gpg.args"
}

# gpg exports every key that answers to an ID, short IDs of keys from a keyserver too
@test "setup secrets: gh stores the public key of the key that holds the subkey alone" {
  write_full_config "600D000000000123"
  cat >"$TEST_TMPDIR/mock-bin/gh" <<EOF
#!/usr/bin/env bash
case "\$1" in
  api) echo "testuser" ;;
  secret) cat >"$TEST_TMPDIR/secret-\$3" ;;
esac
exit 0
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/gh"
  run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 0 ]
  [ "$(grep -c '^mocked-public' "$TEST_TMPDIR/secret-GPG_SIGNING_KEY")" -eq 1 ]
  grep -qx 'mocked-public FFFFFFFFFFFFFFFFFFFFFFFFABCDEF1234567890' "$TEST_TMPDIR/secret-GPG_SIGNING_KEY"
  # A second secret key that answers to the ID leaves the key unknown
  mv "$TEST_TMPDIR/mock-bin/gpg" "$TEST_TMPDIR/mock-bin/gpg-main"
  cat >"$TEST_TMPDIR/mock-bin/gpg" <<'EOF'
#!/usr/bin/env bash
"$0-main" "$@" || exit
[[ "$*" != *--list-secret-keys* || "$*" != *--with-colons* ]] ||
  printf '%s\n' "sec:u:255:22:0000000000000777:1767225600:::u:::scESC:::+::ed25519:::0:" "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFF0000000000000777:"
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/gpg"
  rm "$TEST_TMPDIR/secret-GPG_SIGNING_KEY"
  run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 1 ]
  [ ! -e "$TEST_TMPDIR/secret-GPG_SIGNING_KEY" ]
}

@test "setup secrets: stores no empty GPG_SIGNING_KEY" {
  write_full_config "600D000000000123"
  # gpg that signs, so the key has no passphrase, and exports nothing
  cat >"$TEST_TMPDIR/mock-bin/gpg" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == *--export-secret-subkeys* ]] && exit 0
[[ "$*" == *--sign* ]] && echo "signature"
if [[ "$*" == *--with-colons* ]]; then
  echo "sec:u:255:22:ABCDEF1234567890:1767225600:::u:::scESC:::+::ed25519:::0:"
  echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFFABCDEF1234567890:"
  echo "ssb:u:255:22:600D000000000123:1767225600::::::s:::+::ed25519::"
  echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFF600D000000000123:"
fi
exit 0
EOF
  cat >"$TEST_TMPDIR/mock-bin/gh" <<EOF
#!/usr/bin/env bash
case "\$1" in
  api) echo "testuser" ;;
  secret) cat >"$TEST_TMPDIR/secret-\$3" ;;
esac
exit 0
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/gh"

  run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [[ "$output" == *"GPG_SIGNING_KEY"* ]]
  [ -f "$TEST_TMPDIR/secret-AUR_SSH_KEY" ]
  [ ! -e "$TEST_TMPDIR/secret-GPG_SIGNING_KEY" ]
}

@test "setup gpg: removes the temporary keyring after the passphrase-free copy" {
  mock_gh_unavailable
  mock_gpg_strip_flow
  write_full_config "9A55000000000003"
  mkdir -p "$TEST_TMPDIR/tmp"

  TMPDIR="$TEST_TMPDIR/tmp" run "$TEST_TMPDIR/scripts/setup.sh" gpg <<<"y"
  [ "$status" -eq 0 ]
  [[ "$output" == *"passphrase-free copy created for CI"* ]]
  [ -z "$(ls -A "$TEST_TMPDIR/tmp")" ]
}

# Subkeys can sign and authenticate, under a primary key that certifies, as gpg --quick-add-key sign,auth gives them
@test "setup gpg: removes the passphrase of a subkey that signs among other capabilities" {
  mock_gh_unavailable
  mock_gpg_strip_flow
  printf '#!/usr/bin/env bash\necho "$*" >>%q\necho OK\n' "$TEST_TMPDIR/agent.args" >"$TEST_TMPDIR/mock-bin/gpg-connect-agent"
  write_full_config "9A55000000000003"
  mkdir -p "$TEST_TMPDIR/tmp"
  GPG_KEYGRIPS=$'sec#  ed25519 2026-01-01 [C]\n      FFFFFFFFFFFFFFFFFFFFFFFFFEDCBA0987654321\n      Keygrip = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\nuid           [ unknown] Demo <demo@example.invalid>\nssb   ed25519 2026-01-01 [SA] [expires: 2027-01-01]\n      Keygrip = 0123456789ABCDEF0123456789ABCDEF01234567' \
    TMPDIR="$TEST_TMPDIR/tmp" run "$TEST_TMPDIR/scripts/setup.sh" gpg <<<"y"
  [ "$status" -eq 0 ]
  [[ "$output" == *"passphrase-free copy created for CI"* ]]
  [[ "$(<"$TEST_TMPDIR/agent.args")" == *" PASSWD 0123456789ABCDEF0123456789ABCDEF01234567 /bye" ]]
}

# Primary keys of gpg --gen-key sign and certify, and the copy holds their stub alone
@test "setup gpg: removes the passphrase of the first signing subkey and of no primary key" {
  mock_gh_unavailable
  mock_gpg_strip_flow
  printf '#!/usr/bin/env bash\necho "$*" >>%q\necho OK\n' "$TEST_TMPDIR/agent.args" >"$TEST_TMPDIR/mock-bin/gpg-connect-agent"
  write_full_config "9A55000000000003"
  mkdir -p "$TEST_TMPDIR/tmp"
  GPG_KEYGRIPS=$'sec#  ed25519 2026-01-01 [SC]\n      FFFFFFFFFFFFFFFFFFFFFFFFFEDCBA0987654321\n      Keygrip = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA\nuid           [ unknown] Demo <demo@example.invalid>\nssb   ed25519 2026-01-01 [S]\n      Keygrip = 0123456789ABCDEF0123456789ABCDEF01234567\nssb   ed25519 2026-01-01 [S]\n      Keygrip = BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB' \
    TMPDIR="$TEST_TMPDIR/tmp" run "$TEST_TMPDIR/scripts/setup.sh" gpg <<<"y"
  [ "$status" -eq 0 ]
  [[ "$output" == *"passphrase-free copy created for CI"* ]]
  [[ "$(<"$TEST_TMPDIR/agent.args")" == *" PASSWD 0123456789ABCDEF0123456789ABCDEF01234567 /bye" ]]
  [ "$(wc -l <"$TEST_TMPDIR/agent.args")" -eq 1 ]
}

@test "setup gpg: removes the temporary keyring when the terminal closes after the passphrase is gone" {
  mock_gh_unavailable
  mock_gpg_strip_flow
  write_full_config "9A55000000000003"
  mkdir -p "$TEST_TMPDIR/tmp"
  # Mock gpg-connect-agent that removes the passphrase and then sends SIGHUP to the topmost setup.sh
  # process, as a closing terminal does
  cat >"$TEST_TMPDIR/mock-bin/gpg-connect-agent" <<'EOF'
#!/usr/bin/env bash
echo "OK"
pid=$PPID
while [[ "$pid" -gt 1 ]] && ps -o args= -p "$pid" | grep -q 'scripts/setup.sh'; do
  target=$pid
  pid=$(ps -o ppid= -p "$pid" | tr -d ' ')
done
kill -HUP "$target"
EOF

  TMPDIR="$TEST_TMPDIR/tmp" run "$TEST_TMPDIR/scripts/setup.sh" gpg <<<"y"
  [ "$status" -eq 129 ]
  [ -z "$(ls -A "$TEST_TMPDIR/tmp")" ]
}

@test "setup gpg secrets: manual path writes the passphrase-free copy to a file of mode 600" {
  mock_gh_unavailable
  mock_gpg_strip_flow
  write_full_config "9A55000000000003"
  mkdir "$TEST_TMPDIR/tmp"

  # Answer "y" to "Proceed? (Y/n)"
  TMPDIR="$TEST_TMPDIR/tmp" run "$TEST_TMPDIR/scripts/setup.sh" gpg secrets <<<"y"
  [ "$status" -eq 0 ]
  [[ "$output" == *"passphrase-free copy created for CI"* ]]
  [[ "$output" != *"mocked-passphrase-free"* ]]
  [[ "$output" != *"mocked-encrypted"* ]]
  [[ "$output" != *"gpg --export-secret-subkeys"* ]]
  local file
  file=$(echo "$TEST_TMPDIR"/tmp/GPG_SIGNING_KEY.*)
  [[ "$output" == *"$file"* ]]
  [ "$(stat -c %a "$file")" = 600 ]
  [[ "$(cat "$file")" == *"mocked-passphrase-free"* ]]
  [[ "$(cat "$file")" != *"mocked-encrypted"* ]]
}

@test "setup gpg secrets: gh stores the passphrase-free copy" {
  mock_gpg_strip_flow
  write_full_config "9A55000000000003"

  # gh that keeps each secret it is given in a file named after the secret
  cat >"$TEST_TMPDIR/mock-bin/gh" <<EOF
#!/usr/bin/env bash
case "\$1" in
  api) echo "testuser" ;;
  secret) cat >"$TEST_TMPDIR/secret-\$3" ;;
esac
exit 0
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/gh"

  run "$TEST_TMPDIR/scripts/setup.sh" gpg secrets <<<$'y\ny'
  [ "$status" -eq 0 ]
  [[ "$output" == *"GPG_SIGNING_KEY (passphrase-free copy)"* ]]
  grep -q "mocked-passphrase-free" "$TEST_TMPDIR/secret-GPG_SIGNING_KEY"
}

@test "setup gpg secrets: prints one line for the passphrase-free copy" {
  mock_gpg_strip_flow
  write_full_config "9A55000000000003"

  run "$TEST_TMPDIR/scripts/setup.sh" gpg secrets <<<$'y\ny'
  [ "$status" -eq 0 ]
  [[ "$output" != *"Set Actions secret"* ]]
  [[ "$output" == *"  ✅  GPG_SIGNING_KEY (passphrase-free copy)"* ]]
}

@test "setup gpg secrets: reports a failed upload of the passphrase-free copy" {
  mock_gpg_strip_flow
  write_full_config "9A55000000000003"

  # gh that is logged in but fails to set any secret
  cat >"$TEST_TMPDIR/mock-bin/gh" <<'EOF'
#!/usr/bin/env bash
case "$1" in
  api) echo "testuser" ;;
  secret) cat >/dev/null; exit 1 ;;
esac
exit 0
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/gh"

  run "$TEST_TMPDIR/scripts/setup.sh" gpg secrets <<<$'y\ny'
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌  GPG_SIGNING_KEY"* ]]
  [[ "$output" != *"✅  GPG_SIGNING_KEY"* ]]
}

# === ANSI colors ===

@test "setup: no ANSI codes when piped (not a terminal)" {
  # run captures output, which means stdout is not a terminal
  run "$TEST_TMPDIR/scripts/setup.sh" --help
  if [[ "$output" == *$'\033'* ]]; then
    echo "Found ANSI escape codes in non-terminal output" >&2
    false
  fi
}

# === Commands printed through the aurtomator script ===

# The script aurtomator.sh of the template sets AURTOMATOR_RUNNER to the path
# it was run by, and the commands setup.sh prints start with it

@test "setup: through the aurtomator script, an unknown option names its --help" {
  AURTOMATOR_RUNNER=./aurtomator.sh run "$TEST_TMPDIR/scripts/setup.sh" --bogus-flag
  [ "$status" -eq 1 ]
  [[ "$output" == *"Unknown option: --bogus-flag (see './aurtomator.sh setup --help')"* ]]
}

@test "setup verify: through the aurtomator script, names its draft command" {
  write_full_config ""

  AURTOMATOR_RUNNER=./aurtomator.sh run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"Ready."* ]]
  [[ "$output" == *$'\n'"    ./aurtomator.sh draft <name>"$'\n'* ]]
  [[ "$output" != *"draft.sh"* && "$output" != *"AURTOMATOR_DATA_DIR="* ]]
}

@test "setup verify: through the aurtomator script, names it for a re-run" {
  write_full_config "600D000000000123"
  mock_ssh_denied

  AURTOMATOR_RUNNER=./aurtomator.sh run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"1 issue(s) found."* ]]
  [[ "$output" == *$'\n'"    ./aurtomator.sh setup verify"* ]]
}

@test "setup ssh: through the aurtomator script, names it for the key of CI" {
  mkdir -p "$TEST_TMPDIR/ssh-pass"
  ssh-keygen -t ed25519 -f "$TEST_TMPDIR/ssh-pass/key" -N "testpass" -q

  AURTOMATOR_RUNNER=./aurtomator.sh run "$TEST_TMPDIR/scripts/setup.sh" ssh \
    --ssh-key "$TEST_TMPDIR/ssh-pass/key" --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *$'\n'"    ./aurtomator.sh setup ssh --ssh-key $TEST_TMPDIR/ssh-pass/key-ci"* ]]
}

@test "setup secrets: through the aurtomator script, names it for the passphrase-free copy" {
  write_full_config "9A55000000000003"

  AURTOMATOR_RUNNER=./aurtomator.sh run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"Run ./aurtomator.sh setup gpg secrets to make a passphrase-free copy"* ]]
}

# === Verify secret counts ===

@test "setup verify: shows 3/3 secrets without GPG" {
  write_full_config ""

  GH_SECRETS=$'AUR_SSH_KEY    Updated 2026-03-26\nAUR_GIT_NAME   Updated 2026-03-26\nAUR_GIT_EMAIL  Updated 2026-03-26' \
    run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"3/3 configured"* ]]
}

# === Passphrase-protected SSH key ===

@test "setup ssh: refuses a passphrase-protected key" {
  mkdir -p "$TEST_TMPDIR/ssh-pass"
  ssh-keygen -t ed25519 -f "$TEST_TMPDIR/ssh-pass/key" -N "testpass" -q

  run "$TEST_TMPDIR/scripts/setup.sh" ssh \
    --ssh-key "$TEST_TMPDIR/ssh-pass/key" \
    --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌  SSH key has a passphrase: $TEST_TMPDIR/ssh-pass/key"* ]]
  [[ "$output" == *"ssh-keygen -t ed25519 -N '' -f $TEST_TMPDIR/ssh-pass/key-ci -C \"aurtomator@aur\""* ]]
  [[ "$output" == *"$TEST_TMPDIR/scripts/setup.sh ssh --ssh-key $TEST_TMPDIR/ssh-pass/key-ci"* ]]
  [ ! -e "$TEST_TMPDIR/.aurtomator.conf" ]
}

# Helper: log every gh call to $TEST_TMPDIR/gh.args, then run the mock
log_gh_calls() {
  mv "$MOCK_DIR/gh" "$MOCK_DIR/gh-mock"
  printf '#!/usr/bin/env bash\necho "$*" >>"%s/gh.args"\nexec "%s/gh-mock" "$@"\n' \
    "$TEST_TMPDIR" "$MOCK_DIR" >"$MOCK_DIR/gh"
  chmod +x "$MOCK_DIR/gh"
}

@test "setup secrets: refuses a passphrase-protected key from --ssh-key and sets no secret" {
  write_full_config "600D000000000123"
  mkdir -p "$TEST_TMPDIR/ssh-pass"
  ssh-keygen -t ed25519 -f "$TEST_TMPDIR/ssh-pass/key" -N "testpass" -q
  log_gh_calls

  run "$TEST_TMPDIR/scripts/setup.sh" secrets --ssh-key "$TEST_TMPDIR/ssh-pass/key" --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌  SSH key has a passphrase: $TEST_TMPDIR/ssh-pass/key"* ]]
  [[ "$output" == *"ssh-keygen -t ed25519 -N '' -f $TEST_TMPDIR/ssh-pass/key-ci -C \"aurtomator@aur\""* ]]
  [ ! -e "$TEST_TMPDIR/gh.args" ]
}

# Configs saved before the ssh step refused such keys
@test "setup secrets: refuses a passphrase-protected key from the saved config" {
  mkdir -p "$TEST_TMPDIR/ssh-pass"
  ssh-keygen -t ed25519 -f "$TEST_TMPDIR/ssh-pass/key" -N "testpass" -q
  local key="$TEST_TMPDIR/ssh-pass/key"
  printf 'AUR_SSH_KEY=%s\n' "${key@Q}" >"$TEST_TMPDIR/.aurtomator.conf"
  log_gh_calls

  run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌  SSH key has a passphrase: $TEST_TMPDIR/ssh-pass/key"* ]]
  [ ! -e "$TEST_TMPDIR/gh.args" ]
}

@test "setup secrets: refuses a missing SSH key" {
  write_full_config "600D000000000123"
  log_gh_calls

  run "$TEST_TMPDIR/scripts/setup.sh" secrets --ssh-key "$TEST_TMPDIR/ssh/missing.pem" --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌  SSH key not found: $TEST_TMPDIR/ssh/missing.pem"* ]]
  [ ! -e "$TEST_TMPDIR/gh.args" ]
}

@test "setup secrets: stops before the first secret without an SSH key" {
  write_full_config "600D000000000123"
  sed -i "/^AUR_SSH_KEY=/d" "$TEST_TMPDIR/.aurtomator.conf"
  log_gh_calls

  run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 1 ]
  [ ! -e "$TEST_TMPDIR/gh.args" ]
}

@test "setup secrets: manual path refuses a passphrase-protected key" {
  mock_gh_unavailable
  write_full_config ""
  mkdir -p "$TEST_TMPDIR/ssh-pass"
  ssh-keygen -t ed25519 -f "$TEST_TMPDIR/ssh-pass/key" -N "testpass" -q

  run "$TEST_TMPDIR/scripts/setup.sh" secrets --ssh-key "$TEST_TMPDIR/ssh-pass/key" --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌  SSH key has a passphrase: $TEST_TMPDIR/ssh-pass/key"* ]]
  [[ "$output" != *"Contents of: $TEST_TMPDIR/ssh-pass/key"* ]]
}

@test "setup secrets: asks for the repo when origin is missing" {
  write_full_config ""
  log_gh_calls
  git -C "$TEST_TMPDIR" remote remove origin

  run "$TEST_TMPDIR/scripts/setup.sh" secrets <<<$'someone/repo\ny'
  [ "$status" -eq 0 ]
  [[ "$output" == *"Target repo: someone/repo"* ]]
  grep -qx 'secret set AUR_SSH_KEY -R someone/repo' "$TEST_TMPDIR/gh.args"
}

# Origins that are no repository on github.com name no repository for gh
@test "setup secrets: asks for the repo when origin is not on github.com" {
  local url
  write_full_config ""
  log_gh_calls
  for url in git@github-work:me/repo.git git@github-com:me/repo.git https://notgithub.com/me/repo \
    https://ghproxy.example/https://github.com/me/repo https://github.com/me/repo/tree/main; do
    echo "$url"
    git -C "$TEST_TMPDIR" remote set-url origin "$url"
    run "$TEST_TMPDIR/scripts/setup.sh" secrets <<<$'someone/repo\ny'
    [ "$status" -eq 0 ]
    [[ "$output" == *"Target repo: someone/repo"* ]]
  done
  grep -qx 'secret set AUR_SSH_KEY -R someone/repo' "$TEST_TMPDIR/gh.args"
}

@test "setup secrets: reads owner/repo from every form of a github.com origin" {
  local url
  write_full_config ""
  for url in git@github.com:test/repo.git https://github.com/test/repo https://github.com/test/repo.git/ ssh://git@github.com/test/repo.git; do
    echo "$url"
    git -C "$TEST_TMPDIR" remote set-url origin "$url"
    run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
    [ "$status" -eq 0 ]
    [[ "$output" == *"Target repo: test/repo"* ]]
  done
}

# The secrets hold the key that pushes every package of the user, and the
# origin of a clone can be a repository other people can read
@test "setup secrets: asks before it sets the secrets of the repository" {
  write_full_config ""
  log_gh_calls

  local answer
  for answer in n N; do
    run "$TEST_TMPDIR/scripts/setup.sh" secrets <<<"$answer"
    [ "$status" -eq 1 ]
    [[ "$output" == *"❌  Secrets not set on test/repo"* ]]
  done
  run grep -c '^secret set' "$TEST_TMPDIR/gh.args"
  [ "$output" = "0" ]

  # Empty answers are yes
  for answer in "" y Y; do
    : >"$TEST_TMPDIR/gh.args"
    run "$TEST_TMPDIR/scripts/setup.sh" secrets <<<"$answer"
    [ "$status" -eq 0 ]
    grep -qx 'secret set AUR_SSH_KEY -R test/repo' "$TEST_TMPDIR/gh.args"
  done
}

# ask runs inside $(...), so a message on stdout went into the variable
@test "setup secrets: names the missing repo in non-interactive mode" {
  write_full_config ""
  git -C "$TEST_TMPDIR" remote remove origin

  run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌  No default for: GitHub repo (owner/name) ('--non-interactive' mode)"* ]]
}

@test "setup ssh: asks for the key path with a default" {
  run "$TEST_TMPDIR/scripts/setup.sh" ssh <<<"$TEST_TMPDIR/ssh/aur.pem"
  [ "$status" -eq 0 ]
  [[ "$output" == *"SSH key: $TEST_TMPDIR/ssh/aur.pem"* ]]
  grep -qx "AUR_SSH_KEY='$TEST_TMPDIR/ssh/aur.pem'" "$TEST_TMPDIR/.aurtomator.conf"
}

@test "setup ssh: refuses a file that is not a private key" {
  printf '%s\n' "not a key" >"$TEST_TMPDIR/ssh/notkey"
  chmod 600 "$TEST_TMPDIR/ssh/notkey"

  run "$TEST_TMPDIR/scripts/setup.sh" ssh --ssh-key "$TEST_TMPDIR/ssh/notkey" --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌  Not a valid private key: $TEST_TMPDIR/ssh/notkey"* ]]
}

@test "setup gpg: no to the question, or yes without a key ID, skips GPG" {
  write_full_config ""

  run "$TEST_TMPDIR/scripts/setup.sh" gpg <<<"n"
  [ "$status" -eq 0 ]
  [[ "$output" == *"✅  GPG signing skipped"* ]]
  [[ "$output" != *"Recommended: use a dedicated signing subkey"* ]]

  run "$TEST_TMPDIR/scripts/setup.sh" gpg < <(printf 'y\n\n')
  [ "$status" -eq 0 ]
  [[ "$output" == *"Recommended: use a dedicated signing subkey"* ]]
  [[ "$output" == *"✅  GPG signing skipped"* ]]
}

# gpg would export both, and CI takes the secret of one subkey
@test "setup gpg: refuses an ID that two subkeys answer to" {
  local id
  cat >"$TEST_TMPDIR/mock-bin/gpg" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *--with-colons* ]]; then
  for primary in ABCDEF1234567890 FEDCBA0987654321; do
    echo "sec:u:255:22:$primary:1767225600:::u:::cC:::+::ed25519:::0:"
    echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFF$primary:"
    echo "ssb:u:255:22:5B00000000000002:1767225600::::::s:::+::ed25519::"
    echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFF5B00000000000002:"
  done
fi
exit 0
EOF
  for id in 00000002 5B00000000000002 FFFFFFFFFFFFFFFFFFFFFFFF5B00000000000002; do
    run "$TEST_TMPDIR/scripts/setup.sh" gpg --gpg-key "$id" --non-interactive
    [ "$status" -eq 1 ]
    [[ "$output" == *"❌  $id names more than one subkey"* ]]
  done
}

# gpg lists the whole key for the ID of a subkey, and the primary key of this one can sign
@test "setup gpg: refuses a subkey without the signing flag" {
  cat >"$TEST_TMPDIR/mock-bin/gpg" <<'EOF'
#!/usr/bin/env bash
case "$*" in
  *--with-colons*)
    echo "sec:u:255:22:ABCDEF1234567890:1767225600:::u:::scESC:::+::ed25519:::0:"
    echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFFABCDEF1234567890:"
    echo "ssb:u:255:22:5B00000000000002:1767225600::::::s:::+::ed25519::"
    echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFF5B00000000000002:"
    echo "ssb:u:255:18:00000000E0000001:1767225600::::::e:::+::cv25519::"
    echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFF00000000E0000001:"
    ;;
  *--list-secret-keys*)
    echo "sec   ed25519/ABCDEF1234567890 2026-01-01 [SC]"
    echo "ssb   ed25519/5B00000000000002 2026-01-01 [S]"
    echo "ssb   cv25519/00000000E0000001 2026-01-01 [E]"
    ;;
esac
exit 0
EOF
  write_full_config "E0000001"

  run "$TEST_TMPDIR/scripts/setup.sh" gpg --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌  E0000001 cannot sign: gpg lists no signing flag [S] for this subkey"* ]]
  [[ "$output" != *"ready for CI"* ]]
}

# $PACKETS names the export: two secret subkeys, or the secret of the primary key beside the subkey
@test "setup secrets: sends no export that holds other secrets than the subkey" {
  local packets
  write_full_config "600D000000000123"
  cat >"$TEST_TMPDIR/mock-bin/gpg" <<'EOF'
#!/usr/bin/env bash
if [[ "$*" == *--list-packets* ]]; then
  if [[ "$PACKETS" == primary ]]; then
    printf ':secret key packet:\n\tkeyid: ABCDEF1234567890\n:secret sub key packet:\n\tkeyid: 600D000000000123\n'
  else
    printf ':secret key packet:\n\tgnu-dummy, algo: 0, simple checksum, hash: 0\n'
    printf ':secret sub key packet:\n\tkeyid: 600D000000000123\n:secret sub key packet:\n\tkeyid: E000000000000004\n'
  fi
  exit 0
fi
case "$*" in
  *--with-colons*)
    echo "sec:u:255:22:ABCDEF1234567890:1767225600:::u:::scESC:::+::ed25519:::0:"
    echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFFABCDEF1234567890:"
    echo "ssb:u:255:22:600D000000000123:1767225600::::::s:::+::ed25519::"
    echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFF600D000000000123:"
    ;;
  *--export-secret-subkeys*) printf '%s\n' "-----BEGIN PGP PRIVATE KEY BLOCK-----" two-subkeys "-----END PGP PRIVATE KEY BLOCK-----" ;;
esac
exit 0
EOF
  cat >"$TEST_TMPDIR/mock-bin/gh" <<EOF
#!/usr/bin/env bash
case "\$1" in
  api) echo "testuser" ;;
  secret) cat >"$TEST_TMPDIR/secret-\$3" ;;
esac
exit 0
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/gh"

  for packets in two primary; do
    PACKETS=$packets run "$TEST_TMPDIR/scripts/setup.sh" secrets --non-interactive
    [ "$status" -eq 1 ]
    [[ "$output" == *"❌  GPG_SIGNING_KEY: the export is not the secret of subkey 600D000000000123 alone"* ]]
    [ -f "$TEST_TMPDIR/secret-AUR_SSH_KEY" ]
    [ ! -e "$TEST_TMPDIR/secret-GPG_SIGNING_KEY" ]
  done
}

@test "setup gpg: declining the passphrase-free copy turns GPG off" {
  mock_gh_unavailable
  mock_gpg_strip_flow
  write_full_config "9A55000000000003"
  mkdir -p "$TEST_TMPDIR/tmp"

  TMPDIR="$TEST_TMPDIR/tmp" run "$TEST_TMPDIR/scripts/setup.sh" gpg <<<"n"
  [ "$status" -eq 0 ]
  [[ "$output" == *"⚠️  Continuing without GPG: '.aurtomator.conf' keeps no GPG key, and 'GPG_SIGNING_KEY' stays as it is"* ]]
  grep -qx "GPG_KEY_ID=''" "$TEST_TMPDIR/.aurtomator.conf"
  [ -z "$(ls -A "$TEST_TMPDIR/tmp")" ]
}

# Helper: the gpg and gpg-connect-agent of mock_gpg_strip_flow, with the strip step named in
# $STRIP_FAIL failing: export, import, keygrip, passwd, clean, or copy for a copy of two subkeys
mock_gpg_strip_failing() {
  mock_gpg_strip_flow
  cat >"$TEST_TMPDIR/mock-bin/gpg" <<'EOF'
#!/usr/bin/env bash
fail=${STRIP_FAIL:-}
case "$*" in
  *--with-keygrip*)
    [[ "$fail" == keygrip ]] && exit 0
    echo "ssb   ed25519/9A55000000000003 2026-01-01 [S]"
    echo "      Keygrip = 0123456789ABCDEF0123456789ABCDEF01234567"
    ;;
  *"--export --export-options export-clean"*) printf '%s\n' "-----BEGIN PGP PUBLIC KEY BLOCK-----" mocked-public "-----END PGP PUBLIC KEY BLOCK-----" ;;
  *--homedir*--export-secret-subkeys*)
    [[ "$fail" == clean ]] && exit 0
    echo "-----BEGIN PGP PRIVATE KEY BLOCK-----"
    echo "mocked-passphrase-free"
    echo "-----END PGP PRIVATE KEY BLOCK-----"
    ;;
  *--export-secret-subkeys*)
    [[ "$fail" == export ]] && exit 2
    echo "-----BEGIN PGP PRIVATE KEY BLOCK-----"
    echo "mocked-encrypted"
    echo "-----END PGP PRIVATE KEY BLOCK-----"
    ;;
  *--import*)
    cat >/dev/null
    [[ "$fail" == import ]] && exit 2
    ;;
  *--list-packets*)
    printf ':secret key packet:\n\tgnu-dummy, algo: 0, simple checksum, hash: 0\n'
    printf ':secret sub key packet:\n\tkeyid: 9A55000000000003\n'
    [[ "$fail" != copy ]] || printf ':secret sub key packet:\n\tkeyid: E000000000000004\n'
    ;;
  *--with-colons*)
    echo "sec:u:255:22:FEDCBA0987654321:1767225600:::u:::scESC:::+::ed25519:::0:"
    echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFFFEDCBA0987654321:"
    echo "ssb:u:255:22:9A55000000000003:1767225600::::::s:::+::ed25519::"
    echo "fpr:::::::::FFFFFFFFFFFFFFFFFFFFFFFF9A55000000000003:"
    ;;
  *--list-secret-keys*)
    echo "sec   ed25519/MASTERXXX 2026-01-01 [SC]"
    echo "ssb   ed25519/9A55000000000003 2026-01-01 [S]"
    ;;
  *--sign*) exit 2 ;;
esac
exit 0
EOF
  cat >"$TEST_TMPDIR/mock-bin/gpg-connect-agent" <<'EOF'
#!/usr/bin/env bash
if [[ "${STRIP_FAIL:-}" == passwd ]]; then
  echo "ERR 83886179 Operation cancelled <Pinentry>"
else
  echo "OK"
fi
EOF
}

# The temporary keyring holds the signing subkey, without its passphrase
# from the PASSWD step on
@test "setup gpg: each failed step of the passphrase strip removes the temporary keyring" {
  mock_gh_unavailable
  mock_gpg_strip_failing
  mkdir -p "$TEST_TMPDIR/tmp"
  local step expected
  while IFS='|' read -r step expected; do
    write_full_config "9A55000000000003"
    STRIP_FAIL="$step" TMPDIR="$TEST_TMPDIR/tmp" run "$TEST_TMPDIR/scripts/setup.sh" gpg <<<"y"
    [ "$status" -eq 0 ]
    [[ "$output" == *"❌  $expected"* ]]
    [ -z "$(ls -A "$TEST_TMPDIR/tmp")" ]
    grep -qx "GPG_KEY_ID=''" "$TEST_TMPDIR/.aurtomator.conf"
  done <<'EOF'
export|Failed to export key (wrong passphrase or cancelled)
import|Failed to import key into temporary keyring
keygrip|Could not determine keygrip for signing subkey
passwd|Failed to remove passphrase (cancelled or timed out)
clean|Failed to export passphrase-free key
copy|The passphrase-free copy is not the secret of subkey 9A55000000000003 alone
EOF
}

@test "setup verify: a key that cannot sign is an issue" {
  cat >"$TEST_TMPDIR/mock-bin/gpg" <<'EOF'
#!/usr/bin/env bash
[[ "$*" == *--sign* ]] && exit 2
exit 0
EOF
  write_full_config "E0000001"

  run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌  GPG: cannot sign with E0000001"* ]]
  [[ "$output" == *"1 issue(s) found."* ]]
}

@test "setup verify: counts a secret by its whole name" {
  write_full_config ""

  GH_SECRETS=$'AUR_SSH_KEY_OLD\t2026-03-26\nAUR_GIT_NAME\t2026-03-26\nAUR_GIT_EMAIL\t2026-03-26' \
    run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"⚠️  Secrets: 2/3 configured"* ]]
}

@test "setup verify: a missing secret is an issue" {
  write_full_config ""

  GH_SECRETS=$'AUR_SSH_KEY    Updated 2026-03-26\nAUR_GIT_NAME   Updated 2026-03-26' \
    run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"⚠️  Secrets: 2/3 configured"* ]]
  [[ "$output" == *"1 issue(s) found."* ]]
}

@test "setup verify: a failed read of the secrets counts none of them" {
  write_full_config ""
  mv "$MOCK_DIR/gh" "$MOCK_DIR/gh-mock"
  printf '#!/usr/bin/env bash\n[[ "$1 $2" != "secret list" ]] || exit 1\nexec "%s/gh-mock" "$@"\n' "$MOCK_DIR" >"$MOCK_DIR/gh"
  chmod +x "$MOCK_DIR/gh"

  run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" != *"/3 configured"* ]]
  [[ "$output" == *"1 issue(s) found."* ]]
}

@test "setup verify: without gh the secrets go unchecked" {
  write_full_config ""
  mock_gh_unavailable

  run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"⚠️  Secrets: cannot verify (gh not available or not logged in to github.com)"* ]]
  [[ "$output" == *"Ready."* ]]
}

# gh auth status checks the login of every host, such as that of a GitHub Enterprise server
@test "setup verify: checks the repository when the login of another host fails" {
  write_full_config ""
  mv "$MOCK_DIR/gh" "$MOCK_DIR/gh-mock"
  printf '#!/usr/bin/env bash\n[[ "$*" != "auth status" ]] || exit 1\nexec "%s/gh-mock" "$@"\n' "$MOCK_DIR" >"$MOCK_DIR/gh"
  chmod +x "$MOCK_DIR/gh"

  GH_SECRETS=$'AUR_SSH_KEY\t2026-03-26\nAUR_GIT_NAME\t2026-03-26' GH_HAS_ISSUES=false \
    run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"Secrets: 2/3 configured"* ]]
  [[ "$output" == *"Issues: off"* ]]
  [[ "$output" == *"2 issue(s) found."* ]]
}

@test "setup verify: checks the repository on github.com when GH_HOST names another host" {
  write_full_config ""
  gh_of_github_alone

  GH_HOST=ghe.example.com GH_SECRETS=$'AUR_SSH_KEY\t2026-03-26\nAUR_GIT_NAME\t2026-03-26' GH_HAS_ISSUES=false \
    run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"Secrets: 2/3 configured"* ]]
  [[ "$output" == *"Issues: off"* ]]
}

@test "setup verify: a login that GitHub refuses is an issue" {
  write_full_config ""
  # gh prints the saved token without a request, and its other calls fail
  printf '#!/usr/bin/env bash\n[[ "$1 $2" == "auth token" ]]\n' >"$MOCK_DIR/gh"
  chmod +x "$MOCK_DIR/gh"

  run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" != *"Ready."* ]]
}

# === Data directory ===

@test "setup: saves .aurtomator.conf in AURTOMATOR_DATA_DIR" {
  local data="$BATS_TEST_TMPDIR/data"
  mkdir -p "$data"

  AURTOMATOR_DATA_DIR="$data" run "$TEST_TMPDIR/scripts/setup.sh" identity \
    --git-name "Jane Doe" --git-email "jane@example.com" \
    --non-interactive
  [ "$status" -eq 0 ]
  grep -qx "GIT_AUTHOR_NAME='Jane Doe'" "$data/.aurtomator.conf"
  [ ! -e "$TEST_TMPDIR/.aurtomator.conf" ]
  [[ "$output" == *"Who you are on AUR"$'\n\n'"  Data directory: $data"$'\n'* ]]
  [[ "$output" == *"Config saved to '.aurtomator.conf' in $data"* ]]
}

@test "setup: reads the repository from the origin of AURTOMATOR_DATA_DIR" {
  local data="$BATS_TEST_TMPDIR/data"
  mkdir -p "$data"
  git -C "$data" init -q
  git -C "$data" remote add origin "git@github.com:owner/data.git"
  log_gh_calls

  AURTOMATOR_DATA_DIR="$data" run "$TEST_TMPDIR/scripts/setup.sh" secrets \
    --git-name "Jane Doe" --git-email "jane@example.com" \
    --ssh-key "$TEST_TMPDIR/ssh/aur.pem" --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"Target repo: owner/data"* ]]
  grep -qx 'secret set AUR_SSH_KEY -R owner/data' "$TEST_TMPDIR/gh.args"
  [[ "$(<"$TEST_TMPDIR/gh.args")" != *"test/repo"* ]]
}

@test "setup verify: reads the secrets of the repository of AURTOMATOR_DATA_DIR" {
  local data="$BATS_TEST_TMPDIR/data"
  mkdir -p "$data"
  git -C "$data" init -q
  git -C "$data" remote add origin "git@github.com:owner/data.git"
  log_gh_calls

  AURTOMATOR_DATA_DIR="$data" run "$TEST_TMPDIR/scripts/setup.sh" verify \
    --git-name "Jane Doe" --git-email "jane@example.com" \
    --ssh-key "$TEST_TMPDIR/ssh/aur.pem" --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"Secrets: 3/3 configured"* ]]
  grep -qx 'secret list -R owner/data' "$TEST_TMPDIR/gh.args"
  [[ "$(<"$TEST_TMPDIR/gh.args")" != *"test/repo"* ]]
}

# The template README asks for Issues and the two workflows by hand
@test "setup verify: checks Issues and the two workflows of the repository" {
  write_full_config ""
  log_gh_calls

  run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"✅  Issues: on"* ]]
  [[ "$output" == *"✅  Workflow check-updates.yml: active"* ]]
  [[ "$output" == *"✅  Workflow validate.yml: active"* ]]
  [[ "$output" != *"Run issue"* ]]
  grep -qx 'api repos/test/repo --jq .has_issues' "$TEST_TMPDIR/gh.args"
  grep -qxF 'api repos/test/repo/actions/workflows --jq .workflows[] | "\(.path) \(.state)"' "$TEST_TMPDIR/gh.args"
  grep -qxF 'api repos/test/repo/issues?labels=auto-update&state=open&per_page=100 --paginate --jq .[] | select(.pull_request == null and .user.login == "github-actions[bot]" and .title == "❌ Check AUR Package Updates failed") | .number' "$TEST_TMPDIR/gh.args"
}

@test "setup verify: Issues turned off is an issue" {
  write_full_config ""

  GH_HAS_ISSUES=false run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌  Issues: off, turn them on in Settings > General > Features"* ]]
  [[ "$output" == *"1 issue(s) found."* ]]
}

@test "setup verify: each workflow that is missing or not active is an issue" {
  write_full_config ""

  GH_WORKFLOWS=".github/workflows/check-updates.yml disabled_inactivity" \
    run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌  Workflow check-updates.yml: disabled_inactivity, click Enable workflow on its page in the Actions tab"* ]]
  [[ "$output" == *"❌  Workflow validate.yml: not in the repository"* ]]
  [[ "$output" == *"2 issue(s) found."* ]]
}

@test "setup verify: a failed read of the repository is an issue" {
  write_full_config ""

  GH_API_FAIL=1 run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌  Issues: cannot read the settings of test/repo"* ]]
  [[ "$output" != *"Issues: off"* ]]
  [[ "$output" == *"❌  Workflows: cannot list the workflows of test/repo"* ]]
  [[ "$output" == *"2 issue(s) found."* ]]
}

@test "setup verify: ends the reads of GitHub that get no answer" {
  write_full_config ""
  echo 0.8.3 >"$TEST_TMPDIR/VERSION"
  # Each of the five reads waits longer than the test allows for all of them
  printf '#!/usr/bin/env bash\n[[ "$1" != auth ]] || exit 0\nexec sleep 15\n' >"$MOCK_DIR/gh"
  # The time limit of 20 seconds is 1 second here
  printf '#!/usr/bin/env bash\nexec /usr/bin/timeout "${@/#20/1}"\n' >"$MOCK_DIR/timeout"
  chmod +x "$MOCK_DIR/gh" "$MOCK_DIR/timeout"
  SECONDS=0
  run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$SECONDS" -lt 14 ]
  [ "$status" -eq 1 ]
}

# notify-failure opens it, and a run without a failed job closes it
@test "setup verify: names an open run issue without counting it" {
  write_full_config ""

  local title="❌ Check AUR Package Updates failed" bot='{"login": "github-actions[bot]"}'
  GH_ISSUES="[{\"number\": 12, \"title\": \"$title\", \"user\": $bot}, {\"number\": 15, \"title\": \"$title\", \"user\": $bot}]" \
    run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"⚠️  Run issue #12 is open: a run without a failed job closes it"$'\n'* ]]
  [[ "$output" == *"Ready."* ]]
}

@test "setup verify: names no run issue that another account opened" {
  write_full_config ""

  GH_ISSUES='[{"number": 12, "title": "❌ Check AUR Package Updates failed", "user": {"login": "mallory"}}]' \
    run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" != *"Run issue"* ]]
}

# gh api prints the body of an error answer on stdout and fails
@test "setup verify: a failed read of the issues names no run issue" {
  write_full_config ""
  mv "$MOCK_DIR/gh" "$MOCK_DIR/gh-mock"
  cat >"$MOCK_DIR/gh" <<EOF
#!/usr/bin/env bash
if [[ "\$*" == *"/issues?"* ]]; then
  printf '%s' '{"message": "Resource not accessible by personal access token"}'
  exit 1
fi
exec "$MOCK_DIR/gh-mock" "\$@"
EOF
  chmod +x "$MOCK_DIR/gh"

  run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" != *"Run issue #"* ]]
}

@test "setup verify: compares aurtomator with its latest release" {
  write_full_config ""
  echo 0.8.3 >"$TEST_TMPDIR/VERSION"
  log_gh_calls

  GH_LATEST=v0.8.3 run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"✅  aurtomator: 0.8.3, the latest release"* ]]
  grep -qx 'api repos/staticwire/aurtomator/releases/latest --jq .tag_name' "$TEST_TMPDIR/gh.args"
  GH_LATEST=v0.9.0 run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"⚠️  aurtomator: 0.8.3, and the latest release is 0.9.0"* ]]
  run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 0 ]
  [[ "$output" == *"⚠️  aurtomator: cannot read the latest release"* ]]
  rm "$TEST_TMPDIR/VERSION"
  run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [[ "$output" != *"aurtomator:"* ]]
}

@test "setup verify: an origin outside github.com is an issue" {
  write_full_config ""
  git -C "$TEST_TMPDIR" remote set-url origin https://notgithub.com/me/repo

  run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [ "$status" -eq 1 ]
  [[ "$output" == *"❌  GitHub: the origin of $TEST_TMPDIR is not a github.com repository"* ]]
  [[ "$output" != *"Secrets:"* ]]
  [[ "$output" == *"1 issue(s) found."* ]]
}

# setup_test_env exports AURTOMATOR_DATA_DIR, so env -u removes it
@test "setup: AURTOMATOR_DATA_DIR defaults to the working directory" {
  local data="$BATS_TEST_TMPDIR/data"
  mkdir -p "$data"

  run env -u AURTOMATOR_DATA_DIR bash -c 'cd "$1" && "$0/scripts/setup.sh" identity --git-name "Jane Doe" --git-email "jane@example.com" --non-interactive' "$TEST_TMPDIR" "$data"
  [ "$status" -eq 0 ]
  [ -f "$data/.aurtomator.conf" ]
  [ ! -e "$TEST_TMPDIR/.aurtomator.conf" ]
  [[ "$output" == *"  Data directory: $data"$'\n'* ]]
}

@test "setup: a wrong AURTOMATOR_DATA_DIR stops the script" {
  AURTOMATOR_DATA_DIR="$BATS_TEST_TMPDIR/none" run --separate-stderr "$TEST_TMPDIR/scripts/setup.sh" identity \
    --git-name "Jane Doe" --git-email "jane@example.com" \
    --non-interactive
  [ "$status" -eq 1 ]
  [ "$stderr" = "AURTOMATOR_DATA_DIR is not a directory: $BATS_TEST_TMPDIR/none" ]
  [ -z "$output" ]
}

# Without -- cd takes -P as its option and goes to $HOME, a scratch directory here
@test "setup: AURTOMATOR_DATA_DIR may start with a dash" {
  mkdir -p "$BATS_TEST_TMPDIR/-P" "$BATS_TEST_TMPDIR/home"

  run env AURTOMATOR_DATA_DIR=-P HOME="$BATS_TEST_TMPDIR/home" bash -c 'cd "$1" && "$0/scripts/setup.sh" identity --git-name "Jane Doe" --git-email "jane@example.com" --non-interactive' "$TEST_TMPDIR" "$BATS_TEST_TMPDIR"
  [ "$status" -eq 0 ]
  [ -f "$BATS_TEST_TMPDIR/-P/.aurtomator.conf" ]
  [[ "$output" == *"  Data directory: $BATS_TEST_TMPDIR/-P"$'\n'* ]]
}

# ssh expands % tokens in the path of -i, so verify gives it a path to the key file that setup uploads
@test "setup verify: ssh loads the key file of AUR_SSH_KEY when its path holds %h" {
  local key
  export SSH_ID_PORT SSH_ID_DIR="$TEST_TMPDIR"
  SSH_ID_PORT=$(shuf -i 20000-40000 -n 1)
  python3 -I "$TESTS_DIR/helpers/ssh-banner.py" "$SSH_ID_PORT" "$TEST_TMPDIR/ready" >/dev/null 2>&1 3>&- &
  for _ in {1..50}; do
    [[ ! -e "$TEST_TMPDIR/ready" ]] || break
    sleep 0.1
  done
  mkdir -p "$TEST_TMPDIR/ssh"
  key="$TEST_TMPDIR/ssh/aur%h"
  /usr/bin/ssh-keygen -q -t ed25519 -N '' -f "$key" >/dev/null
  # another key under the name that %h gives for the host ssh connects to
  /usr/bin/ssh-keygen -q -t ed25519 -N '' -f "$TEST_TMPDIR/ssh/aur127.0.0.1" >/dev/null
  write_full_config ""
  sed -i "s|^AUR_SSH_KEY=.*|AUR_SSH_KEY='$key'|" "$TEST_TMPDIR/.aurtomator.conf"
  cp "$TESTS_DIR/helpers/ssh-identity.sh" "$TEST_TMPDIR/mock-bin/ssh"
  run "$TEST_TMPDIR/scripts/setup.sh" verify --non-interactive
  [[ -s "$TEST_TMPDIR/ssh.loaded" ]]
  [[ "$(<"$TEST_TMPDIR/ssh.loaded")" == "$(readlink -f -- "$key")" ]]
}
