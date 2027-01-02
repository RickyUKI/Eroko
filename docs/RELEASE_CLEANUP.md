# App 正式发布与本机清理

在打包的 Mac 上，从仓库根目录运行 [release_app.py](../tools/release_app.py)。使用 Python 3.11 及以上版本、已登录的 GitHub CLI、Git、Xcode 和打包时使用的 Rust 环境。保留构建时的缓存目录设置。GitHub Actions 仍负责[软件源同步](DEVELOPMENT.md#ios-软件源)，独立站点发布不触发本机清理。

## 复用编译缓存

[核心库构建](../tools/build_apple_core.py)和[打包脚本](../tools/package_apple.sh)优先沿用明确设置的 `CARGO_TARGET_DIR`、`XCODE_DERIVED_DATA_PATH` 或已有的 `build/rust`、`test/apple-derived`。没有这些目录时按实际工具链、目标平台、架构、配置自动分配并复用项目缓存，不按 App 版本创建。

单独构建时通过 [release_caches.py](../tools/release_caches.py) 的 `use <类型> <工具链版本> <平台> <架构> <配置>` 获取目录。支持 `cargo`、`swiftpm`、`xcode` 和 `toolchain`。例如 SwiftPM 使用 `python3 -B tools/release_caches.py use swiftpm "$(swift --version)" macos arm64 Debug` 返回的路径作为 `--scratch-path`。每次构建前调用 `use` 或 `touch <目录>` 刷新使用时间。无参数运行 `python3 -B tools/release_app.py` 只盘点本地缓存，不访问 GitHub。

- `python3 -B tools/release_caches.py spare <目录>` 仅用于已确认冗余的副本。连续 30 天未用的缓存列入候选，时间取登记使用和文件最近写入的较晚者。超过 30 GB 时从最久未用的冗余缓存开始淘汰。
- `python3 -B tools/release_caches.py retire <目录>` 仅用于已确认不再依赖的旧工具链或不兼容缓存。标记不会立即删除。重新使用会撤销标记。
- 共享缓存仅管理 `test/build-caches/` 下已登记的目录。Xcode 和 SwiftPM 跨工具链复用时，脚本核对项目归属、平台、架构、配置和实际构建目标。新旧缓存要在相同的产物目录内都包含非空的 `ParkCore.o` 和 `libpark_ffi.a`，且新缓存的使用登记晚于旧缓存的最后使用和写入时间，旧缓存才能按上述时间或容量条件自动淘汰。只清理可重新生成的模块、索引、目标文件等。Cargo 和工具链目录仍需明确标记为冗余或退役。
- 30 GB 是检查阈值。仍在使用的缓存、外部目录和归属不明的内容都会保留。发布报告分列已登记的共享缓存、当前环境引用的外部缓存和其他保留文件，每个目录只计一次。

## 准备升级测试

沿用[构建与发布说明](DEVELOPMENT.md#发布)。在干净的 `main` 上核对当前提交、版本和构建号，准备对应标签、GitHub 草稿及附件。以下路径相对 `test/releaseN/`，其中 N 为构建号。每次构建不得覆盖上一正式版的输入。

| 路径 | 用途 |
| --- | --- |
| `dist/Eroko-X.Y.Z.ipa` 和 `dist/Eroko-X.Y.Z.sha256` | 正式包与校验文件。没有 dist 目录时读取打包脚本在 `test/distribution/` 生成的原名文件对 |
| `sim-project/`、`upgrade/Eroko.app/` | 对应版本的模拟器工程和应用。保留绑定、模拟器静态库、头文件及站点资源 |
| `upgrade/check.sh` | 本次实际升级测试脚本，须人工审阅，仅留本机 |
| `snapshot/`、`upgrade/fixture/` | 可选的 Git 源码导出和专用测试数据，与备份、日志和未提交修改分开 |
| `test-ipas/Eroko-X.Y.Z-Label.ipa` 及同名 `.sha256` | 本版本专用测试包，Label 以英文字母开头。在运行升级测试前放入 |
| `final/Payload/Eroko.app/`、`official/Payload/Eroko.app/` | 本次打包中间产物。脚本也检查默认的 `test/apple-payload/Payload/Eroko.app/` |
| `derived`、`derived-用途`、`spm`、`spm-用途` | 只在需要隔离构建时使用。用途用英文字母、数字、下划线或连字符。登记前会核对 Xcode 或 SwiftPM 工程元数据 |
| `returned/` | 正式附件的下载校验副本。新脚本的下载使用独立临时目录，校验结束即销毁 |

从仓库根目录执行 `python3 -B tools/release_app.py check-upgrade`。程序向 `upgrade/check.sh` 传入 `EROKO_FROM_VERSION`、`EROKO_TO_VERSION`、`EROKO_OLD_APP` 和 `EROKO_NEW_APP`。脚本应在隔离模拟器安装上一正式版，写入测试数据，覆盖安装当前版，验证迁移、配置和数据完整性。任何断言失败都必须返回非零状态。禁止用空操作替代升级验证。

只有测试正常退出且两端输入保持一致，才会生成 `upgrade-passed.json`，记录版本、提交、构建号、安装包、脚本及输入指纹。更换包、脚本或升级输入后须重跑。旧版缺少记录时不推断测试已通过。

用打包时的环境运行升级测试。通过后，脚本自动在本机记录环境引用的缓存和本次隔离构建的临时文件指纹。换终端收尾时仍保护已登记的引用。清理时重新识别本版本的工程与目录，核对指纹、占用和依赖。仅清理登记后未变化的可再生文件，保留应用、dSYM、日志、依赖源码和升级输入。缺少临时文件记录的旧版本不会按目录名补删。上一版的升级起点无法核实时跳过缓存清理并报告。

## 正式发布和异常恢复

1. 完成用户授权范围内的发布前检查，确认标签已推送、草稿只含正式 IPA 和校验文件。在本机执行 `python3 -B tools/release_app.py publish`。程序先核对草稿、标签、升级测试和打包依赖，再将该草稿发布为最新正式版，随后自动验证公开下载、轮换本机产物和输出报告。
   发布前还会校验 IPA 内置清单和脚本与发布源码逐字节一致，并读取三个官方更新分支。缺少兼容插件、内置版本落后、同版本摘要冲突或无法完成核验时停止发布。允许随包提供尚未上线的新版插件。普通本地编译不依赖在线索引。
2. 已在其他地方发布或发布后中断时，先核对 GitHub 状态。用 `python3 -B tools/release_app.py preview` 在线校验并预览，确认后用 `python3 -B tools/release_app.py finish` 收尾。两者均不修改 GitHub。已发布的版本无需重新发布。检查失败先修复原因，再运行收尾。
3. 在本项目的 `outputs/Eroko-GitHub` 工作区，发版和收尾时加 `--include-outputs` 可一并检查同级 `Eroko-X.Y.Z-N/` 中的旧正式包文件对。默认仅清理仓库内受控路径，iCloud、用户下载目录和未登记的交付物不在范围内。

[本地清理脚本](../tools/release_cleanup.py)按 GitHub 正式发布时间保留最新两版。每个更早的正式包须由[附件校验程序](../tools/release_assets.py)重新下载对应版本，核对大小、摘要、包内身份、版本、构建号与本地文件。无法下载或不一致时保留本地文件。保留两版回归仍引用的旧输入，无法核实依赖时跳过相关轮换。未可靠归档的符号、备份、源码修改、未知文件或链接均不得删除。GitHub Release、标签和提交历史永久保留。

公开附件采用匿名 HTTPS 下载。如果本机 Python 缺少 HTTPS 支持，改用系统自带的 curl，仅允许 HTTPS 下载和跳转，沿用同一套大小和摘要校验。证书校验或服务器响应出错时停止对应清理。

清理前检查打包依赖、并发任务和打开的文件，按组复核路径与指纹。全局条件未通过时停止清理，单项目标不满足时跳过该项并报告。清理后复查升级输入和打包依赖。报告列出保留及淘汰版本、各类清理量、剩余缓存、可用空间净变化、检查结果和例外。空间按十进制 GB 和 MB 统计。各类文件按分配块估算，受共享存储块、快照和其他写入影响，磁盘可用空间变化可能不同。
