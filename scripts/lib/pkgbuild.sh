#!/usr/bin/env bash
#
# pkgbuild.sh - Checks of a PKGBUILD for update-pkg.sh; all but makepkg_conf_silent,
# warn_maintainer_line and warn_epoch source it in a child bash. Sourced by lib.sh, after common.sh.

# Fails when a makepkg.conf prints text, which makepkg writes into .SRCINFO and into the checksums for updpkgsums.
# makepkg.conf reads the path of makepkg in $0
makepkg_conf_silent() {
  local out
  out=$(bash -c "set +eu; source /usr/share/makepkg/util/config.sh && load_makepkg_config" /usr/bin/makepkg 2>/dev/null) || true
  [[ -n "$out" ]] || return 0
  log_err "'makepkg.conf' prints text that would go into 'PKGBUILD' and '.SRCINFO': ${out%%$'\n'*}"
  return 1
}

# Run bash script $2 with PKGBUILD $1 as its $1 and $3... after it, under what makepkg sets before it sources
# the file: its directory, startdir and the settings of makepkg.conf, such as CARCH, without the text that one prints
with_pkgbuild() {
  (cd -P -- "$(dirname -- "$1")" && startdir=$PWD bash -c '
    set +eu
    source /usr/share/makepkg/util/config.sh && load_makepkg_config >&2 || exit
    '"$2" -- "./${1##*/}" "${@:3}")
}

# === CHECKSUMS ===

# Print every checksum of PKGBUILD $1 as "<hash><TAB><source>", from each array makepkg
# knows, with and without an arch suffix, paired by index with source or source_<arch>
pkgbuild_checksums() {
  with_pkgbuild "$1" '
    source "$1" 2>/dev/null
    for arr in $(compgen -A variable | grep -E "^(ck|md5|sha1|sha224|sha256|sha384|sha512|b2)sums(_.+)?$"); do
      declare -n sums_ref="$arr"
      declare -n src_ref="source${arr#*sums}"
      for i in "${!sums_ref[@]}"; do
        printf "%s\t%s\n" "${sums_ref[$i]}" "${src_ref[$i]:-}"
      done
    done
  ' 2>/dev/null || true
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

# Succeeds when PKGBUILD $1 sets no source under the CARCH of this machine and of each of its arches;
# fails for a file that bash cannot source
pkgbuild_without_sources() {
  with_pkgbuild "$1" '
    arches=$(source "$1" >/dev/null && printf "%s\n" "${arch[@]}") || exit 1
    for CARCH in "$CARCH" $arches; do
      (
        source "$1" >/dev/null
        for arr in $(compgen -A variable | grep -E "^source(_.+)?$"); do
          declare -n src_ref="$arr"
          [[ -z "${src_ref[*]}" ]] || exit 1
        done
      ) || exit 1
    done
  ' 2>/dev/null
}

# Succeeds when pkgver() of PKGBUILD $1, as declare -f prints it, holds only cd lines to a word of text, $name and
# ${name}, and one printf or echo of $pkgver, ${pkgver} or pkgver with its dash replaced, as streamrip has it
pkgver_prints_pkgver() {
  local body
  body=$(with_pkgbuild "$1" 'source "$1" 2>/dev/null; declare -f pkgver' 2>/dev/null) || return 1
  awk '
    NR <= 2 || /^}$/ { next }
    { sub(/^ +/, ""); sub(/;$/, "") }
    /^cd ([A-Za-z0-9\/._+@:"-]|\$[A-Za-z_][A-Za-z0-9_]*|\$\{[A-Za-z_][A-Za-z0-9_]*\})+( \|\| (return|exit))?$/ { next }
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

  if ! with_pkgbuild "$pkgbuild" :; then
    log_err "The settings of makepkg cannot be read, so the PKGBUILD cannot be checked"
    return 1
  fi

  # pkgver() blocks every strategy but git-latest and github-nightly, unless it only prints
  # pkgver; bash finds the function under any header form it accepts
  if with_pkgbuild "$pkgbuild" 'source "$1" 2>/dev/null; declare -F pkgver >/dev/null'; then
    if [[ "$strategy" != "git-latest" && "$strategy" != "github-nightly" ]] && ! pkgver_prints_pkgver "$pkgbuild"; then
      log_err "BLOCKED: pkgver() function detected with strategy '$strategy'."
      log_err "  pkgver() computes version at build time, sed replacement is meaningless."
      log_err "  Drop pkgver() so that sed sets pkgver, or use 'git-latest' for a package built from git."
      fatals=$((fatals + 1))
    fi
  fi

  # updpkgsums fails on a PKGBUILD without sources
  if pkgbuild_without_sources "$pkgbuild"; then
    log_err "BLOCKED: the 'PKGBUILD' has no sources."
    log_err "  aurtomator updates no packages without sources, such as metapackages: update this one by hand and delete its YAML, see https://aurtomator.dev/supported-packages/#packages-without-sources-blocked"
    fatals=$((fatals + 1))
  fi

  # Real hashes of remote sources make update-pkg.sh run updpkgsums, which would hash a SKIP
  # that makepkg does not write itself; local files of the AUR repo keep their hash
  local -a fixed
  output_lines fixed fixed_skip_sources "$pkgbuild" || return 1
  if ((${#fixed[@]} > 0)) && has_remote_hash "$pkgbuild"; then
    log_err "BLOCKED: 'SKIP' checksums mixed with real hashes for remote sources."
    log_err "  'updpkgsums' runs for the real hashes and would turn the 'SKIP' of these sources into a hash, which the check of the prepared files refuses:"
    printf '    %s\n' "${fixed[@]}" >&2
    log_err "  Run 'updpkgsums' once and push the 'PKGBUILD' with these hashes to the AUR, see https://aurtomator.dev/supported-packages/#mixed-skip-and-real-checksums-blocked"
    fatals=$((fatals + 1))
  fi

  # Patches in source=() warn, by the name before :: or at the end of the URL, before its query
  local source_entries
  source_entries=$(with_pkgbuild "$pkgbuild" 'source "$1" 2>/dev/null; printf "%s\n" "${source[@]}"' 2>/dev/null || true)
  if grep -qE '\.(patch|diff)([?#].*|::.*)?$' <<<"$source_entries"; then
    log_warn "PKGBUILD has patches in source=(). May fail on new versions."
    warnings=$((warnings + 1))
  fi

  # Epochs warn, since pacman compares them before pkgver
  local epoch
  epoch=$(with_pkgbuild "$pkgbuild" 'source "$1" 2>/dev/null; printf "%s" "${epoch:-}"' 2>/dev/null || true)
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

# Print version $1 with every digit changed, and the hex letters of a commit hash after its last + too;
# the fixed text of pkgver_format $2 stays. Fails when the version does not fit the format
_probe_version() {
  local LC_ALL=C part="$1" prefix="" suffix="" hash="" hash_re='^g?[0-9a-f]{7,40}$'
  if [[ -n "$2" ]]; then
    part=$(_unformat_version "$1" "$2")
    [[ -n "$part" ]] || return 1
    prefix="${2%%"%s"*}" suffix="${2#*"%s"}"
  fi
  if [[ "$part" == *+* && "${part##*+}" =~ $hash_re ]]; then
    hash=$(tr 0123456789abcdef 1234567890bcdefa <<<"${part##*+}") || return 1
    part="${part%+*}+"
  fi
  part=$(tr 0123456789 1234567898 <<<"$part") || return 1
  printf '%s\n' "$prefix$part$hash$suffix"
}

# The probe of audit_version_parts, with the same arguments
# Returns: 1 when the probe says nothing about the PKGBUILD, 0 otherwise
_probe_version_parts() {
  local aur="$1" copy="$2" dash="$3" format="$4" asset_var="$5"
  local version probe printed text reason entry asset=""
  for entry in PKGBUILD .SRCINFO; do
    [[ -f "$aur/$entry" && ! -L "$aur/$entry" ]] || return 1
  done
  version=$(srcinfo_pkgver "$aur/.SRCINFO") && [[ -n "$version" ]] || return 1
  probe=$(_probe_version "$version" "$format") || return 1
  [[ "$probe" != "$version" ]] || return 0
  # The probe version goes into a sed replacement
  aur_pkgver_ok "$version" 2>/dev/null || return 1
  if [[ -n "$asset_var" ]]; then
    asset=$(_asset_line_value "$aur/PKGBUILD" "$asset_var" "AUR 'PKGBUILD'" 2>/dev/null) || return 1
  fi

  mkdir "$copy" || return 1
  for entry in "$aur"/* "$aur"/.[!.]*; do
    [[ "$entry" != "$aur/.git" && (-e "$entry" || -L "$entry") ]] || continue
    cp -a -- "$entry" "$copy/" || return 1
  done
  sed -i "s/^pkgver=.*/pkgver=${probe}/; s/^pkgrel=.*/pkgrel=1/" "$copy/PKGBUILD" || return 1
  (cd "$copy" && SRCDEST="$PWD" makepkg --printsrcinfo) >"$copy.printed" 2>/dev/null || return 1
  printed=$(srcinfo_pkgver "$copy.printed") && [[ "$printed" == "$probe" ]] || return 1

  local -x LC_ALL=C
  # Files of another version have other checksums
  awk '/^[ \t]*(ck|md5|sha1|sha224|sha256|sha384|sha512|b2)sums(_[A-Za-z0-9_]+)? = [0-9a-fA-F]+$/ {
      if (!sub(/ = 0/, " = 1")) sub(/ = [^0]/, " = 0")
    }
    { print }' "$copy.printed" >"$copy.SRCINFO" || return 1
  text=$(_pkgbuild_text "$aur/PKGBUILD" "$asset_var") || return 1
  if ! reason=$(check_prepared_srcinfo "$text" "$aur/.SRCINFO" "$copy.SRCINFO" "$probe" "$dash" "$format" 1 "$asset" "$asset" 2>&1); then
    log_warn "Verify would stop an update to '$probe', a version with every digit of '$version' changed: $(_shown_line "${reason#"❌  "}")"
  fi
}

# Warn when verify would stop an update of AUR copy $1 that changes every digit of the version, tried in
# new directory $2; $3 to $5 are pkgver_dash, pkgver_format and asset_var. Failed probes stop no update
audit_version_parts() {
  (_probe_version_parts "$@") ||
    log_info "The audit could not try the 'PKGBUILD' at another version, so it does not check the parts of the version"
  return 0
}

# Succeeds when every http URL of source and source_<arch> of PKGBUILD $1 answers with a file
# and no HTML page; $2 names the arches whose arrays it skips
validate_source_urls() {
  local pkgbuild="$1"
  local errors=0

  local urls
  urls=$(with_pkgbuild "$pkgbuild" '
    source "$1" 2>/dev/null
    for arr in source $(compgen -A variable | grep "^source_"); do
      [[ " $2 " != *" ${arr#source_} "* ]] || continue
      declare -n ref="$arr"
      for s in "${ref[@]}"; do
        url="${s##*::}"
        [[ "$url" == http* ]] && [[ "$url" != git+* ]] && echo "$url"
      done
    done
  ' "${2:-}" 2>/dev/null || true)

  [[ -z "$urls" ]] && return 0

  while IFS= read -r url; do
    [[ -z "$url" ]] && continue

    # The server chooses the headers, and bash evaluates an operand of -ge as arithmetic,
    # where an array subscript runs a command
    local response http_code content_type
    # The PKGBUILD names http and https sources, and curl follows redirects to ftp unless told otherwise
    response=$(url_answer "$url" http,https) || {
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
  urls=$(CARCH="$2" with_pkgbuild "$1" '
    source "$1" 2>/dev/null
    declare -n ref="source_$2"
    for s in "${ref[@]}"; do
      url="${s##*::}"
      [[ "$url" == http* ]] && [[ "$url" != git+* ]] && echo "$url"
    done
  ' "$2" 2>/dev/null || true)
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
      (cd "$dir" && GNUPGHOME="$ring" makepkg --verifysource --nosign) || return 1
    else
      (cd "$dir" && GNUPGHOME="$ring" CARCH="$arch" makepkg --verifysource --nosign --ignorearch) || return 1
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
