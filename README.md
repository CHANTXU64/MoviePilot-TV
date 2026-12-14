# MoviePilot-TV

<p align="center">
  <a href="https://github.com/CHANTXU64/MoviePilot-TV/releases"><img src="https://img.shields.io/badge/Release-v0.100.1-blue?style=flat-square" alt="release"></a>
  <a href="https://github.com/jxxghp/MoviePilot"><img src="https://img.shields.io/badge/MoviePilot-v3.3.3-darkviolet?style=flat-square" alt="MoviePilot Backend Version"></a>
  <img src="https://img.shields.io/badge/platform-tvOS_18%2B-lightgrey.svg" alt="Platform">
  <a href="#协议声明"><img src="https://img.shields.io/badge/license-CC0--1.0_%2B_MPL--2.0-blue.svg?style=flat-square" alt="License: CC0-1.0 + MPL-2.0"></a>
</p>

**MoviePilot-TV** 是独立开发的 [MoviePilot](https://github.com/jxxghp/MoviePilot) Apple TV 原生客户端。你可以在电视上找片、管理订阅，也可以播放 Emby 媒体库中的电影和剧集。

## 界面预览

<p align="center">
  <img src="screenshots/TopShelf.png" alt="Apple TV 首屏" width="32%"/>
  <img src="screenshots/HomePage.png" alt="首页" width="32%"/>
  <img src="screenshots/SubscriptionsPage.png" alt="订阅页" width="32%"/>
  <img src="screenshots/RecommendPage.png" alt="推荐页" width="32%"/>
  <img src="screenshots/ExplorePage.png" alt="探索页" width="32%"/>
  <img src="screenshots/MediaDetailPage.png" alt="详情页" width="32%"/>
  <img src="screenshots/MediaDetailPage2.png" alt="详情页2" width="32%"/>
  <img src="screenshots/PlayerPage.png" alt="播放页" width="32%"/>
  <img src="screenshots/PersonDetailPage.png" alt="演职员详情页" width="32%"/>
  <img src="screenshots/SearchPage.png" alt="搜索页" width="32%"/>
  <img src="screenshots/TorrentsResultPage.png" alt="种子结果" width="32%"/>
  <img src="screenshots/StatusPage.png" alt="状态页" width="32%"/>
</p>

## 核心特性

- **tvOS 原生设计与 Siri Remote**。大屏布局、焦点反馈和播放操作参考 Apple TV App，按 tvOS 人机界面指南（HIG）打磨。
- **找片和订阅**。在电视上浏览推荐、搜索资源、管理订阅和查看下载进度。也可以从 Apple TV 主屏推荐直接打开影片详情。
- **播放媒体库**。在 App 内播放 Emby 媒体库中的电影和剧集，从「继续观看」接着播。
- **流畅浏览**。针对页面浏览优化了响应速度与内存占用。

## ⚠️ 兼容性与已知问题

- **tvOS 版本**: 支持 **tvOS 18.0+**。本项目主要在 **tvOS 26.0+** 环境下开发，建议使用最新的 tvOS 系统获得最佳体验。
- **MoviePilot 版本**: 最低兼容 MoviePilot **v2.15.6**，具体见[已验证的兼容版本](docs/backend-version-compatibility.md#已登记版本)。
- **Emby 应用内播放**需要 MoviePilot **v3.2.6 或更高版本**和 MoviePilot 管理员账号，并在 MoviePilot 中配置 Apple TV 能访问的 Emby 服务器。
- **兼容原则**: TV 端以 MoviePilot Web 前端和 MoviePilot 后端当前行为为准，通常不会额外兜底修复。
- **账号登录**: **不支持**已开启双因素认证 (MFA/2FA) 的账号，请在关闭双因素认证后再登录。
- **密码安全**: 请勿将 MoviePilot 密码与其他服务的密码设为相同值。Apple 钥匙串不可用时，本 App 会自动降级为**明文持久化密码**；即使 Apple TV 环境相对封闭，仍存在密码泄露风险。

## 安装指南

### 方式一：下载 IPA 并自签侧载

前往项目的 [Releases](https://github.com/CHANTXU64/MoviePilot-TV/releases)，下载最新版本中的：

```text
MoviePilot-TV-unsigned.ipa
```

该文件需要使用自己的 Apple 账号或证书重新签名后，才能安装到 Apple TV。

可使用支持 tvOS 应用签名和侧载的工具进行安装，例如：

- [ATVloadly](https://github.com/bitxeno/atvloadly)
- 其他支持 tvOS IPA 重签名及侧载的工具

只需安装这一个 IPA，已包含 Top Shelf（Apple TV 首页推荐）功能。如果安装工具有“移除扩展”选项，请不要勾选。

[Issue#1](https://github.com/CHANTXU64/MoviePilot-TV/issues/1) 中已有用户确认，通过部署在 NAS 上的 ATVloadly，可以正常完成安装并使用。

### 方式二：社区 TestFlight 苹果测试渠道

社区用户 [EricCartman9969](https://github.com/EricCartman9969) 提供了个人 TestFlight，可通过以下链接加入：

https://testflight.apple.com/join/UK3qEnVU

> [!WARNING]
> 该 TestFlight 由社区用户自行维护，并非本项目官方发布渠道。
>
> 不保证长期更新、持续可用或与最新源码版本保持一致；测试名额、构建有效期及后续维护均由提供者决定。

### 方式三：通过 Xcode 源码构建

#### 准备工作
- macOS 26.0+
- Xcode 26.0+

#### 构建步骤
1. 克隆项目代码：
   ```sh
   git clone --filter=blob:none https://github.com/CHANTXU64/MoviePilot-TV.git

   # 切到最新 tag (例如 v0.100.1)
   git checkout tags/v0.100.1
   ```
2. 使用 Xcode 打开 `MoviePilot-TV.xcodeproj`。
3. 选择你的真实 Apple TV 设备（需在同一局域网并已配对）。
4. 为主 App 和 Top Shelf 扩展在 **Signing & Capabilities** 中选择自己的同一开发者团队，并在项目 **Build Settings** 中设置 `APP_BUNDLE_IDENTIFIER`（例如 `com.yourname.MoviePilotTV`）。主 App 使用此标识，扩展使用其 `.TopShelf` 子标识。
   项目级 `APP_GROUP_IDENTIFIER` 默认派生为 `group.$(APP_BUNDLE_IDENTIFIER)`，例如 `group.com.yourname.MoviePilotTV`；两个 target 的 entitlements、共享缓存和共享 Keychain 都使用这个值。确认该 Group 已[注册到自己的团队](https://developer.apple.com/help/account/identifiers/register-an-app-group)，并为两个 App ID 启用对应的 App Groups 授权；Xcode 自动签名可管理这些配置。已有自己团队的 Group 时，只需在项目级覆盖 `APP_GROUP_IDENTIFIER`，不要分别修改 entitlements 或 Swift 常量，也不要全局覆盖 `PRODUCT_BUNDLE_IDENTIFIER`。
5. 点击 **Run** (或 `Cmd + R`) 编译并安装。
6. 自动续签 (可选): 免费账号签名的应用有效期通常为 7 天，可使用 [Sideloadly](https://sideloadly.io/) 或项目内的 `scripts/apple-tv-renew.sh` 续签：
   ```sh
   BUNDLE_ID="com.yourname.MoviePilotTV" bash scripts/apple-tv-renew.sh
   BUNDLE_ID="com.yourname.MoviePilotTV" bash scripts/apple-tv-renew.sh --force
   ```

   脚本会检查本机已有构建中主 App 和 Top Shelf 的签名，全部有效时会跳过。需要重新构建和安装时加上 `--force`；重新构建不保证延长签名有效期。高级配置见[签名与打包说明](docs/signing-and-packaging.md#源码构建与续签)。

## 开发与测试

日常快速构建运行 `python3 scripts/test-tvos.py`，默认不执行测试；推送前完整验收使用 `python3 scripts/test-tvos.py --full --runtime <版本>`，用 `--runtime` 指定版本时只跑该版本的全套测试；去掉 `--runtime` 才会逐个版本跑 18.5、26.5 和最新的 27.x。脚本使用独立构建目录和临时模拟器，Xcode Test 也使用独立测试 App，避免影响日常开发和登录数据。完整命令见 [AGENTS.md](AGENTS.md)，签名、Top Shelf 和发布打包的技术细节见[签名与打包说明](docs/signing-and-packaging.md)。

### 后端兼容性测试

如需使用自己的 MoviePilot 后端验证 TV 端接口、图片和功能兼容性，请先阅读 [后端兼容性测试文档](docs/backend-compatibility-tests.md)。真实后端测试可能包含副作用套件，运行前请确认测试范围。

### UI 预览测试分支

UI 预览测试请切到 `ai/ui-preview-mode` 分支，该分支不计划合并到 `main`。

该分支在 Debug 构建中内置了一套 **UI 预览**：用真实页面和真实 ViewModel 渲染，只把网络请求替换为本地固定数据，不需要连接 MoviePilot 后端，也不会读写你的登录状态、服务器地址或观看记录。预览数据全部是演示用的假数据。

在 Xcode 中选择 `MoviePilot-TV` scheme 运行到 Apple TV 模拟器，启动后直接进入「UI 预览」目录，按分组选择要查看的页面或状态。

页面级状态一律渲染真实整页（Tab 栏、页面背景与安全区都在），不会只截取某个区块；模态面板用系统 Sheet 呈现；纯组件特写集中在「核心组件」分区。

预览目录按「应用启动与全局 / 主框架与一级页面 / 媒体详情 / 单集与试看 / 搜索与资源 / 字幕搜索 / 设置、登录与日志 / 播放器 / 播放流程 / 核心组件」等分组，覆盖加载中、空数据、部分失败、全失败、无权限、低权限、提交中、下载中、续播询问、播放解析中、试看搜索/下载/整理/入库、媒体库「继续观看」等状态；超时、离线、401/403/404、5xx、响应解析失败、后端业务错误等请求错误类型都有对应场景，可按类型逐个核对页面反馈。预览代码只在 Debug 编译，Release 产物不包含任何预览入口（由 `Release Preview Guard` 工作流校验）。

预览模式仅用于界面走查，其中的订阅、下载、整理等按钮点击结果都是模拟结果，不会改动真实 MoviePilot 数据。

## 反馈与贡献

- **提交 Bug**：请务必提供 MoviePilot 版本号、相关截图和复现步骤。
- **功能建议**：本项目专注提供基础的客厅浏览和订阅体验，过于复杂的后端配置管理等需求暂不考虑。
- **贡献代码**：代码采用纯 Swift 编写。提交 PR 前请确保在真实 Apple TV 上测试过。

## 协议声明

本项目原创代码基于 **[CC0 1.0 Universal](LICENSE)** 协议发布（公有领域）。可自由复制、修改、发布和商业使用。

播放界面的部分代码改自 [Swiftfin](https://github.com/jellyfin/Swiftfin)，这些文件按 MPL-2.0 提供。应用还内置了播放内核 [AetherEngine](https://github.com/superuser404notfound/AetherEngine)、FFmpeg 等第三方组件，各自遵循原有许可，完整列表和许可原文见应用内「设置 → 第三方软件许可」。

两类文件在仓库里并存，仓库整体不能按其中一种协议理解：改自 Swiftfin 的文件在头部标注了 MPL-2.0，其余本项目原创代码（未标注的文件）适用根目录的 CC0 1.0 Universal。

## 鸣谢

界面及交互设计参考了 **[MoviePilot-Frontend](https://github.com/jxxghp/MoviePilot-Frontend)** 与 Apple TV 官方应用，对相关开发者表示感谢。原项目的相关参考代码和逻辑遵循原作者的 **MIT License**。
