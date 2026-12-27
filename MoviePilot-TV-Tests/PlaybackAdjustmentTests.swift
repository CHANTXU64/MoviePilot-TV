import SwiftUI
import XCTest

@testable import MoviePilot_TV

@MainActor
final class PlaybackAdjustmentTests: XCTestCase {
  private func item(_ player: AetherPlayer) -> MediaPlayerItem {
    MediaPlayerItem(
      baseItem: BaseItemDto(id: "movie"), source: ServerMediaSource(id: "file", container: "mkv"),
      player: player, startSeconds: 0)
  }

  func testRelativeStepsReachPlayerAndResetOnlyTheSelectedDelay() {
    let player = AetherPlayer()
    defer { player.stop() }
    let playing = item(player)
    let subtitle = PlaybackAdjustmentSupplement.subtitleOffset
    let audio = PlaybackAdjustmentSupplement.audioOffset
    XCTAssertNotNil(subtitle.advanceWarning)
    XCTAssertNil(audio.advanceWarning)

    playing.subtitleOffset = .milliseconds(300)
    subtitle.adjust(playing, by: .seconds(-1))
    XCTAssertEqual(playing.subtitleOffset, .milliseconds(-700))
    XCTAssertEqual(player.subtitleAdvanceSecondsForTesting, AetherPlayer.subtitleOffsetLimit)
    subtitle.adjust(playing, by: .milliseconds(500))
    subtitle.adjust(playing, by: .milliseconds(50))
    subtitle.adjust(playing, by: .milliseconds(50))
    XCTAssertEqual(player.subtitles.delay, -0.1, accuracy: 0.0001)

    playing.audioOffset = .milliseconds(-350)
    audio.adjust(playing, by: .seconds(1))
    audio.adjust(playing, by: .milliseconds(-50))
    XCTAssertEqual(playing.audioOffset, .milliseconds(600))
    subtitle.reset(playing)
    XCTAssertEqual(player.subtitles.delay, 0)
    XCTAssertEqual(player.subtitleAdvanceSecondsForTesting, 0)
    XCTAssertEqual(playing.audioOffset, .milliseconds(600))
    audio.reset(playing)
    XCTAssertEqual(playing.audioOffset, .zero)
  }

  func testStepsClampAtBothLimitsAndCanImmediatelyReverse() {
    let player = AetherPlayer()
    defer { player.stop() }
    let playing = item(player)
    for (panel, limit) in [(PlaybackAdjustmentSupplement.audioOffset, 2000), (.subtitleOffset, 5000)] {
      for direction in [-1, 1] {
        playing[keyPath: panel.offset] = .milliseconds(direction * (limit - 50))
        panel.adjust(playing, by: .seconds(direction))
        XCTAssertEqual(playing[keyPath: panel.offset], .milliseconds(direction * limit))
        panel.adjust(playing, by: .milliseconds(-50 * direction))
        XCTAssertEqual(playing[keyPath: panel.offset], .milliseconds(direction * (limit - 50)))
      }
    }
  }

  func testValueTextReflectsOnlyItsOwnCurrentOffset() {
    let player = AetherPlayer()
    defer { player.stop() }
    let playing = item(player)
    let sub = PlaybackAdjustmentSupplement.subtitleOffset
    let audio = PlaybackAdjustmentSupplement.audioOffset
    sub.adjust(playing, by: .milliseconds(-550))
    audio.adjust(playing, by: .milliseconds(50))
    let expectedSub = "−\(Duration.milliseconds(550).formatted(.playbackOffset))"
    XCTAssertEqual(sub.valueText(for: playing), expectedSub)
    XCTAssertEqual(audio.valueText(for: playing), "+\(Duration.milliseconds(50).formatted(.playbackOffset))")
    audio.reset(playing)
    XCTAssertEqual(sub.valueText(for: playing), expectedSub)
    XCTAssertEqual(audio.valueText(for: playing), Duration.zero.formatted(.playbackOffset))
  }

  func testInitialFocusPrefersPlus50MillisecondsUnlessAtUpperLimit() async throws {
    let player = AetherPlayer()
    defer { player.stop() }
    let playing = item(player)
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first { $0.isKeyWindow }
    defer { previous?.makeKey() }
    for panel in [PlaybackAdjustmentSupplement.subtitleOffset, .audioOffset] {
      let focus = FocusCoordinator()
      let view = PlaybackAdjustmentButtons(supplement: panel, item: playing)
        .environmentObject(focus)
        .environment(\.colorScheme, .dark)
        .environment(\.layoutDirection, .leftToRight)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(white: 0.18))
      let window = UIWindow(windowScene: scene)
      window.rootViewController = UIHostingController(rootView: view)
      window.makeKeyAndVisible()
      defer {
        window.isHidden = true
        window.rootViewController = nil
      }
      window.layoutIfNeeded()
      let focusSystem = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
      func focusControl(_ id: String) async throws -> any UIFocusItem {
        focus.focus(id)
        for _ in 0..<60 where !focus.focusedIDs.contains(id) {
          try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(focus.focusedIDs.contains(id), "焦点应进入 \(id)")
        return try XCTUnwrap(focusSystem.focusedItem)
      }
      for value in [Duration.zero, panel.range.lowerBound, panel.range.upperBound, .milliseconds(50)] {
        playing[keyPath: panel.offset] = value
        let reset = try await focusControl(panel.resetFocusID)
        let fine = try await focusControl(panel.preferredFocusID)
        XCTAssertFalse(fine === reset)
        XCTAssertTrue(fine.canBecomeFocused)
        // 微调组只有左右两个按钮，直接检查 Focus Engine 选中的一侧。
        var environment: (any UIFocusEnvironment)? = fine
        while environment != nil && environment?.focusItemContainer == nil {
          environment = environment?.parentFocusEnvironment
        }
        let coordinates = try XCTUnwrap(environment?.focusItemContainer?.coordinateSpace)
        let centerX = coordinates.convert(fine.frame, to: window).midX
        if value == panel.range.upperBound {
          XCTAssertLessThan(centerX, window.bounds.midX, "\(panel.displayTitle) 已达上限时应聚焦 −0.05")
        } else {
          XCTAssertGreaterThan(centerX, window.bounds.midX, "\(panel.displayTitle) 当前为 \(value) 时应聚焦 +0.05")
        }
      }
    }
  }
}
