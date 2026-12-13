---
title: Updates of aurtomator
---

Runs use aurtomator at the commit that the calling workflows pin, the commit of a release tag, and read its version from `VERSION`. Dependabot opens pull requests in your repository that move the pin to new releases, see [The calling workflows](/setup/#the-calling-workflows). The first run on the new pin also updates `aurtomator.sh`, see [Verified commit](/internals/workflow/#verified-commit). `./aurtomator.sh version` prints the release of `aurtomator.sh` and the release of the pin, see [The aurtomator.sh script](/setup/#the-aurtomatorsh-script).

The other files of the template stay as "Use this template" wrote them: the calling workflows apart from their pins, `.github/dependabot.yml` and `.gitignore`. Changes of these files are commits of [staticwire/aurtomator-seed](https://github.com/staticwire/aurtomator-seed/commits/main), and the pins in the files of such a commit name the aurtomator release that the change goes with. Your repository takes such a change by hand, as when a release reads a new secret that the calling workflow has to pass.

`check-all.sh` logs the version before the first package. Check runs read the latest release of `staticwire/aurtomator` from the GitHub API and compare it with `VERSION`. Newer releases open an issue, and runs close it once the pin reaches that release or a newer one comes out, see [Issues](/features/issues/). Failed requests log warnings, and the run goes on.

`update-readme.sh` writes the version under the package table and links newer releases when they are out:

```text
aurtomator 0.6.0 ([0.7.0 available](https://github.com/staticwire/aurtomator/releases/tag/v0.7.0))
```

## Release numbers

Releases follow semantic versioning, and the commit types after the last release set the number: `feat` raises the minor number, and `fix` and the other types the patch number. Below 1.0.0, breaking changes, such as a renamed YAML key or a changed behavior, raise the minor number as well, and their commits carry `!` after the type, as in `feat(workflow)!: run as a reusable workflow`. The release notes group the commits by type, name the author of each pull request, and list breaking changes in a section `⚠ BREAKING CHANGES` of their own. Pins move only through the pull requests of Dependabot, once a week, or through `./aurtomator.sh pin`, so no release reaches your runs before you merge or commit its pin.

## Withdrawn releases

aurtomator withdraws a release by deleting it on GitHub. Job `pins` of both calling workflows asks GitHub for the release of each pin, so every run pinned to a withdrawn release stops there with `No published release vX.Y.Z of staticwire/aurtomator; pins name the commit of a published release`, and job `notify` opens `❌ Check AUR Package Updates failed`. `./aurtomator.sh pin vX.Y.Z` moves the pins of both calling workflows to another published release, and the commit of the two files ends the failures. Dependabot opens the pull request that moves them once a newer release is out.
