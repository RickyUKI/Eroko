# Eroko 的来源、修改与许可

**Eroko 基于 [twobirdsfly/Hentai-Park](https://github.com/twobirdsfly/Hentai-Park) 重构。** 原项目版权归 HentaiPark 贡献者及相应权利人所有。Eroko 为独立维护的衍生项目。原有版权、许可与免责声明均予以保留。

- 修改者为 [RickyUKI](https://github.com/RickyUKI) 和 Eroko 贡献者，修改日期为 2026 年 12 月 16 日至 21 日。
- 基于标识为 0.17.2（构建 93）的本地源码快照。该快照含有本地修改，与上游同名标签存在差异。保留[原始项目说明](README.upstream.md)、[核心文件摘要](tools/eroko-upstream.json)和[第三方许可声明](docs/licenses/README.md)。
- 本项目整体根据 [GNU Affero General Public License 第 3 版](LICENSE)（SPDX 标识 `AGPL-3.0-only`）发布。可依照该许可证使用、研究、修改及再分发。在适用法律允许的范围内，本软件不提供任何担保。具体权利、义务和责任限制以许可证原文为准。

## 本次修改

- 2026 年 12 月 21 日修改 Apple 客户端的原站验证和网页登录流程、Rust 站点会话管理，以及 X 和 Reddit 插件对已有网页会话的处理。
- 2026 年 12 月 21 日为 Apple 客户端加入覆盖安装后的内置插件自动升级，调整 SupJav 的默认栏目及发现页预览缓存。
- 2026 年 12 月 21 日更新 15 个内置站点插件，修复 yande.re 的列表排序和默认分级，改进发现页预览、站内筛选和内置站点更新流程。
- 将应用改名为 Eroko，提供独立的 Apple 工程、应用标识、图标和版本配置。
- 重构 SwiftUI 导航、发现、搜索、详情、播放、阅读、资料库和设置等界面，调整缓存、并发调度、录制、下载与站点登录。
- 修改 Rust 核心及 Apple 桥接层，新增独立引擎和上游核心合并工具。保留协议与存储兼容性。更新站点适配和回归测试。
- 2026 年 12 月 17 日在 Apple 和 Web 的「关于」中加入源码入口，在许可页提供完整许可证与修改说明。此前 0.10.1 构建 95 的[源码快照](https://github.com/RickyUKI/Eroko/tree/e4d26abdee86ea1eba33ed86d8dde5416a210456)保留在本仓库。
- 将上游的 GitHub 工作流和模板存放在 [tools/upstream-github](tools/upstream-github)，供查阅原构建流程使用，避免在衍生仓库自动执行上游发布任务。参考[工程说明](docs/EROKO.md)了解验证范围。

## 对应源代码

[本仓库](https://github.com/RickyUKI/Eroko)提供修改版的源文件、接口定义、依赖锁文件、构建与安装所需脚本。按 [README](README.md) 中的步骤从相应提交构建。请保留原始声明和许可证副本，并标明后续修改及日期。

分发编译产物时，应按照许可证第 6 条向接收者提供该构建的完整对应源码。通过网络提供修改版服务时，应按照第 13 条向所有远程交互用户显著提供免费获取该运行版本完整对应源码的入口。自行修改或部署时请将入口指向实际运行版本的源码，确保用户无需付费即可下载。

第三方代码、数据、图标与演示素材各自适用相应权利人的许可。参见[第三方声明](docs/licenses/README.md)和[演示素材署名](docs/media/CREDITS.md)。本项目的许可不授予对第三方站点、商标或站点内容的额外权利。
