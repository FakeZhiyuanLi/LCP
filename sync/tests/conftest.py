"""Shared fixtures: a fresh server per test with fictional accounts and a fake clock."""

import base64
import hashlib
import os
import secrets
import warnings
from contextlib import closing
from dataclasses import dataclass
from pathlib import Path

import pytest

warnings.filterwarnings("ignore", message=".*httpx.*starlette.testclient.*")

from fastapi.testclient import TestClient  # noqa: E402

from lcp_sync import db, ops  # noqa: E402
from lcp_sync.app import create_app  # noqa: E402
from lcp_sync.config import Argon2Params, Config  # noqa: E402

API = "/api/sync/v1"
PRIVACY_URL = "https://privacy.example.invalid/notice"
TEST_ARGON2 = Argon2Params(time_cost=1, memory_cost_kib=8, parallelism=1)
DAY = 86_400


def b64(data: bytes) -> str:
    return base64.b64encode(data).decode()


def blob_bytes(label: str, size: int = 64) -> tuple[str, bytes]:
    body = (label.encode() * (size // max(1, len(label)) + 1))[:size]
    return hashlib.sha256(body).hexdigest(), body


def new_library_id() -> str:
    return secrets.token_hex(16)


class FakeClock:
    def __init__(self, start: float = 1_900_000_000.0) -> None:
        self.now = start

    def __call__(self) -> float:
        return self.now

    def advance(self, seconds: float) -> None:
        self.now += seconds


class FakeDisk:
    def __init__(self) -> None:
        self.fraction = 0.5

    def __call__(self, path: Path) -> float:
        return self.fraction


@dataclass
class Account:
    username: str
    user_id: str
    auth_key: bytes
    salt: bytes
    wrapped_key: bytes
    recovery_wrapped_key: bytes
    token: str
    device_id: str
    login_marker: str = ""

    @property
    def headers(self) -> dict[str, str]:
        return {"Authorization": f"Bearer {self.token}"}


class Harness:
    """One isolated server with its own data directory, clock and disk gauge."""

    def __init__(
        self,
        root: Path,
        privacy_url: str = PRIVACY_URL,
        quota_bytes: int = 1_000_000,
        agent_index_quota_bytes: int = 4_000_000,
        agent_default_max_bytes: int | None = None,
    ) -> None:
        extra = {} if agent_default_max_bytes is None else {"agent_default_max_bytes": agent_default_max_bytes}
        data_dir = root / "data"
        self.config = Config(
            data_dir=data_dir,
            socket_path=root / "run" / "sync.sock",
            host="127.0.0.1",
            port=None,
            server_secret_file=data_dir / "server-secret",
            quota_bytes=quota_bytes,
            privacy_notice_url=privacy_url,
            argon2=TEST_ARGON2,
            agent_index_quota_bytes=agent_index_quota_bytes,
            **extra,
        )
        db.initialize(self.config)
        self.clock = FakeClock()
        self.disk = FakeDisk()
        self.app = create_app(self.config, clock=self.clock, free_fraction=self.disk)
        self.client = self.new_client()
        self.secrets: list[str] = []

    def new_client(self, host: str = "198.51.100.7") -> TestClient:
        return TestClient(self.app, client=(host, 50000))

    def connect(self):
        return closing(db.connect(self.config))

    def invite(self, bootstrap: bool = False) -> str:
        with self.connect() as conn:
            code = ops.create_invite(conn, self.config, now=self.clock(), bootstrap=bootstrap)
        self.secrets.append(code)
        return code

    def remember(self, *values: str | bytes) -> None:
        for value in values:
            self.secrets.append(b64(value) if isinstance(value, bytes) else value)

    def register_body(self, username: str, invite_code: str | None = None) -> dict:
        return {
            "invite_code": invite_code if invite_code is not None else self.invite(),
            "user_id": secrets.token_hex(16),
            "username": username,
            "auth_key": b64(os.urandom(32)),
            "salt": b64(os.urandom(16)),
            "wrapped_key": b64(os.urandom(60)),
            "recovery_wrapped_key": b64(os.urandom(60)),
            "device_name": f"{username} test Mac",
        }

    def register(self, username: str, client: TestClient | None = None) -> Account:
        body = self.register_body(username)
        response = (client or self.client).post(f"{API}/auth/register", json=body)
        assert response.status_code == 201, response.text
        data = response.json()
        account = Account(
            username=username,
            user_id=body["user_id"],
            auth_key=base64.b64decode(body["auth_key"]),
            salt=base64.b64decode(body["salt"]),
            wrapped_key=base64.b64decode(body["wrapped_key"]),
            recovery_wrapped_key=base64.b64decode(body["recovery_wrapped_key"]),
            token=data["token"],
            device_id=data["device_id"],
            login_marker=data["login_marker"],
        )
        self.remember(account.login_marker)
        self.remember(account.token, account.auth_key, account.salt, account.wrapped_key, account.recovery_wrapped_key)
        return account

    def login(
        self, account: Account, auth_key: bytes | None = None, client: TestClient | None = None, marker: str | None = None
    ):
        body = {"username": account.username, "auth_key": b64(auth_key or account.auth_key), "device_name": "second Mac"}
        if marker is not None:
            body["login_marker"] = marker
        return (client or self.client).post(f"{API}/auth/login", json=body)

    def put_blob(self, account: Account, library_id: str, body: bytes, blob_id: str | None = None, client: TestClient | None = None):
        blob_id = blob_id or hashlib.sha256(body).hexdigest()
        self.secrets.append(blob_id)
        return (client or self.client).put(
            f"{API}/libraries/{library_id}/blobs/{blob_id}", content=body, headers=account.headers
        )

    def post_generation(self, account: Account, library_id: str, manifest: str, referenced: list[str], base_seq: int, client: TestClient | None = None):
        return (client or self.client).post(
            f"{API}/libraries/{library_id}/generations",
            json={"manifest_blob_id": manifest, "referenced_blob_ids": referenced, "base_seq": base_seq},
            headers=account.headers,
        )

    def backup(self, account: Account, library_id: str, labels: tuple[str, ...] = ("manifest", "payload"), base_seq: int = 0) -> list[str]:
        ids = []
        for label in labels:
            blob_id, body = blob_bytes(f"{account.username}-{library_id}-{label}")
            assert self.put_blob(account, library_id, body).status_code in (200, 201)
            ids.append(blob_id)
        response = self.post_generation(account, library_id, ids[0], ids, base_seq)
        assert response.status_code == 201, response.text
        return ids


@pytest.fixture
def harness(tmp_path: Path) -> Harness:
    return Harness(tmp_path)
