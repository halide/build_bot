"""Unit tests for the Halide ephemeral GPU runner supervisor."""

import stat
import subprocess
import sys
import threading
from datetime import UTC, datetime
from pathlib import Path
from unittest.mock import MagicMock, Mock, patch

import jwt
import pytest
import requests
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import rsa
from supervisor.cli import parse_config
from supervisor.config import (
    DEFAULT_CLIENT_ID,
    DEFAULT_INSTALLATION_ID,
    DEFAULT_LINUX_LABELS,
    DEFAULT_WINDOWS_LABELS,
    BackoffConfig,
    LinuxDockerConfig,
    SupervisorConfig,
    WindowsNativeConfig,
)
from supervisor.executor import (
    ExecutionResult,
    LinuxDockerExecutor,
    WindowsNativeExecutor,
    clean_directory_contents,
    sanitize_container_name,
)
from supervisor.github_auth import (
    GitHubAppClient,
    JitConfig,
    load_private_key,
    make_runner_instance_name,
)
from supervisor.health import (
    GpuHealthResult,
    GpuInfo,
    check_nvidia_gpu,
    gpu_capability_labels,
    parse_compute_capability,
    parse_driver_version,
)
from supervisor.loop import EXIT_CIRCUIT_BREAKER, RunnerSupervisor


@pytest.fixture(scope="module")
def rsa_keypair() -> tuple[str, str]:
    """Generate a throwaway RSA keypair for RS256 JWT tests."""
    private_key = rsa.generate_private_key(public_exponent=65537, key_size=2048)
    private_pem = private_key.private_bytes(
        encoding=serialization.Encoding.PEM,
        format=serialization.PrivateFormat.PKCS8,
        encryption_algorithm=serialization.NoEncryption(),
    ).decode("ascii")
    public_pem = (
        private_key.public_key()
        .public_bytes(
            encoding=serialization.Encoding.PEM,
            format=serialization.PublicFormat.SubjectPublicKeyInfo,
        )
        .decode("ascii")
    )
    return private_pem, public_pem


def _mock_response(status_code: int = 200, json_data: dict[str, object] | None = None) -> Mock:
    resp = Mock(spec=requests.Response)
    resp.status_code = status_code
    resp.json.return_value = json_data or {}
    if status_code >= 400:
        resp.raise_for_status.side_effect = requests.HTTPError(f"HTTP {status_code}", response=resp)
    else:
        resp.raise_for_status.return_value = None
    return resp


# ── GitHub App auth & generate-jitconfig tests ────────────────────────────────


def test_create_app_jwt_rs256_claims(rsa_keypair: tuple[str, str]) -> None:
    private_pem, public_pem = rsa_keypair
    now = 1_750_000_000.0
    client = GitHubAppClient(
        client_id=DEFAULT_CLIENT_ID,
        private_key=private_pem,
        installation_id=DEFAULT_INSTALLATION_ID,
        clock=lambda: now,
    )

    token = client.create_app_jwt()
    decoded = jwt.decode(
        token,
        public_pem,
        algorithms=["RS256"],
        options={"verify_exp": False},
    )
    assert decoded["iss"] == DEFAULT_CLIENT_ID
    assert decoded["iat"] == int(now) - 60
    assert decoded["exp"] == int(now) + 300


def test_http_error_includes_github_message(rsa_keypair: tuple[str, str]) -> None:
    private_pem, _ = rsa_keypair
    session = Mock(spec=requests.Session)
    session.post.return_value = _mock_response(
        401,
        {"message": "'Expiration time' claim ('exp') is too far in the future"},
    )
    client = GitHubAppClient(
        client_id=DEFAULT_CLIENT_ID,
        private_key=private_pem,
        installation_id=DEFAULT_INSTALLATION_ID,
        session=session,
    )

    with pytest.raises(requests.HTTPError, match="too far in the future"):
        client.get_installation_token()


def test_installation_token_caching_and_refresh(rsa_keypair: tuple[str, str]) -> None:
    private_pem, public_pem = rsa_keypair
    current_time = [1_750_000_000.0]
    first_expiry = datetime.fromtimestamp(current_time[0] + 3600, tz=UTC).isoformat().replace("+00:00", "Z")
    second_expiry = datetime.fromtimestamp(current_time[0] + 7200, tz=UTC).isoformat().replace("+00:00", "Z")
    session = Mock(spec=requests.Session)
    session.post.side_effect = [
        _mock_response(201, {"token": "ghs_first_token", "expires_at": first_expiry}),
        _mock_response(201, {"token": "ghs_second_token", "expires_at": second_expiry}),
    ]

    client = GitHubAppClient(
        client_id=DEFAULT_CLIENT_ID,
        private_key=private_pem,
        installation_id=DEFAULT_INSTALLATION_ID,
        session=session,
        clock=lambda: current_time[0],
    )

    first = client.get_installation_token()
    assert first == "ghs_first_token"
    # Second call before expiry hits cache without making an HTTP request.
    assert client.get_installation_token() == "ghs_first_token"
    assert session.post.call_count == 1

    # Verify the JWT sent in Authorization header is valid and signed by our key.
    post_call = session.post.call_args
    assert post_call.args[0] == f"https://api.github.com/app/installations/{DEFAULT_INSTALLATION_ID}/access_tokens"
    auth_header = post_call.kwargs["headers"]["Authorization"]
    assert auth_header.startswith("Bearer ")
    jwt.decode(auth_header.removeprefix("Bearer "), public_pem, algorithms=["RS256"], options={"verify_exp": False})

    # Advance past expiry and confirm a fresh token is minted.
    current_time[0] += 4000.0
    assert client.get_installation_token() == "ghs_second_token"
    assert session.post.call_count == 2


def test_generate_jitconfig_repo_endpoint_and_payload(rsa_keypair: tuple[str, str]) -> None:
    private_pem, _ = rsa_keypair
    session = Mock(spec=requests.Session)
    session.post.side_effect = [
        _mock_response(201, {"token": "ghs_install_tok"}),
        _mock_response(
            201,
            {
                "runner": {"id": 9001, "name": "linux-gpu-1-deadbeef"},
                "encoded_jit_config": "SUPER_SECRET_JIT_BLOB",
            },
        ),
    ]

    client = GitHubAppClient(
        client_id=DEFAULT_CLIENT_ID,
        private_key=private_pem,
        installation_id=DEFAULT_INSTALLATION_ID,
        session=session,
    )

    jit = client.generate_jitconfig(
        name="linux-gpu-1-deadbeef",
        labels=DEFAULT_LINUX_LABELS,
        repo="halide/Halide",
        runner_group_id=1,
        work_folder="_work",
    )

    assert jit == JitConfig(
        runner_id=9001,
        runner_name="linux-gpu-1-deadbeef",
        encoded_jit_config="SUPER_SECRET_JIT_BLOB",
    )
    assert "SUPER_SECRET_JIT_BLOB" not in repr(jit)
    assert "<redacted>" in repr(jit)

    jit_call = session.post.call_args_list[1]
    assert jit_call.args[0] == "https://api.github.com/repos/halide/Halide/actions/runners/generate-jitconfig"
    assert jit_call.kwargs["headers"]["Authorization"] == "Bearer ghs_install_tok"
    assert jit_call.kwargs["headers"]["Accept"] == "application/vnd.github+json"
    assert jit_call.kwargs["json"] == {
        "name": "linux-gpu-1-deadbeef",
        "runner_group_id": 1,
        "labels": list(DEFAULT_LINUX_LABELS),
        "work_folder": "_work",
    }


def test_generate_jitconfig_org_endpoint_and_401_retry(rsa_keypair: tuple[str, str]) -> None:
    private_pem, _ = rsa_keypair
    session = Mock(spec=requests.Session)
    session.post.side_effect = [
        _mock_response(201, {"token": "ghs_stale"}),
        _mock_response(401, {"message": "Bad credentials"}),
        _mock_response(201, {"token": "ghs_refreshed"}),
        _mock_response(
            201,
            {"runner": {"id": 77, "name": "win-gpu-3"}, "encoded_jit_config": "FRESH_JIT"},
        ),
    ]

    client = GitHubAppClient(
        client_id=DEFAULT_CLIENT_ID,
        private_key=private_pem,
        installation_id=DEFAULT_INSTALLATION_ID,
        session=session,
    )

    jit = client.generate_jitconfig(
        name="win-gpu-3",
        labels=DEFAULT_WINDOWS_LABELS,
        org="halide",
        runner_group_id=3,
    )
    assert jit.encoded_jit_config == "FRESH_JIT"
    assert (
        session.post.call_args_list[1].args[0]
        == "https://api.github.com/orgs/halide/actions/runners/generate-jitconfig"
    )
    assert session.post.call_args_list[3].kwargs["headers"]["Authorization"] == "Bearer ghs_refreshed"


def test_load_private_key_validation_and_permission_warning(
    tmp_path: Path,
    caplog: pytest.LogCaptureFixture,
) -> None:
    missing = tmp_path / "missing.pem"
    with pytest.raises(FileNotFoundError):
        load_private_key(missing)

    empty = tmp_path / "empty.pem"
    empty.write_text("   \n", encoding="utf-8")
    with pytest.raises(ValueError, match="empty"):
        load_private_key(empty)

    key_file = tmp_path / "key.pem"
    key_file.write_text("-----BEGIN PRIVATE KEY-----\nabc\n-----END PRIVATE KEY-----\n", encoding="utf-8")
    if sys.platform != "win32":
        key_file.chmod(0o644)
        with caplog.at_level("WARNING"):
            loaded = load_private_key(key_file)
        assert "world-accessible" in caplog.text
    else:
        loaded = load_private_key(key_file)
    assert loaded.startswith("-----BEGIN PRIVATE KEY-----")


def test_make_runner_instance_name_length_and_uniqueness() -> None:
    fixed = make_runner_instance_name("linux-gpu-1", unique_suffix=False)
    assert fixed == "linux-gpu-1"

    with_suffix = make_runner_instance_name("linux-gpu-1", unique_suffix=True, suffix="a1b2c3d4")
    assert with_suffix == "linux-gpu-1-a1b2c3d4"

    long_name = make_runner_instance_name("x" * 80, unique_suffix=True, suffix="deadbeef")
    assert len(long_name) == 64
    assert long_name.endswith("-deadbeef")


# ── nvidia-smi health check & backoff tests ───────────────────────────────────


def test_parse_driver_version() -> None:
    assert parse_driver_version("575.51.03") == (575, 51, 3)
    assert parse_driver_version("576.02") == (576, 2)
    with pytest.raises(ValueError):
        parse_driver_version("not-a-version")


def test_check_nvidia_gpu_healthy() -> None:
    completed = subprocess.CompletedProcess(
        args=["nvidia-smi"],
        returncode=0,
        stdout="NVIDIA GeForce RTX 4090, 575.57.08, 24564, 34, P8, 8.9\n",
        stderr="",
    )
    with patch("supervisor.health.subprocess.run", return_value=completed) as mock_run:
        result = check_nvidia_gpu(min_driver_version="575.51.03")

    assert result.healthy is True
    assert len(result.gpus) == 1
    assert result.gpus[0] == GpuInfo(
        name="NVIDIA GeForce RTX 4090",
        driver_version="575.57.08",
        memory_total_mib="24564",
        temperature_c="34",
        pstate="P8",
        compute_cap="8.9",
    )
    assert "RTX 4090" in result.reason
    assert "sm_89" in result.reason
    mock_run.assert_called_once()


def test_compute_capability_parsing_and_labels() -> None:
    assert parse_compute_capability("8.6") == (8, 6)
    assert parse_compute_capability("7.5") == (7, 5)
    assert parse_compute_capability("[N/A]") is None
    assert parse_compute_capability(None) is None

    rtx2080 = GpuInfo("NVIDIA GeForce RTX 2080", "621.47", "8192", "34", "P8", "7.5")
    rtx3070 = GpuInfo("NVIDIA GeForce RTX 3070", "620.73.04", "8192", "38", "P8", "8.6")
    rtx4060 = GpuInfo("NVIDIA GeForce RTX 4060", "610.88", "8192", "35", "P8", "8.9")
    unknown = GpuInfo("NVIDIA GPU", "610.88", "8192", "35", "P8", None)

    assert gpu_capability_labels(()) == ()
    assert gpu_capability_labels((rtx2080,)) == ()
    assert gpu_capability_labels((rtx3070,)) == ("sm80",)
    assert gpu_capability_labels((rtx4060,)) == ("sm80",)
    assert gpu_capability_labels((rtx3070, rtx2080)) == ()
    assert gpu_capability_labels((rtx3070, unknown)) == ()


def test_supervisor_appends_sm80_label_from_gpu_compute_capability(tmp_path: Path) -> None:
    key_path = tmp_path / "key.pem"
    key_path.write_text("dummy", encoding="utf-8")

    for gpu, expect_sm80 in (
        (GpuInfo("RTX 4060", "610.88", "8192", "35", "P8", "8.9"), True),
        (GpuInfo("RTX 2080", "621.47", "8192", "34", "P8", "7.5"), False),
    ):
        config = SupervisorConfig(
            mode="windows-native",
            runner_name="win-worker",
            org="halide",
            private_key_path=key_path,
            labels=DEFAULT_WINDOWS_LABELS,
            once=True,
            windows_native=WindowsNativeConfig(runner_dir=tmp_path),
        )
        github_client = Mock(spec=GitHubAppClient)
        github_client.cleanup_offline_runners.return_value = 0
        github_client.generate_jitconfig.return_value = JitConfig(
            runner_id=1, runner_name="win-worker-1234", encoded_jit_config="JIT"
        )
        github_client.delete_runner.return_value = False
        executor = Mock()
        executor.run_once.return_value = ExecutionResult(exit_code=0)

        supervisor = RunnerSupervisor(
            config,
            github_client,
            executor,
            health_check=lambda g=gpu: GpuHealthResult(healthy=True, reason="ok", gpus=(g,)),
        )
        assert supervisor.run_forever() == 0
        minted_labels = github_client.generate_jitconfig.call_args.kwargs["labels"]
        assert ("sm80" in minted_labels) is expect_sm80
        assert len(minted_labels) == len(set(minted_labels))


def test_check_nvidia_gpu_rejects_old_driver() -> None:
    completed = subprocess.CompletedProcess(
        args=["nvidia-smi"],
        returncode=0,
        stdout="NVIDIA GeForce RTX 3090, 550.90.07, 24576, 40, P8\n",
        stderr="",
    )
    with patch("supervisor.health.subprocess.run", return_value=completed):
        result = check_nvidia_gpu(min_driver_version="575.0")

    assert result.healthy is False
    assert "550.90.07" in result.reason
    assert "575.0" in result.reason


@pytest.mark.parametrize(
    ("side_effect", "return_value", "expected_fragment"),
    [
        (FileNotFoundError("nvidia-smi"), None, "not found"),
        (subprocess.TimeoutExpired(cmd=["nvidia-smi"], timeout=15.0), None, "timed out"),
        (
            None,
            subprocess.CompletedProcess(
                args=["nvidia-smi"],
                returncode=9,
                stdout="",
                stderr="Unable to determine the device handle for GPU 0000:01:00.0: GPU is lost",
            ),
            "GPU is lost",
        ),
        (
            None,
            subprocess.CompletedProcess(
                args=["nvidia-smi"],
                returncode=0,
                stdout="NVIDIA GeForce RTX 4090, 575.57.08, ERR!, 34, P8\n",
                stderr="",
            ),
            "GPU error",
        ),
        (
            None,
            subprocess.CompletedProcess(args=["nvidia-smi"], returncode=0, stdout="\n", stderr=""),
            "no GPU entries",
        ),
    ],
)
def test_check_nvidia_gpu_failure_modes(
    side_effect: Exception | None,
    return_value: subprocess.CompletedProcess[str] | None,
    expected_fragment: str,
) -> None:
    with patch("supervisor.health.subprocess.run", side_effect=side_effect, return_value=return_value):
        result = check_nvidia_gpu()
    assert result.healthy is False
    assert expected_fragment.lower() in result.reason.lower()


def test_backoff_config_exponential_progression() -> None:
    backoff = BackoffConfig(initial_seconds=10.0, max_seconds=60.0, multiplier=2.0)
    assert backoff.delay_for_attempt(0) == 0.0
    assert backoff.delay_for_attempt(1) == 10.0
    assert backoff.delay_for_attempt(2) == 20.0
    assert backoff.delay_for_attempt(3) == 40.0
    assert backoff.delay_for_attempt(4) == 60.0
    assert backoff.delay_for_attempt(10) == 60.0


# ── Linux Docker executor tests ───────────────────────────────────────────────


def test_linux_docker_command_construction_and_secret_isolation(tmp_path: Path) -> None:
    key_path = tmp_path / "github_app_private_key.pem"
    key_path.write_text("secret-key", encoding="utf-8")

    executor = LinuxDockerExecutor(
        LinuxDockerConfig(
            image="halide-gpu-runner:latest",
            gpus="all",
            shm_size="2g",
            nvidia_driver_capabilities="compute,utility,graphics",
        ),
        private_key_path=key_path,
        base_env={
            "PATH": "/usr/local/bin:/usr/bin",
            "HOME": "/var/lib/halide-runner",
            "DOCKER_HOST": "unix:///var/run/docker.sock",
            "HALIDE_RUNNER_PRIVATE_KEY_FILE": str(key_path),
            "AWS_SECRET_ACCESS_KEY": "should-not-leak",
        },
    )
    jit = JitConfig(runner_id=42, runner_name="linux-gpu-1-aabbccdd", encoded_jit_config="TOP_SECRET_JIT")

    cmd, env, container_name = executor.build_command(jit)

    assert container_name == "halide-gpu-runner-linux-gpu-1-aabbccdd"
    assert cmd == [
        "docker",
        "run",
        "--rm",
        "--init",
        "--gpus",
        "all",
        "--shm-size",
        "2g",
        "--name",
        "halide-gpu-runner-linux-gpu-1-aabbccdd",
        "-e",
        "NVIDIA_DRIVER_CAPABILITIES=compute,utility,graphics",
        "-e",
        "ACTIONS_RUNNER_INPUT_JITCONFIG",
        "halide-gpu-runner:latest",
    ]

    # Verify the private key is NEVER mounted or referenced anywhere.
    joined_cmd = " ".join(cmd)
    assert "-v" not in cmd
    assert "--volume" not in cmd
    assert "--mount" not in cmd
    assert str(key_path) not in joined_cmd
    assert key_path.name not in joined_cmd

    # Verify JIT config is passed ONLY via env (never argv) and host secrets don't leak.
    assert "TOP_SECRET_JIT" not in joined_cmd
    assert env["ACTIONS_RUNNER_INPUT_JITCONFIG"] == "TOP_SECRET_JIT"
    assert env["PATH"] == "/usr/local/bin:/usr/bin"
    assert env["DOCKER_HOST"] == "unix:///var/run/docker.sock"
    assert "HALIDE_RUNNER_PRIVATE_KEY_FILE" not in env
    assert "AWS_SECRET_ACCESS_KEY" not in env


def test_linux_docker_refuses_mounting_private_key(tmp_path: Path) -> None:
    key_path = tmp_path / "github_app_private_key.pem"
    key_path.write_text("secret-key", encoding="utf-8")

    executor = LinuxDockerExecutor(
        LinuxDockerConfig(extra_args=("-v", f"{key_path}:/key.pem:ro")),
        private_key_path=key_path,
    )
    jit = JitConfig(runner_id=1, runner_name="linux-gpu-1", encoded_jit_config="JIT")

    with pytest.raises(ValueError, match="host private key"):
        executor.build_command(jit)


def test_linux_docker_run_once_handles_shutdown_gracefully() -> None:
    executor = LinuxDockerExecutor(LinuxDockerConfig(stop_timeout_seconds=12))
    jit = JitConfig(runner_id=1, runner_name="linux-gpu-1-1234", encoded_jit_config="JIT")
    shutdown_event = threading.Event()

    proc = MagicMock()
    proc.pid = 4321
    proc.returncode = 143

    wait_calls = 0

    def fake_wait(timeout: float | None = None) -> int:
        nonlocal wait_calls
        wait_calls += 1
        if wait_calls == 1:
            shutdown_event.set()
            raise subprocess.TimeoutExpired(cmd=["docker"], timeout=timeout or 0.5)
        return 143

    proc.wait.side_effect = fake_wait

    with (
        patch("supervisor.executor.subprocess.Popen", return_value=proc) as mock_popen,
        patch("supervisor.executor.subprocess.run") as mock_stop,
    ):
        result = executor.run_once(jit, shutdown_event)

    assert result == ExecutionResult(exit_code=143, terminated_by_signal=True)
    mock_popen.assert_called_once()
    mock_stop.assert_called_once()
    stop_cmd = mock_stop.call_args.args[0]
    assert stop_cmd == ["docker", "stop", "--time", "12", "halide-gpu-runner-linux-gpu-1-1234"]


def test_sanitize_container_name() -> None:
    assert sanitize_container_name("linux-gpu-1/foo bar") == "halide-gpu-runner-linux-gpu-1-foo-bar"


# ── Windows native cleanup & run.cmd executor tests ───────────────────────────


def test_windows_cleanup_wipes_work_and_temp_including_readonly(tmp_path: Path) -> None:
    runner_dir = tmp_path / "actions-runner"
    work_dir = runner_dir / "_work"
    nested = work_dir / "Halide" / "build"
    nested.mkdir(parents=True)
    readonly_file = nested / "artifact.dll"
    readonly_file.write_bytes(b"binary")
    readonly_file.chmod(stat.S_IREAD)

    # Simulate stale dotfiles left behind after an abrupt reboot/crash while
    # verifying install metadata (.halide-runner-version) and binaries stay intact.
    for stale_name in (".runner", ".credentials", ".credentials_rsaparams"):
        stale = runner_dir / stale_name
        stale.write_text("stale", encoding="utf-8")
        stale.chmod(stat.S_IREAD)
    version_marker = runner_dir / ".halide-runner-version"
    version_marker.write_text("2.339.1", encoding="utf-8")
    run_cmd = runner_dir / "run.cmd"
    run_cmd.write_text("@echo off\n", encoding="utf-8")

    temp_dir = runner_dir / "_temp"
    temp_dir.mkdir(parents=True)
    (temp_dir / "stale.tmp").write_text("temp data", encoding="utf-8")

    extra_temp = tmp_path / "extra-staging"
    extra_temp.mkdir()
    (extra_temp / "leftover.bin").write_bytes(b"123")

    executor = WindowsNativeExecutor(
        WindowsNativeConfig(
            runner_dir=runner_dir,
            temp_dir=temp_dir,
            extra_cleanup_dirs=(extra_temp,),
        )
    )

    warnings = executor.cleanup_workspace()
    assert warnings == []
    assert not (runner_dir / ".runner").exists()
    assert not (runner_dir / ".credentials").exists()
    assert not (runner_dir / ".credentials_rsaparams").exists()
    assert version_marker.is_file()
    assert run_cmd.is_file()
    assert work_dir.is_dir() and list(work_dir.iterdir()) == []
    assert temp_dir.is_dir() and list(temp_dir.iterdir()) == []
    assert extra_temp.is_dir() and list(extra_temp.iterdir()) == []


def test_clean_directory_contents_refuses_root_path() -> None:
    with pytest.raises(ValueError, match="unsafe"):
        clean_directory_contents(Path("/"))


def test_windows_build_command_and_run_once(tmp_path: Path) -> None:
    runner_dir = tmp_path / "actions-runner"
    runner_dir.mkdir()
    temp_dir = runner_dir / "_temp"
    work_dir = runner_dir / "_work"
    work_dir.mkdir()
    (work_dir / "stale.txt").write_text("before", encoding="utf-8")

    executor = WindowsNativeExecutor(
        WindowsNativeConfig(runner_dir=runner_dir, temp_dir=temp_dir),
        base_env={
            "PATH": r"C:\Windows\System32",
            "HALIDE_RUNNER_PRIVATE_KEY_FILE": r"C:\halide-runner-secrets\github_app_private_key.pem",
            "HALIDE_RUNNER_CLIENT_ID": DEFAULT_CLIENT_ID,
        },
    )
    jit = JitConfig(runner_id=12, runner_name="win-gpu-3-cafe1234", encoded_jit_config="WIN_JIT_PAYLOAD")

    cmd, env = executor.build_command(jit)
    assert cmd == [str(runner_dir / "run.cmd"), "--jitconfig", "WIN_JIT_PAYLOAD"]
    assert env["TEMP"] == str(temp_dir)
    assert env["TMP"] == str(temp_dir)
    assert "HALIDE_RUNNER_PRIVATE_KEY_FILE" not in env
    assert "HALIDE_RUNNER_CLIENT_ID" not in env

    proc = MagicMock()
    proc.returncode = 0

    def fake_popen(popen_cmd: list[str], *, cwd: str, env: dict[str, str]) -> MagicMock:
        # Pre-job cleanup must have already wiped stale files before run.cmd starts.
        assert list(work_dir.iterdir()) == []
        # Simulate job creating output files in _work and _temp.
        (work_dir / "job-output.txt").write_text("after", encoding="utf-8")
        (temp_dir / "scratch.tmp").write_text("after", encoding="utf-8")
        assert popen_cmd == cmd
        assert cwd == str(runner_dir)
        assert env["TEMP"] == str(temp_dir)
        return proc

    with patch("supervisor.executor.subprocess.Popen", side_effect=fake_popen):
        result = executor.run_once(jit, threading.Event())

    assert result == ExecutionResult(exit_code=0, terminated_by_signal=False)
    # Post-job cleanup must have wiped files created during the job.
    assert list(work_dir.iterdir()) == []
    assert list(temp_dir.iterdir()) == []


# ── Supervisor loop & backoff integration tests ───────────────────────────────


def test_supervisor_skips_jit_and_backs_off_when_gpu_unhealthy(tmp_path: Path) -> None:
    key_path = tmp_path / "key.pem"
    key_path.write_text("dummy", encoding="utf-8")
    config = SupervisorConfig(
        mode="linux-docker",
        runner_name="linux-gpu-1",
        private_key_path=key_path,
        labels=DEFAULT_LINUX_LABELS,
        backoff=BackoffConfig(initial_seconds=5.0, max_seconds=20.0, multiplier=2.0),
        linux_docker=LinuxDockerConfig(),
    )

    github_client = Mock(spec=GitHubAppClient)
    executor = Mock()
    shutdown_event = threading.Event()
    recorded_sleeps: list[float] = []

    def fake_sleep(seconds: float, _event: threading.Event) -> bool:
        recorded_sleeps.append(seconds)
        if len(recorded_sleeps) >= 3:
            shutdown_event.set()
        return shutdown_event.is_set()

    supervisor = RunnerSupervisor(
        config,
        github_client,
        executor,
        health_check=lambda: GpuHealthResult(healthy=False, reason="GPU fallen off the bus"),
        sleep_fn=fake_sleep,
        shutdown_event=shutdown_event,
    )

    rc = supervisor.run_forever()
    assert rc == 0
    assert recorded_sleeps == [5.0, 10.0, 20.0]
    github_client.generate_jitconfig.assert_not_called()
    executor.run_once.assert_not_called()


def test_supervisor_runs_post_failure_gpu_check_and_resets_backoff_on_success(tmp_path: Path) -> None:
    key_path = tmp_path / "key.pem"
    key_path.write_text("dummy", encoding="utf-8")
    config = SupervisorConfig(
        mode="linux-docker",
        runner_name="linux-gpu-4",
        private_key_path=key_path,
        labels=DEFAULT_LINUX_LABELS,
        backoff=BackoffConfig(initial_seconds=10.0, max_seconds=60.0, multiplier=2.0),
        linux_docker=LinuxDockerConfig(),
    )

    github_client = Mock(spec=GitHubAppClient)
    github_client.generate_jitconfig.return_value = JitConfig(
        runner_id=10,
        runner_name="linux-gpu-4-11223344",
        encoded_jit_config="JIT",
    )

    health_calls = 0

    def health_check() -> GpuHealthResult:
        nonlocal health_calls
        health_calls += 1
        return GpuHealthResult(healthy=True, reason="RTX 4090 healthy")

    shutdown_event = threading.Event()
    recorded_sleeps: list[float] = []

    # Cycle 1: runner fails -> post-failure health check -> backoff 10s
    # Cycle 2: runner succeeds -> resets backoff -> no sleep
    # Cycle 3: runner fails -> backoff restarts at 10s (not 20s!), then stop
    outcomes = iter(
        [
            ExecutionResult(exit_code=1),
            ExecutionResult(exit_code=0),
            ExecutionResult(exit_code=2),
        ]
    )

    executor = Mock()
    executor.run_once.side_effect = lambda _jit, _evt: next(outcomes)

    def fake_sleep(seconds: float, _event: threading.Event) -> bool:
        recorded_sleeps.append(seconds)
        if len(recorded_sleeps) >= 2:
            shutdown_event.set()
        return shutdown_event.is_set()

    supervisor = RunnerSupervisor(
        config,
        github_client,
        executor,
        health_check=health_check,
        sleep_fn=fake_sleep,
        shutdown_event=shutdown_event,
    )

    rc = supervisor.run_forever()
    assert rc == 0
    assert recorded_sleeps == [10.0, 10.0]
    # 3 pre-flight checks + 2 post-failure checks = 5 calls total.
    assert health_calls == 5


def test_supervisor_once_mode_exit_codes(tmp_path: Path) -> None:
    key_path = tmp_path / "key.pem"
    key_path.write_text("dummy", encoding="utf-8")
    config = SupervisorConfig(
        mode="linux-docker",
        runner_name="linux-gpu-1",
        private_key_path=key_path,
        labels=DEFAULT_LINUX_LABELS,
        once=True,
        linux_docker=LinuxDockerConfig(),
    )

    github_client = Mock(spec=GitHubAppClient)
    github_client.generate_jitconfig.side_effect = requests.ConnectionError("network down")
    executor = Mock()

    supervisor = RunnerSupervisor(
        config,
        github_client,
        executor,
        health_check=lambda: GpuHealthResult(healthy=True, reason="ok"),
    )
    assert supervisor.run_forever() == 1
    executor.run_once.assert_not_called()


def test_delete_runner_and_cleanup_offline_runners(rsa_keypair: tuple[str, str]) -> None:
    private_pem, _ = rsa_keypair
    session = Mock(spec=requests.Session)
    session.post.return_value = _mock_response(
        201,
        {"token": "ghs_tok", "expires_at": "2099-01-01T00:00:00Z"},
    )
    session.get.return_value = _mock_response(
        200,
        {
            "runners": [
                {"id": 101, "name": "linux-worker-1-aaaa1111", "status": "offline", "busy": False},
                {"id": 102, "name": "linux-worker-1-bbbb2222", "status": "online", "busy": False},
                {"id": 103, "name": "linux-worker-1-cccc3333", "status": "offline", "busy": True},
                {"id": 104, "name": "linux-worker-10-dddd4444", "status": "offline", "busy": False},
                {"id": 105, "name": "linux-worker-1-eeee5555", "status": "offline", "busy": False},
            ]
        },
    )
    session.delete.side_effect = [
        _mock_response(204),
        _mock_response(404),
    ]

    client = GitHubAppClient(
        client_id=DEFAULT_CLIENT_ID,
        private_key=private_pem,
        installation_id=DEFAULT_INSTALLATION_ID,
        session=session,
    )

    deleted = client.cleanup_offline_runners(name_prefix="linux-worker-1", org="halide")
    assert deleted == 1
    assert session.delete.call_count == 2
    assert session.delete.call_args_list[0].args[0].endswith("/orgs/halide/actions/runners/101")
    assert session.delete.call_args_list[1].args[0].endswith("/orgs/halide/actions/runners/105")


def test_supervisor_cleans_up_stale_runners_on_startup_and_shutdown(tmp_path: Path) -> None:
    key_path = tmp_path / "key.pem"
    key_path.write_text("dummy", encoding="utf-8")
    config = SupervisorConfig(
        mode="linux-docker",
        runner_name="linux-worker-1",
        org="halide",
        private_key_path=key_path,
        labels=DEFAULT_LINUX_LABELS,
        once=True,
        linux_docker=LinuxDockerConfig(),
    )

    github_client = Mock(spec=GitHubAppClient)
    github_client.cleanup_offline_runners.return_value = 2
    github_client.generate_jitconfig.return_value = JitConfig(
        runner_id=777,
        runner_name="linux-worker-1-deadbeef",
        encoded_jit_config="JIT",
    )
    github_client.delete_runner.return_value = True

    executor = Mock()
    executor.run_once.return_value = ExecutionResult(exit_code=143, terminated_by_signal=True)

    supervisor = RunnerSupervisor(
        config,
        github_client,
        executor,
        health_check=lambda: GpuHealthResult(healthy=True, reason="ok"),
    )

    assert supervisor.run_forever() == 0
    github_client.cleanup_offline_runners.assert_called_once_with(
        name_prefix="linux-worker-1",
        repo=None,
        org="halide",
    )
    github_client.delete_runner.assert_called_once_with(
        runner_id=777,
        repo=None,
        org="halide",
    )


def test_supervisor_treats_exit_0_with_unused_registration_as_failure_and_trips_circuit_breaker(
    tmp_path: Path,
) -> None:
    key_path = tmp_path / "key.pem"
    key_path.write_text("dummy", encoding="utf-8")
    config = SupervisorConfig(
        mode="windows-native",
        runner_name="win-worker-3",
        org="halide",
        private_key_path=key_path,
        labels=DEFAULT_WINDOWS_LABELS,
        max_consecutive_failures=3,
        backoff=BackoffConfig(initial_seconds=10.0, max_seconds=60.0, multiplier=2.0),
        windows_native=WindowsNativeConfig(runner_dir=tmp_path),
    )

    github_client = Mock(spec=GitHubAppClient)
    github_client.cleanup_offline_runners.return_value = 0
    github_client.generate_jitconfig.side_effect = [
        JitConfig(runner_id=100 + i, runner_name=f"win-worker-3-{i}", encoded_jit_config="JIT") for i in range(5)
    ]
    # Returning True from delete_runner proves the runner exited 0 (e.g. run.cmd
    # masking UnauthorizedAccessException) without ever consuming its JIT config.
    github_client.delete_runner.return_value = True

    executor = Mock()
    executor.run_once.return_value = ExecutionResult(exit_code=0)

    recorded_sleeps: list[float] = []
    supervisor = RunnerSupervisor(
        config,
        github_client,
        executor,
        health_check=lambda: GpuHealthResult(healthy=True, reason="RTX 2080 healthy"),
        sleep_fn=lambda seconds, _evt: (recorded_sleeps.append(seconds), False)[1],
    )

    rc = supervisor.run_forever()
    assert rc == EXIT_CIRCUIT_BREAKER
    assert executor.run_once.call_count == 3
    assert github_client.delete_runner.call_count == 3
    # Sleeps occur after failure #1 (10s) and failure #2 (20s); failure #3 trips breaker immediately.
    assert recorded_sleeps == [10.0, 20.0]


def test_supervisor_fast_unverified_exit_0_counts_as_failure(tmp_path: Path) -> None:
    key_path = tmp_path / "key.pem"
    key_path.write_text("dummy", encoding="utf-8")
    config = SupervisorConfig(
        mode="linux-docker",
        runner_name="linux-worker-1",
        org="halide",
        private_key_path=key_path,
        labels=DEFAULT_LINUX_LABELS,
        max_consecutive_failures=2,
        backoff=BackoffConfig(initial_seconds=5.0, max_seconds=20.0, multiplier=2.0),
        linux_docker=LinuxDockerConfig(),
    )

    github_client = Mock(spec=GitHubAppClient)
    github_client.cleanup_offline_runners.return_value = 0
    github_client.generate_jitconfig.return_value = JitConfig(
        runner_id=50,
        runner_name="linux-worker-1-abcd",
        encoded_jit_config="JIT",
    )
    # Simulate DELETE API failing during a sub-second crash masked as exit 0.
    github_client.delete_runner.side_effect = requests.ConnectionError("transient api error")

    executor = Mock()
    executor.run_once.return_value = ExecutionResult(exit_code=0)

    clock_values = iter([100.0, 100.4, 105.0, 105.3])
    recorded_sleeps: list[float] = []
    supervisor = RunnerSupervisor(
        config,
        github_client,
        executor,
        health_check=lambda: GpuHealthResult(healthy=True, reason="ok"),
        sleep_fn=lambda seconds, _evt: (recorded_sleeps.append(seconds), False)[1],
        clock_fn=lambda: next(clock_values),
    )

    rc = supervisor.run_forever()
    assert rc == EXIT_CIRCUIT_BREAKER
    assert executor.run_once.call_count == 2
    assert recorded_sleeps == [5.0]


def test_supervisor_real_completed_job_resets_failure_counter(tmp_path: Path) -> None:
    key_path = tmp_path / "key.pem"
    key_path.write_text("dummy", encoding="utf-8")
    config = SupervisorConfig(
        mode="linux-docker",
        runner_name="linux-worker-1",
        org="halide",
        private_key_path=key_path,
        labels=DEFAULT_LINUX_LABELS,
        max_consecutive_failures=2,
        linux_docker=LinuxDockerConfig(),
    )

    github_client = Mock(spec=GitHubAppClient)
    github_client.cleanup_offline_runners.return_value = 0
    github_client.generate_jitconfig.return_value = JitConfig(
        runner_id=60,
        runner_name="linux-worker-1-ok",
        encoded_jit_config="JIT",
    )
    # 1st attempt: fast exit + unused registration removed (failure #1)
    # 2nd attempt: long-running real job (120s) completes cleanly without calling delete_runner -> resets!
    # 3rd attempt: fast exit + unused registration removed (failure #1 again, should NOT trip breaker of 2)
    github_client.delete_runner.return_value = True
    clock_values = iter([0.0, 2.0, 10.0, 130.0, 140.0, 141.5])

    shutdown_event = threading.Event()
    recorded_sleeps: list[float] = []

    def fake_sleep(seconds: float, _evt: threading.Event) -> bool:
        recorded_sleeps.append(seconds)
        if len(recorded_sleeps) >= 2:
            shutdown_event.set()
        return shutdown_event.is_set()

    executor = Mock()
    executor.run_once.return_value = ExecutionResult(exit_code=0)

    supervisor = RunnerSupervisor(
        config,
        github_client,
        executor,
        health_check=lambda: GpuHealthResult(healthy=True, reason="ok"),
        sleep_fn=fake_sleep,
        clock_fn=lambda: next(clock_values),
        shutdown_event=shutdown_event,
    )

    assert supervisor.run_forever() == 0
    assert executor.run_once.call_count == 3
    # delete_runner must only be called for the two fast exits, NOT the 120s completed job.
    assert github_client.delete_runner.call_count == 2
    assert recorded_sleeps == [10.0, 10.0]


# ── CLI argument parsing tests ────────────────────────────────────────────────


def test_parse_config_linux_and_windows_defaults(tmp_path: Path) -> None:
    key_path = tmp_path / "app.pem"
    runner_dir = tmp_path / "actions-runner"

    linux_cfg, log_level = parse_config(
        ["--mode", "linux-docker", "--name", "linux-gpu-1", "--private-key", str(key_path)],
        env={},
    )
    assert log_level == "INFO"
    assert linux_cfg.labels == DEFAULT_LINUX_LABELS
    assert linux_cfg.client_id == DEFAULT_CLIENT_ID
    assert linux_cfg.installation_id == DEFAULT_INSTALLATION_ID
    assert linux_cfg.repo == "halide/Halide"
    assert linux_cfg.linux_docker is not None

    win_cfg, _ = parse_config(
        [],
        env={
            "HALIDE_RUNNER_MODE": "windows-native",
            "HALIDE_RUNNER_NAME": "win-gpu-3",
            "HALIDE_RUNNER_PRIVATE_KEY_FILE": str(key_path),
            "HALIDE_RUNNER_DIR": str(runner_dir),
        },
    )
    assert win_cfg.labels == DEFAULT_WINDOWS_LABELS
    assert win_cfg.windows_native is not None
    assert win_cfg.windows_native.runner_dir == runner_dir
    assert win_cfg.windows_native.resolved_temp_dir() == runner_dir / "_temp"
