# Halide Self-Hosted Ephemeral GPU Runners

This directory contains the host supervisor, container image, provisioning scripts, and operational runbooks for Halide's self-hosted GitHub Actions GPU test runners.

## Architecture Overview

These machines exist exclusively for **GPU test execution**: workflows build Halide and its `Halide_GPUTests` bundle on GitHub-hosted runners, upload the pre-built test bundle as an artifact, and dispatch GPU test jobs to these hosts to download the bundle and run `ctest`.

- **Concurrency:** Strictly **1 runner instance per physical GPU host** to guarantee exclusive GPU memory and reproducible performance-test timing.
- **Ephemeral lifecycle:** A thin Python supervisor (`runners/supervisor/`) runs on the host and loops forever:
  1. Verifies GPU health and NVIDIA driver floor via `nvidia-smi` (exponentially backing off if the GPU is wedged or fallen off the bus, so a broken host never drains queued PRs).
  2. Authenticates as the `halide-ci` GitHub App (`client_id = Iv23licXRWCliqhA0UNM`, `installation_id = 114824380`) using a host-only PEM key and calls `POST /orgs/{org}/actions/runners/generate-jitconfig` (or `/repos/{owner}/{repo}/...`) to mint a single-use `encoded_jit_config` (implicitly `--ephemeral`).
  3. Launches a fresh, single-job runner:
     - **Linux (`linux-docker`):** `docker run --rm --init --gpus all ... halide-gpu-runner:latest` (container is completely destroyed on exit).
     - **Windows (`windows-native`):** wipes `_work` and the dedicated temp staging directory, launches `run.cmd --jitconfig ...` inside an interactive user session, and wipes `_work` + temp again on exit.
  4. On runner failure, re-checks `nvidia-smi` immediately and applies exponential backoff before retrying.

### Target Fleet & Labels

| Physical Host | OS | Runner Base Name (default: hostname) | Labels (`runs-on`) |
|---|---|---|---|
| `linux-worker-1` | Ubuntu 24.04 LTS (x86-64) | `linux-worker-1` | `self-hosted`, `linux`, `x64`, `gpu`, `nvidia`, `sm80`* |
| `linux-worker-4` | Ubuntu 24.04 LTS (x86-64) | `linux-worker-4` | `self-hosted`, `linux`, `x64`, `gpu`, `nvidia`, `sm80`* |
| `win-worker-3` | Windows 11 / Server (x86-64) | `win-worker-3` | `self-hosted`, `windows`, `x64`, `gpu`, `nvidia`, `d3d12`, `vulkan` |
| `win-worker-4` | Windows 11 / Server (x86-64) | `win-worker-4` | `self-hosted`, `windows`, `x64`, `gpu`, `nvidia`, `d3d12`, `vulkan`, `sm80`* |

> \* Capability labels like `sm80` are detected dynamically via `nvidia-smi --query-gpu=compute_cap` (applied automatically whenever all detected GPUs have CUDA compute capability >= 8.0) rather than hardcoded per host.
>
> Each ephemeral registration appends an 8-character random hex suffix (for example `win-worker-3-a1b2c3d4`) to avoid HTTP 422 name collisions while GitHub finishes tearing down the previous ephemeral runner. Jobs always target labels, never individual runner names.

---

## Dependency Inventory (Bare OS to Ready Runner)

### Intentionally NOT Installed

Inside the runner execution environment there are **no**:
- C/C++ compilers (`gcc`, `clang`, MSVC, Visual Studio)
- LLVM toolchains
- `vcpkg` or build-time development headers
- Python test stacks
- Halide source checkouts (on Linux, `git` is also omitted from the job container; on Windows, `Git.Git` may be installed on the host to manage `C:\build_bot`)

### Linux Host & Container Inventory

**Host (Ubuntu 24.04 LTS):**
- NVIDIA Linux x86-64 driver **R575+** (`>= 575.51.03` for native CUDA 12.9+ GA compatibility) with working `nvidia-smi`
- Docker Engine (`docker-ce`, `docker-ce-cli`, `containerd.io`, `docker-buildx-plugin`)
- NVIDIA Container Toolkit (`nvidia-container-toolkit`, configured via `nvidia-ctk runtime configure --runtime=docker`)
- `uv` (`/usr/local/bin/uv`) — runs the lightweight Python supervisor (`pyjwt[crypto]` + `requests`, locked in `runners/uv.lock`)
- `systemd` unit `halide-gpu-runner.service` running as unprivileged system user `halide-runner` (member of `docker` group)
- Host-only `halide-ci` PEM private key at `/etc/halide-gpu-runner/github_app_private_key.pem` (`root:halide-runner`, mode `0640`)

**Container (`runners/linux/Dockerfile`, base `ubuntu:24.04`):**
- `ca-certificates`, `curl`, `tar`, `xz-utils`, `zstd` — artifact download & archive extraction
- `cmake` — provides `ctest`
- Pinned CUDA 12.9.1 runtime shared libraries (`libcudart.so.12`, `libcublas.so.12`, `libcublasLt.so.12`) in `/usr/local/lib` (SHA-256 verified from NVIDIA's redistributable archives; no compilers, headers, or static archives)
- `libgomp1` — OpenMP runtime linked by `apps/blur`
- `libpng16-16t64`, `libjpeg-turbo8` — runtime image I/O libraries linked by Halide tests
- `ocl-icd-libopencl1` (+ `/etc/OpenCL/vendors/nvidia.icd`), `libvulkan1` — OpenCL & Vulkan ICD loaders (NVIDIA driver libraries injected at runtime by NVIDIA Container Toolkit via `NVIDIA_DRIVER_CAPABILITIES=compute,utility,graphics`)
- `libicu74`, `libkrb5-3`, `liblttng-ust1t64`, `libssl3t64`, `zlib1g` — .NET runtime libraries required by `actions/runner` on Ubuntu 24.04
- Official `actions/runner` Linux x64 release archive (pinned version & SHA-256 verified at build time), run as non-root user `runner`

### Windows Host Inventory

**Host (Windows 11 or Windows Server x86-64):**
- NVIDIA Windows x86-64 display driver **R575+** (`>= 576.02` for native CUDA 12.9+ GA compatibility; supplies `nvcuda.dll`, `OpenCL.dll`, `vulkan-1.dll`, and WDDM D3D12 driver) with working `nvidia-smi`
- Pinned CUDA 12.9.1 runtime DLLs (`cudart64_12.dll`, `cublas64_12.dll`, `cublasLt64_12.dll`) in `C:\ProgramData\halide-gpu-runner\cuda-12.9\bin` (SHA-256 verified by `install.ps1` and added to Machine `PATH`)
- `Microsoft.VCRedist.2015+.x64` (Visual C++ 2022 Redistributable x64, via `winget-packages.json`)
- `Kitware.CMake` (provides `ctest`, via `winget-packages.json`)
- `uv` (`C:\Program Files\uv\uv.exe`) — runs the lightweight Python supervisor (`pyjwt[crypto]` + `requests`, locked in `runners/uv.lock`)
- Official `actions/runner` Windows x64 zip archive (pinned version & SHA-256 verified in `install.ps1`) extracted to `C:\actions-runner`
- Windows Error Reporting UI dialogs disabled (`DontShowUI = 1` under HKCU and HKLM)
- Dedicated unprivileged local user (e.g. `halide-runner`, **not** in `Administrators`) with interactive auto-logon enabled
- Host-only `halide-ci` PEM private key at `C:\halide-runner-secrets\github_app_private_key.pem` (ACLs restricted to `Administrators`, `SYSTEM`, and `halide-runner` read-only)
- Interactive logon Scheduled Task `HalideGPURunnerSupervisor` (`LogonType = Interactive`, `RunLevel = Limited`)

---

## GitHub Security Prerequisites

Complete these checks in GitHub **before** bringing any self-hosted GPU runner online:

### 1. Fork Pull Request Approval Policy (Mandatory)

In `https://github.com/halide/Halide/settings/actions`:
- Under **Fork pull request workflows from outside collaborators**, select:
  **"Require approval for all outside collaborators"**
- Never allow unapproved fork PRs to execute on self-hosted runners (even ephemeral ones).

### 2. `halide-ci` GitHub App Permissions

The supervisor reuses the existing `halide-ci` GitHub App (`client_id = Iv23licXRWCliqhA0UNM`, `installation_id = 114824380`) already used by Buildbot for Checks API reporting.

Grant the App permission for `generate-jitconfig` in the `halide-ci` App settings (and accept the updated permissions on the `halide` org installation):

- **Organization-scoped runners (default: `--org halide` -> `POST /orgs/halide/actions/runners/generate-jitconfig`):**
  - Requires **Organization permissions -> Self-hosted runners: Read and write** (avoids granting broader repository `Administration: write`).
  - Scope the `halide` org's **Default** runner group (`runner_group_id = 1`, or a dedicated group configured via `HALIDE_RUNNER_GROUP_ID`) exclusively to **`halide/Halide`**.
- **Repository-scoped runners (optional: clear `HALIDE_RUNNER_ORG` / pass `-Org ""` -> `POST /repos/halide/Halide/actions/runners/generate-jitconfig`):**
  - Requires **Repository permissions -> Administration: Read and write** (GitHub maps repository-level self-hosted runner endpoints to the repository `Administration` permission).

### 3. Runner Group & Labels

- Scope the `halide` org's runner group (`runner_group_id = 1` by default) exclusively to **`halide/Halide`** so no other repository in the organization can dispatch jobs to these GPU machines.

### 4. Credential Boundary

```text
Host (root / halide-runner service user)
├── /etc/halide-gpu-runner/github_app_private_key.pem   <-- NEVER mounted into Docker
└── python -m supervisor
      ├── 1. nvidia-smi health check
      ├── 2. RS256 JWT -> installation token -> POST .../generate-jitconfig
      └── 3. docker run --rm --init --gpus all \
               -e NVIDIA_DRIVER_CAPABILITIES=compute,utility,graphics \
               -e ACTIONS_RUNNER_INPUT_JITCONFIG \      <-- passed via subprocess env, NOT argv
               halide-gpu-runner:latest
                 └── Container (non-root user `runner`, NO secrets, NO host mounts)
                       └── entrypoint.sh -> unset env -> exec ./run.sh --jitconfig ...
```

- On Linux, the PEM private key is never mounted into the container, and `LinuxDockerExecutor` refuses to launch if any extra Docker argument references the key file.
- On both Linux and Windows, all `HALIDE_RUNNER_*` environment variables are stripped from the runner child process environment.
- On Windows, restrict ACLs on `C:\halide-runner-secrets` (ideally run the supervisor under a separate host-only account or verify that untrusted PRs are gated by the outside-collaborator approval policy above, since Windows native runners share the interactive user account).

---

## Linux Spin-Up (Ubuntu 24.04 LTS)

### 1. Re-image and Install the NVIDIA Driver (R575+)

Start from a clean Ubuntu 24.04 LTS Server installation and install the NVIDIA R575+ driver:

```bash
sudo apt-get update
sudo apt-get install -y ubuntu-drivers-common
# Install R575+ driver (e.g. nvidia-driver-575-open or newer available for your GPU)
sudo apt-get install -y nvidia-driver-575-open
sudo reboot
```

After reboot, verify the driver version is `>= 575.51.03`:

```bash
nvidia-smi
nvidia-smi --query-gpu=name,driver_version,memory.total --format=csv,noheader
```

### 2. Clone `halide/build_bot` and Run `install.sh`

```bash
sudo git clone https://github.com/halide/build_bot.git /opt/halide-build-bot
cd /opt/halide-build-bot/runners/linux
sudo ./install.sh    # defaults to $(hostname -s), e.g. linux-worker-1
```

`install.sh` verifies the NVIDIA driver floor, installs Docker Engine, NVIDIA Container Toolkit, and `uv`, creates the `halide-runner` service user, builds `halide-gpu-runner:latest`, verifies GPU passthrough inside the container, syncs the supervisor virtualenv into `/var/lib/halide-runner/venv`, and installs/enables `halide-gpu-runner.service`.

### 3. Install the `halide-ci` Private Key and Start the Service

Copy the PEM key securely to the host (for example via `scp` from a maintainer workstation, then delete the temporary copy):

```bash
sudo install -m 0640 -o root -g halide-runner /tmp/github_app_private_key.pem \
  /etc/halide-gpu-runner/github_app_private_key.pem
rm -f /tmp/github_app_private_key.pem
```

Inspect `/etc/halide-gpu-runner/runner.env` to confirm `HALIDE_RUNNER_NAME`, `HALIDE_RUNNER_LABELS`, and `HALIDE_RUNNER_REPO`, then start the service:

```bash
sudo systemctl start halide-gpu-runner.service
sudo systemctl status halide-gpu-runner.service
journalctl -u halide-gpu-runner.service -f
```

### 4. Verify End-to-End

1. Confirm the journal logs:
   - `GPU healthy: ...`
   - `Minted ephemeral JIT config for runner linux-worker-1-xxxxxxxx (id=..., labels=self-hosted,linux,x64,gpu,nvidia)`
   - `Starting ephemeral runner container halide-gpu-runner-linux-worker-1-xxxxxxxx`
2. In GitHub (`https://github.com/halide/Halide/settings/actions/runners`), confirm `linux-worker-1-xxxxxxxx` appears as **Idle** with labels `self-hosted`, `linux`, `x64`, `gpu`, `nvidia`.
3. Verify the container image has no build tools and working GPU libraries:
   ```bash
   docker run --rm --gpus all --entrypoint bash halide-gpu-runner:latest -c \
     'ctest --version && nvidia-smi --query-gpu=name,driver_version --format=csv,noheader && ! command -v gcc'
   ```

### 5. Upgrading the Runner Host & Container Image

Re-running `install.sh` on an already-provisioned host is idempotent and upgrades the checkout (when clean via `git pull --ff-only`), Docker/NVIDIA config, `halide-gpu-runner:latest` image, supervisor virtualenv, and systemd unit, then restarts the service:

```bash
sudo /opt/halide-build-bot/runners/linux/install.sh
```

*(When GitHub requires a newer `actions/runner` version, bump `RUNNER_VERSION` and `RUNNER_SHA256` in `runners/linux/Dockerfile` and `runners/windows/install.ps1` first, then run `install.sh` on each Linux host.)*

---

## Windows Spin-Up (Windows 11 / Windows Server)

Because Windows **Session 0** (Windows Services and non-interactive S4U scheduled tasks) isolates processes from WDDM graphics adapters, D3D12, Vulkan, and OpenCL GPU tests **must** run inside an **interactive desktop logon session (Session 1+)**. `install.ps1` automates creating the unprivileged `halide-runner` local account, configuring LSA-encrypted interactive auto-logon via Sysinternals `Autologon64.exe`, disabling AC sleep/hibernation/display-off (`powercfg`), and registering the interactive Scheduled Task.

### 1. Install Windows 11 (Clean Image)

1. Install Windows 11 (Home, Pro, or Server x86-64).
   - **Computer name:** Set the hostname during setup (e.g. `win-worker-3` or `win-worker-4`), or rename afterward in an elevated PowerShell (`Rename-Computer -NewName "win-worker-3"`) and reboot before running `install.ps1`.
   - **Local admin account (no Microsoft Account):** At the *"Unlock your Microsoft experience"* / Microsoft account sign-in screen, press **`Shift+F10`**, run **`start ms-cxh:localonly`**, and create the local administrator account **`halide-admin`** (do **not** name this account `halide-runner`; `install.ps1` creates the separate unprivileged `halide-runner` account).
2. Run **Windows Update** until current, and install **Chrome** + **Chrome Remote Desktop** for remote administration and file transfer.

### 2. Install NVIDIA Drivers (R575+) and Reboot

1. Install the **NVIDIA Windows x86-64 display driver R575+** (`>= 576.02`) — display driver only, no CUDA Toolkit needed.
2. **Reboot**, then confirm `nvidia-smi` works in PowerShell:
   ```powershell
   nvidia-smi --query-gpu=name,driver_version,memory.total --format=csv,noheader
   ```

### 3. Clone `halide/build_bot` to `C:\build_bot`

In an elevated PowerShell as `halide-admin`:

```powershell
winget install -h Git.Git --accept-package-agreements --accept-source-agreements
```

Open a **new** elevated PowerShell window (so `git` is on `PATH`) and clone `build_bot`:

```powershell
git clone https://github.com/halide/build_bot C:\build_bot
```

*(Alternatively, if you prefer not to install Git, download and extract the repository archive from GitHub into `C:\build_bot`.)*

### 4. Transfer the Private Key and Run `install.ps1`

1. Transfer the `halide-ci` GitHub App PEM key (`halide-ci.YYYY-MM-DD.private-key.pem`) onto `halide-admin`'s **Desktop** (Chrome Remote Desktop drops transferred files onto the Desktop automatically). `install.ps1` will detect it, copy it to `C:\halide-runner-secrets\github_app_private_key.pem` with restricted ACLs, and delete the Desktop copy.
2. In an elevated PowerShell as `halide-admin`, run `install.ps1` (defaults `-RunnerName` to the lowercase machine hostname, e.g. `win-worker-3`, and `-RunnerUser` to `<COMPUTERNAME>\halide-runner`):

```powershell
powershell -NoProfile -ExecutionPolicy Bypass -File C:\build_bot\runners\windows\install.ps1
```

`install.ps1`:
- Checks `nvidia-smi` and verifies driver version `>= 576.02`
- Creates the unprivileged local user `halide-runner` (in `Users` only, **not** `Administrators`) with a random password if it does not already exist, and configures LSA-encrypted interactive auto-logon via Microsoft-signed Sysinternals `Autologon64.exe`
- Disables AC sleep, hibernation, and display sleep (`powercfg`), configures automatic Windows Time (`w32time`) NTP sync on boot, disables Windows Error Reporting crash dialogs (`DontShowUI = 1` in HKCU and HKLM), enables Windows long paths (`LongPathsEnabled = 1`), installs Windows Graphics Tools (`Tools.Graphics.DirectX*` for the D3D12 debug layer), and installs/enables OpenSSH Server (`sshd`, port 22 firewall rule, PowerShell default shell; opt out with `-SkipOpenSSH`)
- Installs `Microsoft.VCRedist.2015+.x64` and `Kitware.CMake` via `winget`, ensuring `C:\Program Files\CMake\bin` (`ctest`) is on the Machine `PATH`
- Installs `uv` into `C:\Program Files\uv`
- Downloads `actions/runner` Windows x64, verifies its SHA-256 checksum, extracts it to `C:\actions-runner`, adds a Windows Defender exclusion for `C:\actions-runner` (verifying it took effect; opt out with `-SkipDefenderExclusion`), disables Windows Smart App Control (`VerifiedAndReputablePolicyState = 0`, active after reboot; opt out with `-SkipDisableSmartAppControl`) so freshly downloaded unsigned test binaries are not cloud-scanned on every launch, and installs the pinned CUDA 12.9.1 runtime DLLs (`cudart64_12.dll`, `cublas64_12.dll`, `cublasLt64_12.dll`) into `C:\ProgramData\halide-gpu-runner\cuda-12.9\bin` on Machine `PATH`
- Creates `C:\halide-runner-secrets` with ACLs restricted to `Administrators`, `SYSTEM`, and `halide-runner`, and automatically installs any `halide-ci.YYYY-MM-DD*.private-key*.pem` found on the Desktop (removing the Desktop copy afterwards)
- Syncs a `uv`-managed Python and lightweight supervisor virtualenv into machine-shared `C:\ProgramData\halide-gpu-runner` with read/execute ACLs for `halide-runner`
- Registers the interactive logon Scheduled Task `HalideGPURunnerSupervisor` (`LogonType = Interactive`, `RunLevel = Limited`, org-scoped `-Org halide` by default)

### 5. Reboot and Verify

1. **Reboot** the machine. Windows will auto-log into `halide-runner` (Session 1+) and start `HalideGPURunnerSupervisor` automatically.
2. Confirm `win-worker-3-xxxxxxxx` appears in GitHub Actions (`https://github.com/organizations/halide/settings/actions/runners`) with labels `self-hosted`, `windows`, `x64`, `gpu`, `nvidia`, `d3d12`, `vulkan`.
3. *(Optional)* To smoke-test a single cycle manually inside `halide-runner`'s interactive session:
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File C:\build_bot\runners\windows\run-supervisor.ps1 -Once
   ```

---

## Troubleshooting

### GPU Wedged or "Fallen Off the Bus"

**Symptom:** Logs show `Pre-flight GPU health check failed` or `Post-failure GPU health check FAILED` (e.g., `Unable to determine the device handle`, `GPU is lost`, `ERR!`, or `nvidia-smi timed out`).

**Behavior:** The supervisor refuses to mint a JIT config and enters exponential backoff (10s -> 20s -> 40s -> ... up to 300s). Queued PR jobs remain queued for healthy runners instead of failing in a loop on the broken host.

**Recovery:**
1. Check kernel logs (`dmesg -T | grep -iE 'nvrm|xid|nvidia|pcie'` on Linux; Event Viewer -> System on Windows) for NVIDIA Xid errors or thermal throttling.
2. On Linux, check if any orphaned GPU process or container is holding the device (`docker ps -a`, `sudo fuser -v /dev/nvidia*`).
3. Try resetting the GPU (`sudo nvidia-smi --gpu-reset`) or reboot the machine if the GPU fell off the PCIe bus (Xid 79).

### Windows Session 0 D3D12 / Vulkan / OpenCL Failure

**Symptom:** D3D12 tests fail with `DXGI_ERROR_NOT_FOUND` / WARP-only adapter, Vulkan returns zero physical devices (`vkEnumeratePhysicalDevices`), or `run-supervisor.ps1` exits with `Refusing to start in Windows Session 0`.

**Cause:** The runner was started as a Windows Service, under `SYSTEM`, or via a Scheduled Task configured with "Run whether user is logged on or not" (`S4U` / `Password`), which executes in non-interactive **Session 0**.

**Fix:**
1. Confirm the Scheduled Task principal uses `LogonType = Interactive`:
   ```powershell
   (Get-ScheduledTask -TaskName "HalideGPURunnerSupervisor").Principal
   ```
2. Verify the host auto-logs into the `halide-runner` desktop session on reboot (Task Manager -> Users tab shows `halide-runner` in Session `1` or higher).

### NVIDIA Driver Floor Below R575 (CUDA 12.9+ Compatibility)

**Symptom:** `install.sh` / `install.ps1` or supervisor logs report `NVIDIA driver ... is below required minimum 575.51.03` (Linux) or `576.02` (Windows), or CUDA tests fail with `CUDA_ERROR_UNSUPPORTED_PTX_VERSION`.

**Fix:** Upgrade the host NVIDIA display/compute driver to the R575 branch or newer (`>= 575.51.03` on Linux, `>= 576.02` on Windows), reboot, and re-verify `nvidia-smi`.

### GitHub API 403 / 404 / 422 on `generate-jitconfig`

- **403 Forbidden:** The `halide-ci` GitHub App is missing the required write permission (`Administration: Read and write` for repository scope, or `Self-hosted runners: Read and write` for organization scope), or the updated permission was not accepted on the `halide` org installation.
- **404 Not Found:** Check `HALIDE_RUNNER_REPO` (`halide/Halide`), `HALIDE_RUNNER_INSTALLATION_ID` (`114824380`), and that `halide-ci` is installed on the target repository.
- **422 Unprocessable Entity:** Verify `HALIDE_RUNNER_GROUP_ID` exists for the repo/org, labels are non-empty, and `--no-unique-suffix` is not causing a runner name collision.

### Docker Disk Usage on Linux

Even though `--rm` deletes containers after every job, old runner images accumulate after rebuilds. Periodically prune unused images:

```bash
sudo docker image prune -f
```

---

## Rotating the `halide-ci` GitHub App Private Key

GitHub Apps support multiple active private keys simultaneously, allowing zero-downtime rotation across all GPU runner hosts:

1. **Generate a new key:** Open `halide-ci` in GitHub App settings -> **Private keys** -> **Generate a private key**. Do **not** delete the old key yet.
2. **Deploy to each Linux GPU runner (`linux-worker-1`, `linux-worker-4`):**
   ```bash
   sudo install -m 0640 -o root -g halide-runner /tmp/new_key.pem \
     /etc/halide-gpu-runner/github_app_private_key.pem
   rm -f /tmp/new_key.pem
   sudo systemctl restart halide-gpu-runner.service
   journalctl -u halide-gpu-runner.service -n 30 --no-pager
   ```
3. **Deploy to each Windows GPU runner (`win-worker-3`, `win-worker-4`):**
   - Replace `C:\halide-runner-secrets\github_app_private_key.pem` (preserving restricted ACLs).
   - Restart the scheduled task (or stop the active `run-supervisor.ps1` once idle and run `Start-ScheduledTask -TaskName "HalideGPURunnerSupervisor"`).
4. **Verify:** Confirm each runner logs a fresh `Minted ephemeral JIT config` using the new key.
5. **Revoke the old key:** Delete the previous private key from the `halide-ci` GitHub App settings page.

---

## Local Development & Testing

```bash
# Run supervisor unit tests standalone (only installs pyjwt, requests, pytest, ty)
uv run --directory runners pytest

# Type-check supervisor
uv run --directory runners ty check --error-on-warning supervisor tests

# Run a single smoke-test cycle locally (requires a GPU + valid key)
uv run --directory runners python -m supervisor --help
```
