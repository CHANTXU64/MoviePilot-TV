//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Objects/VideoPlayerSupplementKind.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：去掉 Swiftfin 设置存储相关的 `Storable`、`SupportedCaseIterable` 一致性（设置项由 `VideoPlayerDefaults` 提供）；
// 页签只显示文字，删去没有读取方的 `systemImage` 与 `SystemImageable` 一致性；新增蓝光原盘的「标题」页签（`discTitles`）；
// 原版的「播放信息」（`playbackInformation`，全屏列出转码会话）换成「媒体信息」（`mediaDetails`）。
//

enum VideoPlayerSupplementType: String, CaseIterable, Displayable, Equatable, Identifiable {

    case info
    case chapters
    case discTitles
    #if DEBUG || TESTING
    case discScan
    #endif
    case queue
    case mediaDetails
    case people

    var displayTitle: String {
        switch self {
        case .info:
            L10n.info
        case .chapters:
            L10n.chapters
        case .discTitles:
            "标题"
        #if DEBUG || TESTING
        case .discScan:
            "蓝光扫描"
        #endif
        case .queue:
            L10n.queue
        case .people:
            L10n.people
        case .mediaDetails:
            MediaDetailsSupplement.title
        }
    }

    var id: String {
        rawValue
    }

    static let supportedCases = allCases.filter { $0 != .people }
}
