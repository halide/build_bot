#!/usr/bin/env bash
set -euo pipefail

# Host setup and upgrade script for a Linux NVIDIA GPU runner machine
# (e.g. linux-worker-1, linux-worker-4).
#
# Re-running this script on an already-provisioned host safely upgrades the
# checkout (when clean), Docker/NVIDIA config, runner container image,
# supervisor virtualenv, and systemd unit, then restarts the service.
#
# Usage:
#   sudo ./install.sh [runner-name]   # defaults to $(hostname -s)
#
# Example:
#   sudo ./install.sh

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
RUNNERS_DIR="$(cd -- "${SCRIPT_DIR}/.." && pwd)"
REPO_DIR="$(cd -- "${RUNNERS_DIR}/.." && pwd)"

RUNNER_NAME="${1:-$(hostname -s)}"
SERVICE_USER="${HALIDE_RUNNER_SERVICE_USER:-halide-runner}"
CONFIG_DIR="/etc/halide-gpu-runner"
STATE_DIR="/var/lib/halide-runner"
IMAGE_NAME="${HALIDE_RUNNER_DOCKER_IMAGE:-halide-gpu-runner:latest}"
# Minimum NVIDIA driver version for CUDA 12.9+ GA (R575 branch on Linux).
MIN_NVIDIA_DRIVER="${MIN_NVIDIA_DRIVER:-575.51.03}"
SYSTEMD_UNIT_PATH="/etc/systemd/system/halide-gpu-runner.service"

fail() {
  echo "error: $*" >&2
  exit 1
}

info() {
  echo "==> $*"
}

if [[ $EUID -ne 0 ]]; then
  fail "Please run this script as root (e.g. sudo $0 [runner-name])."
fi

if [[ -z ${HALIDE_INSTALL_UPDATED:-} && -z ${HALIDE_SKIP_GIT_PULL:-} ]] \
  && command -v git >/dev/null 2>&1 \
  && git -c safe.directory="$REPO_DIR" -C "$REPO_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
  if [[ -z $(git -c safe.directory="$REPO_DIR" -C "$REPO_DIR" status --porcelain) ]] \
    && git -c safe.directory="$REPO_DIR" -C "$REPO_DIR" rev-parse --abbrev-ref --symbolic-full-name '@{u}' >/dev/null 2>&1; then
    before_rev="$(git -c safe.directory="$REPO_DIR" -C "$REPO_DIR" rev-parse HEAD)"
    info "Updating ${REPO_DIR} via git pull --ff-only..."
    git -c safe.directory="$REPO_DIR" -C "$REPO_DIR" pull --ff-only
    after_rev="$(git -c safe.directory="$REPO_DIR" -C "$REPO_DIR" rev-parse HEAD)"
    if [[ $before_rev != "$after_rev" ]]; then
      info "Repository updated (${before_rev:0:7} -> ${after_rev:0:7}); re-running install.sh..."
      export HALIDE_INSTALL_UPDATED=1
      exec "${SCRIPT_DIR}/install.sh" "$@"
    fi
  fi
fi

if [[ -r /etc/os-release ]]; then
  # shellcheck source=/dev/null
  source /etc/os-release
  if [[ ${ID:-} != "ubuntu" || ${VERSION_ID:-} != "24.04" ]]; then
    echo "warning: expected Ubuntu 24.04 LTS, detected ${PRETTY_NAME:-unknown}; continuing anyway" >&2
  fi
fi

##
# 1. Verify NVIDIA GPU and driver version >= R575
##

info "Checking NVIDIA driver via nvidia-smi (minimum ${MIN_NVIDIA_DRIVER})..."
if ! command -v nvidia-smi >/dev/null 2>&1; then
  fail "nvidia-smi not found. Install the NVIDIA R575+ driver first (e.g. nvidia-driver-575-open or newer) and reboot."
fi

driver_version="$(nvidia-smi --query-gpu=driver_version --format=csv,noheader | head -n 1 | tr -d '[:space:]')"
if [[ -z $driver_version ]]; then
  fail "nvidia-smi did not return a driver version; verify the GPU is visible and healthy."
fi

if ! dpkg --compare-versions "$driver_version" ge "$MIN_NVIDIA_DRIVER"; then
  fail "NVIDIA driver ${driver_version} is older than required minimum ${MIN_NVIDIA_DRIVER} (R575+ for CUDA 12.9+)."
fi
info "Detected healthy NVIDIA GPU with driver ${driver_version}."

##
# 2. Install base prerequisites and Docker Engine
##

export DEBIAN_FRONTEND=noninteractive
if ! dpkg -s ca-certificates curl gnupg >/dev/null 2>&1; then
  info "Installing base APT prerequisites..."
  apt-get update
  apt-get install -y --no-install-recommends ca-certificates curl gnupg
fi

if ! command -v docker >/dev/null 2>&1; then
  info "Installing Docker Engine from Docker's official Ubuntu repository..."
  install -m 0755 -d /etc/apt/keyrings
  curl --fail --show-error --silent --location \
    https://download.docker.com/linux/ubuntu/gpg \
    -o /etc/apt/keyrings/docker.asc
  chmod a+r /etc/apt/keyrings/docker.asc

  arch="$(dpkg --print-architecture)"
  codename="${VERSION_CODENAME:-noble}"
  cat >/etc/apt/sources.list.d/docker.list <<EOF
deb [arch=${arch} signed-by=/etc/apt/keyrings/docker.asc] https://download.docker.com/linux/ubuntu ${codename} stable
EOF

  apt-get update
  apt-get install -y --no-install-recommends docker-ce docker-ce-cli containerd.io docker-buildx-plugin
fi

systemctl enable --now docker.service

##
# 3. Install and configure NVIDIA Container Toolkit
##

if ! command -v nvidia-ctk >/dev/null 2>&1; then
  info "Installing NVIDIA Container Toolkit..."
  install -m 0755 -d /usr/share/keyrings
  curl --fail --show-error --silent --location \
    https://nvidia.github.io/libnvidia-container/gpgkey |
    gpg --dearmor -o /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg
  chmod a+r /usr/share/keyrings/nvidia-container-toolkit-keyring.gpg

  curl --fail --show-error --silent --location \
    https://nvidia.github.io/libnvidia-container/stable/deb/nvidia-container-toolkit.list |
    sed 's#deb https://#deb [signed-by=/usr/share/keyrings/nvidia-container-toolkit-keyring.gpg] https://#g' \
      >/etc/apt/sources.list.d/nvidia-container-toolkit.list

  apt-get update
  apt-get install -y --no-install-recommends nvidia-container-toolkit
fi

info "Configuring Docker runtime for NVIDIA Container Toolkit (with cgroupfs driver)..."
daemon_json="/etc/docker/daemon.json"
prev_daemon_json=""
if [[ -f $daemon_json ]]; then
  prev_daemon_json="$(cat "$daemon_json")"
fi

nvidia-ctk runtime configure --runtime=docker

# Use Docker's cgroupfs driver instead of systemd so host systemd daemon-reloads
# do not wipe NVIDIA Container Toolkit device cgroup permissions mid-job
# ("Failed to initialize NVML: Unknown Error").
python3 - "$daemon_json" <<'PY'
import json
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
raw = path.read_text(encoding="utf-8") if path.exists() else ""
data = json.loads(raw) if raw.strip() else {}
exec_opts = [opt for opt in data.get("exec-opts", []) if not str(opt).startswith("native.cgroupdriver=")]
exec_opts.append("native.cgroupdriver=cgroupfs")
data["exec-opts"] = exec_opts
path.write_text(json.dumps(data, indent=4, sort_keys=True) + "\n", encoding="utf-8")
PY

new_daemon_json="$(cat "$daemon_json")"
cgroup_driver="$(docker info --format '{{.CgroupDriver}}' 2>/dev/null || true)"
if [[ $prev_daemon_json != "$new_daemon_json" || $cgroup_driver != "cgroupfs" ]]; then
  info "Restarting docker.service to apply updated ${daemon_json}..."
  systemctl restart docker.service
fi

##
# 4. Install uv to /usr/local/bin
##

if [[ ! -x /usr/local/bin/uv ]]; then
  info "Installing uv to /usr/local/bin..."
  curl --fail --show-error --silent --location https://astral.sh/uv/install.sh | env UV_INSTALL_DIR=/usr/local/bin sh
fi

##
# 5. Create dedicated host supervisor user, state dir, and secret config dir
##

if ! id -u "$SERVICE_USER" >/dev/null 2>&1; then
  info "Creating dedicated system user ${SERVICE_USER}..."
  useradd --system --home-dir "$STATE_DIR" --create-home --shell /usr/sbin/nologin "$SERVICE_USER"
fi
usermod -aG docker "$SERVICE_USER"

install -d -m 0750 -o root -g "$SERVICE_USER" "$CONFIG_DIR"
install -d -m 0750 -o "$SERVICE_USER" -g "$SERVICE_USER" "$STATE_DIR"

if [[ ! -f "${CONFIG_DIR}/runner.env" ]]; then
  info "Writing initial ${CONFIG_DIR}/runner.env (runner name: ${RUNNER_NAME})..."
  sed "s|^HALIDE_RUNNER_NAME=.*|HALIDE_RUNNER_NAME=${RUNNER_NAME}|" \
    "${SCRIPT_DIR}/halide-gpu-runner.env.example" >"${CONFIG_DIR}/runner.env"
  chown "root:${SERVICE_USER}" "${CONFIG_DIR}/runner.env"
  chmod 0640 "${CONFIG_DIR}/runner.env"
else
  info "Keeping existing ${CONFIG_DIR}/runner.env."
fi

##
# 6. Build ephemeral GPU runner Docker image and verify GPU passthrough
##

info "Building runner container image ${IMAGE_NAME}..."
docker build --tag "$IMAGE_NAME" "$SCRIPT_DIR"

info "Verifying NVIDIA GPU passthrough and runtime libraries inside ${IMAGE_NAME}..."
docker run --rm --gpus all --entrypoint bash "$IMAGE_NAME" -c \
  'set -euo pipefail; command -v zstd >/dev/null; nvidia-smi --query-gpu=name,driver_version --format=csv,noheader; test -f /etc/OpenCL/vendors/nvidia.icd; ldconfig -p | grep -q libgomp.so.1; ldconfig -p | grep -q libcudart.so.12; ldconfig -p | grep -q libcublas.so.12; ldconfig -p | grep -q libcublasLt.so.12'

info "Pruning dangling Docker images..."
docker image prune -f >/dev/null || true

##
# 7. Sync lightweight Python supervisor environment
##

info "Syncing supervisor Python environment into ${STATE_DIR}/venv..."
su -s /bin/sh "$SERVICE_USER" -c \
  "HOME='${STATE_DIR}' UV_PROJECT_ENVIRONMENT='${STATE_DIR}/venv' /usr/local/bin/uv sync --directory '${RUNNERS_DIR}' --frozen --no-dev"

##
# 8. Install and enable systemd service
##

info "Installing systemd unit at ${SYSTEMD_UNIT_PATH}..."
sed \
  -e "s|/opt/halide-build-bot/runners|${RUNNERS_DIR}|g" \
  -e "s|User=halide-runner|User=${SERVICE_USER}|g" \
  -e "s|Group=halide-runner|Group=${SERVICE_USER}|g" \
  "${SCRIPT_DIR}/halide-gpu-runner.service" >"$SYSTEMD_UNIT_PATH"
chmod 0644 "$SYSTEMD_UNIT_PATH"

systemctl daemon-reload
systemctl enable halide-gpu-runner.service

key_file="${CONFIG_DIR}/github_app_private_key.pem"
if [[ -f $key_file ]]; then
  info "Private key found at ${key_file}; starting halide-gpu-runner.service..."
  systemctl restart halide-gpu-runner.service
  systemctl --no-pager status halide-gpu-runner.service
else
  cat <<EOF

Setup complete! Next steps to start the runner:
  1. Copy the halide-ci GitHub App PEM key onto this host:
       sudo install -m 0640 -o root -g ${SERVICE_USER} /path/to/github_app_private_key.pem ${key_file}
  2. Review ${CONFIG_DIR}/runner.env (verify HALIDE_RUNNER_NAME=${RUNNER_NAME}).
  3. Start and monitor the supervisor:
       sudo systemctl start halide-gpu-runner.service
       journalctl -u halide-gpu-runner.service -f
EOF
fi
