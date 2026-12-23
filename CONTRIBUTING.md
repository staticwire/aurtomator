# Contributing to aurtomator

aurtomator holds scripts, strategies and reusable workflows. User repositories, made from template [staticwire/aurtomator-seed](https://github.com/staticwire/aurtomator-seed), hold package YAMLs and call aurtomator workflows at a pinned SHA, see [The calling workflows](https://aurtomator.dev/setup/#the-calling-workflows). Fixes and new strategies therefore come here by pull request.

## Before opening a PR

For anything beyond a typo or a one-line fix, open an issue or a draft PR first to agree on the direction. General-purpose build bots, hosted build services and multi-user orchestration systems are out of scope, and the Alternatives section of `README.md` lists tools for them.

## Development setup

```sh
sudo pacman -S --needed git bash shellcheck shfmt actionlint zizmor bats go-yq jq openssh parallel python ruby
git clone https://github.com/staticwire/aurtomator.git
cd aurtomator
bats --jobs "$(nproc)" tests/ --recursive
```

The suite holds about 3000 tests, and `--jobs`, which needs `parallel`, runs them side by side.

`namcap` is optional: two tests skip without it, unless `CI` is set. Eight tests of locales skip without their locale, unless `CI` is set: seven need `en_US.UTF-8` and one the source of `tr_TR` in `/usr/share/i18n/locales/`. Eight tests of `tests/coverage.bats` skip without the coverage tools, unless `CI` is set: seven need `bashcov`, one of them also `ruby-simplecov-cobertura`, both from the AUR, and two need `python-coverage`.

## Conventions

- Bash 5+ with `set -euo pipefail` at the top of every script.
- Functions in `snake_case`, globals in `UPPER_SNAKE`, function variables declared with `local`.
- Every expansion in double quotes: `"$var"`, `"${array[@]}"`.
- Scripts pass `shellcheck`, and scripts and tests are formatted with `shfmt -i 2 -ci`.
- New scripts in `scripts/` and strategies in `strategies/` come with BATS tests. Strategy tests mock the API answers, and the suite sends no request to the network.
- Commit messages follow Conventional Commits with a component scope, as `feat(strategy): add forgejo-tag detection` or `fix(scripts): handle empty version output`.
- GitHub Actions are pinned by commit SHA with the version in a comment: `uses: actions/checkout@abc1234def5678... # v4.1.7`.

## Running the full check locally

CI runs these commands:

```sh
shellcheck -x -S warning scripts/*.sh scripts/lib/*.sh strategies/*.sh tests/helpers/*.sh tests/helpers/cov-shims/*
shfmt -d -i 2 -ci scripts/*.sh scripts/lib/*.sh strategies/*.sh tests/*.bats tests/helpers/*.sh tests/helpers/cov-shims/*
python3 -m py_compile scripts/lib/*.py
ruby -wc scripts/lib/*.rb
actionlint
zizmor --persona pedantic .
for action in .github/actions/*/action.yml; do yq '.runs.steps[] | select(has("run")) | .run' "$action" | shellcheck -s bash -; done
shellcheck aurtomator.sh
shfmt -d -i 2 -ci aurtomator.sh
./scripts/validate-pkg.sh --all
bats tests/ --recursive
```

The last step of the lint job refuses `$(...)` in places where bash drops its exit code, see [Lint job](https://aurtomator.dev/develop/ci/#lint-job).

CI runs the suite under bashcov, which passes `errexit`, `nounset` and `pipefail` to every script a test starts, so mocks have to work under `set -euo pipefail`. `ci.yml` also calls `validate.yml` and `check-updates.yml` of the same commit, with aurtomator itself as the package repository, see [Validate and pipeline jobs](https://aurtomator.dev/develop/ci/#validate-and-pipeline-jobs). Pull requests from forks get a read-only token, so job `pipeline` runs only for pushes and for pull requests from aurtomator branches.

## The documentation site

The pages of aurtomator.dev are the Markdown files in `site/src/content/docs/`, built with Astro and Starlight. With Node.js and npm installed, these commands in `site/` serve the site at `http://localhost:4321/`, where each saved page shows at once:

```sh
npm ci
npm run dev
```

`npm run build` builds the site into `site/dist/` and fails on a link to a page or a heading that does not exist. Pull requests that change `site/`, `assets/` or `VERSION` run the same build in `.github/workflows/docs.yml`.

## PR workflow

PRs are squash-merged, so the PR title becomes the commit subject on `main` and follows Conventional Commits with a scope, as `fix(strategy): handle empty release list from github-release`. One PR holds one logical change, and unrelated refactors go into another PR.

## AI tools

AI tools are allowed. Each commit made with such a tool names the tool and the model in a `Co-Authored-By` trailer, as in `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`, and the PR description names the tool in one line. Authors understand every line they submit and answer the review themselves. The full check of [Running the full check locally](#running-the-full-check-locally) holds for every PR. As with any change beyond a typo, an issue or a draft PR is the place to agree on the direction first, see [Before opening a PR](#before-opening-a-pr).

## Releases

aurtomator follows semantic versioning, and `VERSION` holds the version of the code. After every merge to `main`, release-please (`.github/workflows/release-please.yml`) opens or updates a release PR, since its notes list the commits of every type. The commit types after the last release set the number: `fix` raises the patch number, `feat` the minor one, and breaking changes, marked with `!` as in `feat(workflow)!: run as a reusable workflow`, raise the minor one too while the version is below 1.0.0. Other types, such as `docs`, `ci`, `chore`, `test` and the `build(deps)` commits of Dependabot, raise the patch number, and the maintainer merges a release PR that holds only them once a `fix` or a `feat` is in it. The release PR writes `VERSION`, and its merge tags `vX.Y.Z` and creates a draft release with the notes of the release PR. `Release-As: X.Y.Z` lines in the body of a squash commit set another number.

release-please runs with a token of the GitHub App `aurtopacker`, made from the variable `RELEASE_APP_CLIENT_ID` and the secret `RELEASE_APP_PRIVATE_KEY` of environment `release`. The token reads and writes contents, issues and pull requests of the repository. The branch rule of the environment lets only runs on `main` read the key, and the job sets `deployment: false`, so its runs add no deployments. With the workflow token, GitHub would run the CI of the release PR only after an approval.

Job `sign` of the workflow then builds `aurtomator-X.Y.Z.tar.gz`, an archive of the release commit that `actions/attest` signs with a Sigstore certificate of the workflow. Two files beside it hold that attestation: `aurtomator-X.Y.Z.tar.gz.sigstore.json` is its Sigstore bundle, and `aurtomator-X.Y.Z.tar.gz.intoto.jsonl` holds its SLSA provenance as an in-toto bundle. The job puts the breaking changes of the notes in a warning alert, `> [!WARNING]`, headed `Breaking changes`, and adds the authors of the pull requests and the section `New Contributors` to the notes. It then attaches the three files to the draft and publishes the release last, since the repository keeps releases immutable: GitHub locks the tag and the files of a published release and adds a release attestation of its own. Only the run of the release commit builds the archive, and a rerun of that run attaches the files again while the release is a draft. The job fails before the upload when the draft holds a file other than these three, since GitHub would publish and lock that file with the release, and when more than one draft carries the tag. Runs of later commits fail while the release is a draft and name the run of the release commit, whose rerun publishes it.

Job `template` then moves the template [staticwire/aurtomator-seed](https://github.com/staticwire/aurtomator-seed) to the release. It runs in the run of the release commit after `sign` publishes the release, since check `pins` of the template fails on a pin whose release is a draft. In a copy of the template the job writes `aurtomator.sh` of the release, moves the pins of the calling workflows with `./aurtomator.sh pin vX.Y.Z` and checks them and the attestation of the release with `./aurtomator.sh check-pins`. One commit of these files goes to branch `chore/bump-vX.Y.Z`, and the job opens the pull request `chore: bump vX.Y.Z` with auto-merge: GitHub squashes it into `main` of the template once the checks that the rules of the template require pass. The token of the job is for the template alone and reads and writes contents, pull requests and workflows: the pins are lines of workflow files, and GitHub lets only a token with the workflows permission change them. The job opens nothing when the template holds the pins and `aurtomator.sh` of the release, and turns on auto-merge of the open pull request of the branch when it is off. Pull requests from forks with a branch of that name do not count. Reruns of the job move the branch that a stopped run leaves.

## Adding a new strategy

1. Create `strategies/<name>.sh` from the closest strategy. It takes the package name as its only argument, reads its settings with `pkg_get`, prints one version on stdout and exits non-zero on failure, see [Custom strategies](https://aurtomator.dev/custom-strategies/).
2. In `scripts/validate-pkg.sh`, add a line to `UPSTREAM_KEYS` with the `upstream` keys of the strategy, at its place in the strategy table of `README.md`, and the checks of its required fields.
3. Add tests to `tests/strategies.bats` and the API fixtures to `tests/helpers/mock-curl.sh`.
4. Describe the strategy in the table of `README.md` and in `site/src/content/docs/strategies.md`, see [The documentation site](#the-documentation-site).
5. Run the full check before opening the PR.

## Reporting bugs

Use the "Bug report" or "New strategy request" issue template. Security issues are never public issues: follow `SECURITY.md`.
