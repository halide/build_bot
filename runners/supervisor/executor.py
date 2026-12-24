"""Runner executors for Linux Docker containers and native Windows interactive sessions."""

import logging
import os
import re
import shutil
import stat

# Subprocess is used with fixed argv lists (shell=False) to run docker or actions/runner.
import subprocess  # nosec B404
import threading
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from pathlib import Path
from typing import Protocol

from supervisor.config import LinuxDockerConfig, WindowsNativeConfig
from supervisor.github_auth import JitConfig

logger = logging.getLogger(__name__)

# Minimal host environment keys needed by the docker CLI itself; secrets such as
# HALIDE_RUNNER_* are intentionally excluded.
_DOCKER_PASSTHROUGH_ENV_KEYS = (
    "PATH",
    "HOME",
    "USER",
    "DOCKER_HOST",
    "DOCKER_CONTEXT",
    "DOCKER_CONFIG",
    "DOCKER_TLS_VERIFY",
    "DOCKER_CERT_PATH",
    "XDG_RUNTIME_DIR",
)

_SUPERVISOR_ENV_PREFIX = "HALIDE_RUNNER_"
_CONTAINER_NAME_RE = re.compile(r"[^a-zA-Z0-9_.-]+")

# actions/runner writes these hidden state files in runner_dir on Windows. If a
# host reboots or crashes while Runner.Listener is alive, they linger on disk
# with the Hidden attribute, causing the next `--jitconfig` launch to fail with
# `UnauthorizedAccessException: Access to the path 'C:\actions-runner\.runner' is denied`.
_STALE_WINDOWS_RUNNER_FILES = (
    ".runner",
    ".credentials",
    ".credentials_rsaparams",
    ".runner_migrated",
    ".credentials_migrated",
)


@dataclass(frozen=True)
class ExecutionResult:
    """Exit status of a single ephemeral runner invocation."""

    exit_code: int
    terminated_by_signal: bool = False


class RunnerExecutor(Protocol):
    """Interface implemented by platform-specific ephemeral runner executors."""

    def run_once(self, jit_config: JitConfig, shutdown_event: threading.Event) -> ExecutionResult:
        """Execute a single ephemeral runner instance until completion or shutdown."""
        ...


def sanitize_container_name(runner_name: str) -> str:
    """Convert a runner name into a valid Docker container name."""
    cleaned = _CONTAINER_NAME_RE.sub("-", runner_name).strip("-.")
    if not cleaned:
        cleaned = "runner"
    return f"halide-gpu-runner-{cleaned}"[:128]


def _validate_no_key_mount(extra_args: tuple[str, ...], private_key_path: Path | None) -> None:
    """Guard against accidentally mounting the host GitHub App PEM key into a container."""
    if private_key_path is None:
        return
    resolved_key = str(private_key_path.resolve())
    raw_key = str(private_key_path)
    key_name = private_key_path.name
    for arg in extra_args:
        if resolved_key in arg or raw_key in arg or (key_name and key_name in arg):
            raise ValueError(
                f"Refusing to launch container: extra docker argument {arg!r} references the host private key"
            )


class LinuxDockerExecutor:
    """Launches a fresh ephemeral Docker container with GPU passthrough for each job."""

    def __init__(
        self,
        config: LinuxDockerConfig,
        *,
        private_key_path: Path | None = None,
        base_env: Mapping[str, str] | None = None,
    ) -> None:
        self._config = config
        self._private_key_path = private_key_path
        self._base_env = base_env

    def build_command(self, jit_config: JitConfig) -> tuple[list[str], dict[str, str], str]:
        """Build the `docker run` argv, sanitized process environment, and container name.

        The JIT config value is passed via the docker process environment (referenced by
        `-e ACTIONS_RUNNER_INPUT_JITCONFIG` with no `=value`) so it never appears on host argv.
        """
        _validate_no_key_mount(self._config.extra_args, self._private_key_path)

        container_name = sanitize_container_name(jit_config.runner_name)
        cmd = [
            self._config.docker_bin,
            "run",
            "--rm",
            "--init",
            "--gpus",
            self._config.gpus,
            "--shm-size",
            self._config.shm_size,
            "--name",
            container_name,
            "-e",
            f"NVIDIA_DRIVER_CAPABILITIES={self._config.nvidia_driver_capabilities}",
            "-e",
            "ACTIONS_RUNNER_INPUT_JITCONFIG",
            *self._config.extra_args,
            self._config.image,
        ]

        source_env = os.environ if self._base_env is None else self._base_env
        env = {k: source_env[k] for k in _DOCKER_PASSTHROUGH_ENV_KEYS if k in source_env}
        env["ACTIONS_RUNNER_INPUT_JITCONFIG"] = jit_config.encoded_jit_config
        return cmd, env, container_name

    def run_once(self, jit_config: JitConfig, shutdown_event: threading.Event) -> ExecutionResult:
        cmd, env, container_name = self.build_command(jit_config)
        logger.info("Starting ephemeral runner container %s (image=%s)", container_name, self._config.image)
        proc = subprocess.Popen(cmd, env=env)  # nosec B603
        terminated = _wait_with_shutdown(
            proc,
            shutdown_event,
            on_shutdown=lambda: self._stop_container(container_name),
            stop_timeout=self._config.stop_timeout_seconds,
        )
        return ExecutionResult(exit_code=proc.returncode or 0, terminated_by_signal=terminated)

    def _stop_container(self, container_name: str) -> None:
        logger.info("Stopping container %s gracefully", container_name)
        try:
            subprocess.run(  # nosec B603
                [
                    self._config.docker_bin,
                    "stop",
                    "--time",
                    str(self._config.stop_timeout_seconds),
                    container_name,
                ],
                capture_output=True,
                check=False,
                timeout=self._config.stop_timeout_seconds + 15,
            )
        except OSError as exc:
            logger.warning("Failed to invoke docker stop for %s: %s", container_name, exc)


def _handle_remove_readonly(func: Callable[[str], None], path: str, _exc: BaseException) -> None:
    """Clear read-only attributes before retrying deletion (common on Windows build trees)."""
    os.chmod(path, stat.S_IWRITE)
    func(path)


def _is_unsafe_cleanup_root(path: Path) -> bool:
    """Refuse to wipe filesystem roots or Windows system directories."""
    resolved = path.resolve()
    if resolved == resolved.parent:
        return True
    parts_lower = [part.lower() for part in resolved.parts]
    return len(parts_lower) <= 2 and parts_lower[-1] in {"windows", "users", "program files", "program files (x86)"}


def clean_directory_contents(directory: Path, *, recreate: bool = True) -> list[str]:
    """Delete all entries inside `directory`, returning a list of any warnings encountered."""
    if _is_unsafe_cleanup_root(directory):
        raise ValueError(f"Refusing to clean unsafe directory path: {directory}")

    warnings: list[str] = []
    if not directory.exists():
        if recreate:
            directory.mkdir(parents=True, exist_ok=True)
        return warnings

    for entry in directory.iterdir():
        try:
            if entry.is_dir() and not entry.is_symlink():
                shutil.rmtree(entry, onexc=_handle_remove_readonly)
            else:
                try:
                    entry.unlink()
                except PermissionError:
                    os.chmod(entry, stat.S_IWRITE)
                    entry.unlink()
        except OSError as exc:
            msg = f"Failed to remove {entry}: {exc}"
            logger.warning("%s", msg)
            warnings.append(msg)
    return warnings


class WindowsNativeExecutor:
    """Cleans staging directories and runs actions/runner natively via run.cmd."""

    def __init__(
        self,
        config: WindowsNativeConfig,
        *,
        work_folder: str = "_work",
        base_env: Mapping[str, str] | None = None,
    ) -> None:
        self._config = config
        self._work_folder = work_folder
        self._base_env = base_env

    def cleanup_workspace(self) -> list[str]:
        """Wipe stale runner dotfiles, _work, and configured temp staging directories."""
        warnings: list[str] = []
        for name in _STALE_WINDOWS_RUNNER_FILES:
            dotfile = self._config.runner_dir / name
            if not dotfile.exists() and not dotfile.is_symlink():
                continue
            try:
                try:
                    dotfile.unlink()
                except PermissionError:
                    os.chmod(dotfile, stat.S_IWRITE)
                    dotfile.unlink()
            except OSError as exc:
                msg = f"Failed to remove stale runner file {dotfile}: {exc}"
                logger.warning("%s", msg)
                warnings.append(msg)

        work_dir = self._config.runner_dir / self._work_folder
        temp_dir = self._config.resolved_temp_dir()

        logger.info("Cleaning Windows runner workspace %s and temp dir %s", work_dir, temp_dir)
        warnings.extend(clean_directory_contents(work_dir, recreate=True))
        warnings.extend(clean_directory_contents(temp_dir, recreate=True))
        for extra_dir in self._config.extra_cleanup_dirs:
            logger.info("Cleaning extra Windows temp dir %s", extra_dir)
            warnings.extend(clean_directory_contents(extra_dir, recreate=True))
        return warnings

    def build_command(self, jit_config: JitConfig) -> tuple[list[str], dict[str, str]]:
        """Build the run.cmd command and sanitized child environment."""
        run_cmd = self._config.runner_dir / "run.cmd"
        cmd = [str(run_cmd), "--jitconfig", jit_config.encoded_jit_config]

        source_env = os.environ if self._base_env is None else self._base_env
        env = {k: v for k, v in source_env.items() if not k.upper().startswith(_SUPERVISOR_ENV_PREFIX)}
        temp_dir = str(self._config.resolved_temp_dir())
        env["TEMP"] = temp_dir
        env["TMP"] = temp_dir
        return cmd, env

    def run_once(self, jit_config: JitConfig, shutdown_event: threading.Event) -> ExecutionResult:
        self.cleanup_workspace()
        cmd, env = self.build_command(jit_config)
        logger.info("Starting native Windows runner %s in %s", jit_config.runner_name, self._config.runner_dir)
        proc = subprocess.Popen(  # nosec B603
            cmd,
            cwd=str(self._config.runner_dir),
            env=env,
        )
        terminated = _wait_with_shutdown(
            proc,
            shutdown_event,
            on_shutdown=proc.terminate,
            stop_timeout=self._config.stop_timeout_seconds,
        )
        # Clean up again after exit so no job artifacts linger on disk between runs.
        self.cleanup_workspace()
        return ExecutionResult(exit_code=proc.returncode or 0, terminated_by_signal=terminated)


def _wait_with_shutdown(
    proc: subprocess.Popen[bytes],
    shutdown_event: threading.Event,
    *,
    on_shutdown: Callable[[], None],
    stop_timeout: int,
) -> bool:
    """Wait for a runner child process while reacting promptly to shutdown signals."""
    terminated = False
    while True:
        try:
            proc.wait(timeout=0.5)
            return terminated
        except subprocess.TimeoutExpired:
            if shutdown_event.is_set() and not terminated:
                terminated = True
                on_shutdown()
                try:
                    proc.wait(timeout=stop_timeout)
                    return True
                except subprocess.TimeoutExpired:
                    logger.warning("Runner process %s did not exit in %ss; killing", proc.pid, stop_timeout)
                    proc.kill()
                    proc.wait(timeout=10)
                    return True
