"""GitHub App authentication and ephemeral JIT runner configuration minting."""

import logging
import secrets
import stat
import sys
import time
from collections.abc import Callable, Mapping
from dataclasses import dataclass
from datetime import UTC, datetime
from pathlib import Path

import jwt
import requests

from supervisor.config import DEFAULT_API_BASE_URL, DEFAULT_RUNNER_GROUP_ID, DEFAULT_WORK_FOLDER

logger = logging.getLogger(__name__)

GITHUB_API_VERSION = "2022-11-28"
TOKEN_REFRESH_MARGIN_SECONDS = 300.0
DEFAULT_TOKEN_TTL_SECONDS = 55 * 60
MAX_RUNNER_NAME_LENGTH = 64


@dataclass(frozen=True)
class JitConfig:
    """Single-use GitHub Actions Just-In-Time runner configuration."""

    runner_id: int
    runner_name: str
    encoded_jit_config: str

    def __repr__(self) -> str:
        return (
            f"JitConfig(runner_id={self.runner_id!r}, "
            f"runner_name={self.runner_name!r}, "
            "encoded_jit_config='<redacted>')"
        )


def load_private_key(path: Path) -> str:
    """Read a PEM private key from disk and warn on overly permissive POSIX permissions."""
    if not path.is_file():
        raise FileNotFoundError(f"GitHub App private key file not found: {path}")

    if sys.platform != "win32":
        mode = stat.S_IMODE(path.stat().st_mode)
        if mode & stat.S_IROTH or mode & stat.S_IWOTH:
            logger.warning(
                "Private key %s has world-accessible permissions (%#o); recommend 0640 or 0400",
                path,
                mode,
            )

    content = path.read_text(encoding="utf-8").strip()
    if not content:
        raise ValueError(f"GitHub App private key file is empty: {path}")
    return content


def make_runner_instance_name(base_name: str, *, unique_suffix: bool = True, suffix: str | None = None) -> str:
    """Construct a runner name within GitHub's 64-character limit.

    Appending a short random hex suffix avoids HTTP 422 name collisions if GitHub has not
    finished tearing down the immediately preceding ephemeral runner registration.
    """
    cleaned = base_name.strip()
    if not cleaned:
        raise ValueError("base_name must not be empty")
    if not unique_suffix:
        return cleaned[:MAX_RUNNER_NAME_LENGTH]
    token = suffix if suffix is not None else secrets.token_hex(4)
    max_prefix_len = MAX_RUNNER_NAME_LENGTH - len(token) - 1
    return f"{cleaned[:max_prefix_len]}-{token}"


def _raise_for_status(response: requests.Response) -> None:
    """Raise HTTPError with GitHub's JSON message or response body when available."""
    try:
        response.raise_for_status()
    except requests.HTTPError as exc:
        detail = ""
        try:
            data = response.json()
            if isinstance(data, Mapping) and isinstance(data.get("message"), str) and data["message"]:
                detail = data["message"]
        except ValueError:
            pass
        if not detail and isinstance(response.text, str) and response.text.strip():
            detail = response.text.strip()[:300]
        if detail:
            raise requests.HTTPError(f"{exc} ({detail})", response=response) from exc
        raise


def _parse_github_expiry(expires_at: str | None, now: float) -> float:
    """Parse an ISO-8601 GitHub timestamp into an epoch deadline with a safety margin."""
    if not expires_at:
        return now + DEFAULT_TOKEN_TTL_SECONDS
    try:
        parsed = datetime.fromisoformat(expires_at)
        if parsed.tzinfo is None:
            parsed = parsed.replace(tzinfo=UTC)
        return max(now + 60.0, parsed.timestamp() - TOKEN_REFRESH_MARGIN_SECONDS)
    except ValueError:
        return now + DEFAULT_TOKEN_TTL_SECONDS


class GitHubAppClient:
    """Authenticates as a GitHub App installation and mints ephemeral runner JIT configs."""

    def __init__(
        self,
        *,
        client_id: str,
        private_key: str,
        installation_id: int,
        api_base_url: str = DEFAULT_API_BASE_URL,
        session: requests.Session | None = None,
        clock: Callable[[], float] = time.time,
        timeout_seconds: float = 15.0,
    ) -> None:
        self._client_id = client_id
        self._private_key = private_key
        self._installation_id = installation_id
        self._api_base_url = api_base_url.rstrip("/")
        self._session = session or requests.Session()
        self._clock = clock
        self._timeout_seconds = timeout_seconds
        self._cached_token: str | None = None
        self._token_expires_at: float = 0.0

    def create_app_jwt(self) -> str:
        """Mint a short-lived RS256 JWT identifying the GitHub App."""
        now = int(self._clock())
        payload = {
            "iat": now - 60,
            # GitHub rejects JWTs whose exp is > 600s ahead of server time; a 300s TTL
            # leaves 5 minutes of forward clock-skew headroom for the immediate token exchange.
            "exp": now + 300,
            "iss": self._client_id,
        }
        return jwt.encode(payload, self._private_key, algorithm="RS256")

    def get_installation_token(self, *, force_refresh: bool = False) -> str:
        """Return a cached or freshly minted GitHub App installation access token."""
        now = self._clock()
        if not force_refresh and self._cached_token is not None and now < self._token_expires_at:
            return self._cached_token

        app_jwt = self.create_app_jwt()
        url = f"{self._api_base_url}/app/installations/{self._installation_id}/access_tokens"
        response = self._session.post(
            url,
            headers={
                "Authorization": f"Bearer {app_jwt}",
                "Accept": "application/vnd.github+json",
                "X-GitHub-Api-Version": GITHUB_API_VERSION,
            },
            timeout=self._timeout_seconds,
        )
        _raise_for_status(response)
        data = response.json()
        token = data["token"]
        if not isinstance(token, str) or not token:
            raise ValueError("GitHub access_tokens response did not contain a valid token")

        self._cached_token = token
        self._token_expires_at = _parse_github_expiry(data.get("expires_at"), now)
        logger.debug("Minted fresh GitHub App installation access token for installation %s", self._installation_id)
        return token

    def _runners_base_url(self, *, repo: str | None = None, org: str | None = None) -> str:
        if org:
            return f"{self._api_base_url}/orgs/{org}/actions/runners"
        if repo:
            return f"{self._api_base_url}/repos/{repo}/actions/runners"
        raise ValueError("Either repo or org must be provided")

    def _request_with_token_retry(
        self,
        method: str,
        url: str,
        *,
        json_body: Mapping[str, str | int | list[str]] | None = None,
        params: Mapping[str, str | int] | None = None,
    ) -> requests.Response:
        def send(*, force_refresh: bool) -> requests.Response:
            token = self.get_installation_token(force_refresh=force_refresh)
            headers = {
                "Authorization": f"Bearer {token}",
                "Accept": "application/vnd.github+json",
                "X-GitHub-Api-Version": GITHUB_API_VERSION,
            }
            if method == "POST":
                return self._session.post(url, headers=headers, json=json_body, timeout=self._timeout_seconds)
            if method == "DELETE":
                return self._session.delete(url, headers=headers, timeout=self._timeout_seconds)
            return self._session.get(url, headers=headers, params=params, timeout=self._timeout_seconds)

        response = send(force_refresh=False)
        if response.status_code == 401:
            logger.info("Installation token rejected with 401; refreshing and retrying %s %s", method, url)
            response = send(force_refresh=True)
        return response

    def generate_jitconfig(
        self,
        *,
        name: str,
        labels: tuple[str, ...],
        repo: str | None = None,
        org: str | None = None,
        runner_group_id: int = DEFAULT_RUNNER_GROUP_ID,
        work_folder: str = DEFAULT_WORK_FOLDER,
    ) -> JitConfig:
        """Request a single-use ephemeral runner JIT configuration from GitHub."""
        url = f"{self._runners_base_url(repo=repo, org=org)}/generate-jitconfig"
        body = {
            "name": name,
            "runner_group_id": runner_group_id,
            "labels": list(labels),
            "work_folder": work_folder,
        }

        response = self._request_with_token_retry("POST", url, json_body=body)
        _raise_for_status(response)
        data = response.json()
        encoded = data.get("encoded_jit_config")
        runner = data.get("runner", {})
        if not isinstance(encoded, str) or not encoded:
            raise ValueError("GitHub generate-jitconfig response missing encoded_jit_config")

        runner_id = int(runner.get("id", 0))
        runner_name = str(runner.get("name", name))
        return JitConfig(
            runner_id=runner_id,
            runner_name=runner_name,
            encoded_jit_config=encoded,
        )

    def delete_runner(
        self,
        *,
        runner_id: int,
        repo: str | None = None,
        org: str | None = None,
    ) -> bool:
        """Delete a self-hosted runner registration by ID.

        Returns True if deleted, or False if the runner was already removed (HTTP 404).
        """
        if runner_id <= 0:
            return False
        url = f"{self._runners_base_url(repo=repo, org=org)}/{runner_id}"
        response = self._request_with_token_retry("DELETE", url)
        if response.status_code == 404:
            return False
        _raise_for_status(response)
        return True

    def cleanup_offline_runners(
        self,
        *,
        name_prefix: str,
        repo: str | None = None,
        org: str | None = None,
    ) -> int:
        """Delete stale offline, non-busy runners belonging to this host prefix."""
        cleaned = name_prefix.strip()
        if not cleaned:
            return 0
        base_url = self._runners_base_url(repo=repo, org=org)
        stale_runners: list[tuple[int, str]] = []
        seen_ids: set[int] = set()
        page = 1
        while page <= 10:
            response = self._request_with_token_retry("GET", base_url, params={"per_page": 100, "page": page})
            _raise_for_status(response)
            data = response.json()
            runners = data.get("runners", [])
            if not isinstance(runners, list):
                break
            for runner in runners:
                if not isinstance(runner, Mapping):
                    continue
                name = str(runner.get("name", ""))
                if name != cleaned and not name.startswith(f"{cleaned}-"):
                    continue
                if runner.get("status") != "offline" or runner.get("busy", False):
                    continue
                runner_id = int(runner.get("id", 0))
                if runner_id > 0 and runner_id not in seen_ids:
                    seen_ids.add(runner_id)
                    stale_runners.append((runner_id, name))
            if len(runners) < 100:
                break
            page += 1

        deleted = 0
        for runner_id, name in stale_runners:
            try:
                if self.delete_runner(runner_id=runner_id, repo=repo, org=org):
                    deleted += 1
                    logger.info("Deleted stale offline runner %s (id=%s)", name, runner_id)
            except requests.RequestException as exc:
                logger.warning("Failed to delete stale runner %s (id=%s): %s", name, runner_id, exc)
        return deleted
