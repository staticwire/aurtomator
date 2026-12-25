---
title: Supported packages
---

## Supported

### Simple binary packages (-bin)

Packages that download a prebuilt binary whose URL holds `${pkgver}` and whose format stays the same between versions:

```bash
source=("https://github.com/user/app/releases/download/v${pkgver}/app-${pkgver}-linux-x86_64.tar.gz")
```

Only `pkgver` changes, and `updpkgsums` downloads the new binary and writes its checksum.

### Packages with arch-specific sources

Packages with one source URL per architecture:

```bash
source_x86_64=("https://example.com/app-${pkgver}-x86_64.tar.gz")
source_aarch64=("https://example.com/app-${pkgver}-aarch64.tar.gz")
```

The source check covers every `source_<arch>` array. `updpkgsums` writes all checksum arrays in one block at the place of the first one, so `sha256sums_<arch>` arrays beside their `source_<arch>` move into that block at the first update. Packages with `SKIP` in every checksum get no `updpkgsums`: their arrays stay where they stand, the arrays of arches that go out are dropped, and arches that come back take those of the AUR commit that last built them. Releases without the archive of one arch go out without that arch after 24 hours, see [Versions without some arches](/features/missing-arches/).

### VCS packages (-git) with the git-latest strategy

Packages that follow the latest commit of their upstream, with `strategy: git-latest`, see [git-latest](/strategies/#git-latest). aurtomator writes `r<count>.<hash>` to `pkgver=`, keeps the `SKIP` checksums and pushes, by default 7 days after the last push, see [Cooldown](/features/cooldown/). Sources pinned to `#branch=` need `upstream.branch` with the same branch.

`pkgver()` functions in the PKGBUILD have to produce the same form. Those that follow the `git describe` recipe of the Arch package guidelines, such as `1.4.0.r47.g0bbf5ad`, need `upstream.describe`. Those that count commits in another way, as hyprland-git does with `git rev-list --count --cherry-pick`, give a count the strategy does not reproduce. Users who build the package later get a newer value when upstream has moved on, as with every `-git` package on the AUR.

### Packages with VCS checksums (SKIP)

Packages with `SKIP` in a checksum array, with or without an arch suffix:

```bash
sha256sums=('SKIP')
b2sums_aarch64=('SKIP')
```

`SKIP` at any position makes aurtomator skip `updpkgsums`, which would replace the `SKIP` of a download with a real hash and clone every VCS source, when no remote source has a real checksum; PKGBUILDs with both follow [Mixed SKIP and real checksums](#mixed-skip-and-real-checksums-blocked). The `SKIP` of a VCS source counts, and the `SKIP` of a signature does not, see [Sources with a signature](#sources-with-a-signature). Source URLs are checked either way, see [Source URL returns HTML](#source-url-returns-html-blocked).

### Sources with a signature

Packages that download a file and its detached signature, as `lib32-gettext` does:

```bash
source=("https://example.com/app-${pkgver}.tar.gz"{,.sig})
sha256sums=('abc123def456...'
            'SKIP')
```

makepkg gives `SKIP` to every source whose file name ends in `.sig`, `.sign` or `.asc`, and for sources with a name before `::` it reads that name. When every `SKIP` of the PKGBUILD belongs to such sources, the other sources get new checksums as in packages without `SKIP`.

PKGBUILDs with `validpgpkeys` get their signatures checked as makepkg checks them: each signature must come from a key of `validpgpkeys`, by its primary fingerprint, and a bad signature, a revoked key or a key outside the list stops the update. The check covers the sources of every arch of `arch=()` and git sources with `?signed`, as `git+https://example.com/app.git#tag=v1.2.3?signed`. The check runs in prepare and in `./aurtomator.sh update-pkg`, and verify checks the checksums and the names of tags. PKGBUILDs without `validpgpkeys` get no check of their signatures, because makepkg then needs a key that the keyring trusts.

Git sources at `#tag=` stop the update when their tag object names another tag, which makepkg takes for a forged tag. This rule covers every such source, with `?signed` or without it, beside a real checksum or `SKIP`, and it holds in prepare, in verify and in `./aurtomator.sh update-pkg`. Lightweight tags have no tag object and pass. aurtomator fetches the tags of `SKIP` sources over `https` alone, so a `SKIP` source at `#tag=` over another protocol stops the update too.

The keys come from `keys/pgp/<fingerprint>.asc` of the AUR repository, the file that `export-pkgbuild-keys` of devtools writes and the [PKGBUILD page of the Arch Wiki](https://wiki.archlinux.org/title/PKGBUILD#validpgpkeys) suggests, and from keyserver.ubuntu.com, keys.openpgp.org, openpgp.circl.lu and pgpkeys.eu, asked in this order until one holds the key. Each copy counts with the self-signatures of that key alone, copies that hold any other key count as none, and the copies merge, so a new subkey or a revocation on a keyserver reaches the check. Keyservers get 15 seconds and 1 MiB for an answer, and those that time out or fail get no more requests in the update of that package.

Fingerprints in `validpgpkeys` have 40 or 64 hex digits in upper case. Keys of 64 digits are v5 keys of GnuPG and v6 keys of RFC 9580. The keyservers serve no such keys, so these keys come from `keys/pgp/<fingerprint>.asc` alone. The gpg of the run decides which keys it reads: gpg 2.4.9 reads v5 keys and refuses v6 keys. Each key file from which gpg reads no key of its name alone gets the warning `gpg <version> reads no key <fingerprint> alone from keys/pgp/<fingerprint>.asc of the AUR repository`, and when a signature needs that key, the update stops with the same words. `gpg --fingerprint` prints a v5 fingerprint cut to 50 digits in groups of five, and this command prints every digit of the fingerprint of a key:

```bash
gpg --with-colons --list-keys <key> | awk -F: '$1 == "fpr" { print $10; exit }'
```

When the keyservers add to the AUR copy, or the repository has no copy, the push of the update commits the key as `keys/pgp/<fingerprint>.asc`, merged with the AUR copy, so the file keeps every subkey and revocation it holds. Keys that no source holds stop nothing until a signature needs them, and then the update stops with `No source holds the key <fingerprint> of validpgpkeys: add keys/pgp/<fingerprint>.asc to the AUR repository of <package>`.

Packages with `validpgpkeys` for which aurtomator skips `updpkgsums`, see [Packages with VCS checksums](#packages-with-vcs-checksums-skip), get their signed git tags checked through a fetch of the tag without file contents, over HTTPS alone. In these packages other `?signed` sources, at a commit, a branch or the default branch, stop the update, and so do signature files: `updpkgsums` gives their sources real checksums, and the PKGBUILD pushed with them gets the check above.

`use-keyboxd` in `/etc/gnupg/common.conf` is not supported: the update then stops with `gpg cannot use its keyring, see its error above`. In `~/.gnupg/common.conf` the option does not reach this check, which uses keyrings of its own.

### Other tag formats, dashes and fixed text

`tag_version_regex` reads the version from tags such as `0.1.8-stable`, `release-v2.3.0` or `app/v1.5.0`, see [github-release](/strategies/#github-release). `pkgver_dash` stands for the dash of versions such as `1.9.0-1`, and `pkgver_format` for fixed text around the upstream version, such as `4.4215` for build `4215`, see [Package YAML](/package-yaml/). The PKGBUILD turns the form back where source URLs need it, as `${pkgver//_/-}` or `${pkgver#4.}` do.

### Release asset names with more than the version (asset_regex)

`savonet/liquidsoap` publishes `liquidsoap_2.4.6-debian-forky-ocaml5.4.0-3_amd64.deb`, whose Debian revision `3` grows when upstream rebuilds a published release in place. `pkgver` bumps cannot build that name, and rebuilds keep the version. With `upstream.asset_regex` and `upstream.asset_var`, the check reads the value from the asset name, and new values of the same version go out as a rebuild, see [Values from release asset names](/features/asset-values/).

### Nightly and prerelease packages

`github-nightly` follows nightly builds in 4 patterns: a fixed tag, dated tags, a separate nightly repository and a channel, see [github-nightly](/strategies/#github-nightly). Releases that keep their tag and their date while their assets are replaced, such as the `nightly` release of `wezterm/wezterm`, are followed by the asset date with `github-asset`, see [pkgver() with the wrong strategy](#pkgver-with-the-wrong-strategy-blocked).

Fixed tags keep their download URL, so PKGBUILDs can save the download under a name with the date, as `neovim-nightly-bin` does with `_date="$(date -u +%Y%m%d)"` and `"$_pkgname-$_date.tar.gz::<url>"`. The checksum of that source must be `SKIP`, and only the digits of the name may change between updates.

### Split packages

Packages with `pkgbase`, a `pkgname` array and a `package_*()` function for each package, as liblinear:

```bash
pkgbase=liblinear
pkgname=(liblinear python-liblinear)
pkgver=2.50
source=("https://www.csie.ntu.edu.tw/~cjlin/$pkgbase/$pkgbase-$pkgver.tar.gz")
```

`pkgver`, `pkgrel`, sources and checksums belong to `pkgbase`, so the update is that of a single package, and `name` in the package YAML is the `pkgbase`. Lines of one package in `.SRCINFO` follow the rule of every line: `depends = foo=1.2.3` from `depends=("foo=$pkgver")` takes the new version. New or dropped packages in the `pkgname` array go unnoticed, and so do new dependencies outside Python and Ruby, see [Packages with changing dependencies](#packages-with-changing-dependencies).

## Not supported (blocked or detected)

aurtomator detects these cases and blocks the update or warns.

### pkgver() with the wrong strategy (BLOCKED)

PKGBUILDs with a `pkgver()` function and a strategy other than `git-latest` or `github-nightly`, such as `github-release`.

**Detection:** release and tag strategies report release versions, which do not match what `pkgver()` computes at build time. `pkgver()` functions that only print `pkgver` pass: `cd` lines to a word of text, `$name` and `${name}`, such as `cd "$srcdir/${_pkgname}"`, and one `printf` or `echo` of `$pkgver`, `${pkgver}`, or `pkgver` with its dash replaced, as streamrip has `cd streamrip` and `printf "${pkgver//-/.}"`.

**Correct approach:** packages built from a git checkout use `git-latest`. Binaries from a release tag that never moves drop `pkgver()`, set `pkgver` to a date and use `github-asset`, which reads the date of the newest listed asset. The URLs name the tag as text:

```bash
pkgver=20261023
source=("wezterm-nightly.Ubuntu24.04.tar.xz::https://github.com/wezterm/wezterm/releases/download/nightly/wezterm-nightly.Ubuntu24.04.tar.xz")
sha256sums=('SKIP')
```

```yaml
name: wezterm-nightly-bin
strategy: github-asset
upstream:
  project: wezterm/wezterm
  tag: nightly
  assets:
    - wezterm-nightly.Ubuntu24.04.tar.xz
```

Versions that a project publishes as a text asset are read with [webpage-scrape](/strategies/#webpage-scrape).

### Packages without sources (BLOCKED)

PKGBUILDs without entries in `source` and `source_<arch>`, such as those of metapackages. Their changes are mostly edits of `depends`, which aurtomator does not make.

**Detection:** the audit reads the `source` array of every arch and blocks the update when all of them are empty.

**Correct approach:** update the package by hand and delete its YAML, so no run checks it.

### Mixed SKIP and real checksums (BLOCKED)

PKGBUILDs with `SKIP` and a real hash for a remote source, in any order and in any checksum array:

```bash
source=("git+https://example.com/app.git#commit=1a2b3c4d5e6f708192a3b4c5d6e7f8091a2b3c4d" "https://example.com/data.tar.gz")
sha256sums=('SKIP'
            'abc123def456...')
```

`SKIP` entries that makepkg writes itself do not count, since `updpkgsums` keeps them: those of signatures, of svn sources, and of git, hg or bzr sources without the pin makepkg hashes, `#commit=` or `#tag=` for git, `#tag=` or `#revision=` for hg and `#revision=` for bzr. makepkg hashes fossil sources as downloads, so their `SKIP` counts.

**Detection:** the audit pairs every checksum, with and without an arch suffix, with its source. Real hashes for a URL with `://` beside any other `SKIP` block the update, since `updpkgsums` would turn that `SKIP` into a hash and the prepared file check refuses `SKIP` entries that change. Real hashes for local files of the AUR repository pass.

**Correct approach:** run `updpkgsums` once and push the hashes it writes, as for sources pinned to a tag or a commit. Downloads whose file changes under the same URL keep their `SKIP` and need a manual update.

### Sources that do not follow pkgver (BLOCKED)

PKGBUILDs whose sources take the version from another variable, as `_pkgver=2025-04-03` with `pkgver="${_pkgver//-/.}"`; download URLs without the version whose file has not changed; or VCS sources pinned to a commit the version does not set, as `git+https://example.org/player.git#commit=$_commit`. `sed` sets only `pkgver`, so the new version would hold the old files.

**Detection:** lines outside `pkgver=`, `pkgrel=`, the asset line, the checksums and the comments that hold the old version in a form of step 5 of publish in [Prepare and publish](/internals/update-process/#prepare-and-publish) stop the update with `holds the old version in a line the update keeps`, as `_libver=1.2.3` does at version `1.2.3`. The `.SRCINFO` check refuses new `pkgver` values when no source URL and no checksum changed while some download has a real checksum or some VCS source is pinned. It checks each architecture, and the common sources count for all of them until the sources of one architecture change: from then on, architectures with downloads of their own need a change in those, since their build takes its files from them. Downloads saved under the new version from the URL and the checksum of the old one are refused even when another source changes. VCS pins that stay pass beside other sources that change. Updates at the `pkgver` of the AUR `.SRCINFO`, such as rebuilds, new asset values and arches put back, and the [check of the sources](/features/moved-sources/) of `current` stop when `pkgver=` expands a variable or runs a command, since the update keeps the AUR `pkgrel` only beside a literal `pkgver`.

**Correct approach:** make `pkgver` the literal and derive the other variable from it:

```bash
pkgver=2025.04.03
_pkgver=${pkgver//./-}
source=("${pkgname}-${_pkgver}.tar.gz::${url}/archive/refs/tags/${_pkgver}.tar.gz")
```

`pkgver_dash: .` turns the dashes of tags such as `2026-09-10` into dots, as for the date tags of `vinceliuice/WhiteSur-gtk-theme`:

```yaml
name: whitesur-gtk-theme
strategy: github-tag
upstream:
  project: vinceliuice/WhiteSur-gtk-theme
  tag_version_regex: '^([0-9]{4}-[0-9]{2}-[0-9]{2})$'
pkgver_dash: .
```

Derived variables pass when their text is one of the version forms in step 5 of publish in [Prepare and publish](/internals/update-process/#prepare-and-publish). Sources that need data the version does not hold, such as commit hashes or build numbers, need a manual update.

### Lines the check cannot read from the PKGBUILD (BLOCKED)

Lines of `.SRCINFO` other than `pkgver`, `pkgrel`, `source` and the checksums that hold the version, where the PKGBUILD writes the value with an escaped character, `{a,b}` or `$'...'` with an escape in the version, takes it from a variable that does not follow `pkgver`, or derives it from `pkgver` and also writes its text elsewhere outside a comment line. Comments after code count as text.

**Detection:** verify and publish never run the PKGBUILD, so the check reads its text. Lines whose value that text holds must stay as they are, and other lines must take the new version. In these forms the text leads the check to expect another line than makepkg writes, and correct updates stop. Where a line of the PKGBUILD holds the whole old version, as `_x=2.0` or `GPL-{2.0,3.0}` at version `2.0`, the message is `holds the old version in a line the update keeps` and names that line, see [Sources that do not follow pkgver](#sources-that-do-not-follow-pkgver-blocked). Otherwise the message names the line of `.SRCINFO` and the expected one.

**Correct approach:** write values that stay as plain text, and derive values that follow the version from `pkgver`:

```bash
license=('Apache-2.0')
provides=("demo=${pkgver}")
```

### Parts of the version the check does not derive (BLOCKED)

PKGBUILDs that derive from `pkgver` a part that none of the version forms in step 5 of publish in [Prepare and publish](/internals/update-process/#prepare-and-publish) covers:

- the first number, as `${pkgver%%.*}` in the soname of `provides=("libdemo.so=${pkgver%%.*}-64")`, `${pkgver%.*}` of `47.2` and `${pkgver%.*.*}` of `5.27.11`
- the last number, `${pkgver##*.}`
- the version without its dots, `${pkgver//./}` or `${pkgver/./}`, and with dashes in place of dots, `${pkgver//./-}`, without `pkgver_dash`
- substrings, as `${pkgver:0:2}`
- the part before a word, as `${pkgver%%dev*}` of `0.1.0dev20261220+ce29402fe272`

Updates that keep the derived part pass, as `1.9 → 1.10` does for the soname, and the update that changes it stops, as `1.9 → 2.0` does.

**Detection:** verify compares each line of the prepared `.SRCINFO` with the AUR line, where the old version in the covered forms takes the new one. The derived part keeps its old value there, so the update stops with `does not follow the version as the 'PKGBUILD' does` or `is not the AUR source with the new version`, names the AUR line as the expected one and links this section. Per-arch sources with such a part make the check of missing arches look for the archive at the URL with the old part. When only arches other than `x86_64` have the part, the package waits as `pending` for 24 hours before the update stops the same way. When `x86_64` or every arch has it, or the URL holds the version in no other form, the update stops in the first run. The requires rules of `python.pyproject` build the URL of the new version the same way and fail the check. The audit warns about these PKGBUILDs at every version, in a dry run too, and the update goes on. It sets `pkgver` in a copy of the PKGBUILD to the AUR version with every digit changed, as `2.8` for `1.9`, and names the line of that copy where verify would stop.

**Correct approach:** derive only the covered forms, as `${pkgver//./_}` for underscores and `${pkgver##*+}` for the commit hash after the last `+`, and take dashes through `pkgver_dash`. Parts that change at some updates alone, as the first number of a soname, can stay: an alert holds those updates, and the maintainer publishes them by hand and sets `current`, see [Update alerts](/features/update-alerts/):

```yaml
alerts:
  - when: major
    hold: true
    note: The soname follows the first number, publish this version by hand
```

Parts that change at every update, as the version without its dots, need a manual update each time.

Dashes in place of some of the `pkgver_dash` characters, as `${pkgver/.rc/-rc}` with `pkgver_dash: .`, and any dash with `pkgver_dash: ''` pass verify, which reads every dash form of the version. The check of missing arches and the requires rules of `python.pyproject` build URLs from the `pkgver` and, with `pkgver_dash: _` or `.`, from the `pkgver` with each of these characters as a dash, as `${pkgver//./-}`. With another form in a source URL, the update leaves no arch out and the arches of `arch_out` stay out, and `python.pyproject` fails the check with `the check does not derive the form of <version> in <url>`. For versions such as `1.1.0-rc1`, the form that every check reads is `pkgver_dash: _` with `${pkgver//_/-}` in the sources: vercmp orders `1.1.0_rc1` and `1.1.0.rc1` as equal, so the change needs no `epoch`. Packages with `pkgver_dash: ''` set `python.pypi` or `python: none`.

### Checksum arrays in other forms (BLOCKED)

The update takes checksum arrays in one form: `<type>sums=(...)` or `<type>sums_<arch>=(...)` at the start of a line, among the assignments above the first line of the PKGBUILD that holds more than assignments and comments, such as a command, a function or a condition. The values are hashes and `SKIP`, bare or in quotes, on one line or on several, with comments, empty lines and a backslash at the end of a line between them. Comments between them must not end in `)`, since `updpkgsums` ends the array at the first line that does. After the `)`, the line ends or holds a blank and a comment that the AUR copy has too. Every other line with the name of a checksum array in it stops the update, comments too: bash runs a line that starts with `#` when the line before ends in a backslash or leaves a quote open, and the text alone does not show which lines bash runs. Comments outside the arrays can say `checksums`, which names no array. Assignments above the arrays may hold `$(...)` of a plain command, one without quotes, `$`, pipes, redirections, `#` or shell keywords such as `case`, as `_date="$(date -u +%Y%m%d)"` does. Assignments with another `${...}`, a quote or a leading `!` inside `${...}`, or with `$((...))`, count as more than an assignment, so write `${pkgname%-bin}` in place of `${pkgname%"-bin"}`, and move the others below the arrays.

**Detection:** verify and publish read the PKGBUILD as text, and only the assignments at its top show what bash assigns without running it. Updates of such a PKGBUILD stop in prepare, verify or publish with a message that links this section and names the lines, and the issue of the failed update quotes it.

**Correct approach:** keep the checksum arrays among the assignments above the first function, in this form:

```bash
source=("https://example.com/demo-${pkgver}.tar.gz"
        "demo.service")
source_x86_64=("https://example.com/demo-${pkgver}-x86_64.tar.gz")
sha256sums=('...'
            '...')
sha256sums_x86_64=('...')

package() {
```

### Lines the update cannot rewrite (BLOCKED)

Lines of `pkgver=`, `pkgrel=`, `arch=` and of the variable of `upstream.asset_var` below the first line of the PKGBUILD that holds more than assignments and comments, or inside a quote or an array, and `pkgver=` and `pkgrel=` lines with more than one word and a comment, such as a second assignment, a quote left open or `$(...)`. Repeated `pkgver=` or `pkgrel=` lines and indented ones among the leading assignments stop the update too, since bash reads their value and the update does not. The word may expand variables, as `pkgver="${_pkgver//-/.}"` does. [Checksum arrays in other forms](#checksum-arrays-in-other-forms-blocked) names the assignments that count as more.

**Detection:** the update writes these lines whole. Text after the value goes, and a quote that the line opens would close nowhere, so text of the AUR copy could turn into code. Updates of such a PKGBUILD stop in prepare and verify with a message that names the lines. Comments after the value go at each update, since they describe the old value.

**Correct approach:** one assignment on each of these lines, among the assignments above the first function:

```bash
pkgver=1.2.3
pkgrel=1
arch=('x86_64' 'aarch64')
```

### Source URL returns HTML (BLOCKED)

Upstream moves or renames a release, and the old URL redirects to an HTML error or download page.

**Detection:** `HEAD` requests to every `http` and `https` URL of `source` and `source_<arch>`, whatever its checksum, with up to 5 redirects, and a `GET` of the first byte after a `HEAD` answer of 403 or 405. When the `GET` of the first byte answers 416, as empty files do, a `GET` without a range follows. Statuses of 400 or more, no status, and `Content-Type: text/html` block the update. The check reads the PKGBUILD with `CARCH` set, so URLs built from `$CARCH` are the ones makepkg downloads. It skips VCS sources and local files. Without it, `updpkgsums` would hash the HTML page, and the package would fail to install with matching checksums.

### Checksums verify cannot compute (BLOCKED)

Real checksums for downloads over a protocol other than `https`, such as `http` or `ftp`, for git sources over a protocol other than `https` or at a `#commit=` with a shortened id, for `hg` or `bzr` sources at a pin makepkg hashes, or for `fossil` sources.

**Detection:** verify computes every checksum other than `SKIP` again from its source, and downloads and clones over `https` only, so any other checksum stops the update. See step 5 of verify in [Prepare and publish](/internals/update-process/#prepare-and-publish).

**Correct approach:** use the `https` URL where the host serves one, and write the full commit id in `#commit=`. Packages that need one of the other sources need a manual update.

### Sources past the download limits of verify (BLOCKED)

Sources over 2 GiB, or sources of one package over 4 GiB together, the sources of every arch counted.

**Detection:** verify downloads every source with a checksum other than `SKIP` again and stops past either limit with `The download of <url> passes the limit of 2 GiB of one source` or `The downloads of the package pass the budget of 4 GiB at <url>`. Git sources name the same limits in messages that start with `The fetch of tag=<tag> of <url>` or `The files of tag=<tag> of <url>`, or with `commit=` for a pinned commit. Both limits are fixed, and no key or variable raises them, so every update of such a package fails.

**Correct approach:** update the package by hand and delete its YAML, so no run checks it.

### Packages with patches (WARNING)

Packages with `.patch` or `.diff` files in `source=()`. The audit warns: patches often survive a minor bump and can break on a major one.

### Packages with an epoch (WARNING)

PKGBUILDs with `epoch` other than 0. The audit warns. Updates keep `epoch`, and `current` holds the version without it. pacman compares the epoch first, so downgrades that `allow_downgrade: true` publishes do not install over the newer version until the maintainer raises `epoch`.

## Not supported (not detected)

aurtomator cannot detect these cases, apart from the dependencies of Python and Ruby packages, and the maintainer watches for them. When the version that needs a hand edit is known in advance, such as new JDK majors that need a newer boot JDK in `makedepends`, alerts hold the update at that version or report it, see [Update alerts](/features/update-alerts/).

### Packages needing a pkgrel bump

PKGBUILD changes at the same `pkgver`, such as dependency fixes, build flags or new patches, need a higher `pkgrel`. aurtomator sets `pkgrel=1` for new versions and raises `pkgrel` alone in two cases: for new values from release asset names, see [Values from release asset names](/features/asset-values/), and for sources that upstream changed under the same version, see [Moved sources](/features/moved-sources/).

### Packages with changing source URLs

aurtomator does not change `source=()`, so new URL schemes upstream, such as a move from GitHub to GitLab, `.tar.gz` to `.tar.zst`, a renamed binary or `v1/` to `v2/` in the path, fail the source check or `updpkgsums`, and nothing is pushed. Packages whose remote sources are all `SKIP` download none of them: changed URLs that answer 404 or HTML stop the update, and those that serve another file are pushed unnoticed.

### Packages with changing dependencies

aurtomator does not change `depends`, `makedepends` or `optdepends`. For packages with Python or Ruby in `depends`, the `requires` rules report the requirements that a new version adds or drops, the requirements that `depends` does not meet and the imports whose package is not in `depends`, see [Update alerts](/features/update-alerts/#the-requires-rules). Changes to other dependencies go unnoticed, and new versions that need a library the PKGBUILD does not list fail at run time for their users.

### Packages requiring epoch

When upstream changes its version scheme, as from CalVer to SemVer, the new version can sort lower than the old one and needs `epoch`. aurtomator cannot tell such versions from downgrades: it skips the version unless the package YAML sets `allow_downgrade: true`, see [Downgrades and version jumps](/features/downgrades/), and never sets `epoch`, which cannot be undone.

### Packages with version-dependent install scripts

aurtomator does not touch `.install` files. Versions that need migration steps in `post_upgrade()` need them by hand.

## Rules for safe automation

1. Automate only packages you maintain, since a failure needs your hand.
2. Automate only packages where `pkgver` is the one thing that changes, never those whose upstream often changes dependencies, source URLs or the build system.
3. Watch the issues of your repository: packages that start failing get one, and so do failed runs.
4. Build and install each new package by hand once before you add it.
5. Automate packages with patches only when the patches apply across versions.
6. Build your packages with `makepkg -si` after some of their automated pushes.
