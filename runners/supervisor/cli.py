"""CLI entry point for the Halide ephemeral GPU runner supervisor."""

import argparse
import logging
import os
import sys
from collections.abc import Mapping, Sequence
from pathlib import Path

from supervisor.config import (
    DEFAULT_API_BASE_URL,
    DEFAULT_CLIENT_ID,
    DEFAULT_DOCKER_IMAGE,
    DEFAULT_DOCKER_SHM_SIZE,
    DEFAULT_INSTALLATION_ID,
    DEFAULT_LINUX_LABELS,
    DEFAULT_MAX_CONSECUTIVE_FAILURES,
    DEFAULT_MIN_DRIVER_VERSION,
    DEFAULT_NVIDIA_DRIVER_CAPABILITIES,
    DEFAULT_REPO,
    DEFAULT_RUNNER_GROUP_ID,
    DEFAULT_WINDOWS_LABELS,
    DEFAULT_WORK_FOLDER,
    BackoffConfig,
    LinuxDockerConfig,
    RunnerMode,
    SupervisorConfig,
    WindowsNativeConfig,
)
from supervisor.executor import LinuxDockerExecutor, RunnerExecutor, WindowsNativeExecutor
from supervisor.github_auth import GitHubAppClient, load_private_key
from supervisor.loop import RunnerSupervisor


def _parse_labels(raw: str | None, mode: RunnerMode) -> tuple[str, ...]:
    if not raw:
        return DEFAULT_LINUX_LABELS if mode == "linux-docker" else DEFAULT_WINDOWS_LABELS
    labels = tuple(label.strip() for label in raw.split(",") if label.strip())
    if not labels:
        raise ValueError("HALIDE_RUNNER_LABELS / --labels must contain at least one non-empty label")
    return labels


def _default_mode() -> RunnerMode:
    return "windows-native" if sys.platform == "win32" else "linux-docker"


def build_parser(env: Mapping[str, str] | None = None) -> argparse.ArgumentParser:
    """Build the CLI argument parser with environment-variable defaults."""
    environ = os.environ if env is None else env

    parser = argparse.ArgumentParser(
        prog="python -m supervisor",
        description="Host supervisor for ephemeral Halide GitHub Actions GPU runners.",
    )
    parser.add_argument(
        "--mode",
        choices=("linux-docker", "windows-native"),
        default=environ.get("HALIDE_RUNNER_MODE", _default_mode()),
        help="Execution mode: linux-docker (ephemeral container) or windows-native (interactive run.cmd).",
    )
    parser.add_argument(
        "--name",
        default=environ.get("HALIDE_RUNNER_NAME"),
        help="Base runner name, e.g. linux-gpu-1 or win-gpu-3 (env: HALIDE_RUNNER_NAME).",
    )
    parser.add_argument(
        "--private-key",
        type=Path,
        default=Path(environ["HALIDE_RUNNER_PRIVATE_KEY_FILE"])
        if environ.get("HALIDE_RUNNER_PRIVATE_KEY_FILE")
        else None,
        help="Path to host-only GitHub App PEM private key (env: HALIDE_RUNNER_PRIVATE_KEY_FILE).",
    )
    parser.add_argument(
        "--labels",
        default=environ.get("HALIDE_RUNNER_LABELS"),
        help="Comma-separated runner labels (env: HALIDE_RUNNER_LABELS).",
    )
    parser.add_argument(
        "--repo",
        default=environ.get("HALIDE_RUNNER_REPO", DEFAULT_REPO),
        help=f"Target GitHub repository in owner/repo format (default: {DEFAULT_REPO}).",
    )
    parser.add_argument(
        "--org",
        default=environ.get("HALIDE_RUNNER_ORG") or None,
        help="Optional GitHub org for org-level runners instead of --repo (env: HALIDE_RUNNER_ORG).",
    )
    parser.add_argument(
        "--runner-group-id",
        type=int,
        default=int(environ.get("HALIDE_RUNNER_GROUP_ID", str(DEFAULT_RUNNER_GROUP_ID))),
        help=f"GitHub runner group ID (default: {DEFAULT_RUNNER_GROUP_ID}).",
    )
    parser.add_argument(
        "--work-folder",
        default=environ.get("HALIDE_RUNNER_WORK_FOLDER", DEFAULT_WORK_FOLDER),
        help=f"Runner work folder relative to runner directory (default: {DEFAULT_WORK_FOLDER}).",
    )
    parser.add_argument(
        "--client-id",
        default=environ.get("HALIDE_RUNNER_CLIENT_ID", DEFAULT_CLIENT_ID),
        help=f"GitHub App Client ID (default: {DEFAULT_CLIENT_ID}).",
    )
    parser.add_argument(
        "--installation-id",
        type=int,
        default=int(environ.get("HALIDE_RUNNER_INSTALLATION_ID", str(DEFAULT_INSTALLATION_ID))),
        help=f"GitHub App Installation ID (default: {DEFAULT_INSTALLATION_ID}).",
    )
    parser.add_argument(
        "--api-base-url",
        default=environ.get("HALIDE_RUNNER_API_BASE_URL", DEFAULT_API_BASE_URL),
        help=f"GitHub REST API base URL (default: {DEFAULT_API_BASE_URL}).",
    )
    parser.add_argument(
        "--min-driver-version",
        default=environ.get("HALIDE_RUNNER_MIN_DRIVER_VERSION", DEFAULT_MIN_DRIVER_VERSION),
        help=f"Minimum NVIDIA driver version required (empty to disable; default: {DEFAULT_MIN_DRIVER_VERSION}).",
    )
    parser.add_argument(
        "--nvidia-smi-bin",
        default=environ.get("HALIDE_RUNNER_NVIDIA_SMI_BIN", "nvidia-smi"),
        help="Path or name of nvidia-smi executable (default: nvidia-smi).",
    )
    parser.add_argument(
        "--backoff-initial",
        type=float,
        default=float(environ.get("HALIDE_RUNNER_BACKOFF_INITIAL", "10")),
        help="Initial failure backoff delay in seconds (default: 10).",
    )
    parser.add_argument(
        "--backoff-max",
        type=float,
        default=float(environ.get("HALIDE_RUNNER_BACKOFF_MAX", "300")),
        help="Maximum failure backoff delay in seconds (default: 300).",
    )
    parser.add_argument(
        "--max-consecutive-failures",
        type=int,
        default=int(environ.get("HALIDE_RUNNER_MAX_CONSECUTIVE_FAILURES", str(DEFAULT_MAX_CONSECUTIVE_FAILURES))),
        help=(
            "Stop supervisor after this many consecutive failures to avoid leaking stale runners "
            f"(0 disables; default: {DEFAULT_MAX_CONSECUTIVE_FAILURES})."
        ),
    )
    parser.add_argument(
        "--no-unique-suffix",
        action="store_true",
        help="Use the exact --name without appending a random per-job hex suffix.",
    )
    parser.add_argument(
        "--once",
        action="store_true",
        help="Run a single ephemeral runner cycle and exit (useful for smoke tests).",
    )
    parser.add_argument(
        "--log-level",
        default=environ.get("HALIDE_RUNNER_LOG_LEVEL", "INFO"),
        choices=("DEBUG", "INFO", "WARNING", "ERROR"),
        help="Logging verbosity (default: INFO).",
    )

    # Linux Docker options
    linux_group = parser.add_argument_group("linux-docker options")
    linux_group.add_argument(
        "--docker-image",
        default=environ.get("HALIDE_RUNNER_DOCKER_IMAGE", DEFAULT_DOCKER_IMAGE),
        help=f"Docker image for ephemeral GPU runner containers (default: {DEFAULT_DOCKER_IMAGE}).",
    )
    linux_group.add_argument(
        "--docker-bin",
        default=environ.get("HALIDE_RUNNER_DOCKER_BIN", "docker"),
        help="Docker CLI executable (default: docker).",
    )
    linux_group.add_argument(
        "--gpus",
        default=environ.get("HALIDE_RUNNER_GPUS", "all"),
        help="Value for docker run --gpus (default: all).",
    )
    linux_group.add_argument(
        "--shm-size",
        default=environ.get("HALIDE_RUNNER_SHM_SIZE", DEFAULT_DOCKER_SHM_SIZE),
        help=f"Value for docker run --shm-size (default: {DEFAULT_DOCKER_SHM_SIZE}).",
    )
    linux_group.add_argument(
        "--nvidia-driver-capabilities",
        default=environ.get("HALIDE_RUNNER_NVIDIA_CAPS", DEFAULT_NVIDIA_DRIVER_CAPABILITIES),
        help=f"NVIDIA_DRIVER_CAPABILITIES inside the container (default: {DEFAULT_NVIDIA_DRIVER_CAPABILITIES}).",
    )
    linux_group.add_argument(
        "--docker-arg",
        action="append",
        default=[],
        help="Additional argument passed to docker run (repeatable).",
    )

    # Windows native options
    win_group = parser.add_argument_group("windows-native options")
    win_group.add_argument(
        "--runner-dir",
        type=Path,
        default=Path(environ["HALIDE_RUNNER_DIR"]) if environ.get("HALIDE_RUNNER_DIR") else None,
        help="Directory containing extracted actions/runner with run.cmd (env: HALIDE_RUNNER_DIR).",
    )
    win_group.add_argument(
        "--temp-dir",
        type=Path,
        default=Path(environ["HALIDE_RUNNER_TEMP_DIR"]) if environ.get("HALIDE_RUNNER_TEMP_DIR") else None,
        help="Dedicated runner temp staging directory wiped before/after each job (env: HALIDE_RUNNER_TEMP_DIR).",
    )
    win_group.add_argument(
        "--extra-cleanup-dir",
        action="append",
        type=Path,
        default=[],
        help="Additional temp/staging directory whose contents are wiped between jobs (repeatable).",
    )

    return parser


def parse_config(
    argv: Sequence[str] | None = None, env: Mapping[str, str] | None = None
) -> tuple[SupervisorConfig, str]:
    """Parse CLI arguments and environment variables into a validated SupervisorConfig."""
    parser = build_parser(env=env)
    args = parser.parse_args(argv)

    if not args.name:
        parser.error("--name (or HALIDE_RUNNER_NAME) is required")
    if args.private_key is None:
        parser.error("--private-key (or HALIDE_RUNNER_PRIVATE_KEY_FILE) is required")

    mode: RunnerMode = args.mode
    labels = _parse_labels(args.labels, mode)
    min_driver = args.min_driver_version.strip() if args.min_driver_version else None

    linux_cfg: LinuxDockerConfig | None = None
    win_cfg: WindowsNativeConfig | None = None
    if mode == "linux-docker":
        linux_cfg = LinuxDockerConfig(
            image=args.docker_image,
            docker_bin=args.docker_bin,
            gpus=args.gpus,
            shm_size=args.shm_size,
            nvidia_driver_capabilities=args.nvidia_driver_capabilities,
            extra_args=tuple(args.docker_arg),
        )
    else:
        if args.runner_dir is None:
            parser.error("--runner-dir (or HALIDE_RUNNER_DIR) is required when --mode=windows-native")
        win_cfg = WindowsNativeConfig(
            runner_dir=args.runner_dir,
            temp_dir=args.temp_dir,
            extra_cleanup_dirs=tuple(args.extra_cleanup_dir),
        )

    config = SupervisorConfig(
        mode=mode,
        runner_name=args.name,
        private_key_path=args.private_key,
        labels=labels,
        repo=args.repo,
        org=args.org,
        runner_group_id=args.runner_group_id,
        work_folder=args.work_folder,
        client_id=args.client_id,
        installation_id=args.installation_id,
        api_base_url=args.api_base_url,
        min_driver_version=min_driver,
        nvidia_smi_bin=args.nvidia_smi_bin,
        unique_name_suffix=not args.no_unique_suffix,
        once=args.once,
        max_consecutive_failures=args.max_consecutive_failures,
        backoff=BackoffConfig(
            initial_seconds=args.backoff_initial,
            max_seconds=args.backoff_max,
        ),
        linux_docker=linux_cfg,
        windows_native=win_cfg,
    )
    return config, str(args.log_level)


def create_executor(config: SupervisorConfig) -> RunnerExecutor:
    """Instantiate the platform executor corresponding to `config.mode`."""
    if config.mode == "linux-docker":
        assert config.linux_docker is not None
        return LinuxDockerExecutor(config.linux_docker, private_key_path=config.private_key_path)
    assert config.windows_native is not None
    return WindowsNativeExecutor(config.windows_native, work_folder=config.work_folder)


def main(argv: Sequence[str] | None = None) -> int:
    """CLI entry point."""
    config, log_level = parse_config(argv)
    logging.basicConfig(
        level=getattr(logging, log_level),
        format="%(asctime)s %(levelname)s [%(name)s] %(message)s",
        datefmt="%Y-%m-%dT%H:%M:%S%z",
    )

    private_key = load_private_key(config.private_key_path)
    github_client = GitHubAppClient(
        client_id=config.client_id,
        private_key=private_key,
        installation_id=config.installation_id,
        api_base_url=config.api_base_url,
    )
    executor = create_executor(config)
    supervisor = RunnerSupervisor(config, github_client, executor)
    supervisor.install_signal_handlers()
    return supervisor.run_forever()
