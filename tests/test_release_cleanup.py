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


class ProcessVisibility(unittest.TestCase):
    def test_incomplete_file_inventory_is_not_a_clean_scan(self):
        with patch.object(c, "run", return_value="python3"), patch.object(c.subprocess, "run") as scan:
            scan.return_value = Mock(stdout=b"p1\x00n/tmp/demo\x00", stderr=b"\n")
            self.assertEqual(c.busy_paths(), {Path("/tmp/demo")})
            scan.return_value.stderr = b"lsof: WARNING: Output information may be incomplete."
            with self.assertRaisesRegex(RuntimeError, "不能完整"):
                c.busy_paths()


    def test_transient_warning_rechecks_processes_and_uses_only_the_clean_scan(self):
        with patch.object(c, "run", return_value="python3") as processes, patch.object(
                c.subprocess, "run", side_effect=[
                    Mock(stdout=b"n/tmp/first\x00", stderr=b"lsof: WARNING: cannot stat"),
                    Mock(stdout=b"n/tmp/current\x00", stderr=b""),
                ]):
            self.assertEqual(c.busy_paths(), {Path("/tmp/current")})
            self.assertEqual(processes.call_count, 2)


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
        project(self.root / "clients/apple", ["ios-arm64", "ios-arm64-simulator"])
        self.config = put(self.root / "clients/apple/Eroko.xcconfig",
                          b"SUPPORTED_PLATFORMS = iphoneos iphonesimulator\n")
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
        self.remote.verify_bundled_sources.assert_called_once_with(self.root, self.packages[self.cur.name])
        self.remote.publish.assert_called_once_with(self.cur.name, expected=self.digests[self.cur.name],
                                                    expected_commit="a" * 40)
        self.remote.verify.assert_any_call(self.cur.name)
        self.assertFalse(self.stage.exists())

    def test_stale_bundled_plugins_stop_draft_promotion(self):
        self.remote.versions.return_value = self.order[1:]
        self.remote.verify_bundled_sources.side_effect = RuntimeError("outdated")
        with self.assertRaisesRegex(RuntimeError, "outdated"):
            self.execute("publish")
        self.remote.publish.assert_not_called()
        self.assertTrue(self.stage.exists())

    def test_publish_hashes_upgrade_files_at_each_boundary_only(self):
        self.remote.versions.side_effect = [self.order[1:], self.order, self.order]
        with patch.object(c, "sha", wraps=c.sha) as digest:
            self.execute("publish")
        files = [call.args[0] for call in digest.call_args_list]
        # Pre-publish, pre-deletion, post-deletion. Planning must not hash the tree again.
        for v in (self.prev, self.cur):
            bundle, project_dir = v.inputs(self.root)
            self.assertEqual(files.count(bundle / "Eroko"), 3)
            self.assertEqual(files.count(project_dir / "Sources/ParkCore/park_ffi.swift"), 3)
        self.assertEqual(files.count(self.packages[self.old.name]), 1)
        self.assertEqual(files.count(self.test_ipa), 1)

    def test_changed_upgrade_input_after_planning_stops_before_any_deletion(self):
        program = self.cur.inputs(self.root)[0] / "Eroko"
        def versions():
            if self.remote.versions.call_count == 2:
                original = program.stat()
                put(program, b"edit")
                os.utime(program, ns=(original.st_atime_ns, original.st_mtime_ns))
            return self.order
        self.remote.versions.side_effect = versions
        with self.assertRaisesRegex(RuntimeError, "清理前"):
            self.execute()
        self.assert_untouched()

    def test_after_cleanup_check_does_not_reuse_input_digests(self):
        scan = caches.scan
        def mutate(root):
            if caches.scan.call_count == 2:
                put(self.prev.inputs(self.root)[0] / "Eroko", b"changed")
            return scan(root)
        with patch.object(caches, "scan", side_effect=mutate):
            with self.assertRaisesRegex(RuntimeError, "清理后"):
                self.execute()
        self.assertIn("未通过", self.report.checks["升级测试输入完整性"])

    def test_each_group_gets_fresh_process_and_change_checks(self):
        program = self.stage / "Eroko"
        def busy():
            if self.busy.call_count == 1:
                original = program.stat()
                put(program, b"edit")
                os.utime(program, ns=(original.st_atime_ns, original.st_mtime_ns))
                return set()
            return {self.test_ipa}
        self.busy.side_effect = busy
        with patch.object(c, "remove_checked", wraps=c.remove_checked) as remove:
            report = self.execute()
        self.assertGreater(remove.call_count, 1)
        self.assertEqual(self.busy.call_count, remove.call_count)
        self.assertTrue(program.is_file() and self.test_ipa.is_file())
        self.assertIn("在用", report.render())
        self.assertIn("发生变化", report.render())

    def test_replaced_local_pair_during_online_check_is_retained(self):
        ipa = self.packages[self.old.name]
        def verify(name):
            if name == self.old.name:
                pair(put(ipa, b"replaced during verification"))
            return self.digests[name]
        self.remote.verify.side_effect = verify
        report = self.execute()
        self.assertTrue(ipa.is_file() and ipa.with_suffix(".sha256").is_file())
        self.assertIn("核验期间", report.render())

    def test_lost_visibility_mid_cleanup_stops_remaining_groups_and_rechecks_inputs(self):
        self.busy.side_effect = [set(), RuntimeError("lsof")]
        report = self.execute()
        self.assertEqual(report.status, "已中止清理")
        self.assertEqual(self.busy.call_count, 2)
        self.assertTrue(self.test_ipa.is_file())
        self.assertEqual(set(report.checks.values()), {"通过"})

    def test_missing_staging_registration_cannot_authorize_removal(self):
        record = c.read_receipt(self.root, self.cur)
        record["extra"] = None
        put(c.receipt(self.cur, self.root), json.dumps(record).encode())
        self.execute()
        self.assertTrue(self.stage.is_dir())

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

    def test_declared_mac_target_requires_its_own_library_before_publish(self):
        put(self.config, b"SUPPORTED_PLATFORMS = iphoneos iphonesimulator macosx // desktop\n")
        self.remote.versions.return_value = self.order[1:]
        with self.assertRaises(FileNotFoundError):
            self.execute("publish")
        self.remote.publish.assert_not_called()
        self.assert_untouched()
        project(self.config.parent, ["macos-arm64"])
        c.dependencies(self.root)

    def test_missing_simulator_headers_block_cleanup(self):
        framework = self.config.parent / "Generated/park_ffiFFI.xcframework"
        (framework / "ios-arm64-simulator/Headers/park_ffiFFI.h").unlink()
        with self.assertRaises(FileNotFoundError):
            self.execute()
        self.assert_untouched()

    def test_unresolved_or_partial_targets_cannot_reduce_checks(self):
        for settings in (b"// no declaration", b"SUPPORTED_PLATFORMS = iphoneos",
                         b"SUPPORTED_PLATFORMS = $(inherited) iphoneos iphonesimulator",
                         self.config.read_bytes() + b"SUPPORTED_PLATFORMS[sdk=*] = macosx"):
            with self.subTest(settings=settings), self.assertRaises(RuntimeError):
                put(self.config, settings)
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

    def xcode_scratch(self, name, project_path=None):
        directory = self.folder / name
        workspace = project_path or self.root / "clients/apple/Eroko.xcodeproj"
        put(directory / "info.plist", plistlib.dumps({"WorkspacePath": str(workspace)}))
        return put(directory / "Build/Intermediates.noindex/Eroko.build/main.o")

    def swiftpm_scratch(self, name, package_path=None):
        directory = self.folder / name
        package = package_path or self.folder / "sim-project"
        manifest = [{"contents": {"name": "ParkCore", "path": str(package)}}]
        put(directory / "manifest.pif", json.dumps(manifest).encode())
        put(directory / "CACHEDIR.TAG", b"Signature: 8a477f597d28d172789f06886806bc55")
        put(directory / "workspace-state.json", b"{}")
        return put(directory / "out/Products/Debug/libParkCore.a")

    def test_release_scratch_is_registered_then_cleaned_on_publish_once(self):
        xcode, swift = self.folder / "derived-sim", self.folder / "spm"
        products = xcode / "Build/Products/Release-iphonesimulator"
        transient = [self.xcode_scratch(xcode.name), self.swiftpm_scratch(swift.name),
                     put(products / "libpark_ffi.a"), put(xcode / "ModuleCache.noindex/a.pcm"),
                     put(swift / "out/Intermediates.noindex/ParkCore.build/test.o")]
        keep = [put(products / "Eroko.app.dSYM/Contents/symbol"),
                make_app(products / "Eroko.app", self.cur) / "Eroko",
                put(xcode / "Logs/Test/results.xcresult/Info.plist"),
                put(swift / "checkouts/Example/Package.swift"),
                put(swift / "out/Products/Debug/include/module.modulemap")]
        link = swift / "debug"
        link.symlink_to("out/Products/Debug", target_is_directory=True)
        self.execute("check-upgrade")
        self.assertTrue(c.read_receipt(self.root, self.cur)["scratch"])
        self.execute("preview")
        self.assertTrue(all(p.is_file() for p in transient))
        self.remote.versions.side_effect = [self.order[1:], self.order, self.order]
        report = self.execute("publish")
        self.assertEqual(set(report.checks.values()), {"通过"})
        for p in transient:
            self.assertFalse(p.exists(), p)
        self.remote.versions.side_effect = None
        self.assertFalse(self.execute().totals)
        self.assertTrue(link.is_symlink() and link.is_dir())
        for p in keep:
            self.assertTrue(p.is_file(), p)

    def test_release_scratch_rejects_injected_receipt_paths_and_foreign_projects(self):
        valid = self.xcode_scratch("derived-sim")
        other = self.root.parent / "Other/clients/apple"
        outside = put(other / "Build/Intermediates.noindex/main.o")
        foreign = self.xcode_scratch("derived-foreign", other / "Eroko.xcodeproj")
        unrelated = self.swiftpm_scratch("spm-foreign", other)
        unknown = put(self.folder / "derived-sim/private/keep.dat")
        self.execute("check-upgrade")
        proof = c.read_receipt(self.root, self.cur)
        # Even matching fingerprints cannot turn untrusted JSON into a deletion list.
        for path in (outside, foreign.parent.parent, unrelated, unknown):
            key = os.path.relpath(path, self.root)
            self.assertNotIn(key, proof["scratch"])
            proof["scratch"][key] = c.fingerprint(path, content=True)[0]
        put(c.receipt(self.cur, self.root), json.dumps(proof).encode())
        self.execute()
        self.assertFalse(valid.exists())
        for path in (outside, foreign, unrelated, unknown):
            self.assertTrue(path.is_file(), path)

    def test_release_scratch_rechecks_inputs_occupancy_and_project_identity(self):
        changed = self.swiftpm_scratch("spm-changed")
        busy = self.xcode_scratch("derived-busy")
        active = self.swiftpm_scratch("spm-active")
        reassigned = self.xcode_scratch("derived-reassigned")
        protected = self.xcode_scratch("derived-protected")
        backup = put(protected.parent / "saved.parkbak")
        self.execute("check-upgrade")
        timestamp = changed.stat()
        put(changed, b"edit")
        os.utime(changed, ns=(timestamp.st_atime_ns, timestamp.st_mtime_ns))
        self.busy.return_value = {busy}
        os.environ["SWIFTPM_BUILD_DIR"] = str(self.folder / "spm-active")
        put(self.folder / "derived-reassigned/info.plist",
            plistlib.dumps({"WorkspacePath": str(self.root.parent / "Other/Eroko.xcodeproj")}))
        late = self.swiftpm_scratch("spm-late")
        self.execute()
        for path in (changed, busy, active, reassigned, protected, backup, late):
            self.assertTrue(path.is_file(), path)
        self.assertEqual(changed.read_bytes(), b"edit")

    def test_release_scratch_requires_upgrade_evidence(self):
        output = self.xcode_scratch("derived")
        self.execute("check-upgrade")
        c.receipt(self.cur, self.root).unlink()
        with self.assertRaises(FileNotFoundError):
            self.execute()
        self.assertTrue(output.is_file())
        self.assert_untouched()
        self.execute("check-upgrade")
        c.receipt(self.prev, self.root).unlink()
        self.execute()
        self.assertTrue(output.is_file())

    def test_build_references_survive_a_different_finish_environment(self):
        target = caches.use("cargo", "rust", "apple", "arm64", "Release", root=self.root)
        binary = put(target / "compiled.o")
        with patch.dict(os.environ, CARGO_TARGET_DIR=str(target)):
            self.execute("check-upgrade")
        caches.mark(target, "retired", root=self.root)
        self.assertIn(str(target), c.read_receipt(self.root, self.cur)["cache_refs"])
        self.execute()
        self.assertTrue(binary.is_file())

    def test_automatic_pressure_cleanup_leaves_symbols_and_reusable_caches(self):
        def built(tool, stamp):
            with patch.object(caches.time, "time", return_value=stamp):
                path = caches.use("xcode", tool, "ios", "arm64", "Debug", root=self.root)
            project = self.root / "clients/apple/Eroko.xcodeproj"
            put(path / "info.plist", plistlib.dumps({"WorkspacePath": str(project)}))
            product = path / "Build/Products/Debug"
            put(product / "libpark_ffi.a")
            put(product / "ParkCore.o")
            return product
        now = caches.time.time()
        older = built("26", now - 3600)
        symbol = put(older / "Eroko.app.dSYM/Contents/symbol")
        newer = built("27", now - 600)
        for path in older.parents[2].rglob("*"):
            os.utime(path, (now - 1000, now - 1000))
        with patch.object(caches, "LIMIT", 1):
            self.execute("preview")
            self.assertTrue((older / "ParkCore.o").is_file())
            self.assertGreater(self.execute().totals["清理过期缓存"], 0)
            self.assertFalse((older / "ParkCore.o").exists())
            self.assertTrue(symbol.is_file())
            self.assertTrue((newer / "ParkCore.o").is_file())
            self.assertFalse(self.execute().totals)

    def test_inventory_only_never_needs_github(self):
        self.execute("inventory")
        self.assertEqual(self.remote.mock_calls, [])
        self.assert_untouched()

    def test_inventory_separates_managed_referenced_and_other_bytes(self):
        shared = caches.use("xcode", "27", "ios", "arm64", "Release", root=self.root)
        external = self.root / "build/rust"
        legacy = self.root / "test/legacy/spm"
        for path in (shared, external, legacy):
            put(path / "compiled.o", b"x" * 16384)
        with patch.dict(os.environ, CARGO_TARGET_DIR=str(external), XCODE_DERIVED_DATA_PATH=str(shared)):
            report = self.execute("inventory")
            sizes = {item.path: item.size for item in caches.scan(self.root)}
        self.assertEqual(report.managed, sizes[shared])
        self.assertEqual(report.external, sizes[external])
        self.assertEqual(report.caches - report.managed - report.external, sizes[legacy])
        self.assertIn("其他缓存及保留文件", report.render())
