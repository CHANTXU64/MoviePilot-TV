//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Views/VideoPlayer/Queue/MediaQueueView.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：选集卡用 App 的剧照卡（`StillCard`）：第几集写在剧照左下角（只列同一季，不写季），下面是集名；不显示片长。
// 正在播的一集带这一集的已播放进度。
//

import SwiftUI

@MainActor
struct MediaQueueView: @MainActor VideoPlayerSupplement {

    @Environment(MediaSession.self)
    private var mediaSession

    let queue: any MediaPlayerQueue

    var id: String {
        "Queue-\(ObjectIdentifier(queue))"
    }

    var displayTitle: String {
        L10n.queue
    }

    @ViewBuilder
    private var itemsView: some View {
        if queue.items.isNotEmpty {
            VideoPlayer.PosterCollectionView(
                data: queue.items,
                currentElementID: queue.currentEntryID,
                // 选集只列同一季，角标只写第几集，给正在播的进度条留地方。
                badge: \.snapshot.episodeLocator,
                title: \.displayTitle,
                currentProgress: { [mediaSession] in
                    guard let runtime = mediaSession.timelineRuntime, runtime > .zero else { return nil }
                    return mediaSession.timelineSeconds / runtime
                },
                action: queue.select
            )
        }
    }

    var body: some View {
        switch queue.state {
        case .content:
            itemsView

        case .initial, .loading:
            EmptyView()

        case .error:
            QueueErrorView(retry: queue.refresh)
        }
    }
}
