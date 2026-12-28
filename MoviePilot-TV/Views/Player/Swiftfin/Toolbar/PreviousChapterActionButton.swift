//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Views/VideoPlayer/Components/Toolbar/ActionButtons/PreviousChapterActionButton.swift
//

import SwiftUI

extension VideoPlayer.PlaybackControls.Toolbar.ActionButtons {

    struct PreviousChapter: View {

        @Environment(VideoPlayer.ViewState.self)
        private var viewState
        @Environment(MediaSession.self)
        private var mediaSession

        var body: some View {
            if let supplement = viewState.supplements.compactMap({ $0 as? MediaChaptersSupplement }).first {
                Button(
                    L10n.previousChapter,
                    systemImage: VideoPlayerActionButton.previousChapter.systemImage
                ) {
                    guard let chapter = supplement.previousChapter(before: mediaSession.timelineSeconds) else { return }

                    mediaSession.selectChapter(chapter)
                }
                .disabled(supplement.previousChapter(before: mediaSession.timelineSeconds) == nil)
            }
        }
    }
}
