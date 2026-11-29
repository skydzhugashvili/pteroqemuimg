#!/bin/bash
# =============================================================================
#  Proxmox VE on Pterodactyl - QEMU/KVM runner
#  Order of operations (so you can watch the VM from the very first frame):
#    1. guacd + web VNC client come up
#    2. QEMU starts PAUSED (-S) with its VNC server listening
#    3. optional raw-VNC relay comes up
#    4. wait BOOT_DELAY seconds (or until a VNC viewer connects)
#    5. CPU is released -> UEFI firmware -> ISO / disk boot
# =============================================================================
set -uo pipefail

APP="${PVE_VM_APP:-/opt/pve-vm}"
DATA=/home/container
VMDIR="$DATA/vm"
ISODIR="$DATA/iso"
RUN=/tmp/pve-vm
QMP_SOCK="$RUN/qmp.sock"

log()  { echo "[pve-vm] $*"; }
warn() { echo "[pve-vm] WARNING: $*"; }
die()  { echo "[pve-vm] ERROR: $*"; cleanup_children; exit 1; }

PIDS=()
cleanup_children() {
  for p in "${PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done
  pkill -f "$APP/webvnc/server.js" 2>/dev/null
  pkill -x guacd 2>/dev/null
  [ -n "${RAW_VNC_PORT:-}" ] && pkill -f "TCP-LISTEN:${RAW_VNC_PORT}," 2>/dev/null
  return 0
}

cd "$DATA" || exit 1
mkdir -p "$VMDIR" "$ISODIR" "$RUN"

# -----------------------------------------------------------------------------
# Variables (from the egg) with defaults
# -----------------------------------------------------------------------------
SERVER_PORT="${SERVER_PORT:-}"
SERVER_MEMORY="${SERVER_MEMORY:-0}"
DISK_SIZE_GB="${DISK_SIZE_GB:-64}"
WEB_VNC_PORT="${WEB_VNC_PORT:-}"
WEB_VNC_USER="${WEB_VNC_USER:-admin}"
WEB_VNC_PASSWORD="${WEB_VNC_PASSWORD:-}"
RAW_VNC_PORT="${RAW_VNC_PORT:-}"
VNC_PASSWORD="${VNC_PASSWORD:-}"
PVE_GUEST_PORT="${PVE_GUEST_PORT:-8006}"
EXTRA_PORT_FORWARDS="${EXTRA_PORT_FORWARDS:-}"
ISO_URL="${ISO_URL:-}"
ISO_SHA256="${ISO_SHA256:-}"
ISO_FILE="${ISO_FILE:-}"
ATTACH_ISO="${ATTACH_ISO:-auto}"
SECURE_BOOT="${SECURE_BOOT:-false}"
BOOT_DELAY="${BOOT_DELAY:-5}"
WAIT_FOR_VNC_CLIENT="${WAIT_FOR_VNC_CLIENT:-false}"
RAM_OVERHEAD_MB="${RAM_OVERHEAD_MB:-384}"
CPU_CORES_OVERRIDE="${CPU_CORES_OVERRIDE:-}"
DISK_CACHE="${DISK_CACHE:-writeback}"
ALLOW_NO_KVM="${ALLOW_NO_KVM:-false}"
SHUTDOWN_TIMEOUT="${SHUTDOWN_TIMEOUT:-120}"
VM_NAME="${VM_NAME:-proxmox-ve}"

is_int()  { [[ "$1" =~ ^[0-9]+$ ]]; }
is_port() { is_int "$1" && [ "$1" -ge 1 ] && [ "$1" -le 65535 ]; }
is_true() { [[ "${1,,}" =~ ^(1|true|yes|on)$ ]]; }

# -----------------------------------------------------------------------------
# Validation (everything here ends up in QEMU arguments, so be strict)
# -----------------------------------------------------------------------------
is_port "$SERVER_PORT"    || die "SERVER_PORT (primary allocation) is missing/invalid."
is_port "$WEB_VNC_PORT"   || die "WEB_VNC_PORT must be a port number. Add a second allocation to this server and put its port here."
is_port "$PVE_GUEST_PORT" || die "PVE_GUEST_PORT is invalid."
[ "$WEB_VNC_PORT" != "$SERVER_PORT" ] || die "WEB_VNC_PORT ($WEB_VNC_PORT) can't be the primary port - the primary port is used for the Proxmox web UI. Add another allocation."
is_int "$DISK_SIZE_GB" && [ "$DISK_SIZE_GB" -ge 8 ] || die "DISK_SIZE_GB must be a whole number of GB (minimum 8). Example: 1024 = 1 TB disk."
[ "${#WEB_VNC_PASSWORD}" -ge 8 ] || die "WEB_VNC_PASSWORD must be at least 8 characters."
[[ "$WEB_VNC_USER" =~ ^[A-Za-z0-9._-]{1,32}$ ]] || die "WEB_VNC_USER may only contain letters, numbers, . _ -"
is_int "$BOOT_DELAY"       || die "BOOT_DELAY must be a number of seconds."
is_int "$RAM_OVERHEAD_MB"  || die "RAM_OVERHEAD_MB must be a number."
is_int "$SHUTDOWN_TIMEOUT" || die "SHUTDOWN_TIMEOUT must be a number."
[[ "$DISK_CACHE" =~ ^(none|writeback|writethrough|directsync|unsafe)$ ]] || die "DISK_CACHE must be none|writeback|writethrough|directsync|unsafe"
[[ "$VM_NAME" =~ ^[A-Za-z0-9._-]{1,48}$ ]] || VM_NAME="proxmox-ve"
if [ -n "$RAW_VNC_PORT" ]; then
  is_port "$RAW_VNC_PORT" || die "RAW_VNC_PORT is invalid (leave empty to disable)."
  [ "$RAW_VNC_PORT" != "$SERVER_PORT" ] && [ "$RAW_VNC_PORT" != "$WEB_VNC_PORT" ] || die "RAW_VNC_PORT must be a different allocation from the primary and web VNC ports."
fi

# -----------------------------------------------------------------------------
# CPU: Pterodactyl CPU limit (100% = 1 core) -> vCPUs
# -----------------------------------------------------------------------------
detect_cpu_limit() {
  local q p
  if [ -r /sys/fs/cgroup/cpu.max ]; then                       # cgroup v2
    read -r q p < /sys/fs/cgroup/cpu.max
    [ "$q" != "max" ] && { echo $(( q / p )); return; }
  elif [ -r /sys/fs/cgroup/cpu/cpu.cfs_quota_us ]; then        # cgroup v1
    q=$(cat /sys/fs/cgroup/cpu/cpu.cfs_quota_us)
    p=$(cat /sys/fs/cgroup/cpu/cpu.cfs_period_us)
    [ "$q" -gt 0 ] 2>/dev/null && { echo $(( q / p )); return; }
  fi
  echo 0   # unlimited
}
HOST_CPUS=$(nproc)
if [ -n "$CPU_CORES_OVERRIDE" ]; then
  is_int "$CPU_CORES_OVERRIDE" && [ "$CPU_CORES_OVERRIDE" -ge 1 ] || die "CPU_CORES_OVERRIDE must be a number."
  VCPUS="$CPU_CORES_OVERRIDE"; CPU_SRC="override"
else
  VCPUS=$(detect_cpu_limit); CPU_SRC="pterodactyl limit"
  if [ "$VCPUS" -eq 0 ]; then VCPUS=$HOST_CPUS; CPU_SRC="no limit set -> all usable host threads"; fi
fi
[ "$VCPUS" -lt 1 ] && { warn "CPU limit is below 100% - using 1 vCPU (give at least 100% per core)."; VCPUS=1; }
if [ "$VCPUS" -gt "$HOST_CPUS" ]; then
  warn "CPU limit asks for $VCPUS cores but only $HOST_CPUS threads are usable - clamping to $HOST_CPUS."
  VCPUS=$HOST_CPUS
fi

# -----------------------------------------------------------------------------
# RAM: Pterodactyl memory limit - overhead -> guest RAM
# -----------------------------------------------------------------------------
if ! is_int "$SERVER_MEMORY" || [ "$SERVER_MEMORY" -eq 0 ]; then
  HOST_MB=$(( $(awk '/MemTotal/ {print $2}' /proc/meminfo) / 1024 ))
  warn "No memory limit set on this server - using host RAM minus 2048 MB."
  SERVER_MEMORY=$(( HOST_MB - 2048 ))
fi
GUEST_MB=$(( SERVER_MEMORY - RAM_OVERHEAD_MB ))
[ "$GUEST_MB" -ge 1024 ] || die "Not enough RAM: limit ${SERVER_MEMORY} MB - overhead ${RAM_OVERHEAD_MB} MB = ${GUEST_MB} MB. Proxmox needs at least 2048 MB (4096+ recommended)."
[ "$GUEST_MB" -lt 2048 ] && warn "Guest RAM is ${GUEST_MB} MB - Proxmox VE recommends 2 GB minimum."

# -----------------------------------------------------------------------------
# KVM
# -----------------------------------------------------------------------------
ACCEL=(-accel kvm); CPU_MODEL=(-cpu host); KVM_OK=false
if [ -e /dev/kvm ] && { exec 3<>/dev/kvm; } 2>/dev/null; then
  exec 3>&-; KVM_OK=true
fi
if ! $KVM_OK; then
  if [ ! -e /dev/kvm ]; then reason="/dev/kvm is not inside the container (add the /dev/kvm Mount to this server and use KVM-capable Wings)"
  else reason="/dev/kvm exists but can't be opened (host permissions: chmod 666 /dev/kvm / udev rule, or Wings device cgroup)"; fi
  if is_true "$ALLOW_NO_KVM"; then
    warn "$reason"; warn "Falling back to software emulation (TCG). This is VERY slow and Proxmox can't run VMs inside it."
    ACCEL=(-accel tcg,thread=multi,tb-size=512); CPU_MODEL=(-cpu max)
  else
    die "$reason. (Set ALLOW_NO_KVM=true to boot anyway with slow emulation.)"
  fi
fi
NESTED="unknown"
for f in /sys/module/kvm_intel/parameters/nested /sys/module/kvm_amd/parameters/nested; do
  [ -r "$f" ] && NESTED=$(cat "$f")
done
case "$NESTED" in Y|y|1) NESTED="enabled";; N|n|0) NESTED="DISABLED";; esac

# -----------------------------------------------------------------------------
# UEFI firmware (persistent NVRAM per VM)
# -----------------------------------------------------------------------------
if is_true "$SECURE_BOOT"; then
  OVMF_CODE=/usr/share/OVMF/OVMF_CODE_4M.secboot.fd
  OVMF_VARS_TPL=/usr/share/OVMF/OVMF_VARS_4M.ms.fd
  OVMF_VARS="$VMDIR/OVMF_VARS.secboot.fd"
  MACHINE="q35,smm=on"
  SB_ARGS=(-global driver=cfi.pflash01,property=secure,value=on)
else
  OVMF_CODE=/usr/share/OVMF/OVMF_CODE_4M.fd
  OVMF_VARS_TPL=/usr/share/OVMF/OVMF_VARS_4M.fd
  OVMF_VARS="$VMDIR/OVMF_VARS.fd"
  MACHINE="q35"
  SB_ARGS=()
fi
[ -f "$OVMF_VARS" ] || cp "$OVMF_VARS_TPL" "$OVMF_VARS"

# -----------------------------------------------------------------------------
# Disk (qcow2 so it only uses the space actually written)
# -----------------------------------------------------------------------------
DISK="$VMDIR/disk.qcow2"
WANT_BYTES=$(( DISK_SIZE_GB * 1024 * 1024 * 1024 ))
if [ ! -f "$DISK" ]; then
  log "Creating ${DISK_SIZE_GB} GB disk (thin qcow2)..."
  qemu-img create -q -f qcow2 -o lazy_refcounts=on,cluster_size=65536 "$DISK" "${DISK_SIZE_GB}G" || die "Could not create disk."
else
  CUR_BYTES=$(qemu-img info --force-share --output=json "$DISK" | jq -r '."virtual-size"')
  if is_int "$CUR_BYTES"; then
    if [ "$WANT_BYTES" -gt "$CUR_BYTES" ]; then
      log "Growing disk from $(( CUR_BYTES / 1073741824 )) GB to ${DISK_SIZE_GB} GB..."
      qemu-img resize -q "$DISK" "${DISK_SIZE_GB}G" || die "Disk resize failed."
      log "Disk grown. Inside Proxmox, extend the partition/LVM to use it (see docs)."
    elif [ "$WANT_BYTES" -lt "$CUR_BYTES" ]; then
      warn "DISK_SIZE_GB ($DISK_SIZE_GB) is smaller than the existing disk ($(( CUR_BYTES / 1073741824 )) GB). Shrinking would destroy data - keeping the current size."
    fi
  fi
fi
ACTUAL_BYTES=$(qemu-img info --force-share --output=json "$DISK" | jq -r '."virtual-size"')
is_int "$ACTUAL_BYTES" || ACTUAL_BYTES=$WANT_BYTES
DISK_ACTUAL_GB=$(( ACTUAL_BYTES / 1073741824 ))
FREE_KB=$(df -Pk "$VMDIR" | awk 'NR==2 {print $4}')
USED_KB=$(( $(stat -c %s "$DISK") / 1024 ))
if [ $(( FREE_KB + USED_KB )) -lt $(( ACTUAL_BYTES / 1024 )) ]; then
  warn "The node's filesystem has less free space than the ${DISK_ACTUAL_GB} GB disk could grow to."
fi

# -----------------------------------------------------------------------------
# ISO (upload to iso/ via SFTP, or auto-download ISO_URL once)
# -----------------------------------------------------------------------------
ISO=""
if [ "${ATTACH_ISO,,}" != "false" ]; then
  if [ -n "$ISO_FILE" ]; then
    f="$ISODIR/$(basename -- "$ISO_FILE")"
    [ -f "$f" ] && ISO="$f" || warn "ISO_FILE '$ISO_FILE' not found in iso/."
  fi
  if [ -z "$ISO" ]; then
    ISO=$(find "$ISODIR" -maxdepth 1 -type f -iname '*.iso' | sort | head -n1)
  fi
  if [ -z "$ISO" ] && [ -n "$ISO_URL" ] && [ ! -f "$VMDIR/.iso_downloaded" ]; then
    name=$(basename -- "${ISO_URL%%\?*}"); [[ "$name" =~ \.iso$ ]] || name="installer.iso"
    log "Downloading ISO: $ISO_URL"
    if curl -fL --retry 3 -C - --progress-bar -o "$ISODIR/$name.part" "$ISO_URL"; then
      if [ -n "$ISO_SHA256" ]; then
        log "Verifying SHA256..."
        echo "${ISO_SHA256,,}  $ISODIR/$name.part" | sha256sum -c --status || { rm -f "$ISODIR/$name.part"; die "ISO checksum mismatch - deleted the download."; }
      fi
      mv "$ISODIR/$name.part" "$ISODIR/$name"; touch "$VMDIR/.iso_downloaded"; ISO="$ISODIR/$name"
    else
      warn "ISO download failed (partial file kept, it resumes next start)."
    fi
  fi
fi

# -----------------------------------------------------------------------------
# Networking: user-mode NAT + port forwards
#   primary allocation (SERVER_PORT) -> guest PVE_GUEST_PORT (8006)
# -----------------------------------------------------------------------------
HOSTFWD="hostfwd=tcp::${SERVER_PORT}-:${PVE_GUEST_PORT}"
FWD_DESC="  tcp ${SERVER_PORT} -> guest ${PVE_GUEST_PORT}  (Proxmox web UI: https://<node-ip>:${SERVER_PORT})"
USED_PORTS=" $SERVER_PORT $WEB_VNC_PORT ${RAW_VNC_PORT} "
if [ -n "$EXTRA_PORT_FORWARDS" ]; then
  IFS=',' read -ra items <<< "${EXTRA_PORT_FORWARDS// /}"
  for it in "${items[@]}"; do
    [ -z "$it" ] && continue
    [[ "$it" =~ ^([0-9]{1,5}):([0-9]{1,5})(/(tcp|udp))?$ ]] || die "Bad EXTRA_PORT_FORWARDS entry '$it' (format: hostport:guestport[/udp], comma separated)"
    hp=${BASH_REMATCH[1]}; gp=${BASH_REMATCH[2]}; pr=${BASH_REMATCH[4]:-tcp}
    is_port "$hp" && is_port "$gp" || die "Bad port in '$it'"
    [[ "$USED_PORTS" == *" $hp "* ]] && [ "$pr" = tcp ] && die "Port $hp in EXTRA_PORT_FORWARDS is already used by the Proxmox UI or VNC."
    HOSTFWD+=",hostfwd=${pr}::${hp}-:${gp}"
    FWD_DESC+=$'\n'"  ${pr} ${hp} -> guest ${gp}"
  done
fi
[ -f "$VMDIR/mac" ] || printf '52:54:00:%02x:%02x:%02x\n' $((RANDOM%256)) $((RANDOM%256)) $((RANDOM%256)) > "$VMDIR/mac"
MAC=$(head -n1 "$VMDIR/mac")
[[ "$MAC" =~ ^([0-9a-f]{2}:){5}[0-9a-f]{2}$ ]] || MAC="52:54:00:12:34:56"

# Internal VNC display (loopback only), pick one that doesn't clash with allocations
VNC_DISPLAY=77
while [[ "$USED_PORTS" == *" $((5900+VNC_DISPLAY)) "* ]]; do VNC_DISPLAY=$((VNC_DISPLAY+1)); done
VNC_INTERNAL_PORT=$((5900 + VNC_DISPLAY))
# QEMU VNC auth is DES, 8 chars max. Random per boot unless the user set one for the raw VNC port.
if [ -n "$VNC_PASSWORD" ]; then VNC_PASS="${VNC_PASSWORD:0:8}"; else VNC_PASS=$(head -c 64 /dev/urandom | tr -dc 'A-Za-z0-9' | head -c 8); fi

# -----------------------------------------------------------------------------
# Summary
# -----------------------------------------------------------------------------
log "=========================================================="
log " Proxmox VE VM"
log "  vCPUs     : $VCPUS ($CPU_SRC)"
log "  RAM       : ${GUEST_MB} MB (limit ${SERVER_MEMORY} MB - ${RAM_OVERHEAD_MB} MB overhead)"
log "  Disk      : ${DISK_ACTUAL_GB} GB  (vm/disk.qcow2, cache=$DISK_CACHE)"
log "  Firmware  : UEFI (OVMF)$(is_true "$SECURE_BOOT" && echo ', Secure Boot ON')"
log "  Accel     : $($KVM_OK && echo KVM || echo 'TCG (no KVM!)')   nested virt on host: $NESTED"
log "  ISO       : ${ISO:-none attached}"
log "  Web VNC   : http://<node-ip>:${WEB_VNC_PORT}  (user: ${WEB_VNC_USER})"
[ -n "$RAW_VNC_PORT" ] && log "  Raw VNC   : <node-ip>:${RAW_VNC_PORT}  (VNC password: ${VNC_PASSWORD:+set}${VNC_PASSWORD:-random, see web client})"
log "  Forwards  :"; echo "$FWD_DESC"
log "=========================================================="
[ "$NESTED" = "DISABLED" ] && warn "Nested virtualization is OFF on the host - VMs inside Proxmox will not get KVM. See docs."

# -----------------------------------------------------------------------------
# 1) guacd + web VNC client (first, so it's ready before the VM)
# -----------------------------------------------------------------------------
guacd -b 127.0.0.1 -l 4822 -f -L warning > >(sed -u 's/^/[guacd] /') 2>&1 &
PIDS+=($!)
export WEB_VNC_PORT WEB_VNC_USER WEB_VNC_PASSWORD VNC_INTERNAL_PORT VNC_PASS VM_NAME QMP_SOCK
node "$APP/webvnc/server.js" > >(sed -u 's/^/[web-vnc] /') 2>&1 &
PIDS+=($!)
for _ in $(seq 1 50); do
  (exec 3<>/dev/tcp/127.0.0.1/4822) 2>/dev/null && (exec 3<>/dev/tcp/127.0.0.1/"$WEB_VNC_PORT") 2>/dev/null && break
  sleep 0.2
done
(exec 3<>/dev/tcp/127.0.0.1/"$WEB_VNC_PORT") 2>/dev/null || die "Web VNC client failed to start on port $WEB_VNC_PORT (see [web-vnc] lines above)."

# -----------------------------------------------------------------------------
# 2) QEMU, started paused
# -----------------------------------------------------------------------------
QEMU_ARGS=(
  -name "$VM_NAME",process=qemu-pve
  -machine "$MACHINE" "${ACCEL[@]}" "${CPU_MODEL[@]}" "${SB_ARGS[@]}"
  -smp "$VCPUS",sockets=1,cores="$VCPUS",threads=1
  -m "$GUEST_MB"
  -nodefaults -no-user-config
  -S
  -drive if=pflash,format=raw,unit=0,readonly=on,file="$OVMF_CODE"
  -drive if=pflash,format=raw,unit=1,file="$OVMF_VARS"
  -device virtio-scsi-pci,id=scsi0
  -drive file="$DISK",if=none,id=hd0,format=qcow2,cache="$DISK_CACHE",aio=threads,discard=unmap,detect-zeroes=unmap
  -device scsi-hd,drive=hd0,bus=scsi0.0,bootindex=1,rotation_rate=1
  -netdev user,id=net0,"$HOSTFWD"
  -device virtio-net-pci,netdev=net0,mac="$MAC"
  -device VGA,vgamem_mb=64
  -device qemu-xhci,id=xhci -device usb-tablet,bus=xhci.0 -device usb-kbd,bus=xhci.0
  -device virtio-rng-pci
  -rtc base=utc
  -vnc 127.0.0.1:"$VNC_DISPLAY",password=on
  -qmp unix:"$QMP_SOCK",server=on,wait=off
  -display none
)
if [ -n "$ISO" ]; then
  QEMU_ARGS+=(-drive file="$ISO",if=none,id=cd0,media=cdrom,readonly=on -device scsi-cd,drive=cd0,bus=scsi0.0,bootindex=2)
else
  QEMU_ARGS+=(-drive if=none,id=cd0,media=cdrom,readonly=on -device scsi-cd,drive=cd0,bus=scsi0.0,bootindex=2)
fi

rm -f "$QMP_SOCK"
qemu-system-x86_64 "${QEMU_ARGS[@]}" &
QPID=$!

qmp() {   # qmp '{"execute":"..."}'  -> prints the reply
  printf '{"execute":"qmp_capabilities"}\n%s\n' "$1" | socat -t2 - UNIX-CONNECT:"$QMP_SOCK" 2>/dev/null | sed -n '3p'
}
for _ in $(seq 1 100); do [ -S "$QMP_SOCK" ] && break; kill -0 $QPID 2>/dev/null || break; sleep 0.1; done
kill -0 $QPID 2>/dev/null || die "QEMU failed to start (see messages above)."
qmp "{\"execute\":\"set_password\",\"arguments\":{\"protocol\":\"vnc\",\"password\":\"$VNC_PASS\"}}" >/dev/null
log "VNC is up, VM is paused at power-on."

# 3) raw VNC relay (optional)
if [ -n "$RAW_VNC_PORT" ]; then
  socat TCP-LISTEN:"$RAW_VNC_PORT",fork,reuseaddr TCP:127.0.0.1:"$VNC_INTERNAL_PORT" &
  PIDS+=($!)
fi

# 4) wait so you can watch the boot
if is_true "$WAIT_FOR_VNC_CLIENT"; then
  log "Waiting for a VNC viewer to connect before powering on (open http://<node-ip>:${WEB_VNC_PORT}). Type 'boot' to skip."
  while kill -0 $QPID 2>/dev/null; do
    qmp '{"execute":"query-vnc"}' | grep -q '"clients": *\[ *{' && break
    if read -r -t 1 line; then
      [ "${line,,}" = "boot" ] && break
    elif [ $? -le 128 ]; then
      sleep 1   # stdin closed
    fi
  done
elif [ "$BOOT_DELAY" -gt 0 ]; then
  log "Powering on in ${BOOT_DELAY}s - open the web VNC now to watch the boot."
  sleep "$BOOT_DELAY"
fi

# 5) power on
qmp '{"execute":"cont"}' >/dev/null
log "VM is running."

# -----------------------------------------------------------------------------
# Console commands + graceful stop
# -----------------------------------------------------------------------------
graceful_stop() {
  log "Sending ACPI shutdown to the VM (timeout ${SHUTDOWN_TIMEOUT}s)..."
  qmp '{"execute":"system_powerdown"}' >/dev/null
  for _ in $(seq 1 "$SHUTDOWN_TIMEOUT"); do kill -0 $QPID 2>/dev/null || return; sleep 1; done
  warn "VM didn't shut down in time - forcing power off."
  qmp '{"execute":"quit"}' >/dev/null; sleep 2; kill -9 $QPID 2>/dev/null
}
trap 'graceful_stop' TERM INT

help() {
  log "Console commands: shutdown | poweroff | reset | pause | resume | status | eject | insert <file.iso> | vncpass | help"
}
help
while kill -0 $QPID 2>/dev/null; do
  if read -r -t 1 cmd arg; then
    case "${cmd,,}" in
      shutdown|stop)  graceful_stop ;;
      poweroff|kill)  log "Hard power off."; qmp '{"execute":"quit"}' >/dev/null ;;
      reset|reboot)   log "Hard reset."; qmp '{"execute":"system_reset"}' >/dev/null ;;
      pause)          qmp '{"execute":"stop"}' >/dev/null; log "Paused." ;;
      resume|boot)    qmp '{"execute":"cont"}' >/dev/null; log "Running." ;;
      status)         log "$(qmp '{"execute":"query-status"}')" ;;
      eject)          qmp '{"execute":"eject","arguments":{"id":"cd0","force":true}}' >/dev/null; log "ISO ejected (set ATTACH_ISO=false to keep it out after restarts)." ;;
      insert)         f="$ISODIR/$(basename -- "${arg:-}")"
                      if [ -n "${arg:-}" ] && [ -f "$f" ]; then
                        qmp "$(jq -cn --arg f "$f" '{execute:"blockdev-change-medium",arguments:{id:"cd0",filename:$f,format:"raw","read-only-mode":"read-only"}}')" >/dev/null
                        log "Inserted $f"
                      else warn "Usage: insert <file in iso/>"; fi ;;
      vncpass)        log "Internal VNC password this boot: $VNC_PASS" ;;
      help|"")        help ;;
      *)              warn "Unknown command '$cmd'"; help ;;
    esac
  elif [ $? -le 128 ]; then
    sleep 1   # stdin closed
  fi
done
wait $QPID 2>/dev/null
log "VM has powered off."
cleanup_children
exit 0
