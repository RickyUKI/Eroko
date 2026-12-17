<p align="center">
  <img src="docs/images/eroko/cover.svg" width="100%" alt="Eroko · iPhone、iPad 与 Mac 原生多站点客户端">
</p>

<p align="center">
  <strong>在同一个书库里，读漫画、看视频、听音声。</strong>
</p>

<p align="center">
  <a href="#快速开始">快速开始</a> · <a href="docs/SITES.md">站点目录</a> · <a href="docs/BUILD_APPLE.md">开发指南</a> · <a href="https://github.com/RickyUKI/Eroko/issues">反馈问题</a>
</p>

Eroko 是一款为 iPhone、iPad 和 Mac 设计的原生多站点客户端。跨站搜索漫画与小说，收藏喜欢的音视频，离线时也能打开已下载的作品。

**基于 [twobirdsfly/Hentai-Park](https://github.com/twobirdsfly/Hentai-Park) 重构**，由 [RickyUKI](https://github.com/RickyUKI) 独立维护，沿用 [GNU AGPL-3.0-only](LICENSE)。

> **18+** 仅限达到所在地法定年龄的成年人在当地法律允许的范围内使用。内容来自第三方站点，访问权限由原站决定。

## 界面与功能

<p align="center">
  <a href="docs/images/eroko/library.png"><img src="docs/images/eroko/library.png" width="30%" alt="收藏书库，按分类和封面浏览本地作品"></a>&nbsp;&nbsp;
  <a href="docs/images/eroko/player.png"><img src="docs/images/eroko/player.png" width="30%" alt="音声播放器，切换曲目、调速和定位字幕"></a>&nbsp;&nbsp;
  <a href="docs/images/eroko/downloads.png"><img src="docs/images/eroko/downloads.png" width="30%" alt="下载管理，查看离线章节和录制分卷"></a>
</p>
<p align="center"><sub>收藏 · 音声 · 下载　｜　模拟器截图，使用本地样本</sub></p>

**跨站搜索**　一次搜索多个站点，结果陆续显示。手边只有截图时，可以先裁剪，再选择反搜服务。

**阅读与播放**　漫画支持翻页和连续滚动，小说能从上次读到的位置续读。听多轨音声时，点一句字幕就能跳到对应片段。

**收藏与追更**　为作品分组，查看书库和订阅更新。在「我的」里按日期查找浏览记录。

**离线管理**　按章节下载，批量将图片存入相册。直播录制按分卷管理，每卷都能单独播放、保存或删除。

**隐私与备份**　按需开启无痕模式和应用锁。迁移书库时，可先检查备份内容，再决定是否恢复。

## 快速开始

Eroko 使用 SwiftUI 构建界面，Rust 负责站点运行、网络和存储。在 Apple Silicon Mac 上按[开发指南](docs/BUILD_APPLE.md#构建环境)准备好工具链，然后运行以下命令。

```sh
git clone https://github.com/RickyUKI/Eroko.git
cd Eroko
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
rustup target add aarch64-apple-ios aarch64-apple-ios-sim aarch64-apple-darwin
pnpm --dir clients/web install --frozen-lockfile
python3 tools/build_apple_core.py --arm64
open clients/apple/Eroko.xcodeproj
```

在 Xcode 里选择 **Eroko** 方案和目标设备即可运行。首次构建会下载依赖，并在本机生成 Rust 静态库、Swift 绑定和站点资源。使用真机时，请在 **Signing & Capabilities** 中选择自己的开发团队。

[下载源码 ZIP](https://github.com/RickyUKI/Eroko/archive/refs/heads/main.zip) · [构建、测试与上游合并](docs/BUILD_APPLE.md) · [工程与验证记录](docs/EROKO.md)

## 开源与致谢

感谢 [Hentai-Park](https://github.com/twobirdsfly/Hentai-Park) 原作者与贡献者。Eroko 保留了上游的站点协议和书库兼容层，重构了 Apple 客户端与部分共用核心。修改范围、日期及源码提供方式见 [NOTICE.md](NOTICE.md)。

本项目按 [AGPL-3.0-only](LICENSE) 发布，在适用法律允许的范围内不提供担保。第三方代码和素材遵循各自的许可。

[上游项目说明](README.upstream.md) · [第三方许可](docs/licenses/README.md) · [素材署名](docs/media/CREDITS.md)
