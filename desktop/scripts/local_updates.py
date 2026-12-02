"""Apply verified releases from one opted-in local checkout after LCP Desktop quits."""

import argparse
from contextlib import contextmanager
import ctypes
import fcntl
import hashlib
import json
import os
from pathlib import Path
import plistlib
import posixpath
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import unicodedata


SCRIPTS = Path(__file__).resolve().parent
ROOT = Path.home() / "Library/Application Support/LCP Desktop Updates"
LEASE = Path.home() / "Library/Application Support/LCP Capture/capture.lock"
LABEL = "org.lcp.desktop.local-updates"
PLIST = Path.home() / "Library/LaunchAgents" / (LABEL + ".plist")
DOMAIN = "gui/" + str(os.getuid())
APP = "LCP Desktop.app"
ARCHIVE = "LCPDesktop-arm64.zip"
PENDING = Path("queue/pending.json")
BRIDGE_ID = "org.lcp.Desktop.AgentBridge"
HELPER = Path("Contents/Helpers/LCPAgentBridge")
SPARKLE = Path("Contents/Frameworks/Sparkle.framework")
# Sparkle's documented order for re-signing its helpers, innermost first. Its
# helpers keep the hardened runtime they ship with; only Downloader.xpc keeps
# entitlements.
SPARKLE_CODE = (
    ("Versions/B/XPCServices/Installer.xpc", ("-o", "runtime")),
    ("Versions/B/XPCServices/Downloader.xpc", ("-o", "runtime", "--preserve-metadata=entitlements")),
    ("Versions/B/Autoupdate", ("-o", "runtime")),
    ("Versions/B/Updater.app", ("-o", "runtime")),
    (".", ("-o", "runtime")),
)
# Sparkle's installer runs as this launchd job while it prepares or installs an update.
SPARKLE_INSTALLER = "org.lcp.Desktop-sparkle-updater"
LSREGISTER = ("/System/Library/Frameworks/CoreServices.framework/Frameworks/"
              "LaunchServices.framework/Support/lsregister")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def atomic_bytes(path, data):
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as tmp:
        try:
            tmp.write(data)
            tmp.flush()
            os.fsync(tmp.fileno())
        except BaseException:
            os.unlink(tmp.name)
            raise
    os.replace(tmp.name, path)


def write_json(path, value):
    atomic_bytes(path, (json.dumps(value, indent=2) + "\n").encode())


def read_json(path):
    return json.loads(path.read_bytes())


@contextmanager
def lock(path, nonblocking=False):
    fd = os.open(path, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        require(stat.S_ISREG(os.fstat(fd).st_mode), f"Expected a regular lock file at {path}")
        flags = fcntl.LOCK_EX | (fcntl.LOCK_NB if nonblocking else 0)
        fcntl.flock(fd, flags)
        require(os.path.samestat(os.fstat(fd), path.lstat()), "Lock file changed during acquisition")
        yield
    finally:
        os.close(fd)


def sha(path):
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for block in iter(lambda: source.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def identity(app):
    require(app.is_dir() and not app.is_symlink(), f"Expected an installed app at {app}")
    info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
    require(info.get("CFBundleIdentifier") == "org.lcp.Desktop" and
            info.get("CFBundleExecutable") == "LCPDesktop", "Expected an LCP Desktop bundle")
    build = info["CFBundleVersion"]
    require(isinstance(build, str) and re.fullmatch(r"[1-9][0-9]*", build), "Invalid desktop build number")
    return {"build": int(build), "version": info["CFBundleShortVersionString"]}


def signature(app):
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", app], check=True)
    details = subprocess.run(["/usr/bin/codesign", "-dvvv", app], check=True, stderr=subprocess.PIPE).stderr
    match = re.search(rb"^CandidateCDHashFull sha256=([a-f0-9]{64})$", details, re.MULTILINE)
    require(match, "Expected a signed desktop code directory")
    return match[1].decode()


def development_identity(selection):
    listing = subprocess.check_output(["/usr/bin/security", "find-identity", "-v", "-p", "codesigning"], text=True)
    identities = re.findall(r'^\s*\d+\)\s+([a-fA-F0-9]{40})\s+"Apple Development:[^"\n]+"', listing, re.MULTILINE)
    fingerprints = {fingerprint.upper() for fingerprint in identities}
    if selection == "auto":
        require(len(fingerprints) == 1, "Select one valid Apple Development identity with --apple-development FINGERPRINT.")
        return fingerprints.pop()
    require(selection.upper() in fingerprints, "The selected Apple Development signing identity is unavailable.")
    return selection.upper()


def build_signer(root=ROOT):
    path = root / "config.json"
    if path.exists():
        config = read_json(path)
        if config.get("scripts") == str(SCRIPTS) and "developmentIdentity" in config:
            fingerprint = config["developmentIdentity"]
            require(isinstance(fingerprint, str) and re.fullmatch(r"[0-9A-F]{40}", fingerprint),
                    "Invalid local signing preference. Select the Apple Development identity again.")
            return fingerprint
    return "-"


def nested_code(app):
    """Separately signed code inside the app, innermost first: (path, codesign options, pinned identifier).

    Builds before Sparkle have only the agent helper. Anything else in
    Contents/Frameworks is refused, so no nested code is left unsigned.
    """
    items = []
    frameworks = app / "Contents/Frameworks"
    if os.path.lexists(frameworks):
        require(frameworks.is_dir() and not frameworks.is_symlink() and
                [p.name for p in frameworks.iterdir()] == [SPARKLE.name],
                "Unexpected code in Contents/Frameworks. Only Sparkle.framework is expected.")
        framework = app / SPARKLE
        require(framework.is_dir() and not framework.is_symlink(), "Sparkle.framework is not a directory.")
        for relative, options in SPARKLE_CODE:
            target = framework / relative
            require(target.exists() and not target.is_symlink(), f"Sparkle.framework is missing {relative}.")
            items.append((target, options, None))
    items.append((app / HELPER, ("--identifier", BRIDGE_ID), BRIDGE_ID))
    return items


def sign_app(app, identity):
    """Sign every nested item inside-out, then the app, with one identity and no entitlements of our own."""
    for target, options, _ in nested_code(app):
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", identity, "--timestamp=none",
                        *options, str(target)], check=True)
    subprocess.run(["/usr/bin/codesign", "--force", "--sign", identity, "--timestamp=none", str(app)], check=True)


def verify_development_signer(app, config):
    fingerprint = config.get("developmentIdentity")
    if fingerprint is None:
        return
    require(isinstance(fingerprint, str) and re.fullmatch(r"[0-9A-F]{40}", fingerprint), "Invalid local signing identity.")
    targets = [(target, identifier) for target, _, identifier in nested_code(app)] + [(app, "org.lcp.Desktop")]
    for target, identifier in targets:
        requirement = f'=anchor apple generic and certificate leaf = H"{fingerprint}"'
        if identifier:
            requirement += f' and identifier "{identifier}"'
        check = subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "-R", requirement, target], capture_output=True)
        require(check.returncode == 0, "Build this release with the configured Apple Development identity before installing it.")


def sparkle_installer_active():
    """Whether Sparkle's installer for this app is running: it installs when LCP Desktop quits."""
    result = subprocess.run(["/bin/launchctl", "print", f"{DOMAIN}/{SPARKLE_INSTALLER}"], capture_output=True)
    return result.returncode == 0 and re.search(rb"^\s*state = running$", result.stdout or b"", re.MULTILINE) is not None


def running(app):
    # Use the executable path; a copy in another Applications folder is independent.
    wanted = app / "Contents/MacOS/LCPDesktop"
    listing = subprocess.check_output(["/bin/ps", "-axww", "-o", "comm="], text=True)
    for entry in listing.splitlines():
        candidate = Path(entry.strip())
        if candidate.name == wanted.name and (candidate == wanted or
                                               (candidate.is_file() and candidate.samefile(wanted))):
            return True
    return False


def in_applications(app):
    return app.parent in (Path("/Applications"), Path.home() / "Applications")


def register(app):
    # A bundle elsewhere, such as a test copy, would add a second LCP Desktop to
    # LaunchServices and Spotlight.
    if in_applications(app):
        subprocess.run([LSREGISTER, "-f", str(app)], check=True, capture_output=True, timeout=60)


def refresh(app):
    """Make Finder, the Dock and the app's own icon notice a newly installed build.

    macOS caches an app's icon by its path and bundle date, and ditto keeps the
    archive's date, so the bundle gets a new date and is registered again. The
    install is complete and verified by now, so a failure is only reported.
    """
    try:
        os.utime(app, None)
        register(app)
    except (OSError, subprocess.SubprocessError) as error:
        print(f"LCP Desktop is installed, but refreshing its icon failed: {error}", file=sys.stderr)


def exchange(left, right):
    rename = ctypes.CDLL(None, use_errno=True).renamex_np
    rename.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
    if rename(os.fsencode(left), os.fsencode(right), 2):  # RENAME_SWAP
        error = ctypes.get_errno()
        raise OSError(error, os.strerror(error), str(right))


def publish(release, root=ROOT, automatic=False, expected=None):
    config_path = root / "config.json"
    if automatic and not config_path.exists():
        return
    with lock(root / "update.lock"):
        config = read_json(config_path)
        if automatic and (not config["enabled"] or config["scripts"] != str(SCRIPTS)):
            return
        require(config["enabled"], "Enable local updates first.")
        manifest = read_json(release / "ReleaseManifest.json")
        require(manifest.get("distribution") == "personal local distribution" and
                manifest.get("architecture") == "arm64", "Choose a personal arm64 release packaged with --dmg.")
        meta = {"build": int(manifest["build"]), "version": manifest["version"]}
        checksum = manifest["artifacts"][ARCHIVE]
        require(re.fullmatch(r"[0-9a-f]{64}", checksum) and (expected is None or expected == checksum),
                "The packaged release digest changed.")
        installed = identity(Path(config["app"]))
        pending = read_json(root / PENDING) if (root / PENDING).exists() else None
        if meta["build"] < installed["build"] or (pending and meta["build"] < pending["build"]):
            return "Skipped older local release."
        if pending and pending["build"] == meta["build"]:
            require(pending["sha256"] == checksum, "A different update already uses this build number.")
            return f"Build {meta['build']} is already queued."
        with tempfile.TemporaryDirectory(dir=root) as tmp:
            stage = Path(tmp)
            archive = stage / ARCHIVE
            shutil.copyfile(release / ARCHIVE, archive)
            require(sha(archive) == checksum, "Release ZIP failed checksum verification.")
            candidate = unpack(archive, stage / "expanded", meta)
            code = signature(candidate)
            verify_development_signer(candidate, config)
            if installed["build"] == meta["build"]:
                require(installed == meta and signature(Path(config["app"])) == code,
                        "Installed release already has this build number with different contents.")
                return f"Build {meta['build']} is already installed."
            target_archive = root / (checksum + ".zip")
            os.replace(archive, target_archive)
            write_json(root / PENDING, {**meta, "sha256": checksum, "cdhash": code})
            if pending and pending["sha256"] != checksum:
                (root / (pending["sha256"] + ".zip")).unlink(missing_ok=True)
        return f"Queued LCP Desktop {meta['version']} for {config['app']}."


def _fold(path):
    # APFS compares names without case or Unicode normalization differences by default.
    return unicodedata.normalize("NFD", path).casefold()


def _plain_parts(path):
    parts = path.split("/")
    return parts if all(part not in ("", ".", "..") for part in parts) else None


def check_archive_members(package):
    """Accept only our release format, before anything is extracted.

    One native bundle and ditto's AppleDouble companions. The only symlinks are
    Sparkle.framework's own links, which point downward: a link must lie inside the
    framework, its target must be relative with no empty, "." or ".." component, and
    no member may lie beneath any link. Extraction then never writes or resolves
    through a link, and every link resolves inside the framework.
    """
    framework = _fold(posixpath.join(APP, str(SPARKLE))) + "/"
    seen, links, paths = set(), [], []
    for member in package.infolist():
        name = member.filename.rstrip("/")
        parts = _plain_parts(name)
        require(parts is not None and parts[0] in (APP, "__MACOSX"), "Unexpected file in update archive.")
        key = _fold(name)
        require(key not in seen, "Unexpected duplicate file in update archive.")
        seen.add(key)
        if parts[0] == "__MACOSX":
            # ditto applies __MACOSX/<dir>/._<name> to <dir>/<name>.
            last = parts[-1][2:] if parts[-1].startswith("._") else parts[-1]
            paths.append(_fold("/".join(parts[1:-1] + [last])))
        else:
            paths.append(key)
        if stat.S_ISLNK(member.external_attr >> 16):
            try:
                target = package.read(member).decode("utf-8")
            except UnicodeDecodeError:
                target = ""
            require(key.startswith(framework) and "\0" not in target and _plain_parts(target) is not None,
                    "Unexpected link in update archive.")
            links.append(key)
    for path in paths:
        require(not any(path.startswith(link + "/") for link in links),
                "Unexpected file beneath a link in update archive.")


def unpack(archive, folder, meta):
    import zipfile
    with zipfile.ZipFile(archive) as package:
        check_archive_members(package)
    subprocess.run(["/usr/bin/ditto", "-x", "-k", archive, folder], check=True)
    candidate = folder / APP
    require(identity(candidate) == meta, "Release and bundle versions differ.")
    return candidate


def apply(root=ROOT, capture=LEASE):
    with lock(root / "update.lock"):
        pending = root / PENDING
        if not pending.exists():
            return "No update queued."
        config = read_json(root / "config.json")
        require(config["enabled"], "Local updates are disabled.")
        dest = Path(config["app"])
        update = read_json(pending)
        meta = {k: update[k] for k in ("build", "version")}
        checksum = update["sha256"]
        require(re.fullmatch(r"[0-9a-f]{64}", checksum), "Invalid update archive digest.")
        archive = root / (checksum + ".zip")
        # One installer per quit: while Sparkle's installer runs, it owns this app.
        # Afterwards, the checks below drop a queued build it superseded.
        if sparkle_installer_active():
            return "Waiting for Sparkle to finish updating LCP Desktop."
        installed = identity(dest)
        if installed["build"] >= meta["build"]:
            result = "Already installed or superseded."
            if installed["build"] == meta["build"]:
                if signature(dest) == update["cdhash"]:
                    require(installed == meta, "Installed build number matches a different version.")
                    verify_development_signer(dest, config)
                    # The previous run may have stopped between the exchange and the refresh.
                    refresh(dest)
                else:
                    # Sparkle or a disk image installed its own copy of this build. Never
                    # replace an equal build; keep the installed copy and drop ours.
                    result = f"Build {meta['build']} was already installed by another updater."
        elif running(dest):
            return "Waiting for LCP Desktop to quit."
        else:
            capture.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
            try:
                with lock(capture, nonblocking=True):
                    require(sha(archive) == checksum, "Queued ZIP failed checksum verification.")
                    predecessor = dest.stat()
                    signature(dest)
                    # Staging alongside the destination guarantees a same-volume exchange.
                    with tempfile.TemporaryDirectory(prefix=".lcp-desktop-update-", dir=dest.parent) as tmp:
                        staged = unpack(archive, Path(tmp), meta)
                        require(signature(staged) == update["cdhash"], "Staged app signature changed.")
                        verify_development_signer(staged, config)
                        require(os.path.samestat(predecessor, dest.lstat()), "Installed app changed during staging.")
                        if running(dest):
                            return "Waiting for LCP Desktop to quit."
                        exchange(staged, dest)
                        try:
                            require(signature(dest) == update["cdhash"], "Installed app verification failed.")
                        except BaseException:
                            exchange(staged, dest)
                            raise
            except BlockingIOError:
                return "Waiting for the lecture recording to finish."
            refresh(dest)
            result = f"Installed LCP Desktop {meta['version']}."
        write_json(root / "last-update.json", {**meta, "app": str(dest), "result": result})
        pending.unlink()
        archive.unlink(missing_ok=True)
        return result


def enable(app, apple_development=None):
    dest = app.expanduser().absolute()
    require(dest.name == APP and in_applications(dest),
            "Select the existing LCP Desktop.app in Applications.")
    identity(dest)
    signature(dest)
    require(os.access(dest.parent, os.W_OK | os.X_OK), f"Write access is needed to update {dest.parent}.")
    ROOT.mkdir(mode=0o700, parents=True, exist_ok=True)
    with lock(ROOT / "update.lock"):
        config = ROOT / "config.json"
        previous = read_json(config) if config.exists() else {}
        settings = {"enabled": True, "app": str(dest), "scripts": str(SCRIPTS)}
        if apple_development is not None:
            settings["developmentIdentity"] = development_identity(apple_development)
        elif previous.get("scripts") == str(SCRIPTS) and "developmentIdentity" in previous:
            settings["developmentIdentity"] = previous["developmentIdentity"]
        if (ROOT / PENDING).exists():
            require(previous.get("app") == str(dest), "Finish the queued update before changing destinations.")
            require(previous.get("developmentIdentity") == settings.get("developmentIdentity"),
                    "Finish the queued update before changing signing identities.")
        (ROOT / "queue").mkdir(mode=0o700, exist_ok=True)
        worker = ROOT / "local_updates.py"
        atomic_bytes(worker, Path(__file__).read_bytes())
        spec = {"Label": LABEL, "ProgramArguments": ["/usr/bin/python3", "-I", str(worker), "apply"],
                "QueueDirectories": [str(ROOT / "queue")], "ThrottleInterval": 10,
                "StandardErrorPath": str(ROOT / "error.log")}
        PLIST.parent.mkdir(parents=True, exist_ok=True)
        atomic_bytes(PLIST, plistlib.dumps(spec))
        service = DOMAIN + "/" + LABEL
        if subprocess.run(["/bin/launchctl", "print", service], capture_output=True).returncode:
            subprocess.run(["/bin/launchctl", "enable", service], check=True)
            subprocess.run(["/bin/launchctl", "bootstrap", DOMAIN, PLIST], check=True)
        write_json(config, settings)
    return f"Local automatic updates enabled for {dest}."


def disable():
    with lock(ROOT / "update.lock"):
        config = read_json(ROOT / "config.json")
        config["enabled"] = False
        write_json(ROOT / "config.json", config)
        pending = ROOT / PENDING
        if pending.exists():
            checksum = read_json(pending)["sha256"]
            pending.unlink()
            if re.fullmatch(r"[0-9a-f]{64}", checksum):
                (ROOT / (checksum + ".zip")).unlink(missing_ok=True)
    if not subprocess.run(["/bin/launchctl", "print", DOMAIN + "/" + LABEL], capture_output=True).returncode:
        subprocess.run(["/bin/launchctl", "bootout", DOMAIN + "/" + LABEL], check=True)
    PLIST.unlink(missing_ok=True)
    return "Local automatic updates disabled."


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="command", required=True)
    enable_command = commands.add_parser("enable")
    enable_command.add_argument("--app", type=Path, required=True)
    enable_command.add_argument("--apple-development", nargs="?", const="auto", metavar="FINGERPRINT",
                                help="remember an Apple Development identity for personal builds from this checkout")
    commands.add_parser("build-signer", help="show this checkout's code signing selector for build-app.sh")
    sign_command = commands.add_parser("sign-app", help="sign a staged app's nested code inside-out, then the app")
    sign_command.add_argument("--identity", required=True, help="'-' for ad-hoc, or a signing identity's SHA-1")
    sign_command.add_argument("app", type=Path)
    commands.add_parser("publish").add_argument("release", type=Path)
    for command in ("status", "apply", "disable"):
        commands.add_parser(command)
    options = parser.parse_args()
    try:
        if options.command == "enable":
            result = enable(options.app, options.apple_development)
        elif options.command == "build-signer":
            result = build_signer()
        elif options.command == "sign-app":
            require(options.identity == "-" or re.fullmatch(r"[0-9A-Fa-f]{40}", options.identity),
                    "Pass '-' or a 40-character SHA-1 signing identity.")
            sign_app(options.app, options.identity)
            result = f"Signed {options.app} and its nested code."
        elif not (ROOT / "config.json").exists():
            require(options.command in ("status", "disable"), "Enable local updates first.")
            result = "Local automatic updates are disabled."
        elif options.command == "publish":
            result = publish(options.release)
        elif options.command == "apply":
            result = apply()
        elif options.command == "disable":
            result = disable()
        else:
            with lock(ROOT / "update.lock"):
                config = read_json(ROOT / "config.json")
                result = json.dumps({"enabled": config["enabled"], "app": config["app"],
                                     "signing": "Apple Development" if config.get("developmentIdentity") else "default",
                                     "installed": identity(Path(config["app"])),
                                     "pending": read_json(ROOT / PENDING) if (ROOT / PENDING).exists() else None,
                                     "lastUpdate": read_json(ROOT / "last-update.json") if (ROOT / "last-update.json").exists() else None},
                                    indent=2)
        print(result)
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Local update: {error}\n")


if __name__ == "__main__":
    main()
