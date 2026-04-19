<div align="center">

# 🖥️ qdesk

**Isolated, disposable Ubuntu Desktop VMs for running Claude Code safely**

Claude Code is powerful — and it runs real commands on your real machine.
qdesk gives it a disposable Ubuntu 24.04 Desktop sandbox instead: shared folders
bridge your actual work into the VM, and `--reset` wipes the slate clean when you're done.
Your host stays untouched no matter what Claude does inside.

[![Ubuntu 24.04](https://img.shields.io/badge/Ubuntu-24.04_LTS-E95420?logo=ubuntu&logoColor=white)](https://ubuntu.com)
[![QEMU](https://img.shields.io/badge/QEMU-KVM-FF6600?logo=qemu&logoColor=white)](https://www.qemu.org)
[![Claude Code](https://img.shields.io/badge/Claude_Code-sandbox-6B4FBB?logo=anthropic&logoColor=white)](https://claude.ai/code)
[![Built with Claude](https://img.shields.io/badge/Built_with-Claude-6B4FBB?logo=anthropic&logoColor=white)](https://claude.ai)

</div>

---

## 🎯 Why qdesk

[Claude Code](https://claude.ai/code) is an agentic coding tool that executes real shell commands,
writes files, and installs packages autonomously. Running it directly on your host is convenient —
until it isn't.

**qdesk puts Claude Code in a box:**

- Claude Code operates inside the VM — your home directory, dotfiles, and credentials are never touched
- Shared folders expose only the specific project directories you choose
- Blew something up? `--reset` and you're back to a clean Ubuntu Desktop in under a minute
- Run one VM per project or per Claude session — each is fully isolated from the others

## ✨ Features

- **Claude Code ready** — full Ubuntu Desktop + Chromium, SSH access, shared folders for your projects
- **Persistent by default** — boots straight to the desktop in seconds after first provision
- **Reset any time** — wipe a VM back to a clean slate with `--reset`, base image untouched
- **Multiple VMs, one base** — each config file gets its own disk, all sharing `base.qcow2`
- **Flexible shared folders** — any number of host↔guest folder mappings, fully independent paths
- **SPICE display** — smooth GUI access with clipboard integration via `remote-viewer`
- **Cloud-init provisioning** — install packages, set env vars, drop files, add SSH keys on first boot
- **Simple config** — one `.conf` file per VM, no YAML manifests, no daemons

---

## 📋 Requirements

```bash
sudo apt install qemu-system-x86 qemu-utils cloud-image-utils virt-viewer
```

Enable KVM (you'll want this — software emulation is painfully slow):

```bash
sudo usermod -aG kvm $USER   # re-login after
```

---

## 🚀 Quick start

### 1 — Build the base image *(once, ~15–40 min)*

```bash
chmod +x build-base-image.sh launch-vm.sh
./build-base-image.sh
```

Downloads Ubuntu 24.04 server cloud image, provisions it with Ubuntu Desktop
Minimal + Chromium + SPICE + SSH, and saves `base.qcow2`. The source image
is cached in `.cache/` so rebuilds are faster.

### 2 — Create a VM directory from the examples

```bash
mkdir research
cp vm.conf.example        research/vm.conf
cp user-data.tpl.example  research/user-data.tpl
cp meta-data.example      research/meta-data
```

### 3 — Edit `research/vm.conf`

Point shared folders at the project(s) you want Claude Code to work on —
nothing else on your host will be accessible to the VM:

```bash
VM_NAME="research"
SSH_HOST_PORT="2222"
SPICE_PORT="5900"

SHARED_FOLDER_1="/home/you/projects/myapp"
SHARED_MOUNT_1="/home/dev/myapp"
```

### 4 — Edit `research/user-data.tpl`

Add your SSH public key inside the `users:` block (top-level placement is
silently ignored by cloud-init for non-default users):

```yaml
users:
  - name: __VM_USER__
    ssh_authorized_keys:
      - ssh-ed25519 AAAA... you@host
```

Uncomment any packages, env vars, or tools you need in the `runcmd` section.

### 5 — Launch

```bash
./launch-vm.sh research
```

First launch provisions the VM and creates `research/disk.qcow2`.
Every launch after that boots the existing disk — no waiting.
---

## 🔌 Connecting

| Method | Command |
|--------|---------|
| SSH | `ssh -p 2222 vmuser@localhost` |
| GUI | `remote-viewer spice://localhost:5900` |

The VM auto-logs in to a GNOME X11 session. Clipboard sync works once the
desktop is fully loaded.

> SSH is available ~30–60 s after first boot while cloud-init finishes.
> Subsequent boots go straight to the desktop.

---

## 🗂️ Multiple VMs

Each VM lives in its own directory. All share `base.qcow2` — new disks
cost only a few MB at creation:

```
research/   →  research/disk.qcow2   (ssh :2222, spice :5900)
dev/        →  dev/disk.qcow2        (ssh :2223, spice :5901)
testing/    →  testing/disk.qcow2    (ssh :2224, spice :5902)
```

```bash
mkdir dev
cp vm.conf.example       dev/vm.conf
cp user-data.tpl.example dev/user-data.tpl
cp meta-data.example     dev/meta-data
# set unique SSH_HOST_PORT and SPICE_PORT in dev/vm.conf
./launch-vm.sh dev
```

---

## 📁 Shared folders

Add as many pairs as you need — numbering must be consecutive from 1:

```bash
# vm.conf
SHARED_FOLDER_1="/home/you/projects"   # must exist on host
SHARED_MOUNT_1="/home/vmuser/projects" # created in guest automatically

SHARED_FOLDER_2="/home/you/notes"
SHARED_MOUNT_2="/home/vmuser/notes"
```

> **Note:** virtio-9p shares directories only. Pointing at a file is caught
> early with a clear error and a suggested fix.

---

## ⚙️ Provisioning

`user-data.tpl` is a standard cloud-config file that runs once on first boot.
Re-run it any time with `--reset`.

<details>
<summary><strong>Installing packages</strong></summary>

```yaml
runcmd:
  - apt-get install -y ripgrep fd-find python3-pip
```
</details>

<details>
<summary><strong>Environment variables</strong></summary>

For static values (all sessions including GUI), use `/etc/environment`:

```yaml
write_files:
  - path: /etc/environment
    content: |
      MY_API_KEY="secret"
      RUST_LOG="debug"
```

For shell logic or `export`, use `/etc/profile.d/` (login shells only):

```yaml
write_files:
  - path: /etc/profile.d/vm-env.sh
    permissions: '0644'
    content: |
      export PATH="$HOME/.cargo/bin:$PATH"
```
</details>

<details>
<summary><strong>Template tokens</strong></summary>

These tokens in `user-data.tpl` are substituted at launch time from the config file:

| Token | Source |
|-------|--------|
| `__VM_USER__` | `VM_USER` |
| `__VM_PASSWORD__` | `VM_PASSWORD` |
| `__VM_HOSTNAME__` | `VM_NAME` |
| `__SHARED_MOUNTS__` | auto-generated from `SHARED_FOLDER_N` / `SHARED_MOUNT_N` |
| `__SHARED_MKDIR__` | auto-generated |

</details>

---

## 🔄 Lifecycle

| Command | Effect |
|---------|--------|
| `./launch-vm.sh` | Boot (provision on first run, resume on subsequent) |
| `./launch-vm.sh --reset` | Wipe disk, reprovision on next launch |
| `./build-base-image.sh` | Rebuild base image (all disks become stale — reset each VM after) |
| `Ctrl-A x` | Kill VM from the terminal |
| `Ctrl-A c` | Switch to QEMU monitor |

After a base image rebuild, stale overlays are detected automatically:

```
[FAIL] vm-disk.qcow2 is stale — base.qcow2 was rebuilt after the overlay was created.
       Run: ./launch-vm.sh --reset
```

---

## 🗃️ Project layout

```
qdesk/
├── base.conf                # Base image build settings (shared, safe to commit)
├── base.qcow2               # Built once — shared by all VMs
├── build-base-image.sh
├── launch-vm.sh
├── vm.conf.example          # Copy into a VM directory to get started
├── user-data.tpl.example    # Copy into a VM directory to get started
├── meta-data.example        # Copy into a VM directory to get started
├── research/                # One directory per VM
│   ├── vm.conf              # VM config (gitignored — may contain secrets)
│   ├── user-data.tpl        # Cloud-init template (gitignored)
│   ├── meta-data            # NoCloud metadata (gitignored)
│   ├── disk.qcow2           # Persistent disk — created on first launch
│   └── seed.iso             # Cloud-init ISO — created on first launch
└── .cache/                  # Cached cloud image download
```

---

## 🐛 Troubleshooting

<details>
<summary>SSH times out on first boot</summary>

Cloud-init is still running. Wait 60–90 s and retry, or watch progress
in the SPICE console:

```bash
sudo cloud-init status --wait
```
</details>

<details>
<summary>Shared folder not mounted</summary>

Check the host path exists and is a directory, then inside the VM:

```bash
mount | grep 9p
dmesg | grep 9p
```
</details>

<details>
<summary>Chromium missing</summary>

The snap install can fail if snapd is slow at first boot. SSH in and run:

```bash
sudo snap install chromium
```

To make it permanent, rebuild the base image.
</details>

<details>
<summary>No clipboard</summary>

Check `spice-vdagentd` is running inside the VM:

```bash
systemctl status spice-vdagentd
```

Clipboard only works over the SPICE connection, not over SSH.
</details>

---

<div align="center">

Built through an iterative conversation with **[Claude](https://claude.ai)** by Anthropic —
design, implementation, and documentation written entirely by AI based on requirements and feedback.

*A tool for safely running Claude Code, built by Claude.*

</div>
