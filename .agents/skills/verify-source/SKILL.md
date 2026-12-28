---
name: verify-source
description: 在修改或发布 Eroko 站点插件、排查站点故障时，验证首页、分页、搜索、详情、封面解码及声明的章节、视频、正文或游戏资源。
---

# 验证站点插件

按插件实际声明选择验证路径。记录可复现的输入、业务结果和受限条件。离线校验只验证清单与脚本；收到 HTTP 200 后还要检查实际内容。

## 准备

在独立的 Apple 模拟器或设备环境中验证。遵守原站的登录、年龄与访问要求，保留正常的网页确认流程。

```sh
npm ci --prefix 'tools/source-runner'
```

验证脚本放在被忽略的 `test/` 下（例如 `test/verify_source.mjs`），不提交。脚本基于共享运行时：

```js
import { loadSource } from '../tools/source-runner/host.mjs';
const { manifest, call } = await loadSource('<key>.js');
const page1 = await call('feed', manifest.defaultFeed, { page: 1, options: {} });
```

普通浏览站点按声明验证以下入口。独立排行榜验证榜单和条目，反搜使用可公开上传的演示图片验证候选及续载，资料插件验证搜索、详情及声明的磁链能力。未声明的方法记为不适用。

1. **首页**：`feed(defaultFeed, { page: 1 })` 有结果。
2. **第二页**：`hasNext` 为真时用 `page: 2`（游标站点传回 `cursor`），结果不能和第一页完全相同。
3. **搜索**：用首页某个作品标题里的词搜索，有结果。没有搜索接口的站点不声明 `search`。
4. **详情**：`detail(id, preview)` 返回标题、章节或单章 ID。
5. **封面**：按 `manifest.imageHeaders` 下载图片，对匹配 `imageDecrypt` 的响应先按声明解密，再用图像解码器读取完整像素数据，记录格式与尺寸。
6. **内容**：
   - 漫画/图集：`chapter()` 有页面，第一页图片能解码（`token` 页先调 `resolveImage`；`transform` 表示需要还原的切条图）。
   - 视频：声明 `videos` 时调用 `videos(id, episodeId)`，检查返回的媒体能否在目标播放器开始播放。若环境只能探测 MP4 文件头或 HLS 清单，分别记录探测结果和实播未验证。仅支持原站播放时检查原站入口。
   - 小说：`textChapter()` 的 `paragraphs` 非空。
   - 游戏：`gameResources()` 返回资源和渠道；不要调用 `resolveGameResource` 之外的写操作，也不要触发回复解锁。

## 解读结果

- `CLOUDFLARE`、`CONFIRM_REQUIRED` 或返回网页确认内容时，按 `docs/SOURCE_API.md` 核对插件声明。Node 无法完成浏览器确认，转到 Apple 客户端复核。
- 网页确认结束后复核原请求。站点规则改在插件，通用问题改在框架。保留 TLS 校验、域名限制和会话隔离。
- 使用无预置验证 Cookie 的独立会话测试从列表进入详情、阅读或播放。保留只读重试和写操作不重放限制，不自动执行登录、付费或回复。
- 缺少设备时记录已检查的规则、失败步骤和仍需设备验证的行为。
- `LOGIN_REQUIRED`：需要账号的功能，记录为未验证；不要使用或索要用户的真实账号。
- `NETWORK` / 超时：先确认是不是需要代理（`network.vpnHint`），换网络重试一次再下结论。
- 若能复现解析失败、第二页重复或图片无法解码，记录最小复现与预期结果。任务包含修复时更新插件和清单版本，并重跑失败的步骤。

## 汇报

用表格列出每个站点每一步的结果和关键数据（条数、图片格式与尺寸、媒体类型），并单独列出没有验证到的步骤和原因。

遇到站点验证时记录设备、验证类型、用户确认后的原业务请求结果。失败时说明根因、修复和复验结果，未解决时说明具体阻塞。
