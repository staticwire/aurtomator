#!/usr/bin/env bash
# arch.sh - Versions without the archive of some arches, see https://aurtomator.dev/features/missing-arches/
# Sourced by lib.sh, after prepared.sh.

# Succeeds when package file $1 lets a version go out without some arches
missing_arch_allowed() {
  local allow dash
  allow=$(pkg_bool "$1" .allow_missing_arch) && dash=$(pkgver_dash "$1") || return 1
  [[ "$allow" != false && "$dash" != drop ]]
}

# Print the version of the value $1 of an arch_back or arch_added status, a
# version and arch names; fails for a value of another form
arch_status_version() {
  [[ "$1" == *" "* && "${1#* }" =~ ^[a-z0-9_]+( [a-z0-9_]+)*$ ]] || return 1
  validate_pkgver "${1%% *}" 2>/dev/null || return 1
  printf '%s\n' "${1%% *}"
}

# Succeeds for a list of arches that can be out: names separated by single
# spaces, or none, and never x86_64, which a version cannot go out without
arch_list_ok() {
  [[ -z "$1" || ("$1" =~ ^[a-z0-9_]+( [a-z0-9_]+)*$ && " $1 " != *" x86_64 "*) ]]
}

# Succeeds for the arches $1 and the start $2 of the wait of a line of _arches,
# each of which may be empty; a start after now would hold the wait for good
arch_record_ok() {
  local now
  arch_list_ok "$1" || return 1
  [[ -n "$2" ]] || return 0
  valid_time "$2" && now=$(date -u +%Y-%m-%dT%H:%M:%SZ) && [[ ! "$2" > "$now" ]]
}

# Print the arches out of line $1 of _arches for version $2; fails for a line of
# another form or of another version
arch_record_out() {
  local record=$'^[^\t]*\t([^\t]*)\t([^\t]*)\t([^\t]*)(\t[0-9a-f]{40})?$' version first second
  [[ "$1" =~ $record ]] || return 1
  version=${BASH_REMATCH[1]}
  first=${BASH_REMATCH[2]}
  second=${BASH_REMATCH[3]}
  if [[ "$version" != "$2" ]] || ! arch_record_ok "$first" "$second"; then
    return 1
  fi
  printf '%s\n' "$first"
}

# Print the arches of the list $1 that the list $2 does not name
arch_minus() {
  local arch rest=""
  local -a arches
  read -ra arches <<<"$1"
  for arch in "${arches[@]}"; do
    [[ " $2 " == *" $arch "* ]] || rest+="${rest:+ }$arch"
  done
  printf '%s\n' "$rest"
}

# Write arch_wait of package file $1 for version $2 since $3, with the AUR commit $4 and the
# arches $5 it waits for when given; a later run of that wait adds the arches it finds missing
set_arch_wait() {
  local commit="${4:-}" waits="${5:-}" waited added version since
  version=$(pkg_get "$1" '.arch_wait.version // ""') || return 1
  since=$(pkg_get "$1" '.arch_wait.since // ""') || return 1
  if [[ "$version" == "$2" && "$since" == "$3" ]]; then
    [[ -n "$commit" && -n "$waits" ]] || return 0
    waited=$(pkg_get "$1" '.arch_wait.arches // ""') || return 1
    added=$(arch_minus "$waits" "$waited")
    [[ -n "$added" ]] || return 0
    waits="$waited${waited:+ }$added"
    # The commit stays that of the AUR head at the start of the wait
    commit=$(pkg_get "$1" '.arch_wait.commit // ""') || return 1
    commit="${commit:-$4}"
  fi
  if [[ -n "$commit" && -n "$waits" ]]; then
    VERSION="$2" SINCE="$3" COMMIT="$commit" ARCHES="$waits" \
      yq -i '.arch_wait = {"version": strenv(VERSION), "since": strenv(SINCE), "commit": strenv(COMMIT), "arches": strenv(ARCHES)}' "$1"
  else
    VERSION="$2" SINCE="$3" yq -i '.arch_wait = {"version": strenv(VERSION), "since": strenv(SINCE)}' "$1"
  fi
}

# Succeeds when PKGBUILD $1 assigns source_$2, and returns 2 when the read fails; an arch without one
# was dropped by the maintainer and has nothing to come back with
pkgbuild_assigns_source() {
  local -x LC_ALL=C
  local text
  text=$(sed -E 's/(^|[[:space:]])#.*//' "$1") || return 2
  grep -qE "(^|;)[[:space:]]*source_$2[+]?=" <<<"$text"
}

# Write the arch state of package file $1 after an update to the arch words $2 that leaves out
# the arches $3 of AUR commit $4, with PKGBUILD $5; a published version needs no wait, unless $6 keeps it
arch_state_after() {
  local arch listed empty has_wait rc
  local -a keys=() out_arches
  listed=$(pkg_get "$1" '.arch_out // {} | keys | .[]') || return 1
  [[ -z "$listed" ]] || mapfile -t keys <<<"$listed"
  for arch in "${keys[@]}"; do
    [[ "$arch" =~ ^[a-z0-9_]+$ ]] || continue
    # Arches out that the PKGBUILD has no source_<arch> for cannot come back
    rc=0
    pkgbuild_assigns_source "$5" "$arch" || rc=$?
    ((rc < 2)) || return 1
    if ((rc == 1)) || [[ " $2 " == *" $arch "* ]]; then
      ARCH="$arch" yq -i 'del(.arch_out[strenv(ARCH)])' "$1"
    fi
  done
  read -ra out_arches <<<"$3"
  for arch in "${out_arches[@]}"; do
    ARCH="$arch" COMMIT="$4" yq -i '.arch_out[strenv(ARCH)] = strenv(COMMIT)' "$1"
  done
  empty=$(pkg_get "$1" 'has("arch_out") and (.arch_out | length) == 0') || return 1
  [[ "$empty" != true ]] || yq -i 'del(.arch_out)' "$1"
  [[ -z "${6:-}" ]] || return 0
  has_wait=$(pkg_get "$1" 'has("arch_wait")') || return 1
  [[ "$has_wait" != true ]] || yq -i 'del(.arch_wait)' "$1"
}

# Print the arches of arch_out of package file $1 that the arches $2 do not
# name, separated by spaces
arches_back() {
  local arch back="" listed
  listed=$(pkg_get "$1" '.arch_out // {} | keys | .[]') || return 1
  while IFS= read -r arch; do
    [[ -n "$arch" && " $2 " != *" $arch "* ]] || continue
    back+="${back:+ }$arch"
  done <<<"$listed"
  printf '%s\n' "$back"
}

# Print the arch values of the pkgbase section of .SRCINFO $1, in order
srcinfo_arches() {
  awk '/^pkgname = /{exit} /^\tarch = /{print substr($0, 9)}' "$1"
}

# Print the arches of the list $2 that .SRCINFO $1 builds, as check-arch.sh
# needs of the commit of an arch in arch_out
srcinfo_built() {
  local arch built="" listed
  local -a arches
  listed=" $(srcinfo_arches "$1" | tr '\n' ' ') " || return 1
  read -ra arches <<<"$2"
  for arch in "${arches[@]}"; do
    [[ "$listed" != *" $arch "* ]] || built+="${built:+ }$arch"
  done
  printf '%s\n' "$built"
}

# Print the arches of arch_wait of package file $1 that HEAD of AUR clone $2 lacks, $3 holding
# the arches of HEAD and $4 its PKGBUILD, and that the commit of arch_wait builds, then that commit
wait_out() {
  local -x LC_ALL=C
  local commit arches out arch srcinfo kept="" rc
  local -a built
  commit=$(pkg_get "$1" '.arch_wait.commit // ""') || return 1
  arches=$(pkg_get "$1" '.arch_wait.arches // ""') || return 1
  if [[ ! "$commit" =~ ^[0-9a-f]{40}$ ]] || ! arch_list_ok "$arches"; then
    return 0
  fi
  # git exits with 1 for a commit the clone lacks, and with 128 when it cannot tell
  rc=0
  git -C "$2" cat-file -e "$commit" 2>/dev/null || rc=$?
  ((rc < 2)) || return 1
  ((rc == 0)) || return 0
  out=$(arch_minus "$arches" "$3 x86_64")
  srcinfo=$(git -C "$2" show "${commit}:.SRCINFO") || return 1
  out=$(srcinfo_built /dev/stdin "$out" <<<"$srcinfo") || return 1
  # Arches that HEAD dropped together with their source_<arch> stay dropped
  read -ra built <<<"$out"
  for arch in "${built[@]}"; do
    rc=0
    pkgbuild_assigns_source "$4" "$arch" || rc=$?
    ((rc < 2)) || return 1
    ((rc == 1)) || kept+="${kept:+ }$arch"
  done
  [[ -z "$kept" ]] || printf '%s\n%s\n' "$kept" "$commit"
}

# Print each line of .SRCINFO $1 that belongs to arch $2, after the header of its
# section and a tab: its arch line and every key that ends in _$2
srcinfo_arch_lines() {
  awk -v a="$2" '/^(pkgbase|pkgname) = / { section = $0 }
    $0 == "\tarch = " a || match($0, "^\t[a-z0-9]+_" a " = ") { print section "\t" $0 }' "$1"
}

# Print the value of the first line of key $2 in .SRCINFO $1, at any indent
srcinfo_value() {
  awk -F' = ' -v key="$2" '$1 ~ "^[ \t]*" key "$" { print substr($0, length($1) + 4); exit }' "$1"
}

# Print the pkgver of .SRCINFO $1
srcinfo_pkgver() {
  srcinfo_value "$1" pkgver
}

# Fails for pkgver $1 of an AUR .SRCINFO, which co-maintainers write, that validate_pkgver
# refuses or that starts with +. Empty ones pass, and _bump_version then changes nothing.
aur_pkgver_ok() {
  if [[ -n "$1" ]] && { ! validate_pkgver "$1" 2>/dev/null || [[ "$1" == +* ]]; }; then
    log_err "The AUR '.SRCINFO' has pkgver = $(_shown_line "$1"), which aurtomator does not take"
    return 1
  fi
}

# Print the words of the one top-level arch=(...) line of PKGBUILD $1, one a line. Returns: 1 for any
# other arch line or a word that is no plain arch name, 2 when the read fails
pkgbuild_arch_words() {
  # Under a UTF-8 locale grep leaves out a line with a byte that is no UTF-8
  local -x LC_ALL=C
  local line_re='^arch=\(([^)]*)\)[[:space:]]*$' word_re="^'([a-z0-9_]+)'$|^\"([a-z0-9_]+)\"$|^([a-z0-9_]+)$"
  local word text
  local -a arch_lines arch_tokens arch_names=()
  text=$(grep -E '^[[:space:]]*arch\+?=' "$1") || (($? == 1)) || return 2
  text_lines arch_lines "$text"
  if ((${#arch_lines[@]} != 1)) || [[ ! "${arch_lines[0]}" =~ $line_re ]]; then
    return 1
  fi
  read -ra arch_tokens <<<"${BASH_REMATCH[1]}"
  for word in "${arch_tokens[@]}"; do
    [[ "$word" =~ $word_re ]] || return 1
    arch_names+=("${BASH_REMATCH[1]}${BASH_REMATCH[2]}${BASH_REMATCH[3]}")
  done
  ((${#arch_names[@]} > 0)) || return 1
  printf '%s\n' "${arch_names[@]}"
}

# Print an arch line of the words $2... in the quoting of the first word of
# arch line $1, which prepare writes and verify and publish expect
arch_line() {
  local quote="" out="" word
  case "${1#arch=(}" in
    \'*) quote="'" ;;
    \"*) quote='"' ;;
  esac
  for word in "${@:2}"; do
    out+="${out:+ }${quote}${word}${quote}"
  done
  printf 'arch=(%s)\n' "$out"
}

# Print the words $1 with arch $2 after the last of the words $3 that stands
# before it and is in $1, or first; words are separated by spaces
arch_order() {
  local before="" word
  local -a present reference ordered=()
  read -ra present <<<"$1"
  read -ra reference <<<"$3"
  if [[ " $1 " == *" $2 "* ]]; then
    printf '%s\n' "$1"
    return 0
  fi
  for word in "${reference[@]}"; do
    [[ "$word" != "$2" ]] || break
    [[ " $1 " != *" $word "* ]] || before=$word
  done
  [[ -n "$before" ]] || ordered=("$2")
  for word in "${present[@]}"; do
    ordered+=("$word")
    [[ "$word" != "$before" ]] || ordered+=("$2")
  done
  printf '%s\n' "${ordered[*]}"
}

# Print the arches of arch_out of package file $3 that $2 and $4 do not name,
# and write the PKGBUILD and .SRCINFO of each commit in repo $1 to $5/<arch>/
arch_refs() {
  local arch commit back="" listed
  local -a out_arches
  listed=$(arches_back "$3" "$4") || return 1
  read -ra out_arches <<<"$listed"
  for arch in "${out_arches[@]}"; do
    [[ " $2 " != *" $arch "* ]] || continue
    commit=$(ARCH="$arch" yq -r '.arch_out[strenv(ARCH)]' "$3")
    if [[ ! "$arch" =~ ^[a-z0-9_]+$ ]] || [[ ! "$commit" =~ ^[0-9a-f]{40}$ ]] || ! mkdir -p "$5/$arch" ||
      ! git -C "$1" cat-file blob "$commit:PKGBUILD" >"$5/$arch/PKGBUILD" 2>/dev/null ||
      ! git -C "$1" cat-file blob "$commit:.SRCINFO" >"$5/$arch/.SRCINFO" 2>/dev/null; then
      log_err "The commit of 'arch_out.$arch' is not in the AUR repo: $commit"
      return 1
    fi
    back+="${back:+ }$arch"
  done
  printf '%s\n' "$back"
}

# Print the words $1 without the arches of list $2 that $3 does not keep, and
# with each arch of $4 back at the place its commit in $5/<arch>/ gives it
arch_update_words() {
  local arch words="" listed
  local -a old_words back_words
  read -ra old_words <<<"$1"
  read -ra back_words <<<"$4"
  for arch in "${old_words[@]}"; do
    [[ " $2 " == *" $arch "* && " $3 " != *" $arch "* ]] || words+="${words:+ }$arch"
  done
  for arch in "${back_words[@]}"; do
    listed=$(srcinfo_arches "$5/$arch/.SRCINFO" | tr '\n' ' ') || return 1
    words=$(arch_order "$words" "$arch" "$listed") || return 1
  done
  printf '%s\n' "$words"
}

# Print the arch words prepared PKGBUILD $3 must have with the arches out $5 of
# package file $4, if not those of $2 of AUR repo $1; arch_refs fills $6
prepared_arch_words() {
  # Under a UTF-8 locale grep leaves out a line with a byte that is no UTF-8
  local -x LC_ALL=C
  local text back kept="" arch words
  local -a aur_words new_words=()
  if ! text=$(pkgbuild_arch_words "$2"); then
    log_err "'--arch-out' needs one 'arch=(...)' line of plain arch names in the 'PKGBUILD', see https://aurtomator.dev/features/missing-arches/#the-pkgbuild"
    return 1
  fi
  mapfile -t aur_words <<<"$text"
  back=$(arch_refs "$1" "${aur_words[*]}" "$4" "$5" "$6") || return 1
  if text=$(pkgbuild_arch_words "$3"); then
    mapfile -t new_words <<<"$text"
  fi
  # prepare keeps an arch of the list whose archives answer
  for arch in "${aur_words[@]}"; do
    [[ " $5 " != *" $arch "* || " ${new_words[*]} " != *" $arch "* ]] || kept+="${kept:+ }$arch"
  done
  words=$(arch_update_words "${aur_words[*]}" "$5" "$kept" "$back" "$6")
  [[ "$words" == "${aur_words[*]}" ]] || printf '%s\n' "$words"
}

# Check the arches $3 that come back in prepared dir $2 against their commits in
# $1/<arch>/; $4 to $8 are version, pkgver_dash, pkgver_format, asset_var, asset
check_arches_back() {
  local arch ref sums new_sums parts old_ver old_up="" new_up="" old_asset="" text i old new key old_key new_key old_val new_val ok want arch_words
  local -a back_arches ref_lines new_lines
  read -ra back_arches <<<"$3"
  for arch in "${back_arches[@]}"; do
    ref="$1/$arch"
    parts=$(_pkgbuild_parts "$ref/PKGBUILD") && sums=$(_arch_sum_arrays "$parts" "$arch" keep) &&
      parts=$(_pkgbuild_parts "$2/PKGBUILD") && new_sums=$(_arch_sum_arrays "$parts" "$arch" keep) || return 1
    if [[ "$new_sums" != "$sums" ]]; then
      log_err "Prepared 'PKGBUILD' puts $arch back with other checksum arrays than the commit of 'arch_out.$arch'"
      return 1
    fi
    old_ver=$(srcinfo_pkgver "$ref/.SRCINFO") || return 1
    aur_pkgver_ok "$old_ver" || return 1
    if [[ -n "${6:-}" ]]; then
      old_up=$(_unformat_version "$old_ver" "$6")
      new_up=$(_unformat_version "$4" "$6")
    fi
    [[ -z "${7:-}" ]] || old_asset=$(_plain_value "$ref/PKGBUILD" "$7") || return 1
    text=$(_pkgbuild_text "$ref/PKGBUILD" "${7:-}") || return 1
    arch_words="$(_srcinfo_arch_words "$ref/.SRCINFO") $arch" || return 1
    output_lines ref_lines srcinfo_arch_lines "$ref/.SRCINFO" "$arch" || return 1
    output_lines new_lines srcinfo_arch_lines "$2/.SRCINFO" "$arch" || return 1
    if ((${#ref_lines[@]} != ${#new_lines[@]})); then
      log_err "Prepared '.SRCINFO' has ${#new_lines[@]} lines of $arch, the commit of 'arch_out.$arch' has ${#ref_lines[@]}"
      return 1
    fi
    # Each line is that of the commit in its section, with the version replaced
    # as in any update
    for i in "${!ref_lines[@]}"; do
      old="${ref_lines[$i]#*$'\t'}"
      new="${new_lines[$i]#*$'\t'}"
      split_first "$old" " = " old_key old_val
      split_first "$new" " = " new_key new_val
      key="${old_key#$'\t'}"
      ok=true
      want="$old"
      if [[ "$key" =~ ^(ck|md5|sha1|sha224|sha256|sha384|sha512|b2)sums_ ]]; then
        [[ "$old_val" == SKIP ]] || want="${old_key} = a checksum"
        if [[ "$new_key" != "$old_key" ]] || ! { [[ "$new_val" == SKIP && "$old_val" == SKIP ]] ||
          [[ "$new_val" =~ ^[0-9a-fA-F]+$ && "$old_val" != SKIP ]]; }; then
          ok=false
        fi
      elif [[ "$text" == *"$old_val"* ]]; then
        [[ "$new" == "$old" ]] || ok=false
      else
        want=$(_bump_version "$old" "$old_ver" "$4" "$old_up" "$new_up" "$arch_words")
        _bumped_line "$old" "$new" "$old_ver" "$4" "$old_up" "$new_up" "${5:-}" "$old_asset" "${8:-}" "$arch_words" || ok=false
      fi
      [[ "${new_lines[$i]%%$'\t'*}" == "${ref_lines[$i]%%$'\t'*}" ]] || ok=false
      if [[ "$ok" == false ]]; then
        log_err "Prepared '.SRCINFO' puts $arch back with ${new#$'\t'} in ${new_lines[$i]%%$'\t'*}, expected ${want#$'\t'} in ${ref_lines[$i]%%$'\t'*}"
        return 1
      fi
    done
  done
  return 0
}

# Print the https URLs of source_$2 of .SRCINFO $1 with version $3 replaced by $4; $5 to $9 are the upstream
# versions, pkgver_dash and asset values. Fails on a dash form of the version that _bump_dash_form refuses
arch_urls() {
  local key=$'\tsource_'"$2"' = ' old="$3" new="$4" dash="$7" url urls arch_words
  arch_words="$(_srcinfo_arch_words "$1") $2" || return 1
  urls=$(awk -v k="$key" 'index($0, k) == 1 { print substr($0, length(k) + 1) }' "$1") || return 1
  while IFS= read -r url; do
    url="${url#*::}"
    [[ "$url" == https://* ]] || continue
    [[ -z "$8" ]] || url=$(_replace_asset "$url" "$8" "$9" "$arch_words")
    url=$(_bump_dash_form "$url" "${5:-$old}" "${6:-$new}" "$dash" "$arch_words") || return 1
    _bump_version "$url" "$old" "$new" "$5" "$6" "$arch_words"
  done <<<"$urls"
}

# Print line $1 with each asset value $2 replaced by $3; percent codes and arch names $4 with a letter stay, so
# value 2 leaves %2F and 7 leaves armv7h, and a value that starts where a shorter arch name starts is replaced
_replace_asset() {
  local rest="$1" out="" word kept
  local -a words=() names=()
  read -ra words <<<"$4"
  for word in "${words[@]}"; do
    [[ "$word" != *[A-Za-z]* ]] || names+=("$word")
  done
  while [[ -n "$rest" ]]; do
    if [[ "$rest" == %[[:xdigit:]][[:xdigit:]]* ]]; then
      out+="${rest:0:3}"
      rest="${rest:3}"
      continue
    fi
    kept=""
    for word in "${names[@]}"; do
      if [[ "$rest" == "$word"* ]] && ((${#word} > ${#kept})); then
        kept="$word"
      fi
    done
    if [[ "$rest" == "$2"* ]] && ((${#2} >= ${#kept})); then
      out+="$3"
      rest="${rest:${#2}}"
    elif [[ -n "$kept" ]]; then
      out+="$kept"
      rest="${rest:${#kept}}"
    else
      out+="${rest:0:1}"
      rest="${rest:1}"
    fi
  done
  printf '%s\n' "$out"
}

# Returns 0 when URL $1 answers HEAD, or GET of byte 0 after HEAD 403 or 405, or GET without a range after
# 416 of that, with a file, 1 for 404,
# 410 or HTML, 2 without a status, 3 for another status of 400 or more, which PROBE_CODE then holds
# shellcheck disable=SC2034
probe_url() {
  local response code type
  PROBE_CODE=""
  request_begin "$1" || return 2
  response=$(url_answer "$1" https) || {
    request_end 2
    return 2
  }
  request_end
  read -r code type <<<"$response"
  type="${type%%;*}"
  type="${type//[[:space:]]/}"
  # The server chooses the status line, and (( )) would run a subscript
  [[ "$code" =~ ^[1-5][0-9]{2}$ ]] || return 2
  [[ "$code" != 404 && "$code" != 410 ]] || return 1
  # 429 and 5xx tell nothing about the archive, and their error pages are HTML
  if ((10#$code >= 400)); then
    PROBE_CODE=$code
    request_failed "$1"
    return 3
  fi
  if [[ "${type,,}" == text/html ]]; then
    return 1
  fi
}
