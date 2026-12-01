#!/usr/bin/env bash
#
# pkgbuild.sh - Checks of a PKGBUILD for update-pkg.sh; all but warn_maintainer_line and
# warn_epoch source it in a child bash. Sourced by lib.sh, after common.sh.

# === CHECKSUMS ===

# Print every checksum of PKGBUILD $1 as "<hash><TAB><source>", from each array makepkg
# knows, with and without an arch suffix, paired by index with source or source_<arch>
pkgbuild_checksums() {
  bash -c '
    source "$1" 2>/dev/null
    for arr in $(compgen -A variable | grep -E "^(ck|md5|sha1|sha224|sha256|sha384|sha512|b2)sums(_.+)?$"); do
      declare -n sums_ref="$arr"
      declare -n src_ref="source${arr#*sums}"
      for i in "${!sums_ref[@]}"; do
        printf "%s\t%s\n" "${sums_ref[$i]}" "${src_ref[$i]:-}"
      done
    done
  ' -- "$1" 2>/dev/null || true
}

# Succeeds when a checksum of PKGBUILD $1 is SKIP for a source other than a signature, a
# file name ending in .sig, .sign or .asc, which makepkg gives SKIP itself
has_skip_checksums() {
  pkgbuild_checksums "$1" | awk -F'\t' '
    { name = $2; sub(/::.*/, "", name) }
    $1 == "SKIP" && name !~ /\.(sig|sign|asc)$/ { found = 1 }
    END { exit !found }'
}

# Print each source of PKGBUILD $1 whose SKIP makepkg 7.1 would hash: all but a signature, an svn
# source, and a git, hg or bzr source without its pin (#commit= or #tag=, #tag= or #revision=, #revision=)
fixed_skip_sources() {
  pkgbuild_checksums "$1" | awk -F'\t' '
    BEGIN { pin["git"] = "^(commit|tag)$"; pin["hg"] = "^(tag|revision)$"; pin["bzr"] = "^revision$" }
    $1 != "SKIP" { next }
    { name = $2; sub(/::.*/, "", name) }
    name ~ /\.(sig|sign|asc)$/ { next }
    {
      url = $2
      sub(/^[^:]*::/, "", url)
      proto = url
      if (!sub(/:\/\/.*/, "", proto)) { print $2; next }
      sub(/\+.*/, "", proto)
      if (proto !~ /^(bzr|git|hg|svn)$/) { print $2; next }
      key = url
      if (!sub(/^[^#]*#/, "", key)) next
      sub(/=.*/, "", key)
      if ((proto in pin) && key ~ pin[proto]) print $2
    }'
}

# Succeeds when a remote source of PKGBUILD $1, one with ://, has a real checksum
has_remote_hash() {
  pkgbuild_checksums "$1" | awk -F'\t' '
    $1 != "SKIP" && $2 ~ /:\/\// { found = 1 }
    END { exit !found }'
}

# === PKGBUILD AUDIT ===

# Succeeds when pkgver() of PKGBUILD $1, as declare -f prints it, holds only cd lines and one
# printf or echo of $pkgver, ${pkgver} or pkgver with its dash replaced, as streamrip has it
pkgver_prints_pkgver() {
  local body
  body=$(bash -c 'source "$1" 2>/dev/null; declare -f pkgver' -- "$1" 2>/dev/null) || return 1
  awk '
    NR <= 2 || /^}$/ { next }
    { sub(/^ +/, ""); sub(/;$/, "") }
    /^cd [^;&|]+( \|\| (return|exit))?$/ { next }
    /^(printf|echo) "?\$(pkgver|\{pkgver(\/\/?-\/[^}]*)?\})"?$/ { prints++; next }
    { other = 1 }
    END { exit !(prints == 1 && !other) }
  ' <<<"$body"
}

# Warn about epoch $1, which pacman compares before pkgver
warn_epoch() {
  log_warn "PKGBUILD sets epoch=${1}: an update keeps it, and current holds the version without it."
  log_warn "  pacman does not install a downgrade over the newer version unless epoch is raised by hand."
}

# Audit PKGBUILD $1 for strategy $2 before an update
# Returns: 0 when it passes, 1 for a blocking finding, 2 for warnings alone
audit_pkgbuild() {
  local pkgbuild="$1"
  local strategy="${2:-}"
  local warnings=0
  local fatals=0

  # pkgver() blocks every strategy but git-latest and github-nightly, unless it only prints
  # pkgver; bash finds the function under any header form it accepts
  if bash -c 'source "$1" 2>/dev/null; declare -F pkgver >/dev/null' -- "$pkgbuild"; then
    if [[ "$strategy" != "git-latest" && "$strategy" != "github-nightly" ]] && ! pkgver_prints_pkgver "$pkgbuild"; then
      log_err "BLOCKED: pkgver() function detected with strategy '$strategy'."
      log_err "  pkgver() computes version at build time, sed replacement is meaningless."
      log_err "  Drop pkgver() so that sed sets pkgver, or use 'git-latest' for a package built from git."
      fatals=$((fatals + 1))
    fi
  fi

  # Real hashes of remote sources make update-pkg.sh run updpkgsums, which would hash a SKIP
  # that makepkg does not write itself; local files of the AUR repo keep their hash
  local -a fixed
  mapfile -t fixed < <(fixed_skip_sources "$pkgbuild")
  if ((${#fixed[@]} > 0)) && has_remote_hash "$pkgbuild"; then
    log_err "BLOCKED: 'SKIP' checksums mixed with real hashes for remote sources."
    log_err "  'updpkgsums' runs for the real hashes and would turn the 'SKIP' of these sources into a hash, which the check of the prepared files refuses:"
    printf '    %s\n' "${fixed[@]}" >&2
    log_err "  Run 'updpkgsums' once and push the 'PKGBUILD' with these hashes to the AUR, see https://aurtomator.dev/supported-packages/#mixed-skip-and-real-checksums-blocked"
    fatals=$((fatals + 1))
  fi

  # Patches in source=() warn
  local source_entries
  source_entries=$(bash -c 'source "$1" 2>/dev/null; printf "%s\n" "${source[@]}"' -- "$pkgbuild" 2>/dev/null || true)
  if grep -qE '\.(patch|diff)$' <<<"$source_entries"; then
    log_warn "PKGBUILD has patches in source=(). May fail on new versions."
    warnings=$((warnings + 1))
  fi

  # Epochs warn, since pacman compares them before pkgver
  local epoch
  epoch=$(bash -c 'source "$1" 2>/dev/null; printf "%s" "${epoch:-}"' -- "$pkgbuild" 2>/dev/null || true)
  if [[ -n "$epoch" && "$epoch" != 0 ]]; then
    warn_epoch "$epoch"
    warnings=$((warnings + 1))
  fi

  if [[ "$fatals" -gt 0 ]]; then
    return 1
  fi
  if [[ "$warnings" -gt 0 ]]; then
    return 2
  fi
  return 0
}

# Succeeds when every http URL of source and source_<arch> of PKGBUILD $1 answers with a file
# and no HTML page; $2 names the arches whose arrays it skips
validate_source_urls() {
  local pkgbuild="$1"
  local errors=0

  # makepkg sets CARCH from makepkg.conf, which on x86_64 and aarch64 is what
  # uname -m prints, and a PKGBUILD may build a URL from it
  local urls
  urls=$(CARCH="${CARCH:-$(uname -m)}" bash -c '
    source "$1" 2>/dev/null
    for arr in source $(compgen -A variable | grep "^source_"); do
      [[ " $2 " != *" ${arr#source_} "* ]] || continue
      declare -n ref="$arr"
      for s in "${ref[@]}"; do
        url="${s##*::}"
        [[ "$url" == http* ]] && [[ "$url" != git+* ]] && echo "$url"
      done
    done
  ' -- "$pkgbuild" "${2:-}" 2>/dev/null || true)

  [[ -z "$urls" ]] && return 0

  while IFS= read -r url; do
    [[ -z "$url" ]] && continue

    # The server chooses the headers, and bash evaluates an operand of -ge as arithmetic,
    # where an array subscript runs a command
    local response http_code content_type
    # The PKGBUILD names http and https sources, and curl follows redirects to ftp unless told otherwise
    response=$(curl --globoff -sIL -o /dev/null -w '%{http_code} %{content_type}' \
      --max-time 10 --max-redirs 5 --proto '=http,https' --proto-redir '=http,https' "$url" 2>/dev/null) || {
      log_warn "Source URL unreachable: $url"
      errors=$((errors + 1))
      continue
    }
    read -r http_code content_type <<<"$response"
    content_type="${content_type%%;*}"
    content_type="${content_type//[[:space:]]/}"
    content_type="${content_type,,}"

    if [[ ! "$http_code" =~ ^[0-9]{3}$ ]]; then
      log_err "Source URL returned no HTTP status: $url"
      errors=$((errors + 1))
      continue
    fi

    if ((10#$http_code >= 400)); then
      log_err "Source URL returned HTTP $http_code: $url"
      errors=$((errors + 1))
      continue
    fi

    if [[ "$content_type" == "text/html" ]]; then
      log_err "Source URL returns HTML instead of binary/archive: $url"
      errors=$((errors + 1))
    fi
  done <<<"$urls"

  if [[ "$errors" -gt 0 ]]; then
    return 1
  fi
  return 0
}

# Succeeds when every http URL of source_$2 of PKGBUILD $1, as makepkg builds
# it for that arch, answers a HEAD request with a file
arch_answers() {
  local url urls
  urls=$(CARCH="$2" bash -c '
    source "$1" 2>/dev/null
    declare -n ref="source_$2"
    for s in "${ref[@]}"; do
      url="${s##*::}"
      [[ "$url" == http* ]] && [[ "$url" != git+* ]] && echo "$url"
    done
  ' -- "$1" "$2" 2>/dev/null || true)
  while IFS= read -r url; do
    [[ -z "$url" ]] || probe_url "$url" || return 1
  done <<<"$urls"
}

# Check the checksums and file signatures of the PKGBUILD in directory $1 with keyring $2 for each
# arch after them; makepkg --verifysource checks the sources of CARCH alone, any keeps makepkg.conf
verify_sources() {
  local dir="$1" ring="$2" arch
  shift 2
  if (($# == 0)); then
    log_err "The 'PKGBUILD' lists no arch to check the signatures of"
    return 1
  fi
  for arch; do
    if [[ "$arch" == any ]]; then
      (cd "$dir" && GNUPGHOME="$ring" makepkg --verifysource) || return 1
    else
      (cd "$dir" && GNUPGHOME="$ring" CARCH="$arch" makepkg --verifysource --ignorearch) || return 1
    fi
  done
}

# Warn when PKGBUILD $1 has no # Maintainer: line
warn_maintainer_line() {
  local pkgbuild="$1"
  if ! grep -q '^# Maintainer:' "$pkgbuild" 2>/dev/null; then
    log_warn "PKGBUILD is missing '# Maintainer:' line (AUR convention)"
  fi
}
