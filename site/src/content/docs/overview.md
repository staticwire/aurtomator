---
title: Overview
---

aurtomator updates AUR packages that you already maintain. It sets `pkgver` and `pkgrel` in AUR PKGBUILD, regenerates checksums and `.SRCINFO`, and pushes the update. It never writes PKGBUILDs of its own.

## How a run works

Each run involves two repositories. Your repository, made from template `staticwire/aurtomator-seed`, holds package YAMLs, the README with the package table, and two calling workflows, `.github/workflows/check-updates.yml` and `.github/workflows/validate.yml`. aurtomator holds scripts, strategies and reusable workflows, which the calling workflows run at the commit they pin, see [Trigger](/internals/workflow/#trigger). Runs push new versions to the AUR and commit package YAMLs, the README, `stats/` and `aurtomator.sh` to your repository.

```mermaid
flowchart TD
    A[your repository: calling workflow, on schedule or by hand] --> A2[aurtomator at the pinned SHA: reusable check-updates.yml]
    A2 --> K[check job: read-only token, no PKGBUILD]
    K --> B[check-all.sh]
    B --> C{for each package}
    C --> D[check-update.sh]
    D --> E[run strategy script]
    E --> F{version changed?}
    F -->|same| G[write up_to_date]
    F -->|new version| G2[write new_version]
    C -->|all done| W{new version, README or statistics changed?}
    W -->|no| I
    W -->|new version| P[prepare job: no secrets, no token]
    W -->|new version, Python or Ruby in depends| RU[rules job: no secrets, no token]
    RU --> RU1[check-all.sh --rules: read the release, write the alert lines]
    RU1 --> Q
    W -->|README or statistics only| Q
    P --> B2[check-all.sh --prepare]
    B2 --> H[update-pkg.sh --prepare for each new_version]
    H --> H1[clone AUR repo over HTTPS]
    H1 --> H2[audit PKGBUILD]
    H2 --> H3[sed pkgver and pkgrel]
    H3 --> H4[validate URLs, updpkgsums, verify sources]
    H4 --> H5[namcap, makepkg --printsrcinfo]
    H5 --> H6[hand over PKGBUILD, .SRCINFO, AUR commit]
    H -->|failure| J[write error to .status/]
    D -->|failure| J
    B2 -->|all done| V[verify job: no keys, as builder]
    V --> V1[check-all.sh --verify]
    V1 --> V2[verify-pkg.sh: read the signatures of the AUR commits, check the sources against their checksums]
    V2 -->|failure| V3[take the update out, write update_failed]
    V2 --> Q[publish job: SSH key, GPG key, write token]
    V3 --> Q
    Q --> R[check-all.sh --publish: statuses and versions of the check job]
    R --> R2[publish-pkg.sh: check the prepared files against the AUR copy]
    R2 --> R3[git commit + push to AUR]
    R3 --> U[update-readme.sh]
    U --> S[record-events.sh, stats-card.sh]
    S --> L[commit to your repository via GitHub API]
    L --> I[status job: issues token, no secrets, every run]
    I --> N[close resolved issues, open new ones]
    N --> O[done]
```

## Design

- One YAML per package, so each added or removed package is one file.
- One script per kind of upstream source. New sources take a new script plus checks of their fields in `scripts/validate-pkg.sh`.
- The PKGBUILD stays yours. aurtomator changes `pkgver`, `pkgrel`, checksums, `.SRCINFO`, the `upstream.asset_var` line, see [Values from release asset names](/features/asset-values/), and the `arch=(...)` line of versions without some arches, see [Versions without some arches](/features/missing-arches/). Updates of PKGBUILDs with `validpgpkeys` also commit the keys as `keys/pgp/<fingerprint>.asc` to the AUR repository, see [Sources with a signature](/supported-packages/#sources-with-a-signature). Build steps, dependencies and install files stay as they are.
- One job of seven pushes and signs. PKGBUILDs are code, and updates run them. `check` runs the strategies with the read-only token, holds the optional `GITLAB_TOKEN_*` secrets, which read GitLab, in one root step alone, runs no PKGBUILD and parses no release archive, only the metadata file of a wheel for `upstream.pin_from`. `rules` runs the requires rules of each package that needs them in a job of its own, without secrets and without a token, since they download its release and parse its files. `prepare` runs the PKGBUILD of each package in a container of its own, without secrets and without a token, parses release metadata for `requires: changed` rules with `hold: true`, and hands over only the files of that package. `verify` reads the signatures of the AUR commits, downloads sources and checks checksums without a key, as an unprivileged user. `publish` holds the SSH key, the GPG key and the write token, runs no PKGBUILD, no strategy and no download, and checks the prepared files before it pushes, see [Prepare and publish](/internals/update-process/#prepare-and-publish). `image` reads the GPG key too, takes its public part out for `verify` and reads nothing of the AUR or of upstreams. `status` can write issues and nothing else, see [Issues](/features/issues/).
- Broken packages do not block the others. Their failure gets a log line and an issue, and per-package time limits stop packages that hang.

## The steps of an update

1. Clone the AUR repository.
2. Audit the PKGBUILD for what aurtomator cannot update, which blocks the update or warns.
3. Set `pkgver`, and the `upstream.asset_var` line for packages that have one.
4. Set `pkgrel` to 1, or to the AUR `pkgrel` plus one for rebuilds with a new asset value or from accepted [moved sources](/features/moved-sources/).
5. Check source URLs: `HEAD` request, HTTP status and `Content-Type`.
6. Run `updpkgsums`.
7. Run `makepkg --verifysource`, which also checks the signatures of PKGBUILDs with `validpgpkeys`.
8. Run `namcap`.
9. Run `makepkg --printsrcinfo`.
10. Check the prepared files against the AUR copy.
11. Commit and push to the AUR.

In the workflow, `prepare` runs steps 1 to 9. `verify` runs step 10, downloads every remote source with a checksum other than `SKIP` again and compares it with that checksum, and checks the tag names of git sources at `#tag=`. `publish` runs step 10 once more, then step 11. Steps 6 and 7 are skipped when checksum arrays hold `SKIP` entries other than those of signatures and no remote source has a real checksum, and aurtomator then checks the tags of git sources alone, see [Packages with VCS checksums](/supported-packages/#packages-with-vcs-checksums-skip) and [Sources with a signature](/supported-packages/#sources-with-a-signature).

aurtomator does not build packages. For Python and Ruby packages the requires rules compare the requirements and the imports of a release with `depends`, see [Update alerts](/features/update-alerts/); dependencies of binaries, which take `ldd` or `readelf` on a built package, stay the maintainer's work.
