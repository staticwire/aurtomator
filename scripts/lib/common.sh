#!/usr/bin/env bash
#
# common.sh - YAML, HTTP, version and logging helpers for strategies and scripts
#
# Usage: source "${SCRIPT_DIR}/../scripts/lib/common.sh"

# git sets these for hooks and for an alias in a linked work tree, and they win over the directory of
# git -C, so a command for a clone would work on the repository of the user
unset GIT_DIR GIT_WORK_TREE GIT_IMPLICIT_WORK_TREE GIT_COMMON_DIR GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
  GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_GRAFT_FILE GIT_SHALLOW_FILE GIT_REPLACE_REF_BASE GIT_NO_REPLACE_OBJECTS \
  GIT_PREFIX GIT_NAMESPACE GIT_CONFIG

set -euo pipefail

# The root of this checkout. The scripts and lib/version.sh read it.
# shellcheck disable=SC2034
AURTOMATOR_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

# AURTOMATOR_DATA_DIR is the folder of packages/ and .status/. The function sets
# it last, so the error names the value the caller gave.
resolve_data_dir() {
  local dir
  if ! dir="$(cd -- "${AURTOMATOR_DATA_DIR:-.}" 2>/dev/null && pwd)"; then
    echo "AURTOMATOR_DATA_DIR is not a directory: ${AURTOMATOR_DATA_DIR}" >&2
    exit 1
  fi
  AURTOMATOR_DATA_DIR="$dir"
}
resolve_data_dir

# === DEPENDENCY CHECK ===

require_cmd() {
  local cmd="$1" version from=""
  if ! command -v "$cmd" &>/dev/null; then
    case "$cmd" in
      vercmp) from=pacman ;;
      updpkgsums) from=pacman-contrib ;;
    esac
    log_err "Required command not found: $cmd${from:+, which comes with $from of Arch Linux}"
    exit 1
  fi
  [[ "$cmd" == yq ]] || return 0
  # The scripts a run starts inherit the path of the yq it checked, and another yq is checked again
  local path="" probe
  ! hash yq 2>/dev/null || path=${BASH_CMDS[yq]:-}
  [[ -z "$path" || "${AURTOMATOR_YQ_CHECKED:-}" != "$path" ]] || return 0
  # The yq of Arch extra is a jq wrapper with another expression syntax
  if version=$(yq --version 2>&1 | head -n 1) && [[ "$version" != *mikefarah/yq* ]]; then
    log_err "yq must be mikefarah/yq, go-yq on Arch, and this one prints: $version"
    exit 1
  fi
  # Releases of mikefarah/yq before 4.40.1 lack -r, document_index or kind
  probe=$(Y=x yq -N -r '(.a | test(strenv(Y))) and document_index == 0 and (.a | kind) == "scalar"' <<<'a: x' 2>/dev/null) || probe=""
  if [[ "$probe" != true ]]; then
    log_err "yq is older than the scripts need, and this one prints: $version"
    exit 1
  fi
  [[ -z "$path" ]] || export AURTOMATOR_YQ_CHECKED="$path"
}

# Print the usage of command $1 of aurtomator.sh with arguments $2 when aurtomator.sh runs the
# script, which names itself in AURTOMATOR_RUNNER, and with arguments $3, by default $2, otherwise
usage_line() {
  if [[ -n "${AURTOMATOR_RUNNER:-}" ]]; then
    printf 'Usage: %s %s %s\n' "$AURTOMATOR_RUNNER" "$1" "$2"
  else
    printf 'Usage: %s %s\n' "$0" "${3:-$2}"
  fi
}

# Set array $1 to the fields that command $2 with its arguments prints, each ended by a NUL; fails as the
# command fails: variables hold no NUL, and process substitutions drop the exit code
nul_fields() {
  local -n nul_fields_out=$1
  local nul_fields_file nul_fields_rc=0
  nul_fields_out=()
  nul_fields_file=$(mktemp) || return 1
  "${@:2}" >"$nul_fields_file" || nul_fields_rc=$?
  # shellcheck disable=SC2034 # the caller reads the array that the name refers to
  ((nul_fields_rc != 0)) || mapfile -d '' nul_fields_out <"$nul_fields_file"
  rm -f -- "$nul_fields_file"
  return "$nul_fields_rc"
}

# Print the paths that find with arguments $@ lists, sorted by bytes and each ended by a NUL, for
# nul_fields; find reports the directories that it cannot read and lists the rest
find_sorted() {
  { find "$@" -print0 || true; } | LC_ALL=C sort -z
}

# Set array $1 to the lines of text $2, which a command substitution read, and to no element for an
# empty $2; scripts read outputs into variables, because process substitutions drop the exit code
text_lines() {
  local -n text_lines_out=$1
  text_lines_out=()
  # shellcheck disable=SC2034 # the caller reads the array that the name refers to
  [[ -z "$2" ]] || mapfile -t text_lines_out <<<"$2"
}

# Set array $1 to the lines that command $2 with its arguments prints, as mapfile reads them, empty
# lines at the end included; fails as the command fails. The dot keeps the line breaks at the end.
output_lines() {
  local -n output_lines_out=$1
  local output_lines_text
  output_lines_out=()
  output_lines_text=$("${@:2}" && echo .) || return
  output_lines_text=${output_lines_text%.}
  # shellcheck disable=SC2034 # the caller reads the array that the name refers to
  [[ -z "$output_lines_text" ]] || mapfile -t output_lines_out <<<"${output_lines_text%$'\n'}"
}

# === YAML (via yq) ===

# Runs write a copy YML beside package YAML PKG_FILE of PKG_NAME and rename it over the YAML once every
# write succeeds, so failed writes leave the YAML unchanged; the trap of the script removes a copy left in YML
YML=""
yml_begin() {
  YML=$(mktemp "${PKG_FILE%/*}/.${PKG_NAME}.XXXXXX") || return 1
  cp -p -- "$PKG_FILE" "$YML"
}
yml_end() {
  mv -f -- "$YML" "$PKG_FILE"
  YML=""
}

# Read a field of a YAML file
# Usage: pkg_get packages/my-package.yml .upstream.type
pkg_get() {
  local file="$1" query="$2"
  yq -r "$query" "$file"
}

# Set the variables of pairs $2 $3, ... to yq expressions of YAML file $1 in one call, as pkg_get
# prints them; a value of more than one line makes each expression a call of its own
pkg_read() {
  local read_file=$1 read_joined="" read_out read_i
  shift
  local -a read_names=() read_exprs=() read_values=()
  while (($# > 1)); do
    read_names+=("$1")
    read_exprs+=("$2")
    read_joined+="($2), "
    shift 2
  done
  # The last line marks the end, so empty values at the end stay
  read_out=$(yq -r "[${read_joined}\".\"] | .[]" "$read_file") || return 1
  mapfile -t read_values <<<"$read_out"
  if ((${#read_values[@]} == ${#read_names[@]} + 1)) && [[ "${read_values[-1]}" == . ]]; then
    for read_i in "${!read_names[@]}"; do
      printf -v "${read_names[read_i]}" '%s' "${read_values[read_i]}"
    done
    return 0
  fi
  for read_i in "${!read_names[@]}"; do
    read_out=$(pkg_get "$read_file" "${read_exprs[read_i]}") || return 1
    printf -v "${read_names[read_i]}" '%s' "$read_out"
  done
}

# Print true or false for a boolean in any case or an alias of one, nothing for null, or fail
# Usage: pkg_bool packages/my-package.yml .allow_downgrade
pkg_bool() {
  local tag value=""
  tag=$(pkg_get "$1" "explode(.) | $2 | tag") || return 1
  [[ "$tag" != "!!bool" ]] || value=$(pkg_get "$1" "explode(.) | $2") || return 1
  bool_from "$1" "$2" "$tag" "$value"
}

# pkg_bool of key $2 of package file $1 from the tag $3 and the value $4 of the key, read with explode(.)
bool_from() {
  [[ "$3" != "!!null" ]] || return 0
  local value=""
  [[ "$3" != "!!bool" ]] || value=$4
  case "${value,,}" in
    true | false) printf '%s\n' "${value,,}" ;;
    *)
      log_err "packages/${1##*/}: '${2#.}' must be 'true' or 'false'"
      return 1
      ;;
  esac
}

# Set a field in a YAML file to a string, which yq reads from the environment and never as code
# Usage: pkg_set packages/my-package.yml .current 24.12.3
pkg_set() {
  local file="$1" query="$2"
  PKG_SET_VALUE="$3" yq -i "${query} = strenv(PKG_SET_VALUE)" "$file"
}

# Write current and, when an asset value is given, current_asset
# Usage: pkg_set_current packages/my-package.yml 2.5.0 [asset value]
pkg_set_current() {
  pkg_set "$1" .current "$2" || return 1
  [[ -z "${3:-}" ]] || pkg_set "$1" .current_asset "$3"
}

# Print the pkgver_dash of a package: _, ., drop for '', or nothing when unset
# Usage: pkgver_dash packages/my-package.yml
pkgver_dash() {
  local file="$1" tag dash=""
  tag=$(pkg_get "$file" '.pkgver_dash | tag') || return 1
  [[ "$tag" == "!!null" ]] || dash=$(pkg_get "$file" '.pkgver_dash') || return 1
  dash_from "$tag" "$dash"
}

# pkgver_dash from the tag $1 and the value $2 of pkgver_dash
dash_from() {
  [[ "$1" != "!!null" ]] || return 0
  printf '%s\n' "${2:-drop}"
}

# The pkgver of upstream version $1: pkgver_dash $2 in place of each dash, none
# for drop, and the result in the %s of pkgver_format $3. Both may be empty.
to_pkgver() {
  local version="$1"
  if [[ "$2" == drop ]]; then
    version=${version//-/}
  elif [[ -n "$2" ]]; then
    version=${version//-/"$2"}
  fi
  if [[ -n "$3" ]]; then
    version=${3/"%s"/"$version"}
  fi
  printf '%s\n' "$version"
}

# Print the upstream version in version $1 of pkgver_format $2, the part in place of %s, or
# nothing when the version does not fit the format
_unformat_version() {
  local prefix="${2%%"%s"*}" suffix="${2#*"%s"}" version="$1"
  if [[ "$2" == *%s* && "$version" == "$prefix"*"$suffix" ]]; then
    version="${version#"$prefix"}"
    printf '%s\n' "${version%"$suffix"}"
  fi
}

# Print upstream.asset_var of package file $1, or fail for a name that does not
# match ^_[A-Za-z0-9_]+$. The name reaches a sed command and an awk program.
pkg_asset_var() {
  local var LC_ALL=C
  var=$(pkg_get "$1" '.upstream.asset_var // ""') || return 1
  if [[ -n "$var" && ! "$var" =~ ^_[A-Za-z0-9_]+$ ]]; then
    log_err "$1: 'upstream.asset_var' must be a name that starts with _: ${var@Q}"
    return 1
  fi
  printf '%s\n' "$var"
}

# Succeed when key $2 of package file $1 is a map of commit (40 lowercase hex), assets (64 lowercase hex)
# or both, and for accept_moved aur (40 lowercase hex), the AUR head of the move, beside them
source_map_ok() {
  local file="$1" key="$2" tag fields field value re LC_ALL=C
  tag=$(pkg_get "$file" ".$key | tag") || return 1
  [[ "$tag" == "!!map" ]] || return 1
  fields=$(pkg_get "$file" ".$key | keys | .[]") || return 1
  grep -qx -e commit -e assets <<<"$fields" || return 1
  while IFS= read -r field; do
    case "$key:$field" in
      *:commit | accept_moved:aur) re='^[0-9a-f]{40}$' ;;
      *:assets) re='^[0-9a-f]{64}$' ;;
      *) return 1 ;;
    esac
    value=$(pkg_get "$file" ".$key.$field") || return 1
    [[ "$value" =~ $re ]] || return 1
  done <<<"$fields"
}

# === PACKAGE HELPERS ===

# Print the YAML path of a package, or fail when the file does not exist or is a link
# Usage: pkg_file my-package
pkg_file() {
  local name="$1"
  local file="${AURTOMATOR_DATA_DIR}/packages/${name}.yml"
  if [[ -L "$file" ]]; then
    log_err "packages/${name}.yml is a link, and the runs read regular files alone"
    return 1
  fi
  if [[ ! -f "$file" ]]; then
    log_err "Package not found: $file"
    return 1
  fi
  echo "$file"
}

# Print the package name of argument $1 of a command: the argument itself, or for a path, which
# shells complete, the name of the package YAML it names in packages/ of the data directory
package_arg() {
  local base="${1##*/}" dir packages
  if [[ "$1" != */* ]]; then
    printf '%s\n' "$1"
    return 0
  fi
  if [[ "$base" == ?*.yml ]] && dir=$(realpath -e -- "${1%/*}/." 2>/dev/null) &&
    packages=$(realpath -e -- "${AURTOMATOR_DATA_DIR}/packages" 2>/dev/null) && [[ "$dir" == "$packages" ]]; then
    printf '%s\n' "${base%.yml}"
    return 0
  fi
  log_err "'$1' names no package YAML in packages/ of ${AURTOMATOR_DATA_DIR}"
  return 1
}

# Succeeds when $1 starts with a-z or 0-9 and holds only a-z, 0-9 and . _ + -
is_package_name() {
  # UTF-8 locales other than C.UTF-8 let [a-z] take letters such as é
  local LC_ALL=C
  [[ "$1" =~ ^[a-z0-9][a-z0-9.+_-]*$ ]]
}

# Print the name of package file $1, or fail for a name other than the file name, which
# validate-pkg.sh refuses too: the name reaches the paths of statuses and prepared files
package_name() {
  local name stem="${1##*/}"
  stem="${stem%.yml}"
  name=$(pkg_get "$1" .name)
  if [[ "$name" != "$stem" ]]; then
    log_err "packages/${stem}.yml: name ${name@Q} must equal the file name"
    return 1
  fi
  # Names of the AUR form, one a line in _packages, start with no _ as the records in .status do
  if ! is_package_name "$name"; then
    log_err "packages/${stem@Q}.yml: the name must start with a-z or 0-9 and hold only a-z, 0-9 and . _ + -"
    return 1
  fi
  printf '%s\n' "$name"
}

# === HTTP ===

# Percent-encode tag $1 for the path of an API URL, byte by byte, keeping /
url_path() {
  local LC_ALL=C tag="$1" out="" c i
  for ((i = 0; i < ${#tag}; i++)); do
    c="${tag:i:1}"
    if [[ "$c" != [A-Za-z0-9._~/-] ]]; then
      printf -v c '%%%02X' "'$c"
    fi
    out+="$c"
  done
  printf '%s\n' "$out"
}

# The User-Agent of every strategy request, which webpage-scrape.sh replaces with
# upstream.user_agent. SourceForge answers a bare Mozilla/5.0 with HTTP 403.
USER_AGENT="aurtomator/1.0"

# What curl writes to stderr on a failure: the URL of the last answer, the
# error, the status (000 without an answer) and the cf-mitigated header
HTTP_FAILURE='%{onerror}%{stderr}%{url_effective}\t%{errormsg}\t%{http_code}\t%header{cf-mitigated}'

# The size limit of one answer in megabytes: upstream.max_answer_mb, which
# check-update.sh exports, or 50
MAX_ANSWER_MB="${MAX_ANSWER_MB:-}"

# Prints upstream.max_answer_mb of package file $1, nothing without it, and
# fails for a value that is no whole number from 1 to 500
max_answer_mb() {
  local mb
  mb=$(pkg_get "$1" '.upstream.max_answer_mb // ""') || return 1
  answer_mb_from "$mb"
}

# max_answer_mb from the value $1 of upstream.max_answer_mb
answer_mb_from() {
  [[ -n "$1" ]] || return 0
  if [[ ! "$1" =~ ^[1-9][0-9]{0,2}$ ]] || (($1 > 500)); then
    log_err "'upstream.max_answer_mb' must be a whole number from 1 to 500: $1"
    return 1
  fi
  printf '%s\n' "$1"
}

# check-all.sh keeps two files in AURTOMATOR_HOSTS_DIR: silent lists the hosts
# that did not answer in the run, and request holds the request in flight

# Succeeds in a run of check-all.sh that keeps these files
host_memory() {
  [[ -n "${AURTOMATOR_HOSTS_DIR:-}" && -d "$AURTOMATOR_HOSTS_DIR" ]]
}

# Control characters other than a tab, C1 ones in UTF-8 included, as a regex for LC_ALL=C
CONTROL_BYTES_RE=$'[\x01-\x08\x0a-\x1f\x7f]|\xc2[\x80-\x9f]'

# Succeeds when text $1 holds a control character other than a tab, C1 ones in UTF-8 included
has_control() {
  (LC_ALL=C && [[ "$1" =~ $CONTROL_BYTES_RE ]])
}

# Set variables $3 and $4 to the parts of text $1 before and after its first $2, or both to $1
# without one; the part after is a substring, since ${1#*"$2"} grows with the square of the part before
split_first() {
  local split_head=${1%%"$2"*}
  printf -v "$3" '%s' "$split_head"
  if [[ "$split_head" == "$1" ]]; then
    printf -v "$4" '%s' "$1"
  else
    printf -v "$4" '%s' "${1:${#split_head}+${#2}}"
  fi
}

# Print the host of https URL $1 in lower case. URLs with a user name or a
# port give none, since curl contacts another host or port than the name
url_host() {
  # UTF-8 locales other than C.UTF-8 let [A-Za-z] take letters such as é
  local LC_ALL=C
  [[ "$1" =~ ^https://([A-Za-z0-9.-]+)([/?#]|$) ]] || return 1
  printf '%s\n' "${BASH_REMATCH[1],,}"
}

# Start a request to URL $1, with URL $2 for the HEAD check after a kill. Fails
# for a host that did not answer earlier in the run, with the reason on stderr
request_begin() {
  local host authority="${1#*://}" beyond='[^ -~]'
  authority=${authority%%[/?#]*}
  # curl maps such a host to an ASCII host, which url_host and host memory would not see
  if (LC_ALL=C && [[ "$authority" =~ $beyond ]]); then
    printf '%s: the host holds a character beyond ASCII\n' "$1" >&2
    return 1
  fi
  # curl takes https:/h, https:///h, %-escapes and \@ in a host, which url_host cannot name
  if [[ "$1" == [Hh][Tt][Tt][Pp][Ss]:* ]] && ! url_host "$1" >/dev/null &&
    ! (LC_ALL=C && [[ "$1" =~ ^https://[^/?#]*:[0-9]+([/?#]|$) ]]); then
    printf '%s: the host is no plain name of ASCII letters, digits, dots and dashes\n' "$1" >&2
    return 1
  fi
  if ! host=$(url_host "$1"); then
    return 0
  fi
  # Parallel checks of validate-pkg.sh share the pace of each host, and keep no other memory
  if ! host_memory; then
    [[ -z "${AURTOMATOR_PACE_DIR:-}" || ! -d "$AURTOMATOR_PACE_DIR" ]] || request_pace "$host" "$AURTOMATOR_PACE_DIR"
    return 0
  fi
  if grep -qxF -e "$host" "$AURTOMATOR_HOSTS_DIR/silent"; then
    printf '%s: %s did not answer earlier in this run\n' "$1" "$host" >&2
    request_failed "$1"
    return 1
  fi
  request_pace "$host" "$AURTOMATOR_HOSTS_DIR"
  printf '%s\n%s\n' "$1" "${2:-$1}" >"$AURTOMATOR_HOSTS_DIR/request"
}

# Set PACE_MS to the milliseconds between two requests to host $1: the pace that the host states,
# none for hosts that ask for none or count elsewhere, as api.github.com does, and 200 for the rest
host_pace() {
  case $1 in
    repology.org | crates.io) PACE_MS=1000 ;;
    # The proxy of the AUR takes 50 https connections in 10 s from an address, and clones run 4 at a time
    aur.archlinux.org) PACE_MS=300 ;;
    gitlab.com) PACE_MS=120 ;;
    rubygems.org) PACE_MS=100 ;;
    pypi.org | files.pythonhosted.org | api.github.com | index.crates.io) PACE_MS=0 ;;
    *) PACE_MS=200 ;;
  esac
}

# Wait until the pace of host $1 allows a request, and note the time of this one in directory $2; the
# lock, which a killed process gives up, makes processes that share the directory wait for each other
request_pace() {
  local file now last wait lock seconds
  host_pace "$1"
  ((PACE_MS > 0)) || return 0
  file="$2/paced-$1"
  exec {lock}>>"$file.lock"
  flock "$lock"
  now=${EPOCHREALTIME/[.,]/}
  if [[ -f "$file" ]] && read -r last <"$file" && [[ "$last" =~ ^[0-9]+$ ]]; then
    wait=$((last + PACE_MS * 1000 - now))
    if ((wait > 0)); then
      printf -v seconds '%d.%06d' "$((wait / 1000000))" "$((wait % 1000000))"
      sleep "$seconds"
      now=${EPOCHREALTIME/[.,]/}
    fi
  fi
  printf '%s\n' "$now" >"$file"
  exec {lock}>&-
}

# request_begin for git URL $1: the HEAD check asks the first URL that git asks
git_request_begin() {
  request_begin "$1" "${1%/}/info/refs?service=git-upload-pack"
}

# End the request that request_begin started, as one that failed for an exit code $1 other than 0
request_end() {
  local url
  if host_memory; then
    if [[ "${1:-0}" != 0 ]] && read -r url <"$AURTOMATOR_HOSTS_DIR/request"; then
      request_failed "$url"
    fi
    : >"$AURTOMATOR_HOSTS_DIR/request"
  fi
}

# Record URL $1 as the request of the check that failed last. The issues count a failed check
# under its host, since the server writes part of the text of the error.
request_failed() {
  if host_memory; then
    printf '%s\n' "$1" >"$AURTOMATOR_HOSTS_DIR/failed"
  fi
}

# Print the status and Content-Type of the answer of URL $1 to HEAD over protocols $2, or to GET of byte 0
# after HEAD 403 or 405, which presigned URLs signed for GET alone give, and to GET without a range after
# 416 of that; fail without an answer
url_answer() {
  local response code rc=0
  response=$(curl -qgsIL -o /dev/null -w '%{http_code} %header{content-type}' \
    --max-time 10 --max-redirs 5 --proto "=$2" --proto-redir "=$2" "$1" 2>/dev/null) || return 1
  read -r code _ <<<"$response"
  if [[ "$code" == 403 || "$code" == 405 ]]; then
    # Redirect bodies stay under the limit, and curl ends a file that ignores the range with 63 after its status
    response=$(curl -qgsL -r 0-0 --max-filesize 1048576 -o /dev/null -w '%{http_code} %header{content-type}' \
      --max-time 10 --max-redirs 5 --proto "=$2" --proto-redir "=$2" "$1" 2>/dev/null) || rc=$?
    ((rc == 0 || rc == 63)) || return 1
    # Redirects past the limit end curl at the redirect, so the status is not that of the file
    read -r code _ <<<"$response"
    [[ "$rc" == 0 || "$code" != 3[0-9][0-9] ]] || return 1
    if [[ "$code" == 416 ]]; then
      # Empty files have no byte 0, so the answer to the range is 416
      rc=0
      response=$(curl -qgsL --max-filesize 1048576 -o /dev/null -w '%{http_code} %header{content-type}' \
        --max-time 10 --max-redirs 5 --proto "=$2" --proto-redir "=$2" "$1" 2>/dev/null) || rc=$?
      ((rc == 0 || rc == 63)) || return 1
      read -r code _ <<<"$response"
      [[ "$rc" == 0 || "$code" != 3[0-9][0-9] ]] || return 1
    fi
  fi
  printf '%s\n' "$response"
}

# Remember the host of URL $1 as one that did not answer in this run
remember_host() {
  local host
  if host_memory && host=$(url_host "$1"); then
    printf '%s\n' "$host" >>"$AURTOMATOR_HOSTS_DIR/silent"
  fi
}

# Print the path of a new file for a download: in the run cache, which check-all.sh removes at its end
# also after a check its timeout killed, and in TMPDIR outside a run
download_temp() {
  if [[ -n "${AURTOMATOR_RUN_CACHE:-}" && -d "$AURTOMATOR_RUN_CACHE" ]]; then
    mktemp -p "$AURTOMATOR_RUN_CACHE" download.XXXXXX
  else
    mktemp
  fi
}

# The seconds git gets for an https connection, TLS handshake included, which no setting of git limits
GIT_CONNECT_SECONDS=60
# The connection without a request that git_connect_ok saw last, and when it saw it first
CONNECT_OPEN='' CONNECT_SINCE=0

# Fail once a connection in trace file $1 of a running git waits GIT_CONNECT_SECONDS for its request
git_connect_ok() {
  local open
  # CONNECT goes to a proxy, and the handshake with the host follows it
  open=$(LC_ALL=C awk '/== Info: +Trying / && open == "" { open = $0 }
    /=> Send header: (GET|POST) / { open = "" }
    END { print open }' "$1") || return 0
  if [[ -z "$open" ]]; then
    # git appends to the file, which would grow with each request of a long fetch
    : >"$1"
  elif [[ "$open" != "$CONNECT_OPEN" ]]; then
    CONNECT_SINCE=$SECONDS
  elif ((SECONDS - CONNECT_SINCE >= GIT_CONNECT_SECONDS)); then
    return 1
  fi
  CONNECT_OPEN=$open
}

# Run git command $2... in the background for $1 seconds at most, 0 for no limit, with its connections in the
# new trace file $trace, and set $pid. timeout ends git-remote-https with git, in a process group of its own
_git_traced() {
  trap '_git_pass_signal TERM' TERM
  trap '_git_pass_signal INT' INT
  trap '_git_pass_signal HUP' HUP
  trace=$(download_temp) || return 1
  # git takes only an absolute path for a trace file
  [[ "$trace" == /* ]] || trace="$PWD/$trace"
  GIT_TRACE_CURL=$trace GIT_TRACE_CURL_NO_DATA=1 GIT_TRACE_REDACT=1 timeout --kill-after=10 "$@" &
  pid=$!
}

# Pass signal $1 on to the git of _git_traced as TERM, since the timeout of a package and Ctrl+C miss its
# process group and a background job ignores SIGINT, and end this shell by the signal
_git_pass_signal() {
  kill ${pid:+"$pid"} ${watcher:+"$watcher"} 2>/dev/null || true
  # git creates the trace file again while it runs
  wait ${pid:+"$pid"} ${watcher:+"$watcher"} 2>/dev/null || true
  rm -f -- ${trace:+"$trace"}
  trap - "$1"
  kill -"$1" "$BASHPID"
}

# Run git command $@, whose stdin is empty, and end it when a connection takes GIT_CONNECT_SECONDS; the
# transfer has no limit here
git_connected() (
  local trace='' pid='' watcher='' rc=0 watched=0
  _git_traced 0 "$@" || return 1
  # The last sleep outlives the watcher, so it holds no output that the caller reads
  (
    while sleep 1; do
      if ! git_connect_ok "$trace"; then
        kill "$pid"
        exit 1
      fi
    done
  ) >/dev/null 2>&1 3>&- &
  watcher=$!
  wait "$pid" || rc=$?
  kill "$watcher" 2>/dev/null || true
  wait "$watcher" || watched=$?
  rm -f -- "$trace"
  if ((rc != 0 && watched == 1)); then
    log_err "git got no connection within $GIT_CONNECT_SECONDS s"
    return 1
  fi
  return "$rc"
)

# Args: $1=URL, the rest: curl options, which come after these and win. curl waits the
# Retry-After of a server before a retry, so no retry starts 75 s after the first try.
_curl_get() {
  local arg body out message rc=0
  for arg in "${@:2}"; do
    if [[ "$arg" == -o || "$arg" == --output ]]; then
      _curl_try "$1" -f "${@:2}"
      return
    fi
  done
  # Retries truncate a file of -o, and on stdout they follow the piece of the try that failed
  body=$(download_temp) || return 1
  out=$(download_temp) || {
    rm -f -- "$body"
    return 1
  }
  _curl_try "$1" --fail-with-body -o "$body" "${@:2}" >"$out" || rc=$?
  if ((rc == 0)); then
    cat -- "$body" "$out"
  else
    cat -- "$out"
    # http_get reads the message of an error answer from the line after the fields of -w
    message=$(_error_message "$body")
    [[ -z "$message" ]] || printf '\n%s' "$message" >&2
  fi
  rm -f -- "$body" "$out"
  return "$rc"
}

# Print the string in message of the first JSON document of answer file $1, of 64 KiB at most, as one
# line of 200 characters with a space for each control, format and separator character of Unicode
_error_message() {
  local size
  size=$(wc -c <"$1") || return 0
  ((size <= 65536)) || return 0
  yq -p json -r 'select(document_index == 0) | .message | sub("[\p{C}\p{Z}]", " ") | .[0:200]' "$1" 2>/dev/null || true
}

# Args: as _curl_get, whose options come before the rest
_curl_try() {
  curl -qgsL --max-time 30 --retry 2 --retry-delay 5 --retry-connrefused --retry-max-time 75 \
    --proto '=https' --proto-redir '=https' --max-filesize "${MAX_ANSWER_MB:-50}M" \
    -A "$USER_AGENT" -w "$HTTP_FAILURE" "${@:2}" "$1"
}

# GET a URL for a strategy. Failures print the URL of the last answer, the error and the message
# of a JSON error answer. Usage: http_get <url> [curl option]...
http_get() {
  local failure rc=0 url error code mitigated message=""
  request_begin "$1" || return 28
  # stdout goes out through fd 3, and stderr into failure
  { failure=$(_curl_get "$@" 2>&1 >&3 3>&-); } 3>&1 || rc=$?
  request_end "$rc"
  if ((rc == 0)); then
    return 0
  fi
  if [[ "$failure" == *$'\t'* ]]; then
    IFS=$'\t' read -r url error code mitigated <<<"$failure"
    # With --fail-with-body the errormsg of curl names no status code
    ((rc != 22)) || error="The requested URL returned error: ${code}"
    [[ "$failure" != *$'\n'* ]] || message=${failure#*$'\n'}
    failure="${url}: ${error}${message:+, $message}"
    if [[ "$mitigated" == challenge ]]; then
      failure+=", a Cloudflare challenge, which only a browser passes"
    fi
    # Three attempts without any answer: the run asks this host nothing more
    if ((rc == 28)) && [[ "$code" == 000 ]]; then
      remember_host "$1"
    fi
  elif [[ -z "$failure" ]]; then
    failure="${1}: curl exit ${rc}"
  fi
  printf '%s\n' "$failure" >&2
  return "$rc"
}

# GET a URL that answers JSON. Bot checks answer HTML with HTTP 200, and yq reads YAML too, so answers
# other than a JSON object or array, which opens with { or [, fail and name the URL they came from.
http_get_json() {
  local answer url
  answer=$(http_get "$@" -w "\n%{url_effective}${HTTP_FAILURE}") || return
  url=${answer##*$'\n'}
  answer=${answer%$'\n'*}
  if ! _json_answer "$url" "$answer"; then
    request_failed "$1"
    return 1
  fi
}

# Print answer $2 when it is a JSON object or array, and fail naming URL $1 otherwise
_json_answer() {
  # Pattern trims take time that grows with the square of the leading spaces, which upstreams choose
  local lead='^[[:space:]]*[[{]' tag
  if [[ ! "$2" =~ $lead ]] || ! tag=$(yq -p json 'tag' <<<"$2" 2>/dev/null) ||
    [[ ! "$tag" =~ ^!!(map|seq)$ ]]; then
    printf '%s: the answer is not JSON\n' "$1" >&2
    return 1
  fi
  printf '%s\n' "$2"
}

# Print the name of the file that keeps the answer to URL $1, its SHA-256
url_key() {
  local key
  key=$(printf '%s' "$1" | sha256sum) || return 1
  printf '%s\n' "${key%% *}"
}

# Print the URL of the newest 100 tags of GitLab project $2 on host $1, whose API takes the path URL-encoded
gitlab_tags_url() {
  printf 'https://%s/api/v4/projects/%s/repository/tags?per_page=100\n' "$1" "${2//\//%2F}"
}

# GitLab hosts that get a token, each from a variable of its own, so no host gets the token of another
GITLAB_HOSTS=(gitlab.com gitlab.gnome.org gitlab.freedesktop.org invent.kde.org salsa.debian.org gitlab.archlinux.org)

# Print the variable of the token for GitLab host $1, GITLAB_TOKEN_ and the host in capitals with _ for
# the dots, and fail for a host outside GITLAB_HOSTS
gitlab_token_var() {
  local host=${1,,} known
  for known in "${GITLAB_HOSTS[@]}"; do
    if [[ "$host" == "$known" ]]; then
      host=${host^^}
      printf 'GITLAB_TOKEN_%s\n' "${host//./_}"
      return 0
    fi
  done
  return 1
}

# GET a GitLab API URL. In the workflow builder reads the answer that root fetched with the token of its
# host from the directory AURTOMATOR_GITLAB_ANSWERS, and other runs send the token of the host, from stdin.
gitlab_api() {
  local file key answer host var token="" auth=()
  if [[ -n "${AURTOMATOR_GITLAB_ANSWERS:-}" ]]; then
    key=$(url_key "$1") || return 1
    file="${AURTOMATOR_GITLAB_ANSWERS}/$key"
    if [[ -f "$file" && ! -L "$file" ]]; then
      if ! answer=$(<"$file") || ! _json_answer "$1" "$answer"; then
        request_failed "$1"
        return 1
      fi
      return 0
    fi
  fi
  # On a redirect to another host curl drops the Authorization header alone, so the token goes there
  if host=$(url_host "$1") && var=$(gitlab_token_var "$host") && [[ -n "${!var:-}" ]]; then
    token=${!var}
    auth=(-H @-)
  fi
  http_get_json "$1" "${auth[@]}" <<<"Authorization: Bearer ${token}"
}

# Print the rows of yq expression $1 for package files $2...; yq reads them in one call, which stops at a
# file it cannot read, and then file by file, so only that file is left out, with a warning
package_rows() {
  local expr=$1 rows file
  shift
  (($# > 0)) || return 0
  if rows=$(yq -N -r "$expr" "$@" 2>/dev/null); then
    [[ -z "$rows" ]] || printf '%s\n' "$rows"
    return 0
  fi
  for file in "$@"; do
    if rows=$(yq -N -r "$expr" "$file" 2>/dev/null); then
      [[ -z "$rows" ]] || printf '%s\n' "$rows"
    else
      file="packages/${file##*/}"
      log_warn "yq cannot read ${file@Q}, so the reads before the checks leave it out"
    fi
  done
}

# Keep in directory $1 the answers of GITLAB_HOSTS to the gitlab-tag packages of files $2..., each asked with
# the token of its host. Root runs it in the workflow and parses none, and builder never holds a token.
gitlab_prefetch() {
  local LC_ALL=C dir=$1 file rows strategy host project url var part key budget end i
  local -a files=() urls=() vars=()
  local -A seen=()
  local -x AURTOMATOR_HOSTS_DIR
  shift
  for host in "${GITLAB_HOSTS[@]}"; do
    var=$(gitlab_token_var "$host")
    [[ -z "${!var:-}" ]] || break
    var=""
  done
  [[ -n "$var" ]] || return 0
  # The time of the step counts in the budget of the checks, which ask GitLab for the rest
  budget=$(env_seconds GITLAB_PREFETCH_BUDGET 300) || return 1
  end=$((SECONDS + budget))
  for file in "$@"; do
    [[ ! -f "$file" || -L "$file" ]] || files+=("$file")
  done
  ((${#files[@]} > 0)) || return 0
  rows=$(package_rows '[.strategy // "", .upstream.host // "", .upstream.project // ""] | map(tostring) | join("\t")' "${files[@]}")
  while IFS=$'\t' read -r strategy host project; do
    [[ "$strategy" == gitlab-tag && "$project" =~ ^[A-Za-z0-9._-]+(/[A-Za-z0-9._-]+)+$ ]] || continue
    [[ "/$project/" != */./* && "/$project/" != */../* ]] || continue
    if ! var=$(gitlab_token_var "$host") || [[ -z "${!var:-}" ]]; then
      continue
    fi
    url=$(gitlab_tags_url "$host" "$project")
    [[ -z "${seen[$url]:-}" ]] || continue
    seen[$url]=1
    urls+=("$url")
    vars+=("$var")
  done <<<"$rows"
  ((${#urls[@]} > 0)) || return 0
  mkdir -p "$dir"
  # The memory of hosts keeps the pace of each host and stops asking a host once it does not answer
  AURTOMATOR_HOSTS_DIR=$(mktemp -d) || return 1
  : >"$AURTOMATOR_HOSTS_DIR/silent"
  : >"$AURTOMATOR_HOSTS_DIR/request"
  : >"$AURTOMATOR_HOSTS_DIR/failed"
  for ((i = 0; i < ${#urls[@]}; i++)); do
    if ((SECONDS >= end)); then
      printf '::warning::Fetch GitLab tags stopped after %s s, so the checks ask GitLab without a token for %s of %s projects\n' \
        "$budget" "$((${#urls[@]} - i))" "${#urls[@]}"
      break
    fi
    url=${urls[i]}
    var=${vars[i]}
    part=$(mktemp -p "$dir" .part.XXXXXX) || break
    if http_get "$url" -H @- -o "$part" <<<"Authorization: Bearer ${!var}" && key=$(url_key "$url"); then
      mv -- "$part" "$dir/$key"
    else
      rm -f -- "$part"
    fi
  done
  rm -rf -- "$AURTOMATOR_HOSTS_DIR"
}

# GET a GitHub API URL with GITHUB_TOKEN when it is set. curl reads the header
# from stdin, since ps shows every argument to every local user.
github_api() {
  local auth=() cached
  if [[ -n "${AURTOMATOR_RUN_CACHE:-}" && -d "$AURTOMATOR_RUN_CACHE/github" ]]; then
    cached=$(_github_cached "$1") || return 1
    if [[ -f "$cached" ]]; then
      cat -- "$cached"
      return 0
    fi
  fi
  if [[ -n "${GITHUB_TOKEN:-}" ]]; then
    auth=(-H @-)
  fi
  http_get "$1" "${auth[@]}" <<<"Authorization: Bearer ${GITHUB_TOKEN:-}"
}

# Print the path in the run cache of the answer that github_prefetch keeps for URL $1
_github_cached() {
  local key
  key=$(url_key "$1") || return 1
  printf '%s/github/%s\n' "$AURTOMATOR_RUN_CACHE" "$key"
}

# Keep /releases/latest, and /releases of at most 100 releases, of the github-release packages of files
# $@ from GraphQL in the run cache for github_api; github-nightly reads notes in lists, so it keeps REST
github_prefetch() {
  local LC_ALL=C file rows strategy project regex repo dir header query body answer lines i n kind json now cached
  local -A latest=() list=() nightly=()
  local -a files=() repos=() batch=()
  [[ -n "${GITHUB_TOKEN:-}" && -n "${AURTOMATOR_RUN_CACHE:-}" ]] || return 0
  for file in "$@"; do
    [[ ! -f "$file" || -L "$file" ]] || files+=("$file")
  done
  ((${#files[@]} > 0)) || return 0
  rows=$(package_rows '[.strategy // "", .upstream.project // "", .upstream.tag_version_regex // ""] | map(tostring) | join("\t")' "${files[@]}")
  while IFS=$'\t' read -r strategy project regex; do
    [[ "$project" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || continue
    case $strategy in
      github-release) if [[ -n "$regex" ]]; then list[$project]=1; else latest[$project]=1; fi ;;
      github-nightly) nightly[$project]=1 ;;
    esac
  done <<<"$rows"
  for repo in "${!latest[@]}" "${!list[@]}"; do
    [[ -z "${nightly[$repo]:-}" ]] && repos+=("$repo")
  done
  ((${#repos[@]} > 0)) || return 0
  rows=$(printf '%s\n' "${repos[@]}" | sort -u) || return 0
  text_lines repos "$rows"
  dir="$AURTOMATOR_RUN_CACHE/github"
  mkdir -p "$dir"
  header=$(download_temp) || return 0
  printf 'Authorization: Bearer %s\n' "$GITHUB_TOKEN" >"$header"
  for ((i = 0; i < ${#repos[@]}; i += 50)); do
    # check-all.sh sets CHECK_END, the end of the time budget of its loop
    if [[ "${CHECK_END:-}" =~ ^[0-9]+$ ]]; then
      now=$(date -u +%s) || break
      ((now < CHECK_END)) || break
    fi
    batch=("${repos[@]:i:50}")
    query="query {"
    for ((n = 0; n < ${#batch[@]}; n++)); do
      repo=${batch[n]}
      query+=" r$n: repository(owner: \"${repo%%/*}\", name: \"${repo#*/}\") { latestRelease { ...R description"
      query+=" tagCommit { oid } releaseAssets(first: 100) { totalCount nodes { name digest } } }"
      query+=" releases(first: 100, orderBy: {field: CREATED_AT, direction: DESC}) { totalCount nodes { ...R } } }"
    done
    query+=" } fragment R on Release { tagName name isDraft isPrerelease publishedAt createdAt }"
    body=$(Q=$query yq -n -o json -I0 '{"query": strenv(Q)}')
    if ! answer=$(http_get https://api.github.com/graphql -X POST -H "@$header" -H 'Content-Type: application/json' \
      --data-binary @- <<<"$body"); then
      log_warn "GraphQL did not answer, so the checks read the GitHub releases over REST"
      # check-all.sh counts a failed check under the host of the failed request it finds after it
      if host_memory; then
        : >"$AURTOMATOR_HOSTS_DIR/failed"
      fi
      break
    fi
    # The alias rN gives the place of the repository in the batch, and a missing one has null. yq 4.54.1
    # lets every value through a select after "as", so the expression binds no variable.
    lines=$(yq -r -p json '.data // {} | to_entries | .[] | select(.value != null) |
      ((select(.value.latestRelease != null and .value.latestRelease.isPrerelease != true and
        .value.latestRelease.isDraft != true) | .key + "\tlatest\t" + (.value.latestRelease | {"tag_name": .tagName,
        "name": .name, "draft": .isDraft, "prerelease": .isPrerelease, "published_at": .publishedAt,
        "created_at": .createdAt, "body": .description, "tag_commit": (.tagCommit.oid // null),
        "assets": (if (.releaseAssets.totalCount // 101) <= 100 and ([.releaseAssets.nodes[] | select(.digest != null and
          ((.digest | type) != "!!str" or (.digest | test("^sha256:[0-9a-f]{64}$") | not)))] | length) == 0 then
          [.releaseAssets.nodes[] | {"name": .name, "digest": .digest}] else null end)} | to_json(0))),
      (select(.value.releases.totalCount != null and .value.releases.totalCount <= 100) | .key + "\tlist\t" +
        ([.value.releases.nodes[] | {"tag_name": .tagName, "name": .name, "draft": .isDraft, "prerelease": .isPrerelease,
          "published_at": .publishedAt, "created_at": .createdAt}] | to_json(0))),
      (select(.value.releases.totalCount != null and .value.releases.totalCount <= 100) | .key + "\tfirst\t" +
        ([.value.releases.nodes[0:1][] | {"tag_name": .tagName, "name": .name, "draft": .isDraft, "prerelease": .isPrerelease,
          "published_at": .publishedAt, "created_at": .createdAt}] | to_json(0))))' <<<"$answer" 2>/dev/null) || lines=""
    while IFS=$'\t' read -r n kind json; do
      n=${n#r}
      if [[ ! "$n" =~ ^[0-9]+$ ]] || ((n >= ${#batch[@]})); then
        continue
      fi
      repo=${batch[n]}
      # check-source.sh reads the latest release of packages with tag_version_regex as well
      if [[ "$kind" == latest ]]; then
        cached=$(_github_cached "https://api.github.com/repos/$repo/releases/latest") || break 2
        printf '%s\n' "$json" >"$cached"
      elif [[ "$kind" == list && -n "${list[$repo]:-}" ]]; then
        cached=$(_github_cached "https://api.github.com/repos/$repo/releases?per_page=100&page=1") || break 2
        printf '%s\n' "$json" >"$cached"
        # The list holds every release, and a check outside the REST budget reads more pages of it only here
        cached=$(_github_cached "https://api.github.com/repos/$repo/releases?per_page=100&page=2") || break 2
        printf '[]\n' >"$cached"
      elif [[ "$kind" == first && -n "${list[$repo]:-}" ]]; then
        cached=$(_github_cached "https://api.github.com/repos/$repo/releases?per_page=1") || break 2
        printf '%s\n' "$json" >"$cached"
      fi
    done <<<"$lines"
  done
  rm -f -- "$header"
}

# Print published_at<TAB>tag of each release in JSON $1 that passes yq filter $3
# and whose tag matches ERE $2
_release_matches() {
  local rows row
  local -a lines
  rows=$(yq -p json -r ".[] | $3 | [.published_at, .tag_name] | @tsv" <<<"$1") || return 1
  mapfile -t lines <<<"$rows"
  for row in "${lines[@]}"; do
    if [[ "${row#*$'\t'}" =~ $2 ]]; then printf '%s\n' "$row"; fi
  done
}

# Print the tag of the newest release among lines of published_at<TAB>tag on
# stdin: the one published last, or the one with the newest version
# Args: $1="version" to pick by version, $2=ERE, $3=tag_version_replace
_newest_release_tag() {
  if [[ "${1:-}" == version ]]; then
    cut -f2 | _newest_tag "$2" "${3:-}"
  else
    sort | tail -1 | cut -f2
  fi
}

# Print the newest semantic version on stdin, one a line, by SemVer 2.0, with pre-releases only when $1
# is true; build metadata after + takes no part in the order
semver_newest() {
  LC_ALL=C awk -v pre="${1:-false}" '
    # Number a as a string of digits without leading zeros: awk numbers lose digits past 2^53
    function digits(a) {
      a = a ""
      sub(/^0+/, "", a)
      return a
    }
    # 1 when number a is below number b
    function numlt(a, b) {
      a = digits(a); b = digits(b)
      return length(a) != length(b) ? length(a) < length(b) : a < b
    }
    # 1 when version a ranks below version b
    function below(a, b,   ca, cb, pa, pb, x, y, n, m, i, nx, ny) {
      sub(/\+.*/, "", a)
      sub(/\+.*/, "", b)
      ca = a; pa = ""; if (i = index(a, "-")) { ca = substr(a, 1, i - 1); pa = substr(a, i + 1) }
      cb = b; pb = ""; if (i = index(b, "-")) { cb = substr(b, 1, i - 1); pb = substr(b, i + 1) }
      split(ca, x, "."); split(cb, y, ".")
      for (i = 1; i <= 3; i++) if (digits(x[i]) != digits(y[i])) return numlt(x[i], y[i])
      if (pa == pb || pa == "") return 0
      if (pb == "") return 1
      n = split(pa, x, "."); m = split(pb, y, ".")
      for (i = 1; i <= n && i <= m; i++) {
        if (x[i] "" == y[i] "") continue
        nx = x[i] ~ /^[0-9]+$/; ny = y[i] ~ /^[0-9]+$/
        if (nx && ny) return numlt(x[i], y[i])
        if (nx || ny) return nx
        return x[i] < y[i]
      }
      return n < m
    }
    $0 == "" { next }
    pre != "true" && /^[^+]*-/ { next }
    best == "" || below(best, $0) { best = $0 }
    END { if (best != "") print best }'
}

# Print the tag on stdin, one per line, that gives the newest version
# Args: $1=tag_version_regex, $2=tag_version_replace
_newest_tag() {
  local tag version newest
  local -A tag_of=()
  while IFS= read -r tag; do
    version=$(tag_versions "$1" "$2" <<<"$tag") || return 1
    if [[ -n "$version" ]]; then
      tag_of[$version]=$tag
    fi
  done
  newest=$(printf '%s\n' "${!tag_of[@]}" | newest_version)
  if [[ -n "$newest" ]]; then
    printf '%s\n' "${tag_of[$newest]}"
  fi
}

# Print as JSON the matching release published last, or the one with the newest
# version. The API sorts by commit date, so the choice spans every page read.
# Args: $1=API URL of the repository, $2=ERE, $3=most pages of 100 to read,
#       $4="stable" to skip pre-releases, $5="version", $6=tag_version_replace
# Returns: 1 when a request fails
github_release_matching() {
  local filter='select(.published_at != null)' page json matches="" tag release count
  local -a pages=()
  if [[ "${4:-}" == stable ]]; then
    filter+=' | select(.prerelease != true)'
  fi
  for ((page = 1; page <= $3; page++)); do
    json=$(github_api "$1/releases?per_page=100&page=${page}") || return 1
    pages+=("$json")
    matches+=$(_release_matches "$json" "$2" "$filter")$'\n' || return 1
    count=$(yq -p json 'length' <<<"$json") || return 1
    ((count >= 100)) || break
  done
  tag=$(_newest_release_tag "${5:-}" "$2" "${6:-}" <<<"$matches") || return 1
  # Releases created between two reads repeat the last release of a page on
  # the next one, so the loop looks the tag up in every page
  for json in "${pages[@]}"; do
    release=$(TAG="$tag" yq -p json -o json -I0 -r '[.[] | select(.tag_name == strenv(TAG))][0]' <<<"$json")
    if [[ "$release" != null ]]; then
      printf '%s\n' "$release"
      return 0
    fi
  done
}

# === VERSIONS AND TAGS ===

# The character limit of a version, for a README cell and the journal
PKGVER_MAX=64

# Reject version $1 before sed writes it into a PKGBUILD that makepkg sources,
# where a shell metacharacter of an upstream tag would run in CI
validate_pkgver() {
  local ver="$1"
  local LC_ALL=C
  if [[ -z "$ver" ]]; then
    log_err "Version string is empty"
    return 1
  fi
  if ((${#ver} > PKGVER_MAX)); then
    log_err "Version string rejected, it has ${#ver} characters and at most ${PKGVER_MAX} are allowed"
    return 1
  fi
  if [[ ! "$ver" =~ ^[A-Za-z0-9._+]+$ ]]; then
    log_err "Version string rejected, only A-Za-z0-9 . _ + are allowed: ${ver@Q}"
    return 1
  fi
  if [[ ! "$ver" =~ [0-9] ]]; then
    log_err "Version string rejected, it holds no digit: ${ver@Q}"
    return 1
  fi
}

# Reject value $1 from a release asset name before it goes into a PKGBUILD. bash
# expands a leading ~ in an assignment, so the value starts with a letter or digit.
validate_asset_value() {
  local LC_ALL=C
  if [[ ! "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._+~-]*$ ]]; then
    log_err "Asset value rejected, it must start with a letter or a digit and hold only A-Za-z0-9 . _ + ~ -: ${1@Q}"
    return 1
  fi
}

# Check --asset value $2 against asset_var $1: a package with asset_var needs it,
# and any other package must not get it
check_asset_option() {
  if [[ -n "$1" && -z "$2" ]]; then
    log_err "'upstream.asset_var' is set, so '--asset' is needed"
    return 1
  fi
  if [[ -z "$1" && -n "$2" ]]; then
    log_err "'--asset' needs 'upstream.asset_var'"
    return 1
  fi
  [[ -z "$2" ]] || validate_asset_value "$2"
}

# Succeeds when the first number of new version $2 has at least two digits more
# than the first number of current version $1, as from 13 to 2026102100
version_jump() {
  local old new
  [[ "$1" =~ [0-9]+ ]] || return 1
  old="${BASH_REMATCH[0]}"
  [[ "$2" =~ [0-9]+ ]] || return 1
  new="${BASH_REMATCH[0]}"
  ((${#new} >= ${#old} + 2))
}

# Fails when version $4 of package $1 with file $2 goes below the pkgver of AUR .SRCINFO $3 without
# allow_downgrade, jumps from it without allow_version_jump, or an alert holds it, as fired_alerts mode $5 finds
aur_version_ok() {
  local aur_pkgver="" aur_pkgrel allow_downgrade allow_version_jump alerts held current order
  [[ ! -f "$3" ]] || aur_pkgver=$(srcinfo_pkgver "$3") || return 1
  allow_downgrade=$(pkg_bool "$2" .allow_downgrade) || return 1
  allow_version_jump=$(pkg_bool "$2" .allow_version_jump) || return 1
  if ! validate_pkgver "$aur_pkgver" 2>/dev/null; then
    current=$(pkg_get "$2" '.current // ""') || return 1
    if [[ -z "$current" ]]; then
      log_err "$1 has no 'current' to compare $4 with, and the AUR '.SRCINFO' holds no 'pkgver' that aurtomator takes ('A-Za-z0-9._+' with a digit)"
      return 1
    fi
    log_warn "The AUR '.SRCINFO' of $1 holds no 'pkgver' that aurtomator takes ('A-Za-z0-9._+' with a digit), so only 'current' counts for $4"
    return 0
  fi
  [[ "$aur_pkgver" != "$4" ]] || return 0
  order=$(vercmp "$aur_pkgver" "$4") || return 1
  if [[ "$order" -gt 0 && "$allow_downgrade" != true ]]; then
    log_err "$1 has $aur_pkgver on the AUR, and $4 is below it"
    return 1
  fi
  # Another spelling of an equal version, as 2026.1.2 of 2026.01.02, starts at pkgrel 1
  if [[ "$order" -eq 0 && "$allow_downgrade" != true ]]; then
    aur_pkgrel=$(srcinfo_value "$3" pkgrel) || return 1
    order=$(vercmp "$aur_pkgver-${aur_pkgrel:-1}" "$4-1") || return 1
    if [[ "$order" -gt 0 ]]; then
      log_err "$1 has $aur_pkgver-$aur_pkgrel on the AUR, and $4-1 is below it"
      return 1
    fi
  fi
  if version_jump "$aur_pkgver" "$4" && [[ "$allow_version_jump" != true ]]; then
    log_err "$1 has $aur_pkgver on the AUR, and $aur_pkgver to $4 is a version jump"
    return 1
  fi
  alerts=$(fired_alerts "$2" "$aur_pkgver" "$4" "$5") || return 1
  held=$(awk -F'\t' '$1 == "hold" { print $2; exit }' <<<"$alerts") || return 1
  if [[ -n "$held" ]]; then
    log_err "$1 has $aur_pkgver on the AUR, and an alert holds $aur_pkgver to $4: $held"
    return 1
  fi
}

# Succeeds when $1 is a real date in the form YYYY-MM-DD
valid_date() {
  local day
  day=$(date -u -d "$1" +%F 2>/dev/null) && [[ "$day" == "$1" ]]
}

# Succeeds when $1 is a real UTC time in the form YYYY-MM-DDTHH:MM:SSZ
valid_time() {
  local time
  time=$(date -u -d "$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null) && [[ "$time" == "$1" ]]
}

# Prints the seconds in environment variable $1, or $2 when it is unset or empty. Only digits
# reach (( )), where bash runs $(...) in an array subscript and reads 010 as octal.
env_seconds() {
  local -x LC_ALL=C
  local value="${!1:-$2}"
  if [[ ! "$value" =~ ^(0|[1-9][0-9]{0,5})$ ]]; then
    log_err "'$1' must be a whole number of seconds from 0 to 999999: ${value@Q}"
    return 1
  fi
  printf '%s\n' "$value"
}

# Prints the first day, YYYY-MM-DD, on which package file $1 may be pushed
# again, or nothing without a cooldown. Returns 1 when a field is not valid.
cooldown_until() {
  local file="$1" days last strategy today
  days=$(pkg_get "$file" '.cooldown_days // ""') || return 1
  if [[ -z "$days" ]]; then
    days=0
    strategy=$(pkg_get "$file" .strategy) || return 1
    [[ "$strategy" != git-latest ]] || days=7
  fi
  # Only digits reach (( )): bash runs $(...) in an array subscript there
  if [[ ! "$days" =~ ^(0|[1-9][0-9]{0,2})$ ]] || ((days > 365)); then
    echo "'cooldown_days' must be a whole number from 0 to 365: $days" >&2
    return 1
  fi
  last=$(pkg_get "$file" '.last_updated // ""') || return 1
  [[ -n "$last" ]] || return 0
  if ! valid_date "$last"; then
    echo "'last_updated' must be a date YYYY-MM-DD: $last" >&2
    return 1
  fi
  # validate-pkg.sh refuses this date too, which would hold every push until that day
  today=$(date -u +%F) || return 1
  if [[ "$last" > "$today" ]]; then
    echo "'last_updated' is later than today: $last" >&2
    return 1
  fi
  ((days != 0)) || return 0
  date -u -d "$last + $days days" +%F
}

# bsdtar in UTF-8, since it fails on a name outside ASCII in the C locale, which the callers set
utf8_bsdtar() {
  LC_ALL=C.UTF-8 bsdtar "$@"
}

# Set HTTPS_REMOTE and HTTPS_OPTIONS, the address and the options with which git reads HTTPS URL $1 over https
# past an insteadOf of the user to ssh. Rewrites to https, such as to a mirror, stay.
https_remote() {
  local url
  HTTPS_REMOTE=$1 HTTPS_OPTIONS=()
  url=$(git ls-remote --get-url "$1" 2>/dev/null) || return 0
  [[ "$url" != https://* ]] || return 0
  # The user has no insteadOf for this name, and --config-env takes a URL with = in it, unlike -c
  export HTTPS_REMOTE=aurtomator-https:
  HTTPS_OPTIONS=("--config-env=url.$1.insteadOf=HTTPS_REMOTE")
}

# Print the options of git clone, one per line, that keep the hooks and the template of the user out, whatever form
# of their git config sets them: writes to .git would go through the links of a template
no_hook_options() {
  local event
  printf '%s\n' --template= --config core.hooksPath=/dev/null
  for event in post-checkout pre-commit prepare-commit-msg commit-msg post-commit post-rewrite pre-push \
    reference-transaction post-index-change pre-auto-gc; do
    printf '%s\n' --config "hook.$event.enabled=false"
  done
}

# Print the tags of the git repository at HTTPS URL $1, one per line, or commit<TAB>tag with $2 = commits.
# Runs with --update have no time limit. The variables that end a stall win over the http section of the user.
remote_tags() {
  local rc=0 refs only=(--refs)
  [[ "${2:-}" != commits ]] || only=()
  refs=$(download_temp) || return 1
  if ! git_request_begin "$1"; then
    rm -f -- "$refs"
    return 1
  fi
  https_remote "$1"
  # The refs take at most MAX_ANSWER_MB, and an ignored SIGXFSZ makes a write past it fail
  # Empty GIT_ASKPASS and credential.helper turn off core.askPass, SSH_ASKPASS and the credential helpers
  # of the user, which GIT_TERMINAL_PROMPT=0 leaves on
  (trap '' XFSZ && ulimit -f $((${MAX_ANSWER_MB:-50} * 1024)) &&
    GIT_ALLOW_PROTOCOL=https GIT_TERMINAL_PROMPT=0 GIT_ASKPASS='' \
      GIT_HTTP_LOW_SPEED_LIMIT=102400 GIT_HTTP_LOW_SPEED_TIME=60 \
      exec git -c credential.helper= "${HTTPS_OPTIONS[@]}" ls-remote --tags "${only[@]}" "$HTTPS_REMOTE" >"$refs") || rc=$?
  request_end "$rc"
  if ((rc == 0)) && ((${#only[@]} == 0)); then
    # The line of <tag>^{} names the commit of an annotated tag, and the line of <tag> its tag object
    LC_ALL=C awk -F '\t' '{
        name = $2
        sub(/^refs\/tags\//, "", name)
        peeled = sub(/\^\{\}$/, "", name)
        if (!(name in commit)) order[++n] = name
        if (peeled || !(name in commit)) commit[name] = $1
      }
      END { for (i = 1; i <= n; i++) print commit[order[i]] "\t" order[i] }' "$refs" || rc=$?
  elif ((rc == 0)); then
    cut -f2 <"$refs" | sed 's|^refs/tags/||' || rc=$?
  fi
  rm -f -- "$refs"
  return "$rc"
}

# Succeeds when git sends URL $1 an Authorization header from its config. git skips an http.extraHeader less
# specific than one before it, and an empty value drops the headers before it.
_sends_authorization() {
  local entry url value last config="" i=0 sent=false
  local -a entries
  nul_fields entries git config --null --get-regexp '^http\.(.*\.)?extraheader$' || return 1
  for entry in "${entries[@]}"; do
    url=${entry%%$'\n'*} value=${entry#*$'\n'}
    url=${url#http.} url=${url%extraheader}
    url=${url%.} url=${url//\\/\\\\}
    config+="[http${url:+ \"${url//\"/\\\"}\"}]"$'\n'"extraHeader = $((++i))"$'\n'
    # git prints the last header that it sends to the URL: this one, unless git skips it
    last=$(git config --file - --get-urlmatch http.extraHeader "$1" <<<"$config") || last=""
    if [[ "$last" != "$i" ]]; then
      continue
    elif [[ -z "$value" ]]; then
      sent=false
    elif [[ "${value,,}" == authorization:* ]]; then
      sent=true
    fi
  done
  $sent
}

# Print the tag names of GitHub repository $1, owner/repo, as remote_tags with its $2. GITHUB_TOKEN goes in
# the environment, hidden from ps, after the GIT_CONFIG_COUNT keys, so insteadOf and proxy of the user stay.
github_tags() {
  (
    local n=${GIT_CONFIG_COUNT:-0} basic
    if [[ -n "${GITHUB_TOKEN:-}" && ! "$n" =~ ^[0-9]+$ ]]; then
      echo "GIT_CONFIG_COUNT is no number: $n" >&2
      return 1
    fi
    # git sends each extraHeader, so the token stays out beside an Authorization header of the user. It skips one
    # less specific than one before it, such as a header of the user for the owner, so the key names the whole URL
    if [[ -n "${GITHUB_TOKEN:-}" ]] && ! _sends_authorization "https://github.com/$1.git"; then
      basic=$(printf 'x-access-token:%s' "$GITHUB_TOKEN" | base64 -w0) || return 1
      export "GIT_CONFIG_KEY_$((10#$n))=http.https://github.com/$1.git.extraHeader"
      export "GIT_CONFIG_VALUE_$((10#$n))=Authorization: Basic $basic" GIT_CONFIG_COUNT=$((10#$n + 1))
    fi
    remote_tags "https://github.com/$1.git" "${2:-}"
  )
}

# Print the newest version on stdin by vercmp, which splits off pkgrel at a dash.
# The comparison drops the dashes before a letter and turns any other dash into a dot.
newest_version() {
  local version key newest="" newest_key="" i text order=1
  local -a all_versions keys
  mapfile -t all_versions
  # [A-Za-z] takes the letters of the locale, and CI runs in C.UTF-8
  text=$(printf '%s\n' "${all_versions[@]}" | LC_ALL=C sed -E 's/-+([A-Za-z])/\1/g; s/-/./g') || return 1
  # The text lacks the keys of the empty versions at the end, which the loop skips
  text_lines keys "$text"
  for i in "${!all_versions[@]}"; do
    version=${all_versions[i]} key=${keys[i]:-}
    [[ -n "$version" ]] || continue
    [[ -z "$newest" ]] || order=$(vercmp "$key" "$newest_key") || return 1
    if ((order > 0)); then
      newest=$version
      newest_key=$key
    fi
  done
  if [[ -n "$newest" ]]; then
    printf '%s\n' "$newest"
  fi
}

# The tags of the form v1.2.3 or 1.2.3 among tags $1, one per line. Tag strategies
# without tag_version_regex read only these, so pre-releases are never the version.
release_tags() {
  grep -E '^v?[0-9]+(\.[0-9]+)*$' <<<"$1" || (($? == 1))
}

# Print tag_version_replace $1 with \1 to \9 filled from the groups in BASH_REMATCH and
# \p with time $2. Fails when it names a group the regex does not have, or \p without $2.
tag_version_fill() {
  local template="$1" time="${2:-}" version="" i n
  for ((i = 0; i < ${#template}; i++)); do
    n=${template:i+1:1}
    if [[ "${template:i:1}" == "\\" && "$n" == [1-9] ]]; then
      if ((n >= ${#BASH_REMATCH[@]})); then
        echo "'tag_version_replace' names \\$n, a group 'tag_version_regex' does not have" >&2
        return 1
      fi
      version+=${BASH_REMATCH[n]}
      i=$((i + 1))
    elif [[ "${template:i:1}" == "\\" && "$n" == p ]]; then
      if [[ -z "$time" ]]; then
        echo "'tag_version_replace' holds \\p, which only 'github-nightly' fills" >&2
        return 1
      fi
      version+=$time
      i=$((i + 1))
    else
      version+=${template:i:1}
    fi
  done
  printf '%s\n' "$version"
}

# The version in each tag on stdin, one per line: tag_version_replace filled from
# the groups of tag_version_regex, or with no regex the tag minus a leading v
# Args: $1=tag_version_regex or empty, $2=tag_version_replace (default \1), $3=time for \p
tag_versions() {
  local regex="$1" replace="${2:-\\1}" time="${3:-}" tag
  while IFS= read -r tag; do
    if [[ -z "$regex" ]]; then
      printf '%s\n' "${tag#v}"
    elif [[ "$tag" =~ $regex ]]; then
      tag_version_fill "$replace" "$time" || return 1
    fi
  done
}

# The highest version among the tags of a tag strategy. Without tag_version_regex
# only the tags of the form v1.2.3 or 1.2.3 count.
# Args: $1=tags, one per line, $2=tag_version_regex, $3=tag_version_replace
# Returns: 1 with the reason on stderr when no tag gives a version
latest_tag_version() {
  local tags="$1" regex="$2" replace="${3:-}" version
  if [[ -z "$regex" ]]; then
    tags=$(release_tags "$tags")
    if [[ -z "$tags" ]]; then
      echo "No tag of the form v1.2.3 or 1.2.3; set 'upstream.tag_version_regex'" >&2
      return 1
    fi
  fi
  version=$(tag_versions "$regex" "$replace" <<<"$tags" | newest_version)
  if [[ -z "$version" ]]; then
    echo "No tag gives a version with 'upstream.tag_version_regex' '$regex', tags read: $(grep -c . <<<"$1")" >&2
    return 1
  fi
  echo "$version"
}

# grep starts a match at each place the first part of a pattern takes, so a page with a long run
# of what it takes costs time that grows with the square of the run
CAPTURE_TIMEOUT=30

# Print the first capture group of every match of ERE $1 in stdin. bash takes the
# group, so no sed delimiter limits the pattern.
capture_matches() {
  local pattern="$1" match matches rc=0
  matches=$(timeout --kill-after=5 "$CAPTURE_TIMEOUT" grep -oE -e "$pattern") || rc=$?
  if ((rc == 124 || rc == 137)); then
    echo "The pattern took more than $CAPTURE_TIMEOUT s on the page" >&2
    return 1
  fi
  [[ -n "$matches" ]] || return 0
  while IFS= read -r match; do
    if [[ "$match" =~ $pattern ]]; then
      printf '%s\n' "${BASH_REMATCH[1]}"
    fi
  done <<<"$matches"
}

# bash compiles a pattern again for each line it reads, and the cost of a compile grows with
# the parts of the pattern, a loop after a group and an anchor inside it
REGEX_MAX_CHARS=256 REGEX_MAX_REPEAT=64 REGEX_MAX_PARTS=128

# Succeeds when regex $1 holds at most REGEX_MAX_CHARS characters
_regex_short() {
  local LC_ALL=C
  if ((${#1} > REGEX_MAX_CHARS)); then
    log_err "The regex holds more than $REGEX_MAX_CHARS characters"
    return 1
  fi
}

# Succeeds when the count $1 of a counted repeat is at most REGEX_MAX_REPEAT
_repeat_count_ok() {
  if ((${#1} > 3 || 10#${1:-0} > REGEX_MAX_REPEAT)); then
    log_err "The regex repeats a part more than $REGEX_MAX_REPEAT times"
    return 1
  fi
}

# Succeeds when ERE $1 repeats no part past REGEX_MAX_REPEAT, holds at most REGEX_MAX_PARTS
# parts with its repeats written out, loops only after an atom and has anchors at its ends
_ere_bounded() {
  local LC_ALL=C re="$1" interval='^[{]([0-9]*)(,([0-9]*))?[}]' c rest i=0 j d=0 p lo hi
  local anchor='The regex has an anchor other than ^ at its start or $ at its end'
  # Per depth of groups: the parts of the closed alternatives, of the open one and of its last
  # element, and 1 when that element is an atom, the one element *, + and {n,} may follow
  local -a alt=(0) seq=(0) last=(0) atom=(0)
  while ((i < ${#re} && alt[d] + seq[d] <= REGEX_MAX_PARTS)); do
    c=${re:i:1} i=$((i + 1))
    if [[ "$c" == '(' ]]; then
      d=$((d + 1))
      alt[d]=0 seq[d]=0 last[d]=0 atom[d]=0
      continue
    elif [[ "$c" == '|' ]]; then
      alt[d]=$((alt[d] + seq[d] + 1)) seq[d]=0 last[d]=0 atom[d]=0
      continue
    elif [[ "$c" == ')' ]] && ((d > 0)); then
      p=$((alt[d] + seq[d] + 1)) d=$((d - 1))
      seq[d]=$((seq[d] + p)) last[d]=$p atom[d]=0
      continue
    elif [[ "$c" == [*+?] ]] || { [[ "$c" == '{' && "${re:i-1}" =~ $interval ]] && [[ -n "${BASH_REMATCH[1]}${BASH_REMATCH[2]}" ]]; }; then
      case "$c" in
        '*') lo=0 hi=-1 ;;
        '+') lo=1 hi=-1 ;;
        '?') lo=0 hi=1 ;;
        *)
          _repeat_count_ok "${BASH_REMATCH[1]}" || return 1
          _repeat_count_ok "${BASH_REMATCH[3]}" || return 1
          lo=$((10#${BASH_REMATCH[1]:-0})) hi=$((10#${BASH_REMATCH[3]:-0}))
          [[ -n "${BASH_REMATCH[2]}" ]] || hi=$lo
          [[ -z "${BASH_REMATCH[2]}" || -n "${BASH_REMATCH[3]}" ]] || hi=-1
          i=$((i - 1 + ${#BASH_REMATCH[0]}))
          ;;
      esac
      if ((hi < 0 && last[d] && ! atom[d])); then
        log_err "The regex puts *, + or {n,} after a group or a repeat"
        return 1
      fi
      p=$((hi < 0 ? lo + 1 : hi > 0 ? hi : 1))
      seq[d]=$((seq[d] + last[d] * (p - 1))) last[d]=$((last[d] * p)) atom[d]=0
      continue
    elif [[ "$c" == "\\" ]]; then
      c=${re:i:1} i=$((i + 1))
      if [[ -n "$c" && "bB<>\`'" == *"$c"* ]]; then
        log_err "$anchor"
        return 1
      fi
      # glibc tries every split of the subject among the groups for a back reference
      if [[ "$c" == [0-9] ]]; then
        log_err "The regex has a back reference, \\$c"
        return 1
      fi
    elif [[ "$c" == '[' ]]; then
      j=$i
      [[ "${re:j:1}" != '^' ]] || j=$((j + 1))
      [[ "${re:j:1}" != ']' ]] || j=$((j + 1))
      while ((j < ${#re})) && [[ "${re:j:1}" != ']' ]]; do
        rest=${re:j:2}
        if [[ "$rest" == '[:' || "$rest" == '[=' || "$rest" == '[.' ]]; then
          # Classes, equivalence classes and collating symbols end at :] =] or .]
          rest=${re:j+2}
          [[ "$rest" == *"${re:j+1:1}]"* ]] && rest=${rest#*"${re:j+1:1}]"} || rest=''
          j=$((${#re} - ${#rest}))
        else
          j=$((j + 1))
        fi
      done
      i=$((j + 1))
    elif [[ "$c" == '^' || "$c" == '$' ]] && [[ "$c$i" != '^1' && "$c$i" != "\$${#re}" ]]; then
      log_err "$anchor"
      return 1
    fi
    seq[d]=$((seq[d] + 1)) last[d]=1 atom[d]=1
  done
  while ((d > 0)); do
    p=$((alt[d] + seq[d] + 1)) d=$((d - 1))
    seq[d]=$((seq[d] + p))
  done
  if ((alt[0] + seq[0] > REGEX_MAX_PARTS)); then
    log_err "The regex holds more than $REGEX_MAX_PARTS parts with its repeats written out"
    return 1
  fi
}

# Succeeds when bash accepts ERE $1, as capture_matches needs. bash refuses some
# patterns that grep -E takes, (?:x) and *x among them.
ere_valid() {
  local rc=0
  _regex_short "$1" || return 1
  _ere_bounded "$1" || return 1
  # [[ =~ ]] returns 2 for a pattern bash cannot compile
  # shellcheck disable=SC2319
  [[ "" =~ $1 ]] 2>/dev/null || rc=$?
  ((rc != 2))
}

# Succeeds when grep -P compiles Perl regex $1. github-nightly reads the version
# out of a release body with such a regex.
pcre_valid() {
  local bound bounds rc=0
  _regex_short "$1" || return 1
  # PCRE2 takes blanks around the numbers of a bound, and grep exits 1 for a regex without bounds
  bounds=$(LC_ALL=C grep -oE '[{][[:blank:]]*([0-9]+[[:blank:]]*(,[[:blank:]]*[0-9]*)?|,[[:blank:]]*[0-9]+)[[:blank:]]*[}]' <<<"$1" | LC_ALL=C grep -oE '[0-9]+') || (($? == 1)) || return 1
  while IFS= read -r bound; do
    _repeat_count_ok "$bound" || return 1
  done <<<"$bounds"
  # grep exits 2 for a pattern it cannot compile
  grep -qP -e "$1" </dev/null 2>/dev/null || rc=$?
  ((rc != 2))
}

# Print the start of a loop over $1 packages in run $2: a step of 0.618 of $1 that shares no factor
# with it, so the packages that a budget leaves out of one run are near the start of the next
loop_start() {
  local count=$1 stride a b rest
  stride=$((count * 618 / 1000))
  ((stride > 0)) || stride=1
  while :; do
    a=$count b=$stride
    while ((b > 0)); do
      rest=$((a % b)) a=$b b=$rest
    done
    ((a != 1)) || break
    stride=$((stride + 1))
  done
  echo "$(($2 % count * stride % count))"
}

# === LOGGING ===

# Two spaces follow every mark: terminals that ignore the U+FE0F of ⚠️ and ℹ️ draw these one cell wide
log_ok() { printf '✅  %s\n' "$*" >&2; }
log_warn() { printf '⚠️  %s\n' "$*" >&2; }
log_err() { printf '❌  %s\n' "$*" >&2; }
log_info() { printf 'ℹ️  %s\n' "$*" >&2; }
log_new() { printf '✨  %s\n' "$*" >&2; }
