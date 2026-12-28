//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Extensions/JellyfinAPI/ChapterInfo.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：去掉 `import JellyfinAPI`，`ChapterInfo` 为 MoviePilot-TV 的同名 Emby 适配类型（见 SwiftfinPlayerModels.swift）；
// 卡片文字由播放器的剧照卡（`StillCard`）统一画，去掉原版的章节卡文字和 Jellyfin 主题色的选中描边。
// `FullInfo` 与扩展标为 `nonisolated`（工程默认 MainActor 隔离，海报协议的视图成员仍在主线程）；
// 章节缺图占位由调用方按条目类型给出（电影、剧集图标）。章节图原版用 `transform` 在黑底上按比例完整显示，改为 `fitsPosterImage`
// （见 PosterImage.swift）。
//

import Foundation
import SwiftUI

nonisolated extension ChapterInfo: Displayable {

    var displayTitle: String {
        name ?? .emptyDash
    }
}

extension ChapterInfo {

    // TODO: possibly remove
    //       - have ChapterInfo: Poster
    //       - build info, ImageSource pairs where required
    nonisolated struct FullInfo: Poster {

        let chapterInfo: ChapterInfo
        let titleSuffix: String?
        var displayTitle: String { chapterInfo.displayTitle + (titleSuffix ?? "") }

        struct ID: Hashable {
            let fileID: String
            let local: Duration
        }

        let id: ID
        /// 只有整片时间轴上的卡片可以发起跨段跳转。本段卡片也有稳定的文件身份。
        let partID: String?
        var localStart: Duration { id.local }
        let imageSource: ImageSource?
        let preferredPosterDisplayType: PosterDisplayType = .landscape
        let systemImage: String
        let fitsPosterImage = true

        /// 卡片时间和辅助功能都使用整片时钟，跳转始终使用段内起点。
        let startSeconds: Duration

        var subtitle: String?

        init(
            chapterInfo: ChapterInfo,
            imageSource: ImageSource? = nil,
            systemImage: String,
            currentFileID: String,
            segment: PlaybackTimeline.Segment?,
            titleSuffix: String?
        ) {
            self.chapterInfo = chapterInfo
            self.titleSuffix = titleSuffix
            self.id = ID(fileID: segment?.id ?? currentFileID, local: chapterInfo.startSeconds ?? .zero)
            self.partID = segment?.id
            self.startSeconds = (segment?.start ?? .zero) + id.local
            self.imageSource = imageSource
            self.systemImage = systemImage
        }

        func imageSources(
            for displayType: PosterDisplayType,
            environment: Empty
        ) -> [ImageSource] {
            if displayType == .landscape {
                imageSource
            }
        }

        func posterAccessibility(configuration: PosterConfiguration) -> PosterAccessibility {
            let startTime = PosterAccessibility.duration(startSeconds)

            return PosterAccessibility(
                label: displayTitle,
                value: L10n.posterAccessibilityStartTime(startTime)
            )
        }
    }
}
