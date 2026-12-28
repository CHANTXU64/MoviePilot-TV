//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Objects/VideoPlayerActionButton.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：删去 iOS 分支；去掉 Swiftfin 设置存储用的 `Storable` 一致性；图标名改从 `AppSymbol` 取；新增「版本」（`versions`）和「画面比例」（`videoScale`）；
// 「播放」（`playbackSettings`）换成「分段」（`parts`）。
//

enum VideoPlayerActionButton: String, CaseIterable, Displayable, Equatable, Identifiable, SystemImageable {

    case audio
    case audioOffset
    case pictureInPicture
    case playbackSpeed
    case parts
    case playNextItem
    case playPreviousItem
    case nextChapter
    case previousChapter
    case subtitles
    case subtitleOffset
    case versions
    case videoScale

    var displayTitle: String {
        switch self {
        case .audio:
            L10n.audio
        case .audioOffset:
            L10n.audioDelay
        case .pictureInPicture:
            L10n.pictureInPicture
        case .playbackSpeed:
            L10n.playbackSpeed
        case .parts:
            L10n.part
        case .playNextItem:
            L10n.playNextItem
        case .playPreviousItem:
            L10n.playPreviousItem
        case .nextChapter:
            L10n.nextChapter
        case .previousChapter:
            L10n.previousChapter
        case .subtitles:
            L10n.subtitles
        case .subtitleOffset:
            L10n.subtitleDelay
        case .versions:
            L10n.version
        case .videoScale:
            L10n.videoScale
        }
    }

    var id: String {
        rawValue
    }

    var systemImage: String {
        switch self {
        case .audio: AppSymbol.audioTrack
        case .audioOffset: AppSymbol.audioOffset
        case .pictureInPicture: AppSymbol.pictureInPicture
        case .playbackSpeed: AppSymbol.playbackSpeed
        case .parts: AppSymbol.playbackPart
        case .playNextItem: AppSymbol.nextItem
        case .playPreviousItem: AppSymbol.previousItem
        case .nextChapter: AppSymbol.nextChapter
        case .previousChapter: AppSymbol.previousChapter
        case .subtitles: AppSymbol.subtitlesOn
        case .subtitleOffset: AppSymbol.subtitleOffset
        case .versions: AppSymbol.playbackVersion
        case .videoScale: AppSymbol.videoScale
        }
    }

    var secondarySystemImage: String {
        switch self {
        case .pictureInPicture: AppSymbol.exitPictureInPicture
        case .subtitles: AppSymbol.subtitlesOff
        default:
            systemImage
        }
    }

    static var supportedCases: [Self] {
        allCases
    }

}
