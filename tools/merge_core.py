"""Merge a local upstream checkout into Eroko without touching Apple UI files."""
from pathlib import Path
from hashlib import sha256
import argparse
import json
import os
import shutil
import subprocess
import tempfile
import time
import tomllib

ROOT = Path(__file__).resolve().parents[1]
BASE = Path("tools/eroko-upstream.json")
# Only import the shared crates used by the Apple workspace. The local
# engine, filter vocabulary and other clients' bindings remain out of scope.
CRATES = ("native/park-domain", "native/park-ffi", "native/park-media",
          "native/park-net", "native/park-runtime", "native/park-storage", "tools/park-bindgen")
TREES = (*CRATES, "assets/sources")
EXCLUDED = {
    "native/park-domain/src/block-vocabulary.json",
    "native/park-domain/src/updates.rs",
    "native/park-ffi/src/source_service/updates.rs",
    "native/park-ffi/uniffi.toml",
}
TOP = ("Cargo.toml", "Cargo.lock")


def safe(name):
    p = Path(name)
    if p.is_absolute() or ".." in p.parts or str(p) != name:
        return False
    return name in TOP or (name not in EXCLUDED and any(name.startswith(t + "/") for t in TREES))


def files(root):
    found = {}
    for name in TOP:
        f = root / name
        if not f.is_file() or f.is_symlink():
            raise ValueError(f"缺失或无效的文件 {f}")
        found[name] = f.read_bytes()
    for name in TREES:
        base = root / name
        if not base.is_dir() or base.resolve() != base:
            raise ValueError(f"缺失或无效的目录 {base}")
        for f in base.rglob("*"):
            if f.is_symlink():
                raise ValueError(f"拒绝符号链接 {f}")
            rel = f.relative_to(root).as_posix()
            if not safe(rel) or not f.is_file() or f.name == ".DS_Store" or "target" in f.parts:
                continue
            found[rel] = f.read_bytes()
    return found


def digest(blob):
    return None if blob is None else sha256(blob).hexdigest()


def hashes(data):
    return {n: digest(data[n]) for n in sorted(data)}


def manifest(data):
    return (json.dumps(hashes(data), sort_keys=True, indent=2) + "\n").encode()


def combine(local, base, remote):
    if any(b"\x00" in value for value in (local, base, remote)):
        return None
    with tempfile.TemporaryDirectory() as path:
        inputs = [Path(path) / name for name in ("local", "base", "incoming")]
        for p, f in zip(inputs, (local, base, remote)):
            p.write_bytes(f)
        result = subprocess.run(["git", "merge-file", "-p", *inputs], stdout=subprocess.PIPE)
        if result.returncode == 0:
            return result.stdout
    return None


def plan(old, local, remote, base=None):
    edits, conflicts = {}, []
    for name in sorted(set(old) | set(remote)):
        if not safe(name):
            raise ValueError("非法路径 " + name)
        here, there, before = local.get(name), remote.get(name), old.get(name)
        if here == there or digest(there) == before:
            continue
        if digest(here) == before:
            edits[name] = there
            continue
        if base is not None and here is not None and there is not None and name in base:
            if digest(base[name]) != before:
                raise ValueError("共同基线不符 " + name)
            result = combine(here, base[name], there)
            if result is not None:
                if result != here:
                    edits[name] = result
                continue
        conflicts.append(name)
    if "Cargo.toml" in edits:
        # A clean three-way text merge can still reintroduce other clients.
        workspace = tomllib.loads(edits["Cargo.toml"].decode())["workspace"]
        if set(workspace["members"]) != {*CRATES, "native/park-engine"}:
            del edits["Cargo.toml"]
            conflicts.append("Cargo.toml")
    return edits, conflicts


def replace(path, blob):
    if blob is None:
        path.unlink(missing_ok=True)
        return
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as temp:
        temp.write(blob)
    try:
        os.chmod(temp.name, (path.stat().st_mode & 0o777) if path.exists() else 0o644)
        os.replace(temp.name, path)
    finally:
        Path(temp.name).unlink(missing_ok=True)


def install(root, local, edits):
    # The backup contains bytes and a list of paths added by this update.
    backup = root / "build" / ("core-" + str(time.time_ns()))
    if backup.resolve() != backup:
        raise ValueError("备份路径无效")
    for name in edits:
        p = root / name
        if (name != str(BASE) and not safe(name)) or p.resolve() != p:
            raise ValueError("无效写入目标 " + name)
        if (p.read_bytes() if p.exists() else None) != local.get(name):
            raise ValueError("合并前文件已变化 " + name)
    backup.mkdir(parents=True)
    (backup / "added.json").write_text(json.dumps(sorted(set(edits) - set(local)), indent=2))
    for name in edits.keys() & local.keys():
        path = backup / name
        path.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(root / name, path)
    print("已备份至", backup)
    completed = []
    try:
        for name, blob in edits.items():
            replace(root / name, blob)
            completed.append(name)
    except BaseException:
        for name in reversed(completed):
            replace(root / name, local.get(name))
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("incoming", type=Path, help="新的上游源码目录")
    parser.add_argument("--base", type=Path, help="旧上游目录，供同一文件的三方合并使用")
    parser.add_argument("--apply", action="store_true", help="无冲突时写入，默认仅检查")
    args = parser.parse_args()
    raw = (ROOT / BASE).read_bytes()
    old = json.loads(raw)
    local, upstream = files(ROOT), files(args.incoming.resolve())
    base = files(args.base.resolve()) if args.base else None
    if base is not None and hashes(base) != old:
        parser.error("旧上游目录与已记录的基线不一致")
    changes, conflicts = plan(old, local, upstream, base)
    for key, blob in changes.items():
        print("删除" if blob is None else "更新" if key in local else "新增", key)
    if conflicts:
        for name in conflicts:
            print("冲突", name)
        parser.error("存在冲突，未写入。请提供正确的 --base 或先在本地解决冲突。")
    print("涉及", len(changes), "个文件")
    if args.apply and old != hashes(upstream):
        local[str(BASE)] = raw
        changes[str(BASE)] = manifest(upstream)
        install(ROOT, local, changes)
        print("请重新运行 Rust 测试和 Apple 核心构建，核对站点与接口兼容性。")


if __name__ == "__main__":
    main()
