"""Local Eroko release retention. No GitHub writes. All deletion paths are derived here."""

import hashlib
import json
import os
import plistlib
import re
import shutil
import stat
import subprocess
import tempfile
import zipfile
from dataclasses import dataclass, field
from pathlib import Path

if __package__:
    from . import release_caches, update_app_source as feed
else:
    import release_caches
    import update_app_source as feed

ROOT = Path(__file__).resolve().parents[1]
VERSION = r"[0-9]+\.[0-9]+\.[0-9]+"
PROTECTED = (".dsym", ".dsym.zip", ".dwarf", ".bcsymbolmap", ".xcarchive", ".xcresult",
             ".parkbak", ".bak", ".backup", ".pem", ".p12", ".keychain-db", ".mobileprovision",
             ".log", ".crash", ".ips", ".ipa", ".sha256", ".zip")
MB, GB = 1000**2, 1000**3
NO_RECEIPT = object()


def require(ok, reason):
    if not ok:
        raise RuntimeError(reason)


def run(root, *command):
    return subprocess.check_output(command, cwd=root, text=True, stderr=subprocess.PIPE, timeout=120).strip()


def sha(path):
    with path.open("rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def clean_path(path):
    require(path.is_absolute() and ".." not in path.parts and path.resolve(strict=True) == path,
            f"{path.name} 路径无效或经过符号链接")


def fingerprint(path, *, content=False):
    stamp, proof = fingerprints(path, content=content)
    return (proof, stamp[1]) if content else stamp


def fingerprints(path, *, content):
    """Take the deletion stamp and optional compatible receipt in one traversal."""
    clean_path(path)
    device = path.stat().st_dev
    todo = [path]
    stamp = hashlib.sha256()
    proof = hashlib.sha256() if content else None
    size = 0
    while todo:
        entry = todo.pop()
        s = entry.lstat()
        name = entry.name.lower()
        is_dir = stat.S_ISDIR(s.st_mode)
        require(s.st_dev == device and (is_dir or stat.S_ISREG(s.st_mode)),
                "含符号链接、挂载点或特殊文件")
        if entry != path or is_dir:
            # park-storage's source module is ordinary tracked Rust code.
            if entry.relative_to(path).as_posix() == "native/park-storage/src/backup":
                name = "backup-module"
            require(not name.endswith(PROTECTED) and name not in {
                ".git", ".gh", ".ssh", ".aws", ".env", "credentials", "credentials.toml",
                "backup", "backups", "archive", "archives", "previous", "secrets", "sessions"
            } and not name.startswith(("backup-", "previous-")), "含备份、符号或其他受保护文件")
        if is_dir:
            todo.extend(sorted(entry.iterdir(), reverse=True))
        else:
            require(s.st_nlink == 1, "有目录外的硬链接，保留")
            size += s.st_blocks * 512
        data = (str(entry.relative_to(path)), s.st_mode, s.st_size, s.st_dev, s.st_ino, s.st_mtime_ns)
        # Receipts keep their original format. The transient deletion check also
        # detects a same-length edit with the original modification time restored.
        stamp.update(repr((*data, s.st_ctime_ns)).encode())
        if proof is not None:
            proof.update(repr(data).encode())
            if not is_dir:
                proof.update(sha(entry).encode())
    return (stamp.hexdigest(), size), proof.hexdigest() if proof is not None else None


@dataclass(frozen=True)
class Version:
    name: str
    build: str

    @classmethod
    def read(cls, text):
        m = re.search(rf"^version:\s*({VERSION})\+([0-9]+)\s*$", text, re.M)
        require(m, "无法确定版本和构建号")
        return cls(*m.groups())

    def folder(self, root):
        return root / "test" / ("release" + self.build)

    def inputs(self, root):
        base = self.folder(root)
        app, project = base / "upgrade/Eroko.app", base / "sim-project"
        if not app.exists() and not project.exists():
            legacy = root / "test" / ("upgrade" + self.build)
            app = legacy / "derived-signed-sim/Build/Products/Debug-iphonesimulator/Eroko.app"
            project = legacy / "opt-sim/clients/apple"
        return app, project


def tagged(root, version):
    feed.version_key(version)
    tag = "v" + version
    actual = Version.read(run(root, "git", "show", tag + ":pubspec.yaml"))
    require(actual.name == version, f"{tag} 对应源码版本不符")
    return actual


def ipa_identity(ipa, version):
    with zipfile.ZipFile(ipa) as archive:
        main = [n for n in archive.namelist() if re.fullmatch(r"Payload/[^/]+\.app/Info.plist", n)]
        require(main == ["Payload/Eroko.app/Info.plist"] and
                "Payload/Eroko.app/Eroko" in archive.namelist(), "安装包结构不符")
        info = plistlib.loads(archive.read(main[0]))
        require((info["CFBundleIdentifier"], info["CFBundleShortVersionString"], info["CFBundleVersion"])
                == (feed.BUNDLE, version.name, version.build), "安装包身份或构建号不符")


def package_path(root, version):
    ipa = version.folder(root) / "dist" / f"Eroko-{version.name}.ipa"
    if not ipa.parent.exists() and not ipa.parent.is_symlink():
        ipa = root / "test/distribution" / f"Eroko-{version.name}-{version.build}-ios-arm64-unsigned.ipa"
    return ipa


def package(root, version):
    ipa = package_path(root, version)
    sidecar = ipa.with_suffix(".sha256")
    for p in (ipa, sidecar):
        clean_path(p)
    ipa_identity(ipa, version)
    digest, _, _ = feed.inspect_ipa(ipa, sidecar.read_text(), {"size": ipa.stat().st_size}, version.name)
    return digest


def check_files(folder, names):
    for name in names:
        file = folder / name
        clean_path(file)
        require(file.is_file() and file.stat().st_size > 0, f"缺少依赖 {name}")


def check_app(app, version):
    check_files(app, ["Info.plist", "Eroko", "ParkSources/index.json", "ParkSources/park_polyfills.js"])
    info = plistlib.loads((app / "Info.plist").read_bytes())
    require((info["CFBundleIdentifier"], info["CFBundleShortVersionString"], info["CFBundleVersion"])
            == (feed.BUNDLE, version.name, version.build), f"{version.name} 升级输入的应用身份不符")


def check_project(project, platforms):
    check_files(project, ["Sources/ParkCore/park_ffi.swift", "Generated/ParkSources/index.json",
                          "Generated/ParkSources/park_polyfills.js"])
    for platform in platforms:
        check_files(project / "Generated/park_ffiFFI.xcframework" / platform,
                    ["libpark_ffi.a", "Headers/module.modulemap", "Headers/park_ffiFFI.h"])


def dependencies(root):
    check_files(root, ["Cargo.lock", "tools/package_apple.sh", "tools/build_apple_core.py",
                       "clients/apple/Eroko.xcodeproj/project.pbxproj", "clients/apple/Eroko.xcconfig"])
    apple = root / "clients/apple"
    # Release and Debug share this literal setting. Never infer the targets from
    # the slices on disk, since a missing slice is exactly what we must detect.
    config = (apple / "Eroko.xcconfig").read_text()
    declarations = [line.split("//", 1)[0].strip() for line in config.splitlines()
                    if re.match(r"\s*SUPPORTED_PLATFORMS\b", line)]
    require(len(declarations) == 1 and re.fullmatch(r"SUPPORTED_PLATFORMS\s*=\s*[a-z ]+", declarations[0]),
            "无法确认 Eroko.xcconfig 的 SUPPORTED_PLATFORMS")
    targets = set(declarations[0].split("=")[1].split())
    ios = {"iphoneos", "iphonesimulator"}
    require(targets in (ios, ios | {"macosx"}), "打包平台必须包含 iOS 真机和模拟器，且仅支持附加 macOS")
    platforms = ["ios-arm64", "ios-arm64-simulator"]
    if "macosx" in targets:
        platforms.append("macos-arm64")
    check_project(apple, platforms)
    run(root, "cargo", "metadata", "--locked", "--offline", "--format-version", "1")
    run(root, "xcrun", "--sdk", "iphoneos", "--show-sdk-path")


def relative(root, path):
    return str(path.relative_to(root))


def evidence(root, current, previous, digest, *, planning_inputs=None):
    # Paths always come from the versions. Cleanup planning only needs to pin
    # them. Before any deletion we recompute every digest independently.
    inputs = {}
    for v in (previous, current):
        app, project = v.inputs(root)
        check_app(app, v)
        check_project(project, ["ios-arm64-simulator"])
        for p in (app, project):
            key = relative(root, p)
            if planning_inputs is None:
                inputs[key] = fingerprint(p, content=True)[0]
            else:
                require(key in planning_inputs, "升级输入未登记")
                inputs[key] = planning_inputs[key]
    script = current.folder(root) / "upgrade/check.sh"
    clean_path(script)
    return {"version": current.name, "build": current.build, "from": previous.name,
            "from_build": previous.build, "sha256": digest, "inputs": inputs,
            "runner": sha(script), "commit": run(root, "git", "rev-parse", "HEAD"),
            "from_commit": run(root, "git", "rev-parse", "v" + previous.name + "^{commit}")}


def receipt(v, root):
    return v.folder(root) / "upgrade-passed.json"


def read_receipt(root, version):
    p = receipt(version, root)
    clean_path(p)
    data = json.loads(p.read_text())
    require(data["version"] == version.name and data["build"] == version.build,
            "升级测试记录与目标版本不符")
    return data


def retained_origin(root, previous, older):
    """Find the old app and project still required to replay the previous upgrade."""
    if not older:
        return {}
    if receipt(previous, root).exists():
        prior = read_receipt(root, previous)
        require(prior["from"] in older, "上一版的升级起点无法核实")
        source = tagged(root, prior["from"])
        require(prior["from_build"] == source.build, "上一版升级起点的构建号不符")
        inputs = prior["inputs"]
    else:
        # Legacy release scripts name the exact old simulator project and app.
        env = previous.folder(root) / "upgrade/env.sh"
        clean_path(env)
        text = env.read_text()
        source = tagged(root, older[0])
        app, project = source.inputs(root)
        for key, p in (("old", project), ("oldapp", app)):
            require(f'{key}="$SOURCE/{relative(root, p)}"' in text.splitlines(),
                    "旧版升级依赖尚未登记")
        inputs = None
    app, project = source.inputs(root)
    check_app(app, source)
    check_project(project, ["ios-arm64-simulator"])
    stamps = {relative(root, p): fingerprint(p, content=True)[0] for p in (app, project)}
    if inputs is not None:
        require(all(inputs.get(k) == v for k, v in stamps.items()), "上一版的升级起点已变化")
    return stamps


def record_upgrade(root, current, previous):
    """Run the reviewed, version-local test driver, never a command supplied by release metadata."""
    directory = current.folder(root)
    target = receipt(current, root)
    script = directory / "upgrade/check.sh"
    clean_path(directory)
    if target.exists() or target.is_symlink():
        clean_path(target)
        target.unlink()  # A failed rerun must never leave a valid pass marker.
    clean_path(script)
    digest = package(root, current)
    require(script.stat().st_size > 0, "缺少升级测试内容")
    before = evidence(root, current, previous, digest)
    before_tests = {}
    for ipa in (directory / "test-ipas").glob("*.ipa"):
        if ipa.resolve() == ipa and ipa.is_file():
            before_tests[ipa.name] = sha(ipa)
    env = dict(os.environ, EROKO_FROM_VERSION=previous.name, EROKO_TO_VERSION=current.name,
               EROKO_OLD_APP=str(previous.inputs(root)[0]), EROKO_NEW_APP=str(current.inputs(root)[0]))
    subprocess.run(["bash", "-e", "-o", "pipefail", str(script)], cwd=root, env=env, check=True)
    require(before == evidence(root, current, previous, package(root, current)), "升级验证过程中输入发生变化")
    before["extra"] = {}
    before["preserve"] = []
    before["test_ipas"] = before_tests
    # Bind only regenerable per-build outputs to this upgrade. No scratch path from
    # the JSON is ever used for discovery or for choosing a deletion target.
    before["scratch"] = {}
    before["cache_refs"] = release_caches.build_references(root)
    for path, kind in release_caches.release_scratch(root, directory):
        for part in release_caches.apple_parts(path, kind):
            try:
                before["scratch"][relative(root, part)] = fingerprint(part, content=True)[0]
            except (OSError, RuntimeError) as exc:
                before["preserve"].append(f"{relative(root, part)} 保留，{message(exc)}")
    for p in (directory / "snapshot", directory / "upgrade/fixture", *staging_apps(root, current)):
        if p.exists():
            try:
                before["extra"][relative(root, p)] = fingerprint(p, content=True)[0]
            except (OSError, RuntimeError) as exc:
                before["preserve"].append(f"{relative(root, p)} 保留，{message(exc)}")
    with tempfile.NamedTemporaryFile("w", dir=directory, delete=False) as f:
        json.dump(before, f)
    os.replace(f.name, target)


def staging_apps(root, current):
    base = current.folder(root)
    return [folder / "Payload/Eroko.app" for folder in
            (base / "final", base / "official", root / "test/apple-payload")]


@dataclass
class Report:
    current: str = "未核实"
    kept: list = field(default_factory=list)
    rotated: list = field(default_factory=list)
    totals: dict = field(default_factory=dict)
    issues: list = field(default_factory=list)
    checks: dict = field(default_factory=lambda: dict.fromkeys(
        ("正式发布与线上 IPA 校验", "上一版升级测试", "升级测试输入完整性", "打包依赖完整性"), "未验证"))
    caches: int | None = None
    managed: int = 0
    external: int = 0
    free: int | None = None
    status: str = "未清理"

    def measure_caches(self, caches):
        self.caches = sum(c.size for c in caches)
        self.managed = sum(c.size for c in caches if c.kind)
        self.external = sum(c.size for c in caches if not c.kind and c.note == release_caches.REFERENCED)

    def render(self):
        def amount(b):
            if b is None:
                return "未测量"
            return f"{b / GB:.2f} GB" if abs(b) >= GB else f"{b / MB:.2f} MB"
        rows = [("当前正式版本", self.current), ("执行状态", self.status),
                ("保留升级测试版本", "、".join(self.kept) or "未核实"),
                ("已淘汰测试版本", "、".join(self.rotated) or "无")]
        rows += [(label, amount(self.totals.get(label, 0))) for label in
                 ("清理临时构建文件", "清理重复安装包", "清理历史测试和快照", "清理过期缓存")]
        if self.caches is not None:
            rows += [("已登记的共享缓存", amount(self.managed)), ("当前环境引用的外部缓存", amount(self.external)),
                     ("其他缓存及保留文件", amount(self.caches - self.managed - self.external))]
        rows += [("清理后缓存总量", amount(self.caches)), ("磁盘可用空间净变化", amount(self.free)),
                 *self.checks.items(), ("保留例外", "；".join(dict.fromkeys(self.issues)) or "无")]
        return "\n".join(["| 检查项目 | 结果 |", "| --- | --- |"] +
                         [f"| {key} | {str(value).replace('|', '｜').replace(chr(10), ' ')} |" for key, value in rows])


def busy_paths():
    # A transient lsof warning can outlive a process or mount point. Retry
    # the complete inventory once. Never trust a partial scan or suppress warnings.
    for _ in range(2):
        names = run(ROOT, "ps", "-A", "-o", "comm=").splitlines()
        require(names and not any(Path(n.strip()).name in {"xcodebuild", "xctest", "swift-build",
                "swift-test", "swiftc", "swift-frontend", "cargo", "rustc", "codesign", "altool"}
                for n in names), "有构建、签名或测试任务运行，或无法核实进程")
        result = subprocess.run(["lsof", "-nP", "-F0n"], capture_output=True, timeout=90, check=True)
        if not result.stderr.strip():
            break
    else:
        raise RuntimeError("不能完整确认目录占用")
    fields = (s.lstrip(b"\n") for s in result.stdout.split(b"\x00"))
    paths = {Path(os.fsdecode(s[1:])) for s in fields if s.startswith(b"n/")}
    require(paths, "未读取到进程文件列表")
    return paths


def blocked(path, pins):
    return any(path.is_relative_to(ref) or ref.is_relative_to(path) for ref in pins)


def check_targets(entries, pins, opened):
    # Large one-time migrations can have hundreds of leaves. Index open files
    # once rather than scanning the process list again for every leaf.
    targets = {p for p, _, _ in entries}
    occupied = targets.intersection(opened)
    if any(p.is_dir() for p in targets):
        for item in opened:
            occupied.update(targets.intersection(item.parents))
    for path, stamp, _ in entries:
        require(not blocked(path, pins) and path not in occupied,
                "目标在用或仍有依赖")
        require(fingerprint(path) == stamp, "目标在检查后发生变化")


def remove_checked(entries, pins, cache, root, opened):
    check_targets(entries, pins, opened)
    if cache:
        require(cache.unchanged(root), "缓存标记变化或恢复主用")
    for path, _, _ in entries:
        clean_path(path)
        if path.is_dir():
            require(shutil.rmtree.avoids_symlink_attacks, "系统不支持安全删除目录")
            shutil.rmtree(path)
        else:
            path.unlink()


def message(exc):
    # Avoid emitting command arguments, signed URLs, arbitrary log output or local home paths.
    if isinstance(exc, RuntimeError):
        return str(exc)
    if isinstance(exc, FileNotFoundError):
        return f"缺少 {Path(exc.filename or '文件').name}"
    if isinstance(exc, subprocess.CalledProcessError):
        return f"{Path(exc.cmd[0]).name} 未通过检查"
    return f"无法可靠核实（{type(exc).__name__}）"


def checksum(ipa):
    for suffix in (ipa.with_suffix(".sha256"), ipa.with_suffix(".ipa.sha256"), ipa.parent / "SHA256.txt"):
        if suffix.exists() or suffix.is_symlink():
            stamps = {p: fingerprint(p) for p in (ipa, suffix)}
            text = suffix.read_text().strip()
            require(re.fullmatch(r"[a-fA-F0-9]{64}[ \t]+\*?" + re.escape(ipa.name), text),
                    "校验文件缺失、包含其他文件或文件名不一致")
            digest = sha(ipa)
            require(digest == text[:64].lower(), "本地安装包和校验文件不一致")
            return stamps, digest
    raise RuntimeError("缺少配套校验文件")


def archived_snapshot(root, version, path):
    # Only delete a raw source export if every file is recoverable from the release commit.
    files = {}
    for record in run(root, "git", "ls-tree", "-rz", "v" + version.name).split("\0"):
        if record:
            meta, name = record.split("\t", 1)
            files[name] = meta.split()[2]
    for file in path.rglob("*"):
        if file.is_file():
            data = file.read_bytes()
            blob = hashlib.sha1(b"blob " + str(len(data)).encode() + b"\0" + data).hexdigest()
            require(files.get(relative(path, file)) == blob, "源码快照存在未归档改动")


def inventory(root, report):
    caches = release_caches.scan(root)
    report.measure_caches(caches)
    notes = {}
    for c in caches:
        if c.note:
            notes[c.note] = notes.get(c.note, 0) + 1
    report.issues.extend(f"{n} 处{note}" for note, n in notes.items())
    if report.caches > release_caches.LIMIT:
        report.issues.append("清理前编译缓存超过 30 GB，已检查冗余，保留主用和未确认的缓存")
    return caches


class Cleanup:
    def __init__(self, root, remote, report, *, apply=False, outputs=False):
        self.root, self.remote, self.report = root, remote, report
        self.apply, self.outputs = apply, outputs
        self.pins = {Path(os.environ[n]).resolve() for n in release_caches.ENV_PATHS if os.getenv(n)}
        self.groups = []
        self.verified = {}

    def group(self, label, paths, *, rotation=None, cache=None, expected=NO_RECEIPT, verified=None):
        require(expected is NO_RECEIPT or isinstance(expected, dict), "缺少有效的文件登记")
        # Take a fresh identity after the ownership checks. Only accept known local outputs.
        entries = []
        for p in paths:
            require(not blocked(p, self.pins), f"{p.name} 仍是升级或构建依赖")
            require(p.is_relative_to(self.root / "test") and p != self.root / "test"
                    or self.outputs and p.parent.parent == self.root.parent
                    and re.fullmatch(rf"Eroko-{VERSION}-[0-9]+", p.parent.name),
                    "目标不在本地发布目录")
            stamp, proof = fingerprints(p, content=expected is not NO_RECEIPT)
            if verified is not None:
                require(verified.get(p) == stamp, "核验期间本地安装包或校验文件已变化")
            if expected is not NO_RECEIPT:
                require(expected.get(relative(self.root, p)) == proof,
                        f"{p.name} 未登记或升级验证后已有变更")
            entries.append((p, stamp, stamp[1]))
        if entries:
            self.groups.append((label, entries, rotation, cache))

    def verify(self, version):
        if version not in self.verified:
            try:
                self.verified[version] = self.remote.verify(version)
            except RuntimeError:
                self.verified[version] = None
        result = self.verified[version]
        require(result is not None, f"{version} 无法下载或校验，保留本地文件")
        return result

    def packages(self, versions):
        test = self.root / "test"
        folders = [test / "distribution"]
        for base in test.glob("release[0-9]*"):
            if re.fullmatch(r"release[0-9]+", base.name):
                folders.extend((base / "dist", base / "returned"))
        if self.outputs:
            require(self.root.name == "Eroko-GitHub" and self.root.parent.name == "outputs",
                    "无法确认项目外的 outputs 归属")
            folders.extend(p for p in self.root.parent.glob("Eroko-*")
                           if re.fullmatch(rf"Eroko-{VERSION}-[0-9]+", p.name))
        for folder in folders:
            if folder.is_symlink() or (folder.exists() and folder.resolve() != folder):
                self.report.issues.append(f"{folder.name} 是链接，已跳过")
                continue
            if not folder.is_dir():
                continue
            for ipa in sorted(folder.glob("Eroko-*.ipa")):
                match = re.fullmatch(rf"Eroko-({VERSION})(?:-([0-9]+)-ios-arm64-unsigned)?\.ipa", ipa.name)
                if not match:
                    self.report.issues.append(f"{ipa.name} 未登记为测试包")
                    continue
                v, number = match.groups()
                if folder.name != "returned" and v in versions[:2]:
                    continue
                try:
                    clean_path(ipa)
                    require(v in versions, "没有对应正式发布记录")
                    pair, local_digest = checksum(ipa)
                    digest, build = self.verify(v)
                    require(local_digest == digest and (not number or number == build), "与线上 IPA 不一致")
                    if folder.name in ("dist", "returned"):
                        require(folder.parent.name == "release" + build, "本地发布目录与构建号不符")
                    if folder.parent == self.root.parent:
                        require(folder.name == f"Eroko-{v}-{build}", "外部目录与构建号不符")
                    self.group("清理重复安装包", pair.keys(), verified=pair)
                except Exception as exc:
                    self.report.issues.append(f"{ipa.name} 保留，{message(exc)}")

    def disposable(self, current, record):
        base = current.folder(self.root)
        # Staging apps must be from this build. A newer test is never removed on a retry.
        for app in staging_apps(self.root, current):
            if app.exists():
                try:
                    clean_path(app)
                    check_app(app, current)
                    self.group("清理临时构建文件", [app], expected=record["extra"])
                except Exception as exc:
                    self.report.issues.append(f"{app.parent.parent.name} 保留，{message(exc)}")
        directory = base / "test-ipas"
        if directory.is_dir():
            clean_path(directory)
            for ipa in directory.glob("*.ipa"):
                try:
                    clean_path(ipa)
                    require(re.fullmatch(rf"Eroko-{re.escape(current.name)}-[a-zA-Z][\w.-]*\.ipa", ipa.name),
                            "测试包命名或版本不符")
                    pair, digest = checksum(ipa)
                    require(digest != self.verified[current.name][0], "内容是正式 IPA")
                    require(record.get("test_ipas", {}).get(ipa.name) == digest, "测试包未登记或已变化")
                    ipa_identity(ipa, current)
                    self.group("清理重复安装包", pair.keys(), verified=pair)
                except Exception as exc:
                    self.report.issues.append(f"{ipa.name} 保留，{message(exc)}")

    def rotate(self, versions):
        # Paths come only from local tagged build numbers, never from the JSON receipt.
        for name in versions[2:]:
            try:
                v = tagged(self.root, name)
                folder = v.folder(self.root)
                targets = [*v.inputs(self.root), folder / "snapshot", folder / "upgrade/fixture"]
                paths = [p for p in targets if p.exists()]
                if not paths:
                    continue
                inputs = [p for p in paths if blocked(p, self.pins)]
                if inputs:
                    self.report.issues.append(f"{name} 仍需作为升级起点，保留必要输入")
                paths = [p for p in paths if p not in inputs]
                if not paths:
                    continue
                if receipt(v, self.root).exists():
                    record = read_receipt(self.root, v)
                    stamps = {**record["inputs"], **record["extra"]}
                else:
                    # A newer upgrade may have registered a legacy build as its starting point.
                    newer = tagged(self.root, versions[versions.index(name) - 1])
                    record = read_receipt(self.root, newer)
                    require((record["from"], record["from_build"]) == (name, v.build),
                            "升级起点未登记")
                    stamps = record["inputs"]
                snapshot = folder / "snapshot"
                if snapshot in paths:
                    fingerprint(snapshot)  # Reject links before reading any snapshot files.
                    archived_snapshot(self.root, v, snapshot)
                self.group("清理历史测试和快照", paths, rotation=None if inputs else name, expected=stamps)
            except Exception as exc:
                self.report.issues.append(f"{name} 历史环境保留，{message(exc)}")

    def cache_groups(self, current, record):
        # Preserve logs, apps, dSYMs and package checkouts even when one part is disposable.
        stamps = record.get("scratch", {})
        if stamps:
            for path, kind in release_caches.release_scratch(self.root, current.folder(self.root)):
                try:
                    self.group("清理临时构建文件", release_caches.apple_parts(path, kind), expected=stamps)
                except (OSError, RuntimeError) as exc:
                    self.report.issues.append(f"{path.name} 保留，{message(exc)}")
        for c in inventory(self.root, self.report):
            if not c.reason:
                continue
            try:
                require(c.path.parent == self.root / "test/build-caches", "缓存不在受控目录")
                require(c.unchanged(self.root), "缓存已恢复使用或标记变化")
                if c.kind in ("xcode", "swiftpm"):
                    self.group("清理过期缓存", release_caches.apple_parts(c.path, c.kind), cache=c)
                else:
                    self.group("清理过期缓存", [c.path], cache=c)
            except Exception as exc:
                self.report.issues.append(f"{c.path.name} 保留，{message(exc)}")

    def execute(self, versions, current, previous):
        report = self.report
        report.current = versions[0]
        report.kept = versions[:2]
        require(len(versions) >= 2 and current.name == versions[0] and previous.name == versions[1],
                "当前版本或上一个正式版本不匹配")
        require(tagged(self.root, current.name) == current, "本地标签与当前构建不匹配")
        report.checks["正式发布与线上 IPA 校验"] = "未通过"
        digest = package(self.root, current)
        require(self.remote.verify(current.name) == (digest, current.build), "线上 IPA 与本地正式包不一致")
        self.verified[current.name] = (digest, current.build)
        report.checks["正式发布与线上 IPA 校验"] = "通过"
        report.checks["上一版升级测试"] = "未通过"
        record = read_receipt(self.root, current)
        require((record["sha256"], record["from"], record["from_build"]) ==
                (digest, previous.name, previous.build), "升级测试未通过或输入版本、安装包已变更")
        expected = evidence(self.root, current, previous, digest,
                            planning_inputs=record["inputs"] if self.apply else None)
        require(all(record.get(k) == v for k, v in expected.items()), "升级输入、提交或测试脚本已变化")
        if not self.apply:
            report.checks["上一版升级测试"] = "通过"
            report.checks["升级测试输入完整性"] = "通过"
        report.issues.extend(record.get("preserve", []))
        report.checks["打包依赖完整性"] = "未通过"
        dependencies(self.root)
        report.checks["打包依赖完整性"] = "通过"
        require(not run(self.root, "git", "ls-files", "--", "test"), "test 下存在 Git 跟踪的文件")
        self.pins.update(self.root / k for k in expected["inputs"])
        self.pins.update(release_caches.protected_references(self.root, record.get("cache_refs", [])))
        self.packages(versions)
        self.disposable(current, record)
        origin = None
        try:
            origin = retained_origin(self.root, previous, versions[2:])
        except Exception as exc:
            report.issues.append(f"保留历史测试和快照，{message(exc)}")
        if origin is not None:
            self.pins.update(self.root / k for k in origin)
            self.rotate(versions)
            self.cache_groups(current, record)
        else:
            inventory(self.root, report)
            report.issues.append("升级起点未核实，跳过缓存清理")
        if not self.apply:
            report.status = "仅预览，未删除"
            opened = busy_paths()
            for label, entries, _, _ in self.groups:
                try:
                    check_targets(entries, self.pins, opened)
                except Exception as exc:
                    report.issues.append(f"{entries[0][0].name} 保留，{message(exc)}")
                    continue
                report.issues.append(f"候选 {label} {sum(i[2] for i in entries)/MB:.2f} MB "
                                     f"{entries[0][0].parent.name}/{entries[0][0].name}")
            return
        require(self.remote.versions() == versions, "发布列表已变化")
        require(read_receipt(self.root, current) == record, "升级测试记录在清理前已变化")
        require(evidence(self.root, current, previous, package(self.root, current)) == expected,
                "清理前安装包或升级输入发生变化")
        report.checks["上一版升级测试"] = "通过"
        report.checks["升级测试输入完整性"] = "通过"
        if origin:
            require(origin == retained_origin(self.root, previous, versions[2:]), "升级起点在清理前已变化")
        dependencies(self.root)
        before = shutil.disk_usage(self.root).free
        opened = busy_paths()
        report.status = "已执行"
        for index, (label, entries, version, cache) in enumerate(self.groups):
            # The first scan is also the global preflight. A later group must
            # never reuse a process inventory from before the previous deletion.
            if index:
                try:
                    opened = busy_paths()
                except Exception as exc:
                    report.status = "已中止清理"
                    report.issues.append(f"跳过剩余目标，{message(exc)}")
                    break
            try:
                remove_checked(entries, self.pins, cache, self.root, opened)
                report.totals[label] = report.totals.get(label, 0) + sum(e[2] for e in entries)
                if version:
                    report.rotated.append(version)
            except Exception as exc:
                report.issues.append(f"{entries[0][0].name} 未完成，{message(exc)}")
        report.free = shutil.disk_usage(self.root).free - before
        report.measure_caches(release_caches.scan(self.root))
        report.checks["升级测试输入完整性"] = "清理后复查未通过"
        require(evidence(self.root, current, previous, package(self.root, current)) == expected,
                "清理后安装包或升级输入发生变化")
        if origin:
            require(origin == retained_origin(self.root, previous, versions[2:]), "升级起点在清理后已变化")
        report.checks["升级测试输入完整性"] = "通过"
        report.checks["打包依赖完整性"] = "清理后复查未通过"
        dependencies(self.root)
        report.checks["打包依赖完整性"] = "通过"
