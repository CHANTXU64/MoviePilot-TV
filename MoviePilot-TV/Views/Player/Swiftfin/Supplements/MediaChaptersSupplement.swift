//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Objects/MediaPlayerManager/Supplements/MediaChaptersSupplement.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：去掉 `import JellyfinAPI`；Jellyfin 类型换成 MoviePilot-TV 的同名 Emby 适配类型（见 Views/Player/SwiftfinPlayerModels.swift）。
// Swift 6 下对 `VideoPlayerSupplement` 的一致性标为 `@MainActor`（与原版 MediaQueueView.swift 的写法相同）。
// 新增 `isLoading`：服务器没有章节、播放器还在读文件里的章节时，面板先转圈。
// 章节卡用 App 的剧照卡（`StillCard`）：章节起点写在剧照左下角，下面是章节名。
//

import SwiftUI

@MainActor
struct MediaChaptersSupplement {

    let displayTitle: String = L10n.chapters
    let id: String
    let chapters: [ChapterInfo.FullInfo]
    /// 播放器还在读文件里的章节，读完后换成章节列表（见 `PlaybackChapters`）。
    var isLoading = false

    func chapterID(at seconds: Duration) -> ChapterInfo.FullInfo.ID? {
        let started = chapters.split(after: seconds, sortedBy: \.startSeconds).atOrBefore
        return (started.last ?? chapters.first)?.id
    }

    func nextChapterStart(after seconds: Duration) -> Duration? {
        chapters.split(after: seconds, sortedBy: \.startSeconds).after.first?.startSeconds
    }

    func previousChapterStart(before seconds: Duration) -> Duration? {
        let started = chapters.split(after: seconds, sortedBy: \.startSeconds).atOrBefore
        guard let current = started.last else { return chapters.first?.startSeconds }

        // Restart the current chapter once playback is more than three seconds into it.
        if seconds - current.startSeconds > .seconds(3) {
            return current.startSeconds
        }

        return started.dropLast().last?.startSeconds ?? current.startSeconds
    }
}

extension MediaChaptersSupplement: @MainActor VideoPlayerSupplement {

    var body: some View {
        ChapterOverlay(supplement: self)
    }

    private struct ChapterOverlay: View {

        @Environment(MediaSession.self)
        private var mediaSession

        var supplement: MediaChaptersSupplement

        /// 加载提示里转圈的直径：系统转圈比 `.callout` 文字高，缩到与文字齐平。
        static let indicatorDiameter: CGFloat = 32

        private func select(chapter: ChapterInfo.FullInfo) {
            guard let startSeconds = chapter.chapterInfo.startSeconds else { return }

            mediaSession.seek(to: startSeconds)
            mediaSession.setPlaybackRequestStatus(status: .playing)
        }

        var body: some View {
            if supplement.isLoading {
                // 画面不压暗，提示垫一块和简介面板相同的玻璃。
                PlayerGlassPanel {
                    HStack(spacing: 20) {
                        SizedProgressView(diameter: Self.indicatorDiameter)
                        Text("正在读取章节…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .accessibilityElement(children: .combine)
                    .padding(.horizontal, 20)
                    .frame(maxWidth: .infinity, minHeight: 80, alignment: .leading)
                }
                .padding(.top, PlayerPanelLayout.tabGap)
                .edgePadding(.horizontal)
            } else {
                VideoPlayer.PosterCollectionView(
                    data: supplement.chapters,
                    currentElementID: supplement.chapterID(at: mediaSession.seconds),
                    badge: { $0.startSeconds.formatted(.runtime) },
                    title: \.chapterInfo.displayTitle,
                    action: select
                )
            }
        }
    }
}
