"""Server configuration, read from a TOML file outside the checkout."""

import os
import tomllib
from dataclasses import dataclass
from pathlib import Path

from .agent_limits import DEFAULT_RESULT_BYTES, MAX_RESULT_BYTES, MIN_RESULT_BYTES

ENV_VAR = "LCP_SYNC_CONFIG"
DEFAULT_QUOTA_BYTES = 250 * 1024 * 1024
DEFAULT_AGENT_INDEX_QUOTA_BYTES = 64 * 1024 * 1024
DEFAULT_SOCKET_PATH = "/run/lcp-sync/sync.sock"
LOOPBACK_HOSTS = ("127.0.0.1", "::1")


class ConfigError(Exception):
    """The configuration file is missing or invalid."""


@dataclass(frozen=True)
class Argon2Params:
    time_cost: int = 3
    memory_cost_kib: int = 65536
    parallelism: int = 1


@dataclass(frozen=True)
class Config:
    """Production serves on a Unix socket; host and port are a loopback TCP option for tests."""

    data_dir: Path
    socket_path: Path
    host: str
    port: int | None
    server_secret_file: Path
    quota_bytes: int
    privacy_notice_url: str
    argon2: Argon2Params
    # Agent share cue text and its search index, estimated per payload; separate from quota_bytes.
    agent_index_quota_bytes: int = DEFAULT_AGENT_INDEX_QUOTA_BYTES
    # The response budget for an agent tool call that does not pass max_bytes.
    agent_default_max_bytes: int = DEFAULT_RESULT_BYTES

    @property
    def database_path(self) -> Path:
        return self.data_dir / "lcp-sync.sqlite3"

    @property
    def blob_root(self) -> Path:
        return self.data_dir / "blobs"

    @property
    def share_root(self) -> Path:
        """Agent share payloads: server-readable, per grant, outside the encrypted blob tree."""
        return self.data_dir / "agent-shares"

    @property
    def lock_path(self) -> Path:
        return self.data_dir / "maintenance.lock"

    @property
    def upload_lock_path(self) -> Path:
        """Shared by uploads from file write to row commit; gc's file sweep takes it exclusively."""
        return self.data_dir / "upload.lock"


TOP_LEVEL_KEYS = {
    "data_dir", "socket_path", "host", "port", "server_secret_file", "quota_bytes", "agent_index_quota_bytes",
    "agent_default_max_bytes", "privacy_notice_url", "argon2",
}
ARGON2_KEYS = {"time_cost", "memory_cost_kib", "parallelism"}


def load_config(path: Path | None = None) -> Config:
    if path is None:
        value = os.environ.get(ENV_VAR, "")
        if not value:
            raise ConfigError(f"set {ENV_VAR} to the path of the server configuration file")
        path = Path(value)
    try:
        raw = tomllib.loads(path.read_text())
    except (OSError, tomllib.TOMLDecodeError) as error:
        raise ConfigError(f"cannot read configuration {path}: {error}") from error
    return parse_config(raw)


def parse_config(raw: dict) -> Config:
    unknown = set(raw) - TOP_LEVEL_KEYS
    if unknown:
        raise ConfigError(f"unknown configuration keys: {', '.join(sorted(unknown))}")
    data_dir = _absolute_path(raw.get("data_dir"), "data_dir")
    secret = raw.get("server_secret_file")
    secret_path = _absolute_path(secret, "server_secret_file") if secret is not None else data_dir / "server-secret"
    socket_path = _absolute_path(raw.get("socket_path", DEFAULT_SOCKET_PATH), "socket_path")
    host = raw.get("host", "127.0.0.1")
    if host not in LOOPBACK_HOSTS:
        raise ConfigError("host must be 127.0.0.1 or ::1; serve on the Unix socket in production")
    port = _integer(raw["port"], "port", 1, 65535) if "port" in raw else None
    quota = _integer(raw.get("quota_bytes", DEFAULT_QUOTA_BYTES), "quota_bytes", 1, 2**53)
    index_quota = _integer(
        raw.get("agent_index_quota_bytes", DEFAULT_AGENT_INDEX_QUOTA_BYTES), "agent_index_quota_bytes", 1, 2**53
    )
    default_max_bytes = _integer(
        raw.get("agent_default_max_bytes", DEFAULT_RESULT_BYTES), "agent_default_max_bytes", MIN_RESULT_BYTES, MAX_RESULT_BYTES
    )
    privacy = raw.get("privacy_notice_url", "")
    if not isinstance(privacy, str) or (privacy and not privacy.startswith("https://")):
        raise ConfigError("privacy_notice_url must be empty or an https:// URL")
    argon2_raw = raw.get("argon2", {})
    if not isinstance(argon2_raw, dict) or set(argon2_raw) - ARGON2_KEYS:
        raise ConfigError("argon2 accepts only time_cost, memory_cost_kib and parallelism")
    defaults = Argon2Params()
    argon2 = Argon2Params(
        time_cost=_integer(argon2_raw.get("time_cost", defaults.time_cost), "argon2.time_cost", 1, 100),
        memory_cost_kib=_integer(argon2_raw.get("memory_cost_kib", defaults.memory_cost_kib), "argon2.memory_cost_kib", 8, 4 * 1024 * 1024),
        parallelism=_integer(argon2_raw.get("parallelism", defaults.parallelism), "argon2.parallelism", 1, 16),
    )
    return Config(
        data_dir=data_dir,
        socket_path=socket_path,
        host=host,
        port=port,
        server_secret_file=secret_path,
        quota_bytes=quota,
        privacy_notice_url=privacy,
        argon2=argon2,
        agent_index_quota_bytes=index_quota,
        agent_default_max_bytes=default_max_bytes,
    )


def _absolute_path(value: object, name: str) -> Path:
    if not isinstance(value, str) or not value or not Path(value).is_absolute():
        raise ConfigError(f"{name} must be an absolute path")
    return Path(value)


def _integer(value: object, name: str, low: int, high: int) -> int:
    if isinstance(value, bool) or not isinstance(value, int) or not low <= value <= high:
        raise ConfigError(f"{name} must be an integer from {low} to {high}")
    return value
