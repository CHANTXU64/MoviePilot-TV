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
// 修改：用相对步长调整当前条目的延迟。
//

import SwiftUI

@MainActor
struct PlaybackAdjustmentSupplement: @MainActor VideoPlayerSupplement {
    let id: String
    let displayTitle: String
    let offset: ReferenceWritableKeyPath<MediaPlayerItem, Duration>
    let range: ClosedRange<Duration>
    var avoidsBottomSubtitles = false
    var advanceWarning: String?

    var preferredFocusID: String {
        "\(VideoPlayer.ViewState.Focus.supplementContent(id)).fine"
    }

    var resetFocusID: String {
        "\(VideoPlayer.ViewState.Focus.supplementContent(id)).reset"
    }

    /// 面板正中显示的当前值；正负号与步进按钮用同样的写法。
    func valueText(for item: MediaPlayerItem) -> String {
        let value = item[keyPath: offset]
        if value < .zero { return "−\((.zero - value).formatted(.playbackOffset))" }
        return (value > .zero ? "+" : "") + value.formatted(.playbackOffset)
    }

    // 每次按下都读当前值，连续点击无需等待下一次界面刷新。
    func adjust(_ item: MediaPlayerItem, by delta: Duration) {
        item[keyPath: offset] = (item[keyPath: offset] + delta).clamped(to: range)
    }

    func reset(_ item: MediaPlayerItem) {
        item[keyPath: offset] = .zero
    }

    var body: some View {
        AdjustmentView(supplement: self)
    }

    private struct AdjustmentView: PresentationView {
        @AdaptiveLayout private var viewLayout
        @Environment(VideoPlayer.ViewState.self) private var viewState
        @Environment(MediaSession.self) private var mediaSession

        let supplement: PlaybackAdjustmentSupplement

        @ViewBuilder
        private var content: some View {
            if let item = mediaSession.playbackItem {
                PlaybackAdjustmentButtons(supplement: supplement, item: item)
                    .frame(maxWidth: .infinity)
                    // 和简介面板同一高度、同一间距。
                    .padding(.top, viewLayout.isLarge ? PlayerPanelLayout.tabGap : 12)
                    .padding(.bottom, 12)
                    .padding(.leading, max(viewLayout.horizontalEdgePadding, viewState.supplementInsets.leading))
                    .padding(.trailing, max(viewLayout.horizontalEdgePadding, viewState.supplementInsets.trailing))
                    .scrollIfLargerThanContainer(alignment: supplement.avoidsBottomSubtitles ? .top : .center)
                    .padding(.bottom, viewState.supplementInsets.bottom)
            }
        }

        var standardView: some View { content }

        var largeView: some View { content.focusSection() }
    }
}

extension PlaybackAdjustmentSupplement {
    static let audioOffset = Self(
        id: "PlaybackAdjustment-audioOffset",
        displayTitle: L10n.audioDelay,
        offset: \.audioOffset,
        range: .seconds(-AetherPlayer.audioOffsetLimit) ... .seconds(AetherPlayer.audioOffsetLimit),
        avoidsBottomSubtitles: true
    )

    static let subtitleOffset = Self(
        id: "PlaybackAdjustment-subtitleOffset",
        displayTitle: L10n.subtitleDelay,
        offset: \.subtitleOffset,
        range: .seconds(-AetherPlayer.subtitleOffsetLimit) ... .seconds(AetherPlayer.subtitleOffsetLimit),
        avoidsBottomSubtitles: true,
        advanceWarning: "字幕提前时，内嵌字幕会多用约一倍流量"
    )

    static let secondarySubtitleOffset = Self(
        id: "PlaybackAdjustment-secondarySubtitleOffset",
        displayTitle: L10n.secondarySubtitleDelay,
        offset: \.secondarySubtitleOffset,
        range: subtitleOffset.range
    )
}
