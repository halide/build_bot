"""NVIDIA GPU health checks via nvidia-smi."""

import re

# Subprocess is used with a fixed argv list (shell=False) to invoke nvidia-smi.
import subprocess  # nosec B404
from collections.abc import Sequence
from dataclasses import dataclass

from supervisor.config import DEFAULT_MIN_DRIVER_VERSION

NVIDIA_SMI_QUERY_ARGS = (
    "--query-gpu=name,driver_version,memory.total,temperature.gpu,pstate,compute_cap",
    "--format=csv,noheader,nounits",
)

_ERROR_MARKERS = (
    "err!",
    "failed to initialize nvml",
    "unable to determine the device handle",
    "gpu is lost",
    "no devices were found",
)


@dataclass(frozen=True)
class GpuInfo:
    """Parsed GPU status row from nvidia-smi."""

    name: str
    driver_version: str
    memory_total_mib: str
    temperature_c: str
    pstate: str
    compute_cap: str | None = None


@dataclass(frozen=True)
class GpuHealthResult:
    """Outcome of a pre-flight or post-failure GPU health check."""

    healthy: bool
    reason: str
    gpus: tuple[GpuInfo, ...] = ()


def parse_driver_version(version_text: str) -> tuple[int, ...]:
    """Parse a dotted numeric NVIDIA driver version string into a comparable tuple."""
    cleaned = version_text.strip()
    if not cleaned or not re.fullmatch(r"\d+(?:\.\d+)*", cleaned):
        raise ValueError(f"Invalid NVIDIA driver version string: {version_text!r}")
    return tuple(int(part) for part in cleaned.split("."))


def parse_compute_capability(cap_text: str | None) -> tuple[int, int] | None:
    """Parse a CUDA compute capability string like '8.6' into (major, minor)."""
    if not cap_text:
        return None
    cleaned = cap_text.strip()
    match = re.fullmatch(r"(\d+)\.(\d+)", cleaned)
    if not match:
        return None
    return (int(match.group(1)), int(match.group(2)))


def gpu_capability_labels(gpus: Sequence[GpuInfo]) -> tuple[str, ...]:
    """Derive runner capability labels (e.g. 'sm80') satisfied by all detected GPUs."""
    if not gpus:
        return ()
    caps = [parse_compute_capability(gpu.compute_cap) for gpu in gpus]
    if any(cap is None for cap in caps):
        return ()
    min_cap = min(cap for cap in caps if cap is not None)
    labels: list[str] = []
    if min_cap >= (8, 0):
        labels.append("sm80")
    return tuple(labels)


def _compare_versions(actual: tuple[int, ...], minimum: tuple[int, ...]) -> int:
    max_len = max(len(actual), len(minimum))
    padded_actual = actual + (0,) * (max_len - len(actual))
    padded_minimum = minimum + (0,) * (max_len - len(minimum))
    if padded_actual < padded_minimum:
        return -1
    if padded_actual > padded_minimum:
        return 1
    return 0


def check_nvidia_gpu(
    *,
    nvidia_smi_bin: str = "nvidia-smi",
    min_driver_version: str | None = DEFAULT_MIN_DRIVER_VERSION,
    timeout_seconds: float = 15.0,
) -> GpuHealthResult:
    """Run nvidia-smi to verify that at least one healthy NVIDIA GPU is accessible.

    Rejects missing/wedged GPUs, NVML errors, timeouts, and drivers older than
    min_driver_version so a broken host backs off instead of draining queued CI jobs.
    """
    cmd = [nvidia_smi_bin, *NVIDIA_SMI_QUERY_ARGS]
    try:
        completed = subprocess.run(  # nosec B603
            cmd,
            capture_output=True,
            text=True,
            check=False,
            timeout=timeout_seconds,
        )
    except FileNotFoundError:
        return GpuHealthResult(healthy=False, reason=f"{nvidia_smi_bin!r} executable not found in PATH")
    except subprocess.TimeoutExpired:
        return GpuHealthResult(
            healthy=False,
            reason=f"{nvidia_smi_bin} timed out after {timeout_seconds:.1f}s (GPU may be wedged)",
        )
    except OSError as exc:
        return GpuHealthResult(healthy=False, reason=f"Failed to execute {nvidia_smi_bin}: {exc}")

    stdout = (completed.stdout or "").strip()
    stderr = (completed.stderr or "").strip()
    combined_lower = f"{stdout}\n{stderr}".lower()

    if completed.returncode != 0:
        detail = stderr or stdout or f"exit code {completed.returncode}"
        return GpuHealthResult(
            healthy=False,
            reason=f"nvidia-smi failed (exit {completed.returncode}): {detail}",
        )

    for marker in _ERROR_MARKERS:
        if marker in combined_lower:
            return GpuHealthResult(healthy=False, reason=f"nvidia-smi reported GPU error: {stdout or stderr}")

    if not stdout:
        return GpuHealthResult(healthy=False, reason="nvidia-smi returned no GPU entries")

    gpus: list[GpuInfo] = []
    for raw_line in stdout.splitlines():
        line = raw_line.strip()
        if not line:
            continue
        fields = [part.strip() for part in line.split(",")]
        if len(fields) < 5:
            return GpuHealthResult(healthy=False, reason=f"Unexpected nvidia-smi output row: {line!r}")
        raw_cap = fields[5] if len(fields) >= 6 else None
        compute_cap = raw_cap if parse_compute_capability(raw_cap) is not None else None
        gpus.append(
            GpuInfo(
                name=fields[0],
                driver_version=fields[1],
                memory_total_mib=fields[2],
                temperature_c=fields[3],
                pstate=fields[4],
                compute_cap=compute_cap,
            )
        )

    if not gpus:
        return GpuHealthResult(healthy=False, reason="nvidia-smi returned zero parseable GPUs")

    if min_driver_version:
        min_tuple = parse_driver_version(min_driver_version)
        for gpu in gpus:
            try:
                actual_tuple = parse_driver_version(gpu.driver_version)
            except ValueError as exc:
                return GpuHealthResult(healthy=False, reason=str(exc), gpus=tuple(gpus))
            if _compare_versions(actual_tuple, min_tuple) < 0:
                return GpuHealthResult(
                    healthy=False,
                    reason=(
                        f"NVIDIA driver {gpu.driver_version} on {gpu.name} is below required "
                        f"minimum {min_driver_version}"
                    ),
                    gpus=tuple(gpus),
                )

    def _format_gpu(gpu: GpuInfo) -> str:
        cap_part = f", sm_{gpu.compute_cap.replace('.', '')}" if gpu.compute_cap else ""
        return (
            f"{gpu.name} (driver {gpu.driver_version}, {gpu.memory_total_mib} MiB, "
            f"{gpu.temperature_c}C, {gpu.pstate}{cap_part})"
        )

    summary = "; ".join(_format_gpu(gpu) for gpu in gpus)
    return GpuHealthResult(healthy=True, reason=summary, gpus=tuple(gpus))
