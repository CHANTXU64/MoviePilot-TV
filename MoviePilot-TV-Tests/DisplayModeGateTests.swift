import Combine
import SwiftUI
import XCTest

@testable import MoviePilot_TV

@MainActor
final class DisplayModeGateTests: XCTestCase {
  func testFirstFrameAndEngineReleaseAreBothRequired() {
    for status in [AetherPlayer.Status.playing, .paused, .seeking] {
      XCTAssertFalse(DisplayModeGate.canRevealVideo(status: status, hasFirstFrame: false, isAwaitingDisplaySwitch: false))
      XCTAssertFalse(DisplayModeGate.canRevealVideo(status: status, hasFirstFrame: true, isAwaitingDisplaySwitch: true))
      XCTAssertTrue(DisplayModeGate.canRevealVideo(status: status, hasFirstFrame: true, isAwaitingDisplaySwitch: false))
    }
  }

  func testNoBlackFrameWhileRetryingOrFinishing() {
    for status in [AetherPlayer.Status.idle, .loading, .failed, .ended] {
      for ready in [false, true] {
        XCTAssertFalse(DisplayModeGate.canRevealVideo(
          status: status, hasFirstFrame: ready, isAwaitingDisplaySwitch: false))
      }
    }
  }

  func testAudioOnlyFileReportsMissingVideoWithoutWaitingForFirstFrame() async throws {
    // 16 kHz 单声道 16 位静音 WAV。真实引擎探测这段本地数据，不依赖媒体服务器报出的轨道表。
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
    let header = Data([
      82, 73, 70, 70, 36, 0, 4, 0, 87, 65, 86, 69, 102, 109, 116, 32, 16, 0, 0, 0, 1, 0, 1, 0,
      128, 62, 0, 0, 0, 125, 0, 0, 2, 0, 16, 0, 100, 97, 116, 97, 0, 0, 4, 0,
    ])
    try (header + Data(count: 262144)).write(to: url)
    defer { try? FileManager.default.removeItem(at: url) }
    let player = AetherPlayer()
    var failures: [PlaybackFailure] = []
    let observation = player.observe { event, _ in
      if case .failed(let failure) = event { failures.append(failure) }
    }
    defer {
      observation.cancel()
      player.stop()
    }
    player.load(PlaybackPayload(media: .url(url)), startTime: nil, selection: TrackSelectionPolicy())
    for _ in 0..<250 where failures.isEmpty { try await Task.sleep(for: .milliseconds(20)) }
    let failure = try XCTUnwrap(failures.first)
    XCTAssertEqual(PlaybackFailureMessage.message(for: failure), "片源只有音频，没有视频轨道")
    XCTAssertEqual(PlaybackFailureMessage.firstFrameRecovery(for: failure), .switchVersion)
    XCTAssertFalse(PlaybackFailureMessage.canTryNextRoute(failure))
    XCTAssertFalse(player.isPlaying)
    XCTAssertEqual(failures.count, 1)
  }

  private final class Stages: ObservableObject {
    @Published var showsIndicator = true
    @Published var message: String? = "正在连接片源"
    @Published var failure: String?
    var current: String?
    var visible: [String] = []
  }

  private struct LoadingHost: View {
    @ObservedObject var stages: Stages

    var body: some View {
      PlaybackLoadingScreen(
        showsIndicator: stages.showsIndicator, message: stages.message, failureMessage: stages.failure
      ) { title in
        stages.current = title
        if let title { stages.visible.append(title) }
      }
    }
  }

  func testLoadingMessageWaitsAgainAfterConfirmationAndDebouncesStageChanges() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let stages = Stages()
    let host = UIHostingController(rootView: LoadingHost(stages: stages))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await Task.sleep(for: .milliseconds(250))
    stages.showsIndicator = false
    try await Task.sleep(for: .milliseconds(2150))
    XCTAssertTrue(stages.visible.isEmpty)
    stages.showsIndicator = true
    try await Task.sleep(for: .milliseconds(1200))
    stages.message = "正在准备播放"
    try await Task.sleep(for: .milliseconds(550))
    XCTAssertTrue(stages.visible.isEmpty, "确认弹窗停留的时间不能算进本次转圈")
    try await Task.sleep(for: .milliseconds(650))
    XCTAssertEqual(stages.visible, ["正在准备播放"], "中途阶段变化不重新等两秒")
    stages.message = "正在匹配显示模式"
    try await Task.sleep(for: .milliseconds(70))
    stages.message = "正在等待首帧"
    try await Task.sleep(for: .milliseconds(410))
    XCTAssertEqual(stages.visible, ["正在准备播放", "正在等待首帧"])
    stages.message = "正在准备播放"
    try await Task.sleep(for: .milliseconds(70))
    stages.message = nil
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertNil(stages.current, "只留转圈时立即清掉旧文字，不等 200 毫秒")
    try await Task.sleep(for: .milliseconds(310))
    XCTAssertNil(stages.current)
    XCTAssertEqual(stages.visible, ["正在准备播放", "正在等待首帧"], "不能补显延迟中的提示或默认文字")
    stages.showsIndicator = false
    try await Task.sleep(for: .milliseconds(100))
    stages.failure = "等待视频首帧超时"
    stages.showsIndicator = true
    try await Task.sleep(for: .milliseconds(350))
    XCTAssertEqual(stages.visible.last, "等待视频首帧超时", "查媒体库链接时，失败原因不受两秒门限限制")
  }
}
