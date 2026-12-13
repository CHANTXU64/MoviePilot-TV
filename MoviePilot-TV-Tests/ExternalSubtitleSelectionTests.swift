import class AetherEngine.AetherEngine
import Combine
import Foundation
import Network
import XCTest

@testable import MoviePilot_TV

@MainActor
final class ExternalSubtitleSelectionTests: XCTestCase {
  private let firstExternalID = AetherEngine.externalSubtitleTrackIDBase

  func testForcedSidecarCanSwitchToFullSubtitlesAndReportsItsServerIndex() async throws {
    let server = try await SubtitleHTTPFixture.start()
    defer { server.cancel() }
    let player = AetherPlayer()
    defer { player.stop() }
    let source = ServerMediaSource(id: "v", container: "mkv")
    var video = try payload(port: server.port, tracks: [("ok", "zh")])
    video.externalSubtitles = [
      ExternalSubtitle(url: try XCTUnwrap(video.externalSubtitles.first?.url), language: "zh",
        isForced: true, formatHint: "srt", serverStreamIndex: 7)
    ]
    player.load(video, startTime: nil, selection: TrackSelectionPolicy(source: source, settings: .init(mode: .forcedOnly)))
    let item = MediaPlayerItem(baseItem: BaseItemDto(id: "m"), source: source, player: player, startSeconds: 0)
    try await waitUntil { player.isPlaybackReady && player.selectedSubtitleTrackID == firstExternalID }
    XCTAssertEqual(item.subtitleMode, .forcedOnly)
    XCTAssertFalse(player.subtitles.forcedOnly, "独立强制轨应全量显示")
    XCTAssertEqual(player.reportedTracks.subtitle, 7)
    item.setSubtitlesEnabled(true)
    XCTAssertEqual(item.subtitleMode, .on)
    XCTAssertEqual(player.reportedTracks.subtitle, 7)
    item.setSubtitlesEnabled(false)
    XCTAssertEqual(item.subtitleMode, .off)
    XCTAssertEqual(player.reportedTracks.subtitle, -1)
  }

  func testAutomaticHTTPFailureFallsBackToEmbeddedDefault() async throws {
    let server = try await SubtitleHTTPFixture.start()
    defer { server.cancel() }
    let player = AetherPlayer()
    defer { player.stop() }

    player.load(
      try payload(port: server.port, tracks: [("gone", "zh-Hans")]), startTime: nil,
      selection: TrackSelectionPolicy())

    try await waitUntil { player.isPlaybackReady && player.selectedSubtitleTrackID == 1 }
    XCTAssertNil(player.loadingSubtitleTrackID)
    XCTAssertNil(player.subtitleSelectionFailure, "自动回退时不打断播放")
  }

  func testAutomaticHTTPFailureTriesNextPreferredTrack() async throws {
    let server = try await SubtitleHTTPFixture.start()
    defer { server.cancel() }
    let player = AetherPlayer()
    defer { player.stop() }

    player.load(
      try payload(port: server.port, tracks: [("gone", "zh-Hans"), ("ok", "chi")]), startTime: nil,
      selection: TrackSelectionPolicy())

    try await waitUntil { player.isPlaybackReady && player.selectedSubtitleTrackID == firstExternalID + 1 }
    player.subtitles.update(time: 4.5)
    XCTAssertEqual(player.subtitles.snapshot?.texts.map(\.text), ["External fixture"])
    XCTAssertNil(player.subtitleSelectionFailure)
  }

  func testManualHTTPFailureRestoresPreviousTrackAndAllowsRetry() async throws {
    let server = try await SubtitleHTTPFixture.start()
    defer { server.cancel() }
    let player = AetherPlayer()
    defer { player.stop() }
    var manual: [ManualTrackChoice] = []
    let observation = player.observe { event, _ in
      if case .tracksConfirmed(let choice?) = event { manual.append(choice) }
    }
    defer { observation.cancel() }
    let item = MediaPlayerItem(
      baseItem: BaseItemDto(id: "movie"), source: ServerMediaSource(id: "source", container: "mkv"),
      player: player, startSeconds: 0)

    player.load(
      try payload(port: server.port, tracks: [("gone", "zh-Hans"), ("ok", "zh")]),
      startTime: nil, selection: TrackSelectionPolicy(settings: .init(subtitle: .english)))
    try await waitUntil { player.isPlaybackReady && player.selectedSubtitleTrackID == 1 }

    item.setSubtitleTrack(index: firstExternalID, secondary: false)
    XCTAssertEqual(player.loadingSubtitleTrackID, firstExternalID)
    XCTAssertNil(item.selectedSubtitleStreamIndex, "加载中的轨道还未生效")
    XCTAssertFalse(item.subtitlesEnabled)
    try await waitUntil { player.subtitleSelectionFailure != nil && item.selectedSubtitleStreamIndex == 1 }
    XCTAssertTrue(item.subtitlesEnabled)
    let firstFailure = player.subtitleSelectionFailure
    XCTAssertTrue(manual.isEmpty, "手动外挂失败、恢复旧轨都不能记成新的手动选择")

    item.setSubtitleTrack(index: firstExternalID, secondary: false)
    try await waitUntil { player.subtitleSelectionFailure != firstFailure && player.selectedSubtitleTrackID == 1 }

    item.setSubtitleTrack(index: firstExternalID + 1, secondary: false)
    try await waitUntil { player.selectedSubtitleTrackID == firstExternalID + 1 }
    let confirmed = try XCTUnwrap(player.subtitleTracks.first { $0.id == firstExternalID + 1 })
    XCTAssertEqual(manual, [.subtitle(confirmed)])
    player.subtitles.update(time: 4.5)
    XCTAssertEqual(player.subtitles.snapshot?.texts.map(\.text), ["External fixture"])
  }

  func testClosingSubtitlesWhileLoadingDiscardsThePendingPick() async throws {
    let server = try await SubtitleHTTPFixture.start()
    defer { server.cancel() }
    let player = AetherPlayer()
    defer { player.stop() }
    let item = MediaPlayerItem(
      baseItem: BaseItemDto(id: "movie"), source: ServerMediaSource(id: "source", container: "mkv"),
      player: player, startSeconds: 0)

    player.load(
      try payload(port: server.port, tracks: [("gone", "zh-Hans"), ("ok", "zh")]),
      startTime: nil, selection: TrackSelectionPolicy(settings: .init(subtitle: .english)))
    try await waitUntil { player.isPlaybackReady && player.selectedSubtitleTrackID == 1 }

    item.setSubtitleTrack(index: firstExternalID, secondary: false)
    XCTAssertEqual(player.loadingSubtitleTrackID, firstExternalID)
    item.setSubtitlesEnabled(false)
    XCTAssertNil(player.loadingSubtitleTrackID)
    XCTAssertNil(item.selectedSubtitleStreamIndex)
    XCTAssertFalse(item.subtitlesRequested)

    item.setSubtitleTrack(index: firstExternalID + 1, secondary: false)
    item.setSubtitlesEnabled(true)
    try await waitUntil { player.selectedSubtitleTrackID == firstExternalID + 1 }
    XCTAssertNil(player.subtitleSelectionFailure)
  }

  func testAutomaticFallbackPrefersTextOverBitmapWhenLanguageMatches() async throws {
    let server = try await SubtitleHTTPFixture.start()
    defer { server.cancel() }
    let player = AetherPlayer()
    defer { player.stop() }

    player.load(
      try payload(
        port: server.port,
        tracks: [("gone", "zh-Hans", "srt"), ("bitmap", "zh-Hans", "sup"), ("ok", "zh-Hans", "srt")]),
      startTime: nil, selection: TrackSelectionPolicy())

    try await waitUntil { player.isPlaybackReady && player.selectedSubtitleTrackID == firstExternalID + 2 }
    player.subtitles.update(time: 4.5)
    XCTAssertEqual(player.subtitles.snapshot?.texts.map(\.text), ["External fixture"])
    XCTAssertNil(player.subtitleSelectionFailure)
  }

  func testClosingSubtitlesWhileLoadingPreservesPreviousNonDefaultTrack() async throws {
    let server = try await SubtitleHTTPFixture.start()
    defer { server.cancel() }
    let player = AetherPlayer()
    defer { player.stop() }
    let item = MediaPlayerItem(
      baseItem: BaseItemDto(id: "movie"), source: ServerMediaSource(id: "source", container: "mkv"),
      player: player, startSeconds: 0)

    player.load(
      try payload(port: server.port, tracks: [("gone", "zh-Hans", "srt"), ("ok", "zh", "srt")]),
      startTime: nil, selection: TrackSelectionPolicy(settings: .init(subtitle: .english)))
    try await waitUntil { player.isPlaybackReady && player.selectedSubtitleTrackID == 1 }

    item.setSubtitleTrack(index: firstExternalID + 1, secondary: false)
    try await waitUntil { player.selectedSubtitleTrackID == firstExternalID + 1 }

    item.setSubtitleTrack(index: firstExternalID, secondary: false)
    XCTAssertEqual(player.loadingSubtitleTrackID, firstExternalID)
    item.setSubtitlesEnabled(false)
    XCTAssertNil(player.loadingSubtitleTrackID)
    XCTAssertFalse(item.subtitlesRequested)
    XCTAssertEqual(item.subtitleTrackIndex(secondary: false), firstExternalID + 1, "加载中关闭字幕应记住上次已生效的非默认轨")

    item.setSubtitlesEnabled(true)
    try await waitUntil { player.selectedSubtitleTrackID == firstExternalID + 1 }
    XCTAssertNil(player.subtitleSelectionFailure)
  }

  func testConfirmedExternalSubtitleReloadFailureDoesNotRevertToOlderTrack() async throws {
    let server = try await SubtitleHTTPFixture.start()
    defer { server.cancel() }
    let player = AetherPlayer()
    defer { player.stop() }

    player.load(
      try payload(port: server.port, tracks: [("ok", "zh", "srt")]),
      startTime: nil, selection: TrackSelectionPolicy(settings: .init(subtitle: .english)))
    try await waitUntil { player.isPlaybackReady && player.selectedSubtitleTrackID == 1 }

    player.selectSubtitleTrack(firstExternalID)
    try await waitUntil { player.selectedSubtitleTrackID == firstExternalID }

    server.setFailOK(true)
    try await player.reloadAtCurrentPositionForTesting()
    try await waitUntil {
      player.subtitleSelectionFailure != nil && player.loadingSubtitleTrackID == nil && player.selectedSubtitleTrackID == nil
    }
    XCTAssertNil(player.selectedSubtitleTrackID, "已确认的外挂字幕重建重载失败时应关闭，不再回跳到更早的轨道")
  }

  private func payload(
    port: NWEndpoint.Port?, tracks: [(name: String, language: String, formatHint: String)]
  ) throws -> PlaybackPayload {
    let port = try XCTUnwrap(port)
    let video = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "subtitle-selection", withExtension: "mkv"))
    let subtitles = try tracks.map { track in
      ExternalSubtitle(
        url: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)/\(track.name).\(track.formatHint)")),
        language: track.language, formatHint: track.formatHint)
    }
    return PlaybackPayload(media: .url(video), externalSubtitles: subtitles)
  }

  private func payload(port: NWEndpoint.Port?, tracks: [(name: String, language: String)]) throws -> PlaybackPayload {
    try payload(port: port, tracks: tracks.map { ($0.name, $0.language, "srt") })
  }

  private func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<200 {
      if condition() { return }
      try await Task.sleep(for: .milliseconds(20))
    }
    XCTFail("播放器未进入预期的字幕状态")
  }
}

private final class SubtitleHTTPFixture: @unchecked Sendable {
  private let listener: NWListener
  private let lock = NSLock()
  private var failOK = false

  var port: NWEndpoint.Port? { listener.port }

  private init(listener: NWListener) {
    self.listener = listener
  }

  func setFailOK(_ value: Bool) {
    lock.lock()
    defer { lock.unlock() }
    failOK = value
  }

  func cancel() {
    listener.cancel()
  }

  private func shouldServeOK() -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return !failOK
  }

  /// 本机 HTTP 替身，播放器的 FFmpeg 请求不会经过 XCTest 的 URLProtocol。
  static func start() async throws -> SubtitleHTTPFixture {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: parameters)
    let fixture = SubtitleHTTPFixture(listener: listener)
    let queue = DispatchQueue(label: "ExternalSubtitleSelectionTests.HTTP")
    listener.newConnectionHandler = { [weak fixture] connection in
      let currentFixture = fixture
      connection.start(queue: queue)
      connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, _, _ in
        let request = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
        let success = request.hasPrefix("GET /ok.srt ") && (currentFixture?.shouldServeOK() ?? false)
        let status = success ? "200 OK" : "404 Not Found"
        let body = success ? "1\n00:00:04,000 --> 00:00:05,500\nExternal fixture\n" : ""
        let response = "HTTP/1.1 \(status)\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
      }
    }
    listener.start(queue: queue)
    do {
      for _ in 0..<100 {
        if let port = listener.port, port.rawValue != 0 { return fixture }
        try await Task.sleep(for: .milliseconds(10))
      }
      throw URLError(.cannotConnectToHost)
    } catch {
      listener.cancel()
      throw error
    }
  }
}
