#!/usr/bin/env bash
# =============================================================================
# build-base-image.sh — Build the ephemeral VM base image (run once)
#
# Downloads the Ubuntu 24.04 (Noble) server cloud image, boots a temporary
# provisioning VM via cloud-init to install Ubuntu Desktop Minimal, Chromium,
# SPICE agent, SSH server, and virtio-9p support, then saves the result as
# base.qcow2.
#
# The provisioning VM uses 4 GB RAM and 4 CPUs regardless of vm.conf to
# finish as quickly as possible. Change BUILD_RAM / BUILD_CPUS below if needed.
#
# APT_MIRROR, UBUNTU_CODENAME, UBUNTU_IMAGE_URL and BASE_IMAGE_SIZE are read
# from the config file if provided, otherwise built-in defaults are used.
#
# Usage: ./build-base-image.sh [config.conf]
# =============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# ── Build-time VM resources (independent of the runtime vm.conf values) ───────
BUILD_RAM="4G"
BUILD_CPUS="4"


# ── Paths ─────────────────────────────────────────────────────────────────────
OUTPUT_IMAGE="$SCRIPT_DIR/base.qcow2"
CACHE_DIR="$SCRIPT_DIR/.cache"
DOWNLOADED_IMG="$CACHE_DIR/noble-server-cloudimg-amd64.img"
BUILD_IMAGE="$CACHE_DIR/base-build.qcow2"
BUILD_TMPDIR="$(mktemp -d)"

# ── Cleanup trap ──────────────────────────────────────────────────────────────
cleanup() {
    local code=$?
    rm -rf "$BUILD_TMPDIR"
    if [[ $code -ne 0 ]]; then
        echo ""
        err "Build failed (exit $code). Removing incomplete build image."
        rm -f "$BUILD_IMAGE"
    fi
}
trap cleanup EXIT

# ── Logging helpers ───────────────────────────────────────────────────────────
info() { echo -e "\033[1;34m[INFO]\033[0m  $*"; }
ok()   { echo -e "\033[1;32m[ OK ]\033[0m  $*"; }
warn() { echo -e "\033[1;33m[WARN]\033[0m  $*"; }
err()  { echo -e "\033[1;31m[FAIL]\033[0m  $*" >&2; }

die() { err "$*"; exit 1; }

# ── Build settings ────────────────────────────────────────────────────────────
CONF_FILE="${1:-$SCRIPT_DIR/base.conf}"
[[ -f "$CONF_FILE" ]] || die "Build config not found: $CONF_FILE"
# shellcheck source=base.conf
source "$CONF_FILE"
ok "Using build config: $CONF_FILE"


require_cmd() {
    local cmd="$1" pkg="${2:-$1}"
    command -v "$cmd" &>/dev/null || die "'$cmd' not found. Install: sudo apt install $pkg"
}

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
        die "No ISO creation tool found. Install one: sudo apt install cloud-image-utils"
    fi
}

# ── Dependency check ───────────────────────────────────────────────────────────
info "Checking build dependencies..."
require_cmd qemu-system-x86_64 qemu-system-x86
require_cmd qemu-img           qemu-utils
require_cmd wget               wget

if ! command -v cloud-localds &>/dev/null && \
   ! command -v xorriso        &>/dev/null && \
   ! command -v genisoimage     &>/dev/null; then
    die "No ISO tool found. Install: sudo apt install cloud-image-utils"
fi

# KVM check — build is viable without it but very slow
declare -a KVM_ARGS=()
if [[ -r /dev/kvm ]]; then
    KVM_ARGS=(-enable-kvm -cpu host)
    ok "KVM available."
else
    warn "/dev/kvm not accessible — build will be very slow without KVM."
    warn "To enable KVM: sudo usermod -aG kvm \$USER  (then re-login)"
fi
ok "Dependencies satisfied."

# ── Confirm rebuild if output already exists ───────────────────────────────────
if [[ -f "$OUTPUT_IMAGE" ]]; then
    warn "Base image already exists: $OUTPUT_IMAGE"
    read -rp "Rebuild from scratch? This will delete the existing image. [y/N] " answer
    [[ "$answer" =~ ^[Yy]$ ]] || { info "Aborting — existing image kept."; exit 0; }
    rm -f "$OUTPUT_IMAGE"
fi

mkdir -p "$CACHE_DIR"

# ── Download Ubuntu Noble cloud image ─────────────────────────────────────────
if [[ -f "$DOWNLOADED_IMG" ]]; then
    ok "Using cached cloud image: $DOWNLOADED_IMG"
else
    info "Downloading Ubuntu 24.04 (Noble) server cloud image..."
    info "Source: $UBUNTU_IMAGE_URL"
    wget --progress=bar:force -O "$DOWNLOADED_IMG.tmp" "$UBUNTU_IMAGE_URL"
    mv "$DOWNLOADED_IMG.tmp" "$DOWNLOADED_IMG"
    ok "Download complete."
fi

# ── Prepare build image ────────────────────────────────────────────────────────
info "Copying cloud image and resizing to $BASE_IMAGE_SIZE..."
cp "$DOWNLOADED_IMG" "$BUILD_IMAGE"
qemu-img resize "$BUILD_IMAGE" "$BASE_IMAGE_SIZE" >/dev/null
ok "Build image ready: $BUILD_IMAGE"

# ── Generate build cloud-init configuration ────────────────────────────────────
info "Generating provisioning cloud-init config..."

cat > "$BUILD_TMPDIR/meta-data" <<'EOF'
instance-id: base-image-build-001
local-hostname: base-builder
EOF

# Note: this heredoc is intentionally unquoted so that ${APT_MIRROR} and
# ${UBUNTU_CODENAME} (from vm.conf) are expanded by the shell into the YAML.
# No other shell variables appear in this block.
cat > "$BUILD_TMPDIR/user-data" <<EOF
#cloud-config
# ── Provisioning cloud-init for base image build ─────────────────────────────
# Installs Ubuntu Desktop Minimal, Chromium, SPICE agent, SSH, then powers off.
# The resulting qcow2 becomes the immutable base for all ephemeral VM runs.

users:
  - default

write_files:
  # Replace default APT sources with the configured regional mirror.
  # Ubuntu 24.04 (Noble) uses DEB822 format; the old sources.list is absent.
  - path: /etc/apt/sources.list.d/ubuntu.sources
    content: |
      Types: deb
      URIs: ${APT_MIRROR}
      Suites: ${UBUNTU_CODENAME} ${UBUNTU_CODENAME}-updates ${UBUNTU_CODENAME}-backports
      Components: main restricted universe multiverse
      Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

      Types: deb
      URIs: http://security.ubuntu.com/ubuntu
      Suites: ${UBUNTU_CODENAME}-security
      Components: main restricted universe multiverse
      Signed-By: /usr/share/keyrings/ubuntu-archive-keyring.gpg

  # Ensure virtio-9p modules are loaded at boot for shared folder support
  - path: /etc/modules-load.d/virtio-9p.conf
    content: |
      9p
      9pnet_virtio

runcmd:
  # ── Silence background APT services to avoid lock conflicts ────────────────
  - systemctl stop unattended-upgrades apt-daily.service apt-daily-upgrade.service || true
  - systemctl disable unattended-upgrades apt-daily.timer apt-daily-upgrade.timer || true

  # ── Remove any legacy sources.list (Noble uses DEB822 only) ───────────────
  - rm -f /etc/apt/sources.list

  # ── Update package index with new mirror ──────────────────────────────────
  - apt-get update -y

  # ── Full system upgrade ────────────────────────────────────────────────────
  - DEBIAN_FRONTEND=noninteractive apt-get full-upgrade -y

  # ── Install desktop stack and utilities ───────────────────────────────────
  - >
    DEBIAN_FRONTEND=noninteractive apt-get install -y
    ubuntu-desktop-minimal
    spice-vdagent
    xserver-xorg-video-qxl
    qemu-guest-agent
    openssh-server

  # ── Install Chromium via snap ──────────────────────────────────────────────
  # snapd may take a moment to seed on first boot; retry up to 60 s.
  - systemctl enable --now snapd || true
  - |
    for i in \$(seq 1 6); do
      snap wait system seed.loaded 2>/dev/null && break
      echo "snapd not ready yet (attempt \$i/6), waiting 10 s..."
      sleep 10
    done
  - |
    for i in \$(seq 1 3); do
      snap install chromium && break
      echo "Chromium snap install attempt \$i/3 failed, retrying in 15 s..."
      sleep 15
    done

  # ── Housekeeping ──────────────────────────────────────────────────────────
  - apt-get clean
  - apt-get autoremove -y

  # ── Strip any 9p/virtio-fs fstab entries left by this build run ──────────
  # cloud-init may write shared* mount entries during provisioning;
  # they must not survive into the base image — the correct entries are
  # written fresh on every launch by the runtime user-data.tpl.
  - sed -i '/\s9p\s/d' /etc/fstab
  - sed -i '/\svirtiofs\s/d' /etc/fstab

  # ── Scrub instance identity so cloud-init re-runs fully on every VM boot ──
  - rm -rf /var/lib/cloud /var/log/cloud-init*.log
  - truncate -s 0 /etc/machine-id
  - rm -f /etc/ssh/ssh_host_*

power_state:
  delay: "now"
  mode: poweroff
  condition: true
EOF

SEED_ISO="$BUILD_TMPDIR/build-seed.iso"
create_seed_iso "$BUILD_TMPDIR/user-data" "$BUILD_TMPDIR/meta-data" "$SEED_ISO"
ok "Provisioning seed ISO ready."

# ── Boot the provisioning VM ───────────────────────────────────────────────────
echo ""
info "Starting provisioning VM (RAM: $BUILD_RAM, CPUs: $BUILD_CPUS)."
info "Expect 15–40 minutes. The VM powers off automatically when done."
info "Serial console output follows. Do not interrupt."
echo ""
echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━ VM CONSOLE ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"

qemu-system-x86_64 \
    "${KVM_ARGS[@]}" \
    -m  "$BUILD_RAM" \
    -smp "$BUILD_CPUS" \
    -machine q35 \
    -drive  file="$BUILD_IMAGE",if=virtio,cache=writeback \
    -drive  file="$SEED_ISO",media=cdrom,readonly=on \
    -netdev user,id=net0 \
    -device virtio-net-pci,netdev=net0 \
    -device virtio-rng-pci \
    -serial stdio \
    -display none \
    -no-reboot

echo "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━"
echo ""

# ── Publish base image ─────────────────────────────────────────────────────────
info "Provisioning VM exited cleanly. Publishing base image..."
mv "$BUILD_IMAGE" "$OUTPUT_IMAGE"

echo ""
ok "Base image ready: $OUTPUT_IMAGE"
echo ""
echo "  Next steps:"
echo "    1. Edit cloud-init/user-data.tpl — add your SSH public key"
echo "       (and optionally change VM_PASSWORD in vm.conf)"
echo "    2. Run: ./launch-vm.sh"
echo ""
