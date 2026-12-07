//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Objects/MediaPlayerManager/Supplements/PlaybackAdjustmentSupplement.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：Swift 6 下对 `VideoPlayerSupplement` 的一致性标为 `@MainActor`（与原版 MediaQueueView.swift 的写法相同）。
// 偏移的调节范围按播放器能做到的：音频 ±2 秒（AetherEngine 的上限），字幕 ±5 秒（原版都是 ±5 秒）。
// 调节面板不垫整块玻璃（`PlayerGlassPanel`）：滑杆、按钮和数值胶囊本身已带玻璃，且调字幕延迟时不能被整块玻璃挡住画面字幕。
//

import SwiftUI

@MainActor
struct PlaybackAdjustmentSupplement {

    let id: String
    let displayTitle: String
    let value: (MediaSession) -> Binding<Double>
    let range: ClosedRange<Double>
    let step: Double
    let presets: [Double]
    let resetValue: Double
    let formatValue: (Double) -> String
    /// 这个面板要把容器额外撑高多少（点），见 `VideoPlayerSupplement.extraContainerHeight`。
    var extraContainerHeight: CGFloat = 0

    var preferredFocusID: String {
        "\(VideoPlayer.ViewState.Focus.supplementContent(id)).slider"
    }
}

extension PlaybackAdjustmentSupplement: @MainActor VideoPlayerSupplement {

    var body: some View {
        AdjustmentView(supplement: self)
    }

    private struct AdjustmentView: PresentationView {

        @AdaptiveLayout
        private var viewLayout

        @Environment(VideoPlayer.ViewState.self)
        private var viewState

        @Environment(MediaSession.self)
        private var mediaSession

        let supplement: PlaybackAdjustmentSupplement

        private var content: some View {
            // 调节面板不垫整块玻璃：按钮、滑杆和数值胶囊本身已带玻璃，且调字幕延迟时整块玻璃会压住画面字幕。
            PlaybackAdjustmentSlider(
                value: supplement.value(mediaSession),
                title: supplement.displayTitle,
                range: supplement.range,
                step: supplement.step,
                presets: supplement.presets,
                resetValue: supplement.resetValue,
                formatValue: supplement.formatValue,
                focusID: supplement.preferredFocusID
            )
            .frame(maxWidth: viewLayout.isLarge ? 1200 : 700)
            .frame(maxWidth: .infinity)
            .edgePadding(.horizontal)
            .padding(.vertical, viewLayout.isLarge ? 24 : 12)
            .padding(.leading, viewState.supplementInsets.leading)
            .padding(.trailing, viewState.supplementInsets.trailing)
            // 撑高的面板（字幕延迟）要贴着标签行下面排，才能整块上移；其余面板保持原来的居中。
            .scrollIfLargerThanContainer(alignment: supplement.extraContainerHeight > 0 ? .top : .center)
            .padding(.bottom, viewState.supplementInsets.bottom)
        }

        var standardView: some View {
            content
        }

        var largeView: some View {
            content
                .focusSection()
        }
    }
}

extension PlaybackAdjustmentSupplement {

    static var audioOffset: Self {
        offset(
            id: "PlaybackAdjustment-audioOffset",
            title: L10n.audioDelay,
            keyPath: \.audioOffset,
            limit: AetherPlayer.audioOffsetLimit
        )
    }

    static var subtitleOffset: Self {
        offset(
            id: "PlaybackAdjustment-subtitleOffset",
            title: L10n.subtitleDelay,
            keyPath: \.subtitleOffset,
            limit: AetherPlayer.subtitleOffsetLimit,
            // 调字幕延迟要盯着画面上的字幕看，面板整体抬高，把底部让给字幕（算式见 `subtitleOffsetExtraHeight`）。
            extraContainerHeight: PlayerPanelLayout.subtitleOffsetExtraHeight
        )
    }

    static var secondarySubtitleOffset: Self {
        offset(
            id: "PlaybackAdjustment-secondarySubtitleOffset",
            title: L10n.secondarySubtitleDelay,
            keyPath: \.secondarySubtitleOffset,
            limit: AetherPlayer.subtitleOffsetLimit,
            extraContainerHeight: PlayerPanelLayout.subtitleOffsetExtraHeight
        )
    }

    static func playbackSpeed(range: ClosedRange<Double>) -> Self {
        Self(
            id: "PlaybackAdjustment-speed",
            displayTitle: L10n.playbackSpeed,
            value: { mediaSession in
                Binding(get: { mediaSession.effectiveRate }, set: { mediaSession.rate = $0 })
            },
            range: range,
            step: 0.05,
            presets: [0.5, 0.75, 1, 1.25, 1.5, 2],
            resetValue: 1,
            formatValue: { $0.formatted(.playbackRate(precision: 2)) }
        )
    }

    private static func offset(
        id: String,
        title: String,
        keyPath: ReferenceWritableKeyPath<MediaPlayerItem, Duration>,
        limit: Double,
        extraContainerHeight: CGFloat = 0
    ) -> Self {
        Self(
            id: id,
            displayTitle: title,
            value: { mediaSession in
                Binding(
                    get: { Double((mediaSession.playbackItem?[keyPath: keyPath] ?? .zero).microseconds) / 1000 },
                    set: { mediaSession.playbackItem?[keyPath: keyPath] = .milliseconds(Int64($0.rounded())) }
                )
            },
            range: -limit * 1000 ... limit * 1000,
            step: 50,
            presets: [-1000, -500, 0, 500, 1000],
            resetValue: 0,
            formatValue: { value in
                Duration.milliseconds(Int64(value.rounded()))
                    .formatted(.playbackOffset)
            },
            extraContainerHeight: extraContainerHeight
        )
    }
}
