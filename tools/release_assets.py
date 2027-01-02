"""Verify Eroko releases on GitHub. Only GitHub.publish changes remote state."""

import hashlib
import http.client
import json
import plistlib
import re
import subprocess
import tempfile
import zipfile
from datetime import datetime
from functools import wraps
from pathlib import Path
from urllib.error import URLError
from urllib.request import urlopen

if __package__:
    from . import update_app_source as feed
else:
    import update_app_source as feed

API = f"repos/{feed.REPO}"
VERSION = re.compile(r"v([0-9]+\.[0-9]+\.[0-9]+)")


def _check(condition, message):
    if not condition:
        raise RuntimeError(message)


def _guard(function):
    @wraps(function)
    def guarded(*args, **kwargs):
        try:
            return function(*args, **kwargs)
        except RuntimeError:
            raise
        except Exception as exc:
            # Never include HTTP headers, signed URLs or command output in the report.
            raise RuntimeError(f"GitHub {function.__name__} 检查失败（{type(exc).__name__}）") from None
    return guarded


def _api(endpoint, *options, output=None):
    command = ["gh", "api", "--hostname", "github.com", f"{API}/{endpoint}", *options]
    result = subprocess.run(command, check=True, stdout=output or subprocess.PIPE,
                            stderr=subprocess.PIPE, timeout=180)
    if output is None:
        return json.loads(result.stdout)


def _tag(version):
    _check(isinstance(version, str) and ".".join(map(str, feed.version_key(version))) == version,
           "无效的正式版本号")
    return "v" + version


def _identifier(obj):
    value = obj["id"]
    _check(type(value) is int and value > 0, "无效的 GitHub 对象编号")
    return value


def _releases():
    pages = _api("releases?per_page=100", "--paginate", "--slurp")
    _check(pages and all(isinstance(page, list) for page in pages), "发布列表不完整")
    return [release for page in pages for release in page]


def _versions(releases):
    versions = {}
    for item in releases:
        match = VERSION.fullmatch(item["tag_name"])
        if not match or item["draft"] or item["prerelease"]:
            continue
        if not any(a["name"].startswith("Eroko-") and a["name"].endswith(".ipa")
                   for a in item["assets"]):
            continue
        version = match[1]
        date = datetime.fromisoformat(item["published_at"])
        _check(date.tzinfo and version not in versions, "发布记录重复或缺少时区")
        versions[version] = (date, _identifier(item))
    return sorted(versions, key=versions.get, reverse=True)


def _draft_key(item):
    # Download counters can change during verification. Content and IDs must not.
    fields = ("id", "tag_name", "target_commitish", "draft", "prerelease", "name", "body", "updated_at")
    asset_fields = ("id", "name", "size", "state", "digest", "updated_at")
    return (tuple(item.get(k) for k in fields),
            {a["id"]: tuple(a.get(k) for k in asset_fields) for a in item["assets"]})


def _download(asset, path, draft):
    _check(type(asset["size"]) is int and asset["size"] > 0, "无效的附件大小")
    if draft:
        # Draft URLs use temporary untagged-* paths. Address assets by immutable ID.
        with path.open("xb") as output:
            _api(f"releases/assets/{_identifier(asset)}", "-H", "Accept: application/octet-stream",
                 output=output)
    else:
        # Verify public availability without GitHub credentials.
        url = asset["browser_download_url"]
        try:
            with urlopen(url, timeout=90) as response:
                _check(response.geturl().startswith("https://"), "附件跳转到非 HTTPS 链接")
                # Read one byte beyond the declared length to catch oversized
                # responses, including streams that return short reads.
                remaining = asset["size"] + 1
                with path.open("xb") as output:
                    while remaining > 0:
                        chunk = response.read(min(remaining, 1024 * 1024))
                        if not chunk:
                            break
                        output.write(chunk)
                        remaining -= len(chunk)
        except URLError:
            # A Python built against a removed OpenSSL library has no HTTPS handler.
            # Never retry a certificate error or a failed HTTP response via another client.
            if hasattr(http.client, "HTTPSConnection"):
                raise
            with path.open("xb") as output:
                subprocess.run(["/usr/bin/curl", "-q", "--fail", "--silent", "--location",
                                "--proto", "=https", "--proto-redir", "=https", "--max-filesize",
                                str(asset["size"]), "--", url], stdout=output, stderr=subprocess.PIPE,
                               timeout=90, check=True)
    _check(path.stat().st_size == asset["size"], f"{path.name} 下载大小不符")
    if path.suffix != ".ipa" and asset.get("digest"):
        with path.open("rb") as source:
            digest = hashlib.file_digest(source, "sha256").hexdigest()
        _check("sha256:" + digest == asset["digest"],
               "校验文件摘要不符")


def _verify(item, version, *, draft=False):
    _check(item["tag_name"] == _tag(version) and item["draft"] is draft and item["prerelease"] is False,
           "GitHub 发布类型或版本不符")
    assets = {a["name"]: a for a in item["assets"]}
    _check(len(assets) == len(item["assets"]), "附件重名")
    if draft:
        packages = [name for name in assets if re.fullmatch(
            rf"Eroko-{re.escape(version)}(?:-[0-9]+-ios-arm64-unsigned)?\.ipa", name)]
        _check(len(packages) == 1, "草稿需要一份对应版本的 IPA")
        ipa = assets[packages[0]]
        checksum = Path(ipa["name"]).with_suffix(".sha256").name
        _check(set(assets) == {ipa["name"], checksum} and all(
            a["state"] == "uploaded" for a in assets.values()), "草稿附件或上传状态不符")
    else:
        try:
            ipa, checksum = feed.release_assets(item)
        except ValueError as exc:
            raise RuntimeError(f"{version} 线上附件名称、地址或校验文件不符合要求") from exc
    with tempfile.TemporaryDirectory(prefix="eroko-verify-") as directory:
        package = Path(directory) / ipa["name"]
        sidecar = Path(directory) / checksum
        _download(assets[checksum], sidecar, draft)
        _download(ipa, package, draft)
        try:
            digest, _, _ = feed.inspect_ipa(package, sidecar.read_text(encoding="utf-8"), ipa, version)
        except ValueError as exc:
            raise RuntimeError(f"{version} 安装包的 SHA-256、版本或内容校验未通过") from exc
        with zipfile.ZipFile(package) as archive:
            main = next(n for n in archive.namelist() if re.fullmatch(r"Payload/[^/]+\.app/Info.plist", n))
            build = plistlib.loads(archive.read(main))["CFBundleVersion"]
        return digest, build


class GitHub:
    @_guard
    def verify_bundled_sources(self, root: Path, ipa: Path):
        """Check the release candidate without downloading or executing remote scripts."""
        contract = json.loads((root / "assets/public-contract.json").read_bytes())
        host = feed.version_key(re.search(r"^plugin_host_version:\s*([0-9.]+)\s*$",
                                         (root / "pubspec.yaml").read_text(), re.M)[1])
        directory = root / "assets/sources"
        prefix = "Payload/Eroko.app/ParkSources/"
        bundled = {}
        with zipfile.ZipFile(ipa) as archive:
            raw = archive.read(prefix + "index.json")
            _check(raw == (directory / "index.json").read_bytes(), "IPA 内置站点清单与发布源码不一致")
            index = json.loads(raw)
            api = contract["sourceProtocol"]["apiVersion"]
            _check(index["apiVersion"] == api and index["sources"], "IPA 内置站点清单无效")
            for row in index["sources"]:
                key, name = row["key"], row["file"]
                _check(re.fullmatch(r"[\w-]+", key, re.ASCII) and name == key + ".js" and key not in bundled,
                       "内置插件路径或标识无效")
                data = archive.read(prefix + name)
                _check(data and data == (directory / name).read_bytes(), f"{key} 内置脚本与发布源码不一致")
                _check(feed.version_key(row["minAppVersion"]) <= host, f"{key} 需要更高版本的插件宿主")
                bundled[key] = feed.version_key(row["version"]), hashlib.sha256(data).hexdigest()

        # The current app may contain an approved new plugin or a higher version
        # that is about to ship. Do not replace it with bytes from the network.
        seen = set()
        for channel in contract["officialRepositories"]["channels"]:
            remote = _api(f"contents/index.json?ref={channel}", "-H", "Accept: application/vnd.github.raw+json")
            _check(remote["apiVersion"] == api and remote["sources"], f"{channel} 更新索引无效")
            for row in remote["sources"]:
                key = row["key"]
                _check(key not in seen, f"官方更新索引重复列出 {key}")
                seen.add(key)
                if row["apiVersion"] != api or feed.version_key(row["minAppVersion"]) > host:
                    continue
                _check(key in bundled, f"IPA 缺少兼容的官方插件 {key}")
                local, digest = bundled[key]
                latest = feed.version_key(row["version"])
                _check(local >= latest, f"IPA 内置的 {key} 低于官方更新源版本")
                _check(local != latest or digest == row["sha256"].lower(), f"{key} 同版本脚本校验值不一致")

    @_guard
    def versions(self) -> list[str]:
        return _versions(_releases())

    @_guard
    def verify(self, version: str) -> tuple[str, str]:
        return _verify(_api(f"releases/tags/{_tag(version)}"), version)

    @_guard
    def tag_commit(self, version: str) -> str:
        obj = _api(f"git/ref/tags/{_tag(version)}")["object"]
        for _ in range(8):
            _check(re.fullmatch("[0-9a-f]{40}", obj["sha"]), "无效的 Git 对象 ID")
            if obj["type"] == "commit":
                return obj["sha"]
            _check(obj["type"] == "tag", "发布标签没有指向提交")
            obj = _api("git/tags/" + obj["sha"])["object"]
        raise RuntimeError("发布标签嵌套层数过多")

    @_guard
    def publish(self, version: str, *, expected=None, expected_commit=None):
        """Promote only the verified existing draft; never create a release or a tag."""
        tag = _tag(version)
        releases = _releases()
        _check(all(feed.version_key(version) > feed.version_key(v) for v in _versions(releases)),
               "版本号必须高于已发布的正式版")
        drafts = [r for r in releases if r["tag_name"] == tag]
        _check(len(drafts) == 1 and drafts[0]["draft"] is True, "未找到唯一对应的发布草稿")
        draft = drafts[0]
        endpoint = f"releases/{_identifier(draft)}"
        commit = self.tag_commit(version)
        _check(expected_commit in (None, commit) and draft["target_commitish"] in (commit, "main"),
               "草稿目标或标签与待发布提交不一致")
        result = _verify(draft, version, draft=True)
        _check(expected in (None, result), "草稿与本地安装包不一致")
        # Recheck after downloading; never PATCH a replacement draft with the same tag.
        _check(_draft_key(_api(endpoint)) == _draft_key(draft) and self.tag_commit(version) == commit,
               "核验期间发布草稿或标签发生了变化")
        published = _api(endpoint, "--method", "PATCH", "-F", "draft=false", "-f", "make_latest=true")
        _check(published["id"] == draft["id"] and published["tag_name"] == tag
               and published["draft"] is False and published["prerelease"] is False
               and published["published_at"], "无法确认正式发布结果")
