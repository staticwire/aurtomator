---
title: Local testing
---

## Prerequisites

```bash
sudo pacman -S --needed git curl go-yq pacman-contrib namcap
# For tests and linting:
sudo pacman -S --needed bats jq openssh parallel shellcheck shfmt actionlint zizmor python ruby
```

The commands of the next four sections and of [Draft a package](/add-a-package/#draft-a-package) run in your repository through `aurtomator.sh`, at the commit the calling workflows pin, so local runs use the strategies and checks of CI, see [The aurtomator.sh script](/setup/#the-aurtomatorsh-script).

Scripts take packages, `.status/`, `.aurtomator.conf` and `README.md` from the working directory, or from `AURTOMATOR_DATA_DIR`, which `./aurtomator.sh` sets to your repository. `AURTOMATOR_RUNNER`, which `./aurtomator.sh` sets to its own path, starts the commands that `setup.sh` and `draft.sh` print, as in `./aurtomator.sh setup verify`.

## Check a single package

```bash
./aurtomator.sh check-update my-package
```

The log goes to stderr, and a new version to stdout:

```text
ℹ️  Checking my-package (strategy: github-release, current: 1.0.0)
✨  my-package: update available 1.0.0 → 2.0.0
2.0.0
```

Up-to-date packages leave stdout empty:

```text
ℹ️  Checking my-package (strategy: github-release, current: 2.0.0)
✅  my-package is up to date (2.0.0)
```

## Dry-run an update

```bash
./aurtomator.sh update-pkg my-package 2.0.0 --dry-run
```

It clones the AUR repository over HTTPS, runs the steps of [Step-by-step](/internals/update-process/#step-by-step) up to the `PKGBUILD` and `.SRCINFO` check, prints the PKGBUILD diff and pushes nothing. These steps run AUR PKGBUILD on your machine, with your SSH key in reach of its code, so read the PKGBUILD first when others can push to the package.

## Push an update

```bash
./aurtomator.sh update-pkg my-package 2.0.0
```

It runs the whole update and pushes to the AUR over SSH with the key that `setup` saved in `.aurtomator.conf`. `GIT_SSH_COMMAND` of your environment takes the place of that key.

## Check all packages

```bash
./aurtomator.sh check-all                      # check only
./aurtomator.sh check-all --update             # check and push updates
./aurtomator.sh check-all --update --dry-run   # check and dry-run updates
```

The last line counts the packages:

```text
ℹ️  Checked: 4, Updated: 2, Errors: 0
```

## Running BATS tests

Tests and linters check aurtomator itself and run in the root of an aurtomator clone:

```bash
bats --jobs "$(nproc)" tests/ --recursive --timing
bats tests/scripts.bats

# Coverage report in coverage/, as CI makes it
bashcov -- tests/helpers/bashcov-bats.sh tests/ --recursive
```

`--jobs` needs `parallel` and runs the tests side by side: the suite of about 2500 tests takes 4 min 24 s with 16 jobs on 12 CPU threads.

`bashcov` and `ruby-simplecov-cobertura` come from the AUR. With `ruby-simplecov-cobertura` and `python-coverage` installed, the report also covers `scripts/lib/rb_requires.rb` and `scripts/lib/py_imports.py`.

`tests/helpers/setup.sh` gives every test a temporary directory with links to the scripts and strategies, with `tests/helpers/mock-curl.sh` as the first `curl` in `PATH` and `tests/helpers/mock-aur-git.sh` as `git` after it. That `git` answers clones of `https://aur.archlinux.org/` URLs with an empty repository in the test directory, as the AUR answers for a package it lacks, and runs the real `git` for every other command. Tests that need `git`, `ssh` or `gh` to answer otherwise write their own mocks into `$MOCK_DIR`, the first directory in `PATH`. `setup.sh` also exports `GIT_ALLOW_PROTOCOL=file`, so `git` refuses every remote but a local path. Only the listing of tags, the fetch of a git source and the bare clone of `git-latest` set the variable themselves, and the tests answer all three with mocks. The suite sends no request to the network and never touches a real AUR repository.

## Linting locally

```bash
shellcheck -x -S warning scripts/*.sh scripts/lib/*.sh strategies/*.sh tests/helpers/*.sh tests/helpers/cov-shims/*
shfmt -d -i 2 -ci scripts/*.sh scripts/lib/*.sh strategies/*.sh tests/*.bats tests/helpers/*.sh tests/helpers/cov-shims/*
python3 -m py_compile scripts/lib/*.py
ruby -wc scripts/lib/*.rb
actionlint
zizmor --persona pedantic .
```

`shfmt -w` in place of `-d` fixes formatting. Without a token in `GH_TOKEN`, `GITHUB_TOKEN` or `ZIZMOR_GITHUB_TOKEN`, zizmor skips the online audits that the zizmor job runs. CI also checks the `run:` blocks of `.github/actions/*/action.yml` and `aurtomator.sh`, see [Lint job](/develop/ci/#lint-job).
