import class AetherEngine.AetherEngine
import Foundation

/// 应用里带着的一个第三方组件和它的许可，系统页「第三方软件许可」逐个列出。
nonisolated struct ThirdPartyNotice: Identifiable, Hashable, Sendable {
  /// 一份许可原文：随应用打包的 `Licenses/<resource>.txt`，照组件发布时附带的许可文件或源码里的版权通知，不改许可条文。
  nonisolated struct LicenseText: Hashable, Sendable {
    /// 一个组件有多份原文时的标题。
    let title: String?
    let resource: String
  }

  let name: String
  /// 许可的简称，列表行右侧显示。
  let license: String
  /// 给用户看的说明：第一条是用途（列表聚焦时显示在右侧），之后是版权和源码或项目主页。
  let details: [String]
  let texts: [LicenseText]

  var id: String { name }
}

/// 第三方组件清单。播放内核 AetherEngine 和它带进来的组件按引擎的 docs/licensing.md 要求声明：
/// 引擎指向构建用的确切版本，附 LGPL v3 和它引用的 GPL v3 原文；FFmpeg、libzvbi 附许可原文和构建源码
/// （FFmpegBuild 的构建脚本里公开了对 FFmpeg 的补丁和对 libzvbi 的删改）；libdovi、Anime4K 附原作者的版权声明。
/// AetherEngine 包里的 SMBClient 只在链接 `AetherEngineSMB` 时才编入，本应用不链接，不列出。
nonisolated enum ThirdPartyNotices {
  /// 和 Package.resolved 里锁定的版本一致（有测试核对）：LGPL 要求指向构建时用的那一版源码。
  static let aetherEngineVersion = AetherEngine.version
  static let ffmpegBuildVersion = "4.5.0"
  /// 字幕自带样式用的预编译包和它带进来的库；源码链接必须指向构建时用的那一版。
  static let swiftLibassVersion = "1.5.4"
  static let libassVersion = "0.17.5"
  static let freetypeVersion = "2.15.0"
  static let harfbuzzVersion = "8.5.0"
  static let fribidiVersion = "1.0.14"
  static let fontconfigVersion = "2.15.0"
  static let libpngVersion = "1.6.43"

  private static let ffmpegBuildSource =
    "源码（FFmpegBuild \(ffmpegBuildVersion)）：https://github.com/superuser404notfound/FFmpegBuild/tree/\(ffmpegBuildVersion)"

  static let all: [ThirdPartyNotice] = [
    ThirdPartyNotice(
      name: "AetherEngine",
      license: "LGPL-3.0 + 例外",
      details: [
        "播放内核，负责应用内播放。",
        "许可例外：可经第三方应用商店/测试分发平台分发，覆盖平台签名、DRM 和重链接限制；原文见 APP STORE / DRM EXCEPTION。",
        "Copyright (C) 2026 Vincent Herbst",
        "源码（\(aetherEngineVersion)）：https://github.com/superuser404notfound/AetherEngine/tree/\(aetherEngineVersion)",
      ],
      texts: [
        .init(title: "AetherEngine 许可", resource: "AetherEngine-LICENSE"),
        .init(title: "GNU GPL v3（LGPL v3 引用）", resource: "GPL-3.0"),
      ]),
    ThirdPartyNotice(
      name: "FFmpeg",
      license: "LGPL-2.1+",
      details: ["解码音视频，读取各种格式的视频文件。", ffmpegBuildSource, "项目主页：https://ffmpeg.org"],
      texts: [.init(title: nil, resource: "LGPL-2.1")]),
    ThirdPartyNotice(
      name: "dav1d",
      license: "BSD-2-Clause",
      details: ["解码 AV1 视频。", "项目主页：https://code.videolan.org/videolan/dav1d"],
      texts: [
        .init(title: "dav1d 库许可", resource: "dav1d-BSD-2-Clause"),
        .init(title: "AetherEngine 里的胶片颗粒合成（移植自 dav1d）", resource: "dav1d-FilmGrain-BSD-2-Clause"),
      ]),
    ThirdPartyNotice(
      name: "zimg",
      license: "WTFPL",
      details: ["缩放画面、转换色彩。", "项目主页：https://github.com/sekrit-twc/zimg"],
      texts: [.init(title: nil, resource: "zimg-WTFPL")]),
    ThirdPartyNotice(
      name: "libzvbi",
      license: "LGPL-2.0+ / MIT",
      details: ["解码图文电视（Teletext）字幕。", ffmpegBuildSource],
      texts: [
        .init(title: "GNU Lesser General Public License v2.1", resource: "LGPL-2.1"),
        .init(title: "部分文件的 MIT 许可", resource: "libzvbi-ure-MIT"),
      ]),
    ThirdPartyNotice(
      name: "libdovi",
      license: "MIT",
      details: [
        "处理杜比视界的画面信息。",
        "Copyright (c) quietvoid and contributors",
        "项目主页：https://github.com/quietvoid/dovi_tool",
      ],
      texts: [.init(title: nil, resource: "LibDovi-LICENSE")]),
    ThirdPartyNotice(
      name: "Anime4K",
      license: "MIT",
      details: ["动画画面的放大算法。", "Copyright (c) 2019-2021 bloc97", "项目主页：https://github.com/bloc97/Anime4K"],
      texts: [.init(title: nil, resource: "Anime4K-MIT")]),
    ThirdPartyNotice(
      name: "Swiftfin",
      license: "MPL-2.0",
      details: [
        "播放界面改自 Swiftfin。",
        "Copyright (c) Jellyfin & Jellyfin Contributors",
        "改动后的源码：https://github.com/CHANTXU64/MoviePilot-TV",
        "项目主页：https://github.com/jellyfin/Swiftfin",
        "许可原文：https://mozilla.org/MPL/2.0/",
      ],
      texts: []),
    ThirdPartyNotice(
      name: "Sodalite",
      license: "GPL-3.0 + 例外",
      details: [
        "电视直播的节目单、换台和录制改自 Sodalite。",
        "许可例外：可经第三方应用商店/测试分发平台分发，覆盖平台签名、DRM 和重链接限制；原文见 APP STORE / DRM EXCEPTION。",
        "Copyright (C) 2026 Vincent Herbst",
        "改动后的源码：https://github.com/CHANTXU64/MoviePilot-TV",
        "项目主页：https://github.com/superuser404notfound/Sodalite",
      ],
      texts: [
        .init(title: "Sodalite 许可", resource: "Sodalite-LICENSE"),
        .init(title: "GNU GPL v3", resource: "GPL-3.0"),
      ]),
    ThirdPartyNotice(
      name: "Plozz",
      license: "GPL-3.0 + 例外",
      details: [
        "连接直播服务器的部分改自 Plozz。",
        "许可例外：可经 App Store 等平台分发，保留平台要求的签名和 DRM。",
        "Copyright (c) 2026 Brandon Moore",
        "改动后的源码：https://github.com/CHANTXU64/MoviePilot-TV",
        "项目主页：https://github.com/brandomoore/Plozz",
      ],
      texts: [
        .init(title: "Plozz 许可", resource: "Plozz-LICENSE"),
        .init(title: "GNU GPL v3", resource: "GPL-3.0"),
      ]),
    ThirdPartyNotice(
      name: "Kingfisher",
      license: "MIT",
      details: ["加载和缓存海报图片。", "项目主页：https://github.com/onevcat/Kingfisher"],
      texts: [.init(title: nil, resource: "Kingfisher-LICENSE")]),
    ThirdPartyNotice(
      name: "MediaAccessibilityKit",
      license: "MIT",
      details: ["按系统的字幕样式设置显示字幕。", "项目主页：https://github.com/LePips/MediaAccessibilityKit"],
      texts: [.init(title: nil, resource: "MediaAccessibilityKit-LICENSE")]),
    ThirdPartyNotice(
      name: "swift-libass",
      license: "MIT",
      details: [
        "libass 的 Swift 包和预编译 xcframework。",
        "Copyright (c) 2024 Mihai Șeremet",
        "本应用使用其 fork，重建了 FreeType 2.15.0 以支持系统苹方的新字体格式。",
        "源码（\(swiftLibassVersion)）：https://github.com/CHANTXU64/swift-libass/tree/\(swiftLibassVersion)",
      ],
      texts: [.init(title: nil, resource: "swift-libass-MIT")]),
    ThirdPartyNotice(
      name: "libass",
      license: "ISC",
      details: [
        "按片源自带的样式绘制 ASS / SSA 字幕。",
        "Copyright (C) 2006-2016 libass contributors",
        "源码（libass \(libassVersion)）：https://github.com/libass/libass/tree/\(libassVersion)",
        "二进制包（swift-libass \(swiftLibassVersion)）：https://github.com/CHANTXU64/swift-libass/tree/\(swiftLibassVersion)",
      ],
      texts: [.init(title: nil, resource: "libass-ISC")]),
    ThirdPartyNotice(
      name: "FreeType",
      license: "FTL",
      details: [
        "libass 用来渲染字幕字体。",
        "Copyright 1996-2002, 2006 by David Turner, Robert Wilhelm, and Werner Lemberg",
        "源码（\(freetypeVersion)）：https://github.com/freetype/freetype/tree/VER-2-15-0",
        "项目主页：https://www.freetype.org",
      ],
      texts: [.init(title: nil, resource: "FreeType-FTL")]),
    ThirdPartyNotice(
      name: "HarfBuzz",
      license: "MIT",
      details: [
        "libass 用来排版复杂文字。",
        "Copyright © 2010-2023 Google, Inc. 及 HarfBuzz 贡献者",
        "源码（\(harfbuzzVersion)）：https://github.com/harfbuzz/harfbuzz/tree/\(harfbuzzVersion)",
      ],
      texts: [.init(title: nil, resource: "HarfBuzz-MIT")]),
    ThirdPartyNotice(
      name: "fontconfig",
      license: "MIT",
      details: [
        "libass 依赖的字体配置库；本应用使用系统 CoreText 提供字体。",
        "Copyright © 2000-2003 Keith Packard 及 fontconfig 贡献者",
        "源码（\(fontconfigVersion)）：https://github.com/fontconfig/fontconfig/tree/\(fontconfigVersion)",
      ],
      texts: [.init(title: nil, resource: "fontconfig-LICENSE")]),
    ThirdPartyNotice(
      name: "libpng",
      license: "libpng",
      details: [
        "FreeType 的可选依赖；本应用重建的 FreeType 关闭了 PNG 位图支持（FT_DISABLE_PNG），目前不参与渲染。",
        "Copyright (c) 1995-2024 The PNG Reference Library Authors",
        "源码（\(libpngVersion)）：https://github.com/pnggroup/libpng/tree/v\(libpngVersion)",
      ],
      texts: [.init(title: nil, resource: "libpng-LICENSE")]),
    ThirdPartyNotice(
      name: "FriBidi",
      license: "LGPL-2.1+",
      details: [
        "libass 用来处理从右到左的文字。",
        "Copyright (C) 2004-2020 Behdad Esfahbod",
        "源码（\(fribidiVersion)）：https://github.com/fribidi/fribidi/tree/v\(fribidiVersion)",
        "本项目以静态库链接；应用源码公开（https://github.com/CHANTXU64/MoviePilot-TV），可重新构建并用修改后的 FriBidi 替换该库。",
      ],
      texts: [.init(title: nil, resource: "LGPL-2.1")]),
    ThirdPartyNotice(
      name: "SwiftDate",
      license: "MIT",
      details: ["处理日期和时间。", "项目主页：https://github.com/malcommac/SwiftDate"],
      texts: [.init(title: nil, resource: "SwiftDate-LICENSE")]),
    ThirdPartyNotice(
      name: "SwiftUI-Flow",
      license: "MIT",
      details: ["让标签等内容自动换行排列。", "项目主页：https://github.com/tevelee/SwiftUI-Flow"],
      texts: [.init(title: nil, resource: "SwiftUI-Flow-LICENSE")]),
  ]

  /// 随应用打包的许可原文；文件缺失或读不出时为 nil。
  static func text(_ resource: String, in bundle: Bundle = .main) -> String? {
    guard let url = bundle.url(forResource: resource, withExtension: "txt") else { return nil }
    return try? String(contentsOf: url, encoding: .utf8)
  }
}
