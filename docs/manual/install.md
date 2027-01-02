# 安装、登录与多账号

[返回 README](../../README.md) · **安装与多账号** · [播放与蓝光](playback.md) · [预告、试看与直播](features.md) · [版本与常见问题](faq.md)

## 安装方式对比

前置要求：Apple TV 运行 **tvOS 18.4 及以上**；局域网或公网可访问已部署的 [MoviePilot](https://github.com/jxxghp/MoviePilot)；如需播放影片，先在 MoviePilot 中配置媒体服务器。

| 方式 | 适用场景 | 应用内看 YouTube 预告片 |
| --- | --- | --- |
| [IPA 自签侧载](#方式一ipa-自签侧载) | 多数用户，版本最及时 | 支持 |
| [社区 TestFlight](#方式二社区-testflight) | 不想自己签名 | 通常跳转 YouTube App |
| [Xcode 源码构建](#方式三xcode-源码构建) | 有 Mac、熟悉 Xcode | 支持（见下方说明） |

## 方式一：IPA 自签侧载

1. 到 [Releases](https://github.com/CHANTXU64/MoviePilot-TV/releases) 下载最新版本的 `MoviePilot-TV-unsigned.ipa`。
2. 用支持 tvOS 的侧载工具签名安装，例如 [ATVloadly](https://github.com/bitxeno/atvloadly)（可装在 NAS、Mac 或 Windows 上，能自动续签，[已有成功案例](https://github.com/CHANTXU64/MoviePilot-TV/issues/1)）。需要一个 Apple ID，步骤见 [ATVloadly 中文说明](https://github.com/bitxeno/atvloadly/blob/master/docs/readme/README_cn.md)。

注意点：
- IPA 已包含 Top Shelf 主屏推荐扩展，侧载工具若提供「移除扩展」选项，**不要勾选**。
- 免费 Apple ID 签名 7 天后过期会导致闪退；保持 ATVloadly 运行可自动续签。
- 更新时直接用同一 Apple ID 覆盖安装新版 IPA，无需卸载旧版。

## 方式二：社区 TestFlight

社区用户 [EricCartman9969](https://github.com/EricCartman9969) 维护的个人测试渠道：

https://testflight.apple.com/join/UK3qEnVU

> [!WARNING]
> 该 TestFlight 由社区用户个人维护，非官方渠道。版本号、名额与持续可用性由维护者决定。

## 方式三：Xcode 源码构建

推荐 **Xcode 27 系列（Swift 6.4）** 与 **macOS Tahoe 26.6 及以上**。其他工具链要求见 [Apple Xcode 系统要求](https://developer.apple.com/xcode/system-requirements) 与 [AetherEngine 构建要求](https://github.com/superuser404notfound/AetherEngine/blob/8.1.0/docs/installation.md#requirements)。

1. 克隆仓库：

   ```sh
   git clone --filter=blob:none https://github.com/CHANTXU64/MoviePilot-TV.git
   cd MoviePilot-TV

   # 如需指定发布版本，切换到对应 tag，例如：
   # git checkout tags/v1.0.0
   ```

2. 用 Xcode 打开 `MoviePilot-TV.xcodeproj`，连接已配对的 Apple TV。
3. 在 **Signing & Capabilities** 中，为主 App 和 Top Shelf 扩展选择同一个开发者团队。
4. 在项目 **Build Settings** 中修改 `APP_BUNDLE_IDENTIFIER` 为自己的标识（如 `com.yourname.MoviePilotTV`）；扩展标识与 App Group 会自动派生，无需逐项修改。
5. 选择构建安装方式：

   - **自带脚本（推荐，默认启用应用内 YouTube 预告片）**：

     ```sh
     BUNDLE_ID="com.yourname.MoviePilotTV" bash scripts/apple-tv-renew.sh --force
     ```

   - **Xcode 直接运行**：按 `Cmd + R`。Debug 配置默认开启应用内 YouTube 预告片；自用 Release 如需该功能，在 **Build Settings** 中将 `MPTV_YOUTUBE_IN_APP` 的 Release 值改为 `YES`。

6. 免费账号到期前再次运行脚本即可续签（也可用 [Sideloadly](https://sideloadly.io/)）：

   ```sh
   BUNDLE_ID="com.yourname.MoviePilotTV" bash scripts/apple-tv-renew.sh
   ```

App Group 授权、自定义共享组及脚本环境变量详见[签名与打包说明](../signing-and-packaging.md#源码构建与续签)。

## 登录与首次使用引导

输入浏览器访问 MoviePilot 时使用的完整地址（例如 `http://192.168.1.5:3000`）、用户名和密码登录。

- 暂不支持扫码登录。
- 暂不支持双因素认证（MFA/2FA），需在 MoviePilot 中关闭后再登录。

首次登录会引导选择常用的媒体服务器等设置，跳过后可在「设置 → 关于 → 首次使用引导」重开。

## 多账号与权限

在「设置」顶部进入账号页，可添加、切换或移除账号。

- 每个账号的搜索记录、播放记忆和大部分设置分开保存，所有账号共用的设置旁有多人图标。
- 有两个及以上账号时，可开启「启动时选择账号」。

### 分开记录观看进度

没绑定媒体服务器账号也能播放，但进度会和家人混在一起。要分开记录，每个人在 MoviePilot 网页「个人信息 → 账号绑定」里绑定自己的媒体服务器账号。

配置 Plex 服务器时填写的 `X-Plex-Token` 不属于个人账号绑定。

### 普通账号与权限配置

日常家庭使用给普通账号即可。若在这台 Apple TV 上同时添加了**同一个 MoviePilot 的管理员账号**，普通账号无需切号即可使用[单集试看](features.md#单集试看)、[蓝光原盘查找](playback.md#蓝光原盘)以及 Emby 直连（含 Emby 直播）。

> [!NOTE]
> 添加管理员账号后，使用这台 Apple TV 的人也可以主动切换到该管理员账号。

普通账号可见的页面由管理员在 MoviePilot 网页「用户管理 → 编辑用户 → 权限设置」控制：

| 需要开放的功能 | MoviePilot 权限项 |
| --- | --- |
| 推荐页 | 发现 → 推荐 |
| 探索页、影片详情、聚合搜索 | 发现 → 探索 |
| 浏览和播放媒体库 | 媒体库（MoviePilot `v3.4.2` 起） |
| 电影 / 电视剧订阅 | 订阅 → 电影订阅、电视剧订阅 |
| 订阅更新日历 | 订阅 → 订阅日历（`v3.4.0` 起） |
| 热门订阅与订阅分享 | 订阅 → 订阅分享（`v3.4.0` 起） |
| 单集试看 | 订阅 → 电视剧订阅，以及媒体库；本机还要添加管理员账号 |
| 搜索资源与字幕 | 搜索 → 资源搜索 |
| 状态页（下载与整理历史） | 管理 → 下载管理、媒体整理 |

没有权限的页面不会显示。旧版 MoviePilot 没有细分权限时，勾选对应大类即可。

## 主屏推荐与常用操作

### Apple TV 主屏推荐（Top Shelf）

![Apple TV 主屏推荐](../../screenshots/topshelf.jpg)

把 MoviePilot-TV 放在 Apple TV 主屏最顶行，选中图标时会显示推荐影片。显示什么内容可在「设置 → Apple TV 主屏与搜索页推荐」里选。

### 快捷操作

- **长按卡片**：收藏、标为已看、编辑订阅、识别影视信息等；长按单集打开播放选项。
- **连按两下 ⏯**：跳过片头、播放下一集，试看时打开订阅面板，在订阅日历里回到今天。
