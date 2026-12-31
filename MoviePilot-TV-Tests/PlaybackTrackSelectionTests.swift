import class AetherEngine.AetherEngine
import XCTest

@testable import MoviePilot_TV

@MainActor
final class PlaybackTrackSelectionTests: XCTestCase {
  private func source(_ json: String) throws -> ServerMediaSource {
    try JSONDecoder().decode(EmbyMediaSource.self, from: Data(json.utf8)).serverSource()
  }

  // Emby 实测形状：内嵌流 0–4 连续编号，外挂字幕续在最后（流 5）；地址和凭据已省略。
  // 同一用例末尾的 DVB 字幕用的是合成响应，不依赖样本。
  func testEmbeddedThenSidecarRoundTrip() throws {
    let source = try source(#"""
      {"Id":"v","Container":"mkv","DefaultAudioStreamIndex":1,"DefaultSubtitleStreamIndex":3,"MediaStreams":[
        {"Type":"Video","Index":0,"Codec":"h264"},
        {"Type":"Audio","Index":1,"Codec":"aac","Language":"chi","Title":"国语 2.0","IsDefault":true},
        {"Type":"Audio","Index":2,"Codec":"aac","Language":"jpn","Title":"日语 2.0"},
        {"Type":"Subtitle","Index":3,"Codec":"subrip","Language":"chi","Title":"简体中文","IsDefault":true},
        {"Type":"Subtitle","Index":4,"Codec":"ass","Language":"eng","Title":"English Forced","IsForced":true},
        {"Type":"Subtitle","Index":5,"Codec":"srt","Language":"en","IsExternal":true,"DeliveryUrl":"/en.srt"}]}
      """#)
    let external = AetherEngine.externalSubtitleTrackIDBase
    let map = PlaybackTrackIndexMap(
      source: source, external: [ExternalSubtitle(url: URL(fileURLWithPath: "/en.srt"), serverStreamIndex: 5)],
      audio: [PlayerTrack(id: 1, language: "zho", codec: "aac"), PlayerTrack(id: 2, language: "ja", codec: "aac")],
      subtitles: [
        PlayerTrack(id: 3, language: "zh-CN", codec: "srt"),
        PlayerTrack(id: 4, language: "en", codec: "ass", isForced: true),
        PlayerTrack(id: external, language: "en", codec: "subrip", isExternal: true),
      ])
    for (index, kind, id) in [(1, ServerTrack.Kind.audio, 1), (2, .audio, 2), (3, .subtitle, 3),
      (4, .subtitle, 4), (5, .subtitle, external)] {
      XCTAssertEqual(map.playerID(index, kind: kind), id)
      XCTAssertEqual(map.serverIndex(id, kind: kind), index)
    }
    XCTAssertNil(map.playerID(1, kind: .subtitle))
    XCTAssertNil(map.serverIndex(external, kind: .audio))

    let dvbSource = try self.source(#"""
      {"Id":"d","Container":"ts","MediaStreams":[
        {"Type":"Subtitle","Index":2,"Codec":"dvbsub","Language":"chi"}]}
      """#)
    let dvbMap = PlaybackTrackIndexMap(
      source: dvbSource, external: [], audio: [],
      subtitles: [PlayerTrack(id: 2, language: "zho", codec: "dvb_subtitle")])
    XCTAssertEqual(dvbMap.playerID(2, kind: .subtitle), 2)
    XCTAssertEqual(dvbMap.serverIndex(2, kind: .subtitle), 2)
  }

  func testUniqueCandidateRequiresCompatibleMetadataButAllowsMissingFields() throws {
    let source = try source(#"""
      {"Id":"v","Container":"mkv","DefaultSubtitleStreamIndex":3,"MediaStreams":[
        {"Type":"Audio","Index":1,"Codec":"aac","Language":"eng","Channels":6},
        {"Type":"Subtitle","Index":3,"Codec":"subrip","Language":"eng","Title":"Full",
         "IsForced":false,"IsHearingImpaired":false}]}
      """#)
    let stereo = PlayerTrack(id: 1, language: "en", codec: "aac", channels: 2)
    for subtitle in [
      PlayerTrack(id: 3, title: "Foreign", language: "en", codec: "srt"),
      PlayerTrack(id: 3, title: "Full", language: "en", codec: "srt", isForced: true),
      PlayerTrack(id: 3, title: "Full", language: "en", codec: "srt", isHearingImpaired: true),
    ] {
      let map = PlaybackTrackIndexMap(source: source, external: [], audio: [stereo], subtitles: [subtitle])
      XCTAssertNil(map.playerID(1, kind: .audio))
      XCTAssertNil(map.serverIndex(1, kind: .audio))
      XCTAssertNil(map.playerID(3, kind: .subtitle))
      XCTAssertNil(map.serverIndex(3, kind: .subtitle))
      XCTAssertNil(TrackSelectionPolicy(source: source).subtitleDecision(tracks: [subtitle], map: map).id)
    }
    let sparse = try self.source(#"""
      {"Id":"s","Container":"mkv","MediaStreams":[
        {"Type":"Audio","Index":1,"Codec":"aac","Language":"eng"},
        {"Type":"Subtitle","Index":3,"Codec":"srt","Language":"eng"}]}
      """#)
    let actual = PlayerTrack(id: 3, title: "Foreign", language: "en", codec: "srt", isForced: true, isHearingImpaired: true)
    let map = PlaybackTrackIndexMap(source: sparse, external: [], audio: [stereo], subtitles: [actual])
    XCTAssertEqual(map.serverIndex(1, kind: .audio), 1)
    XCTAssertEqual(map.serverIndex(3, kind: .subtitle), 3)
  }

  func testMismatchedAndAmbiguousIndicesAreNotGuessed() throws {
    let source = try source(#"""
      {"Id":"v","Container":"mkv","DefaultAudioStreamIndex":1,"MediaStreams":[
        {"Type":"Audio","Index":1,"Codec":"aac","Language":"en","Title":"main"},
        {"Type":"Audio","Index":2,"Codec":"aac","Language":"en","Title":"other"},
        {"Type":"Subtitle","Index":4,"Codec":"pgssub","Language":"de"}]}
      """#)
    let audio = [PlayerTrack(id: 1, title: "other", language: "eng", codec: "AAC"),
                 PlayerTrack(id: 7, title: "main", language: "en", codec: "aac")]
    let map = PlaybackTrackIndexMap(source: source, external: [], audio: audio, subtitles: [
      PlayerTrack(id: 4, language: "en", codec: "pgssub"),
      PlayerTrack(id: 5, language: "deu", codec: "hdmv_pgs_subtitle"),
    ])
    XCTAssertEqual(map.playerID(1, kind: .audio), 7)
    XCTAssertEqual(map.serverIndex(1, kind: .audio), 2)
    XCTAssertEqual(map.playerID(4, kind: .subtitle), 5)
    XCTAssertNil(map.serverIndex(4, kind: .subtitle))
    let policy = TrackSelectionPolicy(source: source)
    XCTAssertEqual(policy.loadPreferences().audioSourceStreamIndex, 1)
    XCTAssertEqual(policy.audioDecision(tracks: audio, map: map, selected: 1), 7)
    let ambiguous = PlaybackTrackIndexMap(
      source: source, external: [],
      audio: [1, 2].map { PlayerTrack(id: $0, title: "main", language: "en", codec: "aac") }, subtitles: [])
    XCTAssertNil(ambiguous.playerID(1, kind: .audio))
    XCTAssertNil(ambiguous.serverIndex(2, kind: .audio))
    XCTAssertNil(ambiguous.playerID(4, kind: .subtitle))
    let noServer = PlaybackTrackIndexMap(source: ServerMediaSource(id: "v", container: nil), external: [],
      audio: audio, subtitles: [])
    XCTAssertNil(noServer.serverIndex(1, kind: .audio))
  }

  func testAudioPriorityAcrossMemoryPreferenceServerAndFile() {
    let japanese = PlayerTrack(id: 2, language: "jpn", codec: "aac")
    let commentary = PlayerTrack(id: 3, language: "eng", codec: "opus", isCommentary: true)
    let memories: [(TrackFeatures?, Int?)] = [
      (TrackFeatures(commentary), 3),
      (TrackFeatures(PlayerTrack(id: 8, language: "en", codec: "ac3")), 1),
      (TrackFeatures(PlayerTrack(id: 6, language: "ko", codec: "aac")), nil),
      (nil, nil),
    ]
    let preferences: [(TrackSettings.Audio, Int?)] = [(.english, 1), (.french, nil), (.automatic, nil)]
    for (memory, remembered) in memories {
      for (preference, preferred) in preferences {
        for server in [2, 88, nil] {
          for hasDefault in [false, true] {
            let english = PlayerTrack(id: 1, language: "eng", codec: "aac", isDefault: hasDefault)
            let tracks = [commentary, english, japanese]
            let source = ServerMediaSource(id: "v", container: "mkv", tracks: [
              ServerTrack(kind: .audio, serverStreamIndex: 2, position: 1, codec: "aac", language: "ja")
            ], defaultAudioStreamIndex: server)
            let map = PlaybackTrackIndexMap(source: source, external: [], audio: tracks, subtitles: [])
            let policy = TrackSelectionPolicy(source: source, settings: .init(audio: preference),
              memory: TrackMemory(audio: memory))
            let before = policy.loadPreferences()
            XCTAssertEqual(before.subtitleLanguages, [])
            XCTAssertEqual(before.audioLanguages, [memory?.language, preference.language].compactMap { $0 })
            XCTAssertEqual(
              before.audioSourceStreamIndex, server == 2 ? 2 : nil,
              "服务器音轨全标了语言且都不命中首选时，起播前直接传服务器默认轨避免多一次重建")
            let fallback = server == 2 ? 2 : (hasDefault ? 1 : 3)
            XCTAssertEqual(policy.audioDecision(tracks: tracks, map: map, selected: 3), remembered ?? preferred ?? fallback)
          }
        }
      }
    }
  }

  func testDiscWithoutDefaultAudioFallsBackToOriginalLanguage() {
    func languages(
      _ source: ServerMediaSource?, _ original: String?, preference: TrackSettings.Audio = .automatic,
      memory: String? = nil
    ) -> [String] {
      let remembered = memory.map { TrackFeatures(PlayerTrack(id: 9, language: $0, codec: "ac3")) }
      return TrackSelectionPolicy(
        source: source, settings: .init(audio: preference), memory: TrackMemory(audio: remembered),
        originalLanguage: original
      ).loadPreferences().audioLanguages
    }
    let iso = ServerMediaSource(id: "v", container: "iso")
    XCTAssertEqual(languages(iso, "en"), ["en"])
    XCTAssertEqual(languages(iso, "zh"), ["zh", "yue"])
    XCTAssertEqual(languages(iso, "cn"), ["yue", "zh"], "TMDB 的 cn 是粤语，盘里只标中文时也要选中")
    XCTAssertEqual(languages(iso, nil), [], "不知道原始语言时仍由引擎选")
    XCTAssertEqual(languages(nil, "ja"), ["ja"], "光盘副标题同样没有默认音轨")
    XCTAssertEqual(languages(iso, "ja", preference: .english, memory: "deu"), ["de", "en", "ja"], "记忆和首选语言在前")

    let mkv = ServerMediaSource(id: "v", container: "mkv")
    XCTAssertEqual(languages(mkv, "zh"), [], "文件可能自带默认标记")
    let analyzed = ServerMediaSource(id: "v", container: "bluray", tracks: [
      ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "dts", language: "ger")
    ], defaultAudioStreamIndex: 1)
    XCTAssertEqual(languages(analyzed, "zh"), [], "服务器给了默认音轨")

    // 载入后没有更可靠的依据，保留引擎按语言选中的那条，不再换轨。
    let tracks = [
      PlayerTrack(id: 1, language: "deu", codec: "eac3"), PlayerTrack(id: 2, language: "zho", codec: "truehd"),
    ]
    let policy = TrackSelectionPolicy(source: iso, originalLanguage: "zh")
    XCTAssertEqual(policy.audioDecision(tracks: tracks, map: .init(), selected: nil), 2)
    XCTAssertEqual(policy.audioDecision(tracks: tracks, map: .init(), selected: 2), 2)
    let cantonese = tracks + [PlayerTrack(id: 3, language: "yue", codec: "ac3")]
    var preview = TrackSelectionPolicy(source: iso, originalLanguage: "cn")
    XCTAssertEqual(preview.audioDecision(tracks: cantonese, map: .init(), selected: nil), 3)
    preview.settings.audio = .mandarin
    XCTAssertEqual(preview.audioDecision(tracks: cantonese, map: .init(), selected: nil), 2)
    preview.memory.audio = TrackFeatures(tracks[0])
    XCTAssertEqual(preview.audioDecision(tracks: cantonese, map: .init(), selected: nil), 1)
    let server = TrackSelectionPolicy(source: analyzed, originalLanguage: "zh", hasDiscImageRoute: true)
    XCTAssertEqual(server.loadPreferences().audioLanguages, [])
    XCTAssertEqual(server.loadPreferences().audioSourceStreamIndex, 1)
  }

  func testDiscOriginalAudioKeepsEngineQualityChoiceWithinLanguage() {
    let disc = ServerMediaSource(id: "iso", container: "iso", tracks: [
      ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "ac3", language: "chi", title: "国语"),
      ServerTrack(kind: .audio, serverStreamIndex: 2, position: 2, codec: "ac3", language: "chi", title: "粤语"),
      ServerTrack(kind: .audio, serverStreamIndex: 3, position: 3, codec: "truehd", language: "chi", title: "粤语"),
    ])
    let policy = TrackSelectionPolicy(source: disc, originalLanguage: "cn")
    let tracks = disc.tracks.enumerated().map { PlayerTrack($0.element, id: $0.offset + 1) }
    XCTAssertNil(policy.loadPreferences().audioSourceStreamIndex, "同语言多轨时由引擎选音质")
    XCTAssertEqual(policy.audioDecision(tracks: tracks, map: .init(), selected: 3), 3)
    XCTAssertEqual(policy.audioDecision(tracks: tracks, map: .init(), selected: 1), 2)
    let marked = PlayerTrack(id: 4, language: "eng", codec: "ac3", isDefault: true)
    XCTAssertEqual(policy.audioDecision(tracks: tracks + [marked], map: .init(), selected: 3), 4)
    let mandarin = TrackSelectionPolicy(source: disc, originalLanguage: "zh")
    let regional = PlayerTrack(id: 5, language: "zh-CN", codec: "truehd")
    XCTAssertEqual(mandarin.audioDecision(tracks: tracks + [regional], map: .init(), selected: 5), 5)
  }

  func testDiscPreviewMatchesTwoLetterOriginalToThreeLetterTrack() {
    let source = ServerMediaSource(id: "v", container: "iso")
    let tracks = [
      PlayerTrack(id: 1, language: "ger", codec: "ac3"),
      PlayerTrack(id: 2, language: "por", codec: "ac3"),
      PlayerTrack(id: 3, language: "hin", codec: "ac3"),
    ]
    for (language, expected) in [("pt", 2), ("hi", 3)] {
      let policy = TrackSelectionPolicy(source: source, originalLanguage: language)
      XCTAssertEqual(policy.audioDecision(tracks: tracks, map: .init(), selected: nil), expected)
      XCTAssertEqual(policy.loadPreferences().audioLanguages, [language])
    }
  }

  func testDiscPreviewMatchesBibliographicAndTerminologicalLanguageCodes() {
    let source = ServerMediaSource(id: "iso", container: "iso")
    for (language, bibliographic, terminological) in [
      ("nl", "dut", "nld"), ("cs", "cze", "ces"), ("mi", "mao", "mri"), ("el", "gre", "ell"),
      ("fa", "per", "fas"), ("ms", "may", "msa"), ("ro", "rum", "ron"), ("sk", "slo", "slk"),
      ("is", "ice", "isl"), ("sq", "alb", "sqi"), ("hy", "arm", "hye"), ("eu", "baq", "eus"),
      ("my", "bur", "mya"), ("ka", "geo", "kat"), ("mk", "mac", "mkd"), ("bo", "tib", "bod"),
      ("cy", "wel", "cym"), ("zh", "chi", "zho"), ("fr", "fre", "fra"), ("de", "ger", "deu"),
    ] {
      let policy = TrackSelectionPolicy(source: source, originalLanguage: language)
      let tracks = [
        PlayerTrack(id: 1, language: "eng", codec: "aac"),
        PlayerTrack(id: 2, language: terminological, codec: "aac", isCommentary: true),
        PlayerTrack(id: 3, language: bibliographic, codec: "aac"),
      ]
      XCTAssertEqual(policy.audioDecision(tracks: tracks, map: .init(), selected: nil), 3, language)
      XCTAssertEqual(policy.audioDecision(tracks: Array(tracks.prefix(2)), map: .init(), selected: nil), 2, language)
    }
  }

  func testDiscOriginalLanguageIgnoresPlaceholdersAndUnrelatedDefaultFlags() {
    let source = ServerMediaSource(id: "iso", container: "iso", tracks: [
      ServerTrack(kind: .subtitle, serverStreamIndex: 1, position: 1, isDefault: true),
      ServerTrack(kind: .audio, serverStreamIndex: 2, position: 2, isDefault: true, isExternal: true),
    ])
    for original in ["", "  ", " und ", "XX"] {
      let policy = TrackSelectionPolicy(source: source, originalLanguage: original)
      XCTAssertEqual(policy.loadPreferences().audioLanguages, [])
    }
    let policy = TrackSelectionPolicy(source: source, originalLanguage: " CN ")
    XCTAssertEqual(policy.loadPreferences().audioLanguages, ["yue", "zh"])
    let tracks = [PlayerTrack(id: 1, language: "de", codec: "aac", isDefault: true, isExternal: true),
                  PlayerTrack(id: 2, language: "yue", codec: "aac")]
    XCTAssertEqual(policy.audioDecision(tracks: tracks, map: .init(), selected: nil), 2)
  }

  func testDiscDefaultFlagChecksTrackIdentityBeforeKeepingACandidate() {
    let main = PlayerTrack(id: 1, language: "nld", codec: "aac")
    let commentary = PlayerTrack(id: 2, language: "nld", codec: "aac", isCommentary: true)
    let tracks = [main, commentary]
    let source = ServerMediaSource(id: "iso", container: "iso", tracks: [
      ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "aac", language: "dut"),
      ServerTrack(kind: .audio, serverStreamIndex: 2, position: 2, codec: "aac", language: "dut", isDefault: true),
    ])
    let policy = TrackSelectionPolicy(source: source, originalLanguage: "en")
    let map = PlaybackTrackIndexMap(source: source, external: [], audio: tracks, subtitles: [])
    XCTAssertEqual(policy.loadPreferences().audioSourceStreamIndex, 2)
    XCTAssertNil(map.playerID(2, kind: .audio))
    XCTAssertEqual(policy.audioDecision(tracks: tracks, map: map, selected: 2), 1, "候选编号误中解说时回到主轨")

    let other = PlayerTrack(id: 2, language: "en", codec: "aac")
    for index in [2, nil] {
      let disc = ServerMediaSource(id: "iso", container: "iso", tracks: [
        ServerTrack(kind: .audio, serverStreamIndex: index, position: 1, codec: "aac", language: "dut", isDefault: true)
      ])
      let policy = TrackSelectionPolicy(source: disc, originalLanguage: "en")
      let map = PlaybackTrackIndexMap(source: disc, external: [], audio: [main, other], subtitles: [])
      XCTAssertEqual(policy.loadPreferences().audioLanguages, [])
      XCTAssertEqual(map.serverIndex(1, kind: .audio), index)
      XCTAssertEqual(policy.audioDecision(tracks: [main, other], map: map, selected: 2), 1)
    }
  }

  func testAudioMemoryUsesCurrentFileIndexAndPrefersMainTrack() {
    let remembered = PlayerTrack(id: 71, title: "日语", language: "jpn", codec: "aac")
    let source = ServerMediaSource(id: "v", container: "mkv", tracks: [
      ServerTrack(kind: .audio, serverStreamIndex: 2, position: 1, codec: "aac", language: "ja", title: "日语")
    ], defaultAudioStreamIndex: 1)
    let policy = TrackSelectionPolicy(source: source, settings: .init(audio: .english),
      memory: .init(audio: TrackFeatures(remembered)))
    XCTAssertEqual(policy.loadPreferences().audioSourceStreamIndex, 2)
    XCTAssertEqual(policy.loadPreferences().audioLanguages, ["ja", "en"])
    let tracks = [
      PlayerTrack(id: 1, language: "ja", codec: "aac", isDefault: true, isVisualImpaired: true),
      PlayerTrack(id: 2, language: "ja", codec: "aac"),
    ]
    XCTAssertEqual(policy.audioDecision(tracks: tracks, map: .init(), selected: 1), 2)

    // 记忆了带标题的解说轨或引擎标成 zh-CN 而服务器标成 chi 的音轨时，起播前按服务器可比字段唯一命中。
    let commentary = PlayerTrack(id: 5, title: "导演解说", language: "eng", codec: "aac", isCommentary: true)
    let commentarySource = ServerMediaSource(id: "v", container: "mkv", tracks: [
      ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "aac", language: "eng", title: "原声"),
      ServerTrack(kind: .audio, serverStreamIndex: 2, position: 2, codec: "aac", language: "eng", title: "导演解说"),
    ])
    XCTAssertEqual(
      TrackSelectionPolicy(source: commentarySource, memory: .init(audio: TrackFeatures(commentary)))
        .loadPreferences().audioSourceStreamIndex, 2)
    let ambiguousCommentarySource = ServerMediaSource(id: "v", container: "mkv", tracks: [
      ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "aac", language: "eng"),
      ServerTrack(kind: .audio, serverStreamIndex: 2, position: 2, codec: "aac", language: "eng"),
    ])
    let untitledCommentary = PlayerTrack(id: 5, language: "eng", codec: "aac", isCommentary: true)
    XCTAssertNil(
      TrackSelectionPolicy(source: ambiguousCommentarySource, memory: .init(audio: TrackFeatures(untitledCommentary)))
        .loadPreferences().audioSourceStreamIndex, "服务器无法区分的两条无标题同语轨不猜起播编号")

    let zhCN = PlayerTrack(id: 9, language: "zh-CN", codec: "aac")
    let chiSource = ServerMediaSource(id: "v", container: "mkv", tracks: [
      ServerTrack(kind: .audio, serverStreamIndex: 3, position: 1, codec: "aac", language: "chi")
    ])
    XCTAssertEqual(
      TrackSelectionPolicy(source: chiSource, memory: .init(audio: TrackFeatures(zhCN)))
        .loadPreferences().audioSourceStreamIndex, 3)
  }

  func testEquallySuitableAudioDoesNotTriggerRebuild() {
    let tracks = [
      PlayerTrack(id: 1, language: "eng", codec: "aac", isDefault: true),
      PlayerTrack(id: 2, language: "eng", codec: "truehd"),
    ]
    let policy = TrackSelectionPolicy(settings: .init(audio: .english))
    XCTAssertEqual(policy.audioDecision(tracks: tracks, map: .init(), selected: 2), 2)
  }

  func testSubtitlePriorityAcrossModesAndDefaults() {
    let preferred = PlayerTrack(id: 1, language: "chi", codec: "srt")
    let remembered = PlayerTrack(id: 3, language: "ja", codec: "ass")
    let memories: [(TrackMemory.Subtitle?, Int?)] = [
      (.off, -1), (.track(TrackFeatures(remembered)), 3),
      (.track(TrackFeatures(PlayerTrack(id: 7, language: "jpn", codec: "srt"))), 3),
      (.track(TrackFeatures(PlayerTrack(id: 9, language: "fr", codec: "ass"))), nil), (nil, nil),
    ]
    for (memory, expected) in memories {
      for mode in TrackSettings.Mode.allCases {
        for hasLanguage in [true, false] {
          for server in [-1, 3, 99, nil] {
            for hasDefault in [true, false] {
              let file = PlayerTrack(id: 2, language: "en", codec: "srt", isDefault: hasDefault)
              let tracks = (hasLanguage ? [preferred] : []) + [file, remembered]
              let source = ServerMediaSource(id: "v", container: "mkv", tracks: [
                ServerTrack(kind: .subtitle, serverStreamIndex: 3, position: 0, codec: "ass", language: "jpn")
              ], defaultSubtitleStreamIndex: server)
              let map = PlaybackTrackIndexMap(source: source, external: [], audio: [], subtitles: tracks)
              let policy = TrackSelectionPolicy(source: source, settings: .init(mode: mode), memory: .init(subtitle: memory))
              let fallback = server == -1 ? -1 : (server == 3 ? 3 : (hasDefault ? 2 : -1))
              let wanted = expected ?? (mode == .on ? (hasLanguage ? 1 : fallback) : -1)
              let decision = policy.subtitleDecision(tracks: tracks, map: map)
              XCTAssertEqual(decision.id ?? -1, wanted)
              XCTAssertEqual(decision.mode, wanted == -1 ? .off : .on)
            }
          }
        }
      }
    }
  }

  func testForcedOnlyAndLanguageAliases() {
    let full = PlayerTrack(id: 4, language: "zho", codec: "pgssub")
    let forced = PlayerTrack(id: 5, language: "zh-Hans", codec: "srt", isForced: true)
    let text = PlayerTrack(id: 6, language: "zh-CN", codec: "subrip")
    let other = PlayerTrack(id: 7, language: "eng", codec: "dvdsub")
    let policy = TrackSelectionPolicy(settings: .init(mode: .forcedOnly))
    XCTAssertEqual(policy.subtitleDecision(tracks: [full, text, forced], map: .init()),
      .init(id: 5, mode: .forcedOnly))
    XCTAssertEqual(policy.subtitleDecision(tracks: [other, full, text], map: .init()),
      .init(id: 4, mode: .forcedOnly, filterImages: true))
    XCTAssertEqual(policy.subtitleDecision(tracks: [other, text], map: .init()), .off)
    let traditional = PlayerTrack(id: 9, language: "zh-TW", codec: "ass")
    let choices = [traditional, full, text]
    XCTAssertEqual(TrackSelectionPolicy().subtitleDecision(tracks: choices, map: .init()).id, 6)
    XCTAssertEqual(TrackSelectionPolicy(settings: .init(subtitle: .traditional))
      .subtitleDecision(tracks: choices, map: .init()).id, 9)
    let cantonese = PlayerTrack(id: 10, title: "粤语", language: "chi", codec: "aac")
    XCTAssertEqual(TrackSelectionPolicy(settings: .init(audio: .cantonese))
      .audioDecision(tracks: [full, cantonese], map: .init(), selected: 4), 10)
    let englishAudio = PlayerTrack(id: 15, language: "eng", codec: "aac", isDefault: true)
    XCTAssertEqual(
      TrackSelectionPolicy(settings: .init(audio: .mandarin))
        .audioDecision(tracks: [englishAudio, cantonese], map: .init(), selected: 15), 15,
      "音轨首选国语时仍不能选到粤语轨")
    // 字幕设置不含单独粤语项：无普通简/繁中文字幕时，标题标为粤语的字幕可作中文首选兜底；有普通中文字幕时优先普通中文。
    let cantoneseSub = PlayerTrack(id: 16, title: "粤语 繁体", language: "chi", codec: "srt")
    let englishSub = PlayerTrack(id: 17, language: "eng", codec: "srt", isDefault: true)
    XCTAssertEqual(
      TrackSelectionPolicy(settings: .init(subtitle: .traditional, mode: .on))
        .subtitleDecision(tracks: [englishSub, cantoneseSub], map: .init()).id, 16)
    XCTAssertEqual(
      TrackSelectionPolicy(settings: .init(subtitle: .simplified, mode: .on))
        .subtitleDecision(tracks: [englishSub, cantoneseSub], map: .init()).id, 16)
    XCTAssertEqual(
      TrackSelectionPolicy(settings: .init(subtitle: .traditional, mode: .on))
        .subtitleDecision(tracks: [cantoneseSub, traditional], map: .init()).id, 9,
      "常规繁体中文字幕应优先于粤语字幕")
    XCTAssertEqual(
      TrackSelectionPolicy(settings: .init(subtitle: .simplified, mode: .on))
        .subtitleDecision(tracks: [cantoneseSub, text], map: .init()).id, 6,
      "常规简体中文字幕应优先于粤语字幕")
    let cantoneseForced = PlayerTrack(id: 18, title: "粵語", language: "zh-HK", codec: "srt", isForced: true)
    XCTAssertEqual(
      TrackSelectionPolicy(settings: .init(subtitle: .traditional, mode: .forcedOnly))
        .subtitleDecision(tracks: [englishSub, cantoneseForced], map: .init()),
      .init(id: 18, mode: .forcedOnly))
    // 「开」模式下，哪怕强制轨字形更精确（zh-Hans），同语族的完整字幕轨（chi / zh-Hant）也优先于强制轨。
    let genericChineseFull = PlayerTrack(id: 11, language: "chi", codec: "srt")
    XCTAssertEqual(
      TrackSelectionPolicy(settings: .init(subtitle: .simplified, mode: .on))
        .subtitleDecision(tracks: [forced, genericChineseFull], map: .init()).id, 11)
    XCTAssertEqual(
      TrackSelectionPolicy(settings: .init(subtitle: .simplified, mode: .on))
        .subtitleDecision(tracks: [forced, traditional], map: .init()).id, 9)

    // 「仅强制」找不到首选语言的强制轨时，若片源只有唯一一条未标语言的强制轨，应选中它；有多条则不猜，落回完整位图轨。
    let untaggedForced = PlayerTrack(id: 12, language: "und", codec: "srt", isForced: true)
    let secondUntaggedForced = PlayerTrack(id: 13, language: nil, codec: "ass", isForced: true)
    let foreignForced = PlayerTrack(id: 14, language: "fra", codec: "srt", isForced: true)
    XCTAssertEqual(
      policy.subtitleDecision(tracks: [full, text, untaggedForced], map: .init()),
      .init(id: 12, mode: .forcedOnly))
    XCTAssertEqual(
      policy.subtitleDecision(tracks: [untaggedForced, forced], map: .init()),
      .init(id: 5, mode: .forcedOnly), "首选语言的强制轨优先于无语言强制轨")
    XCTAssertEqual(
      policy.subtitleDecision(tracks: [full, untaggedForced, secondUntaggedForced], map: .init()),
      .init(id: 4, mode: .forcedOnly, filterImages: true), "多条无语言强制轨不猜测，退回首选语言的完整图片轨")
    XCTAssertEqual(
      policy.subtitleDecision(tracks: [text, foreignForced], map: .init()),
      .off, "明确标成其他语言的强制轨不能当作无语言强制轨")
  }

  func testLoadPreferencesPreselectsServerDefaultOnlyWhenAllServerAudioLanguagesMiss() {
    let tagged = ServerMediaSource(id: "v", container: "mkv", tracks: [
      ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "aac", language: "eng", isDefault: true),
      ServerTrack(kind: .audio, serverStreamIndex: 2, position: 2, codec: "aac", language: "jpn"),
    ], defaultAudioStreamIndex: 2)
    XCTAssertEqual(
      TrackSelectionPolicy(source: tagged, settings: .init(audio: .french)).loadPreferences().audioSourceStreamIndex, 2)
    XCTAssertNil(
      TrackSelectionPolicy(source: tagged, settings: .init(audio: .english)).loadPreferences().audioSourceStreamIndex,
      "服务器音轨存在首选语言时不传默认轨，交给引擎按语言选")

    let hasUntagged = ServerMediaSource(id: "v", container: "mkv", tracks: [
      ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "aac", language: "eng", isDefault: true),
      ServerTrack(kind: .audio, serverStreamIndex: 2, position: 2, codec: "aac", language: "und"),
    ], defaultAudioStreamIndex: 2)
    XCTAssertNil(
      TrackSelectionPolicy(source: hasUntagged, settings: .init(audio: .french)).loadPreferences().audioSourceStreamIndex,
      "存在未标语言的音轨时不提前跳到服务器默认轨")

    let chinese = ServerMediaSource(id: "v", container: "mkv", tracks: [
      ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "aac", language: "zh-CN"),
      ServerTrack(kind: .audio, serverStreamIndex: 2, position: 2, codec: "aac", language: "eng"),
    ], defaultAudioStreamIndex: 2)
    XCTAssertNil(
      TrackSelectionPolicy(source: chinese, settings: .init(audio: .mandarin)).loadPreferences().audioSourceStreamIndex,
      "zh 与 zh-CN 属于同一中文族，不能误判成无匹配而跳到英语默认轨")
  }

  func testChannelsDistinguishSameLanguageTracksAndKeepLegacyMemoryDecodable() throws {
    let source = ServerMediaSource(id: "v", container: "mkv", tracks: [
      ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "aac", language: "chi", channels: 2, isDefault: true),
      ServerTrack(kind: .audio, serverStreamIndex: 2, position: 2, codec: "aac", language: "chi", channels: 6),
    ], defaultAudioStreamIndex: 1)
    let stereo = PlayerTrack(id: 1, language: "zh", codec: "aac", isDefault: true, channels: 2)
    let surround = PlayerTrack(id: 2, language: "zh", codec: "aac", channels: 6)
    let map = PlaybackTrackIndexMap(source: source, external: [], audio: [stereo, surround], subtitles: [])
    XCTAssertEqual(map.playerID(1, kind: .audio), 1)
    XCTAssertEqual(map.playerID(2, kind: .audio), 2)
    XCTAssertEqual(map.serverIndex(2, kind: .audio), 2)

    let policy = TrackSelectionPolicy(source: source, memory: .init(audio: TrackFeatures(surround)))
    XCTAssertEqual(policy.loadPreferences().audioSourceStreamIndex, 2, "同语言同编码无标题时按声道数预选 5.1")
    XCTAssertEqual(policy.audioDecision(tracks: [stereo, surround], map: map, selected: 1), 2)

    // 兼容旧版本未写 channels 字段的持久化记忆：仍能正常解码并按语言兜底选轨。
    let legacyJSON = #"""
      {"language":"ja","codec":"aac","forced":false,"hearingImpaired":false,"commentary":false,"visualImpaired":false}
      """#
    let legacy = try JSONDecoder().decode(TrackFeatures.self, from: Data(legacyJSON.utf8))
    XCTAssertNil(legacy.channels)
    let japanese = PlayerTrack(id: 3, language: "jpn", codec: "aac", channels: 2)
    XCTAssertEqual(
      TrackSelectionPolicy(memory: .init(audio: legacy)).audioDecision(tracks: [stereo, japanese], map: .init(), selected: 1),
      3)
  }

  func testAmbiguousMetadataKeepsPreselectedServerDefaultAudioWithoutRollback() {
    let source = ServerMediaSource(id: "v", container: "mkv", tracks: [
      ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "aac", language: "eng", channels: 2, isDefault: true),
      ServerTrack(kind: .audio, serverStreamIndex: 2, position: 2, codec: "aac", language: "eng", channels: 2),
    ], defaultAudioStreamIndex: 2)
    let first = PlayerTrack(id: 1, language: "eng", codec: "aac", isDefault: true, channels: 2)
    let second = PlayerTrack(id: 2, language: "eng", codec: "aac", channels: 2)
    let map = PlaybackTrackIndexMap(source: source, external: [], audio: [first, second], subtitles: [])
    XCTAssertNil(map.playerID(2, kind: .audio), "特征完全相同时不上报猜测的序号")
    XCTAssertNil(map.serverIndex(2, kind: .audio))

    let policy = TrackSelectionPolicy(source: source)
    XCTAssertEqual(policy.loadPreferences().audioSourceStreamIndex, 2)
    XCTAssertEqual(
      policy.audioDecision(tracks: [first, second], map: map, selected: 2), 2,
      "起播已按服务器默认候选选中且特征兼容，不能撤回文件默认轨触发重建")

    // 反例：候选编号撞到不同语言音轨（附件空洞）时不能采纳。
    let mismatched = ServerMediaSource(id: "v", container: "mkv", tracks: [
      ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "aac", language: "eng", channels: 2, isDefault: true),
      ServerTrack(kind: .audio, serverStreamIndex: 2, position: 2, codec: "aac", language: "jpn", channels: 2),
    ], defaultAudioStreamIndex: 2)
    XCTAssertEqual(
      TrackSelectionPolicy(source: mismatched).audioDecision(tracks: [first, second], map: .init(), selected: 2), 1,
      "服务器默认轨特征与当前选中轨不兼容时，必须退回文件默认")

    // 反例：候选编号误撞到同语言同编码的解说 / 口述影像轨时，有正片主轨就不能采纳。
    let commentary = PlayerTrack(id: 2, language: "eng", codec: "aac", isCommentary: true, channels: 2)
    XCTAssertEqual(
      policy.audioDecision(tracks: [first, commentary], map: .init(), selected: 2), 1,
      "服务器不提供解说标记，候选撞到解说轨时不能压过文件默认正片轨")
    let firstCommentary = PlayerTrack(id: 1, language: "eng", codec: "aac", isDefault: true, isCommentary: true, channels: 2)
    XCTAssertEqual(
      policy.audioDecision(tracks: [firstCommentary, commentary], map: .init(), selected: 2), 2,
      "全员都是辅助轨时照常保留预选的服务器默认候选")

    // 反例：起播前并未预选服务器默认候选（例如有未标语言音轨导致未传显式编号）时，不能把引擎选中当成服务器默认核验通过。
    let withUntagged = ServerMediaSource(id: "v", container: "mkv", tracks: [
      ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "aac", language: "eng", channels: 2, isDefault: true),
      ServerTrack(kind: .audio, serverStreamIndex: 2, position: 2, codec: "aac", language: "eng", channels: 2),
      ServerTrack(kind: .audio, serverStreamIndex: 3, position: 3, codec: "aac", language: nil, channels: 2),
    ], defaultAudioStreamIndex: 2)
    let japanesePolicy = TrackSelectionPolicy(source: withUntagged, settings: .init(audio: .japanese))
    XCTAssertNil(japanesePolicy.loadPreferences().audioSourceStreamIndex)
    XCTAssertEqual(
      japanesePolicy.audioDecision(tracks: [first, second], map: .init(), selected: 2), 1,
      "未向引擎预选服务器默认候选时，不能绕过映射直接接受 selected")
  }

  func testDuplicateTracksRestoreOnlyWithinAnUnchangedFeatureGroup() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = TrackMemoryStore(profile: "a", defaults: defaults)
    let native = TrackMemoryStore.Key.server(name: "emby", type: "tv", id: "s")
    let work = TrackMemoryStore.Key.tmdb(TMDBRef(type: "tv", id: 100))
    let pg = [3, 7].map { PlayerTrack(id: $0, language: "chi", codec: "pgssub") }
    let dts = [1, 2].map { PlayerTrack(id: $0, language: "chi", codec: "dca", channels: 6) }
    store.remember(.subtitle(pg[1]), for: native, tracks: pg)
    store.remember(.audio(dts[1]), for: native, tracks: dts)
    let memory = TrackMemoryStore(profile: "a", defaults: defaults).memory(for: work, serverKey: native)
    let policy = TrackSelectionPolicy(memory: memory)
    let other = PlayerTrack(id: 3, language: "en", codec: "pgs")
    let subtitles = [8, 10, 13].map { PlayerTrack(id: $0, language: "zh", codec: "hdmv_pgs_subtitle") }
    let audio = [4, 6, 8].map { PlayerTrack(id: $0, language: "zho", codec: "dts", channels: 6) }
    XCTAssertEqual(policy.subtitleDecision(tracks: [subtitles[0], other, subtitles[1]], map: .init()).id, 10)
    XCTAssertEqual(policy.audioDecision(tracks: [audio[0], audio[1]], map: .init(), selected: 4), 6)
    XCTAssertNil(policy.loadPreferences().audioSourceStreamIndex, "不能把组内序号当成文件流编号")
    XCTAssertEqual(policy.subtitleDecision(tracks: subtitles, map: .init()).id, 8, "同特征数量变了，回退语言")
    XCTAssertEqual(policy.audioDecision(tracks: audio, map: .init(), selected: 4), 4)
    XCTAssertEqual(policy.subtitleDecision(tracks: [subtitles[2]], map: .init()).id, 13, "唯一命中仍有效")
    XCTAssertEqual(policy.subtitleDecision(tracks: pg, map: .init(), excluding: [7]).id, 3)
    let legacy = TrackMemory(audio: memory.audio, subtitle: memory.subtitle)
    let old = try JSONDecoder().decode(TrackMemory.self, from: JSONEncoder().encode(legacy))
    XCTAssertEqual(TrackSelectionPolicy(memory: old).subtitleDecision(tracks: pg, map: .init()).id, 3)

    store.remember(.subtitle(nil), for: work)
    XCTAssertNil(store.memory(for: native).subtitleOrdinal)
    XCTAssertEqual(store.memory(for: work).subtitle, .off)
    XCTAssertEqual(store.memory(for: work).audioOrdinal, memory.audioOrdinal)
    store.remember(.audio(audio[0]), for: native, tracks: [audio[0]])
    XCTAssertNil(store.memory(for: work).audioOrdinal)
  }

  func testFailedSidecarDoesNotShiftRememberedOrdinal() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = TrackMemoryStore(profile: "a", defaults: defaults)
    let key = TrackMemoryStore.Key.tmdb(TMDBRef(type: "movie", id: 1))
    let tracks = [10, 11, 12].map { PlayerTrack(id: $0, language: "chi", codec: "srt", isExternal: true) }
    store.remember(.subtitle(tracks[1]), for: key, tracks: Array(tracks.prefix(2)))
    let policy = TrackSelectionPolicy(memory: store.memory(for: key))
    XCTAssertEqual(policy.subtitleDecision(tracks: tracks, map: .init(), excluding: [10]).id, 11,
      "完整列表是三条，排除失败项后不能当成原来两条的第二条")
    let embedded = PlayerTrack(id: 9, language: "zh", codec: "subrip")
    XCTAssertEqual(policy.subtitleDecision(tracks: [tracks[0], embedded], map: .init()).id, 10,
      "原先记住的外挂位置不能直接套到内嵌轨")
  }

  func testSidecarChangesDoNotInvalidateEmbeddedOrdinalMemory() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = TrackMemoryStore(profile: "a", defaults: defaults)
    let key = TrackMemoryStore.Key.tmdb(TMDBRef(type: "movie", id: 2))
    let embedded = [1, 2].map { PlayerTrack(id: $0, language: "chi", codec: "pgssub") }
    let external = [10, 11].map { PlayerTrack(id: $0, language: "chi", codec: "pgssub", isExternal: true) }

    store.remember(.subtitle(embedded[1]), for: key, tracks: embedded + [external[0]])
    let embeddedPolicy = TrackSelectionPolicy(memory: store.memory(for: key))
    XCTAssertEqual(embeddedPolicy.subtitleDecision(tracks: embedded, map: .init()).id, 2,
      "删掉外挂字幕后，内嵌同特征轨的组内位置记忆仍应生效")
    XCTAssertEqual(embeddedPolicy.subtitleDecision(tracks: embedded + external, map: .init()).id, 2,
      "新增外挂字幕后，内嵌同特征轨的组内位置记忆仍应生效")

    store.remember(.subtitle(external[0]), for: key, tracks: [embedded[0], external[0]])
    let externalPolicy = TrackSelectionPolicy(memory: store.memory(for: key))
    XCTAssertEqual(externalPolicy.subtitleDecision(tracks: [embedded[0], external[0]], map: .init()).id, 10,
      "内嵌与外挂各一条同特征时仍应恢复所选外挂轨")
    XCTAssertEqual(externalPolicy.subtitleDecision(tracks: embedded + [external[0]], map: .init()).id, 10,
      "内嵌轨数量变化不影响唯一同特征外挂轨恢复")
    XCTAssertEqual(externalPolicy.subtitleDecision(tracks: [embedded[0], external[0]], map: .init(), excluding: [10]).id, 1,
      "记住的外挂轨加载失败后回退到内嵌同语轨")
  }

  func testServerAliasesMergeExistingChoicesAndDetachWhenWorkChanges() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = TrackMemoryStore(profile: "a", defaults: defaults, limit: 2)
    let native = TrackMemoryStore.Key.server(name: "one", type: "movie", id: "7")
    let another = TrackMemoryStore.Key.server(name: "two", type: "movie", id: "7")
    let movie = TrackMemoryStore.Key.tmdb(TMDBRef(type: "movie", id: 1))
    let corrected = TrackMemoryStore.Key.tmdb(TMDBRef(type: "movie", id: 2))
    let audio = PlayerTrack(id: 1, language: "ja", codec: "aac")
    store.remember(.audio(audio), for: native)
    store.remember(.subtitle(nil), for: movie)
    let expected = TrackMemory(audio: TrackFeatures(audio), subtitle: .off)
    XCTAssertEqual(store.memory(for: movie, serverKey: native), expected)
    XCTAssertEqual(store.memory(for: another), .init())
    XCTAssertEqual(store.memory(for: movie, serverKey: another), expected)
    XCTAssertEqual(TrackMemoryStore(profile: "b", defaults: defaults).memory(for: native), .init())

    let reopened = TrackMemoryStore(profile: "a", defaults: defaults, limit: 2)
    XCTAssertEqual(reopened.memory(for: native), expected)
    XCTAssertEqual(reopened.memory(for: corrected, serverKey: native), .init())
    XCTAssertEqual(reopened.memory(for: native), .init(), "重新刮削不能串用原作品的选轨")
    XCTAssertEqual(reopened.memory(for: another), expected)
    reopened.remember(.subtitle(nil), for: corrected, serverKey: native)
    reopened.remember(.audio(audio), for: native)
    XCTAssertEqual(reopened.memory(for: corrected), expected)
    reopened.remember(.subtitle(nil), for: .tmdb(TMDBRef(type: "movie", id: 3)))
    XCTAssertEqual(reopened.memory(for: another), .init(), "淘汰作品时同时清掉别名")
    reopened.clear()
    XCTAssertEqual(reopened.memory(for: native), .init())
  }

  func testAccountAndWorkIsolationPersistenceAndLRU() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let a = TrackMemoryStore(profile: "a", defaults: defaults, limit: 2)
    let b = TrackMemoryStore(profile: "b", defaults: defaults)
    let none = TrackMemoryStore(profile: nil, defaults: defaults)
    let tv = TrackMemoryStore.Identity(item: .init(id: "ep", kind: .episode, externalIDs: ["tmdb": "8"],
      seriesID: "series"), server: "a", workTMDBID: 1)?.key
    let movie = TrackMemoryStore.Identity(item: .init(id: "movie", kind: .movie, externalIDs: ["tmdb": "1"]),
      server: "b", workTMDBID: nil)?.key
    let local = TrackMemoryStore.Identity(item: .init(id: "movie", kind: .movie), server: "a", workTMDBID: nil)?.key
    XCTAssertEqual(tv, .tmdb(TMDBRef(type: "tv", id: 1)))
    XCTAssertEqual(movie, .tmdb(TMDBRef(type: "movie", id: 1)))
    XCTAssertEqual(local, .server(name: "a", type: "movie", id: "movie"))
    XCTAssertNil(TrackMemoryStore.Identity(item: .init(id: "ep", kind: .episode, externalIDs: ["tmdb":"8"]),
      server: "a", workTMDBID: nil))
    let audio = PlayerTrack(id: 2, title: "口述", language: "eng", codec: "aac", isVisualImpaired: true)
    a.settings = TrackSettings(audio: .english, subtitle: .japanese, mode: .off)
    a.remember(.subtitle(nil), for: tv)
    a.remember(.audio(audio), for: tv)
    a.remember(.subtitle(nil), for: movie)
    let reopened = TrackMemoryStore(profile: "a", defaults: defaults, limit: 2)
    XCTAssertEqual(reopened.settings, a.settings)
    XCTAssertEqual(reopened.memory(for: tv), TrackMemory(audio: TrackFeatures(audio), subtitle: .off))
    XCTAssertNil(b.memory(for: tv).subtitle)
    XCTAssertEqual(b.settings, TrackSettings())
    reopened.remember(.audio(audio), for: local)
    XCTAssertNil(a.memory(for: movie).subtitle)
    XCTAssertNotNil(a.memory(for: tv).audio)
    XCTAssertNotNil(a.memory(for: local).audio)
    b.remember(.audio(audio), for: local)
    a.clear()
    XCTAssertEqual(a.memory(for: local), .init())
    XCTAssertEqual(a.settings.mode, .off)
    XCTAssertNotNil(b.memory(for: local).audio)
    none.remember(.audio(audio), for: local)
    none.settings = a.settings
    XCTAssertEqual(none.settings, .init())
    XCTAssertEqual(none.memory(for: local), .init())
  }
}
