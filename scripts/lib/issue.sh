#!/usr/bin/env bash
#
# issue.sh - The texts of the issues of the workflow, and the hosts whose failed checks share one
#
# Sourced by lib.sh.

# Print the URL of section $2 of docs page $1: aurtomator.dev serves staticwire/aurtomator, and a fork
# gets the page in its repository
_docs_url() {
  if [ "$AURTOMATOR_UPSTREAM" = staticwire/aurtomator ]; then
    printf 'https://aurtomator.dev/%s/#%s\n' "$1" "$2"
  else
    printf 'https://github.com/%s/blob/main/site/src/content/docs/%s.md#%s\n' "$AURTOMATOR_UPSTREAM" "$1" "$2"
  fi
}

# Body of the issue of a newer release of aurtomator, from _upstream file $1, for run URL $2
upstream_issue_body() {
  local release setup
  release=$(<"$1")
  release="${release#newer: }"
  setup=$(_docs_url setup the-calling-workflows)
  # shellcheck disable=SC2016
  printf 'aurtomator %s is out, and this repository runs %s.\n\nTo update: Insights > Dependency graph > Dependabot > Recent update jobs > Check for updates. Dependabot opens the pull request that moves the pin. The first run on the new pin also updates `aurtomator.sh` to this release.\n\nRelease notes: https://github.com/%s/releases/tag/v%s\nManual update: %s\nRun: %s\n\nAuto-created by update workflow, which closes it once the pin of the calling workflows names this release, or once a newer release is out.\n' "$release" "$(aurtomator_version)" "$AURTOMATOR_UPSTREAM" "$release" "$setup" "$2"
}

# Body of the issue of a signing key that expires on day $1, for run URL $2, where $3 names the key
# that ends then: primary, both, or the signing subkey otherwise
signing_issue_body() {
  local key="signing key" verb=expires primary="gpg --quick-set-expire <master-key-fingerprint> 1y"
  local extend="$primary <subkey-fingerprint>"
  case "${3:-}" in
    primary) key="primary key" extend=$primary ;;
    both) key="primary key and signing subkey" verb=expire extend=$primary$'\n'$extend ;;
  esac
  # shellcheck disable=SC2016
  printf 'The GPG %s of the secret `GPG_SIGNING_KEY` %s on %s. From that day the runs that push an update fail at the step `Setup GPG`.\n\nTo extend the key, run on the machine that holds your primary key:\n\n```bash\n%s\n./aurtomator.sh setup gpg secrets\n```\n\nThe last command sets the secret again, since CI holds the earlier copy of the key.\n\nDetails: %s\nRun: %s\n\nAuto-created by update workflow, which closes it once a run that pushes an update signs with a key of another end.\n' "$key" "$verb" "$1" "$extend" "$(_docs_url gpg-signing extend-the-subkey)" "$2"
}

# Comment that closes the issue of a signing key, for end $1 of the key of run URL $2: a day,
# never or none
signing_close_comment() {
  case "$1" in
    never) printf 'The signing key of %s does not expire.\n' "$2" ;;
    none) printf 'Run %s signs with no GPG key.\n' "$2" ;;
    *) printf 'The signing key of %s expires on %s.\n' "$2" "$1" ;;
  esac
}

# Body of the issue of a held or published update with notes, for status file $1, whose version clean_statuses
# checked, and run URL $2; builder writes _alerts, so one note goes into a code block and several into code spans
# shellcheck disable=SC2016
alert_issue_body() {
  local status package notes state=Published footer="Close it once the edit is done."
  status=$(<"$1")
  package="${1##*/}"
  notes=$(awk -F'\t' -v p="$package" '$1 "" == p "" { sub(/^[^\t]*\t[^\t]*\t/, ""); print }' "${1%/*}/_alerts" 2>/dev/null) || true
  if [[ "$notes" == *$'\n'* ]]; then
    notes=$(_code_list "$notes")
  elif [[ -n "$notes" ]]; then
    notes=$(_code_block "$notes")
  fi
  if [[ "$status" == held:* ]]; then
    state=Held
    footer='Publish the version by hand after the edit and set `current` in the package YAML to it. The next run closes this issue.'
  fi
  printf 'Package: `%s`\n%s version: `%s`\nRun: %s\n\n%s\n\nAuto-created by update workflow. %s\n' "$package" "$state" "${status#*: }" "$2" "$notes" "$footer"
}

# Succeeds when _alerts beside status file $1 holds lines of its package and each of them is a
# wait for the package of its project
only_waits() {
  [[ -f "${1%/*}/_alerts" ]] || return 1
  awk -F'\t' -v p="${1##*/}" '$1 "" == p "" { n++; if ($2 != "wait") other = 1 } END { exit !(n > 0 && !other) }' "${1%/*}/_alerts"
}

# Print text $1 as a code block, where links, images and mentions do not
# render. Longer texts keep their last $2 characters, 4000 by default.
_code_block() {
  local text="$1" fence='```' limit="${2:-4000}" cut=0 gone="" re=$'^\\[first ([0-9]+) bytes cut\\]\n'
  # In the C locale of the job containers, bash counts bytes
  local LC_ALL=C.UTF-8
  if ((${#text} > limit)); then
    # last_bytes of check-all.sh cuts an error too, and its count takes in the bytes cut here
    if [[ "$text" =~ $re ]]; then
      cut=${BASH_REMATCH[1]}
      text=${text#*$'\n'}
    fi
    if ((${#text} > limit)); then
      gone=${text:0:${#text}-limit}
      text=${text:${#text}-limit}
    fi
    LC_ALL=C
    text="[first $((cut + ${#gone})) bytes cut]"$'\n'"$text"
  fi
  # No run of backticks in the text can close a longer fence
  while [[ "$text" == *"$fence"* ]]; do
    fence+='`'
  done
  printf '%s\n%s\n%s\n' "$fence" "$text" "$fence"
}

# Print text $1 as a code span, whose fence is longer than any run of backticks in the text
_code_span() {
  local fence='`' pad=""
  while [[ "$1" == *"$fence"* ]]; do
    fence+='`'
  done
  [[ "$1" != '`'* && "$1" != *'`' ]] || pad=" "
  printf '%s%s%s%s%s' "$fence" "$pad" "$1" "$pad" "$fence"
}

# Print the lines of text $1 as a Markdown list of code spans. The first lines within 4000 characters
# stay, and the last item counts the others.
_code_list() {
  local line kept=0 cut=0 noun=notes
  # In the C locale of the job containers, bash counts bytes
  local LC_ALL=C.UTF-8
  while IFS= read -r line; do
    if ((cut == 0 && kept + ${#line} <= 4000)); then
      kept=$((kept + ${#line}))
      printf -- '- %s\n' "$(_code_span "$line")"
    else
      cut=$((cut + 1))
    fi
  done <<<"$1"
  ((cut != 1)) || noun=note
  ((cut == 0)) || printf -- '- [%s more %s cut]\n' "$cut" "$noun"
}

# Print field $3 of the line of package $2 in file $1, whose fields tabs split
_line_field() {
  awk -F'\t' -v p="$2" -v n="$3" '$1 "" == p "" { v = $n } END { print v }' "$1" 2>/dev/null
}

# Body of the issue of the moved source of status file $1, moved: <version>, from the lines of its package in
# _moved and _sources beside it, for run URL $2 and default branch $3, with the counts $4 of the compare of commits
moved_issue_body() {
  local dir="${1%/*}" pkg="${1##*/}" version rel key src commit assets tag project old url name kind=other head
  local cause from next block close source_assets aur_value upstream_value names=""
  local foot="The run that publishes the accepted source removes the lines and closes this issue."
  version=$(<"$1")
  version=${version#moved: }
  rel=$(_line_field "$dir/_moved" "$pkg" 2)
  key=$(_line_field "$dir/_moved" "$pkg" 3)
  src=$(_line_field "$dir/_moved" "$pkg" 4)
  commit=$(_line_field "$dir/_sources" "$pkg" 2)
  assets=$(_line_field "$dir/_sources" "$pkg" 3)
  tag=$(_line_field "$dir/_sources" "$pkg" 5)
  project=$(_line_field "$dir/_sources" "$pkg" 6)
  old=$(_line_field "$dir/_sources" "$pkg" 7)
  url=${src#*::}
  name=${src%%::*}
  [[ "$src" == *::* ]] || name=${url##*/}
  if [[ -n "$commit" ]] && ! names=$(_line_field "$dir/_sources" "$pkg" 9); then
    log_err "Failed to read the asset names of $pkg from _sources"
    return 1
  fi
  if [[ -n "$commit" ]] && release_asset_source "$src" "$names"; then
    kind=assets
  elif [[ -n "$commit" ]]; then
    case "${url,,}" in
      "https://github.com/${project,,}/archive/"* | "https://codeload.github.com/${project,,}/"* | \
        "https://raw.githubusercontent.com/${project,,}/"* | "https://github.com/${project,,}/raw/"*) kind=commit ;;
    esac
  fi
  # The backticks are Markdown code
  # shellcheck disable=SC2016
  case "$kind:$old" in
    "commit:")
      cause="The ${key%%sums*} of $(_code_span "$name") in the AUR does not match its source: tag $(_code_span "$tag") of $project points at https://github.com/$project/commit/$commit, and no commit of the published version is recorded."
      from="this commit"
      ;;
    "commit:$commit")
      cause="The ${key%%sums*} of $(_code_span "$name") in the AUR does not match its source, and tag $(_code_span "$tag") of $project points at \`${commit:0:8}\`, the commit of the published version."
      from="this commit"
      ;;
    commit:*)
      cause="Tag $(_code_span "$tag") of $project points at \`${commit:0:8}\`, and the AUR has the sources of \`${old:0:8}\`: https://github.com/$project/compare/${old:0:8}..${commit:0:8}${4:+ ($4)}."
      from="this commit"
      ;;
    assets:*)
      cause="The ${key%%sums*} of $(_code_span "$name") in the AUR does not match the asset $(_code_span "${url##*/}") of release $(_code_span "$tag") of $project."
      from="these assets"
      ;;
    *)
      cause="The ${key%%sums*} of $(_code_span "$name") in the AUR does not match its source."
      from="these sources"
      ;;
  esac
  next=$version
  # _rebuild_pkgrel refuses a longer pkgrel
  [[ ! "$rel" =~ ^[0-9]{1,18}$ ]] || next="$version-$((10#$rel + 1))"
  block="accept_moved:"$'\n'"  commit: $commit"
  source_assets=""
  if [[ -n "$assets" && "$kind" != assets ]]; then
    source_assets=$(_line_field "$dir/_sources" "$pkg" 8) || source_assets=""
  fi
  # Without current_source the check takes only an accept_moved that names each source upstream gives
  if [[ -n "$assets" && ("$kind" == assets || -n "$source_assets" || -z "$old") ]]; then
    block+=$'\n'"  assets: $assets"
  fi
  aur_value=$(_line_field "$dir/_moved" "$pkg" 5)
  upstream_value=$(_line_field "$dir/_moved" "$pkg" 6)
  # update-pkg.sh takes an own rebuild on top of the AUR head of the move for the push of this block
  head=$(_line_field "$dir/_moved" "$pkg" 7)
  [[ ! "$head" =~ ^[0-9a-f]{40}$ ]] || block+=$'\n'"  aur: $head"
  # shellcheck disable=SC2016
  close=$(printf 'To publish `%s` from %s, add the lines to [`packages/%s.yml`](https://github.com/%s/edit/%s/packages/%s.yml):\n\n```yaml\n%s\n```' \
    "$next" "$from" "$pkg" "${GITHUB_REPOSITORY:?}" "$3" "$pkg" "$block")
  [[ -n "$commit" ]] || close="The run read no commit of the tag, so this issue cannot name the \`accept_moved\` that publishes \`$next\`."
  if [[ "$next" == "$version" ]]; then
    close="Rebuilds need an integer \`pkgrel\` of at most 18 digits, and the AUR has \`$version-$rel\`. Push a \`PKGBUILD\` with the upstream checksums and such a \`pkgrel\` to the AUR by hand."
    foot="The run that finds the upstream checksums in the AUR closes this issue."
  fi
  # shellcheck disable=SC2016
  printf 'Package: `%s`\nPublished version: `%s-%s`\nRun: %s\n\n%s\n\n```\nAUR:      %s\nUpstream: %s\n```\n\n%s\n\nAuto-created by update workflow. %s\n<!-- aur: %s -->\n' \
    "$pkg" "$version" "$rel" "$2" "$cause" "$aur_value" "$upstream_value" "$close" \
    "$foot" "$head"
}

# Print the counts of the compare of the recorded commit and the commit of the tag in the line of the package of
# status file $1 in _sources beside it, as 1 file, +1 -1, or nothing without both commits or without an answer
moved_compare_counts() {
  local dir="${1%/*}" pkg="${1##*/}" commit project old counts files plus minus
  commit=$(_line_field "$dir/_sources" "$pkg" 2)
  project=$(_line_field "$dir/_sources" "$pkg" 6)
  old=$(_line_field "$dir/_sources" "$pkg" 7)
  [[ -n "$commit" && -n "$old" && "$commit" != "$old" ]] || return 0
  # The API compares with the common ancestor, so only a commit ahead of the recorded one shows its whole difference
  counts=$(gh api "repos/$project/compare/$old...$commit" \
    --jq 'select(.status == "ahead") | [(.files | length), ([.files[].additions] | add // 0), ([.files[].deletions] | add // 0)] | @tsv' 2>/dev/null) ||
    return 0
  IFS=$'\t' read -r files plus minus <<<"$counts"
  [[ "$files" =~ ^[0-9]+$ && "$plus" =~ ^[0-9]+$ && "$minus" =~ ^[0-9]+$ ]] || return 0
  # The compare lists 300 files at most, and the lines of the others stay uncounted
  if ((files >= 300)); then
    printf '300 files or more\n'
  elif ((files == 1)); then
    printf '1 file, +%s -%s\n' "$plus" "$minus"
  else
    printf '%s files, +%s -%s\n' "$files" "$plus" "$minus"
  fi
}

# Print the commits by others under the push of status file $1, from the lines of its package in _others
# beside it: 20 at most, and the count of the rest, a lower bound for a list that aur_others cut
others_issue_list() {
  awk -F'\t' -v p="${1##*/}" -v max="$AUR_OTHERS_MAX" '
    $1 "" == p "" && ++n <= 20 { printf "%s  <%s>  %s  %s\n", substr($3, 1, 8), $4, $5, $6 }
    END { if (n > 20) printf "and %s%d more\n", (n < max + 0 ? "" : "at least "), n - 20 }' "${1%/*}/_others"
}

# Print the SHA-256 of the sorted hashes of the commits by others under the push of status file $1; the notice
# and its comments end with it in an HTML comment, which subjects in a code block cannot hold as a line of their own
others_key() {
  awk -F'\t' -v p="${1##*/}" '$1 "" == p "" { print $3 }' "${1%/*}/_others" | LC_ALL=C sort -u | sha256sum | cut -d ' ' -f 1
}

# Comment on the open notice of the commits by others for the push of status file $1 in run URL $2
others_comment() {
  local dir="${1%/*}" pkg="${1##*/}" release list key
  if ! release=$(_line_field "$dir/_others" "$pkg" 2); then
    log_err "Failed to read the version of $pkg from _others"
    return 1
  fi
  list=$(others_issue_list "$1") || return 1
  key=$(others_key "$1") || return 1
  # The backticks are Markdown code
  # shellcheck disable=SC2016
  printf 'Version %s of `%s` in %s builds on these commits by others in the AUR:\n\n%s\n\n<!-- others: %s -->\n' \
    "$(_code_span "$release")" "$pkg" "$2" "$(_code_block "$list" 60000)" \
    "$key"
}

# Comment on the open issue of the held update of status file $1 whose body names held version $2, or none, in
# run URL $3; the next runs read the new version from its last line
held_comment() {
  local version
  version=$(<"$1")
  version=${version#held: }
  # The backticks are Markdown code
  # shellcheck disable=SC2016
  printf 'The held version of `%s` changed%s to %s in %s.\n\n<!-- held: %s -->\n' \
    "${1##*/}" "${2:+ from $(_code_span "$2")}" "$(_code_span "$version")" "$3" "$version"
}

# Body of the issue of the commits by others under the push of status file $1, from the lines of its package in
# _others beside it, for run URL $2; names and subjects come from other people, so they go into a code block
others_issue_body() {
  local dir="${1%/*}" pkg="${1##*/}" release list key
  release=$(_line_field "$dir/_others" "$pkg" 2)
  list=$(others_issue_list "$1")
  key=$(others_key "$1")
  # The backticks are Markdown code
  # shellcheck disable=SC2016
  printf 'Package: `%s`\nPublished version: %s\nRun: %s\n\nThe AUR repository has commits by others since the last push of aurtomator, and this push builds on them:\n\n%s\n\nCommits signed by a key in `maintainers/` of this repository open no such issue: %s\n\nHistory: https://aur.archlinux.org/cgit/aur.git/log/?h=%s\n\nAuto-created by update workflow, which closes it with the next run.\n\n<!-- others: %s -->\n' \
    "$pkg" "$(_code_span "$release")" "$2" "$(_code_block "$list" 60000)" "$(_docs_url features/issues commits-of-others-in-the-aur)" "$pkg" \
    "$key"
}

# Print the comment on a notice that a run closes for the one of version $2 of package $1, given as the URL $3 of
# the run that opened it or as its number, #<n>
notice_close_comment() {
  local place="opened in $3"
  [[ "$3" != '#'* ]] || place=$3
  # The backticks are Markdown code around the package
  # shellcheck disable=SC2016
  printf 'The notice of version %s of `%s`, %s, replaces this one.\n' "$2" "$1" "$place"
}

# Print the comment for package $1 and run URL $2 on the notice of commits by others that a run closes
others_close_comment() {
  # The backticks are Markdown code around the package
  # shellcheck disable=SC2016
  printf 'No push of `%s` in %s builds on commits by others in the AUR.\n' "$1" "$2"
}

# Body of the issue of a failed package; the error holds text from upstream, so it goes into a
# code block. Args: $1=status file in .status/, named after the package, $2=URL of the run
failure_issue_body() {
  local status kind
  status=$(<"$1")
  kind="${status%%:*}"
  # The backticks are Markdown code around the package name
  # shellcheck disable=SC2016
  printf 'Package: `%s`\nStatus: %s\nRun: %s\n\n%s\n\nAuto-created by update workflow, which closes it when the package recovers.\n<!-- failure: %s -->\n' \
    "${1##*/}" "${kind//_/ }" "$2" "$(_code_block "${status#*: }")" "$(failure_key "$1")"
}

# Print the hash of status file $1 without the counts of curl, the messages of HTTP errors, the cut in front with its
# partial line, the path of a request that timed out and the mktemp names, so one error gives the same key in every run
failure_key() {
  sed -E '1{/^([a-z_]+: )?\[first [0-9]+ bytes cut\]$/{s//\1[first bytes cut]/;n;d}}
    /, a Cloudflare challenge, which only a browser passes$/!s/(: The requested URL returned error: [0-9]+), .*/\1/
    s/ after [0-9]+ (ms|milliseconds)/ after \1/g; s/ with [0-9]+ (out of [0-9]+ )?bytes received/ with bytes received/g
    s/ with [0-9]+ bytes (remaining|missing)/ with bytes \1/g
    s#^([a-z_]+: )?(https://[^/ ]+)[^ ]*: timed out after #\1\2: timed out after #
    s#\btmp\.[A-Za-z0-9]{10}/(download|imports|pyproject|rb-imports)\.[A-Za-z0-9]{6}\b#tmp.X/\1.X#g
    s/\btmp\.[A-Za-z0-9]{10}\b/tmp.X/g; s#/\.part\.[A-Za-z0-9]{6}\b#/.part.X#g' "$1" |
    sha256sum | cut -d ' ' -f 1
}

# Comment that gives the open failure issue of a package the error of status file $1, with its key
# after the error. Args: $1=status file in .status/, named after the package, $2=URL of the run
failure_comment() {
  local status kind
  status=$(<"$1")
  kind="${status%%:*}"
  printf 'Status: %s\nRun: %s\n\n%s\n<!-- failure: %s -->\n' "${kind//_/ }" "$2" "$(_code_block "${status#*: }")" "$(failure_key "$1")"
}

# Returns 0 when the text of an open failure issue on stdin, its body and then the comments of the
# workflow, holds another error than status file $1: its last key names its newest error
failure_changed() {
  local newest key
  newest=$(awk 'sub(/^<!-- failure: /, "") && sub(/ -->$/, "") && /^[0-9a-f]+$/ && length($0) == 64 { key = $0 } END { print key }')
  key=$(failure_key "$1") || key=""
  [[ "$newest" != "$key" ]]
}

# Comment on an issue that a run closes; the status can hold an error, so it goes into a code
# block. Args: $1=status file in .status/, named after the package, $2=URL of the run
close_comment() {
  local status
  status=$(<"$1")
  # The backticks are Markdown code around the package name
  # shellcheck disable=SC2016
  printf 'The status of `%s` in %s:\n\n%s\n' "${1##*/}" "$2" "$(_code_block "$status")"
}

# The packages of one host whose checks failed in a run share one issue from this
# count on, and so do those whose updates failed
HOST_ISSUE_MIN=5

# Print the host that the lines of _hosts on stdin give package $1: check-all.sh writes the package
# and the host of the request its failed check or update failed on, split by a tab
recorded_host() {
  LC_ALL=C awk -F'\t' -v p="$1" '$1 "" == p "" && NF == 2 && $2 ~ /^[a-z0-9.-]+$/ { h = $2 } END { if (h != "") print h }'
}

# Print the host of check_failed or update_failed status file $1 from _hosts beside it. The
# server writes part of the error, so a URL in the text names no host.
failure_host() {
  local status
  status=$(<"$1")
  if [[ "$status" == check_failed:* || "$status" == update_failed:* ]] && [[ -f "${1%/*}/_hosts" ]]; then
    recorded_host "${1##*/}" <"${1%/*}/_hosts"
  fi
}

# Print check or update, a host with HOST_ISSUE_MIN or more packages of status directory $1 whose
# check or update failed on it, and these packages, on a line split by spaces
failed_hosts() {
  local file host key status list
  local -A packages=()
  for file in "$1"/*; do
    [[ -f "$file" ]] || continue
    host=$(failure_host "$file")
    [[ -n "$host" ]] || continue
    status=$(head -c 14 -- "$file")
    key="update $host"
    [[ "$status" == update_failed: ]] || key="check $host"
    packages[$key]+=" ${file##*/}"
  done
  for key in "${!packages[@]}"; do
    read -ra list <<<"${packages[$key]}"
    if ((${#list[@]} >= HOST_ISSUE_MIN)); then
      printf '%s%s\n' "$key" "${packages[$key]}"
    fi
  done | LC_ALL=C sort
}

# Print the packages of status directory $1 whose update waits for a later run, a line each: publish leaves them
# the status of the check run, and prepare-batch.sh writes the last status for those past its deadline
waiting_updates() {
  local file status
  for file in "$1"/*; do
    [[ -f "$file" ]] || continue
    status=$(<"$file")
    case "$status" in
      "new_version: "* | "available_downgrade: "* | "new_build: "* | "arch_back: "* | "source_check: "* | \
        "update_failed: the prepare job had no time left for this package") printf '%s\n' "${file##*/}" ;;
    esac
  done
}

# Bodies of host issues stay within this many characters, under the 65536 that GitHub accepts
HOST_BODY_MAX=60000
# Errors in a host issue keep at least this many characters, or their package is only named
HOST_ERROR_MIN=500

# Print the issue body for host $2, run URL $3 and packages $4... of status directory $1, whose checks or
# updates failed. Errors share the room that the lines around them leave, and a line names the packages past it.
host_issue_body() {
  local dir="$1" host="$2" url="$3" head foot status entry share room cost i k n limit names="" kind
  local lead=$'\nThis issue has no room for the errors of '
  shift 3
  # In the C locale of the job containers, bash counts bytes
  local LC_ALL=C.UTF-8
  local -a pkgs=("$@") texts=() least=() prefix=(0) suffix=()
  n=$#
  status=$(head -c 14 -- "$dir/$1") || return 1
  kind=check
  [[ "$status" != update_failed: ]] || kind=update
  # The backticks are Markdown code around the host and the package names
  # shellcheck disable=SC2016
  head=$(printf 'Host: `%s`\nStatus: %s failed\nRun: %s' "$host" "$kind" "$url")$'\n'
  foot=$'\nAuto-created by update workflow, which closes it when fewer than '"$HOST_ISSUE_MIN"" packages of the host fail to $kind."$'\n'
  room=$((HOST_BODY_MAX - ${#head} - ${#foot}))
  for ((i = 0; i < n; i++)); do
    status=$(<"$dir/${pkgs[i]}")
    texts+=("${status#*: }")
    entry=$(_host_entry "${pkgs[i]}" "${texts[i]}" "$HOST_ERROR_MIN")$'\n'
    least+=("${#entry}")
    prefix+=($((prefix[i] + ${#entry})))
  done
  # The names in backticks and their separators, from each package to the last
  suffix[n]=0
  for ((i = n - 1; i >= 0; i--)); do
    suffix[i]=$((suffix[i + 1] + ${#pkgs[i]} + 4))
  done
  # The most packages whose errors fit beside the line that names all the others
  for ((k = n; k > 0; k--)); do
    cost=${prefix[k]}
    ((k == n)) || cost=$((cost + ${#lead} + suffix[k] + 6))
    ((cost > room)) || break
  done
  if ((k < n)); then
    names=$(_host_names $((room - prefix[k] - 1)) "${pkgs[@]:k}")$'\n'
  fi
  room=$((room - ${#names}))
  printf '%s' "$head"
  for ((i = 0; i < k; i++)); do
    # Each error gets its least size and an equal part of what the least sizes leave
    share=$((least[i] + (room - prefix[k] + prefix[i]) / (k - i)))
    limit=4000
    entry=$(_host_entry "${pkgs[i]}" "${texts[i]}" "$limit")$'\n'
    while ((${#entry} > share && limit > HOST_ERROR_MIN)); do
      limit=$((limit - ${#entry} + share))
      ((limit > HOST_ERROR_MIN)) || limit=$HOST_ERROR_MIN
      entry=$(_host_entry "${pkgs[i]}" "${texts[i]}" "$limit")$'\n'
    done
    printf '%s' "$entry"
    room=$((room - ${#entry}))
  done
  printf '%s%s' "$names" "$foot"
}

# Print the part of a host issue for package $1 with error $2, cut to its last $3 characters
_host_entry() {
  # shellcheck disable=SC2016
  printf '\nPackage: `%s`\n\n%s' "$1" "$(_code_block "$2" "$3")"
}

# Print the line that names packages $2... in at most $1 characters: as many names as fit, then
# the count of the others
_host_names() {
  local room="$1" lead=$'\nThis issue has no room for the errors of ' line count fits=0 sum=0 size i n
  shift
  local LC_ALL=C.UTF-8
  local -a list=("$@")
  n=$#
  # The names in backticks take their length and 2, a separator 2, and " and " 5
  size=$((${#lead} + 1))
  for ((i = 0; i < n; i++)); do
    sum=$((sum + ${#list[i]} + 2))
  done
  if ((size + sum + (n > 1 ? 2 * (n - 2) + 5 : 0) <= room)); then
    fits=$n
  else
    sum=0
    for ((i = 0; i < n; i++)); do
      sum=$((sum + ${#list[i]} + 2))
      # The count, as in " and 12 more packages", takes at most 31 characters
      ((size + sum + 2 * i + 31 <= room)) || break
      fits=$((i + 1))
    done
  fi
  line=""
  for ((i = 0; i < fits; i++)); do
    if ((i == 0)); then
      line="\`${list[i]}\`"
    elif ((i == n - 1)); then
      line+=" and \`${list[i]}\`"
    else
      line+=", \`${list[i]}\`"
    fi
  done
  if ((fits < n)); then
    count="$((n - fits)) packages"
    ((n - fits != 1)) || count="1 package"
    if ((fits > 0)); then
      line+=" and $((n - fits)) more ${count#* }"
    else
      line=$count
    fi
  fi
  printf '%s%s.' "$lead" "$line"
}

# Print the comment for host $2 and run URL $3 on a host issue of failed checks or updates, $1, that a run closes
host_close_comment() {
  # The backticks are Markdown code around the host
  # shellcheck disable=SC2016
  printf 'Fewer than %s packages of `%s` failed to %s in %s.\n' "$HOST_ISSUE_MIN" "$2" "$1" "$3"
}

# Print the packages that the body or the comments of a host issue on stdin name, one per line, then "counted <n>"
# for those it counts without names; the errors sit in code blocks, whose lines name no package
host_named() {
  LC_ALL=C awk '
    # Prints the names in backticks of line $1 and returns the rest after them
    function names(line) {
      while (match(line, /`[^`]+`/)) {
        print substr(line, RSTART + 1, RLENGTH - 2)
        line = substr(line, RSTART + RLENGTH)
      }
      return line
    }
    fence != "" { if ($0 == fence) fence = ""; next }
    /^```+$/ { fence = $0; next }
    /^Package: `[^`]+`$/ { print substr($0, 11, length($0) - 11); next }
    /^(Checks|Updates) of `[^`]+`(, `[^`]+`)* fail on `[^`]+` too in / {
      line = substr($0, index($0, " of ") + 4)
      sub(/ fail on `[^`]+` too in .*$/, "", line)
      names(line)
      next
    }
    /^This issue has no room for the errors of / {
      line = names(substr($0, 42))
      if (match(line, /[0-9]+ (more )?packages?\.$/)) {
        split(substr(line, RSTART), count, " ")
        print "counted " count[1]
      }
    }'
}

# Print the comment for host $2 and run URL $3 on a host issue of failed checks or updates, $1, that the
# failed packages $5... join, and mark $4, the hash of the body the run read, when it is set
host_added_comment() {
  local host="$2" url="$3" mark="$4" names lead=Checks
  [[ "$1" != update ]] || lead=Updates
  shift 4
  # The backticks are Markdown code around the host and the package names
  # shellcheck disable=SC2016
  names=$(printf '`%s`, ' "$@")
  # shellcheck disable=SC2016
  printf '%s of %s fail on `%s` too in %s.\n' "$lead" "${names%, }" "$host" "$url"
  [[ -z "$mark" ]] || printf '\n<!-- body: %s -->\n' "$mark"
}

# Print the number, with $4 runs the run of its first Run line or -, and the title of each issue of label $1 in state $2,
# open by default, that the workflow opened at time $3 or later, or with $4 changed updated then; gh issue list stops at 1000
open_issues() {
  local since="" run=""
  if [[ -n "${3:-}" ]]; then
    [[ "$3" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || return 1
    [[ "${4:-}" == changed ]] || since=" and .created_at >= \"$3\""
  fi
  [[ "${4:-}" != runs ]] || run=' \([(.body // "") | match("(?:^|\n)Run: [^\n]*/actions/runs/([0-9]+)")][0].captures[0].string // "-")'
  gh api "repos/${GITHUB_REPOSITORY:?}/issues?labels=$1&state=${2:-open}${3:+&since=$3}&per_page=100" --paginate \
    --jq '.[] | select((.pull_request | not) and .user.login == "github-actions[bot]"'"$since"') | "\(.number)'"$run"' \(.title)"'
}

# Run gh with $@, an issue write, ISSUE_WRITE_PAUSE_MS after the last one, while ISSUE_WRITES counts at most
# ISSUE_WRITE_MAX writes and ISSUE_POINTS_KEEP GraphQL points stay; fail with 3 past these or GitHub limits
issue_write() {
  local count=0 last=0 points=- since=10 cost=1 now wait seconds err rc=0 pause=$((${ISSUE_WRITE_PAUSE_MS:-1000} * 1000))
  [[ ! -f "${ISSUE_WRITES:?}" ]] || read -r count last points since <"$ISSUE_WRITES" || true
  [[ "$count" =~ ^[0-9]+$ && "$last" =~ ^[0-9]+$ ]] || count=0 last=0
  [[ "$since" =~ ^[0-9]+$ ]] || since=10
  # Closes with a comment write the comment and the close
  [[ "$1 $2" != "issue close" || " $* " != *" --comment "* ]] || cost=2
  ((count + cost <= ${ISSUE_WRITE_MAX:-450})) || return 3
  # Each write takes about 3 points, and GET /rate_limit takes none
  if ((since >= 10)) || [[ ! "$points" =~ ^[0-9]+$ ]]; then
    points=$(gh api rate_limit --jq .resources.graphql.remaining 2>/dev/null) || points=-
    since=0
  fi
  if [[ "$points" =~ ^[0-9]+$ ]]; then
    if ((points - 3 < ${ISSUE_POINTS_KEEP:-100})); then
      printf '%s %s %s %s\n' "$count" "$last" "$points" "$since" >"$ISSUE_WRITES"
      return 3
    fi
    points=$((points - 3))
  fi
  now=${EPOCHREALTIME/[.,]/}
  wait=$((last + pause * cost - now))
  if ((wait > 0)); then
    printf -v seconds '%d.%06d' "$((wait / 1000000))" "$((wait % 1000000))"
    sleep "$seconds"
  fi
  printf '%s %s %s %s\n' "$((count + cost))" "${EPOCHREALTIME/[.,]/}" "${points:--}" "$((since + 1))" >"$ISSUE_WRITES"
  { err=$(gh "$@" 2>&1 >&3 3>&-); } 3>&1 || rc=$?
  [[ -z "$err" ]] || printf '%s\n' "$err" >&2
  # The next write reads the points again
  if ((rc != 0)) && [[ "${err,,}" == *"rate limit"* || "${err,,}" == *"submitted too quickly"* ]]; then
    printf '%s %s %s 10\n' "$((count + cost))" "${EPOCHREALTIME/[.,]/}" "${points:--}" >"$ISSUE_WRITES"
    return 3
  fi
  return "$rc"
}

# Print the body of the issue for failed packages $3 on, whose statuses are in directory $1, that the run $2
# had no writes left for; errors hold text of upstream, so each goes in a code span without backticks
grouped_issue_body() {
  local dir=$1 run=$2 name error entry head foot left items="" kept=0 LC_ALL=C.UTF-8 re=$'^\\[first [0-9]+ bytes cut\\]\n'
  shift 2
  head="The writes of the run to issues reached the limits of GitHub, so these packages failed without an issue of their own in $run. The log of its step Write the run summary holds the last 3900 bytes of each error."$'\n\n'
  foot=$'\nAuto-created by update workflow, which closes it once each of these packages recovered, has an issue of its own or has no YAML.\n'
  for name in "$@"; do
    error=$(<"$dir/$name") || error=""
    error=${error#*: }
    # Output of a tool can stand before the reason and its details after it, so the end shows
    [[ ! "$error" =~ $re ]] || error=${error#*$'\n'}
    error=${error//$'\n'/ / }
    error=${error//\`/\'}
    ((${#error} <= 200)) || error="...${error: -197}"
    # shellcheck disable=SC2016 # Markdown code, not expansions
    printf -v entry -- '- `%s`: `%s`\n' "$name" "$error"
    _issue_item_fits "$head$items$foot" "$entry" || break
    items+=$entry
    kept=$((kept + 1))
  done
  left=$(_issue_items_left $(($# - kept)) "the log of the step Write the run summary") || return 1
  printf '%s%s%s' "$head" "$items${left:+$left$'\n'}" "$foot"
}

# Succeed when item $2 fits in a body of HOST_BODY_MAX characters beside text $1 and the line of
# _issue_items_left; GitHub refuses a body past 65536 characters
_issue_item_fits() {
  local LC_ALL=C.UTF-8
  ((${#1} + ${#2} + 100 <= HOST_BODY_MAX))
}

# Print the line of the $1 packages that a body has no room for, which place $2 lists, and nothing for none
_issue_items_left() {
  (($1 == 0)) || printf -- '- and %s more packages, which %s lists\n' "$1" "$2"
}

# Print the body of the issue for the packages of requirements file $1, lines of a name and python or
# ruby, or nothing when it names none; the body holds no run, so an equal list gives an equal body
requirements_issue_body() {
  local line entry head foot pages="" items="" kept=0 left=0 LC_ALL=C.UTF-8 re=$'^([a-z0-9][a-z0-9.+_-]*)\t(python|ruby)$'
  head=$'The YAML of each package below names no source of its requirements, so the requires rules cannot read them and the check of its next version fails:\n\n'
  ! grep -qE $'^[a-z0-9][a-z0-9.+_-]*\tpython$' "$1" || pages=$(_docs_url features/update-alerts python-packages) || return 1
  ! grep -qE $'^[a-z0-9][a-z0-9.+_-]*\truby$' "$1" || pages+="${pages:+ and }$(_docs_url features/update-alerts gems)" || return 1
  foot=$'\nSee '"$pages"$'\n\nAuto-created by update workflow, which edits it when the list changes and closes it once no package is left.\n'
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ $re ]] || continue
    # shellcheck disable=SC2016 # Markdown code, not expansions
    case ${BASH_REMATCH[2]} in
      python) entry="- \`${BASH_REMATCH[1]}\`: its depends hold Python packages, so set \`python.pypi\`, \`python.pyproject\` or \`python: none\`"$'\n' ;;
      ruby) entry="- \`${BASH_REMATCH[1]}\`: its depends hold Ruby packages, so set \`ruby.gem\` or \`ruby: none\`"$'\n' ;;
    esac
    if ((left == 0)) && _issue_item_fits "$head$items$foot" "$entry"; then
      items+=$entry
      kept=$((kept + 1))
    else
      left=$((left + 1))
    fi
  done <"$1"
  ((kept > 0)) || return 0
  line=$(_issue_items_left "$left" "the run summary of the step Create issues") || return 1
  printf '%s%s%s' "$head" "$items${line:+$line$'\n'}" "$foot"
}

# Print the body of the issue of package $1, published at version $2 without
# the arches $3, for run URL $4
arch_issue_body() {
  # The backticks are Markdown code around the package, version and arches
  # shellcheck disable=SC2016
  printf 'Package: `%s`\nVersion: `%s`\nMissing arches: `%s`\nRun: %s\n\nThe release of this version has no archive for these arches, so the AUR package builds without them. Each run asks for the archives again and puts an arch back once its archive is out.\n\nAuto-created by update workflow, which closes it once no arch is left out.\n' "$1" "$2" "$3" "$4"
}

# Print the comment for package $1 and run URL $2 on an issue that a run closes since the YAML
# of the package is gone
retired_close_comment() {
  # The backticks are Markdown code around the path
  # shellcheck disable=SC2016
  printf '`packages/%s.yml` is gone as of %s.\n' "$1" "$2"
}

# Print the comment for package $1 and run URL $2 on an arch issue a run closes
arch_close_comment() {
  # The backticks are Markdown code around the package
  # shellcheck disable=SC2016
  printf 'No arch of `%s` is left out as of %s.\n' "$1" "$2"
}
