//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Components/SliderContainer/Styles/CapsuleSliderStyle.swift
//

import SwiftUI

struct CapsuleSliderStyle: SliderContainerStyle {

    var showsProgressWhenUnfocused = true
    var neutralProgress: Double?
    var partRanges: [Range<Double>] = []
    var currentPart: Int?
    var segments: [MediaSegment] = []
    var fileDuration: Double?

    func makeBody(configuration: SliderContainerStyleConfiguration) -> some View {
        let progress = configuration.progress
        let origin = neutralProgress == nil ? configuration.originProgress : nil
        let committedProgress = min(progress, origin ?? progress)
        let pendingProgress = origin.map { max(progress, $0) }
        let showsProgress = showsProgressWhenUnfocused || configuration.isFocused
        let tickProgress = neutralProgress ?? origin.flatMap { abs($0 - progress) > 0.001 ? $0 : nil }
            ?? (showsProgress ? nil : progress)

        return Group {
            if partRanges.isEmpty {
                track(
                    progress: committedProgress, pending: pendingProgress, tick: tickProgress,
                    showsProgress: showsProgress
                )
            } else {
                // 仍是一个滑杆和一个焦点。每个段界两边各让出半个间隙，时间到屏幕的映射保持线性。
                GeometryReader { geometry in
                    let width = geometry.size.width
                    ForEach(partRanges.indices, id: \.self) { index in
                        let range = partRanges[index]
                        let length = range.upperBound - range.lowerBound
                        let inset = min(6, width * length / 4)
                        let leading = index == 0 ? 0 : inset
                        let trailing = index == partRanges.count - 1 ? 0 : inset
                        let tick = tickProgress.flatMap { position -> Double? in
                            guard range.contains(position) || (position == 1 && range.upperBound == 1) else { return nil }
                            return (position - range.lowerBound) / length
                        }

                        track(
                            progress: clamp((committedProgress - range.lowerBound) / length, min: 0, max: 1),
                            pending: pendingProgress.map { clamp(($0 - range.lowerBound) / length, min: 0, max: 1) },
                            tick: tick, showsProgress: showsProgress, part: index
                        )
                        .frame(width: max(0, width * length - leading - trailing), height: geometry.size.height)
                        .offset(x: width * range.lowerBound + leading)
                    }
                }
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("播放进度，共 \(partRanges.count) 段")
                .accessibilityValue(Text(progress, format: .percent.precision(.fractionLength(0))))
            }
        }
        #if os(tvOS)
        .opacity(configuration.isFocused ? 1 : 0.7)
        .animation(.easeInOut(duration: 0.2), value: configuration.isFocused)
        .animation(.easeInOut(duration: 0.2), value: configuration.originValue != nil)
        #endif
    }

    private func track(
        progress: Double, pending: Double?, tick: Double?, showsProgress: Bool, part: Int? = nil
    ) -> some View {
        ProgressView(value: progress, total: 1)
            .progressViewStyle(CapsuleProgressViewStyle(
                secondaryProgress: pending,
                cornerStyle: .round,
                tickProgress: tick,
                showsProgress: showsProgress,
                neutralProgress: neutralProgress,
                segments: part == currentPart ? segments : [],
                fileDuration: fileDuration
            ))
    }
}

extension SliderContainerStyle where Self == CapsuleSliderStyle {

    static var capsule: CapsuleSliderStyle {
        CapsuleSliderStyle()
    }

    static func capsule(showsProgressWhenUnfocused: Bool) -> CapsuleSliderStyle {
        CapsuleSliderStyle(showsProgressWhenUnfocused: showsProgressWhenUnfocused)
    }

    static func capsule(neutralProgress: Double) -> CapsuleSliderStyle {
        CapsuleSliderStyle(neutralProgress: neutralProgress)
    }
}
