import AetherEngine
import Combine
import XCTest

@testable import MoviePilot_TV

/// 播放内容到引擎载入选项的映射，以及交给引擎日志遮盖的敏感值选择。
@MainActor
final class PlaybackPayloadTests: XCTestCase {
  private func url(_ string: String) throws -> URL {
    try XCTUnwrap(URL(string: string))
  }

  /// 载荷里的请求头、外挂字幕和语言偏好都要原样进 `LoadOptions`；同源继承规则靠 `headers` 的 nil / 空字典区分，不在这里改写。
  func testLoadOptionsMapPayloadToEngine() throws {
    let subtitleURL = try url("https://subs.example.com/e1.zh.srt")
    let inheritedSubtitleURL = try url("https://subs.example.com/e1.en.srt")
    let explicitlyNotInheritingURL = try url("https://subs.example.com/e1.ja.srt")
    let payload = PlaybackPayload(
      media: .url(try url("http://lan.playback-tests.local/Videos/m1/stream.mkv?api_key=k-456")),
      headers: ["Cookie": "MoviePilot=abc", "User-Agent": "MoviePilot-TV"],
      externalSubtitles: [
        ExternalSubtitle(
          url: subtitleURL, title: "简体中文", language: "zh-Hans", isForced: true, isHearingImpaired: true,
          isDefault: true, headers: ["Authorization": "Bearer t"], formatHint: "srt", serverStreamIndex: 3),
        ExternalSubtitle(url: inheritedSubtitleURL, language: "en", formatHint: "srt"),
        ExternalSubtitle(url: explicitlyNotInheritingURL, language: "ja", headers: [:], formatHint: "srt"),
      ])
    let preferences = LoadPreferences(audioLanguages: ["zh"], subtitleLanguages: ["en", "zh"])
    let options = AetherPlayer.makeLoadOptions(payload: payload, preferences: preferences, matchContentEnabled: true)

    XCTAssertEqual(options.httpHeaders, payload.headers)
    XCTAssertEqual(options.preferredAudioLanguages, ["zh"])
    XCTAssertEqual(options.preferredSubtitleLanguages, ["en", "zh"])
    XCTAssertEqual(options.externalSubtitles.count, 3)
    let track = try XCTUnwrap(options.externalSubtitles.first)
    XCTAssertEqual(track.url, subtitleURL)
    XCTAssertEqual(track.name, "简体中文")
    XCTAssertEqual(track.language, "zh-Hans")
    XCTAssertTrue(track.isForced)
    XCTAssertTrue(track.isHearingImpaired)
    XCTAssertTrue(track.isDefault)
    XCTAssertEqual(track.httpHeaders, ["Authorization": "Bearer t"])
    XCTAssertEqual(track.formatHint, "srt")
    XCTAssertNil(track.sourceStreamIndex, "服务器流序号只给上报用，不交给引擎")
    XCTAssertNil(
      options.externalSubtitles[1].httpHeaders, "headers 为 nil 表示同源时继承视频请求头，不能改写成空字典")
    XCTAssertEqual(
      options.externalSubtitles[2].httpHeaders, [:], "headers 为 [:] 表示明确不继承视频请求头，不能改写成 nil")
    XCTAssertFalse(options.skipsContainerAttachments, "播放中选择字幕自带样式时需要内嵌字体")
  }

  func testOnlyKnownFontIndependentEmbeddedSubtitlesSkipAttachments() throws {
    let url = try url("https://example.com/video.mkv")
    let streams = ["video", "audio", "subtitle"].enumerated().map {
      ServerStream(index: $0.offset, type: $0.element, isExternal: false)
    }
    func options(
      _ codec: String?, verifiedID: String? = "file", remote: Bool = false,
      extra: [ServerStream] = [], sidecars: [ExternalSubtitle] = []
    ) -> LoadOptions {
      let source = ServerMediaSource(
        id: "file", container: "MKV", isRemote: remote, streams: streams + extra,
        tracks: [ServerTrack(kind: .subtitle, serverStreamIndex: 2, position: 2, codec: codec)])
      return AetherPlayer.makeLoadOptions(
        payload: PlaybackPayload(media: .url(url, verifiedMediaSourceID: verifiedID), externalSubtitles: sidecars),
        preferences: .init(),
        matchContentEnabled: false, source: source, usesEmbeddedSubtitleStyle: true)
    }
    for codec in ["subrip", "PGSSUB", "dvd_subtitle", "webvtt"] {
      let value = options(codec)
      XCTAssertTrue(value.skipsContainerAttachments)
      XCTAssertFalse(value.readsContainerAttachmentsAtFirstFrame)
    }
    for codec in ["ass", "SSA", "other", "", nil] {
      let value = options(codec)
      XCTAssertFalse(value.skipsContainerAttachments)
      XCTAssertTrue(value.readsContainerAttachmentsAtFirstFrame)
    }
    for id in [nil, "different-file"] {
      let unknown = options("subrip", verifiedID: id)
      XCTAssertFalse(unknown.skipsContainerAttachments)
      XCTAssertTrue(unknown.readsContainerAttachmentsAtFirstFrame)
    }
    XCTAssertFalse(options("pgs", remote: true).skipsContainerAttachments)
    XCTAssertFalse(options("pgs", extra: [.init(index: 3, type: "subtitle", isExternal: false)]).skipsContainerAttachments)
    XCTAssertFalse(options("pgs", extra: [.init(index: nil, type: nil, isExternal: false)]).skipsContainerAttachments)
    XCTAssertFalse(options("pgs", sidecars: [
      ExternalSubtitle(url: url, formatHint: "ass", delivery: .download(id: "later"))
    ]).skipsContainerAttachments)
  }

  func testEmbyDroppedTrailingStreamPreservesFontsWithoutMovingTrackIDs() throws {
    let payload = PlaybackPayload(media: .url(try url("https://example.com/movie.mkv"), verifiedMediaSourceID: "main"))
    for tail in ["", ",null", ",42"] {
      let data = Data("""
        {"Id":"main","Container":"mkv","Protocol":"File","MediaStreams":[
          {"Type":"Video","Index":0,"Codec":"h264"},
          {"Type":"Audio","Index":1,"Codec":"aac"},
          {"Type":"Subtitle","Index":2,"Codec":"subrip"}\(tail)]}
        """.utf8)
      let source = try JSONDecoder().decode(EmbyMediaSource.self, from: data).serverSource()
      XCTAssertEqual(source.tracks.compactMap(\.serverStreamIndex), [1, 2])
      let options = AetherPlayer.makeLoadOptions(
        payload: payload, preferences: .init(), matchContentEnabled: false, source: source, usesEmbeddedSubtitleStyle: true)
      XCTAssertEqual(options.skipsContainerAttachments, tail.isEmpty, "不能凭剩下来的流连号推断尾部没有 ASS")
      XCTAssertEqual(options.readsContainerAttachmentsAtFirstFrame, !tail.isEmpty)
    }
  }

  private func mkvFixture(
    size: Int64? = 100_000_000, subtitle: String = "ass", verified: String? = "main",
    remote: Bool = false, link: Bool = false, sparse: Bool = false, range: PlaybackVersionPolicy.DynamicRange? = .sdr
  ) throws -> (PlaybackPayload, ServerMediaSource) {
    let payload = PlaybackPayload(media: .url(try url("https://example.com/stream.mkv"), verifiedMediaSourceID: verified))
    var source = ServerMediaSource(
      id: "main", container: "MKV", isRemote: remote, fileSize: size,
      streams: ["video", "audio", "subtitle", "attachment"].enumerated().map {
        .init(index: $0.offset, type: $0.element, isExternal: false)
      }, droppedMediaStreams: sparse, tracks: [
        .init(kind: .audio, serverStreamIndex: 1, position: 1, codec: "aac", channels: 2),
        .init(kind: .subtitle, serverStreamIndex: 2, position: 2, codec: subtitle),
      ], dynamicRange: range, video: .init(codec: "h264", width: 1280, height: 720))
    source.discHint.link = link
    return (payload, source)
  }

  private func mkvProbe(
    size: Int64? = 100_000_000, subtitle: String = "ass", fast: Bool = true, verified: String? = "main",
    remote: Bool = false, link: Bool = false, sparse: Bool = false, range: PlaybackVersionPolicy.DynamicRange? = .sdr,
    matching: Bool = false, airPlay: Bool = false
  ) throws -> PlaybackProbe? {
    let (payload, source) = try mkvFixture(size: size, subtitle: subtitle, verified: verified,
      remote: remote, link: link, sparse: sparse, range: range)
    var tuning = PlaybackTuning()
    tuning.fastStart = fast
    let options = AetherPlayer.makeLoadOptions(
      payload: payload, preferences: .init(), matchContentEnabled: matching, source: source, tuning: tuning)
    return PlaybackProbe(payload: payload, selection: .init(source: source), options: options, airPlayActive: airPlay)
  }

  func testFastProbeRequiresVerifiedLargeFileAndCheckableTracks() throws {
    XCTAssertNotNil(try mkvProbe())
    XCTAssertNil(try mkvProbe(size: nil))
    XCTAssertNil(try mkvProbe(size: 10_000_000))
    XCTAssertNil(try mkvProbe(subtitle: "hdmv_pgs_subtitle"))
    XCTAssertNil(try mkvProbe(fast: false))
    XCTAssertNil(try mkvProbe(verified: nil))
    XCTAssertNil(try mkvProbe(verified: "other"))
    XCTAssertNil(try mkvProbe(remote: true))
    XCTAssertNil(try mkvProbe(link: true))
    XCTAssertNil(try mkvProbe(sparse: true))
    XCTAssertNil(try mkvProbe(range: nil))
    XCTAssertNil(try mkvProbe(range: .hdr10))
    XCTAssertNil(try mkvProbe(range: .dolbyVision))
    XCTAssertNil(try mkvProbe(matching: true))
    XCTAssertNil(try mkvProbe(airPlay: true))
  }

  func testProbeFrameIsNotPublishedWhenFullOpenFailsAndMatchingKeepsAutostart() async throws {
    let (payload, source) = try mkvFixture()
    for matching in [false, true] {
      let signals = EngineSignalsStandIn()
      var calls: [LoadOptions] = []
      let player = AetherPlayer(signalsForTesting: signals.signals, matchContentEnabled: matching) { options in
        calls.append(options)
        if options.probesize != nil {
          signals.hasFirstFrame = true
          try await Task.sleep(for: .milliseconds(25))
        } else {
          throw URLError(.cannotConnectToHost)
        }
      }
      defer { player.stop() }
      var failed = false
      var showedFrame = false
      let observation = player.observe { event, _ in
        if case .failed = event { failed = true }
        if player.hasFirstFrame || player.firstFrameAt != nil { showedFrame = true }
      }
      defer { observation.cancel() }
      player.load(payload, startTime: nil, selection: .init(source: source))
      for _ in 0..<200 where !failed { try await Task.sleep(for: .milliseconds(10)) }
      XCTAssertTrue(failed)
      XCTAssertFalse(showedFrame)
      XCTAssertEqual(calls.map(\.autoplay), matching ? [true] : [false, true])
    }
  }

  func testFastProbeRestoresDefaultBudgetOnceForIncompleteMedia() async throws {
    let policy = try XCTUnwrap(mkvProbe())
    let media = try url("https://example.com/stream.mkv")
    for missing in ["none", "video", "size", "fps", "nonstandard", "duration", "audio", "channels", "rate", "selected", "subtitle", "header", "probe"] {
      var calls: [LoadOptions] = []
      try await policy.open(options: .init(), audioIndex: missing == "selected" ? 3 : 1, failure: { nil }, log: { _, _ in },
        sourceRate: { missing == "nonstandard" ? 20 : nil }) {
        calls.append($0)
        if missing == "probe" { return nil }
        return SourceProbe(url: media, durationSeconds: missing == "duration" ? 0 : 300, videoFormat: .sdr, videoCodecID: 27,
          videoCodecName: missing == "video" ? "hevc" : "h264", videoWidth: missing == "size" ? 0 : 1280,
          videoHeight: 720, videoFrameRate: ["fps", "nonstandard"].contains(missing) ? nil : 24,
          isDolbyVision: false, audioTracks: missing == "audio" ? [] : [
            .init(id: 1, name: "Main", codec: "aac", language: nil, channels: missing == "channels" ? 1 : 2,
              isDefault: true, sampleRate: missing == "rate" ? 0 : 48000)
          ], subtitleTracks: missing == "subtitle" ? [] : [
            .init(id: 2, name: "Sub", codec: "ass", language: nil, isDefault: false,
              assHeader: missing == "header" ? nil : "[Script Info]")
          ])
      }
      XCTAssertEqual(calls.count, ["none", "nonstandard"].contains(missing) ? 1 : 2, missing)
      XCTAssertEqual(calls.first?.probesize, 16 * 1024 * 1024)
      XCTAssertEqual(calls.first?.maxAnalyzeDuration, 10_000_000)
      if calls.count == 2 {
        XCTAssertNil(calls.last?.probesize)
        XCTAssertNil(calls.last?.maxAnalyzeDuration)
      }
    }
  }

  func testFastProbeOnlyRetriesAnUnresolvedDemuxProbe() async throws {
    let policy = try XCTUnwrap(mkvProbe())
    for kind: PlaybackErrorKind in [.sourceOpenFailed, .sourceRefused, .sourceRateLimited, .sourceCertificateRejected] {
      var count = 0
      let info = PlaybackErrorInfo(kind: kind, message: "", ffmpegErrorCode: -1)
      do {
        try await policy.open(options: .init(), audioIndex: nil, failure: { info }, log: { _, _ in }) { _ in
          count += 1
          throw URLError(.badServerResponse)
        }
        XCTFail("最后的错误需要交给原有恢复流程")
      } catch is URLError {}
      XCTAssertEqual(count, kind == .sourceOpenFailed ? 2 : 1)
    }
  }

  func testFastProbeUsesDefaultBudgetForNativeIncompleteOpenOnly() async throws {
    typealias NativeError = HLSVideoEngine.HLSVideoEngineError
    let policy = try XCTUnwrap(mkvProbe())
    let cases: [(NativeError, PlaybackErrorKind, Bool)] = [
      (.zeroDuration, .sourceOpenFailed, true), (.noVideoStream, .sourceOpenFailed, true),
      (.openFailed(reason: "Demuxer: stream info failed (Operation not permitted (-1))"), .sourceOpenFailed, true),
      (.openFailed(reason: "Demuxer: stream info failed (-1)"), .sourceOpenFailed, true),
      (.openFailed(reason: "Demuxer: open failed (Operation not permitted (-1))"), .sourceOpenFailed, false),
      (.openFailed(reason: "Demuxer: stream info failed (Input/output error (-5))"), .sourceOpenFailed, false),
      (.zeroDuration, .sourceRefused, false), (.zeroDuration, .sourceRateLimited, false),
    ]
    for (error, kind, retry) in cases {
      var calls: [LoadOptions] = []
      let info = PlaybackErrorInfo(kind: kind, message: "")
      do {
        try await policy.open(options: .init(), audioIndex: nil, failure: { info }, log: { _, _ in }) { options in
          calls.append(options)
          if options.probesize != nil { throw error }
          return nil
        }
        XCTAssertTrue(retry)
      } catch is NativeError {
        XCTAssertFalse(retry, "\(error)")
      }
      XCTAssertEqual(calls.count, retry ? 2 : 1)
      if retry {
        XCTAssertNil(calls.last?.probesize)
        XCTAssertNil(calls.last?.maxAnalyzeDuration)
      }
    }
  }

  func testItemHandoverUsesOneFullOpenEvenForEligibleMKV() async throws {
    let (payload, source) = try mkvFixture()
    let signals = EngineSignalsStandIn()
    var calls: [LoadOptions] = []
    let player = AetherPlayer(signalsForTesting: signals.signals, matchContentEnabled: false) { options in
      calls.append(options)
    }
    defer { player.stop() }
    player.load(payload, startTime: nil, selection: .init(source: source))
    for _ in 0..<200 where calls.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(calls.count, 2)
    XCTAssertNotNil(calls.first?.probesize)
    player.handOverForItemReplacement()
    calls.removeAll()
    player.load(payload, startTime: 60, selection: .init(source: source))
    for _ in 0..<200 where calls.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(calls.count, 1)
    XCTAssertNil(calls.first?.probesize)
    XCTAssertNil(calls.first?.maxAnalyzeDuration)
    XCTAssertEqual(calls.first?.autoplay, true)
  }

  func testNativeFrameDiagnosticsRequireOptInAndNeverEnableRecovery() throws {
    let key = PlaybackPreferences.nativeVideoFrameDiagnosticsKey
    let defaults = UserDefaults.standard
    let previous = defaults.object(forKey: key)
    defer { defaults.set(previous, forKey: key) }
    let payload = PlaybackPayload(media: .url(try url("https://example.com/video.mkv")))
    func options(recovery: Bool = false) -> LoadOptions {
      AetherPlayer.makeLoadOptions(payload: payload, preferences: .init(), matchContentEnabled: false,
        tuning: .init(nativeVideoFrameRecovery: recovery))
    }
    defaults.removeObject(forKey: key)
    XCTAssertFalse(options().nativeVideoFrameDiagnostics)
    XCTAssertTrue(options(recovery: true).nativeVideoFrameRecovery)
    XCTAssertFalse(options(recovery: true).nativeVideoFrameDiagnostics)
    defaults.set(true, forKey: key)
    XCTAssertTrue(options().nativeVideoFrameDiagnostics)
    XCTAssertFalse(options().nativeVideoFrameRecovery)
    XCTAssertTrue(options(recovery: true).nativeVideoFrameDiagnostics)
    XCTAssertTrue(options(recovery: true).nativeVideoFrameRecovery)
  }

  func testDeferredSubtitleStaysOutOfInitialEngineOptions() throws {
    let file = try url("https://host/api/v1/mediaserver/stream-subtitle?subtitle_id=movie.srt")
    let track = ExternalSubtitle(url: file, language: "zh", formatHint: "srt", delivery: .download(id: "movie.srt"))
    let payload = PlaybackPayload(media: .url(try url("https://host/movie.mkv")), externalSubtitles: [track])
    let options = AetherPlayer.makeLoadOptions(
      payload: payload, preferences: .init(subtitleLanguages: ["zh"]), matchContentEnabled: false)
    XCTAssertTrue(options.externalSubtitles.isEmpty)
    XCTAssertTrue(options.preferredSubtitleLanguages.isEmpty)
    XCTAssertEqual(track.menuTrack(at: 0).language, "zh")
  }

  /// 载荷只有地址：选项里与载荷有关的项都是空的，其余按显式参数设置（不读全局偏好，免得别的用例改过的设置影响判断）。
  func testLoadOptionsWithoutPayloadExtrasKeepNeutralDefaults() throws {
    let options = AetherPlayer.makeLoadOptions(
      payload: PlaybackPayload(media: .url(try url("http://lan.playback-tests.local/Videos/m1/stream.mkv"))),
      preferences: TrackSelectionPolicy().loadPreferences(), matchContentEnabled: false,
      losslessAudioPreference: false, tuning: .init())

    XCTAssertEqual(options.httpHeaders, [:])
    XCTAssertTrue(options.externalSubtitles.isEmpty)
    XCTAssertEqual(options.preferredAudioLanguages, [])
    XCTAssertEqual(options.preferredSubtitleLanguages, [], "起播后统一决定字幕，避免闪出错误轨道")
    XCTAssertFalse(options.skipsContainerAttachments)
    XCTAssertFalse(options.generatesBackgroundScrubPreviews)
    XCTAssertFalse(options.matchContentEnabled)
    XCTAssertFalse(options.upscalesFullHDVideo)
    XCTAssertFalse(options.upscalesLowResolutionVideo)
    XCTAssertEqual(options.audioBridgeMode, .surroundCompat)
  }

  func testSTRMRegistersEncodedAndDecodedPathsWithoutRegisteringRoot() throws {
    let source = try url("https://files.example.com/d/tok%2Ben/a%20b.mkv")
    let values = PlaybackEngineLog.secrets(in: .init(media: .url(source)), routeKind: .strmDirect)
    XCTAssertTrue(values.contains("/d/tok%2Ben/a%20b.mkv"))
    XCTAssertTrue(values.contains("/d/tok+en/a b.mkv"))
    for root in ["https://files.example.com/", "https://files.example.com"] {
      let payload = PlaybackPayload(media: .url(try url(root)))
      let secrets = PlaybackEngineLog.secrets(in: payload, routeKind: .strmDirect)
      XCTAssertTrue(secrets.contains(root))
      XCTAssertFalse(secrets.contains("/"))
    }
  }

  /// 日志遮盖只登记地址里的主机名和敏感 query、外挂字幕的同样内容，以及带凭据的请求头；普通请求头不登记。
  func testSecretsRegisterSensitiveHeadersAndSubtitleHostsOnly() throws {
    let payload = PlaybackPayload(
      media: .url(try url("http://emby.home.example/Videos/m1/stream?api_key=k-456&deviceid=dev-123")),
      headers: [
        "Authorization": "Bearer secret-token",
        "Cookie": "MoviePilot=jwt-value",
        "X-Api-Key": "api-key-value",
        "User-Agent": "MoviePilot-TV/1.0",
        "Referer": "http://referer.example/page",
      ],
      externalSubtitles: [
        ExternalSubtitle(
          url: try url("https://subs.example.com/e1.srt?token=sub-token"),
          headers: ["X-Emby-Token": "sub-header-token"]),
        // 与视频地址同一个主机名、同一个密钥值：用来验证登记时会去重。
        ExternalSubtitle(url: try url("http://emby.home.example/e1.srt?token=k-456")),
      ])
    let secrets = PlaybackEngineLog.secrets(in: payload, routeKind: .mediaServer)

    XCTAssertTrue(secrets.contains("emby.home.example"), "视频地址的主机名")
    XCTAssertTrue(secrets.contains("k-456"), "视频地址的密钥 query")
    XCTAssertTrue(secrets.contains("dev-123"), "视频地址的设备标识")
    XCTAssertTrue(secrets.contains("Bearer secret-token"))
    XCTAssertTrue(secrets.contains("MoviePilot=jwt-value"))
    XCTAssertTrue(secrets.contains("api-key-value"))
    XCTAssertTrue(secrets.contains("subs.example.com"), "外挂字幕的主机名")
    XCTAssertTrue(secrets.contains("sub-token"), "外挂字幕的密钥 query")
    XCTAssertTrue(secrets.contains("sub-header-token"), "外挂字幕的敏感请求头")

    XCTAssertFalse(secrets.contains("MoviePilot-TV/1.0"), "普通请求头不是密钥，不登记")
    XCTAssertFalse(secrets.contains("http://referer.example/page"), "普通请求头的地址不登记")
    XCTAssertEqual(secrets.filter { $0 == "emby.home.example" }.count, 1, "同一个主机名只登记一次")
    XCTAssertEqual(secrets.filter { $0 == "k-456" }.count, 1, "同一个密钥值只登记一次")
    XCTAssertEqual(Set(secrets).count, secrets.count, "重复的值只登记一次")
  }
}
