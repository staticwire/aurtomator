#!/usr/bin/env bash
#
# pgp.sh - The keyring of the upstream signatures of a PKGBUILD with validpgpkeys, built from the
# keys/pgp files of its AUR repository and from keyservers, and the checks of the tags of git sources

# Keyservers in the order they are asked; the first answer that holds a key ends its round
PGP_SERVERS=(keyserver.ubuntu.com keys.openpgp.org openpgp.circl.lu pgpkeys.eu)
# Servers that time out or fail with an answer other than a 404 in the update of this package
PGP_DROPPED=()
# Fingerprints of primary keys: 40 uppercase hex digits for v4 keys, 64 for v5 and v6 keys
PGP_FPR_RE='([0-9A-F]{40}|[0-9A-F]{64})'

# Print the URL that asks keyserver $1 for the key of fingerprint $2
pgp_server_url() {
  case "$1" in
    keys.openpgp.org) printf 'https://keys.openpgp.org/vks/v1/by-fingerprint/%s\n' "$2" ;;
    *) printf 'https://%s/pks/lookup?op=get&options=mr&search=0x%s\n' "$1" "$2" ;;
  esac
}

# gpg in batch mode on keyring $1, the rest its arguments
_pgp_gpg() {
  local home="$1"
  shift
  gpg --homedir "$home" --batch --no-tty --quiet "$@"
}

# Run git with gpg on the keyring of GNUPGHOME as its one signature check, no gpg output in a log and UTF-8 as its
# encoding: X.509 and SSH signatures fail with no line on stderr, as gpgsm trusts the certificate inside one
pgp_git() {
  git -c gpg.openpgp.program=gpg -c gpg.x509.program=false -c gpg.ssh.program="$AURTOMATOR_DIR/scripts/lib/ssh-keygen-stub.sh" \
    -c gpg.ssh.allowedSignersFile=/dev/null -c log.showSignature=false -c i18n.logOutputEncoding=UTF-8 "$@"
}

# Make keyring directory $1; gpg.conf keeps gpg, makepkg and git from starting a gpg-agent for it.
# Fails with the error of gpg when gpg cannot use it, so that callers do not blame a key.
_pgp_ring() {
  { [[ -d "$1" ]] || mkdir -m 0700 -- "$1"; } && printf 'no-autostart\n' >"$1/gpg.conf" || return 1
  _pgp_gpg "$1" --list-keys >/dev/null && return 0
  log_err "gpg cannot use its keyring, see its error above"
  return 1
}

# Succeeds when keyring $1 holds a key whose primary fingerprint is $2
_pgp_has() {
  _pgp_gpg "$1" --with-colons --list-keys "$2" 2>/dev/null |
    awk -F: -v f="$2" '$1 == "pub" { want = 1; next }
      $1 == "fpr" && want { if ($10 == f) found = 1; want = 0 } END { exit !found }'
}

# Succeeds when keyring $1 holds one key alone, of primary fingerprint $2
_pgp_only() {
  _pgp_gpg "$1" --with-colons --list-keys 2>/dev/null |
    awk -F: -v f="$2" '$1 == "pub" { keys++; want = 1; next }
      $1 == "fpr" && want { if ($10 == f) found = 1; want = 0 } END { exit !(found && keys == 1) }'
}

# Print the export of the key of fingerprint $2 from keyring $1, as export-pkgbuild-keys writes it,
# or with export options $3
_pgp_export() {
  _pgp_gpg "$1" --armor --export --export-options "${3:-export-minimal}" "$2"
}

# Import into keyring $1 the key of fingerprint $2 from file $3 alone, through scratch keyring $4: self-signatures
# only, exported with options $5, export-minimal by default. Fails unless $3 holds that key and no other.
pgp_take() {
  rm -rf -- "$4"
  _pgp_ring "$4" || return 1
  _pgp_gpg "$4" --import-options self-sigs-only --import "$3" 2>/dev/null || true
  _pgp_only "$4" "$2" || return 1
  _pgp_export "$4" "$2" "${5:-}" | _pgp_gpg "$1" --import-options self-sigs-only --import 2>/dev/null &&
    _pgp_has "$1" "$2"
}

# Ask the keyservers in turn for the key of fingerprint $2 and take the first answer that holds it
# into keyring $1; $3 is a directory for the answers
pgp_fetch() {
  local server answer code rc url
  for server in "${PGP_SERVERS[@]}"; do
    [[ " ${PGP_DROPPED[*]} " != *" $server "* ]] || continue
    answer="$3/$server-$2.asc"
    url=$(pgp_server_url "$server" "$2") || return 1
    rc=0
    code=$(curl -qgsL --proto '=https' --proto-redir '=https' --max-time 15 \
      --max-filesize 1048576 -A "$USER_AGENT" -o "$answer" -w '%{http_code}' \
      "$url" 2>/dev/null) || rc=$?
    # curl exits 63 for an answer above the size limit, which says nothing about the server
    ((rc != 63)) || continue
    if ((rc != 0)) || [[ "$code" != 200 && "$code" != 404 ]]; then
      log_warn "$server failed for the key $2 (HTTP ${code:-000}, curl exit $rc), so the update of this package asks it nothing more"
      PGP_DROPPED+=("$server")
      continue
    fi
    if [[ "$code" == 200 ]] && pgp_take "$1" "$2" "$answer" "$3/scratch"; then
      log_info "The key $2 comes from $server"
      return 0
    fi
  done
  return 1
}

# Print the version of the gpg of the run, the last word of the first line of gpg --version
pgp_version() {
  gpg --version | awk 'NR == 1 { print $NF }'
}

# Print keys/pgp/$2.asc of AUR clone $1 when it is a regular file under no link
pgp_aur_key_file() {
  local file="$1/keys/pgp/$2.asc"
  [[ ! -L "$1/keys" && ! -L "$1/keys/pgp" && ! -L "$file" && -f "$file" ]] || return 1
  printf '%s\n' "$file"
}

# Build keyring $1 for the fingerprints after $3 from keys/pgp/ of AUR clone $2 and the keyservers;
# directory $3 gets <fingerprint>.asc of each key whose export differs from its AUR copy or has none
pgp_collect() {
  local ring="$1" aur="$2" out="$3" work="$1.work" fpr copy found version
  shift 3
  for fpr in "$@"; do
    if [[ ! "$fpr" =~ ^${PGP_FPR_RE}$ ]]; then
      log_err "validpgpkeys holds ${fpr@Q}, which is no fingerprint of 40 or 64 uppercase hex digits, see $(_docs_url supported-packages sources-with-a-signature)"
      return 1
    fi
  done
  mkdir -p -- "$out" "$work" && _pgp_ring "$ring" && _pgp_ring "$work/aur" || return 1
  for fpr in "$@"; do
    copy=$(pgp_aur_key_file "$aur" "$fpr") || copy=""
    found=no
    if [[ -n "$copy" ]] && pgp_take "$ring" "$fpr" "$copy" "$work/scratch"; then
      found=yes
    elif [[ -n "$copy" ]]; then
      version=$(pgp_version) || return 1
      log_warn "gpg $version reads no key $fpr alone from keys/pgp/$fpr.asc of the AUR repository"
    fi
    if ((${#fpr} == 64)); then
      log_info "Keyservers hold no keys of 64-digit fingerprints, so the key $fpr comes from keys/pgp alone"
    elif pgp_fetch "$ring" "$fpr" "$work"; then
      found=yes
    fi
    if [[ "$found" != yes ]]; then
      log_warn "No source holds the key $fpr of validpgpkeys"
      continue
    fi
    _pgp_export "$ring" "$fpr" >"$work/final.asc" || return 1
    if [[ -n "$copy" ]] && pgp_take "$work/aur" "$fpr" "$copy" "$work/scratch" &&
      _pgp_export "$work/aur" "$fpr" | cmp -s - "$work/final.asc"; then
      continue
    fi
    cp -- "$work/final.asc" "$out/$fpr.asc" || return 1
  done
}

# Write to file $3 keys/pgp/$2.asc of the HEAD of AUR clone $1; fails when no regular file holds it
pgp_aur_copy() {
  local entry mode type sha
  entry=$(git -C "$1" ls-tree HEAD -- "keys/pgp/$2.asc") || return 1
  read -r mode type sha _ <<<"$entry"
  [[ "$mode" == 100* && "$type" == blob ]] || return 1
  git -C "$1" cat-file blob "$sha" >"$3"
}

# Print the key to commit for handed over file $3 of fingerprint $2: the export-minimal export of
# its merge with AUR copy $4, if any, in keyring $1; fails unless $3 holds that key alone
pgp_publish_key() {
  _pgp_ring "$1" || return 1
  pgp_take "$1" "$2" "$3" "$1.scratch" || return 1
  if [[ -n "${4:-}" ]]; then
    pgp_take "$1" "$2" "$4" "$1.scratch" || true
  fi
  _pgp_export "$1" "$2"
}

# Print each fingerprint after $1 whose key keyring $1 lacks
pgp_missing() {
  local ring="$1" fpr
  shift
  for fpr; do
    _pgp_has "$ring" "$fpr" || printf '%s\n' "$fpr"
  done
}

# Print the source entries of .SRCINFO $1, one a line
_pgp_sources() {
  sed -n 's/^[[:space:]]*source\(_[a-z0-9_]*\)\{0,1\} = //p' "$1"
}

# Print the git sources of .SRCINFO $1 that makepkg checks as signed: a query of signed, which
# makepkg reads after the first ? up to the last #
pgp_signed_sources() {
  local entry url query sources
  sources=$(_pgp_sources "$1") || return 1
  while IFS= read -r entry; do
    url=${entry#*::}
    [[ "$url" == *\?* ]] || continue
    query=${url#*\?}
    query=${query%#*}
    if [[ "$query" == signed && "$url" =~ ^(git\+|git://) ]]; then
      printf '%s\n' "$entry"
    fi
  done <<<"$sources"
}

# Print the sources of .SRCINFO $1 that makepkg checks as signature files, named *.sig, *.sign or *.asc
pgp_signature_files() {
  local entry sources
  sources=$(_pgp_sources "$1") || return 1
  while IFS= read -r entry; do
    case "${entry%%::*}" in
      *.sig | *.sign | *.asc) printf '%s\n' "$entry" ;;
    esac
  done <<<"$sources"
}

# Print why gpg status lines $1 fail the rules of makepkg for a signature from one of the keys of the
# fingerprints after it, and fail; NEWSIG is required, and the primary fingerprint of VALIDSIG counts
_pgp_status_check() {
  local type arg1 arg6 arg10 success=0 reason="" fingerprint="" fpr
  local status
  status=$(grep '^\[GNUPG:\] ' <<<"$1" || true)
  shift
  if [[ "$status" != *"[GNUPG:] NEWSIG"* ]]; then
    printf 'no signature found\n'
    return 1
  fi
  while read -r _ type arg1 _ _ _ _ arg6 _ _ _ arg10 _; do
    case "$type" in
      GOODSIG | EXPSIG | EXPKEYSIG) success=1 ;;
      REVKEYSIG) success=0 reason="public key $arg1 has been revoked" ;;
      BADSIG) success=0 reason="bad signature from public key $arg1" ;;
      ERRSIG)
        success=0 reason="error during signature verification"
        [[ "$arg6" != 9 ]] || reason="unknown public key $arg1"
        ;;
      VALIDSIG) fingerprint=${arg10:-$arg1} ;;
    esac
  done <<<"$status"
  if ((! success)); then
    printf '%s\n' "${reason:-error during signature verification}"
    return 1
  fi
  for fpr; do
    [[ "$fingerprint" != "$fpr" ]] || return 0
  done
  printf 'invalid public key %s\n' "$fingerprint"
  return 1
}

# Run command $1... under the limits of one source over https, with an ignored SIGXFSZ so that a write
# past the limit fails; git prints its errors in the C locale, which the check for dumb http reads
_pgp_fetch() {
  (trap '' XFSZ && ulimit -f "$((SOURCE_FILE_MAX / 1024))" &&
    export LC_ALL=C GIT_ALLOC_LIMIT=$SOURCE_FILE_MAX GIT_ALLOW_PROTOCOL=https && "$@")
}

# Split source entry $1 of git into its address, set in variable $2, and the ref after its #, set in
# variable $3, as makepkg reads them
_git_source_split() {
  local split_url=${1#*::} split_ref=""
  [[ "$split_url" != *#* ]] || split_ref=${split_url#*#}
  split_url=${split_url#git+}
  split_url=${split_url%%#*}
  printf -v "$2" '%s' "${split_url%%\?*}"
  printf -v "$3" '%s' "${split_ref%\?*}"
}

# Succeeds when source entry $1 is a git source at #tag=
git_source_tagged() {
  local url fragment
  [[ "${1#*::}" =~ ^(git\+|git://) ]] || return 1
  _git_source_split "$1" url fragment
  [[ "${fragment%%=*}" == tag ]]
}

# Print the git sources at #tag= of .SRCINFO $1
git_tagged_sources() {
  local entry sources
  sources=$(_pgp_sources "$1") || return 1
  while IFS= read -r entry; do
    ! git_source_tagged "$entry" || printf '%s\n' "$entry"
  done <<<"$sources"
}

# Fail when the object of tag $2 in git directory $1, fetched from URL $3, names another tag; lightweight
# tags name none. makepkg compares the names only when it extracts the source for a build
git_tag_name_ok() {
  local held
  local -x GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_COUNT=0 GIT_CONFIG_PARAMETERS=''
  if ! held=$(git --git-dir="$1" tag -l --format='%(tag)' -- "$2"); then
    log_err "Could not read the tag $2 of $3"
    return 1
  fi
  if [[ -n "$held" && "$held" != "$2" ]]; then
    log_err "The tag $2 of $3 holds the tag $held, and makepkg stops on such a forged tag"
    return 1
  fi
}

# Check the tag name of each git source at #tag= of .SRCINFO $1 in the clones of makepkg in directory $2
git_tag_names_ok() {
  local entry url fragment name
  local -a tagged
  output_lines tagged git_tagged_sources "$1" || return 1
  for entry in "${tagged[@]}"; do
    _git_source_split "$entry" url fragment
    if [[ "$entry" == *::* ]]; then
      name=${entry%%::*}
    else
      name=${url%/}
      name=${name##*/}
      name=${name%%.git*}
    fi
    git_tag_name_ok "$2/$name" "${fragment##*=}" "$url" || return 1
  done
}

# Fetch the tag of git source entry $1 without blobs into the new repo $2/clone
git_tag_fetch() {
  local entry="$1" work="$2" url fragment tag size
  _git_source_split "$entry" url fragment
  # makepkg takes the tag after the last =
  tag=${fragment##*=}
  if [[ "$url" != https://* ]]; then
    log_err "$entry: aurtomator fetches git tags over https alone, so use an https URL"
    return 1
  fi
  if [[ -z "$tag" || "$tag" == -* ]]; then
    log_err "$entry names no tag that git can fetch"
    return 1
  fi
  mkdir -p -- "$work" && rm -rf -- "$work/clone" || return 1
  # The fetch reads no git config of the user, as makepkg sets it for its clones
  local -x GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_COUNT=0 GIT_CONFIG_PARAMETERS='' \
    GIT_TERMINAL_PROMPT=0 GIT_ASKPASS='' \
    GIT_HTTP_LOW_SPEED_LIMIT=102400 GIT_HTTP_LOW_SPEED_TIME=60
  git init --quiet --bare --template= --object-format=sha1 -- "$work/clone" || return 1
  # The fetch names refs/tags/$tag, which clone --branch passes over for a branch of the same name.
  # Servers send any pack, whatever the filter asks, so it stops at 2 GiB for the pack and one object
  local refspec="+refs/tags/$tag:refs/tags/$tag"
  local -a fetch=(git -c pack.threads=1 -c core.bigFileThreshold=16m -c fetch.unpackLimit=1
    -C "$work/clone" fetch --quiet)
  if _pgp_fetch git_connected "${fetch[@]}" --depth 1 --filter=blob:none --no-tags -- "$url" "$refspec" \
    2>"$work/clone.err"; then
    return 0
  fi
  # Dumb http serves no shallow fetch, and the whole history of the tag goes into a new repo, as
  # in the mirror clone of makepkg
  if grep -qF 'dumb http transport does not support shallow capabilities' "$work/clone.err" &&
    rm -rf -- "$work/clone" && git init --quiet --bare --template= --object-format=sha1 -- "$work/clone" &&
    _pgp_fetch git_fetch_capped "$work/clone" "$SOURCE_FILE_MAX" "${fetch[@]}" --no-tags -- "$url" "$refspec" \
      2>>"$work/clone.err"; then
    return 0
  fi
  cat -- "$work/clone.err" >&2
  size=$(du -sB1 -- "$work/clone" | cut -f1)
  if ((size >= SOURCE_FILE_MAX)); then
    log_err "The fetch of the tag $tag of $url passes the limit of 2 GiB of one source"
  else
    log_err "Could not fetch the tag $tag of $url"
  fi
  return 1
}

# Check the tag name of git source entry $1 at #tag= through a clone in directory $2, for a SKIP source,
# which nothing else fetches
git_tag_check() {
  local url fragment rc=0
  _git_source_split "$1" url fragment
  # check-all.sh names this download when the verify runs out of time
  [[ -z "${AURTOMATOR_DOWNLOAD_NOTE:-}" ]] || printf '%s\n' "${1#*::}" >"$AURTOMATOR_DOWNLOAD_NOTE"
  if url_host "$url" >/dev/null && ! git_request_begin "$url"; then
    return 1
  fi
  git_tag_fetch "$1" "$2" || rc=$?
  request_end "$rc"
  ((rc == 0)) || return 1
  git_tag_name_ok "$2/clone" "${fragment##*=}" "$url"
}

# Check the signed git tag of source entry $3 with keyring $1, as makepkg checks it, through a clone
# without blobs in directory $2; the fingerprints of validpgpkeys follow
pgp_verify_tag() {
  local ring="$1" work="$2" entry="$3" url fragment tag status reason
  shift 3
  _git_source_split "$entry" url fragment
  if [[ "${fragment%%=*}" != tag ]]; then
    log_err "$entry: aurtomator checks the signatures of tags alone, not of ${fragment:-the default branch}"
    return 1
  fi
  tag=${fragment##*=}
  git_tag_fetch "$entry" "$work" || return 1
  local -x GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_COUNT=0 GIT_CONFIG_PARAMETERS=''
  # makepkg names the tag as the source does, and git reads a name of 40 hex digits as an object id
  status=$(GNUPGHOME="$ring" pgp_git -C "$work/clone" verify-tag --raw "$tag" 2>&1 || true)
  if ! reason=$(_pgp_status_check "$status" "$@"); then
    log_err "The tag $tag of $url fails the signature check: $reason"
    return 1
  fi
  git_tag_name_ok "$work/clone" "$tag" "$url" || return 1
  log_ok "The tag $tag of $url has a good signature of the key $(_pgp_status_fpr "$status")"
}

# Print the primary fingerprint of the signature of gpg status lines $1
_pgp_status_fpr() {
  awk '$1 == "[GNUPG:]" && $2 == "VALIDSIG" { print ($12 != "" ? $12 : $3) }' <<<"$1"
}

# Remove the socket directories that gpg makes under /run/user for keyring $1 and those beside it
pgp_end() {
  local home socketdir
  for home in "$1" "$1.work/aur" "$1.work/scratch" "$1.scratch"; do
    [[ -d "$home" ]] || continue
    socketdir=$(gpgconf --homedir "$home" --list-dirs socketdir 2>/dev/null) || socketdir=""
    [[ "$socketdir" == "$home" ]] ||
      gpgconf --homedir "$home" --remove-socketdir 2>/dev/null || true
  done
}
