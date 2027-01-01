<p align="center">
  <img src="docs/images/eroko/cover.svg" width="100%" alt="Eroko · iPhone, iPad">
</p>

<p align="center" dir="ltr">
  <strong>简体中文</strong>&nbsp;·&nbsp;<a href="docs/i18n/zh-Hant/README.md">繁體中文</a>&nbsp;·&nbsp;<a href="docs/i18n/ja/README.md">日本語</a>&nbsp;·&nbsp;<a href="docs/i18n/ko/README.md">한국어</a> &emsp;
  <a href="docs/i18n/en/README.md">English</a>&nbsp;·&nbsp;<a href="docs/i18n/es/README.md">Español</a>&nbsp;·&nbsp;<a href="docs/i18n/ru/README.md">Русский</a>&nbsp;·&nbsp;<a href="docs/i18n/ar/README.md">العربية</a>
</p>

<h1 align="center">成人内容聚合 · 18+</h1>

Eroko 是一款适用于 iPhone 和 iPad 的开源成人内容聚合应用。你可以跨站搜索视频、图集、漫画、小说和音声，将收藏、订阅和阅读进度集中在一个书库。

<p align="center">
  <a href="https://github.com/RickyUKI/Eroko/releases/latest"><strong>下载&nbsp;IPA</strong></a> ·
  <a href="docs/PLATFORMS.md">安装指南</a> ·
  <a href="docs/SITES.md">站点目录</a> ·
  <a href="https://github.com/RickyUKI/Eroko/issues">反馈</a>
</p>

> 仅限年满 18 岁且达到当地法定成年年龄的用户。内容由第三方站点提供和托管，请遵守当地法律与站点规则。

<p align="center" dir="ltr">
  <a href="docs/images/eroko/library.png"><img src="docs/images/eroko/library.png" width="30%" alt="收藏书库"></a>&nbsp;&nbsp;
  <a href="docs/images/eroko/player.png"><img src="docs/images/eroko/player.png" width="30%" alt="音频播放"></a>&nbsp;&nbsp;
  <a href="docs/images/eroko/downloads.png"><img src="docs/images/eroko/downloads.png" width="30%" alt="离线下载"></a>
</p>
<p align="center"><sub>收藏书库　·　音频播放　·　离线下载<br>模拟器截图，使用本地示例内容</sub></p>

## 快速开始

**iPhone / iPad** · iOS 18+ / iPadOS 18+<br>
在[最新发布页](https://github.com/RickyUKI/Eroko/releases/latest)的 **Assets** 中下载未签名的 IPA，自行签名后安装。

也可将 [Eroko 官方软件源](https://raw.githubusercontent.com/RickyUKI/Eroko/app-source/source.json) 的链接复制到 Polaris、AltStore Classic 或 SideStore，在应用内查看和安装更新。

**iOS 17 · iPadOS 17 · macOS 14+**<br>
iOS 17 和 iPadOS 17 请下载 [0.12.3 的 IPA](https://github.com/RickyUKI/Eroko/releases/tag/v0.12.3)。Mac 用户请先切换到 [v0.12.3 源码](https://github.com/RickyUKI/Eroko/tree/v0.12.3)，再按[该版构建指南](https://github.com/RickyUKI/Eroko/blob/v0.12.3/docs/BUILD_APPLE.md#首次构建)在 Xcode 中选择 Mac 目标构建。

> 升级前请备份书库，覆盖安装时沿用原签名身份和应用标识。备份不含已下载的媒体文件。

## 主要功能

- **选择站点**　在「我的 → 站点管理」启用常用站点、调整顺序，或单独更新站点插件。
- **跨站搜索**　在「发现」按作品名、标签或编号搜索，也可以从排行榜打开作品详情和预览。
- **收藏与追更**　将跨站收藏分组，在「书库更新」查看新章节。支持下载的作品可离线浏览。
- **隐私设置**　在「我的」切换无痕模式。在「隐私与安全」中可开启模糊封面，并通过「屏幕隐私保护」选择仅隐藏内容或同时锁定应用。

## 常见问题

<details>
<summary><strong>更新站点需要重新安装应用吗？</strong></summary>

兼容当前版本的插件可在「站点管理 → 检查更新」中单独升级。核对来源和版本后再确认安装。站点、反搜和资料插件分别通过[独立分支](docs/EROKO.md#独立站点更新)发布，手动添加的站点仍使用原更新地址。使用 0.10.6 或更早版本时，请先升级应用。

</details>

<details>
<summary><strong>站点要求验证或登录怎么办？</strong></summary>

在站点提示旁点「去确认」，按原站网页提示完成验证。若网页已正常显示却没有自动返回，点「重新读取原内容」。需要登录时，在支持的站点选择「网页登录」。各站点的播放、订阅和下载能力见[站点目录](docs/SITES.md)。

</details>

<details>
<summary><strong>如何备份和恢复书库？</strong></summary>

在「我的 → 应用设置 → 存储空间 → 备份与恢复」导出或恢复 `.parkbak` 文件。恢复时会合并收藏与进度，并覆盖你选择恢复的设置。含站点账号或 Cookie 的备份必须加密。手动备份默认使用密码加密，自动备份使用本机密钥。

书库备份不含下载文件、AI 服务的 API 密钥或在线游戏存档。游戏内可单独导出 `localStorage` 数据，导出文件未加密，也不包含 `IndexedDB` 数据。

迁移后，已过期或绑定原设备的登录状态可能需要重新验证。请妥善保管未加密的备份，其中可能含有角色和聊天记录。升级应用不会加密旧文件。

</details>

<details>
<summary><strong>哪些数据会发送给第三方？</strong></summary>

图片反搜会将图片发送至你选择的服务。本地反搜记录未加密。手动登录时，密码和 Cookie 可能显示在屏幕上，请留意屏幕共享。

在线搜索联想默认关闭。开启后，站点可能在你提交搜索前收到输入内容。无痕模式会关闭在线联想，暂停自动检查订阅、书库和版本更新。

酒馆生成回复时，会将消息、聊天记录、角色设定、用户人格和匹配的世界书条目发送至你选择的 AI 服务，可能产生费用。无痕模式下仍会发送这些数据，但不会自动保存对话。

</details>

## 文档与开源

[版本记录](https://github.com/RickyUKI/Eroko/releases) · [构建指南](docs/BUILD_APPLE.md) · [插件接口](docs/SOURCE_API.md) · [日志](docs/DIAGNOSTICS.md) · [下载源码](https://github.com/RickyUKI/Eroko/archive/refs/heads/main.zip)

Eroko 基于 [twobirdsfly 的原项目](README.upstream.md)重构，由 [RickyUKI](https://github.com/RickyUKI) 独立维护。感谢原作者和所有贡献者。

[AGPL-3.0-only](LICENSE) · [修改声明](NOTICE.md) · [第三方许可](docs/licenses/README.md) · [素材署名](docs/media/CREDITS.md)
