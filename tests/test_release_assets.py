import copy
import hashlib
import io
import json
import plistlib
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from zipfile import ZipFile

from tools import release_assets as assets


class ReleaseChecks(unittest.TestCase):
    def setUp(self):
        self.github = assets.GitHub()
        self.api = self.enterContext(patch.object(assets, "_api"))
        self.open = self.enterContext(patch.object(assets, "urlopen"))
        self.commit = "a" * 40
        self.release = self.fixture()

    def fixture(self, version="0.12.0", *, draft=False, check="Eroko-0.12.0.sha256", build="120"):
        name = "Eroko-0.12.0.ipa"
        contents = io.BytesIO()
        with ZipFile(contents, "w") as archive:
            archive.writestr("Payload/Eroko.app/Info.plist", plistlib.dumps({
                "CFBundleIdentifier": assets.feed.BUNDLE, "CFBundleShortVersionString": version,
                "CFBundleVersion": build, "MinimumOSVersion": "17.0",
            }))
        self.digest = hashlib.sha256(contents.getvalue()).hexdigest()
        self.files = {name: contents.getvalue(), check: f"{self.digest}  {name}\n".encode()}
        return {
            "tag_name": "v0.12.0", "id": 9, "draft": draft, "prerelease": False,
            "published_at": None if draft else "2026-12-30T00:00:00Z", "target_commitish": self.commit,
            "assets": [{"name": n, "id": index, "size": len(data), "state": "uploaded",
                        "browser_download_url": f"{assets.feed.PROJECT}/releases/download/v0.12.0/{n}"}
                       for index, (n, data) in enumerate(self.files.items(), 1)],
        }

    def test_bundled_plugins_match_main_and_latest_compatible_release(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        directory = root / "assets/sources"
        directory.mkdir(parents=True)
        (root / "pubspec.yaml").write_text("plugin_host_version: 0.17.3\n")
        (root / "assets/public-contract.json").write_text(json.dumps({
            "sourceProtocol": {"apiVersion": 2}, "officialRepositories": {"channels": ["sources"]}
        }))
        row = dict(key="demo", version="0.0.10", minAppVersion="0.17.3", file="demo.js")
        script = b"fixture"
        (directory / "demo.js").write_bytes(script)
        (directory / "index.json").write_text(json.dumps(dict(apiVersion=2, sources=[row])))
        ipa = root / "test.ipa"
        with ZipFile(ipa, "w") as archive:
            for file in directory.iterdir():
                archive.write(file, "Payload/Eroko.app/ParkSources/" + file.name)
        offer = dict(row, apiVersion=2, sha256=hashlib.sha256(script).hexdigest())
        for updates in [{}, {"version": "0.0.9"}, {"version": "0.0.11", "minAppVersion": "0.17.4"}]:
            self.api.return_value = dict(apiVersion=2, sources=[offer | updates])
            self.github.verify_bundled_sources(root, ipa)
        for updates in [{"key": "missing"}, {"version": "0.0.11"}, {"sha256": "0" * 64}]:
            self.api.return_value = dict(apiVersion=2, sources=[offer | updates])
            with self.assertRaises(RuntimeError):
                self.github.verify_bundled_sources(root, ipa)
        self.api.return_value = dict(apiVersion=2, sources=[offer])
        (directory / "demo.js").write_bytes(b"changed")
        with self.assertRaisesRegex(RuntimeError, "发布源码"):
            self.github.verify_bundled_sources(root, ipa)

    def test_versions_by_publication_date_across_pages(self):
        older = dict(self.release, tag_name="v0.11.3", id=8, published_at="2026-11-30T00:00:00Z")
        hotfix = dict(self.release, tag_name="v0.11.4", id=10, published_at="2026-12-31T00:00:00Z")
        self.api.return_value = [
            [dict(older, draft=True), dict(older, prerelease=True), older],
            [dict(older, assets=[]), dict(older, tag_name="sources"), hotfix, self.release],
        ]
        self.assertEqual(self.github.versions(), ["0.11.4", "0.12.0", "0.11.3"])
        self.api.assert_called_once_with("releases?per_page=100", "--paginate", "--slurp")

    def test_invalid_input_or_failed_api_never_returns_a_partial_list(self):
        for value in ("../main", "1.0.0-rc1", "1", 10):
            with self.assertRaises(RuntimeError):
                self.github.verify(value)
        self.api.assert_not_called()
        self.api.side_effect = subprocess.CalledProcessError(1, "gh")
        with self.assertRaises(RuntimeError):
            self.github.versions()

    def response(self, url, **_):
        body = io.BytesIO(self.files[url.rsplit("/", 1)[-1]])
        body.geturl = lambda: url
        return body

    def test_verify_downloads_legacy_and_current_pairs_and_removes_copies(self):
        self.open.side_effect = self.response
        for name in ("Eroko-0.12.0.sha256", "Eroko-0.12.0.ipa.sha256", "SHA256.txt"):
            self.api.return_value = self.fixture(check=name)
            with patch.object(assets.feed, "inspect_ipa", wraps=assets.feed.inspect_ipa) as inspect:
                self.assertEqual(self.github.verify("0.12.0"), (self.digest, "120"))
                self.assertFalse(inspect.call_args.args[0].parent.exists())
        self.assertEqual(self.open.call_count, 6)

    def test_public_download_bounds_short_reads_and_rejects_size_mismatch(self):
        class Stream(io.BytesIO):
            def geturl(self):
                return "https://example.org/demo.ipa"

            def read(stream, limit=-1):
                self.assertGreater(limit, 0)
                self.assertLessEqual(limit, 1024 * 1024)
                return super(Stream, stream).read(min(limit, 32 * 1024))

        size = 2 * 1024 * 1024 + 13
        asset = {"browser_download_url": "https://example.org/demo.ipa", "size": size}
        with tempfile.TemporaryDirectory() as directory:
            for delta in (-1, 0, 1):
                path = Path(directory) / f"demo-{delta}.ipa"
                self.open.return_value = Stream(b"x" * (size + delta))
                if delta:
                    with self.assertRaisesRegex(RuntimeError, "大小"):
                        assets._download(asset, path, False)
                else:
                    assets._download(asset, path, False)
                    self.assertEqual(path.stat().st_size, size)

    def test_verify_hashes_ipa_and_sidecar_without_reading_whole_files(self):
        self.open.side_effect = self.response
        self.api.return_value = self.release
        for asset in self.release["assets"]:
            asset["digest"] = "sha256:" + hashlib.sha256(self.files[asset["name"]]).hexdigest()
        with patch.object(Path, "read_bytes", side_effect=AssertionError("unexpected whole-file read")):
            self.assertEqual(self.github.verify("0.12.0"), (self.digest, "120"))
            self.release["assets"][1]["digest"] = "sha256:" + "0" * 64
            with self.assertRaisesRegex(RuntimeError, "摘要"):
                self.github.verify("0.12.0")

    def test_reject_bad_checksum_wrong_app_version_and_unpublished(self):
        self.open.side_effect = self.response
        self.api.return_value = self.release
        self.files["Eroko-0.12.0.sha256"] = b"0" * 64 + b"  Eroko-0.12.0.ipa\n"
        with self.assertRaisesRegex(RuntimeError, "SHA-256"):
            self.github.verify("0.12.0")
        self.api.return_value = self.fixture("0.11.3")
        with self.assertRaises(RuntimeError):
            self.github.verify("0.12.0")
        self.open.reset_mock()
        for change in ({"draft": True}, {"prerelease": True}, {"published_at": None}, {"assets": []}):
            self.api.return_value = dict(self.release, **change)
            with self.assertRaises(RuntimeError):
                self.github.verify("0.12.0")
        self.open.assert_not_called()

    def test_no_python_https_handler_uses_verified_public_download(self):
        self.api.return_value = self.release
        self.open.side_effect = assets.URLError("unknown url type: https")
        def download(args, *, stdout, **options):
            self.assertEqual(args[:2], ["/usr/bin/curl", "-q"])
            for flag in ("--proto", "--proto-redir"):
                self.assertEqual(args[args.index(flag) + 1], "=https")
            self.assertTrue(options["check"])
            stdout.write(self.files[args[-1].rsplit("/", 1)[1]])
        with patch.object(assets, "http") as http, patch.object(assets.subprocess, "run", side_effect=download) as run:
            with self.assertRaises(RuntimeError):
                self.github.verify("0.12.0")
            run.assert_not_called()
            del http.client.HTTPSConnection
            self.assertEqual(self.github.verify("0.12.0"), (self.digest, "120"))
            self.assertEqual(run.call_count, 2)
            self.files["Eroko-0.12.0.ipa"] = b"broken"
            with self.assertRaises(RuntimeError):
                self.github.verify("0.12.0")

    def test_annotated_tag(self):
        self.api.side_effect = [{"object": {"type": "tag", "sha": "b" * 40}},
                                {"object": {"type": "commit", "sha": self.commit}}]
        self.assertEqual(self.github.tag_commit("0.12.0"), self.commit)

    def draft_api(self, endpoint, *options, output=None):
        if endpoint.startswith("releases?"):
            return [[self.draft]]
        if endpoint == "git/ref/tags/v0.12.0":
            return {"object": {"type": "commit", "sha": self.commit}}
        if output is not None:
            index = int(endpoint.rsplit("/", 1)[-1]) - 1
            output.write(list(self.files.values())[index])
            return
        self.assertEqual(endpoint, "releases/9")
        if "PATCH" in options:
            self.writes.append(options)
            return self.release
        return self.rechecked

    def test_only_publish_verified_unchanged_draft(self):
        self.api.side_effect = self.draft_api
        self.writes = []
        self.draft = self.fixture(draft=True)
        self.rechecked = copy.deepcopy(self.draft)
        with self.assertRaises(RuntimeError):
            self.github.publish("0.12.0", expected_commit="b" * 40)
        with self.assertRaises(RuntimeError):
            self.github.publish("0.12.0", expected=("0" * 64, "120"))
        self.rechecked["assets"][1]["id"] = 77
        with self.assertRaises(RuntimeError):
            self.github.publish("0.12.0")
        self.assertFalse(self.writes)
        self.rechecked = self.draft
        self.github.publish("0.12.0", expected=(self.digest, "120"), expected_commit=self.commit)
        self.assertEqual(self.writes, [("--method", "PATCH", "-F", "draft=false", "-f", "make_latest=true")])

    def test_reject_rollback_or_missing_draft(self):
        for page in ([], [self.release], [self.fixture(draft=True), dict(self.release, tag_name="v1.0.0")]):
            self.api.reset_mock()
            self.api.return_value = [page]
            with self.assertRaises(RuntimeError):
                self.github.publish("0.12.0")
            self.assertEqual(self.api.call_count, 1)
