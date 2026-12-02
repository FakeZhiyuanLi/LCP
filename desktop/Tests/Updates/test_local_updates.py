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
import time
import unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
import local_updates as updates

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

    def release(self, build):
        folder = self.base / str(build)
        bundle = folder / updates.APP
        macos = bundle / "Contents/MacOS"
        macos.mkdir(parents=True)
        shutil.copy("/bin/sleep", macos / "LCPDesktop")
        info = {"CFBundleIdentifier": "org.lcp.Desktop", "CFBundleExecutable": "LCPDesktop",
                "CFBundlePackageType": "APPL", "CFBundleVersion": str(build),
                "CFBundleShortVersionString": "1." + str(build)}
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


if __name__ == "__main__":
    unittest.main()
