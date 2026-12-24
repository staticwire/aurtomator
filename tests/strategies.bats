#!/usr/bin/env bats

load helpers/setup.sh
bats_require_minimum_version 1.5.0

setup() {
  setup_test_env
  # Strategies need scripts/lib/common.sh, pypi.sh lib/pep440.sh and lib/requires.sh, rubygems.sh lib/gemver.sh, and
  # nothing else of scripts/
  find "$TEST_TMPDIR/scripts" -type l ! -name common.sh ! -name pep440.sh ! -name requires.sh ! -name gemver.sh -delete
  cp "$TESTS_DIR/helpers/mock-git.sh" "$MOCK_DIR/git"
  chmod +x "$MOCK_DIR/git"
}

teardown() {
  teardown_test_env
}

# [A-Za-z] takes letters such as é in en_US.UTF-8, and the runs of CI use C.UTF-8
@test "newest_version: reads the letters of the C locale in any locale" {
  local tags c_out
  locale -a 2>/dev/null | command grep -qix 'en_US.utf8' || locale_needed "no en_US.UTF-8 locale"
  source "$TEST_TMPDIR/scripts/lib/common.sh"
  tags=$(printf '1.0-_1\n1.0-\xc3\xa91\n')
  c_out=$(LC_ALL=C.UTF-8 newest_version <<<"$tags")
  [ "$c_out" = "$(printf '1.0-\xc3\xa91')" ]
  [ "$(LC_ALL=en_US.UTF-8 newest_version <<<"$tags")" = "$c_out" ]
}

# grep starts a match at every digit of a run that the class at the start of the pattern takes
@test "capture_matches: stops a pattern that runs past CAPTURE_TIMEOUT on the page" {
  local page
  source "$TEST_TMPDIR/scripts/lib/common.sh"
  page="$(head -c 40000 /dev/zero | tr '\0' 7) <a href=\"tool-1.0.tar.gz\">"
  SECONDS=0
  CAPTURE_TIMEOUT=1 run capture_matches '([0-9.]+)\.tar\.gz' <<<"$page"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The pattern took more than 1 s on the page"* ]]
  ((SECONDS < 10))
  run capture_matches '([0-9.]+)\.tar\.gz' <<<'<a href="tool-1.0.tar.gz">'
  [ "$status" -eq 0 ]
  [ "$output" = "1.0" ]
  run capture_matches '([0-9.]+)\.tar\.gz' <<<'none here'
  [ "$status" -eq 0 ]
  [ -z "$output" ]
}

# === github-release ===

@test "github-release: returns latest version" {
  create_test_package "test-gh-release" "github-release" "upstream:
  type: github
  project: owner/repo"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-gh-release"
  [ "$status" -eq 0 ]
  [ "$output" = "2.0.0" ]
}

@test "github-release: tag_version_regex strips prefix" {
  create_test_package "test-regex-prefix" "github-release" "upstream:
  project: custom-prefix/repo
  tag_version_regex: 'MeshLab-(.*)'"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-regex-prefix"
  [ "$status" -eq 0 ]
  [ "$output" = "2025.07" ]
}

@test "github-release: tag_version_regex strips suffix" {
  create_test_package "test-regex-suffix" "github-release" "upstream:
  project: custom-suffix/repo
  tag_version_regex: '(.+)-stable'"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-regex-suffix"
  [ "$status" -eq 0 ]
  [ "$output" = "0.1.8" ]
}

# | ends the pattern of a sed s command
@test "github-release: tag_version_regex may hold |" {
  create_test_package "test-regex-bar" "github-release" "upstream:
  project: custom-suffix/repo
  tag_version_regex: '^v?([0-9.]+)(-stable|)$'"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-regex-bar"
  [ "$status" -eq 0 ]
  [ "$output" = "0.1.8" ]
}

@test "github-release: the capture group alone is the version" {
  create_test_package "test-regex-part" "github-release" "upstream:
  project: custom-suffix/repo
  tag_version_regex: '([0-9.]+)'"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-regex-part"
  [ "$status" -eq 0 ]
  [ "$output" = "0.1.8" ]
}

@test "github-release: tag_version_regex non-matching fails" {
  create_test_package "test-nomatch" "github-release" "upstream:
  project: custom-suffix/repo
  tag_version_regex: 'docker-v(.*)'"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-nomatch"
  [ "$status" -ne 0 ]
  [[ "$output" == *"No release of custom-suffix/repo outside pre-releases among the newest 1000 has a tag that 'tag_version_regex' 'docker-v(.*)' matches"* ]]
}

# tutao/tutanota releases a web, a desktop and mobile apps
@test "github-release: tag_version_regex takes the matching release published last" {
  record_curl
  create_test_package "test-multi" "github-release" "upstream:
  project: multi-product/repo
  tag_version_regex: '^app-desktop-release-(.*)$'"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-multi"
  [ "$status" -eq 0 ]
  [ "$output" = "362.0" ]
  [ "$(nightly_pages)" = "1 " ]
  [ "$(grep -c 'releases/latest' "$TEST_TMPDIR/curl.args")" = "0" ]
}

# The tag strategies pick by vercmp too, so a maintenance release of an old
# line is no downgrade
@test "github-release: tag_version_regex takes the highest version, not the one published last" {
  create_test_package "test-maint" "github-release" "upstream:
  project: maint-line/repo
  tag_version_regex: '^v(.*)$'"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-maint"
  [ "$status" -eq 0 ]
  [ "$output" = "2.0.1" ]
}

@test "github-release: tag_version_regex reads the next page" {
  record_curl
  create_test_package "test-pages" "github-release" "upstream:
  project: later-nightly/repo
  tag_version_regex: '^([0-9]{4})-([0-9]{2})-([0-9]{2})$'
  tag_version_replace: '\\1.\\2.\\3'"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-pages"
  [ "$status" -eq 0 ]
  [ "$output" = "2026.10.21" ]
  [ "$(nightly_pages)" = "1 2 " ]
}

@test "github-release: tag_version_regex reads the page after a full page with a match" {
  record_curl
  create_test_package "test-pages" "github-release" "upstream:
  project: full-nightly/repo
  tag_version_regex: '^([0-9-]+)$'"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-pages"
  [ "$status" -eq 0 ]
  [ "$output" = "2026-10-23" ]
  [ "$(nightly_pages)" = "1 2 " ]
}

# The API lists by the date of the tagged commit, so 100 fix releases of the
# old line push the new major to page 2
@test "github-release: tag_version_regex takes the highest version of all pages" {
  record_curl
  create_test_package "test-pages" "github-release" "upstream:
  project: two-lines/repo
  tag_version_regex: '^v(.*)$'"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-pages"
  [ "$status" -eq 0 ]
  [ "$output" = "2.0.0" ]
  [ "$(nightly_pages)" = "1 2 " ]
}

@test "github-release: tag_version_regex stops at a short page" {
  record_curl
  create_test_package "test-pages" "github-release" "upstream:
  project: short-nightly/repo
  tag_version_regex: '^([0-9-]+)$'"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-pages"
  [ "$status" -eq 1 ]
  [[ "$output" == *"No release of short-nightly/repo outside pre-releases among the newest 1000"* ]]
  [ "$(nightly_pages)" = "1 " ]
}

@test "github-release: tag_version_regex reads at most 10 pages" {
  record_curl
  create_test_package "test-pages" "github-release" "upstream:
  project: no-nightly/repo
  tag_version_regex: '^([0-9-]+)$'"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-pages"
  [ "$status" -eq 1 ]
  [[ "$output" == *"'github-nightly' with 'nightly_tag_regex' reads pre-releases"* ]]
  [ "$(nightly_pages)" = "1 2 3 4 5 6 7 8 9 10 " ]
}

# GitHub answered [] for a page of ruffle-rs/ruffle that a retry filled, and
# an empty list says nothing about the regex
@test "github-release: tag_version_regex names an empty release list" {
  create_test_package "test-empty" "github-release" "upstream:
  project: empty-nightly/repo
  tag_version_regex: '^v(.*)$'"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-empty"
  [ "$status" -eq 1 ]
  [ "$output" = "The release list of empty-nightly/repo is empty" ]
}

@test "github-release: tag_version_regex fails when the list cannot be read" {
  create_test_package "test-pages" "github-release" "upstream:
  project: owner/repo
  tag_version_regex: '^v(.*)$'"
  printf '#!/usr/bin/env bash\nexit 7\n' >"$TEST_TMPDIR/mock-bin/curl"
  chmod +x "$TEST_TMPDIR/mock-bin/curl"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-pages"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Failed to fetch releases for owner/repo"* ]]
}

@test "github-release: tag_version_regex fails on a cut-off list" {
  create_test_package "test-pages" "github-release" "upstream:
  project: owner/repo
  tag_version_regex: '^v(.*)$'"
  cat >"$TEST_TMPDIR/mock-bin/curl" <<'EOF'
#!/usr/bin/env bash
echo '[{"tag_name": "v1.0", "published_at":'
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/curl"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-pages"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Failed to fetch releases for owner/repo"* ]]
}

# FreeTubeApp/FreeTube files every release as a pre-release
@test "github-release: names github-nightly for a project with pre-releases only" {
  create_test_package "test-pre" "github-release" "upstream:
  project: prerelease-only/repo"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-pre"
  [ "$status" -eq 1 ]
  [[ "$output" == *"prerelease-only/repo has no release outside pre-releases, which /releases/latest leaves out; 'github-nightly' with 'nightly_tag_regex' reads pre-releases"* ]]
}

@test "github-release: names github-tag for a project without releases" {
  create_test_package "test-none" "github-release" "upstream:
  project: no-releases/repo"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-none"
  [ "$status" -eq 1 ]
  [[ "$output" == *"no-releases/repo has no releases; 'github-tag' reads its tags"* ]]
}

@test "github-release: keeps the fetch error when the list has a release" {
  create_test_package "test-stable" "github-release" "upstream:
  project: stable-list/repo"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-stable"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Failed to fetch latest release for stable-list/repo"* ]]
  [[ "$output" != *"pre-releases"* ]]
}

@test "github-release: tag_version_replace builds the version from the groups" {
  create_test_package "test-replace" "github-release" "upstream:
  project: dated-owner/dated-repo
  tag_version_regex: '^([0-9]{4})-([0-9]{2})-([0-9]{2})$'
  tag_version_replace: '\\1.\\2.\\3'"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-replace"
  [ "$status" -eq 0 ]
  [ "$output" = "2026.10.21" ]
}

@test "github-release: tag_version_replace fails on a group the regex lacks" {
  create_test_package "test-replace" "github-release" "upstream:
  project: dated-owner/dated-repo
  tag_version_regex: '^([0-9]{4})-([0-9]{2})-([0-9]{2})$'
  tag_version_replace: '\\1.\\4'"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-replace"
  [ "$status" -eq 1 ]
  [[ "$output" == *"'tag_version_replace' names \4, a group 'tag_version_regex' does not have"* ]]
  [[ "$output" != *"did not match"* ]]
  [[ "$output" != *"No release of"* ]]
}

# === github-tag ===

@test "github-tag: returns latest tag sorted by semver" {
  create_test_package "test-gh-tag" "github-tag" "upstream:
  type: github
  project: owner/repo"

  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-gh-tag"
  [ "$status" -eq 0 ]
  [ "$output" = "2.0.0" ]
}

@test "github-tag: tag_version_regex extracts from prefixed tags" {
  create_test_package "test-tag-regex" "github-tag" "upstream:
  project: custom-prefix/repo
  tag_version_regex: 'bun-v(.*)'"

  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-tag-regex"
  [ "$status" -eq 0 ]
  [ "$output" = "1.3.11" ]
}

@test "github-tag: tag_version_regex may hold |" {
  create_test_package "test-tag-bar" "github-tag" "upstream:
  project: custom-prefix/repo
  tag_version_regex: '^bun-v([0-9.]+)(-stable|)$'"

  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-tag-bar"
  [ "$status" -eq 0 ]
  [ "$output" = "1.3.11" ]
}

@test "github-tag: tag_version_replace builds the version from the groups" {
  create_test_package "test-tag-replace" "github-tag" "upstream:
  project: dated-owner/dated-repo
  tag_version_regex: '^([0-9]{4})-([0-9]{2})-([0-9]{2})$'
  tag_version_replace: '\\1.\\2.\\3'"

  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-tag-replace"
  [ "$status" -eq 0 ]
  [ "$output" = "2026.09.10" ]
}

@test "github-tag: takes only tags of the form v1.2.3 by default" {
  create_test_package "test-gh-tag" "github-tag" "upstream:
  project: mixed-owner/mixed-repo"

  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-gh-tag"
  [ "$status" -eq 0 ]
  [ "$output" = "2.0.0" ]
}

# vercmp, as pacman, puts 2.1.0rc2 below 2.1.0
@test "github-tag: takes a release over its pre-releases" {
  create_test_package "test-gh-tag" "github-tag" "upstream:
  project: rc-owner/glued-repo
  tag_version_regex: '^v([0-9.]+([a-z]+[0-9]+)?)$'"

  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-gh-tag"
  [ "$status" -eq 0 ]
  [ "$output" = "2.1.0" ]
}

@test "github-tag: takes a release over its pre-release after a dash" {
  create_test_package "test-gh-tag" "github-tag" "upstream:
  project: rc-owner/dash-repo
  tag_version_regex: '^v([0-9.]+(-rc[0-9]+)?)$'"

  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-gh-tag"
  [ "$status" -eq 0 ]
  [ "$output" = "2.1.0" ]
}

@test "github-tag: names tag_version_regex when no tag is a release" {
  create_test_package "test-gh-tag" "github-tag" "upstream:
  project: named-owner/named-repo"

  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-gh-tag"
  [ "$status" -eq 1 ]
  [[ "$output" == *"No tag of the form v1.2.3 or 1.2.3; set 'upstream.tag_version_regex'"* ]]
}

@test "github-tag: reads every tag with git ls-remote" {
  create_test_package "test-gh-tag" "github-tag" "upstream:
  project: paged-owner/paged-repo"

  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-gh-tag"
  [ "$status" -eq 0 ]
  [ "$output" = "14" ]
  [ "$(cat "$TEST_TMPDIR/ls-remote.args")" = "ls-remote --tags --refs https://github.com/paged-owner/paged-repo.git" ]
}

@test "github-tag: reads the tags over https only, without a terminal prompt" {
  create_test_package "test-gh-tag" "github-tag" "upstream:
  project: owner/repo"

  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-gh-tag"
  [ "$status" -eq 0 ]
  grep -qx 'GIT_ALLOW_PROTOCOL=https' "$TEST_TMPDIR/ls-remote.env"
  grep -qx 'GIT_TERMINAL_PROMPT=0' "$TEST_TMPDIR/ls-remote.env"
}

@test "github-tag: reads the tags over https past an insteadOf of the user to ssh" {
  local base prefix
  create_test_package "test-gh-tag" "github-tag" "upstream:
  project: owner/repo"
  for base in git@github.com: ssh://git@github.com/ git@github.com:owner/repo.git; do
    # insteadOf can hold the whole address too
    prefix=https://github.com/
    [[ "$base" != *repo.git ]] || prefix+=owner/repo.git
    git config --global "url.$base.insteadOf" "$prefix"
    run "$TEST_TMPDIR/strategies/github-tag.sh" "test-gh-tag"
    [ "$status" -eq 0 ]
    [ "$output" = "2.0.0" ]
    [ "$(cat "$TEST_TMPDIR/ls-remote.urls")" = https://github.com/owner/repo.git ]
    rm "$TEST_TMPDIR/ls-remote.urls"
    git config --global --remove-section "url.$base"
  done
}

# git -c ends the name of a setting at the first =
@test "git-tag: reads an address with = over https past an insteadOf of the user to ssh" {
  create_test_package "test-tag" "git-tag" "upstream:
  url: https://git.example.org/?p=repo.git"
  git config --global url.ssh://git@git.example.org/.insteadOf https://git.example.org/
  run "$TEST_TMPDIR/strategies/git-tag.sh" "test-tag"
  [ "$status" -eq 0 ]
  [ "$output" = "0.20" ]
  [ "$(cat "$TEST_TMPDIR/ls-remote.urls")" = "https://git.example.org/?p=repo.git" ]
}

@test "github-tag: reads the tags from the https mirror of an insteadOf of the user" {
  create_test_package "test-gh-tag" "github-tag" "upstream:
  project: owner/repo"
  git config --global url.https://mirror.example/github/.insteadOf https://github.com/
  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-gh-tag"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/ls-remote.urls")" = https://mirror.example/github/owner/repo.git ]
}

@test "github-tag: fails when git cannot read the tags" {
  create_test_package "test-gh-tag" "github-tag" "upstream:
  project: missing-owner/missing-repo"

  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-gh-tag"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Failed to fetch tags for missing-owner/missing-repo"* ]]
}

@test "github-tag: gives GITHUB_TOKEN to git in the environment, never as an argument" {
  create_test_package "test-gh-tag" "github-tag" "upstream:
  project: owner/repo"
  export GITHUB_TOKEN=standin-token
  local basic
  basic=$(printf 'x-access-token:standin-token' | base64 -w0)

  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-gh-tag"
  [ "$status" -eq 0 ]
  grep -qx 'GIT_CONFIG_COUNT=1' "$TEST_TMPDIR/ls-remote.env"
  grep -qx 'GIT_CONFIG_KEY_0=http.https://github.com/owner/repo.git.extraHeader' "$TEST_TMPDIR/ls-remote.env"
  grep -qx "GIT_CONFIG_VALUE_0=Authorization: Basic $basic" "$TEST_TMPDIR/ls-remote.env"
  run ! grep -q -e standin-token -e "$basic" "$TEST_TMPDIR/ls-remote.args"
}

@test "github-tag: gives git no token without GITHUB_TOKEN" {
  create_test_package "test-gh-tag" "github-tag" "upstream:
  project: owner/repo"
  unset GITHUB_TOKEN

  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-gh-tag"
  [ "$status" -eq 0 ]
  [ -s "$TEST_TMPDIR/ls-remote.env" ]
  run ! grep -qE '^GIT_CONFIG_(COUNT|KEY_0|VALUE_0)=' "$TEST_TMPDIR/ls-remote.env"
}

# Real git with the file transport alone, so a listing of a github.com URL that no insteadOf rewrites
# fails. Each call of git writes its environment to git.env. The file address of a rewrite stands for the
# https address of a mirror, so --get-url prints the URL as it is.
local_github_repo() {
  local up="$TEST_TMPDIR/up"
  local g=(/usr/bin/git -c user.name=u -c user.email=u@example.invalid -c commit.gpgsign=false)
  printf '#!/usr/bin/env bash\n[[ "$*" != *--get-url* ]] || exec echo "${@: -1}"\nenv >"%s"\nexport GIT_ALLOW_PROTOCOL=file\nexec /usr/bin/git "$@"\n' \
    "$TEST_TMPDIR/git.env" >"$MOCK_DIR/git"
  "${g[@]}" init -q -b main "$up"
  "${g[@]}" -C "$up" commit -q --allow-empty -m A
  "${g[@]}" -C "$up" tag v1.2.0
  mkdir -p "$TEST_TMPDIR/hub/owner"
  /usr/bin/git clone -q --bare "$up" "$TEST_TMPDIR/hub/owner/repo.git"
  create_test_package "test-gh-tag" "github-tag" "upstream:
  project: owner/repo"
}

@test "github-tag: keeps the git config of the user in GIT_CONFIG_COUNT with GITHUB_TOKEN" {
  local_github_repo
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$TEST_TMPDIR/hub/.insteadOf"
  export GIT_CONFIG_VALUE_0=https://github.com/
  unset GITHUB_TOKEN

  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-gh-tag"
  [ "$status" -eq 0 ]
  [ "$output" = "1.2.0" ]

  export GITHUB_TOKEN=standin-token
  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-gh-tag"
  [ "$status" -eq 0 ]
  [ "$output" = "1.2.0" ]
}

@test "github-tag: sends the token header next to the git config of the user" {
  local_github_repo
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0="url.file://$TEST_TMPDIR/hub/.insteadOf"
  export GIT_CONFIG_VALUE_0=https://github.com/ GITHUB_TOKEN=standin-token
  local basic
  basic=$(printf 'x-access-token:standin-token' | base64 -w0)

  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-gh-tag"
  [ "$status" -eq 0 ]
  grep -qx 'GIT_CONFIG_COUNT=2' "$TEST_TMPDIR/git.env"
  grep -qx "GIT_CONFIG_KEY_0=url.file://$TEST_TMPDIR/hub/.insteadOf" "$TEST_TMPDIR/git.env"
  grep -qx 'GIT_CONFIG_KEY_1=http.https://github.com/owner/repo.git.extraHeader' "$TEST_TMPDIR/git.env"
  grep -qx "GIT_CONFIG_VALUE_1=Authorization: Basic $basic" "$TEST_TMPDIR/git.env"
}

# Helper: the login header of a user, built here since GitHub reports its full text as a secret
login_header() {
  printf 'Authorization: Basic %s' "$(printf user:user | base64)"
}

@test "github-tag: gives git one Authorization header beside the extraHeader of the user for GitHub" {
  local line login
  login=$(login_header)
  create_test_package "test-gh-tag" "github-tag" "upstream:
  project: owner/repo"
  git config --global http.https://github.com/.extraHeader "$login"
  GITHUB_TOKEN=standin-token run "$TEST_TMPDIR/strategies/github-tag.sh" "test-gh-tag"
  [ "$status" -eq 0 ]
  [ "$output" = "2.0.0" ]
  # The config that git of the listing had: it sends each value of the key as a header
  while IFS= read -r line; do
    export "${line?}"
  done <"$TEST_TMPDIR/ls-remote.env"
  [ "$(/usr/bin/git config --get-regexp 'extraheader$')" = "http.https://github.com/.extraheader $login" ]
}

# Helper: succeeds when git of github-tag gets GITHUB_TOKEN beside the config $1=$2 and $3=$4 of the user
token_beside() {
  create_test_package "test-gh-tag" "github-tag" "upstream:
  project: owner/repo"
  GITHUB_TOKEN=standin-token GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0="$1" GIT_CONFIG_VALUE_0="$2" \
    GIT_CONFIG_KEY_1="$3" GIT_CONFIG_VALUE_1="$4" "$TEST_TMPDIR/strategies/github-tag.sh" test-gh-tag >/dev/null || return 2
  grep -qx 'GIT_CONFIG_COUNT=3' "$TEST_TMPDIR/ls-remote.env"
}

@test "github-tag: adds no token to an Authorization header of the user before another header" {
  local key login
  login=$(login_header)
  for key in http.extraHeader http.https://github.com/.extraHeader http.https://github.com/owner/.extraHeader; do
    echo "$key"
    rm -f "$TEST_TMPDIR/ls-remote.env"
    run token_beside "$key" "${login,}" http.https://github.com/owner/.extraHeader "X-Trace: 1"
    [ "$status" -eq 1 ]
  done
  rm -f "$TEST_TMPDIR/ls-remote.env"
  run token_beside 'http.https://a"b\.extraHeader' "X-Trace: 1" http.extraHeader "$login"
  [ "$status" -eq 1 ]
}

# git sends no header of another URL, none less specific than one before it and none before an empty value
@test "github-tag: adds the token when git sends no Authorization header of the user" {
  local login site=http.https://github.com/.extraHeader
  login=$(login_header)
  run token_beside http.https://github.com/other/.extraHeader "$login" "$site" "X-Trace: 1"
  [ "$status" -eq 0 ]
  rm "$TEST_TMPDIR/ls-remote.env"
  run token_beside "$site" "X-Trace: 1" http.extraHeader "$login"
  [ "$status" -eq 0 ]
  rm "$TEST_TMPDIR/ls-remote.env"
  run token_beside http.extraHeader "$login" "$site" ""
  [ "$status" -eq 0 ]
}

# git skips an http.extraHeader less specific than one before it, and prints here the last one that it sends
@test "github-tag: sends the token beside a header of the user for the owner or the repository" {
  local basic key line
  basic=$(printf 'x-access-token:standin-token' | base64 -w0)
  for key in http.https://github.com/owner/.extraHeader http.https://github.com/owner/repo.git.extraHeader; do
    echo "$key"
    rm -f "$TEST_TMPDIR/ls-remote.env"
    run token_beside "$key" "X-Trace: 1" "$key" "X-Trace: 2"
    [ "$status" -eq 0 ]
    run env $(grep -E '^GIT_CONFIG_(COUNT|KEY_[0-9]+)=' "$TEST_TMPDIR/ls-remote.env") GIT_CONFIG_VALUE_0="X-Trace: 1" \
      GIT_CONFIG_VALUE_1="X-Trace: 2" "$(grep '^GIT_CONFIG_VALUE_2=' "$TEST_TMPDIR/ls-remote.env")" \
      /usr/bin/git config --get-urlmatch http.extraHeader https://github.com/owner/repo.git
    [ "$output" = "Authorization: Basic $basic" ]
  done
}

@test "github-tag: runs no git when GIT_CONFIG_COUNT is not decimal digits" {
  create_test_package "test-gh-tag" "github-tag" "upstream:
  project: owner/repo"
  export GITHUB_TOKEN=standin-token

  local count
  for count in abc 1+1; do
    GIT_CONFIG_COUNT=$count run "$TEST_TMPDIR/strategies/github-tag.sh" "test-gh-tag"
    [ "$status" -eq 1 ]
    [ ! -e "$TEST_TMPDIR/ls-remote.env" ]
  done
}

@test "github-tag: reads GIT_CONFIG_COUNT with a leading zero as decimal" {
  create_test_package "test-gh-tag" "github-tag" "upstream:
  project: owner/repo"
  export GITHUB_TOKEN=standin-token GIT_CONFIG_COUNT=010
  for i in {0..9}; do
    export "GIT_CONFIG_KEY_$i=test.key" "GIT_CONFIG_VALUE_$i=value"
  done
  local basic
  basic=$(printf 'x-access-token:standin-token' | base64 -w0)

  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-gh-tag"
  [ "$status" -eq 0 ]
  grep -qx 'GIT_CONFIG_COUNT=11' "$TEST_TMPDIR/ls-remote.env"
  grep -qx 'GIT_CONFIG_KEY_10=http.https://github.com/owner/repo.git.extraHeader' "$TEST_TMPDIR/ls-remote.env"
  grep -qx "GIT_CONFIG_VALUE_10=Authorization: Basic $basic" "$TEST_TMPDIR/ls-remote.env"
}

# === git-tag ===

@test "git-tag: returns the latest release tag of any git host" {
  create_test_package "test-git-tag" "git-tag" "upstream:
  url: https://git.example.org/~owner/repo"

  run "$TEST_TMPDIR/strategies/git-tag.sh" "test-git-tag"
  [ "$status" -eq 0 ]
  [ "$output" = "0.20" ]
}

@test "git-tag: reads every tag with git ls-remote over https, without a terminal prompt" {
  create_test_package "test-git-tag" "git-tag" "upstream:
  url: https://git.example.org/~owner/repo"

  run "$TEST_TMPDIR/strategies/git-tag.sh" "test-git-tag"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/ls-remote.args")" = "ls-remote --tags --refs https://git.example.org/~owner/repo" ]
  grep -qx 'GIT_ALLOW_PROTOCOL=https' "$TEST_TMPDIR/ls-remote.env"
  grep -qx 'GIT_TERMINAL_PROMPT=0' "$TEST_TMPDIR/ls-remote.env"
}

# Runs with --update have no time limit, and a stall ends the listing as it ends a fetch of verify,
# also past the limits in the environment and in the http.<url> section of the user
@test "git-tag: lists the tags under the speed limit of a fetch in verify" {
  create_test_package "test-git-tag" "git-tag" "upstream:
  url: https://git.example.org/~owner/repo"
  export GIT_HTTP_LOW_SPEED_LIMIT=0 GIT_HTTP_LOW_SPEED_TIME=0

  run "$TEST_TMPDIR/strategies/git-tag.sh" "test-git-tag"
  [ "$status" -eq 0 ]
  grep -qx 'GIT_HTTP_LOW_SPEED_LIMIT=102400' "$TEST_TMPDIR/ls-remote.env"
  grep -qx 'GIT_HTTP_LOW_SPEED_TIME=60' "$TEST_TMPDIR/ls-remote.env"
}

@test "git-tag: tag_version_replace builds the version from the groups" {
  create_test_package "test-git-tag" "git-tag" "upstream:
  url: https://git.example.org/~owner/prefixed
  tag_version_regex: '^release-([0-9]+)\\.([0-9]+)$'
  tag_version_replace: '\\1.\\2.0'"

  run "$TEST_TMPDIR/strategies/git-tag.sh" "test-git-tag"
  [ "$status" -eq 0 ]
  [ "$output" = "1.10.0" ]
}

@test "git-tag: sends the host no GITHUB_TOKEN" {
  create_test_package "test-git-tag" "git-tag" "upstream:
  url: https://git.example.org/~owner/repo"
  export GITHUB_TOKEN=standin-token

  run "$TEST_TMPDIR/strategies/git-tag.sh" "test-git-tag"
  [ "$status" -eq 0 ]
  [ -s "$TEST_TMPDIR/ls-remote.env" ]
  run ! grep -qE '^GIT_CONFIG_(COUNT|KEY_0|VALUE_0)=' "$TEST_TMPDIR/ls-remote.env"
}

@test "git-tag: fails when git cannot read the tags" {
  create_test_package "test-git-tag" "git-tag" "upstream:
  url: https://git.example.org/~owner/missing"

  run "$TEST_TMPDIR/strategies/git-tag.sh" "test-git-tag"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Failed to fetch tags from https://git.example.org/~owner/missing"* ]]
}

@test "git-tag: fails on a repository without tags" {
  create_test_package "test-git-tag" "git-tag" "upstream:
  url: https://git.example.org/~owner/empty"

  run "$TEST_TMPDIR/strategies/git-tag.sh" "test-git-tag"
  [ "$status" -eq 1 ]
  [ "$output" = "No tags found at https://git.example.org/~owner/empty" ]
}

# A host that streams refs would fill the memory of the check, so the listing takes at most
# MAX_ANSWER_MB, as answers over HTTP do
@test "git-tag: fails when the tags pass the answer limit" {
  create_test_package "test-git-tag" "git-tag" "upstream:
  url: https://git.example.org/~owner/huge"

  run env MAX_ANSWER_MB=1 "$TEST_TMPDIR/strategies/git-tag.sh" "test-git-tag"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Failed to fetch tags from https://git.example.org/~owner/huge"* ]]
  run env MAX_ANSWER_MB=3 "$TEST_TMPDIR/strategies/git-tag.sh" "test-git-tag"
  [ "$status" -eq 0 ]
  [ "$output" = "1.40000" ]
}

@test "git-tag: refuses a URL other than HTTPS" {
  create_test_package "test-git-tag" "git-tag" "upstream:
  url: http://git.example.org/~owner/repo"

  run "$TEST_TMPDIR/strategies/git-tag.sh" "test-git-tag"
  [ "$status" -eq 1 ]
  [ "$output" = "Only HTTPS URLs supported: http://git.example.org/~owner/repo" ]
  [ ! -e "$TEST_TMPDIR/ls-remote.args" ]
}

# === gitlab-tag ===

@test "gitlab-tag: returns latest tag from GitLab" {
  create_test_package "test-gl-tag" "gitlab-tag" "upstream:
  type: gitlab
  host: gitlab.com
  project: group/project"

  run "$TEST_TMPDIR/strategies/gitlab-tag.sh" "test-gl-tag"
  [ "$status" -eq 0 ]
  [ "$output" = "3.1.0" ]
}

# mesa names its releases mesa-26.2.5
# GitLab instances limit the traffic of one address without a token, and each token is for its own
# host alone; curl reads the header from stdin, off the command line, and carries Authorization to
# no other host of a redirect
@test "gitlab-tag: sends each GitLab host its own token alone, from stdin" {
  export CURL_ARGS_LOG="$TEST_TMPDIR/curl-args" GITLAB_TOKEN_GITLAB_COM=glpat-com GITLAB_TOKEN_INVENT_KDE_ORG=glpat-kde
  mv "$MOCK_DIR/curl" "$MOCK_DIR/curl-answer"
  printf '%s\n' '#!/usr/bin/env bash' "cat >'$TEST_TMPDIR/curl.stdin'" 'exec "${0%/*}/curl-answer" "$@"' >"$MOCK_DIR/curl"
  chmod +x "$MOCK_DIR/curl"
  create_test_package "test-gl-tag" "gitlab-tag" "upstream:
  host: gitlab.com
  project: group/project"
  run "$TEST_TMPDIR/strategies/gitlab-tag.sh" "test-gl-tag"
  [ "$status" -eq 0 ]
  [ "$output" = "3.1.0" ]
  grep -q -- ' -H @- ' "$CURL_ARGS_LOG"
  [ "$(cat "$TEST_TMPDIR/curl.stdin")" = "Authorization: Bearer glpat-com" ]
  run ! grep -q glpat- "$CURL_ARGS_LOG"
  rm "$CURL_ARGS_LOG"
  create_test_package "test-gl-tag" "gitlab-tag" "upstream:
  host: invent.kde.org
  project: group/project"
  run "$TEST_TMPDIR/strategies/gitlab-tag.sh" "test-gl-tag"
  [ "$status" -eq 0 ]
  [ "$output" = "3.1.0" ]
  grep -q -- ' -H @- ' "$CURL_ARGS_LOG"
  [ "$(cat "$TEST_TMPDIR/curl.stdin")" = "Authorization: Bearer glpat-kde" ]
  rm "$CURL_ARGS_LOG"
  # Hosts without a token of their own get none of the others
  create_test_package "test-gl-tag" "gitlab-tag" "upstream:
  host: gitlab.gnome.org
  project: group/project"
  run "$TEST_TMPDIR/strategies/gitlab-tag.sh" "test-gl-tag"
  run ! grep -q -- ' -H @- ' "$CURL_ARGS_LOG"
  rm "$CURL_ARGS_LOG"
  unset GITLAB_TOKEN_GITLAB_COM GITLAB_TOKEN_INVENT_KDE_ORG
  create_test_package "test-gl-tag" "gitlab-tag" "upstream:
  host: gitlab.com
  project: group/project"
  run "$TEST_TMPDIR/strategies/gitlab-tag.sh" "test-gl-tag"
  [ "$status" -eq 0 ]
  ! grep -q -- ' -H @- ' "$CURL_ARGS_LOG"
}

# In the workflow root asks GitLab with the GitLab tokens, and builder gets the answers in the
# directory that AURTOMATOR_GITLAB_ANSWERS names
@test "gitlab-tag: reads the answer that the workflow fetched for it" {
  local key
  export CURL_ARGS_LOG="$TEST_TMPDIR/curl-args" AURTOMATOR_GITLAB_ANSWERS="$TEST_TMPDIR/answers"
  create_test_package "test-gl-tag" "gitlab-tag" "upstream:
  host: gitlab.com
  project: group/project"
  key=$(printf '%s' 'https://gitlab.com/api/v4/projects/group%2Fproject/repository/tags?per_page=100' | sha256sum)
  mkdir "$TEST_TMPDIR/answers"
  echo '[{"name": "v9.0.0"}]' >"$TEST_TMPDIR/answers/${key%% *}"
  run "$TEST_TMPDIR/strategies/gitlab-tag.sh" "test-gl-tag"
  [ "$status" -eq 0 ]
  [ "$output" = "9.0.0" ]
  [ ! -e "$CURL_ARGS_LOG" ]
  # Answers other than JSON fail as fetched ones do
  echo '<html>' >"$TEST_TMPDIR/answers/${key%% *}"
  run "$TEST_TMPDIR/strategies/gitlab-tag.sh" "test-gl-tag"
  [ "$status" -eq 1 ]
  [[ "$output" == *"https://gitlab.com/api/v4/projects/group%2Fproject/repository/tags?per_page=100: the answer is not JSON"* ]]
  [ ! -e "$CURL_ARGS_LOG" ]
}

# Commits can add .gitlab/ to a repository of packages, and local runs ask GitLab all the same
@test "gitlab-tag: reads no answer from .gitlab/ of the repository" {
  local key
  export CURL_ARGS_LOG="$TEST_TMPDIR/curl-args"
  create_test_package "test-gl-tag" "gitlab-tag" "upstream:
  host: gitlab.com
  project: group/project"
  key=$(printf '%s' 'https://gitlab.com/api/v4/projects/group%2Fproject/repository/tags?per_page=100' | sha256sum)
  mkdir "$TEST_TMPDIR/.gitlab"
  echo '[{"name": "v9.0.0"}]' >"$TEST_TMPDIR/.gitlab/${key%% *}"
  run "$TEST_TMPDIR/strategies/gitlab-tag.sh" "test-gl-tag"
  [ "$status" -eq 0 ]
  [ "$output" = "3.1.0" ]
  [ "$(wc -l <"$CURL_ARGS_LOG")" = 1 ]
}

@test "gitlab-tag: tag_version_regex extracts from prefixed tags" {
  create_test_package "test-gl-tag" "gitlab-tag" "upstream:
  host: gitlab.com
  project: prefix-group/prefix-project
  tag_version_regex: '^mesa-([0-9.]+)$'"

  run "$TEST_TMPDIR/strategies/gitlab-tag.sh" "test-gl-tag"
  [ "$status" -eq 0 ]
  [ "$output" = "26.2.5" ]
}

@test "gitlab-tag: tag_version_replace builds the version from the groups" {
  create_test_package "test-gl-tag" "gitlab-tag" "upstream:
  host: gitlab.com
  project: dated-group/dated-project
  tag_version_regex: '^([0-9]{4})-([0-9]{2})-([0-9]{2})$'
  tag_version_replace: '\\1\\2\\3'"

  run "$TEST_TMPDIR/strategies/gitlab-tag.sh" "test-gl-tag"
  [ "$status" -eq 0 ]
  [ "$output" = "20260910" ]
}

@test "gitlab-tag: takes only tags of the form v1.2.3 by default" {
  create_test_package "test-gl-tag" "gitlab-tag" "upstream:
  host: gitlab.com
  project: mixed-group/mixed-project"

  run "$TEST_TMPDIR/strategies/gitlab-tag.sh" "test-gl-tag"
  [ "$status" -eq 0 ]
  [ "$output" = "2.0.0" ]
}

@test "gitlab-tag: names tag_version_regex when no tag is a release" {
  create_test_package "test-gl-tag" "gitlab-tag" "upstream:
  host: gitlab.com
  project: named-group/named-project"

  run "$TEST_TMPDIR/strategies/gitlab-tag.sh" "test-gl-tag"
  [ "$status" -eq 1 ]
  [[ "$output" == *"No tag of the form v1.2.3 or 1.2.3; set 'upstream.tag_version_regex'"* ]]
}

# === gitea-tag ===

@test "gitea-tag: returns latest tag from Gitea/Codeberg" {
  create_test_package "test-gitea" "gitea-tag" "upstream:
  type: gitea
  host: codeberg.org
  project: owner/repo"

  run "$TEST_TMPDIR/strategies/gitea-tag.sh" "test-gitea"
  [ "$status" -eq 0 ]
  [ "$output" = "1.5.0" ]
}

@test "gitea-tag: tag_version_regex extracts from prefixed tags" {
  create_test_package "test-gitea" "gitea-tag" "upstream:
  host: codeberg.org
  project: prefix-owner/prefix-repo
  tag_version_regex: '^mesa-([0-9.]+)$'"

  run "$TEST_TMPDIR/strategies/gitea-tag.sh" "test-gitea"
  [ "$status" -eq 0 ]
  [ "$output" = "26.2.5" ]
}

@test "gitea-tag: tag_version_replace builds the version from the groups" {
  create_test_package "test-gitea" "gitea-tag" "upstream:
  host: codeberg.org
  project: dated-owner/dated-repo
  tag_version_regex: '^([0-9]{4})-([0-9]{2})-([0-9]{2})$'
  tag_version_replace: '\\1.\\2.\\3'"

  run "$TEST_TMPDIR/strategies/gitea-tag.sh" "test-gitea"
  [ "$status" -eq 0 ]
  [ "$output" = "2026.09.10" ]
}

@test "gitea-tag: takes only tags of the form v1.2.3 by default" {
  create_test_package "test-gitea" "gitea-tag" "upstream:
  host: codeberg.org
  project: mixed-owner/mixed-repo"

  run "$TEST_TMPDIR/strategies/gitea-tag.sh" "test-gitea"
  [ "$status" -eq 0 ]
  [ "$output" = "2.0.0" ]
}

@test "gitea-tag: names tag_version_regex when no tag is a release" {
  create_test_package "test-gitea" "gitea-tag" "upstream:
  host: codeberg.org
  project: named-owner/named-repo"

  run "$TEST_TMPDIR/strategies/gitea-tag.sh" "test-gitea"
  [ "$status" -eq 1 ]
  [[ "$output" == *"No tag of the form v1.2.3 or 1.2.3; set 'upstream.tag_version_regex'"* ]]
}

# === gitea-release ===

# Helper: the package test-gitea-rel of gitea-release on codeberg.org for
# project $1, with the upstream lines $2
gitea_release_package() {
  create_test_package "test-gitea-rel" "gitea-release" "upstream:
  host: codeberg.org
  project: $1${2:+
$2}"
}

@test "gitea-release: returns the tag of the latest release without a v" {
  gitea_release_package owner/repo
  run "$TEST_TMPDIR/strategies/gitea-release.sh" "test-gitea-rel"
  [ "$status" -eq 0 ]
  [ "$output" = "2.4.0" ]
}

# /releases/latest answers 404 in both cases, and the list tells them apart
# from a failed request
@test "gitea-release: names a project without a release that /releases/latest returns" {
  gitea_release_package no-releases/repo
  run "$TEST_TMPDIR/strategies/gitea-release.sh" "test-gitea-rel"
  [ "$status" -eq 1 ]
  [ "${lines[-1]}" = "codeberg.org/no-releases/repo has no releases; gitea-tag reads its tags" ]

  gitea_release_package prerelease-only/repo
  run "$TEST_TMPDIR/strategies/gitea-release.sh" "test-gitea-rel"
  [ "$status" -eq 1 ]
  [ "${lines[-1]}" = "codeberg.org/prerelease-only/repo has no release outside drafts and pre-releases" ]

  gitea_release_package broken/repo
  run "$TEST_TMPDIR/strategies/gitea-release.sh" "test-gitea-rel"
  [ "$status" -eq 1 ]
  [ "${lines[-1]}" = "Failed to fetch the latest release of codeberg.org/broken/repo" ]
}

# /releases/latest can be a release of another product of the repository
@test "gitea-release: tag_version_regex picks the newest version outside drafts and pre-releases" {
  gitea_release_package multi-product/repo "  tag_version_regex: '^app-desktop-release-(.+)$'"
  run "$TEST_TMPDIR/strategies/gitea-release.sh" "test-gitea-rel"
  [ "$status" -eq 0 ]
  [ "$output" = "365.0" ]

  gitea_release_package multi-product/repo "  tag_version_regex: '^app-(desktop)-release-([0-9]+)\\.0$'
  tag_version_replace: '\\2.\\1'"
  run "$TEST_TMPDIR/strategies/gitea-release.sh" "test-gitea-rel"
  [ "$status" -eq 0 ]
  [ "$output" = "365.desktop" ]
}

@test "gitea-release: reads at most 10 pages of releases" {
  gitea_release_package endless/repo "  tag_version_regex: '^v(.+)$'"
  run "$TEST_TMPDIR/strategies/gitea-release.sh" "test-gitea-rel"
  [ "$status" -eq 0 ]
  [ "$output" = "1.10.0" ]
}

@test "gitea-release: with tag_version_regex, names an empty list, a list of pre-releases and a failed request" {
  gitea_release_package empty/repo "  tag_version_regex: '^v(.+)$'"
  run "$TEST_TMPDIR/strategies/gitea-release.sh" "test-gitea-rel"
  [ "$status" -eq 1 ]
  [ "$output" = "The release list of codeberg.org/empty/repo is empty" ]

  gitea_release_package prerelease-only/repo "  tag_version_regex: '^v(.+)$'"
  run "$TEST_TMPDIR/strategies/gitea-release.sh" "test-gitea-rel"
  [ "$status" -eq 1 ]
  [ "$output" = "codeberg.org/prerelease-only/repo has no release outside drafts and pre-releases" ]

  gitea_release_package broken/repo "  tag_version_regex: '^v(.+)$'"
  run "$TEST_TMPDIR/strategies/gitea-release.sh" "test-gitea-rel"
  [ "$status" -eq 1 ]
  [ "${lines[-1]}" = "Failed to fetch the releases of codeberg.org/broken/repo" ]
}

@test "gitea-release: names the page a bot check answers in place of the release" {
  gitea_release_package gated-owner/gated-repo
  run "$TEST_TMPDIR/strategies/gitea-release.sh" "test-gitea-rel"
  [ "$status" -eq 1 ]
  [[ "$output" == *"https://codeberg.org/402.html: the answer is not JSON"* ]]
  [ "${lines[-1]}" = "Failed to fetch the latest release of codeberg.org/gated-owner/gated-repo" ]
}

# === pypi ===

@test "pypi: returns latest version from PyPI" {
  create_test_package "test-pypi" "pypi" "upstream:
  registry: requests"

  run "$TEST_TMPDIR/strategies/pypi.sh" "test-pypi"
  [ "$status" -eq 0 ]
  [ "$output" = "3.2.1" ]
}

# Helper: runs pypi.sh for a package of registry $1 and pin_from $2, with the mock pacman
run_pin() {
  use_mock_pacman
  create_test_package "test-pypi" "pypi" "upstream:
  registry: $1
  pin_from: $2"
  # Requirements of a made-up project, one name for each case of pin_from
  [[ "$2" != pin-cases ]] || pypi_fake pin-cases 1.0 "ranged>=1.0" "wild==0.0.*" "clauses==1.0,!=1.1" \
    "url @ https://example.org/url.zip" "two==1.0" "two==2.0" "same==1.0" 'Same==1.0; os_name == "posix"' \
    'py==1.0; python_version < "3.11"' 'py==2.0; python_version >= "3.11"' 'win==1.0; sys_platform == "win32"' \
    'test==1.0; extra == "test"'
  run "$TEST_TMPDIR/strategies/pypi.sh" "test-pypi"
}

@test "pypi: pin_from takes the version that the newest release of the project pins with ==" {
  run_pin zensical-ui zensical
  [ "$status" -eq 0 ]
  [ "$output" = "0.0.43" ]
  # Names compare in their PEP 503 form
  run_pin Zensical_UI zensical
  [ "$status" -eq 0 ]
  [ "$output" = "0.0.43" ]
}

# The check job parses no release archive, and the PKG-INFO of an sdist takes bsdtar
@test "pypi: pin_from reads the metadata of a wheel alone, and fails for a release with an sdist alone" {
  use_mock_pacman
  pypi_fake_sdist sdist-only 3.2.1 $'Metadata-Version: 2.2\nName: sdist-only\nVersion: 3.2.1\nRequires-Dist: demo==1.0\n\n'
  export CURL_ARGS_LOG="$TEST_TMPDIR/curl-args"
  run_pin demo sdist-only
  [ "$status" -eq 1 ]
  [[ "$output" == *"sdist-only 3.2.1: PyPI holds no wheel with metadata, which 'pin_from' reads"* ]]
  run grep -c -F '.tar.gz' "$CURL_ARGS_LOG"
  [ "$output" = 0 ]
}

@test "pypi: pin_from takes one version that several requirements pin" {
  run_pin same pin-cases
  [ "$status" -eq 0 ]
  [ "$output" = "1.0" ]
}

@test "pypi: pin_from skips pins under markers that are false on Arch" {
  run_pin py pin-cases
  [ "$status" -eq 0 ]
  [ "$output" = "2.0" ]
  export MOCK_PYTHON_VERSION=3.10.12-1
  run_pin py pin-cases
  [ "$status" -eq 0 ]
  [ "$output" = "1.0" ]
}

@test "pypi: pin_from fails without a requirement on upstream.registry that applies on Arch" {
  local registry
  for registry in absent win test; do
    run_pin "$registry" pin-cases
    [ "$status" -eq 1 ] || {
      echo "took: $registry"
      return 1
    }
    [[ "$output" == *"pin-cases lists no requirement on $registry that applies on Arch"* ]]
  done
}

@test "pypi: pin_from fails on a requirement that pins no single version" {
  local entry registry req
  for entry in 'ranged|ranged>=1.0' 'wild|wild==0.0.*' 'clauses|clauses==1.0,!=1.1' \
    'url|url @ https://example.org/url.zip'; do
    IFS='|' read -r registry req <<<"$entry"
    run_pin "$registry" pin-cases
    [ "$status" -eq 1 ] || {
      echo "took: $registry"
      return 1
    }
    [[ "$output" == *"pin-cases requires '$req', which pins no single version of $registry"* ]]
  done
}

@test "pypi: pin_from fails on pins of more than one version" {
  run_pin two pin-cases
  [ "$status" -eq 1 ]
  [[ "$output" == *"pin-cases pins two to more than one version: 1.0, 2.0"* ]]
}

@test "pypi: pin_from fails on a registry outside the name rule of PyPI" {
  run_pin 'foo~bar' pin-cases
  [ "$status" -eq 1 ]
  [[ "$output" == *"foo~bar is not a PyPI project name"* ]]
}

@test "pypi: pin_from fails when PyPI does not answer for the project" {
  run_pin zensical-ui pin-gone
  [ "$status" -eq 1 ]
  [[ "$output" == *"https://pypi.org/pypi/pin-gone/json: The requested URL returned error: 404"* ]]
  [[ "$output" == *"Failed to fetch PyPI info for pin-gone"* ]]
}

# === npm ===

@test "npm: returns latest version from npm registry" {
  create_test_package "test-npm" "npm" "upstream:
  registry: express"

  run "$TEST_TMPDIR/strategies/npm.sh" "test-npm"
  [ "$status" -eq 0 ]
  [ "$output" = "4.0.0" ]
}

# === crates ===

@test "crates: returns latest stable version from crates.io" {
  create_test_package "test-crates" "crates" "upstream:
  registry: serde"

  run "$TEST_TMPDIR/strategies/crates.sh" "test-crates"
  [ "$status" -eq 0 ]
  [ "$output" = "1.0.204" ]
}

@test "crates: prerelease reads max_version" {
  local value
  for value in true True TRUE; do
    create_test_package "test-crates" "crates" "upstream:
  registry: pre-crate
  prerelease: $value"

    run "$TEST_TMPDIR/strategies/crates.sh" "test-crates"
    [ "$status" -eq 0 ]
    [ "$output" = "1.0.0-beta.24" ] || {
      echo "prerelease: $value read $output"
      return 1
    }
  done
}

# The crates.io API allows one request a second, and the sparse index states no limit
@test "crates: reads the sparse index under the path of the crate name" {
  local entry name path
  export CURL_ARGS_LOG="$TEST_TMPDIR/curl-args"
  for entry in "a|1/a" "ab|2/ab" "abc|3/a/abc" "Serde_Json|se/rd/serde_json"; do
    IFS='|' read -r name path <<<"$entry"
    create_test_package "test-crates" "crates" "upstream:
  registry: $name"
    run "$TEST_TMPDIR/strategies/crates.sh" "test-crates"
    grep -q " https://index.crates.io/$path\$" < <(tail -n 1 "$CURL_ARGS_LOG") || {
      echo "$name: $(tail -n 1 "$CURL_ARGS_LOG")"
      return 1
    }
  done
  ! grep -q api/v1/crates "$CURL_ARGS_LOG"
}

# SemVer 2.0: a release ranks above its pre-releases, numbers compare as numbers and below words,
# and build metadata takes no part
@test "semver_newest: picks the newest version by semantic versioning" {
  run bash -c 'source "$0/scripts/lib/common.sh"; printf "%s\n" 1.0.0-alpha 1.0.0 1.0.0-rc.1 0.9.9 | semver_newest false' "$TEST_TMPDIR"
  [ "$output" = "1.0.0" ]
  run bash -c 'source "$0/scripts/lib/common.sh"; printf "%s\n" 1.0.0-alpha 1.0.0-alpha.1 1.0.0-alpha.beta 1.0.0-beta 1.0.0-beta.2 1.0.0-beta.11 1.0.0-rc.1 0.9.9 | semver_newest true' "$TEST_TMPDIR"
  [ "$output" = "1.0.0-rc.1" ]
  run bash -c 'source "$0/scripts/lib/common.sh"; printf "%s\n" 1.0.0-beta.11 1.0.0-beta.2 1.0.0-beta | semver_newest true' "$TEST_TMPDIR"
  [ "$output" = "1.0.0-beta.11" ]
  run bash -c 'source "$0/scripts/lib/common.sh"; printf "%s\n" 1.0.0-alpha.beta 1.0.0-alpha.1 1.0.0-alpha | semver_newest true' "$TEST_TMPDIR"
  [ "$output" = "1.0.0-alpha.beta" ]
  run bash -c 'source "$0/scripts/lib/common.sh"; printf "%s\n" 1.10.0 1.9.0 1.2.10+b.1 | semver_newest false' "$TEST_TMPDIR"
  [ "$output" = "1.10.0" ]
  run bash -c 'source "$0/scripts/lib/common.sh"; printf "%s\n" 2.0.0-rc.1 | semver_newest false' "$TEST_TMPDIR"
  [ -z "$output" ]
  # Numbers past 2^53 rank by all their digits, whatever the order of the lines
  run bash -c 'source "$0/scripts/lib/common.sh"; printf "%s\n" 1.0.9007199254740993 1.0.9007199254740992 | semver_newest false' "$TEST_TMPDIR"
  [ "$output" = "1.0.9007199254740993" ]
  run bash -c 'source "$0/scripts/lib/common.sh"; printf "%s\n" 1.0.9007199254740992 1.0.9007199254740993 | semver_newest false' "$TEST_TMPDIR"
  [ "$output" = "1.0.9007199254740993" ]
  run bash -c 'source "$0/scripts/lib/common.sh"; printf "%s\n" 1.0.0-rc.9007199254740993 1.0.0-rc.9007199254740992 | semver_newest true' "$TEST_TMPDIR"
  [ "$output" = "1.0.0-rc.9007199254740993" ]
  run bash -c 'source "$0/scripts/lib/common.sh"; printf "%s\n" 1.0.0-rc.9007199254740992 1.0.0-rc.9007199254740993 | semver_newest true' "$TEST_TMPDIR"
  [ "$output" = "1.0.0-rc.9007199254740993" ]
}

@test "crates: leaves out yanked versions" {
  create_test_package "test-crates" "crates" "upstream:
  registry: serde"
  run "$TEST_TMPDIR/strategies/crates.sh" "test-crates"
  [ "$status" -eq 0 ]
  [ "$output" = "1.0.204" ]
  create_test_package "test-crates" "crates" "upstream:
  registry: serde
  prerelease: true"
  run "$TEST_TMPDIR/strategies/crates.sh" "test-crates"
  [ "$output" = "2.0.0-alpha.1" ]
}

@test "crates: reads max_stable_version without prerelease" {
  local field
  for field in '' 'prerelease: false' 'prerelease: False' 'prerelease: FALSE'; do
    create_test_package "test-crates" "crates" "upstream:
  registry: pre-crate
  $field"

    run "$TEST_TMPDIR/strategies/crates.sh" "test-crates"
    [ "$status" -eq 0 ]
    [ "$output" = "0.15.0" ]
  done
}

# === rubygems ===

# Helper: runs rubygems.sh for a package of registry $1, with the upstream lines $2
run_gem() {
  create_test_package "test-gem" "rubygems" "upstream:
  registry: $1${2:+$'\n'$2}"
  run "$TEST_TMPDIR/strategies/rubygems.sh" "test-gem"
}

@test "rubygems: prints the newest stable release for the platform ruby" {
  local pair
  # simplecov-cobertura lists 4.0.0.rc1 as a pre-release, and nokogiri lists 1.19.7 for eleven platforms
  for pair in "bashcov 4.0.3" "simplecov-cobertura 4.0.0" "nokogiri 1.19.7"; do
    run_gem "${pair% *}"
    [ "$status" -eq 0 ] && [ "$output" = "${pair#* }" ] || {
      echo "$pair: $output"
      return 1
    }
  done
}

@test "rubygems: takes the highest release in the order of RubyGems, not the first entry" {
  mkdir -p "$MOCK_FILES_DIR/rubygems/versions"
  echo '[{"number": "1.9", "prerelease": false, "platform": "ruby"}, {"number": "1.10", "prerelease": false, "platform": "ruby"},
    {"number": "1.11", "prerelease": false, "platform": "java"}, {"number": "1.12.rc1", "prerelease": true, "platform": "ruby"},
    {"number": "bad version", "prerelease": false, "platform": "ruby"}]' >"$MOCK_FILES_DIR/rubygems/versions/demo.json"
  run_gem demo
  [ "$status" -eq 0 ]
  [ "$output" = "1.10" ]
}

@test "rubygems: fails without a stable release, for a missing gem and on a bot check page" {
  mkdir -p "$MOCK_FILES_DIR/rubygems/versions"
  echo '[{"number": "1.0.rc1", "prerelease": true, "platform": "ruby"}, {"number": "2.0", "prerelease": false, "platform": "java"}]' \
    >"$MOCK_FILES_DIR/rubygems/versions/pre-only.json"
  run_gem pre-only
  [ "$status" -eq 1 ]
  [ "$output" = "No stable version of pre-only on rubygems.org" ]
  run_gem none-such
  [ "$status" -eq 1 ]
  [[ "$output" == *"https://rubygems.org/api/v1/versions/none-such.json: The requested URL returned error: 404"* ]]
  [[ "$output" == *"Failed to fetch rubygems.org versions for none-such"* ]]
  run_gem gated-pkg
  [ "$status" -eq 1 ]
  [[ "$output" == *"https://rubygems.org/402.html: the answer is not JSON"* ]]
}

@test "rubygems: refuses a registry outside the name rule of gems and reads within max_answer_mb" {
  run_gem "../x"
  [ "$status" -eq 1 ]
  [[ "$output" == *"'upstream.registry' must be a gem name of A-Za-z0-9._- that starts with a letter or digit: '../x'"* ]]
  # check-update.sh exports the max_answer_mb of the package
  export CURL_ARGS_LOG="$TEST_TMPDIR/curl-args" MAX_ANSWER_MB=7
  run_gem bashcov
  [ "$status" -eq 0 ]
  grep -q -- '--max-filesize 7M' "$CURL_ARGS_LOG"
}

# === repology ===

# Repology blocks clients that send more than one request per second, and asks bulk clients
# for a User-Agent with a link to their repository
@test "repology: waits a second, then asks with a User-Agent that links the repository" {
  create_test_package "test-repology" "repology" "upstream:
  repology: testpkg"
  printf '#!/bin/sh\nif [ -e "$CURL_ARGS_LOG" ]; then echo "after $*"; else echo "before $*"; fi >>"%s/sleep.log"\n' \
    "$TEST_TMPDIR" >"$TEST_TMPDIR/mock-bin/sleep"
  chmod +x "$TEST_TMPDIR/mock-bin/sleep"
  CURL_ARGS_LOG="$TEST_TMPDIR/curl.args" run "$TEST_TMPDIR/strategies/repology.sh" "test-repology"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/sleep.log")" = "before 1" ]
  [[ "$(cat "$TEST_TMPDIR/curl.args")" == *"-A aurtomator/1.0 (+https://github.com/staticwire/aurtomator) -w"* ]]
}

# The memory of hosts of a check run keeps one second between two requests to repology.org
@test "repology: leaves the wait to the pace of the check run" {
  local hosts="$TEST_TMPDIR/hosts"
  create_test_package "test-repology" "repology" "upstream:
  repology: testpkg"
  printf '#!/bin/sh\necho "$*" >>"%s/sleep.log"\n' "$TEST_TMPDIR" >"$TEST_TMPDIR/mock-bin/sleep"
  chmod +x "$TEST_TMPDIR/mock-bin/sleep"
  mkdir "$hosts"
  : >"$hosts/silent"
  : >"$hosts/request"
  : >"$hosts/failed"
  AURTOMATOR_HOSTS_DIR="$hosts" run "$TEST_TMPDIR/strategies/repology.sh" "test-repology"
  [ "$status" -eq 0 ]
  [ ! -e "$TEST_TMPDIR/sleep.log" ]
  [ -s "$hosts/paced-repology.org" ]
}

@test "repology: names the block of repology.org on a 403" {
  create_test_package "test-repology" "repology" "upstream:
  repology: blocked-project"
  run "$TEST_TMPDIR/strategies/repology.sh" "test-repology"
  [ "$status" -eq 1 ]
  [[ "$output" == *"repology.org/api/v1/project/blocked-project: The requested URL returned error: 403"* ]]
  [[ "$output" == *"repology.org answered 403, as it does to clients that send more than one request per second"* ]]
}

@test "repology: returns newest version from Repology" {
  create_test_package "test-repology" "repology" "upstream:
  repology: testpkg"

  run "$TEST_TMPDIR/strategies/repology.sh" "test-repology"
  [ "$status" -eq 0 ]
  [ "$output" = "5.0.0" ]
}

# For a package of ours, the AUR entry is our own version
@test "repology: takes the highest outdated version when only the AUR is newest" {
  create_test_package "test-repology" "repology" "upstream:
  repology: aur-ahead"

  run "$TEST_TMPDIR/strategies/repology.sh" "test-repology"
  [ "$status" -eq 0 ]
  [ "$output" = "1.140.10" ]
}

@test "repology: takes an outdated release over its pre-release" {
  create_test_package "test-repology" "repology" "upstream:
  repology: rc-outdated"

  run "$TEST_TMPDIR/strategies/repology.sh" "test-repology"
  [ "$status" -eq 0 ]
  [ "$output" = "1.0" ]
}

@test "repology: takes newest over an outdated version sort -V ranks higher" {
  create_test_package "test-repology" "repology" "upstream:
  repology: rc-order"

  run "$TEST_TMPDIR/strategies/repology.sh" "test-repology"
  [ "$status" -eq 0 ]
  [ "$output" = "1.0" ]
}

# === archpkg ===

@test "archpkg: returns latest version from Arch repos" {
  create_test_package "test-archpkg" "archpkg" "upstream:
  archpkg: qt6-base"

  run "$TEST_TMPDIR/strategies/archpkg.sh" "test-archpkg"
  [ "$status" -eq 0 ]
  [ "$output" = "6.10.2" ]
}

@test "archpkg: prints pkgver without epoch and pkgrel" {
  create_test_package "test-archpkg" "archpkg" "upstream:
  archpkg: ffmpeg"

  run "$TEST_TMPDIR/strategies/archpkg.sh" "test-archpkg"
  [ "$status" -eq 0 ]
  [ "$output" = "9.0.2" ]
}

@test "archpkg: reads core, extra and multilib only without testing: true" {
  local entry
  for entry in arch-split:1.0 arch-stale:3.0 arch-multilib:4.0; do
    create_test_package "test-archpkg" "archpkg" "upstream:
  archpkg: ${entry%%:*}"
    run "$TEST_TMPDIR/strategies/archpkg.sh" "test-archpkg"
    echo "$entry: $output"
    [ "$status" -eq 0 ]
    [ "$output" = "${entry#*:}" ]
  done
}

@test "archpkg: takes the newer of the testing and the stable build with testing: true in any case" {
  local entry value
  for value in true True TRUE; do
    for entry in arch-split:2.0 arch-stale:3.0 arch-testing-only:5.0 arch-epoch:1.0 ffmpeg:9.0.2; do
      create_test_package "test-archpkg" "archpkg" "upstream:
  archpkg: ${entry%%:*}
  testing: $value"
      run "$TEST_TMPDIR/strategies/archpkg.sh" "test-archpkg"
      echo "testing: $value, $entry: $output"
      [ "$status" -eq 0 ]
      [ "$output" = "${entry#*:}" ]
    done
  done
}

@test "archpkg: finds a package with a plus sign in its name" {
  create_test_package "test-archpkg" "archpkg" "upstream:
  archpkg: libsigc++"
  run "$TEST_TMPDIR/strategies/archpkg.sh" "test-archpkg"
  [ "$status" -eq 0 ]
  [ "$output" = "2.12.2" ]
}

@test "archpkg: names the repositories it read when the package is in none of them" {
  create_test_package "test-archpkg" "archpkg" "upstream:
  archpkg: arch-testing-only"
  run "$TEST_TMPDIR/strategies/archpkg.sh" "test-archpkg"
  [ "$status" -eq 1 ]
  [ "$output" = "Package not found in core, extra, multilib: arch-testing-only" ]

  create_test_package "test-archpkg" "archpkg" "upstream:
  archpkg: no-such-pkg
  testing: true"
  run "$TEST_TMPDIR/strategies/archpkg.sh" "test-archpkg"
  [ "$status" -eq 1 ]
  [ "$output" = "Package not found in core, extra, multilib, core-testing, extra-testing, multilib-testing: no-such-pkg" ]
}

# === kde-tarball ===

@test "kde-tarball: returns latest version from download.kde.org" {
  create_test_package "test-kde" "kde-tarball" ""

  run "$TEST_TMPDIR/strategies/kde-tarball.sh" "test-kde"
  [ "$status" -eq 0 ]
  [ "$output" = "1.0.1" ]
}

@test "kde-tarball: upstream.project names the tarball and the directory" {
  record_curl
  create_test_package "kdiff3-mine" "kde-tarball" "upstream:
  project: kdiff3"

  run "$TEST_TMPDIR/strategies/kde-tarball.sh" "kdiff3-mine"
  [ "$status" -eq 0 ]
  [ "$output" = "1.12.6" ]
  grep -qx 'https://download.kde.org/stable/kdiff3/' "$TEST_TMPDIR/curl.args"
}

@test "kde-tarball: upstream.path names the directory" {
  record_curl
  create_test_package "alkimia-unstable" "kde-tarball" "upstream:
  project: alkimia
  path: unstable/alkimia"

  run "$TEST_TMPDIR/strategies/kde-tarball.sh" "alkimia-unstable"
  [ "$status" -eq 0 ]
  [ "$output" = "8.1.80" ]
  grep -qx 'https://download.kde.org/unstable/alkimia/' "$TEST_TMPDIR/curl.args"
}

@test "kde-tarball: a dot in the name matches a dot alone" {
  create_test_package "kio.s3" "kde-tarball" ""

  run "$TEST_TMPDIR/strategies/kde-tarball.sh" "kio.s3"
  [ "$status" -eq 0 ]
  [ "$output" = "1.0.0" ]
}

@test "kde-tarball: leaves out tarballs whose name ends in the project name" {
  create_test_package "suffix" "kde-tarball" ""

  run "$TEST_TMPDIR/strategies/kde-tarball.sh" "suffix"
  [ "$status" -eq 0 ]
  [ "$output" = "1.0.0" ]
}

@test "kde-tarball: reads the newest version directory" {
  record_curl
  create_test_package "xcursor-oxygen" "kde-tarball" "upstream:
  project: oxygen
  path: stable/plasma"

  run "$TEST_TMPDIR/strategies/kde-tarball.sh" "xcursor-oxygen"
  [ "$status" -eq 0 ]
  [ "$output" = "6.10.0" ]
  grep -qx 'https://download.kde.org/stable/plasma/6.10.0/' "$TEST_TMPDIR/curl.args"
  ! grep -q '6\.9\.5' "$TEST_TMPDIR/curl.args"
}

@test "kde-tarball: a series directory holds the newest version" {
  create_test_package "kio" "kde-tarball" "upstream:
  path: stable/frameworks"

  run "$TEST_TMPDIR/strategies/kde-tarball.sh" "kio"
  [ "$status" -eq 0 ]
  [ "$output" = "6.10.1" ]
}

@test "kde-tarball: reads src/ of the newest version directory" {
  record_curl
  create_test_package "okular" "kde-tarball" "upstream:
  path: stable/release-service"

  run "$TEST_TMPDIR/strategies/kde-tarball.sh" "okular"
  [ "$status" -eq 0 ]
  [ "$output" = "26.08.2" ]
  grep -qx 'https://download.kde.org/stable/release-service/26.08.2/src/' "$TEST_TMPDIR/curl.args"
}

@test "kde-tarball: skips directories that are not versions" {
  record_curl
  create_test_package "krita" "kde-tarball" ""

  run "$TEST_TMPDIR/strategies/kde-tarball.sh" "krita"
  [ "$status" -eq 0 ]
  [ "$output" = "6.0.4" ]
  ! grep -q -e 'updates/' -e 'FastSketchPlugin' "$TEST_TMPDIR/curl.args"
}

@test "kde-tarball: a version directory beats older tarballs beside it" {
  create_test_package "moved" "kde-tarball" ""

  run "$TEST_TMPDIR/strategies/kde-tarball.sh" "moved"
  [ "$status" -eq 0 ]
  [ "$output" = "2.0.0" ]
}

@test "kde-tarball: a newer tarball beats older version directories beside it" {
  create_test_package "flat-again" "kde-tarball" ""

  run "$TEST_TMPDIR/strategies/kde-tarball.sh" "flat-again"
  [ "$status" -eq 0 ]
  [ "$output" = "3.0.0" ]
}

@test "kde-tarball: names the newest version directory when the project is not in it" {
  create_test_package "dropped" "kde-tarball" "upstream:
  path: stable/plasma"

  run "$TEST_TMPDIR/strategies/kde-tarball.sh" "dropped"
  [ "$status" -eq 1 ]
  [ "$output" = "No dropped-<version>.tar.xz in the newest version directory https://download.kde.org/stable/plasma/6.10.0/" ]
}

@test "kde-tarball: fails when the newest version directory cannot be read" {
  create_test_package "broken" "kde-tarball" "upstream:
  path: unstable/broken"

  run "$TEST_TMPDIR/strategies/kde-tarball.sh" "broken"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Failed to fetch https://download.kde.org/unstable/broken/2.0.0/"* ]]
}

# === webpage-scrape ===

@test "webpage-scrape: returns version matched by pattern" {
  create_test_package "test-scrape" "webpage-scrape" "upstream:
  url: https://example.com/releases
  pattern: 'test-scrape-([0-9]+\\.[0-9]+\\.[0-9]+)\\.tar\\.gz'"

  run "$TEST_TMPDIR/strategies/webpage-scrape.sh" "test-scrape"
  [ "$status" -eq 0 ]
  [ "$output" = "7.0.0" ]
}

@test "webpage-scrape: a pattern may hold a slash" {
  create_test_package "test-scrape-path" "webpage-scrape" "upstream:
  url: https://example.com/releases
  pattern: 'download/test-scrape-([0-9.]+)\\.tar\\.gz'"

  run "$TEST_TMPDIR/strategies/webpage-scrape.sh" "test-scrape-path"
  [ "$status" -eq 0 ]
  [ "$output" = "7.0.0" ]
}

@test "webpage-scrape: takes a release over its pre-release" {
  create_test_package "test-scrape" "webpage-scrape" "upstream:
  url: https://example.com/prereleases
  pattern: 'test-scrape-([0-9.]+(rc[0-9]+)?)\\.tar\\.gz'"

  run "$TEST_TMPDIR/strategies/webpage-scrape.sh" "test-scrape"
  [ "$status" -eq 0 ]
  [ "$output" = "2.1.0" ]
}

# === git-latest ===

# Helper: a repo of 3 commits in $fake_repo, and a git that clones it over file:// for any URL and
# logs the protocols and clone options; other commands fail on an object the clone left out
fake_git_upstream() {
  fake_repo="$TEST_TMPDIR/fake-upstream"
  mkdir -p "$fake_repo"
  git -C "$fake_repo" init -q
  git -C "$fake_repo" config user.email "test@test"
  git -C "$fake_repo" config user.name "test"
  git -C "$fake_repo" config uploadpack.allowFilter true
  for i in 1 2 3; do
    echo "$i" >"$fake_repo/file.txt"
    git -C "$fake_repo" add file.txt
    git -C "$fake_repo" commit -q -m "commit $i"
  done

  # The clone logs the address that insteadOf of the user leaves to git-clone, and to git-clone-limits
  # its options of git -c, its file size limit in KiB, GIT_ALLOC_LIMIT, 1 when SIGXFSZ
  # is ignored, which is bit 24 of SigIgn, and its stall limits
  cat >"$MOCK_DIR/git" <<EOF
#!/usr/bin/env bash
configs=()
while [[ "\${1:-}" == -c && \$# -ge 2 || "\${1:-}" == --config-env=* ]]; do
  if [[ "\$1" == -c ]]; then
    configs+=(-c "\$2")
    shift
  else
    configs+=("\$1")
  fi
  shift
done
if [[ " \$* " == *" clone "* ]]; then
  echo "\${GIT_ALLOW_PROTOCOL:-unset} \$(/usr/bin/git "\${configs[@]}" ls-remote --get-url "\${@: -2:1}")" >>"$TEST_TMPDIR/git-clone"
  echo "\${*:2:\$#-3}" >>"$TEST_TMPDIR/git-clone-options"
  ignored=\$(awk '/^SigIgn:/ { print \$2 }' /proc/\$\$/status)
  echo "\${configs[*]} files=\$(ulimit -f) alloc=\${GIT_ALLOC_LIMIT:-unset} xfsz=\$(((0x\$ignored >> 24) & 1)) stall=\${GIT_HTTP_LOW_SPEED_LIMIT-},\${GIT_HTTP_LOW_SPEED_TIME-}" >>"$TEST_TMPDIR/git-clone-limits"
  exec env -u GIT_ALLOW_PROTOCOL /usr/bin/git "\${configs[@]}" clone "\${@:2:\$#-3}" "file://$fake_repo" "\${@: -1}"
fi
exec env GIT_NO_LAZY_FETCH=1 /usr/bin/git "\${configs[@]}" "\$@"
EOF
  chmod +x "$MOCK_DIR/git"
}

@test "git-latest: returns rCOUNT.HASH format from git repo" {
  fake_git_upstream
  create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: https://git.example.com/repo.git"

  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^r3\.[0-9a-f]{7}$ ]]
  [ "$(cat "$TEST_TMPDIR/git-clone")" = "https https://git.example.com/repo.git" ]
}

@test "git-latest: clones github.com for the github type" {
  fake_git_upstream
  create_test_package "test-git" "git-latest" "upstream:
  type: github
  project: owner/repo"

  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/git-clone")" = "https https://github.com/owner/repo.git" ]
}

@test "git-latest: clones over https past an insteadOf of the user to ssh" {
  fake_git_upstream
  create_test_package "test-git" "git-latest" "upstream:
  type: github
  project: owner/repo"
  git config --global url.git@github.com:.insteadOf https://github.com/
  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/git-clone")" = "https https://github.com/owner/repo.git" ]
}

@test "git-latest: runs no hook of the user in its clone" {
  local form
  fake_git_upstream
  create_test_package "test-git" "git-latest" "upstream:
  type: github
  project: owner/repo"
  mkdir -p "$TEST_TMPDIR/template/hooks"
  printf '#!/bin/sh\nexit 1\n' >"$TEST_TMPDIR/template/hooks/reference-transaction"
  chmod +x "$TEST_TMPDIR/template/hooks/reference-transaction"
  for form in hooksPath templateDir hookConfig; do
    echo "$form"
    : >"$GIT_CONFIG_GLOBAL"
    case "$form" in
      hooksPath) git config --global core.hooksPath "$TEST_TMPDIR/template/hooks" ;;
      templateDir) git config --global init.templateDir "$TEST_TMPDIR/template" ;;
      hookConfig)
        git config --global hook.probe.command "$TEST_TMPDIR/template/hooks/reference-transaction"
        git config --global hook.probe.event reference-transaction
        ;;
    esac
    run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
    [ "$status" -eq 0 ]
    [[ "$output" =~ ^r3\.[0-9a-f]{7}$ ]]
  done
}

@test "git-latest: asks a silent host nothing" {
  fake_git_upstream
  create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: https://git.example.com/repo.git"
  keep_host_memory git.example.com
  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 1 ]
  [[ "$output" == *"https://git.example.com/repo.git: git.example.com did not answer earlier in this run"* ]]
  [ ! -e "$TEST_TMPDIR/git-clone" ]
}

@test "git-latest: reads its bare clone under safe.bareRepository=explicit of the user" {
  fake_git_upstream
  git -C "$fake_repo" tag v1.0
  git config --global safe.bareRepository explicit
  create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: https://git.example.com/repo.git
  branch: $(git -C "$fake_repo" symbolic-ref --short HEAD)"
  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^r3\.[0-9a-f]{7}$ ]]
  yq -i '.upstream.describe = "tags"' "$TEST_TMPDIR/packages/test-git.yml"
  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^v1\.0\.r0\.g[0-9a-f]{7}$ ]]
}

@test "git-latest: ends its request after the clone" {
  fake_git_upstream
  create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: https://git.example.com/repo.git"
  keep_host_memory
  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 0 ]
  [ -s "$TEST_TMPDIR/git-clone" ]
  [ ! -s "$AURTOMATOR_HOSTS_DIR/request" ]
}

# Bare clones of googleapis/mcp-toolbox, 1.4 GB, do not fit in the time of
# a check. The strategy reads commits and tags only.
# Servers send any pack, whatever the filter asks
@test "git-latest: clones under the limits of a fetch in verify" {
  export GIT_HTTP_LOW_SPEED_LIMIT=0 GIT_HTTP_LOW_SPEED_TIME=0
  fake_git_upstream
  create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: https://git.example.com/repo.git"

  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 0 ]
  [ "$(cat "$TEST_TMPDIR/git-clone-limits")" = "-c credential.helper= -c pack.threads=1 -c core.bigFileThreshold=16m -c fetch.unpackLimit=1 files=1048576 alloc=1073741824 xfsz=1 stall=102400,60" ]
}

@test "git-latest: clones without trees" {
  fake_git_upstream
  create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: https://git.example.com/repo.git"

  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 0 ]
  [[ "$output" =~ ^r3\.[0-9a-f]{7}$ ]]
  [[ "$(cat "$TEST_TMPDIR/git-clone-options")" == *" --bare --quiet --filter=tree:0 --" ]]
}

@test "git-latest: fails on a repository without commits" {
  fake_git_upstream
  rm -rf "$fake_repo"
  git init -q "$fake_repo"
  create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: https://git.example.com/repo.git"

  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Failed to count commits"* ]]
}

# fabric-git is r2173.ef2e985d on the AUR: rev-parse --short grows with the
# repository, and vercmp reads r2173.ef2e985 as newer
@test "git-latest: takes the length of the hash from current" {
  fake_git_upstream
  local len
  for len in 8 12; do
    create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: https://git.example.com/repo.git
current: 'r2.$(printf '%0*d' "$len" 0)'"

    run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
    [ "$status" -eq 0 ]
    [ "$output" = "r3.$(git -C "$fake_repo" rev-parse HEAD | cut -c1-"$len")" ]
  done
}

@test "git-latest: takes the length of the hash from a current with pkgver_format" {
  fake_git_upstream
  create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: https://git.example.com/repo.git
pkgver_format: '1.0.%s.git'
current: '1.0.r2.000000000.git'"

  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 0 ]
  [ "$output" = "r3.$(git -C "$fake_repo" rev-parse HEAD | cut -c1-9)" ]
}

# makepkg checks out the branch of a source pinned to #branch=
@test "git-latest: counts the commits of upstream.branch" {
  fake_git_upstream
  git -C "$fake_repo" switch -q -c feature HEAD~1
  local i
  for i in 4 5; do
    echo "$i" >"$fake_repo/file.txt"
    git -C "$fake_repo" commit -q -am "commit $i"
  done
  git -C "$fake_repo" switch -q -
  create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: https://git.example.com/repo.git
  branch: feature"

  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 0 ]
  [ "$output" = "r4.$(git -C "$fake_repo" rev-parse feature | cut -c1-7)" ]
  [[ "$(cat "$TEST_TMPDIR/git-clone-options")" == *" --bare --quiet --filter=tree:0 --branch=feature --" ]]
}

@test "git-latest: counts the commits of a remote whose HEAD is no branch" {
  fake_git_upstream
  git -C "$fake_repo" switch -q --detach HEAD~1
  create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: https://git.example.com/repo.git"

  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 0 ]
  [ "$output" = "r2.$(git -C "$fake_repo" rev-parse HEAD | cut -c1-7)" ]
}

@test "git-latest: fails on a branch the repository lacks" {
  fake_git_upstream
  create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: https://git.example.com/repo.git
  branch: nope"

  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Remote branch nope not found"* ]]
  [[ "$output" == *"Failed to clone https://git.example.com/repo.git"* ]]
}

# git clone --branch takes a tag too, whose commit never moves
@test "git-latest: fails on a branch that the repository holds as a tag alone" {
  fake_git_upstream
  git -C "$fake_repo" tag v1.0 HEAD~2
  create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: https://git.example.com/repo.git
  branch: v1.0"

  run --separate-stderr "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 1 ]
  [ -z "$output" ]
  # The branch wins over a tag of the same name
  git -C "$fake_repo" branch v1.0 HEAD~1
  run --separate-stderr "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 0 ]
  [ "$output" = "r2.$(git -C "$fake_repo" rev-parse HEAD~1 | cut -c1-7)" ]
}

@test "git-latest: refuses a local repository" {
  git init -q "$TEST_TMPDIR/local-repo"
  git -C "$TEST_TMPDIR/local-repo" -c user.name=test -c user.email=test@test \
    commit -q --allow-empty -m "commit 1"
  create_test_package "test-git-file" "git-latest" "upstream:
  type: git
  url: file://$TEST_TMPDIR/local-repo"

  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git-file"
  [ "$status" -eq 1 ]
  [ "$output" = "Only HTTPS URLs supported: file://$TEST_TMPDIR/local-repo" ]
}

# YAMLs can reach the branch without validate-pkg.sh, and git clone reads a URL that starts
# with - as an option
@test "git-latest: refuses an upstream.url that is no https URL before any clone" {
  local url
  fake_git_upstream
  for url in "-uhttps://git.example.com/repo.git" "http://git.example.com/repo.git" "git://git.example.com/repo.git"; do
    create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: '$url'"
    run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
    [ "$status" -eq 1 ]
    [ "$output" = "Only HTTPS URLs supported: $url" ]
  done
  [ ! -e "$TEST_TMPDIR/git-clone" ]
}

@test "git-latest: refuses an ssh URL without connecting" {
  cat >"$MOCK_DIR/ssh" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$TEST_TMPDIR/ssh.args"
exit 255
EOF
  chmod +x "$MOCK_DIR/ssh"
  create_test_package "test-git-ssh" "git-latest" "upstream:
  type: git
  url: ssh://git.example.com/repo.git"

  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git-ssh"
  [ "$status" -eq 1 ]
  [ "$output" = "Only HTTPS URLs supported: ssh://git.example.com/repo.git" ]
  [ ! -e "$TEST_TMPDIR/ssh.args" ]
}

# The recipe of the Arch VCS package guidelines, with a tag prefix cut first by 's/^v//':
# git describe --long [--tags] --abbrev=7 | sed 's/\([^-]*-g\)/r\1/;s/-/./g'
@test "git-latest: describe tags prints what the recipe prints" {
  fake_git_upstream
  git -C "$fake_repo" tag v1.2.0 HEAD~2
  create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: https://git.example.com/repo.git
  describe: tags
  tag_prefix: v"

  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 0 ]
  [ "$output" = "1.2.0.r2.g$(git -C "$fake_repo" rev-parse --short=7 HEAD)" ]
  [ "$output" = "$(git -C "$fake_repo" describe --long --tags --abbrev=7 | sed 's/^v//;s/\([^-]*-g\)/r\1/;s/-/./g')" ]
}

@test "git-latest: describe annotated skips a lightweight tag" {
  fake_git_upstream
  git -C "$fake_repo" tag -a -m "release" 1.0.0 HEAD~2
  git -C "$fake_repo" tag 1.1.0 HEAD~1
  local hash
  hash=$(git -C "$fake_repo" rev-parse --short=7 HEAD)

  create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: https://git.example.com/repo.git
  describe: annotated"
  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 0 ]
  [ "$output" = "1.0.0.r2.g$hash" ]

  create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: https://git.example.com/repo.git
  describe: tags"
  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 0 ]
  [ "$output" = "1.1.0.r1.g$hash" ]
}

@test "git-latest: describe cuts the prefix and turns the dashes of the tag into dots" {
  fake_git_upstream
  git -C "$fake_repo" tag foo-6.1-rc1 HEAD~2
  create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: https://git.example.com/repo.git
  describe: tags
  tag_prefix: foo-"

  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 0 ]
  [ "$output" = "6.1.rc1.r2.g$(git -C "$fake_repo" rev-parse --short=7 HEAD)" ]
}

# --long keeps the count and the hash on a tagged commit, as android-udev-git
# 20260922.r0.gf45ef6c on the AUR
@test "git-latest: describe on a tagged commit prints r0" {
  fake_git_upstream
  git -C "$fake_repo" tag 20260922 HEAD
  create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: https://git.example.com/repo.git
  describe: tags"

  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 0 ]
  [ "$output" = "20260922.r0.g$(git -C "$fake_repo" rev-parse --short=7 HEAD)" ]
}

@test "git-latest: describe takes the length of the hash from current" {
  fake_git_upstream
  git -C "$fake_repo" tag 1.2.0 HEAD~2
  create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: https://git.example.com/repo.git
  describe: tags
current: '1.2.0.r1.g0000000000'"

  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 0 ]
  [ "$output" = "1.2.0.r2.g$(git -C "$fake_repo" rev-parse HEAD | cut -c1-10)" ]
}

@test "git-latest: describe fails when no tag is reachable" {
  fake_git_upstream
  create_test_package "test-git" "git-latest" "upstream:
  type: git
  url: https://git.example.com/repo.git
  describe: tags"

  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-git"
  [ "$status" -eq 1 ]
  [[ "$output" == *"git describe finds no tag reachable from HEAD of https://git.example.com/repo.git"* ]]
}

# === github-nightly ===

@test "github-nightly: pattern A, fixed tag, version from body" {
  create_test_package "test-nightly-a" "github-nightly" "upstream:
  project: owner/nightly-repo
  nightly_tag: nightly
  version_source: release_body
  version_pattern: 'NVIM v\\K\\S+'"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-a"
  [ "$status" -eq 0 ]
  [[ "$output" == *"0.12.0"* ]]
}

# Unencoded, # ends the path and % starts an escape
@test "github-nightly: pattern A asks for nightly_tag encoded" {
  create_test_package "test-nightly-pct" "github-nightly" "upstream:
  project: owner/nightly-repo
  nightly_tag: 'nightly%x'
  version_source: release_body
  version_pattern: 'NVIM v\\K\\S+'"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-pct"
  [ "$status" -eq 0 ]
  [[ "$output" == *"0.12.0"* ]]
}

@test "github-asset: asks for the tag encoded" {
  create_test_package "test-asset-hash" "github-asset" "upstream:
  project: owner/models-repo
  tag: 'models#2026'
  assets:
    - voice-a.tar.bz2"

  run "$TEST_TMPDIR/strategies/github-asset.sh" "test-asset-hash"
  [ "$status" -eq 0 ]
  [ "$output" = "20251202" ]
}

@test "github-nightly: pattern B, dated tags" {
  create_test_package "test-nightly-b" "github-nightly" "upstream:
  project: owner/dated-repo
  nightly_tag: 'nightly-'
  version_source: tag_date"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-b"
  [ "$status" -eq 0 ]
  [ "$output" = "2026.03.26" ]
}

# date(1) takes one date, and only the user can say which date of the tag
# is the version
@test "github-nightly: tag_date refuses a tag that holds two dates" {
  create_test_package "test-two" "github-nightly" "upstream:
  project: owner/two-dates
  nightly_tag: 'build-'
  version_source: tag_date"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-two"
  [ "$status" -eq 1 ]
  [ "$output" = "Tag 'build-2026-11-04-from-2026-11-01' holds more than one date; 'version_source: tag' with 'tag_version_regex' picks one" ]
}

# Helper: the pages of the releases list that curl fetched
nightly_pages() {
  grep -o 'releases?per_page=100&page=[0-9]*' "$TEST_TMPDIR/curl.args" | cut -d= -f3 | tr '\n' ' '
}

# servo/servo-nightly-builds lists 12 rc releases first, and every release
# carries the created_at of the tagged commit
@test "github-nightly: nightly_tag_regex takes the match published last" {
  record_curl
  create_test_package "test-nightly-regex" "github-nightly" "upstream:
  project: dated-nightly/repo
  nightly_tag_regex: '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
  version_source: tag_date
  date_format: '%Y%m%d'"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-regex"
  [ "$status" -eq 0 ]
  [ "$output" = "20261021" ]
  [ "$(nightly_pages)" = "1 " ]
}

# FreeTubeApp/FreeTube files every release as a pre-release
@test "github-nightly: nightly_tag_regex takes a pre-release" {
  create_test_package "test-nightly-pre" "github-nightly" "upstream:
  project: prerelease-only/repo
  nightly_tag_regex: '^v[0-9.]+-beta$'
  tag_version_regex: '^v([0-9.]+)-beta$'"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-pre"
  [ "$status" -eq 0 ]
  [ "$output" = "0.25.3" ]
}

@test "github-nightly: nightly_tag_regex reads the next page" {
  record_curl
  create_test_package "test-nightly-regex" "github-nightly" "upstream:
  project: later-nightly/repo
  nightly_tag_regex: '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
  version_source: tag_date"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-regex"
  [ "$status" -eq 0 ]
  [ "$output" = "2026.10.21" ]
  [ "$(nightly_pages)" = "1 2 " ]
}

@test "github-nightly: nightly_tag_regex reads 3 pages at most" {
  record_curl
  create_test_package "test-nightly-regex" "github-nightly" "upstream:
  project: no-nightly/repo
  nightly_tag_regex: '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
  version_source: tag_date"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-regex"
  [ "$status" -eq 1 ]
  [[ "$output" == *"No release among the newest 300 of no-nightly/repo has a tag that 'nightly_tag_regex' '^[0-9]{4}-[0-9]{2}-[0-9]{2}\$' matches"* ]]
  [ "$(nightly_pages)" = "1 2 3 " ]
}

@test "github-nightly: nightly_tag_regex reads the page after a full page with a match" {
  record_curl
  create_test_package "test-nightly-regex" "github-nightly" "upstream:
  project: full-nightly/repo
  nightly_tag_regex: '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
  version_source: tag_date"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-regex"
  [ "$status" -eq 0 ]
  [ "$output" = "2026.10.23" ]
  [ "$(nightly_pages)" = "1 2 " ]
}

@test "github-nightly: nightly_tag_regex takes the match published last of all pages" {
  record_curl
  create_test_package "test-nightly-regex" "github-nightly" "upstream:
  project: two-lines/repo
  nightly_tag_regex: '^v[0-9.]+$'"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-regex"
  [ "$status" -eq 0 ]
  [ "$output" = "1.0.100" ]
  [ "$(nightly_pages)" = "1 2 " ]
}

@test "github-nightly: nightly_tag_regex stops at a page of fewer than 100" {
  record_curl
  create_test_package "test-nightly-regex" "github-nightly" "upstream:
  project: short-nightly/repo
  nightly_tag_regex: '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
  version_source: tag_date"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-regex"
  [ "$status" -eq 1 ]
  [[ "$output" == *"No release among the newest 300 of short-nightly/repo has a tag that 'nightly_tag_regex'"* ]]
  [ "$(nightly_pages)" = "1 " ]
}

@test "github-nightly: nightly_tag_regex stops at an empty page" {
  record_curl
  create_test_package "test-nightly-regex" "github-nightly" "upstream:
  project: empty-nightly/repo
  nightly_tag_regex: '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
  version_source: tag_date"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-regex"
  [ "$status" -eq 1 ]
  [[ "$output" == *"The release list of empty-nightly/repo is empty"* ]]
  [ "$(nightly_pages)" = "1 " ]
}

@test "github-nightly: pattern C, separate nightly repo" {
  create_test_package "test-nightly-c" "github-nightly" "upstream:
  project: owner/nightly-builds
  nightly_tag: latest
  version_source: tag"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-c"
  [ "$status" -eq 0 ]
  [ "$output" = "2.0.0" ]
}

@test "github-nightly: pattern D, channel filter" {
  create_test_package "test-nightly-d" "github-nightly" "upstream:
  project: owner/multi-channel
  channel: Nightly
  version_source: tag"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-d"
  [ "$status" -eq 0 ]
  [[ "$output" == "nightly-2026-03-26" ]]
}

@test "github-nightly: a channel with a double quote matches the release name" {
  create_test_package "test-nightly-quote-d" "github-nightly" "upstream:
  project: owner/quoted-repo
  channel: 'Beta \"b\"'
  version_source: tag"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-quote-d"
  [ "$status" -eq 0 ]
  [ "$output" = "2.0.0" ]
}

@test "github-nightly: a nightly_tag with a double quote matches the tag" {
  create_test_package "test-nightly-quote-b" "github-nightly" "upstream:
  project: owner/quoted-repo
  nightly_tag: 'nightly-\"q\"'
  version_source: tag_date"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-quote-b"
  [ "$status" -eq 0 ]
  [ "$output" = "2026.04.01" ]
}

@test "github-nightly: fails when the tag holds no date" {
  create_test_package "test-nightly-nodate" "github-nightly" "upstream:
  project: owner/repo
  version_source: tag_date"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-nodate"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Could not extract version from nightly release"* ]]
}

@test "github-nightly: fails when version_pattern matches nothing in the body" {
  create_test_package "test-nightly-nomatch" "github-nightly" "upstream:
  project: owner/repo
  version_source: release_body
  version_pattern: 'NOMATCH v\\K\\S+'"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-nomatch"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Could not extract version from nightly release"* ]]
}

@test "github-nightly: published_date version source" {
  create_test_package "test-nightly-date" "github-nightly" "upstream:
  project: owner/nightly-repo
  nightly_tag: nightly
  version_source: published_date"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-date"
  [ "$status" -eq 0 ]
  [ "$output" = "2026.03.27" ]
}

@test "github-nightly: tag_version_regex with version_source=tag" {
  create_test_package "test-nightly-regex" "github-nightly" "upstream:
  project: custom-nightly/repo
  nightly_tag: nightly
  version_source: tag
  tag_version_regex: 'nightly-v([0-9]+\\.[0-9]+\\.[0-9]+).*'"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-regex"
  [ "$status" -eq 0 ]
  [ "$output" = "3.5.0" ]
}

@test "github-nightly: tag_version_regex may hold |" {
  create_test_package "test-nightly-bar" "github-nightly" "upstream:
  project: custom-nightly/repo
  nightly_tag: nightly
  version_source: tag
  tag_version_regex: '^nightly-v([0-9.]+)(-rc[0-9]+|)$'"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-bar"
  [ "$status" -eq 0 ]
  [ "$output" = "3.5.0" ]
}

# servo-nightly-bin uses 20251213, which vercmp ranks above 2026.10.21
@test "github-nightly: tag_version_replace with version_source=tag" {
  create_test_package "test-nightly-replace" "github-nightly" "upstream:
  project: dated-owner/dated-repo
  nightly_tag: latest
  version_source: tag
  tag_version_regex: '^([0-9]{4})-([0-9]{2})-([0-9]{2})$'
  tag_version_replace: '\\1\\2\\3'"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-replace"
  [ "$status" -eq 0 ]
  [ "$output" = "20261021" ]
}

@test "github-nightly: tag_version_replace fills \\p with the published_at of the release" {
  create_test_package "test-nightly-dev" "github-nightly" "upstream:
  project: dev-owner/dev-repo
  nightly_tag_regex: '^v[0-9.]+-dev\\.[0-9a-f]{12}$'
  tag_version_regex: '^v([0-9.]+)-dev\\.([0-9a-f]{12})$'
  tag_version_replace: '\\1dev\\p+\\2'
  date_format: '%Y%m%d%H%M%S'"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-dev"
  [ "$status" -eq 0 ]
  [ "$output" = "0.1.0dev20261116094825+0f9e8d7c6b5a" ]
}

# Published at 2026-10-22T00:25:00Z, which is still 2026-10-21 at UTC-10
@test "github-nightly: \\p takes the default date_format in UTC" {
  create_test_package "test-nightly-dev" "github-nightly" "upstream:
  project: dated-owner/dated-repo
  nightly_tag: latest
  tag_version_regex: '^([0-9]{4})-([0-9]{2})-([0-9]{2})$'
  tag_version_replace: '\\1\\2\\3.\\p'"

  run env TZ=XXX10 "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-dev"
  [ "$status" -eq 0 ]
  [ "$output" = "20261021.2026.10.22" ]
}

@test "github-nightly: \\p fails for a release without published_at" {
  create_test_package "test-nightly-dev" "github-nightly" "upstream:
  project: owner/repo
  nightly_tag: latest
  tag_version_regex: '^v([0-9.]+)$'
  tag_version_replace: '\\1.\\p'"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-dev"
  [ "$status" -eq 1 ]
  [ "$output" = "Release v2.0.0 of owner/repo has no 'published_at' for \p of 'tag_version_replace'" ]
}

@test "github-nightly: date_format with tag_date" {
  create_test_package "test-nightly-format" "github-nightly" "upstream:
  project: owner/dated-repo
  nightly_tag: 'nightly-'
  version_source: tag_date
  date_format: '%Y%m%d'"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-format"
  [ "$status" -eq 0 ]
  [ "$output" = "20260326" ]
}

@test "github-nightly: date_format with published_date" {
  create_test_package "test-nightly-format" "github-nightly" "upstream:
  project: dated-owner/dated-repo
  nightly_tag: latest
  version_source: published_date
  date_format: '%Y%m%d'"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-format"
  [ "$status" -eq 0 ]
  [ "$output" = "20261022" ]
}

# Published at 2026-10-22T00:25:00Z, which is 2026-10-21 14:25 at UTC-10
@test "github-nightly: published_date is the time in UTC" {
  create_test_package "test-nightly-utc" "github-nightly" "upstream:
  project: dated-owner/dated-repo
  nightly_tag: latest
  version_source: published_date"

  run env TZ=XXX10 "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-utc"
  [ "$status" -eq 0 ]
  [ "$output" = "2026.10.22.0025" ]
}

# Patterns B, C and D read a release per nightly, and two in one UTC day differ in their time alone
@test "github-nightly: published_date of a release per nightly holds the time by default" {
  local entry project fields expected
  local -a cases=(
    "project: owner/dated-repo|nightly_tag: 'nightly-'|2026.03.26.0000"
    "project: dated-nightly/repo|nightly_tag_regex: '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'|2026.10.22.0025"
    "project: dated-owner/dated-repo|nightly_tag: latest|2026.10.22.0025"
    "project: owner/multi-channel|channel: Nightly|2026.03.26.0000"
    "project: owner/nightly-repo|nightly_tag: nightly|2026.03.27"
  )
  for entry in "${cases[@]}"; do
    IFS='|' read -r project fields expected <<<"$entry"
    create_test_package "test-nightly-time" "github-nightly" "upstream:
  $project
  $fields
  version_source: published_date"
    run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-time"
    [ "$status" -eq 0 ]
    [ "$output" = "$expected" ] || {
      echo "$entry gave $output"
      return 1
    }
  done
}

@test "github-nightly: fails when the release holds no published_at" {
  create_test_package "test-nightly-nodate" "github-nightly" "upstream:
  project: owner/repo
  nightly_tag: latest
  version_source: published_date"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-nodate"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Could not extract version from nightly release"* ]]
}

# === YAML regex fields ===

# In a sed s command a regex field would close the pattern and add the e
# flag, which runs the pattern space as a command
@test "github-release: tag_version_regex runs no command" {
  create_test_package "test-regex-exec" "github-release" "upstream:
  project: custom-prefix/repo
  tag_version_regex: '.*|touch $TEST_TMPDIR/pwned|e;s|(x)|y|;#'"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-regex-exec"
  [ "$status" -ne 0 ]
  [ ! -e "$TEST_TMPDIR/pwned" ]
}

@test "github-tag: tag_version_regex runs no command" {
  create_test_package "test-regex-exec" "github-tag" "upstream:
  project: custom-prefix/repo
  tag_version_regex: '.*|touch $TEST_TMPDIR/pwned|e;s|(x)|y|;#'"

  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-regex-exec"
  [ "$status" -ne 0 ]
  [ ! -e "$TEST_TMPDIR/pwned" ]
}

@test "github-nightly: tag_version_regex runs no command" {
  create_test_package "test-regex-exec" "github-nightly" "upstream:
  project: custom-nightly/repo
  nightly_tag: nightly
  version_source: tag
  tag_version_regex: '.*|touch $TEST_TMPDIR/pwned|e;s|(x)|y|;#'"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-regex-exec"
  [ "$status" -ne 0 ]
  [ ! -e "$TEST_TMPDIR/pwned" ]
}

@test "webpage-scrape: pattern runs no command" {
  create_test_package "test-scrape-exec" "webpage-scrape" "upstream:
  url: https://example.com/releases
  pattern: 'test-scrape-(7)|/touch pwned/e;s/(x)'"

  cd "$TEST_TMPDIR"
  run "$TEST_TMPDIR/strategies/webpage-scrape.sh" "test-scrape-exec"
  [ ! -e "$TEST_TMPDIR/pwned" ]
  [ "$status" -eq 0 ]
  [ "$output" = "7" ]
}

@test "webpage-scrape: a pattern may start with a dash" {
  create_test_package "test-scrape-dash" "webpage-scrape" "upstream:
  url: https://example.com/releases
  pattern: '-([0-9]+\\.[0-9]+\\.[0-9]+)\\.tar\\.gz'"

  run "$TEST_TMPDIR/strategies/webpage-scrape.sh" "test-scrape-dash"
  [ "$status" -eq 0 ]
  [ "$output" = "7.0.0" ]
}

@test "github-nightly: a version_pattern may start with a dash" {
  create_test_package "test-nightly-dash" "github-nightly" "upstream:
  project: owner/nightly-repo
  nightly_tag: nightly
  version_source: release_body
  version_pattern: '-\\K[a-z]+'"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nightly-dash"
  [ "$status" -eq 0 ]
  [ "$output" = "dev" ]
}

# === github-asset ===

@test "github-asset: single asset, version is its updated_at as YYYYMMDD" {
  create_test_package "test-asset-one" "github-asset" "upstream:
  project: owner/models-repo
  tag: models
  assets:
    - voice-a.tar.bz2"

  run "$TEST_TMPDIR/strategies/github-asset.sh" "test-asset-one"
  [ "$status" -eq 0 ]
  [ "$output" = "20251202" ]
}

@test "github-asset: several assets, newest updated_at wins" {
  create_test_package "test-asset-many" "github-asset" "upstream:
  project: owner/models-repo
  tag: models
  assets:
    - voice-a.tar.bz2
    - voice-c.tar.bz2
    - voice-b.tar.bz2"

  run "$TEST_TMPDIR/strategies/github-asset.sh" "test-asset-many"
  [ "$status" -eq 0 ]
  [ "$output" = "20260115" ]
}

@test "github-asset: fails when a listed asset is missing from the release" {
  create_test_package "test-asset-missing" "github-asset" "upstream:
  project: owner/models-repo
  tag: models
  assets:
    - voice-a.tar.bz2
    - voice-x.tar.bz2"

  run "$TEST_TMPDIR/strategies/github-asset.sh" "test-asset-missing"
  [ "$status" -ne 0 ]
  [[ "$output" == *"voice-x.tar.bz2"* ]]
  [[ "$output" == *"not found"* ]]
}

@test "github-asset: fails on a body without assets" {
  create_test_package "test-asset-404" "github-asset" "upstream:
  project: null-owner/null-repo
  tag: models
  assets:
    - voice-a.tar.bz2"

  run "$TEST_TMPDIR/strategies/github-asset.sh" "test-asset-404"
  [ "$status" -ne 0 ]
  [[ "$output" == *"No release found"* ]]
}

@test "github-asset: fails without upstream.tag" {
  create_test_package "test-asset-notag" "github-asset" "upstream:
  project: owner/models-repo
  assets:
    - voice-a.tar.bz2"

  run "$TEST_TMPDIR/strategies/github-asset.sh" "test-asset-notag"
  [ "$status" -ne 0 ]
  [[ "$output" == *"upstream.tag"* ]]
}

@test "github-asset: fails without upstream.assets" {
  create_test_package "test-asset-noassets" "github-asset" "upstream:
  project: owner/models-repo
  tag: models"

  run "$TEST_TMPDIR/strategies/github-asset.sh" "test-asset-noassets"
  [ "$status" -ne 0 ]
  [[ "$output" == *"upstream.assets"* ]]
}

@test "github-asset: fails on malformed updated_at" {
  create_test_package "test-asset-baddate" "github-asset" "upstream:
  project: owner/models-repo
  tag: models
  assets:
    - voice-a.tar.bz2
    - voice-d.tar.bz2"

  run "$TEST_TMPDIR/strategies/github-asset.sh" "test-asset-baddate"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Unexpected 'updated_at'"* ]]
  [[ "$output" == *"voice-d.tar.bz2"* ]]
}

@test "github-asset: keeps a line break of the answer inside its error line" {
  create_test_package "test-asset-break" "github-asset" "upstream:
  project: owner/models-repo
  tag: broken-date
  assets:
    - voice-a.tar.bz2"

  run "$TEST_TMPDIR/strategies/github-asset.sh" "test-asset-break"
  [ "$status" -eq 1 ]
  [ "${#lines[@]}" -eq 1 ]
}

# === GITHUB_TOKEN ===

# Helper: one package for each GitHub strategy that calls the API, and a curl that appends its
# arguments to curl.args and its stdin to curl.stdin before it answers
setup_github_strategies() {
  create_test_package "gh-release" "github-release" "upstream:
  project: owner/repo"
  create_test_package "gh-asset" "github-asset" "upstream:
  project: owner/models-repo
  tag: models
  assets:
    - voice-a.tar.bz2"
  create_test_package "gh-nightly" "github-nightly" "upstream:
  project: owner/nightly-repo
  nightly_tag: nightly
  version_source: release_body
  version_pattern: 'NVIM v\\K\\S+'"

  mv "$MOCK_DIR/curl" "$MOCK_DIR/curl-answer"
  cat >"$MOCK_DIR/curl" <<EOF
#!/usr/bin/env bash
echo "\$*" >>"$TEST_TMPDIR/curl.args"
cat >>"$TEST_TMPDIR/curl.stdin"
exec "$MOCK_DIR/curl-answer" "\$@"
EOF
  chmod +x "$MOCK_DIR/curl"
}

# Helper: run every GitHub strategy that calls the API, with stdin from /dev/null so that the
# recording curl does not wait for input a strategy never gives
run_github_strategies() {
  local strategy
  for strategy in release asset nightly; do
    run "$TEST_TMPDIR/strategies/github-${strategy}.sh" "gh-${strategy}" </dev/null
    [ "$status" -eq 0 ]
  done
}

@test "github strategies: send GITHUB_TOKEN on stdin, never as an argument" {
  setup_github_strategies
  export GITHUB_TOKEN=standin-token
  run_github_strategies
  calls=$(wc -l <"$TEST_TMPDIR/curl.args")
  [ "$(grep -c -- '-H @-' "$TEST_TMPDIR/curl.args")" -eq "$calls" ]
  [ "$(grep -cx 'Authorization: Bearer standin-token' "$TEST_TMPDIR/curl.stdin")" -eq "$calls" ]
  run ! grep -q standin-token "$TEST_TMPDIR/curl.args"
}

@test "github strategies: send no Authorization header without GITHUB_TOKEN" {
  setup_github_strategies
  unset GITHUB_TOKEN
  run_github_strategies
  run ! grep -q -- '-H' "$TEST_TMPDIR/curl.args"
}

@test "github strategies: try a failed request again" {
  setup_github_strategies
  run_github_strategies
  calls=$(wc -l <"$TEST_TMPDIR/curl.args")
  [ "$calls" -gt 0 ]
  [ "$(grep -c -- '--retry 2 --retry-delay 5 --retry-connrefused' "$TEST_TMPDIR/curl.args")" -eq "$calls" ]
}

# curl follows a redirect to plain http by default, where the network can
# change the answer
@test "github strategies: follow https only, redirects included" {
  setup_github_strategies
  run_github_strategies
  calls=$(wc -l <"$TEST_TMPDIR/curl.args")
  [ "$calls" -gt 0 ]
  [ "$(grep -c -- "--proto =https --proto-redir =https" "$TEST_TMPDIR/curl.args")" -eq "$calls" ]
}

# Requests that go around http_get make one attempt
@test "strategies: send every request through http_get" {
  run grep -nE '^[^#]*\bcurl -' "$PROJECT_DIR"/strategies/*.sh
  [ "$status" -eq 1 ]
  [ -z "$output" ]
}

# === User-Agent ===

# Helper: a curl that appends its arguments to curl.args, one per line,
# before it answers
record_curl() {
  mv "$MOCK_DIR/curl" "$MOCK_DIR/curl-answer"
  cat >"$MOCK_DIR/curl" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$@" >>"$TEST_TMPDIR/curl.args"
exec "$MOCK_DIR/curl-answer" "\$@"
EOF
  chmod +x "$MOCK_DIR/curl"
}

# Helper: the value of every -A that curl got
curl_agents() {
  grep -x -A1 -- '-A' "$TEST_TMPDIR/curl.args" | grep -vx -e '-A' -e '--'
}

# SourceForge answers a bare Mozilla/5.0 with HTTP 403
# repology adds a link to the repository to its User-Agent, which its own test checks
@test "strategies: send aurtomator/1.0 as the User-Agent" {
  record_curl
  create_test_package "scrape" "webpage-scrape" "upstream:
  url: https://example.com/releases
  pattern: 'test-scrape-([0-9.]+)\\.tar\\.gz'"
  create_test_package "release" "github-release" "upstream:
  project: owner/repo"
  create_test_package "rust" "crates" "upstream:
  registry: serde"

  run "$TEST_TMPDIR/strategies/webpage-scrape.sh" scrape
  [ "$status" -eq 0 ]
  run "$TEST_TMPDIR/strategies/github-release.sh" release
  [ "$status" -eq 0 ]
  run "$TEST_TMPDIR/strategies/crates.sh" rust
  [ "$status" -eq 0 ]
  [ "$(curl_agents | wc -l)" -eq 3 ]
  [ "$(curl_agents | sort -u)" = "aurtomator/1.0" ]
  run ! grep -qi 'user-agent' "$TEST_TMPDIR/curl.args"
}

@test "webpage-scrape: sends upstream.user_agent in place of aurtomator/1.0" {
  record_curl
  create_test_package "scrape" "webpage-scrape" "upstream:
  url: https://example.com/releases
  pattern: 'test-scrape-([0-9.]+)\\.tar\\.gz'
  user_agent: 'Example/2.0 (+https://example.com/bot)'"

  run "$TEST_TMPDIR/strategies/webpage-scrape.sh" scrape
  [ "$status" -eq 0 ]
  [ "$(curl_agents)" = "Example/2.0 (+https://example.com/bot)" ]
}

# === Answer size ===

# Helper: the value of every --max-filesize that curl got, in order
curl_max_filesizes() {
  grep -x -A1 -- '--max-filesize' "$TEST_TMPDIR/curl.args" | grep -vx -e '--max-filesize' -e '--'
}

@test "strategies: take at most 50 MB of an answer" {
  record_curl
  create_test_package "release" "github-release" "upstream:
  project: owner/repo"
  create_test_package "rust" "crates" "upstream:
  registry: serde"
  create_test_package "repo" "repology" "upstream:
  repology: firefox"

  run "$TEST_TMPDIR/strategies/github-release.sh" release
  [ "$status" -eq 0 ]
  run "$TEST_TMPDIR/strategies/crates.sh" rust
  [ "$status" -eq 0 ]
  run "$TEST_TMPDIR/strategies/repology.sh" repo
  [ "$status" -eq 0 ]
  [ "$(curl_max_filesizes | wc -l)" -eq "$(grep -cx -- '-qgsL' "$TEST_TMPDIR/curl.args")" ]
  [ "$(curl_max_filesizes | sort -u)" = "50M" ]
}

# curl takes the last --max-filesize
@test "webpage-scrape: takes at most 5 MB of a page, or the limit of the package" {
  record_curl
  create_test_package "scrape" "webpage-scrape" "upstream:
  url: https://example.com/releases
  pattern: 'test-scrape-([0-9.]+)\\.tar\\.gz'"
  run "$TEST_TMPDIR/strategies/webpage-scrape.sh" scrape
  [ "$status" -eq 0 ]
  [ "$(curl_max_filesizes | tail -1)" = "5M" ]
  rm "$TEST_TMPDIR/curl.args"
  MAX_ANSWER_MB=80 run "$TEST_TMPDIR/strategies/webpage-scrape.sh" scrape
  [ "$status" -eq 0 ]
  [ "$(curl_max_filesizes | tail -1)" = "80M" ]
}

# === Error handling: unknown package ===

@test "strategy fails gracefully on unknown package" {
  run "$TEST_TMPDIR/strategies/github-release.sh" "nonexistent-package"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Package not found: "*"/packages/nonexistent-package.yml"* ]]
}

# === Error handling: null/empty API responses ===

@test "github-release: fails on a body without tag_name" {
  create_test_package "test-null" "github-release" "upstream:
  project: null-owner/null-repo"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-null"
  [ "$status" -ne 0 ]
  [[ "$output" == *"No releases found"* ]]
}

@test "github-tag: fails on empty tags array" {
  create_test_package "test-empty" "github-tag" "upstream:
  project: empty-owner/empty-repo"

  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-empty"
  [ "$status" -ne 0 ]
  [[ "$output" == *"No tags found"* ]]
}

@test "gitlab-tag: fails on empty tags array" {
  create_test_package "test-empty" "gitlab-tag" "upstream:
  host: gitlab.com
  project: empty-group/empty-project"

  run "$TEST_TMPDIR/strategies/gitlab-tag.sh" "test-empty"
  [ "$status" -ne 0 ]
  [[ "$output" == *"No tags found"* ]]
}

@test "gitea-tag: fails on empty tags array" {
  create_test_package "test-empty" "gitea-tag" "upstream:
  host: codeberg.org
  project: empty-owner/empty-repo"

  run "$TEST_TMPDIR/strategies/gitea-tag.sh" "test-empty"
  [ "$status" -ne 0 ]
  [[ "$output" == *"No tags found"* ]]
}

@test "gitlab-tag: names the page a bot check answers in place of the tags" {
  create_test_package "test-gated" "gitlab-tag" "upstream:
  host: gitlab.com
  project: gated-group/gated-project"

  run "$TEST_TMPDIR/strategies/gitlab-tag.sh" "test-gated"
  [ "$status" -eq 1 ]
  [ "$output" = "https://gitlab.com/402.html: the answer is not JSON
Failed to fetch tags from gitlab.com/gated-group/gated-project" ]
}

@test "gitea-tag: names the page a bot check answers in place of the tags" {
  create_test_package "test-gated" "gitea-tag" "upstream:
  host: codeberg.org
  project: gated-owner/gated-repo"

  run "$TEST_TMPDIR/strategies/gitea-tag.sh" "test-gated"
  [ "$status" -eq 1 ]
  [ "$output" = "https://codeberg.org/402.html: the answer is not JSON
Failed to fetch tags from codeberg.org/gated-owner/gated-repo" ]
}

# yq reads an HTML page as a string without the fields, which reads as a
# missing package
@test "registry strategies: name the page a bot check answers in place of the version" {
  local entry strategy upstream host
  for entry in "npm|registry|registry.npmjs.org" "pypi|registry|pypi.org" "crates|registry|index.crates.io" \
    "repology|repology|repology.org" "archpkg|archpkg|archlinux.org"; do
    IFS='|' read -r strategy upstream host <<<"$entry"
    echo "$strategy"
    create_test_package "test-gated" "$strategy" "upstream:
  $upstream: gated-pkg"
    run "$TEST_TMPDIR/strategies/$strategy.sh" "test-gated"
    [ "$status" -eq 1 ]
    [ "${lines[0]}" = "https://$host/402.html: the answer is not JSON" ]
  done
}

# PyPI gives the newest yanked release as the version of a project whose releases are all yanked
@test "pypi: fails when every release of the project is yanked" {
  export CURL_ARGS_LOG="$TEST_TMPDIR/curl-args"
  create_test_package "test-yanked" "pypi" "upstream:
  registry: yanked-all"
  run "$TEST_TMPDIR/strategies/pypi.sh" "test-yanked"
  [ "$status" -eq 1 ]
  [[ "$output" != *0.14.1* ]]
  # pin_from reads no release of such a project
  run_pin zensical-ui yanked-all
  [ "$status" -eq 1 ]
  run ! grep -q -F pypi.org/simple/ "$CURL_ARGS_LOG"
}

@test "pypi: fails on null version" {
  create_test_package "test-null" "pypi" "upstream:
  registry: null-package"

  run "$TEST_TMPDIR/strategies/pypi.sh" "test-null"
  [ "$status" -ne 0 ]
  [[ "$output" == *"No version found"* ]]
}

@test "npm and github-release read answers with escapes that YAML refuses" {
  create_test_package "test-npm" "npm" "upstream:
  registry: escaped-package"
  run "$TEST_TMPDIR/strategies/npm.sh" "test-npm"
  [ "$status" -eq 0 ]
  [ "$output" = "4.1.0" ]

  create_test_package "test-gh-release" "github-release" "upstream:
  type: github
  project: escaped-owner/escaped-repo"
  run "$TEST_TMPDIR/strategies/github-release.sh" "test-gh-release"
  [ "$status" -eq 0 ]
  [ "$output" = "2.1.0" ]
}

@test "npm: fails on null version" {
  create_test_package "test-null" "npm" "upstream:
  registry: null-package"

  run "$TEST_TMPDIR/strategies/npm.sh" "test-null"
  [ "$status" -ne 0 ]
  [[ "$output" == *"No version found"* ]]
}

@test "crates: fails on null version" {
  create_test_package "test-null" "crates" "upstream:
  registry: null-crate"

  run "$TEST_TMPDIR/strategies/crates.sh" "test-null"
  [ "$status" -ne 0 ]
  [[ "$output" == *"No version found"* ]]
}

@test "repology: fails when only the AUR has a version" {
  create_test_package "test-aur-only" "repology" "upstream:
  repology: aur-only"

  run "$TEST_TMPDIR/strategies/repology.sh" "test-aur-only"
  [ "$status" -eq 1 ]
  [[ "$output" == *"No version found on Repology for aur-only outside the AUR"* ]]
}

@test "repology: names a project Repology does not know" {
  create_test_package "test-missing" "repology" "upstream:
  repology: missing-project"

  run "$TEST_TMPDIR/strategies/repology.sh" "test-missing"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Project missing-project not found on Repology"* ]]
}

@test "kde-tarball: fails when no versions in listing" {
  create_test_package "no-versions-here" "kde-tarball" ""

  run "$TEST_TMPDIR/strategies/kde-tarball.sh" "no-versions-here"
  [ "$status" -ne 0 ]
  [[ "$output" == *"No versions found at "* ]]
}

@test "webpage-scrape: fails on missing url" {
  create_test_package "test-nourl" "webpage-scrape" "upstream:
  pattern: 'pkg-([0-9.]+)'"

  run "$TEST_TMPDIR/strategies/webpage-scrape.sh" "test-nourl"
  [ "$status" -eq 1 ]
  [ "$output" = "Missing 'upstream.url' or 'upstream.pattern' in package YAML" ]
}

@test "webpage-scrape: fails on missing pattern" {
  create_test_package "test-nopat" "webpage-scrape" "upstream:
  url: https://example.com/releases"

  run "$TEST_TMPDIR/strategies/webpage-scrape.sh" "test-nopat"
  [ "$status" -eq 1 ]
  [ "$output" = "Missing 'upstream.url' or 'upstream.pattern' in package YAML" ]
}

@test "webpage-scrape: fails on non-HTTPS url" {
  create_test_package "test-http" "webpage-scrape" "upstream:
  url: http://example.com/insecure
  pattern: 'pkg-([0-9.]+)'"

  run "$TEST_TMPDIR/strategies/webpage-scrape.sh" "test-http"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Only HTTPS"* ]]
}

@test "webpage-scrape: fails when pattern matches nothing" {
  create_test_package "test-nomatch" "webpage-scrape" "upstream:
  url: https://example.com/empty-page
  pattern: 'nonexistent-([0-9.]+)\\.tar\\.gz'"

  run "$TEST_TMPDIR/strategies/webpage-scrape.sh" "test-nomatch"
  [ "$status" -ne 0 ]
  [[ "$output" == *"No versions matched pattern "*" at https://example.com/empty-page"* ]]
}

@test "git-latest: fails on unknown upstream type" {
  create_test_package "test-badtype" "git-latest" "upstream:
  type: bitbucket
  project: owner/repo"

  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-badtype"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Unknown upstream type"* ]]
}

@test "git-latest: clone failure keeps the git error message" {
  create_test_package "test-throttled" "git-latest" "upstream:
  type: gitlab
  host: gitlab.example.com
  project: group/project"

  cat >"$MOCK_DIR/git" <<'EOF'
#!/usr/bin/env bash
echo "fatal: unable to access 'https://gitlab.example.com/group/project.git/': The requested URL returned error: 429" >&2
exit 128
EOF
  chmod +x "$MOCK_DIR/git"

  run "$TEST_TMPDIR/strategies/git-latest.sh" "test-throttled"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Failed to clone"* ]]
  [[ "$output" == *"The requested URL returned error: 429"* ]]
}

# === Error handling: curl network failure ===

@test "github-nightly: nightly_tag_regex fails on curl network error" {
  create_test_package "test-neterr" "github-nightly" "upstream:
  project: dated-nightly/repo
  nightly_tag_regex: '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
  version_source: tag_date"

  cat >"$TEST_TMPDIR/mock-bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl: (7) Failed to connect" >&2
exit 7
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/curl"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-neterr"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Failed to fetch releases for dated-nightly/repo"* ]]
}

@test "repology: fails on curl network error" {
  create_test_package "test-neterr" "repology" "upstream:
  repology: firefox"

  cat >"$TEST_TMPDIR/mock-bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl: (7) Failed to connect" >&2
exit 7
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/curl"

  run "$TEST_TMPDIR/strategies/repology.sh" "test-neterr"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Failed to fetch Repology info for firefox"* ]]
}

@test "github-release: fails on a 404 (curl exit 22)" {
  create_test_package "test-404" "github-release" "upstream:
  project: owner/repo"

  # On a 404 curl exits 22, and the -w of http_get writes the URL, the error
  # and the status code to stderr
  cat >"$TEST_TMPDIR/mock-bin/curl" <<'EOF'
#!/usr/bin/env bash
printf '%s\tThe requested URL returned error: 404\t404\t' "${@: -1}" >&2
exit 22
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/curl"

  run "$TEST_TMPDIR/strategies/github-release.sh" "test-404"
  [ "$status" -eq 1 ]
  [[ "$output" == *"https://api.github.com/repos/owner/repo/releases/latest: The requested URL returned error: 404"* ]]
  [[ "$output" == *"Failed to fetch latest release for owner/repo"* ]]
}

# Helper: a curl that fails to connect, as for a network failure
curl_fails() {
  cat >"$TEST_TMPDIR/mock-bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl: (7) Failed to connect" >&2
exit 7
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/curl"
}

@test "github-nightly: each pattern names the fetch that failed" {
  curl_fails
  local yaml expected
  while IFS='|' read -r yaml expected; do
    create_test_package "test-neterr" "github-nightly" "upstream:
  project: owner/repo
  $yaml"
    run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-neterr"
    [ "$status" -eq 1 ]
    [[ "$output" == *"$expected"* ]]
  done <<'EOF'
nightly_tag: latest|Failed to fetch latest release for owner/repo
channel: Nightly|Failed to fetch releases for owner/repo
nightly_tag: nightly-|Failed to fetch releases for owner/repo
nightly_tag: nightly|Failed to fetch release tag 'nightly' for owner/repo
EOF
}

@test "github-nightly: release_body needs version_pattern" {
  create_test_package "test-nopattern" "github-nightly" "upstream:
  project: owner/repo
  version_source: release_body"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-nopattern"
  [ "$status" -eq 1 ]
  [ "$output" = "'version_pattern' required for 'version_source: release_body'" ]
}

@test "github-nightly: fails on an unknown version_source" {
  create_test_package "test-badsource" "github-nightly" "upstream:
  project: owner/repo
  version_source: bogus"

  run "$TEST_TMPDIR/strategies/github-nightly.sh" "test-badsource"
  [ "$status" -eq 1 ]
  [ "$output" = "Unknown 'version_source': bogus" ]
}

@test "webpage-scrape: fails on curl network error" {
  curl_fails
  create_test_package "test-neterr" "webpage-scrape" "upstream:
  url: https://example.com/releases
  pattern: 'pkg-([0-9.]+)'"

  run "$TEST_TMPDIR/strategies/webpage-scrape.sh" "test-neterr"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Failed to fetch https://example.com/releases"* ]]
}

@test "archpkg: fails on curl network error" {
  curl_fails
  create_test_package "test-neterr" "archpkg" "upstream:
  archpkg: qt6-base"

  run "$TEST_TMPDIR/strategies/archpkg.sh" "test-neterr"
  [ "$status" -eq 1 ]
  [[ "$output" == *"Failed to fetch Arch package info for qt6-base"* ]]
}

@test "archpkg: fails on an entry that vercmp cannot compare" {
  create_test_package "test-long" "archpkg" "upstream:
  archpkg: arch-long"

  run "$TEST_TMPDIR/strategies/archpkg.sh" "test-long"
  [ "$status" -eq 1 ]
  [[ "$output" == *"vercmp cannot compare the versions of arch-long"* ]]
}

@test "archpkg: fails on an entry without pkgver" {
  create_test_package "test-nopkgver" "archpkg" "upstream:
  archpkg: no-pkgver"

  run "$TEST_TMPDIR/strategies/archpkg.sh" "test-nopkgver"
  [ "$status" -eq 1 ]
  [ "$output" = "No version found for no-pkgver" ]
}

@test "pypi, npm and crates name the registry on a curl network error" {
  curl_fails
  local strategy expected
  while IFS='|' read -r strategy expected; do
    create_test_package "test-neterr" "$strategy" "upstream:
  registry: some-package"
    run "$TEST_TMPDIR/strategies/$strategy.sh" "test-neterr"
    [ "$status" -eq 1 ]
    [[ "$output" == *"$expected"* ]]
  done <<'EOF'
pypi|Failed to fetch PyPI info for some-package
npm|Failed to fetch npm info for some-package
crates|Failed to fetch crates.io info for some-package
EOF
}

@test "github-asset: fails on curl network error" {
  create_test_package "test-asset-neterr" "github-asset" "upstream:
  project: owner/models-repo
  tag: models
  assets:
    - voice-a.tar.bz2"

  cat >"$TEST_TMPDIR/mock-bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl: (7) Failed to connect" >&2
exit 7
EOF
  chmod +x "$TEST_TMPDIR/mock-bin/curl"

  run "$TEST_TMPDIR/strategies/github-asset.sh" "test-asset-neterr"
  [ "$status" -ne 0 ]
  [[ "$output" == *"Failed to fetch release tag 'models'"* ]]
}

@test "github-tag: tag_version_regex filters out all tags" {
  create_test_package "test-filter" "github-tag" "upstream:
  project: owner/repo
  tag_version_regex: '^release-(.+)$'"

  # The mock returns v2.0.0, v1.9.0 and v1.0.0, and none matches ^release-
  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-filter"
  [ "$status" -eq 1 ]
  [[ "$output" == *"No tag gives a version with 'upstream.tag_version_regex' '^release-(.+)\$', tags read: 3"* ]]
}

@test "gitlab-tag: tag_version_regex filters out all tags" {
  create_test_package "test-filter" "gitlab-tag" "upstream:
  host: gitlab.com
  project: group/project
  tag_version_regex: '^release-(.+)$'"

  run "$TEST_TMPDIR/strategies/gitlab-tag.sh" "test-filter"
  [ "$status" -eq 1 ]
  [[ "$output" == *"No tag gives a version with 'upstream.tag_version_regex' '^release-(.+)\$', tags read: 3"* ]]
}

@test "gitea-tag: tag_version_regex filters out all tags" {
  create_test_package "test-filter" "gitea-tag" "upstream:
  host: codeberg.org
  project: owner/repo
  tag_version_regex: '^release-(.+)$'"

  run "$TEST_TMPDIR/strategies/gitea-tag.sh" "test-filter"
  [ "$status" -eq 1 ]
  [[ "$output" == *"No tag gives a version with 'upstream.tag_version_regex' '^release-(.+)\$', tags read: 2"* ]]
}

# Pins to one release line leave out v2.0.0 and the v2.1.0 rc tags
@test "github-tag: tag_version_regex pins a release line" {
  create_test_package "test-pin" "github-tag" "upstream:
  project: mixed-owner/mixed-repo
  tag_version_regex: '^v(1\\.[0-9.]+)$'"

  run "$TEST_TMPDIR/strategies/github-tag.sh" "test-pin"
  [ "$status" -eq 0 ]
  [ "$output" = "1.9.0" ]
}
