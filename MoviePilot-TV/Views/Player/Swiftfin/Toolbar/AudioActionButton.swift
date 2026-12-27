//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Views/VideoPlayer/Components/Toolbar/ActionButtons/AudioActionButton.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：音轨直接列在菜单里（内联选择器），点开按钮一步选完，不再套一层「音频」子菜单。
//

import SwiftUI

extension VideoPlayer.PlaybackControls.Toolbar.ActionButtons {

    struct Audio: View {

        @ViewContextContains(.isInMenu)
        private var isInMenu

        @Environment(MediaSession.self)
        private var mediaSession

        private var selectedAudioStreamIndex: Int? {
            mediaSession.playbackItem?.selectedAudioStreamIndex
        }

        private var systemImage: String {
            if selectedAudioStreamIndex == nil {
                VideoPlayerActionButton.audio.secondarySystemImage
            } else {
                VideoPlayerActionButton.audio.systemImage
            }
        }

        @ViewBuilder
        private func content(playbackItem: MediaPlayerItem) -> some View {
            @Bindable
            var playbackItem = playbackItem

            Picker(L10n.audio, selection: $playbackItem.selectedAudioStreamIndex) {
                ForEach(playbackItem.audioStreams, id: \.index) { stream in
                    Text(stream.displayTitle ?? L10n.unknown)
                        .tag(stream.index as Int?)
                }
            }
            .pickerStyle(.inline)
            .labelsHidden()
        }

        var body: some View {
            if let playbackItem = mediaSession.playbackItem {
                Menu(L10n.audio, systemImage: systemImage) {
                    if isInMenu {
                        content(playbackItem: playbackItem)
                    } else {
                        Section(L10n.audio) {
                            content(playbackItem: playbackItem)
                        }
                    }
                }
                .menuOrder(.fixed)
                .disabled(!mediaSession.canControlPlayback)
            }
        }
    }
}
