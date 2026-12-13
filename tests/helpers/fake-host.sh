#!/usr/bin/env bash
# Host commands of prepare-batch.sh, logged to $FAKE_HOST/calls.log; mounts are plain directories,
# and $FAKE_MODES/<package> holds ok, loud, fail, oom, oom-status, hang, full, forged-peaks, own-peaks,
# no-newline or forged-group

set -euo pipefail

cmd=${0##*/}
printf '%s %s\n' "$cmd" "$*" >>"$FAKE_HOST/calls.log"

# Adds one to oom_kill in memory.events of slice $1
bump_oom() {
  local f="$AURTOMATOR_CGROUP_ROOT/$1/memory.events" n
  n=$(awk '$1 == "oom_kill" { print $2 }' "$f")
  echo "oom_kill $((n + 1))" >"$f"
}

# Runs a container as the prepare of the package whose YAML its /work holds
docker_run() {
  local work="" slice="" pkg mode dir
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
  mode=$(cat "$FAKE_MODES/$pkg" 2>/dev/null || echo ok)
  case "$mode" in
    oom | oom-status)
      bump_oom "$slice"
      if [[ "$mode" == oom-status ]]; then
        mkdir -p "$work/handoff/status"
        echo "update_failed: written by check-all.sh" >"$work/handoff/status/$pkg"
      fi
      exit 137
      ;;
    hang) exit 124 ;;
    full)
      : >"$work/.full"
      exit 1
      ;;
  esac
  if [[ "$mode" == loud ]]; then
    head -c 17825792 /dev/zero | tr '\0' a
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
    forged-group) printf 'second line of %s\n##[endgroup]\n \t##[group]other\nx\r##[error]y\n' "$pkg" ;;
    *) echo "second line of $pkg" ;;
  esac
  # The peaks line of the container follows the output of the package
  echo "aurtomator-peaks 3145728 7"
  if [[ "$mode" == forged-peaks ]]; then
    echo "aurtomator-peaks 1x 9"
    echo "aurtomator-peaks 1 ::warning::forged"
  fi
  case "$mode" in
    fail)
      echo "update_failed: broken" >"$work/handoff/status/$pkg"
      exit 1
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
    exec "$@"
    ;;
  docker)
    case "$1" in
      info) echo "${FAKE_DRIVER:-systemd}" ;;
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
  systemctl)
    if [[ "$1" == start && -z "${FAKE_NO_SLICE:-}" ]]; then
      mkdir -p "$AURTOMATOR_CGROUP_ROOT/$2"
      echo "oom_kill 0" >"$AURTOMATOR_CGROUP_ROOT/$2/memory.events"
    fi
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
esac
