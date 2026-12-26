//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Views/VideoPlayer/Components/Toolbar/ActionButtons/PlaybackSettingsActionButton.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：原「播放」菜单只留「分段」，直接列在「…」菜单里。码率和分辨率是让服务器转码用的，MoviePilot-TV 只播原文件，已去掉；
// 「版本」是工具栏上的独立按钮（`Versions`），光盘标题在「标题」页签（`DiscTitlesSupplement`）。
//

import SwiftUI

extension VideoPlayer.PlaybackControls.Toolbar.ActionButtons {

    struct Parts: View {

        @Environment(MediaSession.self)
        private var mediaSession

        /// 分成几段的影片才有。
        static func isAvailable(for item: MediaPlayerItem?) -> Bool {
            item?.selectedPartID != nil
        }

        var body: some View {
            if let playbackItem = mediaSession.playbackItem, let selected = playbackItem.selectedPartID {
                Menu {
                    Picker(
                        L10n.part,
                        selection: Binding(
                            get: { playbackItem.selectedPartID ?? selected },
                            set: { id in
                                guard mediaSession.playbackItem === playbackItem else { return }
                                mediaSession.selectPart(id)
                            }
                        )
                    ) {
                        ForEach(Array(playbackItem.parts.enumerated()), id: \.element.id) { index, part in
                            Text(part.title(number: index + 1)).tag(part.id)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } label: {
                    Label(L10n.part, systemImage: VideoPlayerActionButton.parts.systemImage)

                    if let index = playbackItem.parts.firstIndex(where: { $0.id == selected }) {
                        Text(playbackItem.parts[index].title(number: index + 1))
                    }
                }
                .disabled(!mediaSession.canControlPlayback || mediaSession.isSeeking)
            }
        }
    }
}

extension PlaybackPart {
    func title(number: Int) -> String {
        let label = "第 \(number) 段"
        guard let runtimeSeconds, runtimeSeconds.isFinite, runtimeSeconds > 0 else { return label }
        return "\(label) · \(Duration.seconds(runtimeSeconds).formatted(.runtime))"
    }
}
