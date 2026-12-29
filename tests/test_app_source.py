import base64
import hashlib
import json
import os
import plistlib
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from zipfile import ZipFile

from tools import update_app_source as feed


class AppSourceTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name)

    def fixture(self, version="0.10.12", *, bundle=feed.BUNDLE, long_name=False, legacy=False):
        name = f"Eroko-{version}" + ("-114-ios-arm64-unsigned" if long_name else "") + ".ipa"
        ipa = self.folder / name
        check = "SHA256.txt" if legacy else ipa.with_suffix(".sha256").name
        with ZipFile(ipa, "w") as archive:
            archive.writestr("Payload/Eroko.app/Info.plist", plistlib.dumps({
                "CFBundleIdentifier": bundle, "CFBundleShortVersionString": version,
                "CFBundleVersion": "114", "MinimumOSVersion": "17.0",
                "NSFaceIDUsageDescription": "Unlock",
            }, fmt=plistlib.FMT_BINARY))
        digest = hashlib.sha256(ipa.read_bytes()).hexdigest()
        (self.folder / check).write_text(f"{digest}  {name}\n")
        assets = [{
            "name": n, "state": "uploaded", "size": (self.folder / n).stat().st_size,
            "browser_download_url": f"{feed.PROJECT}/releases/download/v{version}/{n}",
        } for n in [name, check]]
        assets[0]["digest"] = "sha256:" + digest
        return {"tag_name": "v" + version, "draft": False, "prerelease": False, "assets": assets,
                "published_at": "2026-12-29T05:31:04Z", "body": "## 中文\n- 改进\n## English\n- Fix"}

    def test_source_and_version_history(self):
        old = feed.build_source(self.fixture("0.10.9", legacy=True), self.folder)
        release = self.fixture(long_name=True)
        src = feed.build_source(release, self.folder, old)
        self.assertTrue(src["nsfw"])
        app, = src["apps"]
        self.assertEqual(app["iconURL"], src["iconURL"])
        self.assertEqual(app["bundleIdentifier"], "app.eroko.reader")
        self.assertEqual(app["appPermissions"]["privacy"], {"NSFaceIDUsageDescription": "Unlock"})
        self.assertEqual([v["version"] for v in app["versions"]], ["0.10.12", "0.10.9"])
        latest = app["versions"][0]
        self.assertEqual(latest["minOSVersion"], "17.0")
        self.assertEqual(latest["date"], app["versionDate"])
        self.assertEqual(latest["localizedDescription"], app["versionDescription"])
        self.assertEqual(latest["sha256"], release["assets"][0]["digest"][7:])
        for key in ("version", "size", "downloadURL"):
            self.assertEqual(app[key], latest[key])
        self.assertEqual(src, feed.build_source(release, self.folder, src))
        with self.assertRaisesRegex(ValueError, "roll back"):
            feed.build_source(self.fixture("0.10.9"), self.folder, src)

    def test_skip_invalid_releases(self):
        for key in ("draft", "prerelease"):
            with self.subTest(key=key), self.assertRaises(ValueError):
                feed.build_source(dict(self.fixture(), **{key: True}), self.folder)
        release = self.fixture()
        release["assets"][1]["state"] = "new"
        with self.assertRaisesRegex(ValueError, "checksum"):
            feed.build_source(release, self.folder)
        with self.assertRaisesRegex(ValueError, "Bundle identifier"):
            feed.build_source(self.fixture(bundle="app.example.other"), self.folder)

    def test_checksum_filename_and_legacy_priority(self):
        release = self.fixture()
        ipa, check = release["assets"]
        self.assertEqual(feed.release_assets(release)[1], "Eroko-0.10.12.sha256")
        old_name = ipa["name"] + ".sha256"
        old = dict(check, name=old_name, browser_download_url=ipa["browser_download_url"] + ".sha256")
        release["assets"].insert(0, old)
        self.assertEqual(feed.release_assets(release)[1], check["name"])
        (self.folder / check["name"]).rename(self.folder / old_name)
        release["assets"].remove(check)
        self.assertEqual(feed.release_assets(release)[1], old_name)
        feed.build_source(release, self.folder)

    def test_reject_mismatched_assets(self):
        for key, value in [("size", 0), ("digest", "sha256:bad"), ("browser_download_url", "https://example.org/a.ipa")]:
            release = self.fixture()
            release["assets"][0][key] = value
            with self.subTest(key=key), self.assertRaises(ValueError):
                feed.build_source(release, self.folder)
        release = self.fixture()
        (self.folder / release["assets"][1]["name"]).write_text("0" * 64 + "  Eroko-0.10.12.ipa\n")
        with self.assertRaisesRegex(ValueError, "checksum"):
            feed.build_source(release, self.folder)

    def test_publish_targets_only_source_with_expected_sha(self):
        old = feed.build_source(self.fixture("0.10.11"), self.folder)
        current = {"content": base64.b64encode(json.dumps(old).encode()).decode(), "sha": "old"}
        release = self.fixture()
        with patch.object(feed, "gh_api", side_effect=[release, current, {"commit": {"html_url": "ok"}}]) as api, \
             patch.object(feed.subprocess, "run") as download, patch.object(feed.tempfile, "TemporaryDirectory") as tmp:
            tmp.return_value.__enter__.return_value = self.folder
            feed.sync(publish=True)
        self.assertEqual(download.call_args.args[0][-2:], ["--pattern", "Eroko-0.10.12.sha256"])
        endpoint, payload = api.call_args.args
        self.assertEqual(endpoint, "repos/RickyUKI/Eroko/contents/source.json")
        self.assertEqual((payload["branch"], payload["sha"]), ("app-source", "old"))
        updated = json.loads(base64.b64decode(payload["content"]))
        self.assertEqual(updated["apps"][0]["version"], "0.10.12")
        with patch.dict(os.environ, GITHUB_EVENT_NAME="schedule"), \
             patch.object(feed, "gh_api", side_effect=[release, payload]) as api, \
             patch.object(feed.subprocess, "run") as download:
            feed.sync(publish=True)
            download.assert_not_called()
            self.assertEqual(api.call_count, 2)
