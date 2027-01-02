//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Views/VideoPlayer/Components/Toolbar/VideoPlayer+Toolbar.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：去掉 `import JellyfinAPI` 与 Router（关闭按钮只调 `mediaSession.stop()`，由外部退出闭包关闭界面；
// tvOS 大屏布局本来就不显示关闭按钮）；`@SharedBaseItem` 换成普通存储属性，条目为 MoviePilot-TV 的同名 Emby 适配类型；
// 删去 `#if os(iOS)` 分支；图标名改从 `AppSymbol` 取
// （收起面板用 `chevron.compact.down`，`chevron.down` 已是降序排序）。
// 按钮组不加左右内边距，最右的按钮与进度条右端对齐；控制条下面不压暗画面，标题加投影。
// 剧集标题上面一行写「第几季第几集 · 集名」（同 Apple TV App）。
//

import SwiftUI

extension VideoPlayer.PlaybackControls {

    struct Toolbar: View {

        typealias ViewState = VideoPlayer.ViewState

        @AdaptiveLayout
        private var viewLayout

        @Environment(ViewState.self)
        private var viewState
        @Environment(MediaSession.self)
        private var mediaSession

        private var closeButton: some View {
            Button {
                if viewState.isPresentingSupplement {
                    viewState.selectedSupplementID = nil
                } else {
                    mediaSession.stop()
                }
            } label: {
                Label(
                    L10n.close,
                    systemImage: viewState.isPresentingSupplement ? AppSymbol.collapsePanel : AppSymbol.closePlayer
                )
                .labelStyle(.iconOnly)
            }
            .accessibilityIdentifier("closePlayerButton")
            .frame(width: viewLayout.toolbarButtonSize, height: viewLayout.toolbarButtonSize)
        }

        private var content: some View {
            HStack(alignment: viewLayout.value(standard: .center, large: .bottom)) {

                if !viewLayout.isLarge {
                    closeButton
                        .modifier(OverlayBarButtonStyleModifier())
                }

                TitleView(item: mediaSession.item, isTrial: mediaSession.trial != nil)
                    .frame(maxWidth: .infinity, alignment: .leading)

                ActionButtons()
                    .frame(height: viewLayout.toolbarButtonSize)
            }
        }

        var body: some View {
            content
                .font(.system(size: viewLayout.isLarge ? 30 : 24, weight: .semibold))
                .menuStyle(OverlayMenuStyle())
        }
    }
}

extension VideoPlayer.PlaybackControls.Toolbar {

    struct TitleView: PresentationView {

        @AdaptiveLayout
        private var viewLayout

        @State
        private var subtitleContentSize: CGSize = .zero

        var item: BaseItemDto
        let isTrial: Bool

        private var _titleSubtitle: (title: String, subtitle: String?) {
            if item.type == .episode, let parentTitle = item.parentTitle {
                // 同 Apple TV App：上面一行「第几季第几集 · 集名」，下面是剧名。
                let episode = [item.seasonEpisodeLabel, item.name].compactMap { $0 }.joined(separator: " · ")
                return (title: parentTitle, subtitle: episode.isEmpty ? nil : episode)
            }

            return (title: item.displayTitle, subtitle: nil)
        }

        private func _subtitle(_ subtitle: String) -> some View {
            Text(subtitle)
                .font(viewLayout.value(standard: .subheadline, large: .caption))
                .fontWeight(.medium)
                .foregroundStyle(.white)
                .trackingSize($subtitleContentSize)
        }

        private var title: some View {
            HStack(spacing: 12) {
                Text(_titleSubtitle.title)
                    .fontWeight(.semibold)
                    .lineLimit(1)
                if isTrial {
                    Text("边下边播")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 3)
                        .background(.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 6))
                        .fixedSize()
                }
            }
        }

        var standardView: some View {
            title
                .frame(maxWidth: .infinity, alignment: .leading)
                .overlay(alignment: .bottomLeading) {
                    if let subtitle = _titleSubtitle.subtitle {
                        _subtitle(subtitle)
                            .lineLimit(1)
                            .offset(y: subtitleContentSize.height)
                    }
                }
        }

        var largeView: some View {
            VStack(alignment: .leading) {
                if let subtitle = _titleSubtitle.subtitle {
                    Text(subtitle)
                        .font(.body)
                        .fontWeight(.semibold)
                }

                title.font(.title2)
            }
            .lineLimit(1)
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.6), radius: 8, y: 2)
        }
    }
}
