#!/usr/bin/env bash
#
# check-all.sh - Check all packages for updates, optionally update them
#
# Usage: ./scripts/check-all.sh [--update | --prepare <dir> | --verify <dir> | --publish <dir> | --rules <dir>]
#                               [--rules-later] [--dry-run]
#
# Without a mode: only checks and reports
# With --update: runs update-pkg.sh for each outdated package
# With --prepare <dir>: runs update-pkg.sh --prepare <dir>/prepared for each
#   package the check run found outdated, and copies the statuses to <dir>/status
# With --verify <dir>: runs verify-pkg.sh for each package in <dir>/prepared
#   and removes the ones that fail
# With --publish <dir>: runs publish-pkg.sh for each package the check run
#   found outdated, with the version it found, and keeps its other statuses
# With --rules <dir>: runs the requires rules of each package from current to the version the check
#   run found, and writes the version and their lines, or error and the reason, to <dir>/<package>
# --prepare, --verify, --publish and --rules run no strategy.
# With --rules-later: a check run runs no requires rule and lists the packages that need them in _rules
# With --dry-run: runs update-pkg.sh or publish-pkg.sh with --dry-run
#
# Writes the status of each package to .status/ under AURTOMATOR_DATA_DIR,
# where update-readme.sh and the issue steps read it.

set -euo pipefail
SCRIPT_DIR=${BASH_SOURCE[0]%/*}
[[ "$SCRIPT_DIR" != "${BASH_SOURCE[0]}" ]] || SCRIPT_DIR=.
# shellcheck source=lib.sh
source "$SCRIPT_DIR/lib.sh"
require_cmd yq
require_cmd vercmp

# The GitLab tokens stay in this shell for check-update.sh alone, since makepkg runs PKGBUILD code
for token_var in "${!GITLAB_TOKEN_@}"; do
  export -n "${token_var?}"
done

MODE=check
WORK_DIR=""
DRY_RUN=""
RULES_LATER=""

# Time budget of one package, in seconds: for its version check, and for
# its update, verify or publish
CHECK_TIMEOUT=$(env_seconds AURTOMATOR_CHECK_TIMEOUT 120) || exit 1
UPDATE_TIMEOUT=$(env_seconds AURTOMATOR_UPDATE_TIMEOUT 300) || exit 1

# Time budget of the verify loop, in seconds: no package starts after it,
# so the verify job ends within its 30 minutes
VERIFY_BUDGET=$(env_seconds AURTOMATOR_VERIFY_BUDGET 1200) || exit 1

# Time budget of the loop of a check run, in seconds: no check and no step of a check starts
# after it, so the check job ends within its 30 minutes
CHECK_BUDGET=$(env_seconds AURTOMATOR_CHECK_BUDGET 1200) || exit 1
# Seconds of that budget that steps before this script spent, as Fetch GitLab tags of the workflow
CHECK_SPENT=$(env_seconds AURTOMATOR_CHECK_SPENT 0) || exit 1

# Time budget of the publish loop, in seconds: no publish starts after it,
# so the publish job ends within its 30 minutes
PUBLISH_BUDGET=$(env_seconds AURTOMATOR_PUBLISH_BUDGET 1200) || exit 1
# Epoch second of the workflow by which each publish ends with its bound, so update-readme.sh and the
# steps after this script end within the 30 minutes of the job; empty outside the workflow
PUBLISH_DEADLINE=${AURTOMATOR_PUBLISH_DEADLINE:-}
if [[ -n "$PUBLISH_DEADLINE" ]] && ! (LC_ALL=C && [[ "$PUBLISH_DEADLINE" =~ ^[1-9][0-9]{0,11}$ ]]); then
  log_err "'AURTOMATOR_PUBLISH_DEADLINE' must be an epoch second: ${PUBLISH_DEADLINE@Q}"
  exit 1
fi

# Seconds of the budgets of check and publish that update-readme.sh takes after this script, and that
# the list of the packages that miss a key takes after the loop of --rules-later
README_BUDGET=$(env_seconds AURTOMATOR_README_BUDGET 0) || exit 1
REQUIREMENTS_BUDGET=$(env_seconds AURTOMATOR_REQUIREMENTS_BUDGET 120) || exit 1

# Pause, in seconds, before a package whose check failed is checked again
RECHECK_DELAY=$(env_seconds AURTOMATOR_RECHECK_DELAY 60) || exit 1

# The UTC day of the run, for the cooldown
TODAY=$(date -u +%F)

# Packages without current_source whose sources a check run compares with the AUR sums; the loop
# starts at another package in each run, so the next ones get theirs in the next runs
readonly SOURCE_FIRST_MAX=20
SOURCE_FIRSTS=0

# Runs a command under timeout, which ends its children as well. --update runs
# it bare: under timeout git and ssh cannot read a passphrase from the terminal.
# Args: $1=budget in seconds, the command after it
bounded() {
  local budget="$1"
  shift
  if [[ "$MODE" == "update" ]]; then
    "$@"
  else
    timeout --kill-after=30 "$budget" "$@"
  fi
}

# Prints fired_alerts of package file $1 from version $2 to $3 under the check timeout, since
# bash matches each alert in one call that no check of the time reaches
bounded_alerts() {
  local -x RULES_DEADLINE=""
  # imports ends 10 s before the timeout with a note, so the lines of changed and unmet go out
  [[ "$MODE" == update ]] || RULES_DEADLINE=$((EPOCHSECONDS + CHECK_TIMEOUT - 10))
  # shellcheck disable=SC2016
  bounded "$CHECK_TIMEOUT" bash -c 'source "$1/scripts/lib.sh" && fired_alerts "${@:2}"' _ "$AURTOMATOR_DIR" "$@"
}

# Prints yes when the requires rules run for package file $1, and no otherwise, under the check timeout
bounded_rules_needed() {
  # shellcheck disable=SC2016
  bounded "$CHECK_TIMEOUT" bash -c 'source "$1/scripts/lib.sh" && requires_needed "$2"' _ "$AURTOMATOR_DIR" "$1"
}

# Runs check-update.sh for package $1 under the check timeout, with the GitLab tokens, in a subshell
bounded_check() {
  local var
  for var in "${!GITLAB_TOKEN_@}"; do
    export "${var?}"
  done
  bounded "$CHECK_TIMEOUT" "${AURTOMATOR_DIR}/scripts/check-update.sh" "$1"
}

# Errors keep their last bytes, since a server writes the stderr of git. With the line that
# counts the bytes cut, a status fits the 4000 characters that an issue shows.
ERROR_MAX=3900

# Prints the error of a per-package script: its stderr without the lines of log_info and the mark of
# log_err, or the budget it ran out of and the URL $4 of a request in flight. $1=exit code, $2=stderr file, $3=budget
script_error() {
  case "$1" in
    124 | 137) echo "${4:+$4: }timed out after $3 s" ;;
    *) last_bytes "$2" | LC_ALL=C sed '/^ℹ️  /d; s/^❌  //' ;;
  esac
}

# Prints file $1 whole, or the count of the bytes cut and its last ERROR_MAX bytes
last_bytes() {
  local size text cut LC_ALL=C
  size=$(wc -c <"$1")
  if ((size <= ERROR_MAX)); then
    cat -- "$1"
    return
  fi
  text=$(tail -c "$ERROR_MAX" -- "$1")
  cut=$((size - ERROR_MAX))
  # The cut can fall inside a character of UTF-8
  while [[ "$text" == [$'\x80'-$'\xbf']* ]]; do
    text=${text:1}
    cut=$((cut + 1))
  done
  printf '[first %s bytes cut]\n%s\n' "$cut" "$text"
}

# Prints status $1 with a space for each tab and control character but newlines, since
# the records of a run split their lines at tabs
status_text() {
  printf '%s\n' "$1" | shown_text
}

# Prints stdin with a space for each tab and control character but newlines: the errors and
# warnings of a check hold text of upstream and the AUR, which a terminal would act on
shown_text() {
  LC_ALL=C tr '\001-\011\013-\037\177' ' '
}

# Clears the requests of a check that exited with $1 and prints the URL of the one that failed. After a
# timeout that is the request in flight, and its host turns silent when a HEAD request of 10 s gets no status.
request_done() {
  local url="" check rc=0 code
  host_memory || return 0
  if [[ "$1" == 124 || "$1" == 137 ]] && { read -r url && read -r check; } <"$AURTOMATOR_HOSTS_DIR/request"; then
    code=$(curl -qgsI -o /dev/null --max-time 10 --proto '=https' -A "$USER_AGENT" -w '%{http_code}' "$check" 2>/dev/null) || rc=$?
    if ((rc == 28)) && [[ "$code" == 000 ]]; then
      remember_host "$url"
    fi
  elif [[ "$1" != 0 ]]; then
    read -r url <"$AURTOMATOR_HOSTS_DIR/failed" || url=""
  fi
  : >"$AURTOMATOR_HOSTS_DIR/request"
  : >"$AURTOMATOR_HOSTS_DIR/failed"
  [[ -z "$url" ]] || printf '%s\n' "$url"
}

# Prints the file of the last download line of makepkg in output file $1 when no other line follows,
# in the translation of pacman-scripts that the locale gives: the download in flight at a timeout
makepkg_download() {
  local mesg
  mesg=$(TEXTDOMAIN=pacman-scripts TEXTDOMAINDIR=/usr/share/locale gettext 'Downloading %s...' 2>/dev/null) ||
    mesg='Downloading %s...'
  [[ "$mesg" == *%s* ]] || mesg='Downloading %s...'
  LC_ALL=C awk -v pre="  -> ${mesg%%\%s*}" -v post="${mesg#*%s}" '/^(  -> |==> |✅|⚠️|❌|ℹ️|✨)/ { file = "" }
    length($0) > length(pre) + length(post) && index($0, pre) == 1 &&
      substr($0, length($0) - length(post) + 1) == post {
      file = substr($0, length(pre) + 1, length($0) - length(pre) - length(post))
    }
    END { if (file != "") print file }' "$1"
}

# Prints the URL of the last line "==> ERROR: Failure while downloading <url>" of makepkg in output
# file $1; the lines of VCS sources name no URL
makepkg_failed() {
  LC_ALL=C awk '/^==> ERROR: Failure while downloading [^ ]+$/ { url = $NF } END { if (url != "") print url }' "$1"
}

# Succeeds when a check that failed with exit code $1 gets a second pass: none
# after a timeout, none when the host of its failed request $2 is silent
second_pass() {
  local host
  (($1 != 124 && $1 != 137)) || return 1
  host_memory && host=$(url_host "$2") || return 0
  ! grep -qxF -e "$host" "$AURTOMATOR_HOSTS_DIR/silent"
}

# Notes for _hosts the host of URL $2, the failed request of package $1, or no host
note_failed_host() {
  local host
  if host=$(url_host "$2"); then
    FAILED_HOSTS[$1]=$host
  else
    unset 'FAILED_HOSTS[$1]'
  fi
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --update)
      MODE=update
      shift
      ;;
    --rules-later)
      RULES_LATER=1
      shift
      ;;
    --prepare | --verify | --publish | --rules)
      if [[ -z "${2:-}" ]]; then
        echo "$1 needs a directory" >&2
        exit 1
      fi
      MODE="${1#--}"
      WORK_DIR="$2"
      shift 2
      ;;
    --dry-run)
      DRY_RUN="--dry-run"
      shift
      ;;
    -h | --help)
      sed -n '3,23p' "$0"
      exit 0
      ;;
    *)
      echo "Unknown option: $1" >&2
      exit 1
      ;;
  esac
done
if [[ -n "$RULES_LATER" && "$MODE" != check ]]; then
  echo "--rules-later goes with a check run alone" >&2
  exit 1
fi

# The memory of the hosts that did not answer in this run, for the requests of the checks and the
# updates, and the run cache of archdb.sh for the modes that run strategies or rules
unset AURTOMATOR_HOSTS_DIR AURTOMATOR_RUN_CACHE
AURTOMATOR_HOSTS_DIR=$(mktemp -d)
export AURTOMATOR_HOSTS_DIR
if [[ "$MODE" == check || "$MODE" == update || "$MODE" == rules ]]; then
  AURTOMATOR_RUN_CACHE=$(mktemp -d)
  export AURTOMATOR_RUN_CACHE
fi
trap 'rm -rf "$AURTOMATOR_HOSTS_DIR" ${AURTOMATOR_RUN_CACHE:+"$AURTOMATOR_RUN_CACHE"}' EXIT
: >"$AURTOMATOR_HOSTS_DIR/silent"
: >"$AURTOMATOR_HOSTS_DIR/request"
: >"$AURTOMATOR_HOSTS_DIR/failed"

STATUS_DIR="${AURTOMATOR_DATA_DIR}/.status"

# --prepare, --verify, --publish and --rules run no strategy: they take the statuses of
# the check run, read here before the run clears .status/
declare -A CHECKED=()
if [[ "$MODE" =~ ^(prepare|verify|publish|rules)$ ]] && [[ ! -L "$STATUS_DIR" ]]; then
  for status_file in "$STATUS_DIR"/*; do
    [[ -f "$status_file" && ! -L "$status_file" ]] || continue
    CHECKED["${status_file##*/}"]=$(<"$status_file")
  done
fi

# Failed verifies, exit code 3 of a moved AUR repo included, take the update
# out with update_failed. Only package names from packages/ reach a path.
if [[ "$MODE" == "verify" ]]; then
  # Slow sources early in the list would take the budget of the same packages in every run, so each
  # run of the workflow starts the loop at another package, and runs by hand at another one each hour
  verify_files=()
  for pkg_file in "${AURTOMATOR_DATA_DIR}"/packages/*.yml; do
    if [[ -f "$pkg_file" ]]; then
      verify_files+=("$pkg_file")
    fi
  done
  verify_start=0
  if ((${#verify_files[@]} > 0)) && (LC_ALL=C && [[ "${GITHUB_RUN_NUMBER:-}" =~ ^(0|[1-9][0-9]{0,8})$ ]]); then
    verify_start=$(loop_start "${#verify_files[@]}" "$GITHUB_RUN_NUMBER")
  elif ((${#verify_files[@]} > 0)); then
    epoch=$(date -u +%s)
    verify_start=$(loop_start "${#verify_files[@]}" "$((epoch / 3600))")
  fi
  # Packages on this list keep the status of the check run in publish, so only this loop writes it
  rm -f "${WORK_DIR}/status/_unverified"
  # The sources whose checksums differ from those of the AUR, for their issues
  mkdir -p "${WORK_DIR}/status"
  : >"${WORK_DIR}/status/_moved"
  for pkg_file in "${verify_files[@]:verify_start}" "${verify_files[@]:0:verify_start}"; do
    pkg_name=$(package_name "$pkg_file") || continue
    prepared="${WORK_DIR}/prepared/${pkg_name}"
    if [[ -L "${WORK_DIR}/prepared" || ! -d "$prepared" ]]; then
      continue
    fi
    if ((SECONDS >= VERIFY_BUDGET)); then
      log_warn "$pkg_name: 'verify' ran out of its $((VERIFY_BUDGET / 60)) minutes in this run"
      rm -rf "$prepared"
      mkdir -p "${WORK_DIR}/status"
      printf '%s\n' "$pkg_name" >>"${WORK_DIR}/status/_unverified"
      continue
    fi

    # The version and the asset value come from the check run, as for
    # --publish, so the prepared files cannot pick what verify downloads
    found="${CHECKED[$pkg_name]:-}"
    version=""
    case "$found" in
      "new_version: "* | "available_downgrade: "* | "new_build: "* | "source_check: "*) version="${found#*: }" ;;
      "arch_back: "*) version=$(arch_status_version "${found#arch_back: }") || version="" ;;
    esac
    sources_flag=""
    [[ "$found" != "source_check: "* ]] || sources_flag=--sources
    # accept in _sources rebuilds the version with the sources that accept_moved names, and verify reads them again
    rebuild_flag="" accepted="" accepted_tag=""
    if [[ "$found" != "source_check: "* ]]; then
      accepted=$(awk -F'\t' -v p="$pkg_name" '$1 "" == p "" { l = ($4 == "accept") ? $2 "\t" $3 "\t" $5 : "" } END { print l }' \
        <<<"${CHECKED[_sources]:-}")
    fi
    if [[ -n "$accepted" ]]; then
      rebuild_flag=--rebuild accepted_tag=${accepted##*$'\t'} accepted=${accepted%$'\t'*}
    fi
    asset_regex=$(pkg_get "$pkg_file" '.upstream.asset_regex // ""')
    asset=""
    [[ -z "$asset_regex" ]] || asset=$(awk -F'\t' -v p="$pkg_name" '$1 "" == p "" { v = $2 } END { print v }' <<<"${CHECKED[_assets]:-}")
    arch_record=$(awk -F'\t' -v p="$pkg_name" '$1 "" == p "" { l = $0 } END { print l }' <<<"${CHECKED[_arches]:-}")
    arch_out=""
    verify_rc=0
    in_flight=""
    if ! validate_pkgver "$version" 2>/dev/null; then
      verify_rc=1
      verify_err="no new version from the check run"
    elif [[ -n "$asset_regex" ]] && ! validate_asset_value "$asset" 2>/dev/null; then
      verify_rc=1
      verify_err="no asset value from the check run"
    elif [[ -n "$arch_record" ]] && ! arch_out=$(arch_record_out "$arch_record" "$version"); then
      verify_rc=1
      verify_err="invalid arch record from the check run"
    else
      err_file=$(mktemp)
      # verify-pkg.sh writes the URL of each download it starts to AURTOMATOR_DOWNLOAD_NOTE
      download_note=$(mktemp)
      AURTOMATOR_DOWNLOAD_NOTE=$download_note bounded "$UPDATE_TIMEOUT" "${AURTOMATOR_DIR}/scripts/verify-pkg.sh" \
        "$pkg_name" "$version" "$prepared" ${asset:+--asset} ${asset:+"$asset"} ${arch_record:+--arch-out} ${arch_record:+"$arch_out"} ${rebuild_flag:+"$rebuild_flag"} \
        ${sources_flag:+"$sources_flag"} ${accepted:+--source} ${accepted:+"${accepted%%$'\t'*}"} ${accepted:+"${accepted#*$'\t'}"} \
        ${accepted_tag:+--source-tag} ${accepted_tag:+"$accepted_tag"} 2>"$err_file" || verify_rc=$?
      in_flight=$(request_done "$verify_rc")
      download_url=$(head -n 1 -- "$download_note") || exit 1
      verify_err=$(script_error "$verify_rc" "$err_file" "$UPDATE_TIMEOUT" "$download_url")
      rm -f "$err_file" "$download_note"
    fi
    [[ -z "$verify_err" ]] || printf '%s\n' "$verify_err" >&2

    # Publish takes the host of the request a verify failed on for the host issues
    rm -f "${WORK_DIR}/hosts/${pkg_name}"
    case "$verify_rc" in
      0) ;;
      # The AUR keeps its files, and the issue of the moved source names the checksums
      4)
        moved_line=""
        if [[ -f "$prepared/moved" && ! -L "$prepared/moved" ]]; then
          moved_line=$(head -n 1 -- "$prepared/moved")
        fi
        rm -rf "$prepared"
        rm -f "${WORK_DIR}/status/${pkg_name}"
        if moved_line_ok "$pkg_name"$'\t'"$moved_line"; then
          log_warn "$pkg_name: a source of $version has other checksums than those of the AUR"
          echo "moved: ${version}" >"${WORK_DIR}/status/${pkg_name}"
          printf '%s\t%s\n' "$pkg_name" "$moved_line" >>"${WORK_DIR}/status/_moved"
        else
          log_err "Failed to verify $pkg_name"
          echo "update_failed: verify-pkg.sh named no source that moved" >"${WORK_DIR}/status/${pkg_name}"
        fi
        ;;
      *)
        log_err "Failed to verify $pkg_name"
        rm -rf "$prepared"
        mkdir -p "${WORK_DIR}/status"
        rm -f "${WORK_DIR}/status/${pkg_name}"
        status_text "update_failed: ${verify_err}" >"${WORK_DIR}/status/${pkg_name}"
        if host=$(url_host "$in_flight"); then
          mkdir -p "${WORK_DIR}/hosts"
          printf '%s\n' "$host" >"${WORK_DIR}/hosts/${pkg_name}"
        fi
        ;;
    esac
  done
  exit 0
fi

# The rules job of CI runs the requires rules of the packages with a status, and the other YAMLs give their
# pin_from; the version and the lines of the rules, or error and the reason, go to <dir>/<package>
if [[ "$MODE" == rules ]]; then
  mkdir -p "$WORK_DIR"
  for pkg_file in "${AURTOMATOR_DATA_DIR}"/packages/*.yml; do
    [[ -f "$pkg_file" && ! -L "$pkg_file" ]] || continue
    pkg_name=$(package_name "$pkg_file") || continue
    [[ -n "${CHECKED[$pkg_name]+set}" ]] || continue
    found="${CHECKED[$pkg_name]:-}"
    version=""
    case "$found" in
      "new_version: "* | "available_downgrade: "* | "new_build: "*) version="${found#*: }" ;;
      "arch_back: "*) version=$(arch_status_version "${found#arch_back: }") || version="" ;;
    esac
    err_file=$(mktemp)
    rules_rc=0
    lines=""
    if ! validate_pkgver "$version" 2>/dev/null; then
      rules_rc=1
      echo "no new version from the check run" >"$err_file"
    elif ! current=$(pkg_get "$pkg_file" '.current // ""' 2>"$err_file"); then
      rules_rc=1
    else
      lines=$(bounded_alerts "$pkg_file" "$current" "$version" requires 2>"$err_file") ||
        rules_rc=$?
    fi
    if ((rules_rc != 0)); then
      rules_err=$(script_error "$rules_rc" "$err_file" "$CHECK_TIMEOUT")
      log_err "Failed to run the 'requires' rules of $pkg_name: $(status_text "$rules_err")"
      status_text "error"$'\n'"$rules_err" >"${WORK_DIR}/${pkg_name}"
    else
      printf 'version\t%s\n%s' "$version" "${lines:+$lines$'\n'}" >"${WORK_DIR}/${pkg_name}"
      rule_lines=0
      [[ -z "$lines" ]] || rule_lines=$(wc -l <<<"$lines")
      log_info "'requires' rules of $pkg_name $version: $rule_lines line(s)"
    fi
    rm -f "$err_file"
  done
  exit 0
fi

rm -rf "$STATUS_DIR"
mkdir -p "$STATUS_DIR"
# The issues job reads the sources of the packages, the sources that moved from them, the commits
# of others under a push and the commit times of synced pushes
: >"${STATUS_DIR}/_sources"
: >"${STATUS_DIR}/_moved"
: >"${STATUS_DIR}/_others"
: >"${STATUS_DIR}/_synced"
if [[ "$MODE" == "prepare" || "$MODE" == "publish" ]]; then
  printf '%s' "${CHECKED[_sources]:+${CHECKED[_sources]}$'\n'}" >"${STATUS_DIR}/_sources"
  _clean_sources "${STATUS_DIR}/_sources"
fi
if [[ "$MODE" == "publish" && -d "${WORK_DIR}/status" && ! -L "${WORK_DIR}/status" && -f "${WORK_DIR}/status/_moved" &&
  ! -L "${WORK_DIR}/status/_moved" ]]; then
  cat -- "${WORK_DIR}/status/_moved" >"${STATUS_DIR}/_moved"
  _clean_moved "${STATUS_DIR}/_moved"
fi

# Failed requests for the latest release record nothing, so they close no
# issue; --prepare and --publish carry the record of the check run
AURTOMATOR_VERSION=$(aurtomator_version)
[[ -z "$AURTOMATOR_VERSION" ]] || log_info "aurtomator $AURTOMATOR_VERSION"
if [[ "$MODE" == "prepare" || "$MODE" == "publish" ]]; then
  if [[ "${CHECKED[_upstream]:-}" =~ ^(newer|current):\ [0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    printf '%s\n' "${CHECKED[_upstream]}" >"${STATUS_DIR}/_upstream"
  fi
  if [[ -n "${CHECKED[_requirements]+set}" ]]; then
    printf '%s' "${CHECKED[_requirements]:+${CHECKED[_requirements]}$'\n'}" >"${STATUS_DIR}/_requirements"
  fi
elif [[ -n "$AURTOMATOR_VERSION" ]]; then
  if UPSTREAM_STATUS=$(upstream_status); then
    printf '%s\n' "$UPSTREAM_STATUS" >"${STATUS_DIR}/_upstream"
    [[ "$UPSTREAM_STATUS" != newer:* ]] || log_warn "aurtomator ${UPSTREAM_STATUS#newer: } is out, this repository runs $AURTOMATOR_VERSION"
  else
    log_warn "Could not read the latest aurtomator release"
  fi
fi

# Prints the update_failed status that prepare or verify wrote for package $1, with the reason of
# a check_failed of prepare, or one of its own when there is none, or the moved status of verify
handed_failure() {
  local status_dir="${WORK_DIR}/status"
  local file="${status_dir}/$1"
  if [[ -d "$status_dir" && ! -L "$status_dir" && -f "$file" && ! -L "$file" ]] &&
    ! _has_nul "$file"; then
    local handed head moved version
    # PKGBUILD code of prepare can write this file, and only verify writes _moved, at the version of the check run
    moved=$(head -c 300 -- "$file")
    if [[ "$moved" == "moved: "* ]] && version=$(checked_version "$1" 2>/dev/null) && [[ "${moved#moved: }" == "$version" ]] &&
      awk -F'\t' -v p="$1" '$1 "" == p "" { found = 1 } END { exit !found }' "${STATUS_DIR}/_moved"; then
      printf '%s\n' "$moved"
      return
    fi
    head=$(head -c 14 -- "$file")
    if [[ "$head" == update_failed: || "$head" == "check_failed: " ]]; then
      handed=$(last_bytes "$file")
      handed=${handed#check_failed: }
      [[ "$handed" == update_failed:* ]] || handed="update_failed: $handed"
      status_text "$handed"
      return
    fi
  fi
  echo "update_failed: prepare and verify handed over no update"
}

# Prints the host that prepare or verify handed over as hosts/$1 for the failed update of package $1.
# PKGBUILD code of prepare can write the file, so it counts for its own package and names one plain host.
handed_host() {
  local dir="${WORK_DIR}/hosts" host
  if [[ ! -d "$dir" || -L "$dir" || ! -f "$dir/$1" || -L "$dir/$1" ]] || _has_nul "$dir/$1"; then
    return 0
  fi
  host=$(head -c 256 -- "$dir/$1") || return 0
  if (LC_ALL=C && [[ "$host" =~ ^[a-z0-9.-]+$ ]]); then
    printf '%s\n' "$host"
  fi
}

# Succeeds when status/_unverified of the handoff lists package $1: verify lists the packages it had no time
# for, and the publish job every package after a failed verify and those whose YAML changed during the run
unverified() {
  local file="${WORK_DIR}/status/_unverified"
  [[ -d "${WORK_DIR}/status" && ! -L "${WORK_DIR}/status" && -f "$file" && ! -L "$file" ]] &&
    grep -qxF -e "$1" -- "$file"
}

updated=0
dry_runs=0
checked=0

# Prints the version the check run found, as check-update.sh prints it; it prints
# a skipped, held or pending version too, and the checks below apply to it again
# Args: $1=package name
checked_version() {
  local status="${CHECKED[$1]:-}"
  case "$status" in
    "new_version: "* | "available_downgrade: "* | "new_build: "* | "source_check: "* | "downgrade_skipped: "* | "jump_skipped: "* | "held: "* | "pending: "*)
      if ! validate_pkgver "${status#*: }" 2>/dev/null; then
        echo "invalid status from the check run" >&2
        return 1
      fi
      echo "${status#*: }"
      ;;
    "arch_back: "*)
      if ! arch_status_version "${status#arch_back: }"; then
        echo "invalid status from the check run" >&2
        return 1
      fi
      ;;
    up_to_date) ;;
    check_failed:*)
      echo "${status#check_failed: }" >&2
      return 1
      ;;
    *)
      echo "not checked before '--prepare'" >&2
      return 1
      ;;
  esac
}

# Appends the alerts that fired for a package to _alerts, where the issue
# steps read their notes: the package, a tab and a line of fired_alerts
# Args: $1=package name, $2=output of fired_alerts
record_alerts() {
  [[ -z "$2" ]] || awk -v p="$1" '{ print p "\t" $0 }' <<<"$2" >>"${STATUS_DIR}/_alerts"
}

# Replaces the lines of package $1 in _alerts with the alerts of its file $2 from version $3 to the version $4
# of a synced push, which --publish reads offline
sync_alerts() {
  local alerts kept file="${STATUS_DIR}/_alerts"
  if ! alerts=$(bounded_alerts "$2" "$3" "$4" offline); then
    log_warn "$1: the alerts up to $4 could not be read, so the notice of its synced push names none"
    alerts=""
  fi
  if [[ -f "$file" ]]; then
    kept=$(awk -F'\t' -v p="$1" '$1 "" != p ""' "$file")
    [[ -z "$kept" ]] || kept+=$'\n'
    printf '%s' "$kept" >"$file"
  fi
  record_alerts "$1" "$alerts"
}

# The package files of strategy pypi under the PEP 503 name of their upstream.registry, one
# path a line, which read_projects fills once from the files without pin_from
declare -A PROJECT_FILES=()
# The package files that are links, which the runs never read, so they count for every project
LINKED_FILES=""
PROJECTS_READ=""

read_projects() {
  local file name stem strategy registry
  [[ -z "$PROJECTS_READ" ]] || return 0
  PROJECTS_READ=1
  for file in "${plain_files[@]}"; do
    if [[ -L "$file" ]]; then
      stem=${file##*/}
      stem=${stem%.yml}
      # run_package writes a status only for links with a valid package name
      if (LC_ALL=C && [[ "$stem" =~ ^[a-z0-9][a-z0-9.+_-]*$ ]]); then
        LINKED_FILES+="$file"$'\n'
      fi
      continue
    fi
    [[ -f "$file" ]] && strategy=$(pkg_get "$file" '.strategy // ""' 2>/dev/null) && [[ "$strategy" == pypi ]] || continue
    registry=$(pkg_get "$file" '.upstream.registry // ""' 2>/dev/null) || continue
    name=$(pypi_name "$registry") || continue
    PROJECT_FILES[$name]+="$file"$'\n'
  done
}

# Succeeds when package file $1 is in RECHECK
in_recheck() {
  local file
  for file in "${RECHECK[@]}"; do
    [[ "$file" != "$1" ]] || return 0
  done
  return 1
}

# Succeeds for status $1 of a package of a project after its check, or in --publish after its
# push, when its version in the AUR is the newest release of the project or goes there in this run
project_at_newest() {
  case "$1" in
    up_to_date | "updated: "* | "downgrade: "* | "rebuilt: "* | "arch_added: "* | "new_build: "* | "arch_back: "* | "source_check: "* | "moved: "*) return 0 ;;
    "new_version: "* | "available_downgrade: "*) [[ "$MODE" == check || -n "$DRY_RUN" ]] ;;
    *) return 1 ;;
  esac
}

# Succeeds when package $2 of file $1, from version $3 to $4 in pass $5, waits for a package of the
# project of its upstream.pin_from: held, in RECHECK in pass 1, or short of the release that pins $4
companion_waits() {
  local pin_from name main main_name status
  pin_from=$(pkg_get "$1" '.upstream.pin_from // ""') || return 1
  [[ -n "$pin_from" ]] || return 1
  name=$(pypi_name "$pin_from") || return 1
  read_projects
  while IFS= read -r main; do
    [[ -n "$main" ]] || continue
    if [[ -L "$main" ]]; then
      main_name=${main##*/}
      main_name=${main_name%.yml}
    else
      main_name=$(package_name "$main" 2>/dev/null) || continue
    fi
    status=""
    [[ ! -f "${STATUS_DIR}/${main_name}" ]] || status=$(<"${STATUS_DIR}/${main_name}")
    if [[ "$status" == "held: "* ]]; then
      log_warn "$2: update ${3:-none} → $4 waits for the held update of $main_name"
      echo "held: $4" >"${STATUS_DIR}/$2"
      record_alerts "$2" "wait"$'\t'"Waits for the held update of $main_name"
      record_alerts "$main_name" "notice"$'\t'"$2 waits for this update"
      return 0
    fi
    if (($5 == 1)) && in_recheck "$main"; then
      log_info "$2 waits for the second check of $main_name"
      echo "unchecked: waits for the second check of $main_name" >"${STATUS_DIR}/$2"
      RECHECK+=("$1")
      return 0
    fi
    if ! project_at_newest "$status"; then
      log_warn "$2: update ${3:-none} → $4 waits for the update of $main_name"
      # --publish keeps the status of the check run, so the next run publishes the update
      if [[ "$MODE" == publish ]]; then
        printf '%s\n' "${CHECKED[$2]:-}" >"${STATUS_DIR}/$2"
      else
        echo "held: $4" >"${STATUS_DIR}/$2"
        record_alerts "$2" "wait"$'\t'"Waits for the update of $main_name"
      fi
      return 0
    fi
  done <<<"${PROJECT_FILES[$name]:-}$LINKED_FILES"
  return 1
}

# Prints the alert lines of package $1 for --prepare and --publish: the lines of the check run,
# those of the rules job in $3, then those of offline rules in $2 that the check run lacks
publish_alerts() {
  local checked line
  if ! checked=$(checked_alerts "$1"); then
    printf '%s\n' "$checked" >&2
    return 1
  fi
  [[ -z "$checked" ]] || printf '%s\n' "$checked"
  [[ -z "${3:-}" ]] || printf '%s\n' "$3"
  while IFS= read -r line; do
    [[ -z "$line" ]] || grep -qxF -e "$line" <<<"$checked" || printf '%s\n' "$line"
  done <<<"$2"
}

# Prints the lines of the rules job for package $1 of _rules from <dir>/rules as fired_alerts prints them,
# nothing for another package; fails with the reason without a file of the version of the check run
rules_handed() {
  local dir="${WORK_DIR}/rules" file line message lines="" size first rest version re=$'^(hold|notice|wait)\t[^\t]+$'
  grep -qxF -e "$1" <<<"${CHECKED[_rules]:-}" || return 0
  file="$dir/$1"
  if [[ ! -d "$dir" || -L "$dir" || ! -f "$file" || -L "$file" ]] || _has_nul "$file" ||
    ! size=$(stat -c %s -- "$file") || ((size > 65536)) ||
    ! first=$(head -n 1 -- "$file") || ! rest=$(tail -n +2 -- "$file"); then
    echo "the rules job handed over no result"
    return 1
  fi
  if [[ "$first" == error ]]; then
    message=$(shown_text <<<"$rest")
    echo "${message:+requires rules: }${message:-the rules job failed}"
    return 1
  fi
  # Attempts of a run hand over the rules of the version of their check run
  if ! version=$(checked_version "$1" 2>/dev/null) || [[ "$first" != "version"$'\t'"$version" ]]; then
    echo "the rules job handed over no result"
    return 1
  fi
  # builder of the rules job writes the file, and a line it cannot read could hold a hold
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ -n "$line" ]] || continue
    if [[ ! "$line" =~ $re ]] || has_control "$line"; then
      echo "the rules job handed over a line it cannot read"
      return 1
    fi
    lines+="$line"$'\n'
  done <<<"$rest"
  printf '%s' "$lines"
}

# Prints the lines of _alerts of the check run for package $1 as fired_alerts prints them; fails with
# the reason on a line of $1 of another form or with control characters, as builder of check writes it
checked_alerts() {
  local line lines="" re=$'^([^\t]+)\t(hold|notice|wait)\t([^\t]+)$'
  while IFS= read -r line; do
    [[ "$line" == "$1"$'\t'* ]] || continue
    if [[ ! "$line" =~ $re ]] || has_control "$line"; then
      echo "the check run handed over a line of _alerts it cannot read"
      return 1
    fi
    lines+="${BASH_REMATCH[2]}"$'\t'"${BASH_REMATCH[3]}"$'\n'
  done <<<"${CHECKED[_alerts]:-}"
  printf '%s' "$lines"
}

# Sets ASSET_VALUE from check-asset.sh, or from the check run in --prepare and
# --publish, and records it in _assets. Fast failures go on the second pass.
# Args: $1=package file, $2=package name, $3=version, $4=pass, 1 or 2
# Returns: 1 after writing the status of a pending value or a failure
find_asset() {
  local rc=0 err_file err in_flight
  if [[ "$MODE" == "prepare" || "$MODE" == "publish" ]]; then
    if [[ "${CHECKED[$2]:-}" == "pending: "* ]]; then
      printf '%s\n' "${CHECKED[$2]}" >"${STATUS_DIR}/$2"
      return 1
    fi
    ASSET_VALUE=$(awk -F'\t' -v p="$2" '$1 "" == p "" { v = $2 } END { print v }' <<<"${CHECKED[_assets]:-}")
    if ! validate_asset_value "$ASSET_VALUE" 2>/dev/null; then
      echo "check_failed: no asset value from the check run" >"${STATUS_DIR}/$2"
      return 1
    fi
  else
    step_time_left "$2" || return 1
    err_file=$(mktemp)
    ASSET_VALUE=$(bounded "$CHECK_TIMEOUT" "${AURTOMATOR_DIR}/scripts/check-asset.sh" "$2" "$3" 2>"$err_file") || rc=$?
    in_flight=$(request_done "$rc")
    err=$(script_error "$rc" "$err_file" "$CHECK_TIMEOUT" "$in_flight")
    rm -f "$err_file"
    note_failed_host "$2" "$in_flight"
    if ((rc == 3)); then
      status_text "$err" >&2
      echo "pending: $3" >"${STATUS_DIR}/$2"
      return 1
    fi
    if ((rc != 0)); then
      log_err "Failed to check $2: $(status_text "$err")"
      status_text "check_failed: ${err}" >"${STATUS_DIR}/$2"
      if (($4 == 1)) && second_pass "$rc" "$in_flight"; then
        RECHECK+=("$1")
      fi
      return 1
    fi
  fi
  printf '%s\t%s\n' "$2" "$ASSET_VALUE" >>"${STATUS_DIR}/_assets"
}

# Succeeds for package file $1 of a strategy whose versions are GitHub tags, or the assets of a fixed one
source_strategy() {
  local strategy fixed
  strategy=$(pkg_get "$1" '.strategy // ""') || exit 1
  case "$strategy" in
    github-release | github-tag) return 0 ;;
  esac
  fixed=$(fixed_tag_used "$1") || exit 1
  [[ "$fixed" == yes ]]
}

# Sets SOURCE_COMMIT, SOURCE_ASSETS, SOURCE_TAG and SOURCE_NAMES to what check-source.sh reads for version $2 of
# package $1. Failures leave them empty with a warning, and the status stays as it is.
observe_source() {
  local rc=0 err_file err line in_flight re=$'^([0-9a-f]{40})\t([0-9a-f]{64})?\t([^\t]+)\t([^\t]*)$'
  SOURCE_COMMIT="" SOURCE_ASSETS="" SOURCE_TAG="" SOURCE_NAMES="" SOURCE_SEEN=1
  err_file=$(mktemp)
  line=$(bounded "$CHECK_TIMEOUT" "${AURTOMATOR_DIR}/scripts/check-source.sh" "$1" "$2" 2>"$err_file") || rc=$?
  in_flight=$(request_done "$rc") || return 1
  err=$(script_error "$rc" "$err_file" "$CHECK_TIMEOUT" "$in_flight")
  rm -f "$err_file"
  if ((rc == 0)) && [[ "$line" =~ $re ]] && ! has_control "$line"; then
    SOURCE_COMMIT=${BASH_REMATCH[1]} SOURCE_ASSETS=${BASH_REMATCH[2]} SOURCE_TAG=${BASH_REMATCH[3]}
    SOURCE_NAMES=${BASH_REMATCH[4]}
    return 0
  fi
  ((rc != 0)) || err="check-source.sh printed ${line@Q}"
  log_warn "$1: the sources of $2 stay unchecked in this run: $(status_text "$err")"
}

# Print field<TAB>value for each field of map $2 of package file $1, or of map $3, whose value in $2 is
# not what upstream gives: SOURCE_COMMIT for commit, SOURCE_ASSETS for assets
source_map_diff() {
  local field value other observed whole=false
  # Without map $3 the fields that map $2 leaves out count too
  [[ -z "${3:-}" ]] || source_map_ok "$1" "$3" || whole=true
  for field in commit assets; do
    value=$(pkg_get "$1" ".$2.$field // \"\"") || return 1
    other=""
    [[ -n "$value" || -z "${3:-}" ]] || other=$(pkg_get "$1" ".$3.$field // \"\"") || return 1
    [[ -n "$value" || -n "$other" || "$whole" == true ]] || continue
    observed=$SOURCE_COMMIT
    [[ "$field" == commit ]] || observed=$SOURCE_ASSETS
    [[ "$value" == "$observed" ]] || printf '%s\t%s\n' "$field" "$value"
  done
}

# Log each line of $3, which source_map_diff printed for the accept_moved of package $1 at version $2
log_accept_diff() {
  local field value observed
  while IFS=$'\t' read -r field value; do
    observed=$SOURCE_COMMIT
    [[ "$field" == commit ]] || observed=$SOURCE_ASSETS
    log_warn "$1: 'accept_moved' names $field ${value:-none}, and upstream gives ${observed:-none} for $2"
  done <<<"$3"
}

# Sets SOURCE_FLAG for up-to-date package $2 (file $1) at version $3: accept for an accept_moved of what upstream gives,
# check for a current_source of other sources or none in the first checks of the run with SOURCE_FIRST, else nothing
source_current() {
  local file="$1" pkg="$2" version="$3" record=false accept=false diff fixed
  SOURCE_FLAG="" SOURCE_FIRST=""
  ! source_map_ok "$file" current_source || record=true
  ! source_map_ok "$file" accept_moved || accept=true
  if [[ "$record" == false && "$accept" == false ]] && ((SOURCE_FIRSTS >= SOURCE_FIRST_MAX)); then
    return 0
  fi
  observe_source "$pkg" "$version"
  [[ -n "$SOURCE_COMMIT" ]] || return 0
  if [[ "$accept" == true ]]; then
    diff=$(source_map_diff "$file" accept_moved current_source) || return 1
    if [[ -z "$diff" ]]; then
      SOURCE_FLAG=accept
      return 0
    fi
    log_accept_diff "$pkg" "$version" "$diff"
  fi
  if [[ "$record" == true ]]; then
    diff=$(source_map_diff "$file" current_source) || return 1
    [[ -z "$diff" ]] || SOURCE_FLAG=check
  elif ((SOURCE_FIRSTS < SOURCE_FIRST_MAX)); then
    SOURCE_FLAG=check SOURCE_FIRST=true
  fi
  # Upstream uploads the assets of fixed tags anew, and prepare hands over the files of the AUR when their checksums stay
  if [[ "$SOURCE_FLAG" == check ]]; then
    fixed=$(fixed_tag_used "$file") || return 1
    [[ "$fixed" != yes ]] || SOURCE_FLAG=accept
  fi
}

# Sets SOURCE_COMMIT, SOURCE_ASSETS and SOURCE_FLAG from the line of package $1 in _sources of the check run
handed_source() {
  local line re=$'^[^\t]+\t([0-9a-f]{40})\t([0-9a-f]{64})?\t(accept)?\t'
  line=$(awk -F'\t' -v p="$1" '$1 "" == p "" { l = $0 } END { print l }' "${STATUS_DIR}/_sources")
  [[ "$line" =~ $re ]] || return 0
  SOURCE_COMMIT=${BASH_REMATCH[1]} SOURCE_ASSETS=${BASH_REMATCH[2]} SOURCE_FLAG=${BASH_REMATCH[3]}
}

# Print yes when package file $1 accepts SOURCE_COMMIT and SOURCE_ASSETS at version $2: accept_moved names
# them, or the package keeps its versions on a fixed tag and $2 is its current $3; no otherwise; fails when yq fails
accept_named() {
  local diff fixed
  if source_map_ok "$1" accept_moved; then
    diff=$(source_map_diff "$1" accept_moved current_source) || return 1
    if [[ -z "$diff" ]]; then
      echo yes
      return 0
    fi
  fi
  fixed=no
  [[ "$2" != "$3" ]] || fixed=$(fixed_tag_used "$1") || return 1
  echo "$fixed"
}

# Commit and assets of the accept_moved block, empty without one, and the head of the AUR in the hidden line of each
# open issue of a moved source, by package, split by commas: read joins the tabs around an empty field
MOVED_READ=""
declare -A MOVED_OPEN=()

# Reads MOVED_OPEN from at most 1000 open issues of label update-held that the workflow opened, once a run
read_moved_issues() {
  local LC_ALL=C json rows count page=1 title encoded body name commit assets head title_re='^✋ ([a-z0-9][a-z0-9.+_-]*): source moved$'
  local block_re=$'\naccept_moved:\n  commit: ([0-9a-f]{40})(\n  assets: ([0-9a-f]{64}))?(\n  aur: [0-9a-f]{40})?\n```'
  local head_re=$'\n<!-- aur: ([0-9a-f]{40}) -->(\n|$)'
  MOVED_READ=1
  [[ "${GITHUB_REPOSITORY:-}" =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] || return 0
  # GitHub lists 100 issues a page, and 10 pages bound the requests of the read
  while ((page <= 10)); do
    if ! json=$(github_api "https://api.github.com/repos/${GITHUB_REPOSITORY}/issues?labels=update-held&state=open&per_page=100&page=${page}"); then
      log_warn "The open issues of moved sources could not be read, so verify downloads their sources"
      # Failed reads belong to no package
      if host_memory; then
        : >"$AURTOMATOR_HOSTS_DIR/failed"
      fi
      return 0
    fi
    # Answers that yq cannot read name no issue, and their moved sources go to verify
    rows=$(yq -p json -r '.[] | select(.pull_request == null and .user.login == "github-actions[bot]") |
      [.title // "", (.body // "" | @base64)] | @tsv' <<<"$json" 2>/dev/null) || rows=""
    while IFS=$'\t' read -r title encoded; do
      [[ "$title" =~ $title_re ]] || continue
      name=${BASH_REMATCH[1]}
      body=$(base64 -d <<<"$encoded" 2>/dev/null) || continue
      body=${body//$'\r'/}
      commit="" assets="" head=""
      [[ ! "$body" =~ $head_re ]] || head=${BASH_REMATCH[1]}
      if [[ "$body" =~ $block_re ]]; then
        commit=${BASH_REMATCH[1]} assets=${BASH_REMATCH[3]}
      fi
      MOVED_OPEN[$name]="$commit,$assets,$head"
    done <<<"$rows"
    count=$(yq -p json 'length' <<<"$json" 2>/dev/null) || count=""
    [[ "$count" == 100 ]] || return 0
    page=$((page + 1))
  done
}

# Succeeds when the workflow has an open issue of the moved source of package $1
moved_open() {
  [[ -n "$MOVED_READ" ]] || read_moved_issues
  [[ -n "${MOVED_OPEN[$1]:-}" ]]
}

# Succeeds when the open issue of the moved source of package $1 (file $2) names the head of the AUR, the commit
# that upstream gives and its assets, which a current_source without assets and an issue without them leave out
moved_confirmed() {
  local commit assets current_assets="" head now rc=0
  moved_open "$1" || return 1
  IFS=, read -r commit assets head <<<"${MOVED_OPEN[$1]}"
  [[ "$commit" == "$SOURCE_COMMIT" ]] || return 1
  if source_map_ok "$2" current_source; then
    current_assets=$(pkg_get "$2" '.current_source.assets // ""') || return 1
    [[ -n "$assets$current_assets" ]] || assets=$SOURCE_ASSETS
  fi
  [[ "$assets" == "$SOURCE_ASSETS" ]] || return 1
  [[ -n "$head" ]] || return 1
  # shellcheck disable=SC2016
  now=$(bounded "$CHECK_TIMEOUT" bash -c 'source "$1/scripts/lib.sh" && aur_head "$2"' _ "$AURTOMATOR_DIR" "$1") || rc=$?
  # The read belongs to no check: a timeout can make the AUR silent, and a failed request names no later failed check
  request_done "$rc" >/dev/null
  if ((rc != 0)); then
    log_warn "$1: the head of its AUR repo could not be read, so verify downloads the sources of its open issue"
    return 1
  fi
  if [[ "$now" != "$head" ]]; then
    log_info "$1: the AUR repo has other commits than its open issue names, so verify compares the sources again"
    return 1
  fi
}

# Appends to _sources package $1 with SOURCE_COMMIT, SOURCE_ASSETS, accept for SOURCE_FLAG accept, SOURCE_TAG,
# the project and current_source of package file $2, which the issue of a moved source names, and SOURCE_NAMES
record_source() {
  local flag="" commit="" assets="" project
  [[ -n "$SOURCE_COMMIT" ]] || return 0
  [[ "$SOURCE_FLAG" != accept ]] || flag=accept
  if source_map_ok "$2" current_source; then
    commit=$(pkg_get "$2" '.current_source.commit // ""')
    assets=$(pkg_get "$2" '.current_source.assets // ""')
  fi
  project=$(pkg_get "$2" '.upstream.project // ""') || return 1
  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$1" "$SOURCE_COMMIT" "$SOURCE_ASSETS" "$flag" "$SOURCE_TAG" \
    "$project" "$commit" "$assets" "$SOURCE_NAMES" >>"${STATUS_DIR}/_sources"
}

# Appends to _others the commits of others under the push of package $1, which publish-pkg.sh lists
record_others() {
  local list="${WORK_DIR}/prepared/$1/others"
  [[ -f "$list" && ! -L "$list" ]] || return 0
  awk -v p="$1" '{ print p "\t" $0 }' "$list" >>"${STATUS_DIR}/_others"
}

# Appends to _synced the commit time of the push of package $1 whose YAML commit is missing, which
# publish-pkg.sh hands over, for the issue step
record_synced() {
  local file="${WORK_DIR}/prepared/$1/synced" time
  [[ -f "$file" && ! -L "$file" ]] || return 0
  time=$(head -c 64 "$file")
  [[ "$time" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$ ]] || return 0
  printf '%s\t%s\n' "$1" "$time" >>"${STATUS_DIR}/_synced"
}

# Print the line of package $1 in _arches of the check run. awk compares two fields that look
# like numbers as numbers, so the comparisons of names add an empty string.
arch_record_line() {
  awk -F'\t' -v p="$1" '$1 "" == p "" { l = $0 } END { print l }' <<<"${CHECKED[_arches]:-}"
}

# --publish keeps the start of the wait of record line $2 for version $3 in
# arch_wait of package file $1, until publish-pkg.sh pushes the version
keep_arch_wait() {
  local record=$'^[^\t]*\t[^\t]*\t([^\t]*)\t([^\t]*)(\t([0-9a-f]{40}))?$'
  if [[ "$MODE" != publish || -z "$2" ]] || ! arch_record_out "$2" "$3" >/dev/null || [[ ! "$2" =~ $record ]]; then
    return 0
  fi
  # Wait lines add the arches they wait for and the AUR commit that builds them
  [[ -z "${BASH_REMATCH[2]}" ]] ||
    set_arch_wait "$1" "$3" "${BASH_REMATCH[2]}" "${BASH_REMATCH[4]}" "${BASH_REMATCH[4]:+${BASH_REMATCH[1]}}"
}

# Set ARCH_OUT to the arches out of an update of $2 (file $1) to version $3, from
# check-arch.sh or _arches of the check run; a wait or a failure sets the status
find_arches() {
  local rc=0 err_file err text first second line in_flight waited commit arch_out_keys wait_re=$'^([^\n]+)\n([0-9a-f]{40})$'
  ARCH_OUT=""
  ARCH_RECORD=""
  if [[ "$MODE" == "prepare" || "$MODE" == "publish" ]]; then
    if ! line=$(arch_record_line "$2"); then
      echo "check_failed: awk cannot read the arch record of the check run" >"${STATUS_DIR}/$2"
      return 1
    fi
    if [[ "${CHECKED[$2]:-}" == "pending: "* ]]; then
      printf '%s\n' "${CHECKED[$2]}" >"${STATUS_DIR}/$2"
      [[ -z "$line" ]] || printf '%s\n' "$line" >>"${STATUS_DIR}/_arches"
      return 1
    fi
    [[ -n "$line" ]] || return 0
    if ! first=$(arch_record_out "$line" "$3"); then
      echo "check_failed: invalid arch record from the check run" >"${STATUS_DIR}/$2"
      return 1
    fi
    ARCH_OUT=$first
    ARCH_RECORD=1
    printf '%s\n' "$line" >>"${STATUS_DIR}/_arches"
    if ! keep_arch_wait "$1" "$line" "$3"; then
      echo "check_failed: arch_wait of packages/${1##*/} stays unwritten" >"${STATUS_DIR}/$2"
      return 1
    fi
    return 0
  fi
  [[ "$MODE" == check ]] || return 0
  if ! arch_out_keys=$(pkg_get "$1" '.arch_out // {} | keys | .[]'); then
    echo "check_failed: yq cannot read arch_out of packages/${1##*/}" >"${STATUS_DIR}/$2"
    return 1
  fi
  if ! missing_arch_allowed "$1"; then
    # Updates of packages that may lack no arch put back every arch of arch_out
    [[ -z "$arch_out_keys" ]] || printf '%s\t%s\t\t\n' "$2" "$3" >>"${STATUS_DIR}/_arches"
    return 0
  fi
  step_time_left "$2" || return 1
  err_file=$(mktemp)
  text=$(bounded "$CHECK_TIMEOUT" "${AURTOMATOR_DIR}/scripts/check-arch.sh" "$2" "$3" \
    ${ASSET_VALUE:+--asset} ${ASSET_VALUE:+"$ASSET_VALUE"} 2>"$err_file") || rc=$?
  in_flight=$(request_done "$rc")
  err=$(script_error "$rc" "$err_file" "$CHECK_TIMEOUT" "$in_flight")
  rm -f "$err_file"
  note_failed_host "$2" "$in_flight"
  first=${text%%$'\n'*}
  second=""
  [[ "$text" != *$'\n'* ]] || second=${text#*$'\n'}
  # Waits name their start, the arches they wait for and the AUR commit that builds them
  if ((rc == 3)) && [[ "$second" =~ $wait_re ]] && waited=${BASH_REMATCH[1]} commit=${BASH_REMATCH[2]} &&
    valid_time "$first" && arch_list_ok "$waited"; then
    status_text "$err" >&2
    echo "pending: $3" >"${STATUS_DIR}/$2"
    printf '%s\t%s\t%s\t%s\t%s\n' "$2" "$3" "$waited" "$first" "$commit" >>"${STATUS_DIR}/_arches"
    return 1
  fi
  if ((rc == 0)) && arch_record_ok "$first" "$second"; then
    [[ -z "$err" ]] || status_text "$err" >&2
    ARCH_OUT=$first
    # Lines with no arch and no wait tell prepare to put back every arch of arch_out
    if [[ -n "$first$second" || -n "$arch_out_keys" ]]; then
      printf '%s\t%s\t%s\t%s\n' "$2" "$3" "$first" "$second" >>"${STATUS_DIR}/_arches"
    fi
    return 0
  fi
  ((rc != 0 && rc != 3)) || err="check-arch.sh printed ${text@Q}"
  log_err "Failed to check $2: $(status_text "$err")"
  status_text "check_failed: ${err}" >"${STATUS_DIR}/$2"
  if (($4 == 1)) && second_pass "$rc" "$in_flight"; then
    RECHECK+=("$1")
  fi
  return 1
}

# Checks one package, then updates, prepares or publishes it by the mode and
# writes its status. Strategy checks that fail fast go on the second pass.
# Args: $1=package file, $2=pass, 1 or 2
run_package() {
  local pkg_file="$1" pass="$2"
  local pkg_name found check_cmd err_file check_rc latest check_err current asset_regex arches_read=false in_flight
  local is_downgrade cmp alerts fired line held action note push_day available pushed cmd update_rc update_err needed
  local stem yaml_name host checked_ver download rules_lines="" held_lines synced source_diff accepted current_asset arch_out_keys flag failed_url
  # The write-back of current takes regular files alone, so a linked YAML keeps its old current
  if [[ -L "$pkg_file" ]]; then
    stem="${pkg_file##*/}"
    stem="${stem%.yml}"
    log_err "packages/${stem@Q}.yml is a link, and the runs read regular files alone"
    if [[ "$MODE" == check || "$MODE" == publish ]] && (LC_ALL=C && [[ "$stem" =~ ^[a-z0-9][a-z0-9.+_-]*$ ]]); then
      ((checked++)) || true
      echo "check_failed: packages/${stem}.yml is a link, and the runs read regular files alone" >"${STATUS_DIR}/${stem}"
    fi
    return 0
  fi
  if ! pkg_name=$(package_name "$pkg_file"); then
    # Its status keeps the issues of the file name open, since its YAML is still there
    stem="${pkg_file##*/}"
    stem="${stem%.yml}"
    if [[ "$MODE" == check || "$MODE" == publish ]] && (LC_ALL=C && [[ "$stem" =~ ^[a-z0-9][a-z0-9.+_-]*$ ]]); then
      yaml_name=$(pkg_get "$pkg_file" .name 2>/dev/null) || yaml_name=""
      ((checked++)) || true
      echo "check_failed: packages/${stem}.yml: name ${yaml_name@Q} must equal the file name" >"${STATUS_DIR}/${stem}"
    fi
    return 0
  fi
  unset 'FAILED_HOSTS[$pkg_name]'
  # --prepare and --publish keep a wait for the cooldown from the check run
  if [[ "$MODE" == "prepare" || "$MODE" == "publish" ]] && [[ "${CHECKED[$pkg_name]:-}" == "cooldown: "* ]]; then
    if valid_date "${CHECKED[$pkg_name]#cooldown: }"; then
      printf '%s\n' "${CHECKED[$pkg_name]}" >"${STATUS_DIR}/${pkg_name}"
    else
      echo "check_failed: invalid status from the check run" >"${STATUS_DIR}/${pkg_name}"
    fi
    return
  fi
  # --publish keeps the status of the check run and publishes only what it found
  # outdated; only names from packages/ reach a path, never a name from WORK_DIR
  if [[ "$MODE" == "publish" ]]; then
    found="${CHECKED[$pkg_name]:-}"
    case "$found" in
      "new_version: "* | "available_downgrade: "* | "new_build: "* | "source_check: "* | "arch_back: "*)
        if ! checked_ver=$(checked_version "$pkg_name" 2>/dev/null); then
          echo "check_failed: invalid status from the check run" >"${STATUS_DIR}/${pkg_name}"
          return
        fi
        # The rules job runs the requires rules of the packages of _rules beside prepare and verify
        if ! rules_lines=$(rules_handed "$pkg_name"); then
          log_err "Failed to check $pkg_name: $(status_text "$rules_lines")"
          status_text "check_failed: ${rules_lines}" >"${STATUS_DIR}/${pkg_name}"
          return
        fi
        if [[ -L "${WORK_DIR}/prepared" || ! -d "${WORK_DIR}/prepared/${pkg_name}" ]]; then
          # Its issue lists the notes of the rules, and their hold holds the update, as the hold of
          # changed against the AUR does in prepare
          record_alerts "$pkg_name" "$rules_lines"
          if [[ $'\n'"$rules_lines" == *$'\nhold\t'* ]]; then
            echo "held: $checked_ver" >"${STATUS_DIR}/${pkg_name}"
            return
          fi
          # The check run left it for a later run, past the 100 jobs of a run, verify past its budget, or
          # publish after a change of its YAML on the branch
          if grep -qxF -e "$pkg_name" <<<"${CHECKED[_deferred]:-}" || unverified "$pkg_name"; then
            printf '%s\n' "$found" >"${STATUS_DIR}/${pkg_name}"
          else
            handed_failure "$pkg_name" >"${STATUS_DIR}/${pkg_name}"
            host=$(handed_host "$pkg_name")
            [[ -z "$host" ]] || FAILED_HOSTS[$pkg_name]=$host
          fi
          return
        fi
        # Later runs find the version again, as for a package the check run deferred
        if ((SECONDS >= PUBLISH_BUDGET - README_BUDGET)); then
          log_warn "$pkg_name: 'publish' ran out of its $((PUBLISH_BUDGET / 60)) minutes in this run"
          printf '%s\n' "$found" >"${STATUS_DIR}/${pkg_name}"
          return
        fi
        # timeout ends a publish within UPDATE_TIMEOUT and the 30 s of --kill-after
        if [[ -n "$PUBLISH_DEADLINE" ]] && ((EPOCHSECONDS + UPDATE_TIMEOUT + 30 > PUBLISH_DEADLINE)); then
          log_warn "$pkg_name: 'publish' ran out of the time of its job in this run"
          printf '%s\n' "$found" >"${STATUS_DIR}/${pkg_name}"
          return
        fi
        ;;
      up_to_date | check_failed:* | unchecked:*)
        printf '%s\n' "$found" >"${STATUS_DIR}/${pkg_name}"
        host=$(recorded_host "$pkg_name" <<<"${CHECKED[_hosts]:-}")
        if [[ "$found" == check_failed:* && -n "$host" ]]; then
          FAILED_HOSTS[$pkg_name]=$host
        fi
        return
        ;;
      "downgrade_skipped: "* | "jump_skipped: "* | "held: "* | "pending: "* | "moved: "*)
        if ! validate_pkgver "${found#*: }" 2>/dev/null; then
          echo "check_failed: invalid status from the check run" >"${STATUS_DIR}/${pkg_name}"
          return
        fi
        printf '%s\n' "$found" >"${STATUS_DIR}/${pkg_name}"
        # The issue of a held update lists the notes of the check run, since rules can read
        # upstream answers, which the job with the AUR key never asks for
        if [[ "$found" == "held: "* ]]; then
          if ! held_lines=$(checked_alerts "$pkg_name"); then
            log_err "Failed to check $pkg_name: $held_lines"
            echo "check_failed: ${held_lines}" >"${STATUS_DIR}/${pkg_name}"
            return
          fi
          record_alerts "$pkg_name" "$held_lines"
        fi
        if [[ "$found" == "pending: "* ]]; then
          line=$(arch_record_line "$pkg_name") || return 1
          keep_arch_wait "$pkg_file" "$line" "${found#pending: }"
        fi
        return
        ;;
      "")
        echo "check_failed: not checked before --publish" >"${STATUS_DIR}/${pkg_name}"
        return
        ;;
      *)
        echo "check_failed: invalid status from the check run" >"${STATUS_DIR}/${pkg_name}"
        return
        ;;
    esac
  fi
  ((pass == 2)) || ((checked++)) || true

  if [[ "$MODE" == "prepare" || "$MODE" == "publish" ]]; then
    check_cmd=(checked_version "$pkg_name")
  else
    check_cmd=(bounded_check "$pkg_name")
  fi

  err_file=$(mktemp)
  check_rc=0
  latest=$("${check_cmd[@]}" 2>"$err_file") || check_rc=$?
  in_flight=$(request_done "$check_rc")
  if ((check_rc != 0)); then
    check_err=$(script_error "$check_rc" "$err_file" "$CHECK_TIMEOUT" "$in_flight")
    rm -f "$err_file"
    log_err "Failed to check $pkg_name: $(status_text "$check_err")"
    status_text "check_failed: ${check_err}" >"${STATUS_DIR}/${pkg_name}"
    note_failed_host "$pkg_name" "$in_flight"
    if ((pass == 1)) && [[ "${check_cmd[0]}" == bounded_check ]] && second_pass "$check_rc" "$in_flight"; then
      RECHECK+=("$pkg_file")
    fi
    return
  fi
  # CI shows the output of this script alone, so the warnings of a check that passed go there
  shown_text <"$err_file" >&2
  rm -f "$err_file"

  # Up-to-date packages with asset_regex get a rebuild when the asset value of
  # their version is not current_asset; --prepare and --publish read it as a version
  current=$(pkg_get "$pkg_file" '.current // ""')
  asset_regex=$(pkg_get "$pkg_file" '.upstream.asset_regex // ""')
  ASSET_VALUE=""
  if [[ -z "$latest" && -n "$asset_regex" && "$MODE" != "prepare" && "$MODE" != "publish" ]]; then
    find_asset "$pkg_file" "$pkg_name" "$current" "$pass" || return 0
    current_asset=$(pkg_get "$pkg_file" '.current_asset // ""')
    [[ "$ASSET_VALUE" == "$current_asset" ]] || latest="$current"
  fi
  # Arches back and checks of the sources hold the version of current alone, and wait for no cooldown
  if [[ "$MODE" == publish && "$latest" != "$current" ]] &&
    [[ "${CHECKED[$pkg_name]:-}" == "arch_back: "* || "${CHECKED[$pkg_name]:-}" == "source_check: "* ]]; then
    echo "check_failed: invalid status from the check run" >"${STATUS_DIR}/${pkg_name}"
    return
  fi

  # Arches out whose archive answers again come back at the AUR version;
  # --prepare and --publish take them from the status of the check run
  ARCH_BACK=""
  ARCH_OUT=""
  ARCH_RECORD=""
  arch_out_keys=""
  if [[ -z "$latest" && "$MODE" == check ]]; then
    arch_out_keys=$(pkg_get "$pkg_file" '.arch_out // {} | keys | .[]')
  fi
  if [[ -n "$arch_out_keys" ]] && missing_arch_allowed "$pkg_file"; then
    find_arches "$pkg_file" "$pkg_name" "$current" "$pass" || return 0
    arches_read=true
    ARCH_BACK=$(arches_back "$pkg_file" "$ARCH_OUT")
    [[ -z "$ARCH_BACK" ]] || latest="$current"
  elif [[ "$MODE" == "prepare" || "$MODE" == "publish" ]] && [[ "${CHECKED[$pkg_name]:-}" == "arch_back: "* ]]; then
    ARCH_BACK="${CHECKED[$pkg_name]#arch_back: }"
    ARCH_BACK="${ARCH_BACK#* }"
  fi

  # Up-to-date packages of the GitHub strategies compare the sources of current with current_source
  SOURCE_COMMIT="" SOURCE_ASSETS="" SOURCE_TAG="" SOURCE_NAMES="" SOURCE_FLAG="" SOURCE_SEEN=""
  if [[ -z "$latest" && "$MODE" == check ]] && source_strategy "$pkg_file" && check_time_left; then
    source_current "$pkg_file" "$pkg_name" "$current"
    if [[ "$SOURCE_FLAG" == check ]]; then
      # Verify downloads the sources that the open issue of the move names no second time
      if moved_confirmed "$pkg_name" "$pkg_file"; then
        log_info "$pkg_name: the open issue of its moved source names the sources that upstream gives"
        echo "moved: ${current}" >"${STATUS_DIR}/${pkg_name}"
      else
        echo "source_check: ${current}" >"${STATUS_DIR}/${pkg_name}"
        [[ -z "$SOURCE_FIRST" ]] || SOURCE_FIRSTS=$((SOURCE_FIRSTS + 1))
      fi
      record_source "$pkg_name" "$pkg_file"
      return
    fi
    # Upstream can move the tag back to the sources of current_source, and the close step closes the issue for this line
    if [[ -z "$SOURCE_FLAG" && -n "$SOURCE_COMMIT" ]] && moved_open "$pkg_name" && source_map_ok "$pkg_file" current_source; then
      source_diff=$(source_map_diff "$pkg_file" current_source) || return 1
      [[ -n "$source_diff" ]] || record_source "$pkg_name" "$pkg_file"
    fi
    if [[ "$SOURCE_FLAG" == accept ]]; then
      latest="$current"
      [[ -z "$SOURCE_FIRST" ]] || SOURCE_FIRSTS=$((SOURCE_FIRSTS + 1))
    fi
  fi

  if [[ -z "$latest" ]]; then
    echo "up_to_date" >"${STATUS_DIR}/${pkg_name}"
    return
  fi

  # vercmp prints -1, 0 or 1 and exits 0
  is_downgrade=false
  if [[ -n "$current" ]]; then
    cmp=$(vercmp "$current" "$latest")
    if [[ "$cmp" -gt 0 ]]; then
      is_downgrade=true
    fi
  fi

  # The latest release of a GitHub project can be a maintenance release of an
  # older line, so a lower version needs allow_downgrade; a flag pkg_bool cannot read holds it
  if [[ "$is_downgrade" == "true" ]] && ! { flag=$(pkg_bool "$pkg_file" .allow_downgrade) && [[ "$flag" == true ]]; }; then
    log_warn "$pkg_name: DOWNGRADE detected $current → $latest, skipped: 'allow_downgrade' is not set"
    echo "downgrade_skipped: ${latest}" >"${STATUS_DIR}/${pkg_name}"
    return
  fi

  # First numbers that grow by two digits or more can be another version scheme,
  # such as build tags beside release tags, so they need allow_version_jump
  if version_jump "$current" "$latest" && ! { flag=$(pkg_bool "$pkg_file" .allow_version_jump) && [[ "$flag" == true ]]; }; then
    log_warn "$pkg_name: version jump $current → $latest, skipped: 'allow_version_jump' is not set"
    echo "jump_skipped: ${latest}" >"${STATUS_DIR}/${pkg_name}"
    return
  fi

  # Alerts name upstream steps that need a hand edit. Those with
  # hold: true keep the update back until the maintainer publishes it.
  step_time_left "$pkg_name" || return 0
  err_file=$(mktemp)
  check_rc=0
  if [[ "$MODE" == prepare || "$MODE" == publish ]]; then
    alerts=$(bounded_alerts "$pkg_file" "$current" "$latest" offline 2>"$err_file") || check_rc=$?
    ((check_rc != 0)) || alerts=$(publish_alerts "$pkg_name" "$alerts" "$rules_lines" 2>"$err_file") || check_rc=$?
  elif [[ -n "$RULES_LATER" ]]; then
    # The rules job of CI runs the requires rules, which download and parse releases
    alerts=$(bounded_alerts "$pkg_file" "$current" "$latest" offline 2>"$err_file") || check_rc=$?
  else
    alerts=$(bounded_alerts "$pkg_file" "$current" "$latest" 2>"$err_file") || check_rc=$?
  fi
  in_flight=$(request_done "$check_rc")
  check_err=$(script_error "$check_rc" "$err_file" "$CHECK_TIMEOUT" "${in_flight:-alerts}")
  rm -f "$err_file"
  if ((check_rc != 0)); then
    log_err "Failed to check $pkg_name: $(status_text "$check_err")"
    status_text "check_failed: ${check_err}" >"${STATUS_DIR}/${pkg_name}"
    note_failed_host "$pkg_name" "$in_flight"
    if ((pass == 1)) && [[ -n "$in_flight" ]] && second_pass "$check_rc" "$in_flight"; then
      RECHECK+=("$pkg_file")
    fi
    return
  fi
  record_alerts "$pkg_name" "$alerts"
  held=false
  mapfile -t fired <<<"$alerts"
  for line in "${fired[@]}"; do
    IFS=$'\t' read -r action note <<<"$line"
    case "$action" in
      hold)
        held=true
        log_warn "$pkg_name: update $current → $latest held: $note"
        ;;
      notice) log_warn "$pkg_name: update $current → $latest notice: $note" ;;
    esac
  done
  if [[ "$held" == true ]]; then
    echo "held: ${latest}" >"${STATUS_DIR}/${pkg_name}"
    return
  fi
  # Pinned versions move with the package of the project that pins them
  if [[ "$MODE" != prepare ]] && [[ "$latest" != "$current" ]] &&
    companion_waits "$pkg_file" "$pkg_name" "$current" "$latest" "$pass"; then
    return
  fi

  # cooldown_days holds every push back until that many days after the last one
  err_file=$(mktemp)
  check_rc=0
  push_day=$(cooldown_until "$pkg_file" 2>"$err_file") || check_rc=$?
  check_err=$(<"$err_file")
  rm -f "$err_file"
  if ((check_rc != 0)); then
    log_err "Failed to check $pkg_name: $(status_text "$check_err")"
    status_text "check_failed: ${check_err}" >"${STATUS_DIR}/${pkg_name}"
    return
  fi
  # Arches that come back give no new version, so they do not wait, and checks of the sources push nothing
  if [[ -n "$push_day" && "$TODAY" < "$push_day" && -z "$ARCH_BACK" && "${CHECKED[$pkg_name]:-}" != "source_check: "* ]]; then
    log_info "$pkg_name: ${current:-none} → $latest waits until $push_day"
    echo "cooldown: ${push_day}" >"${STATUS_DIR}/${pkg_name}"
    return
  fi

  # The asset value of a new version, once no skip or hold stops it
  if [[ -n "$asset_regex" && -z "$ASSET_VALUE" ]]; then
    find_asset "$pkg_file" "$pkg_name" "$latest" "$pass" || return 0
  fi
  if [[ "$arches_read" == false ]]; then
    find_arches "$pkg_file" "$pkg_name" "$latest" "$pass" || return 0
  fi
  # The sources of the version to publish, which publish-pkg.sh records in current_source; accept_moved
  # of them turns the version the AUR has into a rebuild
  if [[ "$MODE" == check && -z "$SOURCE_SEEN" ]] && source_strategy "$pkg_file" && check_time_left; then
    observe_source "$pkg_name" "$latest"
    if [[ -n "$SOURCE_COMMIT" ]] && source_map_ok "$pkg_file" accept_moved; then
      source_diff=$(source_map_diff "$pkg_file" accept_moved current_source) || return 1
      if [[ -z "$source_diff" ]]; then
        SOURCE_FLAG=accept
      elif [[ -z "$current" || "$latest" == "$current" ]]; then
        # Beside a new version, accept_moved names the sources of current
        log_accept_diff "$pkg_name" "$latest" "$source_diff"
      fi
    fi
  elif [[ "$MODE" == prepare || "$MODE" == publish ]]; then
    handed_source "$pkg_name"
    # The job with the AUR key checks the accept of the check run against the YAML again
    if [[ "$MODE" == publish && "$SOURCE_FLAG" == accept ]]; then
      accepted=$(accept_named "$pkg_file" "$latest" "$current") || return 1
      if [[ "$accepted" != yes ]]; then
        log_err "Failed to check $pkg_name: the check run accepts sources that 'accept_moved' does not name"
        echo "check_failed: the check run accepts sources that 'accept_moved' does not name" >"${STATUS_DIR}/${pkg_name}"
        return
      fi
    fi
  fi

  # Checks of the sources push nothing, because verify takes the files of the AUR alone
  if [[ "${CHECKED[$pkg_name]:-}" == "source_check: "* ]]; then
    available="source_check: ${latest}"
    pushed="rebuilt: ${latest}"
  elif [[ -n "$ARCH_BACK" ]]; then
    available="arch_back: ${latest} ${ARCH_BACK}"
    pushed="arch_added: ${latest} ${ARCH_BACK}"
  elif [[ "$latest" == "$current" || "$SOURCE_FLAG" == accept ]]; then
    available="new_build: ${latest}"
    pushed="rebuilt: ${latest}"
  elif [[ "$is_downgrade" == "true" ]]; then
    log_warn "$pkg_name: DOWNGRADE detected $current → $latest (mirroring upstream)"
    available="available_downgrade: ${latest}"
    pushed="downgrade: ${latest}"
  else
    available="new_version: ${latest}"
    pushed="updated: ${latest}"
  fi

  case "$MODE" in
    check)
      # The rules job of CI takes the packages of _rules
      if [[ -n "$RULES_LATER" ]]; then
        step_time_left "$pkg_name" || return 0
        err_file=$(mktemp)
        check_rc=0
        needed=$(bounded_rules_needed "$pkg_file" 2>"$err_file") || check_rc=$?
        in_flight=$(request_done "$check_rc")
        if ((check_rc != 0)) || [[ "$needed" != yes && "$needed" != no ]]; then
          check_err=$(script_error "$check_rc" "$err_file" "$CHECK_TIMEOUT" "$in_flight")
          rm -f "$err_file"
          log_err "Failed to check $pkg_name: $(status_text "${check_err:-the AUR '.SRCINFO' could not be read}")"
          status_text "check_failed: ${check_err:-the AUR '.SRCINFO' could not be read}" >"${STATUS_DIR}/${pkg_name}"
          note_failed_host "$pkg_name" "$in_flight"
          if ((pass == 1)) && [[ -n "$in_flight" ]] && second_pass "$check_rc" "$in_flight"; then
            RECHECK+=("$pkg_file")
          fi
          return
        fi
        rm -f "$err_file"
        [[ "$needed" != yes ]] || printf '%s\n' "$pkg_name" >>"${STATUS_DIR}/_rules"
      fi
      record_source "$pkg_name" "$pkg_file"
      echo "$available" >"${STATUS_DIR}/${pkg_name}"
      return
      ;;
    update)
      log_info "Updating $pkg_name to $latest"
      cmd=("${AURTOMATOR_DIR}/scripts/update-pkg.sh" "$pkg_name" "$latest" ${ASSET_VALUE:+--asset} ${ASSET_VALUE:+"$ASSET_VALUE"} ${DRY_RUN:+"$DRY_RUN"})
      ;;
    prepare)
      log_info "Preparing $pkg_name $latest"
      cmd=("${AURTOMATOR_DIR}/scripts/update-pkg.sh" "$pkg_name" "$latest" ${ASSET_VALUE:+--asset} ${ASSET_VALUE:+"$ASSET_VALUE"}
        ${ARCH_RECORD:+--arch-out} ${ARCH_RECORD:+"$ARCH_OUT"} ${SOURCE_FLAG:+--rebuild} --prepare "${WORK_DIR}/prepared")
      ;;
    publish)
      log_info "Publishing $pkg_name $latest"
      cmd=("${AURTOMATOR_DIR}/scripts/publish-pkg.sh" "$pkg_name" "$latest" "${WORK_DIR}/prepared/${pkg_name}" ${ASSET_VALUE:+--asset} ${ASSET_VALUE:+"$ASSET_VALUE"}
        ${ARCH_RECORD:+--arch-out} ${ARCH_RECORD:+"$ARCH_OUT"} ${SOURCE_FLAG:+--rebuild} ${SOURCE_COMMIT:+--source}
        ${SOURCE_COMMIT:+"$SOURCE_COMMIT"} ${SOURCE_COMMIT:+"$SOURCE_ASSETS"} ${DRY_RUN:+"$DRY_RUN"})
      ;;
  esac

  err_file=$(mktemp)
  update_rc=0
  # The output of makepkg and git shares the file, so the log keeps the order of the lines
  bounded "$UPDATE_TIMEOUT" "${cmd[@]}" 2>"$err_file" >&2 || update_rc=$?
  in_flight=$(request_done "$update_rc")
  download=$(makepkg_download "$err_file") || return 1
  update_err=$(script_error "$update_rc" "$err_file" "$UPDATE_TIMEOUT" "$download")
  # makepkg downloads the sources outside host memory, so its line of the failure names the host
  failed_url=$(makepkg_failed "$err_file")
  shown_text <"$err_file" >&2
  rm -f "$err_file"

  case "$MODE:$update_rc" in
    prepare:0 | prepare:2)
      # Pushed or synced later by --publish
      echo "$available" >"${STATUS_DIR}/${pkg_name}"
      ;;
    *:0)
      if [[ -n "$DRY_RUN" ]]; then
        # Dry runs push nothing, so the version stays one to push
        echo "$available" >"${STATUS_DIR}/${pkg_name}"
        ((dry_runs++)) || true
      else
        echo "$pushed" >"${STATUS_DIR}/${pkg_name}"
        ((updated++)) || true
        [[ "$MODE" != publish ]] || record_others "$pkg_name"
      fi
      ;;
    *:2)
      # AUR already at this version, YAML synced by update-pkg.sh or publish-pkg.sh
      echo "up_to_date" >"${STATUS_DIR}/${pkg_name}"
      ;;
    publish:4)
      # Exit code 4: an earlier attempt of the run or an own push whose YAML commit is missing
      # pushed it, and notices open on the status of a push
      echo "$pushed" >"${STATUS_DIR}/${pkg_name}"
      ((updated++)) || true
      record_others "$pkg_name"
      record_synced "$pkg_name"
      ;;
    publish:5)
      # Exit code 5: the YAML took an own push of another version or asset value, whose notice and event come from
      # the status of that push, and the next run checks this one again
      synced=$(pkg_get "$pkg_file" '.current // ""')
      cmp=0
      [[ -z "$current" ]] || cmp=$(vercmp "$synced" "$current")
      if ((cmp < 0)); then
        echo "downgrade: $synced" >"${STATUS_DIR}/${pkg_name}"
      elif [[ "$synced" == "$current" ]]; then
        echo "rebuilt: $synced" >"${STATUS_DIR}/${pkg_name}"
      else
        echo "updated: $synced" >"${STATUS_DIR}/${pkg_name}"
      fi
      # The alerts past the synced version fire again in the next run
      sync_alerts "$pkg_name" "$pkg_file" "$current" "$synced"
      ((updated++)) || true
      record_others "$pkg_name"
      record_synced "$pkg_name"
      ;;
    # Exit code 3 of publish, an AUR repo that moved after the prepare, takes the update out
    # as in verify, and the next run prepares again
    *)
      log_err "Failed to update $pkg_name to $latest"
      status_text "update_failed: ${update_err}" >"${STATUS_DIR}/${pkg_name}"
      note_failed_host "$pkg_name" "${failed_url:-$in_flight}"
      ;;
  esac
}

# Succeeds while a check run has time left for a check
check_time_left() {
  local now
  [[ "$MODE" == check ]] || return 0
  now=$(date -u +%s) || exit 1
  ((now < CHECK_END))
}

# Gives status unchecked to package $1, which the check run did not reach or did not finish.
# Such packages keep their issues and their journal row.
mark_unchecked() {
  log_warn "$1: the check ran out of its $((CHECK_BUDGET / 60)) minutes in this run"
  echo "unchecked: the check ran out of its $((CHECK_BUDGET / 60)) minutes in this run" >"${STATUS_DIR}/$1"
}

# Succeeds while a check run has time left for the next step of the check of package $1, and
# gives the package status unchecked otherwise
step_time_left() {
  check_time_left && return 0
  mark_unchecked "$1"
  return 1
}

check_files=()
# Links count wherever they lead, since the jobs hand builder each one as a link to itself
for pkg_file in "${AURTOMATOR_DATA_DIR}"/packages/*.yml; do
  [[ ! -f "$pkg_file" && ! -L "$pkg_file" ]] || check_files+=("$pkg_file")
done
# The budget of the loop holds the GraphQL fetch, which starts no request after CHECK_END. The work after
# the loop ends by TAIL_END, and the README takes the rest of the budget.
epoch=$(date -u +%s)
TAIL_END=$((epoch + CHECK_BUDGET - CHECK_SPENT - README_BUDGET))
CHECK_END=$TAIL_END
[[ -z "$RULES_LATER" ]] || CHECK_END=$((TAIL_END - REQUIREMENTS_BUDGET))

# Sets INVALID to the error lines of the offline checks of validate-pkg.sh for each package whose file
# fails them, and exits when the checks end without a result
invalid_files() {
  local results errors rc=0 kind name line start
  results=$(mktemp)
  errors=$(mktemp)
  start=$EPOCHSECONDS
  "${AURTOMATOR_DIR}/scripts/validate-pkg.sh" --all "$results" >/dev/null 2>"$errors" || rc=$?
  # The checks take time of the budget of the run before the first version check
  log_info "Offline checks of ${#check_files[@]} package file(s) took $((EPOCHSECONDS - start)) s"
  if ((rc > 1)); then
    log_err "'validate-pkg.sh --all' failed with exit code $rc: $(last_bytes "$errors" | shown_text)"
    rm -f -- "$results" "$errors"
    exit 1
  fi
  while IFS=$'\t' read -r kind name line; do
    [[ "$kind" == failed ]] || continue
    INVALID[$name]+="${INVALID[$name]:+$'\n'}$line"
  done <"$results"
  rm -f -- "$results" "$errors"
}

# The check reads the keys it knows alone, so a misspelled key of a hold or a cooldown would let the update through
declare -A INVALID=()
if [[ "$MODE" == check || "$MODE" == update ]]; then
  invalid_files
fi

# GITHUB_TOKEN allows 1000 REST requests an hour, and GraphQL reads 50 repositories in one
if [[ "$MODE" == check || "$MODE" == update ]]; then
  github_prefetch "${check_files[@]}"
fi

# The REST requests of the hour that a check run with GITHUB_TOKEN leaves to publish and the issues job,
# and the package files whose check asks REST: GitHub releases outside the answers of GraphQL, and assets
readonly REST_RESERVE=400
# The most REST requests of one check: 11 of github-release with tag_version_regex, 8 of check-asset.sh with
# the release list and one tag date of the versions after current, 1 of check-source.sh
readonly REST_PER_CHECK=20
REST_LEFT="" REST_SINCE=10
declare -A REST_FILES=()
# Checks of a run for the packages of a strategy whose host caps the requests of a day: repology.org
# counts more than 1000 a day as bulk, and a run each hour gives 40
declare -A HOST_BUDGET=([repology]="${AURTOMATOR_REPOLOGY_BUDGET:-40}")
declare -A HOST_OF=([repology]=repology.org) HELD_FILES=()
declare -a repology_files=() row_lines
if [[ "$MODE" == check ]]; then
  scan=()
  for pkg_file in "${check_files[@]}"; do
    [[ ! -f "$pkg_file" || -L "$pkg_file" ]] || scan+=("$pkg_file")
  done
  # Each field starts with x, since read joins the tabs around an empty one
  rows=$(package_rows '[filename, .strategy // "", .upstream.asset_regex // "", .upstream.project // "", .upstream.tag_version_regex // ""] |
    map("x" + tostring) | join("\t")' "${scan[@]}")
  text_lines row_lines "$rows"
  for row in "${row_lines[@]}"; do
    IFS=$'\t' read -r pkg_file strategy asset project regex <<<"$row"
    pkg_file=${pkg_file#x} strategy=${strategy#x} asset=${asset#x} project=${project#x} regex=${regex#x}
    case $strategy in
      github-release)
        url="https://api.github.com/repos/$project/releases/latest"
        [[ -z "$regex" ]] || url="https://api.github.com/repos/$project/releases?per_page=100&page=1"
        cached=""
        [[ -z "${AURTOMATOR_RUN_CACHE:-}" ]] || cached=$(_github_cached "$url")
        if [[ -n "$asset" || ! -f "$cached" ]]; then
          REST_FILES[$pkg_file]=1
        fi
        ;;
      github-nightly | github-asset) REST_FILES[$pkg_file]=1 ;;
      # check-source.sh reads the release of the tag over REST
      github-tag) REST_FILES[$pkg_file]=1 ;;
      repology) repology_files+=("$pkg_file") ;;
    esac
  done
  [[ -n "${GITHUB_TOKEN:-}" ]] || REST_FILES=()
  # Each run takes the next packages after those of the run before, by its number
  budget=${HOST_BUDGET[repology]}
  if [[ ! "$budget" =~ ^[1-9][0-9]{0,4}$ ]]; then
    log_err "'AURTOMATOR_REPOLOGY_BUDGET' must be a number of checks from 1: ${budget@Q}"
    exit 1
  fi
  if ((${#repology_files[@]} > budget)); then
    # Runs by hand take the hour in place of the run number, as verify does
    epoch=$(date -u +%s)
    run_number=$((epoch / 3600))
    ! (LC_ALL=C && [[ "${GITHUB_RUN_NUMBER:-}" =~ ^(0|[1-9][0-9]{0,8})$ ]]) || run_number=$GITHUB_RUN_NUMBER
    offset=$((run_number * budget % ${#repology_files[@]}))
    for ((i = budget; i < ${#repology_files[@]}; i++)); do
      HELD_FILES[${repology_files[(offset + i) % ${#repology_files[@]}]}]=repology
    done
  fi
fi

# Succeeds while the check of package file $1 asks no GitHub REST, or leaves REST_RESERVE after its REST_PER_CHECK
# requests; GET /rate_limit, free, runs before every tenth such check, and the checks between count down
rest_left() {
  [[ -n "${REST_FILES[$1]:-}" ]] || return 0
  if ((REST_SINCE >= 10)); then
    REST_SINCE=0
    REST_LEFT=$(github_api https://api.github.com/rate_limit 2>/dev/null | yq -p json -r '.resources.core.remaining // ""' 2>/dev/null) ||
      REST_LEFT=""
    # Failed reads belong to no package
    if host_memory; then
      : >"$AURTOMATOR_HOSTS_DIR/failed"
    fi
  fi
  REST_SINCE=$((REST_SINCE + 1))
  [[ "$REST_LEFT" =~ ^[0-9]+$ ]] || return 0
  ((REST_LEFT - REST_PER_CHECK >= REST_RESERVE)) || return 1
  REST_LEFT=$((REST_LEFT - REST_PER_CHECK))
}

# Gives status unchecked to package $1, whose host gives the run fewer checks than it has packages
mark_held_unchecked() {
  local host=${HOST_OF[$2]} budget=${HOST_BUDGET[$2]}
  log_warn "$1: $host takes $budget checks a run, so this package gets its check in a later run"
  echo "unchecked: $host takes $budget checks a run, so this package gets its check in a later run" >"${STATUS_DIR}/$1"
}

# Gives status unchecked to package $1, which rest_left kept from GitHub
mark_rest_unchecked() {
  log_warn "$1: the run keeps its last $REST_RESERVE GitHub API requests of the hour for the jobs after the check"
  echo "unchecked: the run keeps its last $REST_RESERVE GitHub API requests of the hour for the jobs after the check" >"${STATUS_DIR}/$1"
}
# Packages with upstream.pin_from wait for held updates of the project that pins them, so
# they run after the other packages, whose statuses are known then
plain_files=()
companion_files=()
for pkg_file in "${check_files[@]}"; do
  # Files that yq cannot read go with the others, and their check reports them
  pin_from=""
  if [[ -f "$pkg_file" && ! -L "$pkg_file" ]]; then
    pin_from=$(pkg_get "$pkg_file" '.upstream.pin_from // ""' 2>/dev/null) || pin_from=""
  fi
  if [[ -n "$pin_from" ]]; then
    companion_files+=("$pkg_file")
  else
    plain_files+=("$pkg_file")
  fi
done
# Slow hosts early in the list would take the budget of the same packages in
# every run, so each run of the workflow starts the check and publish loops at another package
check_start=0
if [[ "$MODE" == check || "$MODE" == publish ]] && ((${#plain_files[@]} > 0)) &&
  (LC_ALL=C && [[ "${GITHUB_RUN_NUMBER:-}" =~ ^(0|[1-9][0-9]{0,8})$ ]]); then
  check_start=$(loop_start "${#plain_files[@]}" "$GITHUB_RUN_NUMBER")
fi

RECHECK=()
declare -A FAILED_HOSTS=()
# Publish keeps the failed checks of the check run, so their hosts go to _hosts before the loop,
# for the host issues of a publish that its job stops
if [[ "$MODE" == publish ]]; then
  for pkg_file in "${check_files[@]}"; do
    [[ ! -L "$pkg_file" ]] || continue
    pkg_name=$(package_name "$pkg_file" 2>/dev/null) || continue
    [[ "${CHECKED[$pkg_name]:-}" == check_failed:* ]] || continue
    host=$(recorded_host "$pkg_name" <<<"${CHECKED[_hosts]:-}")
    [[ -z "$host" ]] || printf '%s\t%s\n' "$pkg_name" "$host"
  done | LC_ALL=C sort >"${STATUS_DIR}/_hosts"
  [[ -s "${STATUS_DIR}/_hosts" ]] || rm -f "${STATUS_DIR}/_hosts"
fi
for pkg_file in "${plain_files[@]:check_start}" "${plain_files[@]:0:check_start}" "${companion_files[@]}"; do
  stem=${pkg_file##*/}
  stem=${stem%.yml}
  if [[ -n "${INVALID[$stem]:-}" ]]; then
    ((checked++)) || true
    log_err "Failed to check $stem: $(status_text "${INVALID[$stem]}")"
    status_text "check_failed: ${INVALID[$stem]}" >"${STATUS_DIR}/${stem}"
  elif [[ -n "${HELD_FILES[$pkg_file]:-}" ]]; then
    ! pkg_name=$(package_name "$pkg_file") || mark_held_unchecked "$pkg_name" "${HELD_FILES[$pkg_file]}"
  elif check_time_left && rest_left "$pkg_file"; then
    run_package "$pkg_file" 1
  elif pkg_name=$(package_name "$pkg_file"); then
    if check_time_left; then
      mark_rest_unchecked "$pkg_name"
    else
      mark_unchecked "$pkg_name"
    fi
  fi
done

# Checks that failed fast run again after a pause. After a timeout or on a
# silent host they do not, so runs without network stay within their time limit
if ((${#RECHECK[@]} > 0)) && check_time_left; then
  log_info "Checking ${#RECHECK[@]} failed package(s) again in ${RECHECK_DELAY} s"
  sleep "$RECHECK_DELAY"
  for pkg_file in "${RECHECK[@]}"; do
    check_time_left || break
    # The failed check keeps its status when GitHub REST has nothing to spare
    rest_left "$pkg_file" || continue
    run_package "$pkg_file" 2
  done
fi

# The issues job keeps one issue for the packages whose next version fails its check for a missing key;
# a run that cannot tell writes no list, and the issue stays as it is
if [[ -n "$RULES_LATER" ]]; then
  epoch=$(date -u +%s)
  tail_left=$((TAIL_END - epoch))
  list_rc=124
  if ((tail_left > 0)); then
    list_rc=0
    # shellcheck disable=SC2016
    missing=$(bounded "$tail_left" bash -c 'source "$1/scripts/lib.sh" && requirements_missing "${@:2}"' _ \
      "$AURTOMATOR_DIR" "${check_files[@]}") || list_rc=$?
  fi
  case $list_rc in
    0) printf '%s' "${missing:+$missing$'\n'}" >"${STATUS_DIR}/_requirements" ;;
    124 | 137) log_warn "The run has no time left to list the packages that miss the source of their requirements" ;;
    *) log_warn "Could not read the AUR, so the run lists no packages that miss the source of their requirements" ;;
  esac
fi

# The issues step closes the issues of a name this list lacks, since a package
# without a YAML gets no check that would close them; a YAML of another name stays
for pkg_file in "${check_files[@]}"; do
  stem="${pkg_file##*/}"
  stem="${stem%.yml}"
  if (LC_ALL=C && [[ "$stem" =~ ^[a-z0-9][a-z0-9.+_-]*$ ]]); then
    printf '%s\n' "$stem"
  fi
done >"${STATUS_DIR}/_packages"

# The host of the request each failed check or update failed on, for the host issues
hosts=$(
  for pkg_name in "${!FAILED_HOSTS[@]}"; do
    file_status=""
    [[ ! -f "${STATUS_DIR}/${pkg_name}" ]] || file_status=$(<"${STATUS_DIR}/${pkg_name}") || exit 1
    if [[ "$file_status" == check_failed:* || "$file_status" == update_failed:* ]]; then
      printf '%s\t%s\n' "$pkg_name" "${FAILED_HOSTS[$pkg_name]}"
    fi
  done | LC_ALL=C sort
)
[[ -z "$hosts" ]] || printf '%s\n' "$hosts" >"${STATUS_DIR}/_hosts"

# The arches each package lacks after the run, for the issues of arches out. Files the check
# fails name no package when yq reads them, and an arch_out that is no map counts as none, as in the check.
if [[ "$MODE" == "publish" ]]; then
  : >"${STATUS_DIR}/_without"
  scan=()
  for pkg_file in "${check_files[@]}"; do
    [[ ! -f "$pkg_file" || -L "$pkg_file" ]] || scan+=("$pkg_file")
  done
  # One yq call reads every package, and each field starts with x, since read joins the tabs around an empty one
  declare -A rows_read=()
  rows=$(package_rows '[filename, .name // "", .current // "",
    (if (.arch_out | tag) == "!!map" then .arch_out | keys | join(" ") else "" end)] | map("x" + tostring) | join("\t")' "${scan[@]}")
  text_lines row_lines "$rows"
  for row in "${row_lines[@]}"; do
    IFS=$'\t' read -r pkg_file pkg_name current arches_out <<<"$row"
    pkg_file=${pkg_file#x} pkg_name=${pkg_name#x} current=${current#x} arches_out=${arches_out#x}
    rows_read[$pkg_file]=1
    stem=${pkg_file##*/}
    # YAMLs under another name give the file name alone, which keeps the arch issue of that name
    if [[ "$pkg_name" != "${stem%.yml}" ]]; then
      if (LC_ALL=C && [[ "$stem" =~ ^[a-z0-9][a-z0-9.+_-]*\.yml$ ]]); then
        printf '%s\n' "${stem%.yml}" >>"${STATUS_DIR}/_without"
      fi
      continue
    fi
    [[ -n "$arches_out" ]] || continue
    (LC_ALL=C && [[ "$pkg_name" =~ ^[a-z0-9][a-z0-9.+_-]*$ ]]) || continue
    printf '%s\t%s\t%s\n' "$pkg_name" "$current" "$arches_out" >>"${STATUS_DIR}/_without"
  done
  # YAMLs that yq cannot read give their name alone, which keeps the arch issue of that name
  for pkg_file in "${scan[@]}"; do
    stem=${pkg_file##*/}
    [[ -z "${rows_read[$pkg_file]:-}" ]] || continue
    (LC_ALL=C && [[ "$stem" =~ ^[a-z0-9][a-z0-9.+_-]*\.yml$ ]]) || continue
    printf '%s\n' "${stem%.yml}" >>"${STATUS_DIR}/_without"
  done
fi

errors=0
for status_file in "$STATUS_DIR"/*; do
  [[ -f "$status_file" ]] || continue
  file_status=$(<"$status_file")
  case "$file_status" in
    check_failed:* | update_failed:*) ((errors++)) || true ;;
  esac
done

echo ""
summary="Checked: $checked, Updated: $updated"
[[ -z "$DRY_RUN" ]] || summary+=", Dry runs: $dry_runs"
log_info "$summary, Errors: $errors"

# Hand the statuses, and the host of each failed update as hosts/<package>, to the publish run
if [[ "$MODE" == "prepare" ]]; then
  mkdir -p "${WORK_DIR}/status"
  cp "${STATUS_DIR}"/* "${WORK_DIR}/status/"
  for pkg_name in "${!FAILED_HOSTS[@]}"; do
    mkdir -p "${WORK_DIR}/hosts"
    printf '%s\n' "${FAILED_HOSTS[$pkg_name]}" >"${WORK_DIR}/hosts/${pkg_name}"
  done
fi
