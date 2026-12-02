"""Exercise importing a release built on another Mac against disposable signed bundles."""

import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import local_updates as updates
import remote_release as remote
import update_fixtures as fixtures


class LocalRemote:
    """Stands in for the build Mac by reading this Mac's filesystem."""

    name = "build-mac"

    def list_directory(self, directory):
        return sorted(os.listdir(directory))

    def copy_file(self, path, destination):
        shutil.copyfile(path, destination)


@unittest.skipUnless(sys.platform == "darwin", "Uses macOS code signing and atomic directory exchange")
class RemoteReleaseTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.root = self.base / "state"
        (self.root / "queue").mkdir(parents=True)
        self.imports = self.base / "imports"
        self.destination = self.base / "Applications" / updates.APP
        installed = self.release(1)
        subprocess.run(["/usr/bin/ditto", "-x", "-k", installed / updates.ARCHIVE,
                        self.destination.parent], check=True)
        updates.write_json(self.root / "config.json", {
            "enabled": True, "app": str(self.destination), "scripts": str(updates.SCRIPTS)
        })
        self.new = self.release(2)

    def release(self, build, distribution="personal local distribution", sparkle=False):
        folder = self.base / "build-mac" / f"LCPDesktop-2026113{build}T000000Z"
        if sparkle:
            bundle = fixtures.make_app(folder / "staging", build)
        else:
            bundle = folder / "staging" / updates.APP
            macos = bundle / "Contents/MacOS"
            macos.mkdir(parents=True)
            shutil.copy("/bin/sleep", macos / "LCPDesktop")
            info = {"CFBundleIdentifier": "org.lcp.Desktop", "CFBundleExecutable": "LCPDesktop",
                    "CFBundlePackageType": "APPL", "CFBundleVersion": str(build),
                    "CFBundleShortVersionString": "1." + str(build)}
            (bundle / "Contents/Info.plist").write_bytes(plistlib.dumps(info))
        info = plistlib.loads((bundle / "Contents/Info.plist").read_bytes())
        receipt = bundle / "Contents/Resources/BuildReceipt.json"
        receipt.parent.mkdir(exist_ok=True)
        updates.write_json(receipt, {"configuration": "Release", "git_head": "f" * 40, "git_dirty": False})
        if sparkle:
            updates.sign_app(bundle, "-")
        else:
            subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", bundle], check=True,
                           stderr=subprocess.DEVNULL)
        archive = folder / updates.ARCHIVE
        subprocess.run(["/usr/bin/ditto", "-c", "-k", "--keepParent", bundle, archive], check=True)
        shutil.rmtree(folder / "staging")
        manifest = {"schema_version": 1, "distribution": distribution, "architecture": "arm64",
                    "build": str(build), "version": info["CFBundleShortVersionString"],
                    "signing": "ad-hoc; not Developer ID signed or notarized",
                    "disk_image": f"LCPDesktop-1.{build}-{build}-arm64.dmg",
                    "artifacts": {updates.ARCHIVE: updates.sha(archive)}}
        updates.write_json(folder / remote.MANIFEST, manifest)
        self.write_sums(folder)
        return folder

    def write_sums(self, folder):
        names = (remote.MANIFEST, updates.ARCHIVE)
        (folder / remote.SUMS).write_text("".join(f"{updates.sha(folder / n)}  {n}\n" for n in names))

    def import_new(self, **options):
        return remote.import_release(LocalRemote(), str(self.new), root=self.root,
                                     destination=self.imports, verify=updates.signature, **options)

    def assert_nothing_imported(self):
        self.assertFalse((self.root / updates.PENDING).exists())
        self.assertEqual([p.name for p in self.imports.iterdir()] if self.imports.exists() else [], [])

    def test_imports_verified_release_queues_it_and_records_its_source(self):
        output, receipt, result = self.import_new()

        self.assertIn("Queued", result)
        self.assertEqual(output.name, self.new.name + "-from-build-mac")
        self.assertEqual(receipt["git_head"], "f" * 40)
        manifest = updates.read_json(output / remote.MANIFEST)
        self.assertEqual(manifest["source"]["host"], "build-mac")
        self.assertEqual(manifest["source"]["release"], str(self.new))
        self.assertEqual(manifest["source"]["archive_sha256"],
                         updates.read_json(self.new / remote.MANIFEST)["artifacts"][updates.ARCHIVE])
        self.assertNotIn("disk_image", manifest)
        self.assertEqual(remote.read_sums(output / remote.SUMS),
                         {name: updates.sha(output / name) for name in (remote.MANIFEST, updates.ARCHIVE)})
        self.assertIn("Installed", updates.apply(self.root, self.base / "capture.lock"))
        self.assertEqual(updates.identity(self.destination)["build"], 2)

    def test_corrupted_archive_is_rejected_without_importing(self):
        archive = self.new / updates.ARCHIVE
        archive.write_bytes(archive.read_bytes()[:-10])

        with self.assertRaisesRegex(ValueError, "checksum"):
            self.import_new()
        self.assert_nothing_imported()

    def test_manifest_must_match_checksums_and_be_a_personal_release(self):
        manifest = updates.read_json(self.new / remote.MANIFEST)
        updates.write_json(self.new / remote.MANIFEST, {**manifest, "build": "3"})
        with self.assertRaisesRegex(ValueError, "checksum"):
            self.import_new()

        updates.write_json(self.new / remote.MANIFEST, {**manifest, "distribution": "public preview"})
        self.write_sums(self.new)
        with self.assertRaisesRegex(ValueError, "personal"):
            self.import_new()
        self.assert_nothing_imported()

    def test_release_is_signed_with_the_configured_development_identity(self):
        config = updates.read_json(self.root / "config.json")
        updates.write_json(self.root / "config.json", {**config, "developmentIdentity": "A" * 40})
        signed = []

        def sign(app, identity):
            signed.append(identity)
            subprocess.run(["/usr/bin/codesign", "--force", "--sign", "-", app], check=True,
                           stderr=subprocess.DEVNULL)

        with mock.patch.object(updates, "verify_development_signer") as verify_signer:
            output, _, result = self.import_new(signer=sign)

        self.assertEqual(signed, ["A" * 40])
        self.assertIn("Queued", result)
        verify_signer.assert_called()
        self.assertEqual(updates.read_json(output / remote.MANIFEST)["signing"], "Apple Development local build")

    def test_unsigned_import_keeps_the_build_signature(self):
        output, _, _ = self.import_new(signer=mock.Mock(side_effect=AssertionError("no identity configured")))

        self.assertEqual(updates.read_json(output / remote.MANIFEST)["signing"],
                         "ad-hoc; not Developer ID signed or notarized")

    def test_repeat_import_is_refused(self):
        output, _, _ = self.import_new()

        with self.assertRaisesRegex(FileExistsError, "Already imported"):
            self.import_new()
        self.assertTrue(output.is_dir())

    def test_local_updates_must_be_enabled(self):
        (self.root / "config.json").unlink()

        with self.assertRaisesRegex(ValueError, "Enable local updates"):
            self.import_new()
        self.assert_nothing_imported()

    def test_receipt_is_required(self):
        with mock.patch.object(remote, "read_receipt", side_effect=ValueError("no build receipt")):
            with self.assertRaisesRegex(ValueError, "receipt"):
                self.import_new()
        self.assert_nothing_imported()


    def test_default_signer_resigns_nested_sparkle_code_inside_out(self):
        new = self.release(3, sparkle=True)
        config = updates.read_json(self.root / "config.json")
        updates.write_json(self.root / "config.json", {**config, "developmentIdentity": "A" * 40})
        calls = []
        real = subprocess.run

        def codesign(args, *rest, **options):
            args = [str(a) for a in args]
            if args[0] == "/usr/bin/codesign" and "--sign" in args:
                index = args.index("--sign")
                calls.append((Path(args[-1]).relative_to(scratch[0]) if scratch else Path(args[-1]), args[index + 1]))
                args[index + 1] = "-"
            return real(args, *rest, **options)

        scratch = []
        unpack = updates.unpack

        def remember(archive, folder, meta):
            app = unpack(archive, folder, meta)
            scratch.append(app)
            return app

        with mock.patch.object(updates, "unpack", side_effect=remember), \
                mock.patch.object(updates.subprocess, "run", side_effect=codesign), \
                mock.patch.object(updates, "verify_development_signer"):
            output, _, result = remote.import_release(LocalRemote(), str(new), root=self.root,
                                                      destination=self.imports, verify=updates.signature)

        self.assertIn("Queued", result)
        expected = list(fixtures.SPARKLE_ORDER) + [fixtures.HELPER, Path(".")]
        self.assertEqual([path for path, _ in calls], expected)
        self.assertEqual({identity for _, identity in calls}, {"A" * 40})
        imported = self.base / "check"
        subprocess.run(["/usr/bin/ditto", "-x", "-k", output / updates.ARCHIVE, imported], check=True)
        subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict", imported / updates.APP], check=True)


class RemoteInputTests(unittest.TestCase):
    def test_newest_release_ignores_other_entries(self):
        names = ["LCPDesktop-20261130T010000Z", "notes.txt", "LCPDesktop-20261201T000000Z",
                 "LCPDesktop-20261130T010000Z-from-ms1"]
        self.assertEqual(remote.newest_release(names), "LCPDesktop-20261201T000000Z")
        with self.assertRaisesRegex(ValueError, "package-release.sh --dmg"):
            remote.newest_release(["notes.txt"])

    def test_host_and_path_are_validated(self):
        for host in ("-oProxyCommand=touch /tmp/x", "", "ms1 ls", "ms1;ls"):
            with self.assertRaisesRegex(ValueError, "SSH host"):
                remote.SSHRemote(host)
        for path in ("relative/release", "/releases/../secret", ""):
            with self.assertRaisesRegex(ValueError, "absolute"):
                remote.remote_path(path)
        self.assertEqual(remote.remote_path("/a b/release/"), "/a b/release")

    def test_ssh_command_quotes_remote_arguments(self):
        command = remote.SSHRemote("ms1").command("/bin/cat", "--", "/a b/it's")
        self.assertEqual(command[:-1], ["/usr/bin/ssh", "-o", "BatchMode=yes", "-T", "ms1"])
        self.assertEqual(command[-1], "/bin/cat -- '/a b/it'\"'\"'s'")


if __name__ == "__main__":
    unittest.main()
