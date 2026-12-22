//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Strings/Strings.swift、Translations/zh-Hans.lproj/Localizable.strings
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：Swiftfin 的 SwiftGen 生成文件只保留播放器用到的键，取值直接写入 Swiftfin 的简体中文翻译（缺译时用英文原文）。
//

import Foundation

// swiftlint:disable all
nonisolated enum L10n {

    static let audio = "音频"
    static let audioDelay = "音频延迟"
    static let subtitleLoadFailed = "字幕加载失败。请在「字幕」菜单中重试或选择其他轨道。"
    static let audioDropped = "此片源的音频无法播放，可尝试其他版本或媒体服务器 App。"
    static let audioDroppedWithTracks = "当前音频无法播放，可在「音频」菜单切换音轨。"
    static let auto = "自动"
    static let bitsPerSecond = "bps"
    static let cancel = "取消"
    static let captionStyleSettings = "打开系统字幕样式设置"
    static let chapters = "章节"
    static let close = "关闭"
    static let closePlayer = "关闭播放器"
    static let closePlayerWarning = "您确定要关闭播放器吗？"
    static let decrease = "递减"
    static let disabled = "禁用"
    static let dismiss = "忽略"
    static func endsAt(_ p1: Any) -> String {
        String(format: "结束于 %@", String(describing: p1))
    }
    static func episodeNumber(_ p1: Any) -> String {
        String(format: "第 %1$@ 集", String(describing: p1))
    }
    static let error = "错误"
    static let fromBeginning = "从头播放"
    static let gigabitsPerSecond = "Gbps"
    static let increase = "递增"
    static let info = "简介"
    static let kilobitsPerSecond = "kbps"
    static let landscape = "剧照"
    static let live = "现场直播"
    static let maximum = "最大限度"
    static let megabitsPerSecond = "Mbps"
    static let menu = "菜单"
    static let nextChapter = "下一章节"
    static let `none` = "无"
    static let off = "关"
    static let ok = "确定"
    static let on = "开"
    static let people = "演员"
    static let pictureInPicture = "画中画"
    static let playNextItem = "下一集"
    static let playPreviousItem = "上一集"
    static let playback = "播放"
    static let playbackQuality = "播放质量"
    static let playbackSpeed = "播放速度"
    static let portrait = "海报"
    static func posterAccessibilityStartTime(_ p1: Any) -> String {
        String(format: "开始时间：%1$@", String(describing: p1))
    }
    static let previousChapter = "上一章节"
    static let primarySubtitles = "首选字幕"
    static let queue = "选集"
    static let reset = "重置"
    static let resolution = "分辨率"
    static let retry = "重试"
    static func seasonAndEpisode(_ p1: Any, _ p2: Any) -> String {
        String(format: "第 %1$@ 季第 %2$@ 集", String(describing: p1), String(describing: p2))
    }
    static let secondarySubtitleDelay = "辅助字幕延迟"
    static let secondarySubtitles = "辅助字幕"
    static let showOnSkipBack = "向后跳转时显示"
    static let skip = "跳转"
    static let square = "盘面"
    static let subtitleDelay = "字幕延迟"
    static let subtitleTrack = "轨道"
    static let subtitles = "字幕"
    static let system = "跟随系统"
    static let terabitsPerSecond = "Tbps"
    static let textStyle = "文本样式"
    static let trickplays = "进度条预览图"
    static let unableToOpenSettings = "无法打开设置"
    static let unableToSeek = "无法跳转。请重试。"
    static let unknown = "未知"
    static let unknownError = "未知错误"
    static let version = "版本"
}
