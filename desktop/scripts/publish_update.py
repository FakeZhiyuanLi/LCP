"""Publish LCP Desktop releases to the Sparkle update feed, or promote a test build to Stable.

  publish RELEASE_DIR --notes TEXT [--stable]
      Publish a release packaged with package-release.sh --dmg. Test builds go to the
      testing channel unless --stable is given. The app must be signed with an Apple
      Development identity and be newer than every build its channel offers.
  promote BUILD [--notes TEXT]
      Add an existing testing build to Stable, reusing its archive and signature.

Uploads go over SSH to --host and --remote-dir (or LCP_UPDATES_HOST and
LCP_UPDATES_DIR): the archive first under a temporary name, then appcast.xml by
an atomic rename. Stable builds and the newest five testing builds are kept, and
archives the appcast no longer references are deleted. Afterwards, the public
appcast and archive are fetched over HTTPS and checked byte for byte, and the
archive's Ed25519 signature is checked against the app's SUPublicEDKey.
--dry-run LOCAL_DIR writes to a local folder instead and checks that folder.
Archives are signed by Sparkle's sign_update with the private key kept in this
Mac's login Keychain (account lcp-desktop by default); the key never leaves it.
"""

from __future__ import annotations

import argparse
import base64
import dataclasses
import datetime
import email.utils
import hashlib
import os
from pathlib import Path, PurePosixPath
import plistlib
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import urllib.parse
import urllib.request
import xml.etree.ElementTree as ET

sys.dont_write_bytecode = True
import lcp_ed25519 as ed25519  # noqa: E402
import local_updates as updates  # noqa: E402

DESKTOP = Path(__file__).resolve().parent.parent
INFO_PLIST = DESKTOP / "Resources/Info.plist"
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
APPCAST = "appcast.xml"
MANIFEST = "ReleaseManifest.json"
SUMS = "SHA256SUMS"
TESTING = "testing"
KEEP_TESTING = 5
MAX_NOTES = 2000
MAX_DOWNLOAD = 512 * 1024 * 1024
ACCOUNT = "lcp-desktop"
ARCHIVE_NAME = re.compile(r"LCPDesktop-[0-9A-Za-z.]+-[1-9][0-9]*-arm64\.zip")
VERSION = re.compile(r"[0-9A-Za-z][0-9A-Za-z.]*")
HOST_ALIAS = re.compile(r"[A-Za-z0-9][A-Za-z0-9._@-]*")
SUM_LINE = re.compile(r"([0-9a-f]{64})  ([^/]+)")

ET.register_namespace("sparkle", SPARKLE_NS)


def sparkle(tag):
    return f"{{{SPARKLE_NS}}}{tag}"


require = updates.require


def check_name(name):
    require(name == APPCAST or ARCHIVE_NAME.fullmatch(name) is not None,
            f"Refusing an unexpected update file name: {name!r}")
    return name


def check_notes(notes):
    require(isinstance(notes, str) and notes.strip() and len(notes) <= MAX_NOTES,
            f"Give short plain-text release notes (1 to {MAX_NOTES} characters).")
    require(not any(ord(c) < 32 and c not in "\n\t" for c in notes), "Release notes must be plain text.")
    return notes.strip()


def feed_base(feed_url):
    parts = urllib.parse.urlsplit(feed_url)
    require(parts.scheme == "https" and parts.netloc and parts.path.endswith("/" + APPCAST)
            and not parts.query and not parts.fragment,
            f"SUFeedURL must be an HTTPS URL ending in /{APPCAST}: {feed_url!r}")
    return feed_url[: -len(APPCAST)]


def public_key_bytes(key):
    try:
        raw = base64.b64decode(key, validate=True)
    except (ValueError, TypeError):
        raw = b""
    require(len(raw) == 32, "SUPublicEDKey must be a base64 Ed25519 public key.")
    return raw


# Release input


@dataclasses.dataclass(frozen=True)
class Release:
    build: int
    version: str
    archive: Path
    sha256: str
    length: int
    public_key: str
    feed_url: str
    minimum_system: str

    @property
    def archive_name(self):
        return f"LCPDesktop-{self.version}-{self.build}-arm64.zip"


def read_sums(path):
    require(path.is_file(), f"The release has no {SUMS}.")
    matches = [SUM_LINE.fullmatch(line) for line in path.read_text().splitlines()]
    require(matches and all(matches), f"Malformed {SUMS} in the release.")
    return {match[2]: match[1] for match in matches}


def signing_authority(app):
    """The leaf signing authority of the app, or 'ad-hoc'."""
    details = subprocess.run(["/usr/bin/codesign", "-dvv", str(app)], capture_output=True, text=True, check=True)
    for line in details.stderr.splitlines():
        if line.startswith("Authority="):
            return line[len("Authority="):]
    return "ad-hoc"


def load_release(folder, work):
    """Verify a packaged release and read what the appcast needs. `work` is a scratch folder."""
    folder = Path(folder)
    sums = read_sums(folder / SUMS)
    require({MANIFEST, updates.ARCHIVE} <= set(sums), f"{SUMS} must list {MANIFEST} and {updates.ARCHIVE}.")
    for name, digest in sums.items():
        require((folder / name).is_file() and updates.sha(folder / name) == digest,
                f"{name} does not match {SUMS}.")
    manifest = updates.read_json(folder / MANIFEST)
    require(manifest.get("architecture") == "arm64" and
            manifest.get("artifacts", {}).get(updates.ARCHIVE) == sums[updates.ARCHIVE],
            "Choose an arm64 release packaged with package-release.sh --dmg.")
    meta = {"build": int(manifest["build"]), "version": manifest["version"]}
    app = updates.unpack(folder / updates.ARCHIVE, Path(work) / "expanded", meta)
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", str(app)], check=True, capture_output=True)
    authority = signing_authority(app)
    require(authority.startswith("Apple Development: "),
            f"Sign the app with an Apple Development identity before publishing it (found {authority}).")
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    feed_url = info.get("SUFeedURL", "")
    feed_base(feed_url)
    public_key = info.get("SUPublicEDKey", "")
    public_key_bytes(public_key)
    require(VERSION.fullmatch(meta["version"]) is not None, "Unexpected version string for an archive name.")
    archive = folder / updates.ARCHIVE
    return Release(build=meta["build"], version=meta["version"], archive=archive, sha256=sums[updates.ARCHIVE],
                   length=archive.stat().st_size, public_key=public_key, feed_url=feed_url,
                   minimum_system=str(info.get("LSMinimumSystemVersion", "14.0")))


# Appcast


@dataclasses.dataclass(frozen=True)
class Item:
    build: int
    version: str
    channel: str | None
    url: str
    length: int
    signature: str
    pub_date: str
    notes: str
    minimum_system: str

    @property
    def archive(self):
        return PurePosixPath(urllib.parse.urlsplit(self.url).path).name


class Appcast:
    def __init__(self, items):
        # Newest first; a promoted build lists its stable item before its testing item.
        self.items = sorted(items, key=lambda item: (-item.build, item.channel is not None))

    @classmethod
    def parse(cls, data):
        if data is None:
            return cls([])
        root = ET.fromstring(data)
        channel = root.find("channel")
        require(root.tag == "rss" and channel is not None, "The appcast is not an RSS feed.")
        items = []
        for element in channel.findall("item"):
            enclosure = element.find("enclosure")
            require(enclosure is not None, "An appcast item has no enclosure.")
            build = element.findtext(sparkle("version"), "")
            require(re.fullmatch(r"[1-9][0-9]*", build) is not None, "An appcast item has no build number.")
            item = Item(build=int(build), version=element.findtext(sparkle("shortVersionString"), ""),
                        channel=element.findtext(sparkle("channel")), url=enclosure.get("url", ""),
                        length=int(enclosure.get("length", "0")), signature=enclosure.get(sparkle("edSignature"), ""),
                        pub_date=element.findtext("pubDate", ""), notes=element.findtext("description", ""),
                        minimum_system=element.findtext(sparkle("minimumSystemVersion"), "14.0"))
            require(item.channel in (None, TESTING), f"Unknown channel {item.channel!r} in the appcast.")
            require(ARCHIVE_NAME.fullmatch(item.archive) is not None, f"Unexpected archive URL {item.url!r}.")
            items.append(item)
        return cls(items)

    def to_bytes(self, feed_url):
        rss = ET.Element("rss", {"version": "2.0"})
        channel = ET.SubElement(rss, "channel")
        ET.SubElement(channel, "title").text = "LCP Desktop"
        ET.SubElement(channel, "link").text = feed_url
        ET.SubElement(channel, "description").text = (
            "LCP Desktop updates. Stable builds have no channel; test builds are on the testing channel.")
        ET.SubElement(channel, "language").text = "en"
        for item in self.items:
            element = ET.SubElement(channel, "item")
            ET.SubElement(element, "title").text = f"LCP Desktop {item.version} ({item.build})"
            ET.SubElement(element, "pubDate").text = item.pub_date
            ET.SubElement(element, sparkle("version")).text = str(item.build)
            ET.SubElement(element, sparkle("shortVersionString")).text = item.version
            ET.SubElement(element, sparkle("minimumSystemVersion")).text = item.minimum_system
            ET.SubElement(element, sparkle("hardwareRequirements")).text = "arm64"
            if item.channel:
                ET.SubElement(element, sparkle("channel")).text = item.channel
            ET.SubElement(element, "description", {sparkle("format"): "plain-text"}).text = item.notes
            ET.SubElement(element, "enclosure", {"url": item.url, "length": str(item.length),
                                                 "type": "application/octet-stream",
                                                 sparkle("edSignature"): item.signature})
        ET.indent(rss)
        return b'<?xml version="1.0" encoding="utf-8"?>\n' + ET.tostring(rss, encoding="unicode").encode() + b"\n"


def prune(items):
    """Keep every stable item and the newest KEEP_TESTING testing items."""
    testing = sorted((item for item in items if item.channel == TESTING), key=lambda item: -item.build)
    kept = set(map(id, testing[:KEEP_TESTING]))
    return [item for item in items if item.channel is None or id(item) in kept]


# Destinations


class LocalStore:
    """The --dry-run destination: a local folder with the same atomic semantics as the server."""

    def __init__(self, folder):
        self.folder = Path(folder)
        self.folder.mkdir(parents=True, exist_ok=True)

    def read(self, name):
        path = self.folder / check_name(name)
        return path.read_bytes() if path.exists() else None

    def list(self):
        return sorted(path.name for path in self.folder.iterdir())

    def put(self, name, source):
        target = self.folder / check_name(name)
        with tempfile.NamedTemporaryFile(dir=self.folder, prefix=".lcp-upload.", delete=False) as temporary:
            try:
                with open(source, "rb") as data:
                    shutil.copyfileobj(data, temporary)
                temporary.flush()
                os.fsync(temporary.fileno())
                os.chmod(temporary.name, 0o644)
            except BaseException:
                os.unlink(temporary.name)
                raise
        os.replace(temporary.name, target)

    def delete(self, name):
        (self.folder / check_name(name)).unlink(missing_ok=True)


# Runs on the server with fixed text; the operation, folder and name are positional arguments.
REMOTE_SCRIPT = """set -eu
op=$1 dir=$2 name=${3-}
case $op in
read) if [ -e "$dir/$name" ]; then exec cat -- "$dir/$name"; else exit 44; fi ;;
put) tmp=$(mktemp "$dir/.lcp-upload.XXXXXX"); trap 'rm -f -- "$tmp"' EXIT
     cat >"$tmp"; chmod 644 -- "$tmp"; mv -f -- "$tmp" "$dir/$name"; trap - EXIT ;;
list) cd -- "$dir" && ls -1A ;;
delete) rm -f -- "$dir/$name" ;;
*) exit 2 ;;
esac"""


class SSHStore:
    """The update folder on the server, through the user's own SSH configuration."""

    def __init__(self, host, directory):
        require(HOST_ALIAS.fullmatch(host or "") is not None, f"Use an SSH host alias for the server, not {host!r}.")
        path = PurePosixPath(directory or "")
        require(path.is_absolute() and ".." not in path.parts and str(path) != "/",
                "Use an absolute path for the update folder on the server.")
        self.host, self.directory = host, str(path)

    def command(self, operation, name=""):
        if operation in ("read", "put", "delete"):
            check_name(name)
        arguments = ["sh", "-c", REMOTE_SCRIPT, "lcp-updates", operation, self.directory] + ([name] if name else [])
        return ["/usr/bin/ssh", "-o", "BatchMode=yes", "-T", self.host,
                " ".join(shlex.quote(argument) for argument in arguments)]

    def _run(self, operation, name="", stdin=None):
        result = subprocess.run(self.command(operation, name), stdin=stdin, capture_output=True)
        if operation == "read" and result.returncode == 44:
            return None
        if result.returncode:
            raise OSError(f"{operation} {name or self.directory} on {self.host} failed: "
                          f"{result.stderr.decode(errors='replace').strip()}")
        return result.stdout

    def read(self, name):
        return self._run("read", name)

    def list(self):
        return self._run("list").decode().splitlines()

    def put(self, name, source):
        with open(source, "rb") as data:
            self._run("put", name, stdin=data)

    def delete(self, name):
        self._run("delete", name)


class HTTPSFetcher:
    def __call__(self, url):
        require(url.startswith("https://"), f"Refusing to verify over plain HTTP: {url}")
        request = urllib.request.Request(url, headers={"User-Agent": "LCP-update-publisher", "Cache-Control": "no-cache"})
        with urllib.request.urlopen(request, timeout=120) as response:
            data = response.read(MAX_DOWNLOAD + 1)
        require(len(data) <= MAX_DOWNLOAD, f"{url} is larger than expected.")
        return data


class LocalFetcher:
    """Serves --dry-run files at their public URLs."""

    def __init__(self, folder, base_url):
        self.folder, self.base = Path(folder), base_url

    def __call__(self, url):
        require(url.startswith(self.base), f"{url} is outside {self.base}")
        return (self.folder / check_name(url[len(self.base):])).read_bytes()


# Signing


class SparkleSigner:
    """Signs an archive with Sparkle's sign_update; prints only the signature, never the key."""

    def __init__(self, tool, account=ACCOUNT, key_file=None, timeout=120):
        self.tool, self.account, self.key_file, self.timeout = Path(tool), account, key_file, timeout

    def __call__(self, archive):
        key = ["--ed-key-file", str(self.key_file)] if self.key_file else ["--account", self.account]
        try:
            result = subprocess.run([str(self.tool), "-p", *key, str(archive)], capture_output=True, text=True,
                                    timeout=self.timeout)
        except subprocess.TimeoutExpired as error:
            raise ValueError("sign_update is waiting for Keychain access. On this Mac's screen, allow sign_update "
                             "to use the Sparkle key (choose Always Allow), then publish again.") from error
        require(result.returncode == 0, f"sign_update failed: {result.stderr.strip() or result.stdout.strip()}")
        signature = result.stdout.strip()
        try:
            require(len(base64.b64decode(signature, validate=True)) == 64, "sign_update returned no signature.")
        except ValueError as error:
            raise ValueError("sign_update returned no signature.") from error
        return signature


def find_sign_update():
    """Sparkle's sign_update from the resolved Swift package, if present."""
    for base in (DESKTOP / ".build/artifacts", DESKTOP / ".build/xcode-packaging-Release/SourcePackages/artifacts",
                 DESKTOP / ".build/xcode-packaging-Debug/SourcePackages/artifacts"):
        tool = base / "sparkle/Sparkle/bin/sign_update"
        if tool.is_file() and os.access(tool, os.X_OK):
            return tool
    return None


# Publishing


def remove_unreferenced(store, appcast):
    referenced = {item.archive for item in appcast.items}
    for name in store.list():
        if ARCHIVE_NAME.fullmatch(name) and name not in referenced:
            store.delete(name)


def upload_appcast(store, appcast, feed_url):
    with tempfile.TemporaryDirectory() as scratch:
        path = Path(scratch) / APPCAST
        path.write_bytes(appcast.to_bytes(feed_url))
        store.put(APPCAST, path)


def publish(release, store, signer, fetch, channel=TESTING, notes="", now=None):
    require(channel in (TESTING, "stable"), "The channel is testing or stable.")
    notes = check_notes(notes)
    now = now or datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
    appcast = Appcast.parse(store.read(APPCAST))
    same = [item for item in appcast.items if item.build == release.build]
    if same:
        if channel == "stable" and all(item.channel == TESTING for item in same):
            raise ValueError(f"Build {release.build} is already published on the testing channel. "
                             f"Use promote {release.build} to add it to Stable.")
        raise ValueError(f"Build {release.build} is already published.")
    # Testers also see stable builds, so a test build must be newer than everything.
    offered = appcast.items if channel == TESTING else [item for item in appcast.items if item.channel is None]
    newest = max((item.build for item in offered), default=0)
    require(release.build > newest, f"Build {release.build} is not newer than build {newest} on the {channel} channel.")

    signature = signer(release.archive)
    require(ed25519.verify(public_key_bytes(release.public_key), release.archive.read_bytes(),
                           base64.b64decode(signature)),
            "The archive's signature does not verify with the app's SUPublicEDKey. "
            "Sign with the Keychain account whose public key is in Info.plist.")
    item = Item(build=release.build, version=release.version, channel=TESTING if channel == TESTING else None,
                url=feed_base(release.feed_url) + release.archive_name, length=release.length,
                signature=signature, pub_date=email.utils.format_datetime(now), notes=notes,
                minimum_system=release.minimum_system)
    updated = Appcast(prune(appcast.items + [item]))

    store.put(release.archive_name, release.archive)       # 1. the archive, under a temporary name
    upload_appcast(store, updated, release.feed_url)          # 2. then the appcast, atomically
    remove_unreferenced(store, updated)                       # 3. then archives nothing points to
    report = verify_published(fetch, release.feed_url, release.build, channel, release.public_key,
                              expected_sha256=release.sha256)
    return [f"Published LCP Desktop {release.version} (build {release.build}) on the {channel} channel."] + report


def promote(build, store, fetch, public_key, notes=None, now=None):
    now = now or datetime.datetime.now(datetime.timezone.utc).replace(microsecond=0)
    appcast = Appcast.parse(store.read(APPCAST))
    same = [item for item in appcast.items if item.build == build]
    require(same, f"Build {build} is not published.")
    require(not any(item.channel is None for item in same), f"Build {build} is already on the stable channel.")
    testing = same[0]
    newest = max((item.build for item in appcast.items if item.channel is None), default=0)
    require(build > newest, f"Build {build} is not newer than stable build {newest}.")
    require(testing.archive in store.list(), f"The archive {testing.archive} is missing on the server.")
    stable = dataclasses.replace(testing, channel=None, pub_date=email.utils.format_datetime(now),
                                 notes=check_notes(notes) if notes else testing.notes)
    feed_url = testing.url[: -len(testing.archive)] + APPCAST
    updated = Appcast(prune(appcast.items + [stable]))
    upload_appcast(store, updated, feed_url)
    remove_unreferenced(store, updated)
    report = verify_published(fetch, feed_url, build, "stable", public_key)
    return [f"Promoted LCP Desktop {testing.version} (build {build}) to the stable channel."] + report


def verify_published(fetch, feed_url, build, channel, public_key, expected_sha256=None):
    """Fetch the public appcast and archive and check the item, the bytes and the Ed25519 signature."""
    appcast = Appcast.parse(fetch(feed_url))
    wanted = TESTING if channel == TESTING else None
    matches = [item for item in appcast.items if item.build == build and item.channel == wanted]
    require(matches, f"The public appcast has no {channel} item for build {build}.")
    item = matches[0]
    require(item.url == feed_base(feed_url) + item.archive, f"Unexpected archive URL {item.url}.")
    data = fetch(item.url)
    require(len(data) == item.length, f"The public archive is {len(data)} bytes; the appcast says {item.length}.")
    digest = hashlib.sha256(data).hexdigest()
    if expected_sha256 is not None:
        require(digest == expected_sha256, "The public archive's SHA-256 differs from the release archive.")
    try:
        signature = base64.b64decode(item.signature, validate=True)
    except ValueError:
        signature = b""
    require(ed25519.verify(public_key_bytes(public_key), data, signature),
            "The public archive's Ed25519 signature does not verify with SUPublicEDKey.")
    return [f"Verified {feed_url}: {channel} item for build {build}.",
            f"Verified {item.url}: {len(data)} bytes, SHA-256 {digest}, Ed25519 signature valid for SUPublicEDKey."]


# Command line


def repository_info():
    return plistlib.loads(INFO_PLIST.read_bytes())


def parse_args(argv=None):
    parser = argparse.ArgumentParser(prog="publish_update.py", description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest="command", required=True)
    publish_command = commands.add_parser("publish", help="publish a packaged release")
    publish_command.add_argument("release", type=Path, help="release directory from package-release.sh --dmg")
    publish_command.add_argument("--stable", dest="channel", action="store_const", const="stable", default=TESTING,
                                 help="publish to Stable directly (default: the testing channel)")
    publish_command.add_argument("--account", default=ACCOUNT, help="Keychain account of the Sparkle signing key")
    publish_command.add_argument("--sign-update", type=Path, help="path to Sparkle's sign_update")
    promote_command = commands.add_parser("promote", help="add a published testing build to Stable")
    promote_command.add_argument("build", type=int)
    promote_command.add_argument("--public-key", help="SUPublicEDKey to verify with (default: Resources/Info.plist)")
    for command in (publish_command, promote_command):
        command.add_argument("--notes", help="short plain-text release notes")
        command.add_argument("--notes-file", type=Path, help="file with short plain-text release notes")
        command.add_argument("--host", default=os.environ.get("LCP_UPDATES_HOST"),
                             help="SSH host alias of the server (or LCP_UPDATES_HOST)")
        command.add_argument("--remote-dir", default=os.environ.get("LCP_UPDATES_DIR"),
                             help="absolute update folder on the server (or LCP_UPDATES_DIR)")
        command.add_argument("--dry-run", type=Path, metavar="LOCAL_DIR",
                             help="write to this local folder instead of the server and verify it")
    options = parser.parse_args(argv)
    if options.dry_run is None and not (options.host and options.remote_dir):
        parser.error("Pass --host and --remote-dir (or set LCP_UPDATES_HOST and LCP_UPDATES_DIR), or --dry-run.")
    if options.notes is not None and options.notes_file is not None:
        parser.error("Use --notes or --notes-file, not both.")
    if options.command == "publish" and options.notes is None and options.notes_file is None:
        parser.error("Release notes are required: --notes or --notes-file.")
    return options


def main(argv=None):
    options = parse_args(argv)
    try:
        notes = options.notes_file.read_text() if options.notes_file else options.notes
        store = LocalStore(options.dry_run) if options.dry_run else SSHStore(options.host, options.remote_dir)
        if options.command == "publish":
            tool = options.sign_update or find_sign_update()
            require(tool is not None, "Sparkle's sign_update was not found. Run swift package resolve in desktop/ "
                                      "or pass --sign-update.")
            with tempfile.TemporaryDirectory(prefix="lcp-publish-") as work:
                release = load_release(options.release, work)
            fetch = (LocalFetcher(options.dry_run, feed_base(release.feed_url)) if options.dry_run
                     else HTTPSFetcher())
            lines = publish(release, store, SparkleSigner(tool, options.account), fetch, options.channel, notes)
        else:
            info = repository_info()
            public_key = options.public_key or info["SUPublicEDKey"]
            fetch = (LocalFetcher(options.dry_run, feed_base(info["SUFeedURL"])) if options.dry_run
                     else HTTPSFetcher())
            lines = promote(options.build, store, fetch, public_key, notes)
        print("\n".join(lines))
        if options.dry_run:
            print(f"Dry run: nothing was sent to a server. The files are in {options.dry_run}.")
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError, ET.ParseError) as error:
        sys.exit(f"Publish update: {error}")


if __name__ == "__main__":
    main()
