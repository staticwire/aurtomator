---
title: Troubleshooting
---

## SSH: Permission denied (publickey)

**Symptom:** `ssh aur@aur.archlinux.org` returns `Permission denied`.

**Causes:**

1. The public key is not on your AUR account. Add it under My Account > SSH Public Key on <https://aur.archlinux.org>.
2. SSH offers another key. Offer this one alone: `ssh -F /dev/null -o IdentitiesOnly=yes -o IdentityAgent=none -i ~/.ssh/aur_ed25519 aur@aur.archlinux.org`
3. The key file is readable by others. Fix it with `chmod 600 ~/.ssh/aur_ed25519`.

## SSH: Host key verification failed

**Symptom:** `./aurtomator.sh setup verify` prints `Host key verification failed.` under `SSH: cannot connect to aur.archlinux.org`.

**Cause:** no known hosts file holds aur.archlinux.org keys. The check runs ssh with `-F /dev/null` and `BatchMode=yes`, so it reads `~/.ssh/known_hosts`, `~/.ssh/known_hosts2`, `/etc/ssh/ssh_known_hosts` and `/etc/ssh/ssh_known_hosts2` alone and accepts no new host key.

**Fix:** run the command of [step 3](/setup/#3-test-ssh-access) once. Compare the fingerprint that ssh shows with those under "Submitting Packages" on the home page of <https://aur.archlinux.org>, and answer `yes` only when they match.

## GPG: No secret key / unusable secret key

**Symptom:** `gpg --sign` fails with "No secret key" or "Unusable secret key". In CI, the step `Setup GPG` fails with `'GPG_SIGNING_KEY' is damaged or incomplete`, with `'GPG_SIGNING_KEY' holds no secret key that can sign`, or with `The GPG signing key of 'GPG_SIGNING_KEY' expired on <date>`, or a package gets `update_failed` with `GPG signing with key <id> failed, nothing pushed`.

**Causes:**

1. The key ID is wrong, or the secret holds a subkey without the flag `S`, such as the encryption subkey `[E]`. `gpg --list-secret-keys --keyid-format long` lists your keys with their flags, as `[S]` or `[SA]`, and the setup script refuses subkeys without `S`.
2. The subkey expired. `gpg --quick-set-expire <master-key-fingerprint> 1y <subkey-fingerprint>` extends it, and `./aurtomator.sh setup gpg secrets` sets the secret again, since CI holds the earlier copy, see [Extend the subkey](/gpg-signing/#extend-the-subkey).
3. The key is in another keyring, such as one of another `GNUPGHOME` or one that a `keyring` line of `gpg.conf` names. aurtomator does not read your `gpg.conf`.
4. The secret `GPG_SIGNING_KEY` holds a public key block alone, or a key with a passphrase. `./aurtomator.sh setup gpg secrets` sets a copy without the passphrase, see [GPG signing](/gpg-signing/).
5. The secret `GPG_SIGNING_KEY` holds a part of the key. `./aurtomator.sh setup gpg secrets` sets it again. By hand, paste the whole output of both commands of [Export for CI](/gpg-signing/#export-for-ci), with the `-----BEGIN` and `-----END` lines and the blank line after each `-----BEGIN` line.

## gh: not logged in / authentication failed

**Symptom:** `gh auth status` fails, or `gh secret set` returns 403.

**Fixes:**

1. Run `gh auth login`.
2. Check with `gh auth status` that the token has the `repo` scope. Fine-grained tokens need write access to "Secrets" of the repository.

Without `gh`, set the secrets in the web UI, see [Manual setup](/setup/#manual-setup-without-gh-cli).

## Secrets not set / workflow fails with missing secret

**Symptom:** the `publish` job fails in `Setup AUR SSH` with `The secret 'AUR_SSH_KEY' is empty` or `'ssh-add' could not load 'AUR_SSH_KEY', a key with a passphrase cannot load in CI`, or with an SSH key error.

**Fixes:**

1. Settings > Secrets and variables > Actions of your repository lists `AUR_SSH_KEY`, `AUR_GIT_NAME`, `AUR_GIT_EMAIL` and, with GPG, `GPG_SIGNING_KEY`.
2. `./aurtomator.sh setup secrets` sets them again.
3. Job `check-updates` of `.github/workflows/check-updates.yml` passes each secret by name, as [The calling workflows](/setup/#the-calling-workflows) shows. `secrets: inherit` passes none, see [Required](/setup/#required).
4. The secret `AUR_SSH_KEY` holds a key with a passphrase, or no private key. `./aurtomator.sh setup ssh secrets` refuses both, and for a key with a passphrase it prints the commands that make a key for CI alone, whose public key you add to your AUR account beside your own.

## Invalid workflow file: a nested job requests more permissions

**Symptom:** runs of a calling workflow fail before any job starts, with `Invalid workflow file` and a line of this form:

```text
The nested job '<job>' is requesting '<permissions>', but is only allowed '<permissions>'
```

**Cause:** the calling job grants less than some job of the called workflow requests, and called workflows cannot raise the permissions.

**Fix:** give each job of the calling workflow the `permissions` of [The calling workflows](/setup/#the-calling-workflows): `actions: read`, `contents: write` and `issues: write` for `check-updates`, `actions: read` and `issues: write` for `notify`, and `contents: read` in `validate.yml`.

## check-update.sh fails: "Strategy not found"

**Symptom:** `Strategy not found or not executable:` and the path of `strategies/<strategy>.sh` in aurtomator.

**Fixes:**

1. `./aurtomator.sh validate-pkg my-package` lists the strategies of the pinned release when `strategy` names none of them.
2. Strategies of newer aurtomator releases need the pin of that release, see [The calling workflows](/setup/#the-calling-workflows).

## update-pkg.sh fails: "No PKGBUILD found"

**Symptom:** the clone succeeds, and the script reports `No 'PKGBUILD' found in AUR repo`.

**Cause:** the package does not exist on the AUR yet. aurtomator updates existing packages, so push the first PKGBUILD by hand.

## Push fails: "git push to AUR failed after 3 attempts"

**Symptom:** `publish` logs the refusal of the AUR above `git push to AUR failed after 3 attempts`, and the package gets the issue `❌ <package>: update failed`.

**Causes:**

1. The account of `AUR_SSH_KEY` cannot push to the package: it is an orphan, or it belongs to another account that has not made yours a co-maintainer. Request the adoption of the orphan on the AUR, which a Package Maintainer grants, ask the maintainer of the package to add your account as a co-maintainer, or delete its YAML, see [Remove a package](/add-a-package/#remove-a-package).
2. The AUR deleted the package, and the refusal reads `<package> was deleted; pushing does not restore it`. Delete its YAML, see [Remove a package](/add-a-package/#remove-a-package).

With `Permission denied (publickey)` in the log, the AUR does not know the key, see [SSH: Permission denied (publickey)](#ssh-permission-denied-publickey).

## updpkgsums fails

**Symptom:** `Required command not found: updpkgsums`, or `'updpkgsums' failed, refusing to push stale checksums`.

**Causes:**

1. `updpkgsums` is missing: `sudo pacman -S --needed pacman-contrib` installs it.
2. Some download fails outside the URL check: sources that are no `http` or `https` URL, or servers that answer `HEAD` requests and refuse the download. URLs that do not resolve after the bump stop the update earlier, with `Source URL validation failed, aborting`.

## Download passes the limit of 2 GiB or 4 GiB

**Symptom:** `update_failed` with `The download of <url> passes the limit of 2 GiB of one source` or `The downloads of the package pass the budget of 4 GiB at <url>`, or for a git source with a message that starts with `The fetch of` or `The files of` and names the same limit.

**Cause:** verify downloads every source with a checksum other than `SKIP` again, each within 2 GiB, and the sources of one package share 4 GiB, the sources of every arch counted. Both limits are fixed, and no key or variable raises them, so each later update of the package fails the same way. Update it by hand and delete its YAML, see [Sources past the download limits of verify](/supported-packages/#sources-past-the-download-limits-of-verify-blocked).

## Signature check fails

**Symptom:** a package with `validpgpkeys` gets `update_failed` with `Checksum or signature verification failed, aborting` after makepkg lines such as `app-1.2.tar.gz ... FAILED (bad signature from public key <id>)`, or with `The tag <tag> of <url> fails the signature check: <reason>`, see [Sources with a signature](/supported-packages/#sources-with-a-signature). Causes 8 and 9 also stop packages without `validpgpkeys`.

**Causes:**

1. `unknown public key`, with `No source holds the key <fingerprint> of validpgpkeys`: neither `keys/pgp/` of the AUR repository nor a keyserver holds the key. `gpg --armor --export --export-options export-minimal <fingerprint> > keys/pgp/<fingerprint>.asc` or `export-pkgbuild-keys` of devtools writes the file; commit it to the AUR repository and push.
2. `unknown public key`, with `gpg <version> reads no key <fingerprint> alone from keys/pgp/<fingerprint>.asc of the AUR repository of <package>`: the file is there, and the gpg of the run reads no key of that fingerprint from it, or reads another key beside it. Export the key again as in cause 1, and check its version: gpg 2.4.9 refuses v6 keys, see [Sources with a signature](/supported-packages/#sources-with-a-signature).
3. `invalid public key <fingerprint>`: a key outside `validpgpkeys` signed the release. Ask upstream about the key, and add its fingerprint to `validpgpkeys` of the PKGBUILD once upstream confirms it.
4. `bad signature from public key <id>`: the file or the tag differs from what the key signed. Treat the download as tampered until upstream confirms the release.
5. `public key <id> has been revoked`: the owner of the key revoked it. Add the key that upstream names in its place to `validpgpkeys`.
6. `no signature found`: the tag of a `?signed` source carries no signature.
7. `aurtomator checks the signatures of tags alone` or `has signature files and 'SKIP' checksums alone`: aurtomator skips `updpkgsums` for the PKGBUILD, since a checksum other than that of a signature is `SKIP` and no remote source has a real checksum. `updpkgsums` gives downloads and git sources at `#tag=` or `#commit=` real checksums, and makepkg then checks their signatures itself.
8. `aurtomator fetches git tags over https alone, so use an https URL`: a git source at `#tag=` with `SKIP` names another protocol. Give it the `https` URL of the repository and push the PKGBUILD to the AUR.
9. `The tag <tag> of <url> holds the tag <other tag>, and makepkg stops on such a forged tag`: the tag object names another tag, and makepkg refuses to build the source. Treat the tag as forged until upstream confirms the release.

Warnings `<keyserver> failed for the key <fingerprint> (HTTP <code>, curl exit <code>), so the update of this package asks it nothing more` name a keyserver that times out or fails, and the update asks the others.
