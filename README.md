# Halide CI Runner Infrastructure

This repository manages Halide's self-hosted GPU CI runner fleet and the
`buildbot.halide-lang.org` appliance host.

Halide's legacy Buildbot master and worker setup has been retired; all CPU and
GPU CI jobs now run on [GitHub Actions](https://github.com/halide/Halide/actions).

## Contents

- **[`runners/`](runners/README.md):** Ephemeral self-hosted GitHub Actions GPU
  runner supervisor, Linux Docker image, and automated Linux/Windows host
  provisioning and upgrade scripts.
- **[`ansible/`](ansible/README.md) & [`tailscale/`](tailscale/policy.hujson):**
  Tailscale ACL policy and thin Ansible fleet playbooks (health snapshots,
  rolling runner upgrades, bastion SSH hardening, and rolling reboots) over
  `ProxyJump` through `buildbot.halide-lang.org`.
- **[`docker-compose.yml`](docker-compose.yml) & [`caddy/`](caddy/Caddyfile):**
  [Beszel] runner health monitor (at `/status`) behind a [Caddy] reverse proxy
  with automatic HTTPS deployed on `buildbot.halide-lang.org` via GitHub Actions
  on pushes to `master`.

## Development

Install Python 3.12+ and [uv], then run tests and checks locally:

```console
$ uv run --directory runners pytest
$ uv run --directory runners ty check --error-on-warning supervisor tests
$ uv run ruff check && uv run ruff format --check
```

Note on the MIT VM (`buildbot.halide-lang.org`): this host is occasionally
subject to border-security IP quarantines outside anyone's control (shared
egress IPs can be flagged for unrelated tenant activity). Package hosting moved
to [halide/pypi] and CI job execution runs directly against GitHub Actions so
CI never depends on this host's network path.

[Beszel]: https://beszel.dev
[Caddy]: https://caddyserver.com
[halide/pypi]: https://github.com/halide/pypi
[uv]: https://docs.astral.sh/uv
