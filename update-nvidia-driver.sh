#!/bin/bash
# =============================================================================
# NVIDIA Driver Updater — download on Proxmox host, install into LXC containers
# =============================================================================
#
# Installs the NVIDIA *userspace* driver components inside one or more LXC
# containers that already have GPU passthrough configured (device cgroup
# rules / mounts for /dev/nvidia*). This script does NOT touch the host's
# kernel module — that must be installed/updated on the host separately, and
# MUST match DRIVER_VERSION exactly, or the GPU will stop working inside the
# containers.
#
# Usage:
#   ./update-nvidia-driver.sh          # asks for confirmation before changing anything
#   ./update-nvidia-driver.sh -y       # skip confirmation prompts (for automation)
set -euo pipefail

# --- CONFIGURE THESE ---
CONTAINER_IDS=(100)                             # LXC container ID(s) to update
DRIVER_VERSION="580.159.04"                      # NVIDIA driver version to install
DRIVER_DIR="/root"                               # Where to store the downloaded driver on the host
# -----------------------

ASSUME_YES=0
for arg in "$@"; do
  case "$arg" in
    -y|--yes) ASSUME_YES=1 ;;
    -h|--help)
      echo "Usage: $0 [-y|--yes]"
      exit 0
      ;;
  esac
done

confirm() {
  if [ "${ASSUME_YES}" -eq 1 ]; then
    return 0
  fi
  read -r -p "$1 [y/N] " reply
  case "$reply" in
    [yY]|[yY][eE][sS]) return 0 ;;
    *) return 1 ;;
  esac
}

# --- Preflight checks ---

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: must be run as root on the Proxmox host." >&2
  exit 1
fi

if ! command -v pct >/dev/null 2>&1; then
  echo "ERROR: 'pct' command not found. Run this on the Proxmox VE host, not inside a container or VM." >&2
  exit 1
fi

# Some Proxmox/LXC versions print a harmless "lxc.cgroup.devices.allow is
# deprecated" warning on every pct call. Filter just that line so it doesn't
# drown out real output, without touching pct's exit status.
pct() {
  command pct "$@" 2> >(grep -Ev 'lxc\.cgroup\.devices\.allow is deprecated' >&2)
}

if ! [[ "${DRIVER_VERSION}" =~ ^[0-9]+(\.[0-9]+)+$ ]]; then
  echo "ERROR: DRIVER_VERSION ('${DRIVER_VERSION}') doesn't look like a valid version number. Edit the config section at the top of this script." >&2
  exit 1
fi

if [ "${#CONTAINER_IDS[@]}" -eq 0 ]; then
  echo "ERROR: CONTAINER_IDS is empty. Add at least one LXC container ID to the config section." >&2
  exit 1
fi

declare -A CONTAINER_NAMES

for CID in "${CONTAINER_IDS[@]}"; do
  if ! [[ "${CID}" =~ ^[0-9]+$ ]]; then
    echo "ERROR: '${CID}' in CONTAINER_IDS is not a valid container ID." >&2
    exit 1
  fi
  if ! pct status "${CID}" >/dev/null 2>&1; then
    echo "ERROR: container ${CID} does not exist (checked with 'pct status ${CID}')." >&2
    exit 1
  fi
  if ! pct status "${CID}" | grep -q "status: running"; then
    echo "ERROR: container ${CID} is not running. Start it first with 'pct start ${CID}'." >&2
    exit 1
  fi
  CONTAINER_NAMES["${CID}"]="$(pct config "${CID}" | sed -n 's/^hostname: //p')"
done

container_label() {
  local cid="$1" name="${CONTAINER_NAMES[$1]:-}"
  if [ -n "${name}" ]; then
    echo "${cid} (${name})"
  else
    echo "${cid}"
  fi
}

CONTAINER_LABELS=()
for CID in "${CONTAINER_IDS[@]}"; do
  CONTAINER_LABELS+=("$(container_label "${CID}")")
done

# Warn (don't silently proceed) if the host's kernel module doesn't match the
# version we're about to install as userspace-only inside the containers.
if command -v nvidia-smi >/dev/null 2>&1; then
  HOST_VERSION="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader | head -n1)"
  if [ "${HOST_VERSION}" != "${DRIVER_VERSION}" ]; then
    echo "WARNING: host NVIDIA kernel module reports version ${HOST_VERSION}, but DRIVER_VERSION is set to ${DRIVER_VERSION}."
    echo "         The in-container userspace driver must match the host kernel module version exactly,"
    echo "         otherwise the GPU will stop working inside the containers (nvidia-smi will fail there)."
    if ! confirm "Continue anyway?"; then
      echo "Aborted."
      exit 1
    fi
  fi
else
  echo "WARNING: 'nvidia-smi' not found on host — could not verify that the host kernel module matches DRIVER_VERSION=${DRIVER_VERSION}."
  echo "         Make sure it matches before continuing, or containers will lose GPU access."
  if ! confirm "Continue anyway?"; then
    echo "Aborted."
    exit 1
  fi
fi

# /dev/nvidia-uvm is only created on first CUDA use unless the boot setup in the
# README is in place. Running containers already had it when they started, but
# a container started after a reboot without it would fail to start.
if command -v nvidia-smi >/dev/null 2>&1 && [ ! -c /dev/nvidia-uvm ]; then
  echo "WARNING: /dev/nvidia-uvm does not exist on the host. Containers that pass it through won't start"
  echo "         after the next reboot. Create it now with 'nvidia-modprobe -u -c=0' and make it permanent"
  echo "         with the boot setup in the README ('Make sure the device nodes exist at boot')."
fi

echo ""
echo "About to install NVIDIA driver ${DRIVER_VERSION} (userspace only) into container(s): ${CONTAINER_LABELS[*]}"
if ! confirm "Proceed?"; then
  echo "Aborted."
  exit 1
fi

DRIVER_FILE="${DRIVER_DIR}/NVIDIA-Linux-x86_64-${DRIVER_VERSION}.run"
DRIVER_URL="https://us.download.nvidia.com/XFree86/Linux-x86_64/${DRIVER_VERSION}/NVIDIA-Linux-x86_64-${DRIVER_VERSION}.run"

if [ ! -f "${DRIVER_FILE}" ]; then
  echo "==> Downloading NVIDIA driver ${DRIVER_VERSION}..."
  TMP_FILE="$(mktemp "${DRIVER_DIR}/.nvidia-driver-download.XXXXXX")"
  trap 'rm -f "${TMP_FILE}"' EXIT

  if ! curl -fL --retry 3 -o "${TMP_FILE}" "${DRIVER_URL}"; then
    echo "ERROR: failed to download driver from ${DRIVER_URL}" >&2
    echo "       Double-check that DRIVER_VERSION=${DRIVER_VERSION} is a real, published NVIDIA driver version." >&2
    exit 1
  fi

  # NVIDIA .run installers are hundreds of MB. A small file usually means
  # NVIDIA served an HTML error page for a bad/unpublished version string.
  FILE_SIZE=$(stat -c%s "${TMP_FILE}")
  if [ "${FILE_SIZE}" -lt 10000000 ]; then
    echo "ERROR: downloaded file is only ${FILE_SIZE} bytes — that's not a valid NVIDIA installer." >&2
    echo "       Check that ${DRIVER_URL} actually exists." >&2
    exit 1
  fi
  if ! head -c 200 "${TMP_FILE}" | grep -qE "makeself|NVIDIA"; then
    echo "ERROR: downloaded file doesn't look like an NVIDIA installer." >&2
    exit 1
  fi

  mv "${TMP_FILE}" "${DRIVER_FILE}"
  chmod +x "${DRIVER_FILE}"
  trap - EXIT
else
  echo "==> Driver ${DRIVER_VERSION} already present at ${DRIVER_FILE}, skipping download."
fi

FAILED_CONTAINERS=()

for CID in "${CONTAINER_IDS[@]}"; do
  LABEL="$(container_label "${CID}")"
  echo ""
  echo "=== Container ${LABEL} ==="
  CONTAINER_PATH="/tmp/$(basename "${DRIVER_FILE}")"

  echo "==> Pushing driver into LXC container ${LABEL}..."
  if ! pct push "${CID}" "${DRIVER_FILE}" "${CONTAINER_PATH}"; then
    echo "ERROR: failed to push driver into container ${LABEL}." >&2
    FAILED_CONTAINERS+=("${LABEL}")
    continue
  fi

  # Checked explicitly: under `set -e` an unchecked failure here would abort
  # the whole run instead of moving on to the next container.
  echo "==> Setting executable permission inside container..."
  if ! pct exec "${CID}" -- chmod +x "${CONTAINER_PATH}"; then
    echo "ERROR: could not make the installer executable in container ${LABEL}." >&2
    FAILED_CONTAINERS+=("${LABEL}")
    pct exec "${CID}" -- rm -f "${CONTAINER_PATH}" || true
    continue
  fi

  echo "==> Running driver installer inside container..."
  # Containers run headless (no X server, no pkg-config/X SDK), so the
  # installer can't query X paths and warns that it guessed them. Pass the
  # standard paths explicitly to skip the guess and the warning.
  if ! pct exec "${CID}" -- bash "${CONTAINER_PATH}" --no-kernel-module -s \
      --x-prefix=/usr --x-library-path=/usr/lib --x-module-path=/usr/lib/xorg/modules; then
    echo "ERROR: driver installation failed in container ${LABEL}." >&2
    FAILED_CONTAINERS+=("${LABEL}")
    pct exec "${CID}" -- rm -f "${CONTAINER_PATH}" || true
    continue
  fi

  # The driver is installed at this point: a leftover file in /tmp is not a
  # reason to stop or to report the container as failed.
  echo "==> Cleaning up..."
  if ! pct exec "${CID}" -- rm -f "${CONTAINER_PATH}"; then
    echo "WARNING: could not remove ${CONTAINER_PATH} from container ${LABEL}; delete it by hand." >&2
  fi

  # A successful install doesn't prove the GPU works: a host/container version
  # mismatch or broken passthrough only shows up when the driver is used.
  # nvidia-smi prints some errors on stdout, so show its output on failure.
  echo "==> Verifying GPU access inside container..."
  if ! GPU_INFO="$(pct exec "${CID}" -- nvidia-smi --query-gpu=name,driver_version --format=csv,noheader)"; then
    echo "ERROR: driver installed, but nvidia-smi failed in container ${LABEL}:" >&2
    echo "       ${GPU_INFO:-(no output)}" >&2
    echo "       Check that the host driver is also ${DRIVER_VERSION} and that GPU passthrough is configured." >&2
    FAILED_CONTAINERS+=("${LABEL}")
    continue
  fi
  echo "${GPU_INFO}"

  # nvidia-smi works without /dev/nvidia-uvm, but CUDA (NVENC/NVDEC, LLM
  # engines) does not. Missing here means the container config lacks the devN:
  # entry for it. A warning, not a failure: the driver itself is fine.
  if ! pct exec "${CID}" -- test -c /dev/nvidia-uvm; then
    echo "WARNING: /dev/nvidia-uvm is missing in container ${LABEL}: CUDA will not work there." >&2
    echo "         Add it to /etc/pve/lxc/${CID}.conf (see 'Pass the devices into the container' in the README)." >&2
  fi

  echo "✓ Container ${LABEL} updated to driver ${DRIVER_VERSION}."
done

echo ""
if [ "${#FAILED_CONTAINERS[@]}" -eq 0 ]; then
  echo "✓ Done! Driver ${DRIVER_VERSION} installed in container(s): ${CONTAINER_LABELS[*]}"
else
  echo "✗ Completed with errors. Failed container(s): ${FAILED_CONTAINERS[*]}"
  exit 1
fi
