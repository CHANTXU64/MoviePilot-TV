//
// Swiftfin is subject to the terms of the Mozilla Public
// License, v2.0. If a copy of the MPL was not distributed with this
// file, you can obtain one at https://mozilla.org/MPL/2.0/.
//
// Copyright (c) 2026 Jellyfin & Jellyfin Contributors
//
// 本文件改自 Swiftfin：Shared/Views/VideoPlayer/Container/VideoPlayer+ViewState.swift
// Modifications for MoviePilot-TV are also licensed under MPL-2.0.
//
// 修改：
// - 删去 `#if os(iOS)` 分支（iOS 的点击/平移手势状态）。
// - 补充面板列表的 Swiftfin 设置项换成 `VideoPlayerDefaults.supplements`（取 Swiftfin 默认值）。
// - 直播节目单（EPGSupplement）只在直播条目且开启实验设置时出现，依赖整个 Jellyfin 直播电视模块，未移植：去掉追加它的分支。
// - Swiftfin 的 `isolated deinit` 改为 `nonisolated deinit`：tvOS 18 上隔离析构的回部署会崩溃（工程约定）。
// - 章节不在条目上，取 `MediaSession.chapters` 传给面板；章节有无变化时与换条目一样检查选中的面板还在不在
//   （检查抽成 `supplementsDidChange`）。
// - 遥控器行为按系统播放器：去掉长按右键的 2 倍速，改为按住左右键快退、快进（`Scan`，见 VideoPlayer+RemoteCommands.swift）；
//   拖动分「确认」「取消（回到原处）」「丢弃（换集、退出时直接清掉）」三种结束方式。
// - 控制条不再压黑色渐变，只有打开面板时才压暗画面；控制条 5 秒、只显示进度条时 2 秒后自动收起。
// - 新增「媒体信息」面板的详细显示开关 `showsDetailedMediaInfo`。
// - 起播遮挡撤下后、控制条隐藏期间遇到加载或持续缓冲，自动露出进度条显示转圈/缓冲环；慢跳转超时未落定也在进度条补显示转圈。
//

import Combine
import Foundation
import Observation
import SwiftUI
import UIKit

extension VideoPlayer {

    @MainActor
    @Observable
    final class ViewState {

        var layoutSize: CGSize = .zero
        var systemInsets: EdgeInsets = .zero

        var supplementInsets: EdgeInsets {
            systemInsets.max(ViewLayout.platformDefault.edgePadding)
        }


        enum Presentation: Equatable {

            case hidden
            case progress
            case controls
            case supplement(String, showsPlaybackButtons: Bool = true)
        }

        enum ActivityProgressReveal: Equatable {

            case none
            case immediate
            case delayed
        }

        enum Element {

            case overlayActions
            case progress
            case toolbar
            case playbackButtons
            case supplements
        }

        enum Interaction: Hashable {

            case pan
            case seekingPress
            case button(UUID)
            case menu(UUID)
        }

        enum Focus {

            static let progress = "player.progress"
            static let controls = "player.controls"
            static let supplementTabs = "player.supplementTabs"

            static func action(_ id: String) -> String {
                "player.action.\(id)"
            }

            static func supplementContent(_ id: String) -> String {
                "player.supplementContent.\(id)"
            }
        }

        struct OverlayAction: Identifiable {

            struct ID: Hashable {

                let providerID: String
                let actionID: String

                var focusID: String {
                    "player.overlayAction.\(providerID.count):\(providerID)\(actionID)"
                }
            }

            let id: ID
            let button: VideoPlayerOverlayAction
        }

        var overlayActions: [OverlayAction] {
            let providers: [any VideoPlayerOverlayActionProviding] = supplements
                .compactMap { $0 as? any VideoPlayerOverlayActionProviding }

            return providers.flatMap { provider in
                provider.overlayActions.map {
                    OverlayAction(id: .init(providerID: provider.id, actionID: $0.id), button: $0)
                }
            }
        }

        var isPresentingOverlayActions: Bool {
            visibleElements.contains(.overlayActions)
        }

        var isOverlayActionFocused: Bool {
            isPresentingOverlayActions && overlayActions.contains { focusCoordinator.focusedIDs.contains($0.id.focusID) }
        }

        func performOverlayAction(_ id: OverlayAction.ID) {
            guard isPresentingOverlayActions,
                  let action = overlayActions.first(where: { $0.id == id })
            else { return }

            action.button.action()
            refreshAutoDismiss()
        }

        private func focusPlaybackControls() {
            let id = mediaSession?.item.isLiveStream == true ? Focus.controls : Focus.progress

            let waitsForSlider = id == Focus.progress && presentation == .controls
                && containerView?.isProgressSliderFocused != true
            focusCoordinator.focus(id, deferringSecondaryControls: waitsForSlider)
            containerView?.setNeedsFocusUpdate()
        }

        /// 连续按上下集时，后一次切换会取代前一次，加载状态可能一直为真。
        func playAdjacentItem(_ intent: PlaybackIntent) {
            guard let mediaSession, intent.item.id != nil, !mediaSession.isPlayerCovered,
                  !isBeingDismissed else { return }

            mediaSession.playNewItem(intent: intent)
            if presentation == .controls, mediaSession.state == .loadingItem, !isPresentingModal {
                focusPlaybackControls()
            }
        }

        func updateOverlayActionFocus(previousIDs: [OverlayAction.ID] = []) {
            guard !isPresentingModal else { return }

            if presentation == .hidden, isPresentingOverlayActions {
                if !isOverlayActionFocused, let first = overlayActions.first {
                    focusCoordinator.focus(first.id.focusID)
                }
            } else if isPresentingProgress,
                      previousIDs.contains(where: {
                          focusCoordinator.focusedIDs.contains($0.focusID) ||
                              focusCoordinator.lastFocusedIDs.contains($0.focusID)
                      }),
                      !isOverlayActionFocused
            {
                focusPlaybackControls()
            }
        }

        private(set) var presentation: Presentation = .hidden

        var isGestureLocked: Bool = false {
            didSet {
                if isGestureLocked {
                    discardScrub()
                    hideControls(autoHideAt: nil)
                }
            }
        }

        /// 「媒体信息」面板是否详细显示。跟着播放界面走：换集、换版本后保持，退出播放即恢复成关，不存偏好。
        var showsDetailedMediaInfo = false

        var isBeingDismissed = false
        var isCompact: Bool = false

        /// 单独存一份，只在开始、结束拖动时变：拖动和快退快进中位置每秒变好几次，只读这个的视图不必跟着重算。
        private(set) var isScrubbing = false
        /// 跳转耗时超过 `activityIndicatorDelay` 时为真，供进度条显示转圈，避开本地短跳转闪烁。
        private(set) var showsSeekingIndicator = false

        var selectedSupplementID: String? {
            get {
                guard case let .supplement(id, _) = presentation else { return nil }

                return id
            }
            set {
                guard !isGestureLocked, newValue != selectedSupplementID else { return }

                transition(to: newValue.map { .supplement($0) } ?? .controls)
            }
        }

        var selectedSupplement: any VideoPlayerSupplement? {
            guard let selectedSupplementID else { return nil }

            return supplements.first { $0.id == selectedSupplementID }
        }

        private(set) var guestSupplement: any VideoPlayerSupplement?

        var supplements: [any VideoPlayerSupplement] {
            if let guestSupplement {
                return [guestSupplement]
            }

            guard let mediaSession, let item = mediaSession.playbackItem else { return [] }

            let chapters = mediaSession.chapters
            let selected = VideoPlayerDefaults.supplements.compactMap {
                $0.makeSupplement(for: item, queue: mediaSession.queue, chapters: chapters)
            }

            return selected
        }

        var singleSupplement: any VideoPlayerSupplement? {
            let supplements = supplements

            return supplements.count == 1 ? supplements.first : nil
        }

        func presentGuestSupplement(_ supplement: some VideoPlayerSupplement) {
            guard !isGestureLocked else { return }

            guestSupplement = supplement
            transition(to: .supplement(supplement.id))
        }

        private var pendingSupplementFocusID: String?
        private var hasCompletedInitialReveal = false

        var isSupplementFocusPending: Bool {
            pendingSupplementFocusID != nil
        }

        // The host fade and container slide can finish in either order. Keep the request
        // pending until the preferred control receives focus after these transitions.
        func focusSupplementIfNeeded(_ id: String) {
            guard pendingSupplementFocusID == id,
                  let selectedSupplement, selectedSupplement.id == id
            else { return }

            containerView?.focusSupplementContent()
            focusCoordinator.focus(selectedSupplement.preferredFocusID)
        }

        var isPresentingSupplement: Bool {
            selectedSupplementID != nil
        }

        var isPresentingFullScreenSupplement: Bool {
            !isCompact && selectedSupplement?.presentationStyle == .expanded
        }

        var isPresentingControls: Bool {
            presentation == .controls || isPresentingSupplement
        }

        var isPresentingProgress: Bool {
            guard !isGestureLocked else {
                return false
            }

            return isScrubbing || presentation == .progress || presentation == .controls
        }

        /// 只随点播进度条显示，拖动或快进时给预览让位。
        var progressStallMessage: String? {
            guard isPresentingProgress, !isScrubbing, let mediaSession, !mediaSession.item.isLiveStream else { return nil }
            return mediaSession.sourceStallMessage
        }

        var isProgressBarFocused: Bool {
            focusCoordinator.focusedIDs.contains(Focus.progress)
        }

        var isFocusOutsidePlayer: Bool {
            focusCoordinator.focusedIDs.isEmpty && focusCoordinator.lastFocusedIDs.isNotEmpty
        }

        // 仅露出进度条时，焦点可能仍在从上次的工具栏按钮交接。
        var acceptsPlaybackFocus: Bool {
            presentation == .hidden || presentation == .progress || !isFocusOutsidePlayer
        }

        private var canUseSegment: Bool {
            !isBeingDismissed && !isGestureLocked && !isScrubbing && !isPresentingSupplement
                && interactions.isEmpty && !isPresentingModal && acceptsPlaybackFocus
        }

        var allowsSkipShortcut: Bool {
            canUseSegment && (presentation != .controls || isProgressBarFocused || focusCoordinator.lastFocusedIDs.isEmpty)
        }

        /// 焦点停在工具栏不影响自动播放。按钮按下、菜单和拖动由 canUseSegment 统一拦截。
        var allowsAutomaticSkip: Bool {
            canUseSegment && containerView?.isHandlingPlayPause == false
                && UIApplication.shared.applicationState == .active
        }

        var presentationControllerShouldDismiss: Bool {
            presentation == .controls && !isScrubbing && interactions.isEmpty
        }

        /// Layout and interaction affect visibility, without writing another state.
        var visibleElements: Set<Element> {
            guard !isGestureLocked else { return [] }

            if isScrubbing {
                return [.progress]
            }

            switch presentation {
            case .hidden:
                return overlayActions.isEmpty ? [] : [.overlayActions]

            case .progress:
                return overlayActions.isEmpty ? [.progress] : [.progress, .overlayActions]

            case .controls:
                // 控制条不压暗画面：和系统播放器一样只有几个玻璃控件，下面的字幕不被挡住。
                var elements: Set<Element> = [.progress, .toolbar, .playbackButtons]


                if supplements.isNotEmpty {
                    elements.insert(.supplements)
                }

                return elements

            case let .supplement(_, showsPlaybackButtons):
                // 打开面板也不压暗画面：面板、卡片自己带玻璃底，文字不靠黑色渐变衬。
                if ViewLayout.platformDefault.isLarge {
                    return [.supplements]
                }

                if isCompact {
                    return showsPlaybackButtons
                        ? [.toolbar, .playbackButtons, .supplements]
                        : [.toolbar, .supplements]
                }

                return isPresentingFullScreenSupplement
                    ? [.supplements]
                    : [.toolbar, .supplements]
            }
        }

        let focusCoordinator: FocusCoordinator = .init()

        private var scrubPosition: Duration? {
            didSet {
                if oldValue != scrubPosition { updateScrubPreview() }
                if (oldValue == nil) != (scrubPosition == nil) {
                    isScrubbing = scrubPosition != nil
                    freezePlaybackTimeIfHidden()
                    syncSeekingIndicator()
                    refreshAutoDismiss()
                }
            }
        }

        private var hiddenPlaybackSeconds: Duration = .zero

        /// Keep hidden progress mounted without observing the live timeline.
        /// Playback actions and new scrubs must still use the session's time.
        var playbackSeconds: Duration {
            isPresentingProgress ? mediaSession?.timelineSeconds ?? .zero : hiddenPlaybackSeconds
        }

        var scrubbedSeconds: Duration {
            get {
                scrubPosition ?? playbackSeconds
            }
            set {
                guard isScrubbing else { return }

                scrubPosition = newValue
            }
        }

        let toastProxy: ToastProxy = .init()

        @ObservationIgnored
        weak var containerView: VideoPlayer.UIContainerViewController?
        private(set) weak var mediaSession: MediaSession?

        private let timer: PokeIntervalTimer
        private let activityIndicatorDelay: Duration
        private let previewInterval: Duration
        private var interactions: Set<Interaction> = []
        /// 最近一次自动收起开始的时刻；用户主动收起会清空。保护期由 `shouldConsumeMenuAfterAutoHide` 定义。
        @ObservationIgnored
        private var lastAutoHideAt: ContinuousClock.Instant?
        /// 最近一次已处理的返回键时刻：同一次按下的重复回调用它去重。
        @ObservationIgnored
        private var lastMenuPressAt: ContinuousClock.Instant?
        @ObservationIgnored
        private var cancellables: Set<AnyCancellable> = []
        @ObservationIgnored
        private var sessionObservations: Set<AnyCancellable> = []
        @ObservationIgnored
        private var bufferingRevealTask: Task<Void, Never>?
        @ObservationIgnored
        private var seekIndicatorTask: Task<Void, Never>?


        var isPresentingCloseConfirmation: Bool = false {
            didSet {
                refreshAutoDismiss()
            }
        }

        /// Sheet 的绑定可能先于关闭动画清空。只查播放器及其子控制器，避免把播放器自身的全屏呈现算进去。
        var isPresentingModal: Bool {
            isPresentingCloseConfirmation || PresentationReadyAction.firstPresentedController(in: containerView) != nil
        }

        private(set) var scrubOriginSeconds: Duration?
        // 一次手势内固定时间坐标。后台刚补齐分段、引擎修正片长时，已选的位置仍指向原来的文件。
        private var scrubTimeline: PlaybackTimeline?

        var progressTimeline: PlaybackTimeline? {
            isScrubbing ? scrubTimeline : mediaSession?.timeline
        }

        var progressRuntime: Duration? {
            progressTimeline?.duration ?? mediaSession?.runtime
        }

        /// 正在快退、快进（按住左右键开始）；拖动中但没有自动移动时为 nil。
        private(set) var scan: Scan?
        @ObservationIgnored
        private var scanTask: Task<Void, Never>?
        private var previewFrame: AetherPlayer.PreviewFrame?
        var scrubPreview: CGImage? { previewFrame?.image }
        @ObservationIgnored
        private var previewTask: Task<Void, Never>?

        /// 快退快进开始时正在播放：取消后接着播。
        @ObservationIgnored
        private var scanResumesPlayback = false

        private var localPreviewPosition: Duration? {
            guard let scrubPosition else { return nil }
            return mediaSession?.previewPosition(at: scrubPosition, using: scrubTimeline)
        }

        /// 同时只解一帧。连续滑动时合并到最新位置，移动较远、跨段或未命中就只显示时间。
        private func updateScrubPreview() {
            guard let position = localPreviewPosition, let player = mediaSession?.enginePlayer else {
                previewTask?.cancel()
                previewTask = nil
                previewFrame = nil
                return
            }
            // 同一缓存区间共用关键帧，越过边界立刻收图。没有区间的帧只属于本次请求位置。
            if previewFrame?.validRange?.contains(position.seconds) == true { return }
            previewFrame = nil
            guard previewTask == nil else { return }
            let generation = player.generation
            previewTask = Task { [weak self, weak player, previewInterval] in
                defer {
                    if !Task.isCancelled { self?.previewTask = nil }
                }
                while !Task.isCancelled, let target = self?.localPreviewPosition,
                      let player, player.generation == generation {
                    let frame = await player.scrubPreview(at: target)
                    guard !Task.isCancelled, player.generation == generation,
                          let latest = self?.localPreviewPosition else { return }

                    if let frame {
                        if frame.validRange?.contains(latest.seconds) ?? (latest == target) {
                            self?.previewFrame = frame
                        } else if latest != target {
                            // 解码期间已滑出这一帧的区间，立即追最新位置。命中和缓存未命中仍节流。
                            continue
                        }
                    }
                    try? await Task.sleep(for: previewInterval)
                    if self?.previewFrame != nil { return }
                    if self?.localPreviewPosition == target,
                       frame == nil || frame?.validRange?.contains(target.seconds) == false { return }
                }
            }
        }

        func beginScrub() {
            guard !isScrubbing, !isGestureLocked, mediaSession?.canSeek == true else { return }

            scrubTimeline = mediaSession?.timeline
            scrubOriginSeconds = mediaSession?.timelineSeconds
            scrubPosition = scrubOriginSeconds
        }

        /// 从拖动（或快退快进）停下的位置播放。
        func commitScrub(resumePlayback: Bool = false) {
            guard isScrubbing else { return }

            let target = scrubbedSeconds
            let timeline = scrubTimeline
            discardScrub()
            mediaSession?.seekOnTimeline(to: target, using: timeline)

            if resumePlayback {
                mediaSession?.setPlaybackRequestStatus(status: .playing)
            }
        }

        /// 用户放弃这次拖动（返回键、焦点离开进度条）：回到原处；快退快进前在播放的，接着播。
        func cancelScrub() {
            guard isScrubbing else { return }

            let resumesPlayback = scanResumesPlayback
            discardScrub()
            if resumesPlayback {
                mediaSession?.setPlaybackRequestStatus(status: .playing)
            }
        }

        /// 直接清掉拖动状态，不跳转也不改播放状态：换集、退出、不能再跳转时用，免得把旧位置跳到新条目上。
        func discardScrub() {
            stopScan()
            scanResumesPlayback = false
            scrubPosition = nil
            mediaSession?.enginePlayer.endScrubPreview()
            scrubOriginSeconds = nil
            scrubTimeline = nil
        }

        /// 拖动中点一下左右键：拖动位置前后挪一格，不跳转。和快进一样停在片尾前 `Scan.endMargin`，确认后不会被当成播完。
        func moveScrub(by offset: Duration) {
            guard isScrubbing else { return }

            let upper = Scan.upperBound(runtime: progressRuntime ?? .zero)
            scrubPosition = min(max(scrubbedSeconds + offset, .zero), upper)
        }

        /// 按住左右键：开始快退、快进。画面暂停，进度条按倍速移动（见 `Scan`）。
        func beginScan(_ direction: Scan.Direction) {
            guard let mediaSession, mediaSession.canSeek, progressRuntime != nil else { return }

            if !isScrubbing {
                let wasPlaying = mediaSession.playbackRequestStatus == .playing
                beginScrub()
                guard isScrubbing else { return }

                scanResumesPlayback = wasPlaying
            }

            if mediaSession.playbackRequestStatus == .playing {
                mediaSession.setPlaybackRequestStatus(status: .paused)
            }

            scan = Scan(direction: direction)
            startScanTask()
        }

        /// 快退快进中再点一下左右键：换档或掉头（见 `Scan.next`）。
        func stepScan(_ direction: Scan.Direction) {
            guard isScrubbing, scan != nil else { return }

            scan = Scan.next(after: scan, pressing: direction)
        }

        private func stopScan() {
            scanTask?.cancel()
            scanTask = nil
            scan = nil
        }

        /// 长按只移动预览位置，到边界后停下，等用户确认或取消。
        private func startScanTask() {
            scanTask?.cancel()
            scanTask = Task { [weak self] in
                let clock = ContinuousClock()
                var lastTick = clock.now

                while !Task.isCancelled {
                    try? await Task.sleep(for: .milliseconds(100))

                    guard !Task.isCancelled,
                          let self,
                          let scan = self.scan,
                          let position = self.scrubPosition,
                          self.mediaSession?.canSeek == true,
                          let runtime = self.progressRuntime
                    else { return }

                    let now = clock.now
                    // 挂起（回到主屏幕、屏保）后回来，不把整段离开的时间一次补上。
                    let elapsed = min(now - lastTick, Scan.maximumTickInterval)
                    let target = scan.position(after: elapsed, from: position, runtime: runtime)
                    lastTick = now
                    self.scrubPosition = target

                    if scan.hasReachedBound(target, runtime: runtime) {
                        self.scan = nil
                        self.scanTask = nil
                        return
                    }
                }
            }
        }

        init(
            timer: PokeIntervalTimer? = nil,
            activityIndicatorDelay: Duration = VideoPlayerDefaults.activityIndicatorDelay,
            previewInterval: Duration = .milliseconds(150)
        ) {
            self.timer = timer ?? .init(defaultInterval: VideoPlayerDefaults.controlsAutoHideInterval)
            self.activityIndicatorDelay = activityIndicatorDelay
            self.previewInterval = previewInterval

            self.timer
                .sink { [weak self] in
                    guard let self, canAutoDismiss else { return }

                    // UIKit presentations do not all participate in SwiftUI focus.
                    if isPresentingModal {
                        refreshAutoDismiss()
                        return
                    }

                    withAnimation(.linear(duration: VideoPlayerDefaults.controlsFadeDuration)) {
                        self.hideControls(autoHideAt: ContinuousClock.now)
                    }
                }
                .store(in: &cancellables)

            focusCoordinator.$focusedIDs
                .dropFirst()
                .receive(on: DispatchQueue.main)
                .sink { [weak self] focusedIDs in
                    guard let self else { return }

                    if let supplement = self.selectedSupplement,
                       self.pendingSupplementFocusID == supplement.id,
                       focusedIDs.contains(supplement.preferredFocusID)
                    {
                        self.pendingSupplementFocusID = nil
                    }

                    self.refreshAutoDismiss()
                }
                .store(in: &cancellables)

        }

        nonisolated deinit {}

        /// 面板列表变了：选中的面板还在就保持，不在了就回到控制条。
        private func supplementsDidChange() {
            if let selectedSupplementID {
                if supplements.contains(where: { $0.id == selectedSupplementID }) {
                    transition(to: presentation)
                } else {
                    self.selectedSupplementID = nil
                }
            }

            if supplements.isEmpty {
                containerView?.cancelSupplementPan()
            }
        }

        func connect(mediaSession: MediaSession) {
            sessionObservations.removeAll()
            cancelActivityIndicatorTasks()
            self.mediaSession = mediaSession
            mediaSession.segments.controls = self
            freezePlaybackTimeIfHidden()

            var previousActivity: (MediaSession.Activity?, Bool, Bool)?
            var previousRevealInput: (MediaSession.Activity?, Bool)?

            let observations = [
                ObservationToken { [weak mediaSession] in
                    mediaSession?.playbackItem
                } onChange: { [weak self] _ in
                    guard let self else { return }

                    supplementsDidChange()

                    discardScrub()
                    freezePlaybackTimeIfHidden()
                },
                // 页签会在播放中途出现或消失：章节可能从有变成没有（播放器读出的片长更短、读完发现文件里也没有章节），
                // 光盘标题要等播放器读出标题列表才有。
                ObservationToken { [weak mediaSession] in
                    #if DEBUG || TESTING
                    (mediaSession?.chapters.isShown, mediaSession?.playbackItem?.showsDiscTitles, mediaSession?.playbackItem?.discScan != nil)
                    #else
                    (mediaSession?.chapters.isShown, mediaSession?.playbackItem?.showsDiscTitles)
                    #endif
                } onChange: { [weak self] _ in
                    self?.supplementsDidChange()
                },
                // 播放中断：收起控制层和面板，中断 Sheet 后面只留停住的画面。
                ObservationToken { [weak mediaSession] in
                    mediaSession?.interruptionMessage != nil
                } onChange: { [weak self] interrupted in
                    guard let self, interrupted else { return }

                    containerView?.cancelPlayPause()
                    discardScrub()
                    hideControls(autoHideAt: nil)
                },
                ObservationToken { [weak mediaSession] in
                    mediaSession?.playbackRequestStatus
                } onChange: { [weak self] status in
                    guard let self else { return }

                    // 打开订阅面板时的暂停不露出控制条，关掉面板就接着播。
                    if status == .paused, presentation == .hidden, self.mediaSession?.isWaitingForFirstFrame != true,
                       self.mediaSession?.trialReminder.editing == nil {
                        showControls()
                    }

                    refreshAutoDismiss()
                },
                ObservationToken { [weak mediaSession] in
                    (mediaSession?.activity, mediaSession?.canSeek == true, mediaSession?.isWaitingForFirstFrame == true)
                } onChange: { [weak self] state in
                    guard let self else { return }

                    if let previousActivity, previousActivity == state {
                        return
                    }

                    previousActivity = state

                    if !state.1 {
                        // 不能再跳转了（重新载入、换集）：只清状态。快退快进时暂停是这里加的，恢复播放。
                        let resumesPlayback = scanResumesPlayback
                        discardScrub()
                        if resumesPlayback {
                            self.mediaSession?.setPlaybackRequestStatus(status: .playing)
                        }
                    }

                    let revealInput = (state.0, state.2)
                    if previousRevealInput == nil || previousRevealInput! != revealInput {
                        previousRevealInput = revealInput
                        syncBufferingProgressReveal(activity: state.0, isStartupCovered: state.2)
                    }
                    syncSeekingIndicator()
                    refreshAutoDismiss()
                },
                // 换集、换版本开始加载：加载转圈在进度条上，要让它看得见，用户才知道操作已受理。
                // 控制条已自动隐藏（自动接下一集）时露出进度条；在「选集」等面板里选了别的集时收起面板、露出进度条
                // （系统播放器从选集列表选集后同样收起列表）。上下集按钮由 playAdjacentItem 交回焦点。
                // 加载期间 activity 非 nil，canAutoDismiss 为假不会提前收；加载结束后由现有自动收起逻辑收掉。
                ObservationToken { [weak mediaSession] in
                    mediaSession?.state == .loadingItem
                } onChange: { [weak self] isLoadingItem in
                    guard let self, isLoadingItem else { return }

                    containerView?.cancelPlayPause()
                    if Self.revealsProgressForItemLoading(from: presentation) {
                        showProgress(keepingControls: false)
                    }
                },
            ]

            observations.forEach { $0.store(in: &sessionObservations) }
        }

        func disconnect() {
            sessionObservations.removeAll()
            focusCoordinator.finishDeferredFocus()
            cancelActivityIndicatorTasks()
            discardScrub()
            timer.stop()

            lastAutoHideAt = nil
            lastMenuPressAt = nil
            if mediaSession?.segments.controls === self { mediaSession?.segments.controls = nil }
            mediaSession = nil
            hiddenPlaybackSeconds = .zero
        }

        /// 起播遮挡撤下后执行一次初始控制条展示：遮挡仍在时等待；遮挡撤下时若已中断、已停止，
        /// 或仍在加载中（由 `progressReveal` 接管露出进度条）则不改写当前形态。
        func revealInitialControlsIfNeeded() {
            guard !hasCompletedInitialReveal,
                  let mediaSession,
                  !mediaSession.isWaitingForFirstFrame
            else { return }

            hasCompletedInitialReveal = true

            guard !isBeingDismissed,
                  !mediaSession.isStopped,
                  mediaSession.interruptionMessage == nil,
                  mediaSession.activity != .loading,
                  presentation == .hidden
            else { return }

            showControls()
        }

        func showControls() {
            guard !isGestureLocked else { return }

            if !isPresentingControls {
                transition(to: .controls)
            } else {
                refreshAutoDismiss()
            }
        }

        /// 换集、换版本开始加载时是否切到只显示进度条（加载转圈在进度条上）：控制条隐藏着、或开着面板时切过去；
        /// 已经显示着进度条或控制条时不动。
        static func revealsProgressForItemLoading(from presentation: Presentation) -> Bool {
            switch presentation {
            case .hidden, .supplement: true
            case .progress, .controls: false
            }
        }

        /// 起播遮挡撤下后、控制条隐藏期间遇到加载或缓冲时，是否自动露出进度条显示转圈/缓冲环：
        /// `.loading`（如回前台重建）立刻露出；`.buffering` 延迟片刻仍未恢复再露出，避免瞬时抖动闪烁。
        /// 已经显示进度条、控制条，或用户正在浏览补充面板时不动，不强行打断面板。
        static func progressReveal(
            for activity: MediaSession.Activity?,
            from presentation: Presentation,
            isStartupCovered: Bool
        ) -> ActivityProgressReveal {
            guard !isStartupCovered, presentation == .hidden else { return .none }

            switch activity {
            case .loading: return .immediate
            case .buffering: return .delayed
            case .seeking, .switchingDisplay, nil: return .none
            }
        }

        /// Reveal the least UI needed for a seek, retaining an already open overlay.
        func showProgress(keepingControls: Bool = true, stealsOverlayActionFocus: Bool = true) {
            guard !isGestureLocked else { return }

            if presentation == .hidden || !keepingControls {
                transition(to: .progress, focusesProgress: stealsOverlayActionFocus || !isOverlayActionFocused)
            } else {
                refreshAutoDismiss()
            }
        }

        /// `autoHideAt` 非空表示这次是自动收起，返回键保护期从该时刻开始；用户主动收起传 nil，同时清掉上一次的保护期。
        func hideControls(autoHideAt: ContinuousClock.Instant?) {
            transition(to: .hidden, autoHideAt: autoHideAt)
        }

        /// 按下时还看得见进度条，或仍在自动收起的保护期内，即便松开时已经过期也只消费这一次。
        func shouldConsumeMenuAfterAutoHide(pressedAt: ContinuousClock.Instant) -> Bool {
            guard let lastAutoHideAt else { return false }

            let guardDuration: Duration = VideoPlayerDefaults.menuExitGuard
                + .seconds(VideoPlayerDefaults.controlsFadeDuration)
            return pressedAt < lastAutoHideAt + guardDuration
        }

        /// 保护期内的返回已判定为消费：清掉保护期，之后立即恢复正常退出语义。
        func consumeMenuPressAfterAutoHide() {
            lastAutoHideAt = nil
        }

        /// 同一次物理按键可能经多条入口各到一次；第一次接受并记下时刻，
        /// 短窗口内的后续回调丢弃，窗口外的下一次按键照常处理。
        func acceptMenuPress(now: ContinuousClock.Instant = ContinuousClock.now) -> Bool {
            if let lastMenuPressAt,
               lastMenuPressAt.duration(to: now) < VideoPlayerDefaults.menuDuplicateWindow
            {
                return false
            }

            lastMenuPressAt = now
            return true
        }

        func toggleControls() {
            if isPresentingControls {
                hideControls(autoHideAt: nil)
            } else {
                showControls()
            }
        }

        func togglePlaybackButtons() {
            guard isCompact, case let .supplement(id, showsPlaybackButtons) = presentation else { return }

            transition(to: .supplement(id, showsPlaybackButtons: !showsPlaybackButtons))
        }

        func setInteraction(_ interaction: Interaction, active: Bool) {
            if active {
                interactions.insert(interaction)
            } else {
                interactions.remove(interaction)
            }

            refreshAutoDismiss()
        }

        private var canAutoDismiss: Bool {
            guard presentation != .hidden,
                  !isScrubbing,
                  !isPresentingSupplement,
                  interactions.isEmpty,
                  mediaSession?.activity == nil,
                  mediaSession?.playbackRequestStatus != .paused else { return false }

            // Menus take focus out of the player, including nested system menus.
            // Resume the countdown only after focus returns to our controls.
            guard !isPresentingCloseConfirmation,
                  !isFocusOutsidePlayer
            else { return false }


            return true
        }

        private var autoDismissInterval: TimeInterval {
            presentation == .progress
                ? VideoPlayerDefaults.progressAutoHideInterval
                : VideoPlayerDefaults.controlsAutoHideInterval
        }

        func refreshAutoDismiss() {
            if canAutoDismiss {
                timer.poke(interval: autoDismissInterval)
            } else {
                timer.stop()
            }
        }

        private func transition(
            to presentation: Presentation,
            focusesProgress: Bool = true,
            autoHideAt: ContinuousClock.Instant? = nil
        ) {
            // 中断期间暂停、重试加载和缓冲都会要求露出控制层，一律保持收起，直到中断解除。
            let interrupted = mediaSession?.interruptionMessage != nil
            let presentation = interrupted ? .hidden : presentation

            let wasPresentingSupplement = isPresentingSupplement
            let wasPresentingProgress = isPresentingProgress
            let previousSupplementID = selectedSupplementID

            lastAutoHideAt = interrupted ? nil : autoHideAt
            self.presentation = presentation
            if presentation != .controls {
                focusCoordinator.finishDeferredFocus()
            }
            if presentation != .hidden {
                bufferingRevealTask?.cancel()
                bufferingRevealTask = nil
            }
            freezePlaybackTimeIfHidden()

            if selectedSupplementID != guestSupplement?.id {
                guestSupplement = nil
            }

            if selectedSupplementID != previousSupplementID {
                pendingSupplementFocusID = singleSupplement?.id == selectedSupplementID ? selectedSupplementID : nil
            }

            if wasPresentingSupplement || isPresentingSupplement {
                containerView?.presentSupplementContainer(isPresentingSupplement)
            }

            if isPresentingProgress, focusesProgress,
               !wasPresentingProgress || (presentation == .controls && !isProgressBarFocused)
            {
                focusPlaybackControls()
            }

            refreshAutoDismiss()
        }

        private func syncBufferingProgressReveal(activity: MediaSession.Activity?, isStartupCovered: Bool) {
            switch Self.progressReveal(for: activity, from: presentation, isStartupCovered: isStartupCovered) {
            case .none:
                bufferingRevealTask?.cancel()
                bufferingRevealTask = nil
            case .immediate:
                bufferingRevealTask?.cancel()
                bufferingRevealTask = nil
                showProgress(keepingControls: false, stealsOverlayActionFocus: false)
            case .delayed:
                guard bufferingRevealTask == nil else { return }

                let delay = activityIndicatorDelay
                bufferingRevealTask = Task { [weak self] in
                    try? await Task.sleep(for: delay)
                    guard !Task.isCancelled, let self,
                          Self.progressReveal(
                              for: self.mediaSession?.activity,
                              from: self.presentation,
                              isStartupCovered: self.mediaSession?.isWaitingForFirstFrame == true
                          ) == .delayed
                    else { return }

                    self.bufferingRevealTask = nil
                    self.showProgress(keepingControls: false, stealsOverlayActionFocus: false)
                }
            }
        }

        private func syncSeekingIndicator() {
            guard mediaSession?.activity == .seeking, !isScrubbing, mediaSession?.isWaitingForFirstFrame != true else {
                seekIndicatorTask?.cancel()
                seekIndicatorTask = nil
                if showsSeekingIndicator {
                    showsSeekingIndicator = false
                }
                return
            }

            guard !showsSeekingIndicator, seekIndicatorTask == nil else { return }

            let delay = activityIndicatorDelay
            seekIndicatorTask = Task { [weak self] in
                try? await Task.sleep(for: delay)
                guard !Task.isCancelled, let self,
                      self.mediaSession?.activity == .seeking,
                      !self.isScrubbing,
                      self.mediaSession?.isWaitingForFirstFrame != true
                else { return }

                self.seekIndicatorTask = nil
                self.showsSeekingIndicator = true
            }
        }

        private func cancelActivityIndicatorTasks() {
            bufferingRevealTask?.cancel()
            bufferingRevealTask = nil
            seekIndicatorTask?.cancel()
            seekIndicatorTask = nil
            if showsSeekingIndicator {
                showsSeekingIndicator = false
            }
        }

        private func freezePlaybackTimeIfHidden() {
            guard !isPresentingProgress else {
                return
            }

            hiddenPlaybackSeconds = mediaSession?.timelineSeconds ?? .zero
        }
    }
}
