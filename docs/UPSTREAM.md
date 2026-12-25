# 按站点合并上游更新

在 Eroko 根目录运行，使用 Python 3 和 Git。工具只读取本机已有的 Git 对象，不拉取远程仓库，不运行上游 JavaScript，也不会提交或发布。

## 先查看差异

以下示例假定同级目录有 [Hentai-Park](https://github.com/twobirdsfly/Hentai-Park) 的本地副本。先核对其来源和版本，再固定目标提交。站点标识取自 [内置清单](../assets/sources/index.json) 的 `key`。

```sh
UPSTREAM=../Hentai-Park
TARGET=$(git -C "$UPSTREAM" rev-parse HEAD)
python3 tools/upstream.py "$UPSTREAM" "$TARGET" yandere myfans
```

默认只展示所选脚本和对应清单项的差异。清单的全局设置、其他站点、应用核心及工具均不在合并范围。新增或删除站点需要另行审查。

## 选择性合并

只有知道该站点上次采用的上游提交时，才设置 `BASE` 为对应的 40 位 SHA。它必须是目标提交的祖先。如果两个站点的基线不同，请分别运行。首批站点包含 Eroko 定制，无法确认共同基线时请走下方的手工流程。

```sh
python3 tools/upstream.py "$UPSTREAM" "$TARGET" yandere --base "$BASE"
python3 tools/upstream.py "$UPSTREAM" "$TARGET" yandere --base "$BASE" --apply
git diff -- assets/sources/yandere.js assets/sources/index.json
```

第一行预览三方合并结果。确认差异后再执行第二行。工具只写入当前工作区，保留不冲突的本地改动。脚本或清单存在未提交修改、合并冲突、版本未提升、脚本版本与清单不一致时，整批停止。

## 手工合并和复核

遇到冲突或上游版本落后时，重新运行只读差异命令，对照上游实现，仅移植所需修复。保留 Eroko 的默认排序、站点权限与域名限制，按需同步模板，并将脚本和清单中的版本一同提升到高于已发布的值。

审阅请求域名、权限、登录处理和依赖后再运行仓库的发布校验和站点回归。可用下列命令验证合并工具。

```sh
python3 -B -m unittest discover -s tests -p test_upstream.py
```

建议在合并提交说明中记录站点标识和已采用的上游 SHA，方便下一次复核。

## 独立发布站点

[站点源码](../assets/sources)和清单随客户端在 `main` 维护。[三个发布分支](EROKO.md#独立站点更新)各自只保存 `index.json`。发布前在完整的 Git 克隆中安装 Node.js 22 或更高版本和 Python 3。按需执行 `npm ci --prefix tools/source-runner` 安装站点测试依赖。

1. 检查改动涉及的域名、权限和最低兼容版本。修改脚本时，同时递增脚本和清单中的版本，并复核生成模板。执行下面的离线检查，另行实测改动过的站点。
2. 审阅改动并合入 Eroko 的 `main`，推送至 `origin`。只更新站点时无需改动 `pubspec.yaml` 或创建客户端 Release。
3. 在与远端一致、没有未提交改动的 `main` 执行发布命令。需要 Eroko 仓库写权限。

### 离线检查

```sh
node --test tests/*.mjs
python3 -B -m unittest discover -s tests -p 'test_upstream.py'
node tools/publish.mjs
```

### 发布命令

```sh
node tools/publish.mjs --publish
```

脚本比较远端现有索引，拒绝降版、同版本替换脚本、意外删站和跨频道迁移。未改动的插件保留原来的下载地址。所有有变化的分支一次推送，任一分支失败则全部停止。只改客户端时，重新执行发布命令不会改变索引。

发布后核对分支索引，确认下载的脚本与目标版本的 SHA-256 一致。需要回退时将可用的脚本和清单一起提升至更高版本，复核后重新发布。
