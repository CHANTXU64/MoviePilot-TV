import CoreGraphics
import Foundation
import XCTest

@testable import MoviePilot_TV

/// 播放器「画面比例」：画面几何、字幕留在看得见的画面里、按作品记忆。
@MainActor
final class VideoScaleTests: XCTestCase {
  private static let screen = CGRect(x: 0, y: 0, width: 1920, height: 1080)

  private func layout(_ video: CGSize, _ scale: VideoScale) -> VideoPlayer.VideoLayout {
    VideoPlayer.VideoLayout(videoSize: video, viewportSize: Self.screen.size, scale: scale)
  }

  private func assertEqual(
    _ actual: CGRect, _ expected: CGRect, _ message: String, file: StaticString = #filePath, line: UInt = #line
  ) {
    XCTAssertEqual(actual.minX, expected.minX, accuracy: 0.5, message, file: file, line: line)
    XCTAssertEqual(actual.minY, expected.minY, accuracy: 0.5, message, file: file, line: line)
    XCTAssertEqual(actual.width, expected.width, accuracy: 0.5, message, file: file, line: line)
    XCTAssertEqual(actual.height, expected.height, accuracy: 0.5, message, file: file, line: line)
  }

  func testPictureFrameForEachScale() {
    let old = CGSize(width: 640, height: 480)
    let scope = CGSize(width: 1920, height: 800)
    let wide = CGSize(width: 3840, height: 2160)
    let cases: [(CGSize, VideoScale, CGRect)] = [
      (old, .original, CGRect(x: 240, y: 0, width: 1440, height: 1080)),
      (old, .crop, CGRect(x: 0, y: -180, width: 1920, height: 1440)),
      (old, .stretch, Self.screen),
      (old, .fourByThree, CGRect(x: 240, y: 0, width: 1440, height: 1080)),
      (scope, .original, CGRect(x: 0, y: 140, width: 1920, height: 800)),
      (scope, .crop, CGRect(x: -336, y: 0, width: 2592, height: 1080)),
      (scope, .stretch, Self.screen),
      (scope, .fourByThree, CGRect(x: 240, y: 0, width: 1440, height: 1080)),
      (wide, .original, Self.screen),
      (wide, .crop, Self.screen),
      (wide, .stretch, Self.screen),
      (wide, .fourByThree, CGRect(x: 240, y: 0, width: 1440, height: 1080)),
    ]
    for (video, scale, expected) in cases {
      let layout = layout(video, scale)
      let name = "\(video) \(scale)"
      assertEqual(layout.videoFrame(in: Self.screen), expected, name)
      assertEqual(layout.visibleFrame(in: Self.screen), expected.intersection(Self.screen), name)
      XCTAssertEqual(layout.renderSize.width * layout.renderScale.width, expected.width, accuracy: 0.5, name)
      XCTAssertEqual(layout.renderSize.height * layout.renderScale.height, expected.height, accuracy: 0.5, name)
    }
    for scale in VideoScale.allCases {
      assertEqual(layout(.zero, scale).videoFrame(in: Self.screen), Self.screen, "还没读到尺寸时铺满")
    }
  }

  /// 裁切时普通对白留在屏幕里，带定位的特效仍对准画面上的位置。
  func testEmbeddedStyleSubtitlesStayVisibleWhenCropped() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    let video = CGSize(width: 640, height: 480)
    let header = """
      [Script Info]
      ScriptType: v4.00+
      PlayResX: 640
      PlayResY: 480

      [V4+ Styles]
      Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
      Style: Default,PingFang SC,28,&H00FFFFFF,&H00FFFFFF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,1,0,2,10,10,20,1
      """
    func draw(_ text: String, _ scale: VideoScale) throws -> CGRect {
      let layout = layout(video, scale)
      let visible = layout.visibleFrame(in: Self.screen)
      renderer.setGeometry(
        frameSize: visible.size, storageSize: video, pixelAspect: 1,
        croppedInsets: layout.croppedInsets(in: Self.screen), scale: 1)
      renderer.activate(header: header, events: [.init(text: "0,0,Default,,0,0,0,,\(text)", start: 0, end: 5)])
      var drawn: ASSRenderedFrame?
      if case .image(let frame) = renderer.render(at: 1, force: true) { drawn = frame }
      let frame = try XCTUnwrap(drawn, "字幕没有画在屏幕里")
      return frame.frame.offsetBy(dx: visible.minX, dy: visible.minY)
    }

    let original = try draw("中文对白", .original)
    let cropped = try draw("中文对白", .crop)
    XCTAssertGreaterThan(original.minY, 900)
    XCTAssertEqual(cropped, original, "对白留在屏幕底部，大小不变")

    // 画面 (320, 120) 处的标识：裁切后画面放大到 1920×1440、上移 180。
    let sign = try draw(#"{\an5\pos(320,120)}标识"#, .crop)
    XCTAssertEqual(sign.midX, 960, accuracy: 6)
    XCTAssertEqual(sign.midY, 180, accuracy: 12, "特效跟着画面走")

    // 切回原始比例要清掉边距。
    XCTAssertEqual(try draw("中文对白", .original), original)
  }

  func testScaleIsRememberedForTheWholeSeriesAlongsideTracks() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = TrackMemoryStore(profile: "a", defaults: defaults)
    func episode(_ id: String, series: String, tmdb: Int? = nil) throws -> TrackMemoryStore.Identity {
      try XCTUnwrap(
        TrackMemoryStore.Identity(
          item: ServerMediaItem(id: id, kind: .episode, seriesID: series), server: "emby", workTMDBID: tmdb))
    }
    let first = try episode("e1", series: "s1")
    let audio = PlayerTrack(id: 1, language: "ja", codec: "aac")
    store.remember(.audio(audio), for: first.key, serverKey: first.serverKey, tracks: [audio])
    store.rememberVideoScale(.crop, for: first.key, serverKey: first.serverKey)

    let second = try episode("e2", series: "s1")
    XCTAssertEqual(store.memory(for: second.key).videoScale, .crop, "同一部剧的下一集沿用")
    XCTAssertEqual(store.memory(for: second.key).audio?.language, "ja", "不影响选轨记忆")
    XCTAssertNil(store.memory(for: try episode("e3", series: "s2").key).videoScale, "另一部剧不受影响")

    let resolved = try episode("e2", series: "s1", tmdb: 42)
    XCTAssertEqual(
      store.memory(for: resolved.key, serverKey: resolved.serverKey).videoScale, .crop, "补齐 TMDB 编号后不丢")
    store.rememberVideoScale(.original, for: resolved.key, serverKey: resolved.serverKey)
    XCTAssertEqual(store.memory(for: first.key).videoScale, .original, "改回原始比例也要记住")
  }

  /// 旧版本写下的记忆没有画面比例，不能因此整份读不出来。
  func testMemorySavedBeforeScaleExistedStillDecodes() throws {
    let memory = try JSONDecoder().decode(TrackMemory.self, from: Data(#"{"subtitle":{"off":{}}}"#.utf8))
    XCTAssertEqual(memory.subtitle, .off)
    XCTAssertNil(memory.videoScale)
  }
}
