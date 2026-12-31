"""Build the Eroko AltSource from the latest stable GitHub release. Read-only by default."""

import argparse
import base64
import hashlib
import json
import os
import plistlib
import re
import subprocess
import tempfile
import zipfile
from pathlib import Path

REPO = "RickyUKI/Eroko"
PROJECT = f"https://github.com/{REPO}"
RAW = f"https://raw.githubusercontent.com/{REPO}"
BRANCH = "app-source"
SOURCE = f"{RAW}/{BRANCH}/source.json"
CONTENTS = f"repos/{REPO}/contents/source.json"
BUNDLE = "app.eroko.reader"
ICON = f"{RAW}/main/clients/apple/App/Assets.xcassets/AppIcon.appiconset/Icon-App-1024x1024@1x.png"
SUBTITLE = "成人内容聚合与管理 · 18+"
DESCRIPTION = (
    "Eroko 是一款适用于 iPhone 和 iPad 的开源成人内容聚合应用。"
    "跨站搜索视频、图集、漫画、小说和音声，在同一书库管理收藏、订阅和阅读进度。"
    "仅限年满 18 岁且达到当地法定成年年龄的用户使用。内容由第三方站点提供和托管。"
)


def version_key(version):
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", version):
        raise ValueError("Expected a stable X.Y.Z version")
    return tuple(map(int, version.split(".")))


def release_assets(release):
    tag = release["tag_name"]
    if release["draft"] or release["prerelease"] or not tag.startswith("v") or not release["published_at"]:
        raise ValueError("Expected a published stable release")
    version = tag[1:]
    version_key(version)
    assets = {a["name"]: a for a in release["assets"] if a["state"] == "uploaded"}
    packages = [name for name in assets if name.lower().endswith(".ipa")]
    if len(packages) != 1:
        raise ValueError("Expected one uploaded IPA")
    name = packages[0]
    if not re.fullmatch(rf"Eroko-{re.escape(version)}(?:-[0-9]+-ios-arm64-unsigned)?\.ipa", name):
        raise ValueError("IPA filename does not match the release")
    # Prefer the matching basename. Older releases used a double suffix or a shared file.
    candidates = (Path(name).with_suffix(".sha256").name, name + ".sha256", "SHA256.txt")
    checksum = next((candidate for candidate in candidates if candidate in assets), None)
    if checksum is None:
        raise ValueError("Release checksum is missing")
    for filename in (name, checksum):
        if assets[filename]["browser_download_url"] != f"{PROJECT}/releases/download/{tag}/{filename}":
            raise ValueError("Unexpected asset URL")
    return assets[name], checksum


def inspect_ipa(ipa, checksum, asset, version):
    with ipa.open("rb") as source:
        digest = hashlib.file_digest(source, "sha256").hexdigest()
    if ipa.stat().st_size != asset["size"] or asset.get("digest") not in (None, "sha256:" + digest):
        raise ValueError("GitHub asset size or digest mismatch")
    entries = re.findall(r"^([a-fA-F0-9]{64})[ \t]+\*?(.+)$", checksum, re.MULTILINE)
    if [value.lower() for value, name in entries if name == ipa.name] != [digest]:
        raise ValueError("IPA checksum mismatch")
    with zipfile.ZipFile(ipa) as archive:
        names = archive.namelist()
        main = [n for n in names if re.fullmatch(r"Payload/[^/]+\.app/Info.plist", n)]
        if len(main) != 1 or archive.testzip():
            raise ValueError("Invalid IPA contents")
        if any(".appex/" in n or n.endswith("/embedded.mobileprovision") for n in names):
            raise ValueError("Review permissions before publishing extensions or provisioned builds")
        info = plistlib.loads(archive.read(main[0]))
    if info["CFBundleIdentifier"] != BUNDLE or info["CFBundleShortVersionString"] != version:
        raise ValueError("Bundle identifier or app version mismatch")
    build = info["CFBundleVersion"]
    if not build.isdecimal() or ipa.name not in (
        f"Eroko-{version}.ipa", f"Eroko-{version}-{build}-ios-arm64-unsigned.ipa"
    ):
        raise ValueError("Invalid build number")
    privacy = {k: v for k, v in info.items() if k.endswith("UsageDescription")}
    return digest, info["MinimumOSVersion"], privacy


def release_notes(release):
    return re.sub(r"^#+[ \t]+", "", release.get("body") or "", flags=re.MULTILINE).strip()


def build_source(release, directory, previous=None):
    asset, checksum = release_assets(release)
    version = release["tag_name"][1:]
    digest, minimum, privacy = inspect_ipa(
        directory / asset["name"], (directory / checksum).read_text(encoding="utf-8"), asset, version
    )
    notes = release_notes(release)
    latest = {
        "version": version, "date": release["published_at"], "localizedDescription": notes,
        "downloadURL": asset["browser_download_url"], "size": asset["size"], "sha256": digest,
        "minOSVersion": minimum,
    }
    history = []
    if previous is not None:
        old, = previous["apps"]
        if old["bundleIdentifier"] != BUNDLE:
            raise ValueError("Unexpected application in prior source")
        history = [v for v in old["versions"] if v["version"] != version]
        if any(version_key(v["version"]) >= version_key(version) for v in history):
            raise ValueError("Refusing to roll back the source")
    return {
        "name": "Eroko 官方源", "identifier": "app.eroko.source", "sourceURL": SOURCE,
        "subtitle": SUBTITLE, "description": DESCRIPTION, "website": PROJECT,
        "iconURL": ICON, "tintColor": "#5649CA", "nsfw": True,
        "apps": [{
            "name": "Eroko", "bundleIdentifier": BUNDLE, "developerName": "RickyUKI",
            "subtitle": SUBTITLE, "localizedDescription": DESCRIPTION, "iconURL": ICON,
            "category": "entertainment", "repoUrl": PROJECT,
            "appPermissions": {"entitlements": [], "privacy": privacy},
            "versions": [latest, *history],
            # Legacy clients and Polaris read these fields before versions[0].
            "version": version, "versionDate": latest["date"], "versionDescription": notes,
            "downloadURL": latest["downloadURL"], "size": latest["size"],
        }],
        "news": [],
    }


def gh_api(endpoint, payload=None):
    command = ["gh", "api", endpoint]
    if payload is not None:
        command += ["--method", "PUT", "--input", "-"]
    return json.loads(subprocess.check_output(
        command, input=json.dumps(payload).encode() if payload is not None else None
    ))


def sync(publish=False):
    release = gh_api(f"repos/{REPO}/releases/latest")
    asset, checksum = release_assets(release)
    current = gh_api(f"{CONTENTS}?ref={BRANCH}") if publish else None
    prior = base64.b64decode(current["content"]) if current else None
    previous = json.loads(prior) if prior else None
    # A daily check should not count as a new IPA download.
    if previous and os.getenv("GITHUB_EVENT_NAME") == "schedule":
        latest = previous["apps"][0]["versions"][0]
        if (asset.get("digest") == "sha256:" + latest["sha256"]
                and latest["version"] == release["tag_name"][1:]
                and latest["date"] == release["published_at"]
                and latest["downloadURL"] == asset["browser_download_url"]
                and latest["localizedDescription"] == release_notes(release)):
            print("No new stable release")
            return
    with tempfile.TemporaryDirectory() as folder:
        subprocess.run([
            "gh", "release", "download", release["tag_name"], "--repo", REPO, "--dir", folder,
            "--pattern", asset["name"], "--pattern", checksum,
        ], check=True)
        source = build_source(release, Path(folder), previous)
    data = (json.dumps(source, ensure_ascii=False, indent=2) + "\n").encode()
    if not publish:
        print(data.decode(), end="")
    elif data == prior:
        print("Source is up to date:", release["tag_name"])
    else:
        # GitHub rejects the write if the source changed since we read it.
        result = gh_api(CONTENTS, {
            "message": "Update Eroko app source for " + release["tag_name"],
            "branch": BRANCH, "sha": current["sha"], "content": base64.b64encode(data).decode(),
        })
        print("Source updated:", result["commit"]["html_url"])


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--publish", action="store_true", help="Update app-source/source.json on GitHub")
    sync(parser.parse_args().publish)
