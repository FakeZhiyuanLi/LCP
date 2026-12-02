"""Exercise Sparkle appcast publishing against a dry-run folder with throwaway keys."""

import base64
import datetime
import hashlib
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from unittest import mock
import xml.etree.ElementTree as ET

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
sys.path.insert(0, str(Path(__file__).resolve().parent))
import lcp_ed25519 as ed25519
import local_updates as updates
import publish_update as publisher
import update_fixtures as fixtures

FEED = "https://lcp.betanine.dev/updates/appcast.xml"
BASE = "https://lcp.betanine.dev/updates/"
SPARKLE_NS = "http://www.andymatuschak.org/xml-namespaces/sparkle"
DEVELOPMENT = "Apple Development: Fictional Tester (TEAM000000)"
NOW = datetime.datetime(2026, 12, 1, 12, 0, tzinfo=datetime.timezone.utc)


class Ed25519Tests(unittest.TestCase):
    """RFC 8032 section 7.1 test vectors 1 and 2."""

    VECTORS = (
        ("9d61b19deffd5a60ba844af492ec2cc44449c5697b326919703bac031cae7f60",
         "d75a980182b10ab7d54bfed3c964073a0ee172f3daa62325af021a68f707511a", "",
         "e5564300c360ac729086e2cc806e828a84877f1eb8e5d974d873e065224901555"
         "fb8821590a33bacc61e39701cf9b46bd25bf5f0595bbe24655141438e7a100b"),
        ("4ccd089b28ff96da9db6c346ec114e0f5b8a319f35aba624da8cf6ed4fb8a6fb",
         "3d4017c3e843895a92b70aa74d1b7ebc9c982ccf2ec4968cc0cd55f12af4660c", "72",
         "92a009a9f0d4cab8720e820b5f642540a2b27b5416503f8fb3762223ebdb69da"
         "085ac1e43e15996e458f3613d0f11d8c387b2eaeb4302aeeb00d291612bb0c00"),
    )

    def test_rfc8032_vectors(self):
        for seed, public, message, signature in self.VECTORS:
            seed, public, message, signature = map(bytes.fromhex, (seed, public, message, signature))
            self.assertEqual(ed25519.public_key(seed), public)
            self.assertEqual(ed25519.sign(seed, message), signature)
            self.assertTrue(ed25519.verify(public, message, signature))
            self.assertFalse(ed25519.verify(public, message + b"x", signature))
            self.assertFalse(ed25519.verify(public, message, signature[:-1] + bytes([signature[-1] ^ 1])))

    def test_malformed_inputs_do_not_verify(self):
        public = bytes.fromhex(self.VECTORS[0][1])
        self.assertFalse(ed25519.verify(public, b"", b"\0" * 63))
        self.assertFalse(ed25519.verify(b"\0" * 31, b"", b"\0" * 64))


class RecordingStore(publisher.LocalStore):
    """A dry-run store that records each operation and can fail one upload."""

    def __init__(self, folder, fail_on=None):
        super().__init__(folder)
        self.ops = []
        self.fail_on = fail_on

    def put(self, name, source):
        self.ops.append(("put", name))
        if name == self.fail_on:
            raise OSError(f"synthetic upload failure for {name}")
        super().put(name, source)

    def delete(self, name):
        self.ops.append(("delete", name))
        super().delete(name)


@unittest.skipUnless(sys.platform == "darwin", "Uses macOS code signing and ditto")
class PublishTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.seed = os.urandom(32)
        self.public = base64.b64encode(ed25519.public_key(self.seed)).decode()
        self.served = self.base / "served"
        self.served.mkdir()
        self.store = RecordingStore(self.served)
        self.fetch = publisher.LocalFetcher(self.served, BASE)
        self.authority = mock.patch.object(publisher, "signing_authority", return_value=DEVELOPMENT)
        self.authority.start()
        self.addCleanup(mock.patch.stopall)

    def signer(self, path):
        return base64.b64encode(ed25519.sign(self.seed, Path(path).read_bytes())).decode()

    def make_release(self, build, version=None, public=None):
        stage = self.base / f"stage-{build}-{len(list(self.base.iterdir()))}"
        app = fixtures.make_app(stage, build, version, extra_info={
            "SUFeedURL": FEED, "SUPublicEDKey": public or self.public})
        updates.sign_app(app, "-")
        folder = self.base / f"LCPDesktop-{build}-{stage.name}"
        folder.mkdir()
        archive = folder / updates.ARCHIVE
        subprocess.run(["/usr/bin/ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", app, archive], check=True)
        manifest = {"schema_version": 1, "distribution": "personal local distribution", "architecture": "arm64",
                    "build": str(build), "version": version or f"1.{build}", "minimum_macos": "14.0",
                    "artifacts": {updates.ARCHIVE: updates.sha(archive)}}
        updates.write_json(folder / "ReleaseManifest.json", manifest)
        names = ("ReleaseManifest.json", updates.ARCHIVE)
        (folder / "SHA256SUMS").write_text("".join(f"{updates.sha(folder / n)}  {n}\n" for n in sorted(names)))
        return folder

    def load(self, folder):
        work = self.base / f"work-{len(list(self.base.iterdir()))}"
        work.mkdir()
        return publisher.load_release(folder, work)

    def publish(self, build, channel="testing", notes="Fictional fixes.", **options):
        release = self.load(self.make_release(build, **options))
        return publisher.publish(release, self.store, self.signer, self.fetch, channel=channel,
                                 notes=notes, now=NOW)

    def appcast(self):
        return publisher.Appcast.parse((self.served / "appcast.xml").read_bytes())

    def test_first_testing_publish_uploads_archive_then_appcast_and_verifies(self):
        report = self.publish(99, version="0.4.68")

        self.assertEqual(self.store.ops, [("put", "LCPDesktop-0.4.68-99-arm64.zip"), ("put", "appcast.xml")])
        archive = self.served / "LCPDesktop-0.4.68-99-arm64.zip"
        tree = ET.fromstring((self.served / "appcast.xml").read_bytes())
        items = tree.findall("./channel/item")
        self.assertEqual(len(items), 1)
        item = items[0]
        self.assertEqual(item.findtext(f"{{{SPARKLE_NS}}}version"), "99")
        self.assertEqual(item.findtext(f"{{{SPARKLE_NS}}}shortVersionString"), "0.4.68")
        self.assertEqual(item.findtext(f"{{{SPARKLE_NS}}}minimumSystemVersion"), "14.0")
        self.assertEqual(item.findtext(f"{{{SPARKLE_NS}}}channel"), "testing")
        self.assertEqual(item.findtext("pubDate"), "Tue, 01 Dec 2026 12:00:00 +0000")
        description = item.find("description")
        self.assertEqual(description.text, "Fictional fixes.")
        self.assertEqual(description.get(f"{{{SPARKLE_NS}}}format"), "plain-text")
        enclosure = item.find("enclosure")
        self.assertEqual(enclosure.get("url"), BASE + archive.name)
        self.assertEqual(int(enclosure.get("length")), archive.stat().st_size)
        signature = base64.b64decode(enclosure.get(f"{{{SPARKLE_NS}}}edSignature"))
        self.assertTrue(ed25519.verify(base64.b64decode(self.public), archive.read_bytes(), signature))
        self.assertTrue(any("verified" in line.lower() for line in report), report)

    def test_stable_items_have_no_channel(self):
        self.publish(5, channel="stable")
        (item,) = self.appcast().items
        self.assertIsNone(item.channel)
        self.assertNotIn(b"sparkle:channel", (self.served / "appcast.xml").read_bytes())

    def test_update_keeps_existing_items_newest_first(self):
        self.publish(5)
        self.publish(6)
        self.assertEqual([(i.build, i.channel) for i in self.appcast().items], [(6, "testing"), (5, "testing")])

    def test_promotion_reuses_the_archive_and_signature(self):
        self.publish(5)
        (testing,) = self.appcast().items
        self.store.ops.clear()

        report = publisher.promote(5, self.store, self.fetch, self.public, notes=None, now=NOW)

        self.assertEqual(self.store.ops, [("put", "appcast.xml")], "promotion uploads no archive")
        stable = [i for i in self.appcast().items if i.channel is None]
        self.assertEqual(len(stable), 1)
        self.assertEqual((stable[0].url, stable[0].length, stable[0].signature, stable[0].notes),
                         (testing.url, testing.length, testing.signature, testing.notes))
        self.assertEqual(len(self.appcast().items), 2)
        self.assertTrue(any("verified" in line.lower() for line in report), report)
        with self.assertRaisesRegex(ValueError, "already"):
            publisher.promote(5, self.store, self.fetch, self.public, notes=None, now=NOW)

    def test_pruning_keeps_stable_builds_and_the_newest_five_testing_builds(self):
        (self.served / "notes.txt").write_text("not ours")
        self.publish(2)
        self.publish(3)
        publisher.promote(3, self.store, self.fetch, self.public, notes="Stable fixes.", now=NOW)
        for build in range(4, 9):
            self.publish(build)

        items = self.appcast().items
        self.assertEqual([i.build for i in items if i.channel == "testing"], [8, 7, 6, 5, 4])
        self.assertEqual([i.build for i in items if i.channel is None], [3])
        names = sorted(p.name for p in self.served.iterdir())
        self.assertEqual(names, ["LCPDesktop-1.3-3-arm64.zip", "LCPDesktop-1.4-4-arm64.zip",
                                 "LCPDesktop-1.5-5-arm64.zip", "LCPDesktop-1.6-6-arm64.zip",
                                 "LCPDesktop-1.7-7-arm64.zip", "LCPDesktop-1.8-8-arm64.zip",
                                 "appcast.xml", "notes.txt"])
        self.assertIn(("delete", "LCPDesktop-1.2-2-arm64.zip"), self.store.ops)
        self.assertLess(self.store.ops.index(("put", "appcast.xml")),
                        self.store.ops.index(("delete", "LCPDesktop-1.2-2-arm64.zip")),
                        "archives are removed only after the appcast stops referencing them")

    def test_ad_hoc_builds_are_refused(self):
        self.authority.stop()
        with self.assertRaisesRegex(ValueError, "Apple Development"):
            self.load(self.make_release(5))

    def test_older_and_duplicate_builds_are_refused(self):
        self.publish(5)
        self.store.ops.clear()
        with self.assertRaisesRegex(ValueError, "not newer"):
            self.publish(4)
        with self.assertRaisesRegex(ValueError, "already published"):
            self.publish(5)
        with self.assertRaisesRegex(ValueError, "promote"):
            self.publish(5, channel="stable")
        self.assertEqual(self.store.ops, [], "a refused publish uploads nothing")
        with self.assertRaisesRegex(ValueError, "not published"):
            publisher.promote(6, self.store, self.fetch, self.public, notes=None, now=NOW)
        self.publish(7, channel="stable")
        with self.assertRaisesRegex(ValueError, "not newer"):
            publisher.promote(5, self.store, self.fetch, self.public, notes=None, now=NOW)

    def test_checksum_failures_are_refused(self):
        folder = self.make_release(5)
        archive = folder / updates.ARCHIVE
        archive.write_bytes(archive.read_bytes() + b"\0")
        with self.assertRaisesRegex(ValueError, "SHA256SUMS"):
            self.load(folder)

    def test_signing_key_must_match_the_apps_public_key(self):
        other = base64.b64encode(ed25519.public_key(os.urandom(32))).decode()
        with self.assertRaisesRegex(ValueError, "SUPublicEDKey"):
            self.publish(5, public=other)
        self.assertEqual(self.store.ops, [])

    def test_failed_appcast_upload_leaves_the_previous_appcast(self):
        self.publish(5)
        before = (self.served / "appcast.xml").read_bytes()
        self.store.fail_on = "appcast.xml"
        self.store.ops.clear()
        with self.assertRaisesRegex(OSError, "synthetic"):
            self.publish(6)
        self.assertEqual(self.store.ops, [("put", "LCPDesktop-1.6-6-arm64.zip"), ("put", "appcast.xml")])
        self.assertEqual((self.served / "appcast.xml").read_bytes(), before)
        self.assertTrue((self.served / "LCPDesktop-1.5-5-arm64.zip").exists())

    def test_failed_archive_upload_never_touches_the_appcast(self):
        self.publish(5)
        before = (self.served / "appcast.xml").read_bytes()
        self.store.fail_on = "LCPDesktop-1.6-6-arm64.zip"
        with self.assertRaisesRegex(OSError, "synthetic"):
            self.publish(6)
        self.assertEqual((self.served / "appcast.xml").read_bytes(), before)
        self.assertNotIn(("put", "appcast.xml"), self.store.ops[-1:])

    def test_interrupted_local_write_leaves_no_partial_file(self):
        self.publish(5)
        before = (self.served / "appcast.xml").read_bytes()
        with mock.patch.object(publisher.shutil, "copyfileobj", side_effect=OSError("disk full")):
            with self.assertRaisesRegex(OSError, "disk full"):
                publisher.LocalStore(self.served).put("appcast.xml", self.served / "LCPDesktop-1.5-5-arm64.zip")
        self.assertEqual((self.served / "appcast.xml").read_bytes(), before)
        self.assertEqual([p.name for p in self.served.iterdir() if p.name.startswith(".")], [])

    def test_verification_rejects_a_tampered_archive_or_missing_item(self):
        self.publish(5)
        archive = self.served / "LCPDesktop-1.5-5-arm64.zip"
        good = archive.read_bytes()
        archive.write_bytes(good[:-1] + bytes([good[-1] ^ 1]))
        with self.assertRaisesRegex(ValueError, "SHA-256|signature"):
            publisher.verify_published(self.fetch, FEED, 5, "testing", self.public,
                                       expected_sha256=hashlib.sha256(good).hexdigest())
        with self.assertRaisesRegex(ValueError, "signature"):
            publisher.verify_published(self.fetch, FEED, 5, "testing", self.public)
        archive.write_bytes(good)
        publisher.verify_published(self.fetch, FEED, 5, "testing", self.public,
                                   expected_sha256=hashlib.sha256(good).hexdigest())
        with self.assertRaisesRegex(ValueError, "no stable item"):
            publisher.verify_published(self.fetch, FEED, 5, "stable", self.public)

    def test_release_notes_must_be_short_plain_text(self):
        with self.assertRaisesRegex(ValueError, "notes"):
            self.publish(5, notes="")
        with self.assertRaisesRegex(ValueError, "notes"):
            self.publish(5, notes="x" * (publisher.MAX_NOTES + 1))


class StoreTests(unittest.TestCase):
    def test_ssh_store_quotes_arguments_and_validates_names(self):
        store = publisher.SSHStore("updates-host", "/srv/lcp updates")
        command = store.command("put", "appcast.xml")
        self.assertEqual(command[:5], ["/usr/bin/ssh", "-o", "BatchMode=yes", "-T", "updates-host"])
        self.assertIn("'/srv/lcp updates'", command[-1])
        self.assertTrue(command[-1].startswith("sh -c "))
        for name in ("../appcast.xml", ".hidden", "LCPDesktop-1-2-arm64.zip/x", "other.zip"):
            with self.assertRaisesRegex(ValueError, "name"):
                store.command("put", name)
        for host in ("-oProxyCommand=x", "a b", ""):
            with self.assertRaisesRegex(ValueError, "SSH host"):
                publisher.SSHStore(host, "/srv/updates")
        with self.assertRaisesRegex(ValueError, "absolute"):
            publisher.SSHStore("updates-host", "relative/updates")

    def test_command_line_needs_a_destination_unless_dry_run(self):
        with mock.patch.dict(os.environ, {}, clear=True):
            with self.assertRaises(SystemExit):
                publisher.parse_args(["publish", "/tmp/release", "--notes", "x"])
            options = publisher.parse_args(["publish", "/tmp/release", "--notes", "x", "--dry-run", "/tmp/out"])
            self.assertEqual(options.channel, "testing")
            self.assertEqual(publisher.parse_args(["publish", "/tmp/release", "--notes", "x", "--stable",
                                                   "--dry-run", "/tmp/out"]).channel, "stable")
        with mock.patch.dict(os.environ, {"LCP_UPDATES_HOST": "updates-host", "LCP_UPDATES_DIR": "/srv/updates"}):
            options = publisher.parse_args(["promote", "99"])
            self.assertEqual((options.host, options.remote_dir), ("updates-host", "/srv/updates"))


@unittest.skipUnless(publisher.find_sign_update(), "Sparkle's sign_update is not available; resolve the package first")
class SparkleToolCompatibilityTests(unittest.TestCase):
    def test_sign_update_with_a_throwaway_key_matches_the_verifier(self):
        with tempfile.TemporaryDirectory() as scratch:
            seed = os.urandom(32)
            key = Path(scratch) / "throwaway-ed25519"
            key.write_text(base64.b64encode(seed).decode())
            payload = Path(scratch) / "archive.zip"
            payload.write_bytes(os.urandom(4096))
            signature = publisher.SparkleSigner(publisher.find_sign_update(), key_file=key)(payload)
            self.assertTrue(ed25519.verify(ed25519.public_key(seed), payload.read_bytes(),
                                           base64.b64decode(signature)))


if __name__ == "__main__":
    unittest.main()
