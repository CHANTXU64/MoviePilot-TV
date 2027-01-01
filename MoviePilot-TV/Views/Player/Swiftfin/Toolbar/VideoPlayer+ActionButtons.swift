//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Views/VideoPlayer/Components/Toolbar/ActionButtons/VideoPlayer+ActionButtons.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：删去 iOS 分支（投屏）；按钮列表的 Swiftfin 设置项 `barActionButtons` / `menuActionButtons` 换成
// `VideoPlayerDefaults` 里的同名常量（取值即 Swiftfin 默认值），过滤规则不变；菜单按钮一律用不带圈的省略号
// （`AppSymbol.playerMenu`，带圈的已是加载中）。「画面比例」固定在菜单最上面，排在跳过片头等片段操作之前。
// 工具栏不设默认焦点：控制层的初始焦点由 `PlaybackControls` 交给进度条，工具栏内由系统落到可聚焦的按钮，不会指向禁用的「上一集」。
//

import SwiftUI

extension VideoPlayer.PlaybackControls.Toolbar {

    struct ActionButtons: View {

        typealias ViewState = VideoPlayer.ViewState

        @AdaptiveLayout
        private var viewLayout

        private let rawBarActionButtons = VideoPlayerDefaults.barActionButtons
        private let rawMenuActionButtons = VideoPlayerDefaults.menuActionButtons

        @Environment(ViewState.self)
        private var viewState
        @Environment(MediaSession.self)
        private var mediaSession


        @FocusState
        private var focusedButton: String?

        private func resolvedActionButtons(_ rawButtons: [VideoPlayerActionButton]) -> [VideoPlayerActionButton] {
            var filteredButtons = rawButtons

            filteredButtons.removeAll(equalTo: .pictureInPicture)

            // 载入时轨道表会短暂清空，工具栏保留上一份就绪布局，延迟菜单只看当前轨道。
            if !mediaSession.playbackState.showsAudioButton {
                filteredButtons.removeAll(equalTo: .audio)
            }
            if !mediaSession.showsSubtitleButton {
                filteredButtons.removeAll(equalTo: .subtitles)
            }
            if mediaSession.enginePlayer.audioTracks.isEmpty {
                filteredButtons.removeAll(equalTo: .audioOffset)
            }
            if mediaSession.subtitleAdjustment == nil {
                filteredButtons.removeAll(equalTo: .subtitleOffset)
            }

            if mediaSession.trial != nil || mediaSession.playbackItem == nil || !(mediaSession.player is MediaPlayerOffsetProviding) {
                filteredButtons.removeAll { $0 == .audioOffset || $0 == .subtitleOffset }
            }

            if !Parts.isAvailable(for: mediaSession.playbackItem) {
                filteredButtons.removeAll(equalTo: .parts)
            }

            if !Versions.isAvailable(for: mediaSession.playbackItem) {
                filteredButtons.removeAll(equalTo: .versions)
            }

            if mediaSession.queue == nil {
                filteredButtons.removeAll { $0 == .playNextItem }
                filteredButtons.removeAll { $0 == .playPreviousItem }
            }

            let chapterCount = viewState.supplements
                .compactMap { $0 as? MediaChaptersSupplement }
                .first?
                .chapters
                .count ?? 0

            if chapterCount < 2 {
                filteredButtons.removeAll { $0 == .nextChapter }
                filteredButtons.removeAll { $0 == .previousChapter }
            }

            if mediaSession.trial != nil || mediaSession.item.isLiveStream {
                filteredButtons.removeAll { $0 == .playbackSpeed }
                filteredButtons.removeAll { $0 == .parts }
            }

            return filteredButtons
        }

        private var barActionButtons: [VideoPlayerActionButton] {
            resolvedActionButtons(rawBarActionButtons)
        }

        private var menuActionButtons: [VideoPlayerActionButton] {
            resolvedActionButtons(rawMenuActionButtons)
        }

        private var menuLabel: some View {
            Label(L10n.menu, systemImage: AppSymbol.playerMenu)
        }

        @ViewBuilder
        private func view(for button: VideoPlayerActionButton) -> some View {
            switch button {
            case .audio:
                Audio()
            case .audioOffset:
                AudioOffset()
            case .pictureInPicture:
                PictureInPicture()
            case .playbackSpeed:
                PlaybackRateMenu()
            case .parts:
                Parts()
            case .playNextItem:
                PlayNextItem()
            case .playPreviousItem:
                PlayPreviousItem()
            case .nextChapter:
                NextChapter()
            case .previousChapter:
                PreviousChapter()
            case .subtitles:
                Subtitles()
            case .subtitleOffset:
                SubtitleOffset()
            case .versions:
                Versions()
            case .videoScale:
                VideoScaleMenu()
            }
        }

        @ViewBuilder
        private var anime4KMenu: some View {
            if let current = mediaSession.anime4K {
                Menu("Anime4K", systemImage: AppSymbol.anime) {
                    Section("处理方式") {
                        Picker("处理方式", selection: Binding(
                            get: { mediaSession.anime4K?.mode ?? current.mode },
                            set: { mediaSession.changeAnime4K(.mode($0), for: current) }
                        )) {
                            ForEach(PlaybackTuning.Animation.allCases.filter { $0 != .off }, id: \.self) { mode in
                                Text(mode.title).tag(mode)
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                    Section("模型大小") {
                        Picker("模型大小", selection: Binding(
                            get: { mediaSession.anime4K?.size ?? current.size },
                            set: { mediaSession.changeAnime4K(.size($0), for: current) }
                        )) {
                            ForEach(PlaybackTuning.ModelSize.allCases, id: \.self) { size in
                                Text(size.title).tag(size)
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    }
                }
            }
        }

        @ViewBuilder
        private var segmentMenuItems: some View {
            if let action = mediaSession.segments.introMenuAction {
                Button {
                    mediaSession.segments.perform(action, fromMenu: true)
                } label: {
                    Label(action.segment.kind.actionTitle, systemImage: AppSymbol.skipSegment)
                }
            }
            if let series = mediaSession.segments.seriesMenuTarget {
                Menu("本剧片头片尾", systemImage: AppSymbol.seriesSkip) {
                    Picker("本剧片头片尾", selection: Binding(
                        get: { mediaSession.segments.seriesMode },
                        set: { mediaSession.segments.setSeriesMode($0, for: series) }
                    )) {
                        Text("跟随预设").tag(PlaybackSkipMode?.none)
                        ForEach(PlaybackSkipMode.allCases, id: \.self) { mode in
                            Text(mode.title).tag(Optional(mode))
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                }
                .menuOrder(.fixed)
            }
        }

        @ViewBuilder
        private var compactView: some View {
            let barButtons = barActionButtons
            let menuButtons = menuActionButtons.subtracting(barActionButtons + [.videoScale])

            Menu {
                VideoScaleMenu()
                anime4KMenu
                segmentMenuItems
                ForEach(
                    barButtons,
                    content: view(for:)
                )

                if barButtons.isNotEmpty, menuButtons.isNotEmpty {
                    Divider()
                }

                ForEach(
                    menuButtons,
                    content: view(for:)
                )
            } label: {
                menuLabel
            }
            .frame(width: viewLayout.toolbarButtonSize, height: viewLayout.toolbarButtonSize)
            .withViewContext(.isInMenu)
        }

        private var regularView: some View {
            HStack(spacing: viewLayout.toolbarButtonSpacing) {
                ForEach(barActionButtons) { button in
                    view(for: button)
                        .frame(width: viewLayout.toolbarButtonSize, height: viewLayout.toolbarButtonSize)
                        .coordinatedFocus(ViewState.Focus.action(button.rawValue), selection: $focusedButton)
                }

                if menuActionButtons.isNotEmpty || mediaSession.segments.hasMenuItems {
                    Menu {
                        VideoScaleMenu()
                        anime4KMenu
                        segmentMenuItems
                        ForEach(
                            menuActionButtons.subtracting([.videoScale]),
                            content: view(for:)
                        )
                        .withViewContext(.isInMenu)
                    } label: {
                        menuLabel
                    }
                    .frame(width: viewLayout.toolbarButtonSize, height: viewLayout.toolbarButtonSize)
                    .coordinatedFocus(ViewState.Focus.action("menu"), selection: $focusedButton)
                }
            }
            .focusSection()
        }

        var body: some View {
            Group {
                if viewState.isCompact {
                    compactView
                } else {
                    regularView
                }
            }
            .modifier(VideoPlayer.PlaybackControls.OverlayBarButtonStyleModifier())
        }
    }
}
