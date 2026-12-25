"""Local Git fixtures only. No plugin code is executed."""
import contextlib
import io
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

from tools import upstream as u


def snapshot(repo, version, title, note):
    (repo / u.DIR).mkdir(parents=True, exist_ok=True)
    rows = []
    for key in ("demo", "other"):
        rows.append(dict(key=key, file=key + ".js", version=version))
        (repo / u.DIR / (key + ".js")).write_text(
            f"const plugin = {{version: '{version}',\n  key: '{key}',\n  title: '{title}',\n"
            f"  type: 'example',\n  note: '{note}'}};\nthrow new Error('must not run');\n"
        )
    (repo / u.INDEX).write_text(json.dumps(dict(apiVersion=2, name=note, sources=rows), indent=2) + "\n")
    u.git(repo, "init", "-q")
    u.git(repo, "add", "assets")
    u.git(repo, "-c", "user.name=Example", "-c", "user.email=test@example.invalid",
          "-c", "commit.gpgSign=false", "-c", "core.hooksPath=/dev/null", "commit", "-qm", note)
    return u.git(repo, "rev-parse", "HEAD").strip()


class UpstreamTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name).resolve()
        self.remote, self.local = root / "remote", root / "local"
        self.base = snapshot(self.remote, "1.0.0", "before", "original")
        self.new = snapshot(self.remote, "1.0.1", "after", "original")
        snapshot(self.local, "1.0.0", "before", "custom")
        self.script = self.local / u.DIR / "demo.js"
        self.index = self.local / u.INDEX
        for ctx in [patch.object(u, "ROOT", self.local), contextlib.redirect_stdout(io.StringIO())]:
            ctx.__enter__()
            self.addCleanup(ctx.__exit__, None, None, None)

    def plan(self):
        return u.plan(self.remote, self.new, ["demo"], self.base)

    def test_preview_and_merge_only_selected_key(self):
        other = self.local / u.DIR / "other.js"
        keep = other.read_bytes()
        self.assertFalse(u.plan(self.remote, self.new, ["demo"]))
        planned = self.plan()
        self.assertEqual(u.git(self.local, "diff"), "")
        u.apply(planned)
        self.assertIn("custom", self.script.read_text())
        self.assertIn("after", self.script.read_text())
        self.assertEqual(other.read_bytes(), keep)
        index = json.loads(self.index.read_bytes())
        self.assertEqual(index["name"], "custom")
        self.assertEqual([r["version"] for r in index["sources"]], ["1.0.1", "1.0.0"])

    def test_conflict_and_version_guard(self):
        self.script.write_text(self.script.read_text().replace("before", "custom"))
        with self.assertRaisesRegex(ValueError, "冲突"):
            self.plan()
        self.script.write_text(self.script.read_text().replace("title: 'custom'", "title: 'before'"))
        for version in ("1.0.0", "0.9.0"):
            self.new = snapshot(self.remote, version, "changed", "original")
            with self.assertRaisesRegex(ValueError, "版本没有提高"):
                self.plan()

    def test_dirty_file_cancels_batch(self):
        plan = self.plan()
        self.index.write_text(self.index.read_text() + "\n")
        with self.assertRaisesRegex(ValueError, "已有改动"):
            u.apply(plan)
        self.assertIn("before", self.script.read_text())

    def test_invalid_keys_and_symlinks(self):
        with self.assertRaises(ValueError):
            u.plan(self.remote, self.new, ["../demo"], self.base)
        self.script.unlink()
        self.script.symlink_to(self.index)
        with self.assertRaisesRegex(ValueError, "符号链接"):
            self.plan()

    def test_index_write_failure_rolls_back_selected_scripts(self):
        plan = u.plan(self.remote, self.new, ["demo", "other"], self.base)
        replace = u.os.replace

        def fail_index(pending, target):
            if target == self.index:
                raise OSError("test failure")
            replace(pending, target)

        with patch.object(u.os, "replace", fail_index), self.assertRaisesRegex(OSError, "test failure"):
            u.apply(plan)
        self.assertEqual(u.git(self.local, "status", "--porcelain"), "")


if __name__ == "__main__":
    unittest.main()
