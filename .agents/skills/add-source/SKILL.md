---
name: add-source
description: 新增或大改 Eroko 站点插件（assets/sources/*.js）。在用户要求接入新站点、补充浏览、搜索或播放能力，或重写插件时使用。
---

# 新增站点插件

协议细节以 `docs/SOURCE_API.md` 为准。

## 1. 先调查，再声明

- 通过真实请求确认站点能力：首页有哪些入口（推荐 / 排行 / 热门 / 最新）、分页方式（页号还是游标）、搜索接口、详情结构、图片或视频地址、是否需要登录、Cloudflare 或年龄确认。
- 核对登录、网页验证、跳转与会话要求。需要用户确认时使用现有的 Apple 站点验证流程，验证后复查原始业务请求。详见 `docs/SOURCE_API.md`。
- 按内容行为选择 `type`，按站点分类选择 `category`。可用值见[类型与分类](../../../docs/SOURCE_API.md#类型与分类)。
- `defaultFeed` 按 **推荐 > 排行榜 > 热门** 选择，只有原站未提供上述入口时才使用最新或其他有效栏目。不得写没有验证过的接口。
- 中国大陆可能需要代理的站点声明 `network.vpnHint: true`。
- `domains` 只写站点自己的可注册域名；图片 CDN、媒体域名分别放进 `imageNetwork` / `media`，不要为了省事扩大 `domains`。

## 2. 编写插件

- 新建 `assets/sources/<key>.js`，`key` 只用 `[A-Za-z0-9_-]`，文件名必须是 `<key>.js`。参考能力相近的现有插件。优先依据正文边界、稳定标识和媒体配置解析；修改共享模板时验证受影响的站点及已知的新旧结构。
- 站点规则写在插件里，Swift 和 Rust 仅处理通用能力。
- 按协议声明 `network.mode`、`network.origin` 和必要的 `network.confirmation`。保留登录、年龄确认和访问控制边界。不得自动执行登录、付费或回复操作。
- 所有界面文案（名称、说明、标签名、选项、提示、错误）用简体中文原文。只属于本插件的词写进 manifest 的 `i18n` 块（`zh-Hant`、`ja`、`ko`、`en`、`es`、`ru`、`ar` 七种），通用词（排序、最新、热门…）直接复用应用的翻译。占位符写法必须一致。
- 错误用 `Park.error(code, '中文模板 {name}', { params: { name } })`，不要把变量拼进消息字符串。
- 混合类型的站点给每个作品填写 `mediaKind`；小说和游戏作品总是填写。
- 不在 ID、封面地址或游标里放凭据；日志只用 `this.log({ code, host, transport, reason })`。

## 3. 登记

- 在 `assets/sources/index.json` 登记 `key`、`name`、`version`、`minAppVersion`、`type`、`category`、`file` 和 `description`。版本及最低本体版本与脚本声明保持一致。
- 修改已有插件时，同时提高脚本里的 `version` 和 `index.json` 中的版本（补丁位 +1）。插件版本与应用版本分开，不要动 `pubspec.yaml`。
- 新增站点或变更站点能力时，更新 `docs/SITES.md` 及其七份译文。协议有变化时同步更新 `docs/SOURCE_API.md` 及其译文。

## 4. 验证

- 按 [站点验证指引](../verify-source/SKILL.md)实测首页、分页、搜索、详情、封面及声明的章节或媒体。封面需要实际解码。
- 需要网页确认的站点，在隔离的 Apple 设备会话中确认原请求能在验证完成后返回实际内容。Node 请求成功不能代替设备实测，缺少设备时注明未验证。
- 在仓库根目录运行 `node tools/publish.mjs` 做离线检查，另按 [回归检查](../../../tests/README.md)验证受影响范围。
- 有条件时在模拟器上实际打开一次站点页、详情和阅读/播放。
- 完成说明里列出验证证据，以及没有验证到的部分（例如需要登录的功能）。

## 不要做

- 不要关闭 TLS 校验、放宽跨域重定向限制或共享 Cookie 来“修好”请求。
- 不要伪造推荐/排行接口或用空结果掩盖解析失败。
- 测试脚本只放在根目录 `test/`，不提交。
