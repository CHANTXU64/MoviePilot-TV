//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Objects/ToastProxy.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：
// - 析构显式标为 `nonisolated`（tvOS 18.4–26.2 上，隔离析构在主线程、Task 之外执行会崩溃）。
// - 只收文字和类型（`NotificationType`），停留时间按字数和类型算（`NoticeStyle`），开着旁白时念出来。
// - 去掉没有用到的 `Toaster`；显示由 `ToastOverlay` 负责，外观同普通页面的通知。
//

import Combine
import SwiftUI

@MainActor
class ToastProxy: ObservableObject {

    // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
    nonisolated deinit {}

    @Published
    var isPresenting: Bool = false
    @Published
    private(set) var message: String = ""
    @Published
    private(set) var type: NotificationType = .info

    private let pokeTimer = PokeIntervalTimer()
    private var pokeCancellable: AnyCancellable?

    init() {
        pokeCancellable = pokeTimer
            .sink { [weak self] in
                self?.dismiss()
            }
    }

    func present(_ message: String, type: NotificationType) {
        self.message = message
        self.type = type
        isPresenting = true
        NoticeStyle.announce(message)
        pokeTimer.poke(interval: NoticeStyle.duration(for: message, type: type))
    }

    func dismiss() {
        isPresenting = false
    }
}

extension VideoPlayer {

    /// 播放器里的一句话提示，和快捷键提示在同一个位置；它显示时快捷键提示让开。
    struct ToastOverlay: View {

        @ObservedObject
        var toast: ToastProxy

        @Environment(\.accessibilityReduceMotion)
        private var reduceMotion

        var body: some View {
            ZStack {
                if toast.isPresenting {
                    NoticeMessage(message: toast.message, type: toast.type)
                        .transition(NoticeStyle.transition(reduceMotion: reduceMotion))
                }
            }
            .animation(NoticeStyle.animation, value: toast.isPresenting)
        }
    }
}
