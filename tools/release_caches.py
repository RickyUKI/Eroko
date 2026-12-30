"""Inventory project build caches. Only the release cleanup command may remove them."""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import re
import stat
import subprocess
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
LIMIT = 30_000_000_000
STALE = 30 * 86400
MARK = ".eroko-cache.json"
KINDS = ("cargo", "swiftpm", "xcode", "toolchain")
ENV_PATHS = ("CARGO_TARGET_DIR", "CARGO_HOME", "RUSTUP_HOME", "SWIFTPM_BUILD_DIR",
             "XCODE_DERIVED_DATA_PATH", "DERIVED_DATA_DIR", "DEVELOPER_DIR", "SDKROOT")


@dataclass
class Cache:
    path: Path
    size: int
    reason: str | None = None
    note: str | None = None
    _stamp: tuple | None = field(default=None, repr=False, compare=False)

    def unchanged(self, root: Path) -> bool:
        """Only a still-owned, still-disposable entry may reach the removal step."""
        if not self.reason or not self._stamp:
            return False
        try:
            current = _read(self.path, root.resolve())
            return bool(current and current[1] == self._stamp and not _active(self.path))
        except (OSError, RuntimeError):
            return False


def _active(path):
    for name in ENV_PATHS:
        if os.environ.get(name):
            p = Path(os.environ[name]).resolve()
            if path.is_relative_to(p) or p.is_relative_to(path):
                return True
    for directory in os.get_exec_path():
        folder = Path(directory).resolve()
        if folder.is_relative_to(path):
            return True
        for name in ("rustc", "cargo", "swift", "xcodebuild"):
            tool = folder / name
            if tool.is_symlink() and tool.resolve().is_relative_to(path):
                return True
    return False


def _name(key):
    if (not isinstance(key, list) or len(key) != 5 or key[0] not in KINDS
            or not all(isinstance(x, str) and x.strip() for x in key)):
        raise ValueError("缓存配置不完整")
    return key[0] + "-" + hashlib.sha256(json.dumps(key).encode()).hexdigest()[:20]


def _read(path, root):
    marker = path / MARK
    if (path.parent != root / "test/build-caches" or path.resolve() != path
            or marker.is_symlink() or not marker.is_file()):
        return None
    try:
        directory = path.stat()
        with os.fdopen(os.open(marker, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as stream:
            s = os.fstat(stream.fileno())
            if not stat.S_ISREG(s.st_mode) or s.st_nlink != 1 or s.st_size > 4096:
                return None
            raw = stream.read(4097)
        data = json.loads(raw)
        if (_name(data["key"]) == path.name and data["state"] in ("active", "spare", "retired")
                and type(data["used"]) in (float, int)
                and math.isfinite(data["used"]) and data["used"] > 0):
            return data, (directory.st_dev, directory.st_ino, s.st_ino, s.st_mtime_ns, raw)
    except (OSError, ValueError, KeyError, TypeError, OverflowError):
        pass
    return None


def _save(path, data):
    # Atomic replacement prevents half-written metadata from authorizing removal.
    with tempfile.NamedTemporaryFile(dir=path, mode="w", delete=False) as fp:
        json.dump(data, fp)
    os.replace(fp.name, path / MARK)


def use(kind, toolchain, platform, arch, config, *, root=ROOT):
    key = [kind, toolchain, platform, arch, config]
    parent = root / "test/build-caches"
    if parent.resolve() != parent:
        raise ValueError("缓存目录不能经过链接")
    path = parent / _name(key)
    if len(json.dumps(key)) > 3500:
        raise ValueError("缓存配置过长")
    parent.mkdir(parents=True, exist_ok=True)
    try:
        path.mkdir()
    except FileExistsError:
        if not _read(path, root):
            raise ValueError("无法确认已有缓存的归属")
    _save(path, {"key": key, "used": time.time(), "state": "active"})
    return path


def mark(path, state, *, root=ROOT):
    path = Path(path).absolute()
    record = _read(path, root)
    if not record or state not in ("active", "spare", "retired"):
        raise ValueError("仅能标记本项目登记的缓存")
    data, _ = record
    data["state"] = state
    if state == "active":
        data["used"] = time.time()
    _save(path, data)


def touch(path: Path, *, root: Path = ROOT) -> bool:
    """Refresh a managed cache, never create metadata in an existing third-party tree."""
    path = Path(path).absolute()
    if not _read(path, root):
        return False
    mark(path, "active", root=root)
    return True


def apple_cache(kind, *, arm64=False, root=ROOT):
    """Respect existing build locations and key new ones by the actual compiler and target set."""
    variable, legacy, platform = {
        "cargo": ("CARGO_TARGET_DIR", "build/rust", "apple"),
        "xcode": ("XCODE_DERIVED_DATA_PATH", "test/apple-derived", "ios-macos"),
    }[kind]
    path = Path(os.getenv(variable) or root / legacy).resolve()
    if os.getenv(variable) or path.exists():
        touch(path, root=root)
        return path
    tools = subprocess.check_output(["xcodebuild", "-version"], text=True).strip()
    if kind == "cargo":
        tools += " " + subprocess.check_output(["rustc", "-Vv"], text=True).strip()
    return use(kind, tools, platform, "arm64" if arm64 else "arm64-x86_64", "Release", root=root)


def _folders(base):
    if base.is_dir() and base.resolve() == base:
        for child in base.iterdir():
            if not child.name.startswith(".") and not child.is_symlink() and child.is_dir():
                yield child


def _roots(root):
    yield from (root / name for name in ("target", "build/rust", "test/apple-derived", "clients/apple/.build"))
    yield from _folders(root / "test/build-caches")
    # Only observe legacy task paths. Never infer ownership from a directory name.
    bases = [root / "test"]
    if root.parent.name == "outputs" and root.name == "Eroko-GitHub":
        bases.append(root.parent.parent / "work")
    for base in bases:
        for task in _folders(base):
            if task.name in {"build-caches", "apple-derived", "publish", "node_modules"}:
                continue
            for directory in _folders(task):
                if re.fullmatch(r"derived(?:-.*)?|spm(?:-.*)?|integration-(?:fresh|spm)|build-(?:app|ui.*)"
                                r"|(?:old-|tools-)?target|net-tests|(?:probe-)?module-cache|icloud-modules"
                                r"|clang-cache|(?:probe|live)-spm|sample-derived", directory.name):
                    yield directory
                elif directory.name in ("cargo", "rustup"):
                    yield directory / ("registry" if directory.name == "cargo" else "toolchains")
    # Environment values can point anywhere. Never walk an arbitrary parent, e.g. $HOME.
    for name in ENV_PATHS:
        if not os.environ.get(name) or name in ("DEVELOPER_DIR", "SDKROOT"):
            continue
        path = Path(os.environ[name]).absolute()
        if path.resolve() != path or not path.is_dir():
            continue
        if name == "CARGO_HOME":
            yield path / "registry"
        elif name == "RUSTUP_HOME":
            yield path / "toolchains"
        elif any((path / marker).is_file() for marker in (
                ".rustc_info.json", "CACHEDIR.TAG", "workspace-state.json", "info.plist")):
            yield path


def _measure(path, seen):
    """Return allocated bytes, ignoring duplicate hard links. Do not enter other volumes."""
    size = newest = 0
    device = path.stat().st_dev
    pending = [path]
    safe = True
    while pending:
        with os.scandir(pending.pop()) as entries:
            for entry in entries:
                if entry.name in {".git", ".gh", ".ssh", ".aws", "credentials", "credentials.toml"}:
                    safe = False
                    continue
                st = entry.stat(follow_symlinks=False)
                if st.st_dev != device:
                    safe = False
                elif entry.is_dir(follow_symlinks=False):
                    pending.append(entry.path)
                elif entry.is_file(follow_symlinks=False):
                    if entry.name != MARK:
                        newest = max(newest, st.st_mtime)
                    inode = (device, st.st_ino)
                    if st.st_nlink > 1:
                        if inode in seen:
                            continue
                        seen.add(inode)
                    size += st.st_blocks * 512
    return size, safe, newest


def scan(root: Path, *, now: float | None = None) -> list[Cache]:
    root = root.resolve()
    now = time.time() if now is None else now
    caches, spare, seen = [], [], set()
    paths = sorted(set(_roots(root)), key=lambda p: (len(p.parts), str(p)))
    for path in paths:
        if not path.is_dir() or path.resolve() != path or any(path.is_relative_to(c.path) for c in caches):
            continue
        size, safe, newest = _measure(path, seen)
        cache = Cache(path, size)
        caches.append(cache)
        record = _read(path, root)
        if not record:
            cache.note = ("30 天内未发现文件更新，使用情况待核实"
                          if newest and now - newest >= STALE else "未登记或外部缓存，仅统计")
            continue
        data, cache._stamp = record
        if not safe or data["used"] > now:
            cache.note = "无法安全核实缓存"
        elif _active(path):
            cache.note = "当前构建环境正在引用"
        elif data["state"] == "retired":
            cache.reason = "已明确退役"
        elif data["state"] == "spare":
            if now - max(data["used"], newest) >= STALE:
                cache.reason = "冗余缓存已满 30 天未使用"
            else:
                spare.append((max(data["used"], newest), cache))
        elif now - max(data["used"], newest) >= STALE:
            cache.note = "满 30 天未使用的候选，待核对主用依赖"
    remaining = sum(c.size for c in caches if not c.reason)
    for _, cache in sorted(spare, key=lambda row: row[0]):
        if remaining <= LIMIT:
            break
        cache.reason = "总量超过 30 GB，已确认冗余"
        remaining -= cache.size
    return caches


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    commands.add_parser("apple-derived")
    create = commands.add_parser("use")
    create.add_argument("kind", choices=KINDS)
    for option in ("toolchain", "platform", "arch", "config"):
        create.add_argument(option)
    for mode in ("touch", "spare", "retire"):
        commands.add_parser(mode).add_argument("path", type=Path)
    args = parser.parse_args()
    try:
        if args.action == "apple-derived":
            print(apple_cache("xcode"))
        elif args.action == "use":
            print(use(args.kind, args.toolchain, args.platform, args.arch, args.config))
        elif args.action == "touch":
            touch(args.path)
        else:
            mark(args.path, "retired" if args.action == "retire" else "spare")
    except (OSError, ValueError) as error:
        parser.error(str(error))
