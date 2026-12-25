#!/usr/bin/env bash
#
# sums.sh - Checksums of the sources of a prepared update, computed as makepkg computes them
#
# Sourced by lib.sh, after common.sh and prepared.sh.

# The byte limits of one download and of all the downloads of one package
SOURCE_FILE_MAX=$((2 * 1024 * 1024 * 1024))
SOURCES_MAX=$((4 * 1024 * 1024 * 1024))
# The time limit of a fetch of every object of a repository
GIT_FETCH_SECONDS=600
# git archive reads the whole tree of a git source into memory before it writes a file
GIT_TREE_MAX=1000000

# Print the bytes a download may still take: what SOURCES_MAX leaves beside
# the downloads in directory $1, at most SOURCE_FILE_MAX
_download_left() {
  local used left
  used=$(du -sb -- "$1" | cut -f1) || return 1
  left=$((SOURCES_MAX - used))
  if ((left <= 0)); then
    log_err "The downloads of the package reach the budget of 4 GiB"
    return 1
  fi
  ((left < SOURCE_FILE_MAX)) || left=$SOURCE_FILE_MAX
  printf '%s\n' "$left"
}

# Print the path of the file makepkg hashes for a source, as get_protocol, get_filename and
# download_file of makepkg find it, and refuse a source makepkg would handle another way
# Args: $1=source entry of a .SRCINFO, $2=AUR repo, $3=download directory
_source_file() {
  local entry="$1" url="${1#*::}" name file download
  if [[ "$entry" == *::* ]]; then
    name="${entry%%::*}"
  else
    name="${entry##*/}"
  fi
  # makepkg reads lp: without :// as a bzr source. Over http or ftp the
  # network path would pick the file, and with it the checksum.
  if [[ -z "$name" || "$name" == */* || "$name" == . || "$name" == .. ]] ||
    [[ "$entry" == *://* && "${url%%://*}" != https ]] ||
    [[ "$entry" != *://* && "$entry" == *lp:* ]]; then
    log_err "Cannot check the checksum of $entry: only local files, https downloads and git sources over https are checked"
    return 1
  fi

  # makepkg takes a file of that name next to the PKGBUILD before it
  # downloads anything
  file="${2}/${name}"
  if [[ -e "$file" || -L "$file" ]]; then
    if [[ -L "$file" || ! -f "$file" ]]; then
      log_err "Source $entry is a symlink or not a regular file in the AUR repo"
      return 1
    fi
    if [[ "$entry" == *://* ]]; then
      download=$(_download_source "$url" "$3") || return 1
      if ! cmp -s -- "$file" "$download"; then
        log_err "The AUR repo holds a file $name that differs from the download of $url"
        return 1
      fi
    fi
  elif [[ "$entry" != *://* ]]; then
    log_err "Local source $entry is missing from the AUR repo"
    return 1
  else
    file=$(_download_source "$url" "$3") || return 1
  fi
  printf '%s\n' "$file"
}

# Print the path of the download of URL $1 in directory $2, which holds each URL once
_download_source() {
  local file left rc=0
  file="${2}/$(printf '%s' "$1" | sha256sum | cut -d' ' -f1)"
  if [[ ! -f "$file" ]]; then
    left=$(_download_left "$2") || return 1
    # Host memory counts the download under its host, and URLs whose host it cannot name go without it
    if url_host "$1" >/dev/null; then
      request_begin "$1" || return 1
    fi
    # Retried and with the cookie engine on, as makepkg does. The AUR copy picks the URL, so redirects stay
    # on https and size and stalls are bounded, those before the end of the TLS handshake by --connect-timeout
    curl -qgfsSL -b '' --retry 3 --retry-delay 3 --connect-timeout 60 --proto '=https' \
      --proto-redir '=https' --max-filesize "$left" --speed-limit 102400 \
      --speed-time 60 -o "$file" "$1" || rc=$?
    request_end "$rc"
    if ((rc != 0)); then
      rm -f "$file"
      if ((rc == 63 && left < SOURCE_FILE_MAX)); then
        log_err "The downloads of the package pass the budget of 4 GiB at $1"
      elif ((rc == 63)); then
        log_err "The download of $1 passes the limit of 2 GiB of one source"
      else
        log_err "Could not download $1"
      fi
      return 1
    fi
  fi
  printf '%s\n' "$file"
}

# Run git command $3... and end it when repo $1 takes more than $2 bytes of the disk or the command
# passes GIT_FETCH_SECONDS: ulimit -f caps each file alone, and dumb http writes a file per object
git_fetch_capped() (
  local repo=$1 max=$2 pid='' size
  # timeout runs the fetch in a process group of its own, which the timeout of a package and Ctrl+C
  # miss; this shell passes them on as TERM, since a background timeout ignores SIGINT
  trap 'kill "$pid" 2>/dev/null; trap - TERM; kill -TERM "$BASHPID"' TERM
  trap 'kill "$pid" 2>/dev/null; trap - INT; kill -INT "$BASHPID"' INT
  trap 'kill "$pid" 2>/dev/null; trap - HUP; kill -HUP "$BASHPID"' HUP
  timeout --kill-after=10 "$GIT_FETCH_SECONDS" "${@:3}" &
  pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    size=$(du -sB1 -- "$repo" 2>/dev/null | cut -f1) || size=0
    if ((${size:-0} > max)); then
      kill "$pid" 2>/dev/null
      wait "$pid" 2>/dev/null
      return 1
    fi
    sleep 1
  done
  wait "$pid" && return 0
  (($? != 124)) || log_err "The fetch timed out after $GIT_FETCH_SECONDS s"
  return 1
)

# Fetch every ref of URL $2 into repo $1, as the mirror clone of makepkg does, when a shallow fetch
# stopped short of the budget $4, and check that ref $3 names a commit; the git command is $5...
_git_full_fetch() {
  local size
  size=$(du -sb -- "$1" | cut -f1)
  ((size < $4 / 1024 * 1024)) || return 1
  git_fetch_capped "$1" "$4" "${@:5}" --no-tags "$2" '+refs/*:refs/*' && git -C "$1" cat-file -e "${3}^{commit}"
}

# Print the checksum makepkg computes for a git source at #tag= or #commit=: that of the tar
# archive of the ref, fetched alone, with export-subst and export-ignore off
# Args: $1=source entry of a .SRCINFO, $2=algorithm, $3=AUR repo, $4=download directory
_git_source_sum() {
  local entry="$1" url="${1#*::}" name fragment="" ref dir sum refspec left size rc=0
  local -a fetch
  local -x GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/etc/makepkg.d/gitconfig GIT_CONFIG_COUNT=0 GIT_CONFIG_PARAMETERS=''
  url="${url#git+}"
  if [[ "$url" == *#* ]]; then
    fragment="${url#*#}"
    fragment="${fragment%\?*}"
  fi
  url="${url%%#*}"
  url="${url%%\?*}"
  ref="${fragment##*=}"
  if [[ "$entry" == *::* ]]; then
    name="${entry%%::*}"
  else
    name="${url%/}"
    name="${name##*/}"
    name="${name%%.git*}"
  fi

  if [[ "${url%%://*}" != https ]]; then
    log_err "Cannot check the checksum of $entry: git sources are cloned over https only"
    return 1
  fi
  if [[ ! "${fragment%%=*}" =~ ^(tag|commit)$ || -z "$ref" || "$ref" == -* ]]; then
    log_err "Cannot check the checksum of $entry: makepkg hashes a git source only at a tag or commit"
    return 1
  fi
  # makepkg finds a short id in its full clone, and git fetch takes a full one only
  if [[ "${fragment%%=*}" == commit && ! "$ref" =~ ^([0-9a-fA-F]{40}|[0-9a-fA-F]{64})$ ]]; then
    log_err "Cannot check the checksum of $entry: git fetches a commit by its full id only"
    return 1
  fi
  if [[ -z "$name" || "$name" == */* || "$name" == . || "$name" == .. ]]; then
    log_err "Cannot check the checksum of $entry"
    return 1
  fi
  if [[ -e "${3}/${name}" || -L "${3}/${name}" ]]; then
    log_err "Cannot check the checksum of $entry: ${name} in the AUR repo takes the place of the clone in makepkg"
    return 1
  fi

  # The tar holds the tree and the commit, so one ref without its history
  # gives the checksum of a full clone
  dir="${4}/$(printf '%s#%s' "$url" "$fragment" | sha256sum | cut -d' ' -f1).git"
  # Deltas of a few bytes can make git allocate gigabytes at once, in each thread of
  # index-pack, and the budget refuses such a file only after the fetch
  local -x GIT_ALLOC_LIMIT=$SOURCE_FILE_MAX GIT_TERMINAL_PROMPT=0 GIT_ASKPASS='' \
    GIT_HTTP_LOW_SPEED_LIMIT=102400 GIT_HTTP_LOW_SPEED_TIME=60
  if [[ ! -d "$dir" ]]; then
    left=$(_download_left "$4") || return 1
    GIT_ALLOC_LIMIT=$((left > 64 * 1024 * 1024 ? left : 64 * 1024 * 1024))
    refspec="$ref"
    [[ "${fragment%%=*}" != tag ]] || refspec="refs/tags/${ref}:refs/tags/${ref}"
    if ! git init -q --bare --template= --object-format=sha1 "$dir"; then
      rm -rf "$dir"
      log_err "Could not fetch ${fragment} of $url"
      return 1
    fi
    fetch=(git -c pack.threads=1 -c core.bigFileThreshold=16m -c fetch.unpackLimit=1
      -C "$dir" fetch -q)
    if url_host "$url" >/dev/null && ! git_request_begin "$url"; then
      rm -rf "$dir"
      return 1
    fi
    # The pack goes into one file under a size limit of the budget left, and a stall ends the
    # fetch as it ends a download; an ignored SIGXFSZ makes a write past the limit fail, no dump
    (trap '' XFSZ && ulimit -f "$((left / 1024))" && export GIT_ALLOW_PROTOCOL=https &&
      { "${fetch[@]}" --depth 1 --no-tags "$url" "$refspec" || _git_full_fetch "$dir" "$url" "$ref" "$left" "${fetch[@]}"; }) || rc=$?
    request_end "$rc"
    if ((rc != 0)); then
      size=$(du -sB1 -- "$dir" | cut -f1)
      if ((size >= left / 1024 * 1024 && left < SOURCE_FILE_MAX)); then
        log_err "The fetch of ${fragment} of $url passes the budget of 4 GiB of the package"
      elif ((size >= left / 1024 * 1024)); then
        log_err "The fetch of ${fragment} of $url passes the limit of 2 GiB of one source"
      else
        log_err "Could not fetch ${fragment} of $url"
      fi
      rm -rf "$dir"
      return 1
    fi
    if ! left=$(_download_left "$4" 2>/dev/null); then
      log_err "The fetch of ${fragment} of $url passes the budget of 4 GiB of the package"
      return 1
    fi
    if [[ "${fragment%%=*}" == tag ]] && ! git_tag_name_ok "$dir" "$ref" "$url"; then
      rm -rf "$dir"
      return 1
    fi
    # Packs of a few bytes can hold a large file or a tree of many, and the archive reads every file
    size=$(git -C "$dir" ls-tree -r -l "$ref" | awk -v max="$GIT_TREE_MAX" '
      NR > max { over = 1; exit }
      $2 == "blob" { s += $4 }
      END { if (over) exit 3; printf "%d", s }') || rc=$?
    if ((rc == 3)); then
      log_err "The tree of ${fragment} of $url holds more than $GIT_TREE_MAX files"
      rm -rf "$dir"
      return 1
    elif ((rc != 0)); then
      log_err "Could not list the files of ${fragment} of $url"
      rm -rf "$dir"
      return 1
    fi
    if ((size > left)); then
      if ((left < SOURCE_FILE_MAX)); then
        log_err "The files of ${fragment} of $url pass the budget of 4 GiB of the package"
      else
        log_err "The files of ${fragment} of $url pass the limit of 2 GiB of one source"
      fi
      rm -rf "$dir"
      return 1
    fi
    mkdir -p "${dir}/info"
    echo "* -export-subst -export-ignore" >"${dir}/info/attributes"
  fi
  if ! sum=$(git -c core.bigFileThreshold=16m -c core.abbrev=no -C "$dir" archive --format tar "$ref" | "${2}sum"); then
    log_err "Could not archive $ref of $url"
    return 1
  fi
  printf '%s\n' "${sum%% *}"
}

# Print the checksum makepkg computes for a source
# Args: $1=source entry of a .SRCINFO, $2=algorithm, $3=AUR repo, $4=download directory
_source_sum() {
  local proto="${1#*::}" file sum
  # check-all.sh names this download when the verify runs out of time
  if [[ "$1" == *://* && -n "${AURTOMATOR_DOWNLOAD_NOTE:-}" ]]; then
    printf '%s\n' "${1#*::}" >"$AURTOMATOR_DOWNLOAD_NOTE"
  fi
  proto="${proto%%://*}"
  if [[ "$1" == *://* && "${proto%%+*}" == git ]]; then
    _git_source_sum "$@"
    return
  fi
  file=$(_source_file "$1" "$3" "$4") || return 1
  sum=$("${2}sum" "$file") || return 1
  printf '%s\n' "${sum%% *}"
}

# Check each checksum of the prepared update against its source and the tag name of each git source at
# #tag=, since prepare runs PKGBUILD code; check_prepared_files ties the sources to the AUR copy first
# Args: $1=AUR repo, $2=prepared dir, $3=empty directory for the downloads, $4=file for the
#       key, the source and both checksums of a mismatch, split by tabs
# Returns: 0 when every checksum and tag name matches, 1 otherwise (reason on stderr)
verify_prepared_sums() {
  # The checks before it read the prepared files in the C locale, where U+2003 is no space
  local -x LC_ALL=C
  local aur_dir="$1" prepared="$2" downloads="$3" moved="${4:-}"
  local -A srcinfo=() pkgbuild=() tag_checked=()
  local -a lines=() sum_lines keys=() sums=() sources=() skipped=()
  local line key value algo i actual text

  # mapfile, as check_prepared_srcinfo reads it: a last line without a
  # newline counts
  mapfile -t lines <"${prepared}/.SRCINFO"
  for line in "${lines[@]}"; do
    [[ "$line" == *" = "* ]] || continue
    split_first "$line" " = " key value
    [[ "$key" =~ ^[[:space:]]* ]]
    key=${key:${#BASH_REMATCH[0]}}
    if [[ "$key" =~ ^source(_[A-Za-z0-9_]+)?$ ||
      "$key" =~ ^(ck|md5|sha1|sha224|sha256|sha384|sha512|b2)sums(_[A-Za-z0-9_]+)?$ ]]; then
      srcinfo[$key]+="${value}"$'\n'
    fi
  done

  text=$(_pkgbuild_parts "${prepared}/PKGBUILD") || return 1
  text=$(grep $'^SUMVAL\t' <<<"$text") || (($? == 1)) || return 1
  text_lines sum_lines "$text"
  for line in "${sum_lines[@]}"; do
    IFS=$'\t' read -r _ key value <<<"$line"
    [[ -n "${pkgbuild[$key]+set}" ]] || keys+=("$key")
    pkgbuild[$key]+="${value}"$'\n'
  done

  for key in "${!srcinfo[@]}"; do
    if [[ "$key" == *sums* && -z "${pkgbuild[$key]+set}" ]]; then
      log_err "Prepared '.SRCINFO' lists ${key}, the 'PKGBUILD' does not"
      return 1
    fi
  done

  for key in "${keys[@]}"; do
    if [[ "${srcinfo[$key]:-}" != "${pkgbuild[$key]}" ]]; then
      log_err "Prepared 'PKGBUILD' and '.SRCINFO' differ in ${key}"
      return 1
    fi
    algo="${key%%sums*}"
    # Each value ends in a line break, which the here-string puts back
    sums=() sources=()
    value=${pkgbuild[$key]}
    [[ -z "$value" ]] || mapfile -t sums <<<"${value%$'\n'}"
    value=${srcinfo[source${key#*sums}]:-}
    [[ -z "$value" ]] || mapfile -t sources <<<"${value%$'\n'}"
    if [[ "${#sums[@]}" -ne "${#sources[@]}" ]]; then
      log_err "Prepared '.SRCINFO' has ${#sums[@]} ${key} for ${#sources[@]} sources"
      return 1
    fi
    for i in "${!sums[@]}"; do
      if [[ "${sums[$i]}" == "SKIP" ]]; then
        skipped+=("${sources[$i]}")
        continue
      fi
      actual=$(_source_sum "${sources[$i]}" "$algo" "$aur_dir" "$downloads") || return 1
      if [[ "${sums[$i],,}" != "$actual" ]]; then
        log_err "${key} of ${sources[$i]} is ${sums[$i]}, the source has ${actual}"
        [[ -z "$moved" ]] || printf '%s\t%s\t%s\t%s\n' "$key" "${sources[$i]}" "${sums[$i]}" "$actual" >"$moved"
        return 1
      fi
      # The checksum of a git source includes the check of its tag name
      tag_checked[${sources[$i]}]=1
    done
  done
  for value in "${skipped[@]}"; do
    git_source_tagged "$value" && [[ -z "${tag_checked[$value]+set}" ]] || continue
    git_tag_check "$value" "$downloads/tag" || return 1
    tag_checked[$value]=1
  done
  return 0
}
