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
//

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

        private let statusIndicatorSize: CGFloat = 22

        private var scrubbedProgress: Double {
            guard let runtime = mediaSession.item.runtime, runtime > .zero else { return 0 }

            return scrubbedSeconds / runtime
        }

        private var previewXOffset: CGFloat {
            let p = contentSize.width * scrubbedProgress - (leadingTimestampSize.width / 2)

            return clamp(p, min: 0, max: contentSize.width - leadingTimestampSize.width)
        }

        private var shouldHideTrailingTimestamp: Bool {
            let leadingTimestampMaxX = previewXOffset + leadingTimestampSize.width
            let trailingTimestampMinX = contentSize.width - trailingTimestampSize.width

            return leadingTimestampMaxX >= trailingTimestampMinX
        }

        private var isScrubbing: Bool {
            viewState.isScrubbing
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
                if mediaSession.activity != .loading,
                    mediaSession.playbackState.isBuffering,
                    let fraction = mediaSession.playbackState.rebufferFraction
                {
                    bufferingRing(fraction)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel("缓冲中")
                        .accessibilityValue("\(Int((min(1, max(0, fraction)) * 100).rounded()))%")
                } else {
                    SizedProgressView(diameter: statusIndicatorSize)
                        .progressViewStyle(.circular)
                        .tint(.primary)
                        .accessibilityLabel(
                            mediaSession.activity != .loading && mediaSession.playbackState.isBuffering ? "缓冲中" : "加载中"
                        )
                }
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
                if let runtime = mediaSession.item.runtime {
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
            .overlay(alignment: .leading) {
                HStack(spacing: 8) {
                    playbackStatusIndicator
                    Text(scrubbedSeconds, format: .runtime)
                        .accessibilityIdentifier("playbackElapsedTime")
                }
                .trackingSize($leadingTimestampSize)
                .offset(x: previewXOffset)
            }
            .font(.caption)
            .fontWeight(viewLayout.value(standard: nil, large: .medium))
            .monospacedDigit()
            .trackingSize($contentSize)
            .foregroundStyle(.white)
            .opacity(viewState.isProgressBarFocused ? 1 : 0.8)
            .shadow(color: .black.opacity(0.6), radius: 6, y: 1)
        }
    }
}
