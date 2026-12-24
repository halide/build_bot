# Halide GPU Runner Fleet Operations (Tailscale + Ansible)

All four self-hosted GPU runners and `buildbot.halide-lang.org` share a private
Tailscale tailnet. Maintainer laptops do not join the tailnet; instead, SSH and
Ansible connect through `buildbot.halide-lang.org` (`ubuntu@buildbot.halide-lang.org:2222`)
using standard OpenSSH `ProxyJump` so private keys remain strictly on maintainer
machines.

## Architecture

- **Tailscale ACL policy:** [`tailscale/policy.hujson`](../tailscale/policy.hujson)
  - `tag:bastion` (`halide-bastion` / `buildbot.halide-lang.org`) may connect
    to `tag:gpu-runner` on ports `22` (SSH), `3389` (optional Windows RDP
    tunnel), and `45876` (Beszel Hub -> Agent metrics pull).
  - `tag:gpu-runner` hosts cannot reach each other or initiate connections to
    the bastion.
  - Tagged Tailscale devices automatically have key expiry disabled.
- **Thin Ansible layer:** Host provisioning and upgrades still live in
  [`runners/linux/install.sh`](../runners/linux/install.sh) and
  [`runners/windows/install.ps1`](../runners/windows/install.ps1). Ansible
  orchestrates rolling upgrades, health snapshots, bastion hardening, and
  reboots over OpenSSH (no WinRM required on Windows).

## One-Time Laptop Setup

1. Add the bastion and workers to `~/.ssh/config`:

   ```sshconfig
   Host halide-bastion
       HostName buildbot.halide-lang.org
       Port 2222
       User ubuntu
       ControlMaster auto
       ControlPath ~/.ssh/cm-%r@%h:%p
       ControlPersist 10m

   Host linux-worker-1 linux-worker-4
       User halidenightly
       ProxyJump halide-bastion

   Host win-worker-3
       User halide-admin
       ProxyJump halide-bastion

   Host win-worker-4
       User halidenightly
       ProxyJump halide-bastion
   ```

2. Verify direct SSH works through the bastion:

   ```bash
   ssh linux-worker-1 nvidia-smi
   ssh win-worker-3 nvidia-smi
   ```

3. Install `ansible-core` and the `ansible.windows` collection via `uv`:

   ```bash
   uv sync --group ops
   uv run --group ops ansible-galaxy collection install -r ansible/requirements.yml
   ```

## Common Fleet Commands

Run all commands from the `ansible/` directory so `ansible.cfg` and
`inventory.yml` are picked up automatically:

```bash
cd ansible

# Fleet health snapshot (GPU, supervisor, Docker/Task Scheduler, disk, clock skew)
uv run --group ops ansible-playbook playbooks/status.yml

# Rolling upgrade across all 4 GPU runners (one host per OS at a time)
uv run --group ops ansible-playbook playbooks/upgrade-runners.yml
# Include -e reboot_windows=true to reboot Windows runners after install.ps1:
uv run --group ops ansible-playbook playbooks/upgrade-runners.yml -e reboot_windows=true

# Target a single host or OS group with --limit
uv run --group ops ansible-playbook playbooks/upgrade-runners.yml --limit linux_runners
uv run --group ops ansible-playbook playbooks/status.yml --limit win-worker-4

# Harden SSH jump-host config on buildbot.halide-lang.org
uv run --group ops ansible-playbook playbooks/bastion.yml

# Deploy or upgrade Beszel monitoring agents across all 4 GPU runners
# (auto-reads Beszel Hub's public key from halide-bastion)
uv run --group ops ansible-playbook playbooks/beszel-agents.yml

# Rolling Linux OS/kernel updates (one host at a time, reboots only if required,
# then verifies nvidia-smi / Docker / supervisor health before autoremove)
uv run --group ops ansible-playbook playbooks/os-update.yml -K
uv run --group ops ansible-playbook playbooks/os-update.yml --limit linux_runners -K

# Safe rolling reboot + post-boot GPU check (always scope with --limit unless intended)
uv run --group ops ansible-playbook playbooks/reboot.yml --limit win-worker-4
```

*(Pass `-K` / `--ask-become-pass` for playbooks that use `sudo` on Linux/bastion — `upgrade-runners.yml`, `beszel-agents.yml`, `os-update.yml`, `bastion.yml`, `reboot.yml` — unless `NOPASSWD` sudo is configured.)*

## Windows OpenSSH Notes

- On Windows, Tailscale **must** be brought up with `--unattended` so it stays
  connected across reboots and interactive user switches (`halide-admin` <->
  `halide-runner`). Also kill and disable the `tailscale-ipn` tray GUI autostart
  so `halide-runner`'s desktop session does not hold an exclusive `tailscaled`
  lock (which causes `401 Unauthorized: Tailscale already in use by ...` over SSH):
  ```powershell
  Stop-Process -Name tailscale-ipn -Force -ErrorAction SilentlyContinue
  Remove-ItemProperty -Path "HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run" -Name "Tailscale" -ErrorAction SilentlyContinue
  Restart-Service Tailscale
  & "C:\Program Files\Tailscale\tailscale.exe" up --unattended --auth-key=tskey-auth-... --hostname=win-worker-3
  ```
- For accounts in the local `Administrators` group, Windows OpenSSH reads
  `C:\ProgramData\ssh\administrators_authorized_keys` (NOT `~/.ssh/authorized_keys`),
  with ACLs restricted to `Administrators` and `SYSTEM`.
- `runners/windows/install.ps1` sets `HKLM:\SOFTWARE\OpenSSH\DefaultShell` to
  `powershell.exe`, matching `ansible_shell_type: powershell` in `inventory.yml`.
