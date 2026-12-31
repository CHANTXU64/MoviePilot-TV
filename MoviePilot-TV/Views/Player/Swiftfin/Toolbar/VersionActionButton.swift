//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件的版本选择改自 Swiftfin：Shared/Views/VideoPlayer/Components/Toolbar/ActionButtons/PlaybackSettingsActionButton.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：「版本」从「播放」菜单里拆成工具栏上的独立按钮，和音轨、字幕并列；点开直接列出各版本，当前版本打勾。
// 选中后用当前进度调用 `playNewItem`（同原「播放」菜单）。
//

import SwiftUI

extension VideoPlayer.PlaybackControls.Toolbar.ActionButtons {

    struct Versions: View {

        @Environment(MediaSession.self)
        private var mediaSession

        /// 播放关联原盘时，单个普通版本也要能切回。切走以后原盘也留在菜单里。
        static func isAvailable(for item: MediaPlayerItem?) -> Bool {
            guard let item, let sources = item.baseItem.mediaSources else { return false }
            return sources.count > 1 || (!sources.isEmpty && (item.versionID == nil || item.offersDisc))
        }

        var body: some View {
            if let playbackItem = mediaSession.playbackItem {
                let versions = playbackItem.baseItem.mediaSources ?? []

                Menu(VideoPlayerActionButton.versions.displayTitle, systemImage: VideoPlayerActionButton.versions.systemImage) {
                    Section(L10n.version) {
                        Picker(
                            L10n.version,
                            selection: Binding(
                                get: { playbackItem.versionID },
                                set: { newID in
                                    guard let newID else {
                                        if playbackItem.versionID != nil { mediaSession.returnToDisc() }
                                        return
                                    }
                                    guard newID != playbackItem.versionID,
                                          let newSource = versions.first(where: { $0.id == newID })
                                    else { return }

                                    var intent = playbackItem.resumingIntent(at: mediaSession.seconds)
                                    intent.configuration.selectMediaSource(id: newSource.id)
                                    mediaSession.playNewItem(intent: intent)
                                }
                            )
                        ) {
                            if playbackItem.versionID == nil || playbackItem.offersDisc {
                                Text("蓝光原盘").tag(nil as String?)
                            }
                            ForEach(versions) { version in
                                Text(version.displayTitle)
                                    .tag(version.id)
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                }
                .menuOrder(.fixed)
            }
        }
    }
}
