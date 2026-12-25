---
title: Moved sources
---

Upstreams can point a tag at another commit, or upload another release asset under the same name, once the AUR has the package of that version. The checksums of the AUR then differ from the sources, and makepkg refuses to build the package. aurtomator watches the sources of `current` for the `github-release` and `github-tag` packages, confirms a move with a download, and opens an issue. The maintainer accepts the new sources with one key in the package YAML, and the next run publishes them with the next `pkgrel`. `github-asset` packages and `github-nightly` packages on a fixed tag follow assets that upstream replaces, and a replaced asset rebuilds them without an issue, see [Assets of fixed tags](#assets-of-fixed-tags).

## What a run compares

`current_source` in the package YAML holds the sources of `current` that the AUR has: `commit`, the commit of the tag of `current`, and `assets`, a sha256 over the names and digests of the assets of its release, for packages whose PKGBUILD downloads one of those assets. Sources count as assets when they are GitHub release downloads whose file name, decoded and in any letter case, is the name of an asset of that release, under `www.github.com`, `releases/latest/download/` and the old names of a renamed project as well. Runs write it with each push and with each check that confirms the sources, and nobody edits it by hand.

```yaml
current: 0.16.0
current_source:
  commit: 03009a88dd1a8dc55604bc82506e16f8032d01a8
```

Each check of a package at the latest version reads the commit of the tag of `current` and the digests of its release assets. `github-release` packages get them with the GraphQL answers that the run reads for their versions, see [Strategies](/strategies/), and the rest come from `git ls-remote` and GitHub REST. Releases with more than 100 assets, or with a digest that is not `sha256:` and 64 hex digits, get their assets from REST. Sources equal to `current_source` end the check, and the run closes the issue of the package, if one is open. Other sources make the status `source_check: <version>`: `prepare` takes the files of the AUR, and `verify` downloads their sources and compares them with the checksums of the AUR.

| Checksums of the download | Then |
|---|---|
| equal to those of the AUR | the run writes the new `current_source` and closes the issue of the package, if one is open |
| other than those of the AUR | status `moved: <version>` and the issue `✋ <package>: source moved` |
| download failed | `update_failed` with the error and its issue, and the next run compares again |

Packages whose AUR `PKGBUILD` builds `pkgver` from variables get `update_failed` in place of the comparison, see [Sources that do not follow pkgver](/supported-packages/#sources-that-do-not-follow-pkgver-blocked).

Upstreams add assets to a release, and tags of packages with files on other hosts move without a change to those files, so the digests or the commit change while the files of the AUR stay right. Such cases cost one download and open no issue.

Packages without `current_source` get the same comparison once, at most 20 downloads of them a run, and the others in later runs. Those whose open issue already names the sources that upstream gives download nothing and count toward none of the 20. Pushes of a new version write the `current_source` of that version. When the run could not read the sources of the new version, the push removes `current_source`, and the version gets its first comparison in a later run. Pushes of `./aurtomator.sh update-pkg` read no sources, so they remove `current_source` and `accept_moved` alike.

Runs that cannot read the tag or the release log `<package>: the sources of <version> stay unchecked in this run: <reason>` and leave the status as it is. Tags that upstream deletes give this warning in each run. When the run has read the latest release of the project, as it does for `github-release` packages, and that release gives the version, the check takes its tag and commit and looks at no other tag. In every other case, two tags of the version on one commit, such as `v1.2.3` and `1.2.3`, give the first of them by name with a release, or the first of them when none has one, and two tags on two commits give this warning in each run until `upstream.tag_version_regex` matches one of them.

## The issue

The issue names the source whose checksum differs, the checksum of the AUR and that of the download, the tag and its commit, and for release assets the asset. With a commit in `current_source`, it links the comparison of the two commits on GitHub, with the count of changed files and lines when the new commit descends from the recorded one. GitHub lists 300 files of a comparison at most, so a larger change reads `300 files or more`, without lines. Its last lines are the `accept_moved` lines for the package YAML, with a link that opens the YAML in the GitHub editor of the default branch. For a release with assets the lines name `assets` when the PKGBUILD downloads one of them, when `current_source` holds `assets`, and when the package has no `current_source`. Runs write the body anew when it differs in more than the link of the run, such as for other sources or another commit of the AUR.

While the issue is open, its `accept_moved` lines record the move that a download confirmed, and a line hidden on the page records the commit of the AUR repository that `verify` compared. Checks that find the commit of these lines, and their assets when the lines or `current_source` name assets or the package has no `current_source`, give `moved: <version>` without `prepare` and `verify`, so a move costs one download however long the issue waits. For this, job `check` reads the open issues of label `update-held` once a run, at most 1000 in 10 pages of 100, with `issues: read`, and the commit of the AUR of each package with such an issue, with `git ls-remote`. That read has the 120 seconds of a check. When it runs out of them and the AUR gives no answer to a request of 10 seconds after it, the run asks the AUR for no further commit, and those packages start a comparison with a download. Other sources of upstream, another commit of the AUR, such as checksums pushed by hand, or no such open issue, start a comparison with a download.

## Accepting the new sources

Read what changed upstream, then add the lines of the issue to the package YAML:

```yaml
accept_moved:
  commit: 03009a88dd1a8dc55604bc82506e16f8032d01a8
  aur: 7c1e5d2a9b4f80361d2e9a5c7b3f1e8d6a4c2b09
```

`aur` is the commit of the AUR repository that `verify` compared when it found the move. `accept_moved` counts when each of its other fields and each field of `current_source` equals what upstream gives, so an `accept_moved` without `assets` accepts no change of the assets. For packages without `current_source` it has to name the commit, and the assets of a release that has them. The run then rebuilds `current` from the new sources: `prepare` downloads them and writes their checksums with the `pkgrel` of the AUR plus one, `verify` reads the tag that the check run read and its release again after its downloads and fails the update when upstream moved them once more, and `publish` pushes `<version>-<pkgrel> release from <strategy>`. The run writes `current_source` with the push, removes `accept_moved` and closes the issue. [Cooldown](/features/cooldown/) holds this push as any rebuild. When the AUR holds the checksums of these sources already, as when the commit of the YAML after such a push fails, the rebuild would change `pkgrel` alone: `prepare` hands over the files of the AUR, `verify` checks their checksums against the downloads, and the run writes `current_source`, removes `accept_moved` and closes the issue without a push. Sources behind `SKIP` keep their checksums in a rebuild, so there `aur` tells such a push: an own AUR head other than `aur`, at the `pkgver` of its parent with another `pkgrel` and with the prepared PKGBUILD apart from `pkgrel`, is the rebuild. `prepare` and `verify` treat it as any AUR head, and `publish`, which knows the signing key and the author of the runs, writes `current_source`, removes `accept_moved`, closes the issue without a push and reports the rebuild as the push of its run, with the commits of others under it. Blocks without `aur` give one more rebuild of these sources after such a lost commit.

Rebuilds need an integer `pkgrel` of at most 18 digits. When the AUR has another one, such as `0.16.0-1.1` after a push by hand, the issue holds no `accept_moved` lines and asks for a push by hand with the upstream checksums and such a `pkgrel`. The run that finds these checksums in the AUR closes the issue.

When upstream moves the sources once more, or lines written by hand leave out a field that they need, `accept_moved` does not count, and the run logs `<package>: 'accept_moved' names <field> <value>, and upstream gives <value> for <version>`, with `none` for a field that is left out. Unless the open issue names the sources that upstream gives, the run compares them again, and the issue gets their lines.

## Assets of fixed tags

`github-asset` packages and `github-nightly` packages of pattern A follow one tag, whose assets upstream uploads anew. Their `current_source` holds `assets` alone: a sha256 over the names of the assets and their digests, or the `updated_at` of an asset that GitHub gives without a digest. `github-asset` takes the listed assets, and `github-nightly` every asset of the release. The commit of the tag stays out. Checks of the package at `current` that find other assets rebuild `current` at once: `prepare` downloads the assets and writes their checksums with the `pkgrel` of the AUR plus one, and `publish` pushes `<version>-<pkgrel> release from <strategy>`. When the PKGBUILD then equals that of the AUR apart from `pkgrel`, the run writes `current_source` and pushes nothing. PKGBUILDs whose checksums are `SKIP` always take this way for their `SKIP` sources: the build downloads those as they are. Packages without `current_source` take this path once and count toward the 20 of a run. [Cooldown](/features/cooldown/) holds these pushes as any rebuild.

## Statuses and README

| Moment | Status | README |
|---|---|---|
| sources other than `current_source` | `source_check: 0.16.0` | `🔎 0.16.0 sources checked` |
| checksums other than those of the AUR | `moved: 0.16.0` | `✋ 0.16.0 source moved` |
| sources that the open issue names | `moved: 0.16.0` | `✋ 0.16.0 source moved` |
| push of the accepted sources | `rebuilt: 0.16.0` | `🔨 0.16.0 rebuilt` |
| other assets of a fixed tag | `new_build: 20251202` | `🔨 20251202 rebuild available` |

## Sources the comparison leaves out

- Release assets without a digest from GitHub: `current_source` of such a release holds the commit alone.
- Files on other hosts: the commit of the tag stands for them, so a moved tag starts the download, and a file replaced on the other host goes unseen.
- Release downloads of another GitHub project whose file name is the name of an asset of the upstream release: they count as that asset, because GitHub serves a renamed project under its old names too, and a file replaced in the other project goes unseen.
- Packages of other strategies. PyPI, npm, crates.io and RubyGems refuse a second upload of a version.
