#!/usr/bin/env bash
# =============================================================================
# launch-vm.sh — Start the VM
#
# On first run: creates <conf>-disk.qcow2 (a CoW overlay on base.qcow2) and
# applies cloud-init configuration. On subsequent runs: boots the existing
# disk directly — cloud-init does not re-run, boot goes straight to the
# desktop.
#
# Usage:
#   ./launch-vm.sh                        # use vm.conf
#   ./launch-vm.sh vm1.conf               # use a specific config file
#   ./launch-vm.sh --ram 8G vm1.conf      # override RAM for this session
#   ./launch-vm.sh --cpus 4 vm1.conf      # override CPU count
#   ./launch-vm.sh --reset vm1.conf       # wipe vm1-disk.qcow2 and reprovision
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── Logging helpers ───────────────────────────────────────────────────────────
info() { echo -e "\033[1;34m[INFO]\033[0m  $*"; }
ok()   { echo -e "\033[1;32m[ OK ]\033[0m  $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m  $*"; }
die()  { echo -e "\033[1;31m[FAIL]\033[0m  $*" >&2; exit 1; }

# ── Parse CLI arguments ────────────────────────────────────────────────────────
# Config file is the single positional argument (anywhere in the arg list).
# Flags are everything that starts with --.
RESET=0
CONF_FILE=""
declare -a REMAINING=()
while [[ $# -gt 0 ]]; do
    case "$1" in
        --ram)   VM_RAM="$2";  shift 2 ;;
        --cpus)  VM_CPUS="$2"; shift 2 ;;
        --reset) RESET=1;      shift   ;;
        --help)  usage; exit 0 ;;
        --*)     die "Unknown option: $1" ;;
        *)       # positional — must be the config file
                 [[ -n "$CONF_FILE" ]] && die "Unexpected argument: $1 (config file already set to $CONF_FILE)"
                 CONF_FILE="$1"; shift ;;
    esac
done

# ── Usage (defined after arg parse so defaults are available) ─────────────────
usage() {
    cat <<USAGE
Usage: $(basename "$0") [OPTIONS] [config.conf]

  config.conf   VM config file to use (default: vm.conf).
                Each config gets its own persistent disk: <conf>-disk.qcow2.

Options:
  --ram  <size>   Override VM RAM for this session.  Examples: 2G, 8G
  --cpus <n>      Override CPU count for this session
  --reset         Delete the persistent disk and reprovision from scratch
  --help          Show this help
USAGE
}

# ── Resolve and source config file ────────────────────────────────────────────
if [[ -z "$CONF_FILE" ]]; then
    CONF_FILE="$SCRIPT_DIR/vm.conf"
elif [[ "$CONF_FILE" != /* ]]; then
    CONF_FILE="$SCRIPT_DIR/$CONF_FILE"
fi
[[ -f "$CONF_FILE" ]] || die "Config file not found: $CONF_FILE"
# shellcheck source=vm.conf
source "$CONF_FILE"
ok "Using config: $CONF_FILE"

# ── Derive per-config disk and seed ISO names ─────────────────────────────────
# vm.conf       → vm-disk.qcow2,  vm-seed.iso
# vm1.conf      → vm1-disk.qcow2, vm1-seed.iso
# dev/foo.conf  → dev/foo-disk.qcow2, dev/foo-seed.iso
CONF_BASE="${CONF_FILE%.conf}"
VM_DISK="${CONF_BASE}-disk.qcow2"
SEED_ISO="${CONF_BASE}-seed.iso"
[[ -z "${BASE_IMAGE:-}" ]] && BASE_IMAGE="$SCRIPT_DIR/base.qcow2"

# ── Reset: wipe persistent disk (base image is untouched) ─────────────────────
if [[ $RESET -eq 1 ]]; then
    warn "Resetting VM — all data on $VM_DISK will be lost."
    read -rp "Are you sure? [y/N] " answer
    [[ "$answer" =~ ^[Yy]$ ]] || { info "Aborted."; exit 0; }
    rm -f "$VM_DISK" "$SEED_ISO"
    ok "Persistent disk deleted. Next launch will provision a fresh VM."
    exit 0
fi

# ── Pre-flight checks ──────────────────────────────────────────────────────────
[[ -f "$BASE_IMAGE" ]] || \
    die "Base image not found: $BASE_IMAGE\n       Run ./build-base-image.sh first."

[[ -f "$SCRIPT_DIR/user-data.tpl" ]] || \
    die "Missing: $SCRIPT_DIR/user-data.tpl"

[[ -f "$SCRIPT_DIR/meta-data" ]] || \
    die "Missing: $SCRIPT_DIR/meta-data"

command -v qemu-system-x86_64 &>/dev/null || \
    die "qemu-system-x86_64 not found. Install: sudo apt install qemu-system-x86"

command -v qemu-img &>/dev/null || \
    die "qemu-img not found. Install: sudo apt install qemu-utils"

# ── ISO creation helper ────────────────────────────────────────────────────────
create_seed_iso() {
    local user_data="$1" meta_data="$2" output="$3"
    if command -v cloud-localds &>/dev/null; then
        cloud-localds "$output" "$user_data" "$meta_data"
    elif command -v xorriso &>/dev/null; then
        xorriso -as mkisofs -output "$output" -volid cidata \
            -joliet -rock "$user_data" "$meta_data" 2>/dev/null
    elif command -v genisoimage &>/dev/null; then
        genisoimage -output "$output" -volid cidata \
            -joliet -rock "$user_data" "$meta_data" 2>/dev/null
    else
        die "No ISO creation tool found. Install: sudo apt install cloud-image-utils"
    fi
}

# ── KVM check ─────────────────────────────────────────────────────────────────
declare -a KVM_ARGS=()
if [[ -r /dev/kvm ]]; then
    KVM_ARGS=(-enable-kvm -cpu host)
else
    warn "/dev/kvm not accessible. VM will run without hardware acceleration."
    warn "Fix: sudo usermod -aG kvm \$USER  (then re-login)"
fi

# ── Validate shared folders and build QEMU args ───────────────────────────────
# Reads all SHARED_FOLDER_N / SHARED_MOUNT_N pairs from vm.conf.
# Consecutive numbering starting at 1; stops at the first missing index.
# virtio-9p only supports directories — pointing at a file is an error.
declare -a QEMU_SHARE_ARGS=()
MOUNTS_YAML=""
MKDIR_PATHS=""
i=1
while true; do
    folder_var="SHARED_FOLDER_${i}"
    mount_var="SHARED_MOUNT_${i}"
    folder="${!folder_var:-}"
    mount="${!mount_var:-}"
    [[ -z "$folder" ]] && break
    [[ -z "$mount" ]] && die "SHARED_FOLDER_${i} is set but SHARED_MOUNT_${i} is missing in vm.conf"
    if [[ -f "$folder" ]]; then
        die "SHARED_FOLDER_${i} points to a file, not a directory: $folder
       virtio-9p can only share directories. Share the parent directory instead:
         SHARED_FOLDER_${i}=$(dirname "$folder")
         SHARED_MOUNT_${i}=<vm-path>
       Then access the file inside the VM at <vm-path>/$(basename "$folder")"
    fi
    [[ -d "$folder" ]] || die "SHARED_FOLDER_${i} does not exist on the host: $folder"
    tag="shared${i}"
    idx=$((i - 1))
    QEMU_SHARE_ARGS+=(
        -fsdev  "local,id=fsdev${idx},path=${folder},security_model=mapped-xattr"
        -device "virtio-9p-pci,id=fs${idx},fsdev=fsdev${idx},mount_tag=${tag}"
    )
    MOUNTS_YAML+="  - [${tag}, ${mount}, 9p, \"trans=virtio,version=9p2000.L,rw,_netdev,nofail\", \"0\", \"0\"]\n"
    MKDIR_PATHS+=" ${mount}"
    i=$((i + 1))
done

[[ ${#QEMU_SHARE_ARGS[@]} -eq 0 ]] && warn "No shared folders configured in vm.conf."

# ── Stale overlay check ───────────────────────────────────────────────────────
# If vm-disk.qcow2 exists but its recorded backing file no longer matches
# base.qcow2 (e.g. after a rebuild), the overlay is broken. Detect this and
# abort with a clear message rather than letting the VM kernel-panic.
if [[ -f "$VM_DISK" ]]; then
    BACKING="$(qemu-img info --output=json "$VM_DISK" | python3 -c         "import sys,json; d=json.load(sys.stdin); print(d.get('backing-filename',''))")"
    BASE_REAL="$(realpath "$BASE_IMAGE")"
    BACKING_REAL="$(realpath "$BACKING" 2>/dev/null || echo "$BACKING")"
    BASE_MOD="$(stat -c %Y "$BASE_IMAGE")"
    DISK_MOD="$(stat -c %Y "$VM_DISK")"
    if [[ "$BACKING_REAL" != "$BASE_REAL" ]] || [[ "$BASE_MOD" -gt "$DISK_MOD" ]]; then
        echo ""
        die "vm-disk.qcow2 is stale — base.qcow2 was rebuilt after the overlay was created.
       Run: ./launch-vm.sh --reset   (then relaunch to provision a fresh disk)"
    fi
fi

# ── First boot: create persistent disk and seed ISO ───────────────────────────
FIRST_BOOT=0
if [[ ! -f "$VM_DISK" ]]; then
    FIRST_BOOT=1
    info "First boot — creating persistent disk from base image..."
    qemu-img create -f qcow2 -b "$BASE_IMAGE" -F qcow2 "$VM_DISK" >/dev/null
    ok "Persistent disk created: $VM_DISK"

    info "Generating cloud-init seed ISO..."
    TMP_USERDATA="$(mktemp)"
    trap 'rm -f "$TMP_USERDATA"' EXIT
    sed \
        -e "s|__VM_USER__|${VM_USER}|g" \
        -e "s|__VM_PASSWORD__|${VM_PASSWORD}|g" \
        -e "s|__VM_HOSTNAME__|${VM_NAME}|g" \
        -e "s|__SHARED_MOUNTS__|${MOUNTS_YAML}|g" \
        -e "s|__SHARED_MKDIR__|${MKDIR_PATHS}|g" \
        "$SCRIPT_DIR/user-data.tpl" > "$TMP_USERDATA"
    create_seed_iso "$TMP_USERDATA" "$SCRIPT_DIR/meta-data" "$SEED_ISO"
    ok "Seed ISO ready: $SEED_ISO"
else
    ok "Persistent disk found — skipping cloud-init."
fi

# ── Seed ISO drive arg (only on first boot) ───────────────────────────────────
declare -a SEED_ARGS=()
if [[ -f "$SEED_ISO" ]]; then
    SEED_ARGS=(-drive "file=${SEED_ISO},media=cdrom,readonly=on")
fi

# ── Print connection banner ────────────────────────────────────────────────────
echo ""
echo "╔══════════════════════════════════════════════════════════╗"
printf  "║  %-56s║\n" "VM: $VM_NAME"
printf  "║  RAM: %-8s  CPUs: %-34s║\n" "$VM_RAM" "$VM_CPUS"
echo "╠══════════════════════════════════════════════════════════╣"
printf  "║  SSH:   ssh -p %-5s %s@localhost%-14s║\n" "$SSH_HOST_PORT" "$VM_USER" ""
printf  "║  SPICE: remote-viewer spice://localhost:%-17s║\n" "$SPICE_PORT"
echo "╠══════════════════════════════════════════════════════════╣"
j=1
while true; do
    fv="SHARED_FOLDER_${j}"; mv="SHARED_MOUNT_${j}"
    [[ -z "${!fv:-}" ]] && break
    printf  "║  host:   %-48s║\n" "${!fv}"
    printf  "║  guest:  %-48s║\n" "${!mv}"
    echo    "║                                                          ║"
    j=$((j + 1))
done
if [[ $FIRST_BOOT -eq 1 ]]; then
    printf  "║  %-56s║\n" "First boot: cloud-init will run (~1 min)."
else
    printf  "║  %-56s║\n" "Resuming persistent disk."
fi
echo "╚══════════════════════════════════════════════════════════╝"
echo ""

# ── Launch QEMU ───────────────────────────────────────────────────────────────
# SIGINT (Ctrl+C) is forwarded to QEMU which exits cleanly; disable set -e
# around the QEMU call so bash does not misparse the remaining args on exit.
set +e
qemu-system-x86_64 \
    "${KVM_ARGS[@]}" \
    -m  "$VM_RAM" \
    -smp "$VM_CPUS" \
    -machine q35 \
    \
    -drive  file="$VM_DISK",if=virtio,cache=writeback,discard=unmap \
    "${SEED_ARGS[@]}" \
    \
    -netdev user,id=net0,hostfwd=tcp::"${SSH_HOST_PORT}"-:22 \
    -device virtio-net-pci,netdev=net0 \
    \
    "${QEMU_SHARE_ARGS[@]}" \
    \
    -spice  port="${SPICE_PORT}",disable-ticketing=on,seamless-migration=on \
    -vga    std \
    -device virtio-serial \
    -chardev spicevmc,id=vdagent,name=vdagent \
    -device virtserialport,chardev=vdagent,name=com.redhat.spice.0 \
    \
    -device virtio-rng-pci \
    -device usb-ehci \
    -device usb-tablet \
    -device virtio-balloon \
    -serial mon:stdio
set -e

# QEMU exits here (VM powered off or Ctrl-A x).
# vm-disk.qcow2 is preserved — next launch resumes from this state.
# Run ./launch-vm.sh --reset to wipe it and start fresh.
