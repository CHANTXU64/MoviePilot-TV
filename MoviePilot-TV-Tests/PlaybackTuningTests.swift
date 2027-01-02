import AetherEngine
import XCTest

@testable import MoviePilot_TV

@MainActor
final class PlaybackTuningTests: XCTestCase {
  private func options(
    _ tuning: PlaybackTuning, supported: Bool = true,
    url: URL = URL(string: "https://example.invalid/movie.mkv")!
  ) -> LoadOptions {
    AetherPlayer.makeLoadOptions(
      payload: PlaybackPayload(media: .url(url), headers: ["X-Test": "value"]),
      preferences: TrackSelectionPolicy().loadPreferences(), matchContentEnabled: false,
      upscaleSupported: supported, losslessAudioPreference: true,
      tuning: tuning)
  }

  func testDolbyVisionStillDecoderIsLinkedWithoutBackgroundPreviewRequests() {
    XCTAssertTrue(AetherEngine.OptionalComponent.dolbyVisionStillReshaping.isBuiltIn)
    XCTAssertTrue(AetherEngine.OptionalComponent.dolbyVisionFelCurves.isBuiltIn)
    XCTAssertFalse(AetherEngine.OptionalComponent.dualLayerDolbyVision.isBuiltIn)
    XCTAssertFalse(options(.init()).generatesBackgroundScrubPreviews)
  }

  func testVideoOptionsAreIndependentAndExistingPreferencesStayOptedOut() {
    let key = "playbackTuning"
    let defaults = UserDefaults.standard
    let previous = defaults.object(forKey: key)
    defer { defaults.set(previous, forKey: key) }
    defaults.set(["upscaling": true, "animation": "soft", "fastStart": false] as [String: Any], forKey: key)
    let model = SystemViewModel(apiService: APIService.isolatedTestingInstance())
    func check(_ conversion: Bool, _ fold: Bool, _ recovery: Bool, _ summary: String) {
      let options = AetherPlayer.makeLoadOptions(payload: .init(media: .url(URL(string: "https://example.invalid/film.mkv")!)),
        preferences: .init(), matchContentEnabled: true, upscaleSupported: false)
      XCTAssertEqual(options.convertsHDR10PlusToDolbyVision, conversion)
      XCTAssertEqual(options.foldsDolbyVisionFEL, fold)
      XCTAssertEqual(options.nativeVideoFrameRecovery, recovery)
      XCTAssertEqual(PlaybackTuning.read().dolbyVisionSummary, summary)
      XCTAssertFalse(options.preferDualLayerDolbyVision)
      XCTAssertFalse(options.forceDolbyVisionOnNonDVDisplay)
      XCTAssertFalse(options.vodStartsPromptly)
      XCTAssertEqual(PlaybackTuning.read().animeMode, .soft)
    }
    check(false, false, false, "默认")
    model.playbackTuning.convertsHDR10PlusToDolbyVision = true
    check(true, false, false, "HDR10+ 转换")
    model.playbackTuning.foldsDolbyVisionFEL = true
    check(true, true, false, "HDR10+ 转换和 FEL 增强")
    model.playbackTuning.convertsHDR10PlusToDolbyVision = false
    check(false, true, false, "FEL 曲线增强")
    model.playbackTuning.nativeVideoFrameRecovery = true
    check(false, true, true, "FEL 曲线增强")
    let reopened = SystemViewModel(apiService: APIService.isolatedTestingInstance())
    XCTAssertEqual(reopened.playbackTuning, model.playbackTuning)
    reopened.playbackTuning.foldsDolbyVisionFEL = false
    reopened.playbackTuning.nativeVideoFrameRecovery = false
    model.reloadPlaybackSettings()
    XCTAssertEqual(model.playbackTuning, reopened.playbackTuning)
    check(false, false, false, "默认")
  }

  func testOnlyHTTPUsesPromptStartAndBoundedByteSharing() {
    let remote = options(.init())
    XCTAssertTrue(remote.vodStartsPromptly)
    XCTAssertTrue(remote.boundsResumedHeadFetch)
    XCTAssertTrue(remote.sharesSourceBytes)
    XCTAssertEqual(remote.sourceByteStoreMemoryBytes, 32 << 20)
    XCTAssertEqual(remote.httpHeaders, ["X-Test": "value"])
    let normal = options(.init(fastStart: false))
    XCTAssertFalse(normal.vodStartsPromptly)
    XCTAssertFalse(normal.boundsResumedHeadFetch)
    XCTAssertTrue(normal.sharesSourceBytes)
    XCTAssertEqual(normal.sourceByteStoreMemoryBytes, 32 << 20)
    let local = options(.init(), url: URL(fileURLWithPath: "/movie.mkv"))
    XCTAssertFalse(local.vodStartsPromptly)
    XCTAssertFalse(local.boundsResumedHeadFetch)
    XCTAssertFalse(local.sharesSourceBytes)
    XCTAssertNil(local.sourceByteStoreMemoryBytes)
  }

  func testTrialUsesNetworkReadAheadWithoutAdoptingLibraryOrTrailerBehavior() throws {
    let endpoint = try XCTUnwrap(URL(string: "https://example.invalid/trial"))
    let stream = try XCTUnwrap(TrialStream(endpoint: endpoint, sourceID: "sample", ticket: "fixture",
      size: 64 << 20, videoStreamIndex: 0))
    let payload = stream.payload
    XCTAssertEqual(payload.trialLength, stream.size)
    for option in PlaybackTuning.ReadAhead.allCases {
      let tuning = PlaybackTuning(readAhead: option)
      let trial = AetherPlayer.makeLoadOptions(
        payload: payload, preferences: .init(), matchContentEnabled: false, tuning: tuning)
      XCTAssertEqual(trial.forwardBufferSegments, option.forwardBufferSegments, option.title)
      XCTAssertTrue(trial.vodStartsPromptly)
      XCTAssertTrue(trial.skipsContainerAttachments)
      XCTAssertNil(trial.sessionCacheByteBudget)
      XCTAssertFalse(trial.retainsSessionCacheAfterStop)
      XCTAssertNil(options(tuning, url: try XCTUnwrap(payload.url)).forwardBufferSegments)
    }
  }

  func testReadAheadIsSharedForLibraryVODAndKeepsEngineStorageLimits() {
    let key = "playbackTuning"
    let defaults = UserDefaults.standard
    let previous = defaults.object(forKey: key)
    defer { defaults.set(previous, forKey: key) }
    defaults.set(["readAhead": "unknown", "fastStart": false] as [String: Any], forKey: key)
    let model = SystemViewModel(apiService: APIService.isolatedTestingInstance())
    let movie = ServerMediaSource(id: "film", container: "mkv")
    func load(
      _ url: String, source: ServerMediaSource? = nil, title: DiscTitle? = nil,
      origin: PlaybackPayload.Origin = .library(container: "mkv")
    ) -> LoadOptions {
      AetherPlayer.makeLoadOptions(
        payload: .init(media: .url(URL(string: url)!), origin: origin, discTitle: title),
        preferences: .init(), matchContentEnabled: true, source: source)
    }
    let address = "https://example.invalid/stream"
    XCTAssertEqual(model.playbackTuning.readAhead, .automatic)
    XCTAssertNil(load(address, source: movie).forwardBufferSegments)
    let segments: [Int?] = [nil, 15, 75, 150, .max]
    XCTAssertEqual(PlaybackTuning.ReadAhead.allCases.map(\.title), ["自动", "约 1 分钟", "约 5 分钟", "约 10 分钟", "尽可能多"])
    for (option, expected) in zip(PlaybackTuning.ReadAhead.allCases, segments) {
      model.playbackTuning.readAhead = option
      let result = load(address, source: movie)
      XCTAssertEqual(result.forwardBufferSegments, expected)
      XCTAssertNil(result.sessionCacheByteBudget)
      XCTAssertEqual(result.softwarePacketCacheStorage, .automatic)
      XCTAssertFalse(result.retainsSessionCacheAfterStop)
      XCTAssertNil(result.vodSegmentDuration)
      XCTAssertFalse(result.vodStartsPromptly)
      XCTAssertEqual(result.sourceByteStoreMemoryBytes, 32 << 20)
    }
    XCTAssertEqual(SystemViewModel(apiService: APIService.isolatedTestingInstance()).playbackTuning.readAhead, .maximum)
    XCTAssertEqual(load(address, title: .id(1)).forwardBufferSegments, .max)
    XCTAssertEqual(load(address, origin: .library(container: "strm")).forwardBufferSegments, .max)
    XCTAssertEqual(load(address, origin: .library(container: nil)).forwardBufferSegments, .max)
    XCTAssertNil(load("file:///movie.mkv", source: movie).forwardBufferSegments)
    XCTAssertNil(load(address + ".M3U8?token=a", source: movie).forwardBufferSegments)
    XCTAssertNil(load(address, title: .id(1), origin: .library(container: "hls")).forwardBufferSegments)
    XCTAssertNil(load(address, origin: .standalone).forwardBufferSegments, "独立预告片不受媒体库预读设置影响")
    model.playbackTuning.readAhead = .automatic
    XCTAssertNil(load(address, source: movie).forwardBufferSegments)
  }

  func testAnime4KModeAndSizeOverrideStandardUpscalingOnlyWhenAvailable() {
    let modes: [PlaybackTuning.Animation: LineArtSettings.Mode] = [
      .restore: .restore, .soft: .restoreSoft, .denoise: .denoise, .upscaleOnly: .upscaleOnly,
    ]
    let sizes: [PlaybackTuning.ModelSize: LineArtSettings.Size] = [.small: .small, .medium: .medium, .large: .large]
    for (mode, expectedMode) in modes {
      for (size, expectedSize) in sizes {
        let tuning = PlaybackTuning(upscaling: true, animeMode: mode, modelSize: size, preferAtmos: true)
        let result = options(tuning)
        XCTAssertTrue(result.upscalesFullHDVideo)
        XCTAssertTrue(result.upscalesLowResolutionVideo)
        XCTAssertEqual(result.upscaleScaler, .lineArt)
        XCTAssertEqual(result.lineArt, .init(mode: expectedMode, size: expectedSize))
        XCTAssertNil(result.ewaLanczos)
        XCTAssertTrue(result.upscaleYieldsToAtmos)
        let unavailable = options(tuning, supported: false)
        XCTAssertFalse(unavailable.upscalesFullHDVideo)
        XCTAssertFalse(unavailable.upscalesLowResolutionVideo)
        XCTAssertFalse(unavailable.upscaleYieldsToAtmos)
      }
    }
    let standard = options(.init(upscaling: true, preferAtmos: true))
    XCTAssertNotNil(standard.ewaLanczos)
    XCTAssertTrue(standard.upscaleYieldsToAtmos)
    XCTAssertFalse(options(.init(preferAtmos: true)).upscaleYieldsToAtmos)
    XCTAssertFalse(options(.init(upscaling: true)).upscaleYieldsToAtmos)
  }

  func testSharedIndicatorsRespectAccountCountAndEditablePlaybackSettings() {
    func marked(
      _ focus: SystemSettingsFocus, accounts: Int = 2, tmdbDetail: Bool = true, playback: Bool = true,
      upscale: Bool = true
    ) -> Bool {
      focus.showsSharedIndicator(
        accountCount: accounts, tmdbDetailSupported: tmdbDetail, playbackSupported: playback,
        upscaleSupported: upscale)
    }

    XCTAssertTrue(marked(.trialStreaming))
    XCTAssertFalse(marked(.trialStreaming, accounts: 1))
    for item: SystemSettingsFocus in [.upscaling, .upscaleMode, .preferAtmos, .readAhead, .fastStart, .discSearchButton,
      .dolbyVision, .nativeVideoFrameRecovery] {
      XCTAssertTrue(marked(item), "\(item) 的变更会影响所有账号")
      XCTAssertFalse(marked(item, accounts: 1))
    }
    for item: SystemSettingsFocus in [.upscaling, .upscaleMode, .preferAtmos] {
      XCTAssertFalse(marked(item, upscale: false), "设备不支持时只显示说明")
    }
    XCTAssertTrue(marked(.fastStart, upscale: false))
    XCTAssertTrue(marked(.dolbyVision, upscale: false))
    XCTAssertTrue(marked(.nativeVideoFrameRecovery, upscale: false))
    XCTAssertTrue(marked(.defaultOpenTMDBDetail))
    XCTAssertFalse(marked(.defaultOpenTMDBDetail, tmdbDetail: false), "服务器不支持时只显示版本说明")
    XCTAssertFalse(marked(.inAppPlayback, playback: false))
    XCTAssertTrue(marked(.inAppPlayback))
    XCTAssertFalse(marked(.subtitleMode))
    XCTAssertFalse(marked(.audioLanguage))
    XCTAssertFalse(marked(.skip(.intro)))
    XCTAssertFalse(marked(.skip(.credits)))
  }

  func testSettingsPersistAndReloadForTheNextLoad() {
    let defaults = UserDefaults.standard
    let key = "playbackTuning"
    let original = defaults.object(forKey: key)
    let previous = defaults.object(forKey: "upscalesFullHDVideo")
    defer {
      defaults.set(original, forKey: key)
      defaults.set(previous, forKey: "upscalesFullHDVideo")
    }
    defaults.removeObject(forKey: "upscalesFullHDVideo")
    defaults.set(["animation": "unknown", "fastStart": "no", "shareSourceBytes": false] as [String: Any], forKey: key)
    let model = SystemViewModel(apiService: APIService.isolatedTestingInstance())
    XCTAssertEqual(model.playbackTuning, PlaybackTuning())
    XCTAssertTrue(model.playbackTuning.fastStart)
    let initial = AetherPlayer.makeLoadOptions(
      payload: .init(media: .url(URL(string: "http://example.invalid/test")!)),
      preferences: TrackSelectionPolicy().loadPreferences(), matchContentEnabled: true)
    XCTAssertTrue(initial.vodStartsPromptly)
    XCTAssertTrue(initial.boundsResumedHeadFetch)
    XCTAssertTrue(initial.sharesSourceBytes, "过期的缓存偏好不能关闭同一次播放内的复用")
    model.playbackTuning.upscaling = true
    model.playbackTuning.animeMode = .soft
    model.playbackTuning.modelSize = .large
    model.playbackTuning.fastStart = false
    model.playbackTuning.preferAtmos = true
    XCTAssertEqual(PlaybackTuning.read(), model.playbackTuning)
    let result = AetherPlayer.makeLoadOptions(
      payload: .init(media: .url(URL(string: "http://example.invalid/test")!)),
      preferences: TrackSelectionPolicy().loadPreferences(), matchContentEnabled: true,
      upscaleSupported: true)
    XCTAssertNil(defaults.dictionary(forKey: key)?["shareSourceBytes"])
    XCTAssertFalse(result.vodStartsPromptly)
    XCTAssertFalse(result.boundsResumedHeadFetch)
    XCTAssertTrue(result.sharesSourceBytes)
    XCTAssertTrue(result.upscaleYieldsToAtmos)
    XCTAssertEqual(result.lineArt, .init(mode: .restoreSoft, size: .large))
    PlaybackTuning().save()
    model.reloadPlaybackSettings()
    XCTAssertEqual(model.playbackTuning, PlaybackTuning())
  }

  func testDiscReportDistinguishesIncompleteScansAndHidesUntrustedPaths() {
    let report = DiscScanReport(DiscPlaylistInventory(excluded: [
      .init(playlist: "00001.MPLS", reason: .tooShort),
      .init(playlist: "folder/secret.mpls", reason: .repeatedClipDecoy),
      .init(playlist: "00123.mpls", reason: .notScanned),
    ], scanStop: .fileLimit))
    XCTAssertEqual(report.stopReason, "播放列表数量超限")
    XCTAssertEqual(report.excluded.map(\.name), ["00001.MPLS", "非标准列表名", "00123.mpls"])
    XCTAssertEqual(report.excluded.map(\.reason), ["时长不足 10 秒", "大量重复片段", "未完成扫描"])
    XCTAssertNil(DiscScanReport(.init(excluded: [], scanStop: nil)).stopReason)
  }
}
