"""Disposable LCP Desktop bundles with a fictional Sparkle.framework layout for the update tests.

Every executable is a copy of /bin/sleep, so the bundles can be signed and verified
but contain no LCP or Sparkle code.
"""

from pathlib import Path
import plistlib
import shutil

SPARKLE = Path("Contents/Frameworks/Sparkle.framework")
# The separately signed items, innermost first, as local_updates.sign_app must sign them.
SPARKLE_ORDER = (
    SPARKLE / "Versions/B/XPCServices/Installer.xpc",
    SPARKLE / "Versions/B/XPCServices/Downloader.xpc",
    SPARKLE / "Versions/B/Autoupdate",
    SPARKLE / "Versions/B/Updater.app",
    SPARKLE,
)
HELPER = Path("Contents/Helpers/LCPAgentBridge")


def _bundle(path, identifier, executable, package_type):
    (path / "Contents/MacOS").mkdir(parents=True)
    shutil.copy("/bin/sleep", path / "Contents/MacOS" / executable)
    (path / "Contents/Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": identifier, "CFBundleExecutable": executable,
        "CFBundlePackageType": package_type}))


def add_sparkle(app):
    """Add the Sparkle 2 framework layout: Versions/B, Current and the top-level links."""
    framework = app / SPARKLE
    version = framework / "Versions/B"
    _bundle(version / "XPCServices/Installer.xpc", "org.sparkle-project.InstallerLauncher", "Installer", "XPC!")
    _bundle(version / "XPCServices/Downloader.xpc", "org.sparkle-project.DownloaderService", "Downloader", "XPC!")
    _bundle(version / "Updater.app", "org.sparkle-project.Sparkle.Updater", "Updater", "APPL")
    shutil.copy("/bin/sleep", version / "Autoupdate")
    shutil.copy("/bin/sleep", version / "Sparkle")
    (version / "Resources").mkdir()
    (version / "Resources/Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "org.sparkle-project.Sparkle", "CFBundleExecutable": "Sparkle",
        "CFBundlePackageType": "FMWK"}))
    (framework / "Versions/Current").symlink_to("B")
    for name in ("Sparkle", "Resources", "Autoupdate", "Updater.app", "XPCServices"):
        (framework / name).symlink_to(f"Versions/Current/{name}")
    return framework


def add_helper(app):
    helper = app / HELPER
    helper.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy("/bin/sleep", helper)
    return helper


def make_app(folder, build, version=None, extra_info=None, sparkle=True):
    """A fictional, unsigned LCP Desktop.app at folder/LCP Desktop.app."""
    app = folder / "LCP Desktop.app"
    (app / "Contents/MacOS").mkdir(parents=True)
    shutil.copy("/bin/sleep", app / "Contents/MacOS/LCPDesktop")
    info = {"CFBundleIdentifier": "org.lcp.Desktop", "CFBundleExecutable": "LCPDesktop",
            "CFBundlePackageType": "APPL", "CFBundleVersion": str(build),
            "CFBundleShortVersionString": version or f"1.{build}", "LSMinimumSystemVersion": "14.0",
            **(extra_info or {})}
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
    add_helper(app)
    if sparkle:
        add_sparkle(app)
    return app
