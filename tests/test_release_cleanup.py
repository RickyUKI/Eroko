"""Exercise the real cleanup and publishing flow in an isolated fake workspace."""
import json
import os
import plistlib
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch
from zipfile import ZipFile

from tools import release_app as app, release_cleanup as c, release_caches as caches


def put(file, value=b"data"):
    file.parent.mkdir(exist_ok=True, parents=True)
    file.write_bytes(value)
    return file


def pair(ipa):
    put(ipa.with_suffix(".sha256"), (c.sha(ipa) + "  " + ipa.name + "\n").encode())
    return ipa


def props(v):
    return plistlib.dumps(dict(CFBundleIdentifier=c.feed.BUNDLE, CFBundleVersion=v.build,
                               CFBundleShortVersionString=v.name, MinimumOSVersion="17.0"))


def make_app(folder, v):
    put(folder / "Info.plist", props(v))
    for name in ["Eroko", "ParkSources/index.json", "ParkSources/park_polyfills.js"]:
        put(folder / name)
    return folder


def project(folder, platforms):
    for name in ["Sources/ParkCore/park_ffi.swift", "Generated/ParkSources/index.json",
                 "Generated/ParkSources/park_polyfills.js"]:
        put(folder / name)
    for platform in platforms:
        for suffix in ["libpark_ffi.a", "Headers/module.modulemap", "Headers/park_ffiFFI.h"]:
            put(folder / "Generated/park_ffiFFI.xcframework" / platform / suffix)


class ReleaseFlow(unittest.TestCase):
    def setUp(self):
        tmp = self.enterContext(tempfile.TemporaryDirectory())
        self.root = Path(tmp).resolve() / "outputs/Eroko-GitHub"
        self.versions = [c.Version("0.12.1", "121"), c.Version("0.12.0", "120"),
                         c.Version("0.11.3", "119"), c.Version("0.11.2", "118")]
        self.cur, self.prev, self.base, self.old = self.versions
        self.order = [v.name for v in self.versions]
        self.folder = self.cur.folder(self.root)
        self.packages = {}
        self.digests = {}
        self.driver = self.folder / "upgrade/check.sh"
        for v in reversed(self.versions):
            base = v.folder(self.root)
            put(base / "upgrade/check.sh", b'test -s "$EROKO_NEW_APP/Eroko"\n')
            make_app(base / "upgrade/Eroko.app", v)
            project(base / "sim-project", ["ios-arm64-simulator"])
            ipa = base / "dist" / f"Eroko-{v.name}.ipa"
            ipa.parent.mkdir()
            with ZipFile(ipa, "w") as z:
                z.writestr("Payload/Eroko.app/Info.plist", props(v))
                z.writestr("Payload/Eroko.app/Eroko", b"program")
            self.packages[v.name] = pair(ipa)
            self.digests[v.name] = (c.sha(ipa), v.build)
        self.stage = make_app(self.folder / "final/Payload/Eroko.app", self.cur)
        self.test_ipa = put(self.folder / "test-ipas/Eroko-0.12.1-Stage.ipa")
        with ZipFile(self.test_ipa, "w") as z:
            z.writestr("Payload/Eroko.app/Info.plist", props(self.cur))
            z.writestr("Payload/Eroko.app/Eroko", b"test program")
        pair(self.test_ipa)
        project(self.root / "clients/apple", ["ios-arm64", "ios-arm64-simulator", "macos-arm64"])
        for name in ["Cargo.lock", "tools/package_apple.sh", "tools/build_apple_core.py",
                     "clients/apple/Eroko.xcodeproj/project.pbxproj"]:
            put(self.root / name)
        put(self.root / "pubspec.yaml", b"version: 0.12.1+121\n")
        self.remote = Mock()
        self.remote.versions.return_value = self.order
        self.remote.tag_commit.return_value = "a" * 40
        self.remote.verify.side_effect = self.digests.__getitem__
        self.enterContext(patch.object(c, "tagged", side_effect=lambda r, n: self.versions[self.order.index(n)]))
        self.enterContext(patch.object(c, "run", side_effect=lambda r, *cmd: {
            "rev-parse": "a" * 40, "branch": "main"}.get(cmd[1], "")))
        self.busy = self.enterContext(patch.object(c, "busy_paths", return_value=set()))
        self.enterContext(patch.dict(os.environ, {}, clear=True))
        # A genuine local pass record; no network, account, simulator, or GitHub writes.
        c.record_upgrade(self.root, self.cur, self.prev)
        c.record_upgrade(self.root, self.prev, self.base)
        c.record_upgrade(self.root, self.old, self.old)

    def execute(self, mode="finish"):
        self.report = c.Report()
        app.workflow(mode, self.root, self.remote, self.report, outputs=True)
        return self.report

    def assert_untouched(self):
        self.assertTrue(self.stage.exists())
        self.assertTrue(self.test_ipa.exists())
        self.assertTrue(all(p.exists() for p in self.packages.values()))
        self.assertTrue(all(p.exists() for p in self.old.inputs(self.root)))

    def test_preview_then_rotation_is_idempotent(self):
        older = self.old.folder(self.root)
        symbols = put(older / "archive/Eroko.app.dSYM/Contents/symbol")
        backup = put(older / "upgrade/roundtrip/data.parkbak")
        manual = put(self.root / "test/random/files.dat")
        published = self.packages[self.old.name]
        sibling = pair(put(self.root.parent / "Eroko-0.11.2-118" / published.name, published.read_bytes()))
        copy = pair(put(self.folder / "returned/Eroko-0.12.1.ipa", self.packages[self.cur.name].read_bytes()))
        self.assertIn("预览", self.execute("preview").render())
        self.assert_untouched()
        report = self.execute()
        self.assertEqual(report.kept, self.order[:2])
        self.assertEqual(report.rotated, [self.old.name])
        self.assertEqual(set(report.checks.values()), {"通过"})
        self.assertEqual(report.caches, 0)
        self.assertFalse(self.test_ipa.exists() or self.stage.exists() or copy.exists())
        for p in (published, sibling, copy, self.test_ipa):
            self.assertFalse(p.exists() or p.with_suffix(".sha256").exists())
        for v in (self.cur, self.prev):
            self.assertTrue(self.packages[v.name].is_file())
        for v in (self.cur, self.prev, self.base):
            self.assertTrue(all(p.exists() for p in v.inputs(self.root)))
        self.assertTrue(all(p.exists() for p in (symbols, backup, manual)))
        self.assertFalse(any(p.exists() for p in self.old.inputs(self.root)))
        self.assertFalse(self.execute().totals)
        self.remote.publish.assert_not_called()

    def test_draft_promotion_runs_verification_then_cleanup(self):
        self.remote.versions.side_effect = [self.order[1:], self.order, self.order]
        self.execute("publish")
        self.remote.publish.assert_called_once_with(self.cur.name, expected=self.digests[self.cur.name],
                                                    expected_commit="a" * 40)
        self.remote.verify.assert_any_call(self.cur.name)
        self.assertFalse(self.stage.exists())

    def test_changed_upgrade_script_prevents_publishing(self):
        put(self.driver, b"exit 3\n")
        self.remote.versions.return_value = self.order[1:]
        with self.assertRaisesRegex(RuntimeError, "失效"):
            self.execute("publish")
        self.remote.publish.assert_not_called()
        self.assert_untouched()

    def test_test_packages_must_be_registered_and_match_build(self):
        wrong = pair(put(self.test_ipa.with_name("Eroko-0.12.1-Wrong.ipa"),
                         self.packages[self.prev.name].read_bytes()))
        c.record_upgrade(self.root, self.cur, self.prev)
        late = pair(put(self.test_ipa, self.test_ipa.read_bytes() + b"new"))
        self.execute()
        self.assertTrue(wrong.is_file() and late.is_file())
        self.assertIn("已变化", self.report.render())
        self.assertIn("身份", self.report.render())

    def test_standard_packaging_path(self):
        src = self.packages[self.cur.name]
        pair(put(self.root / "test/distribution/Eroko-0.12.1-121-ios-arm64-unsigned.ipa", src.read_bytes()))
        src.parent.rename(src.parent.with_name("staged"))
        self.assertEqual(c.package(self.root, self.cur), self.digests[self.cur.name][0])

    def test_replay_preserves_recorded_origin_not_third_by_date(self):
        c.record_upgrade(self.root, self.prev, self.old)
        self.execute()
        self.assertTrue(all(p.exists() for p in self.old.inputs(self.root)))
        self.assertIn("升级起点", self.report.render())

    def test_legacy_reference_requires_confirmed_paths(self):
        c.receipt(self.prev, self.root).unlink()
        self.execute()
        self.assertTrue(all(p.exists() for p in self.old.inputs(self.root)))
        app_path, project_path = self.base.inputs(self.root)
        env = f'old="$SOURCE/{project_path.relative_to(self.root)}"\noldapp="$SOURCE/{app_path.relative_to(self.root)}"'
        put(self.prev.folder(self.root) / "upgrade/env.sh", env.encode())
        self.execute()
        self.assertFalse(any(p.exists() for p in self.old.inputs(self.root)))
        self.assertTrue(all(p.exists() for p in self.base.inputs(self.root)))

    def test_busy_preview_does_not_promise_to_delete_in_use_files(self):
        self.busy.return_value = {self.stage / "Info.plist"}
        summary = self.execute("preview").render()
        self.assertIn("在用", summary)
        self.assertNotIn("候选 清理临时构建文件", summary)
        self.assert_untouched()

    def test_snapshot_must_be_recoverable_from_release_tag(self):
        import hashlib
        path = put(self.old.folder(self.root) / "snapshot/untracked.swift", b"abc")
        c.record_upgrade(self.root, self.old, self.old)
        self.assertIn("未归档改动", self.execute().render())
        self.assertTrue(path.exists())
        original = c.run.side_effect
        blob = hashlib.sha1(b"blob 3\0abc").hexdigest()
        c.run.side_effect = lambda root, *cmd: (
            f"100644 blob {blob}\tuntracked.swift\0" if cmd[1] == "ls-tree" else original(root, *cmd))
        self.execute()
        self.assertFalse(path.exists())

    def test_protected_symbols_and_newer_staging_app_survive(self):
        symbols = put(self.folder / "upgrade/fixture/Eroko.app.dSYM/Contents/symbols")
        c.record_upgrade(self.root, self.cur, self.prev)
        put(self.stage / "Eroko", b"newer")
        self.execute()
        self.assertTrue(symbols.exists() and self.stage.exists())
        self.assertIn("符号", self.report.render())
        self.assertIn("变更", self.report.render())

    def test_no_local_cleanup_for_unrelated_commit(self):
        self.remote.tag_commit.return_value = "e" * 40
        with self.assertRaisesRegex(RuntimeError, "发布提交"):
            self.execute()
        self.assert_untouched()

    def test_failed_publish_or_mismatched_download_blocks_everything(self):
        self.remote.versions.return_value = self.order[1:]
        self.remote.publish.side_effect = RuntimeError("draft")
        with self.assertRaises(RuntimeError):
            self.execute("publish")
        self.assert_untouched()
        with self.assertRaises(RuntimeError):
            self.execute()
        self.remote.versions.return_value = self.order
        self.digests[self.cur.name] = ("0" * 64, self.cur.build)
        with self.assertRaises(RuntimeError):
            self.execute()
        self.assert_untouched()

    def test_no_cleanup_on_failed_upgrade_rerun(self):
        put(self.driver, b"exit 4\n")
        with self.assertRaises(subprocess.CalledProcessError):
            self.execute("check-upgrade")
        self.assertFalse(c.receipt(self.cur, self.root).exists())
        with self.assertRaises(FileNotFoundError):
            self.execute()
        self.assert_untouched()

    def test_missing_or_modified_dependencies(self):
        lib = self.root / "clients/apple/Generated/park_ffiFFI.xcframework/ios-arm64/libpark_ffi.a"
        lib.unlink()
        with self.assertRaises(FileNotFoundError):
            self.execute()
        self.assert_untouched()
        put(lib)
        put(self.cur.inputs(self.root)[0] / "Eroko", b"changed")
        with self.assertRaises(RuntimeError):
            self.execute()
        self.assert_untouched()

    def test_changed_history_and_unavailable_release_are_retained(self):
        changed = put(self.old.inputs(self.root)[1] / "App/unsaved.swift")
        self.remote.verify.side_effect = lambda name: self.digests[name] if name != self.old.name else None
        self.execute()
        self.assertTrue(changed.exists())
        self.assertTrue(self.packages[self.old.name].exists())
        self.assertIn("保留", self.report.render())

    def test_guard_busy_path_backup_and_symlink(self):
        self.busy.return_value = {self.stage / "Eroko"}
        put(self.old.inputs(self.root)[0] / "manual.parkbak")
        real = self.test_ipa.rename(self.root / "precious.ipa")
        self.test_ipa.symlink_to(real)
        self.execute()
        self.assertTrue(real.is_file() and self.test_ipa.is_symlink())
        self.assertTrue(self.stage.exists())
        self.assertTrue(self.old.inputs(self.root)[0].exists())
        self.assertIn("在用", self.report.render())

    def test_lost_process_visibility_and_release_race(self):
        self.busy.side_effect = RuntimeError("lsof")
        with self.assertRaises(RuntimeError):
            self.execute()
        self.assert_untouched()
        self.remote.versions.side_effect = [self.order, ["0.12.2", *self.order]]
        with self.assertRaisesRegex(RuntimeError, "列表"):
            self.execute()
        self.assert_untouched()

    def test_managed_cache_removal_and_reactivation(self):
        def retired(name):
            path = caches.use("cargo", name, "ios", "arm64", "Release", root=self.root)
            put(path / "compiled.o")
            caches.mark(path, "retired", root=self.root)
            return path
        old, active = retired("obsolete"), retired("reused")
        def reuse():
            caches.touch(active, root=self.root)
            return set()
        self.busy.side_effect = reuse
        report = self.execute()
        self.assertFalse(old.exists())
        self.assertTrue(active.exists())
        self.assertIn("清理过期缓存", report.totals)
        self.assertGreater(report.caches, 0)

    def test_inventory_only_never_needs_github(self):
        self.execute("inventory")
        self.assertEqual(self.remote.mock_calls, [])
        self.assert_untouched()
