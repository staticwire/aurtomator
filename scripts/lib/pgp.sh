#!/usr/bin/env bash
#
# pgp.sh - The keyring of the upstream signatures of a PKGBUILD with validpgpkeys, built from the
# keys/pgp files of its AUR repository and from keyservers

# Keyservers in the order they are asked; the first answer that holds a key ends its round
PGP_SERVERS=(keyserver.ubuntu.com keys.openpgp.org openpgp.circl.lu pgpkeys.eu)
# Servers of this run that timed out or failed with an answer other than a 404
PGP_DROPPED=()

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

# Make keyring directory $1; gpg.conf keeps gpg, makepkg and git from starting a gpg-agent for it
_pgp_ring() {
  { [[ -d "$1" ]] || mkdir -m 0700 -- "$1"; } && printf 'no-autostart\n' >"$1/gpg.conf"
}

# Succeeds when keyring $1 holds a key whose primary fingerprint is $2
_pgp_has() {
  _pgp_gpg "$1" --with-colons --list-keys "$2" 2>/dev/null |
    awk -F: -v f="$2" '$1 == "pub" { want = 1; next }
      $1 == "fpr" && want { if ($10 == f) found = 1; want = 0 } END { exit !found }'
}

# Print the export of the key of fingerprint $2 from keyring $1, as export-pkgbuild-keys writes it
_pgp_export() {
  _pgp_gpg "$1" --armor --export --export-options export-minimal "$2"
}

# Import into keyring $1 the key of fingerprint $2 from file $3 alone, through scratch keyring $4:
# self-signatures only, as an export-minimal export. Fails when $3 holds no such key.
pgp_take() {
  rm -rf -- "$4"
  _pgp_ring "$4" || return 1
  _pgp_gpg "$4" --import-options self-sigs-only --import "$3" 2>/dev/null || true
  _pgp_has "$4" "$2" || return 1
  _pgp_export "$4" "$2" | _pgp_gpg "$1" --import-options self-sigs-only --import 2>/dev/null &&
    _pgp_has "$1" "$2"
}

# Ask the keyservers in turn for the key of fingerprint $2 and take the first answer that holds it
# into keyring $1; $3 is a directory for the answers
pgp_fetch() {
  local server answer code rc
  for server in "${PGP_SERVERS[@]}"; do
    [[ " ${PGP_DROPPED[*]} " != *" $server "* ]] || continue
    answer="$3/$server-$2.asc"
    rc=0
    code=$(curl -q --globoff -sL --proto '=https' --proto-redir '=https' --max-time 15 \
      --max-filesize 1048576 -A "$USER_AGENT" -o "$answer" -w '%{http_code}' \
      "$(pgp_server_url "$server" "$2")" 2>/dev/null) || rc=$?
    # curl exits 63 for an answer above the size limit, which says nothing about the server
    ((rc != 63)) || continue
    if ((rc != 0)) || [[ "$code" != 200 && "$code" != 404 ]]; then
      log_warn "$server failed for the key $2 (HTTP ${code:-000}, curl exit $rc), so this run asks it nothing more"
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

# Build keyring $1 for the fingerprints after $3 from keys/pgp/ of AUR clone $2 and the keyservers;
# directory $3 gets <fingerprint>.asc of each key whose export differs from its AUR copy or has none
pgp_collect() {
  local ring="$1" aur="$2" out="$3" work="$1.work" fpr copy found
  shift 3
  for fpr in "$@"; do
    if [[ ! "$fpr" =~ ^[0-9A-F]{40}$ ]]; then
      log_err "validpgpkeys holds ${fpr@Q}, which is no fingerprint of 40 uppercase hex digits"
      return 1
    fi
  done
  mkdir -p -- "$out" "$work" && _pgp_ring "$ring" && _pgp_ring "$work/aur" || return 1
  for fpr in "$@"; do
    copy="$aur/keys/pgp/$fpr.asc"
    if [[ -L "$aur/keys" || -L "$aur/keys/pgp" || -L "$copy" || ! -f "$copy" ]]; then
      copy=""
    fi
    found=no
    if [[ -n "$copy" ]] && pgp_take "$ring" "$fpr" "$copy" "$work/scratch"; then
      found=yes
    fi
    if pgp_fetch "$ring" "$fpr" "$work"; then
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

# Print each fingerprint after $1 whose key keyring $1 lacks
pgp_missing() {
  local ring="$1" fpr
  shift
  for fpr; do
    _pgp_has "$ring" "$fpr" || printf '%s\n' "$fpr"
  done
}

# Check the checksums and file signatures of the PKGBUILD in directory $1 with keyring $2 for each
# arch after them; makepkg --verifysource checks the sources of CARCH alone, any keeps makepkg.conf
pgp_verify_files() {
  local dir="$1" ring="$2" arch
  shift 2
  if (($# == 0)); then
    log_err "The PKGBUILD lists no arch to check the signatures of"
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

# Remove the socket directories that gpg makes under /run/user for keyring $1 and those beside it
pgp_end() {
  local home
  for home in "$1" "$1.work/aur" "$1.work/scratch" "$1.scratch"; do
    [[ -d "$home" ]] || continue
    [[ "$(gpgconf --homedir "$home" --list-dirs socketdir 2>/dev/null)" == "$home" ]] ||
      gpgconf --homedir "$home" --remove-socketdir 2>/dev/null || true
  done
}
