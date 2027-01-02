# MoviePilot-TV

<p align="center">
  <a href="https://github.com/CHANTXU64/MoviePilot-TV/releases"><img src="https://img.shields.io/badge/Release-v0.102.0-blue?style=flat-square" alt="release"></a>
  <a href="https://github.com/jxxghp/MoviePilot"><img src="https://img.shields.io/badge/MoviePilot-v3.4.2-darkviolet?style=flat-square" alt="MoviePilot Backend Version"></a>
  <img src="https://img.shields.io/badge/platform-tvOS_18%2B-lightgrey.svg" alt="Platform">
  <a href="#协议声明"><img src="https://img.shields.io/badge/license-GPL--3.0-blue.svg?style=flat-square" alt="License: GPL-3.0"></a>
</p>

**MoviePilot-TV** 是独立开发的 [MoviePilot](https://github.com/jxxghp/MoviePilot) Apple TV 原生客户端。你可以在电视上找片、管理订阅，也可以播放 Emby 和 Plex 媒体库中的电影和剧集。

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
- **整理历史**。按片名或路径搜索，再选「成功」或「失败」筛选结果。使用 MoviePilot v2.15.6 时，单独搜索「成功」或「失败」会切换到对应状态。
- **播放媒体库**。在 App 内播放 Emby 和 Plex 媒体库中的电影和剧集，从「继续观看」接着播。
- **看电视直播**。在「直播」页填写自己的 M3U 播放列表，或者连接 Emby、[Dispatcharr](https://github.com/Dispatcharr/Dispatcharr)，就能看节目单、收藏频道，播放时按上、下键换台，按左键打开频道列表按分类选台，也可以暂停和倒退。App 不提供直播源，用不上时可以在设置里关掉这个页面。
- **流畅浏览**。针对页面浏览优化了响应速度与内存占用。

## ⚠️ 兼容性与已知问题

- **tvOS 版本**: 支持 **tvOS 18.4+**。本项目主要在 **tvOS 26.0+** 环境下开发，建议使用最新的 tvOS 系统获得最佳体验。
- **MoviePilot 版本**: 最低兼容 MoviePilot **v2.15.6**，本分支已适配到 **v3.4.2**。具体版本请查阅[已验证的兼容版本](docs/backend-version-records.json)。
- **MoviePilot Lite**　已适配 **v3.4.0**。按原有方式登录，设置页会显示 `Lite v3.4.0`。可使用已配置的外部媒体服务器。Lite 不提供内置本地媒体库和 AI 重新整理。
- **首次使用引导**　首次打开（包括新安装和从旧版本升级）并登录后，会引导选择常用的媒体服务器、蓝光原盘查找入口和默认详情页。点「保存设置」后生效，也可以直接跳过，之后不再自动弹出。以后可以从「设置 → 关于 → 首次使用引导」重新打开。
- **更新提醒**　如果当前连接的 MoviePilot 与这版 TV 已确认不兼容，且有新版 TV 可下载，App 会提醒你在原安装渠道查看更新。若新版也已确认不兼容，App 不会推荐它。点「知道了」可以继续使用。仅超出已验证范围时，可在设置页查看兼容风险。
- **筛选媒体服务器**　在「设置 → 媒体库 → 媒体服务器」里选这台 Apple TV 要用的服务器。从「全部启用」开始，只排除手动关闭的服务器，其他账号可见的服务器和以后新增的服务器仍会启用。只用一两台时，可以先点「全部关闭」，再打开常用的几台，以后新增的服务器默认关闭。同一台 Apple TV 上连接同一个 MoviePilot 的账号共用这份选择，每个账号仍只能访问自己有权限的内容。筛选只在本机生效，不改动 MoviePilot 配置。手动选择后，最近添加、继续观看、媒体库、收藏和播放查找只使用所选服务器。多选时，收藏按页分服务器显示。
- **应用内播放**: 需要先在 MoviePilot 中配置好媒体服务器，其中 Emby 服务器要能被 Apple TV 访问到。管理员账号播放 Emby 需要 MoviePilot **v3.2.6 或更高版本**，播放 Plex 或使用普通账号播放需要 **v3.3.2 或更高版本**。
- **MoviePilot 本地媒体库**　从 MoviePilot 标准版 **v3.4.0** 起，可在已获授权的分库中播放设备支持的原画，并用当前 MoviePilot 账号保存进度。退出播放后，可从首页「继续观看」接着看。分库卡片会提示正在建立索引或目录离线。暂不支持转码版本。
- **起始字母**　在支持排序的分库中，按「名称」排序后，筛选栏下方会显示字母条。移到 M 并按确认，从首字母为 M 的第一项开始，沿当前排序显示后面的影片。按下方向键进入第一张海报，选「开头」保留当前筛选并回到列表开头。中文片名取拼音首字母，数字和其他字符归入「#」。需要 MoviePilot **v3.3.6 或更高版本**。
- **我的收藏**　从 MoviePilot 标准版和 Lite **v3.4.0** 起，可长按「继续观看」「最近添加」或媒体库中的影片卡片收藏，也可在详情页、季和单集面板点爱心。首页「我的收藏」汇总当前 MP 账号在各媒体库的收藏，与官方手机 App 共用。收藏不会写入 Emby 等服务器自带的收藏夹。
- **观看进度**: 没绑定媒体服务器账号也会保存，但可能和家人混在一起：MoviePilot 会记到媒体服务器的同名用户下，没有同名用户就记到配置服务器时用的账号下。想分开记录，请在 MoviePilot 网页「个人信息 → 账号绑定」里点「绑定媒体服务器账号」。配置服务器时填的 X-Plex-Token 不算绑定。
- **标记已看或未看**　点详情页收藏旁的对勾，或长按「继续观看」「最近添加」和媒体库里的卡片。已看完的条目可「标为未看」，其余条目可「标为已看」，点选后直接生效。电影和单集也可在播放选项里标记。电视剧详情页的对勾通常标记整剧。TMDB 详情页只有一季，且媒体库有对应季、没有其他正片季时，只标记这一季，其他特别篇不受影响。媒体库把这一季拆成多季或没有对应季时，仍标记整剧。分季信息读取失败或有冲突时，可按重试。季面板或剧集栏的按钮按媒体库分季标记整季。合并多集的文件不能单独标记其中一集。无法核实单集范围或播放选项里的版本时，仍可尝试播放，暂时不能标记。MoviePilot 本地库会清除相关续播进度。Emby、Jellyfin 和 Plex 需要在 MoviePilot 中绑定个人账号，整季和整剧的实际生效范围由相应服务器决定。管理员需要 MoviePilot **v3.2.16** 及以上，普通账号需要 **v3.3.2** 及以上。「继续观看」长按标记还需要 **v3.3.0** 及以上，本地库需要标准版 **v3.4.0** 及以上。旧版没有收藏功能时，关闭内置播放后仅能在默认分季中标记可唯一匹配的单集。
- **兼容原则**: TV 端以 MoviePilot Web 前端和 MoviePilot 后端当前行为为准，通常不会额外兜底修复。
- **账号登录**: **不支持**已开启双因素认证 (MFA/2FA) 的账号，请在关闭双因素认证后再登录。

### 应用内播放选项

在「设置 → 播放」中调整，下一次载入影片时生效。

- **网络预读**默认自动，也适用于边下边播。远程看影片时，如果网速偶尔变慢，可以试试约 1、5 或 10 分钟，也可以选「尽可能多」。播放器会边播边读，实际预读时长受网速、码率和可用空间限制。软件播放还受内存限制，高码率影片即使选了 10 分钟，也可能只预读几秒。预读越多，越可能用掉额外流量和临时空间。HLS 点播和直播都不受此设置影响。系统直接播放 HLS 时，缓冲由系统管理。
- **快速起播和续播**在「设置 → 关于 → 高级」中，默认开启。播放器会尝试提前结束缓冲，并缩小续播时的首次视频请求。部分服务器会因此多一次请求，感觉变慢或容易卡顿时可以关掉。
- **超分辨率**默认关闭，需要 tvOS 26 或更高版本。开启后会自动将适合的 SDR 影片放大到电视分辨率，无需为不同清晰度分别设置。
- **超分模式**默认使用标准算法。看动画时可选 Anime4K 的修复线条、柔和修复、降噪或仅放大，再选择模型大小。Anime4K 也会影响真人影片。关闭超分后，模式和模型选择会保留。
- **超分与全景声**默认优先超分。选择优先全景声后，若超分会损失起播音轨中的杜比数字增强版全景声，播放器会跳过本次超分。中途换轨不会重新判断。
- **杜比视界**有两项可选增强，默认都关闭，不影响原有杜比视界播放。
  - **HDR10+ 转杜比视界**适合支持杜比视界但不支持 HDR10+ 的电视。原生播放符合条件的 HDR10+ 影片时，播放器可把每个场景的亮度信息转换成杜比视界元数据。转换结果不包含原片的 HDR10+ 色调曲线。
  - **P7 FEL 曲线增强**可在原生播放部分杜比视界原盘时利用增强层的亮度信息。它不会还原增强层的所有细节，起播和跳转也可能变慢。
- **画面冻结时自动恢复**在「设置 → 关于 → 高级」中，默认关闭。原生播放时，若进度仍在走但播放器无法显示画面，会尝试在当前位置恢复。仅 SDR 视频会额外检测解码帧停顿或只显示关键帧的情况。恢复时播放可能短暂中断。

播放时打开「媒体信息 → 详细」，可以对照实时码率、下载速度和已缓冲时长。刚开始播放、换音轨后暂时没有读数，或预读充足暂停下载时，下载速度显示为「—」。本地文件不显示下载速度和片源读取量。边下边播时，「取流速度」表示 Apple TV 从服务器读取视频的速度，qBittorrent 的下载速度请在下载器中查看。「本机传输」只反映 Apple TV 内部的数据传递。播放杜比视界相关片源时，还可以查看格式转换、FEL 曲线增强状态和画面输出。

播放时，倍速菜单会根据当前播放方式调整。原生播放最高支持 2 倍速，软件播放路径还可选 2.5 和 3 倍速。

正在使用 Anime4K 时，可以在播放器的「… → Anime4K」里切换处理方式和模型大小。菜单会立即勾选新选项，暂停时也可以改回原来的选择，恢复播放后才能看到画面效果。设备自动降档后，菜单会显示实际使用的档位。中断后重试同一文件会保留本次选择，换集、换版本或退出后恢复全局设置。

### 边下边播

在 MoviePilot 安装并启用[「边下边播」插件](https://github.com/CHANTXU64/MoviePilot-Plugins)后，管理员自己发起的 qBittorrent 单集试看可在下载期间提前播放。可在「设置 → 播放 → 边下边播」查看插件状态和配置提示。

插件 0.1.12 支持在季包中只选一集，0.1.13 起还可向自己的原任务追加一集，电视按这一集显示进度。下载跟得上时，集卡片会显示播放图标，按确认键或播放键即可开始。无法核对唯一新增文件时继续等入库。

### 蓝光文件夹（BDMV）

媒体库已收录的蓝光文件夹可以像其他片源一样选择。Emby 直连和经 MoviePilot 中转都能使用已有片源。遇到多段视频无法直接播放时，MoviePilot-TV 会尝试通过 MoviePilot 读取原盘。多集共用一张盘时，能确认分集顺序就可以在同盘内连播，无法确认时会请你选择盘里的标题。

Plex 等媒体库可能没有收录原盘。有媒体库通过 MoviePilot 中转时，打开电影或剧集详情时，MoviePilot-TV 会在账号有权限时查询这部作品的整理记录，不扫描媒体库目录。新整理的原盘可能需要几分钟才会出现。

通过 MoviePilot 直接播放的原盘，即使媒体库没有收录，也能从首页「继续观看」接着看，最近一周看过的那张排在最前。电影分盘记录，电视剧显示最近没看完的一集。进度只保存在这台 Apple TV 的当前账号下。

自己拷进 NAS 的原盘，或自动识别没找到的版本，可以手动查找。

1. 在「设置 → 播放」调整「蓝光原盘查找按钮」。默认「自动」会在有媒体库通过 MoviePilot 中转时显示查找入口，包括开启「只使用 MoviePilot 播放」的 Emby。只用 Emby 直连也想手动查找，选「开」。不需要手动查找可以选「关」，只收起查找入口，已经找到的原盘照常显示和播放。本机所有账号共用这项设置。
2. 在 MoviePilot-TV 搜索作品并进入详情，打开电影的播放选项或单集面板，按「查找蓝光原盘」。没有可播片源的电影，按详情页顶部的光盘图标打开播放选项。没上映的电影和没播出的单集不显示查找入口。
   如果打开的是媒体库详情页，按「查找蓝光原盘」后选择「打开 TMDB 详情」，再到电影的播放选项或对应的单集面板里查找。
3. 找到的原盘会加到「文件」里，选好后按「播放」。如果电影没找到原盘，或有些目录没读到，可以按「手动指定目录」，输入 MoviePilot 本地媒体库中包含 BDMV 的电影目录。输入框旁有文件夹按钮时，可以先选媒体库，再补全电影目录。核对后会选中这张盘，按「播放」才会打开。
   单集主动查找后，只有一张能核实的原盘时会自动选中，直接按「播放」即可。「媒体库文件」用媒体库提供的播放地址，「蓝光原盘」通过 MoviePilot 读取目录，两项可能对应同一张盘。电影已有可播文件时保留当前选择。分不清是哪张盘或哪个标题时，播放前会请你选择。
   普通文件和关联的原盘各自记进度。后来改看普通文件，仍能在「文件」里选回没看完的原盘接着看。
4. 单集选错了标题，可以选中原盘，把「标题」改成「播放时手动选择」，再按「播放」。媒体库已收录的蓝光单集，能确认原盘版本时也可以直接这样操作。对照片长选好后，下次会自动沿用能核实的选择。想找同一集的其他原盘，可以按「查找蓝光原盘」。
5. 查找结果按账号保存在本机，播放时会重新检查文件。文件移动或新增后，按「重新查找蓝光原盘」。有些目录没读到时，之前找到的盘仍可选择。起播时遇到临时网络故障，可以直接按「重试」。
6. 蓝光目录映射仅适用于 Emby 直连。找不到原盘或目录对应错了时，管理员可以在「设置 → 播放 → 蓝光目录映射」添加映射。MoviePilot 目录可以从已有媒体库中选取，也可以手动填写。保存后会在这条映射下显示目录检查结果，暂时读不到也会保留设置。选中已有映射可编辑或删除。开启「只使用 MoviePilot 播放」后，映射会保留，恢复直连后生效。同一台 Apple TV 上借用管理员账号播放的普通用户也会用到这些设置。

当前账号没有文件读取权限时，只要这台 Apple TV 已登录同一 MoviePilot 的管理员账号，就能为自己媒体库里可见的电影和单集查找、播放原盘。手动查找可能唤醒 NAS。原盘须完整、未加密，位于 MoviePilot 能访问的本地媒体库目录（包括挂载的 NAS 目录）。NFO 文件能帮助核对作品，无需专门开启 NFO 刮削。

### 预告片

开启应用内播放后，电影和剧集详情页找到可用来源时会显示「预告」按钮。优先用内置播放器播放媒体库里的本地预告片，不影响正片观看进度。已经出画面后播放中断，应用会提示重试，不会自动重播或跳转。

没有本地预告片或本地线路都无法起播时，应用会使用找到的 YouTube 链接。GitHub 发布的 IPA、续签脚本安装版和 Xcode Debug 版默认先尝试在应用内播放，无法起播时再打开 YouTube App，无需自建服务。

应用内播放预告片和花絮时，和正片使用同一个播放界面。可在底部查看进度和剩余时间，按遥控器播放/暂停键暂停或继续。

YouTube 预告片沿用账号的字幕模式、首选字幕语言和默认文本样式。默认优先显示简体中文，找不到匹配字幕时会尝试 YouTube 提供的自动翻译，翻译不可用时回退到原文。有字幕时，可以用底部的字幕按钮开关字幕，在「…」里调整字幕延迟。应用内字幕不可用时会尝试使用片源自带的字幕，系统直接显示的字幕无法调整延迟。没有可用字幕时，视频仍可播放。

想直接打开 YouTube App，可在「设置 → 关于 → 高级」开启「用 YouTube App 看预告片」。这个开关默认关闭，不影响本地预告片和花絮。普通 Xcode Release 构建默认直接打开 YouTube App，不显示这个开关。

- Emby 直连和 Jellyfin 可提供本地预告片和 YouTube 链接。Plex 可提供本地预告片。找不到本地和 YouTube 预告片时，有幕后制作、特辑或访谈的作品会显示「花絮」。Plex Pass 的授权在线花絮不在支持范围内。
- Jellyfin 和 Plex 的预告片需要 MoviePilot 管理员账号能读取服务器配置，且 Apple TV 能直连该服务器。开启「只使用 MoviePilot 播放」时不直连查询。
- 管理员账号还可用 MoviePilot 中配置的 TMDB 查询 YouTube 预告片。剧集先查当前季，再查整剧。

## 安装指南

> [!TIP]
> 想在应用内播放 YouTube 预告片，推荐安装项目发布的 IPA，或按方式三使用项目自带的脚本安装。手动构建自用 Release 版时，请在编译前设置 `MPTV_YOUTUBE_IN_APP=YES`。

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

考虑到审核风险，社区 TestFlight 版可能未启用 YouTube 预告片的应用内播放。按项目默认配置，YouTube 链接会通过 YouTube App 打开，本地预告片和花絮仍可在应用内播放。

社区用户 [EricCartman9969](https://github.com/EricCartman9969) 提供了个人 TestFlight，可通过以下链接加入：

https://testflight.apple.com/join/UK3qEnVU

> [!WARNING]
> 该 TestFlight 由社区用户自行维护，并非本项目官方发布渠道。
>
> 不保证长期更新、持续可用或与最新源码版本保持一致；测试名额、构建有效期及后续维护均由提供者决定。

### 方式三：通过 Xcode 源码构建

#### 准备工作

推荐使用 Xcode 27 系列（Swift 6.4）和 macOS Tahoe 26.6 或更高版本。其他组合请查看 [Apple 的 Xcode 系统要求](https://developer.apple.com/xcode/system-requirements)和 [AetherEngine 支持的工具链](https://github.com/superuser404notfound/AetherEngine/blob/8.1.0/docs/installation.md#requirements)。

#### 构建步骤
1. 克隆项目代码：
   ```sh
   git clone --filter=blob:none https://github.com/CHANTXU64/MoviePilot-TV.git
   cd MoviePilot-TV

   # 如需指定版本，可切换到对应的 tag，例如
   # git checkout tags/v0.102.0
   ```
2. 使用 Xcode 打开 `MoviePilot-TV.xcodeproj`。
3. 选择你的真实 Apple TV 设备（需在同一局域网并已配对）。
4. 为主 App 和 Top Shelf 扩展在 **Signing & Capabilities** 中选择自己的同一开发者团队，并在项目 **Build Settings** 中设置 `APP_BUNDLE_IDENTIFIER`（例如 `com.yourname.MoviePilotTV`）。主 App 使用此标识，扩展使用其 `.TopShelf` 子标识。
   项目级 `APP_GROUP_IDENTIFIER` 默认派生为 `group.$(APP_BUNDLE_IDENTIFIER)`，例如 `group.com.yourname.MoviePilotTV`；两个 target 的 entitlements、共享缓存和共享 Keychain 都使用这个值。确认该 Group 已[注册到自己的团队](https://developer.apple.com/help/account/identifiers/register-an-app-group)，并为两个 App ID 启用对应的 App Groups 授权；Xcode 自动签名可管理这些配置。已有自己团队的 Group 时，只需在项目级覆盖 `APP_GROUP_IDENTIFIER`，不要分别修改 entitlements 或 Swift 常量，也不要全局覆盖 `PRODUCT_BUNDLE_IDENTIFIER`。
5. 选择一种方式编译并安装。

   - **使用项目自带脚本（推荐）**。脚本默认安装 Release 版，支持在应用内播放 YouTube 预告片。将 `com.yourname.MoviePilotTV` 换成第 4 步设置的 Bundle ID，在项目根目录运行以下命令。

     ```sh
     BUNDLE_ID="com.yourname.MoviePilotTV" bash scripts/apple-tv-renew.sh --force
     ```

   - **使用 Xcode**。默认的 Debug 版支持在应用内播放 YouTube 预告片。若要在自用的 Release 版中启用此功能，请在项目的 **Build Settings** 中搜索 `MPTV_YOUTUBE_IN_APP`，将 **Release** 设为 `YES`。点击 **Run**（`Cmd + R`）安装。为 TestFlight 归档时，建议保留或恢复默认值 `NO`。

6. **续签（可选）**。免费账号签名的应用有效期通常为 7 天，可使用 [Sideloadly](https://sideloadly.io/) 或运行项目自带的脚本续签。

   ```sh
   BUNDLE_ID="com.yourname.MoviePilotTV" bash scripts/apple-tv-renew.sh
   ```

   本机构建配置匹配、主 App 和 Top Shelf 签名都有效时，脚本会跳过安装。需要重新构建和安装时加上 `--force`。重新构建不保证延长签名有效期。高级配置见[签名与打包说明](docs/signing-and-packaging.md#源码构建与续签)。

## 开发与测试

日常快速构建运行 `python3 scripts/test-tvos.py`，默认不执行测试；推送前完整验收使用 `python3 scripts/test-tvos.py --full --runtime <版本>`，用 `--runtime` 指定版本时只跑该版本的全套测试；去掉 `--runtime` 才会逐个版本跑 18.5、26.5 和最新的 27.x。脚本使用独立构建目录和临时模拟器，Xcode Test 也使用独立测试 App，避免影响日常开发和登录数据。完整命令见 [AGENTS.md](AGENTS.md)，签名、Top Shelf 和发布打包的技术细节见[签名与打包说明](docs/signing-and-packaging.md)。

### 后端兼容性测试

如需使用自己的 MoviePilot 后端验证 TV 端接口、图片和功能兼容性，请先阅读 [后端兼容性测试文档](docs/backend-compatibility-tests.md)。真实后端测试可能包含副作用套件，运行前请确认测试范围。

### UI 预览测试分支

UI 预览测试请切到 `ai/ui-preview-mode` 分支，该分支不计划合并到 `main`。Debug 构建运行时添加启动参数 `-uiPreviewMode`。

## 反馈与贡献

- **提交 Bug**：请务必提供 MoviePilot 版本号、相关截图和复现步骤。
- **功能建议**：本项目专注提供基础的客厅浏览和订阅体验，过于复杂的后端配置管理等需求暂不考虑。
- **贡献代码**：代码采用纯 Swift 编写。提交 PR 前请确保在真实 Apple TV 上测试过。

## 协议声明

本项目按 **[GPL-3.0](LICENSE)** 发布，并附带应用商店例外条款。你可以自由使用、修改和分发；分发修改版时，需要同样按 GPL-3.0 公开源码。

- 电视直播的节目单、换台和录制功能改自 [Sodalite](https://github.com/superuser404notfound/Sodalite)，连接直播服务器的部分改自 [Plozz](https://github.com/brandomoore/Plozz)，都按 GPL-3.0 提供。
- 播放界面的部分代码改自 [Swiftfin](https://github.com/jellyfin/Swiftfin)，这些文件头部标注了 MPL-2.0，仍按 MPL-2.0 提供。
- 改用 GPL-3.0 之前发布的版本，仍按当时的 CC0 1.0 Universal 提供。

应用还内置了播放内核 [AetherEngine](https://github.com/superuser404notfound/AetherEngine)、FFmpeg 等第三方组件，各自遵循原有许可，完整列表和许可原文见应用内「设置 → 关于 → 第三方软件许可」。

## 鸣谢

界面及交互设计参考了 **[MoviePilot-Frontend](https://github.com/jxxghp/MoviePilot-Frontend)** 与 Apple TV 官方应用，对相关开发者表示感谢。原项目的相关参考代码和逻辑遵循原作者的 **MIT License**。
