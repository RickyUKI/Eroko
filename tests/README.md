# Eroko 回归检查

在仓库根目录执行。临时脚本、演示数据、日志和构建产物放入 Git 忽略的 `test/`，本目录只保留可复用的回归测试。

## 站点与上游合并

首次运行或依赖锁文件变化后，用 `npm ci --prefix tools/source-runner` 安装测试依赖。以下命令使用本地样例、现有插件和临时 Git 仓库，不推送远端分支。

```sh
node tools/check_localizations.mjs
node --test tests/*.mjs
node tools/publish.mjs
python3 -B -m unittest discover -s tests -p 'test_*.py'
```

- 站点测试检查解析、封面、会话和更新清单等行为。发布检查按站点、反搜和资料生成候选索引。合并测试检查站点选择、冲突与写入回滚。
- 修改脚本时，同步递增脚本与清单版本，复核受同一模板影响的插件。涉及登录、原站验证、媒体或分页的改动还要在隔离环境验证相应路径，记录未验证的部分。
- 如需独立发布，另按[站点维护指南](../docs/UPSTREAM.md#独立发布站点)核对远端状态。仅更新客户端时保留现有站点分支。

## Apple 客户端与核心

先按 [Apple 开发指南](../docs/BUILD_APPLE.md#首次构建)生成 Swift 绑定、库和站点资源。在 Mac 上运行以下检查，并按需执行 [Rust 核心与引擎回归](../docs/NEXT.md#回归命令)。

```sh
python3 -B tests/check_eroko_models.py
xcrun swift test --package-path clients/apple
```

使用 Xcode 验证受影响的 Apple 目标。涉及迁移时，在隔离的模拟器中先安装旧版，写入示例收藏、阅读进度和下载，再覆盖升级并重新启动。核对书库、历史、站点顺序和启用状态，按需验证备份恢复。模拟器结果与真机结果分开记录。
