//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Views/VideoPlayer/Components/Toolbar/ActionButtons/SubtitleActionButton.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：字幕轨使用 MoviePilot-TV 的适配类型；文本样式取设置页的默认值或这一部片的记忆（剧集取整部剧）。
//

import SwiftUI

extension VideoPlayer.PlaybackControls.Toolbar.ActionButtons {

    struct Subtitles: View {

        @Environment(MediaSession.self)
        private var mediaSession
        private var systemImage: String {
            if mediaSession.overlayCaptions?.enabled ?? (mediaSession.playbackItem?.subtitlesEnabled == true) {
                VideoPlayerActionButton.subtitles.systemImage
            } else {
                VideoPlayerActionButton.subtitles.secondarySystemImage
            }
        }

        var body: some View {
            if let playbackItem = mediaSession.playbackItem {
                Menu {
                    if let captions = mediaSession.overlayCaptions {
                        @Bindable var captions = captions
                        Picker(L10n.subtitles, selection: $captions.enabled) {
                            Text(captions.label ?? L10n.unknown).tag(true)
                            Text(L10n.off).tag(false)
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    } else {
                        SubtitleOptions(playbackItem: playbackItem)
                    }
                } label: {
                    Label(L10n.subtitles, systemImage: systemImage)

                    if playbackItem.subtitleMode == .forcedOnly {
                        Text("仅强制")
                    } else if playbackItem.isShowingSubtitlesOnSkipBack {
                        Text(L10n.showOnSkipBack)
                    }
                }
                .menuOrder(.fixed)
                .disabled(!mediaSession.canControlPlayback)
            }
        }
    }

    private struct SubtitleOptions: View {

        @Environment(MediaSession.self)
        private var mediaSession

        let playbackItem: MediaPlayerItem

        private func streams(secondary: Bool) -> [MediaStream] {
            (secondary ? playbackItem.secondarySubtitleStreams : playbackItem.subtitleStreams)
                .filter { ($0.index ?? -1) >= 0 }
                .filter { !secondary || $0.index != playbackItem.subtitleTrackIndex(secondary: false) }
        }

        private var mode: Binding<TrackSettings.Mode> {
            Binding(
                get: { playbackItem.subtitlesRequested ? playbackItem.subtitleMode : .off },
                set: { if $0 != .forcedOnly { playbackItem.setSubtitlesEnabled($0 != .off) } }
            )
        }

        private func trackIndex(secondary: Bool) -> Binding<Int> {
            Binding(
                get: { playbackItem.subtitleTrackIndex(secondary: secondary) },
                set: { playbackItem.setSubtitleTrack(index: $0, secondary: secondary) }
            )
        }

        private func trackPicker(_ title: String, secondary: Bool) -> some View {
            Picker(selection: trackIndex(secondary: secondary)) {
                Text(L10n.none)
                    .tag(-1)

                ForEach(streams(secondary: secondary), id: \.index) { stream in
                    Text(stream.displayTitle ?? L10n.unknown)
                        .tag(stream.index ?? -1)
                }
            } label: {
                Text(title)

                if let stream = streams(secondary: secondary)
                    .first(property: \.index, equalTo: playbackItem.subtitleTrackIndex(secondary: secondary))
                {
                    Text(stream.displayTitle ?? L10n.unknown)
                } else {
                    Text(L10n.none)
                }
            }
            .pickerStyle(.menu)
            .disabled(streams(secondary: secondary).isEmpty)
        }

        var body: some View {
            Section {
                Picker(L10n.subtitles, selection: mode) {
                    Text(L10n.on).tag(TrackSettings.Mode.on)
                        .disabled(streams(secondary: false).isEmpty)
                    if playbackItem.subtitleMode == .forcedOnly {
                        Text("仅强制").tag(TrackSettings.Mode.forcedOnly)
                    }
                    Text(L10n.off).tag(TrackSettings.Mode.off)
                }
                .pickerStyle(.inline)
                .labelsHidden()
            }

            Section {
                trackPicker(playbackItem.supportsSecondarySubtitles ? L10n.primarySubtitles : L10n.subtitleTrack, secondary: false)

                if playbackItem.supportsSecondarySubtitles {
                    trackPicker(L10n.secondarySubtitles, secondary: true)
                }

                if let menu = mediaSession.enginePlayer.textStyleMenu {
                    SubtitleStyleMenu(
                        title: L10n.textStyle, selection: menu.selection, supportsEmbedded: menu.supportsEmbedded,
                        select: { style in
                            guard mediaSession.canControlPlayback, mediaSession.playbackItem === playbackItem else { return }
                            if !mediaSession.session.selectTextStyle(style, trackID: menu.trackID) {
                                mediaSession.commandError = "无法切换文本样式，请重新选择。"
                            }
                        }
                    ) { name in
                        Text(L10n.textStyle)
                        Text(name)
                    }
                }
            }
        }
    }
}
