#!/usr/bin/env bash
# nvidia-dkms-ensure.sh — make sure the NVIDIA DKMS kernel module exists (and, for the
# running kernel, is loaded) for every bootable kernel on this host.
#
# WHY: on 2026-09-06 a Proxmox kernel upgrade (7.0.6-2 -> 7.0.14-15) shipped without the
# matching headers, so DKMS never built nvidia.ko for the new kernel. Every reboot then
# came up with NO nvidia module, nvidia-smi failed, and gpu-status.sh misreported it as
# the Xid-79 "fallen off the bus" wedge ("reboot is the only fix") — two useless reboots.
# The stock hooks do not close this gap: /etc/kernel/postinst.d/dkms runs when the KERNEL
# is configured (headers may not be there yet), and proxmox-headers' postinst never calls
# /etc/kernel/header_postinst.d/, so installing headers later rebuilds nothing.
#
# This script is wired in three places (see README "NVIDIA DKMS auto-rebuild"):
#   1. /etc/apt/apt.conf.d/80-nvidia-dkms-ensure   DPkg::Post-Invoke -> `--no-apt`
#   2. nvidia-dkms-ensure.service (boot, before fleet.service) -> `--running`
#   3. manual: `nvidia-dkms-ensure.sh [--check]`
#
# Modes:
#   (default)   every bootable kernel (proxmox-boot-tool selection + running kernel);
#               may call apt-get to install missing headers.
#   --running   only the running kernel (boot-time safety net).
#   --no-apt    never call apt-get (the dpkg lock is held inside an apt hook). If headers
#               are missing, schedule a deferred full run via systemd-run instead.
#   --check     report only; change nothing. Exit 1 if anything is missing.
#
# Exit: 0 all kernels have the module (and running kernel has it loaded)
#       1 something is still missing after our attempts (or --check found a gap)
#       2 usage / no nvidia DKMS source registered
set -uo pipefail
export LC_ALL=C LANG=C DEBIAN_FRONTEND=noninteractive
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin

TAG=nvidia-dkms-ensure
SELF="$(readlink -f "$0")"
TEXTFILE_DIR="${TEXTFILE_DIR:-/var/lib/node_exporter/textfile_collector}"
METRIC="$TEXTFILE_DIR/agentops_nvidia_dkms.prom"
DEFERRED_UNIT=nvidia-dkms-ensure-deferred
DEFERRED_DELAY="${DEFERRED_DELAY:-90}"   # seconds after the apt hook to retry with apt allowed

MODE=all; NO_APT=0; CHECK=0
for a in "$@"; do
  case "$a" in
    --running) MODE=running ;;
    --no-apt)  NO_APT=1 ;;
    --check)   CHECK=1 ;;
    -h|--help) sed -n '2,30p' "$0"; exit 0 ;;
    *) echo "unknown arg: $a" >&2; exit 2 ;;
  esac
done

log()  { echo "[$TAG] $*"; logger -t "$TAG" -- "$*" 2>/dev/null || true; }
warn() { echo "[$TAG] WARN: $*" >&2; logger -t "$TAG" -p user.warning -- "WARN: $*" 2>/dev/null || true; }
err()  { echo "[$TAG] ERROR: $*" >&2; logger -t "$TAG" -p user.err -- "ERROR: $*" 2>/dev/null || true; }

# --- which nvidia DKMS version is registered? ---------------------------------------
NV_VER="$(ls -1d /var/lib/dkms/nvidia/[0-9]*/ 2>/dev/null | xargs -rn1 basename | sort -V | tail -1)"
if [ -z "$NV_VER" ]; then
  err "no nvidia DKMS source under /var/lib/dkms/nvidia — is nvidia-kernel-open-dkms installed?"
  exit 2
fi

# --- target kernels -----------------------------------------------------------------
RUNNING="$(uname -r)"
kernels() {
  if [ "$MODE" = running ]; then echo "$RUNNING"; return; fi
  {
    echo "$RUNNING"
    # bootable set as proxmox-boot-tool sees it (manual + automatic); fall back to /boot
    proxmox-boot-tool kernel list 2>/dev/null | grep -E '^[0-9]+\.[0-9]+\.[0-9]+' || \
      ls /boot/vmlinuz-* 2>/dev/null | sed 's#.*/vmlinuz-##'
  } | sed 's/^[[:space:]]*//' | awk 'NF' | sort -uV
}

headers_present() { [ -e "/lib/modules/$1/build/include/linux/kernel.h" ] || [ -e "/usr/src/linux-headers-$1/include/linux/kernel.h" ]; }
module_present()  { ls "/lib/modules/$1/updates/dkms/"nvidia.ko* >/dev/null 2>&1; }
module_loaded()   { grep -qE '^nvidia[[:space:]]' /proc/modules; }

install_headers() {   # $1 = kernel version; returns 0 if headers end up present
  local k="$1" pkg
  for pkg in "proxmox-headers-$k" "pve-headers-$k"; do
    if apt-cache show "$pkg" >/dev/null 2>&1; then
      log "installing $pkg"
      if apt-get install -y "$pkg" >/dev/null 2>&1 && headers_present "$k"; then return 0; fi
      warn "apt-get install $pkg failed"
    fi
  done
  return 1
}

build_module() {      # $1 = kernel version
  local k="$1"
  log "building nvidia/$NV_VER for $k (dkms install)"
  if dkms install -m nvidia -v "$NV_VER" -k "$k" >/tmp/nvidia-dkms-ensure.$k.log 2>&1; then
    log "built + installed nvidia/$NV_VER for $k"
    return 0
  fi
  err "dkms install failed for $k — see /tmp/nvidia-dkms-ensure.$k.log and /var/lib/dkms/nvidia/$NV_VER/build/make.log"
  return 1
}

schedule_deferred() { # apt hook path: retry with apt allowed once the dpkg lock is gone
  if systemctl is-active --quiet "$DEFERRED_UNIT.timer" 2>/dev/null; then
    log "deferred run already scheduled ($DEFERRED_UNIT)"; return 0
  fi
  if systemd-run --quiet --on-active="$DEFERRED_DELAY" --unit="$DEFERRED_UNIT" \
       --description="Deferred nvidia DKMS ensure (headers were missing during apt run)" \
       "$SELF" >/dev/null 2>&1; then
    log "scheduled deferred run in ${DEFERRED_DELAY}s ($DEFERRED_UNIT) to install headers + build"
  else
    warn "could not schedule deferred run; run '$SELF' manually after apt finishes"
  fi
}

write_metric() {      # $1 = missing count, $2 = space-separated missing kernels
  [ -d "$TEXTFILE_DIR" ] || return 0
  local tmp; tmp="$(mktemp "$TEXTFILE_DIR/.agentops_nvidia_dkms.XXXXXX")" || return 0
  {
    echo '# HELP agentops_nvidia_dkms_missing Bootable kernels WITHOUT a built nvidia DKMS module (0 = all good).'
    echo '# TYPE agentops_nvidia_dkms_missing gauge'
    echo "agentops_nvidia_dkms_missing $1"
    echo '# HELP agentops_nvidia_dkms_last_run_timestamp_seconds Unix time of the last nvidia-dkms-ensure run.'
    echo '# TYPE agentops_nvidia_dkms_last_run_timestamp_seconds gauge'
    echo "agentops_nvidia_dkms_last_run_timestamp_seconds $(date +%s)"
  } >"$tmp" && mv -f "$tmp" "$METRIC"
}

# --- main ---------------------------------------------------------------------------
missing=(); need_apt=0
for k in $(kernels); do
  [ -d "/lib/modules/$k" ] || { warn "kernel $k listed but /lib/modules/$k absent — skipping"; continue; }
  if module_present "$k"; then
    log "$k: nvidia/$NV_VER module present"
    continue
  fi
  if [ "$CHECK" = 1 ]; then
    warn "$k: nvidia module MISSING (headers: $(headers_present "$k" && echo present || echo missing))"
    missing+=("$k"); continue
  fi
  if ! headers_present "$k"; then
    if [ "$NO_APT" = 1 ]; then
      warn "$k: headers missing and apt is off-limits here (dpkg lock)"
      need_apt=1; missing+=("$k"); continue
    fi
    install_headers "$k" || { err "$k: cannot obtain kernel headers; module NOT built"; missing+=("$k"); continue; }
  fi
  build_module "$k" || missing+=("$k")
done

# running kernel: module on disk but not loaded (e.g. built just now, or boot before fix)
if [ "$CHECK" = 0 ] && module_present "$RUNNING" && ! module_loaded; then
  log "$RUNNING: loading nvidia + nvidia-uvm"
  if modprobe nvidia 2>/dev/null && modprobe nvidia-uvm 2>/dev/null; then
    log "$RUNNING: driver loaded"
    if systemctl is-enabled --quiet nvidia-persistenced.service 2>/dev/null && \
       ! systemctl is-active --quiet nvidia-persistenced.service; then
      systemctl restart nvidia-persistenced.service 2>/dev/null && log "nvidia-persistenced restarted"
    fi
  else
    err "$RUNNING: modprobe nvidia failed — check dmesg (GPU detached? see gpu-ops skill)"
  fi
fi

[ "$need_apt" = 1 ] && schedule_deferred
write_metric "${#missing[@]}" "${missing[*]:-}"

if [ "${#missing[@]}" -gt 0 ]; then
  err "nvidia module still missing for: ${missing[*]}"
  exit 1
fi
log "OK — nvidia/$NV_VER present for all target kernels"
exit 0
