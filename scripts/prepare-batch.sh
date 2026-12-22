#!/usr/bin/env bash
#
# prepare-batch.sh - Prepare the packages of PACKAGES, SLOTS at a time, each in a container of
# its own, and hand over their files into DATA/upload, as the runner user with docker and sudo

# The logs belong to the runner user, also for the commands that run as root
# shellcheck disable=SC2024
set -euo pipefail

: "${PACKAGES:?}" "${SLOTS:?}" "${IMAGE:?}" "${STATUSES:?}" "${DATA:?}" "${DEADLINE:?}" "${SCRATCH:?}"
code=$(cd "${BASH_SOURCE[0]%/*}/.." && pwd)
cgroup_root=${AURTOMATOR_CGROUP_ROOT:-/sys/fs/cgroup}
meminfo=${AURTOMATOR_MEMINFO:-/proc/meminfo}
# update-pkg.sh stops at 300 s and is killed 30 s later, and check-all.sh around it gets the rest
limit=${AURTOMATOR_PREPARE_LIMIT:-420}
# The runner, Docker and these scripts keep this memory and disk, in MiB
mem_reserve=2048 disk_reserve=8192
mem_least=1024 disk_least=2048
# The log of a package fills its own disk, and the job log gets this many bytes of it
log_max=16777216
gid=$(id -g) || exit 1
# The container prints the peaks of its own cgroup after check-all.sh, and keeps its exit code
# shellcheck disable=SC2016 # the container expands these
inner='/opt/aurtomator/scripts/check-all.sh --prepare handoff
rc=$?
echo "aurtomator-peaks $(cat /sys/fs/cgroup/memory.peak 2>/dev/null) $(cat /sys/fs/cgroup/pids.peak 2>/dev/null)"
exit "$rc"'

# Prints the error $1 as a workflow command and exits 1
die() {
  echo "::error::$1"
  exit 1
}

# Attaches file $1 to a loop device with direct I/O and prints the device, or fails when the
# kernel reads the file through the page cache
attach() {
  local dev dio
  dev=$(sudo losetup --find --show --direct-io=on "$1") || return 1
  dio=$(losetup -l -n --raw -O DIO "$dev") || dio=""
  if [[ "$dio" != 1 ]]; then
    sudo losetup -d "$dev" || true
    return 1
  fi
  echo "$dev"
}

check_host() {
  local driver dev
  [[ -f "$cgroup_root/cgroup.controllers" ]] || die "Prepare needs cgroup v2, and $cgroup_root holds no cgroup.controllers"
  driver=$(docker info -f '{{.CgroupDriver}}') || die "'docker info' failed"
  [[ "$driver" == systemd ]] || die "Prepare needs the systemd cgroup driver of Docker, and Docker runs '$driver'"
  sudo -n true || die "Prepare needs sudo without a password"
  sudo install -d -o "$EUID" -g "$gid" -m 0711 "$SCRATCH"
  truncate -s 1M "$SCRATCH/check.img"
  dev=$(attach "$SCRATCH/check.img") || die "Prepare needs loop devices with direct I/O"
  sudo losetup -d "$dev"
  rm -f "$SCRATCH/check.img"
}

# The bridges aurto<index> of the packages reach neither this host nor the addresses of the cloud.
# Drops of nftables are final in every table, so no rule of Docker accepts these packets again.
close_network() {
  printf '%s\n' 'table inet aurtomator {' \
    '  chain forward {' \
    '    type filter hook forward priority filter - 1; policy accept;' \
    '    iifname "aurto*" ip daddr { 169.254.0.0/16, 168.63.129.16 } drop' \
    '  }' \
    '  chain input {' \
    '    type filter hook input priority filter - 1; policy accept;' \
    '    iifname "aurto*" drop' \
    '  }' \
    '}' | sudo nft -f - || die "Prepare cannot close the networks of the packages to the cloud and this host"
}

# Prints the OOM kills in slice $1 so far
oom_kills() {
  awk '$1 == "oom_kill" { print $2; found = 1 } END { exit !found }' "$cgroup_root/$1/memory.events"
}

# Makes an ext4 file system of the disk share in a sparse file in directory $1, mounts it at
# $1/disk with work/ of uid 2000 and the log of the runner user; prints the loop device
make_disk() {
  local dev
  truncate -s "${disk}M" "$1/disk.img" &&
    mkfs.ext4 -q -F -m 0 -E root_owner=2000:2000 "$1/disk.img" >&2 &&
    dev=$(attach "$1/disk.img") || return 1
  if ! mkdir "$1/disk" || ! sudo mount -o nosuid,nodev "$dev" "$1/disk" >&2; then
    sudo losetup -d "$dev" >&2 || true
    return 1
  fi
  sudo chmod 0711 "$1/disk" >&2 &&
    sudo install -m 0600 -o "$EUID" -g "$gid" /dev/null "$1/disk/log" >&2 && echo "$dev"
}

# Prints the status of cause $1
cause_status() {
  case "$1" in
    memory) echo "update_failed: prepare ran out of its share of memory" ;;
    time) echo "update_failed: prepare ran past its time limit of $limit s" ;;
    disk) echo "update_failed: prepare filled its share of disk" ;;
    deadline) echo "update_failed: the prepare job had no time left for this package" ;;
  esac
}

# Prints the index of the next package to prepare, or fails when none is left
next_index() {
  local i
  {
    flock 8
    i=$(<"$tmp/next")
    ((i < ${#pkgs[@]})) || return 1
    echo $((i + 1)) >"$tmp/next"
  } 8>>"$tmp/next.lock"
  echo "$i"
}

# Prepares package number $2 in slot $1 and prints its log as one group and a line of figures.
# Failures the job cannot pin on the package leave a mark in $tmp/failed.
run_package() {
  local slot=$1 i=$2
  local pkg=${pkgs[$i]} name="aurtomator-$i" dir="$SCRATCH/p$i" slice="aurtoslot$slot.slice"
  local log="$SCRATCH/p$i/log" host="$SCRATCH/p$i/host.log" work="$SCRATCH/p$i/disk/work"
  local rc=0 ran="" cause="" broke="" start=$SECONDS t0 dev="" before=0 after=0 usage used="" avail="" figures="" key token mark line size peaks
  mkdir "$dir"
  : >"$log"
  : >"$host"
  if ((EPOCHSECONDS + limit > DEADLINE)); then
    cause=deadline
  elif ! dev=$(make_disk "$dir" 2>>"$host"); then
    broke="making its disk"
  elif ! sudo env WORK="$work" PACKAGE="$pkg" STATUSES="$STATUSES" "$code/scripts/copy-inputs.sh" >>"$host" 2>&1 ||
    ! sudo mkdir -m 0700 "$work/home" "$work/tmp" >>"$host" 2>&1 ||
    ! sudo chown builder:builder "$work/home" "$work/tmp" >>"$host" 2>&1; then
    broke="copying its inputs"
  elif ! before=$(oom_kills "$slice") ||
    ! docker network create -o "com.docker.network.bridge.name=aurto$i" "$name" >/dev/null 2>>"$host"; then
    broke="starting its container"
  else
    t0=$SECONDS
    # Docker keeps no copy of the output, which goes to the disk of the package alone
    timeout --kill-after=10 "$limit" docker run --name "$name" --log-driver none --user 2000:2000 --read-only \
      --tmpfs /tmp:rw,noexec,nosuid,nodev,size=256m --cap-drop ALL --security-opt no-new-privileges --init \
      --pids-limit 1024 --network "$name" --cgroup-parent "$slice" -e HOME=/work/home -e TMPDIR=/work/tmp \
      -e GITHUB_REPOSITORY -w /work -v "$work:/work" -v "$code:/opt/aurtomator:ro" "$IMAGE" bash -c "$inner" \
      >"$dir/disk/log" 2>&1 || rc=$?
    docker rm -f "$name" >/dev/null 2>>"$host" || broke="removing its container"
    docker network rm "$name" >/dev/null 2>>"$host" || true
    # The line of the package shows the peaks, which end the last line of an uncut log also after output without a final
    # newline. The job log marks groups and annotations with ##[ and also ends lines at a carriage return, so no ##[ stays.
    size=$(stat -c %s "$dir/disk/log")
    # shellcheck disable=SC2016 # the braces and dollars are sed
    peaks='${s/aurtomator-peaks [0-9]* [0-9]*$//; /^$/d}'
    ((size <= log_max)) || peaks=""
    head -c "$log_max" "$dir/disk/log" | sed "s/##\[/# #[/g; $peaks" >"$log"
    if ((size > log_max)); then
      echo "ℹ️  The job log shows the first $((log_max / 1048576)) MiB of the output of '$pkg'" >>"$host"
    fi
    figures=$(tail -c 4096 "$dir/disk/log" | awk 'match($0, /aurtomator-peaks [0-9]+ [0-9]+$/) { split(substr($0, RSTART), p, " ")
      f = ", at most " int(p[2] / 1048576) " MiB of memory and " p[3] " processes" } END { print f }')
    # The container prints the peaks line after check-all.sh ends, also without the files of the peaks
    ran=$(tail -c 4096 "$dir/disk/log" | awk '/aurtomator-peaks/ { r = 1 } END { print r }')
    after=$(oom_kills "$slice") || after=$before
    usage=$(df -B1K --output=used,avail "$dir/disk" | tail -n 1) || usage=""
    read -r used avail <<<"$usage" || true
    [[ "$used" =~ ^[0-9]+$ && "$avail" =~ ^[0-9]+$ ]] || used="" avail=""
    # check-all.sh records the failures it sees and exits 0, so only its own end has a cause here.
    # timeout ends with 137 when it has to kill docker after the limit.
    if ((rc == 0)); then
      :
    elif ((after > before)); then
      cause=memory
    elif ((rc == 124 || SECONDS - t0 >= limit)); then
      cause="time"
    elif [[ -n "$avail" ]] && ((avail < 1024)); then
      cause=disk
    fi
  fi
  if [[ -n "$dev" ]]; then
    # hand-over.sh needs that no process of the package runs, so only removed containers hand over
    if [[ -z "$broke" ]]; then
      mkdir "$dir/data"
      sudo env DATA="$dir/data" WORK="$work" RESULTS="$dir/results" PACKAGE="$pkg" "$code/scripts/hand-over.sh" \
        >>"$host" 2>&1 || broke="Hand over"
    fi
    if sudo umount "$dir/disk" >>"$host" 2>&1 && sudo losetup -d "$dev" >>"$host" 2>&1; then
      rm -f "$dir/disk.img"
    else
      broke="removing its disk"
    fi
  fi
  [[ -z "$used" ]] || figures+=", $((used / 1024)) MiB of disk"
  ((after == before)) || figures+=", $((after - before)) OOM kills"
  {
    flock 9
    # Hand over writes files of mode 0644, and the upload stays the runner user's
    if [[ -d "$dir/data/upload" ]] && ! cp -R "$dir/data/upload/." "$DATA/upload/" 2>>"$host"; then
      broke="Hand over"
    fi
    if [[ -n "$cause" && ! -e "$DATA/upload/status/$pkg" ]]; then
      mkdir -p "$DATA/upload/status"
      cause_status "$cause" >"$DATA/upload/status/$pkg"
    fi
    # The key of the status alone, since the package wrote the rest
    key=$(sed -n '1s/^\([a-z_]*\)\(:.*\)\{0,1\}$/\1/p' "$DATA/upload/status/$pkg" 2>/dev/null) || key=""
    if [[ -n "$broke" ]]; then
      mark="❌" line="$broke failed"
    elif [[ -n "$cause" ]]; then
      mark="⚠️" line=$(cause_status "$cause")
      line=${line#update_failed: }
    elif ((rc != 0)) && [[ -z "$ran" ]]; then
      mark="❌" line="docker run exited with $rc before check-all.sh ended"
    elif ((rc != 0)); then
      mark="❌" line="check-all.sh exited with $rc"
    elif [[ "$key" == update_failed || -z "$key" ]]; then
      mark="⚠️" line="status ${key:-missing}"
    else
      mark="✅" line="status $key"
    fi
    # The runner reads no workflow command until it reads the token, which the package never sees
    token=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
    echo "::group::$pkg"
    echo "::stop-commands::$token"
    cat "$log"
    last_char=$(tail -c 1 "$log") || last_char=""
    [[ -z "$last_char" ]] || echo
    echo "::$token::"
    cat "$host"
    echo "::endgroup::"
    echo "$mark  '$pkg': $line, $((SECONDS - start)) s$figures"
    if [[ "$mark" == "❌" ]]; then
      echo "::error::'$pkg': $line"
      : >"$tmp/failed"
    fi
  } 9>>"$tmp/print.lock"
  [[ -n "$broke" ]] || sudo rm -rf -- "$dir"
}

# Prepares packages in slot $1 until none is left
run_slot() {
  local i
  while i=$(next_index); do
    run_package "$1" "$i"
  done
}

read -ra pkgs <<<"$PACKAGES"
((${#pkgs[@]} > 0)) || die "PACKAGES names no package"
for pkg in "${pkgs[@]}"; do
  [[ "$pkg" =~ ^[a-z0-9][a-z0-9.+_-]*$ ]] || die "Not a package name: $pkg"
done
[[ "$SLOTS" =~ ^[1-9][0-9]*$ ]] || die "SLOTS is no positive number: $SLOTS"
[[ "$DEADLINE" =~ ^[0-9]+$ ]] || die "DEADLINE is no epoch second: $DEADLINE"
slots=$SLOTS
cpus=$(nproc)
((slots <= cpus)) || slots=$cpus
((slots <= ${#pkgs[@]})) || slots=${#pkgs[@]}

check_host
close_network
avail_mem=$(awk '$1 == "MemAvailable:" { print int($2 / 1024) }' "$meminfo")
free_disk=$(df -B1M --output=avail "$SCRATCH" | tail -n 1 | tr -d ' ')
mem=$(((avail_mem - mem_reserve) / slots))
disk=$(((free_disk - disk_reserve) / slots))
((mem >= mem_least)) || die "Each of $slots slots gets $mem MiB of memory, less than $mem_least MiB"
((disk >= disk_least)) || die "Each of $slots slots gets $disk MiB of disk, less than $disk_least MiB"

# Writes of a package stay under memory.high, and only the rest of its memory reaches memory.max.
# Busy slices and system.slice share the CPUs in equal parts by CPUWeight, however many processes run.
for ((slot = 1; slot <= slots; slot++)); do
  printf '[Slice]\nMemoryAccounting=yes\nMemoryHigh=%s\nMemoryMax=%s\nMemorySwapMax=0\nCPUWeight=100\n' \
    $((mem * 1048576 * 3 / 4)) $((mem * 1048576)) | sudo tee "/etc/systemd/system/aurtoslot$slot.slice" >/dev/null
done
sudo systemctl daemon-reload
for ((slot = 1; slot <= slots; slot++)); do
  sudo systemctl start "aurtoslot$slot.slice"
  oom_kills "aurtoslot$slot.slice" >/dev/null || die "The memory events of aurtoslot$slot.slice are missing"
done

tmp=$(mktemp -d)
trap 'rm -rf -- "$tmp"' EXIT
echo 0 >"$tmp/next"
mkdir "$DATA/upload"
word=packages
((${#pkgs[@]} > 1)) || word=package
echo "ℹ️  ${#pkgs[@]} $word, $slots at a time, each with $mem MiB of memory, $disk MiB of disk and $limit s"
pids=()
for ((slot = 1; slot <= slots; slot++)); do
  run_slot "$slot" &
  pids+=("$!")
done
failed=0
for pid in "${pids[@]}"; do
  wait "$pid" || failed=1
done
[[ ! -e "$tmp/failed" ]] || failed=1
exit "$failed"
