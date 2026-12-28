# 仓库工作指引

## 按任务查阅

- 先阅读[开发说明](docs/DEVELOPMENT.md)，核对[Apple 工程与构建](docs/BUILD_APPLE.md)和[回归检查](tests/README.md)。按站点合并和独立发布见[站点维护指南](docs/UPSTREAM.md)。
- 修改界面前先读[公共设计准则](docs/DESIGN.md)，iPhone、iPad 另见 [iOS 设计准则](docs/design/IOS.md)。
- 插件字段、方法和权限见[插件协议](docs/SOURCE_API.md)。新增或大改插件使用[新增站点技能](.agents/skills/add-source/SKILL.md)，实测使用[验证技能](.agents/skills/verify-source/SKILL.md)，发布前使用[发布检查技能](.agents/skills/release-check/SKILL.md)。

## 修改边界

- 修改前检查工作区，保留已有改动。迁移应保全账号、站点会话、书库、进度、配置和下载；备份范围以开发说明为准。
- 站点业务规则放在 `assets/sources/`，通用网络、缓存、图片处理与隔离能力放在框架。保留 TLS 校验、源隔离、跨域重定向限制及 Cookie 分区。
- 自动诊断只记录 [Apple 诊断实现](clients/apple/Sources/ParkCore/RuntimeDiagnostics.swift)允许的字段和枚举值。示例使用演示数据。临时脚本和验证产物放在 Git 忽略的根目录 `test/`。凭据、会话、备份和原始日志不得进入仓库或发布附件。
- 修改插件时同步脚本和清单版本，核对共享模板影响的所有插件。界面文案使用目标端的本地化接口并同步八语言键和占位符。站点内容与用户输入保留原文。

## 文档与验证

- README 服务于下载、上手和了解风险；平台限制、部署和站点能力写入对应专题。契约和构建流程写入工程文档，agent 的操作顺序写入技能。已有译本同步受影响的事实和链接。
- 根据改动选择验证。报告复现条件、改动后的结果和未验证范围。文档变更检查相对链接、锚点、表格、代码块及 `git diff --check`。提交、打标签、推送和发布遵守当前任务的授权范围。
