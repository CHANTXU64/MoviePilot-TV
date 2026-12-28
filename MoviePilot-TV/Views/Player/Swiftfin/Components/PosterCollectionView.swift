//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Views/VideoPlayer/Components/PosterCollectionView.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：只保留 tvOS 的横排。用与详情页相同的焦点窗口排列剧照卡
// （`StillCard`），左右留白与播放界面其他控件对齐；剧照左下角的小字和下面的标题由调用方给。
// 每次打开面板都滚到正在播的那一项，焦点从上面的标签移下来时也落在它上面；焦点移开后它仍标着「正在播」（见 `StillCard`）。
// 滚到正在播的那一项时直接设定偏移（`StillCardLayout.leadingOffset`），不按锚点对齐，与横排此刻的宽度无关。
// 离标签的留白放在滚动区域外面，滚动区域只和卡片一样高（见 body 里的说明）。
//

import SwiftUI

extension VideoPlayer {

    struct PosterCollectionView<Data: RandomAccessCollection>: View
        where Data.Element: Poster, Data.Index == Int
    {

        @EnvironmentObject
        private var focusCoordinator: FocusCoordinator

        @FocusState
        private var focusedID: Data.Element.ID?
        @State
        private var scrollPosition = ScrollPosition(edge: .leading)
        @State
        private var lastFocusedID: Data.Element.ID?

        private let data: Data
        private let currentElementID: Data.Element.ID?
        private let badge: (Data.Element) -> String?
        private let title: (Data.Element) -> String
        private let titleSuffix: (Data.Element) -> String?
        private let currentProgress: () -> Double?
        private let action: (Data.Element) -> Void

        init(
            data: Data,
            currentElementID: Data.Element.ID?,
            badge: @escaping (Data.Element) -> String?,
            title: @escaping (Data.Element) -> String,
            titleSuffix: @escaping (Data.Element) -> String? = { _ in nil },
            currentProgress: @escaping () -> Double? = { nil },
            action: @escaping (Data.Element) -> Void
        ) {
            self.data = data
            self.currentElementID = currentElementID
            self.badge = badge
            self.title = title
            self.titleSuffix = titleSuffix
            self.currentProgress = currentProgress
            self.action = action
        }

        var body: some View {
            FocusedCardScrollView(inset: StillCardLayout.rowInset) {
                HStack(alignment: .top, spacing: StillCardLayout.spacing) {
                    FocusShelfCards(
                        items: data,
                        anchorID: focusedID ?? lastFocusedID ?? currentElementID,
                        width: StillCardLayout.size.width,
                        spacing: StillCardLayout.spacing
                    ) { _, element in
                        StillCard(
                            item: element,
                            badge: badge(element),
                            title: title(element),
                            titleSuffix: titleSuffix(element),
                            isFocused: focusedID == element.id,
                            isSelected: element.id == currentElementID,
                            selectedProgress: currentProgress,
                            action: { action(element) }
                        )
                        .focused($focusedID, equals: element.id)
                    }
                }
                .padding(.horizontal, StillCardLayout.rowInset)
            }
            .scrollClipDisabled()
            .onChange(of: focusedID) { _, id in
                if let id { lastFocusedID = id }
            }
            .scrollPosition($scrollPosition)
            // 滚动区域和卡片一样高、上下不留白：SwiftUI 按纵向居中对准卡片时，有时按内容高度算，
            // 内容里卡片若不居中，整行会被纵向滚上去一截。
            .fixedSize(horizontal: false, vertical: true)
            // 与简介面板离标签同样远；剧照聚焦时向上长出约 9pt，仍和标签隔开。
            .padding(.top, PlayerPanelLayout.tabGap)
            .focusSection()
            .defaultFocus($focusedID, currentElementID, priority: .userInitiated)
            .onAppear { showCurrentItem() }
            // 回到同一页签时面板仍在。先把在播卡片挂回焦点树，下一次下移才能命中默认项。
            .onChange(of: focusCoordinator.focusedIDs.contains(ViewState.Focus.supplementTabs) ? currentElementID : nil) {
                _, id in
                if id != nil { showCurrentItem() }
            }
        }

        private func showCurrentItem() {
            guard let currentElementID, let index = data.firstIndex(where: { $0.id == currentElementID })
            else { return }
            lastFocusedID = currentElementID
            scrollPosition.scrollTo(
                x: StillCardLayout.leadingOffset(index: index - data.startIndex, count: data.count)
            )
        }
    }
}
