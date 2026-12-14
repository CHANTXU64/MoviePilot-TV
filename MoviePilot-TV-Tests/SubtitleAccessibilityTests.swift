import AetherEngine
import CoreGraphics
import XCTest

@testable import MoviePilot_TV

/// 图片字幕（PGS 等）的识别文字怎么进读屏和系统字幕上报：快照全文要带上识别结果，
/// 没识别出来时保持静音，识别文本晚到要算作快照变化，载入选项只在要求时打开识别。
@MainActor
final class SubtitleAccessibilityTests: XCTestCase {
  private static let onePixel: CGImage = {
    let context = CGContext(
      data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    return context.makeImage()!
  }()

  private func imageCue(_ recognizedText: String?, isForced: Bool = false) -> SubtitleSnapshot.ImageCue {
    SubtitleSnapshot.ImageCue(
      id: 2, image: Self.onePixel, frame: CGRect(x: 0.1, y: 0.8, width: 0.2, height: 0.1),
      recognizedText: recognizedText, isForced: isForced)
  }

  func testOnlyForcedImagesReachOverlayVoiceOverAndCaptionReporting() {
    let presentation = SubtitlePresentation()
    let images = [false, true].enumerated().map { index, forced in
      TimedSubtitle(start: 0, end: 10, content: .image(
        id: index, image: Self.onePixel, position: .zero, canvas: .zero,
        recognizedText: forced ? "翻译" : "对白", isForced: forced))
    }
    presentation.update(cues: images)
    XCTAssertEqual(presentation.snapshot?.images.count, 2)
    presentation.forcedOnly = true
    XCTAssertEqual(presentation.snapshot?.images.map(\.id), [1])
    XCTAssertEqual(presentation.snapshot?.text, "翻译")
    presentation.forcedOnly = false
    XCTAssertEqual(presentation.snapshot?.captionTexts, ["对白", "翻译"])
    presentation.forcedOnly = true
    presentation.reset()
    XCTAssertNil(presentation.snapshot)
    XCTAssertFalse(presentation.forcedOnly)
  }

  func testSnapshotTextIncludesRecognizedImageText() {
    var snapshot = SubtitleSnapshot()
    snapshot.texts = [.init(id: 1, spans: [SubtitleSpan(text: "对白")], alignment: nil, position: nil)]
    snapshot.images = [imageCue("门上的字")]

    XCTAssertEqual(snapshot.captionTexts, ["对白", "门上的字"])
    XCTAssertEqual(snapshot.text, "对白\n门上的字")

    snapshot.texts.append(.init(id: 3, spans: [SubtitleSpan(text: "  \n ")], alignment: nil, position: nil))
    XCTAssertEqual(snapshot.captionTexts, ["对白", "门上的字"], "空白文字 cue 不算可读内容")
    XCTAssertEqual(snapshot.text, "对白\n门上的字")
  }

  /// 没开识别或还没读出来：图片字幕只有画面、没有可读文字，读屏和系统字幕都不该拿到内容。
  func testImageOnlySnapshotStaysSilentWithoutRecognizedText() {
    var snapshot = SubtitleSnapshot()
    snapshot.images = [imageCue(nil)]

    XCTAssertFalse(snapshot.isEmpty, "画面还在，只是没有文字")
    XCTAssertTrue(snapshot.captionTexts.isEmpty)
    XCTAssertTrue(snapshot.text.isEmpty)

    var blank = SubtitleSnapshot()
    blank.images = [imageCue("  \n ")]
    XCTAssertTrue(blank.captionTexts.isEmpty, "只有空白的识别结果不算可读内容")
    XCTAssertTrue(blank.text.isEmpty)
  }

  /// 识别结果是后补发布的：文本变了必须算快照变化，否则界面不会重新发布、读屏仍拿到旧内容。
  func testImageCueEqualityTracksRecognizedText() {
    XCTAssertNotEqual(imageCue(nil), imageCue("门上的字"))
    XCTAssertEqual(imageCue("门上的字"), imageCue("门上的字"))
  }

  /// 引擎 cue 的识别文字和强制标记要真的带到界面数据里（`TimedSubtitle.init(_:)` 的搬运）。
  func testTimedSubtitleCarriesRecognizedTextAndForcedFlagFromEngineCue() {
    let recognized = SubtitleRecognizedText(
      lines: [.init(text: "门上的字", confidence: 1, boundingBox: .zero)],
      language: "zh",
      level: .accurate)
    let image = SubtitleImage(
      cgImage: Self.onePixel, position: .zero, canvasSize: CGSize(width: 1920, height: 1080),
      isForced: true, recognizedText: recognized)
    let cue = SubtitleCue(id: 7, startTime: 1, endTime: 2, body: .image(image))

    let timed = TimedSubtitle(cue)
    guard case .image(let id, _, _, _, let recognizedText, let isForced) = timed.content else {
      return XCTFail("图片 cue 应转成图片内容")
    }
    XCTAssertEqual(id, 7)
    XCTAssertEqual(timed.start, 1)
    XCTAssertEqual(recognizedText, "门上的字")
    XCTAssertTrue(isForced)

    let presentation = SubtitlePresentation()
    presentation.update(cues: [timed])
    presentation.update(time: 1.5)
    XCTAssertEqual(presentation.snapshot?.images.first?.isForced, true, "强制标记要进快照")
  }

  /// 强制标记变了也要算快照变化，否则界面不会重新发布、以后的「仅强制」过滤会拿到旧样式。
  func testImageCueEqualityTracksForcedFlag() {
    XCTAssertNotEqual(imageCue(nil, isForced: false), imageCue(nil, isForced: true))
    XCTAssertEqual(imageCue("门上的字", isForced: true), imageCue("门上的字", isForced: true))
  }

  /// 同一条图片 cue 先没有识别文字、后补上：快照要重新发布，读屏和系统上报才拿得到。
  func testSnapshotRepublishesWhenRecognizedTextArrives() {
    let presentation = SubtitlePresentation()
    func cues(text: String?) -> [TimedSubtitle] {
      [TimedSubtitle(start: 0, end: 10, content: .image(
        id: 1, image: Self.onePixel, position: .zero, canvas: .zero, recognizedText: text, isForced: false))]
    }

    presentation.update(cues: cues(text: nil))
    presentation.update(time: 1)
    let before = presentation.snapshot
    XCTAssertEqual(before?.images.first?.recognizedText, nil)
    XCTAssertEqual(before?.text, "")

    presentation.update(cues: cues(text: "门上的字"))
    let after = presentation.snapshot

    XCTAssertEqual(after?.images.first?.recognizedText, "门上的字")
    XCTAssertEqual(after?.text, "门上的字")
    XCTAssertNotEqual(before, after, "识别文字晚到要算一次快照变化")
    presentation.reset()
  }

  /// 只验证载入选项时用的空载荷：地址以外都不带。
  private func emptyLoadPayload() -> PlaybackPayload {
    PlaybackPayload(media: .url(URL(string: "http://lan.playback-tests.local/Videos/m1/stream.mkv")!))
  }

  func testLoadOptionsEnableBitmapRecognitionOnlyWhenRequested() {
    let payload = emptyLoadPayload()
    let preferences = TrackSelectionPolicy().loadPreferences()
    XCTAssertFalse(
      AetherPlayer.makeLoadOptions(payload: payload, preferences: preferences, matchContentEnabled: false)
        .recognizesBitmapSubtitleText)
    XCTAssertTrue(
      AetherPlayer.makeLoadOptions(
        payload: payload, preferences: preferences, matchContentEnabled: false, recognizesBitmapSubtitleText: true
      ).recognizesBitmapSubtitleText)
  }
}
