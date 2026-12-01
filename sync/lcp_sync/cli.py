"""`lcp-sync` operator CLI. Reads the configuration file named by LCP_SYNC_CONFIG."""

import argparse
import json
import logging
import os
import socket
import sys
import time
from collections.abc import Mapping
from contextlib import closing
from pathlib import Path
from typing import Sequence

from . import db, ops
from .config import ConfigError, load_config


def parser() -> argparse.ArgumentParser:
    result = argparse.ArgumentParser(prog="lcp-sync", description="Operate the LCP Sync backup server")
    commands = result.add_subparsers(dest="command", required=True)
    commands.add_parser("init", help="create the data directory, database and server secret")
    commands.add_parser("serve", help="run the server on the Unix socket (or test-only loopback TCP)")

    invite = commands.add_parser("invite", help="manage invite codes").add_subparsers(dest="action", required=True)
    invite.add_parser("create", help="create a 7-day invite code and print it once").add_argument(
        "--bootstrap", action="store_true", help="for the operator's first account, before a privacy notice exists"
    )

    reset = commands.add_parser("reset", help="manage operator password resets").add_subparsers(dest="action", required=True)
    reset_create = reset.add_parser("create", help="create a 24-hour reset code and print it once")
    reset_create.add_argument("username")
    reset_create.add_argument("--identity-check", required=True, help="how you verified the student's identity")

    account = commands.add_parser("account", help="manage account deletion").add_subparsers(dest="action", required=True)
    account.add_parser("cancel-delete", help="cancel a pending deletion").add_argument("username")
    account.add_parser("purge-due", help="hard-delete accounts past their 7-day hold")

    commands.add_parser("gc", help="remove orphan blobs untouched for 24 hours")
    commands.add_parser("backup", help="write a database backup and hard-linked blob snapshot").add_argument(
        "destination", type=Path, help="a new directory to create"
    )
    export = commands.add_parser("export-user", help="write one account to a tar archive")
    export.add_argument("username")
    export.add_argument("archive", type=Path)
    restore = commands.add_parser("import-user", help="restore one account from an export archive")
    restore.add_argument("archive", type=Path)
    restore.add_argument("--replace", action="store_true", help="replace the account if it exists")
    commands.add_parser("stats", help="print aggregate counts as JSON")
    epoch = commands.add_parser("epoch", help="manage server_epoch").add_subparsers(dest="action", required=True)
    epoch.add_parser("rotate", help="regenerate server_epoch after restoring the database")
    return result


def main(argv: Sequence[str] | None = None) -> int:
    args = parser().parse_args(argv)
    try:
        config = load_config()
        _require_data_dir_owner(config)
        if args.command == "init":
            db.initialize(config)
            print(f"Initialized {config.data_dir}")
            return 0
        if args.command == "serve":
            return _serve(config)
        with closing(db.connect(config)) as conn:
            return _run(args, config, conn)
    except (ConfigError, ops.OperatorError) as error:
        print(f"lcp-sync: {error}", file=sys.stderr)
        return 2


def _require_data_dir_owner(config) -> None:
    """Refuse to run as another user (such as root), which would leave files the service cannot open."""
    if config.data_dir.exists() and config.data_dir.stat().st_uid != os.geteuid():
        raise ops.OperatorError(
            f"run as the owner of {config.data_dir} (for example: sudo -u lcpsync lcp-sync ...)"
        )


def _run(args: argparse.Namespace, config, conn) -> int:
    now = time.time()
    command = (args.command, getattr(args, "action", None))
    if command == ("invite", "create"):
        code = ops.create_invite(conn, config, now=now, bootstrap=args.bootstrap)
        print(f"Invite code: {code}")
        if args.bootstrap:
            print("Expires in 7 days. Works only for the first account on this server.")
        else:
            print(f"Expires in 7 days. Share it with the privacy notice: {config.privacy_notice_url}")
    elif command == ("reset", "create"):
        code = ops.create_reset(conn, args.username, args.identity_check, now=now)
        print(f"Reset code: {code}")
        print("Expires in 24 hours. The student's data still needs their recovery key.")
    elif command == ("account", "cancel-delete"):
        if not ops.cancel_delete(conn, args.username):
            raise ops.OperatorError("no pending deletion for that account")
        print("Deletion cancelled.")
    elif command == ("account", "purge-due"):
        purged = ops.purge_due(conn, config, now=now)
        print(f"Purged {len(purged)} account(s).")
    elif command == ("gc", None):
        result = ops.gc(conn, config, now=now)
        print(
            f"Removed {result.blobs_removed} orphan blob(s), {result.bytes_freed} bytes, "
            f"{result.orphan_files_removed} file(s) without a row, {result.temp_files_removed} temp file(s)."
        )
    elif command == ("backup", None):
        linked = ops.backup(conn, config, args.destination)
        print(f"Backup written with {linked} blob file(s).")
    elif command == ("export-user", None):
        ops.export_user(conn, config, args.username, args.archive)
        print(f"Exported to {args.archive}. It contains login hashes and wrapped keys; keep it private.")
    elif command == ("import-user", None):
        username = ops.import_user(conn, config, args.archive, replace=args.replace)
        print(f"Imported {username}. Its epoch moved, so its Macs re-upload; its old tokens are gone.")
    elif command == ("stats", None):
        print(json.dumps(ops.stats(conn, config), indent=2, sort_keys=True))
    elif command == ("epoch", "rotate"):
        db.rotate_epoch(conn)
        print("server_epoch rotated.")
    return 0


def listen_target(config, environ: Mapping[str, str], pid: int) -> dict:
    """systemd socket activation (fd 3), else test-only loopback TCP, else bind socket_path."""
    if environ.get("LISTEN_FDS") == "1" and environ.get("LISTEN_PID") == str(pid):
        return {"fd": 3}
    if config.port is not None:
        return {"host": config.host, "port": config.port}
    return {"uds": config.socket_path}


def bind_unix_socket(path: Path) -> socket.socket:
    """Bind a Unix socket readable and writable by owner and group only (0660)."""
    if path.is_socket():
        path.unlink()
    sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    previous = os.umask(0o117)
    try:
        sock.bind(str(path))
    finally:
        os.umask(previous)
    os.chmod(path, 0o660)
    return sock


def _serve(config) -> int:
    import uvicorn

    from .app import create_app

    logging.basicConfig(level=logging.INFO, format="%(levelname)s %(name)s %(message)s")
    target = listen_target(config, os.environ, os.getpid())
    if "uds" in target:
        sock = bind_unix_socket(target.pop("uds"))
        target = {"fd": sock.fileno()}
    uvicorn.run(
        create_app(config),
        **target,
        workers=1,
        proxy_headers=False,  # ForwardedFromSocket trusts X-Forwarded-For only on the Unix socket
        access_log=False,
        server_header=False,
        log_config=None,
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
