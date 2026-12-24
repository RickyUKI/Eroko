<p align="center">
  <img src="docs/images/eroko/cover.svg" width="100%" alt="Eroko · iPhone、iPad 与 Mac 原生多站点客户端">
</p>

<p align="center">
  <strong>在同一个书库里读漫画、看视频、听音声。</strong>
</p>

> [!CAUTION]
> **NSFW · 18+ · 仅限成年人**
>
> Eroko 是成人内容客户端。第三方站点的封面和搜索结果也可能包含露骨图像，请勿在工作场所或共享屏幕时浏览。
>
> 使用前，请确认你已满 18 岁、达到当地法定成年年龄，且所在地允许浏览此类内容。

<p align="center">
  <a href="https://github.com/RickyUKI/Eroko/releases/latest"><strong>下载 IPA</strong></a> · <a href="#界面与功能">界面预览</a> · <a href="docs/SITES.md">站点目录</a> · <a href="https://github.com/RickyUKI/Eroko/issues">反馈问题</a>
</p>

## 快速开始

**iPhone 与 iPad**　iOS 17+ · iPadOS 17+

1. 从[最新发布页](https://github.com/RickyUKI/Eroko/releases/latest)的 **Assets** 下载 `.ipa` 文件。
2. 自行签名后安装。升级前建议先备份书库，覆盖安装时沿用原签名身份和应用标识。

**Mac**　macOS 14+

按 [Apple 开发指南](docs/BUILD_APPLE.md#首次构建) 从源码构建，在 Xcode 中选择 **Eroko** 方案和目标设备。

### 首次使用与隐私

- 首次启动时，确认年龄后即可在「隐私偏好」中开启**模糊封面**、**安全屏幕**和**应用锁**。
- 在「我的 → 应用设置 → 隐私与安全」中可调整这些选项，或关闭「通知显示预览」。**无痕模式**可在「我的」首页直接开启。
- 使用图片反搜时，先裁掉截图中的个人信息。只有确认后，应用才会将图片上传到你勾选的服务。

## 界面与功能

<p align="center">
  <a href="docs/images/eroko/library.png"><img src="docs/images/eroko/library.png" width="30%" alt="收藏书库，按分类和封面浏览本地作品"></a>&nbsp;&nbsp;
  <a href="docs/images/eroko/player.png"><img src="docs/images/eroko/player.png" width="30%" alt="音声播放器，切换曲目、调速和定位字幕"></a>&nbsp;&nbsp;
  <a href="docs/images/eroko/downloads.png"><img src="docs/images/eroko/downloads.png" width="30%" alt="下载管理，查看离线章节和录制分卷"></a>
</p>
<p align="center"><sub>收藏 · 音声 · 下载　｜　模拟器截图，使用本地示例</sub></p>

- **发现与搜索**　按分类浏览站点，或用一个关键词搜索多个站点。各站结果陆续显示，无需等所有站点加载完毕。
- **阅读与播放**　漫画可翻页或连续滚动，小说可从上次读到的位置继续。播放带字幕的音声时，点一句字幕就能跳到对应片段。
- **收藏与追更**　给收藏分组，查看书库和订阅更新。想找回看过的作品，可在「我的 → 浏览历史」按日期查找。
- **下载与录制**　按章节下载作品，批量将图片存入相册。直播录制的每个分卷都能单独播放、保存或删除。

<details>
<summary><strong>怎样更新站点插件？</strong></summary>

在「站点管理」中点「检查更新」，选中站点并确认安装。已接入 [Eroko Sources](https://github.com/RickyUKI/Eroko-Sources) 的客户端会从独立仓库获取站点、反搜和资料插件。自行添加的第三方站点仍使用原地址。

旧客户端的更新地址写在程序里，首次切换需覆盖安装已接入新仓库的构建。兼容当前客户端的插件可独立更新。

</details>

<details>
<summary><strong>站点提示需要验证或登录，怎么办？</strong></summary>

遇到 Cloudflare 验证时，请在弹出的原站网页中手动完成验证。应用确认通过后会自动返回并重试一次。若验证一直转圈，可点右上角的刷新按钮重新加载验证页。若已显示正常内容但没有自动返回，可点「重新读取原内容」。跨站搜索和发现页预览中，点对应站点的「去确认」即可打开验证页。

需要账号时，在支持的站点选择「网页登录」，完成登录并返回原站后点「完成」。各站点的访问权限和可用功能由原站决定，详见[站点目录](docs/SITES.md)。

</details>

## 开源与致谢

Eroko 基于 [twobirdsfly/Hentai-Park](https://github.com/twobirdsfly/Hentai-Park) 重构，由 [RickyUKI](https://github.com/RickyUKI) 独立维护。感谢上游作者和贡献者。项目保留了原有站点协议与书库兼容层，使用 SwiftUI 构建 Apple 客户端，Rust 负责站点运行、网络和存储。

本项目按 [GNU AGPL-3.0-only](LICENSE) 发布，在适用法律允许的范围内不提供担保。修改记录与源码提供方式见 [NOTICE.md](NOTICE.md)。第三方代码和素材遵循各自的许可。

[下载源码 ZIP](https://github.com/RickyUKI/Eroko/archive/refs/heads/main.zip) · [构建与测试](docs/BUILD_APPLE.md) · [工程说明](docs/EROKO.md) · [上游说明](README.upstream.md) · [第三方许可](docs/licenses/README.md) · [素材署名](docs/media/CREDITS.md)
