"""Queue an LCP Desktop release built on another Mac for this Mac's local updates.

Run build-app.sh and package-release.sh --dmg in the build Mac's checkout. On
the Mac that runs LCP Desktop, this command copies that release over SSH,
verifies its checksums and bundle, signs it with the Apple Development identity
selected for local updates, and queues it. The local updater installs it after
LCP Desktop quits and any lecture recording finishes.
"""

from __future__ import annotations

import argparse
import os
from pathlib import Path, PurePosixPath
import re
import shlex
import subprocess
import sys
import tempfile
from typing import Callable, Protocol

sys.dont_write_bytecode = True
import local_updates as updates  # noqa: E402
import package_release as packaging  # noqa: E402

CHECKOUT = updates.SCRIPTS.parent.parent
RELEASES = Path("desktop/build/releases")
MANIFEST = "ReleaseManifest.json"
SUMS = "SHA256SUMS"
PERSONAL = "personal local distribution"
APPLE_DEVELOPMENT = "Apple Development local build"
RELEASE_NAME = re.compile(r"LCPDesktop-[0-9]{8}T[0-9]{6}Z")
HOST_ALIAS = re.compile(r"[A-Za-z0-9][A-Za-z0-9._@-]*")
SUM_LINE = re.compile(r"([0-9a-f]{64})  ([^/]+)")
KEPT_FIELDS = ("schema_version", "version", "build", "architecture", "minimum_macos", "build_receipt")


class Remote(Protocol):
    name: str

    def list_directory(self, directory: str) -> list[str]: ...

    def copy_file(self, path: str, destination: Path) -> None: ...


class SSHRemote:
    """Reads a build Mac's release files through the user's own SSH configuration."""

    def __init__(self, host: str) -> None:
        updates.require(HOST_ALIAS.fullmatch(host) is not None,
                        f"Use an SSH host alias for the build Mac, such as ms1, not {host!r}.")
        self.name = host

    def command(self, *argv: str) -> list[str]:
        return ["/usr/bin/ssh", "-o", "BatchMode=yes", "-T", self.name,
                " ".join(shlex.quote(argument) for argument in argv)]

    def list_directory(self, directory: str) -> list[str]:
        result = subprocess.run(self.command("/bin/ls", "-1", "--", directory), capture_output=True, text=True)
        updates.require(result.returncode == 0,
                        f"Could not list {directory} on {self.name}: {result.stderr.strip()}")
        return result.stdout.splitlines()

    def copy_file(self, path: str, destination: Path) -> None:
        with destination.open("xb") as target:
            result = subprocess.run(self.command("/bin/cat", "--", path), stdout=target, stderr=subprocess.PIPE)
        updates.require(result.returncode == 0,
                        f"Could not copy {path} from {self.name}: {result.stderr.decode(errors='replace').strip()}")


def remote_path(value: str) -> str:
    path = PurePosixPath(value)
    updates.require(path.is_absolute() and ".." not in path.parts,
                    "Use an absolute release path on the build Mac.")
    return str(path)


def newest_release(names: list[str]) -> str:
    releases = sorted(name for name in names if RELEASE_NAME.fullmatch(name))
    updates.require(bool(releases), "No packaged release was found. Run build-app.sh and "
                                    "package-release.sh --dmg on the build Mac first.")
    return releases[-1]


def read_sums(path: Path) -> dict[str, str]:
    matches = [SUM_LINE.fullmatch(line) for line in path.read_text().splitlines()]
    updates.require(all(matches), "Malformed SHA256SUMS in the release.")
    return {match[2]: match[1] for match in matches}


def verify_download(folder: Path) -> dict:
    sums = read_sums(folder / SUMS)
    for name in (MANIFEST, updates.ARCHIVE):
        updates.require(sums.get(name) == updates.sha(folder / name), f"{name} failed checksum verification.")
    manifest = updates.read_json(folder / MANIFEST)
    updates.require(manifest.get("distribution") == PERSONAL and manifest.get("architecture") == "arm64",
                    "Choose a personal arm64 release packaged with --dmg.")
    updates.require(manifest.get("artifacts", {}).get(updates.ARCHIVE) == sums[updates.ARCHIVE],
                    "The release manifest and SHA256SUMS disagree.")
    return manifest


def read_receipt(app: Path) -> dict:
    path = app / packaging.RECEIPT
    updates.require(path.is_file(), "The release has no build receipt. Build it with build-app.sh.")
    receipt = updates.read_json(path)
    updates.require(receipt.get("configuration") == "Release", "Import a Release build from build-app.sh.")
    return receipt


def sign(app: Path, identity: str) -> None:
    """Match build-app.sh: sign the bundled helper, then the app, without entitlements."""
    helper = app / "Contents/Helpers/LCPAgentBridge"
    for target, options in ((helper, ("--identifier", updates.BRIDGE_ID)), (app, ())):
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", identity, "--timestamp=none",
                        *options, str(target)], check=True)


def imported_manifest(manifest: dict, archive_digest: str, remote: Remote, release: str,
                      receipt: dict, resigned: bool) -> dict:
    kept = {key: manifest[key] for key in KEPT_FIELDS if key in manifest}
    return {**kept, "distribution": PERSONAL, "contains_user_profile": False,
            "artifacts": {updates.ARCHIVE: archive_digest},
            "signing": APPLE_DEVELOPMENT if resigned else manifest.get("signing"),
            "source": {"host": remote.name, "release": release,
                       "archive_sha256": manifest["artifacts"][updates.ARCHIVE],
                       "signing": manifest.get("signing"),
                       "git_head": receipt.get("git_head"), "git_dirty": receipt.get("git_dirty")}}


def write_release(folder: Path, manifest: dict) -> None:
    updates.write_json(folder / MANIFEST, manifest)
    names = (MANIFEST, updates.ARCHIVE)
    (folder / SUMS).write_text("".join(f"{updates.sha(folder / name)}  {name}\n" for name in sorted(names)))


def local_update_config(root: Path) -> dict:
    path = root / "config.json"
    enable = "Enable local updates on this Mac first with local_updates.py enable --app."
    updates.require(path.exists(), enable)
    config = updates.read_json(path)
    updates.require(config.get("enabled") is True, enable)
    return config


def import_release(remote: Remote, release: str, root: Path = updates.ROOT,
                   destination: Path = CHECKOUT / RELEASES,
                   verify: Callable[[Path], object] = packaging.verify_app,
                   signer: Callable[[Path, str], None] = sign) -> tuple[Path, dict, str]:
    """Copy, verify, re-sign and queue one release. Returns its folder, receipt and queue result."""
    identity = local_update_config(root).get("developmentIdentity")
    output = destination / f"{PurePosixPath(release).name}-from-{remote.name}"
    if os.path.lexists(output):
        raise FileExistsError(f"Already imported: {output}. Queue it again with local_updates.py publish.")
    destination.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=destination, prefix=".lcp-import-") as scratch:
        work = Path(scratch)
        download = work / "download"
        download.mkdir()
        for name in (MANIFEST, updates.ARCHIVE, SUMS):
            remote.copy_file(f"{release}/{name}", download / name)
        manifest = verify_download(download)
        meta = {"build": int(manifest["build"]), "version": manifest["version"]}
        app = updates.unpack(download / updates.ARCHIVE, work / "expanded", meta)
        receipt = read_receipt(app)
        if identity:
            signer(app, identity)
        verify(app)
        staged = work / "release"
        staged.mkdir()
        packaging.zip_app(app, staged / updates.ARCHIVE)
        digest = updates.sha(staged / updates.ARCHIVE)
        write_release(staged, imported_manifest(manifest, digest, remote, release, receipt, bool(identity)))
        packaging.promote_new_directory(staged, output)
    return output, receipt, updates.publish(output, root)


def describe(output: Path, receipt: dict, result: str) -> str:
    manifest = updates.read_json(output / MANIFEST)
    source = manifest["source"]
    state = "with uncommitted changes" if receipt.get("git_dirty") else "clean"
    lines = [f"Imported LCP Desktop {manifest['version']} (build {manifest['build']}) "
             f"from {source['host']}:{source['release']}",
             f"Source revision: {receipt.get('git_head') or 'unknown'} ({state})",
             f"Signing: {manifest['signing']}",
             f"Release: {output}",
             result or "Local updates did not queue this release."]
    if result and result.startswith("Queued"):
        lines.append("Quit LCP Desktop to install it. An active lecture recording delays the update.")
    return "\n".join(lines)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("host", help="SSH host alias of the build Mac, such as ms1")
    parser.add_argument("--release", help="absolute release directory on the build Mac "
                                          "(default: the newest release in its checkout)")
    parser.add_argument("--remote-checkout", default=str(CHECKOUT),
                        help="checkout path on the build Mac (default: this checkout's path)")
    options = parser.parse_args()
    try:
        remote = SSHRemote(options.host)
        if options.release:
            release = remote_path(options.release)
        else:
            releases = remote_path(f"{options.remote_checkout}/{RELEASES}")
            release = f"{releases}/{newest_release(remote.list_directory(releases))}"
        print(describe(*import_release(remote, release)))
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Remote release: {error}\n")


if __name__ == "__main__":
    main()
