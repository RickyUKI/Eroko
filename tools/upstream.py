"""按站点比较两个本地 Git 仓库。默认预览，只有 --base 和 --apply 同时指定才写入。"""
import argparse
import difflib
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile
import textwrap

ROOT = Path(__file__).resolve().parents[1]
DIR = Path("assets/sources")
INDEX = DIR / "index.json"


def git(repo, *args):
    # Read existing objects only, even for a partial clone.
    return subprocess.check_output(
        ["git", "--no-replace-objects", "-C", str(repo), *map(str, args)],
        env={**os.environ, "GIT_NO_LAZY_FETCH": "1", "GIT_TERMINAL_PROMPT": "0"},
    ).decode("utf-8")


def source(repo, commit, path):
    if not git(repo, "ls-tree", commit, "--", path).startswith(("100644 blob ", "100755 blob ")):
        raise ValueError(f"{commit} 中缺少普通文件 {path}")
    return git(repo, "cat-file", "blob", f"{commit}:{path}")


def local(path):
    target = ROOT / path
    if target.resolve() != target or not target.is_file() or target.stat().st_nlink != 1:
        raise ValueError(f"路径无效或存在符号链接、硬链接 {path}")
    return target.read_bytes().decode("utf-8")


def entry(index, key):
    rows = [row for row in index["sources"] if row["key"] == key]
    if len(rows) != 1 or rows[0]["file"] != f"{key}.js":
        raise ValueError(f"站点缺失、重复或文件名不匹配 {key}")
    return textwrap.indent(json.dumps(rows[0], ensure_ascii=False, indent=2), "    ") + "\n"


def version(row, script):
    value = json.loads(row)["version"]
    if (not re.fullmatch(r"(?:0|[1-9][0-9]*)(?:\.(?:0|[1-9][0-9]*)){2}", value)
            or any(int(n) > 2**63 - 1 for n in value.split("."))):
        raise ValueError(f"版本格式错误 {value}")
    declared = re.findall(r"""(?:^|[\s,{])["']?version["']?\s*:\s*["']([^"']+)["']""", script)
    if declared != [value]:
        raise ValueError("脚本版本与站点清单不一致，请手工核对")
    return tuple(map(int, value.split(".")))


def merge(name, here, base, incoming):
    if here == base or here == incoming:
        return incoming
    if base == incoming:
        return here
    with tempfile.TemporaryDirectory() as tmp:
        inputs = [Path(tmp) / label for label in ("local", "base", "upstream")]
        for path, data in zip(inputs, (here, base, incoming)):
            path.write_bytes(data.encode())
        try:
            return git(ROOT, "merge-file", "-p", *inputs)
        except subprocess.CalledProcessError as exc:
            raise ValueError(f"合并冲突 {name}，请去掉 --base 和 --apply 查看差异后人工合并") from exc


def preview(name, old, new):
    lines = difflib.unified_diff(old.splitlines(True), new.splitlines(True), "a/" + name, "b/" + name)
    for line in lines:
        print(line.replace("\x1b", "\\x1b"), end="" if line.endswith("\n") else "\n")


def plan(repo, commit, keys, base=None):
    for ref in [commit] + ([base] if base else []):
        if not re.fullmatch("[0-9a-f]{40}", ref) or git(repo, "cat-file", "-t", ref).strip() != "commit":
            raise ValueError("请指定本地已存在的完整 40 位上游提交 SHA")
    if base:
        git(repo, "merge-base", "--is-ancestor", base, commit)
    text = local(INDEX)
    original = text
    current = json.loads(text)
    upstream = json.loads(source(repo, commit, INDEX))
    before = json.loads(source(repo, base, INDEX)) if base else None
    if current["apiVersion"] != upstream["apiVersion"] or (base and before["apiVersion"] != current["apiVersion"]):
        raise ValueError("插件协议版本不同，请手工检查兼容性")
    changes = {}
    for key in dict.fromkeys(keys):
        if not re.fullmatch("[A-Za-z0-9_-]{1,100}", key) or key == "_app":
            raise ValueError(f"无效站点标识 {key}")
        path = DIR / (key + ".js")
        old, new = local(path), source(repo, commit, path)
        row, proposed = entry(current, key), entry(upstream, key)
        if base:
            new = merge(path, old, source(repo, base, path), new)
            proposed = merge(key, row, entry(before, key), proposed)
        if (new, proposed) == (old, row):
            print(f"{key} 无变化")
            continue
        preview(str(path), old, new)
        preview(f"{INDEX} ({key})", row, proposed)
        if not base:
            continue
        if version(proposed, new) <= version(row, old):
            raise ValueError(f"{key} 版本没有提高，请手工合并并同步提升脚本和清单版本")
        # Keep all other entries, order and global settings byte-for-byte.
        old_block = row.rstrip("\n")
        if text.count(old_block) != 1:
            raise ValueError(f"无法唯一定位 {key} 的清单项")
        text = text.replace(old_block, proposed.rstrip("\n"), 1)
        changes[path] = (old, new)
    if changes:
        json.loads(text)
        changes[INDEX] = (original, text)
    return changes


def replace(path, expected, text):
    target = ROOT / path
    with tempfile.NamedTemporaryFile(dir=target.parent, delete=False) as temp:
        pending = Path(temp.name)
    try:
        pending.write_bytes(text.encode())
        if local(path) != expected:
            raise ValueError(f"合并时文件已发生变化 {path}")
        pending.chmod(target.stat().st_mode & 0o777)
        os.replace(pending, target)
    finally:
        pending.unlink(missing_ok=True)


def apply(changes):
    for path, (old, _) in changes.items():
        if local(path) != old or source(ROOT, "HEAD", path) != old:
            raise ValueError(f"请先保存并提交已有改动 {path}")
        git(ROOT, "diff", "--cached", "--quiet", "--", path)
    done = []
    try:
        for path, (old, new) in changes.items():
            replace(path, old, new)
            done.append(path)
    except BaseException:
        for path in reversed(done):
            old, new = changes[path]
            replace(path, new, old)
        raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("repo", type=Path, help="上游本地 Git 仓库根目录")
    parser.add_argument("commit", help="要引入的上游完整提交 SHA")
    parser.add_argument("keys", nargs="+", help="指定一个或多个已有站点 key")
    parser.add_argument("--base", help="上次采用的上游完整提交 SHA，用于三方合并")
    parser.add_argument("--apply", action="store_true", help="写入已预览的无冲突变更")
    args = parser.parse_args()
    if args.apply and not args.base:
        parser.error("写入时需要指定 --base")
    try:
        changes = plan(args.repo.resolve(), args.commit, args.keys, args.base)
        if args.apply:
            apply(changes)
            print(f"已写入 {len(changes)} 个文件，未提交或发布")
    except (OSError, ValueError, KeyError, TypeError, subprocess.CalledProcessError) as exc:
        parser.error(str(exc))


if __name__ == "__main__":
    main()
