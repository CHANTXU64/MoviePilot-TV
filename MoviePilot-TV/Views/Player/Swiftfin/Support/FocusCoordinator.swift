//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Objects/FocusCoordinator.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：工程开启 MemberImportVisibility，补 `import Combine`。
// 析构显式标为 `nonisolated`（tvOS 18.4–26.2 上，隔离析构在主线程、Task 之外执行会崩溃）。
//

import Combine
import SwiftUI

@MainActor
final class FocusCoordinator: ObservableObject {

    // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
    nonisolated deinit {}

    fileprivate struct Request: Equatable {

        let id: String
        let token = UUID()
        var defersSecondaryControls = false
    }

    enum InitialFocusRole {

        /// Holds focus while waiting for the initial content, optionally requesting it once.
        case placeholder

        /// Becomes available after the initial target receives focus.
        case secondary

        /// Releases secondary controls when there is no initial target, such as an empty or error view.
        case fallback
    }

    @Published
    private(set) var focusedIDs: Set<String> = []
    @Published
    private(set) var lastFocusedIDs: Set<String> = []
    @Published
    fileprivate var request: Request?

    var requestedFocusID: String? {
        request?.id
    }

    @Published
    private var pendingInitialFocusID: String?

    private var shouldFocusInitialPlaceholder = false

    var isInitialFocusPending: Bool {
        pendingInitialFocusID != nil || deferredFocusToken != nil
    }

    /// 需要等 UIKit 确认的请求。SwiftUI 的 FocusState 写入本身不能证明焦点已经落下。
    var deferredFocusToken: UUID? {
        guard let request, request.defersSecondaryControls else { return nil }
        return request.token
    }

    init(initial: String? = nil) {
        self.request = initial.map { Request(id: $0) }
    }

    /// Defers secondary controls until the target receives focus naturally.
    /// Optionally focuses the loading placeholder once, without requesting focus when content arrives.
    init(waitingFor id: String, focusPlaceholder: Bool = false) {
        self.pendingInitialFocusID = id
        self.shouldFocusInitialPlaceholder = focusPlaceholder
    }

    fileprivate func claimInitialPlaceholderFocus() -> Bool {
        guard isInitialFocusPending, shouldFocusInitialPlaceholder else { return false }

        shouldFocusInitialPlaceholder = false

        return true
    }

    func focus(_ id: String, deferringSecondaryControls: Bool = false) {
        resolveInitialFocus()
        request = Request(id: id, defersSecondaryControls: deferringSecondaryControls)
    }

    func finishDeferredFocus() {
        guard deferredFocusToken != nil else { return }
        request = nil
    }

    /// Completes initial focus once, including when loading ends without a target.
    func resolveInitialFocus() {
        guard pendingInitialFocusID != nil else { return }

        pendingInitialFocusID = nil
    }

    fileprivate func update(_ id: String, isFocused: Bool) {
        guard focusedIDs.contains(id) != isFocused else { return }

        if isFocused {
            focusedIDs.insert(id)

            if pendingInitialFocusID == id {
                resolveInitialFocus()
            }
        } else {
            focusedIDs.remove(id)
        }

        if focusedIDs.isNotEmpty {
            lastFocusedIDs = focusedIDs
        }
    }
}

#if os(tvOS)
private struct CoordinatedFocusScopeModifier<Value: Hashable>: ViewModifier {

    @State
    private var lastSelection: Value?

    let selection: FocusState<Value?>.Binding
    let values: [Value]

    private var preferredSelection: Value? {
        lastSelection.flatMap { values.contains($0) ? $0 : nil } ?? values.first
    }

    func body(content: Content) -> some View {
        content
            .focusSection()
            .defaultFocus(
                selection,
                preferredSelection,
                priority: selection.wrappedValue == nil ? .userInitiated : .automatic
            )
            .onChange(of: selection.wrappedValue) { _, newValue in
                guard let newValue else { return }

                lastSelection = newValue
            }
    }
}
#endif

private struct CoordinatedInitialFocusModifier: ViewModifier {

    @EnvironmentObject
    private var coordinator: FocusCoordinator

    @FocusState
    private var isPlaceholderFocused: Bool

    let role: FocusCoordinator.InitialFocusRole

    func body(content: Content) -> some View {
        switch role {
        case .placeholder:
            content
                .focusable(coordinator.isInitialFocusPending)
                .focusEffectDisabled()
                #if os(tvOS)
                .focused($isPlaceholderFocused)
                .onAppear {
                    if coordinator.claimInitialPlaceholderFocus() {
                        isPlaceholderFocused = true
                    }
                }
                #endif

        case .secondary:
            content
                .disabled(coordinator.isInitialFocusPending)
                .accessibilityHidden(coordinator.isInitialFocusPending)

        case .fallback:
            content
                .onAppear {
                    coordinator.resolveInitialFocus()
                }
        }
    }
}

private struct CoordinatedFocusModifier: ViewModifier {

    @EnvironmentObject
    private var coordinator: FocusCoordinator

    @FocusState
    private var localSelection: String?

    let id: String
    var selection: FocusState<String?>.Binding?

    private var focus: FocusState<String?>.Binding {
        selection ?? $localSelection
    }

    private func apply(_ request: FocusCoordinator.Request?) {
        guard request?.id == id else { return }

        focus.wrappedValue = id
    }

    func body(content: Content) -> some View {
        content
            .focused(focus, equals: id)
            .onAppear {
                apply(coordinator.request)
                coordinator.update(id, isFocused: focus.wrappedValue == id)
            }
            .onChange(of: focus.wrappedValue) {
                coordinator.update(id, isFocused: focus.wrappedValue == id)
            }
            .onChange(of: coordinator.request) {
                apply(coordinator.request)
            }
            .onDisappear {
                coordinator.update(id, isFocused: false)
            }
    }
}

extension View {

    #if os(tvOS)
    /// Remembers focus within a container, using the first value when no remembered target remains.
    /// Apply this to the stack or scroll view containing the coordinated controls.
    func coordinatedFocusScope<Value: Hashable>(
        _ selection: FocusState<Value?>.Binding,
        values: [Value]
    ) -> some View {
        modifier(CoordinatedFocusScopeModifier(selection: selection, values: values))
    }
    #endif

    func coordinatedFocus(_ role: FocusCoordinator.InitialFocusRole) -> some View {
        modifier(CoordinatedInitialFocusModifier(role: role))
    }

    func coordinatedFocus(_ id: String) -> some View {
        modifier(CoordinatedFocusModifier(id: id))
    }

    func coordinatedFocus(
        _ id: String,
        selection: FocusState<String?>.Binding?
    ) -> some View {
        modifier(CoordinatedFocusModifier(id: id, selection: selection))
    }
}
