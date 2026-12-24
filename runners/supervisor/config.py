"""Configuration models and defaults for the Halide GPU runner supervisor."""

from dataclasses import dataclass, field
from pathlib import Path
from typing import Literal

# Public non-secret identifiers for the "halide-ci" GitHub App installed on the halide org.
DEFAULT_CLIENT_ID = "Iv23licXRWCliqhA0UNM"
DEFAULT_INSTALLATION_ID = 114824380
DEFAULT_API_BASE_URL = "https://api.github.com"
DEFAULT_REPO = "halide/Halide"
DEFAULT_RUNNER_GROUP_ID = 1
DEFAULT_WORK_FOLDER = "_work"

# CUDA 12.9 GA requires the R575 driver branch (575.51.03+ on Linux, 576.02+ on Windows).
DEFAULT_MIN_DRIVER_VERSION = "575.0"

DEFAULT_LINUX_LABELS: tuple[str, ...] = ("self-hosted", "linux", "x64", "gpu", "nvidia")
DEFAULT_WINDOWS_LABELS: tuple[str, ...] = ("self-hosted", "windows", "x64", "gpu", "nvidia", "d3d12", "vulkan")

DEFAULT_DOCKER_IMAGE = "halide-gpu-runner:latest"
DEFAULT_DOCKER_SHM_SIZE = "2g"
DEFAULT_NVIDIA_DRIVER_CAPABILITIES = "compute,utility,graphics"
DEFAULT_MAX_CONSECUTIVE_FAILURES = 5

type RunnerMode = Literal["linux-docker", "windows-native"]


@dataclass(frozen=True)
class BackoffConfig:
    """Exponential backoff parameters for unhealthy GPUs, API errors, and runner crashes."""

    initial_seconds: float = 10.0
    max_seconds: float = 300.0
    multiplier: float = 2.0

    def __post_init__(self) -> None:
        if self.initial_seconds <= 0:
            raise ValueError("initial_seconds must be positive")
        if self.max_seconds < self.initial_seconds:
            raise ValueError("max_seconds must be >= initial_seconds")
        if self.multiplier < 1.0:
            raise ValueError("multiplier must be >= 1.0")

    def delay_for_attempt(self, consecutive_failures: int) -> float:
        """Compute backoff delay in seconds for a 1-based consecutive failure count."""
        if consecutive_failures <= 0:
            return 0.0
        delay = self.initial_seconds * (self.multiplier ** (consecutive_failures - 1))
        return min(delay, self.max_seconds)


@dataclass(frozen=True)
class LinuxDockerConfig:
    """Container launch settings for linux-docker mode."""

    image: str = DEFAULT_DOCKER_IMAGE
    docker_bin: str = "docker"
    gpus: str = "all"
    shm_size: str = DEFAULT_DOCKER_SHM_SIZE
    nvidia_driver_capabilities: str = DEFAULT_NVIDIA_DRIVER_CAPABILITIES
    stop_timeout_seconds: int = 30
    extra_args: tuple[str, ...] = ()


@dataclass(frozen=True)
class WindowsNativeConfig:
    """Native runner launch and staging cleanup settings for windows-native mode."""

    runner_dir: Path
    temp_dir: Path | None = None
    extra_cleanup_dirs: tuple[Path, ...] = ()
    stop_timeout_seconds: int = 30

    def resolved_temp_dir(self) -> Path:
        """Return the dedicated per-runner temp staging directory."""
        if self.temp_dir is not None:
            return self.temp_dir
        return self.runner_dir / "_temp"


@dataclass(frozen=True)
class SupervisorConfig:
    """Top-level configuration for a single-GPU ephemeral runner supervisor."""

    mode: RunnerMode
    runner_name: str
    private_key_path: Path
    labels: tuple[str, ...]
    repo: str = DEFAULT_REPO
    org: str | None = None
    runner_group_id: int = DEFAULT_RUNNER_GROUP_ID
    work_folder: str = DEFAULT_WORK_FOLDER
    client_id: str = DEFAULT_CLIENT_ID
    installation_id: int = DEFAULT_INSTALLATION_ID
    api_base_url: str = DEFAULT_API_BASE_URL
    min_driver_version: str | None = DEFAULT_MIN_DRIVER_VERSION
    nvidia_smi_bin: str = "nvidia-smi"
    nvidia_smi_timeout_seconds: float = 15.0
    unique_name_suffix: bool = True
    once: bool = False
    max_consecutive_failures: int = DEFAULT_MAX_CONSECUTIVE_FAILURES
    backoff: BackoffConfig = field(default_factory=BackoffConfig)
    linux_docker: LinuxDockerConfig | None = None
    windows_native: WindowsNativeConfig | None = None

    def __post_init__(self) -> None:
        if not self.runner_name.strip():
            raise ValueError("runner_name must not be empty")
        if not self.labels:
            raise ValueError("labels must contain at least one entry")
        if self.max_consecutive_failures < 0:
            raise ValueError("max_consecutive_failures must be >= 0")
        if self.org is None and "/" not in self.repo:
            raise ValueError(f"repo must be in 'owner/repo' format, got {self.repo!r}")
        if self.mode == "linux-docker" and self.linux_docker is None:
            raise ValueError("linux_docker config is required when mode='linux-docker'")
        if self.mode == "windows-native" and self.windows_native is None:
            raise ValueError("windows_native config is required when mode='windows-native'")
