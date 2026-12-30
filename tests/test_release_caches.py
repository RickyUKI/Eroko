import os
import plistlib
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

from tools import release_caches as cache


class CacheTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve() / "outputs/Eroko-GitHub"
        self.root.mkdir(parents=True)
        env = patch.dict(os.environ, {name: "" for name in cache.ENV_PATHS})
        env.start()
        self.addCleanup(env.stop)
        self.now = time.time()

    def use(self, *args):
        with patch.object(cache.time, "time", return_value=self.now):
            return cache.use(*args, root=self.root)

    def paths(self, days=0):
        now = self.now + days * 86400
        return {c.path: c for c in cache.scan(self.root, now=now)}

    def test_build_entry_prefers_existing_paths_and_keys_fresh_caches(self):
        with patch.object(cache.subprocess, "check_output", return_value="version 1") as compiler:
            cargo = cache.apple_cache("cargo", root=self.root)
            self.assertEqual(cargo, cache.apple_cache("cargo", root=self.root))
            self.assertNotEqual(cargo, cache.apple_cache("cargo", arm64=True, root=self.root))
            xcode = cache.apple_cache("xcode", root=self.root)
            compiler.return_value = "version 2"
            self.assertNotEqual(xcode, cache.apple_cache("xcode", root=self.root))
            legacy = self.root / "test/apple-derived"
            legacy.mkdir()
            self.assertEqual(legacy, cache.apple_cache("xcode", root=self.root))
            self.assertFalse((legacy / cache.MARK).exists())
            with patch.dict(os.environ, CARGO_TARGET_DIR=str(self.root / "custom")):
                self.assertEqual(self.root / "custom", cache.apple_cache("cargo", root=self.root))

    def test_same_configuration_reused_and_distinct_dimensions_separated(self):
        args = ["xcode", "Xcode 27", "ios", "arm64", "Release"]
        target = self.use(*args)
        self.assertEqual(target, self.use(*args))
        for index, value in enumerate(("swiftpm", "Xcode 28", "macos", "x86_64", "Debug")):
            variant = args.copy()
            variant[index] = value
            self.assertNotEqual(target, self.use(*variant))
        self.assertEqual(len(self.paths()), 6)

    def test_inactive_age_is_not_permission_to_remove_current_cache(self):
        target = self.use("cargo", "rust 1", "ios", "arm64", "Release")
        self.assertIsNone(self.paths(31)[target].reason)
        self.assertIn("30", self.paths(31)[target].note)
        cache.mark(target, "spare", root=self.root)
        os.utime(target, (0, 0))
        self.assertIsNone(self.paths(29)[target].reason)
        self.assertIn("30", self.paths(30)[target].reason)
        self.assertTrue(cache.touch(target, root=self.root))
        self.assertIsNone(self.paths(31)[target].reason)

    def test_retired_toolchain_is_protected_while_referenced_and_reactivated_on_reuse(self):
        args = ["toolchain", "rust 1", "ios", "arm64", "Debug"]
        target = self.use(*args)
        cache.mark(target, "retired", root=self.root)
        self.assertIsNotNone(self.paths()[target].reason)
        with patch.dict(os.environ, RUSTUP_HOME=str(target / "rustup")):
            self.assertIsNone(self.paths()[target].reason)
        self.assertTrue(target.is_dir())
        self.use(*args)
        self.assertIsNone(self.paths()[target].reason)

    def test_candidate_invalidated_by_use_change_of_environment_or_marker_replacement(self):
        path = self.use("cargo", "rust 1", "ios", "arm64", "Debug")
        self.assertFalse(self.paths()[path].unchanged(self.root))
        cache.mark(path, "retired", root=self.root)
        candidate = self.paths()[path]
        with patch.dict(os.environ, PATH=str(path / "bin")):
            self.assertFalse(candidate.unchanged(self.root))
        with patch.dict(os.environ, DEVELOPER_DIR=str(path / "developer")):
            self.assertFalse(candidate.unchanged(self.root))
        self.assertTrue(candidate.unchanged(self.root))
        self.assertFalse(candidate.unchanged(self.root.parent))
        with patch.dict(os.environ, CARGO_TARGET_DIR=str(path)):
            self.assertFalse(candidate.unchanged(self.root))
        copy = path / "copy"
        copy.write_bytes((path / cache.MARK).read_bytes())
        copy.replace(path / cache.MARK)
        self.assertFalse(candidate.unchanged(self.root))
        second = self.paths()[path]
        self.assertTrue(cache.touch(path, root=self.root))
        self.assertFalse(second.unchanged(self.root))

    def test_pressure_only_evicts_verified_spares_oldest_first(self):
        self.assertEqual(cache.LIMIT, 30_000_000_000)
        oldest = self.use("cargo", "rust 1", "ios", "arm64", "Debug")
        self.now += 1
        newer = self.use("cargo", "rust 1", "macos", "arm64", "Debug")
        current = self.use("cargo", "rust 2", "ios", "arm64", "Debug")
        for path in (newer, oldest):
            cache.mark(path, "spare", root=self.root)
        size = sum(item.size for item in self.paths().values())
        with patch.object(cache, "LIMIT", size):
            self.assertFalse(any(c.reason for c in self.paths().values()))
        with patch.object(cache, "LIMIT", size - 1):
            rows = self.paths()
            self.assertTrue(rows[oldest].reason)
            self.assertFalse(rows[newer].reason)
            self.assertFalse(rows[current].reason)

    def xcode(self, version, *, platform="ios", built=True):
        location = self.use("xcode", version, platform, "arm64", "Release")
        project = self.root / "clients/apple/Eroko.xcodeproj"
        (location / "info.plist").write_bytes(plistlib.dumps({"WorkspacePath": str(project)}))
        if built:
            result = location / "Build/Products/Release-iphoneos"
            result.mkdir(parents=True)
            for name in ("libpark_ffi.a", "ParkCore.o"):
                (result / name).write_bytes(b"demo")
        return location

    def test_replacement_requires_a_completed_build_with_matching_configuration(self):
        old = self.xcode("26")
        self.now += 60
        self.xcode("27", platform="simulator")
        self.xcode("27", built=False)
        self.assertIsNone(self.paths(31)[old].reason)
        latest = self.xcode("27")
        self.assertIsNone(self.paths()[old].reason)
        self.assertIn("30", self.paths(31)[old].reason)
        with patch.object(cache, "LIMIT", 1):
            pick = self.paths()[old]
            self.assertTrue(pick.unchanged(self.root))
            with patch.dict(os.environ, XCODE_DERIVED_DATA_PATH=str(old)):
                self.assertFalse(pick.unchanged(self.root))
                self.assertFalse(self.paths()[old].reason)
            (latest / "Build/Products/Release-iphoneos/ParkCore.o").unlink()
            self.assertFalse(pick.unchanged(self.root))
            self.assertFalse(self.paths()[old].reason)

    def test_foreign_workspace_blocks_managed_apple_cleanup(self):
        target = self.xcode("26")
        cache.mark(target, "retired", root=self.root)
        pick = self.paths()[target]
        self.assertTrue(pick.unchanged(self.root))
        (target / "info.plist").write_bytes(plistlib.dumps({"WorkspacePath": "/other/Eroko.xcodeproj"}))
        self.assertFalse(pick.unchanged(self.root))
        self.assertFalse(self.paths()[target].unchanged(self.root))

    def test_real_build_destinations_must_match_even_when_keys_agree(self):
        old = self.xcode("26")
        self.now += 60
        new = self.xcode("27")
        with patch.dict(os.environ, XCODE_DERIVED_DATA_PATH=str(new)):
            pick = self.paths(31)[old]
            self.assertTrue(pick.unchanged(self.root))
            self.assertIsNone(self.paths(31)[new].reason)
            device = new / "Build/Products/Release-iphoneos"
            device.rename(device.with_name("Release-iphonesimulator"))
            self.assertFalse(pick.unchanged(self.root))
            self.assertIsNone(self.paths(31)[old].reason)

    def test_legacy_and_external_paths_are_read_only(self):
        names = ["target", "build/rust", "clients/apple/.build", "test/apple-derived",
                 "test/legacy/spm-sim", "test/release120/derived-opt-device",
                 "test/release120/spm", "test/release120/spm-cache"]
        paths = [self.root / n for n in names] + [self.root.parent.parent / "work/v0108/target"]
        for item in paths:
            item.mkdir(parents=True)
            (item / "data").write_bytes(b"mock")
            self.assertFalse(cache.touch(item, root=self.root))
            self.assertFalse((item / cache.MARK).exists())
        with patch.object(cache, "LIMIT", 1):
            observed = self.paths(365)
        self.assertEqual(set(paths), set(observed))
        self.assertFalse(any(c.reason for c in observed.values()))

    def test_nested_activity_blocks_age_based_cleanup(self):
        target = self.use("xcode", "27", "ios", "arm64", "Release")
        cache.mark(target, "spare", root=self.root)
        nested = target / "Build" / "result"
        nested.parent.mkdir()
        nested.write_bytes(b"compiled")
        timestamp = self.now + 20 * 86400
        os.utime(nested, (timestamp, timestamp))
        os.utime(target, (0, 0))
        self.assertIsNone(self.paths(31)[target].reason)
        self.assertIsNotNone(self.paths(51)[target].reason)

    def test_external_environment_counts_only_cache_content(self):
        external = self.root.parent / "external"
        (external / "registry").mkdir(parents=True)
        (external / "registry/archive").write_bytes(b"package")
        with patch.dict(os.environ, CARGO_HOME=str(external)):
            items = self.paths(31)
        self.assertEqual(set(items), {external / "registry"})
        self.assertFalse(items[external / "registry"].reason)

    def test_foreign_or_damaged_markers_cannot_authorize_cleanup(self):
        target = self.use("xcode", "27", "ios", "arm64", "Debug")
        cache.mark(target, "retired", root=self.root)
        alias = target.parent / "other"
        alias.mkdir()
        (alias / cache.MARK).write_bytes((target / cache.MARK).read_bytes())
        (target / cache.MARK).write_text("invalid")
        self.assertFalse(any(c.reason for c in self.paths().values()))
        with self.assertRaises(ValueError):
            self.use("xcode", "27", "ios", "arm64", "Debug")
        with self.assertRaises(ValueError):
            cache.mark(alias, "retired", root=self.root)

    def test_do_not_follow_links_or_count_hard_links_twice(self):
        target = self.use("cargo", "1", "os", "arch", "debug")
        original = target / "object"
        original.write_bytes(b"full")
        before = self.paths()[target].size
        (target / "duplicate").hardlink_to(original)
        (target / "link").symlink_to(self.root, target_is_directory=True)
        self.assertEqual(self.paths()[target].size, before)
        (self.root / "build").symlink_to(self.root.parent)
        self.assertFalse(cache.touch(self.root / "build/copy", root=self.root))
        (self.root / "test/build-caches").rename(self.root / "old")
        (self.root / "test/build-caches").symlink_to(self.root / "old")
        with self.assertRaises(ValueError):
            self.use("xcode", "27", "ios", "arm64", "Debug")
        self.assertFalse(self.paths())


if __name__ == "__main__":
    unittest.main()
