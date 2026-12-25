"""Main ephemeral GPU runner supervisor loop with health checks, backoff, and signal handling."""

import logging
import signal
import threading
import time
from collections.abc import Callable

import requests

from supervisor.config import SupervisorConfig
from supervisor.executor import ExecutionResult, RunnerExecutor
from supervisor.github_auth import GitHubAppClient, make_runner_instance_name
from supervisor.health import GpuHealthResult, check_nvidia_gpu, gpu_capability_labels

logger = logging.getLogger(__name__)

# Distinct exit status (EX_CONFIG) returned when the circuit breaker trips so
# systemd (RestartPreventExitStatus=78) does not restart a persistently broken host.
EXIT_CIRCUIT_BREAKER = 78

# GitHub's run.cmd / run.sh wrappers map fatal Runner.Listener errors to exit 0.
# Runs that exit 0 faster than this threshold are verified against GitHub's API
# so startup crash loops are caught without false-positiving on real completed jobs
# (whose ephemeral registrations GitHub purges asynchronously after exit).
_FAST_EXIT_THRESHOLD_SECONDS = 15.0

type HealthCheckFn = Callable[[], GpuHealthResult]
type SleepFn = Callable[[float, threading.Event], bool]
type ClockFn = Callable[[], float]


def interruptible_sleep(seconds: float, shutdown_event: threading.Event) -> bool:
    """Sleep for `seconds` unless `shutdown_event` is set first. Returns True if interrupted."""
    if seconds <= 0:
        return shutdown_event.is_set()
    return shutdown_event.wait(timeout=seconds)


class RunnerSupervisor:
    """Supervises single-GPU ephemeral GitHub Actions runners one job at a time."""

    def __init__(
        self,
        config: SupervisorConfig,
        github_client: GitHubAppClient,
        executor: RunnerExecutor,
        *,
        health_check: HealthCheckFn | None = None,
        sleep_fn: SleepFn = interruptible_sleep,
        clock_fn: ClockFn = time.monotonic,
        shutdown_event: threading.Event | None = None,
    ) -> None:
        self._config = config
        self._github_client = github_client
        self._executor = executor
        self._health_check: HealthCheckFn = health_check or (
            lambda: check_nvidia_gpu(
                nvidia_smi_bin=config.nvidia_smi_bin,
                min_driver_version=config.min_driver_version,
                timeout_seconds=config.nvidia_smi_timeout_seconds,
            )
        )
        self._sleep_fn = sleep_fn
        self._clock_fn = clock_fn
        self._shutdown_event = shutdown_event or threading.Event()
        self._consecutive_failures = 0

    @property
    def shutdown_event(self) -> threading.Event:
        return self._shutdown_event

    def request_shutdown(self, signum: int | None = None) -> None:
        if not self._shutdown_event.is_set():
            logger.info("Shutdown requested (signal=%s); stopping after current operation", signum)
            self._shutdown_event.set()

    def install_signal_handlers(self) -> None:
        """Register SIGINT and SIGTERM handlers for clean shutdown."""

        def _handler(signum: int, _frame: object) -> None:
            self.request_shutdown(signum)

        signal.signal(signal.SIGINT, _handler)
        if hasattr(signal, "SIGTERM"):
            signal.signal(signal.SIGTERM, _handler)

    def _target_scope(self) -> tuple[str | None, str | None]:
        if self._config.org is not None:
            return None, self._config.org
        return self._config.repo, None

    def _cleanup_runner_best_effort(self, runner_id: int, runner_name: str) -> bool | None:
        """Delete an ephemeral runner registration if it still exists on GitHub.

        Returns True if an unused registration was deleted, False if it was already
        removed (e.g. consumed by a real job), or None if the API check failed.
        """
        if runner_id <= 0:
            return False
        repo, org = self._target_scope()
        try:
            removed = self._github_client.delete_runner(runner_id=runner_id, repo=repo, org=org)
            if removed is True:
                logger.info("Removed unused ephemeral runner registration %s (id=%s)", runner_name, runner_id)
                return True
            return False
        except (requests.RequestException, ValueError) as exc:
            logger.warning("Failed to remove runner registration %s (id=%s): %s", runner_name, runner_id, exc)
            return None

    def _cleanup_stale_offline_runners_best_effort(self) -> None:
        repo, org = self._target_scope()
        try:
            deleted = self._github_client.cleanup_offline_runners(
                name_prefix=self._config.runner_name,
                repo=repo,
                org=org,
            )
            if isinstance(deleted, int) and deleted > 0:
                logger.info(
                    "Cleaned up %d stale offline runner registration(s) for %s",
                    deleted,
                    self._config.runner_name,
                )
        except (requests.RequestException, ValueError) as exc:
            logger.warning(
                "Failed to sweep stale offline runners for %s: %s",
                self._config.runner_name,
                exc,
            )

    def run_cycle(self) -> bool:
        """Run one pre-flight -> JIT mint -> execute cycle.

        Returns True when a runner executed cleanly (exit code 0), or False when an error
        or unhealthy GPU occurred (incrementing backoff).
        """
        health = self._health_check()
        if not health.healthy:
            self._consecutive_failures += 1
            logger.error(
                "Pre-flight GPU health check failed (failure #%d): %s",
                self._consecutive_failures,
                health.reason,
            )
            return False

        logger.info("GPU healthy: %s", health.reason)

        effective_labels = tuple(dict.fromkeys((*self._config.labels, *gpu_capability_labels(health.gpus))))

        instance_name = make_runner_instance_name(
            self._config.runner_name,
            unique_suffix=self._config.unique_name_suffix,
        )
        try:
            jit_config = self._github_client.generate_jitconfig(
                name=instance_name,
                labels=effective_labels,
                repo=self._config.repo if self._config.org is None else None,
                org=self._config.org,
                runner_group_id=self._config.runner_group_id,
                work_folder=self._config.work_folder,
            )
        except (requests.RequestException, ValueError, KeyError) as exc:
            self._consecutive_failures += 1
            logger.error(
                "Failed to mint JIT config for %s (failure #%d): %s",
                instance_name,
                self._consecutive_failures,
                exc,
            )
            return False

        logger.info(
            "Minted ephemeral JIT config for runner %s (id=%s, labels=%s)",
            jit_config.runner_name,
            jit_config.runner_id,
            ",".join(effective_labels),
        )

        started = self._clock_fn()
        try:
            result: ExecutionResult = self._executor.run_once(jit_config, self._shutdown_event)
        except OSError as exc:
            self._consecutive_failures += 1
            logger.error(
                "Runner execution failed to launch for %s (failure #%d): %s",
                jit_config.runner_name,
                self._consecutive_failures,
                exc,
            )
            self._cleanup_runner_best_effort(jit_config.runner_id, jit_config.runner_name)
            return False
        elapsed = self._clock_fn() - started

        if result.terminated_by_signal:
            logger.info("Runner %s stopped due to supervisor shutdown", jit_config.runner_name)
            self._cleanup_runner_best_effort(jit_config.runner_id, jit_config.runner_name)
            return True

        if result.exit_code == 0:
            # GitHub deletes completed ephemeral runner registrations asynchronously
            # after Runner.Listener exits, so DELETE can return 204 even after a real
            # succeeded job. Only probe/treat exit 0 as a potential masked startup
            # crash when the runner exited suspiciously quickly.
            if elapsed >= _FAST_EXIT_THRESHOLD_SECONDS:
                self._consecutive_failures = 0
                logger.info("Ephemeral runner %s completed cleanly after %.1fs", jit_config.runner_name, elapsed)
                return True
            removed = self._cleanup_runner_best_effort(jit_config.runner_id, jit_config.runner_name)
            if removed is False:
                self._consecutive_failures = 0
                logger.info("Ephemeral runner %s completed cleanly after %.1fs", jit_config.runner_name, elapsed)
                return True
            self._consecutive_failures += 1
            logger.error(
                "Runner %s exited with status 0 after %.1fs without consuming its JIT registration "
                "(failure #%d); running post-failure GPU check",
                jit_config.runner_name,
                elapsed,
                self._consecutive_failures,
            )
            post_health = self._health_check()
            if not post_health.healthy:
                logger.error("Post-failure GPU health check FAILED: %s", post_health.reason)
            else:
                logger.info("Post-failure GPU health check passed: %s", post_health.reason)
            return False

        self._consecutive_failures += 1
        logger.warning(
            "Runner %s exited with non-zero status %d (failure #%d); running post-failure GPU check",
            jit_config.runner_name,
            result.exit_code,
            self._consecutive_failures,
        )
        self._cleanup_runner_best_effort(jit_config.runner_id, jit_config.runner_name)
        post_health = self._health_check()
        if not post_health.healthy:
            logger.error("Post-failure GPU health check FAILED: %s", post_health.reason)
        else:
            logger.info("Post-failure GPU health check passed: %s", post_health.reason)
        return False

    def run_forever(self) -> int:
        """Run supervisor cycles until shutdown (or once when config.once is True)."""
        logger.info(
            "Starting Halide GPU runner supervisor (mode=%s, name=%s, target=%s, labels=%s)",
            self._config.mode,
            self._config.runner_name,
            f"org:{self._config.org}" if self._config.org else f"repo:{self._config.repo}",
            ",".join(self._config.labels),
        )
        if not self._shutdown_event.is_set():
            self._cleanup_stale_offline_runners_best_effort()
        while not self._shutdown_event.is_set():
            ok = self.run_cycle()
            if self._config.once:
                return 0 if ok else 1
            if self._shutdown_event.is_set():
                break
            if not ok:
                max_failures = self._config.max_consecutive_failures
                if max_failures > 0 and self._consecutive_failures >= max_failures:
                    logger.critical(
                        "Circuit breaker tripped after %d consecutive failures; stopping supervisor (exit %d)",
                        self._consecutive_failures,
                        EXIT_CIRCUIT_BREAKER,
                    )
                    return EXIT_CIRCUIT_BREAKER
                delay = self._config.backoff.delay_for_attempt(self._consecutive_failures)
                logger.warning("Backing off for %.1fs before next attempt", delay)
                self._sleep_fn(delay, self._shutdown_event)

        logger.info("Supervisor stopped cleanly")
        return 0
