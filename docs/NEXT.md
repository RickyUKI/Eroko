# Eroko 的 Apple 客户端与 Rust 核心

工程依赖和签名见 [Apple 开发指南](BUILD_APPLE.md)，数据契约见[开发说明](DEVELOPMENT.md#数据语义)。

## 运行

从仓库根目录按[首次构建](BUILD_APPLE.md#首次构建)生成绑定、静态库和站点资源。在 Xcode 打开 `clients/apple/Eroko.xcodeproj`，选择 Eroko 方案和目标设备。首次试用建议使用独立模拟器，切换签名或应用标识前先备份书库。

在命令行验证未签名的 iOS 应用时使用以下命令。安装到真机前仍需自行签名。

```sh
xcodebuild -project clients/apple/Eroko.xcodeproj -scheme Eroko \
  -destination 'generic/platform=iOS' -configuration Release \
  -derivedDataPath test/ios ARCHS=arm64 ONLY_ACTIVE_ARCH=YES \
  CODE_SIGNING_ALLOWED=NO CODE_SIGN_ENTITLEMENTS= build
```

## 重新生成核心

修改 Rust、版本号或内置资源后，重新运行 `python3 tools/build_apple_core.py --arm64`。已有本地兼容脚本且相关依赖未变时可以追加 `--reuse-polyfills`。打包通用 Mac 应用时还需安装 `x86_64-apple-ios`、`x86_64-apple-darwin` 并去掉 `--arm64`。

## 代码入口

| 入口 | 职责 |
| --- | --- |
| `clients/apple/App/ParkApp.swift` | 窗口生命周期、隐私遮罩、应用锁与进入条件 |
| `FirstLaunch.swift`、`LibraryPreferences.swift` | 年龄确认、隐私、兴趣和按主题分组的设置 |
| `LibraryScene.swift` | 根路由、标签栏、宽屏侧栏、书库快照和继续阅读 |
| `NextTheme.swift`、`ParkGlass.swift` | 颜色、实体阅读表面、系统玻璃控件和减少透明度回退 |
| `NextDiscovery.swift`、`SourceDirectory.swift` | 分组索引、预览、站点目录、站内结果和作品详情 |
| `NextCollections.swift`、`FavoriteShelf.swift`、`DownloadQueue.swift`、`HistoryShelf.swift` | 列表与网格、筛选、任务、批量操作和历史 |
| `NextTransport.swift`、`MovieReader.swift`、`VoiceDirectoryPage.swift`、`ComicReader.swift`、`NovelReader.swift` | 音视频控制、字幕时间轴、漫画和小说 |
| `NextEngine.swift`、`native/park-engine` | Swift 与计算核心的窄接口，使用调用方拥有的定长数组，调用结束后不持有 Swift 指针 |
| `native/park-storage/src/progress.rs`、`progress/checkpoint.rs` | 进度事件校验、重试和过期判定、SQLite 事务及增量快照 |
| `native/park-runtime/src/catalog.rs`、`pool.rs` | 本地站点声明检查、并行上限、顺序及 QuickJS 使用权 |
| `native/park-net/src/transport`、`native/park-media/src/schedule.rs` | 连接池、取消、图片调度和缓存回收 |

## 数据与并发约束

- 书库行的标题、网址、账号和原始标识保留在客户端。新增计算接口只接收数值、标志与数组。存储和站点调用仍走 UniFFI。
- 书库每次刷新都有序号。异步读取结束时只允许有效请求发布快照。关闭窗口会使旧请求失效。
- 分页在结果提交后更新游标。遇到重复游标停止追加，连续空页暂停并提供手动继续。展开分类不需要等待配置写盘。
- 站点目录批处理最多同时检查三个脚本。运行时继续限制 QuickJS 实例总数，并检查脚本摘要、取消标记和超时。
- 漫画的存储进度使用原始页号。展示用的双页和分屏不改写页号。连续阅读按可见图片的实际边界定位，阅读线在视口顶部下方 10%。滚动到底时，顶部仍在视口内的图片共用同一位置，手滑、按钮和进度条都以末页为准。「上一页」回到上一张能向上滚动的图片。整章能放进一屏时不自动标记读完。旧版滚动监听使用树状数组辅助跳页对齐，单页测量后增量修正估算高度。
- 播放偏移与字幕的单位不同。AVFoundation 使用秒，合并字幕时间轴按整数毫秒计算，跨曲目定位由同一张前缀表完成。

## 回归命令

```sh
cargo test --locked --lib --no-fail-fast -p park-domain -p park-engine \
  -p park-ffi -p park-media -p park-net -p park-runtime -p park-storage
cargo test --locked -p park-runtime --lib discovery_bundled_parity -- --ignored --nocapture
node tools/check_localizations.mjs

cargo build --locked --release -p park-engine
xcrun swiftc -O -I native/park-engine/include tools/check_apple_engine.swift \
  "${CARGO_TARGET_DIR:-target}/release/libpark_engine.a" -o "${CARGO_TARGET_DIR:-target}/engine-check"
"${CARGO_TARGET_DIR:-target}/engine-check"
```

目录对照测试在本地注册打包脚本，不向各站发起内容请求。Swift 测试会实际链接 Rust 静态库，检查结构体布局、排序、标记、边界时间、双页与竖向长列表定位。其计时仅覆盖计算，不能用于推算设备帧率。
