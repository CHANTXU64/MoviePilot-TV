//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Views/VideoPlayer/Components/Toolbar/ActionButtons/PlaybackRateActionButton.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：按当前播放路径提供倍速选项，勾选引擎实际采用的速度。
//

import SwiftUI

extension VideoPlayer.PlaybackControls.Toolbar.ActionButtons {

    struct PlaybackRateMenu: View {

        @Environment(MediaSession.self)
        private var mediaSession

        var body: some View {
            let rates = mediaSession.availableRates
            let selection = Binding(get: { mediaSession.effectiveRate }, set: { mediaSession.rate = $0 })

            Menu(
                L10n.playbackSpeed,
                systemImage: VideoPlayerActionButton.playbackSpeed.systemImage
            ) {
                Picker(L10n.playbackSpeed, selection: selection) {
                    ForEach(rates, id: \.self) { rate in
                        Text(rate, format: .playbackRate)
                            .tag(rate)
                    }
                }
            }
        }
    }
}
