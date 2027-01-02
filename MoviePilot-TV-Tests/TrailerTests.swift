import AVFoundation
import enum AetherEngine.PlaybackState
import Foundation
import Network
import SwiftUI
import UIKit
import XCTest

@testable import MoviePilot_TV

@MainActor
final class TrailerTests: XCTestCase {
  private let video = TrailerVideoID("aBC1234_-XY")!
  private let mp4 = URL(string: "https://trailer.example/film.mp4")!

  func testYouTubeAcceptsOnlyKnownLinksAndSingleVideo() {
    for link in ["https://www.youtube.com/watch?list=ignore&v=aBC1234_-XY", "https://youtu.be/aBC1234_-XY?t=3",
                 "https://www.youtube-nocookie.com/embed/aBC1234_-XY"] {
      XCTAssertEqual(TrailerVideoID(link: link)?.appURL.absoluteString, "youtube://watch/aBC1234_-XY")
    }
    for link in ["https://youtube.com.fake.test/watch?v=aBC1234_-XY", "ftp://youtu.be/aBC1234_-XY",
                 "https://youtube.com/watch?v=aBC1234_-XY&v=aBC1234_-XZ", "https://youtu.be/name/name",
                 "https://youtube.com@evil.test/watch?v=aBC1234_-XY", "https://youtu.be/aBC1234_-X%2F"] {
      XCTAssertNil(TrailerVideoID(link: link))
    }
  }

  func testSeasonAndMovieUseDifferentIdentities() {
    let media = MediaInfo(tmdb_id: 123, type: "电视剧")
    let other = PlaybackTarget.libraryItem(
      itemID: "99", expected: LibraryItemExpectation(media: MediaInfo(tmdb_id: 124, type: "电视剧")))
    let tv = TrailerRequest(media: media, season: 0, target: other)
    XCTAssertNil(tv?.target)
    XCTAssertEqual(tv?.title?.paths, [["tv","123","season","0","videos"], ["tv","123","videos"]])
    let movie = TrailerRequest(media: MediaInfo(tmdb_id: 123, type: "电影"), season: 2, target: nil)
    XCTAssertEqual(movie?.title?.paths, [["movie","123","videos"]])
    XCTAssertNil(TrailerRequest(media: MediaInfo(tmdb_id: 0, type: "电影"), season: 2, target: nil))
    XCTAssertNil(TrailerRequest(media: MediaInfo(tmdb_id: 123, type: "音乐"), season: nil, target: nil))
  }

  private func viewer() -> APIService {
    let api = APIService.isolatedTestingInstance()
    api.baseURLForTesting = "https://trailer-tests.local"
    api.tokenForTesting = "test"
    api.currentUserForTesting = Token(
      access_token: "test", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: nil, user_id: 23, user_name: "viewer", avatar: nil)
    api.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.9")
    return api
  }

  #if MPTV_YOUTUBE_IN_APP
  private func onlinePlan(_ api: APIService, reply: TrailerProtocol.Reply = .stream) throws -> TrailerPlan {
    let request = try XCTUnwrap(TrailerRequest(
      media: MediaInfo(tmdb_id: 42, title: "星际穿越", type: "电影"), season: nil, target: nil))
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [TrailerProtocol.self]
    config.httpAdditionalHeaders = ["Authorization": "private", "X-Emby-Token": "private"]
    TrailerProtocol.reset(reply)
    var plan = TrailerPlan(request: request, source: .youtube(video), snapshot: api.sessionSnapshot())
    plan.youtubeResolver = YouTubeTrailerResolver(configuration: config)
    return plan
  }

  func testForceYouTubeAppChangesExistingPlanAndLocalFallbackWithoutResolving() async throws {
    let defaults = UserDefaults.standard
    let key = PlaybackPreferences.forceYouTubeAppKey
    let saved = defaults.object(forKey: key)
    defer { defaults.set(saved, forKey: key) }
    defaults.removeObject(forKey: key)
    let api = viewer()
    let online = try onlinePlan(api)
    let route = PlaybackRoute(payload: .init(media: .url(mp4)))
    var local = TrailerPlan(
      request: online.request, source: .local(fallback: { [video] _ in video }) { ([route], nil) },
      snapshot: api.sessionSnapshot())
    local.youtubeResolver = online.youtubeResolver
    XCTAssertNil(online.externalOnlyURL)

    defaults.set(true, forKey: key)
    XCTAssertEqual(online.externalOnlyURL, video.appURL)
    XCTAssertNil(local.externalOnlyURL)
    let direct = await online.play(using: api) { _, _ in XCTFail("强制跳转时不应打开播放器"); return .finished }
    XCTAssertEqual(direct, .youtube(video.appURL))
    let success = await local.play(using: api) { route, _ in
      XCTAssertEqual(route.payload.url, mp4)
      return .finished
    }
    XCTAssertEqual(success, .finished)
    let fallback = await local.play(using: api) { route, _ in
      XCTAssertEqual(route.payload.url, mp4)
      return .failedToStart
    }
    XCTAssertEqual(fallback, .youtube(video.appURL))
    XCTAssertTrue(TrailerProtocol.requests.isEmpty)

    defaults.set(false, forKey: key)
    XCTAssertNil(online.externalOnlyURL)
    let native = await online.play(using: api) { route, _ in
      XCTAssertEqual(route.payload.url?.absoluteString, TrailerProtocol.manifest)
      return .finished
    }
    XCTAssertEqual(native, .finished)
  }

  func testYouTubePlaysOriginalManifestWithoutMoviePilotCredentials() async throws {
    let api = viewer()
    let plan = try onlinePlan(api)
    XCTAssertNil(plan.externalOnlyURL)
    XCTAssertTrue(TrailerProtocol.requests.isEmpty)
    var played: [URL] = []
    let result = await plan.play(using: api) { route, origin in
      XCTAssertNil(origin.destination)
      XCTAssertTrue(route.payload.headers.isEmpty)
      if let url = route.payload.url { played.append(url) }
      let hidden = PlaybackEngineLog.secrets(in: route.payload, routeKind: route.kind, redactPath: true)
      XCTAssertTrue(hidden.contains(TrailerProtocol.manifest))
      return .finished
    }
    XCTAssertEqual(result, .finished)
    XCTAssertEqual(played.map(\.absoluteString), [TrailerProtocol.manifest])
    let sent = TrailerProtocol.requests
    XCTAssertEqual(sent.map(\.url?.path), ["/youtubei/v1/visitor_id", "/youtubei/v1/player"])
    for request in sent {
      XCTAssertEqual(request.url?.host, "www.youtube.com")
      XCTAssertEqual(request.httpMethod, "POST")
      XCTAssertNil(request.value(forHTTPHeaderField: "Cookie"))
      XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
      XCTAssertNil(request.value(forHTTPHeaderField: "X-Emby-Token"))
    }
    let player = try XCTUnwrap(sent.last)
    XCTAssertEqual(player.value(forHTTPHeaderField: "X-Goog-Visitor-Id"), "guest-id")
    let data = try XCTUnwrap(player.httpBody)
    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    XCTAssertEqual(body["videoId"] as? String, video.value)
    XCTAssertEqual((body["context"] as? [String: [String: String]])?["client"]?["visitorData"], "guest-id")
    XCTAssertNil(api.sessionScope.playbackCoordinator.session)
  }

  private func playback(
    _ api: APIService, reply: TrailerProtocol.Reply, media: URL? = nil, player: AetherPlayer? = nil
  ) async throws -> MediaSession {
    let plan = try onlinePlan(api, reply: reply)
    var screen: MediaSession?
    let result = await plan.play(using: api) { route, origin in
      guard case .youtube(let stream) = origin else { return .failedToStart }
      let route = media.map { PlaybackRoute(payload: .init(media: .url($0))) } ?? route
      let session = api.sessionScope.playbackCoordinator.trailerSession(for: plan, route: route, origin: origin)
      if let player { session.usePlayerForTesting(player) }
      let current = MediaSession(session: session, onExit: { _ in }, onSwitchItem: { _, _ in XCTFail() })
      screen = current
      current.trailerCaptions?.start(stream, session: session)
      if media != nil { current.start() }
      return .finished
    }
    XCTAssertEqual(result, .finished)
    let state = try XCTUnwrap(screen)
    if reply != .waitForCaptions { await state.trailerCaptions?.loading?.value }
    return state
  }

  private func withPlayingCaptions(
    paused: Bool = false, check: (MediaSession, TrailerCaptions) async throws -> Void
  ) async throws {
    let api = viewer()
    let engine = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: engine.signals, canSeek: true, openStream: engine.openStream)
    let screen = try await playback(api, reply: .chinese, player: player)
    defer { screen.trailerCaptions?.stop(); screen.stop(); screen.librarySession?.stop() }
    let captions = try XCTUnwrap(screen.overlayCaptions)
    screen.start()
    try await engine.waitUntilEngineTakesOver(player)
    engine.finishReading(chapters: [], route: .remoteBypass)
    engine.hasFirstFrame = true
    if paused { engine.pause() }
    for _ in 0..<200 where !screen.canSeek || player.loadReturnedAt == nil {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(screen.canSeek)
    player.clockDidChange(35, status: player.status, hasFirstFrame: true, isSeeking: false, isBuffering: false)
    player.sourceTimeDidChange(35)
    XCTAssertEqual(screen.timelineSeconds, .seconds(35))
    XCTAssertEqual(captions.snapshot?.text, "你好！")
    try await check(screen, captions)
  }

  func testSlowSeekKeepsCaptionUntilPictureCatchesUp() async throws {
    try await withPlayingCaptions { screen, captions in
      let player = screen.enginePlayer
      let landed = await player.seek(to: 37) { target in
        player.seekDidChange(.init(id: 1, origin: .programmatic, outcome: .began, target: target))
        player.clockDidChange(target, status: .seeking, hasFirstFrame: true, isSeeking: true, isBuffering: true)
        XCTAssertEqual(screen.timelineSeconds, .seconds(37))
        XCTAssertEqual(captions.snapshot?.text, "你好！")
        player.seekDidChange(.init(id: 1, origin: .programmatic, outcome: .landed(renderedTime: target), target: target))
      }
      XCTAssertTrue(landed)
      XCTAssertEqual(captions.snapshot?.text, "你好！", "跳转已受理但仍在缓冲，画面还没变")
      player.sourceTimeDidChange(37)
      XCTAssertEqual(captions.snapshot?.text, "下一句")
    }
  }

  func testStalledSeekNeverShowsCaptionFromDeferredTarget() async throws {
    try await withPlayingCaptions { screen, captions in
      let player = screen.enginePlayer
      let landed = await player.seek(to: 37) { target in
        player.clockDidChange(target, status: .loading, hasFirstFrame: true, isSeeking: false, isBuffering: true)
        XCTAssertEqual(screen.timelineSeconds, .seconds(37))
        XCTAssertEqual(captions.snapshot?.text, "你好！")
        player.seekDidChange(.init(id: 1, origin: .deferred, outcome: .began, target: target))
        player.seekDidChange(.init(id: 1, origin: .deferred, outcome: .superseded, target: target))
        player.seekDidChange(.init(id: 2, origin: .programmatic, outcome: .began, target: target))
        player.seekDidChange(.init(id: 2, origin: .programmatic, outcome: .stalled, target: target))
      }
      XCTAssertFalse(landed)
      XCTAssertEqual(captions.snapshot?.text, "你好！")
      player.sourceTimeDidChange(36.8)
      XCTAssertEqual(captions.snapshot?.text, "下一句")
    }
  }

  func testPausedSeekShowsActualFrameWithoutResuming() async throws {
    try await withPlayingCaptions(paused: true) { screen, captions in
      let player = screen.enginePlayer
      let landed = await player.seek(to: 38.1) { target in
        player.seekDidChange(.init(id: 1, origin: .programmatic, outcome: .began, target: target))
        player.clockDidChange(target, status: .paused, hasFirstFrame: true, isSeeking: true, isBuffering: false)
        XCTAssertEqual(captions.snapshot?.text, "你好！")
        player.sourceTimeDidChange(37.75)
        XCTAssertEqual(captions.snapshot?.text, "下一句")
        player.seekDidChange(.init(id: 1, origin: .programmatic, outcome: .landed(renderedTime: 37.75), target: target))
      }
      XCTAssertTrue(landed)
      XCTAssertEqual(screen.timelineSeconds, .milliseconds(37_750))
      XCTAssertEqual(screen.playbackRequestStatus, .paused)
      XCTAssertEqual(captions.snapshot?.text, "下一句")
    }
  }

  func testChineseCaptionsFollowSourceTimeAndTrackToggleWithoutLeakingCredentials() async throws {
    let api = viewer()
    let state = try await playback(api, reply: .chinese)
    defer { state.trailerCaptions?.stop(); state.librarySession?.stop() }
    XCTAssertEqual(state.trailerCaptions?.label, "简体中文")
    let requests = TrailerProtocol.requests
    XCTAssertEqual(requests.count, 3)
    let request = try XCTUnwrap(requests.last)
    XCTAssertEqual(request.httpMethod, "GET")
    XCTAssertEqual(request.url?.path, "/api/timedtext")
    XCTAssertEqual(request.url?.query, "v=aBC1234_-XY&lang=zh-CN&signature=a%2Bb%26c%3D&fmt=json3")
    for name in ["Authorization", "Cookie", "X-Emby-Token", "X-Goog-Visitor-Id"] {
      XCTAssertNil(request.value(forHTTPHeaderField: name))
    }
    func tick(_ seconds: Double) {
      state.enginePlayer.sourceTimeDidChange(seconds)
    }
    tick(34.05)
    XCTAssertNil(state.trailerCaptions?.snapshot)
    tick(34.15)
    XCTAssertEqual(state.trailerCaptions?.snapshot?.text, "你好！")
    XCTAssertEqual(state.runtime, .seconds(123))
    let captions = try XCTUnwrap(state.trailerCaptions)
    captions.enabled = false
    XCTAssertNil(captions.snapshot)
    tick(36.7)
    captions.enabled = true
    XCTAssertEqual(captions.snapshot?.text, "下一句")
    tick(38)
    XCTAssertNil(captions.snapshot)
    tick(35)
    XCTAssertEqual(captions.snapshot?.text, "你好！")
  }

  func testSubtitleSettingsApplyToTrailerWithoutOverwritingAccount() async throws {
    let api = viewer()
    let store = TrackMemoryStore(accountData: api.accountData)
    let previous = try api.accountData.readData(for: .trackSettings)
    defer { XCTAssertTrue(api.accountData.setData(previous, for: .trackSettings)) }
    for (language, mode, code) in [
      (TrackSettings.Subtitle.english, TrackSettings.Mode.off, "en"),
      (.traditional, .on, "zh-TW"), (.simplified, .forcedOnly, "zh-CN"),
    ] {
      let settings = TrackSettings(subtitle: language, mode: mode)
      XCTAssertTrue(store.saveSettings(settings))
      let screen = try await playback(api, reply: .chinese)
      defer { screen.trailerCaptions?.stop(); screen.librarySession?.stop() }
      let captions = try XCTUnwrap(screen.overlayCaptions)
      screen.enginePlayer.sourceTimeDidChange(35)
      XCTAssertTrue(TrailerProtocol.requests.last?.url?.query?.contains("&lang=\(code)&") == true)
      XCTAssertEqual(captions.snapshot != nil, mode == .on)
      XCTAssertTrue(screen.showsSubtitleButton)
      captions.enabled.toggle()
      XCTAssertEqual(captions.snapshot != nil, mode != .on)
      XCTAssertEqual(store.settings, settings)
    }
  }

  func testTranslationFollowsRequestedLanguage() async throws {
    let api = viewer()
    let previous = try api.accountData.readData(for: .trackSettings)
    defer { XCTAssertTrue(api.accountData.setData(previous, for: .trackSettings)) }
    XCTAssertTrue(TrackMemoryStore(accountData: api.accountData).saveSettings(.init(subtitle: .japanese)))
    let screen = try await playback(api, reply: .translate)
    defer { screen.trailerCaptions?.stop(); screen.librarySession?.stop() }
    XCTAssertTrue(TrailerProtocol.requests.last?.url?.query?.contains("&tlang=ja") == true)
    XCTAssertEqual(screen.trailerCaptions?.label, "日语 · 自动翻译")
  }

  func testTranslationAndOriginalFallbackWhenRateLimited() async throws {
    let api = viewer()
    for reply in [TrailerProtocol.Reply.translate, .limited] {
      let state = try await playback(api, reply: reply)
      defer { state.trailerCaptions?.stop(); state.librarySession?.stop() }
      state.enginePlayer.sourceTimeDidChange(35)
      let translated = reply == .translate
      XCTAssertEqual(state.trailerCaptions?.snapshot?.text, translated ? "译文！" : "Hello！")
      XCTAssertEqual(state.trailerCaptions?.label?.contains("自动翻译"), translated)
      let requests = TrailerProtocol.requests.dropFirst(2)
      XCTAssertEqual(requests.count, translated ? 1 : 2)
      XCTAssertEqual(requests.first?.url?.query, "v=aBC1234_-XY&lang=en&signature=a%2Bb%26c%3D&fmt=json3&tlang=zh-Hans")
      if !translated { XCTAssertFalse(requests.last?.url?.query?.contains("tlang") == true) }
    }
  }

  func testRateLimitedTranslationRetriesItsSourceBeforeOtherLanguages() async throws {
    let api = viewer()
    for reply in [TrailerProtocol.Reply.mixedLanguages, .emptySource] {
      let screen = try await playback(api, reply: reply)
      defer { screen.trailerCaptions?.stop(); screen.librarySession?.stop() }
      screen.enginePlayer.sourceTimeDidChange(35)
      let source = "v=aBC1234_-XY&lang=ja&signature=a%2Bb%26c%3D&fmt=json3"
      var expected = [source + "&tlang=zh-Hans", source]
      if reply == .emptySource {
        expected.append("v=aBC1234_-XY&lang=en&signature=a%2Bb%26c%3D&fmt=json3")
      }
      XCTAssertEqual(TrailerProtocol.requests.dropFirst(2).compactMap(\.url?.query), expected)
      XCTAssertEqual(screen.trailerCaptions?.snapshot?.text, reply == .emptySource ? "Hello！" : "こんにちは！")
    }
  }

  func testAutomaticCaptionsReplaceOldLineWithoutRequestingUnadvertisedTranslation() async throws {
    let api = viewer()
    let screen = try await playback(api, reply: .automatic)
    defer { screen.trailerCaptions?.stop(); screen.librarySession?.stop() }
    XCTAssertEqual(TrailerProtocol.requests.count, 3)
    XCTAssertTrue(screen.trailerCaptions?.label?.contains("自动生成") == true)
    screen.enginePlayer.sourceTimeDidChange(35)
    XCTAssertEqual(screen.trailerCaptions?.snapshot?.text, "Hello！")
    screen.enginePlayer.sourceTimeDidChange(37)
    XCTAssertEqual(screen.trailerCaptions?.snapshot?.text, "下一句")
  }

  func testBadOrAbsentCaptionsDoNotBreakVideoOrFollowRedirects() async throws {
    let api = viewer()
    for reply in [TrailerProtocol.Reply.stream, .unsafe, .badCaptions, .captionRedirect] {
      let state = try await playback(api, reply: reply)
      defer { state.trailerCaptions?.stop(); state.librarySession?.stop() }
      XCTAssertFalse(state.showsSubtitleButton)
      XCTAssertTrue(TrailerProtocol.requests.allSatisfy { $0.url?.host == "www.youtube.com" })
      XCTAssertEqual(TrailerProtocol.requests.count, reply == .captionRedirect ? 3 : 2)
    }
  }

  /// 本地 HLS 主清单带一条默认中文 WebVTT 轨，媒体段是 12 秒黑场静音的 MPEG-TS。
  private func trailerServer() async throws -> PlaybackHTTPFixture {
    let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "trailer-hls", withExtension: "deflate"))
    let segment = try XCTUnwrap(NSData(contentsOf: file)).decompressed(using: .zlib) as Data
    let master = """
      #EXTM3U
      #EXT-X-VERSION:3
      #EXT-X-MEDIA:TYPE=SUBTITLES,GROUP-ID="subs",NAME="简体中文",LANGUAGE="zh-CN",AUTOSELECT=YES,DEFAULT=YES,URI="subs.m3u8"
      #EXT-X-STREAM-INF:BANDWIDTH=200000,CODECS="avc1.42c00b,mp4a.40.2",SUBTITLES="subs"
      video.m3u8

      """
    return try await PlaybackHTTPFixture.start(responseForRequest: { request in
      let path = request.split(separator: " ").dropFirst().first ?? ""
      let type: String
      let body: Data
      switch path {
      case "/master.m3u8":
        type = "application/vnd.apple.mpegurl"
        body = Data(master.utf8)
      case "/video.m3u8", "/subs.m3u8":
        let name = path == "/video.m3u8" ? "picture.ts" : "zh.vtt"
        type = "application/vnd.apple.mpegurl"
        body = Data("#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:12\n#EXTINF:12.0,\n\(name)\n#EXT-X-ENDLIST\n".utf8)
      case "/picture.ts":
        type = "video/mp2t"
        body = segment
      case "/zh.vtt":
        type = "text/vtt"
        body = Data("WEBVTT\n\n00:00:00.000 --> 00:00:11.900\n原生字幕\n\n".utf8)
      default: return Data("HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\n\r\n".utf8)
      }
      let header = "HTTP/1.1 200 OK\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
      return Data(header.utf8) + body
    })
  }

  func testYouTubeHLSUsesOneRendererAndFallsBackToNativeMenu() async throws {
    let api = viewer()
    let server = try await trailerServer()
    defer { server.cancel() }
    let port = try XCTUnwrap(server.port)
    let media = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)/master.m3u8"))
    for reply in [TrailerProtocol.Reply.chinese, .badCaptions] {
      let screen = try await playback(api, reply: reply, media: media)
      let captions = try XCTUnwrap(screen.trailerCaptions)
      defer { captions.stop(); screen.stop(); screen.librarySession?.stop() }
      let player = screen.enginePlayer
      for _ in 0..<400 {
        if screen.canControlPlayback, !player.subtitleTracks.isEmpty,
          reply == .chinese || screen.playbackItem?.subtitlesEnabled == true { break }
        try await Task.sleep(for: .milliseconds(20))
      }
      XCTAssertTrue(screen.canControlPlayback)
      XCTAssertTrue(player.subtitleTracks.contains(where: \.isNativelyRenderedSubtitle))
      let item = try XCTUnwrap(captions.item)
      let playback = try XCTUnwrap(screen.playbackItem)
      let group = try await item.asset.loadMediaSelectionGroup(for: .legible)
      let subtitles = try XCTUnwrap(group)
      func checkSelected(_ expected: Bool) async throws {
        for _ in 0..<100 {
          if (item.currentMediaSelection.selectedMediaOption(in: subtitles) != nil) == expected { return }
          try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("原生字幕选轨未按预期生效")
      }
      func suppressed() -> Bool {
        item.outputs.contains { $0 is AVPlayerItemLegibleOutput && $0.suppressesPlayerRendering }
      }
      XCTAssertTrue(screen.showsSubtitleButton)
      if reply == .chinese {
        // 由实际 HLS 播放推进片源时钟，验证字幕订阅和独立驱动两个时钟的跳转测试一致。
        for _ in 0..<200 where captions.snapshot == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(captions.snapshot?.text, "开场")
        item.select(try XCTUnwrap(subtitles.options.first), in: subtitles)
        try await checkSelected(true)
        XCTAssertTrue(suppressed(), "晚到的系统选轨不能与应用字幕重复绘制")
        XCTAssertNotNil(screen.subtitleAdjustment)
        captions.enabled = false
        XCTAssertTrue(suppressed())
        XCTAssertEqual(screen.readMediaInfo()?.subtitle, .off)
      } else {
        XCTAssertNil(screen.overlayCaptions)
        XCTAssertTrue(playback.subtitlesEnabled)
        try await checkSelected(true)
        XCTAssertFalse(suppressed())
        XCTAssertNil(screen.subtitleAdjustment)
        XCTAssertEqual(screen.readMediaInfo()?.subtitleTrackCount, 1)
        playback.setSubtitlesEnabled(false)
        try await checkSelected(false)
        XCTAssertTrue(suppressed())
        XCTAssertEqual(screen.readMediaInfo()?.subtitle, .off)
        playback.setSubtitlesEnabled(true)
        try await checkSelected(true)
        XCTAssertTrue(playback.subtitlesEnabled)
        XCTAssertFalse(suppressed())
      }
      captions.stop()
      XCTAssertFalse(suppressed())
    }
  }

  func testExitingWhileTranslationIsPendingCancelsOriginalFallback() async throws {
    let api = viewer()
    let state = try await playback(api, reply: .waitForCaptions)
    for _ in 0..<200 where TrailerProtocol.requests.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
    defer { state.librarySession?.stop() }
    let captions = try XCTUnwrap(state.trailerCaptions)
    captions.stop()
    await captions.loading?.value
    XCTAssertTrue(captions.loading?.isCancelled == true)
    XCTAssertEqual(TrailerProtocol.requests.count, 3)
    XCTAssertNil(state.trailerCaptions?.snapshot)
  }

  func testPresentedYouTubeTrailerShowsProgressPauseAndTimedCaptions() async throws {
    let api = viewer()
    let store = TrackMemoryStore(accountData: api.accountData)
    let previous = try api.accountData.readData(for: .trackSettings)
    let memory = try api.accountData.readData(for: .trackMemory)
    defer { XCTAssertTrue(api.accountData.setData(previous, for: .trackSettings)) }
    var settings = TrackSettings(audio: .french)
    settings.defaultTextStyle = .system("classic")
    XCTAssertTrue(store.saveSettings(settings))
    let plan = try onlinePlan(api, reply: .longChinese)
    let engine = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: engine.signals, canSeek: true, openStream: engine.openStream)
    let result = try await present(api: api, plan: plan, makePlayer: { player }) { window in
      try await engine.waitUntilEngineTakesOver(player)
      engine.finishReading(chapters: [])
      engine.hasFirstFrame = true
      for _ in 0..<200 where TrailerProtocol.requests.count < 3 { try await Task.sleep(for: .milliseconds(10)) }
      XCTAssertEqual(TrailerProtocol.requests.count, 3)
      @MainActor func findPlayer(_ controller: UIViewController) -> VideoPlayer.UIContainerViewController? {
        if let player = controller as? VideoPlayer.UIContainerViewController { return player }
        for child in controller.children {
          if let found = findPlayer(child) { return found }
        }
        return nil
      }
      // 字幕请求可能早于播放器挂载。等画面已揭开再模拟播放到 35 秒并暂停。
      let root = try XCTUnwrap(window.rootViewController)
      for _ in 0..<200 where findPlayer(root)?.viewState.mediaSession?.isPlayerCovered != false || player.loadReturnedAt == nil {
        try await Task.sleep(for: .milliseconds(10))
      }
      let controls = try XCTUnwrap(findPlayer(root)).viewState
      let screen = try XCTUnwrap(controls.mediaSession)
      XCTAssertFalse(screen.isPlayerCovered)
      XCTAssertNotNil(player.loadReturnedAt)
      player.clockDidChange(35, status: .playing, hasFirstFrame: true, isSeeking: false, isBuffering: false)
      player.sourceTimeDidChange(35)
      engine.pause()
      for _ in 0..<200 where screen.playbackRequestStatus != .paused || !controls.isPresentingControls {
        try await Task.sleep(for: .milliseconds(10))
      }
      let format = UIGraphicsImageRendererFormat()
      format.scale = 1
      format.preferredRange = .standard
      let renderer = UIGraphicsImageRenderer(bounds: window.bounds, format: format)
      @MainActor func snapshot(_ name: String) throws -> CGImage {
        let image = renderer.image { _ in window.drawHierarchy(in: window.bounds, afterScreenUpdates: true) }
        let attachment = XCTAttachment(image: image)
        attachment.name = name
        attachment.lifetime = .keepAlways
        self.add(attachment)
        return try XCTUnwrap(image.cgImage)
      }
      XCTAssertTrue(screen.enginePlayer === player)
      let session = try XCTUnwrap(screen.librarySession)
      XCTAssertTrue(session.isPlayingExtra)
      XCTAssertNil(session.trackKey)
      XCTAssertEqual(player.subtitleStyle, settings.subtitleStyle)
      XCTAssertEqual(player.loadedPreferences?.audioLanguages, [])
      XCTAssertTrue(session.playback.stream.capabilities.isEmpty)
      XCTAssertNil(screen.queue)
      XCTAssertTrue(screen.showsSubtitleButton)
      XCTAssertEqual(screen.trailerCaptions?.snapshot?.text, TrailerProtocol.longLine + "！")
      XCTAssertEqual(screen.item.displayTitle, "星际穿越 · 预告片")
      XCTAssertEqual(screen.playbackRequestStatus, .paused)
      XCTAssertEqual(screen.timelineSeconds, .seconds(35))
      XCTAssertEqual(screen.timelineRuntime, .seconds(123))
      XCTAssertTrue(controls.isPresentingControls)
      try await Task.sleep(for: .milliseconds(400))  // 等控制条动画结束再取图。
      let paused = try snapshot("TrailerPaused")
      let data = try XCTUnwrap(paused.dataProvider?.data)
      let bytes = try XCTUnwrap(CFDataGetBytePtr(data))
      guard paused.bitsPerPixel == 32 else { return XCTFail("需要 32 位图像采样") }
      // 引擎替身提供黑底。控制条展开时，长句应在标题和进度条上方可见。
      let showsCaptions = (paused.height / 2 ..< paused.height * 7 / 10).contains { y in
        (0 ..< paused.width).contains { x in bytes[y * paused.bytesPerRow + x * 4 + 1] > 160 }
      }
      XCTAssertTrue(showsCaptions)
      controls.hideControls(autoHideAt: nil)
      try await Task.sleep(for: .milliseconds(350))
      _ = try snapshot("TrailerCaptions")
      let captions = try XCTUnwrap(screen.trailerCaptions)
      let item = try XCTUnwrap(screen.playbackItem)
      let adjustment = try XCTUnwrap(screen.subtitleAdjustment)
      XCTAssertNil(adjustment.advanceWarning)
      XCTAssertTrue(player.subtitleTracks.isEmpty)
      adjustment.adjust(item, by: .seconds(2))
      XCTAssertNil(captions.snapshot)
      adjustment.adjust(item, by: .seconds(-4))
      XCTAssertEqual(captions.snapshot?.text, "下一句")
      XCTAssertEqual(player.subtitleAdvanceSecondsForTesting, 0)
      adjustment.reset(item)
      XCTAssertEqual(captions.snapshot?.text, TrailerProtocol.longLine + "！")
      for enabled in [true, false, true] {
        captions.enabled = enabled
        let info = try XCTUnwrap(screen.readMediaInfo())
        let label = enabled ? "简体中文" : "未开启"
        XCTAssertEqual(info.subtitleTrackCount, 1)
        XCTAssertEqual(MediaDetailsBriefContent.sections(info).first { $0.title == "字幕" }?.lines, [label])
        XCTAssertEqual(MediaDetailsFullContent.audioRows(info).first { $0.title == "字幕" }?.value, label)
      }
      controls.showControls()
      engine.publishTransport(.playing)
      engine.duration = 140
      player.clockDidChange(81, status: .playing, hasFirstFrame: true, isSeeking: false, isBuffering: false)
      player.sourceTimeDidChange(81)
      try await Task.sleep(for: .milliseconds(300))
      XCTAssertNil(screen.trailerCaptions?.snapshot)
      XCTAssertEqual(screen.playbackRequestStatus, .playing)
      XCTAssertEqual(screen.timelineSeconds, .seconds(81))
      XCTAssertEqual(screen.timelineRuntime, .seconds(140))
      _ = try snapshot("TrailerPlaying")
      session.saveProgress()
      XCTAssertFalse(api.sessionScope.playbackCoordinator.reporterForTesting.hasPendingProgress)
      engine.publishTransport(.ended)
    }
    XCTAssertEqual(result, .finished)
    XCTAssertEqual(store.settings, settings)
    XCTAssertEqual(try api.accountData.readData(for: .trackMemory), memory)
    XCTAssertNil(api.sessionScope.playbackCoordinator.session)
  }

  func testYouTubeUnavailableOrMismatchedResponseFallsBackWithoutPlaying() async throws {
    let api = viewer()
    for reply in [TrailerProtocol.Reply.login, .wrongID, .wrongHost, .malformed, .redirect] {
      let plan = try onlinePlan(api, reply: reply)
      let result = await plan.play(using: api) { _, _ in XCTFail("不应播放无效清单"); return .finished }
      XCTAssertEqual(result, .youtube(video.appURL, inAppFailed: true))
      XCTAssertEqual(TrailerProtocol.requests.count, 2)
      XCTAssertFalse(TrailerProtocol.requests.contains { $0.url?.host != "www.youtube.com" })
    }
  }

  func testOnlyYouTubeStartupFailureCanOpenExternalApp() async throws {
    let api = viewer()
    for (outcome, expected): (TrailerPlan.FileResult, TrailerPlan.Result) in [
      (.failedToStart, .youtube(video.appURL, inAppFailed: true)), (.interrupted, .interrupted), (.cancelled, .cancelled)
    ] {
      let plan = try onlinePlan(api)
      let result = await plan.play(using: api) { _, _ in outcome }
      XCTAssertEqual(result, expected)
    }
  }

  func testLocalRoutesPrecedeYouTubeAndStopOnCancellation() async throws {
    let api = viewer()
    let online = try onlinePlan(api)
    let route = PlaybackRoute(payload: PlaybackPayload(media: .url(mp4)))
    var local = TrailerPlan(
      request: online.request, source: .local(fallback: { [video] _ in video }) { ([route, route], nil) },
      snapshot: api.sessionSnapshot())
    local.youtubeResolver = online.youtubeResolver
    let localSuccess = await local.play(using: api) { _, _ in .finished }
    XCTAssertEqual(localSuccess, .finished)
    XCTAssertTrue(TrailerProtocol.requests.isEmpty)
    var urls: [URL] = []
    let result = await local.play(using: api) { route, _ in
      if let url = route.payload.url { urls.append(url) }
      if route.payload.url == mp4 {
        XCTAssertTrue(TrailerProtocol.requests.isEmpty)
        return .failedToStart
      }
      return .finished
    }
    XCTAssertEqual(result, .finished)
    XCTAssertEqual(urls.map(\.absoluteString), [mp4.absoluteString, mp4.absoluteString, TrailerProtocol.manifest])
    let pending = try onlinePlan(api, reply: .hold)
    let task = Task { await pending.play(using: api) { _, _ in XCTFail(); return .finished } }
    for _ in 0..<200 where TrailerProtocol.requests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    task.cancel()
    let cancelled = await task.value
    XCTAssertEqual(cancelled, .cancelled)
    XCTAssertEqual(TrailerProtocol.requests.map(\.url?.lastPathComponent), ["visitor_id"])
  }
  #else
  func testExternalOnlyBuildOffersYouTubeLinkWithoutPresentingPlayer() async throws {
    let api = viewer()
    let request = try XCTUnwrap(TrailerRequest(
      media: MediaInfo(tmdb_id: 42, type: "电影"), season: nil, target: nil))
    let plan = TrailerPlan(request: request, source: .youtube(video), snapshot: api.sessionSnapshot())
    XCTAssertEqual(plan.externalOnlyURL, video.appURL)
    let result = await plan.play(using: api) { _, _ in XCTFail("不应启动内置播放器"); return .finished }
    XCTAssertEqual(result, .youtube(video.appURL))
  }
  #endif

  func testPlayPauseDuringSeekUsesPlaybackIntentUntilTransportSettles() async throws {
    let engine = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: engine.signals, canSeek: true, openStream: engine.openStream)
    defer { player.stop() }
    player.load(.init(media: .url(mp4)), startTime: nil, selection: TrackSelectionPolicy())
    try await engine.waitUntilEngineTakesOver(player)
    engine.finishReading(chapters: [])
    engine.hasFirstFrame = true
    engine.publishTransport(.seeking)
    XCTAssertFalse(player.isPlaying)
    XCTAssertTrue(player.wantsPlayback)
    player.togglePlayPause()
    XCTAssertFalse(player.wantsPlayback)
    engine.publishTransport(.loading)
    XCTAssertFalse(player.wantsPlayback)
    engine.publishTransport(.paused)
    engine.publishTransport(.seeking)
    XCTAssertFalse(player.wantsPlayback)
    player.togglePlayPause()
    XCTAssertTrue(player.wantsPlayback)
    engine.publishTransport(.loading)
    XCTAssertTrue(player.wantsPlayback)
    engine.publishTransport(.paused)
    XCTAssertFalse(player.wantsPlayback)
    engine.publishTransport(.playing)
    XCTAssertTrue(player.wantsPlayback)
  }

  func testLocalTrailerKeepsAutomaticReadAheadInSharedPlayer() async throws {
    let saved = UserDefaults.standard.object(forKey: "playbackTuning")
    defer { UserDefaults.standard.set(saved, forKey: "playbackTuning") }
    PlaybackTuning(readAhead: .maximum).save()
    let api = viewer()
    let request = try XCTUnwrap(TrailerRequest(
      media: MediaInfo(tmdb_id: 42, type: "电影"), season: nil, target: nil))
    let route = PlaybackRoute(payload: .init(media: .url(mp4)))
    let plan = TrailerPlan(request: request, source: .local(fallback: { _ in nil }) {
      ([route], nil)
    }, snapshot: api.sessionSnapshot())
    let session = api.sessionScope.playbackCoordinator.trailerSession(for: plan, route: route, origin: .local(nil))
    defer { session.stop() }
    let signals = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: signals.signals, openStream: signals.openStream)
    session.usePlayerForTesting(player)
    session.start()
    try await signals.waitUntilEngineTakesOver(player)
    XCTAssertEqual(signals.requestedForwardBufferSegments, [nil], "同为 HTTP 文件，预告片不使用正片的最大预读窗口")
  }

  func testPresentedTrailerPlaysFixtureToEndAndDoesNotOpenYouTube() async throws {
    let api = viewer()
    let file = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "track-selection", withExtension: "mkv"))
    let request = try XCTUnwrap(TrailerRequest(
      media: MediaInfo(tmdb_id: 42, type: "电影"), season: nil, target: nil))
    let plan = TrailerPlan(
      request: request, source: .local(fallback: { [video] _ in video }) {
        ([.init(payload: .init(media: .url(file)))], nil)
      }, snapshot: api.sessionSnapshot())
    let result = try await present(api: api, plan: plan)
    XCTAssertEqual(result, .finished)
    XCTAssertNil(api.sessionScope.playbackCoordinator.session)
  }

  func testStartupFailureTriesRelayThenYouTube() async throws {
    try await checkPlaybackFailure(afterFirstFrame: false)
  }

  func testInterruptionAfterFirstFrameDoesNotRestartOrOpenYouTube() async throws {
    try await checkPlaybackFailure(afterFirstFrame: true)
  }

  private func checkPlaybackFailure(afterFirstFrame: Bool) async throws {
    let api = viewer()
    let request = try XCTUnwrap(TrailerRequest(
      media: MediaInfo(tmdb_id: 42, type: "电影"), season: nil, target: nil))
    let route = PlaybackRoute(payload: PlaybackPayload(media: .url(mp4)))
    var fallbacks = 0
    let plan = TrailerPlan(
      request: request, source: .local(fallback: { [video] _ in fallbacks += 1; return video }) {
        ([route, route], nil)
      }, snapshot: api.sessionSnapshot())
    var loads = 0
    var signals: [Task<Void, Error>] = []
    let result = try await present(api: api, plan: plan, makePlayer: {
      loads += 1
      let engine = EngineSignalsStandIn()
      let player = AetherPlayer(signalsForTesting: engine.signals, canSeek: true, openStream: engine.openStream)
      signals.append(Task { @MainActor in
        try await engine.waitUntilEngineTakesOver(player)
        engine.finishReading(chapters: [])
        if afterFirstFrame { engine.hasFirstFrame = true }
        for _ in 0..<200 where player.loadReturnedAt == nil || (afterFirstFrame && player.firstFrameAt == nil) {
          try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNotNil(player.loadReturnedAt)
        XCTAssertEqual(player.firstFrameAt != nil, afterFirstFrame)
        engine.publishTransport(.error("模拟播放中断"))
      })
      return player
    })
    for signal in signals { try await signal.value }
    XCTAssertEqual(result, afterFirstFrame ? .interrupted : .youtube(video.appURL))
    XCTAssertEqual(loads, afterFirstFrame ? 1 : 2)
    XCTAssertEqual(fallbacks, afterFirstFrame ? 0 : 1)
    XCTAssertNil(api.sessionScope.playbackCoordinator.session)
  }

  private func present(
    api: APIService, plan: TrailerPlan, makePlayer: @escaping @MainActor () -> AetherPlayer = { AetherPlayer() },
    inspect: (@MainActor (UIWindow) async throws -> Void)? = nil
  ) async throws -> TrailerPlan.Result? {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    var result: TrailerPlan.Result?
    let screen = TrailerPlayerView(api: api, plan: plan, makePlayer: makePlayer) { result = $0 }
    window.rootViewController = UIHostingController(rootView: screen)
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await inspect?(window)
    for _ in 0..<400 where result == nil { try await Task.sleep(for: .milliseconds(50)) }
    return result
  }

  func testNoSourceHidesButtonForViewer() async throws {
    let api = viewer()
    let request = try XCTUnwrap(TrailerRequest(
      media: MediaInfo(tmdb_id: 42, type: "电影"), season: nil, target: nil))
    let plan = await request.discover(using: api)
    XCTAssertNil(plan)
  }

  func testLocalFailureAndMissingVideo() async throws {
    let api = viewer()
    let request = try XCTUnwrap(TrailerRequest(
      media: MediaInfo(tmdb_id: 42, type: "电影"), season: nil, target: nil))
    for fallback in [video, nil] {
      let plan = TrailerPlan(
        request: request, source: .local(fallback: { _ in fallback }) { nil }, snapshot: api.sessionSnapshot())
      let result = await plan.play(using: api) { _, _ in XCTFail(); return .failedToStart }
      XCTAssertEqual(result, fallback == nil ? .unavailable : .youtube(video.appURL))
    }
  }

  func testCancellationStopsBackupPlaybackAndYouTube() async throws {
    let api = viewer()
    let request = try XCTUnwrap(TrailerRequest(
      media: MediaInfo(tmdb_id: 42, type: "电影"), season: nil, target: nil))
    let route = PlaybackRoute(payload: PlaybackPayload(media: .url(mp4)))
    let plan = TrailerPlan(
      request: request, source: .local(fallback: { [video] _ in video }) { ([route, route], nil) }, snapshot: api.sessionSnapshot())
    let task = Task {
      await plan.play(using: api) { _, _ in
        XCTAssertFalse(Task.isCancelled)
        withUnsafeCurrentTask { $0?.cancel() }
        return .failedToStart
      }
    }
    let result = await task.value
    XCTAssertEqual(result, .cancelled)
    api.invalidate()
    let retired = await plan.play(using: api) { _, _ in XCTFail(); return .finished }
    XCTAssertEqual(retired, .cancelled)
  }
}

#if MPTV_YOUTUBE_IN_APP
private final class TrailerProtocol: URLProtocol {
  enum Reply {
    case stream, login, wrongID, wrongHost, malformed, redirect, hold
    case chinese, longChinese, automatic, translate, limited, unsafe, badCaptions, captionRedirect, waitForCaptions
    case mixedLanguages, emptySource

    var captions: String {
      func track(_ code: String, host: String = "www.youtube.com", id: String = "aBC1234_-XY",
        translatable: Bool = true) -> String {
        """
        {"languageCode":"\(code)","isTranslatable":\(translatable),
         "baseUrl":"https://\(host)/api/timedtext?v=\(id)&lang=\(code)&signature=a%2Bb%26c%3D"}
        """
      }
      let tracks: [String]
      switch self {
      case .chinese, .longChinese: tracks = [track("en"), track("zh-TW"), "null", track("zh-CN")]
      case .translate, .limited, .waitForCaptions: tracks = [track("en")]
      case .mixedLanguages, .emptySource: tracks = [track("en", translatable: false), track("ja")]
      case .automatic:
        tracks = [#"{"languageCode":"en","kind":"asr","baseUrl":"https://www.youtube.com/api/timedtext?v=aBC1234_-XY&lang=en&kind=asr"}"#]
      case .captionRedirect: tracks = [track("zh-CN")]
      case .unsafe: tracks = [track("zh-CN", host: "www.youtube.com.invalid"), track("en", id: "abcdefghijk")]
      case .badCaptions: return #"{"playerCaptionsTracklistRenderer":"bad"}"#
      default: return "null"
      }
      return """
        {"playerCaptionsTracklistRenderer":{"captionTracks":[\(tracks.joined(separator: ","))],
        "translationLanguages":[{"languageCode":"zh-Hans"},{"languageCode":"ja"}]}}
        """
    }
  }
  static let longLine = "如果沿着这条路一直向前走，我们就能在天亮以前赶到山的另一边，和大家一起出发"
  static let manifest = "https://manifest.googlevideo.com/api/manifest/hls_variant/sig/abc%2Bdef%3D/file/index.m3u8"
  private static let lock = NSLock()
  nonisolated(unsafe) private static var recorded: [URLRequest] = []
  nonisolated(unsafe) private static var reply: Reply = .stream
  static var requests: [URLRequest] { lock.withLock { recorded } }

  static func reset(_ next: Reply) {
    lock.withLock {
      recorded = []
      reply = next
    }
  }

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    var sent = request
    sent.httpBody = request.readBodyForTesting()
    let reply = Self.lock.withLock {
      Self.recorded.append(sent)
      return Self.reply
    }
    guard let url = request.url, reply != .hold else { return }
    let body: String
    var code = 200
    if url.lastPathComponent == "visitor_id" {
      body = #"{"responseContext":{"visitorData":"guest-id"}}"#
    } else if reply == .redirect || (reply == .captionRedirect && url.path == "/api/timedtext"), url.host == "www.youtube.com" {
      let target = URL(string: "https://other.invalid/youtubei/v1/player")!
      let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil,
        headerFields: ["Location": target.absoluteString])!
      client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
      return
    } else if url.path == "/api/timedtext" {
      if reply == .waitForCaptions { return }
      let translated = url.query?.contains("&tlang=") == true
      if translated && [Reply.limited, .mixedLanguages, .emptySource].contains(reply) { code = 429 }
      let duration = reply == .automatic ? 5600 : 2600
      let japanese = url.query?.contains("&lang=ja&") == true
      let text = switch reply {
      case .longChinese: Self.longLine
      case .chinese: "你好"
      case .mixedLanguages, .emptySource: japanese ? "こんにちは" : "Hello"
      default: translated ? "译文" : "Hello"
      }
      let empty = (reply == .emptySource && japanese) || (reply == .mixedLanguages && !japanese)
      body = empty ? #"{"events":[]}"# : """
        {"events":[null,{"tStartMs":0},{"tStartMs":150,"dDurationMs":11500,"segs":[{"utf8":"开场"}]},
          {"tStartMs":34100,"dDurationMs":\(duration),"segs":[{"utf8":"\(text)"},{"utf8":"！"}]},
          {"tStartMs":36700,"dDurationMs":1300,"segs":[{"utf8":"下一句"}]}]}
        """
    } else if reply == .malformed {
      body = "{}"
    } else {
      let address = reply == .wrongHost
        ? Self.manifest.replacingOccurrences(of: "googlevideo.com", with: "googlevideo.com.invalid") : Self.manifest
      let id = reply == .wrongID ? "abcdefghijk" : "aBC1234_-XY"
      let status = reply == .login ? "LOGIN_REQUIRED" : "OK"
      body = """
        {"playabilityStatus":{"status":"\(status)"},"videoDetails":{"videoId":"\(id)","lengthSeconds":"123"},
        "captions":\(reply.captions),
        "streamingData":{"hlsManifestUrl":"\(address)"}}
        """
    }
    let response = HTTPURLResponse(url: url, statusCode: code, httpVersion: nil,
      headerFields: ["Content-Type": "application/json", "Set-Cookie": "test=private; Path=/"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}
#endif
