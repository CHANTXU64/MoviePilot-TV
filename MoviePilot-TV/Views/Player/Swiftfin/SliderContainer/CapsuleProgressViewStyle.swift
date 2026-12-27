//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Extensions/ProgressViewStyle/CapsuleProgressViewStyle.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：底槽改用播放界面统一的玻璃（`.playerGlass(in:)`），进度填充和中点刻度随玻璃明暗自适应。
//

import SwiftUI

struct CapsuleProgressViewStyle: ProgressViewStyle {

    enum CornerStyle {
        case round
        case square
    }

    @State
    private var contentSize: CGSize = .zero

    var secondaryProgress: Double?
    var cornerStyle: CornerStyle
    var tickProgress: Double?
    var showsProgress = true
    var neutralProgress: Double?
    var segments: [MediaSegment] = []
    var fileDuration: Double?

    private func segmentDot(at seconds: Double, duration: Double, width: CGFloat) -> some View {
        let size = min(6, width)
        let x = clamp(width * (seconds / duration) - size / 2, min: 0, max: width - size)
        return Circle()
            .fill(.primary)
            .frame(width: size, height: size)
            .offset(x: x)
    }

    // 此处已经是扣除分段间隙后的单文件轨道，秒数只按该段片长映射。
    @ViewBuilder
    private var segmentMarks: some View {
        if let fileDuration, fileDuration.isFinite, fileDuration > 0, !segments.isEmpty {
            let width = max(0, contentSize.width)
            ForEach(segments.indices, id: \.self) { index in
                let segment = segments[index]
                if segment.start > 0 {
                    segmentDot(at: segment.start, duration: fileDuration, width: width)
                }
                if case .intro(_, let end) = segment {
                    segmentDot(at: end, duration: fileDuration, width: width)
                }
            }
        }
    }

    @ViewBuilder
    private func buildCapsule(for progress: Double) -> some View {
        let width = contentSize.width.isFinite ? max(0, contentSize.width) : 0
        let height = contentSize.height.isFinite ? max(0, contentSize.height) : 0
        let normalizedProgress = progress.isFinite ? clamp(progress, min: 0, max: 1) : 0

        if let neutralProgress, neutralProgress.isFinite {
            let neutral = clamp(neutralProgress, min: 0, max: 1)

            Rectangle()
                .frame(width: width * abs(normalizedProgress - neutral))
                .offset(x: width * min(normalizedProgress, neutral))
        } else {
            Rectangle()
                .cornerRadius(
                    cornerStyle == .round ? height / 2 : 0,
                    corners: [.topLeft, .bottomLeft]
                )
                .frame(width: width * normalizedProgress + height)
                .offset(x: -height)
        }
    }

    func makeBody(configuration: Configuration) -> some View {
        // 底槽决定尺寸，进度填充与中点刻度放在 overlay 里不反向撑宽（片尾填充宽 `width + height`），
        // 整条轨道最后套 `.playerGlass(in:)`，让轨道衬底、填充、刻度与描边在亮暗画面下都随玻璃自适应。
        Capsule()
            .fill(.primary.opacity(0.14))
            .overlay(alignment: .leading) {
                ZStack(alignment: .leading) {
                    segmentMarks
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)

                    if showsProgress {
                        if let secondaryProgress, secondaryProgress > (configuration.fractionCompleted ?? 0) {
                            buildCapsule(for: secondaryProgress)
                                .foregroundStyle(.tertiary)
                        }

                        if let fractionCompleted = configuration.fractionCompleted {
                            buildCapsule(for: fractionCompleted)
                                .foregroundStyle(.primary)
                        }
                    }

                    if let tickProgress, tickProgress.isFinite {
                        let width = contentSize.width.isFinite ? max(0, contentSize.width) : 0
                        let tickWidth = min(3, width)
                        let offset = clamp(width * tickProgress - tickWidth / 2, min: 0, max: width - tickWidth)

                        Rectangle()
                            .foregroundStyle(.primary)
                            .frame(width: tickWidth)
                            .offset(x: offset)
                    }
                }
            }
            .trackingSize($contentSize)
            .clipShape(Capsule())
            .overlay {
                Capsule().strokeBorder(.primary.opacity(0.22), lineWidth: 0.5)
            }
            .playerGlass(in: Capsule())
    }
}
