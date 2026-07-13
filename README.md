# nvidia-proxmox-container-updater

Downloads an NVIDIA driver `.run` file on a Proxmox host and installs it inside one
or more LXC containers (e.g. a Jellyfin container) that share the host's GPU.

The containers are expected to already have GPU passthrough configured (device
cgroup rules / mounts for `/dev/nvidia*`), so only the userspace driver components
are installed there (`--no-kernel-module`). The kernel module itself must be
installed and kept in sync on the Proxmox host separately — **the version running
on the host and the version installed in each container must match exactly**, or
the GPU will stop working inside the containers.

> **Read this before running it.** This script pushes files into containers and
> runs an installer inside them as root. It includes safety checks (below), but
> you are still responsible for picking a real driver version and making sure it
> matches your host, and for reviewing the script before you run something off
> the internet as root on your hypervisor.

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

```
root@pve:~# ./update-nvidia-driver.sh

WARNING: 'nvidia-smi' not found on host — could not verify that the host kernel module matches DRIVER_VERSION=580.159.04.
         Make sure it matches before continuing, or containers will lose GPU access.
Continue anyway? [y/N] y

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
     install).
   - Cleans up the installer file from inside the container.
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
- The downloaded file is a plausible size and looks like an NVIDIA installer
  (guards against NVIDIA returning a small HTML error page for a bad version
  URL and the script happily trying to execute it).

It then prints exactly what it's about to do (driver version + container list)
and asks for confirmation, unless `-y`/`--yes` is passed.

If installation fails on one container, the script reports it and continues
with the rest rather than aborting the whole run; it exits non-zero at the end
if anything failed.

## Requirements

- Run as root on the Proxmox host.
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
