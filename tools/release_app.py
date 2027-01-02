"""Local final step for Eroko App releases. Inventory is the default; only publish writes to GitHub."""

import argparse
import fcntl
import os
import sys

if __package__:
    from . import release_cleanup as local
    from .release_assets import GitHub
else:
    import release_cleanup as local
    from release_assets import GitHub


def workflow(action, root, remote, report, *, outputs=False):
    if action == "inventory":
        caches = local.inventory(root, report)
        report.status = "本地盘点，未删除"
        for cache in caches:
            if cache.reason:
                report.issues.append(f"{cache.path.name} 候选，{cache.reason}")
        return
    current = local.Version.read((root / "pubspec.yaml").read_text())
    versions = remote.versions()
    local.require(versions, "没有可确认的上一正式版本")
    report.current = versions[0]
    report.kept = versions[:2]
    published = current.name == versions[0]
    if action in ("check-upgrade", "publish"):
        local.require(published or local.feed.version_key(current.name) > local.feed.version_key(versions[0]),
                      "无法为历史版本执行发布流程")
        if published:
            local.require(len(versions) > 1, "无法确认升级起点")
        previous = local.tagged(root, versions[int(published)])
        if action == "check-upgrade":
            local.record_upgrade(root, current, previous)
            report.checks["上一版升级测试"] = "通过"
            report.checks["升级测试输入完整性"] = "通过"
            report.status = f"已记录 {previous.name} → {current.name} 升级验证，未发布、未清理"
            return
        local.require(not published, "已正式发布，请使用 finish 复核")
        commit = local.run(root, "git", "rev-parse", "v" + current.name + "^{commit}")
        local.require(commit == local.run(root, "git", "rev-parse", "HEAD")
                      and local.run(root, "git", "branch", "--show-current") == "main"
                      and not local.run(root, "git", "status", "--porcelain"),
                      "请在干净的 main 分支上发布对应标签")
        local.require(local.tagged(root, current.name) == current, "标签与构建号不符")
        digest = local.package(root, current)
        proof = local.read_receipt(root, current)
        expected = local.evidence(root, current, previous, digest)
        local.require(all(proof.get(k) == v for k, v in expected.items()), "升级验证记录已失效")
        local.dependencies(root)
        remote.verify_bundled_sources(root, local.package_path(root, current))
        report.checks["内置插件与官方更新源"] = "通过"
        remote.publish(current.name, expected=(digest, current.build), expected_commit=commit)
        report.current = current.name
        report.kept = [current.name, previous.name]
        report.status = "GitHub 已发布，清理前校验未完成"
        versions = remote.versions()
        local.require(versions[:2] == [current.name, previous.name], "发布顺序已变化或线上状态尚未同步")
    local.require(action in ("publish", "finish", "preview") and len(versions) >= 2
                  and versions[0] == current.name, "只能处理当前已正式发布的 App 版本")
    previous = local.tagged(root, versions[1])
    local.require(remote.tag_commit(current.name) == local.run(root, "git", "rev-parse",
                  "v" + current.name + "^{commit}") == local.run(root, "git", "rev-parse", "HEAD"),
                  "请在与线上正式标签一致的发布提交上执行")
    local.Cleanup(root, remote, report, apply=action != "preview", outputs=outputs).execute(
        versions, current, previous)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("action", nargs="?", default="inventory",
                        choices=["inventory", "check-upgrade", "preview", "publish", "finish"])
    parser.add_argument("--include-outputs", action="store_true",
                        help="Also verify older formal IPA copies in adjacent outputs/Eroko-version-build")
    options = parser.parse_args(argv)
    root = local.ROOT
    report = local.Report()
    lock = None
    try:
        if options.action != "inventory":
            local.clean_path(root / "test")
            lock = os.open(root / "test", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        workflow(options.action, root, GitHub(), report, outputs=options.include_outputs)
        return 0
    except Exception as exc:
        report.issues.append(local.message(exc))
        if report.caches is None:
            try:
                local.inventory(root, report)
            except Exception as error:
                report.issues.append(local.message(error))
        return 1
    finally:
        if lock is not None:
            os.close(lock)
        print(report.render())


if __name__ == "__main__":
    sys.exit(main())
