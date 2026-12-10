import CoreGraphics
import SwiftUI
import XCTest

@testable import MoviePilot_TV

/// 系统字幕上报的完整时序：把带 `TextSubtitleReporting` 的视图挂进真实窗口，
/// 用注入的上报闭包记录每一次调用，覆盖图片字幕识别、重复快照、结束、不可见和换轨。
@MainActor
final class SubtitleReportingTests: XCTestCase {
  private static let onePixel: CGImage = {
    let context = CGContext(
      data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    return context.makeImage()!
  }()

  private final class Recorder {
    var calls: [[String]] = []
  }

  private struct Hosted: View {
    let snapshot: SubtitleSnapshot?
    let isVisible: Bool
    let report: @MainActor ([String]) -> Void

    var body: some View {
      Color.clear.modifier(
        TextSubtitleReporting(snapshot: snapshot, isVisible: isVisible, reportCaptions: report))
    }
  }

  private func imageSnapshot(_ text: String?) -> SubtitleSnapshot {
    var snapshot = SubtitleSnapshot()
    snapshot.images = [
      .init(
        id: 1, image: Self.onePixel,
        frame: CGRect(x: 0.1, y: 0.8, width: 0.2, height: 0.1), recognizedText: text)
    ]
    return snapshot
  }

  private func textSnapshot(_ text: String) -> SubtitleSnapshot {
    var snapshot = SubtitleSnapshot()
    snapshot.texts = [.init(id: 1, spans: [SubtitleSpan(text: text)], alignment: nil, position: nil)]
    return snapshot
  }

  private func view(_ snapshot: SubtitleSnapshot?, isVisible: Bool, recorder: Recorder) -> Hosted {
    Hosted(snapshot: snapshot, isVisible: isVisible, report: { recorder.calls.append($0) })
  }

  private func present(_ host: UIHostingController<Hosted>) throws -> (UIWindow, UIWindow?) {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    return (window, previous)
  }

  private func teardown(_ window: UIWindow, restore previous: UIWindow?) {
    window.isHidden = true
    window.rootViewController = nil
    previous?.makeKey()
  }

  private func waitFor(
    _ condition: @MainActor () -> Bool, timeout: Duration = .seconds(3)
  ) async throws {
    let deadline = ContinuousClock.now + timeout
    while ContinuousClock.now < deadline {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTFail("等待上报超时")
  }

  /// 图片字幕先没有识别文字、识别结果晚到、相同快照重复发布、播放结束。
  func testReportsRecognitionOnceAndClearsWhenItEnds() async throws {
    let recorder = Recorder()
    let host = UIHostingController(rootView: view(imageSnapshot(nil), isVisible: true, recorder: recorder))
    let (window, previous) = try present(host)
    defer { teardown(window, restore: previous) }

    try await waitFor { recorder.calls.count == 1 }
    XCTAssertEqual(recorder.calls.last, [], "图片还没识别出文字：先按无文字上报")

    host.rootView = view(imageSnapshot("门上的字"), isVisible: true, recorder: recorder)
    try await waitFor { recorder.calls.last == ["门上的字"] }

    let countAfterText = recorder.calls.count
    host.rootView = view(imageSnapshot("门上的字"), isVisible: true, recorder: recorder)
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(recorder.calls.count, countAfterText, "相同快照重复发布不重复上报")

    host.rootView = view(nil, isVisible: true, recorder: recorder)
    try await waitFor { recorder.calls.last == [] }
  }

  /// 播放器不可见时清空上报，回到可见时同一句重新上报。
  func testVisibilityClearsAndRestoresCaptions() async throws {
    let recorder = Recorder()
    let host = UIHostingController(rootView: view(textSnapshot("对白"), isVisible: true, recorder: recorder))
    let (window, previous) = try present(host)
    defer { teardown(window, restore: previous) }

    try await waitFor { recorder.calls.last == ["对白"] }

    host.rootView = view(textSnapshot("对白"), isVisible: false, recorder: recorder)
    try await waitFor { recorder.calls.last == [] }

    host.rootView = view(textSnapshot("对白"), isVisible: true, recorder: recorder)
    try await waitFor { recorder.calls.last == ["对白"] }
  }

  /// 换字幕轨上报新的一句，关闭字幕时清空。
  func testSwitchingTrackReportsNewTextAndTurningOffClears() async throws {
    let recorder = Recorder()
    let host = UIHostingController(rootView: view(textSnapshot("第一句"), isVisible: true, recorder: recorder))
    let (window, previous) = try present(host)
    defer { teardown(window, restore: previous) }

    try await waitFor { recorder.calls.last == ["第一句"] }

    host.rootView = view(textSnapshot("第二句"), isVisible: true, recorder: recorder)
    try await waitFor { recorder.calls.last == ["第二句"] }

    host.rootView = view(nil, isVisible: true, recorder: recorder)
    try await waitFor { recorder.calls.last == [] }
  }
}
