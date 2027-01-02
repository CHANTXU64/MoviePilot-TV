import Combine
import SwiftUI
import XCTest

@testable import MoviePilot_TV

/// 单集面板里的视频、音频、字幕：显示什么、默认选中哪条，以及改选后交给起播的内容。
@MainActor
final class EpisodeFileSelectionTests: XCTestCase {
  private typealias Info = PlaybackMediaInfo

  private func source(_ json: String) throws -> ServerMediaSource {
    try JSONDecoder().decode(EmbyMediaSource.self, from: Data(json.utf8)).serverSource()
  }

  /// 内嵌两条音轨、三条字幕，外加一条外挂字幕；轨道信息取自 Emby 的真实回包。
  private func remux(id: String = "a", name: String = "剧名 - REMUX") throws -> ServerMediaSource {
    try source(#"""
      {"Id":"\#(id)","Name":"\#(name)","Container":"mkv","Size":8409906852,"DefaultAudioStreamIndex":1,"MediaStreams":[
        {"Type":"Video","Index":0,"Codec":"hevc","Profile":"Main 10","BitRate":25300000,"BitDepth":10,
         "RealFrameRate":23.976025,"AverageFrameRate":23.976025,"Width":3840,"Height":2160,"IsInterlaced":false,
         "ExtendedVideoType":"Hdr10"},
        {"Type":"Audio","Index":1,"Codec":"truehd","Profile":"Dolby TrueHD + Dolby Atmos","Language":"eng",
         "Title":"Surround 7.1","ChannelLayout":"7.1","Channels":8,"BitRate":4600000,"IsDefault":true},
        {"Type":"Audio","Index":2,"Codec":"aac","Profile":"LC","Language":"chi","Title":"国语","ChannelLayout":"stereo",
         "Channels":2,"BitRate":192000},
        {"Type":"Subtitle","Index":3,"Codec":"ass","Language":"chi","Title":"简体中字","IsDefault":true},
        {"Type":"Subtitle","Index":4,"Codec":"PGSSUB","Language":"chi"},
        {"Type":"Subtitle","Index":5,"Codec":"subrip","Language":"eng","Title":"SDH","IsHearingImpaired":true},
        {"Type":"Subtitle","Index":6,"Codec":"srt","Language":"jpn","IsExternal":true,"IsForced":true,"DeliveryUrl":"/ja.srt"}]}
      """#)
  }

  private func selection(
    _ sources: [ServerMediaSource], settings: TrackSettings = .init(), memory: TrackMemory = .init()
  ) -> EpisodeFileSelection {
    EpisodeFileSelection(EpisodeFileDetails(
      file: ServerFileRef(server: "emby", itemID: "e1"), sources: sources, defaultChoice: .init(index: 0, role: .regular, reason: .serverOrder),
      settings: settings, memory: memory))
  }

  func testDiscChineseTrackTitlesDistinguishOriginalAudioBeforeAndAfterLoad() throws {
    let disc = try source(#"""
      {"Id":"iso","Container":"iso","MediaStreams":[
        {"Type":"Video","Index":0,"Codec":"h264"},
        {"Type":"Audio","Index":1,"Codec":"aac","Language":"chi","Title":"国语"},
        {"Type":"Audio","Index":2,"Codec":"aac","Language":"chi","Title":"粵語"}]}
      """#)
    let tracks = [
      PlayerTrack(id: 1, title: "国语", language: "chi", codec: "aac"),
      PlayerTrack(id: 2, title: "粵語", language: "chi", codec: "aac"),
    ]
    let map = PlaybackTrackIndexMap(source: disc, external: [], audio: tracks, subtitles: [])
    for (language, expected) in [("cn", 2), ("zh", 1)] {
      let panel = EpisodeFileSelection(EpisodeFileDetails(
        file: .init(server: "emby", itemID: "e1"), sources: [disc],
        defaultChoice: .init(index: 0, role: .regular, reason: .serverOrder),
        settings: .init(), memory: .init(), originalLanguage: language))
      XCTAssertEqual(panel.audio?.serverStreamIndex, expected)
      XCTAssertNil(panel.pick)
      let policy = TrackSelectionPolicy(source: disc, originalLanguage: language)
      XCTAssertEqual(policy.loadPreferences().audioSourceStreamIndex, Int32(expected))
      XCTAssertEqual(policy.audioDecision(tracks: tracks, map: map, selected: 3 - expected), expected)
      let local = TrackSelectionPolicy(originalLanguage: language)
      XCTAssertEqual(local.audioDecision(tracks: tracks, map: .init(), selected: 3 - expected), expected)
    }
    var preferred = TrackSelectionPolicy(source: disc, settings: .init(audio: .mandarin), originalLanguage: "cn")
    XCTAssertNil(preferred.loadPreferences().audioSourceStreamIndex)
    XCTAssertEqual(preferred.audioDecision(tracks: tracks, map: map, selected: 2), 1)
    preferred.settings.audio = .automatic
    preferred.requested.audio = disc.tracks.first
    XCTAssertEqual(preferred.loadPreferences().audioSourceStreamIndex, 1)
    XCTAssertEqual(preferred.audioDecision(tracks: tracks, map: map, selected: 2), 1)
  }

  func testDiscDefaultFlagWithoutUserIndexWinsOverOriginalLanguage() throws {
    let disc = try source(#"""
      {"Id":"iso","Container":"iso","MediaStreams":[
        {"Type":"Video","Index":0,"Codec":"h264"},
        {"Type":"Audio","Index":1,"Codec":"aac","Language":"chi"},
        {"Type":"Audio","Index":2,"Codec":"aac","Language":"ger","IsDefault":true}]}
      """#)
    let panel = EpisodeFileSelection(EpisodeFileDetails(
      file: .init(server: "emby", itemID: "e1"), sources: [disc],
      defaultChoice: .init(index: 0, role: .regular, reason: .serverOrder),
      settings: .init(), memory: .init(), originalLanguage: "zh"))
    XCTAssertNil(disc.defaultAudioStreamIndex)
    XCTAssertEqual(panel.audio?.serverStreamIndex, 2)
    var policy = TrackSelectionPolicy(source: disc, originalLanguage: "zh")
    XCTAssertEqual(policy.loadPreferences().audioLanguages, [])
    XCTAssertEqual(policy.loadPreferences().audioSourceStreamIndex, 2)
    for hasFlag in [true, false] {
      let tracks = [
        PlayerTrack(id: 1, language: "zh", codec: "aac"),
        PlayerTrack(id: 2, language: "de", codec: "aac", isDefault: hasFlag),
      ]
      let map = PlaybackTrackIndexMap(source: disc, external: [], audio: tracks, subtitles: [])
      XCTAssertEqual(policy.audioDecision(tracks: tracks, map: map, selected: 2), 2)
      XCTAssertEqual(policy.audioDecision(tracks: tracks, map: map, selected: 1), 2)
    }
    policy.settings.audio = .mandarin
    XCTAssertEqual(policy.loadPreferences().audioLanguages, ["zh"])
    XCTAssertNil(policy.loadPreferences().audioSourceStreamIndex)
  }

  // MARK: 文字

  func testInvalidFrameRateAndBitDepthAndDuplicateTracks() throws {
    let media = try source(#"""
      {"Id":"a","Container":"mkv","MediaStreams":[
        {"Type":"Video","Codec":"hevc","AverageFrameRate":0,"RealFrameRate":24,"BitDepth":0},
        {"Type":"Audio","Index":1,"Codec":"dca","Profile":"dts:x"},
        {"Type":"Audio","Index":1,"Codec":"aac"}]}
      """#)
    let detail = try XCTUnwrap(Info.versionDetail(media))
    XCTAssertTrue(detail.contains("24 帧/秒"))
    XCTAssertFalse(detail.contains("0 bit"))
    XCTAssertTrue(Info.trackDetail(try XCTUnwrap(media.tracks.first))?.contains("DTS:X") == true)
    XCTAssertTrue(EpisodeFileSection.options(for: media.tracks).isEmpty)
  }

  func testPanelRequestKeepsTrackChoiceAcrossProgressRefresh() {
    let destination = PlaybackServer.Destination()
    func request(_ time: Double, episode: Int = 1, instance: String? = nil) -> EpisodePanelFile.Request {
      var item = ServerMediaItem(id: "e1", kind: .episode, seasonNumber: 1, episodeNumber: episode, seriesID: "s1")
      item.episodeListingReadAt = Date(timeIntervalSince1970: time)
      let file = EpisodeFileCandidate(id: .init(server: "mp", itemID: item.id), destination: destination, series: 100,
                                      episode: 11, item: item, coverage: [], match: nil, remembered: false,
                                      presentedInstance: instance)
      return .init(episode: 11, candidate: file, availability: .playable(server: "mp"))
    }
    XCTAssertEqual(request(1), request(2))
    XCTAssertEqual(request(1, instance: "old"), request(2, instance: "old"))
    XCTAssertNotEqual(request(1, instance: "old"), request(2))
    XCTAssertNotEqual(request(1), request(2, instance: "new"))
    var retry = request(1)
    retry.retry = 1
    XCTAssertNotEqual(request(1), retry, "主动重新核对后文件读取失败也能重试")
    XCTAssertNotEqual(request(1), request(2, episode: 2))
  }

  func testDetailsReadVideoAudioAndSubtitleParametersFromTheServer() throws {
    let source = try remux()
    XCTAssertEqual(
      Info.versionDetail(source), "HDR10 · HEVC 10 bit · 3840 × 2160 · 23.976 帧/秒 · 25.3 Mbps · 7.83 GB")
    XCTAssertEqual(Info.versionDetail(source, isBrief: true), "HDR10 · HEVC 10 bit · 7.83 GB")
    XCTAssertEqual(source.tracks.map(Info.trackDetail), [
      "英语 · TrueHD 全景声 · 7.1 声道 · 4.6 Mbps", "中文 · AAC · 立体声 · 192 kbps",
      "中文 · ASS", "PGS", "英语 · SRT · 听障", "SRT · 强制 · 外挂",
    ])
    XCTAssertEqual(EpisodeFileSection.options(for: selection([source]).subtitleTracks).map(\.title), [
      "简体中字", "中文", "SDH", "日语",
    ])
  }

  func testMissingParametersAreLeftOut() throws {
    let unanalyzed = try source(#"{"Id":"a","Container":"strm","MediaStreams":[]}"#)
    XCTAssertNil(unanalyzed.video)
    XCTAssertNil(Info.versionDetail(unanalyzed))
    let sparse = try source(#"""
      {"Id":"a","Container":"mkv","MediaStreams":[
        {"Type":"Video","Codec":"h264","Width":1920,"IsInterlaced":true,"BitRate":"坏的"},{"Type":"Audio","Index":1}]}
      """#)
    XCTAssertEqual(Info.versionDetail(sparse), "H.264 · 隔行扫描", "只有宽度时不写尺寸")
    XCTAssertNil(Info.trackDetail(sparse.tracks[0]))
  }

  // MARK: 默认选中

  func testCurrentTracksFollowSettingsAndMemory() throws {
    let source = try remux()
    let automatic = selection([source])
    XCTAssertEqual(automatic.audio?.serverStreamIndex, 1, "没有语言要求时用服务器的默认音轨")
    XCTAssertEqual(automatic.subtitle, .track("subtitle:3"))
    XCTAssertNil(automatic.pick, "没改过就不交给起播")

    XCTAssertEqual(selection([source], settings: .init(audio: .mandarin, mode: .off)).audio?.serverStreamIndex, 2)
    XCTAssertEqual(selection([source], settings: .init(mode: .off)).subtitle, .off)

    let memory = TrackMemory(audio: TrackFeatures(source.tracks[1]), subtitle: .track(TrackFeatures(source.tracks[4])))
    let remembered = selection([source], settings: .init(audio: .english), memory: memory)
    XCTAssertEqual(remembered.audio?.serverStreamIndex, 2)
    XCTAssertEqual(remembered.subtitle, .track("subtitle:5"))
  }

  func testForcedCuesOfAFullPictureTrackAreNotShownAsThatTrack() throws {
    let source = try source(#"""
      {"Id":"a","Container":"mkv","MediaStreams":[
        {"Type":"Subtitle","Index":1,"Codec":"PGSSUB","Language":"chi","Title":"简体中字"}]}
      """#)
    var file = selection([source], settings: .init(mode: .forcedOnly))
    XCTAssertEqual(file.subtitle, .forcedCues("subtitle:1"))
    let options = EpisodeFileSection.subtitleOptions(
      EpisodeFileSection.options(for: file.subtitleTracks), automatic: file.automaticSubtitle)
    XCTAssertEqual(options.map(\.title), ["关闭", "仅强制", "简体中字"])
    file.selectSubtitle(.track("subtitle:1"))
    XCTAssertEqual(file.pick?.tracks.subtitle, .track(source.tracks[0]))
    file.selectSubtitle(.forcedCues("subtitle:1"))
    XCTAssertNil(file.pick, "选回「仅强制」就是恢复自动")
  }

  func testSidecarsAreListedAfterEmbeddedSubtitlesLikeInThePlayer() throws {
    let source = try source(#"""
      {"Id":"a","Container":"mkv","MediaStreams":[
        {"Type":"Subtitle","Index":0,"Codec":"srt","Language":"chi","IsExternal":true,"DeliveryUrl":"/zh.srt"},
        {"Type":"Video","Index":1},{"Type":"Subtitle","Index":2,"Codec":"subrip","Language":"chi"}]}
      """#)
    let file = selection([source])
    XCTAssertEqual(file.subtitleTracks.map(\.serverStreamIndex), [2, 0])
    XCTAssertEqual(file.subtitle, .track("subtitle:2"), "同样合适时播放器取排在前面的内嵌那条")
  }

  // MARK: 改选

  func testDuplicateIDsKeepChosenFeatureAndUniqueAlternativeSeparate() throws {
    let trailer = try source(#"{"Id":"same","Name":"预告片","Container":"mp4","RunTimeTicks":600000000}"#)
    let main = try remux(id: "same", name: "正片")
    let alt = try remux(id: "alt", name: "备选")
    let details = EpisodeFileDetails(
      file: .init(server: "emby", itemID: "e1"), sources: [trailer, main, alt],
      defaultChoice: .init(index: 1, role: .regular, reason: .serverOrder), settings: .init(), memory: .init())
    var file = EpisodeFileSelection(details)
    XCTAssertEqual(file.source, main)
    XCTAssertEqual(file.versionSource("same"), main)
    XCTAssertFalse(file.canPickTracks)
    XCTAssertEqual(file.audioTracks.count, 2)
    file.selectAudio("audio:2")
    XCTAssertNil(file.pick)
    file.selectVersion("alt")
    XCTAssertTrue(file.canPickTracks)
    XCTAssertEqual(file.pick?.versionID(for: details.file), "alt")
    file.selectVersion("same")
    XCTAssertEqual(file.source, main)
    XCTAssertNil(file.pick)
  }

  func testPickCarriesOnlyWhatChangedAndResetsTracksWithTheVersion() throws {
    let other = try remux(id: "b", name: "剧名 - WEB")
    var file = selection([try remux(), other])
    file.selectAudio("audio:2")
    XCTAssertEqual(file.audio?.serverStreamIndex, 2)
    let ref = ServerFileRef(server: "emby", itemID: "e1")
    XCTAssertNil(try XCTUnwrap(file.pick).versionID(for: ref), "只改音轨时版本仍自动选")
    XCTAssertNil(file.pick?.tracks.subtitle)

    file.selectSubtitle(.off)
    file.selectVersion("b")
    XCTAssertEqual(file.audio?.serverStreamIndex, 1, "换版本后按新版本重新选")
    file.selectSubtitle(.track("subtitle:5"))
    let pick = try XCTUnwrap(file.pick)
    XCTAssertEqual(pick.versionID(for: ref), "b")
    XCTAssertEqual(pick.tracks(for: ref, sourceID: "b"), RequestedTracks(subtitle: .track(other.tracks[4])))
    XCTAssertEqual(pick.tracks(for: ref, sourceID: "a"), RequestedTracks(), "不用到别的版本上")
    let copy = ServerFileRef(server: "emby", itemID: "e2")
    XCTAssertNil(pick.versionID(for: copy), "不用到别的文件上")
    XCTAssertEqual(pick.tracks(for: copy, sourceID: "b"), RequestedTracks())
  }

  // MARK: 起播选轨

  func testRequestedTracksComeBeforeMemoryAndSettings() throws {
    let source = try remux()
    let audio = [
      PlayerTrack(id: 1, title: "Surround 7.1", language: "eng", codec: "truehd", isDefault: true, channels: 8),
      PlayerTrack(id: 2, title: "国语", language: "chi", codec: "aac", channels: 2),
    ]
    let external = PlayerTrack.externalSubtitleID(at: 0)
    let subtitles = [
      PlayerTrack(id: 3, title: "简体中字", language: "chi", codec: "ass"),
      PlayerTrack(id: 4, language: "chi", codec: "pgssub"),
      PlayerTrack(id: 5, title: "SDH", language: "eng", codec: "subrip", isHearingImpaired: true),
      PlayerTrack(id: external, language: "jpn", codec: "subrip", isForced: true, isExternal: true),
    ]
    let map = PlaybackTrackIndexMap(
      source: source, external: [ExternalSubtitle(url: URL(fileURLWithPath: "/ja.srt"), serverStreamIndex: 6)],
      audio: audio, subtitles: subtitles)
    var policy = TrackSelectionPolicy(
      source: source, settings: .init(audio: .english, mode: .off),
      memory: TrackMemory(audio: TrackFeatures(audio[0]), subtitle: .off),
      requested: RequestedTracks(audio: source.tracks[1], subtitle: .track(source.tracks[5])))
    XCTAssertEqual(policy.loadPreferences().audioSourceStreamIndex, 2, "载入时就用指定的音轨，不必换一次")
    XCTAssertEqual(policy.audioDecision(tracks: audio, map: map, selected: 1), 2)
    XCTAssertEqual(
      policy.subtitleDecision(tracks: subtitles, map: map), .init(id: external, mode: .on), "设置和记忆都关了字幕也照指定的开")
    XCTAssertEqual(
      policy.subtitleDecision(tracks: subtitles, map: map, excluding: [external]), .off, "指定的加载失败后照常往下选")

    policy.requested.subtitle = .off
    policy.memory.subtitle = nil
    policy.settings.mode = .on
    XCTAssertEqual(policy.subtitleDecision(tracks: subtitles, map: map), .off)

    policy.requested = RequestedTracks(audio: source.tracks[1])
    XCTAssertEqual(
      policy.audioDecision(tracks: [audio[0]], map: .init(), selected: 1), 1, "文件里没有指定的那条时按记忆和设置选")
  }

  func testRequestedTrackWithoutAStreamIndexIsFoundByItsFeatures() throws {
    let track = ServerTrack(
      kind: .subtitle, serverStreamIndex: nil, position: 0, codec: "srt", language: "chi", title: "简体", isExternal: true)
    let policy = TrackSelectionPolicy(
      source: ServerMediaSource(id: "a", tracks: [track]), requested: RequestedTracks(subtitle: .track(track)))
    let external = PlayerTrack(id: 9, title: "简体", language: "chi", codec: "subrip", isExternal: true)
    let embedded = PlayerTrack(id: 3, title: "简体", language: "chi", codec: "subrip")
    XCTAssertEqual(policy.requestedSubtitle(tracks: [embedded, external], map: .init())?.id, 9)
    XCTAssertNil(policy.requestedSubtitle(tracks: [external, PlayerTrack(
      id: 10, title: "简体", language: "chi", codec: "subrip", isExternal: true)], map: .init()), "分不清时不猜")
  }

  func testPlexSidecarWithoutIndexOrTitleIsFoundByItsDownloadID() {
    // MoviePilot 给 Plex 外挂字幕的流序号和标题都是空的，取流清单里的标题是另外拼的。
    let sidecars = [1, 2].map { number in
      var track = ServerTrack(
        kind: .subtitle, serverStreamIndex: nil, position: number, codec: "srt", language: "chi", isExternal: true)
      track.subtitleID = "ms:plex:\(number).srt"
      return track
    }
    let source = ServerMediaSource(id: "a", tracks: sidecars)
    let external = [1, 2].map { number in
      ExternalSubtitle(
        url: URL(fileURLWithPath: "/\(number).srt"), title: "中文 (SRT External)", language: "chi", formatHint: "srt",
        delivery: .download(id: "ms:plex:\(number).srt"))
    }
    let tracks = external.enumerated().map { $0.element.menuTrack(at: $0.offset) }
    let map = PlaybackTrackIndexMap(source: source, external: external, audio: [], subtitles: tracks)
    for (sidecar, track) in zip(sidecars, tracks) {
      let policy = TrackSelectionPolicy(source: source, requested: RequestedTracks(subtitle: .track(sidecar)))
      XCTAssertEqual(policy.requestedSubtitle(tracks: tracks, map: map)?.id, track.id)
    }
  }

  func testFlagsTheServerDoesNotReportAreNotCompared() {
    let tracks = [3, 4].map {
      ServerTrack(kind: .subtitle, serverStreamIndex: $0, position: $0, codec: "subrip", language: "eng", isForced: false)
    }
    let source = ServerMediaSource(id: "a", tracks: tracks)
    let subtitles = [
      PlayerTrack(id: 3, language: "eng", codec: "subrip"),
      PlayerTrack(id: 4, language: "eng", codec: "subrip", isHearingImpaired: true),
    ]
    let map = PlaybackTrackIndexMap(source: source, external: [], audio: [], subtitles: subtitles)
    for track in tracks {
      let policy = TrackSelectionPolicy(source: source, requested: RequestedTracks(subtitle: .track(track)))
      XCTAssertEqual(policy.requestedSubtitle(tracks: subtitles, map: map)?.id, track.serverStreamIndex)
    }
  }

  func testRequestedTrackIsNotTakenByNumberAfterTheListChanged() {
    func sidecar(_ index: Int, _ language: String) -> ServerTrack {
      ServerTrack(kind: .subtitle, serverStreamIndex: index, position: index, codec: "srt", language: language, isExternal: true)
    }
    // 打开面板后多了一条外挂字幕：原来的 6 号变成 7 号。
    let source = ServerMediaSource(id: "a", tracks: [sidecar(6, "eng"), sidecar(7, "chi")])
    let external = source.tracks.map {
      ExternalSubtitle(
        url: URL(fileURLWithPath: "/a.srt"), language: $0.language, formatHint: "srt", serverStreamIndex: $0.serverStreamIndex)
    }
    let tracks = external.enumerated().map { $0.element.menuTrack(at: $0.offset) }
    let map = PlaybackTrackIndexMap(source: source, external: external, audio: [], subtitles: tracks)
    let policy = TrackSelectionPolicy(source: source, requested: RequestedTracks(subtitle: .track(sidecar(6, "chi"))))
    XCTAssertEqual(policy.requestedSubtitle(tracks: tracks, map: map)?.id, tracks[1].id)

    let audio = ServerMediaSource(id: "a", tracks: [
      ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "aac", language: "eng")
    ])
    let japanese = ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "aac", language: "jpn")
    let preferences = TrackSelectionPolicy(source: audio, requested: RequestedTracks(audio: japanese)).loadPreferences()
    XCTAssertEqual(preferences.audioLanguages, ["ja"])
    XCTAssertNil(preferences.audioSourceStreamIndex)
  }

  func testMP3TracksMatchTheEnginesDecoderName() throws {
    let source = try source(#"""
      {"Id":"a","Container":"avi","DefaultAudioStreamIndex":1,"MediaStreams":[{"Type":"Video","Index":0},
        {"Type":"Audio","Index":1,"Codec":"mp3","Language":"eng"},{"Type":"Audio","Index":2,"Codec":"mp3","Language":"jpn"}]}
      """#)
    let audio = [(1, "eng"), (2, "jpn")].map { PlayerTrack(id: $0.0, language: $0.1, codec: "mp3float") }
    let map = PlaybackTrackIndexMap(source: source, external: [], audio: audio, subtitles: [])
    let policy = TrackSelectionPolicy(source: source, requested: RequestedTracks(audio: source.tracks[1]))
    XCTAssertEqual(policy.audioDecision(tracks: audio, map: map, selected: 2), 2)
  }

  func testIdenticalTracksUseTheCandidateIndex() throws {
    // 蓝光常见两条完全相同的 PCM 音轨，流序号核对不出来。
    let source = try source(#"""
      {"Id":"a","Container":"mkv","MediaStreams":[{"Type":"Video","Index":0},
        {"Type":"Audio","Index":1,"Codec":"aac","Channels":2},{"Type":"Audio","Index":2,"Codec":"aac","Channels":2}]}
      """#)
    let audio = [1, 2].map { PlayerTrack(id: $0, codec: "aac", channels: 2) }
    let map = PlaybackTrackIndexMap(source: source, external: [], audio: audio, subtitles: [])
    XCTAssertNil(map.playerID(2, kind: .audio))
    let policy = TrackSelectionPolicy(source: source, requested: RequestedTracks(audio: source.tracks[1]))
    XCTAssertEqual(policy.audioDecision(tracks: audio, map: map, selected: 1), 2)
  }

  // MARK: 面板

  func testFileMenuShowsEpisodeDetailsAndOnlyRelevantNotes() {
    func file(_ match: UncertainEpisodeMatch? = nil, preferred: Bool = false) -> EpisodeFileCandidate {
      EpisodeFileCandidate(
        id: .init(server: "emby", itemID: "e1"), destination: .init(), series: 11, episode: 101,
        item: .init(id: "e1", kind: .episode, name: "雾里的灯塔", seasonNumber: 1, episodeNumber: 3,
                    runtimeSeconds: 2880, seriesID: "s1"),
        coverage: [], match: match, remembered: preferred)
    }
    let confirmed = file()
    let title = "第 1 季第 3 集 · 雾里的灯塔"
    XCTAssertEqual(confirmed.fileDetail(position: 1, count: 2), "48 分钟 · 文件 1（共 2 份）")
    XCTAssertEqual(confirmed.menuDetail(episodeNumbers: [:]), title)
    XCTAssertEqual(file(preferred: true).menuDetail(episodeNumbers: [:]), "本集首选 · " + title)

    var match = UncertainEpisodeMatch(season: 1, episode: 3, episodeGroup: nil, airDate: .matches)
    match.permitsNumberPlayback = true
    XCTAssertEqual(file(match).forPanel(isDefault: true).menuDetail(episodeNumbers: [:]), title)
    XCTAssertEqual(file(match).forPanel(isDefault: false).menuDetail(episodeNumbers: [:]), "可能不是这一集 · " + title)
    match.numberingConflict = true
    XCTAssertEqual(file(match).menuDetail(episodeNumbers: [:]), "整理记录有歧义 · " + title)
    let mismatch = UncertainEpisodeMatch(
      season: 1, episode: 3, episodeGroup: nil, airDate: .differs(server: "2025-09-19", moviePilot: "2025-09-12"))
    XCTAssertEqual(file(mismatch).menuDetail(episodeNumbers: [:]), "播出日期不符 · " + title)
    XCTAssertTrue(file(mismatch).canRemember)
    XCTAssertFalse(file(mismatch).isManualOnly)
    XCTAssertTrue(file(match).canRemember)
    match.identityConflict = true
    XCTAssertFalse(file(match).canRemember)
    XCTAssertTrue(file(match).isManualOnly)
  }

  func testPlaybackWithoutPreviewStillRequiresAValidChoiceForConflictingFiles() {
    let selected = EpisodeFileCandidate(
      id: .init(server: "mp", itemID: "e1"), destination: .init(), series: 100, episode: 101,
      item: .init(id: "e1", kind: .episode), coverage: [],
      match: .init(season: 1, episode: 1, episodeGroup: nil, airDate: .unknown, identityConflict: true), remembered: false)
    XCTAssertTrue(EpisodeActionSheet.canStartPlayback(chosen: selected, current: selected, needsConfirmation: true))
    XCTAssertTrue(EpisodeActionSheet.canStartPlayback(chosen: nil, current: nil, needsConfirmation: false))
    XCTAssertFalse(EpisodeActionSheet.canStartPlayback(chosen: selected, current: nil, needsConfirmation: false))
    XCTAssertFalse(EpisodeActionSheet.canStartPlayback(chosen: nil, current: nil, needsConfirmation: true))
  }

  func testFileMenuUsesDisplayNumbersForCombinedFilesAndHidesPaths() {
    let file = EpisodeFileCandidate(
      id: .init(server: "emby", itemID: "e1"), destination: .init(), series: 11, episode: 101,
      item: .init(id: "e1", kind: .episode, name: "/storage/episode.mkv", seasonNumber: 1, episodeNumber: 1,
                  episodeNumberEnd: 2), coverage: [101, 102], match: nil, remembered: false)
    XCTAssertEqual(file.fileDetail(position: 2, count: 3), "文件 2（共 3 份）")
    XCTAssertEqual(file.menuDetail(episodeNumbers: [101: 3, 102: 4]), "第 3–4 集合并")
    XCTAssertEqual(file.menuDetail(episodeNumbers: [101: 1, 102: 3]), "第 1、3 集合并")
    XCTAssertEqual(file.menuDetail(episodeNumbers: [101: 1]), "多集合并")
  }

  func testChangingPanelFileIsolatesLateDetailsAndOldTrackMenus() async throws {
    let (gate, signal) = AsyncStream<Void>.makeStream()
    let (started, ready) = AsyncStream<Void>.makeStream()
    let details = selection([try remux()]).details
    let other = EpisodeFileDetails(
      file: ServerFileRef(server: "emby", itemID: "e2"), sources: [try remux(id: "b")],
      defaultChoice: .init(index: 0, role: .regular, reason: .serverOrder), settings: .init(), memory: .init())
    func request(for file: ServerFileRef) -> EpisodePanelFile.Request {
      let candidate = EpisodeFileCandidate(
        id: file, destination: .init(), series: 100, episode: 101,
        item: ServerMediaItem(id: file.itemID, kind: .episode), coverage: [], match: nil, remembered: false)
      return .init(episode: 101, candidate: candidate, availability: .playable(server: file.server))
    }
    let first = EpisodePanelFile(request(for: details.file))
    let late = Task {
      await first.load { _ in
        ready.yield()
        for await _ in gate { break }
        return details
      }
    }
    for await _ in started { break }
    let second = EpisodePanelFile(request(for: other.file))
    XCTAssertNil(second.selection)
    await second.load { _ in other }
    signal.yield()
    await late.value
    var old = try XCTUnwrap(first.selection)
    old.selectSubtitle(.off)
    first.update(old)
    XCTAssertNotNil(first.selection?.pick)
    XCTAssertEqual(second.selection?.sourceID, "b")
    XCTAssertNil(second.selection?.pick)
    let back = EpisodePanelFile(first.request)
    await back.load { _ in other }
    XCTAssertTrue(back.failed)
    XCTAssertNil(back.selection, "不能拿另一份文件的版本和轨道起播")
  }

  func testEvidenceUpgradeKeepsTrackDraftButStillVerifiesTheCurrentFile() async throws {
    var details = selection([try remux(), try remux(id: "b")]).details
    let destination = PlaybackServer.Destination()
    let numbered = UncertainEpisodeMatch(season: 1, episode: 1, episodeGroup: nil, airDate: .unknown)
    func file(_ match: UncertainEpisodeMatch?, remembered: Bool = false, path: String = "/e1.mkv") -> EpisodeFileCandidate {
      .init(id: details.file, destination: destination, series: 100, episode: 101,
        item: .init(id: "e1", kind: .episode, seasonNumber: 1, episodeNumber: 1, path: path, seriesID: "s1"),
        coverage: [], match: match, remembered: remembered)
    }
    let old = file(numbered)
    let updated = file(nil)
    XCTAssertTrue(old.stillMatches(updated))
    XCTAssertFalse(updated.stillMatches(old))
    XCTAssertTrue(file(numbered, remembered: true).stillMatches(file(nil, remembered: true)))
    XCTAssertFalse(old.stillMatches(file(nil, remembered: true)))
    var conflict = numbered
    conflict.identityConflict = true
    XCTAssertFalse(file(conflict).stillMatches(updated))
    XCTAssertFalse(file(conflict).sharesTrackDraft(with: updated))
    XCTAssertFalse(old.stillMatches(file(nil, path: "/other.mkv")))
    let initial = EpisodePanelFile(.init(episode: 101, candidate: old, availability: nil))
    details.candidate = old
    await initial.load { _ in details }
    var selection = try XCTUnwrap(initial.selection)
    selection.selectVersion("b")
    selection.selectSubtitle(.off)
    initial.update(selection)
    let next = EpisodePanelFile(.init(episode: 101, candidate: updated, availability: nil))
    XCTAssertTrue(initial.isRestoringPick(for: next.request))
    details.candidate = updated
    await next.load(preserving: initial) { _ in details }
    XCTAssertEqual(next.selection?.sourceID, "b")
    XCTAssertEqual(next.selection?.subtitle, .off)
    XCTAssertEqual(next.selection?.pick?.candidate, updated)
    let entry = EpisodeEntry(availability: .playable(server: "other"))
    let lost = EpisodePanelSelection.panel(for: entry, chosen: old, current: nil)
    XCTAssertEqual(lost.headline, "选中的文件已不可用")
    XCTAssertEqual(lost.buttons, [.recheck])
    XCTAssertEqual(EpisodePanelSelection.panel(for: entry, chosen: nil, current: nil), entry.panel)
  }

  func testSharedVersionUsesPrimaryItemButAmbiguousVersionCannotBeMarked() {
    let shared = selection([ServerMediaSource(id: "source1"), ServerMediaSource(id: "source2", itemID: "e1")])
    XCTAssertEqual(shared.watchMarkItemID, "e1")
    let ambiguous = selection([ServerMediaSource(id: "source1"), ServerMediaSource(id: "source2", itemID: "e2")])
    XCTAssertNil(ambiguous.watchMarkItemID)
  }

  func testStartingTrialKeepsOneButtonWhenSubscriptionIDArrivesBeforeStartCompletes() {
    func buttons(_ trial: EpisodeTrialSnapshot) -> [EpisodeEntry.PanelButton] {
      let entry = EpisodeEntry(availability: .notOnServer, trial: trial, trialBlock: nil, canCancelTrial: true)
      return EpisodePanelSelection(entry: entry, episode: 101, current: nil, pin: nil, file: nil,
        pending: .init(), retry: 0, searching: false).panel.buttons
    }

    var trial = EpisodeTrialSnapshot(isStarting: true)
    XCTAssertEqual(buttons(trial), [.startTrial(isRetry: false)])
    trial.subscriptionID = 81
    XCTAssertEqual(buttons(trial), [.startTrial(isRetry: false)])
    trial.progress = .searching
    trial.isStarting = false
    XCTAssertEqual(buttons(trial), [.cancelTrial(subscriptionID: 81)])
  }

  func testActiveTrialCanStillBeCancelledWhenPlaybackNeedsConfirmationOrCatalogFails() {
    let match = UncertainEpisodeMatch(season: 1, episode: 1, episodeGroup: nil, airDate: .unknown, identityConflict: true)
    let file = EpisodeFileCandidate(id: .init(server: "emby", itemID: "e1"), destination: .init(), series: 100, episode: 101,
      item: .init(id: "e1", kind: .episode, seasonNumber: 1, episodeNumber: 1, seriesID: "s1"),
      coverage: [], match: match, remembered: false)
    func panel(
      _ availability: EpisodeAvailability, current: EpisodeFileCandidate? = nil, unavailable: Bool = false,
      progress: EpisodeTrialProgress = .searching, canCancel: Bool = true
    ) -> EpisodeEntry.Panel {
      let entry = EpisodeEntry(availability: availability, trial: .init(progress: progress, subscriptionID: 81),
        trialBlock: nil, canCancelTrial: canCancel)
      return EpisodePanelSelection(entry: entry, episode: 101, current: current, pin: nil, file: nil,
        pending: .init(catalogUnavailable: unavailable), retry: 0, searching: false).panel
    }
    let conflict = EpisodeAvailability.uncertain(server: "emby", match: match)
    let cancel = EpisodeEntry.PanelButton.cancelTrial(subscriptionID: 81)
    let warning = panel(conflict, current: file)
    XCTAssertEqual(warning.buttons, [.recheck, .play, cancel])
    XCTAssertTrue(warning.proceedsDespiteWarning)
    XCTAssertEqual(panel(.failed("配置超时"), unavailable: true).buttons, [.recheck, cancel])
    XCTAssertEqual(panel(.notOnServer).buttons, [cancel])
    XCTAssertEqual(panel(conflict, current: file, canCancel: false).buttons, [.recheck, .play])
    XCTAssertEqual(panel(.failed("配置超时"), unavailable: true, progress: .cancelling).buttons, [.recheck])
    XCTAssertFalse(panel(conflict, current: file, progress: .concluded(.cancelled)).buttons.contains(cancel))
  }

  func testEpisodeWatchMarkRequiresReadyVersionAndStableFile() async throws {
    let details = selection([ServerMediaSource(id: "source", itemID: "other")]).details
    let candidate = EpisodeFileCandidate(id: details.file, destination: .init(), series: 100, episode: 101,
      item: ServerMediaItem(id: "e1", kind: .episode, seasonNumber: 1, episodeNumber: 1, seriesID: "s1"),
      coverage: [101], match: nil, remembered: false)
    let entry = EpisodeEntry(availability: .playable(server: "emby"))
    func presentation(_ file: EpisodePanelFile?) -> EpisodePanelSelection {
      EpisodePanelSelection(entry: entry, episode: 101, current: candidate, pin: nil, file: file, pending: .init(),
        retry: 0, searching: false)
    }
    let first = presentation(nil)
    XCTAssertNotNil(first.choice.file)
    XCTAssertNil(first.watchMarkTarget(rechecking: false, saving: false))
    XCTAssertEqual(first.pendingWatchMarkTarget(failed: false)?.item.itemID, "e1", "版本没读完时先占住按钮的位置")
    let file = EpisodePanelFile(try XCTUnwrap(first.request))
    XCTAssertNil(presentation(file).watchMarkTarget(rechecking: false, saving: false))
    await file.load { _ in details }
    let ready = presentation(file)
    XCTAssertEqual(ready.watchMarkTarget(rechecking: false, saving: false)?.item.itemID, "other")
    XCTAssertNil(ready.watchMarkTarget(rechecking: true, saving: false))
    XCTAssertNil(ready.watchMarkTarget(rechecking: false, saving: true))
    XCTAssertEqual(ready.pendingWatchMarkTarget(failed: false)?.item.itemID, "other", "重新核对时按钮留在原位")
    let failed = EpisodePanelFile(file.request)
    await failed.load { _ in nil }
    XCTAssertNil(presentation(failed).watchMarkTarget(rechecking: false, saving: false))
    XCTAssertNil(presentation(failed).pendingWatchMarkTarget(failed: true), "版本读不到时不能一直占位")
    XCTAssertNotNil(presentation(failed).choice.file, "版本读取失败仍可播放")
  }

  func testRecheckingKeepsChosenFileAndItsTracksWhileOnlyOtherServerHasReturned() async throws {
    let details = selection([try remux()]).details
    func file(_ id: ServerFileRef) -> EpisodeFileCandidate {
      .init(id: id, destination: .init(), series: 100, episode: 101,
            item: ServerMediaItem(id: id.itemID, kind: .episode), coverage: [], match: nil, remembered: false)
    }
    var chosen = file(details.file)
    chosen.listedSeriesID = "s2"
    let first = file(.init(server: "other", itemID: "first"))
    let original = EpisodePanelFile(.init(episode: 101, candidate: chosen, availability: .playable(server: "emby")))
    await original.load { _ in details }
    var edited = try XCTUnwrap(original.selection)
    edited.selectAudio(try XCTUnwrap(edited.audioTracks.last).id)
    edited.selectSubtitle(.track(try XCTUnwrap(edited.subtitleTracks.last).id))
    original.update(edited)
    let pick = try XCTUnwrap(edited.pick)

    var result = EpisodePlaybackLookup(availability: [.playable(server: "other")], serverRuntimeSeconds: [nil],
      candidates: [101: [first]], pendingFiles: .init(servers: [chosen.destination]))
    let previous = [101: [first, chosen]]
    let files = try XCTUnwrap(result.keepingPending(from: previous)[101])
    XCTAssertEqual(files, [first, chosen])
    let retained = try XCTUnwrap(files.first(where: chosen.stillMatches))
    let entry = EpisodeEntry(availability: result.availability.first)
    XCTAssertTrue(EpisodePanelSelection.panel(for: entry, chosen: chosen, current: retained).buttons.contains(.play))
    let request = EpisodePanelFile.Request(episode: 101, candidate: retained, availability: entry.availability, retry: 1)
    XCTAssertEqual(request.retainingDraft(from: original.request, pending: result.pendingFiles), original.request)
    let offline = EpisodePanelSelection(
      entry: EpisodeEntry(availability: .failed("暂时没有响应")), episode: 101, current: retained, pin: .menu(chosen),
      file: original, pending: result.pendingFiles, retry: 1, searching: false)
    XCTAssertTrue(offline.panel.buttons.contains(.play))
    XCTAssertTrue(offline.offersPlayback)
    XCTAssertEqual(offline.request, original.request)
    XCTAssertEqual(offline.active?.pick, pick)
    XCTAssertEqual(offline.choice.pick, pick)
    XCTAssertFalse(offline.choice.allowsFallback)
    for coverage in [EpisodeCopyCoverage(failed: ["s2"]), EpisodeCopyCoverage(searched: ["s1"])] {
      result.pendingFiles = .init(copies: [chosen.destination: coverage])
      let held = try XCTUnwrap(result.keepingPending(from: previous)[101]?.last)
      let partial = EpisodePanelSelection(
        entry: entry, episode: 101, current: held, pin: .menu(chosen), file: original, pending: result.pendingFiles,
        retry: 1, searching: false)
      XCTAssertEqual(partial.choice.file?.id, chosen.id)
      XCTAssertEqual(partial.choice.pick, pick)
    }
    result.pendingFiles = .init()
    XCTAssertEqual(result.keepingPending(from: previous)[101], [first], "旧服务器确认缺失后不能补回文件")
    result.pendingFiles.servers = [.init()]
    XCTAssertEqual(result.keepingPending(from: previous)[101], [first], "同名服务器更换后不能补回旧文件")
    let fresh = EpisodePanelFile(request.retainingDraft(from: original.request, pending: .init()))
    XCTAssertNotEqual(fresh.request, original.request)
    await fresh.load(preserving: original) { _ in details }
    XCTAssertEqual(fresh.selection?.pick, pick)
  }

  func testPanelObjectsReleaseOnMainActor() {
    weak var address: EmbyClient.AddressProbe?
    weak var panel: EpisodePanelRead?
    weak var file: EpisodePanelFile?
    autoreleasepool {
      let probe = EmbyClient.AddressProbe()
      let read = EpisodePanelRead(PlaybackPanelRead(timeout: .seconds(30)))
      let loaded = EpisodePanelFile(.init(episode: 101, candidate: nil, availability: .playable(server: "emby")))
      address = probe
      panel = read
      file = loaded
      XCTAssertTrue(probe.claim())
      XCTAssertFalse(probe.claim())
      XCTAssertEqual(panel?.listing.flightGroup, read.listing.flightGroup)
      XCTAssertEqual(file?.request, loaded.request)
    }
    XCTAssertNil(address)
    XCTAssertNil(panel)
    XCTAssertNil(file)
  }

  func testEvidenceUpdatesKeepDeadlineWhileLookingUpFilesOrTracks() async {
    func begin() -> PlaybackPanelRead { PlaybackPanelRead(timeout: .seconds(30)) }
    let first = begin()
    let panel = EpisodePanelRead(first)
    for state in [PlaybackPanelLoad.refreshing, .reading(retry: true), .reading(retry: false)] {
      panel.update(state, begin: begin)
      XCTAssertEqual(panel.listing.deadline, first.deadline)
    }
    _ = await panel.details { active in
      panel.update(.ready, begin: begin)
      XCTAssertEqual(panel.listing.flightGroup, first.flightGroup)
      XCTAssertEqual(active.flightGroup, first.flightGroup)
      return nil
    }
    panel.update(.ready, begin: begin)
    XCTAssertNotEqual(panel.listing.flightGroup, first.flightGroup)
  }

  func testUpdatingExpiredListingDoesNotInterruptSelectedTracks() async {
    let panel = EpisodePanelRead(PlaybackPanelRead(timeout: .zero))
    let selected = PlaybackPanelRead(timeout: .seconds(30))
    panel.selectedTracks = selected
    let fresh = PlaybackPanelRead(timeout: .seconds(30))
    _ = await panel.details { active in
      XCTAssertEqual(panel.listing.remaining, .zero)
      panel.update(.ready) { fresh }
      XCTAssertEqual(panel.listing.flightGroup, fresh.flightGroup)
      XCTAssertGreaterThan(panel.listing.remaining, .zero)
      XCTAssertEqual(active.flightGroup, selected.flightGroup)
      XCTAssertEqual(panel.selectedTracks?.deadline, selected.deadline)
      return nil
    }
    XCTAssertNil(panel.selectedTracks)
    _ = await panel.details { active in
      XCTAssertEqual(active.flightGroup, fresh.flightGroup)
      return nil
    }
  }

  func testSwitchingFilesDoesNotClearTheNewerTrackDeadline() async {
    let panel = EpisodePanelRead(PlaybackPanelRead(timeout: .zero))
    panel.selectedTracks = PlaybackPanelRead(timeout: .seconds(30))
    let newer = PlaybackPanelRead(timeout: .seconds(30))
    _ = await panel.details { _ in
      panel.selectedTracks = newer
      return nil
    }
    XCTAssertEqual(panel.selectedTracks?.flightGroup, newer.flightGroup)
  }

  func testReloadKeepsRetryUntilAllFilesFinishAndPartFailuresBelongToOneEpisode() {
    let loading = PlaybackPanelLoad.refreshing.publishing(partial: true)
    XCTAssertTrue(loading.isRetrying)
    XCTAssertFalse(loading.blocksControls)
    XCTAssertFalse(loading.publishing(partial: false).isRetrying)
    XCTAssertFalse(PlaybackPanelLoad.initial.publishing(partial: true).isRetrying)
    let issues = EpisodeReadIssues(servers: ["甲"], parts: [101: "乙", 103: "甲"])
    XCTAssertEqual(issues.servers(for: 101), ["甲", "乙"])
    XCTAssertEqual(issues.servers(for: 102), ["甲"])
    XCTAssertEqual(issues.servers(for: 103), ["甲"])
  }

  func testRecheckingOnlyRestoresTheDraftForTheSameFileAndTracks() async throws {
    let firstSource = try remux()
    let details = selection([firstSource, try remux(id: "b")]).details
    let candidate = EpisodeFileCandidate(
      id: details.file, destination: .init(), series: 100, episode: 101,
      item: ServerMediaItem(id: details.file.itemID, kind: .episode), coverage: [], match: nil, remembered: false)
    let original = EpisodePanelFile(.init(episode: 101, candidate: candidate, availability: .playable(server: "emby")))
    await original.load { _ in details }
    var edited = try XCTUnwrap(original.selection)
    edited.selectVersion("b")
    edited.selectAudio(try XCTUnwrap(edited.audioTracks.last).id)
    edited.selectSubtitle(.off)
    original.update(edited)
    let pick = try XCTUnwrap(edited.pick)

    var request = original.request
    request.retry += 1
    let refreshed = EpisodePanelFile(request)
    XCTAssertEqual(original.restoringSelection(for: request)?.pick?.sourceID, "b")
    var reads = 0
    await refreshed.load(preserving: original) { _ in
      XCTAssertEqual(refreshed.restoringSelection(for: request)?.pick?.sourceID, "b")
      reads += 1
      return details
    }
    XCTAssertEqual(reads, 1)
    XCTAssertEqual(refreshed.selection?.pick, pick)

    let favorite = EpisodeFileCandidate(
      id: candidate.id, destination: candidate.destination, series: 100, episode: 101, item: candidate.item,
      coverage: [], match: nil, remembered: true)
    let saved = EpisodePanelFile(.init(episode: 101, candidate: favorite, availability: request.availability))
    var latest = details
    latest.candidate = favorite
    func canPlay(_ file: EpisodePanelFile) -> Bool {
      EpisodeActionSheet.canStartPlayback(
        chosen: nil, current: favorite, needsConfirmation: false, file: file, request: saved.request)
    }
    XCTAssertFalse(canPlay(original), "首选变化已通知、刷新任务尚未开始时也不能丢掉手选值")
    await saved.load(preserving: original) { _ in
      XCTAssertFalse(canPlay(saved))
      XCTAssertNil(saved.selection)
      return latest
    }
    XCTAssertTrue(canPlay(saved))
    XCTAssertEqual(saved.selection?.sourceID, "b")
    XCTAssertEqual(saved.selection?.subtitle, .off)
    XCTAssertEqual(saved.selection?.audio, edited.audio)
    XCTAssertEqual(saved.selection?.pick?.candidate, favorite, "草稿只保留选择，起播使用最新文件身份")

    let changed = EpisodePanelFile(request)
    let available = selection([firstSource]).details
    await changed.load(preserving: original) { _ in available }
    XCTAssertEqual(changed.selection?.sourceID, firstSource.id)
    XCTAssertNil(changed.selection?.pick)

    let failed = EpisodePanelFile(request)
    await failed.load(preserving: original) { _ in nil }
    XCTAssertTrue(failed.failed)
    XCTAssertTrue(canPlay(failed), "预览失败后仍允许默认起播")
    XCTAssertNil(failed.selection)

    var different = candidate
    different.presentedInstance = "other"
    let replaced = EpisodePanelFile(.init(episode: 101, candidate: different, availability: request.availability))
    XCTAssertFalse(original.isRestoringPick(for: replaced.request))
    await replaced.load(preserving: original) { _ in details }
    XCTAssertNil(replaced.selection?.pick)
  }

  func testFileControlsUseRemainingRoomBeforeScrolling() async throws {
    // 比右栏的一半高，但正文留出 160pt 后仍然放得下。
    let viewport = try await fileControlScrollHeight(contentHeight: 520)
    XCTAssertEqual(viewport, 0, "文件和选轨都能显示时，不应提前进入滚动布局")
  }

  func testTallFileControlsScrollWithoutCrowdingOutEpisodeText() async throws {
    let viewport = try await fileControlScrollHeight(contentHeight: 680)
    XCTAssertGreaterThan(viewport, 0, "文件控件应切换到独立的滚动区域")
    XCTAssertLessThanOrEqual(viewport, ReadingSheetSize.standard.height - ReadingSheetLayout.verticalPadding - 160)
  }

  private func fileControlScrollHeight(contentHeight: CGFloat) async throws -> CGFloat {
    @MainActor final class Measurement {
      var viewport: CGFloat?
    }
    let measurement = Measurement()
    let sheet = ReadingSheet(
      title: "单集标题", blocks: [ReadingBlock("简介")], minimumReadingHeight: 160
    ) {
      Text("播放")
    } footer: {
      Color.clear.frame(height: contentHeight)
        .onGeometryChange(for: CGFloat.self) { proxy in
          proxy.bounds(of: .scrollView(axis: .vertical))?.height ?? 0
        } action: { measurement.viewport = $0 }
    }
    let window = UIWindow(frame: UIScreen.main.bounds)
    window.rootViewController = UIHostingController(rootView: sheet.frame(height: ReadingSheetSize.standard.height))
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    for _ in 0..<50 where measurement.viewport == nil {
      try await Task.sleep(for: .milliseconds(20))
    }
    return try XCTUnwrap(measurement.viewport)
  }

  func testOverviewTakesFocusOnlyWhenItScrolls() async throws {
    let short = try await focusStops(overview: "简介")
    XCTAssertEqual(short, 1, "正文不画焦点高亮，放得下时还接焦点，焦点移上去就像消失了")
    let long = try await focusStops(overview: String(repeating: "很长的简介。", count: 300))
    XCTAssertGreaterThan(long, 1, "放不下时要能停在正文上往下翻")
  }

  func testEarlierSeasonRetryDoesNotAddAButtonDuringNewEpisodeTrackLoad() async throws {
    let (hold, release) = AsyncStream<Void>.makeStream()
    defer { release.finish() }
    let sheet = EpisodeActionSheet(
      episode: MoviePilotEpisode(TmdbEpisode(id: 102, episodeNumber: 2), season: 1, index: 1), seriesTitle: "剧名",
      entry: EpisodeEntry(availability: .playable(server: "emby")), isCancellingTrial: false,
      retry: 1, candidates: [], loadFile: { _ in
        for await _ in hold { break }
        return nil
      }, onRemember: { _ in }, onAction: { _, _ in })
    let stops = try await focusStops(in: sheet)
    XCTAssertEqual(stops, 1, "只应有播放按钮，上一集重读过不应让本集多出读取中按钮")
  }

  func testOpeningThePanelDuringARefreshKeepsFocusOnPlayWithoutAddingAButton() async throws {
    @MainActor final class Model: ObservableObject {
      @Published var load = PlaybackPanelLoad.refreshing
    }
    struct Host: View {
      @ObservedObject var model: Model
      let hold: AsyncStream<Void>
      var body: some View {
        EpisodeActionSheet(
          episode: MoviePilotEpisode(TmdbEpisode(id: 101, episodeNumber: 1), season: 1, index: 0), seriesTitle: "剧名",
          entry: EpisodeEntry(availability: .playable(server: "emby")), isCancellingTrial: false, load: model.load,
          candidates: [], loadFile: { _ in
            for await _ in hold { break }
            return nil
          }, onRemember: { _ in }, onAction: { _, _ in })
      }
    }
    let (hold, release) = AsyncStream<Void>.makeStream()
    defer { release.finish() }
    let model = Model()
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: Host(model: model, hold: hold))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer { window.isHidden = true; previous?.makeKey() }
    try await Task.sleep(for: .seconds(1))
    func stops(in container: any UIFocusItemContainer) -> Int {
      container.focusItems(in: container.coordinateSpace.bounds).reduce(0) { count, item in
        count + (item.canBecomeFocused ? 1 : 0) + (item.focusItemContainer.map(stops) ?? 0)
      }
    }
    let container = try XCTUnwrap(host.view.focusItemContainer)
    XCTAssertEqual(stops(in: container), 1, "不是用户按下的刷新，不应多出「读取中」按钮")
    let focused = try XCTUnwrap(UIFocusSystem.focusSystem(for: window)?.focusedItem, "「播放」还不能按时也要接住焦点")
    model.load = .ready
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertTrue(UIFocusSystem.focusSystem(for: window)?.focusedItem === focused, "刷新完焦点仍在「播放」上")
  }

  func testPickedDiscMakesPanelPlayableAndKeepsTrialReason() throws {
    let entry = DiscInventory.Entry(root: try XCTUnwrap(DiscPath("/library/Show/S01E01-E12")), range: nil, verified: true)
    let missing = EpisodeEntry(availability: .notOnServer, trialBlock: .unsupported("试看需要管理员账号")).panel
    XCTAssertFalse(missing.buttons.contains(.play))
    let ready = EpisodeActionSheet.panel(for: .disc(entry), replacing: missing)
    XCTAssertEqual(ready.tone, .ready)
    XCTAssertEqual(ready.headline, "可以播放")
    XCTAssertEqual(ready.detail, "蓝光原盘")
    XCTAssertEqual(ready.buttons, [.play] + missing.buttons)
    XCTAssertEqual(ready.trialNote, missing.trialNote ?? missing.detail, "换掉结论后仍要说明为什么不能试看")
    XCTAssertEqual(ready.defaultButtonIndex, 0)
    let undecided = EpisodeActionSheet.panel(for: .undecided, replacing: missing)
    XCTAssertEqual(undecided.tone, .caution)
    XCTAssertEqual(undecided.buttons.first, .play)
    let playable = EpisodeEntry(availability: .playable(server: "emby")).panel
    XCTAssertEqual(EpisodeActionSheet.panel(for: .disc(entry), replacing: playable).buttons, playable.buttons, "播放按钮不重复")
  }

  func testUnavailableTrialStillTakesFocus() async throws {
    let sheet = EpisodeActionSheet(
      episode: MoviePilotEpisode(TmdbEpisode(id: 101, episodeNumber: 1), season: 1, index: 0), seriesTitle: "剧名",
      entry: EpisodeEntry(availability: .notOnServer, trialBlock: .unsupported("试看需要管理员账号")),
      isCancellingTrial: false, candidates: [], loadFile: { _ in nil },
      onRemember: { _ in }, onAction: { _, _ in })
    let stops = try await focusStops(in: sheet)
    XCTAssertEqual(stops, 1, "用不了的「试看」也要能聚焦，按下才能提示原因")
  }

  private func focusStops(overview: String) async throws -> Int {
    try await focusStops(in: ReadingSheet(
      title: "单集标题", blocks: [ReadingBlock(overview)], focusesBodyByDefault: false
    ) {
      Button("播放") {}
    } footer: {
      EmptyView()
    })
  }

  private func focusStops(in sheet: some View) async throws -> Int {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIHostingController(rootView: sheet)
    window.makeKeyAndVisible()
    defer { window.isHidden = true; previous?.makeKey() }
    try await Task.sleep(for: .seconds(1))
    func stops(in container: any UIFocusItemContainer) -> Int {
      container.focusItems(in: container.coordinateSpace.bounds).reduce(0) { count, item in
        count + (item.canBecomeFocused ? 1 : 0) + (item.focusItemContainer.map(stops) ?? 0)
      }
    }
    return stops(in: try XCTUnwrap(window.rootViewController?.view.focusItemContainer))
  }

  func testPanelSurvivesLosingTheFileWhileOpen() async throws {
    @MainActor final class Model: ObservableObject {
      @Published var availability = EpisodeAvailability.playable(server: "emby")
    }
    struct Host: View {
      @ObservedObject var model: Model
      let details: EpisodeFileDetails

      var body: some View {
        EpisodeActionSheet(
          episode: MoviePilotEpisode(TmdbEpisode(id: 101, episodeNumber: 1), season: 1, index: 0), seriesTitle: "剧名",
          entry: EpisodeEntry(availability: model.availability, trialBlock: nil),
          isCancellingTrial: false, candidates: [], loadFile: { _ in details },
          onRemember: { _ in }, onAction: { _, _ in })
      }
    }
    let model = Model()
    let details = selection([try remux()]).details
    let window = UIWindow(frame: UIScreen.main.bounds)
    window.rootViewController = UIHostingController(rootView: Host(model: model, details: details))
    window.makeKeyAndVisible()
    defer { window.isHidden = true }
    try await Task.sleep(for: .seconds(1))
    // 重新检查后变成不能播：文件信息淡出期间还会读一次选择。
    model.availability = .notOnServer
    try await Task.sleep(for: .seconds(1))
    XCTAssertNotNil(window.rootViewController?.view)
  }
}
