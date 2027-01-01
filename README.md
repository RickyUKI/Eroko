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
  <a href="https://github.com/RickyUKI/Eroko/releases/download/v0.12.4/Eroko-0.12.4.ipa"><strong>下载&nbsp;IPA&nbsp;0.12.4</strong></a> ·
  <a href="https://github.com/RickyUKI/Eroko/releases/download/v0.12.4/Eroko-0.12.4.sha256">SHA-256</a> ·
  <a href="https://github.com/RickyUKI/Eroko/releases/tag/v0.12.4">更新说明</a><br>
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

在「我的 → 应用设置 → 关于 → 检查软件更新」查看新版本。点「下载 IPA」，校验通过后即可保存或分享安装包。

也可将 [Eroko 官方软件源](https://raw.githubusercontent.com/RickyUKI/Eroko/app-source/source.json) 的链接复制到 Polaris、AltStore Classic 或 SideStore，在应用内查看和安装更新。

> 升级前请备份书库，覆盖安装时沿用原签名身份和应用标识。备份不含已下载的媒体文件。

<details>
<summary><strong>iOS 17 · iPadOS 17 · macOS 14+</strong></summary>

iOS 17 和 iPadOS 17 请下载 [0.12.3 的 IPA](https://github.com/RickyUKI/Eroko/releases/tag/v0.12.3)。Mac 用户请先切换到 [v0.12.3 源码](https://github.com/RickyUKI/Eroko/tree/v0.12.3)，再按[该版构建指南](https://github.com/RickyUKI/Eroko/blob/v0.12.3/docs/BUILD_APPLE.md#首次构建)在 Xcode 中选择 Mac 目标构建。

</details>

## 主要功能

- **选择站点**　在「我的 → 站点管理」启用常用站点、调整顺序，或单独更新站点插件。
- **跨站搜索**　在「发现」按作品名、标签或编号搜索，也可以从排行榜打开作品详情和预览。
- **收藏与追更**　将跨站收藏分组，在「收藏 → 书库更新」查看新章节。支持下载的作品可离线浏览。
- **订阅**　在「发现 → 订阅」关注频道、创作者或关键词。支持的订阅类型因站点而异。
- **外观**　在「我的 → 应用设置 → 外观」切换浅色或深色模式、预览强调色，也可以重新选择「跟随系统」。
- **隐私设置**　在「我的」切换无痕模式。在「隐私与安全」中可开启模糊封面，并通过「屏幕隐私保护」选择仅隐藏内容或同时锁定应用。此功能不会阻止普通截图。

## 常见问题

<details>
<summary><strong>更新站点需要重新安装应用吗？</strong></summary>

兼容当前版本的插件可在「站点管理 → 检查更新」中单独升级。核对来源和版本后再确认安装。站点、反搜和资料插件分别通过[独立分支](docs/EROKO.md#独立站点更新)发布，手动添加的站点仍使用原更新地址。使用 0.10.6 或更早版本时，请先升级应用。

0.12.4 内置 86 个常规站点插件、8 个图片反搜插件和 9 个资料及排行榜插件。

</details>

<details>
<summary><strong>站点要求验证或登录怎么办？</strong></summary>

**网页验证**　点「去确认」，按网页提示操作。验证通过后会自动返回。页面长时间没有变化时，可点右上角刷新。如果原站内容已显示，点「重新读取原内容」（如有）。

**账号登录**　在「我的 → 站点账号管理」选择站点。支持「网页登录」的站点，请登录后点「完成」。其他站点按各自的登录提示操作。

</details>

<details>
<summary><strong>为什么登录 Telegram 后看不到已加入的频道？</strong></summary>

登录不会自动添加订阅。在「发现 → 订阅 → 已加入或已关注 → Telegram」点「打开 Telegram」。进入已加入的频道或群，点「添加订阅」。读取私有频道和讨论群时，Eroko 会使用本机的 Telegram 登录状态。确认读取后，近期消息会在订阅页临时显示，也可能被标为已读。

</details>

<details>
<summary><strong>如何备份和恢复书库？</strong></summary>

在「我的 → 应用设置 → 存储空间 → 备份与恢复」点「创建备份」。换机时，在「本机备份」中点「分享」，将 `.parkbak` 文件传到新设备，再选「从文件恢复」。

手动备份默认用密码加密，包含站点账号或 Cookie 时必须加密。自动备份使用本机密钥，只能在原设备恢复。恢复时会合并收藏与进度，用备份中的设置覆盖当前设置。若备份含站点登录与验证状态，也会替换对应站点的当前会话。过期或绑定原设备的会话可能需要重新验证。

备份不含下载文件、AI 服务的 API 密钥和在线游戏存档。游戏内可单独导出 `localStorage`，不含 `IndexedDB`，导出文件未加密。未加密的备份可能含有角色和聊天记录，请妥善保管。更新应用不会加密旧文件。

</details>

<details>
<summary><strong>哪些数据会发送给第三方？</strong></summary>

跨站搜索时，支持联想的站点可能在你提交搜索前收到输入内容。无痕模式会暂停自动检查订阅、书库和应用更新，仍会向站点发送请求。

图片反搜会将图片发送至你选择的服务。本机反搜记录未加密。手动登录时，密码和 Cookie 可能显示在屏幕上，请留意屏幕共享。

酒馆生成回复时，会将消息、聊天记录、角色设定、用户人格和匹配的世界书条目发送至你选择的 AI 服务，可能产生费用。无痕模式下仍会发送这些数据，但不会自动保存对话。

</details>

## 文档与开源

[版本记录](https://github.com/RickyUKI/Eroko/releases) · [构建指南](docs/BUILD_APPLE.md) · [插件接口](docs/SOURCE_API.md) · [日志](docs/DIAGNOSTICS.md) · [下载源码](https://github.com/RickyUKI/Eroko/archive/refs/heads/main.zip)

Eroko 基于 [twobirdsfly 的原项目](README.upstream.md)重构，由 [RickyUKI](https://github.com/RickyUKI) 独立维护。感谢原作者和所有贡献者。

[AGPL-3.0-only](LICENSE) · [修改声明](NOTICE.md) · [第三方许可](docs/licenses/README.md) · [素材署名](docs/media/CREDITS.md)
