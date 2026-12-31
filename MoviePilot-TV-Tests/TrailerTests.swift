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
