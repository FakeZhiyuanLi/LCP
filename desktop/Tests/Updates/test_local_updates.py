"""Exercise release updates against disposable signed Mac app bundles."""

import contextlib
import io
import json
import math
from pathlib import Path
import os
import plistlib
import shutil
import subprocess
import sys
import tempfile
import stat
import time
import unittest
import zipfile
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import local_updates as updates
import update_fixtures as fixtures

# Xcode reuses the Release folder, so the archived bundle keeps an old date.
STALE = 978307200  # 2001-01-01


@unittest.skipUnless(sys.platform == "darwin", "Uses macOS code signing and atomic directory exchange")
class LocalUpdateTests(unittest.TestCase):
    def setUp(self):
        self.started = math.floor(time.time())
        # Fictional bundles use the real bundle ID; LaunchServices must never see them.
        run = subprocess.run
        def guarded(args, *rest, **options):
            if any("lsregister" in str(arg) for arg in args):
                raise AssertionError(f"A test tried to register an app: {args}")
            return run(args, *rest, **options)
        self.run = mock.patch.object(updates.subprocess, "run", side_effect=guarded).start()
        self.addCleanup(mock.patch.stopall)
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.root = self.base / "state"
        (self.root / "queue").mkdir(parents=True)
        self.lease = self.base / "capture.lock"
        self.destination = self.base / "Applications" / updates.APP
        self.old = self.release(1)
        self.new = self.release(2)
        subprocess.run(["/usr/bin/ditto", "-x", "-k", self.old / updates.ARCHIVE,
                        self.destination.parent], check=True)
        updates.write_json(self.root / "config.json", {
            "enabled": True, "app": str(self.destination), "scripts": str(updates.SCRIPTS)
        })

    def release(self, build, extra=None, name=None):
        folder = self.base / (name or str(build))
        bundle = folder / updates.APP
        macos = bundle / "Contents/MacOS"
        macos.mkdir(parents=True)
        shutil.copy("/bin/sleep", macos / "LCPDesktop")
        info = {"CFBundleIdentifier": "org.lcp.Desktop", "CFBundleExecutable": "LCPDesktop",
                "CFBundlePackageType": "APPL", "CFBundleVersion": str(build),
                "CFBundleShortVersionString": "1." + str(build), **(extra or {})}
        (bundle / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", bundle], check=True,
                       stderr=subprocess.DEVNULL)
        os.utime(bundle, (STALE, STALE))
        archive = folder / updates.ARCHIVE
        subprocess.run(["/usr/bin/ditto", "-c", "-k", "--keepParent", bundle, archive], check=True)
        updates.write_json(folder / "ReleaseManifest.json", {
            "distribution": "personal local distribution", "architecture": "arm64",
            "build": str(build), "version": info["CFBundleShortVersionString"],
            "artifacts": {updates.ARCHIVE: updates.sha(archive)}})
        return folder

    def apply(self):
        return updates.apply(self.root, self.lease)

    def test_safe_update_retry_and_downgrade(self):
        self.assertIn("Queued", updates.publish(self.new, self.root))
        self.assertIn("already queued", updates.publish(self.new, self.root))
        with updates.lock(self.lease):
            self.assertIn("recording", self.apply())
        with subprocess.Popen([self.destination / "Contents/MacOS/LCPDesktop", "5"]) as session:
            try:
                self.assertIn("quit", self.apply())
                self.assertIsNone(session.poll())
            finally:
                session.terminate()
        self.assertEqual(updates.identity(self.destination)["build"], 1)
        self.assertIn("Installed", self.apply())
        self.assertEqual(updates.identity(self.destination)["build"], 2)
        self.assertFalse((self.root / updates.PENDING).exists())
        self.assertIn("already installed", updates.publish(self.new, self.root))
        self.assertIn("older", updates.publish(self.old, self.root))

    def test_corruption_and_post_swap_failure_preserve_install(self):
        updates.publish(self.new, self.root)
        pending = updates.read_json(self.root / updates.PENDING)
        payload = self.root / (pending["sha256"] + ".zip")
        original = payload.read_bytes()
        payload.write_bytes(b"tampered")
        with self.assertRaisesRegex(ValueError, "checksum"):
            self.apply()
        payload.write_bytes(original)
        check = updates.signature
        def signature(app):
            if app == self.destination and updates.identity(app)["build"] == 2:
                raise ValueError("synthetic post-install failure")
            return check(app)
        with mock.patch.object(updates, "signature", side_effect=signature):
            with self.assertRaisesRegex(ValueError, "post-install"):
                self.apply()
        self.assertEqual(updates.identity(self.destination)["build"], 1)
        self.assertIn("Installed", self.apply())

    def test_recovery_after_swap_before_receipt(self):
        updates.publish(self.new, self.root)
        with mock.patch.object(updates, "write_json", side_effect=OSError("simulated interruption")):
            with self.assertRaisesRegex(OSError, "interruption"):
                self.apply()
        self.assertEqual(updates.identity(self.destination)["build"], 2)
        self.assertTrue((self.root / updates.PENDING).exists())
        self.assertIn("Already installed", self.apply())
        self.assertFalse((self.root / updates.PENDING).exists())

    def test_install_refreshes_the_bundle_date_and_registration(self):
        self.assertEqual(self.destination.stat().st_mtime, STALE)
        updates.publish(self.new, self.root)
        with mock.patch.object(updates, "register") as register:
            self.assertIn("Installed", self.apply())
        register.assert_called_once_with(self.destination)
        self.assertGreaterEqual(self.destination.stat().st_mtime, self.started)

    def test_recovery_refreshes_the_bundle(self):
        updates.publish(self.new, self.root)
        with mock.patch.object(updates, "refresh"), \
                mock.patch.object(updates, "write_json", side_effect=OSError("simulated interruption")):
            with self.assertRaisesRegex(OSError, "interruption"):
                self.apply()
        os.utime(self.destination, (STALE, STALE))
        with mock.patch.object(updates, "register") as register:
            self.assertIn("Already installed", self.apply())
        register.assert_called_once_with(self.destination)
        self.assertGreaterEqual(self.destination.stat().st_mtime, self.started)
        self.assertFalse((self.root / updates.PENDING).exists())

    def test_registration_is_limited_to_applications_folders(self):
        updates.publish(self.new, self.root)
        with mock.patch.object(updates, "register", wraps=updates.register) as register:
            self.assertIn("Installed", self.apply())
        register.assert_called_once_with(self.destination)
        self.assertFalse([c for c in self.run.call_args_list if "lsregister" in str(c)])
        # The gate itself, with nothing executed: an Applications install is registered.
        installed = Path.home() / "Applications" / updates.APP
        with mock.patch.object(updates.subprocess, "run") as run:
            updates.register(installed)
        run.assert_called_once()
        self.assertEqual(run.call_args.args[0], [updates.LSREGISTER, "-f", str(installed)])
        self.assertTrue(run.call_args.kwargs["check"])
        self.assertGreater(run.call_args.kwargs["timeout"], 0)

    def test_refresh_failure_does_not_fail_the_install(self):
        errors = [OSError("synthetic refresh failure"),
                  subprocess.CalledProcessError(1, [updates.LSREGISTER]),
                  subprocess.TimeoutExpired([updates.LSREGISTER], 1)]
        for build, error in enumerate(errors, start=2):
            with self.subTest(error=type(error).__name__):
                updates.publish(self.release(build) if build > 2 else self.new, self.root)
                stderr = io.StringIO()
                with mock.patch.object(updates, "register", side_effect=error), \
                        contextlib.redirect_stderr(stderr):
                    self.assertIn("Installed", self.apply())
                self.assertEqual(updates.identity(self.destination)["build"], build)
                self.assertEqual(updates.read_json(self.root / "last-update.json")["build"], build)
                self.assertFalse((self.root / updates.PENDING).exists())
                self.assertIn("LCP Desktop", stderr.getvalue())
                self.assertEqual(stderr.getvalue().count("\n"), 1)

    def test_development_identity_is_scoped_to_the_checkout_and_required_by_the_updater(self):
        config_path = self.root / "config.json"
        config = updates.read_json(config_path)
        self.assertEqual(updates.build_signer(self.root), "-")
        fingerprint = "A" * 40
        config["developmentIdentity"] = fingerprint
        updates.write_json(config_path, config)
        self.assertEqual(updates.build_signer(self.root), fingerprint)
        with self.assertRaisesRegex(ValueError, "Apple Development"):
            updates.publish(self.new, self.root)
        self.assertFalse((self.root / updates.PENDING).exists())

        updates.write_json(config_path, {**config, "scripts": "/another/checkout"})
        self.assertEqual(updates.build_signer(self.root), "-")
        updates.write_json(config_path, {k: v for k, v in config.items() if k != "developmentIdentity"})
        updates.publish(self.new, self.root)
        updates.write_json(config_path, config)
        with self.assertRaisesRegex(ValueError, "Apple Development"):
            self.apply()
        self.assertEqual(updates.identity(self.destination)["build"], 1)

    def test_development_identity_selection_is_unambiguous(self):
        first, second = "A" * 40, "B" * 40
        listing = f'  1) {first} "Apple Development: Fictional One"\n'
        with mock.patch.object(updates.subprocess, "check_output", return_value=listing):
            self.assertEqual(updates.development_identity("auto"), first)
        listing += f'  2) {second} "Apple Development: Fictional Two"\n'
        with mock.patch.object(updates.subprocess, "check_output", return_value=listing):
            with self.assertRaisesRegex(ValueError, "Select one"):
                updates.development_identity("auto")
            self.assertEqual(updates.development_identity(second.lower()), second)


    def test_apply_waits_while_sparkle_installs_this_app(self):
        updates.publish(self.new, self.root)
        with mock.patch.object(updates, "sparkle_installer_active", return_value=True):
            self.assertIn("Sparkle", self.apply())
        self.assertEqual(updates.identity(self.destination)["build"], 1)
        self.assertTrue((self.root / updates.PENDING).exists())
        with mock.patch.object(updates, "sparkle_installer_active", return_value=False):
            self.assertIn("Installed", self.apply())
        self.assertEqual(updates.identity(self.destination)["build"], 2)

    def test_newer_build_installed_by_sparkle_supersedes_the_queue(self):
        updates.publish(self.new, self.root)
        sparkle = self.release(3, name="3-sparkle")
        shutil.rmtree(self.destination)
        subprocess.run(["/usr/bin/ditto", "-x", "-k", sparkle / updates.ARCHIVE, self.destination.parent], check=True)
        with mock.patch.object(updates, "sparkle_installer_active", return_value=False):
            self.assertIn("superseded", self.apply())
        self.assertEqual(updates.identity(self.destination)["build"], 3)
        self.assertFalse((self.root / updates.PENDING).exists())

    def test_equal_build_installed_by_another_updater_clears_the_queue(self):
        updates.publish(self.new, self.root)
        pending = updates.read_json(self.root / updates.PENDING)
        other = self.release(2, extra={"LCPFictionalVariant": "sparkle"}, name="2-sparkle")
        shutil.rmtree(self.destination)
        subprocess.run(["/usr/bin/ditto", "-x", "-k", other / updates.ARCHIVE, self.destination.parent], check=True)
        installed = updates.signature(self.destination)
        self.assertNotEqual(installed, pending["cdhash"])
        with mock.patch.object(updates, "sparkle_installer_active", return_value=False):
            self.assertIn("another updater", self.apply())
        self.assertEqual(updates.signature(self.destination), installed, "the installed copy is kept")
        self.assertFalse((self.root / updates.PENDING).exists())
        self.assertFalse((self.root / (pending["sha256"] + ".zip")).exists())

    def test_sparkle_installer_probe_needs_its_launchd_job_running(self):
        running = subprocess.CompletedProcess([], 0, stdout=b"\tactive count = 1\n\tstate = running\n\tpid = 4242\n")
        with mock.patch.object(updates.subprocess, "run", return_value=running) as run:
            self.assertTrue(updates.sparkle_installer_active())
        run.assert_called_once_with(["/bin/launchctl", "print",
                                     f"gui/{os.getuid()}/org.lcp.Desktop-sparkle-updater"], capture_output=True)
        # Sparkle submits the job with LaunchOnlyOnce and removes it only before its next
        # install, so a finished installer can stay loaded without running.
        for result in (subprocess.CompletedProcess([], 0, stdout=b"\tstate = not running\n"),
                       subprocess.CompletedProcess([], 113, stdout=b"")):
            with mock.patch.object(updates.subprocess, "run", return_value=result):
                self.assertFalse(updates.sparkle_installer_active())


@unittest.skipUnless(sys.platform == "darwin", "Uses macOS code signing")
class NestedCodeTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.app = fixtures.make_app(self.base / "build", 3)
        self.nested = [self.app / p for p in fixtures.SPARKLE_ORDER] + [self.app / fixtures.HELPER]

    def sign_with(self, identity):
        """Run sign_app, recording each codesign call; the fictional identity is applied as ad-hoc."""
        calls = []
        real = subprocess.run

        def codesign(args, *rest, **options):
            args = [str(a) for a in args]
            if args[0] == "/usr/bin/codesign" and "--sign" in args:
                index = args.index("--sign")
                calls.append((Path(args[-1]), args[index + 1], args))
                args[index + 1] = "-"
            return real(args, *rest, **options)

        with mock.patch.object(updates.subprocess, "run", side_effect=codesign):
            updates.sign_app(self.app, identity)
        return calls

    def test_sign_app_signs_every_nested_item_inside_out_with_one_identity(self):
        calls = self.sign_with("A" * 40)

        self.assertEqual([target for target, _, _ in calls], self.nested + [self.app])
        self.assertEqual({identity for _, identity, _ in calls}, {"A" * 40})
        for _, _, args in calls[:5]:
            self.assertEqual(args[args.index("-o") + 1], "runtime", "Sparkle's helpers keep the hardened runtime")
        self.assertIn("--preserve-metadata=entitlements", calls[1][2], "Downloader.xpc keeps its entitlements")
        self.assertIn(updates.BRIDGE_ID, calls[5][2])
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", self.app], check=True)
        for item in self.nested:
            subprocess.run(["/usr/bin/codesign", "--verify", "--strict", item], check=True)

    def test_release_without_sparkle_signs_the_helper_and_app(self):
        shutil.rmtree(self.app / "Contents/Frameworks")
        calls = self.sign_with("A" * 40)
        self.assertEqual([target for target, _, _ in calls], [self.app / fixtures.HELPER, self.app])

    def test_development_signer_check_covers_nested_sparkle_code(self):
        updates.sign_app(self.app, "-")
        checked = []

        def requirement(failing=None):
            def run(args, *rest, **options):
                args = [str(a) for a in args]
                checked.append((Path(args[-1]), args[args.index("-R") + 1]))
                return subprocess.CompletedProcess(args, 1 if failing and args[-1].endswith(failing) else 0)
            return run

        with mock.patch.object(updates.subprocess, "run", side_effect=requirement()):
            updates.verify_development_signer(self.app, {"developmentIdentity": "A" * 40})
        self.assertEqual(sorted(path for path, _ in checked), sorted(self.nested + [self.app]))
        for path, rule in checked:
            self.assertIn('certificate leaf = H"' + "A" * 40 + '"', rule)
        rules = dict(checked)
        self.assertIn('identifier "org.lcp.Desktop"', rules[self.app])
        self.assertIn(f'identifier "{updates.BRIDGE_ID}"', rules[self.app / fixtures.HELPER])

        with mock.patch.object(updates.subprocess, "run", side_effect=requirement("Autoupdate")):
            with self.assertRaisesRegex(ValueError, "Apple Development"):
                updates.verify_development_signer(self.app, {"developmentIdentity": "A" * 40})

    def test_unexpected_nested_code_is_refused(self):
        (self.app / "Contents/Frameworks/Other.framework").mkdir()
        with self.assertRaisesRegex(ValueError, "Frameworks"):
            updates.nested_code(self.app)

    def zip(self, app, name):
        archive = self.base / name
        subprocess.run(["/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, archive], check=True)
        return archive

    def test_unpack_accepts_sparkle_links_and_refuses_escaping_ones(self):
        updates.sign_app(self.app, "-")
        meta = updates.identity(self.app)
        unpacked = updates.unpack(self.zip(self.app, "good.zip"), self.base / "good", meta)
        self.assertTrue((unpacked / fixtures.SPARKLE / "Versions/Current").is_symlink())
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", unpacked], check=True)

        for index, (relative, target) in enumerate((
                (fixtures.SPARKLE / "Escape", "../../../../../../etc"),
                (fixtures.SPARKLE / "Absolute", "/etc/hosts"),
                (Path("Contents/Resources/Outside"), "../Info.plist"))):
            with self.subTest(link=str(relative)):
                app = fixtures.make_app(self.base / f"bad-{index}", 3)
                link = app / relative
                link.parent.mkdir(parents=True, exist_ok=True)
                link.symlink_to(target)
                with self.assertRaisesRegex(ValueError, "Unexpected"):
                    updates.unpack(self.zip(app, f"bad-{index}.zip"), self.base / f"out-{index}", meta)



FRAMEWORK = updates.APP + "/Contents/Frameworks/Sparkle.framework"
# Build 99's links: Versions/Current -> B, and each top-level name -> Versions/Current/<name>.
REAL_LINKS = [(FRAMEWORK + "/Versions/Current", "B")] + [
    (FRAMEWORK + "/" + name, "Versions/Current/" + name)
    for name in ("Sparkle", "Resources", "Autoupdate", "Updater.app", "XPCServices")]


class ArchiveLinkTests(unittest.TestCase):
    """unpack() accepts only Sparkle's downward links, and nothing beneath a link."""

    APP = updates.APP
    F = FRAMEWORK
    REAL_LINKS = REAL_LINKS

    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)

    def archive(self, links=(), files=(), directories=()):
        """A ZIP with ditto-style Unix modes: symlink members store their target as data."""
        path = self.base / f"crafted-{len(list(self.base.iterdir()))}.zip"
        with zipfile.ZipFile(path, "w") as package:
            for name in directories:
                info = zipfile.ZipInfo(name.rstrip("/") + "/")
                info.create_system = 3
                info.external_attr = ((stat.S_IFDIR | 0o755) << 16) | 0x10
                package.writestr(info, b"")
            for name, data in files:
                info = zipfile.ZipInfo(name)
                info.create_system = 3
                info.external_attr = (stat.S_IFREG | 0o644) << 16
                package.writestr(info, data)
            for name, target in links:
                info = zipfile.ZipInfo(name)
                info.create_system = 3
                info.external_attr = (stat.S_IFLNK | 0o755) << 16
                package.writestr(info, target)
        return path

    def assert_refused(self, archive, message="Unexpected"):
        out = self.base / "out"
        with self.assertRaisesRegex(ValueError, message):
            updates.unpack(archive, out, {"build": 3, "version": "1.3"})
        self.assertFalse(out.exists(), "nothing is extracted from a refused archive")

    def test_real_sparkle_link_set_is_accepted(self):
        files = [(self.F + "/Versions/B/Sparkle", b"x"), (self.F + "/Versions/B/Resources/Info.plist", b"x")]
        updates.check_archive_members(zipfile.ZipFile(self.archive(self.REAL_LINKS, files)))
        # The same links in a ditto archive of a signed fictional bundle extract and verify.
        app = fixtures.make_app(self.base / "build", 3)
        updates.sign_app(app, "-")
        archive = self.base / "ditto.zip"
        subprocess.run(["/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, archive], check=True)
        unpacked = updates.unpack(archive, self.base / "ditto", updates.identity(app))
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", unpacked], check=True)

    def test_link_chain_beneath_a_linked_directory_is_refused(self):
        # Lexically Z/w stays in the framework; on disk it resolves to Contents/x.
        self.assert_refused(self.archive([(self.F + "/Versions/B/Z", "../../Versions"),
                                          (self.F + "/Versions/B/Z/w", "../../../x")]))
        # The same nesting is refused even when every target points downward.
        self.assert_refused(self.archive([(self.F + "/Versions/B/Z", "Resources"),
                                          (self.F + "/Versions/B/Z/w", "x")]))

    def test_dot_dot_is_refused_even_when_it_stays_inside(self):
        self.assert_refused(self.archive([(self.F + "/Versions/B/Y", "../B/Resources")]))
        self.assert_refused(self.archive([(self.F + "/Versions/Current", "./B")]))
        self.assert_refused(self.archive([(self.F + "/Versions/Current", "B/")]))

    def test_members_beneath_a_linked_directory_are_refused(self):
        link = [(self.F + "/Versions/Current", "B")]
        self.assert_refused(self.archive(link, files=[(self.F + "/Versions/Current/evil", b"x")]))
        self.assert_refused(self.archive(link, directories=[self.F + "/Versions/Current/sub"]))
        self.assert_refused(self.archive(link, directories=[self.F + "/Versions/Current"]))
        # APFS is case-insensitive by default, so a differently cased path is the same path.
        self.assert_refused(self.archive(link, files=[(self.F + "/versions/CURRENT/evil", b"x")]))
        # ditto applies __MACOSX AppleDouble data to the mirrored path.
        self.assert_refused(self.archive(link, files=[
            ("__MACOSX/" + self.F + "/Versions/Current/._evil", b"x")]))

    def test_absolute_empty_nul_and_outside_links_are_refused(self):
        for target in ("/etc", "/Users", "", "B\0x"):
            with self.subTest(target=target):
                self.assert_refused(self.archive([(self.F + "/Versions/Current", target)]))
        self.assert_refused(self.archive([(self.APP + "/Contents/Resources/link", "Info.plist")]))
        self.assert_refused(self.archive([(self.F, "Versions/B")]), "Unexpected")

    def test_duplicate_members_are_refused(self):
        self.assert_refused(self.archive([(self.F + "/Versions/Current", "B")],
                                         files=[(self.F + "/Versions/Current", b"x")]))


if __name__ == "__main__":
    unittest.main()
