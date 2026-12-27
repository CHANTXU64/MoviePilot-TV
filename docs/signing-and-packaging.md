# 签名与打包说明

本文面向源码构建、维护发布流程和排查签名问题的开发者。普通 IPA 安装步骤见 [README](../README.md#方式一下载-ipa-并自签侧载)。

## 苹果渠道构建检查

GitHub Release 发布供重签侧载的 IPA，可保留 TrueHD 直通。社区维护的 TestFlight 和 App Store 分发适用 [Apple 审核指南第 2.2 和 2.5.1 条](https://developer.apple.com/app-store/review/guidelines/)。默认启用的 AetherEngine 包特性 `BitstreamMediaClock` 会编入未公开的 Remote IO 属性。切换 Release 配置或关闭应用内开关都无法移除它。

1. 在用于苹果渠道的工作区打开 Xcode 的 **Package Dependencies → AetherEngine**，取消勾选 `BitstreamMediaClock` 并保存。该设置影响整个工程。侧载版本无需更改。
2. 在项目根目录执行 `python3 scripts/check-apple-distribution.py`。命令返回非零时，先处理启用的特性或无法识别的包配置。
3. 确认无误后重新归档，只上传新归档。检查脚本只读取当前工程配置，无法鉴定旧归档，也不能保证审核通过。

Xcode 归档时尚未选择分发渠道，因此检测到上述特性时会给出侧载警告，仍允许完成侧载归档。苹果渠道请使用第二步的严格检查，勿将归档成功视为检查通过。移除该特性后，播放设置会隐藏 TrueHD 直通。

## 升级播放依赖

目前 SwiftPM 通过 [mirrors.json](../MoviePilot-TV.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/configuration/mirrors.json) 将 FFmpegBuild 指向 [包含 libzvbi 0.2.47 的修复包](https://github.com/CHANTXU64/FFmpegBuild/tree/4.2.3)。镜像对之后的依赖解析也有效。

- 升级 AetherEngine 前，核对其 `Package.swift` 允许的 FFmpegBuild 版本范围、默认特性以及目标包的 `BUILD-INFO.txt`。确认仍包含 [libzvbi 安全修复](https://github.com/zapping-vbi/zvbi/security/advisories/GHSA-v8jc-895h-pqxf)。
- 上游在允许范围内已提供修复时，移除该条镜像并重新解析。否则先确认 fork 提供了兼容的已修复版本，避免仅更新锁文件。
- 核对 Xcode 解析日志的实际仓库和 `Package.resolved` 中的版本、提交号。镜像生效时锁文件中的原始 URL 可能不变。同步更新 [第三方许可](../MoviePilot-TV/Models/ThirdPartyNotices.swift)、对应许可原文和 [ThirdPartyNoticesTests](../MoviePilot-TV-Tests/ThirdPartyNoticesTests.swift) 的源码链接检查。

## IPA 打包与重签

主 App 和 Top Shelf 扩展位于同一个 IPA 内。发布包尚未使用 Apple 开发者证书签名，需要用户通过侧载工具重新签名后安装。

发布流程使用本地 ad-hoc 签名保留主 App 和扩展的 App Group 权限声明，供重签工具识别。包内不包含维护者的 provisioning profile 或私钥；这种本地签名不能用于真机安装。

CI 和 Release 工作流统一调用 `scripts/package-ipa.py`。该脚本移除开发者 profile，为主 App 和扩展写入重签所需的共享组元数据，并在生成 IPA 前验证扩展存在、签名完整和共享组一致。不要直接把关闭签名后编译出的 `.app` 压缩发布。

```bash
python3 scripts/package-ipa.py \
  --app "build/DerivedData/Build/Products/Release-appletvos/MoviePilot-TV.app" \
  --output "build/MoviePilot-TV-unsigned.ipa"
```

### 重签后 Top Shelf 不显示时

先确认侧载工具保留了 Top Shelf 扩展，并为主 App 和扩展授权同一个 App Group。只有主 App 能启动，不代表扩展已获得共享数据的权限。

App 和扩展使用同一套规则，从各自的签名中识别 `TopShelfAppGroupIdentifier` 配置的组名，或 ATVloadly/PlumeImpactor 使用的“原组名追加当前 Team ID”形式，使共享缓存和 Keychain 使用同一组。

如果其他工具采用不同的组名改写规则，需要由重签流程同步修改主 App 与扩展 Info.plist 中的 `TopShelfAppGroupIdentifier`。这是工具兼容性排查，不是普通安装步骤。

## 源码构建与续签

`scripts/apple-tv-renew.sh` 把 `BUNDLE_ID` 传给工程的 `APP_BUNDLE_IDENTIFIER`，同时派生 App Group。使用已有 Group 时，可通过 `APP_GROUP_IDENTIFIER="group.yourteam.SharedLibrary"` 覆盖；构建和产物定位会沿用同一配置。更换 Group 后需打开 App，重新生成 Top Shelf 内容。

脚本检查本机 DerivedData 中主 App、Top Shelf 和所有嵌入扩展的：

- 完整签名，以及实际签名证书是否获 profile 授权。
- Bundle ID、签名团队、App Group 与当前构建配置是否一致。
- 每个 `embedded.mobileprovision` 的授权和有效期。

只有完整产物符合当前配置，且全部 profile 未过期时才跳过。更换 Group 或团队、缺少扩展或签名损坏都会触发重新构建。脚本不会确认 Apple TV 设备端是否仍安装了该 App。

安装前会重复上述检查，并以最短剩余有效期验收 `MIN_VALID_SECONDS`（默认 5 天），不满足时停止安装。`CLEAR_PROFILE_CACHE=1` 会备份并移走该 App 及其子标识的本地 profile，保留其他 App 的缓存。

`--force` 会忽略跳过条件，强制构建和安装，但不保证 Xcode/Apple 签发新的 profile。如果仍复用未过期的 profile，应用的到期时间不会延长。

## 模拟器构建与测试

模拟器构建和测试必须保留本地签名，使用 `CODE_SIGNING_ALLOWED=YES CODE_SIGN_IDENTITY=-`，完整命令见 [AGENTS.md](../AGENTS.md#0-本项目标准验证命令)。

测试会覆盖安装主 App 和扩展。关闭签名会让 App 丢失 App Group 权限，导致首页退回静态 Top Shelf。

单元测试宿主不启动正常 App 根视图的会话加载和 Top Shelf 同步，避免测试会话覆盖用户的首页数据。测试仍通过真实系统 API 检查共享容器和 Keychain 权限。修改签名、打包或共享组后，还应核对测试结束后的共享容器访问和实际首页展示。
