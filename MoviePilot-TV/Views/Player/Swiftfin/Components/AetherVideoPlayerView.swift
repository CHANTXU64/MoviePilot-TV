//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Views/VideoPlayer/Components/MPVVideoPlayerView.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：
// - 播放画面换成 AetherEngine 的画面（`AetherPlayer.surface`），去掉画中画分支（tvOS 播放不提供画中画）。
// - 引擎把文字和图片字幕都交给应用绘制：字幕叠层显示 `SubtitlePresentation` 给出的当前字幕。
//

import SwiftUI

struct AetherVideoPlayerView: View {

    @Environment(\.scenePhase)
    private var scenePhase

    @Environment(VideoPlayer.ViewState.self)
    private var controls: VideoPlayer.ViewState?

    let player: AetherPlayer
    let layout: VideoPlayer.VideoLayout
    var trailerCaptions: TrailerCaptions? = nil

    private var captionSnapshot: SubtitleSnapshot? {
        if let trailerCaptions { return trailerCaptions.snapshot }
        return player.subtitles.snapshot
    }

    /// YouTube 字幕没有片源定位，控制条展开时给底部的时间、标题和按钮留出位置。
    private var captionInset: CGFloat {
        guard trailerCaptions != nil, let controls else { return 0 }
        let sizing = ViewLayout.platformDefault
        if controls.isPresentingSupplement {
            return PlayerPanelLayout.expandedHeight(bottomInset: sizing.edgePadding)
        }
        guard controls.isPresentingProgress else { return 0 }
        let progress = PlayerPanelLayout.collapsedHeight(bottomInset: sizing.edgePadding) + sizing.controlMinimumSize
        return controls.visibleElements.contains(.toolbar) ? progress + sizing.toolbarButtonSize + 30 : progress
    }

    var body: some View {
        player.surface
            .frame(width: layout.renderSize.width, height: layout.renderSize.height)
            .scaleEffect(layout.renderScale)
            .frame(minWidth: 0, maxWidth: .infinity, minHeight: 0, maxHeight: .infinity)
            .overlay {
                if trailerCaptions == nil, let renderer = player.assRenderer, player.isRenderingASSSubtitle {
                    GeometryReader { geometry in
                        let bounds = CGRect(origin: .zero, size: geometry.size)
                        let frame = layout.visibleFrame(in: bounds)
                        let caption = captionSnapshot?.text ?? ""
                        ASSSubtitleLayer(
                            renderer: renderer,
                            storageSize: player.videoStorageSize,
                            pixelAspect: player.videoPixelAspect,
                            croppedInsets: layout.croppedInsets(in: bounds),
                            time: { player.assSubtitleTime },
                            isPlaying: player.isPlaying && scenePhase == .active,
                            isVisible: scenePhase == .active
                        )
                        .frame(width: frame.width, height: frame.height)
                        .position(x: frame.midX, y: frame.midY)
                        .id(ObjectIdentifier(renderer))
                        .allowsHitTesting(false)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(caption)
                        .accessibilityHidden(caption.isEmpty)
                    }
                } else if let snapshot = captionSnapshot {
                    TextSubtitleOverlay(
                        snapshot: snapshot, videoLayout: layout, profileID: player.subtitleStyle.profileID, reportCaptions: nil
                    )
                    .padding(.bottom, captionInset)
                }
            }
            .modifier(
                TextSubtitleReporting(
                    snapshot: captionSnapshot,
                    isVisible: scenePhase == .active
                )
            )
    }
}
