#!/usr/bin/env bash
# Mock git for the bats tests: ls-remote answers fixed tags by URL, every other command runs real git

# Settings of git -c and --config-env come before the command, and ls-remote.configs logs them
configs=()
while [[ "${1:-}" == -c && $# -ge 2 || "${1:-}" == --config-env=* ]]; do
  if [[ "$1" == -c ]]; then
    configs+=(-c "$2")
    shift
  else
    configs+=("$1")
  fi
  shift
done
if [[ "${1:-}" != ls-remote || " $* " == *" --get-url "* ]]; then
  exec /usr/bin/git "${configs[@]}" "$@"
fi

# insteadOf of the user can send the URL to another address, which ls-remote.urls logs
url=$(/usr/bin/git "${configs[@]}" ls-remote --get-url "${*: -1}") || exit 128
echo "$url" >>"$TEST_TMPDIR/ls-remote.urls"
if [[ "$url" != https://* ]]; then
  echo "fatal: transport '${url%%:*}' not allowed" >&2
  exit 128
fi

echo "$*" >>"$TEST_TMPDIR/ls-remote.args"
echo "${configs[*]}" >>"$TEST_TMPDIR/ls-remote.configs"
env | grep '^GIT_' | sort >>"$TEST_TMPDIR/ls-remote.env"

# Mirrors serve the tags of the address they stand for
repo=${*: -1}
[[ "$repo" == https://* ]] || repo=$url

tags=()
case "$repo" in
  https://github.com/empty-owner/empty-repo.git) ;;
  https://github.com/missing-owner/missing-repo.git)
    echo "fatal: could not read Username for 'https://github.com': terminal prompts disabled" >&2
    exit 128
    ;;
  # 250 build tags ahead of the releases, as in GrapheneOS/hardened_malloc
  https://github.com/paged-owner/paged-repo.git)
    mapfile -t tags < <(printf 'TQ3A.230605.%03d\n' {1..250})
    tags+=(13 14)
    ;;
  https://github.com/custom-prefix/repo.git)
    tags=(bun-v1.3.11 bun-v1.2.0 bun-v1.0.0)
    ;;
  https://github.com/dated-owner/dated-repo.git)
    tags=(2025-12-27 v2025-02-10 2026-09-10)
    ;;
  https://github.com/mixed-owner/mixed-repo.git)
    tags=(latest v2.1.0-rc1 v2.1.0rc2 v2.0.0 v1.9.0)
    ;;
  https://github.com/named-owner/named-repo.git)
    tags=(latest nightly)
    ;;
  # Pre-releases glued to the number, which sort -V puts above the release
  https://github.com/rc-owner/glued-repo.git)
    tags=(v2.0.0 v2.1.0 v2.1.0beta1 v2.1.0rc2)
    ;;
  # Pre-release after a dash, listed after its release
  https://github.com/rc-owner/dash-repo.git)
    tags=(v2.1.0 v2.1.0-rc1)
    ;;
  # The tags of savonet/liquidsoap around 2.5.0-rc1, and a release
  # candidate without a release
  https://github.com/asset-owner/asset-repo.git)
    tags=(v2.4.5 v2.4.6 v2.5.0-rc1 v2.5.0-rc2 rolling-release-v2.5.x)
    ;;
  # Tags that a tag_version_regex of v tags leaves out, between those it takes
  https://github.com/asset-owner/mixed-repo.git)
    tags=(build-7 v1.0.0 nightly v1.1.0 zz-last)
    ;;
  # Two tags of one version, in the order of git
  https://github.com/asset-owner/twin-repo.git)
    tags=(1.0.0 v1.0.0)
    ;;
  # Two tags of one version on two commits
  https://github.com/asset-owner/twin-apart-repo.git)
    printf '%s\trefs/tags/1.0.0\n' "$(printf 'b%.0s' {1..40})"
    printf '%s\trefs/tags/v1.0.0\n' "$(printf 'a%.0s' {1..40})"
    exit 0
    ;;
  # Lightweight tag v1.0.0 of commit aaaa..., and annotated tag v1.1.0, object bbbb... of commit
  # MOCK_TAG_COMMIT (cccc...), whose peeled line git prints without --refs alone
  https://github.com/source-owner/source-repo.git)
    printf '%s\trefs/tags/v1.0.0\n' "$(printf 'a%.0s' {1..40})"
    printf '%s\trefs/tags/v1.1.0\n' "$(printf 'b%.0s' {1..40})"
    [[ " $* " == *" --refs "* ]] || printf '%s\trefs/tags/v1.1.0^{}\n' "${MOCK_TAG_COMMIT:-$(printf 'c%.0s' {1..40})}"
    exit 0
    ;;
  # Tag with a plus sign, which URL paths have to encode
  https://github.com/asset-owner/plus-repo.git)
    tags=(v1.0+1)
    ;;
  https://github.com/*)
    tags=(v2.0.0 v1.9.0 v1.0.0)
    ;;
  # Host without a tags API, as git.sr.ht for wvkbd
  https://git.example.org/~owner/repo | "https://git.example.org/?p=repo.git")
    tags=(v0.9 v0.19 v0.20 latest)
    ;;
  https://git.example.org/~owner/prefixed)
    tags=(release-1.2 release-1.10 release-1.9)
    ;;
  https://git.example.org/~owner/empty) ;;
  # More than 2 MB of refs, past an answer limit of 1 MB
  https://git.example.org/~owner/huge)
    mapfile -t tags < <(seq -f 'v1.%g' 1 40000)
    ;;
  *)
    echo "fatal: unexpected repository $repo" >&2
    exit 128
    ;;
esac

for tag in "${tags[@]}"; do
  # git stops at the first write that fails, such as one past a file size limit
  printf '%040d\trefs/tags/%s\n' 0 "$tag" || exit 128
done
