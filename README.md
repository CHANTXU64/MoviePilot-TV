# MoviePilot-TV

<p align="center">
  <img src="screenshots/MoviePilot-TV-Cover.jpg" alt="MoviePilot-TV 封面" width="100%">
</p>

<p align="center">
  <a href="https://github.com/CHANTXU64/MoviePilot-TV/releases"><img src="https://img.shields.io/badge/Release-v1.0.0-blue?style=flat-square" alt="release"></a>
  <a href="https://github.com/jxxghp/MoviePilot"><img src="https://img.shields.io/badge/MoviePilot-v3.4.2-darkviolet?style=flat-square" alt="MoviePilot Backend Version"></a>
  <img src="https://img.shields.io/badge/platform-tvOS_18.4%2B-lightgrey.svg?style=flat-square" alt="Platform">
  <a href="#协议"><img src="https://img.shields.io/badge/license-GPL--3.0-blue.svg?style=flat-square" alt="License: GPL-3.0"></a>
</p>

**MoviePilot-TV** 是基于 [MoviePilot](https://github.com/jxxghp/MoviePilot) 打造的全功能 Apple TV 客户端，把自建片库做成接近流媒体平台的观影体验。

相比常规媒体库客户端，它还能**找片和试看**（豆瓣推荐与短评、未入库片名补全、预告片与单集边下边播）、用**日历追剧**、播放**蓝光 ISO / BDMV 原盘**，也支持多服务器媒体库与电视直播。

<p align="center">
  <a href="#核心亮点">核心亮点</a> ·
  <a href="#更多功能">更多功能</a> ·
  <a href="#要求与安装">要求与安装</a> ·
  <a href="#使用文档">使用文档</a> ·
  <a href="docs/manual/faq.md">版本与常见问题</a> ·
  <a href="https://github.com/CHANTXU64/MoviePilot-TV/releases">更新记录</a>
</p>

## 核心亮点

### 找片与搜索：不止于本地片库

- **推荐与探索**：汇集 TMDB、豆瓣、Bangumi、AniList 榜单与条件筛选，并自动加载 MoviePilot 推荐和探索插件（如爱优腾片单、个性化推荐）。
- **详情页**：统一展示 TMDB 完整资料与逐集简介，同时补充**豆瓣短评、影评和豆瓣推荐**，比纯 TMDB 推荐更贴合国内观众偏好。
- **未入库补全与聚合搜索**：不同于只能补全本地片库的播放器，输入几个字即可补全未入库影片与人物，电视上不用打完整片名；电影、剧集、系列、演职员与订阅分享一次搜全。

| 影片详情页 | 未入库补全与聚合搜索 |
| :---: | :---: |
| ![影片详情页](screenshots/detail-hero.jpg) | ![聚合搜索与未入库补全](screenshots/search.jpg) |

### 预告片与单集试看：支持边下边播

- **应用内预告片**：详情页直接播放媒体库本地预告片、花絮或 YouTube 预告片，默认优先显示简体中文字幕。
- **单集试看**：剧集不必先下载一整季，选中未入库单集点「试看」，自动完成找源、下载与入库提醒。
- **边下边播**：配合[边下边播插件](https://github.com/CHANTXU64/MoviePilot-Plugins)（需先添加插件仓库，见[配置步骤](docs/manual/features.md#边下边播)），没下载完就能开始看，热门资源通常一到几分钟就能开看；试看到一半觉得不错，可直接订阅整季。

![分集列表、边下边播与豆瓣短评](screenshots/detail-trial.jpg)

### 订阅与更新日历

- **更新日历**：按天排布近期更新与已入库状态，一眼看清周几更新哪部剧。
- **订阅进度**：每条订阅直接标明当前状态，点开可查看逐集进度、未下载原因与最近活动。

![订阅更新日历](screenshots/calendar.jpg)

### 智能播放与蓝光原盘

- **智能选轨与片头片尾**：按偏好自动选择音轨与字幕并跨集记忆，支持跳过片头和片尾连播（片头片尾目前主要支持 Emby）。
- **高规格画质与音效**：支持杜比视界、HDR10+、流媒体杜比全景声（E-AC-3）、超分辨率与 Anime4K，支持多版本切换，一个版本打不开会自动换下一个。
- **蓝光 ISO 与 BDMV 原盘**：直接播放未加密的蓝光 ISO 与 BDMV 文件夹。Plex 等不识别 BDMV 的媒体服务器，也可在 App 里手动查找并播放。

![播放器界面](screenshots/player.jpg)

## 更多功能

- **多服务器媒体库**：接入 Emby、Plex、Jellyfin、飞牛、绿联、极空间、Vyo 及 MoviePilot 本地媒体库；继续观看、按库筛选、收藏与已看/未看标记齐全，TMDB 查不到的影片会显示媒体库自己的详情页。
- **电视直播**：支持 M3U 播放列表、Emby 与 [Dispatcharr](https://github.com/Dispatcharr/Dispatcharr)，涵盖节目单、收藏、暂停倒退、回看与录制（App 不提供直播源，不用可在设置隐藏）。
- **状态页**：查看存储空间，管理下载任务与整理历史。
- **多账号与主屏推荐**：家人各用各的账号，打开 App 时可先选人；Apple TV 主屏可显示推荐影片（Top Shelf）。

| 媒体库 | 电视直播 |
| :---: | :---: |
| ![媒体库](screenshots/library.jpg) | ![电视直播](screenshots/livetv.jpg) |

| 状态与下载 | Apple TV 主屏推荐 |
| :---: | :---: |
| ![状态页](screenshots/status.jpg) | ![Apple TV 主屏推荐](screenshots/topshelf.jpg) |

## 要求与安装

### 使用要求

- **Apple TV**：tvOS 18.4 及以上（超分辨率需 tvOS 26+）。
- **MoviePilot**：最低 `v2.15.6`，已适配到 `v3.4.2`（完整功能建议 `≥ v3.4.1`，已适配 Lite `v3.4.0`）。逐项门槛见[版本要求](docs/manual/faq.md#版本要求)。
- **媒体服务器与登录**：播放影片需先在 MoviePilot 配置媒体服务器；暂不支持开启双因素认证（MFA/2FA）的账号。

### 安装方式

App 免费开源，未上架 App Store，任选一种方式安装：

1. **IPA 自签侧载（推荐）**：在 [Releases](https://github.com/CHANTXU64/MoviePilot-TV/releases) 下载 `MoviePilot-TV-unsigned.ipa`，使用 [ATVloadly](https://github.com/bitxeno/atvloadly) 等工具签名安装。已含主屏推荐扩展，侧载时勿勾选「移除扩展」；支持应用内看 YouTube 预告片。
2. **社区 TestFlight**：加入社区用户维护的 [TestFlight](https://testflight.apple.com/join/UK3qEnVU)（非官方渠道，版本可能滞后，YouTube 预告片通常跳转 YouTube App）。
3. **Xcode 源码构建**：有 Mac 时可用自带脚本或 Xcode 编译安装，详见[Xcode 构建说明](docs/manual/install.md#方式三xcode-源码构建)。

安装后输入 MoviePilot 地址、用户名和密码登录，按首次引导选定媒体服务器即可使用。

## 使用文档

- [安装、登录与多账号](docs/manual/install.md)：IPA 续签、TestFlight、Xcode 构建、多账号权限与主屏推荐。
- [媒体库、播放与蓝光原盘](docs/manual/playback.md)：媒体服务器支持对照、直连与中转、画质音效选项、蓝光查找与目录映射。
- [预告片、试看与电视直播](docs/manual/features.md)：预告片规则、单集试看、边下边播插件配置、电视直播与插件/日历要点。
- [版本要求与常见问题](docs/manual/faq.md)：各功能 MoviePilot 版本门槛总表、常见故障排查与导出日志。

## 反馈与开发

- **问题反馈**：提交到 [Issues](https://github.com/CHANTXU64/MoviePilot-TV/issues)，附上 App 版本、MoviePilot 版本、复现步骤与[应用日志](docs/manual/faq.md#如何导出日志并反馈问题)。
- **功能范围**：专注电视端找片、追剧与播放，暂不做复杂的后端系统配置管理。
- **参与贡献**：请先在真实 Apple TV 上验证。开发与测试命令见 [AGENTS.md](AGENTS.md)，签名与打包见 [签名与打包说明](docs/signing-and-packaging.md)，连接真实后端测试见 [后端兼容性测试](docs/backend-compatibility-tests.md)。

## 协议

本项目由原 CC0 1.0 Universal 转为 **[GPL-3.0](LICENSE)** 发布，附带应用商店例外条款。分发修改版时需同样按 GPL-3.0 公开源码。

- 电视直播的节目单、换台和录制改自 [Sodalite](https://github.com/superuser404notfound/Sodalite)，连接直播服务器的部分改自 [Plozz](https://github.com/brandomoore/Plozz)，均按 GPL-3.0 提供。
- 播放界面部分代码改自 [Swiftfin](https://github.com/jellyfin/Swiftfin)，相关文件头部标注 MPL-2.0，仍按 MPL-2.0 提供。
- 应用图标改自 [MoviePilot](https://github.com/jxxghp/MoviePilot) 的标志，相关版权归原项目所有。
- **`v0.102.0` 及此前发布的版本**仍按当时的 **CC0 1.0 Universal** 提供（改自 Swiftfin 的部分仍为 MPL-2.0），并保留 [CC0 存档分支](https://github.com/CHANTXU64/MoviePilot-TV/tree/archive/cc0)。

内置播放内核 [AetherEngine](https://github.com/superuser404notfound/AetherEngine)、FFmpeg 等第三方组件各自遵循原许可，完整列表与原文见应用内「设置 → 关于 → 第三方软件许可」。

## 鸣谢

感谢 [MoviePilot](https://github.com/jxxghp/MoviePilot) 及上述开源项目的开发者。界面与交互参考了 [MoviePilot-Frontend](https://github.com/jxxghp/MoviePilot-Frontend) 与 Apple TV App，相关参考逻辑遵循原项目的 MIT License。
