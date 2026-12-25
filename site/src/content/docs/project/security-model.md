---
title: Security model
---

This page says what users can and cannot expect from aurtomator in terms of security, and gives the assurance case behind it: the threat model, the trust boundaries, the design principles and the weaknesses that the code counters. Vulnerabilities go through the [security policy](https://github.com/staticwire/aurtomator/security/policy).

## What you can expect

- Updates reach the AUR only after four jobs of `check-updates.yml` in a row: `check` finds the new version, `prepare` updates the PKGBUILD, the checksums and `.SRCINFO`, `verify` downloads every remote source with a checksum other than `SKIP` again and compares it with that checksum, and `publish` pushes to the AUR. Packages that fail a job get no push and get an issue.
- PKGBUILD code runs only as the unprivileged user `builder`, in jobs that hold no secrets, and `prepare` runs each package in a container of its own. `verify` and `publish` never source a PKGBUILD or run makepkg.
- The requires rules, which download a release and parse its files, run as `builder` in the job `rules` of `check-updates.yml`, one job for each package, without secrets and without a token, and `publish` takes their lines as data. The requirements check of `validate.yml` and its job `rules`, which runs the rules of 8 packages in one job, or of more past 2048 packages, read releases as `builder` too, from copies of the package YAMLs. `check` and `prepare` parse release metadata as `builder` as well: `check` reads the metadata file of a wheel for `upstream.pin_from` with the read-only workflow token, and `prepare` reads the metadata of both releases for `requires: changed` rules with `hold: true`, without secrets and without a token.
- Only `publish` receives the AUR SSH key, and only `publish` and `image` the GPG signing subkey. `image` takes the public key out of it for `verify` with a gpg that stores no secret key, runs nothing as `builder` and reads nothing of the AUR or of upstreams. In `publish` the SSH key lives only in an `ssh-agent`, whose memory other processes of `builder` cannot read, and the subkey in a keyring of root, whose `gpg-agent` signs for `builder` through its extra socket and exports no key. Code that runs as `builder` cannot copy either key, and it can push and sign only until Stop builder, which ends every process of `builder` and its SSH connections right after `Publish updates`. The `gpg-agent` of root ends in the step after it. Every job gets only the token permissions it uses: `contents: read`, plus `issues: read` for `check`, `contents: write` for `publish`, and `issues: write` and `actions: read` for `status`, which reads the runs of the workflow that completed after its own.
- Strategies fetch the answers of upstreams over HTTPS only, with limits on size and time, and a new version passes only with the characters `A-Za-z0-9._+` and within a length limit.
- `validate-pkg.sh` refuses unknown keys and values in package YAML, in `Validate packages` and before the version checks of every check run, and package names match `^[a-z0-9][a-z0-9.+_-]*$`.
- Pushes to the AUR go over SSH to its pinned host key. With a GPG signing subkey set, every AUR commit carries its signature, see [GPG signing](/gpg-signing/).
- Your repository runs aurtomator at the commit of a release, which its calling workflows pin by SHA, and `aurtomator.sh` fetches that commit over HTTPS. `aurtomator.sh` and job `image` accept only immutable releases, and these carry an archive of the release commit with a Sigstore signature of the release workflow. Job `pins` of both calling workflows runs `./aurtomator.sh check-pins` of your repository first, which checks that signature for each pin, and `check-updates` and `validate` start only after it passes. Job `image` checks it again in every run, see [Verify a release](#verify-a-release). Runs commit the `aurtomator.sh` of the pinned release over a copy of your repository that differs from it.

## What aurtomator does not protect against

- aurtomator checks the version and the checksums of an upstream release, not its code. Malicious releases that upstream publishes in the expected form become updates, and each maintainer stays responsible for the packages they publish.
- PKGBUILD code that escapes its container, for example through a flaw of the kernel of the runner. Such code reaches the runner, the network of the runner and the files of the other packages of its batch. aurtomator runs it as `builder` without capabilities in jobs without secrets.
- Package YAML is your configuration. `validate-pkg.sh` refuses unknown keys and values, regular expressions that do not compile and URLs other than HTTPS, and aurtomator checks neither how slowly an expression matches nor which host a URL names. Pull requests that change `packages/` get the same trust once you merge them.
- Commits that others push to the AUR repository of a package go out with your next push, and the notice of [Commits of others in the AUR](/features/issues/#commits-of-others-in-the-aur) lists them. Commits signed by a key in `maintainers/` open no notice, so whoever can merge into your repository decides whose AUR commits go out without one.
- Flaws in git, gpg and curl. In `publish`, git reads the AUR repository of each package as `builder` while the agents hold the keys, and gpg reads no commit and no key of the AUR there. Content that someone with push access to one AUR repository crafts against a flaw in git can then push to every package of your AUR account and, with a signing subkey set, sign with it. It can also rewrite the README and the pages of the package table, which the commit of the run takes as `builder` writes them. In `verify`, one `builder` process checks every package of the run, in a job that holds a read-only token and no key: git clones the AUR repository of each package and fetches its git sources, curl downloads its other sources, and gpg checks the signatures of the AUR commits and merges each key file that `prepare` hands over with its copy in the AUR repository. Code that a crafted AUR repository, source or key file runs there through such a flaw can rewrite the files of every package that `verify` hands to `publish`, so `publish` pushes checksums that no job compared with the sources, and leaves commits of others out of the notice.
- Flaws in curl, jq, yq and the wheel metadata parser of `pin_from` in `check`. One `builder` process reads the answers of every upstream there and writes the statuses and the sources of every package of the run. Code that a crafted answer runs through such a flaw decides which version of each package the run updates, its asset value, the arches that come back and the sources that `verify` compares, and it can hold any update back. `publish` checks the accept of a moved source against `accept_moved` of the YAML again, and the cooldown against `last_updated`, so such code pushes no accepted move that the YAML does not name and no update in its cooldown. Rebuilds of a fixed tag at `current` need no `accept_moved`, see [Assets of fixed tags](/features/moved-sources/#assets-of-fixed-tags), and such code can push one with the commit and the assets it names.
- aurtomator relies on GitHub, the runners of GitHub Actions, the Arch Linux base image and the tools it calls, such as makepkg, curl, git, yq, gpg and ssh. Every job of the called workflows runs on `ubuntu-latest`, a runner that GitHub hosts. aurtomator cannot stop a compromise of any of them.
- Calling workflows without job `pins` can run the code of a commit that is no release: GitHub serves the commits of every fork under the name `staticwire/aurtomator`, and such a commit can leave out the release check of its own job `image`.
- Hostile or broken releases of aurtomator. Each release runs in your repository with your AUR key once you merge the pull request of Dependabot that moves the pins. One maintainer writes and merges the changes of aurtomator, and no second person reviews them, see [Governance](/project/governance/). [Verify a release](#verify-a-release) proves which workflow built a release, not what its code does. The compare view of the two tags, `https://github.com/staticwire/aurtomator/compare/vX.Y.Z...vA.B.C`, shows every change of the code between the pin and the new release, and the pins keep the old release until you merge.
- Anyone who holds your GitHub account, the secrets of your repository or your AUR key can publish packages in your name, and aurtomator cannot tell them from you. The AUR gives SSH keys no narrower scope than the account, so the AUR key also creates packages, requests the adoption of orphans, disowns packages, sets co-maintainers and keywords, restores deleted packages, flags packages and votes. aurtomator uses it only to push.
- Local runs of `./aurtomator.sh check-all`, `validate-pkg` and `update-pkg` download and parse releases as your user, next to your AUR key, with none of the jobs and users that keep them apart in the workflow. `update-pkg` also runs the PKGBUILD of the AUR package, with `--dry-run` too, so anyone who can push to that package runs code on your machine.

## Settings of your repository

aurtomator runs with the secrets and the token of the repository that calls it, so the settings of that repository decide who else reaches them. These settings fit the [calling workflows](/setup/#the-calling-workflows):

- Write access: users with write access to a repository can read all of its secrets. Collaborators of a repository of a personal account have write access, and so do the roles write, maintain and admin of an organization. Give it only to people you would give your AUR key. Settings > Collaborators lists them.
- Protection of the default branch: a branch ruleset with the rules Restrict deletions and Block force pushes stops the deletion of the branch and the replacement of its commits, so the history of `packages/` and of the calling workflows keeps every pushed commit. Settings > Rulesets > Rulesets > New ruleset > New branch ruleset creates one: give it a name, set the enforcement status to Active, add the default branch under "Target branches", keep the two rules, which a new ruleset selects, and click Create. The two rules stop no ordinary push. Rules that require a pull request or status checks apply to everyone outside the bypass list of the ruleset, and so to the commit of `publish`, which moves the branch through the API without a pull request, see [Verified commit](/internals/workflow/#verified-commit). Of the checks of `Validate packages`, such a rule takes `validate / result`, which fails when any job of the workflow fails, since the number of its `rules` jobs follows the number of packages.
- Actions, under Settings > Actions > General: "Workflow permissions" set to read access for the `contents` and `packages` permissions, and "Allow GitHub Actions to create and approve pull requests" off. Both are the defaults of repositories of a personal account. The calling workflows set the permissions of each job and open no pull request, so they run the same with these settings, and workflows added later without a `permissions` key get read access alone.
- Pull requests from forks: runs of their workflows get a read-only token and no secrets. Public repositories choose "Require approval for all external contributors" under "Approval for running fork pull request workflows from contributors", so changed workflows of other users run only after someone with write access approves them; approval for first-time contributors alone ends after one merged change of the user. Private repositories keep "Send write tokens to workflows from pull requests" and "Send secrets to workflows from pull requests" off under "Fork pull request workflows", since a pull request that changes `validate.yml` would otherwise get the secrets.
- Secrets: the calling `check-updates.yml` passes `AUR_SSH_KEY`, `GPG_SIGNING_KEY`, `AUR_GIT_NAME`, `AUR_GIT_EMAIL` and the six `GITLAB_TOKEN_*` secrets by name to its job `check-updates`, and its jobs `pins` and `notify` and the calling `validate.yml` pass none, see [Permissions and container](/internals/workflow/#permissions-and-container). They stay repository secrets under Settings > Secrets and variables > Actions. Runs that Dependabot starts get only Dependabot secrets, and a token that is read-only unless the `permissions` key of the workflow or of a job asks for more. Its pull requests that move the pins need no secret, so the repository needs no Dependabot secret. Environment secrets reach only a job of the called workflow that names the environment, and `publish` names none: the rules of an environment do not guard these secrets, and a secret kept only in an environment reaches `publish` empty.

## When a secret leaks

Replace the leaked secret first, then check what its holder could change. The secrets live under Settings > Secrets and variables > Actions of your repository.

- `AUR_SSH_KEY`: remove its public key under My Account > SSH Public Key on <https://aur.archlinux.org>, make a new key as [Manual setup](/setup/#1-generate-an-ssh-key-for-aur) describes, add its public key there and run `./aurtomator.sh setup --ssh-key <path> ssh secrets`. The key acts for your whole AUR account, so check each package of the account for co-maintainers, keywords and commits that you did not set or push, and look for packages that the account created, adopted or disowned.
- `GPG_SIGNING_KEY`: revoke the subkey with `gpg --edit-key <master-key-fingerprint>`, then `key <n>` for the subkey, `revkey` and `save`, and publish the key again wherever others fetch it, so that they see the revocation. Make a new subkey as [GPG signing](/gpg-signing/#create-a-signing-subkey) describes and run `./aurtomator.sh setup --gpg-key <subkey-id> gpg secrets`. In a clone where the setup saved no answers, add `--ssh-key <path>` with the path of your AUR key, since `secrets` sets `AUR_SSH_KEY` again too. Your master key stays valid. Commits of the revoked subkey are no own commits, so the next push of each package lists them in the notice of [commits of others](/features/issues/#commits-of-others-in-the-aur).
- `GITLAB_TOKEN_*`: revoke the token on its GitLab instance and set a new one. With the scope `read_api`, the token reads what your GitLab account can read and changes nothing.
- `AUR_GIT_NAME` and `AUR_GIT_EMAIL` name the author of the AUR commits and grant no access.

## Threat model

| Threat | Comes from | Counter |
|---|---|---|
| Crafted answers of upstream APIs and pages | Hostile or compromised upstreams | HTTPS only, limits on size and time, the check of the version characters, and no use of answers as code |
| Crafted release archives and metadata | Hostile or compromised upstreams | Parsed only as `builder`: in the job `rules` of `check-updates.yml`, one job for each package without secrets or a token, in the requirements check and the job `rules` of `validate.yml`, and for their metadata in `check` and `prepare`, with limits on size, time and files, and lines that `publish` checks before it uses them |
| Hostile PKGBUILD code | Anyone with push access to the AUR repository of a package | Runs only as `builder` in jobs without secrets, in `prepare` in a container of its own for each package with its own disk, memory, processes and network, which reaches the internet for the downloads and neither the runner nor the addresses of the cloud, `verify` and `publish` never source it, and `publish` commits only keys of `validpgpkeys`, each as `verify` merged it with its AUR copy, without gpg |
| Crafted package YAML | Pull requests to a user repository | `validate-pkg.sh` with allow lists of keys and values |
| Tampered downloads | Network attackers and compromised upstream hosts | `prepare` checks the signatures of PKGBUILDs with `validpgpkeys` against those keys, see [Sources with a signature](/supported-packages/#sources-with-a-signature), and `verify` downloads every remote source with a checksum other than `SKIP` again over HTTPS and refuses checksums that do not match. Both refuse git sources at `#tag=` whose tag object names another tag |
| Theft of secrets | Code that runs in a job | The AUR key only in `publish` and the signing subkey only in `publish` and `image`, which run no PKGBUILD code; `publish` gives `builder` both only through agents that export no key, and `image` has no `builder`; the optional `GITLAB_TOKEN_*` secrets, which read GitLab, only in the root step of `check` that asks each GitLab instance for tags with its own token alone and reads none of the answers, while `builder`, which parses them, never gets one; workflow commands stopped in the output of `builder` and in the errors of failed packages that `status` prints |
| Changed dependencies | Actions and the base image | Actions pinned by commit SHA, the base image pinned by digest, and Dependabot pull requests that bring each version a week after its release. Security updates of Dependabot skip that week, and the jobs upgrade the packages of the image from the Arch mirrors, see [Permissions and container](/internals/workflow/#permissions-and-container). The Scorecard action pulls its image by tag, see [Scorecard](/develop/ci/#scorecard) |

## Trust boundaries

- Upstreams to the `check` job: answers enter as data and pass the checks above.
- Releases to `builder` in the job `rules` of `check-updates.yml`, in the requirements check and the job `rules` of `validate.yml`, and for their metadata in `check` and `prepare`: their files are parsed only there, and `publish` takes the lines of the rules as data.
- The AUR repository to the jobs: PKGBUILD code runs only as `builder`.
- One package of a `prepare` batch to another: each runs in a container of its own with its own disk, memory, processes and network, and receives and hands over the files of its own package alone.
- Root to `builder` in each job: `builder` writes only into a directory of its own, and root takes its results as data. Root takes from the package YAMLs of `builder` only the values of the keys that a push writes. In `publish`, `builder` reaches the AUR key and the signing subkey only through the sockets of their agents, which export no key.
- Jobs without keys to `publish`: `publish` takes the verified files and checks them against the AUR copy before the push. It takes the commits of others as `verify` lists them.
- GitHub to your machine: `aurtomator.sh` fetches the pinned commit into a cache that only your account can write, and refuses links in it.

## Design principles

- Least privilege: each job gets only the token permissions it uses, and PKGBUILD code runs as an unprivileged user.
- Separation of privilege: no job holds both PKGBUILD code and the secrets.
- Fail-safe defaults: unknown keys and values fail validation, and a failed check stops the update of its package.
- Complete mediation: `verify` and `publish` check the files of `prepare` again before they use them.
- Defense in depth: an update passes HTTPS downloads, the check of upstream signatures for PKGBUILDs with `validpgpkeys`, the second download of `verify` and the checks of `publish` before it reaches the AUR.

## Weaknesses countered

| Weakness | Counter |
|---|---|
| CWE-78, OS command injection | Every expansion in double quotes, no `eval`, and ShellCheck on every pull request |
| CWE-94, code injection in workflows | No `${{ }}` expression in any `run` block, and actionlint, zizmor and CodeQL check the workflows |
| CWE-94, code in bash arithmetic | Numbers from servers match a digit pattern before bash arithmetic |
| CWE-59, link following | Scripts refuse symbolic links in package YAML, prepared AUR files and the cache of `aurtomator.sh` |
| CWE-22, path traversal | Package names match `^[a-z0-9][a-z0-9.+_-]*$`, so they hold no slash |
| CWE-295, certificate validation | curl and git verify TLS certificates, and `publish` pins the host key of the AUR |
| CWE-319, cleartext transmission | Strategies and `verify` download over HTTPS only |
| CWE-400, resource consumption | Limits on the size and time of answers and downloads, and timeouts on every job |
| CWE-345, data authenticity | Upstream signatures checked against `validpgpkeys`, the second download of `verify`, releases pinned by commit SHA, and signed release archives that job `image` checks |
| CWE-532, secrets in logs | The AUR key only in `publish`, the signing subkey only in `publish` and `image`, the `GITLAB_TOKEN_*` secrets only in one root step of `check`, every secret masked by GitHub, and workflow commands stopped in the output of `builder` and in the errors of failed packages that `status` prints |

## Verify a release

Immutable releases carry `aurtomator-X.Y.Z.tar.gz`, an archive of the release commit. The release workflow signs it through Sigstore with `actions/attest`: each run gets a short-lived certificate for its own identity, so the project keeps no signing key. Job `sign` of the workflow signs and holds no token of the App, so no step of release-please can ask for the OIDC token that signs. Runs of the workflow wait for each other, so two runs never create the same release. The attestation names the workflow, the branch and the commit of the run, and the GitHub CLI checks all three:

```sh
gh release download vX.Y.Z -R staticwire/aurtomator -p 'aurtomator-X.Y.Z.tar.gz'
gh attestation verify aurtomator-X.Y.Z.tar.gz -R staticwire/aurtomator \
  --signer-workflow staticwire/aurtomator/.github/workflows/release-please.yml \
  --source-ref refs/heads/main --source-digest <SHA that your calling workflows pin>
```

`gh attestation verify` fails unless `release-please.yml` of `staticwire/aurtomator` signed the archive in a run on `main` at that commit.

The certificate names the commit and no tag, so the check proves which commit and which workflow made the archive, and not its version number. Holders of the key of the App can put a new tag on the commit of an older release and publish its signed archive under the new number. Its release passes the check, Dependabot then offers that older code as a newer release, and the compare view in [What aurtomator does not protect against](#what-aurtomator-does-not-protect-against) shows it.

Beside the archive, these releases carry the attestation in two files. `aurtomator-X.Y.Z.tar.gz.sigstore.json` is its Sigstore bundle, with the certificate of the run. With `--bundle`, `gh attestation verify` reads the attestation from that file in place of the GitHub API:

```sh
gh release download vX.Y.Z -R staticwire/aurtomator -p 'aurtomator-X.Y.Z.tar.gz*'
gh attestation verify aurtomator-X.Y.Z.tar.gz -R staticwire/aurtomator \
  --bundle aurtomator-X.Y.Z.tar.gz.sigstore.json \
  --signer-workflow staticwire/aurtomator/.github/workflows/release-please.yml \
  --source-ref refs/heads/main --source-digest <SHA that your calling workflows pin>
```

`./aurtomator.sh check-pins` in job `pins` of your calling workflows runs this second form for each pin, with `--deny-self-hosted-runners`, before any job of the pinned commit starts. Job `image` of `check-updates.yml` and `validate.yml` runs it again in every run of your repository, with the SHA of the pin, and the jobs that check, update and publish packages start only after it passes. Both also stop unless the `VERSION` file in the archive names the release: the attestation binds the archive to its commit alone, so the archive of an older release passes it under a new tag of that commit. Each run therefore downloads the two files from the release, and `gh attestation verify` takes the trust root of Sigstore from the TUF repository of Sigstore, since runners start with no copy of it. When either download fails, the run stops in `image`.

The release workflow opens the release pull requests, creates the tags and releases and moves the pins of the template `staticwire/aurtomator-seed` with tokens of the GitHub App `aurtopacker`, whose key is a secret of the environment `release` of aurtomator. The App writes the contents, issues, pull requests and workflows of aurtomator and of the template, and the ruleset of `v*` tags lets the App alone create them. Holders of the key can tag any commit and publish a release of it, and job `pins` refuses such a release, since only a run of `release-please.yml` on `main` at that commit signs its archive. Job `pins` runs the `aurtomator.sh` of your repository, so the workflows of such a commit cannot leave the check out, as they could leave out the step of their own job `image`. The ruleset of `main` asks for a pull request whose checks pass and for no approving review, so holders of the key can also merge a pull request of their own, and the next release carries it. The compare view in [What aurtomator does not protect against](#what-aurtomator-does-not-protect-against) shows such a change before you merge the pull request of Dependabot.

`aurtomator-X.Y.Z.tar.gz.intoto.jsonl` holds the SLSA provenance of the archive as an in-toto bundle: the DSSE envelope of the same attestation, on one line.

`aurtomator.sh` and job `image` accept only immutable releases. The release workflow attaches the archive and its attestation files to a draft and publishes it last, and GitHub then locks the tag and the files of the release and adds a release attestation of the tag, the commit and the files. The release page shows it as **Release attestation**, and the GitHub CLI checks it, for the release and for a downloaded file:

```sh
gh release verify vX.Y.Z -R staticwire/aurtomator
gh release verify-asset vX.Y.Z aurtomator-X.Y.Z.tar.gz -R staticwire/aurtomator
```

Job `sign` builds the archive with `git archive --format=tar.gz` at the release commit. Its gzip bytes depend on the git and the zlib of the machine that compresses it, so the same command on your machine gives another `.tar.gz`. The tar inside is the same, and in a clone of aurtomator both commands below print one digest:

```sh
gunzip -c aurtomator-X.Y.Z.tar.gz | sha256sum
git archive --format=tar --prefix=aurtomator-X.Y.Z/ vX.Y.Z | sha256sum
```
