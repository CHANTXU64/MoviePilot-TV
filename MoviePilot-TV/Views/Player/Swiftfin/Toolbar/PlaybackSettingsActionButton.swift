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
// 修改：去掉 `import JellyfinAPI`；条目、片源换成 MoviePilot-TV 的同名 Emby 适配类型。MoviePilot-TV 只直连原文件：
// 适配层不提供可选码率，也不把条目报告为可转码的视频（`mediaType` 为 nil），码率与分辨率两项按原逻辑自然隐藏。
// `prepareItem` 把可直连片源写入 `mediaSources`。多于一个版本时显示「版本」，选中后用当前进度调用 `playNewItem`。
// 「版本」右侧的当前版本名取列表里的同一项，短版本带上片长。
// 不要把 `mediaType` 设成 `.video`，否则会露出只对转码有效的分辨率选项。
//

import SwiftUI

// TODO: compatibility picker

extension VideoPlayer.PlaybackControls.Toolbar.ActionButtons {

    struct PlaybackSettings: View {

        @Environment(MediaSession.self)
        private var mediaSession

        static func isAvailable(for item: MediaPlayerItem?) -> Bool {
            guard let item else { return false }

            return item.baseItem.mediaType == .video
                || (item.baseItem.mediaSources?.count ?? 0) > 1
                || (item.discTitles.count > 1 && item.selectedDiscTitleID != nil)
                || item.selectedPartID != nil
                || item.mediaSource.supportedBitrates.isNotEmpty
        }

        var body: some View {
            if let playbackItem = mediaSession.playbackItem {
                let bitrates = playbackItem.mediaSource.supportedBitrates
                let versions = playbackItem.baseItem.mediaSources ?? []
                let hasVersionSection = versions.count > 1
                let hasBitrateSection = bitrates.isNotEmpty

                Menu(
                    VideoPlayerActionButton.playbackSettings.displayTitle,
                    systemImage: VideoPlayerActionButton.playbackSettings.systemImage
                ) {
                    if playbackItem.discTitles.count > 1, let selected = playbackItem.selectedDiscTitleID {
                        Picker(
                            selection: Binding(
                                get: { playbackItem.selectedDiscTitleID ?? selected },
                                set: { mediaSession.selectDiscTitle($0) }
                            )
                        ) {
                            ForEach(playbackItem.discTitles) { title in
                                Text(title.displayTitle).tag(title.id)
                            }
                        } label: {
                            Text("标题")
                            if let current = playbackItem.discTitles.first(where: { $0.id == selected }) {
                                Text(current.displayTitle)
                            }
                        }
                        .pickerStyle(.menu)
                        .disabled(!mediaSession.canControlPlayback || mediaSession.isSeeking)
                    }

                    if hasVersionSection {
                        Picker(
                            selection: Binding(
                                get: { playbackItem.versionID },
                                set: { newID in
                                    guard let newID,
                                          newID != playbackItem.versionID,
                                          let newSource = versions.first(where: { $0.id == newID })
                                    else { return }

                                    var intent = playbackItem.resumingIntent(at: mediaSession.seconds)
                                    intent.configuration.selectMediaSource(id: newSource.id)
                                    mediaSession.playNewItem(intent: intent)
                                }
                            )
                        ) {
                            ForEach(versions) { version in
                                Text(version.displayTitle)
                                    .tag(version.id)
                            }
                        } label: {
                            Text(L10n.version)
                            // 用列表里的那一项：当前版本是短版本时，标题和菜单项一样带片长。
                            Text(
                                (versions.first { $0.id == playbackItem.versionID } ?? playbackItem.mediaSource)
                                    .displayTitle
                            )
                        }
                        .pickerStyle(.menu)
                    }

                    if let selected = playbackItem.selectedPartID {
                        Picker(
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
                        } label: {
                            Text("分段")
                            if let index = playbackItem.parts.firstIndex(where: { $0.id == selected }) {
                                Text(playbackItem.parts[index].title(number: index + 1))
                            }
                        }
                        .pickerStyle(.menu)
                        .disabled(!mediaSession.canControlPlayback || mediaSession.isSeeking)
                    }

                    if hasBitrateSection {
                        Picker(
                            selection: Binding(
                                get: { playbackItem.configuration.requestedBitrate },
                                set: { newBitrate in
                                    guard newBitrate != playbackItem.configuration.requestedBitrate else { return }

                                    mediaSession.setBitrate(bitrate: newBitrate)
                                }
                            )
                        ) {
                            ForEach(bitrates, id: \.rawValue) { bitrate in
                                Text(bitrate.displayTitle)
                                    .tag(bitrate)
                            }
                        } label: {
                            Text(L10n.playbackQuality)
                            Text(playbackItem.configuration.requestedBitrate.displayTitle)
                        }
                        .pickerStyle(.menu)
                    }

                    if playbackItem.baseItem.mediaType == .video {
                        Picker(
                            selection: Binding(
                                get: { playbackItem.configuration.maxResolution },
                                set: { newResolution in
                                    guard newResolution != playbackItem.configuration.maxResolution else { return }

                                    mediaSession.setResolution(resolution: newResolution)
                                }
                            )
                        ) {
                            ForEach(PlaybackResolution.allCases, id: \.rawValue) { resolution in
                                Text(resolution.displayTitle)
                                    .tag(resolution)
                            }
                        } label: {
                            Text(L10n.resolution)
                            Text(playbackItem.configuration.maxResolution.displayTitle)
                        }
                        .pickerStyle(.menu)
                    }
                }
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
