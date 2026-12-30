# nvidia-proxmox-container-updater

Downloads an NVIDIA driver `.run` file on a Proxmox host and installs it inside one
or more LXC containers (e.g. a Jellyfin container) that share the host's GPU.

The containers are expected to already have GPU passthrough configured (see
[Setting up GPU passthrough](#setting-up-gpu-passthrough-proxmox-ve-92)), so only the userspace driver components
are installed there (`--no-kernel-module`). The kernel module itself must be
installed and kept in sync on the Proxmox host separately — **the version running
on the host and the version installed in each container must match exactly**, or
the GPU will stop working inside the containers.

> **Read this before running it.** This script pushes files into containers and
> runs an installer inside them as root. It includes safety checks (below), but
> you are still responsible for picking a real driver version and making sure it
> matches your host, and for reviewing the script before you run something off
> the internet as root on your hypervisor.

## Setting up GPU passthrough (Proxmox VE 9.2)

One-time setup, done before the first run of the script. Works for both
privileged and unprivileged containers.

### 1. Install the NVIDIA driver on the host

Install the kernel headers and build tools, and blacklist the open-source
`nouveau` driver so it doesn't grab the GPU first:

```bash
apt install proxmox-default-headers build-essential dkms
cat > /etc/modprobe.d/blacklist-nouveau.conf <<'EOF'
blacklist nouveau
options nouveau modeset=0
EOF
update-initramfs -u -k all
reboot
```

Then install the driver with DKMS, so the kernel module is rebuilt
automatically when Proxmox updates the kernel:

```bash
./NVIDIA-Linux-x86_64-<version>.run --dkms
nvidia-smi   # should list your GPU
```

Note the version you installed. It is the `DRIVER_VERSION` the script needs.

### 2. Make sure the device nodes exist at boot

A container with passthrough devices **won't start** if one of those device
files is missing on the host. `/dev/nvidia-uvm` (needed for CUDA/NVENC) is
normally only created the first time something uses CUDA, so load the modules
at boot and create the nodes with a udev rule:

```bash
cat > /etc/modules-load.d/nvidia.conf <<'EOF'
nvidia
nvidia_uvm
EOF

cat > /etc/udev/rules.d/70-nvidia.rules <<'EOF'
KERNEL=="nvidia", RUN+="/bin/bash -c '/usr/bin/nvidia-smi -L && /bin/chmod 0666 /dev/nvidia*'"
KERNEL=="nvidia_uvm", RUN+="/bin/bash -c '/usr/bin/nvidia-modprobe -c0 -u && /bin/chmod 0666 /dev/nvidia-uvm*'"
EOF
```

Reboot and check:

```bash
ls -l /dev/nvidia*
# expect: /dev/nvidia0  /dev/nvidiactl  /dev/nvidia-uvm  /dev/nvidia-uvm-tools
```

### 3. Pass the devices into the container

Use Proxmox's built-in device passthrough (`devN:`), either in the web UI under
**Container → Resources → Add → Device Passthrough**, or from the shell
(replace `100` with your container ID):

```bash
pct stop 100
pct set 100 \
  --dev0 /dev/nvidia0,mode=0666 \
  --dev1 /dev/nvidiactl,mode=0666 \
  --dev2 /dev/nvidia-uvm,mode=0666 \
  --dev3 /dev/nvidia-uvm-tools,mode=0666
pct start 100
```

If the container already uses some `devN` slots (e.g. `/dev/dri` for an
iGPU), pick free numbers instead — check with `pct config 100 | grep ^dev`.

`/dev/nvidia-caps/*` is only needed for MIG (splitting one GPU into several
virtual ones) and can be left out.

> **Migrating from `lxc.cgroup.devices.allow` / `lxc.mount.entry`?** Many older
> guides and helper scripts add lines like these to `/etc/pve/lxc/<id>.conf`:
>
> ```
> lxc.cgroup.devices.allow: c 195:* rwm
> lxc.cgroup.devices.allow: c 234:* rwm
> lxc.mount.entry: /dev/nvidia0 dev/nvidia0 none bind,optional,create=file
> ```
>
> Remove them and use `devN:` instead. `lxc.cgroup.*` is the cgroup v1 key and
> does nothing on Proxmox 9 (it only prints `lxc.cgroup.devices.allow is
> deprecated` on every `pct` call), and the major numbers for `nvidia-uvm` and
> `nvidia-caps` are assigned dynamically, so hardcoded ones go stale after a
> driver update or reboot. `devN:` passes the device itself and doesn't
> depend on them. Back up the config first:
> `cp /etc/pve/lxc/100.conf /root/100.conf.bak`.

### 4. Install the userspace driver in the container

That's what this script does — configure it as described in [Usage](#usage)
and run it. Afterwards, verify:

```bash
pct exec 100 -- nvidia-smi
```

It should show the same GPU and driver version as on the host. In Jellyfin,
enable **NVIDIA NVENC** under *Dashboard → Playback → Transcoding* and play
something that forces a transcode; while it plays, `nvidia-smi` on the host
should list an `ffmpeg` process.

## Usage

1. Edit the config section at the top of `update-nvidia-driver.sh`:

   ```bash
   CONTAINER_IDS=(100)           # LXC container ID(s) to update
   DRIVER_VERSION="580.159.04"   # NVIDIA driver version to install
   DRIVER_DIR="/root"            # Where to store the downloaded driver on the host
   ```

   To update several containers in one run, list all their IDs:

   ```bash
   CONTAINER_IDS=(100 101 105)
   ```

2. Run the script **on the Proxmox host** as root:

   ```bash
   ./update-nvidia-driver.sh
   ```

   It will show what it's about to do and ask for confirmation before changing
   anything. Pass `-y` / `--yes` to skip the prompts (e.g. for automation):

   ```bash
   ./update-nvidia-driver.sh -y
   ```

## Example run

Installer output is shortened here.

```
root@pve:~# ./update-nvidia-driver.sh

About to install NVIDIA driver 580.159.04 (userspace only) into container(s): 100 (jellyfin)
Proceed? [y/N] y
==> Driver 580.159.04 already present at /root/NVIDIA-Linux-x86_64-580.159.04.run, skipping download.

=== Container 100 (jellyfin) ===
==> Pushing driver into LXC container 100 (jellyfin)...
==> Setting executable permission inside container...
==> Running driver installer inside container...
Verifying archive integrity... OK
Uncompressing NVIDIA Accelerated Graphics Driver for Linux-x86_64 580.159.04.....
==> Cleaning up...
==> Verifying GPU access inside container...
NVIDIA GeForce RTX 2070 SUPER, 580.159.04
✓ Container 100 (jellyfin) updated to driver 580.159.04.

✓ Done! Driver 580.159.04 installed in container(s): 100 (jellyfin)
```

## What it does

1. Runs preflight checks (see below).
2. Downloads `NVIDIA-Linux-x86_64-<DRIVER_VERSION>.run` from NVIDIA into
   `DRIVER_DIR` on the host, if it isn't already there, and sanity-checks the
   download.
3. For each container ID in `CONTAINER_IDS`:
   - Pushes the file into the container with `pct push`.
   - Makes it executable inside the container.
   - Runs the installer with `--no-kernel-module -s` (silent, userspace-only
     install), passing the standard X library/module paths explicitly since
     headless containers can't report them.
   - Cleans up the installer file from inside the container.
   - Runs `nvidia-smi` inside the container to verify the GPU responds; if it
     doesn't, the container is reported as failed.
   - Checks that `/dev/nvidia-uvm` exists inside the container and warns if
     not: `nvidia-smi` works without it, but CUDA (NVENC/NVDEC) doesn't.
4. Prints a summary; exits non-zero if any container failed.

## Safety checks

Before touching anything, the script verifies:

- It's running as root and on an actual Proxmox host (`pct` is available).
- `DRIVER_VERSION` looks like a real version string (catches leftover
  placeholders/typos).
- Every ID in `CONTAINER_IDS` refers to a container that exists and is running.
- If `nvidia-smi` is available on the host, its reported driver version is
  compared against `DRIVER_VERSION` — a mismatch prompts a confirmation instead
  of silently installing a version that won't match the host kernel module.
- If the host has an NVIDIA driver but no `/dev/nvidia-uvm`, it warns: containers
  that pass it through won't start after the next reboot (see
  [Make sure the device nodes exist at boot](#2-make-sure-the-device-nodes-exist-at-boot)).
- The downloaded file is a plausible size and looks like an NVIDIA installer
  (guards against NVIDIA returning a small HTML error page for a bad version
  URL and the script happily trying to execute it).

It then prints exactly what it's about to do (driver version + container list)
and asks for confirmation, unless `-y`/`--yes` is passed.

If any step fails on one container (making the installer executable, the
installation, or the GPU check), the script reports it and continues with the
rest rather than aborting the whole run; it exits non-zero at the end if
anything failed. Failing to delete the installer from the container afterwards
is only a warning, since the driver is already installed by then.

## Requirements

- Run as root on the Proxmox host.
- GPU passthrough set up for each container (see
  [Setting up GPU passthrough](#setting-up-gpu-passthrough-proxmox-ve-92)).
- The host's installed NVIDIA kernel module version must match `DRIVER_VERSION`.
- Each container in `CONTAINER_IDS` must exist and be running when the script
  executes.

## Disclaimer

This script runs as root on your Proxmox host and modifies containers. It's
provided as-is, with no warranty. Read it before you run it. You are
responsible for verifying the driver version, backing up/snapshotting your
containers, and anything that happens to your Proxmox install as a result of
using this — I am not liable for broken containers, lost GPU passthrough, or
any other damage.

## License

MIT — see [LICENSE](LICENSE).
