---
title: GPG signing
---

GPG is optional. With it, aurtomator signs every AUR commit with your key, and AUR users can check the signature with `git log --show-signature`. `verify` then takes only commits with a good signature of that key as own, signatures of its expired subkeys included, so commits that others write under the name and email of aurtomator open the notice of [commits of others](/features/issues/#commits-of-others-in-the-aur). The key lives in CI secrets, and leaked CI secrets expose it. Dedicated signing subkeys limit the damage: you revoke the subkey and keep your master key. The setup script refuses master keys and subkeys that cannot sign, so pass the ID of the subkey marked `[S]`.

## Create a signing subkey

```bash
# List your master key fingerprint
gpg --list-keys --keyid-format long your-email@example.com

# Add an ed25519 signing subkey, valid for 1 year
gpg --quick-add-key <master-key-fingerprint> ed25519 sign 1y

# Find the new subkey ID: the line starting with "sub" with [S]
gpg --list-keys --keyid-format long your-email@example.com
```

## Export for CI

With `gh`, the setup script exports the key. By hand, for keys without a passphrase:

```bash
gpg --export-secret-subkeys --armor '<subkey-id>!'
gpg --export --armor --export-options export-clean '<subkey-id>'
```

The `!` exports that subkey alone. Without it, gpg exports every secret subkey of the key, encryption subkeys included. The second command exports the public key with every subkey, expired and revoked ones too, which `verify` needs to check the signatures of earlier subkeys. Paste the whole output of both, a private and a public key block with their `-----BEGIN` and `-----END` lines, as the secret `GPG_SIGNING_KEY`.

## Configure in setup

Pass the key ID:

```bash
./aurtomator.sh setup --gpg-key <subkey-id>
```

The key ID is the hex ID of 8, 16, 40 or 64 digits that gpg prints, with or without its spaces and `0x`. The setup refuses e-mail addresses, names and IDs that end in `!`, since gpg can select the primary key for them. It also refuses subkeys that CI cannot sign with: expired and revoked ones, and those whose secret is on a smartcard or on another machine. For an ID of 8 digits, it goes on with the fingerprint of the subkey and saves that.

The setup and the updates run gpg on your keyring without your `gpg.conf`, so they do not find keys that only a `keyring` line of that file adds.

Or run the GPG step and answer `y` to "Enable GPG commit signing? (y/N)":

```bash
./aurtomator.sh setup gpg
```

## Passphrase stripping

CI needs keys without a passphrase. The setup script checks for one with a signature of the subkey without pinentry. Before it, `gpgconf --reload gpg-agent` flushes every passphrase that your `gpg-agent` caches, and the agent keeps running. When your subkey has one, the setup script makes a copy without it in a temporary keyring, and four pinentry dialogs open:

| Dialog | Enter | Purpose |
|---|---|---|
| 1st | your passphrase | exports the subkey from your keyring |
| 2nd | your passphrase again | unlocks the key in the temporary keyring, whose GPG agent has no cached passphrase |
| 3rd | nothing, press OK | sets an empty passphrase on the copy |
| 4th | "Yes, protection is not needed" | confirms the empty passphrase |

The temporary keyring asks through the `pinentry-program` of your `gpg-agent.conf`, so the four dialogs come from the same pinentry. The passphrase goes through pinentry alone and never appears in shell variables, arguments, the environment or pipes. Your key stays as it is. With `gh`, the copy becomes the secret `GPG_SIGNING_KEY`. Without `gh`, the script writes it to a file of mode 600 in the temporary directory and prints the path of that file: paste its contents as the secret, then delete the file. The script deletes the temporary keyring right after, and also when it stops early, on errors, on `Ctrl-C` or when its terminal closes.

The script holds the copy in memory between the two steps, so run them together: `./aurtomator.sh setup gpg secrets`. Run alone, `secrets` does not set `GPG_SIGNING_KEY` for keys with a passphrase and prints that command.

## Extend the subkey

Runs that push an update read the end of the signing key in the step `Setup GPG` of job `publish`. From 30 days before that day, the step warns in its log, and job `status` opens `⚠️ signing key expires on <date>`. From that day on, `Setup GPG` fails with the date of the end, and no update reaches the AUR. Runs without an update skip the step, so repositories with no update in those 30 days get no warning, and their next update fails there and opens `❌ Check AUR Package Updates failed`. This gives the subkey another year:

```bash
gpg --quick-set-expire <master-key-fingerprint> 1y <subkey-fingerprint>
./aurtomator.sh setup gpg secrets
```

The second command sets the secret again, since CI holds the earlier copy of the key. The next run that pushes an update closes the issue.

Subkeys sign only while their primary key is valid. When the primary key ends first, the warning, the issue and the error of `Setup GPG` give the end of the primary key, and the issue names the command that extends it. When both end on one day, the issue names both commands. This gives the primary key another year:

```bash
gpg --quick-set-expire <master-key-fingerprint> 1y
./aurtomator.sh setup gpg secrets
```

## Replace the subkey

Make the new signing subkey as [Create a signing subkey](#create-a-signing-subkey) shows, then set the secret with its ID:

```bash
./aurtomator.sh setup --gpg-key <new-subkey-id> gpg secrets
```

The secret holds the public key with every subkey, so the AUR commits of earlier subkeys stay own, those of expired subkeys too. Commits of revoked subkeys are no own commits: in an AUR log whose signatures of your key all come from revoked subkeys, the next push of that package lists every commit of the log in the notice of [commits of others](/features/issues/#commits-of-others-in-the-aur). Expired subkeys sign own commits for anyone who holds them, so leaked subkeys need a revocation, see [When a secret leaks](/project/security-model/#when-a-secret-leaks). Secrets without the public key check no signature of an earlier subkey, so `verify` takes the commits of the AUR author as own until each package gets its next push.

## Keys of co-maintainers

Commits that co-maintainers sign with their own keys open no notice of [commits of others](/features/issues/#commits-of-others-in-the-aur) when their public keys are in `maintainers/` at the root of your repository, beside `packages/`. Each key gets a regular file of at most 64 KiB named after the fingerprint of its primary key, 40 or 64 hex digits in upper case as the command in [Sources with a signature](/supported-packages/#sources-with-a-signature) prints them, and the file holds that key and no other, as one armored public key block with no bytes before or after it. Files of a secret key or of a binary export count as other entries. `export-minimal` leaves out the signatures of other keys, which can push a key past that size:

```bash
mkdir -p maintainers
gpg --armor --export --export-options export-minimal <fingerprint> >maintainers/<fingerprint>.asc
```

`Validate packages` fails on every other entry of `maintainers/`, and on `maintainers` when it is a link or no directory. `verify` trusts none of their keys. Its warnings name each file `<fingerprint>.asc` that it refuses and count the entries of any other name or kind, whose names stay out of the log. `maintainers/` holds at most 256 entries: `Validate packages` fails on more, and `verify` trusts the keys of the first 256 key files by name alone, with a warning. `./aurtomator.sh validate-pkg --maintainers` runs these checks of `Validate packages` on your machine. Public keys alone check the signatures, so the list works without signing of your own. Commits of revoked and expired keys open the notice.
