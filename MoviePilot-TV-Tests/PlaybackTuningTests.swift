import AetherEngine
import XCTest

@testable import MoviePilot_TV

@MainActor
final class PlaybackTuningTests: XCTestCase {
  private func options(
    _ tuning: PlaybackTuning, supported: Bool = true, upscale: Bool = false,
    url: URL = URL(string: "https://example.invalid/movie.mkv")!
  ) -> LoadOptions {
    AetherPlayer.makeLoadOptions(
      payload: PlaybackPayload(media: .url(url), headers: ["X-Test": "value"]),
      preferences: TrackSelectionPolicy().loadPreferences(), matchContentEnabled: false,
      upscalePreference: upscale, upscaleSupported: supported, losslessAudioPreference: true,
      tuning: tuning, trueHDSupported: supported)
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

  func testAnime4KModeAndSizeOverrideStandardUpscalingOnlyWhenAvailable() {
    let modes: [PlaybackTuning.Animation: LineArtSettings.Mode] = [
      .restore: .restore, .soft: .restoreSoft, .denoise: .denoise, .upscaleOnly: .upscaleOnly,
    ]
    let sizes: [PlaybackTuning.ModelSize: LineArtSettings.Size] = [.small: .small, .medium: .medium, .large: .large]
    for (mode, expectedMode) in modes {
      for (size, expectedSize) in sizes {
        let tuning = PlaybackTuning(animeMode: mode, modelSize: size, preferAtmos: true)
        let result = options(tuning, upscale: true)
        XCTAssertTrue(result.upscalesLowResolutionVideo)
        XCTAssertEqual(result.upscaleScaler, .lineArt)
        XCTAssertEqual(result.lineArt, .init(mode: expectedMode, size: expectedSize))
        XCTAssertNil(result.ewaLanczos)
        XCTAssertTrue(result.upscaleYieldsToAtmos)
        let unavailable = options(tuning, supported: false, upscale: true)
        XCTAssertFalse(unavailable.upscalesFullHDVideo)
        XCTAssertFalse(unavailable.upscalesLowResolutionVideo)
        XCTAssertFalse(unavailable.upscaleYieldsToAtmos)
      }
    }
    let standard = options(.init(preferAtmos: true), upscale: true)
    XCTAssertNotNil(standard.ewaLanczos)
    XCTAssertTrue(standard.upscaleYieldsToAtmos)
    XCTAssertFalse(options(.init(preferAtmos: true)).upscaleYieldsToAtmos)
    XCTAssertFalse(options(.init(), upscale: true).upscaleYieldsToAtmos)
  }

  func testTrueHDNeedsBothExplicitOptInAndEngineSupport() {
    for result in [options(.init()), options(.init(trueHD: true), supported: false)] {
      XCTAssertTrue(result.audioBitstreamPassthroughCodecs.isEmpty)
      XCTAssertFalse(result.audioBitstreamMediaClock)
      XCTAssertFalse(result.softwarePathHardwareDecode)
      XCTAssertEqual(result.audioBridgeMode, .lossless)
    }
    let active = options(.init(trueHD: true))
    XCTAssertEqual(active.audioBitstreamPassthroughCodecs, [.trueHD])
    XCTAssertTrue(active.audioBitstreamMediaClock)
    XCTAssertTrue(active.softwarePathHardwareDecode, "直通使影片走软件播放路径，即使没有开启超分也应优先使用硬解")
    #if targetEnvironment(simulator)
    XCTAssertFalse(AetherPlayer.supportsTrueHD)
    #endif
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

    for item: SystemSettingsFocus in [.anime4K, .preferAtmos, .fastStart, .trueHD] {
      XCTAssertTrue(marked(item), "\(item) 的变更会影响所有账号")
      XCTAssertFalse(marked(item, accounts: 1))
    }
    for item: SystemSettingsFocus in [.upscalesFullHDVideo, .anime4K, .preferAtmos] {
      XCTAssertFalse(marked(item, upscale: false), "设备不支持时只显示说明")
    }
    XCTAssertTrue(marked(.fastStart, upscale: false))
    XCTAssertTrue(marked(.trueHD, upscale: false))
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
    defer { defaults.set(original, forKey: key) }
    defaults.set(["animation": "unknown", "trueHD": "yes", "shareSourceBytes": false] as [String: Any], forKey: key)
    let model = SystemViewModel(apiService: APIService.isolatedTestingInstance())
    XCTAssertEqual(model.playbackTuning, PlaybackTuning())
    XCTAssertTrue(model.playbackTuning.fastStart)
    let initial = AetherPlayer.makeLoadOptions(
      payload: .init(media: .url(URL(string: "http://example.invalid/test")!)),
      preferences: TrackSelectionPolicy().loadPreferences(), matchContentEnabled: true)
    XCTAssertTrue(initial.vodStartsPromptly)
    XCTAssertTrue(initial.boundsResumedHeadFetch)
    XCTAssertTrue(initial.sharesSourceBytes, "过期的缓存偏好不能关闭同一次播放内的复用")
    model.playbackTuning.animeMode = .soft
    model.playbackTuning.modelSize = .large
    model.playbackTuning.fastStart = false
    model.playbackTuning.preferAtmos = true
    model.playbackTuning.trueHD = true
    XCTAssertEqual(PlaybackTuning.read(), model.playbackTuning)
    let result = AetherPlayer.makeLoadOptions(
      payload: .init(media: .url(URL(string: "http://example.invalid/test")!)),
      preferences: TrackSelectionPolicy().loadPreferences(), matchContentEnabled: true,
      upscaleSupported: true, trueHDSupported: false)
    XCTAssertNil(defaults.dictionary(forKey: key)?["shareSourceBytes"])
    XCTAssertFalse(result.vodStartsPromptly)
    XCTAssertFalse(result.boundsResumedHeadFetch)
    XCTAssertTrue(result.sharesSourceBytes)
    XCTAssertTrue(result.upscaleYieldsToAtmos)
    XCTAssertEqual(result.lineArt, .init(mode: .restoreSoft, size: .large))
    XCTAssertFalse(result.audioBitstreamMediaClock)
    XCTAssertFalse(result.softwarePathHardwareDecode)
    let direct = AetherPlayer.makeLoadOptions(
      payload: .init(media: .url(URL(string: "http://example.invalid/test")!)),
      preferences: TrackSelectionPolicy().loadPreferences(), matchContentEnabled: true,
      upscaleSupported: false, trueHDSupported: true)
    XCTAssertEqual(direct.audioBitstreamPassthroughCodecs, [.trueHD])
    XCTAssertTrue(direct.softwarePathHardwareDecode)
    XCTAssertFalse(direct.upscalesLowResolutionVideo)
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
