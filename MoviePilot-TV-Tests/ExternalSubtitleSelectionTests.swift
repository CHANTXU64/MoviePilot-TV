import class AetherEngine.AetherEngine
import Combine
import Foundation
import Network
import XCTest

@testable import MoviePilot_TV

@MainActor
final class ExternalSubtitleSelectionTests: XCTestCase {
  private let firstExternalID = AetherEngine.externalSubtitleTrackIDBase

  func testForcedSidecarSwitchesToPreferredFullTrackAndMemorizesFullTrack() async throws {
    let server = try await PlaybackHTTPFixture.start()
    defer { server.cancel() }
    let player = AetherPlayer()
    defer { player.stop() }
    var manual: [ManualTrackChoice] = []
    let observation = player.observe { event, _ in
      if case .tracksConfirmed(let choice?) = event { manual.append(choice) }
    }
    defer { observation.cancel() }
    let source = ServerMediaSource(id: "v", container: "mkv")
    var video = try payload(port: server.port, tracks: [("forced", "zh"), ("full", "zh")])
    video.externalSubtitles = [
      ExternalSubtitle(
        url: try XCTUnwrap(video.externalSubtitles[0].url), language: "zh-Hans",
        isForced: true, formatHint: "srt", serverStreamIndex: 7),
      ExternalSubtitle(
        url: try XCTUnwrap(video.externalSubtitles[1].url), language: "chi",
        isForced: false, formatHint: "srt", serverStreamIndex: 8),
    ]
    player.load(video, startTime: nil, selection: TrackSelectionPolicy(source: source, settings: .init(mode: .forcedOnly)))
    let item = MediaPlayerItem(baseItem: BaseItemDto(id: "m"), source: source, player: player, startSeconds: 0)
    try await waitUntil { player.isPlaybackReady && player.selectedSubtitleTrackID == firstExternalID }
    XCTAssertEqual(item.subtitleMode, .forcedOnly)
    XCTAssertFalse(player.subtitles.forcedOnly, "独立强制轨应全量显示")
    XCTAssertEqual(player.reportedTracks.subtitle, 7)
    XCTAssertTrue(manual.isEmpty)

    item.setSubtitlesEnabled(true)
    try await waitUntil { player.selectedSubtitleTrackID == firstExternalID + 1 }
    XCTAssertEqual(item.subtitleMode, .on)
    XCTAssertEqual(player.reportedTracks.subtitle, 8)
    let fullTrack = try XCTUnwrap(player.subtitleTracks.first { $0.id == firstExternalID + 1 })
    XCTAssertFalse(fullTrack.isForced)
    XCTAssertEqual(manual, [.subtitle(fullTrack)], "从独立强制轨点「开」应切到完整轨并记住完整轨")

    item.setSubtitlesEnabled(false)
    XCTAssertEqual(item.subtitleMode, .off)
    XCTAssertEqual(player.reportedTracks.subtitle, -1)
    XCTAssertEqual(manual, [.subtitle(fullTrack), .subtitle(nil)])
  }

  func testForcedBitmapTrackKeepsSameTrackWhenSwitchingToOn() async throws {
    let server = try await PlaybackHTTPFixture.start()
    defer { server.cancel() }
    let player = AetherPlayer()
    defer { player.stop() }
    var manual: [ManualTrackChoice] = []
    let observation = player.observe { event, _ in
      if case .tracksConfirmed(let choice?) = event { manual.append(choice) }
    }
    defer { observation.cancel() }
    let source = ServerMediaSource(id: "v", container: "mkv")
    var video = try payload(port: server.port, tracks: [("bitmap", "zh", "sup")])
    video.externalSubtitles = [
      ExternalSubtitle(
        url: try XCTUnwrap(video.externalSubtitles.first?.url), language: "zh",
        isForced: false, formatHint: "sup", serverStreamIndex: 9)
    ]
    player.load(video, startTime: nil, selection: TrackSelectionPolicy(source: source, settings: .init(mode: .forcedOnly)))
    let item = MediaPlayerItem(baseItem: BaseItemDto(id: "m"), source: source, player: player, startSeconds: 0)
    try await waitUntil { player.isPlaybackReady && player.selectedSubtitleTrackID == firstExternalID }
    XCTAssertEqual(item.subtitleMode, .forcedOnly)
    XCTAssertTrue(player.subtitles.forcedOnly, "完整 PGS 轨在仅强制模式下只显示强制画面")
    XCTAssertEqual(player.reportedTracks.subtitle, 9)

    item.setSubtitlesEnabled(true)
    XCTAssertEqual(player.selectedSubtitleTrackID, firstExternalID)
    XCTAssertEqual(item.subtitleMode, .on)
    XCTAssertFalse(player.subtitles.forcedOnly, "切到「开」应去掉强制画面过滤，沿用同一条完整轨")
    XCTAssertEqual(player.reportedTracks.subtitle, 9)
    let bitmapTrack = try XCTUnwrap(player.subtitleTracks.first { $0.id == firstExternalID })
    XCTAssertEqual(manual, [.subtitle(bitmapTrack)])
  }

  func testSwitchingToOnWhileLoneForcedSidecarIsLoadingConfirmsAsOn() async throws {
    let server = try await PlaybackHTTPFixture.start()
    defer { server.cancel() }
    server.setDelayMilliseconds(120, for: "forced.srt")
    let player = AetherPlayer()
    defer { player.stop() }
    var confirmed: [ManualTrackChoice?] = []
    let observation = player.observe { event, _ in
      if case .tracksConfirmed(let choice) = event { confirmed.append(choice) }
    }
    defer { observation.cancel() }
    let source = ServerMediaSource(id: "v", container: "mkv")
    var video = try payload(port: server.port, tracks: [("forced", "zh")])
    video.externalSubtitles = [
      ExternalSubtitle(
        url: try XCTUnwrap(video.externalSubtitles.first?.url), language: "zh",
        isForced: true, formatHint: "srt", serverStreamIndex: 7)
    ]
    player.load(video, startTime: nil, selection: TrackSelectionPolicy(source: source, settings: .init(mode: .forcedOnly)))
    let item = MediaPlayerItem(baseItem: BaseItemDto(id: "m"), source: source, player: player, startSeconds: 0)
    try await waitUntil { player.isPlaybackReady && player.loadingSubtitleTrackID == firstExternalID }
    XCTAssertEqual(item.subtitleMode, .forcedOnly)

    item.setSubtitlesEnabled(true)
    XCTAssertEqual(item.subtitleMode, .on, "外挂强制轨加载中点「开」不能被静默忽略")
    try await waitUntil { player.selectedSubtitleTrackID == firstExternalID }
    let forcedTrack = try XCTUnwrap(player.subtitleTracks.first { $0.id == firstExternalID })
    XCTAssertEqual(confirmed, [.subtitle(forcedTrack)], "初次确认前手动完成选轨时只发一次切轨确认，不连发重复 TimeUpdate")
    XCTAssertEqual(player.reportedTracks.subtitle, 7)
  }

  func testExternalSubtitleReloadDuringAudioCorrectionAndSwitchKeepsSubtitleIndex() async throws {
    let server = try await PlaybackHTTPFixture.start()
    defer { server.cancel() }
    server.setDelayMilliseconds(120, for: "ok.srt")
    let player = AetherPlayer()
    defer { player.stop() }
    var confirmed: [(ManualTrackChoice?, PlaybackTrackIndices)] = []
    let observation = player.observe { event, _ in
      if case .tracksConfirmed(let choice) = event {
        confirmed.append((choice, player.reportedTracks))
      }
    }
    defer { observation.cancel() }

    let port = try XCTUnwrap(server.port)
    let video = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "track-selection", withExtension: "mkv"))
    let subtitleURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)/ok.srt"))
    // 服务器把日语默认轨标在 5（模拟附件空洞导致起播候选失效，引擎先开默认英语 1，再由 loadDidReturn 触发自动音轨纠正到 2）。
    let source = ServerMediaSource(
      id: "v", container: "mkv",
      tracks: [
        ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "aac", language: "eng", isDefault: true),
        ServerTrack(kind: .audio, serverStreamIndex: 5, position: 2, codec: "aac", language: "jpn"),
        ServerTrack(kind: .subtitle, serverStreamIndex: 3, position: 3, codec: "srt", language: "eng", isDefault: true),
      ],
      defaultAudioStreamIndex: 5, defaultSubtitleStreamIndex: 3)
    let payload = PlaybackPayload(
      media: .url(video),
      externalSubtitles: [ExternalSubtitle(url: subtitleURL, language: "zh-Hans", formatHint: "srt", serverStreamIndex: 7)])
    let policy = TrackSelectionPolicy(
      source: source, settings: TrackSettings(audio: .french, subtitle: .simplified, mode: .on))
    player.load(payload, startTime: nil, selection: policy)

    try await waitUntil { !confirmed.isEmpty && player.selectedSubtitleTrackID == firstExternalID }
    XCTAssertEqual(confirmed.count, 1)
    XCTAssertNil(confirmed[0].0)
    XCTAssertEqual(confirmed[0].1, PlaybackTrackIndices(audio: 5, subtitle: 7), "初次确认必须等外挂重载落定，不能丢字幕序号")

    let item = MediaPlayerItem(baseItem: BaseItemDto(id: "m"), source: source, player: player, startSeconds: 0)
    item.selectedAudioStreamIndex = 1
    try await waitUntil { confirmed.count >= 2 && player.selectedSubtitleTrackID == firstExternalID }
    XCTAssertEqual(confirmed.count, 2)
    guard case .audio(let switched)? = confirmed[1].0 else {
      return XCTFail("手动切音轨应上报 AudioTrackChange")
    }
    XCTAssertEqual(switched.id, 1)
    XCTAssertEqual(confirmed[1].1, PlaybackTrackIndices(audio: 1, subtitle: 7), "切音轨时外挂字幕仍在重载也不能漏报已确认字幕")
  }

  func testAutomaticHTTPFailureFallsBackToEmbeddedDefault() async throws {
    let server = try await PlaybackHTTPFixture.start()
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
    let server = try await PlaybackHTTPFixture.start()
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
    let server = try await PlaybackHTTPFixture.start()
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
    XCTAssertEqual(firstFailure?.reason, .unavailable, "引擎直接请求的字幕返回 404，不能断定字幕文件损坏")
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
    let server = try await PlaybackHTTPFixture.start()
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
    XCTAssertEqual(player.readMediaInfo()?.subtitle?.format, "SRT · 外挂", "下载期间媒体信息已显示选中的外挂字幕")
    item.setSubtitlesEnabled(false)
    XCTAssertEqual(player.readMediaInfo()?.subtitle, .off)
    XCTAssertNil(player.loadingSubtitleTrackID)
    XCTAssertNil(item.selectedSubtitleStreamIndex)
    XCTAssertFalse(item.subtitlesRequested)

    item.setSubtitleTrack(index: firstExternalID + 1, secondary: false)
    item.setSubtitlesEnabled(true)
    try await waitUntil { player.selectedSubtitleTrackID == firstExternalID + 1 }
    XCTAssertNil(player.subtitleSelectionFailure)
  }

  func testAutomaticFallbackPrefersTextOverBitmapWhenLanguageMatches() async throws {
    let server = try await PlaybackHTTPFixture.start()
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
    let server = try await PlaybackHTTPFixture.start()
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
    let server = try await PlaybackHTTPFixture.start()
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

  func testReloadAtCurrentPositionPreservesConfirmedExternalSubtitleDuringReload() async throws {
    let server = try await PlaybackHTTPFixture.start()
    defer { server.cancel() }
    let player = AetherPlayer()
    defer { player.stop() }

    let port = try XCTUnwrap(server.port)
    let video = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "track-selection", withExtension: "mkv"))
    let subtitleURL = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)/ok.srt"))
    let source = ServerMediaSource(
      id: "v", container: "mkv",
      tracks: [
        ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "aac", language: "eng", isDefault: true),
        ServerTrack(kind: .audio, serverStreamIndex: 2, position: 2, codec: "aac", language: "jpn"),
        ServerTrack(kind: .subtitle, serverStreamIndex: 3, position: 3, codec: "srt", language: "eng", isDefault: true),
      ],
      defaultAudioStreamIndex: 1, defaultSubtitleStreamIndex: 3)
    let payload = PlaybackPayload(
      media: .url(video),
      externalSubtitles: [ExternalSubtitle(url: subtitleURL, language: "zh-Hans", formatHint: "srt", serverStreamIndex: 7)])
    let policy = TrackSelectionPolicy(
      source: source, settings: TrackSettings(audio: .automatic, subtitle: .simplified, mode: .on))
    player.load(payload, startTime: nil, selection: policy)

    try await waitUntil { player.isPlaybackReady && player.selectedSubtitleTrackID == firstExternalID }
    XCTAssertEqual(player.lastConfirmedSubtitleTrackID, firstExternalID)
    XCTAssertEqual(player.reportedTracks.subtitle, 7)

    // 回前台 / 调音频偏移走 reloadAtCurrentPosition()：先 stopInternal 清空激活轨再进 .loading。
    // 外挂字幕慢速重载期间必须保留上次已确认轨道，不能清空 lastConfirmedSubtitleTrackID 或漏报字幕序号。
    server.hold("ok.srt")
    try await player.reloadAtCurrentPositionForTesting()
    try await waitUntil { player.loadingSubtitleTrackID == firstExternalID }
    XCTAssertNil(player.selectedSubtitleTrackID)
    XCTAssertEqual(player.lastConfirmedSubtitleTrackID, firstExternalID, "reloadAtCurrentPosition 重建期间不能清空上次已确认字幕")
    XCTAssertEqual(player.reportedTracks.subtitle, 7, "reloadAtCurrentPosition 外挂重载期间上报不能丢失字幕序号")

    server.release("ok.srt")
    try await waitUntil { player.selectedSubtitleTrackID == firstExternalID && player.loadingSubtitleTrackID == nil }
    XCTAssertEqual(player.reportedTracks.subtitle, 7)

    // 再次重载并卡在外挂加载中时关字幕，应记住这条外挂轨而不是退回默认内嵌轨。
    let item = MediaPlayerItem(baseItem: BaseItemDto(id: "m"), source: source, player: player, startSeconds: 0)
    server.hold("ok.srt")
    try await player.reloadAtCurrentPositionForTesting()
    try await waitUntil { player.isPlaybackReady && player.loadingSubtitleTrackID == firstExternalID }
    item.setSubtitlesEnabled(false)
    XCTAssertNil(player.loadingSubtitleTrackID)
    XCTAssertFalse(item.subtitlesRequested)
    XCTAssertEqual(item.subtitleTrackIndex(secondary: false), firstExternalID, "重载加载中关闭字幕应保留上次已生效的外挂轨")
    server.release("ok.srt")
    item.setSubtitlesEnabled(true)
    try await waitUntil { player.selectedSubtitleTrackID == firstExternalID }
  }

  /// 暂停态下走软件解码换音轨时，引擎在 `loadSoftware` 返回前就先发布 `isSessionReady = true` 和 `.paused`，
  /// 此时 `videoRoute` 还是 `.none`、`activeAudioTrackIndex` 还是 `nil`；播放器必须等解码方式定下后再判断，
  /// 不能提前把 `pendingAudio` 清掉导致手动音轨选择丢记忆。
  func testPausedSoftwareAudioSwitchWaitsForVideoRouteBeforeConfirming() async throws {
    let signals = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: signals.signals)
    defer { player.stop() }
    var confirmed: [(ManualTrackChoice?, PlaybackTrackIndices)] = []
    let observation = player.observe { event, _ in
      if case .tracksConfirmed(let choice) = event {
        confirmed.append((choice, player.reportedTracks))
      }
    }
    defer { observation.cancel() }

    let video = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "track-selection", withExtension: "mkv"))
    let source = ServerMediaSource(
      id: "v", container: "mkv",
      tracks: [
        ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "aac", language: "eng", isDefault: true),
        ServerTrack(kind: .audio, serverStreamIndex: 5, position: 2, codec: "aac", language: "jpn"),
      ],
      defaultAudioStreamIndex: 1)
    let policy = TrackSelectionPolicy(
      source: source, settings: TrackSettings(audio: .automatic, subtitle: .simplified, mode: .off))
    player.load(PlaybackPayload(media: .url(video)), startTime: nil, selection: policy)
    try await waitUntil { player.loadReturnedAt != nil && player.audioTracks.count == 2 }

    signals.activeAudioTrackIndex = 1
    signals.settleRoute(chapters: [], route: .software)
    signals.becomeReadyPaused()
    try await waitUntil { confirmed.count == 1 && player.isPlaybackReady && player.selectedAudioTrackID == 1 }
    XCTAssertNil(confirmed[0].0)
    XCTAssertEqual(confirmed[0].1.audio, 1)

    let item = MediaPlayerItem(baseItem: BaseItemDto(id: "m"), source: source, player: player, startSeconds: 0)
    item.selectedAudioStreamIndex = 2

    // 复现 `reloadWithAudioOverride` 走 `loadSoftware`（暂停态）的真实发布顺序：先 `.loading` 清空路由与音轨，
    // 再在路由尚未定下时先就绪为 `.paused`，最后才定下 `.software` 路由并写回新音轨。
    signals.beginAudioReload()
    try await waitUntil { !player.isPlaybackReady && player.selectedAudioTrackID == nil }

    signals.becomeReadyPaused()
    try await waitUntil { player.isPlaybackReady }
    // 让 `scheduleUpdate()` 派发的 `confirmAudioIfReady()` 完整跑过主线程，确认未提前清空等待。
    try await Task.sleep(for: .milliseconds(40))
    XCTAssertEqual(confirmed.count, 1, "解码方式与新音轨尚未发布时不应误判回落或提前确认")

    signals.settleRoute(chapters: [], route: .software)
    signals.activeAudioTrackIndex = 2
    try await waitUntil { confirmed.count == 2 }
    guard confirmed.count == 2, case .audio(let switched)? = confirmed[1].0 else {
      return XCTFail("暂停态软件解码切音轨落定后必须发出手动音轨确认以写入记忆")
    }
    XCTAssertEqual(switched.id, 2)
    XCTAssertEqual(confirmed[1].1.audio, 5)
  }

  /// 暂停态软件解码换音轨真正回落到另一条音轨时：等解码方式定下后必须结束等待、不写记忆，并恢复正常上报。
  func testPausedSoftwareAudioSwitchFallbackClearsPendingOnceVideoRouteSettles() async throws {
    let signals = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: signals.signals)
    defer { player.stop() }
    var manual: [ManualTrackChoice] = []
    let observation = player.observe { event, _ in
      if case .tracksConfirmed(let choice?) = event { manual.append(choice) }
    }
    defer { observation.cancel() }

    let video = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "track-selection", withExtension: "mkv"))
    let source = ServerMediaSource(
      id: "v", container: "mkv",
      tracks: [
        ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "aac", language: "eng", isDefault: true),
        ServerTrack(kind: .audio, serverStreamIndex: 5, position: 2, codec: "aac", language: "jpn"),
      ],
      defaultAudioStreamIndex: 1)
    let policy = TrackSelectionPolicy(
      source: source, settings: TrackSettings(audio: .automatic, subtitle: .simplified, mode: .off))
    player.load(PlaybackPayload(media: .url(video)), startTime: nil, selection: policy)
    try await waitUntil { player.loadReturnedAt != nil && player.audioTracks.count == 2 }

    signals.activeAudioTrackIndex = 1
    signals.settleRoute(chapters: [], route: .software)
    signals.becomeReadyPaused()
    try await waitUntil { player.isPlaybackReady && player.reportedTracks.audio == 1 }

    let item = MediaPlayerItem(baseItem: BaseItemDto(id: "m"), source: source, player: player, startSeconds: 0)
    item.selectedAudioStreamIndex = 2

    signals.beginAudioReload()
    try await waitUntil { !player.isPlaybackReady }
    signals.becomeReadyPaused()
    try await waitUntil { player.isPlaybackReady }
    try await Task.sleep(for: .milliseconds(40))
    XCTAssertNil(player.reportedTracks.audio, "路由未定前仍处于等待中，不提前按空音轨结束等待")

    signals.settleRoute(chapters: [], route: .software)
    signals.activeAudioTrackIndex = 1
    try await waitUntil { player.reportedTracks.audio == 1 }
    try await Task.sleep(for: .milliseconds(40))
    XCTAssertTrue(manual.isEmpty, "引擎回落到旧音轨时不能把失败的手动切换写入记忆")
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

final class PlaybackHTTPFixture: @unchecked Sendable {
  private let listener: NWListener
  private let queue: DispatchQueue
  private let lock = NSLock()
  private var failOK = false
  private var delaysMilliseconds: [String: Int] = [:]
  private var heldFiles: Set<String> = []
  private var heldResponses: [String: [() -> Void]] = [:]

  var port: NWEndpoint.Port? { listener.port }

  private init(listener: NWListener, queue: DispatchQueue) {
    self.listener = listener
    self.queue = queue
  }

  func setFailOK(_ value: Bool) {
    lock.lock()
    defer { lock.unlock() }
    failOK = value
  }

  func setDelayMilliseconds(_ ms: Int, for file: String) {
    lock.lock()
    defer { lock.unlock() }
    delaysMilliseconds[file] = ms
  }

  func hold(_ file: String) {
    lock.lock()
    defer { lock.unlock() }
    heldFiles.insert(file)
  }

  func release(_ file: String) {
    lock.lock()
    heldFiles.remove(file)
    let pending = heldResponses.removeValue(forKey: file) ?? []
    lock.unlock()
    pending.forEach { queue.async(execute: $0) }
  }

  private func enqueueIfHeld(_ file: String, send: @escaping () -> Void) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    guard heldFiles.contains(file) else { return false }
    heldResponses[file, default: []].append(send)
    return true
  }

  func cancel() {
    lock.lock()
    heldFiles.removeAll()
    let pending = heldResponses.values.flatMap { $0 }
    heldResponses.removeAll()
    lock.unlock()
    pending.forEach { queue.async(execute: $0) }
    listener.cancel()
  }

  private func shouldServe(_ file: String) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    if file == "ok.srt" { return !failOK }
    return file == "forced.srt" || file == "full.srt"
  }

  private func delayMilliseconds(for file: String) -> Int {
    lock.lock()
    defer { lock.unlock() }
    return delaysMilliseconds[file] ?? 0
  }

  /// 本机 HTTP 替身，播放器的 FFmpeg 请求不会经过 XCTest 的 URLProtocol。
  /// 响应不完整时要用 `beforeClosing` 等客户端收到数据：发完立刻断开，URLSession 可能丢掉已收到、还没交付的字节。
  static func start(
    responseForRequest: (@Sendable (String) -> Data)? = nil,
    heldTail: (count: Int, wait: @Sendable () async -> Void)? = nil,
    beforeClosing: (@Sendable () async -> Void)? = nil
  ) async throws -> PlaybackHTTPFixture {
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: parameters)
    let queue = DispatchQueue(label: "ExternalSubtitleSelectionTests.HTTP")
    let fixture = PlaybackHTTPFixture(listener: listener, queue: queue)
    listener.newConnectionHandler = { [weak fixture] connection in
      let currentFixture = fixture
      connection.start(queue: queue)
      func readRequest(buffer: Data = Data()) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, isComplete, _ in
          var combined = buffer
          if let data { combined.append(data) }
          if !isComplete,
            let headerEnd = combined.range(of: Data("\r\n\r\n".utf8)),
            let header = String(data: combined[..<headerEnd.lowerBound], encoding: .utf8),
            let lengthLine = header.split(whereSeparator: \.isNewline)
              .first(where: { $0.lowercased().hasPrefix("content-length:") }),
            let expected = Int(lengthLine.dropFirst("content-length:".count).trimmingCharacters(in: .whitespaces)),
            combined.count - headerEnd.upperBound < expected {
            readRequest(buffer: combined)
            return
          }
          let request = String(data: combined, encoding: .utf8) ?? ""
          if let responseForRequest {
            let response = responseForRequest(request)
            let tail = heldTail.flatMap { response.count > $0.count ? $0 : nil }
            connection.send(content: response.dropLast(tail?.count ?? 0), completion: .contentProcessed { error in
              if let tail, error == nil {
                Task {
                  await tail.wait()
                  connection.send(content: response.suffix(tail.count), completion: .contentProcessed { _ in
                    connection.cancel()
                  })
                }
                return
              }
              guard let beforeClosing else { return connection.cancel() }
              Task {
                await beforeClosing()
                connection.cancel()
              }
            })
            return
          }
          let path = request.split(separator: " ").dropFirst().first.map(String.init) ?? ""
          let file = path.hasPrefix("/") ? String(path.dropFirst()) : path
          let success = currentFixture?.shouldServe(file) ?? false
          let delay = currentFixture?.delayMilliseconds(for: file) ?? 0
          let status = success ? "200 OK" : "404 Not Found"
          let body = success ? "1\n00:00:04,000 --> 00:00:05,500\nExternal fixture\n" : ""
          let response = "HTTP/1.1 \(status)\r\nContent-Type: text/plain\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
          let send = {
            connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
          }
          if let currentFixture, currentFixture.enqueueIfHeld(file, send: send) {
            return
          }
          if delay > 0 {
            queue.asyncAfter(deadline: .now() + .milliseconds(delay), execute: send)
          } else {
            send()
          }
        }
      }
      readRequest()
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
