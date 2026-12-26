//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Swiftfin tvOS/Views/VideoPlayer/PlaybackControls/PlaybackControls.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：补 `import Combine`（MemberImportVisibility）；左右键按系统播放器处理：点一下跳 10 秒，按住快退、快进
// （见 PlaybackControls+PressHandling.swift），跳转不再弹顶部提示。控制层的默认焦点是进度条（直播除外）。
//

import Combine
import SwiftUI

extension VideoPlayer {

    struct PlaybackControls: View {

        typealias ViewState = VideoPlayer.ViewState

        @Environment(ViewState.self)
        var viewState
        @Environment(MediaSession.self)
        var mediaSession

        @EnvironmentObject
        private var focusCoordinator: FocusCoordinator

        @FocusState
        private var focusedProgress: String?

        /// 正在处理的左右键（按下到松开之间）。
        @State
        var seekingPress: UIPress.PressType?
        /// 等待长按的计时；按满 `VideoPlayerDefaults.scanHoldDelay` 开始快退、快进。
        @State
        var scanHoldTask: Task<Void, Never>?
        /// 这次按键已经靠按住开始了快退快进：松开时不再当成点一下。
        @State
        var didBeginScanByHolding = false

        /// 播报由时间旁的缓冲指示器统一提供。
        @ViewBuilder
        private func sourceStallNotice(bottomPadding: CGFloat = 0) -> some View {
            if let message = viewState.progressStallMessage {
                Text(message)
                    .font(.caption)
                    .playerOverlayText()
                    .padding(.bottom, bottomPadding)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }

        var body: some View {
            @Bindable
            var viewState = viewState
            let showsToolbar = viewState.visibleElements.contains(.toolbar)

            VStack(alignment: .leading, spacing: 0) {
                // 控制层贴底。工具栏展开时提示单独占一行，收起时借用标题的位置。
                if showsToolbar {
                    sourceStallNotice(bottomPadding: 16)
                }

                Toolbar()
                    .coordinatedFocus(.secondary)
                    .isVisible(showsToolbar)
                    .enabled(showsToolbar)
                    .overlay(alignment: .bottomLeading) {
                        if !showsToolbar { sourceStallNotice() }
                    }
                    .padding(.bottom, 30)

                PlaybackProgress(focus: $focusedProgress)
                    .fixedSize(horizontal: false, vertical: true)
                    .isVisible(viewState.isPresentingProgress)
                    .enabled(viewState.isPresentingProgress)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .edgePadding(.horizontal)
            // 控制层默认把焦点交给进度条，避免容器重算首选焦点时落到上方工具栏的默认按钮。
            .defaultFocus(
                $focusedProgress,
                mediaSession.item.isLiveStream ? nil : ViewState.Focus.progress,
                priority: focusCoordinator.isInitialFocusPending ? .userInitiated : .automatic
            )
            .task(id: focusCoordinator.deferredFocusToken) {
                // 滑块晚于控制层进入焦点树时，UIKit 不一定自己重新选焦点。获焦立即结束，最多等一秒。
                guard let token = focusCoordinator.deferredFocusToken else { return }
                for attempt in 1...10 {
                    guard (try? await Task.sleep(for: .milliseconds(100))) != nil,
                          focusCoordinator.deferredFocusToken == token
                    else { return }
                    if attempt < 10 { viewState.containerView?.retryProgressFocus() }
                }
                focusCoordinator.finishDeferredFocus()
            }
            .focusSection()
            .coordinatedFocus(ViewState.Focus.controls)
            .animation(.easeInOut(duration: 0.25), value: viewState.isPresentingSupplement)
            .animation(.easeInOut(duration: VideoPlayerDefaults.controlsFadeDuration), value: viewState.presentation)
            .animation(.linear(duration: 0.1), value: viewState.isScrubbing)
            .alert(L10n.closePlayer, isPresented: $viewState.isPresentingCloseConfirmation) {
                Button(L10n.cancel, role: .cancel) {}

                Button(L10n.ok, role: .destructive) {
                    mediaSession.stop()
                }
            } message: {
                Text(L10n.closePlayerWarning)
            }
            .onReceive(viewState.containerView?.onPressEvent ?? .init()) { press in
                handlePressEvent(press)
            }
            .onDisappear {
                resetSeekingPress()
                viewState.discardScrub()
            }
            .onChange(of: mediaSession.playbackItem.map(ObjectIdentifier.init), initial: true) { _, _ in
                resetSeekingPress()
            }
            .onReceive(
                focusCoordinator.$focusedIDs
                    .map { $0.contains(ViewState.Focus.progress) }
                    .removeDuplicates()
                    .dropFirst()
            ) { isFocused in
                guard !isFocused else { return }

                viewState.cancelScrub()
                resetSeekingPress()
            }
        }
    }
}
