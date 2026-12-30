# Eroko · Apple 开发指南

[返回首页](../README.md) · [站点目录](SITES.md) · [工程与验证记录](EROKO.md)

## 构建环境

在 Apple Silicon Mac 上使用完整的 Xcode。首次编译需要联网下载依赖，仓库只包含源文件、资源、锁文件和构建脚本。

| 项目 | 要求或已验证的配置 |
| --- | --- |
| Xcode | 使用 Xcode 27.3 验证，Swift 6 语言模式 |
| 部署目标 | iOS 与 iPadOS 17 起，macOS 14 起 |
| 界面 | 支持 Liquid Glass 的系统使用原生控件，较早系统使用兼容材质 |
| 工具链 | Python 3.11 或更高、Rust stable、rustup |
| 站点运行时 | [Node.js 24.22.3](../tools/apple-polyfills/.nvmrc) 和 npm，按[依赖锁文件](../tools/apple-polyfills/package-lock.json)生成 URL 和 DOM 解析脚本 |
| 目标架构 | arm64 真机、arm64 模拟器、Apple Silicon Mac |
| 应用标识 | `app.eroko.reader` |

应用版本、构建号及插件宿主兼容版本分别由 [pubspec.yaml](../pubspec.yaml) 中的 `version` 和 `plugin_host_version` 管理。插件宿主版本与产品版本独立，避免将两者混用。

## 首次构建

```sh
git clone https://github.com/RickyUKI/Eroko.git
cd Eroko
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
rustup target add aarch64-apple-ios aarch64-apple-ios-sim aarch64-apple-darwin
npm ci --prefix tools/apple-polyfills --ignore-scripts
python3 tools/build_apple_core.py --arm64
open clients/apple/Eroko.xcodeproj
```

如果从 ZIP 获取源码，先解压整个目录，从项目根目录执行上述第三行及之后的命令。首次构建请勿使用 `--reuse-polyfills`。保留目录结构，Swift 包和 Rust 头文件均通过相对路径引用。

在 [Eroko.xcodeproj](../clients/apple/Eroko.xcodeproj) 里选择 **Eroko** 方案和目标设备。实机需在 Signing & Capabilities 选择自己的开发团队并完成签名。若应用标识无法注册，请改成该团队可用的唯一标识。

## 数据迁移

使用新的应用标识会创建独立数据容器。旧书库、下载和钥匙串不会自动迁移。先从旧应用导出 `.parkbak`，在 Eroko 的「我的 → 应用设置 → 存储空间」检查备份后按需恢复。备份不含已下载的媒体文件，请保留旧应用直至核对完毕。含登录凭据的备份需要加密，部分登录会话仍可能到期。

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

站点运行时的 URL 和 DOM 解析脚本由 [build.mjs](../tools/apple-polyfills/build.mjs) 生成。内容过滤使用[共享词表](../native/park-domain/src/block-vocabulary.json)。协议名、内部 crate 名和历史数据键保留兼容标识。详细范围与限制见 [验证说明](EROKO.md)。

## 单独更新上游核心

仅需更新个别站点时，请使用[按站点合并上游更新](UPSTREAM.md)中的工具。下面的整合流程也会处理其他站点和核心代码。

`tools/merge_core.py` 仅处理 Cargo 清单、锁文件、native 下共享模块、tools/park-bindgen 和 assets/sources。只合并当前共享包，排除 Eroko 独立引擎、Apple UI、已移除的平台模块、签名、用户书库和生成物。工作区成员变化需手工核对。过滤词表单独维护，更新筛选逻辑后应核对词表格式和引用。基线是重构时使用的本地上游快照，文件摘要记录在 tools/eroko-upstream.json。选定可信上游版本后，可先运行只读检查。

```sh
python3 tools/merge_core.py /path/to/new-upstream --base /path/to/old-upstream
```

不提供共同基线时，双方都改过的文件会报告冲突。提供匹配的旧目录后，工具可调用 git merge-file 合并不重叠的文本变更。任何未解决的冲突都会中止写入。核对输出后再使用 `--apply`。写入前会在 build 下保存旧文件，记录新增路径并更新基线。合并源码后仍须重新构建和检查接口。若更换内置站点，核对版本、退役字段、升级摘要和用户信任范围。

```sh
python3 tools/merge_core.py /path/to/new-upstream --base /path/to/old-upstream --apply
rustup target add aarch64-apple-ios aarch64-apple-ios-sim aarch64-apple-darwin
python3 tools/build_apple_core.py --arm64 --reuse-polyfills
cargo test --locked --lib -p park-engine -p park-domain -p park-ffi -p park-runtime -p park-net -p park-storage -p park-media
cargo test --locked --lib -p park-runtime discovery_bundled_parity -- --ignored
```

上面的复用选项仅适合已生成资源且运行时依赖未变更的情况。若更改 polyfill，请安装对应 Node 依赖并省略复用选项。脚本会先在临时目录生成 UniFFI 绑定、三个静态库与资源，编译检查所有目标后再替换工程内产物。需要 Intel 架构时应补装 x86_64-apple-ios 和 x86_64-apple-darwin，并取消 arm64 限制。通用架构未做本次实测。

## 本地检查

```sh
DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcrun swift test --package-path clients/apple
python3 -B tests/check_eroko_models.py
python3 -B -m unittest discover -s tests -p 'test_*.py'
npm ci --prefix tools/source-runner
node --test tests/*.test.mjs
node tools/platform_build.mjs metadata
for kind in catalog feed gallery rouvideo; do
  node "tools/build_${kind}_sources.mjs" --check
done
node tools/publish.mjs
node tools/check_localizations.mjs
```

开发时可通过 `xcrun swift tools/eroko_icons.swift` 重建图标。上游的发布资料、工程名称与历史测试结论仅适用于原项目。分发和部署时，请阅读[修改与许可说明](../NOTICE.md)。
