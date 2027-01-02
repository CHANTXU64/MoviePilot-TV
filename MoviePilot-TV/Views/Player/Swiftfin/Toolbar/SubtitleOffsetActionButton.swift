//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Views/VideoPlayer/Components/Toolbar/ActionButtons/SubtitleOffsetActionButton.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：按钮文案由「字幕偏移 / 辅助字幕偏移」统一为「字幕延迟 / 辅助字幕延迟」（`L10n.subtitleDelay` / `L10n.secondarySubtitleDelay`）。
//

import SwiftUI

extension VideoPlayer.PlaybackControls.Toolbar.ActionButtons {

    struct SubtitleOffset: View {

        @ViewContextContains(.isInMenu)
        private var isInMenu

        @Environment(ViewState.self)
        private var viewState
        @Environment(MediaSession.self)
        private var mediaSession

        private var primaryOffsetButton: some View {
            Button {
                if let adjustment = mediaSession.subtitleAdjustment {
                    viewState.presentGuestSupplement(adjustment)
                }
            } label: {
                if isInMenu {
                    Label(
                        L10n.subtitleDelay,
                        systemImage: VideoPlayerActionButton.subtitleOffset.systemImage
                    )

                    Text(mediaSession.playbackItem?.subtitleOffset ?? .zero, format: .playbackOffset)
                } else {
                    Label(
                        L10n.subtitleDelay,
                        systemImage: VideoPlayerActionButton.subtitleOffset.systemImage
                    )
                }
            }
        }

        var body: some View {
            if mediaSession.playbackItem?.supportsSecondarySubtitles == true {
                Menu(L10n.subtitleDelay, systemImage: VideoPlayerActionButton.subtitleOffset.systemImage) {
                    primaryOffsetButton

                    Button {
                        viewState.presentGuestSupplement(PlaybackAdjustmentSupplement.secondarySubtitleOffset)
                    } label: {
                        Text(L10n.secondarySubtitleDelay)

                        Text(mediaSession.playbackItem?.secondarySubtitleOffset ?? .zero, format: .playbackOffset)
                    }
                }
                .menuOrder(.fixed)
            } else {
                primaryOffsetButton
            }
        }
    }
}
