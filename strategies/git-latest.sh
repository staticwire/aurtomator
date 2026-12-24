#!/usr/bin/env bash
# git-latest - Print r<count>.<hash> of the latest commit of a git repository, see
# https://aurtomator.dev/strategies/#git-latest

set -euo pipefail

readonly NAME="${1:?Usage: git-latest.sh <package-name>}"
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SCRIPT_DIR

# shellcheck source=../scripts/lib/common.sh
source "${SCRIPT_DIR}/../scripts/lib/common.sh"

pkg_file=$(pkg_file "$NAME")
host=$(pkg_get "$pkg_file" .upstream.host)
project=$(pkg_get "$pkg_file" .upstream.project)
upstream_type=$(pkg_get "$pkg_file" .upstream.type)
current=$(pkg_get "$pkg_file" '.current // ""')
format=$(pkg_get "$pkg_file" '.pkgver_format // ""')
[[ -z "$format" ]] || current=$(_unformat_version "$current" "$format")
branch=$(pkg_get "$pkg_file" '.upstream.branch // ""')
describe=$(pkg_get "$pkg_file" '.upstream.describe // ""')
tag_prefix=$(pkg_get "$pkg_file" '.upstream.tag_prefix // ""')

case "$upstream_type" in
  gitlab)
    repo_url="https://${host}/${project}.git"
    ;;
  github)
    repo_url="https://github.com/${project}.git"
    ;;
  git)
    repo_url=$(pkg_get "$pkg_file" .upstream.url)
    ;;
  *)
    echo "Unknown upstream type: $upstream_type" >&2
    exit 1
    ;;
esac
# YAMLs can reach the branch without validate-pkg.sh
if [[ "$repo_url" != https://* ]]; then
  echo "Only HTTPS URLs supported: $repo_url" >&2
  exit 1
fi

# Clone bare repo to get commit count + hash. https only, so a URL from the
# YAML reaches no local repository and no ssh host, and no redirect to http.
tmp_dir=$(mktemp -d)
trap 'rm -rf "$tmp_dir"' EXIT

# Commits and tags only, since the strategy reads no files and the trees of a large repository
# do not fit the time of a check; with --branch, HEAD of the bare clone is that branch
output_lines clone_args no_hook_options || exit 1
clone_args+=(--bare --quiet --filter=tree:0)
if [[ -n "$branch" ]]; then
  clone_args+=("--branch=$branch")
fi
https_remote "$repo_url"
git_request_begin "$repo_url" || exit 1
# Servers send any pack, whatever the filter asks, so the clone stops at 1 GiB for the pack and for
# one object; an ignored SIGXFSZ makes a write past it fail, no dump.
if ! (trap '' XFSZ && ulimit -f $((1024 * 1024)) && GIT_ALLOC_LIMIT=$((1024 * 1024 * 1024)) GIT_ALLOW_PROTOCOL=https \
  GIT_TERMINAL_PROMPT=0 GIT_ASKPASS='' GIT_HTTP_LOW_SPEED_LIMIT=102400 GIT_HTTP_LOW_SPEED_TIME=60 \
  git -c credential.helper= -c pack.threads=1 -c core.bigFileThreshold=16m -c fetch.unpackLimit=1 \
  "${HTTPS_OPTIONS[@]}" clone "${clone_args[@]}" -- "$HTTPS_REMOTE" "$tmp_dir/repo"); then
  request_end 1
  echo "Failed to clone $repo_url" >&2
  exit 1
fi
request_end
# The setting safe.bareRepository=explicit of a user refuses a bare clone that git gets with -C.
# --branch takes a tag as well, and HEAD of the clone is then no branch
if [[ -n "$branch" ]] && ! git --git-dir="$tmp_dir/repo" symbolic-ref -q HEAD >/dev/null; then
  echo "$repo_url has no branch '$branch', only a tag of that name" >&2
  exit 1
fi

if [[ -n "$describe" ]]; then
  # The hash takes as many characters as the hash in current, as below
  abbrev=7
  if [[ "$current" =~ \.g([0-9a-f]+)$ ]]; then
    abbrev=${#BASH_REMATCH[1]}
  fi
  describe_args=(--long "--abbrev=$abbrev")
  if [[ "$describe" == tags ]]; then
    describe_args+=(--tags)
  fi
  described=$(git --git-dir="$tmp_dir/repo" describe "${describe_args[@]}" HEAD 2>/dev/null) || {
    echo "git describe finds no tag reachable from HEAD of $repo_url" >&2
    exit 1
  }
  # 1.2.0-rc1-47-g0bbf5ad -> 1.2.0.rc1.r47.g0bbf5ad, as the sed of the
  # guidelines writes it
  sed 's/\([^-]*-g\)/r\1/;s/-/./g' <<<"${described#"$tag_prefix"}"
  exit 0
fi

count=$(git --git-dir="$tmp_dir/repo" rev-list --count HEAD 2>/dev/null) || {
  echo "Failed to count commits" >&2
  exit 1
}

hash=$(git --git-dir="$tmp_dir/repo" rev-parse HEAD 2>/dev/null) || {
  echo "Failed to get HEAD hash" >&2
  exit 1
}

# The hash takes as many characters as the hash in current: rev-parse --short in a PKGBUILD grows
# with the repository, and vercmp reads a shorter hash of the same commit as another version
hash_len=7
if [[ "$current" =~ ^r[0-9]+\.([0-9a-f]+)$ ]]; then
  hash_len=${#BASH_REMATCH[1]}
fi

echo "r${count}.${hash:0:hash_len}"
