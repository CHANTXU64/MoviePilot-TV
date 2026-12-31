import enum AetherEngine.PlaybackState
import Foundation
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
      media: MediaInfo(tmdb_id: 42, type: "电影"), season: nil, target: nil))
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
    let result = await plan.play(using: api) { route, destination in
      XCTAssertNil(destination)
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
    api: APIService, plan: TrailerPlan, makePlayer: @escaping @MainActor () -> AetherPlayer = { AetherPlayer() }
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
  enum Reply { case stream, login, wrongID, wrongHost, malformed, redirect, hold }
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
    if url.lastPathComponent == "visitor_id" {
      body = #"{"responseContext":{"visitorData":"guest-id"}}"#
    } else if reply == .redirect, url.host == "www.youtube.com" {
      let target = URL(string: "https://other.invalid/youtubei/v1/player")!
      let response = HTTPURLResponse(url: url, statusCode: 307, httpVersion: nil,
        headerFields: ["Location": target.absoluteString])!
      client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
      return
    } else if reply == .malformed {
      body = "{}"
    } else {
      let address = reply == .wrongHost
        ? Self.manifest.replacingOccurrences(of: "googlevideo.com", with: "googlevideo.com.invalid") : Self.manifest
      let id = reply == .wrongID ? "abcdefghijk" : "aBC1234_-XY"
      let status = reply == .login ? "LOGIN_REQUIRED" : "OK"
      body = """
        {"playabilityStatus":{"status":"\(status)"},"videoDetails":{"videoId":"\(id)"},
        "streamingData":{"hlsManifestUrl":"\(address)"}}
        """
    }
    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
      headerFields: ["Content-Type": "application/json", "Set-Cookie": "test=private; Path=/"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}
#endif
