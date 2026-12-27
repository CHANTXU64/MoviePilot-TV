//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Views/VideoPlayer/Components/PlaybackProgress/SplitTimestamp.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：tvOS 的 `PresentationView` 恒走 `largeView`，这里只保留 `largeView` 作为 `body`，去掉 iOS 用的 `standardView`
// 及其“剩余/总时长”切换设置项；无障碍文案换成中文（取自 Swiftfin 的简体中文翻译）。
// 图标名改从 AppSymbol 取（项目统一图标来源），图标本身不变。
// 快退、快进时在当前时间旁显示方向和倍速；控制条下面不再压暗画面，时间文字加投影，未聚焦时也保持白色。
// 慢跳转超过延迟阈值未落定时（`viewState.showsSeekingIndicator`），同步显示转圈。
// 进度条聚焦时当前时间垫白色胶囊、文字变黑：刚起播时已播部分几乎没有，光靠进度条看不出聚焦。
// 时间自己对准播放位置，转圈、暂停等状态图标挂在它左边、不占布局：图标出现和消失时时间不动。
//

import Combine
import SwiftUI

extension VideoPlayer.PlaybackControls {

    struct SplitTimeStamp: View {

        @AdaptiveLayout
        private var viewLayout

        @Environment(ViewState.self)
        private var viewState
        @Environment(MediaSession.self)
        private var mediaSession

        @State
        private var contentSize: CGSize = .zero
        @State
        private var leadingTimestampSize: CGSize = .zero
        @State
        private var trailingTimestampSize: CGSize = .zero
        @State
        private var statusSize: CGSize = .zero
        /// 进度条是否聚焦。焦点记在 `FocusCoordinator`（ObservableObject）里，经 `viewState.isProgressBarFocused` 读不会触发重画，
        /// 要等下一次时间刷新才跟上；这里直接订阅，只在聚焦与否变化时重画。
        @State
        private var isProgressBarFocused = false

        private let statusIndicatorSize: CGFloat = 22
        /// 聚焦时当前时间白底比文字多出的左右、上下宽度。
        private let elapsedPillInset = CGSize(width: 10, height: 3)
        /// 状态图标最多伸出进度条左端多远（左右留白 81）。放得下一个图标，片头出现转圈、暂停时时间也不动。
        private let statusOverhang: CGFloat = 40

        /// 状态图标和时间的间距：留出胶囊伸出的宽度，聚焦时胶囊不压到图标。
        private var statusSpacing: CGFloat { elapsedPillInset.width + 6 }

        private var scrubbedProgress: Double {
            guard let runtime = viewState.progressRuntime, runtime > .zero else { return 0 }

            return scrubbedSeconds / runtime
        }

        private var previewXOffset: CGFloat {
            let p = contentSize.width * scrubbedProgress - (leadingTimestampSize.width / 2)
            // 片头左边放不下较宽的状态（快进倍速）时，时间才往右让出不够的部分。
            let statusWidth = statusSize.width > 0 ? statusSize.width + statusSpacing : 0

            return clamp(p, min: max(0, statusWidth - statusOverhang), max: contentSize.width - leadingTimestampSize.width)
        }

        private var shouldHideTrailingTimestamp: Bool {
            // 聚焦时胶囊伸出文字外，再留一点空，免得胶囊边贴上剩余时间。
            let pillOverhang = isProgressBarFocused ? elapsedPillInset.width + 10 : 0
            let leadingTimestampMaxX = previewXOffset + leadingTimestampSize.width + pillOverhang
            let trailingTimestampMinX = contentSize.width - trailingTimestampSize.width

            return leadingTimestampMaxX >= trailingTimestampMinX
        }

        private var scrubbedSeconds: Duration {
            viewState.scrubbedSeconds
        }

        @ViewBuilder
        private var playbackStatusIndicator: some View {
            if let scan = viewState.scan {
                HStack(spacing: 4) {
                    Image(systemName: scan.direction == .forward ? AppSymbol.fastForward : AppSymbol.rewind)
                        .resizable()
                        .scaledToFit()
                        .frame(width: statusIndicatorSize, height: statusIndicatorSize)
                    Text(scan.rate, format: .playbackRate)
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    "\(scan.direction == .forward ? "快进" : "快退") \(scan.rate.formatted(.playbackRate))"
                )
            } else if mediaSession.activity == .loading
                || mediaSession.playbackState.isBuffering
                || viewState.showsSeekingIndicator
            {
                let buffering = mediaSession.activity != .loading && mediaSession.playbackState.isBuffering
                let fraction = buffering ? mediaSession.playbackState.rebufferFraction : nil
                let message = viewState.progressStallMessage
                ZStack {
                    if let fraction {
                        bufferingRing(fraction)
                    } else {
                        SizedProgressView(diameter: statusIndicatorSize)
                            .progressViewStyle(.circular)
                            .tint(.primary)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityIdentifier(message == nil ? "playbackActivity" : "playbackSourceStall")
                .accessibilityLabel(message ?? (buffering ? "缓冲中" : "加载中"))
                .accessibilityValue(fraction.map { "\(Int((min(1, max(0, $0)) * 100).rounded()))%" } ?? "")
            } else if mediaSession.playbackRequestStatus == .paused {
                Image(systemName: AppSymbol.playbackPaused)
                    .resizable()
                    .scaledToFit()
                    .frame(width: statusIndicatorSize, height: statusIndicatorSize)
                    .accessibilityLabel("暂停")
            }
        }

        /// 缓冲有真实进度时画圆环（和卡片上的进度同一写法）；引擎量不出恢复阈值时仍是转圈。
        /// 圆环内缩半个线宽，外径和转圈一样大，两者切换时旁边的数字不会跳。
        private func bufferingRing(_ fraction: Double) -> some View {
            let lineWidth = max(3, statusIndicatorSize * 0.1)
            return ZStack {
                Circle()
                    .stroke(.primary.opacity(0.25), lineWidth: lineWidth)
                Circle()
                    .trim(from: 0, to: max(0.02, min(1, fraction)))
                    .stroke(.primary, style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .frame(width: statusIndicatorSize - lineWidth, height: statusIndicatorSize - lineWidth)
            .frame(width: statusIndicatorSize, height: statusIndicatorSize)
        }

        var body: some View {
            ZStack {
                if let runtime = viewState.progressRuntime {
                    Text(.zero - (runtime - scrubbedSeconds), format: .runtime)
                        .accessibilityIdentifier("playbackRemainingTime")
                } else {
                    Text(verbatim: .emptyRuntime)
                }
            }
            .opacity(shouldHideTrailingTimestamp ? 0 : 1)
            .animation(.linear(duration: 0.1), value: shouldHideTrailingTimestamp)
            .trackingSize($trailingTimestampSize)
            .frame(maxWidth: .infinity, alignment: .trailing)
            .shadow(color: .black.opacity(0.6), radius: 6, y: 1)
            .overlay(alignment: .leading) {
                Text(scrubbedSeconds, format: .runtime)
                    .foregroundStyle(isProgressBarFocused ? .black : .white)
                    .shadow(color: isProgressBarFocused ? .clear : .black.opacity(0.6), radius: 6, y: 1)
                    // 胶囊画在文字外面、不占布局，聚焦前后时间位置和左右避让都不变。
                    // 聚焦时只给胶囊底板加投影，避免白底上的黑字被叠上一层黑影发虚。
                    .background {
                        if isProgressBarFocused {
                            Capsule()
                                .fill(.white)
                                .padding(.horizontal, -elapsedPillInset.width)
                                .padding(.vertical, -elapsedPillInset.height)
                                .shadow(color: .black.opacity(0.6), radius: 6, y: 1)
                        }
                    }
                    .accessibilityIdentifier("playbackElapsedTime")
                    .trackingSize($leadingTimestampSize)
                    .overlay(alignment: .leading) {
                        HStack(spacing: statusSpacing) {
                            playbackStatusIndicator
                        }
                        .shadow(color: .black.opacity(0.6), radius: 6, y: 1)
                        .fixedSize()
                        .trackingSize($statusSize)
                        .alignmentGuide(.leading) { [statusSpacing] in $0[.trailing] + statusSpacing }
                    }
                    .offset(x: previewXOffset)
            }
            .font(.caption)
            .fontWeight(viewLayout.value(standard: nil, large: .medium))
            .monospacedDigit()
            .trackingSize($contentSize)
            .foregroundStyle(.white)
            .opacity(isProgressBarFocused ? 1 : 0.8)
            .onReceive(
                viewState.focusCoordinator.$focusedIDs
                    .map { $0.contains(ViewState.Focus.progress) }
                    .removeDuplicates()
            ) { isProgressBarFocused = $0 }
        }
    }
}
