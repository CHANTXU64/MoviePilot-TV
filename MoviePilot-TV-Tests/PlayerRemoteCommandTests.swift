import CoreGraphics
import XCTest

@testable import MoviePilot_TV

/// 遥控器播放键、触控板中央和左右键快退快进的规则，与 Apple TV 系统播放器一致。
@MainActor
final class PlayerRemoteCommandTests: XCTestCase {
  private typealias ViewState = VideoPlayer.ViewState
  private typealias Scan = ViewState.Scan

  private func action(
    _ button: ViewState.PlaybackButton,
    presentation: ViewState.Presentation = .hidden,
    scrubbing: Bool = false,
    progressFocused: Bool = false,
    overlayFocused: Bool = false,
    canControl: Bool = true,
    paused: Bool = false
  ) -> ViewState.PlaybackButtonAction {
    ViewState.action(
      for: button,
      presentation: presentation,
      isScrubbing: scrubbing,
      isProgressBarFocused: progressFocused,
      isOverlayActionFocused: overlayFocused,
      canControlPlayback: canControl,
      isPaused: paused
    )
  }

  // MARK: 键盘按键

  func testKeyboardOnlyKeysAreLeftForTheSystemToMap() {
    typealias Container = VideoPlayer.UIContainerViewController
    // 键盘空格：类型是 2000 + HID 键码 44（模拟器遥控器的播放/暂停键实测如此），系统没人接时才转成播放/暂停键。
    let space = UIPress.PressType(rawValue: 2044)!
    XCTAssertTrue(Container.isKeyboardOnlyPress(space, hasKey: true), "空格要交给系统转成播放/暂停键，不能被「按任意键呼出控制条」接住")
    XCTAssertFalse(Container.isKeyboardOnlyPress(.playPause, hasKey: false), "系统转好的播放/暂停键照常处理")
    XCTAssertFalse(Container.isKeyboardOnlyPress(.leftArrow, hasKey: true), "带键盘信息但类型是遥控器方向键的，照常处理")
    XCTAssertFalse(Container.isKeyboardOnlyPress(space, hasKey: false), "不是键盘发来的未知按键不归这里管")
  }

  // MARK: 换集加载

  /// 换集、换版本开始加载时露出进度条（转圈在上面）：在「选集」面板里选了别的集也要收起面板露出来，
  /// 不然画面停在上一集，看不出选集已受理。
  func testItemLoadingRevealsProgressFromHiddenControlsAndOpenPanels() {
    XCTAssertTrue(ViewState.revealsProgressForItemLoading(from: .hidden), "自动接下一集时控制条已隐藏")
    XCTAssertTrue(ViewState.revealsProgressForItemLoading(from: .supplement("Queue-1")), "在选集面板里选了别的集")
    XCTAssertTrue(ViewState.revealsProgressForItemLoading(from: .supplement("Queue-1", showsPlaybackButtons: false)))
    XCTAssertFalse(ViewState.revealsProgressForItemLoading(from: .progress), "进度条已经显示")
    XCTAssertFalse(ViewState.revealsProgressForItemLoading(from: .controls), "控制条已经显示，不收成只有进度条")
  }

  /// 起播遮挡撤下后、控制条隐藏期间：加载立刻露出进度条，缓冲延迟后再露出；已开着面板或控制条时不强行切过去。
  func testActivityProgressRevealRules() {
    for activity: MediaSession.Activity? in [.loading, .buffering, .seeking, .switchingDisplay, nil] {
      XCTAssertEqual(
        ViewState.progressReveal(for: activity, from: .hidden, isStartupCovered: true), .none,
        "起播遮挡还在时不提前在底下展开进度条")
    }
    XCTAssertEqual(ViewState.progressReveal(for: .loading, from: .hidden, isStartupCovered: false), .immediate)
    XCTAssertEqual(ViewState.progressReveal(for: .buffering, from: .hidden, isStartupCovered: false), .delayed)
    XCTAssertEqual(ViewState.progressReveal(for: .seeking, from: .hidden, isStartupCovered: false), .none)
    XCTAssertEqual(ViewState.progressReveal(for: .switchingDisplay, from: .hidden, isStartupCovered: false), .none)
    XCTAssertEqual(ViewState.progressReveal(for: nil, from: .hidden, isStartupCovered: false), .none)

    for presentation: ViewState.Presentation in [.progress, .controls, .supplement("Info")] {
      for activity: MediaSession.Activity? in [.loading, .buffering, .seeking, nil] {
        XCTAssertEqual(
          ViewState.progressReveal(for: activity, from: presentation, isStartupCovered: false), .none,
          "进度条、控制条或补充面板已打开时不强行切换展示形态")
      }
    }
  }

  // MARK: 播放/暂停键、触控板中央

  func testPlayPauseWhileWatchingPausesAtOnceAndShowsControls() {
    XCTAssertEqual(action(.playPause), .pause(showsControls: true), "控制条收起时按一下就暂停，不只是呼出控制条")
    XCTAssertEqual(
      action(.playPause, presentation: .progress, progressFocused: true), .pause(showsControls: true),
      "只显示进度条时暂停，呼出完整控制条")
    XCTAssertEqual(action(.playPause, presentation: .controls, progressFocused: true), .pause(showsControls: false))
    XCTAssertEqual(action(.playPause, paused: true), .play, "控制条收起时暂停着，按一下接着播")
    XCTAssertEqual(action(.playPause, presentation: .controls, paused: true), .play)
    XCTAssertEqual(
      action(.playPause, presentation: .supplement("info")), .pause(showsControls: false), "开着面板也能暂停")
    XCTAssertEqual(action(.playPause, presentation: .supplement("info"), paused: true), .play)
  }

  func testSelectTogglesPlaybackLikeTheSystemPlayer() {
    XCTAssertEqual(action(.select), .pause(showsControls: true), "控制条收起时按触控板中央暂停")
    XCTAssertEqual(action(.select, paused: true), .play)
    XCTAssertEqual(action(.select, presentation: .controls, progressFocused: true), .pause(showsControls: false))
    XCTAssertEqual(
      action(.select, presentation: .progress), .pause(showsControls: true),
      "跳转后只显示进度条、焦点还没落到进度条上，按中央照样暂停")
    XCTAssertEqual(action(.select, presentation: .progress, paused: true), .play)
    XCTAssertEqual(action(.select, presentation: .controls), .forwardToFocusedControl, "聚焦在工具栏按钮上时按下按钮")
    XCTAssertEqual(action(.select, presentation: .supplement("chapters")), .forwardToFocusedControl, "面板里按下卡片")
    XCTAssertEqual(action(.select, overlayFocused: true), .forwardToFocusedControl, "聚焦在「跳过片头」时按下它")
    XCTAssertEqual(action(.playPause, overlayFocused: true), .pause(showsControls: true), "播放键不按画面上的按钮")
  }

  func testBothButtonsResumeFromTheScrubbedPosition() {
    XCTAssertEqual(
      action(.playPause, presentation: .progress, scrubbing: true, progressFocused: true, paused: true), .commitScrub,
      "拖动或快退快进中按播放键从新位置播放，不是取消")
    XCTAssertEqual(
      action(.select, presentation: .progress, scrubbing: true, progressFocused: true, paused: true), .commitScrub)
    XCTAssertEqual(action(.playPause, scrubbing: true, canControl: false), .ignore)
  }

  func testButtonsBeforePlaybackIsReady() {
    XCTAssertEqual(action(.playPause, canControl: false), .ignore)
    XCTAssertEqual(action(.select, canControl: false), .showControls, "还不能控制播放时，按中央仍呼出控制条")
    XCTAssertEqual(action(.select, presentation: .controls, progressFocused: true, canControl: false), .ignore)
  }

  // MARK: 快退快进

  func testPressingAgainCyclesSpeedsAndReverses() {
    var scan = Scan.next(after: nil, pressing: .forward)
    XCTAssertEqual(scan, Scan(direction: .forward))
    XCTAssertEqual(scan.rate, 2)
    scan = Scan.next(after: scan, pressing: .forward)
    XCTAssertEqual(scan.rate, 3)
    scan = Scan.next(after: scan, pressing: .forward)
    XCTAssertEqual(scan.rate, 4)
    scan = Scan.next(after: scan, pressing: .forward)
    XCTAssertEqual(scan.rate, 2, "4× 之后回到 2×")

    XCTAssertEqual(
      Scan.next(after: Scan(direction: .forward, level: 2), pressing: .backward), Scan(direction: .backward),
      "快进中按左键，从 2× 开始快退")
  }

  func testScanMovesAtItsRateAndStopsAtTheEnds() {
    let runtime = Duration.seconds(600)

    let forward = Scan(direction: .forward, level: 2)
    XCTAssertEqual(forward.position(after: .seconds(1), from: .seconds(100), runtime: runtime), .seconds(104))
    XCTAssertFalse(forward.hasReachedBound(.seconds(104), runtime: runtime))
    let nearEnd = forward.position(after: .seconds(10), from: .seconds(590), runtime: runtime)
    XCTAssertEqual(nearEnd, .seconds(598), "快进停在片尾前 2 秒，跳到最末尾会被当成播完")
    XCTAssertTrue(forward.hasReachedBound(nearEnd, runtime: runtime))

    let backward = Scan(direction: .backward)
    XCTAssertEqual(backward.position(after: .seconds(1), from: .seconds(100), runtime: runtime), .seconds(98))
    let start = backward.position(after: .seconds(10), from: .seconds(5), runtime: runtime)
    XCTAssertEqual(start, .zero)
    XCTAssertTrue(backward.hasReachedBound(start, runtime: runtime))

    XCTAssertEqual(Scan.upperBound(runtime: runtime), .seconds(598), "拖动中点左右键挪位置也停在片尾前 2 秒")

    let short = Scan(direction: .forward)
    let shortEnd = short.position(after: .seconds(1), from: .zero, runtime: .seconds(1))
    XCTAssertEqual(shortEnd, .zero, "比 2 秒还短的片子不往前走")
    XCTAssertTrue(short.hasReachedBound(shortEnd, runtime: .seconds(1)))
  }

  /// 触控板把拖动位置拖进片尾前 2 秒以内，再按住右键：进度条不动，也不跳过去，免得没确认就被当成播完。
  func testScanFromInsideTheEndMarginStopsInPlace() {
    let runtime = Duration.seconds(600)
    let forward = Scan(direction: .forward, level: 2)

    for dragged in [Duration.seconds(600), .milliseconds(599_500)] {
      let target = forward.position(after: .milliseconds(100), from: dragged, runtime: runtime)
      XCTAssertEqual(target, dragged, "不往前走，也不拉回片尾前 2 秒")
      XCTAssertTrue(forward.hasReachedBound(target, runtime: runtime), "到头了，快进停下等确认或取消")
    }

    let backward = Scan(direction: .backward)
    let back = backward.position(after: .milliseconds(100), from: .seconds(600), runtime: runtime)
    XCTAssertEqual(back, .milliseconds(597_800), "从片尾快退先回到片尾前 2 秒再退")
  }

  func testResidentPreviewReadsRealFrameWithoutMovingPausedClock() async throws {
    let video = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "track-selection", withExtension: "mkv"))
    let player = AetherPlayer()
    defer { player.stop() }
    player.load(PlaybackPayload(media: .url(video)), startTime: nil, selection: .init(), autoplay: false)
    for _ in 0..<500 where !player.isPlaybackReady { try await Task.sleep(for: .milliseconds(20)) }
    XCTAssertTrue(player.isPlaybackReady)
    let origin = player.position
    var image: CGImage?
    for _ in 0..<40 {
      image = await player.scrubPreview(at: .seconds(2))?.image
      if image != nil { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    player.endScrubPreview()
    let frame = try XCTUnwrap(image)
    XCTAssertGreaterThan(frame.width, 0)
    XCTAssertLessThanOrEqual(frame.width, 360)
    XCTAssertEqual(player.position, origin, accuracy: 0.1)
  }

  // MARK: 自动收起后的返回键

  /// 自动收起后，进度条淡出结束的 1 秒内按下的返回只消费、不退出；过了保护期才按隐藏态退出。
  func testMenuAfterAutoHideIsConsumedWithinGuard() {
    let state = ViewState()
    let hiddenAt = ContinuousClock.now
    state.showProgress()
    state.hideControls(autoHideAt: hiddenAt)

    XCTAssertTrue(
      state.shouldConsumeMenuAfterAutoHide(pressedAt: hiddenAt - .milliseconds(50)),
      "按住返回键时进度条才自动收起，也不能退出")
    XCTAssertTrue(
      state.shouldConsumeMenuAfterAutoHide(pressedAt: hiddenAt),
      "刚自动收起，进度条还在淡出，返回不能退出")
    XCTAssertTrue(
      state.shouldConsumeMenuAfterAutoHide(pressedAt: hiddenAt + .milliseconds(1_249)),
      "淡出结束 + 1 秒内")
    XCTAssertFalse(
      state.shouldConsumeMenuAfterAutoHide(pressedAt: hiddenAt + .milliseconds(1_250)),
      "保护期从淡出结束算 1 秒，1.25 秒后不再吞返回")
    XCTAssertFalse(
      state.shouldConsumeMenuAfterAutoHide(pressedAt: hiddenAt + .seconds(5)),
      "早就过了保护期")
  }

  /// 保护期只吞第一次返回：消费后立刻恢复隐藏态的退出语义，连按第二下就退出。
  func testMenuGuardOnlyConsumesTheFirstPress() {
    let state = ViewState()
    let hiddenAt = ContinuousClock.now
    state.hideControls(autoHideAt: hiddenAt)

    XCTAssertTrue(state.shouldConsumeMenuAfterAutoHide(pressedAt: hiddenAt + .milliseconds(100)))
    state.consumeMenuPressAfterAutoHide()
    XCTAssertFalse(
      state.shouldConsumeMenuAfterAutoHide(pressedAt: hiddenAt + .milliseconds(200)),
      "同一段保护期只消费一次")
    XCTAssertFalse(state.shouldConsumeMenuAfterAutoHide(pressedAt: hiddenAt + .milliseconds(300)))
  }

  /// 用户主动收起（先呼出、再收起）不能沿用上一次自动收起的计时。
  func testUserHideClearsAutoHideGuard() {
    let state = ViewState()
    let hiddenAt = ContinuousClock.now
    state.hideControls(autoHideAt: hiddenAt)
    state.showControls()
    state.hideControls(autoHideAt: nil)

    XCTAssertFalse(
      state.shouldConsumeMenuAfterAutoHide(pressedAt: hiddenAt + .milliseconds(100)),
      "用户主动收起后，返回应按隐藏态处理")
  }

  func testRevealingPlayerUIClearsPreviousAutoHideGuard() {
    let state = ViewState()
    let hiddenAt = ContinuousClock.now
    func check(_ presentation: ViewState.Presentation, reveal: () -> Void) {
      state.hideControls(autoHideAt: hiddenAt)
      XCTAssertTrue(state.shouldConsumeMenuAfterAutoHide(pressedAt: hiddenAt))
      reveal()
      XCTAssertEqual(state.presentation, presentation)
      XCTAssertFalse(state.shouldConsumeMenuAfterAutoHide(pressedAt: hiddenAt), "\(presentation)")
    }
    check(.controls) { state.showControls() }
    check(.progress) { state.showProgress() }
    check(.supplement("chapters")) { state.selectedSupplementID = "chapters" }
  }

  func testDisconnectClearsAutoHideAndDuplicateMenuWindows() {
    let state = ViewState()
    let first = ContinuousClock.now
    XCTAssertTrue(state.acceptMenuPress(now: first))
    state.hideControls(autoHideAt: first)
    XCTAssertTrue(state.shouldConsumeMenuAfterAutoHide(pressedAt: first))
    state.disconnect()
    XCTAssertFalse(state.shouldConsumeMenuAfterAutoHide(pressedAt: first))
    XCTAssertTrue(state.acceptMenuPress(now: first + .milliseconds(40)))
  }

  /// 自动收起由计时器完成：sink 真正走到 hide 并记下保护期，而不只是测 helper。
  func testAutoHideTimerStartsMenuGuard() async throws {
    let timer = PokeIntervalTimer(defaultInterval: 5)
    let state = ViewState(timer: timer)
    state.showControls()
    XCTAssertEqual(state.presentation, .controls)

    timer.poke(interval: 0.05)
    for _ in 0 ..< 100 {
      guard state.presentation != .hidden else { break }
      try await Task.sleep(for: .milliseconds(10))
    }

    XCTAssertEqual(state.presentation, .hidden, "计时器到点应收起控制条")
    XCTAssertTrue(
      state.shouldConsumeMenuAfterAutoHide(pressedAt: .now),
      "自动收起后保护期应已开始；sink 里漏掉记时这里会失败")
  }

  /// 同一次物理按键可能经多条入口各调一次：80ms 内的重复回调只处理一次，真正的下一次按键照常处理。
  func testDuplicateMenuPressCallbacksAreMerged() {
    let state = ViewState()
    let first = ContinuousClock.now
    XCTAssertTrue(state.acceptMenuPress(now: first))
    XCTAssertFalse(
      state.acceptMenuPress(now: first + .milliseconds(40)),
      "同一次按键的第二个入口不能再处理一次")
    XCTAssertTrue(
      state.acceptMenuPress(now: first + .milliseconds(80)),
      "真正的下一次按键照常处理")
  }

  /// 返回键的分支顺序：可见态只收起；保护期先于退出确认，但不会盖过面板、拖动和焦点在系统菜单上的情况。
  func testMenuActionOrder() {
    typealias Action = ViewState.MenuAction

    func action(
      _ presentation: ViewState.Presentation,
      scrubbing: Bool = false,
      focusOutside: Bool = false,
      guarded: Bool = false,
      confirmClose: Bool = false
    ) -> Action {
      ViewState.menuAction(
        presentation: presentation,
        isScrubbing: scrubbing,
        isFocusOutsidePlayer: focusOutside,
        isAutoHideGuarded: guarded,
        confirmClose: confirmClose
      )
    }

    XCTAssertEqual(action(.controls), .hideControls, "控制条可见时只收起")
    XCTAssertEqual(action(.controls, guarded: true), .hideControls, "可见时不能被保护期吞")
    XCTAssertEqual(action(.progress), .hideControls)
    XCTAssertEqual(action(.progress, scrubbing: true), .cancelScrub, "拖动中先取消")
    XCTAssertEqual(action(.supplement("chapters"), guarded: true), .dismissSupplement, "面板先关")
    XCTAssertEqual(action(.hidden, guarded: true), .consumeAutoHideGuard)
    XCTAssertEqual(
      action(.hidden, guarded: true, confirmClose: true), .consumeAutoHideGuard,
      "保护期先于退出确认")
    XCTAssertEqual(action(.hidden, confirmClose: true), .confirmClose)
    XCTAssertEqual(action(.hidden), .stop)
    XCTAssertEqual(action(.controls, focusOutside: true), .ignore, "系统菜单盖在上面时先让它消费")
    XCTAssertEqual(action(.hidden, focusOutside: true), .stop, "收起状态下焦点不在播放器里也照常退出")
  }
}
