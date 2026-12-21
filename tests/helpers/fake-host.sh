#!/usr/bin/env bash
# Host commands of prepare-batch.sh, logged to $FAKE_HOST/calls.log; mounts are plain directories,
# and $FAKE_MODES/<package> holds ok, loud, fail, failed-status, no-status, bare-status, own-status, oom, oom-ok, oom-status,
# hang, slow, full, no-log, no-start, forged-peaks, own-peaks, early-peaks, cut-peaks, edge-log, glued-peaks, no-newline or forged-group

set -euo pipefail

cmd=${0##*/}
# cp runs as the runner user, and its copy of the upload stays out of the log of the host
[[ "$cmd" == cp ]] || printf '%s %s\n' "$cmd" "$*" >>"$FAKE_HOST/calls.log"

# Adds one to oom_kill in memory.events of slice $1
bump_oom() {
  local f="$AURTOMATOR_CGROUP_ROOT/$1/memory.events" n
  n=$(awk '$1 == "oom_kill" { print $2 }' "$f")
  echo "oom_kill $((n + 1))" >"$f"
}

# Runs a container as the prepare of the package whose YAML its /work holds
docker_run() {
  local work="" slice="" pkg mode dir tail
  while (($# > 0)); do
    case "$1" in
      -v)
        [[ "$2" != *:/work ]] || work=${2%:/work}
        shift
        ;;
      --cgroup-parent)
        slice=$2
        shift
        ;;
    esac
    shift
  done
  pkg=$(cd "$work/packages" && ls -- *.yml)
  pkg=${pkg%.yml}
  (cd "$work" && find . -path ./home -prune -o -path ./tmp -prune -o -type f -print | LC_ALL=C sort) >"$FAKE_HOST/inputs-$pkg"
  cat "$work/.status/_arches" >"$FAKE_HOST/arches-$pkg"
  readlink "/proc/$$/fd/1" >"$FAKE_HOST/stdout-$pkg"
  # The modes of the disk, its log, and the home and tmp of builder
  stat -c %a "${work%/work}" "${work%/work}/log" "$work/home" "$work/tmp" | paste -sd ' ' >"$FAKE_HOST/modes-$pkg"
  mode=$(cat "$FAKE_MODES/$pkg" 2>/dev/null || echo ok)
  case "$mode" in
    oom-ok) bump_oom "$slice" ;;
    oom | oom-status)
      bump_oom "$slice"
      if [[ "$mode" == oom-status ]]; then
        mkdir -p "$work/handoff/status"
        echo "update_failed: written by check-all.sh" >"$work/handoff/status/$pkg"
      fi
      exit 137
      ;;
    hang) exit 124 ;;
    # docker fails on an error of its own before the container runs
    no-start)
      echo 'docker: invalid argument "x" for "--pids-limit" flag' >&2
      exit 125
      ;;
    # timeout ends with 137 when it kills docker after the limit
    slow)
      sleep 1.1
      exit 137
      ;;
    no-log)
      rm -f -- "$(<"$FAKE_HOST/stdout-$pkg")"
      exit 0
      ;;
    full)
      : >"$work/.full"
      exit 1
      ;;
  esac
  if [[ "$mode" == loud ]]; then
    head -c 17825792 /dev/zero | tr '\0' a
    echo
  fi
  # The first 16 MiB of the output end in a peaks line of the package
  if [[ "$mode" == cut-peaks ]]; then
    head -c 16777195 /dev/zero | tr '\0' a
    printf '\naurtomator-peaks 5 5\nmore of %s\n' "$pkg"
  fi
  # The output fills 16 MiB to the byte with the lines below and the peaks line of the container
  if [[ "$mode" == edge-log ]]; then
    tail=$(printf '::error::line of %s\nsecond line of %s\naurtomator-peaks 3145728 7' "$pkg" "$pkg")
    head -c $((16777216 - 2 - ${#tail})) /dev/zero | tr '\0' a
    echo
  fi
  dir="$work/handoff/prepared/$pkg"
  mkdir -p "$dir" "$work/handoff/status"
  echo "pkgname=$pkg" >"$dir/PKGBUILD"
  echo "pkgbase = $pkg" >"$dir/.SRCINFO"
  echo 0123abcd >"$dir/base"
  echo "::error::line of $pkg"
  sleep 0.1
  case "$mode" in
    own-peaks) printf 'second line of %s\naurtomator-peaks 1 2\n' "$pkg" ;;
    no-newline) printf 'second line of %s' "$pkg" ;;
    glued-peaks) printf 'aurtomator-peaks 1 2\nx aurtomator-peaks 5 5' ;;
    early-peaks)
      echo "aurtomator-peaks 1048576000 99"
      head -c 5000 /dev/zero | tr '\0' a
      ;;
    forged-group) printf 'second line of %s\n##[endgroup]\n \t##[group]other\nx\r##[error]y\r##[group]z\n' "$pkg" ;;
    *) echo "second line of $pkg" ;;
  esac
  # The peaks line of the container follows the output of the package
  echo "aurtomator-peaks 3145728 7"
  if [[ "$mode" == forged-peaks ]]; then
    echo "aurtomator-peaks 1x 9"
    echo "aurtomator-peaks 1 ::warning::forged"
  fi
  case "$mode" in
    fail | failed-status)
      echo "update_failed: broken" >"$work/handoff/status/$pkg"
      [[ "$mode" == failed-status ]] || exit 1
      exit 0
      ;;
    no-status) exit 0 ;;
    bare-status)
      echo up_to_date >"$work/handoff/status/$pkg"
      exit 0
      ;;
    # The status that package code writes itself, from $FAKE_MODES/<package>.status
    own-status)
      cat "$FAKE_MODES/$pkg.status" >"$work/handoff/status/$pkg"
      exit 0
      ;;
  esac
  echo "new_version: 2.0" >"$work/handoff/status/$pkg"
}

case "$cmd" in
  sudo)
    [[ "$1" != -n ]] || exit "${FAKE_SUDO_RC:-0}"
    if [[ "$1 ${2:-}" == "-u builder" ]]; then
      shift 2
    elif [[ "$1" == tee && "${2:-}" == /etc/systemd/system/* ]]; then
      exec tee "$FAKE_HOST/units/${2##*/}"
    fi
    [[ -z "${FAKE_HANDOVER_RC:-}" || "$*" != *hand-over.sh ]] || exit "$FAKE_HANDOVER_RC"
    exec "$@"
    ;;
  docker)
    case "$1" in
      info)
        echo "${FAKE_DRIVER:-systemd}"
        exit "${FAKE_INFO_RC:-0}"
        ;;
      run)
        shift
        printf '%s\n' "$@" >"$FAKE_HOST/run-$(printf '%s\n' "$@" | awk 'prev == "--name" { print } { prev = $0 }').args"
        docker_run "$@"
        ;;
      # Docker cannot remove the container that FAKE_STUCK names, and prints the name of what it removes
      rm)
        [[ "${*: -1}" != "${FAKE_STUCK:-}" ]] || exit 1
        echo "${*: -1}"
        ;;
      network)
        if [[ "$2" == create ]]; then
          echo 835ec90c8c139834e7be0a56999683a3ac7affb64cb766e001ef063a9406d320
        else
          echo "${*: -1}"
        fi
        ;;
    esac
    ;;
  # systemd reads a unit file at its first start, and again only after daemon-reload; the slice
  # gets the MemoryMax of the unit it read
  systemctl)
    if [[ "$1" == daemon-reload ]]; then
      mkdir -p "$FAKE_HOST/loaded"
      for unit in "$FAKE_HOST"/units/*; do
        cat "$unit" >"$FAKE_HOST/loaded/${unit##*/}"
      done
    elif [[ "$1" == start && -z "${FAKE_NO_SLICE:-}" ]]; then
      mkdir -p "$FAKE_HOST/loaded" "$AURTOMATOR_CGROUP_ROOT/$2"
      [[ -e "$FAKE_HOST/loaded/$2" ]] || cat "$FAKE_HOST/units/$2" >"$FAKE_HOST/loaded/$2"
      echo "oom_kill 0" >"$AURTOMATOR_CGROUP_ROOT/$2/memory.events"
      sed -n 's/^MemoryMax=//p' "$FAKE_HOST/loaded/$2" >"$AURTOMATOR_CGROUP_ROOT/$2/memory.max"
    fi
    ;;
  umount)
    if [[ -n "${FAKE_UMOUNT_RC:-}" ]]; then
      echo "umount: target is busy" >&2
      exit "$FAKE_UMOUNT_RC"
    fi
    ;;
  # Runs the command with no limit, which the tests leave to the run of the script
  timeout)
    while [[ "$1" == -* ]]; do
      shift
    done
    shift
    exec "$@"
    ;;
  cp | flock)
    [[ "$cmd" != cp || -z "${FAKE_CP_RC:-}" ]] || exit "$FAKE_CP_RC"
    PATH=${PATH#"$FAKE_HOST/bin:"}
    exec "$cmd" "$@"
    ;;
  losetup)
    if [[ "$1" == --find ]]; then
      echo "$(stat -c %s -- "$4") $4" >>"$FAKE_HOST/attached.log"
      echo "/dev/loop$$"
    elif [[ "$1" == -l ]]; then
      echo "${FAKE_DIO:-1}"
    fi
    ;;
  df)
    path=${*: -1}
    if [[ "$path" == */disk ]]; then
      echo "Used Avail"
      if [[ -n "${FAKE_DF:-}" ]]; then
        echo "$FAKE_DF"
      elif [[ -e "$path/work/.full" ]]; then
        echo "2048 0"
      else
        echo "2048 1048576"
      fi
    else
      echo "Avail"
      echo "${FAKE_FREE_MB:-24576}"
    fi
    ;;
  nproc) echo "${FAKE_NPROC:-4}" ;;
  # Keeps the ruleset of nft -f - in $FAKE_HOST/nft.rules
  nft)
    cat >"$FAKE_HOST/nft.rules"
    exit "${FAKE_NFT_RC:-0}"
    ;;
esac
