//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Objects/MediaPlayerManager/Supplements/Components/PlaybackAdjustmentSlider.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：当前值放在正中，减少和增加的按钮分列两边，重置在下面；字幕提前时提示预读的流量开销。
//

import SwiftUI

struct PlaybackAdjustmentButtons: View {
    let supplement: PlaybackAdjustmentSupplement
    let item: MediaPlayerItem

    @FocusState private var focusedStep: Int?

    private var value: Duration { item[keyPath: supplement.offset] }
    private var valueText: String { supplement.valueText(for: item) }

    private func stepButton(_ milliseconds: Int) -> some View {
        let decrease = milliseconds < 0
        let seconds = (Double(abs(milliseconds)) / 1000).formatted()
        let action = decrease ? L10n.decrease : L10n.increase

        return Button {
            supplement.adjust(item, by: .milliseconds(milliseconds))
        } label: {
            Text("\(decrease ? "−" : "+")\(seconds)")
                .monospacedDigit()
        }
        .disabled(decrease ? value <= supplement.range.lowerBound : value >= supplement.range.upperBound)
        .focused($focusedStep, equals: milliseconds)
        .accessibilityLabel("\(supplement.displayTitle)\(action) \(seconds) 秒")
        .accessibilityValue(valueText)
        .accessibilityHint(decrease ? supplement.advanceWarning ?? "" : "")
    }

    private var currentValue: some View {
        Text(valueText)
            .font(.title3.weight(.semibold))
            .monospacedDigit()
            .lineLimit(1)
            .contentTransition(.numericText())
            .animation(.easeInOut(duration: 0.15), value: value)
            .playerOverlayText()
            .frame(minWidth: 260)
    }

    var body: some View {
        VStack(spacing: 16) {
            HStack(spacing: 16) {
                stepButton(-1000)
                stepButton(-500)
                // 默认聚焦 +0.05，已达上限时改用仍可操作的 −0.05。
                HStack(spacing: 16) {
                    stepButton(-50)
                    currentValue
                    stepButton(50)
                }
                .defaultFocus($focusedStep, value >= supplement.range.upperBound ? -50 : 50, priority: .userInitiated)
                .coordinatedFocus(supplement.preferredFocusID)
                stepButton(500)
                stepButton(1000)
            }
            .buttonStyle(.playerGlass(minWidth: 116))
            .focusSection()

            HStack(spacing: 24) {
                // 放在减少按钮下面，字幕提前时才显示；位置一直留着，重置保持居中。
                Text(supplement.advanceWarning ?? "")
                    .font(.caption)
                    .playerOverlayText()
                    .opacity(value < .zero ? 1 : 0)
                    .accessibilityHidden(supplement.advanceWarning == nil || value >= .zero)
                    .frame(maxWidth: .infinity, alignment: .trailing)

                Button(L10n.reset) {
                    supplement.reset(item)
                }
                .buttonStyle(.playerGlass)
                .coordinatedFocus(supplement.resetFocusID)
                .accessibilityLabel("重置\(supplement.displayTitle)")
                .accessibilityValue(valueText)

                Color.clear
                    .frame(maxWidth: .infinity, maxHeight: 0)
            }
            // 从两端的按钮往下也能移到重置。
            .focusSection()
        }
        .accessibilityElement(children: .contain)
    }
}
