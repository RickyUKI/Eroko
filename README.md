# Eroko

**Eroko 基于 [twobirdsfly/Hentai-Park](https://github.com/twobirdsfly/Hentai-Park) 重构，遵循 [GNU AGPL 3.0（AGPL-3.0-only）](LICENSE)。** 这是由 [RickyUKI](https://github.com/RickyUKI) 独立维护的衍生版本。感谢原作者和所有上游贡献者。

[修改与署名](NOTICE.md) · [上游原始说明](README.upstream.md) · [第三方声明](docs/licenses/README.md) · [源码下载](https://github.com/RickyUKI/Eroko/archive/refs/heads/main.zip)

Eroko 是面向 iPhone、iPad 和 Mac 的原生多站点客户端，使用 SwiftUI 和 Rust。可在同一书库中检索、阅读、播放与管理内容。仅供达到所在地法定年龄的成年人在当地允许的范围内使用。

本版于 **2026 年 12 月 17 日** 修改并发布源码。主要修改涵盖 Apple 客户端的导航与界面、图片缓存、音视频播放、搜索、下载、站点适配及 Rust 核心。保留上游协议、书库兼容层与第三方许可。详见[工程与验证说明](docs/EROKO.md)。

## 从源码构建

在 Apple Silicon Mac 上安装完整 Xcode、Python 3.11 或更新版本、Rust 稳定工具链与 rustup、Node.js 24.22.3 和 pnpm 10.33.2。首次构建需要联网下载依赖。Git 仓库保留源码、锁文件和生成脚本，XCFramework、UniFFI 绑定和打包资源由本机生成。

```sh
git clone https://github.com/RickyUKI/Eroko.git
cd Eroko
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
rustup target add aarch64-apple-ios aarch64-apple-ios-sim aarch64-apple-darwin
pnpm --dir clients/web install --frozen-lockfile
python3 tools/build_apple_core.py --arm64
open clients/apple/Eroko.xcodeproj
```

生成完成后，在 [Eroko.xcodeproj](clients/apple/Eroko.xcodeproj) 中选择 **Eroko** 方案和目标设备。保留完整仓库目录，Swift 包及 Rust 接口头文件使用相对路径。首次构建请勿使用 `--reuse-polyfills`。

| 项目 | 本次配置 |
|---|---|
| 工具链 | Xcode 27.3，Swift 6 语言模式 |
| 最低版本 | iOS / iPadOS 17，macOS 14 |
| 界面 | SwiftUI，iOS 26 及以上采用系统 Liquid Glass，早期版本回退到系统材质 |
| 支持架构 | iPhone、iPad、模拟器和 macOS 的 arm64 |
| 应用标识 | `app.eroko.reader` |
| 版本 | 0.10.1，构建 95 |
| 站点插件宿主版本 | 0.17.2，独立于产品版本 |

实机需在 Signing & Capabilities 选择自己的开发团队并完成签名。若应用标识无法注册，请改成该团队可用的唯一标识。独立标识会创建新的数据容器。旧应用、书库、下载和钥匙串不会自动搬过来。

## 0.10.1 使用提示

- 修复 MyFans 点击帖子后提示「站点加载失败，请重试」的问题。新安装已包含 myfans.jp 0.0.14。覆盖安装时若站点页提供「更新」按钮，确认更新一次，可按编号从历史和收藏重新读取帖子。旧插件仍可直接打开列表返回的帖子。
- 公开试看会显示预览提示。完整版需要原站授予访问权限。

## 0.10.0 使用提示

- 「发现」优先打开站点实际提供的最新上传或最近更新栏目。只有排序选项时使用时间排序。没有全站最新列表的来源仍打开原栏目，站内可自行切换。已保存的筛选预设优先。
- 浏览历史统一放在「我的」顶部书库卡片内，点击「浏览历史」可查看和续读。此调整不会清空已有记录。
- 站点提示需要登录时，点击「去登录」。支持网页会话的站点在应用内打开原站，核对域名，完成登录后点击右上角「完成」。也可以从站内右上角的「站点设置」进入。部分站点只提供手动表单，第三方授权可能受原站对内嵌浏览器的限制。
- 「图片反搜」按可用宽度排列操作。选图后可裁剪或移除，勾选服务并确认后才会上传。

## 书库与站点

旧版可导出 .parkbak，再在新版的「我的 → 应用设置 → 存储空间」检查备份并按需恢复。备份不含已下载的媒体文件，迁移前请保留旧应用。建议先检查备份范围。含登录凭据的备份需要加密，部分登录会话仍可能到期。

内置 102 个站点。目录、标签、详情、播放和登录可能受原站改版、账户、所在地区和网络出口影响。此前的联网验证见 [逐站记录](docs/Eroko-sites.csv)。无结果、需要确认和无法解析分别记录。诊断没有使用个人账户或 Cookie。

## 工程结构

| 范围 | 代码入口 |
|---|---|
| 应用、隐私与导航 | clients/apple/App/ParkApp.swift、LibraryScene.swift、FirstLaunch.swift |
| 发现和站内 | NextDiscovery.swift、SourceDirectory.swift、ErokoFeed.swift、SiteDetails.swift |
| 搜索和验证 | ErokoSearch.swift、AggregateSearchPage.swift、ReverseImagePage.swift、ErokoLens.swift |
| 缓存和播放 | ErokoBudget.swift、ParkMediaPipeline.swift、MovieReader.swift、VoiceDirectoryPage.swift |
| 界面共用组件 | NextTheme.swift、ParkGlass.swift、ParkDesignSystem.swift、ErokoSections.swift |
| Swift 桥接与服务 | clients/apple/Sources/ParkCore |
| Rust | native/park-engine、park-runtime、park-net、park-ffi、park-storage、park-media、park-domain |
| 站点 | assets/sources 是源文件，clients/apple/Generated 是打包结果 |

此次改造集中在 Apple 客户端与共用核心。旧平台客户端、上游发布资料、协议名、内部 crate 名和历史数据键保留兼容标识。部分视图仍采用 ObservableObject，也保留现有解析、加密、存储格式和外部依赖。详细范围与限制见 [验证说明](docs/EROKO.md)。

## 单独更新上游核心

`tools/merge_core.py` 仅处理 Cargo 清单、锁文件、native 下共享模块、tools/park-bindgen 和 assets/sources。排除 Eroko 独立引擎、Apple UI、签名、用户书库和生成物。基线是重构时使用的本地上游快照，文件摘要记录在 tools/eroko-upstream.json。选定可信上游版本后，可先运行只读检查。

```sh
python3 tools/merge_core.py /path/to/new-upstream --base /path/to/old-upstream
```

不提供共同基线时，双方都改过的文件会报告冲突。提供匹配的旧目录后，工具可调用 git merge-file 合并不重叠的文本变更。任何未解决的冲突都会中止写入。核对输出后再使用 `--apply`。写入前会在 build 下保存旧文件，记录新增路径并更新基线。合并源码后仍须重新构建和检查接口。若更换内置站点，核对版本、退役字段、升级摘要和用户信任范围。

```sh
python3 tools/merge_core.py /path/to/new-upstream --base /path/to/old-upstream --apply
cargo test --locked --lib -p park-engine -p park-domain -p park-ffi -p park-runtime -p park-net -p park-storage -p park-media -- --include-ignored
rustup target add aarch64-apple-ios aarch64-apple-ios-sim aarch64-apple-darwin
python3 tools/build_apple_core.py --arm64 --reuse-polyfills
```

上面的复用选项仅适合 Web 依赖未变更的情况。若更改 polyfill，请安装对应 Node 依赖并省略复用选项。脚本会先在临时目录生成 UniFFI 绑定、三个静态库与资源，编译检查所有目标后再替换工程内产物。需要 Intel 架构时应补装 x86_64-apple-ios 和 x86_64-apple-darwin，并取消 arm64 限制。通用架构未做本次实测。

## 检查与许可

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift test --package-path clients/apple
python3 -B tests/check_eroko_models.py
python3 -B -m unittest discover -s tests -p test_eroko_merge.py
npm ci --prefix tools/source-runner
node --test tests/gamcore.test.mjs tests/yandex.test.mjs tests/eroko_source_cases.mjs
node tools/check_localizations.mjs
```

开发时可通过 `xcrun swift tools/eroko_icons.swift` 重建图标。上游和本衍生版本均按 [AGPL-3.0-only](LICENSE) 发布，在适用法律允许的范围内不提供担保。分发或公开部署时请阅读[许可与源码说明](NOTICE.md)。上游说明中的发布地址、工程名称和历史测试结论仅适用于原项目。
