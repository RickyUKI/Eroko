<p align="center">
  <img src="docs/images/eroko/cover.svg" width="100%" alt="Eroko · 成人内容聚合与管理 App（18+）">
</p>

<h1 align="center">成人内容聚合 · 18+</h1>

Eroko 是一款适用于 **iPhone、iPad 和 Mac** 的开源成人内容聚合与管理 App。通过站点插件，你可以跨站搜索成人视频、漫画、小说和音声，在一个地方查看排行榜、管理收藏和追踪更新。

> **仅限成年人使用。** 你须年满 18 岁并达到所在地的法定成年年龄。作品由第三方站点提供和托管，请遵守当地法律及各站点的使用规则。

<p align="center">
  <a href="https://github.com/RickyUKI/Eroko/releases/latest"><strong>下载 IPA</strong></a> · <a href="#安装与升级">安装</a> · <a href="#iphone-duo">iPhone Duo</a> · <a href="https://github.com/RickyUKI/Eroko/issues">反馈</a>
</p>

<p align="center">
  <a href="docs/images/eroko/library.png"><img src="docs/images/eroko/library.png" width="30%" alt="收藏页按分类展示作品和书库更新"></a>&nbsp;&nbsp;
  <a href="docs/images/eroko/player.png"><img src="docs/images/eroko/player.png" width="30%" alt="音频播放器可切换曲目、调整倍速和后台播放"></a>&nbsp;&nbsp;
  <a href="docs/images/eroko/downloads.png"><img src="docs/images/eroko/downloads.png" width="30%" alt="下载页可按媒体类型和任务状态筛选离线内容"></a>
</p>
<p align="center"><sub>收藏书库　·　音频播放　·　离线下载<br>模拟器截图，使用本地示例作品</sub></p>

## 跨站发现与个人收藏

- **选择站点**　在「站点管理」启用常用站点，按自己的习惯排序。兼容的站点插件可以单独更新。
- **跨站搜索**　输入作品名、标签或编号，一次查找多个站点。也可以从排行榜打开作品详情，查看资料和预览。
- **收藏与追更**　把不同站点的作品归到同一组收藏，在「书库更新」里查看新章节，或通过订阅跟踪更新。
- **隐私设置**　可开启模糊封面、安全屏幕和应用锁。在「我的」中可以直接切换无痕模式。
- **浏览与下载**　在应用内看视频、读漫画和小说、听音声。支持下载的作品可离线打开，具体功能取决于来源站点。

## iPhone 视频手势

| 操作 | 效果 |
| --- | --- |
| 双击左侧或右侧 | 后退或前进 10 秒，对应一侧显示跳转图标 |
| 双击中间 | 暂停或继续播放 |
| 在画面中间左右拖动 | 预览目标时间，松手跳转，竖屏和全屏均可用 |
| 长按画面 | 临时以 2 倍速播放，松手恢复 |
| 竖屏时轻点右下角的四角图标 | 优先切换到横屏全屏，退出时恢复原方向 |

以上手势适用于内置播放器。浏览含多个附件的帖子时，左右滑动用来翻页。想调整进度，可以拖动进度条，或进入全屏再横滑。

## iPhone Duo

在外屏上点全屏，播放器和普通 iPhone 一样优先转到横屏。**播放中直接展开手机**，内屏会跟随系统方向，继续播放当前视频。

| 使用方式 | 画面与操作 |
| --- | --- |
| 完全展开 | 内屏可用侧栏切换页面。漫画翻页模式可开启「展开时双页显示」，切回单页时保留原页码 |
| 横向半折，放在桌上 | 上下空间足够时，上半屏播放视频，下半屏放置进度条和播放按钮 |
| 竖向半折，像翻书一样握持 | 视频保持全屏，按钮和进度条避开折痕。拖动进度时可以连续滑过中间的间隔 |

## 安装与升级

**iPhone 和 iPad**（iOS 17 / iPadOS 17 或更新版本）

1. 在[最新版本](https://github.com/RickyUKI/Eroko/releases/latest)的 **Assets** 中下载 `.ipa`，自行签名后安装。
2. 首次打开时，在「隐私偏好」中按需开启模糊封面、安全屏幕和应用锁。
3. 打开「站点管理」选择常用站点，再到「发现」浏览或搜索。

**升级前**，建议在「我的 → 应用设置 → 存储空间 → 备份与恢复」导出书库。备份不含下载的媒体文件。覆盖安装请沿用原签名身份和应用标识。

**Mac**（macOS 14 或更新版本）可按 [Apple 开发指南](docs/BUILD_APPLE.md#首次构建)从源码构建，在 Xcode 中选择 Eroko 方案和 Mac 目标设备。

## 常见问题

<details>
<summary><strong>站点更新需要重新安装 App 吗？</strong></summary>

兼容当前版本的插件可以独立更新。在「站点管理 → 检查更新」中核对来源和版本，选中需要更新的插件并确认。站点、反搜和资料插件分别通过[三个分支](docs/EROKO.md#独立站点更新)发布。自行添加的第三方站点仍使用原地址。

使用 0.10.6 或更早版本时，请先覆盖安装新版客户端以切换更新地址。

</details>

<details>
<summary><strong>站点要求验证或登录怎么办？</strong></summary>

在弹出的原站网页中手动完成验证。应用确认通过后会自动返回并重试一次。如果已经看到正常页面却没有自动返回，可以点「重新读取原内容」。在搜索结果或发现页预览中，点对应站点的「去确认」即可打开验证页。

需要账号时，在支持的站点选择「网页登录」，登录并返回原站后点「完成」。各站点的功能和访问要求见[站点目录](docs/SITES.md)。

</details>

<details>
<summary><strong>如何保护浏览隐私？</strong></summary>

在「我的」中可开启无痕模式。在「我的 → 应用设置 → 隐私与安全」中可调整应用锁、安全屏幕、模糊封面和通知预览。使用图片反搜时，请先裁掉个人信息，确认后图片才会发送至所选服务。

</details>

## 开源与致谢

Eroko 由 [RickyUKI](https://github.com/RickyUKI) 独立维护，基于 [twobirdsfly 的原项目](README.upstream.md)重构，沿用原有站点协议与书库兼容层。感谢上游作者和贡献者。Apple 客户端使用 SwiftUI 和 UIKit，Rust 核心负责站点运行、网络与存储。

本项目按 [GNU AGPL-3.0-only](LICENSE) 发布，在适用法律允许的范围内不提供担保。修改记录与源码提供方式见 [NOTICE.md](NOTICE.md)。第三方代码和素材遵循各自的许可。

[下载源码](https://github.com/RickyUKI/Eroko/archive/refs/heads/main.zip) · [构建与测试](docs/BUILD_APPLE.md) · [版本记录](docs/EROKO.md) · [第三方许可](docs/licenses/README.md) · [素材署名](docs/media/CREDITS.md)

简体中文 · [繁體中文](docs/i18n/zh-Hant/README.md) · [日本語](docs/i18n/ja/README.md) · [한국어](docs/i18n/ko/README.md) · [English](docs/i18n/en/README.md) · [Español](docs/i18n/es/README.md) · [Русский](docs/i18n/ru/README.md) · [العربية](docs/i18n/ar/README.md)
