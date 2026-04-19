#!/usr/bin/env bash
# =============================================================================
# launch-vm.sh — Start a VM
#
# Each VM lives in its own directory containing vm.conf, user-data.tpl,
# meta-data, and (after first launch) disk.qcow2 and seed.iso.
# base.qcow2 and base.conf stay at the root and are shared by all VMs.
#
# Usage:
#   ./launch-vm.sh <vm-dir>               # e.g. ./launch-vm.sh research
#   ./launch-vm.sh --ram 8G research      # override RAM for this session
#   ./launch-vm.sh --cpus 4 research      # override CPU count
#   ./launch-vm.sh --reset research       # wipe disk.qcow2 and reprovision
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── Logging helpers ───────────────────────────────────────────────────────────
info() { echo -e "\033[1;34m[INFO]\033[0m  $*"; }
ok()   { echo -e "\033[1;32m[ OK ]\033[0m  $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m  $*"; }
die()  { echo -e "\033[1;31m[FAIL]\033[0m  $*" >&2; exit 1; }

# ── Usage ─────────────────────────────────────────────────────────────────────
usage() {
    cat <<USAGE
Usage: $(basename "$0") [OPTIONS] <vm-dir>

  vm-dir    Directory containing vm.conf, user-data.tpl, meta-data.
            disk.qcow2 and seed.iso are created here on first launch.

Options:
  --ram  <size>   Override VM RAM for this session.  Examples: 2G, 8G
  --cpus <n>      Override CPU count for this session
  --reset         Wipe disk.qcow2 and reprovision from scratch
  --help          Show this help
USAGE
}

# ── Parse CLI arguments ────────────────────────────────────────────────────────
RESET=0
VM_DIR=""
while [[ $# -gt 0 ]]; do
    case "$1" in
        --ram)   VM_RAM="$2";  shift 2 ;;
        --cpus)  VM_CPUS="$2"; shift 2 ;;
        --reset) RESET=1;      shift   ;;
        --help)  usage; exit 0 ;;
        --*)     die "Unknown option: $1" ;;
        *)       [[ -n "$VM_DIR" ]] && die "Unexpected argument: $1 (vm-dir already set to $VM_DIR)"
                 VM_DIR="$1"; shift ;;
    esac
done

[[ -n "$VM_DIR" ]] || { usage; exit 1; }

# ── Resolve VM directory ───────────────────────────────────────────────────────
[[ "$VM_DIR" != /* ]] && VM_DIR="$SCRIPT_DIR/$VM_DIR"
VM_DIR="${VM_DIR%/}"   # strip trailing slash
[[ -d "$VM_DIR" ]] || die "VM directory not found: $VM_DIR"

# ── Resolve VM file paths ──────────────────────────────────────────────────────
VM_CONF="$VM_DIR/vm.conf"
USER_DATA_TPL="$VM_DIR/user-data.tpl"
META_DATA="$VM_DIR/meta-data"
VM_DISK="$VM_DIR/disk.qcow2"
SEED_ISO="$VM_DIR/seed.iso"

# ── Source VM config ───────────────────────────────────────────────────────────
[[ -f "$VM_CONF" ]] || die "Missing: $VM_CONF"
# shellcheck source=vm.conf
source "$VM_CONF"
# BASE_IMAGE defaults to base.qcow2 at the root. vm.conf may set it to ""
# (old flat-layout habit) or to an explicit path — handle both cases.
[[ -n "${BASE_IMAGE:-}" ]] || BASE_IMAGE="$SCRIPT_DIR/base.qcow2"
ok "Using VM directory: $VM_DIR"

# ── Reset: wipe disk and seed ISO ─────────────────────────────────────────────
if [[ $RESET -eq 1 ]]; then
    warn "Resetting $VM_DIR — disk.qcow2 will be wiped."
    read -rp "Are you sure? [y/N] " answer
    [[ "$answer" =~ ^[Yy]$ ]] || { info "Aborted."; exit 0; }
    rm -f "$VM_DISK" "$SEED_ISO"
    ok "Disk deleted. Next launch will provision a fresh VM."
    exit 0
fi

# ── Pre-flight checks ──────────────────────────────────────────────────────────
[[ -f "$BASE_IMAGE" ]]    || die "Base image not found: $BASE_IMAGE\n       Run ./build-base-image.sh first."
[[ -f "$USER_DATA_TPL" ]] || die "Missing: $USER_DATA_TPL"
[[ -f "$META_DATA" ]]     || die "Missing: $META_DATA"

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
# Compares the SHA256 of base.qcow2 recorded inside the overlay against the
# current base.qcow2. Timestamp comparison is unreliable (e.g. after mv).
if [[ -f "$VM_DISK" ]]; then
    BACKING="$(qemu-img info --output=json "$VM_DISK" | python3 -c         "import sys,json; d=json.load(sys.stdin); print(d.get('backing-filename',''))")"
    BASE_REAL="$(realpath "$BASE_IMAGE")"
    BACKING_REAL="$(realpath "$BACKING" 2>/dev/null || echo "$BACKING")"
    if [[ "$BACKING_REAL" != "$BASE_REAL" ]]; then
        echo ""
        die "disk.qcow2 was built from a different base image.
       Run: ./launch-vm.sh --reset $(basename "$VM_DIR")"
    fi
fi

# ── First boot: create disk and seed ISO ──────────────────────────────────────
FIRST_BOOT=0
if [[ ! -f "$VM_DISK" ]]; then
    FIRST_BOOT=1
    info "First boot — creating persistent disk..."
    qemu-img create -f qcow2 -b "$BASE_IMAGE" -F qcow2 "$VM_DISK" >/dev/null
    ok "Disk created: $VM_DISK"

    info "Generating cloud-init seed ISO..."
    TMP_USERDATA="$(mktemp)"
    trap 'rm -f "$TMP_USERDATA"' EXIT
    sed \
        -e "s|__VM_USER__|${VM_USER}|g" \
        -e "s|__VM_PASSWORD__|${VM_PASSWORD}|g" \
        -e "s|__VM_HOSTNAME__|${VM_NAME}|g" \
        -e "s|__SHARED_MOUNTS__|${MOUNTS_YAML}|g" \
        -e "s|__SHARED_MKDIR__|${MKDIR_PATHS}|g" \
        "$USER_DATA_TPL" > "$TMP_USERDATA"
    create_seed_iso "$TMP_USERDATA" "$META_DATA" "$SEED_ISO"
    ok "Seed ISO ready: $SEED_ISO"
else
    ok "Persistent disk found — skipping cloud-init."
fi

# ── Seed ISO drive arg (first boot only) ──────────────────────────────────────
declare -a SEED_ARGS=()
[[ -f "$SEED_ISO" ]] && SEED_ARGS=(-drive "file=${SEED_ISO},media=cdrom,readonly=on")

# ── Print connection banner ────────────────────────────────────────────────────
echo ""
echo "╔══════════════════════════════════════════════════════════╗"
printf  "║  %-56s║\n" "VM: $VM_NAME  ($(basename "$VM_DIR"))"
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
# set +e so Ctrl+C / SIGINT doesn't cause bash to misparse remaining args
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
    -vga    qxl \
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

# QEMU exits here. disk.qcow2 is preserved for next launch.
# Run ./launch-vm.sh --reset <vm-dir> to wipe and reprovision.
