import enum AetherEngine.AudioDelivery
import enum AetherEngine.PlaybackState
import struct AetherEngine.RebufferProgress
import struct AetherEngine.SeekEvent
import struct AetherEngine.TrackInfo
import Combine
import CoreGraphics
import Network
import Observation
import SwiftUI
import XCTest

@testable import MoviePilot_TV

// MARK: - 配置与判定（纯逻辑）

final class InAppPlaybackModelTests: XCTestCase {
  private func decode<T: Decodable>(_ type: T.Type, _ json: String) throws -> T {
    try JSONDecoder().decode(type, from: Data(json.utf8))
  }

  /// Emby 条目经适配器转换后的样子：协调器只认 `ServerMediaItem`。
  private func embyItem(_ json: String, defaultKind: ServerMediaItem.Kind = .other) throws -> ServerMediaItem {
    try decode(EmbyItem.self, json).serverItem(defaultKind: defaultKind)
  }

  func testLibraryScanFindsTheLibraryByWholeFoldersThenByCategory() {
    let folders = [
      MediaLibraryFolder(id: "tv2", paths: ["/media/电视剧2"]),
      MediaLibraryFolder(id: "tv", paths: ["/mnt/old", "/media/电视剧/"]),
      MediaLibraryFolder(id: "cn", paths: ["/data/国产剧"]),
    ]
    let file = "/media/电视剧/国产剧/试看 (2025)/Season 1/E01.mkv"
    XCTAssertEqual(
      MediaLibraryScan.library(for: TransferredFileLocation(path: file, category: "国产剧"), in: folders), "tv",
      "路径落在哪个媒体库的文件夹里就是哪个；按整级目录比较，「电视剧2」不算")
    XCTAssertEqual(
      MediaLibraryScan.library(
        for: TransferredFileLocation(path: "/downloads/国产剧/试看/E01.mkv", category: "国产剧"), in: folders),
      "cn", "路径对不上时按二级分类目录找，和 MoviePilot 一样")
    XCTAssertNil(
      MediaLibraryScan.library(for: TransferredFileLocation(path: "/downloads/试看/E01.mkv", category: nil), in: folders),
      "都对不上时交给调用方刷新整个库")
    XCTAssertNil(MediaLibraryScan.library(for: TransferredFileLocation(path: nil, category: nil), in: folders))
  }

  func testEmbyMediaFoldersKeepTheReadableLibraries() throws {
    let list = try decode(
      EmbyMediaFolderList.self,
      #"[{"Name":"坏的"},{"Id":"lib-tv","SubFolders":[{"Path":"/media/电视剧"},{"Name":"没路径"}]},{"Id":"lib-x"}]"#)
    XCTAssertEqual(list.folders.map(\.id), ["lib-tv", "lib-x"], "个别媒体库读不出时只丢它")
    XCTAssertEqual(list.folders.map(\.paths), [["/media/电视剧"], []], "没有文件夹的媒体库只是按路径找不到它")
    XCTAssertThrowsError(try decode(EmbyMediaFolderList.self, #"[{"Name":"坏的"}]"#), "一个都读不出时无法识别")
  }

  func testLibraryItemExpectationComparesTypeAndExternalID() throws {
    let movie = try embyItem(
      #"{"Id":"7","Type":"Movie","ProviderIds":{"Tmdb":"222","IMDB":"tt0001","douban_id":" 35 "}}"#)
    let bare = try embyItem(#"{"Id":"8","Type":"Movie"}"#)
    func expect(_ ids: [String: String], type mediaType: String = "电影") -> LibraryItemExpectation {
      LibraryItemExpectation(mediaType: mediaType, externalIDs: ids)
    }
    XCTAssertTrue(expect(["tmdb": "222"]).accepts(movie, strict: true))
    XCTAssertTrue(expect(["themoviedb": "222"]).accepts(movie, strict: true), "themoviedb 与 tmdb 是同一来源")
    XCTAssertFalse(expect(["tmdb": "111"]).accepts(movie, strict: false), "同来源编号对不上")
    XCTAssertFalse(expect(["tmdb": "222", "imdb": "tt9999"]).accepts(movie, strict: false), "任一编号冲突都不算")
    XCTAssertTrue(expect(["imdb": "TT0001"]).accepts(movie, strict: true), "键名和编号不区分大小写")
    XCTAssertTrue(expect(["douban": "35"]).accepts(movie, strict: true), "认 douban_id 写法，去掉首尾空白")
    XCTAssertFalse(expect(["tmdb": "222"], type: "电视剧").accepts(movie, strict: false), "类型不符")

    XCTAssertTrue(expect(["tmdb": "222"]).accepts(bare, strict: false), "一台服务器：没有编号也算")
    XCTAssertFalse(expect(["tmdb": "222"]).accepts(bare, strict: true), "多台服务器：没有编号能对上不算")
    XCTAssertTrue(expect([:]).accepts(bare, strict: true), "详情页没有外部编号时只能比类型")
  }

  @MainActor
  func testPlaybackVersionsListOnlyDirectlyPlayableSourcesWithNames() throws {
    let info = try decode(
      EmbyPlaybackInfo.self,
      #"{"MediaSources":[{"Id":"a","Name":"4K HDR","Container":"mkv","Protocol":"File","MediaStreams":[]},{"Id":" ","Name":"缺少编号","Protocol":"Http","MediaStreams":[]},{"Id":"c","Name":"1080p","Container":"mp4","Protocol":"File","MediaStreams":[]}]}"#)
    let versions = MediaSession.versions(of: info.mediaSources.map { $0.serverSource() })
    XCTAssertEqual(versions.map(\.id), ["a", "c"], "缺少有效编号的片源无法指定，不列出")
    XCTAssertEqual(versions.map(\.displayTitle), ["4K HDR", "1080p"])
  }

  @MainActor
  func testPlaybackVersionsPutConfirmedExtrasLastWithLength() {
    let versions = MediaSession.versions(of: [
      ServerMediaSource(id: "featurette", name: "1080p 花絮", runtimeSeconds: 12 * 60 + 20),
      ServerMediaSource(id: "movie", name: "4K HDR", runtimeSeconds: 7200),
      ServerMediaSource(id: "unknown", name: "720p"),
      ServerMediaSource(id: "", name: "缺少编号", unsupportedReason: .noSource, runtimeSeconds: 7200),
    ])
    XCTAssertEqual(versions.map(\.id), ["movie", "unknown", "featurette"], "短版本排到最后，读不到片长的不动")
    XCTAssertEqual(versions.map(\.displayTitle), ["4K HDR", "720p", "1080p 花絮 · 12 分钟"])

    let unnamed = MediaSession.versions(of: [
      ServerMediaSource(id: "movie", runtimeSeconds: 7200), ServerMediaSource(id: "sample", runtimeSeconds: 20),
      ServerMediaSource(id: "blank", name: "  ", runtimeSeconds: 740),
    ])
    XCTAssertEqual(
      unnamed.map(\.displayTitle), [String.emptyDash, "不到 1 分钟", "12 分钟"], "没有版本名或版本名是空白时只显示片长")
  }

  func testPrimaryIdentityDecidesWhenTheServerMisidentifiedAnotherSource() throws {
    // Emby 把 TVDB 刮成了别的条目（TMDB、IMDb 都对）：MoviePilot 按 TMDB 判断已入库，这里也按主身份认。
    let media = MediaInfo(
      tmdb_id: 63926, imdb_id: "tt4508902", tvdb_id: 293088, source: "themoviedb", media_id: "63926", type: "电视剧")
    let expected = LibraryItemExpectation(media: media)
    XCTAssertEqual(expected.primarySource, "tmdb")
    let wrongTVDB = try embyItem(
      #"{"Id":"s1","Type":"Series","ProviderIds":{"Tmdb":"63926","Imdb":"tt4508902","Tvdb":"362966"}}"#)
    XCTAssertTrue(expected.accepts(wrongTVDB, strict: true))
    let wrongTMDB = try embyItem(
      #"{"Id":"s2","Type":"Series","ProviderIds":{"Tmdb":"1","Imdb":"tt4508902","Tvdb":"293088"}}"#)
    XCTAssertFalse(expected.accepts(wrongTMDB, strict: false), "主身份对不上，其他编号再对也不是")
    let noTMDB = try embyItem(#"{"Id":"s3","Type":"Series","ProviderIds":{"Imdb":"tt4508902","Tvdb":"362966"}}"#)
    XCTAssertFalse(expected.accepts(noTMDB, strict: false), "没带主身份时任一编号冲突都不算")
    let movie = try embyItem(#"{"Id":"m","Type":"Movie","ProviderIds":{"Tmdb":"63926"}}"#)
    XCTAssertFalse(expected.accepts(movie, strict: false), "类型不符")
  }

  func testLibraryItemExpectationCollectsDetailExternalIDs() {
    let media = MediaInfo(
      tmdb_id: 222, douban_id: "35", imdb_id: " tt0001 ", tvdb_id: 9, source: "themoviedb", media_id: "222",
      type: "电视剧")
    let expected = LibraryItemExpectation(media: media)
    XCTAssertEqual(expected.kind, .series)
    XCTAssertEqual(expected.externalIDs, ["tmdb": "222", "douban": "35", "imdb": "tt0001", "tvdb": "9"])
    XCTAssertEqual(
      EmbyServerConnection.providerSearchKeys(for: expected), ["tmdb.222", "imdb.tt0001", "tvdb.9"],
      "只搜 Emby 刮削器会写的来源")
  }

  @MainActor
  func testEngineGeneratedTrackNamesAreNotUsedAsTitles() {
    // 片源没写标题时引擎自己拼名字，不能当成片源写的标题显示（否则界面会出现「CHI (subrip)」这种名字）。
    XCTAssertNil(
      PlayerTrack.title(fromEngineName: "CHI (subrip)", language: "chi", codec: "subrip", isExternal: false))
    XCTAssertNil(
      PlayerTrack.title(
        fromEngineName: "Track 3 (hdmv_pgs_subtitle)", language: nil, codec: "hdmv_pgs_subtitle", isExternal: false))
    XCTAssertNil(PlayerTrack.title(fromEngineName: "  ", language: nil, codec: "aac", isExternal: false))
    // 外挂轨没有标题时引擎用「External N」或本地化语言名顶上，也不能当成标题；内嵌轨不过滤这两种。
    XCTAssertNil(PlayerTrack.title(fromEngineName: "External 1", language: nil, codec: "subrip", isExternal: true))
    if let localized = Locale.current.localizedString(forIdentifier: "chi") {
      XCTAssertNil(PlayerTrack.title(fromEngineName: localized, language: "chi", codec: "subrip", isExternal: true))
    }
    // 内嵌轨的标题是片源真写的：中文系统下 zh-Hans 的本地化名就是「简体中文」，不能当成引擎默认名丢掉。
    XCTAssertEqual(
      PlayerTrack.title(fromEngineName: "简体中文", language: "zh-Hans", codec: "ass", isExternal: false), "简体中文")
    if let simplified = Locale.current.localizedString(forIdentifier: "zh-Hans"),
      let traditional = Locale.current.localizedString(forIdentifier: "zh-Hant")
    {
      XCTAssertNil(
        PlayerTrack.title(fromEngineName: simplified, language: "zh-Hans", codec: "ass", isExternal: true))
      XCTAssertNil(
        PlayerTrack.title(fromEngineName: traditional, language: "zh-Hant", codec: "ass", isExternal: true))
    }
    XCTAssertEqual(
      PlayerTrack.title(fromEngineName: "简体中文", language: "chi", codec: "ass", isExternal: false), "简体中文")
    XCTAssertEqual(
      PlayerTrack.title(fromEngineName: "Track 3 (Director)", language: nil, codec: "aac", isExternal: false),
      "Track 3 (Director)", "片源自己写的标题恰好以 Track 开头时照常显示")

    let untitled = PlayerTrack(id: 2, language: "chi", codec: "subrip", isForced: true)
    XCTAssertTrue(PlayerTrackLabel.text(for: untitled, index: 0).hasSuffix("SUBRIP · 强制"))
    let titled = PlayerTrack(id: 3, title: "国语 5.1", language: "chi", codec: "eac3", isExternal: true)
    XCTAssertEqual(PlayerTrackLabel.text(for: titled, index: 1), "国语 5.1 · 外挂", "写了标题就只用标题")
    XCTAssertEqual(PlayerTrackLabel.text(for: PlayerTrack(id: 4, codec: "aac"), index: 2), "轨道 3 · AAC")
    let externalUntitled = PlayerTrack(id: 5, language: "chi", codec: "subrip", isExternal: true)
    let languageLabel =
      Locale.current.localizedString(forIdentifier: "chi")
      ?? Locale.current.localizedString(forLanguageCode: "chi") ?? "chi"
    XCTAssertEqual(
      PlayerTrackLabel.text(for: externalUntitled, index: 3), "\(languageLabel) · SUBRIP · 外挂",
      "没有标题的外挂轨按语言 + 编码显示，不出现「External N」")
    // 中文系统下只按语言代码取会把简繁都显示成「中文」，必须按完整标识取本地化名。
    let simplifiedLabel = PlayerTrackLabel.text(
      for: PlayerTrack(id: 6, language: "zh-Hans", codec: "ass", isExternal: true), index: 4)
    let traditionalLabel = PlayerTrackLabel.text(
      for: PlayerTrack(id: 7, language: "zh-Hant", codec: "ass", isExternal: true), index: 5)
    XCTAssertNotEqual(simplifiedLabel, traditionalLabel, "简繁中文在菜单里要能分开")
  }

  @MainActor
  func testOnlySubtitlesCoveringThePictureTimeAreShownAndOffsetShiftsThem() {
    let presentation = SubtitlePresentation()
    func text(_ id: Int, _ value: String, alignment: Int? = nil) -> SubtitleSnapshot.TextCue {
      SubtitleSnapshot.TextCue(id: id, spans: [SubtitleSpan(text: value)], alignment: alignment, position: nil)
    }
    do {
      presentation.update(cues: [
        TimedSubtitle(start: 10, end: 12, content: .text(text(1, "第一句"))),
        TimedSubtitle(start: 11.5, end: 14, content: .text(text(2, "第二句", alignment: 8))),
      ])
      presentation.update(time: 9.9)
      XCTAssertNil(presentation.snapshot, "还没到第一句")
      presentation.update(time: 10)
      XCTAssertEqual(presentation.snapshot?.texts.map(\.id), [1])
      presentation.update(time: 11.6)
      XCTAssertEqual(presentation.snapshot?.texts.map(\.id), [1, 2], "重叠时两句都显示")
      XCTAssertEqual(presentation.snapshot?.text, "第一句\n第二句")
      presentation.update(time: 12)
      XCTAssertEqual(presentation.snapshot?.texts.map(\.id), [2], "结束时间不含在内")

      presentation.delay = 2
      XCTAssertEqual(presentation.snapshot?.texts.map(\.id), [1], "字幕延迟 +2 秒：12 秒时显示 10 秒那句")
      presentation.update(time: 9)
      presentation.delay = -1
      XCTAssertEqual(presentation.snapshot?.texts.map(\.id), [1], "字幕延迟 -1 秒：9 秒时提前显示 10 秒那句")
      presentation.reset()
      XCTAssertNil(presentation.snapshot, "换条目时清空")
      presentation.update(time: 11)
      XCTAssertNil(presentation.snapshot, "清空后没有字幕可显示")
    }
  }

  /// 只断言交给引擎的前向预读窗口（`maximumSubtitleAdvanceSeconds`）在各时机设对；
  /// 设值后引擎是否真的开始或停止读取由 AetherEngine 自己的测试覆盖，这里不起播真实片源。
  @MainActor
  func testSubtitleAdvanceReachIsDeclaredOnlyForNegativeDelayAndResetsOnStopAndLoad() throws {
    let player = AetherPlayer()
    defer { player.stop() }
    let item = MediaPlayerItem(
      baseItem: BaseItemDto(id: "m1"),
      source: ServerMediaSource(id: "src1", container: "mkv"),
      player: player,
      startSeconds: 0)

    XCTAssertEqual(try XCTUnwrap(player.subtitleAdvanceSecondsForTesting), 0, "起播前不开启前向预读")

    item.subtitleOffset = .milliseconds(1500)
    XCTAssertEqual(player.subtitles.delay, 1.5, accuracy: 0.0001)
    XCTAssertEqual(player.subtitleAdvanceSecondsForTesting, 0, "正延迟只需要身后已解码的字幕，不开启前向预读")

    item.subtitleOffset = .milliseconds(-500)
    XCTAssertEqual(player.subtitles.delay, -0.5, accuracy: 0.0001)
    XCTAssertEqual(player.subtitleAdvanceSecondsForTesting, AetherPlayer.subtitleOffsetLimit, "负延迟开启前向预读")

    item.subtitleOffset = .milliseconds(-8000)
    XCTAssertEqual(player.subtitles.delay, -AetherPlayer.subtitleOffsetLimit, accuracy: 0.0001)
    XCTAssertEqual(player.subtitleAdvanceSecondsForTesting, AetherPlayer.subtitleOffsetLimit)

    item.subtitleOffset = .zero
    XCTAssertEqual(player.subtitles.delay, 0, accuracy: 0.0001)
    XCTAssertEqual(player.subtitleAdvanceSecondsForTesting, 0, "调回 0 立刻关闭前向预读")

    item.subtitleOffset = .milliseconds(-1000)
    XCTAssertEqual(player.subtitleAdvanceSecondsForTesting, AetherPlayer.subtitleOffsetLimit)
    player.stop()
    XCTAssertEqual(player.subtitles.delay, 0, accuracy: 0.0001)
    XCTAssertEqual(player.subtitleAdvanceSecondsForTesting, 0, "停止播放时关闭前向预读")

    item.subtitleOffset = .milliseconds(-1000)
    XCTAssertEqual(player.subtitleAdvanceSecondsForTesting, AetherPlayer.subtitleOffsetLimit)
    let nextURL = try XCTUnwrap(URL(string: "http://127.0.0.1:1/next.mkv"))
    player.load(
      PlaybackPayload(media: .url(nextURL)), startTime: nil, selection: TrackSelectionPolicy())
    XCTAssertEqual(player.subtitles.delay, 0, accuracy: 0.0001)
    XCTAssertEqual(player.subtitleAdvanceSecondsForTesting, 0, "载入新条目时关闭前向预读")
  }

  @MainActor
  func testSubtitleDelaySupplementAvoidsBottomSubtitlesAndScalesForLetterboxVideo() {
    let subtitle = PlaybackAdjustmentSupplement.subtitleOffset
    let secondarySubtitle = PlaybackAdjustmentSupplement.secondarySubtitleOffset
    let audio = PlaybackAdjustmentSupplement.audioOffset

    XCTAssertGreaterThan(PlayerPanelLayout.subtitleOffsetExtraHeight, 0)
    XCTAssertTrue(subtitle.avoidsBottomSubtitles)
    // 第二字幕面板不可达（`supportsSecondarySubtitles` 恒 false），保持默认不避让。
    XCTAssertFalse(secondarySubtitle.avoidsBottomSubtitles)
    XCTAssertFalse(audio.avoidsBottomSubtitles)

    XCTAssertEqual(subtitle.displayTitle, L10n.subtitleDelay)
    XCTAssertEqual(secondarySubtitle.displayTitle, L10n.secondarySubtitleDelay)
    XCTAssertEqual(audio.displayTitle, L10n.audioDelay)
    XCTAssertEqual(VideoPlayerActionButton.subtitleOffset.displayTitle, L10n.subtitleDelay)
    XCTAssertEqual(VideoPlayerActionButton.audioOffset.displayTitle, L10n.audioDelay)

    let viewport = CGSize(width: 1920, height: 1080)
    let base = PlayerPanelLayout.subtitleOffsetExtraHeight

    XCTAssertEqual(
      PlayerPanelLayout.subtitleAvoidanceExtraHeight(in: viewport, videoSize: CGSize(width: 1920, height: 1080)),
      base, accuracy: 0.01, "16:9 全幅沿用基准额外高度")
    XCTAssertEqual(
      PlayerPanelLayout.subtitleAvoidanceExtraHeight(in: viewport, videoSize: CGSize(width: 1440, height: 1080)),
      base, accuracy: 0.01, "4:3 画面底边与屏幕齐平，不额外多抬")
    XCTAssertEqual(
      PlayerPanelLayout.subtitleAvoidanceExtraHeight(in: viewport, videoSize: .zero),
      base, accuracy: 0.01, "还没读到视频尺寸时回退基准值")

    // 2.39:1（1920×803）在适应画面下有效画面落在 y=138.5..941.5，字幕底边上移 124.65pt。
    let scopeExtra = PlayerPanelLayout.subtitleAvoidanceExtraHeight(
      in: viewport, videoSize: CGSize(width: 1920, height: 803))
    XCTAssertEqual(scopeExtra, base + 124.65, accuracy: 0.2, "2.39:1 宽银幕叠加字幕底边相对全屏的上移量")
    XCTAssertLessThan(
      PlayerPanelLayout.expandedHeight(bottomInset: ViewLayout.platformDefault.edgePadding) + scopeExtra,
      viewport.height - ViewLayout.platformDefault.edgePadding,
      "2.39:1 抬高后容器仍落在顶部安全区内")

    // 1.85:1（1920×1038）只按实际黑边略微抬高。
    let flatExtra = PlayerPanelLayout.subtitleAvoidanceExtraHeight(
      in: viewport, videoSize: CGSize(width: 1920, height: 1038))
    XCTAssertEqual(flatExtra, base + 18.9, accuracy: 0.2)

  }

  /// 进度条拖到接近或到达片尾时，进度填充宽 `width * progress + height` 不能反过来撑宽整条轨道。
  @MainActor
  func testCapsuleProgressViewStyleKeepsTrackWidthAtAndNearEnd() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)

    for (label, progress, secondary, neutral) in [
      ("片尾前 98%", 0.98, nil as Double?, nil as Double?),
      ("片尾 100%", 1.0, nil as Double?, nil as Double?),
      ("拖动预览到 100%", 0.5, 1.0 as Double?, nil as Double?),
      ("双向滑杆满幅", 1.0, nil as Double?, 0.5 as Double?),
    ] {
      var measuredWidths: [CGFloat] = []
      let view = ProgressView(value: progress, total: 1)
        .progressViewStyle(
          CapsuleProgressViewStyle(
            secondaryProgress: secondary,
            cornerStyle: .round,
            tickProgress: neutral,
            neutralProgress: neutral
          )
        )
        .onGeometryChange(for: CGFloat.self, of: \.size.width) { width in
          measuredWidths.append(width)
        }
        .frame(width: 800, height: 20)

      let host = UIHostingController(rootView: view)
      let window = UIWindow(windowScene: scene)
      window.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
      window.rootViewController = host
      window.makeKeyAndVisible()
      host.view.layoutIfNeeded()
      try await Task.sleep(for: .milliseconds(300))
      host.view.layoutIfNeeded()
      window.isHidden = true
      window.rootViewController = nil

      let maxWidth = try XCTUnwrap(measuredWidths.max(), "\(label) 应测量到轨道宽度")
      XCTAssertEqual(maxWidth, 800, accuracy: 0.5, "\(label) 轨道宽度不得超出提议宽度 800（实测 \(measuredWidths.suffix(5))）")
    }
  }

  func testPartTimelineUsesMeasuredDurationAndMapsExactBoundaries() throws {
    var parts = [30.0, 120.0, 60.0].enumerated().map { i, duration in
      PlaybackPart(ServerMediaItem(id: "p\(i)", kind: .other, runtimeSeconds: duration))
    }
    let timeline = try XCTUnwrap(PlaybackTimeline(parts: parts, currentID: "p1", currentDuration: .seconds(90)))
    XCTAssertEqual(timeline.duration, .seconds(180))
    XCTAssertEqual(timeline.elapsed(.seconds(45)), .seconds(75))
    XCTAssertEqual(timeline.ranges, [0..<(1.0 / 6), (1.0 / 6)..<(2.0 / 3), (2.0 / 3)..<1])
    for (input, id, local) in [(-1, "p0", 0), (29, "p0", 29), (30, "p1", 0), (120, "p2", 0), (200, "p2", 60)] {
      let target = timeline.target(at: .seconds(input))
      XCTAssertEqual(target.id, id)
      XCTAssertEqual(target.local, .seconds(local))
    }
    XCTAssertNil(PlaybackTimeline(parts: parts, currentID: "absent", currentDuration: .seconds(60)))
    XCTAssertNil(PlaybackTimeline(parts: [parts[0]], currentID: "p0", currentDuration: nil))
    for missing in [nil, 0, -1, Double.infinity, Double.nan] {
      parts[2].runtimeSeconds = missing
      XCTAssertNil(PlaybackTimeline(parts: parts, currentID: "p1", currentDuration: .seconds(90)))
      XCTAssertNotNil(PlaybackTimeline(parts: parts, currentID: "p2", currentDuration: .seconds(60)))
    }
  }

  func testBitmapSubtitleCanvasIsMappedOntoThePicture() {
    // 1920x1080 的 PGS 画布放到裁过黑边的 1920x800 画面上：按宽度对齐、上下居中，底部黑边里的字幕落到画面之外。
    let frame = SubtitlePresentation.pictureFrame(
      of: CGRect(x: 0.25, y: 0.9, width: 0.5, height: 0.05), canvas: CGSize(width: 1920, height: 1080),
      codedVideo: CGSize(width: 1920, height: 800))
    XCTAssertEqual(frame.minX, 0.25, accuracy: 0.0001)
    XCTAssertEqual(frame.width, 0.5, accuracy: 0.0001)
    XCTAssertEqual(frame.minY, (-140 + 0.9 * 1080) / 800, accuracy: 0.0001)
    XCTAssertEqual(frame.height, 0.05 * 1080 / 800, accuracy: 0.0001)

    let same = CGRect(x: 0.1, y: 0.8, width: 0.3, height: 0.1)
    XCTAssertEqual(
      SubtitlePresentation.pictureFrame(of: same, canvas: .zero, codedVideo: CGSize(width: 1920, height: 1080)), same,
      "画布未知时当作画布就是画面")
    XCTAssertEqual(
      SubtitlePresentation.pictureFrame(of: same, canvas: CGSize(width: 1920, height: 1080), codedVideo: .zero), same)
  }

  func testReportedPositionWaitsForThePlayerToConfirmIt() {
    XCTAssertEqual(
      PlaybackSession.reportedPosition(confirmed: nil, startPosition: 1800), 1800,
      "首帧出来前（引擎的时钟这时是 0）按起播位置上报，不把续播点写成 0")
    XCTAssertEqual(PlaybackSession.reportedPosition(confirmed: 1834.5, startPosition: 1800), 1834.5)
    XCTAssertEqual(PlaybackSession.reportedPosition(confirmed: 0, startPosition: 1800), 0, "确认过的 0 照常上报")
    XCTAssertEqual(PlaybackSession.reportedPosition(confirmed: .nan, startPosition: 1800), 0)
    XCTAssertEqual(PlaybackSession.reportedPosition(confirmed: -3, startPosition: 1800), 0)
  }

  func testStreamHostDeviceAndKeyAreMaskedInEngineLogs() throws {
    let url = try XCTUnwrap(
      URL(
        string:
          "https://emby.home.example:8920/emby/Videos/m1/stream.mkv?Static=true&MediaSourceId=src1&DeviceId=dev-123&api_key=k-456&PlaySessionId=ps1"
      ))
    XCTAssertEqual(PlaybackEngineLog.secrets(in: url), ["emby.home.example", "dev-123", "k-456"])
    XCTAssertEqual(
      PlaybackEngineLog.secrets(in: try XCTUnwrap(URL(string: "http://192.168.1.2:8096/Videos/m1/stream?Static=true"))),
      ["192.168.1.2"], "没有设备标识和密钥时只遮主机")
  }

  @MainActor
  func testSubtitleAlignmentFollowsASSNumpad() {
    XCTAssertEqual(SubtitleAnchor.alignment(nil), 2, "没给对齐时放在底部居中")
    XCTAssertEqual(SubtitleAnchor.alignment(0), 2)
    XCTAssertEqual(SubtitleAnchor.frameAlignment(8), .top)
    XCTAssertEqual(SubtitleAnchor.frameAlignment(1), .bottomLeading)
    XCTAssertEqual(SubtitleAnchor.frameAlignment(6), .trailing)
    XCTAssertEqual(SubtitleAnchor.textAlignment(7), .leading)
  }

  func testLibraryItemExpectationIgnoresInvalidExternalIDs() throws {
    // 详情里 TMDB 为 0、TVDB 为负数：都是占位，不能拿去和 Emby 上的真实编号比。
    let media = MediaInfo(tmdb_id: 0, douban_id: "0", imdb_id: "tt123456", tvdb_id: -3, source: "themoviedb", type: "电影")
    let expected = LibraryItemExpectation(media: media)
    XCTAssertEqual(expected.externalIDs, ["imdb": "tt123456"])
    XCTAssertEqual(EmbyServerConnection.providerSearchKeys(for: expected), ["imdb.tt123456"], "不搜 tmdb.0")
    let movie = try embyItem(#"{"Id":"7","Type":"Movie","ProviderIds":{"Tmdb":"222","Imdb":"tt123456"}}"#)
    XCTAssertTrue(expected.accepts(movie, strict: true), "IMDb 对上了，TMDB 的 0 不算冲突")

    let negativeIdentity = LibraryItemExpectation(
      media: MediaInfo(tmdb_id: -5, imdb_id: "tt123456", source: "themoviedb", type: "电影"))
    XCTAssertEqual(negativeIdentity.externalIDs, ["imdb": "tt123456"], "主身份是负数编号时也不收")
    XCTAssertEqual(
      LibraryItemExpectation(mediaType: "电影", externalIDs: ["tvdb": "abc", "bangumi": " 0 ", "imdb": " "]).externalIDs,
      [:], "数字来源要正整数，空白与 0 都不收")

    // Emby 那边写成 0 的编号同样按没有处理。
    let zeroOnServer = try embyItem(#"{"Id":"8","Type":"Movie","ProviderIds":{"Tmdb":"0","Imdb":"tt123456"}}"#)
    XCTAssertNil(zeroOnServer.externalID(for: "tmdb"))
    XCTAssertTrue(
      LibraryItemExpectation(mediaType: "电影", externalIDs: ["tmdb": "222", "imdb": "tt123456"])
        .accepts(zeroOnServer, strict: true))
  }

  func testConnectionConfigReadsAlternateKeyNamesAndIgnoresBlankOrMistypedFields() throws {
    let standard = try decode(
      MediaServerConnectionConfig.self,
      #"{"host":" http://10.0.0.2:8096 ","play_host":"https://emby.example.com/emby/","apikey":"k1","username":"admin"}"#
    )
    XCTAssertEqual(standard.host, "http://10.0.0.2:8096")
    XCTAssertEqual(standard.playHost, "https://emby.example.com/emby/")
    XCTAssertEqual(standard.apiKey, "k1")
    XCTAssertEqual(standard.username, "admin")

    XCTAssertEqual(try decode(MediaServerConnectionConfig.self, #"{"api_key":"k2"}"#).apiKey, "k2")
    XCTAssertEqual(try decode(MediaServerConnectionConfig.self, #"{"token":"k3"}"#).apiKey, "k3")
    // 空白首选值不能遮住后面的有效值；类型不符按未配置处理，不拖垮整条配置。
    let mixed = try decode(
      MediaServerConnectionConfig.self, #"{"apikey":"  ","api_key":"k4","host":123,"play_host":null}"#)
    XCTAssertEqual(mixed.apiKey, "k4")
    XCTAssertNil(mixed.host)
    XCTAssertNil(mixed.playHost)
  }

  @MainActor
  func testMediaServerListSurvivesMalformedConfigAndGatesInAppPlayback() throws {
    let servers = try decode(
      [MediaServerConf].self,
      #"""
      [
        {"name":"emby","type":"emby","enabled":true,"config":{"host":"10.0.0.2:8096","apikey":"k"}},
        {"name":"broken","type":"emby","enabled":true,"config":["unexpected"]},
        {"name":"disabled","type":"emby","enabled":false,"config":{"host":"10.0.0.3","apikey":"k"}},
        {"name":"nokey","type":"emby","enabled":true,"config":{"host":"10.0.0.4"}},
        {"name":"nohost","type":"emby","enabled":true,"config":{"apikey":"k"}},
        {"name":"plex","type":"plex","enabled":true,"config":{"host":"10.0.0.5","token":"k"}},
        {"name":"legacy","type":"emby","enabled":"true"}
      ]
      """#)
    XCTAssertEqual(servers.map(\.name), ["emby", "broken", "disabled", "nokey", "nohost", "plex", "legacy"])
    XCTAssertNil(servers[1].config)
    let pool = PlaybackServerPool(apiService: APIService.isolatedTestingInstance())
    XCTAssertEqual(pool.catalog(in: servers).playable.map(\.name), ["emby"])
  }

  @MainActor
  func testMediaServerConfigListDropsEntriesWithoutNameOrType() throws {
    let config = try decode(
      MediaServerConfigList.self,
      #"""
      {"value":[
        {"name":"emby","type":"emby","enabled":true,"config":{"host":"10.0.0.2:8096","apikey":"k"}},
        {"type":"emby","enabled":true},
        {"name":null,"type":"emby","enabled":true},
        {"name":"jellyfin","type":null,"enabled":true},
        {"name":"未选类型","enabled":true},
        {"name":"","type":"emby","enabled":"true"},
        {"name":"   ","type":"emby","enabled":true},
        {"name":"空白类型","type":"   ","enabled":true,"config":{"host":"10.0.0.9:8096","apikey":"k"}},
        {"name":123,"type":"emby","enabled":true},
        {"name":"plex","type":"plex","enabled":false}
      ]}
      """#)
    // 纯空白名称仍是后端 `/mediaserver/*` 的合法寻址键；纯空白类型在后端也只做真值判断，
    // 不能让配置少算一台启用服务器。两者都保留原值，能否播放由播放层判断。
    XCTAssertEqual(config.value.map(\.name), ["emby", "   ", "空白类型", "plex"])
    let pool = PlaybackServerPool(apiService: APIService.isolatedTestingInstance())
    let catalog = pool.catalog(in: config.value)
    XCTAssertEqual(
      catalog.enabledServerNames, ["emby", "   ", "空白类型"], "停用的 plex 不计入启用集合")
    XCTAssertTrue(catalog.requiresStrictMatch, "空白名称/类型的启用服务器也要参与多服务器判定")
    XCTAssertEqual(catalog.itemIDPolicy(on: "emby"), .multiple, "启用服务器多于一小时按多服务器核对")
    XCTAssertEqual(catalog.playable.map(\.name), ["emby"])
  }

  @MainActor
  func testBlankTypeServerCountsForStrictMatchButIsNotReadOrPlayed() throws {
    let config = try decode(
      MediaServerConfigList.self,
      #"""
      {"value":[
        {"name":"emby","type":"emby","enabled":true,"config":{"host":"10.0.0.2:8096","apikey":"k"}},
        {"name":"空白类型","type":"   ","enabled":true,"config":{"host":"10.0.0.9:8096","apikey":"k"}}
      ]}
      """#)
    let pool = PlaybackServerPool(apiService: APIService.isolatedTestingInstance())
    let catalog = pool.catalog(in: config.value)
    XCTAssertEqual(catalog.enabledServerNames, ["emby", "空白类型"])
    XCTAssertEqual(catalog.readableServerNames, ["emby"], "空白类型没有后端模块实例，不能发首页请求")
    XCTAssertTrue(catalog.requiresStrictMatch, "一台可播 + 一台空白类型也要按多服务器核对条目 ID")
    XCTAssertEqual(catalog.itemIDPolicy(on: "emby"), .multiple)
    XCTAssertEqual(catalog.server(named: "空白类型")?.unavailableReason, .unsupportedType)
    XCTAssertEqual(catalog.playable.map(\.name), ["emby"])
  }

  func testMediaServerConfigListAllowsAnEntirelyUnusableList() throws {
    let config = try decode(
      MediaServerConfigList.self,
      #"{"value":[{"name":null,"type":"emby"},{"type":"emby"},{"name":"没有类型"},{"name":"","type":"plex"}]}"#)
    XCTAssertTrue(config.value.isEmpty)
  }

  func testMediaServerConfigListTreatsNullValueAsEmpty() throws {
    XCTAssertTrue(try decode(MediaServerConfigList.self, #"{"value":null}"#).value.isEmpty)
  }

  /// 后端始终返回 `value` 键；缺键说明回包不是这个接口，不能静默当成没有服务器。
  func testMediaServerConfigListRejectsMissingValueKey() {
    XCTAssertThrowsError(try decode(MediaServerConfigList.self, #"{}"#))
    XCTAssertThrowsError(
      try decode(MediaServerConfigList.self, #"{"success":true,"data":null}"#))
    XCTAssertThrowsError(try decode(MediaServerConfigList.self, #"{"error":"upstream down"}"#))
  }

  func testMediaServerConfigListRejectsNonArrayValue() {
    XCTAssertThrowsError(try decode(MediaServerConfigList.self, #"{"value":"oops"}"#))
  }

  func testWrappedMediaServerResponseKeepsValidServersWhenOneEntryIsSparse() throws {
    let response = try decode(
      ApiResponse<MediaServerConfigList>.self,
      #"""
      {"success":true,"data":{"value":[
        {"name":"emby","type":"emby","enabled":true,"config":{"host":"10.0.0.2:8096","apikey":"k"}},
        {"name":null,"type":"emby","enabled":true}
      ]}}
      """#)
    XCTAssertEqual(response.data?.value.map(\.name), ["emby"])
  }

  /// 后端未配置媒体服务器时的真实回包（`get_setting` 返回 `data.value: null`）。
  func testWrappedMediaServerResponseTreatsNullValueAsEmpty() throws {
    let response = try decode(
      ApiResponse<MediaServerConfigList>.self, #"{"success":true,"data":{"value":null}}"#)
    XCTAssertEqual(response.data?.value.map(\.name), [])
  }

  func testConfigDescriptionNeverContainsAPIKey() throws {
    let server = try decode(
      MediaServerConf.self,
      #"{"name":"emby","type":"emby","enabled":true,"config":{"host":"10.0.0.2","apikey":"secret-key-123"}}"#)
    XCTAssertFalse(String(describing: server).contains("secret-key-123"))
    XCTAssertFalse(String(reflecting: server).contains("secret-key-123"))
    XCTAssertFalse("\(server.config!)".contains("secret-key-123"))
  }

  func testBaseURLNormalizationKeepsReverseProxyPrefix() {
    XCTAssertEqual(MediaServerBaseURL.normalized("192.168.1.2:8096")?.absoluteString, "http://192.168.1.2:8096")
    XCTAssertEqual(
      MediaServerBaseURL.normalized(" https://media.example.com/emby/ ")?.absoluteString,
      "https://media.example.com/emby")
    XCTAssertEqual(
      MediaServerBaseURL.normalized("HTTPS://media.example.com/emby/?x=1#web")?.absoluteString,
      "HTTPS://media.example.com/emby")
    XCTAssertNil(MediaServerBaseURL.normalized("   "))
    XCTAssertNil(MediaServerBaseURL.normalized(nil))

    let config = MediaServerConnectionConfig(
      host: "http://10.0.0.2:8096/", playHost: "10.0.0.2:8096", apiKey: "k", username: nil)
    XCTAssertEqual(config.candidateBaseURLs.map(\.absoluteString), ["http://10.0.0.2:8096"])
  }

  func testEmbyUserSelectionMatchesMoviePilotOrder() {
    let users = [
      EmbyUser(id: "1", name: "guest", isAdministrator: false),
      EmbyUser(id: "2", name: "root", isAdministrator: true),
      EmbyUser(id: "3", name: "admin", isAdministrator: false),
    ]
    XCTAssertEqual(EmbyUser.select(from: users, preferredNames: ["admin", "guest"])?.id, "3")
    XCTAssertEqual(EmbyUser.select(from: users, preferredNames: [nil, "guest"])?.id, "1")
    XCTAssertEqual(EmbyUser.select(from: users, preferredNames: ["nobody", ""])?.id, "2")
    XCTAssertNil(
      EmbyUser.select(
        from: [EmbyUser(id: "1", name: "guest", isAdministrator: false)], preferredNames: ["x"]))
  }

  func testSeriesVersionMatchesUniqueLabelThenCompleteVideoFeatures() throws {
    let sources = try decode(EmbyPlaybackInfo.self, #"""
      {"MediaSources":[
        {"Id":"original","Name":"剧 - 第1集 - 中字","Container":"mkv",
         "MediaStreams":[{"Type":"Video","Width":3840,"ExtendedVideoType":"Hdr10"}]},
        {"Id":"a","Name":"第2集 - 中字","Container":"iso","MediaStreams":[{"Type":"Video","Width":3840,"ExtendedVideoType":"Hdr10"}]},
        {"Id":"b","Name":"第2集 - 中字","Container":"mkv","MediaStreams":[{"Type":"Video","Width":3840,"ExtendedVideoType":"DolbyVision"}]},
        {"Id":"c","Name":"第2集 - tmdbid-555","Container":"mkv","MediaStreams":[{"Type":"Video","Width":4096,"ExtendedVideoType":"HDR10"}]},
        {"Id":"d","Container":"mkv","MediaStreams":[{"Type":"Video","Width":1920,"ExtendedVideoType":"Hdr10"}]},
        {"Id":"e","Container":"mkv","MediaStreams":[{"Type":"Video","Width":3840,"ExtendedVideoType":"Hdr10"}]},
        {"Id":"f","Container":"mkv","MediaStreams":[{"Type":"Video","Width":3840,"ExtendedVideoType":"None"}]}
      ]}
      """#).mediaSources.map { $0.serverSource() }
    let preference = PlaybackVersionPolicy.SeriesPreference(sources[0])
    XCTAssertEqual(preference.label, "中字")
    XCTAssertEqual(preference.resolution, .uhd)
    XCTAssertEqual(preference.dynamicRange, .hdr10)
    XCTAssertNil(sources[3].versionLabel, "刮削编号和自动生成的画质说明都不能作为标签")
    XCTAssertEqual(sources[6].dynamicRange, .sdr)
    XCTAssertEqual(preference.match(in: [sources[1], sources[3]]), "a", "唯一标签优先于画质")
    XCTAssertEqual(preference.match(in: Array(sources[1...4])), "c", "标签重名时在全部正片中按特征找")
    XCTAssertEqual(preference.match(in: [sources[3], sources[4], sources[6]]), "c")
    XCTAssertNil(preference.match(in: Array(sources[1...5])), "特征重名也不能猜")
    XCTAssertNil(preference.match(in: [sources[1], sources[2], sources[4], sources[6]]))
    XCTAssertNil(PlaybackVersionPolicy.SeriesPreference(.init(id: "x")).match(in: [.init(id: "y")]))
  }

  func testSeriesVersionIgnoresExtrasShortCopiesAndUnusableIDs() {
    func copy(_ id: String, _ seconds: Double?, hint: PlaybackVersionPolicy.Hint = .ordinary) -> ServerMediaSource {
      .init(id: id, container: "mkv", runtimeSeconds: seconds, versionHint: hint,
            versionLabel: "中字", videoWidth: 1280, dynamicRange: .sdr)
    }
    let preference = PlaybackVersionPolicy.SeriesPreference(copy("original", 2400))
    let versions: [ServerMediaSource] = [
      .init(id: "main", container: "mkv", runtimeSeconds: 2400),
      copy("short", 1199), copy("extra", 30, hint: .extra), copy("trailer", nil, hint: .extra),
      copy("", 2400), copy("duplicate", 2400), copy("duplicate", 2400),
      .init(id: "unsupported", unsupportedReason: .noSource, versionLabel: "中字"),
    ]
    XCTAssertNil(preference.match(in: versions))
    XCTAssertEqual(preference.match(in: versions + [copy("half", 1200)]), "half")
  }

  @MainActor
  func testVersionStoreKeepsLegacyChoicesAndScopesSeriesWithoutSavingSourceIDs() throws {
    let name = "test.version.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
    defer { defaults.removePersistentDomain(forName: name) }
    let key = AccountPreferenceID.playbackVersionMemory.storageKey(profileKey: "a")
    let legacy = #"[{"file":{"server":"emby","itemID":"old"},"sourceID":"old-id"}]"#
    defaults.set(Data(legacy.utf8), forKey: key)
    let store = PlaybackVersionStore(profile: "a", defaults: defaults, limit: 2)
    let old = ServerFileRef(server: "emby", itemID: "old")
    let first = ServerFileRef(server: "emby", itemID: "first")
    let next = ServerFileRef(server: "emby", itemID: "next")
    func series(_ server: String, _ tmdb: Int?, _ id: String = "s1") throws -> TrackMemoryStore.Identity {
      try XCTUnwrap(TrackMemoryStore.Identity(
        item: .init(id: "e1", kind: .episode, externalIDs: ["tmdb": "555"], seriesID: id),
        server: server, workTMDBID: tmdb))
    }
    let local = try series("emby", nil)
    let known = try series("emby", 100)
    let source = ServerMediaSource(id: "first-source-id", container: "mkv", versionLabel: "4K")
    let candidates = [ServerMediaSource(id: "new-id", container: "mkv", versionLabel: "4K")]
    XCTAssertEqual(store.preference(for: old), .remembered("old-id"))
    store.remember(source.id, for: first, series: local, in: [source])
    XCTAssertEqual(store.preference(for: old), .remembered("old-id"))
    XCTAssertEqual(store.preference(for: old, series: known, in: candidates), .remembered("new-id"), "旧编号消失时再查整剧")
    XCTAssertEqual(store.preference(for: next, series: try series("other", nil), in: candidates), .automatic)
    store.remember(source.id, for: first, series: known, in: [source])
    XCTAssertTrue(store.forget(source.id, for: first))
    let data = try XCTUnwrap(defaults.data(forKey: key))
    XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(source.id))
    XCTAssertEqual(store.preference(for: next, series: local, in: candidates), .remembered("new-id"))
    XCTAssertEqual(store.preference(for: next, series: try series("other", 100), in: candidates), .remembered("new-id"))
    XCTAssertEqual(store.preference(for: next, series: try series("emby", 555), in: candidates), .automatic)
    for i in 2...3 {
      let identity = try series("emby", 100 + i, "s\(i)")
      store.remember(source.id, for: first, series: identity, in: [source])
    }
    XCTAssertEqual(store.preference(for: next, series: known, in: candidates), .automatic, "按剧淘汰最旧的偏好")
    XCTAssertEqual(store.preference(for: old), .remembered("old-id"), "整剧偏好不挤占单集名额")
  }

  @MainActor
  func testDiscRecognitionAndVersionLabelsFromPlaybackInfo() throws {
    let sources = try decode(EmbyPlaybackInfo.self, #"""
      {"MediaSources":[
        {"Id":"m","Name":"电影 (2025) - 2160p - tmdbid-1419406","Container":"mkv","Protocol":"File",
         "MediaStreams":[{"Type":"Video","Codec":"hevc","Width":3840,"ExtendedVideoType":"Hdr10"}]},
        {"Id":"i","Name":"电影 (2025) - 2160p - tmdbid-1419406/ISO","Container":"iso","Protocol":"File","Size":0},
        {"Id":"f","Name":"DISC2/Bluray","Container":"bluray","VideoType":"BluRay","IsoType":"BluRay"},
        {"Id":"d","Container":"dvd","VideoType":"Dvd","IsoType":"Dvd"},
        {"Id":"p","Container":"mpegts","Path":"https://invalid.example/source.ISO?sign=private"},
        {"Id":"v","Container":"mpegts","VideoType":"Iso"},
        {"Id":"t","IsoType":"BluRay"},
        {"Id":"cut","Name":"电影 - 导演剪辑版","Container":"mkv"},
        {"Id":"d1","Name":"DISC1/ISO","Container":"iso"},
        {"Id":"d2","Name":"DISC2/ISO","Container":"iso"},
        {"Id":"titleIso","Name":"电影 (2025)/ISO","Container":"iso"},
        {"Id":"edIso","Name":"电影 (2025) - 导演剪辑版/ISO","Container":"iso"},
        {"Id":"emptyIso","Name":"电影 - /ISO","Container":"iso"},
        {"Id":"bareIso","Name":"电影 - ISO","Container":"iso"},
        {"Id":"bdTmdb","Name":"电影 (2025) - tmdbid-1419406/Bluray","Container":"bluray",
         "MediaStreams":[{"Type":"Video","Codec":"h264","Width":1920,"ExtendedVideoType":"None"}]},
        {"Id":"emptyBd","Name":"/Bluray","Container":"bluray"},
        {"Id":"imdb","Name":"电影 - imdbid-tt1234567","Container":"mkv",
         "MediaStreams":[{"Type":"Video","Codec":"h264","Width":1920,"ExtendedVideoType":"None"}]}
      ]}
      """#).mediaSources
    XCTAssertEqual(try sources.map { try EmbyDirectPlay.evaluate($0).get().fileExtension },
      ["mkv", "iso", "bluray", "dvd", "iso", "iso", "iso", "mkv",
       "iso", "iso", "iso", "iso", "iso", "iso", "bluray", "bluray", "mkv"])
    let menu = MediaSession.versions(of: sources.map { $0.serverSource() })
    XCTAssertEqual(menu.map(\.displayTitle),
      ["4K HDR MKV", "原盘 ISO", "DISC2 · 蓝光", "DVD", "原盘 ISO", "原盘 ISO", "原盘 ISO", "导演剪辑版",
       "DISC1 · 原盘 ISO", "DISC2 · 原盘 ISO", "原盘 ISO", "导演剪辑版 · 原盘 ISO", "原盘 ISO", "原盘 ISO",
       "1080p 蓝光", "蓝光", "1080p MKV"])
    XCTAssertNil(sources[1].runTimeTicks)
    XCTAssertTrue(sources[1].mediaStreams.isEmpty)
    XCTAssertEqual(try EmbyDirectPlay.select(from: [sources[0], sources[1]]).get().source.id, "i",
      "Emby 未探测流信息的原盘默认优先于普通版本")
    XCTAssertEqual(try EmbyDirectPlay.select(from: [sources[1], sources[0]]).get().source.id, "i")
    XCTAssertEqual(try EmbyDirectPlay.select(from: [sources[1]]).get().source.id, "i")
    XCTAssertEqual(PlaybackResumePolicy.resumePosition(positionSeconds: 2700, durationSeconds: nil), 2700)
    XCTAssertFalse(PlaybackResumePolicy.isCompleted(positionSeconds: 2700, durationSeconds: 0))
  }

  func testEmbyMediaSourceDetectsRemoteFromIsRemoteFlagOrProtocol() throws {
    let info = try decode(EmbyPlaybackInfo.self, #"""
      {"MediaSources":[
        {"Id":"flag-only","Container":"mkv","IsRemote":true,
         "MediaStreams":[{"Type":"Video","Codec":"hevc","Width":3840,"ExtendedVideoType":"Hdr10"}]},
        {"Id":"http-false","Container":"mkv","Protocol":"Http","IsRemote":false,
         "MediaStreams":[{"Type":"Video","Codec":"hevc","Width":3840,"ExtendedVideoType":"Hdr10"}]},
        {"Id":"file-remote","Container":"mkv","Protocol":"File","IsRemote":true},
        {"Id":"legacy-local","Container":"mkv",
         "MediaStreams":[{"Type":"Video","Codec":"h264","Profile":"High","Width":1920,"ExtendedVideoType":"None"}]}
      ]}
      """#)
    XCTAssertEqual(info.mediaSources.map(\.isRemote), [true, true, true, false])
    XCTAssertEqual(
      try EmbyDirectPlay.select(from: info.mediaSources).get().source.id, "legacy-local",
      "只标 IsRemote: true 的源仍按远程处理，不顶替本地版本")
  }

  private func selected(_ sources: EmbyMediaSource...) -> String? {
    guard case .success(let choice) = EmbyDirectPlay.select(from: sources) else { return nil }
    return choice.source.id
  }

  func testDiscPreferenceRespectsPictureQualityAndKeepsHardwareRuleForFiles() throws {
    func version(
      _ id: String, _ width: Int?, _ hdr: String?, _ codec: String = "hevc",
      runtime: Int64? = 72_000_000_000, protocol sourceProtocol: String = "File"
    ) -> EmbyMediaSource {
      EmbyMediaSource(id: id, container: id.hasPrefix("iso") ? "iso" : "mkv", protocol: sourceProtocol, mediaStreams: [
        EmbyMediaStream(type: "Video", codec: codec, profile: "Main", width: width, extendedVideoType: hdr)
      ], runTimeTicks: runtime)
    }
    let file = version("file", 3840, "Hdr10")
    let image = version("iso", 3840, "Hdr10", "vc1")
    let link = EmbyMediaSource(id: "link", container: "strm", protocol: "Http", mediaStreams: [])
    let localLink = EmbyMediaSource(id: "local-link", container: "strm", protocol: "File", mediaStreams: [])
    let shortDisc = version("iso-short", 3840, "Hdr10", runtime: 9_000_000_000)
    let extraDisc = EmbyMediaSource(
      id: "iso-extra", name: "Extras", container: "iso", protocol: "File", mediaStreams: [])
    let disc2 = EmbyMediaSource(
      id: "iso-disc2", name: "DISC2/ISO", container: "iso", protocol: "File", mediaStreams: [])
    XCTAssertEqual(selected(shortDisc, image), "iso", "全是原盘时先选非短版本")
    XCTAssertEqual(selected(image, shortDisc), "iso")
    XCTAssertEqual(selected(shortDisc, version("iso-remote", nil, nil, protocol: "Http")), "iso-short",
      "本地只有短盘时不跨池选远程原盘")
    XCTAssertEqual(selected(file, image), "iso")
    XCTAssertEqual(selected(image, file), "iso", "不对原盘做软件解码替换")
    XCTAssertEqual(selected(version("iso", nil, "Hdr10"), file), "iso", "缺宽度不阻挡优先原盘")
    XCTAssertEqual(selected(version("iso", 3840, nil), file), "iso", "缺 HDR 类型不阻挡优先原盘")
    XCTAssertEqual(selected(file, version("iso", nil, nil)), "iso", "Emby 未探测流信息的原盘优先于普通版本")
    XCTAssertEqual(selected(file, extraDisc), "file", "标了花絮的原盘不参与原盘优先")
    XCTAssertEqual(selected(extraDisc, file), "file", "标了花絮的原盘排在前面也不优先")
    XCTAssertEqual(selected(extraDisc, image), "iso", "全是原盘时也不把花絮原盘排在正片原盘前")
    XCTAssertEqual(selected(file, disc2), "iso-disc2", "未探测的 DISC2 副盘行为不变")
    XCTAssertEqual(selected(file, version("iso", 1920, "Hdr10")), "file", "明确分辨率更低的原盘不顶替高画质普通版本")
    XCTAssertEqual(selected(file, version("iso", 3840, "None")), "file", "明确丢失 HDR 的原盘不顶替 HDR 普通版本")
    XCTAssertEqual(selected(file, version("iso", 3840, "DolbyVision")), "iso",
      "杜比视界原盘相对 HDR10 普通版本不算丢 HDR，应优先原盘")
    XCTAssertEqual(selected(version("iso", 3840, "DolbyVision"), file), "iso")
    XCTAssertEqual(selected(file, version("iso", 3840, "Hdr10Plus")), "iso",
      "HDR10+ 原盘相对 HDR10 普通版本不算丢 HDR，应优先原盘")
    XCTAssertEqual(selected(version("file-hdr", 3840, "Hdr"), version("iso", 3840, "Hdr10")), "iso",
      "明确 HDR10 原盘相对泛 HDR 普通版本不算丢 HDR，应优先原盘")
    XCTAssertEqual(selected(version("iso", 3840, "Hdr10"), version("file-hdr", 3840, "Hdr")), "iso")
    XCTAssertEqual(selected(version("file-dv", 3840, "DolbyVision"), version("iso", 3840, "Hdr10")), "file-dv",
      "普通版本明确为杜比视界时，仅 HDR10 的原盘视为降级而退回普通版本")
    XCTAssertEqual(selected(version("iso", 3840, "Unknown"), version("sdr", 1920, "None")), "iso",
      "未知动态范围标记不视为丢 HDR，且原盘分辨率不低于普通版本")
    XCTAssertEqual(selected(file, version("iso-short", 3840, "Hdr10", runtime: 9_000_000_000)), "file",
      "短片长的副盘/特典原盘不能顶替长正片普通版本")
    XCTAssertEqual(selected(image, version("unprobed", nil, nil)), "iso",
      "原盘排在前面且普通版本缺少流信息时优先原盘")
    XCTAssertEqual(selected(version("unprobed", nil, nil), image), "iso",
      "原盘排在后面且普通版本缺少流信息时同样优先原盘，保持顺序无关")
    XCTAssertEqual(selected(version("iso", 1920, "Hdr10"), file), "file",
      "排在前面的低分辨率原盘仍不压过已知更高画质的普通版本")
    XCTAssertEqual(selected(link, file), "file")
    XCTAssertEqual(selected(link, image), "iso")
    XCTAssertEqual(selected(link), "link")
    XCTAssertEqual(selected(localLink, version("remote", 3840, "Hdr10", protocol: "Http")), "remote",
      "未解析的本地 STRM 不挡住已解析的远程版本")
    XCTAssertEqual(selected(version("remote", 3840, "Hdr10", protocol: "Http"), version("iso", nil, nil)), "iso",
      "本地文件（含本地原盘）优先于远程代转")
    XCTAssertEqual(selected(version("local", 1920, "None"), version("iso-remote", 3840, "Hdr10", protocol: "Http")), "local",
      "远程原盘不顶替本地文件")
    XCTAssertEqual(selected(link, version("av1", 3840, "Hdr10", "av1"), file), "file",
      "没有合资格原盘时，普通文件继续应用同一剪辑硬解替换")
    XCTAssertEqual(selected(link, version("av1", 3840, "Hdr10", "av1"), version("iso", nil, nil), file), "iso",
      "同池内存在常规原盘时优先原盘")
    XCTAssertEqual(try EmbyDirectPlay.evaluate(link).get().source.id, "link", "仍可手动选中")
  }

  func testSourceFailureMessagesPreserveRateLimitAndOnlyDiagnoseDiscFoldersAtStartup() {
    let folder = ServerMediaSource(id: "bd", container: "bluray")
    let denied = ServerMediaSource(id: "d", supportsDirectPlay: false)
    let refusal = PlaybackFailure(kind: "sourceRefused", underlyingCode: 404, message: "")
    let forbidden = PlaybackFailure(kind: "sourceRefused", underlyingCode: 403, message: "")
    XCTAssertEqual(PlaybackFailureMessage.message(for: refusal, source: folder), "暂不支持这种蓝光文件夹，请转成 ISO")
    XCTAssertEqual(PlaybackFailureMessage.message(for: refusal, source: folder, beforeFirstFrame: false),
      PlaybackFailureMessage.sourceRefused)
    XCTAssertEqual(PlaybackFailureMessage.message(for: forbidden, source: folder), PlaybackFailureMessage.sourceRefused)
    XCTAssertEqual(PlaybackFailureMessage.message(for: refusal, source: denied), "Emby 不提供这个文件的直接播放")
    XCTAssertEqual(PlaybackFailureMessage.message(for: refusal, source: denied, beforeFirstFrame: false),
      PlaybackFailureMessage.sourceRefused)
    XCTAssertEqual(PlaybackFailureMessage.message(for: forbidden, source: denied), PlaybackFailureMessage.sourceRefused)
    let invalid = PlaybackFailure(kind: "sourceOpenFailed", ffmpegErrorCode: PlaybackFailureMessage.invalidDataCode, message: "")
    XCTAssertEqual(PlaybackFailureMessage.message(for: invalid, source: denied), PlaybackFailureMessage.directPlayUnavailable)
    let limited = PlaybackFailure(kind: "sourceRateLimited", underlyingCode: 503, message: "")
    XCTAssertEqual(PlaybackFailureMessage.message(for: limited, source: ServerMediaSource(id: "s", container: "strm", isRemote: true)),
      PlaybackFailureMessage.sourceRateLimited)

    func action(_ failure: PlaybackFailure) -> PlaybackFailureMessage.RememberedVersionAction {
      PlaybackFailureMessage.rememberedVersionAction(for: failure)
    }
    XCTAssertEqual(
      action(.init(kind: "sourceOpenFailed", underlyingDomain: NSURLErrorDomain, underlyingCode: NSURLErrorTimedOut, message: "")),
      .keep)
    XCTAssertEqual(
      action(.init(kind: "nativeItemFailed", underlyingDomain: NSURLErrorDomain, underlyingCode: NSURLErrorNetworkConnectionLost, message: "")),
      .keep)
    // 只有能确定片源永久不在了（404 / 410）才忘掉手动选择；其余状态码都可能只是一次临时故障。
    for code in [401, 403, 500, 502, 503, 504] {
      XCTAssertEqual(
        action(.init(kind: "sourceRefused", underlyingCode: code, message: "")), .keep,
        "\(code) 不能证明片源不可播，应保留手动选择")
    }
    // 404 / 410 在这里是规格断言（旧实现也遗忘），回归由上面的 5xx 和无状态码两组承担。
    for code in [404, 410] {
      XCTAssertEqual(
        action(.init(kind: "sourceRefused", underlyingCode: code, message: "")), .forget,
        "\(code) 表示片源不在了，下次恢复自动选版")
    }
    XCTAssertEqual(action(.init(kind: "sourceRefused", message: "")), .keep, "读不到状态码时保留手动选择")
    for kind in ["sourceRateLimited", "sourceCertificateRejected"] {
      XCTAssertEqual(action(.init(kind: kind, message: "")), .keep, kind)
    }
    // 设备环境的问题换版本也没用：保留选择。
    for kind in ["audioSessionFailed", "storageExhausted", PlaybackFailureMessage.initializationKind] {
      XCTAssertEqual(action(.init(kind: kind, message: "")), .keep, kind)
    }
    for kind in [
      "sourceOpenFailed", "nativeItemFailed", "dolbyVisionRequiresHardware", "encryptedWithoutKey",
      "noPlayableTrackWithinBudget", "audioBridgeProducedNoOutput", "softwarePipelineFailed",
    ] {
      XCTAssertEqual(action(.init(kind: kind, message: "")), .keep, kind)
    }
    XCTAssertEqual(
      action(.init(kind: "sourceOpenFailed", ffmpegErrorCode: PlaybackFailureMessage.invalidDataCode, message: "")),
      .forget, "FFmpeg 认不出数据时遗忘")
  }

  func testFirstFrameRecoveryOnlySwitchesVersionsForSourceAndFormatFailures() {
    func recovery(_ failure: PlaybackFailure) -> PlaybackFailureMessage.FirstFrameRecovery {
      PlaybackFailureMessage.firstFrameRecovery(for: failure)
    }
    for kind in [
      "sourceRefused", "sourceOpenFailed", "nativeItemFailed", "softwarePipelineFailed",
      "dolbyVisionRequiresHardware", "encryptedWithoutKey", "masterPlaylistRejected",
      "hlsIngestFailed", "liveReloadNeverReady", "hlsFutureFailure", "liveFutureFailure",
    ] {
      XCTAssertEqual(recovery(.init(kind: kind, message: "")), .switchVersion, kind)
    }
    XCTAssertEqual(
      recovery(.init(kind: "sourceRefused", underlyingCode: 500, message: "")), .switchVersion,
      "5xx 可能是临时故障，换下一个版本")
    XCTAssertEqual(
      recovery(.init(kind: "sourceOpenFailed", ffmpegErrorCode: PlaybackFailureMessage.invalidDataCode, message: "")),
      .switchVersion, "FFmpeg 认不出数据也换版本")
    XCTAssertEqual(
      recovery(.init(kind: "audioBridgeProducedNoOutput", message: "")), .retryAudio,
      "音频无输出先换音轨")

    for code in [401, 403, 429] {
      XCTAssertEqual(
        recovery(.init(kind: "sourceRefused", underlyingCode: code, message: "")), .fail, "\(code)")
    }
    for kind in ["sourceRateLimited", "sourceCertificateRejected"] {
      XCTAssertEqual(recovery(.init(kind: kind, message: "")), .fail, kind)
    }
    for kind in ["audioSessionFailed", "storageExhausted", "audioTrackSwitchFailed", "reloadFailed"] {
      XCTAssertEqual(recovery(.init(kind: kind, message: "")), .fail, kind)
    }
    XCTAssertEqual(recovery(.init(kind: PlaybackFailureMessage.initializationKind, message: "")), .fail)
    XCTAssertEqual(
      recovery(.init(kind: "sourceOpenFailed", underlyingDomain: NSURLErrorDomain, underlyingCode: -1004, message: "")),
      .fail, "网络断开不换版本")
  }

  func testVersionSwitchedNoticeUsesTheVersionName() {
    XCTAssertEqual(
      PlaybackFailureMessage.versionSwitched(to: "4K HDR"), "该版本无法播放，已改播「4K HDR」")
    XCTAssertEqual(
      PlaybackFailureMessage.versionSwitched(to: nil), "该版本无法播放，已改播其他版本")
    XCTAssertEqual(
      PlaybackFailureMessage.versionSwitched(to: " "), "该版本无法播放，已改播其他版本")
  }

  func testVersionFailureKeepsTheReasonWithoutRepeatingTheConclusion() {
    typealias Message = PlaybackFailureMessage
    XCTAssertEqual(Message.versionFailed("4K", reason: Message.decodeFailed), "「4K」无法播放：解码失败")
    XCTAssertEqual(Message.versionFailed("4K", reason: Message.encryptedSource), "「4K」无法播放：该片源受加密保护")
    XCTAssertEqual(Message.versionFailed("4K", reason: Message.loadFailedGeneric), "「4K」无法播放：读取片源失败")
    for reason in [Message.playbackInterrupted, Message.playbackFailedGeneric, Message.preparationFailedGeneric, " "] {
      XCTAssertEqual(Message.versionFailed("4K", reason: reason), "「4K」无法播放")
    }
  }

  func testLocalAndRemoteFilesUseTheMediaContainerExtension() {
    func source(
      _ container: String?, video: String? = "h264", audio: [String] = ["aac"],
      protocol sourceProtocol: String? = "File", id: String = "s"
    ) -> EmbyMediaSource {
      var streams: [EmbyMediaStream] = []
      if let video { streams.append(EmbyMediaStream(type: "Video", codec: video)) }
      streams += audio.map { EmbyMediaStream(type: "Audio", codec: $0) }
      return EmbyMediaSource(id: id, container: container, protocol: sourceProtocol, mediaStreams: streams)
    }
    func fileExtension(_ source: EmbyMediaSource) -> String? {
      guard case .success(let selection) = EmbyDirectPlay.evaluate(source) else { return nil }
      return selection.fileExtension
    }

    XCTAssertEqual(fileExtension(source("mp4")), "mp4")
    XCTAssertEqual(fileExtension(source("mov,mp4,m4a,3gp,3g2,mj2", video: "hevc")), "mp4")
    XCTAssertEqual(fileExtension(source("mov")), "mov")
    XCTAssertEqual(fileExtension(source("mkv")), "mkv")
    XCTAssertEqual(fileExtension(source("matroska,webm", video: "hevc", audio: ["dts"])), "mkv")
    XCTAssertEqual(fileExtension(source("mp4", video: "vp9")), "mp4")
    XCTAssertEqual(fileExtension(source("avi")), "avi")
    XCTAssertEqual(fileExtension(source(nil)), "mkv")
    XCTAssertEqual(fileExtension(source("a/b")), "mkv", "扩展名只保留字母数字")
    XCTAssertEqual(fileExtension(source("mp4", protocol: "Http")), "mp4")

    // 本地文件优先于远程代转；只有远程文件时照常按服务器顺序播。
    XCTAssertEqual(try EmbyDirectPlay.select(from: [source("mkv", id: "a"), source("mp4", id: "b")]).get().source.id, "a")
    XCTAssertEqual(
      try EmbyDirectPlay.select(from: [source("mp4", protocol: "Http", id: "a"), source("mkv", id: "b")]).get().source.id,
      "b")
    XCTAssertEqual(
      try EmbyDirectPlay.select(from: [source("mp4", protocol: "Http", id: "a"), source("mkv", protocol: "Http", id: "b")]).get().source.id,
      "a")
    XCTAssertEqual(EmbyDirectPlay.select(from: [source("mp4", id: "")]), .failure(.noSource))
    XCTAssertEqual(EmbyDirectPlay.select(from: []), .failure(.noSource))
  }

  /// 默认版本确定要软件解码时，换成同一剪辑、分辨率不低、HDR 类型不变、确定能硬件解码的版本；否则仍播第一个。
  func testSelectSwapsSoftwareDecodedDefaultForSameCutHardwareVersion() {
    let twoHours: Int64 = 7200 * 10_000_000
    func source(
      _ id: String, video: String?, profile: String? = nil, interlaced: Bool? = nil, width: Int? = 3840,
      hdr: String? = "None", runtime: Int64? = twoHours, protocol sourceProtocol: String = "File",
      withoutProfile: Bool = false
    ) -> EmbyMediaSource {
      var streams = [EmbyMediaStream(type: "Audio", codec: "aac")]
      if let video {
        // 没指定档次时按 Emby 常见值补上：H.264 是 High，HEVC 是 Main。
        let resolvedProfile = withoutProfile ? nil : profile ?? ["h264": "High", "hevc": "Main"][video]
        streams.append(
          EmbyMediaStream(
            type: "Video", codec: video, profile: resolvedProfile, isInterlaced: interlaced, width: width,
            extendedVideoType: hdr))
      }
      return EmbyMediaSource(
        id: id, container: "mkv", protocol: sourceProtocol, mediaStreams: streams, runTimeTicks: runtime)
    }

    // 换：默认版本确定软件解码，后面有同一剪辑、分辨率不低的硬件版本。
    XCTAssertEqual(selected(source("av1", video: "av1"), source("hevc", video: "hevc", profile: "Main 10")), "hevc")
    XCTAssertEqual(
      selected(source("vc1", video: "vc1", width: 1920), source("h264", video: "h264", profile: "High", width: 1920)),
      "h264")
    XCTAssertEqual(selected(source("hi10p", video: "h264", profile: "High 10"), source("h264", video: "h264")), "h264")
    XCTAssertEqual(selected(source("1080i", video: "h264", interlaced: true), source("hevc", video: "hevc")), "hevc")
    XCTAssertEqual(selected(source("mvc", video: "h264", profile: "Stereo High"), source("hevc", video: "hevc")), "hevc")
    XCTAssertEqual(
      selected(source("av1", video: "av1"), source("mvc", video: "h264", profile: "Multiview High"), source("h264", video: "h264")),
      "h264", "3D MVC 也要软件解码，不拿来顶替")
    XCTAssertEqual(selected(source("rext", video: "hevc", profile: "Rext"), source("h264", video: "h264")), "h264")
    XCTAssertEqual(
      selected(source("av1", video: "av1", runtime: twoHours), source("hevc", video: "hevc", runtime: twoHours + 30 * 10_000_000)),
      "hevc", "片长差几十秒仍是同一剪辑")
    XCTAssertEqual(
      selected(source("av1", video: "av1", width: 1920), source("hevc", video: "hevc", width: 1916)), "hevc",
      "两侧裁掉几个像素不算降分辨率")
    XCTAssertEqual(
      selected(source("av1", video: "av1", hdr: "Hdr10"), source("hevc", video: "hevc", hdr: "Hdr10")), "hevc")
    XCTAssertEqual(
      selected(source("av1", video: "av1", hdr: "None"), source("dv", video: "hevc", hdr: "DolbyVision")), "dv",
      "原版本是 SDR 时不限 HDR 类型")
    XCTAssertEqual(
      selected(source("av1", video: "av1"), source("unknown", video: nil), source("hevc", video: "hevc")), "hevc",
      "读不到编码的版本不拿来顶替，也不挡住后面的硬件版本")
    XCTAssertEqual(
      selected(source("av1", video: "av1"), source("no-profile", video: "h264", withoutProfile: true), source("hevc", video: "hevc")),
      "hevc", "没有档次说不准是不是 Hi10P，不拿来顶替，也不挡住后面的硬件版本")
    XCTAssertEqual(
      selected(source("av1", video: "av1"), source("odd", video: "hevc", profile: "Scc"), source("h264", video: "h264")),
      "h264", "不认得的档次不算硬件")

    // 不换。
    XCTAssertEqual(
      selected(source("av1-4k", video: "av1", width: 3840), source("h264-1080", video: "h264", width: 1920)), "av1-4k",
      "不为硬件解码降分辨率")
    XCTAssertEqual(
      selected(source("extended", video: "av1", runtime: 3 * 3600 * 10_000_000), source("theatrical", video: "hevc")),
      "extended", "片长不同是另一个剪辑，换了续播位置对不上")
    XCTAssertEqual(
      selected(source("av1", video: "av1", runtime: nil), source("hevc", video: "hevc")), "av1", "读不到片长不换")
    XCTAssertEqual(
      selected(source("av1", video: "av1"), source("hevc", video: "hevc", width: nil)), "av1", "读不到宽度不换")
    XCTAssertEqual(
      selected(source("hdr", video: "av1", hdr: "Hdr10"), source("sdr", video: "hevc", hdr: "None")), "hdr",
      "不为硬件解码丢掉 HDR")
    XCTAssertEqual(
      selected(source("dv", video: "av1", hdr: "DolbyVision"), source("hdr10", video: "hevc", hdr: "Hdr10")), "dv",
      "杜比视界不换成别的 HDR")
    XCTAssertEqual(
      selected(source("av1", video: "av1", hdr: nil), source("hevc", video: "hevc")), "av1",
      "读不到 HDR 类型不换（旧版 Emby）")
    XCTAssertEqual(
      selected(source("av1", video: "av1"), source("no-profile", video: "hevc", withoutProfile: true)), "av1",
      "候选没有档次时不换")
    XCTAssertEqual(selected(source("av1", video: "av1"), source("vc1", video: "vc1")), "av1", "全都要软件解码时取第一个")
    XCTAssertEqual(selected(source("hevc", video: "hevc"), source("h264", video: "h264")), "hevc", "默认版本能硬件解码时不动")
    XCTAssertEqual(selected(source("unknown", video: nil), source("h264", video: "h264")), "unknown", "读不到编码时不动")
    XCTAssertEqual(selected(source("vp9", video: "vp9"), source("h264", video: "h264")), "vp9")
    XCTAssertEqual(
      selected(source("mpeg2", video: "mpeg2video"), source("remote", video: "hevc", protocol: "Http")), "mpeg2",
      "本地文件优先于远程代转，不让远程顶替本地软解")
    XCTAssertEqual(
      selected(source("mpeg2", video: "mpeg2video", protocol: "Http"), source("remote", video: "hevc", protocol: "Http")), "remote",
      "只有远程文件时，同一剪辑仍可换硬解版本")
    XCTAssertEqual(selected(source("mpeg2", video: "mpeg2video"), source("", video: "hevc")), "mpeg2")
  }

  /// 片长不到正片一半，且版本名明确标注的花絮、预告、样片不自动播；剩下的再按硬件解码规则挑。
  func testSelectSkipsMarkedExtrasShorterThanHalfTheLongestPlayableFeature() {
    let minute: Int64 = 60 * 10_000_000
    func source(
      _ id: String, minutes: Int64?, video: String = "hevc", protocol sourceProtocol: String = "File"
    ) -> EmbyMediaSource {
      let streams = [
        EmbyMediaStream(type: "Video", codec: video, profile: ["h264": "High", "hevc": "Main"][video], width: 3840, extendedVideoType: "None"),
        EmbyMediaStream(type: "Audio", codec: "aac"),
      ]
      return EmbyMediaSource(
        id: id, name: id, container: "mkv", protocol: sourceProtocol, mediaStreams: streams,
        runTimeTicks: minutes.map { $0 * minute })
    }

    XCTAssertEqual(selected(source("featurette", minutes: 12), source("movie", minutes: 120)), "movie", "花絮排第一时播正片")
    XCTAssertEqual(
      selected(source("sample", minutes: 1), source("episode", minutes: 24)), "episode", "剧集的样片同样跳过")
    XCTAssertEqual(
      selected(
        source("featurette", minutes: 12), source("av1", minutes: 120, video: "av1"), source("hevc", minutes: 120)),
      "hevc", "跳过花絮后，正片要软件解码时照样换同一剪辑的硬件版本")
    XCTAssertEqual(
      selected(source("theatrical", minutes: 180), source("extended", minutes: 240)), "theatrical",
      "加长版和院线版都是正片，不跳过")
    XCTAssertEqual(
      selected(source("unknown", minutes: nil), source("movie", minutes: 120)), "unknown", "读不到片长的版本不跳过")
    XCTAssertEqual(
      selected(source("featurette", minutes: 12), source("", minutes: 120, protocol: "Http")), "featurette",
      "正片不能直连时只剩花絮，仍然播它")
  }

  @MainActor
  func testVersionsRequireBothShortDurationAndExplicitExtraEvidence() throws {
    let info = try decode(EmbyPlaybackInfo.self, #"""
      {"MediaSources":[
        {"Id":"sample","Name":"1080p","Container":"mkv","RunTimeTicks":7200000000},
        {"Id":"extra","Name":"720p","Container":"mp4","Path":"/media/Film-trailer.mp4","RunTimeTicks":600000000},
        {"Id":"part","Name":"DISC2/Bluray","Container":"bluray","RunTimeTicks":36246210000},
        {"Id":"main","Name":"DISC1/Bluray","Container":"bluray","RunTimeTicks":109096763330},
        {"Id":"unknown","Name":"预告片","Container":"mkv"},
        {"Id":"iso","Name":"Trailer","Container":"iso","RunTimeTicks":1200000000}
      ]}
      """#)
    let sources = info.mediaSources.map { $0.serverSource() }
    XCTAssertEqual(try EmbyDirectPlay.select(from: info.mediaSources).get().source.id, "sample",
      "不能按短片长或内部 ID 猜测身份")
    XCTAssertEqual(PlaybackVersionPolicy.playable(sources).map(\.role),
      [.short, .extra, .short, .regular, .regular, .extra])
    let versions = MediaSession.versions(of: sources)
    XCTAssertEqual(versions.map(\.id), ["sample", "part", "main", "unknown", "extra", "iso"])
    XCTAssertEqual(versions.first?.displayTitle, "1080p · 12 分钟")
    XCTAssertEqual(versions.last?.displayTitle, "Trailer · 原盘 ISO · 2 分钟", "明确标注的原盘排到末尾并标时长")
    XCTAssertEqual(try EmbyDirectPlay.select(from: Array(info.mediaSources[2...3])).get().source.id, "part")
    XCTAssertEqual(PlaybackVersionPolicy.Hint(name: "PART 2 - Extra", container: "mkv"), .part)
    XCTAssertEqual(PlaybackVersionPolicy.Hint(name: "正片", container: "mkv", path: "/extras/Film.mkv"), .ordinary)
    XCTAssertEqual(PlaybackVersionPolicy.Hint(name: "幕后花絮", container: "mkv"), .extra)
    XCTAssertEqual(PlaybackVersionPolicy.Hint(name: "官方预告", container: "mkv"), .extra)
    XCTAssertEqual(PlaybackVersionPolicy.Hint(name: "终极预告片", container: "mkv"), .extra)
    XCTAssertEqual(PlaybackVersionPolicy.Hint(name: "花絮特辑", container: "mkv"), .extra)
    XCTAssertEqual(
      PlaybackVersionPolicy.Hint(name: "1080p", container: "mkv", path: "/media/电影名-制作花絮.mkv"), .extra)
    XCTAssertEqual(
      PlaybackVersionPolicy.Hint(name: "Extraordinary", container: "mkv", path: "/media/Sampler.mkv"), .ordinary)
    XCTAssertEqual(PlaybackVersionPolicy.roles([(60, .extra), (120, .ordinary)]), [.regular, .regular])
    XCTAssertEqual(PlaybackVersionPolicy.roles([(5, .extra), (120, .extra)]), [.regular, .regular])
    XCTAssertEqual(PlaybackVersionPolicy.roles([(0, .extra), (120, .ordinary)]), [.regular, .regular])
  }

  /// 明确标注的附加内容优先于光盘容器：原盘本身也可能只是一个花絮。
  /// 分卷标记和没有标注的原盘仍按原规则处理，多碟原盘不因片长短被排除。
  func testExplicitExtraLabelOutranksDiscContainer() throws {
    XCTAssertEqual(PlaybackVersionPolicy.Hint(name: "花絮", container: "iso"), .extra)
    XCTAssertEqual(PlaybackVersionPolicy.Hint(name: "官方预告片", container: "iso"), .extra)
    XCTAssertEqual(PlaybackVersionPolicy.Hint(name: "Trailer", container: "iso"), .extra)
    XCTAssertEqual(PlaybackVersionPolicy.Hint(name: "花絮", container: "bluray"), .extra)
    XCTAssertEqual(PlaybackVersionPolicy.Hint(name: "DISC2/ISO", container: "iso"), .part)
    XCTAssertEqual(PlaybackVersionPolicy.Hint(name: "花絮 DISC1", container: "iso"), .part, "分卷标记仍优先")
    XCTAssertEqual(PlaybackVersionPolicy.Hint(name: nil, container: "iso"), .part)
    XCTAssertEqual(PlaybackVersionPolicy.Hint(name: "正片", container: "iso"), .part)
    XCTAssertEqual(PlaybackVersionPolicy.Hint(name: "正片", container: "dvd"), .part)
    // 判版本角色和判片长是否探测过读同一个清单，避免两处各写一份容器名。
    XCTAssertTrue(["iso", "bluray", "dvd"].allSatisfy {
      ServerMediaSource(id: "s", container: $0.uppercased()).isOpticalDisc
    })
    XCTAssertFalse(ServerMediaSource(id: "s", container: "strm").isOpticalDisc)
    XCTAssertFalse(ServerMediaSource(id: "s", container: nil).isOpticalDisc)

    let info = try decode(EmbyPlaybackInfo.self, #"""
      {"MediaSources":[
        {"Id":"main","Name":"正片","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"extraIso","Name":"花絮","Container":"iso","RunTimeTicks":600000000}]}
      """#)
    let sources = info.mediaSources.map { $0.serverSource() }
    XCTAssertEqual(PlaybackVersionPolicy.playable(sources).map(\.role), [.regular, .extra],
      "有明确花絮标记且不足一半片长的原盘按花絮处理")
    XCTAssertEqual(try EmbyDirectPlay.select(from: info.mediaSources).get().source.id, "main", "自动选版跳过花絮原盘")

    // 条目时长如果等于花絮原盘的时长，要按正片版本纠正，否则整条记录会按花絮时长算进度。
    // 旧实现把花絮原盘当分卷，这里会保留 600 秒。
    let item = try decode(EmbyItem.self, #"""
      {"Id":"m1","Type":"Movie","RunTimeTicks":6000000000,
       "MediaSources":[
         {"Id":"extraIso","Name":"花絮","Container":"iso","RunTimeTicks":6000000000},
         {"Id":"main","Name":"正片","Container":"mkv","RunTimeTicks":72000000000}]}
      """#).serverItem()
    XCTAssertEqual(item.runtimeSeconds, 7200, "条目时长来自花絮原盘时改用正片版本")
  }

  func testItemUsingTrailerDurationKeepsMainMovieResumePosition() throws {
    let raw = #"""
      {"Id":"m1","Type":"Movie","RunTimeTicks":7200000000,
        "UserData":{"PlaybackPositionTicks":27000000000},"MediaSources":[
        {"Id":"short","Name":"幕后花絮","Container":"mkv","RunTimeTicks":7200000000},
        {"Id":"main","Name":"正片","Container":"mkv","RunTimeTicks":72000000000}]}
      """#
    let item = try decode(EmbyItem.self, raw).serverItem()
    XCTAssertEqual(item.runtimeSeconds, 7200)
    XCTAssertEqual(PlaybackResumePolicy.progressFraction(
      positionSeconds: item.resumePositionSeconds, durationSeconds: item.runtimeSeconds), 0.375)
    let unmarked = try decode(EmbyItem.self, raw.replacingOccurrences(of: "幕后花絮", with: "1080p")).serverItem()
    XCTAssertEqual(unmarked.runtimeSeconds, 720, "不确定是不是花絮时不能用最长版本替换条目时长")
    let ambiguous = raw.replacingOccurrences(
      of: #"{"Id":"main""#,
      with: #"{"Id":"clip","Name":"剪辑版","Container":"mkv","RunTimeTicks":7200000000},{"Id":"main""#)
    XCTAssertEqual(try decode(EmbyItem.self, ambiguous).serverItem().runtimeSeconds, 720, "同片长还有普通版本时保持条目时长")
    let unavailableClip = ambiguous.replacingOccurrences(of: #""Id":"clip""#, with: #""Id":"""#)
    XCTAssertEqual(try decode(EmbyItem.self, unavailableClip).serverItem().runtimeSeconds, 720,
      "同片长的普通版本即使不可播，也不能排除条目时长取自它")
    let invalid = raw.replacingOccurrences(of: #""Id":"short""#, with: #""Id":"""#)
    XCTAssertEqual(try decode(EmbyItem.self, invalid).serverItem().runtimeSeconds, 720, "不可播花絮不参与判断")
  }

  /// 条目时长只对上明确标注的花絮、自动选中的版本又没有片长时，条目按片长未知处理：
  /// 详情页和继续观看不能拿预告片的 1 分钟把 45 分钟的续播点判成看完。
  /// 哪个版本都对不上的条目时长（单个 STRM，条目时长来自 TMDB）照常使用。
  func testItemRuntimeMatchingOnlyAnExtraIsUnknownWhenTheChosenVersionHasNoRuntime() throws {
    func item(runtime: Int64 = 600_000_000, _ sources: String) throws -> ServerMediaItem {
      try decode(EmbyItem.self, #"""
        {"Id":"m1","Type":"Movie","RunTimeTicks":\#(runtime),
          "UserData":{"PlaybackPositionTicks":27000000000},"MediaSources":\#(sources)}
        """#).serverItem()
    }
    let trailer = #"{"Id":"trailer","Name":"预告片","Container":"mkv","RunTimeTicks":600000000}"#
    let disc = try item(#"[\#(trailer),{"Id":"disc","Container":"iso"}]"#)
    XCTAssertNil(disc.runtimeSeconds, "自动选中没探测片长的原盘")
    XCTAssertEqual(
      PlaybackResumePolicy.resumePosition(positionSeconds: disc.resumePositionSeconds, durationSeconds: disc.runtimeSeconds),
      2700, "续播点不被预告片时长判成看完")
    let unprobed = try item(#"[{"Id":"main","Container":"mkv"},\#(trailer)]"#)
    XCTAssertNil(unprobed.runtimeSeconds, "自动选中没有片长的普通版本")
    let unplayableTrailer = trailer.replacingOccurrences(of: #""Id":"trailer""#, with: #""Id":"""#)
    let discWithUnplayableTrailer = try item(#"[\#(unplayableTrailer),{"Id":"disc","Container":"iso"}]"#)
    XCTAssertNil(discWithUnplayableTrailer.runtimeSeconds, "预告片不可播，条目时长仍是它的，不能借给正片")
    let single = try item(runtime: 72_000_000_000, #"[{"Id":"strm","Container":"mkv","Protocol":"Http"}]"#)
    XCTAssertEqual(single.runtimeSeconds, 7200, "单个 STRM 的条目时长不属于任何花絮，照常使用")
  }

  /// Emby 播放信息里的编码档次、隔行标记、宽度和 HDR 类型要读出来，选版本靠它们判断 High 10、Rext、隔行、分辨率和 HDR。
  func testEmbyMediaStreamDecodesProfileAndInterlacing() throws {
    let json = Data(
      #"{"Type":"Video","Codec":"h264","Profile":"High 10","IsInterlaced":true,"Width":1920,"ExtendedVideoType":"Hdr10"}"#
        .utf8)
    let stream = try JSONDecoder().decode(EmbyMediaStream.self, from: json)
    XCTAssertEqual(stream.profile, "High 10")
    XCTAssertEqual(stream.isInterlaced, true)
    XCTAssertEqual(stream.width, 1920)
    XCTAssertEqual(stream.extendedVideoType, "Hdr10")
    let bare = try JSONDecoder().decode(EmbyMediaStream.self, from: Data(#"{"Type":"Video","Codec":"hevc"}"#.utf8))
    XCTAssertNil(bare.profile)
    XCTAssertNil(bare.isInterlaced)
    XCTAssertNil(bare.width)
    XCTAssertNil(bare.extendedVideoType)
  }

  func testPlayerLogsDropStreamURLAndAPIKey() {
    XCTAssertEqual(
      PlaybackLog.redacted("open https://e/Videos/1/stream.mkv?Static=true&api_key=abc123&DeviceId=d failed"),
      "open <URL> failed")
    XCTAssertEqual(
      PlaybackLog.redacted("lavf: Static=true&api_key=abc123&DeviceId=d"),
      "lavf: Static=true&api_key=<redacted>&DeviceId=d")
    XCTAssertEqual(
      PlaybackLog.redacted("lavf: Static=true&API_KEY=abc123&DeviceId=d"),
      "lavf: Static=true&api_key=<redacted>&DeviceId=d",
      "参数名大小写不同也要脱敏")
  }

  func testCompletionFollowsCreditsStartButNeverLaterThanNinetyPercent() {
    let twoHours: Double = 7200
    typealias P = PlaybackResumePolicy
    // 片尾从 80% 开始，只影响这次观看的看完判定。
    XCTAssertEqual(P.completionSeconds(durationSeconds: twoHours, creditsStartSeconds: 5760), 5760)
    XCTAssertTrue(P.isCompleted(positionSeconds: 5800, durationSeconds: twoHours, creditsStartSeconds: 5760))
    XCTAssertFalse(P.isCompleted(positionSeconds: 5700, durationSeconds: twoHours, creditsStartSeconds: 5760))
    XCTAssertFalse(P.isCompleted(positionSeconds: 5800, durationSeconds: twoHours), "没有片尾起点时仍按 90%")

    // 片尾从 97% 才开始：仍是 90% 算看完，和 Emby 服务器一致，不写出「已看完但还有续播点」。
    XCTAssertEqual(P.completionSeconds(durationSeconds: twoHours, creditsStartSeconds: 6984), 6480)
    XCTAssertTrue(P.isCompleted(positionSeconds: 6500, durationSeconds: twoHours, creditsStartSeconds: 6984))

    // 不在后半段、或不在片长之内的片尾起点当作误检。
    XCTAssertEqual(P.completionSeconds(durationSeconds: twoHours, creditsStartSeconds: 1200), 6480)
    XCTAssertEqual(P.completionSeconds(durationSeconds: twoHours, creditsStartSeconds: 7200), 6480)
    XCTAssertEqual(P.completionSeconds(durationSeconds: twoHours, creditsStartSeconds: .nan), 6480)
    XCTAssertNil(P.completionSeconds(durationSeconds: nil, creditsStartSeconds: 5760), "没有时长不判看完")
    XCTAssertFalse(P.isCompleted(positionSeconds: 7000, durationSeconds: nil, creditsStartSeconds: 5760))
  }

  func testEmbyMarkersPairIntroAndKeepEveryCreditsStart() throws {
    let source = try decode(
      EmbyMediaSource.self,
      #"""
      {"Id":"src1","Container":"mkv","Protocol":"File","MediaStreams":[],"Chapters":[
        {"StartPositionTicks":0,"Name":"开场","MarkerType":"Chapter"},
        {"StartPositionTicks":58000000000,"Name":"","MarkerType":"CreditsStart"},
        {"StartPositionTicks":57600000000,"Name":"","MarkerType":"CreditsStart"},
        {"StartPositionTicks":1500000000,"Name":"","MarkerType":"IntroEnd"},
        {"StartPositionTicks":900000000,"Name":"","MarkerType":"IntroStart"}]}
      """#)
    let server = source.serverSource()
    XCTAssertEqual(server.creditsStartSeconds, 5760, "有多个片尾标记时取最早的")
    XCTAssertEqual(
      server.markers,
      [
        PlaybackMarker(kind: .intro, startSeconds: 90, endSeconds: 150),
        PlaybackMarker(kind: .credits, startSeconds: 5760, endSeconds: nil),
        PlaybackMarker(kind: .credits, startSeconds: 5800, endSeconds: nil),
      ], "章节顺序乱也按起点配对；片头终点取其后最近的 IntroEnd；片尾标记全部保留")
    XCTAssertEqual(server.chapters.map(\.name), ["开场"], "片头片尾标记不当章节")
  }

  func testEmbyMarkersHandleMissingEndsAndUnpairedIntroEnd() throws {
    let source = try decode(
      EmbyMediaSource.self,
      #"""
      {"Id":"src2","Container":"mkv","Protocol":"File","MediaStreams":[],"Chapters":[
        {"StartPositionTicks":100000000,"Name":"","MarkerType":"IntroEnd"},
        {"StartPositionTicks":24000000000,"Name":"","MarkerType":"CreditsStart"},
        {"StartPositionTicks":900000000,"Name":"","MarkerType":"IntroStart"}]}
      """#)
    XCTAssertEqual(
      source.serverSource().markers,
      [
        PlaybackMarker(kind: .intro, startSeconds: 90, endSeconds: nil),
        PlaybackMarker(kind: .credits, startSeconds: 2400, endSeconds: nil),
      ], "没有起点的 IntroEnd 不配；只有起点的片头排在片尾前面")
    let plain = try decode(EmbyMediaSource.self, #"{"Id":"src3","Container":"mkv","MediaStreams":[]}"#)
    XCTAssertTrue(plain.serverSource().markers.isEmpty)
    XCTAssertNil(plain.serverSource().creditsStartSeconds)
  }

  /// 片源带上音轨、字幕轨和服务器按用户算出的默认轨。内嵌字幕轨全部保留（对上默认轨和上报序号要用），
  /// 外挂字幕只留引擎能播的；内嵌流即使带了交付地址也不能当成外挂再注册一遍。
  func testEmbySourceCarriesTracksAndServerDefaultStreams() throws {
    let info = try decode(
      EmbyPlaybackInfo.self,
      #"""
      {"MediaSources":[{"Id":"src1","Container":"mkv","Protocol":"File",
        "DefaultAudioStreamIndex":1,"DefaultSubtitleStreamIndex":4,
        "MediaStreams":[
          {"Type":"Video","Codec":"hevc","Index":0},
          {"Type":"Audio","Codec":"eac3","Index":1,"Language":"eng","Title":"English 5.1","Channels":6,"IsDefault":true},
          {"Type":"Audio","Codec":"aac","Index":2,"Language":"chi","Channels":2},
          {"Type":"Subtitle","Codec":"subrip","Index":3,"Language":"chi","Title":"简体中文","IsExternal":true,
            "IsDefault":true,"DeliveryUrl":"/Videos/m1/src1/Subtitles/3/0/Stream.srt?api_key={emby-token}"},
          {"Type":"Subtitle","Codec":"pgssub","Index":4,"Language":"chi","IsForced":true,"IsExternal":true,
            "DeliveryUrl":"/Videos/m1/src1/Subtitles/4/0/Stream.sup"},
          {"Type":"Subtitle","Codec":"hdmv_pgs_subtitle","Index":5,"Language":"jpn"},
          {"Type":"Subtitle","Codec":"sub","Index":6,"Language":"chi","IsExternal":true,
            "DeliveryUrl":"/Videos/m1/src1/Subtitles/6/0/Stream.sub"},
          {"Type":"Subtitle","Codec":"subrip","Index":7,"IsExternal":false,
            "DeliveryUrl":"/Videos/m1/src1/Subtitles/7/0/Stream.srt"},
          {"Type":"Subtitle","Codec":"subrip","Language":"chi","DisplayTitle":"Chinese (SRT)"}
        ]}]}
      """#)
    let embySource = try XCTUnwrap(info.mediaSources.first)
    let source = embySource.serverSource()
    XCTAssertEqual(source.defaultAudioStreamIndex, 1)
    XCTAssertEqual(source.defaultSubtitleStreamIndex, 4)
    XCTAssertEqual(
      source.tracks.map(\.serverStreamIndex), [1, 2, 3, 4, 5, 7, nil],
      "内嵌字幕全留（含引擎可能解不了的第 5 条、没有 Index 的第 8 条）；外挂只留能播的，第 6 条 .sub 丢掉；第 7 条标的是内嵌，不重复算成外挂")
    XCTAssertEqual(
      source.tracks.map(\.id),
      ["audio:1", "audio:2", "subtitle:3", "subtitle:4", "subtitle:5", "subtitle:7", "subtitle:pos8"],
      "没有流序号时用列表位置生成稳定标识")
    XCTAssertEqual(source.tracks.map(\.isExternal), [false, false, true, true, false, false, false])
    XCTAssertEqual(source.tracks.map(\.isDefault), [true, false, true, false, false, false, false])
    XCTAssertEqual(source.tracks[0].channels, 6)
    XCTAssertEqual(source.tracks[2].title, "简体中文")
    XCTAssertEqual(source.tracks[3].isForced, true)
    XCTAssertNil(source.tracks.last?.title, "DisplayTitle 是服务器拼的展示名，不拿来当轨道标题")
    XCTAssertEqual(
      source.tracks.filter { $0.kind == .subtitle && $0.isExternal }.map(\.serverStreamIndex), [3, 4],
      "外挂字幕轨保留，服务器流序号带上")
  }

  /// 服务器默认轨要区分三种状态：没给（nil）、字幕关闭（-1）、流序号（>=0）。
  /// 音轨的负值是无效序号，仍当作没有。
  func testEmbyDefaultStreamIndexKeepsSubtitleClosedState() throws {
    let negative = try decode(
      EmbyMediaSource.self,
      #"{"Id":"src1","Container":"mkv","MediaStreams":[],"DefaultAudioStreamIndex":-1,"DefaultSubtitleStreamIndex":-1}"#)
    XCTAssertNil(negative.defaultAudioStreamIndex, "音轨负值当没有")
    XCTAssertEqual(negative.defaultSubtitleStreamIndex, -1, "字幕 -1 表示关闭，要单独保留")
    let zero = try decode(
      EmbyMediaSource.self,
      #"{"Id":"src2","Container":"mkv","MediaStreams":[],"DefaultAudioStreamIndex":0,"DefaultSubtitleStreamIndex":0}"#)
    XCTAssertEqual(zero.defaultAudioStreamIndex, 0)
    XCTAssertEqual(zero.defaultSubtitleStreamIndex, 0)
    let missing = try decode(
      EmbyMediaSource.self, #"{"Id":"src3","Container":"mkv","MediaStreams":[]}"#)
    XCTAssertNil(missing.defaultAudioStreamIndex)
    XCTAssertNil(missing.defaultSubtitleStreamIndex)
  }

  /// 内嵌流即使带了交付地址和 DeliveryMethod=External（Emby 开启边播边提取或未声明内嵌编码时会给），
  /// 也不能当成外挂再注册一遍；外挂流若 DeliveryMethod 不是 External（如 Drop / Encode）须排除，缺失时不排除。
  func testEmbyEmbeddedSubtitleWithDeliveryURLIsNotRegisteredAsExternal() throws {
    let source = try decode(
      EmbyMediaSource.self,
      #"""
      {"Id":"src","Container":"mkv","MediaStreams":[
        {"Type":"Subtitle","Codec":"subrip","Index":3,"Language":"chi","DeliveryMethod":"External",
          "DeliveryUrl":"/Videos/src/3/Stream.srt"},
        {"Type":"Subtitle","Codec":"subrip","Index":4,"Language":"chi","IsExternal":true,"DeliveryMethod":"External",
          "DeliveryUrl":"/Videos/src/4/Stream.srt"},
        {"Type":"Subtitle","Codec":"subrip","Index":5,"Language":"chi","IsExternal":true,"DeliveryMethod":"Drop",
          "DeliveryUrl":"/Videos/src/5/Stream.srt"},
        {"Type":"Subtitle","Codec":"subrip","Index":6,"Language":"chi","IsExternal":true,"DeliveryMethod":"Encode",
          "DeliveryUrl":"/Videos/src/6/Stream.srt"},
        {"Type":"Subtitle","Codec":"subrip","Index":7,"Language":"chi","IsExternal":true,
          "DeliveryUrl":"/Videos/src/7/Stream.srt"}
      ]}
      """#
    ).serverSource()
    XCTAssertEqual(source.tracks.map(\.serverStreamIndex), [3, 4, 7])
    XCTAssertEqual(source.tracks.map(\.isExternal), [false, true, true])
    XCTAssertEqual(
      source.tracks.filter(\.isExternal).map(\.serverStreamIndex), [4, 7],
      "DeliveryMethod 仅用于排除非 External 的外挂流，不替代 IsExternal，缺失时不排除")
  }

  /// 引擎认哪些外挂字幕格式：编码名优先，编码读不出时看地址后缀；VobSub / SMI 交给引擎播不了，返回 nil。
  func testEmbySubtitleFormatHintsCoverEngineFormats() {
    XCTAssertEqual(EmbySubtitleFormat.hint(codec: "subrip", deliveryURL: nil), "srt")
    XCTAssertEqual(EmbySubtitleFormat.hint(codec: "srt", deliveryURL: nil), "srt")
    XCTAssertEqual(EmbySubtitleFormat.hint(codec: "ass", deliveryURL: nil), "ass")
    XCTAssertEqual(EmbySubtitleFormat.hint(codec: "ssa", deliveryURL: nil), "ssa")
    XCTAssertEqual(EmbySubtitleFormat.hint(codec: "webvtt", deliveryURL: nil), "vtt")
    XCTAssertEqual(EmbySubtitleFormat.hint(codec: "pgssub", deliveryURL: nil), "sup")
    XCTAssertEqual(EmbySubtitleFormat.hint(codec: "hdmv_pgs_subtitle", deliveryURL: nil), "sup")
    XCTAssertEqual(
      EmbySubtitleFormat.hint(codec: nil, deliveryURL: "/Videos/a.SRT?api_key=k"), "srt", "编码读不出时按地址后缀")
    XCTAssertNil(EmbySubtitleFormat.hint(codec: "sub", deliveryURL: "/Videos/a.sub"), "远程 VobSub 播不了")
    XCTAssertNil(EmbySubtitleFormat.hint(codec: "smi", deliveryURL: "/Videos/a.smi"))
    XCTAssertNil(EmbySubtitleFormat.hint(codec: nil, deliveryURL: "没有后缀"))
    XCTAssertNil(EmbySubtitleFormat.hint(codec: nil, deliveryURL: "/Videos/srt"), "没有扩展名不算")
    XCTAssertEqual(EmbySubtitleFormat.hint(codec: "", deliveryURL: "/Videos/a.ass"), "ass", "空编码名按后缀判断")
    XCTAssertNil(
      EmbySubtitleFormat.hint(codec: "sub", deliveryURL: "/Videos/a.srt"), "编码名认得但不支持时不再看后缀")
    XCTAssertNil(EmbySubtitleFormat.hint(codec: "mov_text", deliveryURL: "/Videos/a.srt"))
  }

  /// 两段片头挨在一起时，前一段按没有终点处理，不会把后一段的终点抢走。
  func testEmbyMarkersCloseAnUnfinishedIntroBeforeTheNextOne() throws {
    let source = try decode(
      EmbyMediaSource.self,
      #"""
      {"Id":"src4","Container":"mkv","Protocol":"File","MediaStreams":[],"Chapters":[
        {"StartPositionTicks":1000000000,"Name":"","MarkerType":"IntroStart"},
        {"StartPositionTicks":2000000000,"Name":"","MarkerType":"IntroStart"},
        {"StartPositionTicks":2600000000,"Name":"","MarkerType":"IntroEnd"}]}
      """#)
    XCTAssertEqual(
      source.serverSource().markers,
      [
        PlaybackMarker(kind: .intro, startSeconds: 100, endSeconds: nil),
        PlaybackMarker(kind: .intro, startSeconds: 200, endSeconds: 260),
      ])
  }

  /// Emby 的负流序号不是有效序号，不能作为上报序号，也不能让多条轨生成重复 id。
  func testEmbyNegativeMediaStreamIndexIsTreatedAsMissing() throws {
    let source = try decode(
      EmbyMediaSource.self,
      #"{"Id":"src","Container":"mkv","MediaStreams":[{"Type":"Subtitle","Codec":"subrip","Index":-1,"Title":"字幕"}]}"#)
    let tracks = source.serverSource().tracks
    XCTAssertEqual(tracks.count, 1)
    XCTAssertNil(tracks[0].serverStreamIndex, "负的流序号不能当上报序号")
    XCTAssertEqual(tracks[0].id, "subtitle:pos0", "序号缺失时用列表位置生成稳定标识")
  }

  func testEmbyMediaStreamDecodesTrackFields() throws {
    let json = Data(
      #"{"Type":"Subtitle","Codec":"subrip","Index":3,"Language":"chi","Title":"简体中文","DisplayTitle":"Chinese (SRT)","Channels":2,"IsDefault":true,"IsForced":true,"IsHearingImpaired":true,"IsExternal":true,"DeliveryMethod":"External","DeliveryUrl":"/Videos/m1/src1/Subtitles/3/0/Stream.srt"}"#
        .utf8)
    let stream = try JSONDecoder().decode(EmbyMediaStream.self, from: json)
    XCTAssertEqual(stream.index, 3)
    XCTAssertEqual(stream.language, "chi")
    XCTAssertEqual(stream.title, "简体中文")
    XCTAssertEqual(stream.channels, 2)
    XCTAssertEqual(stream.isForced, true)
    XCTAssertEqual(stream.isHearingImpaired, true)
    XCTAssertEqual(stream.isExternal, true)
    XCTAssertEqual(stream.deliveryMethod, "External")
    XCTAssertEqual(stream.deliveryURL, "/Videos/m1/src1/Subtitles/3/0/Stream.srt")
    let bare = try JSONDecoder().decode(EmbyMediaStream.self, from: Data(#"{"Type":"Audio","Codec":"aac"}"#.utf8))
    XCTAssertNil(bare.index)
    XCTAssertNil(bare.language)
    XCTAssertNil(bare.title)
    XCTAssertNil(bare.isForced)
    XCTAssertNil(bare.isExternal)
    XCTAssertNil(bare.deliveryMethod)
    XCTAssertNil(bare.deliveryURL)
  }

  func testResumePolicySkipsStartAndNearEnd() {
    let twoHours: Double = 7200
    XCTAssertNil(PlaybackResumePolicy.resumePosition(positionSeconds: 0, durationSeconds: twoHours))
    XCTAssertNil(PlaybackResumePolicy.resumePosition(positionSeconds: 59, durationSeconds: twoHours))
    XCTAssertEqual(PlaybackResumePolicy.resumePosition(positionSeconds: 1800, durationSeconds: twoHours), 1800)
    XCTAssertNil(PlaybackResumePolicy.resumePosition(positionSeconds: 6500, durationSeconds: twoHours))
    XCTAssertEqual(PlaybackResumePolicy.resumePosition(positionSeconds: 600, durationSeconds: nil), 600)
    XCTAssertTrue(PlaybackResumePolicy.isCompleted(positionSeconds: 6500, durationSeconds: twoHours))
    XCTAssertFalse(PlaybackResumePolicy.isCompleted(positionSeconds: 6400, durationSeconds: twoHours))
    XCTAssertFalse(PlaybackResumePolicy.isCompleted(positionSeconds: 6500, durationSeconds: nil), "没有时长不算看完")
    XCTAssertFalse(PlaybackResumePolicy.isCompleted(positionSeconds: 6500, durationSeconds: 0))
    XCTAssertEqual(Duration.seconds(754).formatted(.runtime), "12:34")
    XCTAssertEqual(Duration.seconds(3754).formatted(.runtime), "1:02:34")
  }

  func testDurationPrefersPlayerThenSelectedSourceThenItem() {
    // 起播后播放器读到的就是正在播的文件：服务器的片源记录过时（文件被洗版换成 3 小时的加长版，Emby 还记 2 小时）也不受影响。
    XCTAssertEqual(PlaybackDuration.seconds(player: 10_800, source: 7200, item: 7200), 10_800)
    // 起播前还没有实测值：条目记的是 2 小时的版本，选的是 3 小时的加长版，以所选片源为准。
    XCTAssertEqual(PlaybackDuration.seconds(player: nil, source: 10_800, item: 7200), 10_800)
    // 刚入库、Emby 还没分析出片源时长：退回条目的。
    XCTAssertEqual(PlaybackDuration.seconds(player: nil, source: nil, item: 7200), 7200)
    // 0、负数、非有限值都跳过（播放器还没读到时长时报 0）。
    XCTAssertEqual(PlaybackDuration.seconds(player: 0, source: .infinity, item: 7200), 7200)
    XCTAssertEqual(PlaybackDuration.seconds(player: .nan, source: -1, item: 0), nil)
    XCTAssertNil(PlaybackDuration.seconds(player: nil, source: nil, item: nil))
  }

  func testEmbySourceKeepsItsOwnRuntime() throws {
    let info = try decode(
      EmbyPlaybackInfo.self,
      #"{"MediaSources":[{"Id":"a","Container":"mkv","Protocol":"File","RunTimeTicks":108000000000,"MediaStreams":[]},{"Id":"b","Container":"mkv","Protocol":"File","MediaStreams":[]},{"Id":"c","Container":"mkv","Protocol":"File","RunTimeTicks":"bad","MediaStreams":[]}]}"#)
    let sources = info.mediaSources.map { $0.serverSource() }
    XCTAssertEqual(sources.map(\.id), ["a", "b", "c"], "时长读不出不影响片源本身")
    XCTAssertEqual(sources.map(\.runtimeSeconds), [10_800, nil, nil])
  }

  func testPlaybackMetadataPrefersMoviePilotAndFillsGapsFromServer() {
    let moviePilot = PlaybackMetadata(title: "MP 片名", overview: "  ", communityRating: 0)
    let server = PlaybackMetadata(
      title: "Emby 片名", overview: "Emby 简介", communityRating: 6.5, officialRating: "PG-13",
      posterURL: URL(string: "http://emby.local/p.jpg"))
    let merged = moviePilot.filling(server)
    XCTAssertEqual(merged.title, "MP 片名", "MoviePilot 有的项以它为准")
    XCTAssertEqual(merged.overview, "Emby 简介", "空白简介当作没有，用服务器的")
    XCTAssertEqual(merged.communityRating, 6.5, "0 分是没人打分，不算有评分")
    XCTAssertEqual(merged.officialRating, "PG-13", "MoviePilot 没有分级，用服务器的")
    XCTAssertEqual(merged.posterURL, URL(string: "http://emby.local/p.jpg"))
  }

  func testServerEpisodeMatchesMoviePilotEpisodeByIDThenNumberAndAirDate() throws {
    let list = try JSONDecoder().decode(
      [TmdbEpisode].self,
      from: Data(
        #"[{"id":11,"episode_number":1,"air_date":"2024-01-01"},{"id":12,"episode_number":2,"air_date":"2024-01-08"}]"#.utf8))
    func episode(number: Int?, tmdb: String? = nil, premiere: String? = nil) -> ServerMediaItem {
      ServerMediaItem(
        id: "e", kind: .episode, seasonNumber: 1, episodeNumber: number,
        externalIDs: tmdb.map { ["tmdb": $0] } ?? [:], premiereDate: premiere)
    }
    XCTAssertEqual(PlaybackMetadataLookup.episode(matching: episode(number: 1, tmdb: "12"), in: list)?.id, 12, "单集编号优先")
    XCTAssertNil(
      PlaybackMetadataLookup.episode(matching: episode(number: 2, tmdb: "99"), in: list),
      "有单集编号却不在这一季的列表里（比如按剧集组分季）：不按集号凑成第 2 集")
    XCTAssertEqual(PlaybackMetadataLookup.episode(matching: episode(number: 2), in: list)?.id, 12)
    XCTAssertEqual(
      PlaybackMetadataLookup.episode(matching: episode(number: 2, premiere: "2024-01-09T00:00:00Z"), in: list)?.id, 12,
      "日期差一天以内仍算对上")
    XCTAssertNil(
      PlaybackMetadataLookup.episode(matching: episode(number: 2, premiere: "2020-05-01T00:00:00Z"), in: list),
      "集号相同、播出日期对不上：服务器按别的顺序编号，不认")
    XCTAssertNil(PlaybackMetadataLookup.episode(matching: episode(number: nil), in: list))
    XCTAssertNil(PlaybackMetadataLookup.episode(matching: episode(number: 9), in: list))
  }

  func testMoviePilotLookupUsesTMDBThenDouban() {
    XCTAssertEqual(PlaybackMetadataLookup.lookupMedia(externalIDs: ["tmdb": "222", "douban": "35"], type: "电影")?.tmdb_id, 222)
    let douban = PlaybackMetadataLookup.lookupMedia(externalIDs: ["douban": "35"], type: "电视剧")
    XCTAssertEqual(douban?.douban_id, "35")
    XCTAssertEqual(douban?.type, "电视剧")
    XCTAssertNil(PlaybackMetadataLookup.lookupMedia(externalIDs: ["imdb": "tt1"], type: "电影"), "MoviePilot 详情只按 TMDB、豆瓣查")
  }

  @MainActor
  func testEmbyItemCarriesDisplayInfoAndKeylessImages() throws {
    let client = EmbyClient(baseURL: URL(string: "http://emby.local:8096/emby")!, apiKey: "secret-key")
    let episode = try decode(
      EmbyItem.self,
      #"{"Id":"e1","Type":"Episode","SeriesId":"s1","Overview":" 集简介 ","CommunityRating":7.2,"OfficialRating":"TV-14","ImageTags":{"Primary":"ep"},"SeriesPrimaryImageTag":"sp"}"#
    ).serverItem(image: { client.imageURL(itemID: $0, type: $1, tag: $2) })
    XCTAssertEqual(episode.seriesID, "s1")
    XCTAssertEqual(episode.overview, "集简介")
    XCTAssertEqual(episode.communityRating, 7.2)
    XCTAssertEqual(episode.officialRating, "TV-14")
    XCTAssertEqual(episode.posterURL?.path, "/emby/Items/s1/Images/Primary", "单集的竖版海报是剧的")
    XCTAssertEqual(episode.thumbnailURL?.path, "/emby/Items/e1/Images/Primary", "单集的横版图是这一集的截图")
    for url in [episode.posterURL, episode.thumbnailURL].compactMap({ $0 }) {
      XCTAssertFalse(url.absoluteString.contains("secret-key"), "图片地址不带密钥")
    }

    let movie = try decode(
      EmbyItem.self, #"{"Id":"m1","Type":"Movie","ImageTags":{"Primary":"mp"},"BackdropImageTags":["bd"]}"#
    ).serverItem(image: { client.imageURL(itemID: $0, type: $1, tag: $2) })
    XCTAssertEqual(movie.posterURL?.path, "/emby/Items/m1/Images/Primary")
    XCTAssertEqual(movie.thumbnailURL?.path, "/emby/Items/m1/Images/Backdrop", "没有横版缩略图时用背景图")
    XCTAssertNil(try decode(EmbyItem.self, #"{"Id":"x","Type":"Movie"}"#).serverItem().posterURL, "没有图片标签就不带图")
  }

  func testSeriesStartsFromFirstRegularEpisodeThatHasAFile() throws {
    func episode(_ id: String, season: Int?, episode: Int?, location: String? = "FileSystem") -> String {
      let s = season.map { #","ParentIndexNumber":\#($0)"# } ?? ""
      let e = episode.map { #","IndexNumber":\#($0)"# } ?? ""
      let l = location.map { #","LocationType":"\#($0)""# } ?? ""
      return #"{"Id":"\#(id)","Type":"Episode"\#(s)\#(e)\#(l)}"#
    }
    func first(_ episodes: [String]) throws -> String? {
      let page = try decode(EmbyItemsPage.self, #"{"Items":[\#(episodes.joined(separator: ","))]}"#)
      return PlaybackEpisodeOrder.firstEpisode(in: page.items.map { $0.serverItem(defaultKind: .episode) })?.id
    }
    XCTAssertEqual(
      try first([
        episode("special", season: 0, episode: 1),
        episode("s2e1", season: 2, episode: 1),
        episode("missing", season: 1, episode: 1, location: "Virtual"),
        episode("s1e2", season: 1, episode: 2),
        episode("s1e3", season: 1, episode: 3),
      ]), "s1e2")
    XCTAssertEqual(try first([episode("special", season: 0, episode: 1)]), "special", "只有特别篇时播放特别篇")
    XCTAssertEqual(try first([episode("a", season: nil, episode: 2), episode("b", season: nil, episode: 1)]), "b")
    XCTAssertNil(try first([episode("missing", season: 1, episode: 1, location: "Virtual")]))
    XCTAssertNil(try first([]))
  }

  func testUpNextResumesACopyRewatchedAfterAnotherCopyWasFinished() throws {
    // 同一集在两个媒体库各有一份：一份看完了，另一份看到一半。看到一半那份播得更晚（重新在看）就接着播它；
    // 更早（旧续播点）或读不到时间时以看完为准，接着看下一集。被看完的合集包含的那一集也一样。
    func episode(
      _ id: String, episode: Int, end: Int? = nil, played: Bool = false, position: Int = 0, lastPlayed: String? = nil
    ) -> String {
      let ticks = Int64(position) * 10_000_000
      let end = end.map { #","IndexNumberEnd":\#($0)"# } ?? ""
      let date = lastPlayed.map { #","LastPlayedDate":"\#($0)""# } ?? ""
      return #"{"Id":"\#(id)","Type":"Episode","ParentIndexNumber":1,"IndexNumber":\#(episode)\#(end),"RunTimeTicks":72000000000,"UserData":{"Played":\#(played),"PlaybackPositionTicks":\#(ticks)\#(date)}}"#
    }
    func upNext(_ episodes: [String]) throws -> (String, Bool)? {
      let items = try decode(EmbyItemsPage.self, #"{"Items":[\#(episodes.joined(separator: ","))]}"#).items
        .map { $0.serverItem(defaultKind: .episode) }
      return PlaybackEpisodeProgress.upNext(in: items).map { ($0.episode.id, $0.resumes) }
    }
    let first = episode("e1", episode: 1, played: true, lastPlayed: "2026-01-01T10:00:00.0000000Z")
    let finished = episode("e2a", episode: 2, played: true, lastPlayed: "2026-01-02T10:00:00.0000000Z")
    let next = episode("e3", episode: 3)
    let rewatching = episode("e2b", episode: 2, position: 1800, lastPlayed: "2026-02-01T21:30:00.1234567Z")
    XCTAssertEqual(try upNext([first, finished, rewatching, next])?.0, "e2b", "重新在看的那份")
    XCTAssertEqual(try upNext([first, finished, rewatching, next])?.1, true)
    let stale = episode("e2b", episode: 2, position: 1800, lastPlayed: "2025-12-31T10:00:00Z")
    XCTAssertEqual(try upNext([first, finished, stale, next])?.0, "e3", "旧续播点不盖掉看完")
    let undated = episode("e2b", episode: 2, position: 1800)
    XCTAssertEqual(try upNext([first, finished, undated, next])?.0, "e3", "读不到时间时以看完为准")
    // 看完了 E01–E02 的合集，之后又单独看了一半 E02。
    let pack = episode("pack", episode: 1, end: 2, played: true, lastPlayed: "2026-01-02T10:00:00Z")
    XCTAssertEqual(try upNext([pack, rewatching, next])?.0, "e2b")
    XCTAssertEqual(try upNext([pack, stale, next])?.0, "e3")
  }

  func testEmbyLastPlayedDateIsRead() throws {
    XCTAssertEqual(
      EmbyDate.parse("2026-02-01T21:30:00.1234567Z")?.timeIntervalSince1970 ?? 0,
      ISO8601DateFormatter().date(from: "2026-02-01T21:30:00Z")!.timeIntervalSince1970 + 0.1234567, accuracy: 0.0001)
    XCTAssertEqual(EmbyDate.parse("2026-02-01T21:30:00Z"), ISO8601DateFormatter().date(from: "2026-02-01T21:30:00Z"))
    XCTAssertEqual(EmbyDate.parse("2026-02-01T21:30:00"), ISO8601DateFormatter().date(from: "2026-02-01T21:30:00Z"))
    XCTAssertNil(EmbyDate.parse("昨天"))
  }

  func testUpNextContinuesTheFurthestWatchedEpisode() throws {
    // 每集 2 小时（72000000000 tick）；`position` 是续播点（秒）。
    func episode(
      _ id: String, season: Int, episode: Int, played: Bool = false, position: Int = 0, location: String = "FileSystem"
    ) -> String {
      let ticks = Int64(position) * 10_000_000
      return #"{"Id":"\#(id)","Type":"Episode","ParentIndexNumber":\#(season),"IndexNumber":\#(episode),"RunTimeTicks":72000000000,"LocationType":"\#(location)","UserData":{"Played":\#(played),"PlaybackPositionTicks":\#(ticks)}}"#
    }
    func items(_ episodes: [String]) throws -> [ServerMediaItem] {
      try decode(EmbyItemsPage.self, #"{"Items":[\#(episodes.joined(separator: ","))]}"#).items
        .map { $0.serverItem(defaultKind: .episode) }
    }
    func upNext(_ episodes: [String]) throws -> (String, Bool)? {
      PlaybackEpisodeProgress.upNext(in: try items(episodes)).map { ($0.episode.id, $0.resumes) }
    }

    let watchedTwo = [
      episode("s1e1", season: 1, episode: 1, played: true),
      episode("s1e2", season: 1, episode: 2, played: true),
      episode("s1e3", season: 1, episode: 3),
    ]
    XCTAssertTrue(try items(watchedTwo)[0].played, "读出 Emby 的已看完标记")
    XCTAssertEqual(try upNext(watchedTwo)?.0, "s1e3", "看完第 2 集，接着看第 3 集")
    XCTAssertEqual(try upNext(watchedTwo)?.1, false)

    let halfway = [episode("s1e1", season: 1, episode: 1, played: true), episode("s1e2", season: 1, episode: 2, position: 1800)]
    XCTAssertEqual(try upNext(halfway)?.0, "s1e2", "看到一半的接着看")
    XCTAssertEqual(try upNext(halfway)?.1, true)

    // 前面有一集看了一半，后面又看完了更靠后的：以最靠后的为准。
    XCTAssertEqual(
      try upNext([
        episode("s1e1", season: 1, episode: 1, position: 1800),
        episode("s2e1", season: 2, episode: 1, played: true),
        episode("s2e2", season: 2, episode: 2),
      ])?.0, "s2e2")
    // 实际遇到的：整季看完后又回头看了第 1、2 集几分钟——仍按看到的最后一集算，不回到前面。
    XCTAssertEqual(
      try upNext([
        episode("e1", season: 1, episode: 1, played: true, position: 698),
        episode("e2", season: 1, episode: 2, played: true, position: 306),
        episode("e3", season: 1, episode: 3, played: true),
        episode("e4", season: 1, episode: 4),
      ])?.0, "e4")
    // 续播点接近片尾算看完；不到 1 分钟不算看过。
    XCTAssertEqual(
      try upNext([episode("e1", season: 1, episode: 1, position: 7000), episode("e2", season: 1, episode: 2)])?.0, "e2")
    XCTAssertNil(try upNext([episode("e1", season: 1, episode: 1, position: 30), episode("e2", season: 1, episode: 2)]))
    // 特别篇、缺失的集不算；最后一集看完了就没有接着看的。
    XCTAssertEqual(
      try upNext([
        episode("sp", season: 0, episode: 1, played: true),
        episode("e1", season: 1, episode: 1, played: true),
        episode("missing", season: 1, episode: 2, location: "Virtual"),
        episode("e3", season: 1, episode: 3),
      ])?.0, "e3")
    XCTAssertNil(try upNext([episode("e1", season: 1, episode: 1, played: true)]), "全看完了")
    // 看完含两集的文件（E01–E02），同库里还有单独的 E02：接着看 E03，不重播 E02。
    XCTAssertEqual(
      try upNext([
        #"{"Id":"e1-2","Type":"Episode","ParentIndexNumber":1,"IndexNumber":1,"IndexNumberEnd":2,"RunTimeTicks":72000000000,"UserData":{"Played":true}}"#,
        episode("e2", season: 1, episode: 2),
        episode("e3", season: 1, episode: 3),
      ])?.0, "e3")
    let combined =
      #"{"Id":"e1-2","Type":"Episode","ParentIndexNumber":1,"IndexNumber":1,"IndexNumberEnd":2,"RunTimeTicks":72000000000,"UserData":{"Played":true}}"#
    XCTAssertEqual(
      try upNext([combined, episode("e2", season: 1, episode: 2, position: 1800), episode("e3", season: 1, episode: 3)])?.0,
      "e3", "单独的 E02 带着旧续播点：合集已经看完了它，不回去接着看")
    XCTAssertEqual(
      try upNext([
        episode("e1", season: 1, episode: 1, played: true), combined,
        episode("e2", season: 1, episode: 2), episode("e3", season: 1, episode: 3),
      ])?.0, "e3", "单独的 E01 排在合集前面：合集看完的范围不丢")
    // 两份看完的合集范围重叠（E01–E05、E02–E03）：接着看 E06，详情页核对用的「看完的最后一集」也是到 E05 的那份。
    let overlapping = try items([
      #"{"Id":"e1-5","Type":"Episode","ParentIndexNumber":1,"IndexNumber":1,"IndexNumberEnd":5,"UserData":{"Played":true}}"#,
      #"{"Id":"e2-3","Type":"Episode","ParentIndexNumber":1,"IndexNumber":2,"IndexNumberEnd":3,"UserData":{"Played":true}}"#,
      episode("e6", season: 1, episode: 6),
    ])
    XCTAssertEqual(PlaybackEpisodeProgress.upNext(in: overlapping)?.episode.id, "e6")
    XCTAssertEqual(PlaybackEpisodeProgress.lastWatched(in: overlapping)?.id, "e1-5")
    // 只看完 E01–E05，没看过的 E02–E07 起始集被覆盖：接着看 E06，看完的最后一集仍是 E01–E05，不被推到 E07。
    let unwatchedOverlap = try items([
      #"{"Id":"e1-5","Type":"Episode","ParentIndexNumber":1,"IndexNumber":1,"IndexNumberEnd":5,"UserData":{"Played":true}}"#,
      #"{"Id":"e2-7","Type":"Episode","ParentIndexNumber":1,"IndexNumber":2,"IndexNumberEnd":7}"#,
      episode("e6", season: 1, episode: 6),
    ])
    XCTAssertEqual(PlaybackEpisodeProgress.upNext(in: unwatchedOverlap)?.episode.id, "e6")
    XCTAssertEqual(PlaybackEpisodeProgress.lastWatched(in: unwatchedOverlap)?.id, "e1-5")
    // 缺季集编号的文件排不进顺序：有编号齐全的正片时不参与接着看哪一集。
    let unnumberedWatched =
      #"{"Id":"x","Type":"Episode","RunTimeTicks":72000000000,"UserData":{"Played":true}}"#
    let unnumbered = #"{"Id":"x","Type":"Episode","RunTimeTicks":72000000000}"#
    XCTAssertEqual(
      try upNext([
        episode("e1", season: 1, episode: 1, played: true), episode("e2", season: 1, episode: 2), unnumberedWatched,
      ])?.0, "e2", "看完的未编号文件不让人以为整部看完了")
    XCTAssertEqual(
      try PlaybackEpisodeProgress.lastWatched(in: items([
        episode("e1", season: 1, episode: 1, played: true), episode("e2", season: 1, episode: 2), unnumberedWatched,
      ]))?.id, "e1")
    XCTAssertNil(
      try upNext([
        episode("e1", season: 1, episode: 1, played: true), episode("e2", season: 1, episode: 2, played: true), unnumbered,
      ]), "没看过的未编号文件不算最后一集的下一集")
    XCTAssertEqual(
      try upNext([unnumberedWatched, #"{"Id":"y","Type":"Episode","RunTimeTicks":72000000000}"#])?.0, "y",
      "全都缺编号时仍按服务器的顺序接着看")
    // 服务器给的结束集号异常大也照常算，不逐集展开。
    XCTAssertNil(
      try upNext([
        #"{"Id":"bad","Type":"Episode","ParentIndexNumber":1,"IndexNumber":1,"IndexNumberEnd":2000000000,"UserData":{"Played":true}}"#,
        episode("e2", season: 1, episode: 2),
      ]), "看完的范围包含后面所有集")
    // 同一部剧在两个媒体库各有一份：同一集在哪份上看完都算，接着看下一集，不会落到另一份的同一集上。
    XCTAssertEqual(
      try upNext([
        episode("a1", season: 1, episode: 1, played: true),
        episode("a2", season: 1, episode: 2),
        episode("b1", season: 1, episode: 1),
        episode("b2", season: 1, episode: 2, position: 1800),
      ]).map { "\($0.0)\($0.1)" }, "b2true", "另一份上第 2 集看到一半：接着看那一份")
    XCTAssertEqual(
      try upNext([
        episode("a1", season: 1, episode: 1, played: true),
        episode("b1", season: 1, episode: 1),
        episode("a2", season: 1, episode: 2),
        episode("b2", season: 1, episode: 2),
      ])?.0, "a2")
    XCTAssertEqual(
      PlaybackEpisodeProgress.lastWatched(in: try items([
        episode("e1", season: 1, episode: 1, played: true, position: 698),
        episode("e2", season: 1, episode: 2, played: true),
      ]))?.id, "e2", "服务器上看完的最后一集，详情页据此在集列表里找下一集")
    XCTAssertNil(
      PlaybackEpisodeProgress.lastWatched(in: try items([
        episode("e1", season: 1, episode: 1, played: true), episode("e2", season: 1, episode: 2, position: 1800),
      ])), "后面还有看到一半的，接着看它")
    XCTAssertNil(try upNext([episode("e1", season: 1, episode: 1)]), "一集都没看过")

    XCTAssertEqual(
      PlaybackEpisodeProgress.latestSeason(in: try items([
        episode("sp", season: 0, episode: 1), episode("s3", season: 3, episode: 1, location: "Virtual"),
        episode("s2", season: 2, episode: 1), episode("s1", season: 1, episode: 1),
      ])), 2, "最新的、有文件的正片季")
  }

  func testProgressFractionOnlyForAValidResumePoint() {
    XCTAssertEqual(PlaybackResumePolicy.progressFraction(positionSeconds: 1800, durationSeconds: 3600), 0.5)
    XCTAssertNil(PlaybackResumePolicy.progressFraction(positionSeconds: 30, durationSeconds: 3600), "不到 1 分钟不算看过")
    XCTAssertNil(PlaybackResumePolicy.progressFraction(positionSeconds: 3400, durationSeconds: 3600), "接近片尾算看完")
    XCTAssertNil(PlaybackResumePolicy.progressFraction(positionSeconds: 1800, durationSeconds: nil), "不知道时长不画")
    XCTAssertNil(PlaybackResumePolicy.progressFraction(positionSeconds: 1800, durationSeconds: 0))
  }

  @MainActor
  func testSeriesPlayActionShowsProgressAndEpisodeWhenResuming() {
    let half = ServerMediaItem(
      id: "e5", kind: .episode, seasonNumber: 2, episodeNumber: 5, runtimeSeconds: 3600, resumePositionSeconds: 900)
    let target = PlaybackTarget.serverItem(serverName: "emby", itemID: "e5")
    let resuming = SeriesPlayAction.labeled(.play(target), resumeFile: half, season: 2, episode: 5)
    XCTAssertEqual(resuming.title, "第 2 季第 5 集", "看到一半：播放图标、进度条和季集号")
    XCTAssertEqual(resuming.progress, 0.25)
    XCTAssertEqual(resuming.accessibilityLabel, "继续播放 第 2 季第 5 集")

    let fresh = SeriesPlayAction.labeled(.play(target), resumeFile: nil, season: 2, episode: 6)
    XCTAssertEqual(fresh.title, "第 2 季第 6 集", "有集号时只写集号，不写动词")
    XCTAssertEqual(fresh.accessibilityLabel, "播放 第 2 季第 6 集")
    XCTAssertNil(fresh.progress)

    let unnumbered = ServerMediaItem(id: "x", kind: .episode, runtimeSeconds: 3600, resumePositionSeconds: 900)
    let resumingUnnumbered = SeriesPlayAction.labeled(.play(target), resumeFile: unnumbered, season: nil, episode: nil)
    XCTAssertEqual(resumingUnnumbered.title, "继续播放", "没有集号时写动词")
    XCTAssertEqual(resumingUnnumbered.progress, 0.25)
  }

  @MainActor
  func testHeroPlayLabelWaitsForProgressAndUnifiesCopy() {
    let target = PlaybackTarget.serverItem(serverName: "emby", itemID: "e5")
    let series = SeriesPlayAction(title: "第 2 季第 5 集", progress: 0.25, accessibilityLabel: "继续播放 第 2 季第 5 集", action: .play(target))
    XCTAssertNil(
      MediaDetailView.heroPlayLabel(isReady: false, seriesAction: series, movieProgress: nil),
      "进度第一次读完前只有图标，不先写「播放」再改")
    XCTAssertEqual(
      MediaDetailView.heroPlayLabel(isReady: true, seriesAction: series, movieProgress: nil),
      .init(title: "第 2 季第 5 集", progress: 0.25, accessibilityLabel: "继续播放 第 2 季第 5 集"))
    XCTAssertEqual(
      MediaDetailView.heroPlayLabel(isReady: true, seriesAction: nil, movieProgress: 0.4),
      .init(title: "继续播放", progress: 0.4, accessibilityLabel: "继续播放"),
      "电影看到一半：进度条和「继续播放」")
    XCTAssertEqual(
      MediaDetailView.heroPlayLabel(isReady: true, seriesAction: nil, movieProgress: nil),
      .init(title: "播放", accessibilityLabel: "播放"))
  }

  @MainActor
  func testContinueDecisionPlaysUnlessThereIsEvidenceOfAnotherEpisode() {
    func match(airDate: AirDateCheck, conflict: Bool = false, offset: Bool = false) -> UncertainEpisodeMatch {
      var match = UncertainEpisodeMatch(season: 1, episode: 2, episodeGroup: nil, airDate: airDate)
      match.identityConflict = conflict
      match.hasConsistentSeasonOffset = offset
      return match
    }
    let differs = AirDateCheck.differs(server: "2024-01-01", moviePilot: "2024-03-01")
    XCTAssertTrue(match(airDate: .matches).hasNoContraryEvidence)
    XCTAssertTrue(match(airDate: .unknown).hasNoContraryEvidence, "核对不了日期也以 TMDB 集列表为准")
    XCTAssertFalse(match(airDate: .matches, conflict: true).hasNoContraryEvidence, "编号指向别的集")
    XCTAssertFalse(match(airDate: differs).hasNoContraryEvidence, "播出日期对不上，多半是别的集")
    XCTAssertFalse(match(airDate: differs, offset: true).hasNoContraryEvidence, "整季差两三天交给面板说明")

    // 按下做什么见 `SeriesContinuationTests`。
  }

  @MainActor
  func testSeriesPlayActionTitleNamesTheEpisode() {
    XCTAssertEqual(SeriesPlayAction.title(resumes: true, season: 2, episode: 5), "继续播放 第 2 季第 5 集")
    XCTAssertEqual(SeriesPlayAction.title(resumes: false, season: 2, episode: 6), "播放 第 2 季第 6 集")
    XCTAssertEqual(SeriesPlayAction.title(resumes: false, season: 0, episode: 1), "播放 特别篇第 1 集")
    XCTAssertEqual(SeriesPlayAction.title(resumes: true, season: nil, episode: 3), "继续播放")
  }

  func testEpisodeTitleShowsSeriesAndNumbers() throws {
    func titles(_ item: ServerMediaItem) -> (primary: String, secondary: String?) {
      item.metadata.playerTitles(isEpisode: item.kind == .episode)
    }
    func line(_ item: ServerMediaItem) -> String { PlaybackTitles.singleLine(titles(item)) }
    let episode = try embyItem(
      #"{"Id":"e","Type":"Episode","Name":"开端","SeriesName":"某剧","ParentIndexNumber":1,"IndexNumber":1}"#)
    XCTAssertEqual(line(episode), "某剧 · 第 1 季 第 1 集 · 开端")
    XCTAssertEqual(titles(episode).primary, "第 1 季 第 1 集 · 开端")
    XCTAssertEqual(titles(episode).secondary, "某剧")
    let movie = try embyItem(#"{"Id":"m","Type":"Movie","Name":"电影名"}"#)
    XCTAssertEqual(line(movie), "电影名")
    XCTAssertNil(titles(movie).secondary)

    // 集名只是占位时不重复显示。
    for placeholder in ["第1集", "第 1 集", "第一集", "第12话", "Episode 1", "EP01", "e3", "1"] {
      let item = try embyItem(
        #"{"Id":"e","Type":"Episode","Name":"\#(placeholder)","SeriesName":"小城良方","ParentIndexNumber":1,"IndexNumber":1}"#)
      XCTAssertEqual(line(item), "小城良方 · 第 1 季 第 1 集", placeholder)
      XCTAssertEqual(
        BaseItemDto(item: item, metadata: item.metadata).name, "第 1 季 第 1 集", "信息面板的标题也不显示占位集名：\(placeholder)")
    }
    XCTAssertFalse(PlaybackTitles.isPlaceholderEpisodeName("第一集 重逢", episodeNumber: 1))
    // 纯数字只在等于集号时算占位，真实的数字集名保留。
    XCTAssertTrue(PlaybackTitles.isPlaceholderEpisodeName("03", episodeNumber: 3))
    let numbered = try embyItem(
      #"{"Id":"e","Type":"Episode","Name":"1984","SeriesName":"某剧","ParentIndexNumber":1,"IndexNumber":3}"#)
    XCTAssertEqual(line(numbered), "某剧 · 第 1 季 第 3 集 · 1984")
    XCTAssertFalse(PlaybackTitles.isPlaceholderEpisodeName("12", episodeNumber: nil))
    // 没有季集号时，占位集名仍然保留，否则标题是空的。
    let bare = try embyItem(#"{"Id":"e","Type":"Episode","Name":"第1集"}"#)
    XCTAssertEqual(line(bare), "第1集")
  }

  func testEpisodeTitleWrapsBetweenFieldsWithoutSplittingNames() throws {
    let episode = PlaybackMetadata(title: "归途 · 下", seriesName: "山河 · 冬", seasonNumber: 2, episodeNumber: 12)
    let lines = try XCTUnwrap(episode.episodeTitleLines)
    XCTAssertEqual(lines.heading, "山河 · 冬 · 第 2 季 第 12 集")
    XCTAssertEqual(lines.detail, "归途 · 下")
    XCTAssertEqual(
      PlaybackTitles.join([lines.heading, lines.detail]), PlaybackTitles.singleLine(episode.playerTitles(isEpisode: true)))

    let placeholder = PlaybackMetadata(title: "EP02", seriesName: "山河", episodeNumber: 2)
    XCTAssertEqual(placeholder.episodeTitleLines?.heading, "山河")
    XCTAssertEqual(placeholder.episodeTitleLines?.detail, "第 2 集")
    XCTAssertNil(PlaybackMetadata(title: "EP02", episodeNumber: 2).episodeTitleLines)
    XCTAssertNil(PlaybackMetadata(title: "归途 · 下").episodeTitleLines)
    XCTAssertEqual(PlaybackMetadata(title: "归途", seriesName: "山河").episodeTitleLines?.detail, "归途")
  }

  @MainActor
  func testHomeCardsOfferInAppPlaybackOnlyForAdministratorMoviesAndSeriesOnPlayableEmby() throws {
    func item(_ type: String, itemID: String? = "m1") throws -> MediaServerPlayItem {
      let idField = itemID.map { #","item_id":"\#($0)""# } ?? ""
      return try JSONDecoder().decode(
        MediaServerPlayItem.self,
        from: Data(#"{"id":"x","title":"t","type":"\#(type)","server_type":"emby"\#(idField)}"#.utf8))
    }
    func itemID(
      _ item: MediaServerPlayItem, server: String = "emby", admin: Bool = true,
      backendVersion: BackendVersion = BackendVersion("v3.2.6")
    ) -> String? {
      HomeViewModel.inAppPlaybackItemID(
        item, server: server, playableServers: ["emby"], canRequestSuperUserEndpoints: admin,
        backendVersion: backendVersion)
    }
    XCTAssertEqual(itemID(try item("电影")), "m1")
    XCTAssertEqual(itemID(try item("电视剧", itemID: " m2 ")), "m2")
    XCTAssertNil(itemID(try item("电影"), admin: false))
    XCTAssertNil(itemID(try item("音乐")))
    XCTAssertNil(itemID(try item("电影"), server: "emby-unconfigured"), "服务器未配置地址和密钥时不显示播放")
    XCTAssertNil(itemID(try item("电影", itemID: nil)))
    XCTAssertNil(itemID(try item("电影", itemID: "  ")))
    XCTAssertNil(itemID(try item("电影"), backendVersion: BackendVersion("v3.2.5")), "v3.2.6 以前的后端不提供应用内播放")
    XCTAssertNil(itemID(try item("电影"), backendVersion: BackendVersion(nil)), "读不出版本时不提供")
    XCTAssertEqual(itemID(try item("电影"), backendVersion: BackendVersion("v3.2.6-1")), "m1")
  }

  func testPlaybackFailureMessageFollowsEngineErrorKind() {
    typealias M = PlaybackFailureMessage
    func message(_ kind: String?, domain: String? = nil, code: Int? = nil, ffmpeg: Int? = nil) -> String {
      M.message(
        for: PlaybackFailure(
          kind: kind, underlyingDomain: domain, underlyingCode: code, ffmpegErrorCode: ffmpeg, message: "engine text"))
    }

    XCTAssertEqual(message("dolbyVisionRequiresHardware"), M.dolbyVisionUnavailable)
    // 打不开片源：只有底层是网络错误时才提网络；FFmpeg 认不出数据是格式问题。
    XCTAssertEqual(message("sourceOpenFailed", domain: NSURLErrorDomain, code: -1004), M.sourceUnreachable)
    XCTAssertEqual(message("sourceOpenFailed", domain: "AetherEngine.DemuxerError", code: 0, ffmpeg: -1_094_995_529), M.unknownFormat)
    XCTAssertEqual(message("sourceOpenFailed", domain: "AetherEngine.DemuxerError", code: 1), M.loadFailedGeneric)
    // 服务器的 HTTP 回答。
    XCTAssertEqual(message("sourceRefused", code: 403), M.sourceRefused)
    XCTAssertEqual(message("sourceRateLimited", code: 429), M.sourceRateLimited)
    XCTAssertEqual(message("sourceCertificateRejected", domain: NSURLErrorDomain, code: -1202), M.certificateRejected)
    // 播放中：系统播放器失败时，底层是网络错误才提网络，否则是格式问题（错误原文按设备语言翻译过，不拿来分类）。
    XCTAssertEqual(message("nativeItemFailed", domain: NSURLErrorDomain, code: -1005), M.sourceInterrupted)
    XCTAssertEqual(message("nativeItemFailed", domain: "AVFoundationErrorDomain", code: -11821), M.formatUnsupported)
    XCTAssertEqual(message("vodSourceFailed", domain: NSURLErrorDomain, code: -1001), M.sourceInterrupted)
    XCTAssertEqual(message("vodSourceFailed", code: 5), M.playbackInterrupted)
    XCTAssertEqual(message("softwarePipelineFailed"), M.decodeFailed)
    XCTAssertEqual(message("audioBridgeProducedNoOutput"), M.audioUndecodable)
    XCTAssertEqual(message("storageExhausted", code: -28), M.storageExhausted)
    // 7.80.0 新增的类别。
    XCTAssertEqual(message("sourceFabricatesRanges", code: 206), M.sourceRangesUnreliable)
    XCTAssertEqual(message("encryptedWithoutKey"), M.encryptedSource)
    XCTAssertEqual(message("decryptionFailed"), M.decryptionFailed)
    XCTAssertEqual(message("customSourceProbeFailed"), M.loadFailedGeneric)
    // 直播相关的类别。
    XCTAssertEqual(message("hlsFormatUnsupported"), M.liveFormatUnsupported)
    XCTAssertEqual(message("hlsPlaylistOnRawLivePath"), M.liveFormatUnsupported)
    XCTAssertEqual(message("hlsIngestFailed"), M.liveStreamFailed)
    XCTAssertEqual(message("liveSourceUnavailable"), M.liveSourceUnavailable)
    XCTAssertEqual(message("liveReloadNeverReady"), M.liveReconnectFailed)
    XCTAssertEqual(message("demuxedAudioLiveUnsupported"), M.liveAudioUnsupported)
    XCTAssertEqual(message("audioSessionFailed"), M.audioPlaybackFailed)
    XCTAssertEqual(message(M.initializationKind), M.playerInitializationFailed)
    XCTAssertEqual(message(nil), M.playbackFailedGeneric, "引擎没给类别时给通用提示")
    XCTAssertEqual(message("someKindAddedLater"), M.playbackFailedGeneric, "引擎以后新增的类别不会让提示出错")

    // `liveSourceUnavailable` 不在里面：引擎只报重连预算用尽，提示给的是「检查网络或源状态」的排查建议，
    // 不是把失败归因给网络（归因性的网络提示只在底层确实是 `NSURLErrorDomain` 时出现）。
    let withoutNetworkEvidence: [String?] = [
      "dolbyVisionRequiresHardware", "nativeItemFailed", "softwarePipelineFailed", "audioBridgeProducedNoOutput",
      "storageExhausted", "vodSourceFailed", "reloadFailed", "masterPlaylistRejected",
      "sourceFabricatesRanges", "encryptedWithoutKey", "decryptionFailed", "customSourceProbeFailed",
      "hlsFormatUnsupported", "hlsPlaylistOnRawLivePath", "hlsIngestFailed",
      "liveReloadNeverReady", "demuxedAudioLiveUnsupported", "audioSessionFailed", nil,
    ]
    for kind in withoutNetworkEvidence {
      XCTAssertFalse(message(kind).contains("网络"), "没有指向网络的证据时不提网络：\(String(describing: kind))")
    }
    for text in [
      M.dolbyVisionUnavailable, M.sourceUnreachable, M.sourceInterrupted, M.sourceRefused, M.sourceRateLimited,
      M.certificateRejected, M.unknownFormat, M.formatUnsupported, M.decodeFailed, M.audioUndecodable,
      M.audioSwitchFailed, M.storageExhausted, M.loadFailedGeneric, M.playbackInterrupted, M.playerInitializationFailed,
      M.playbackFailedGeneric, M.sourceRangesUnreliable, M.encryptedSource, M.decryptionFailed,
      M.liveFormatUnsupported, M.liveStreamFailed, M.liveSourceUnavailable, M.liveReconnectFailed,
      M.liveAudioUnsupported, M.audioPlaybackFailed,
    ] {
      XCTAssertLessThanOrEqual(text.count, 30, "提示在全局通知里单行显示：\(text)")
    }
  }

  /// 引擎 7.82.0 的全部失败类别都有专门提示：只有 `sourceOpenFailed` 的通用分支和
  /// `customSourceProbeFailed`（本应用不产生）复用「读取片源失败」。
  func testEveryEngineErrorKindHasItsOwnMessage() {
    typealias M = PlaybackFailureMessage
    func message(_ kind: String) -> String {
      M.message(for: PlaybackFailure(kind: kind, message: "engine text"))
    }
    let expected: [(String, String)] = [
      ("sourceOpenFailed", M.loadFailedGeneric),
      ("sourceRefused", M.sourceRefused),
      ("sourceCertificateRejected", M.certificateRejected),
      ("sourceFabricatesRanges", M.sourceRangesUnreliable),
      ("customSourceProbeFailed", M.loadFailedGeneric),
      ("hlsFormatUnsupported", M.liveFormatUnsupported),
      ("hlsIngestFailed", M.liveStreamFailed),
      ("liveSourceUnavailable", M.liveSourceUnavailable),
      ("hlsPlaylistOnRawLivePath", M.liveFormatUnsupported),
      ("dolbyVisionRequiresHardware", M.dolbyVisionUnavailable),
      ("demuxedAudioLiveUnsupported", M.liveAudioUnsupported),
      ("encryptedWithoutKey", M.encryptedSource),
      ("decryptionFailed", M.decryptionFailed),
      ("nativeItemFailed", M.formatUnsupported),
      ("noPlayableTrackWithinBudget", M.formatUnsupported),
      ("masterPlaylistRejected", M.formatUnsupported),
      ("vodSourceFailed", M.playbackInterrupted),
      ("sourceRateLimited", M.sourceRateLimited),
      ("softwarePipelineFailed", M.decodeFailed),
      ("audioSessionFailed", M.audioPlaybackFailed),
      ("reloadFailed", M.playbackInterrupted),
      ("liveReloadNeverReady", M.liveReconnectFailed),
      ("audioTrackSwitchFailed", M.audioSwitchFailed),
      ("audioBridgeProducedNoOutput", M.audioUndecodable),
      ("storageExhausted", M.storageExhausted),
    ]
    for (kind, text) in expected {
      XCTAssertEqual(message(kind), text, "类别：\(kind)")
      XCTAssertNotEqual(message(kind), M.playbackFailedGeneric, "类别 \(kind) 落到了通用提示")
    }
  }
}

// MARK: - 播完后的动作

@MainActor
final class PlaybackEndActionTests: XCTestCase {
  private func action(
    switching: Bool = false, seeking: Bool = false, hasNext: Bool = true, canLookUpNext: Bool = false
  ) -> MediaSession.EndAction {
    MediaSession.endAction(
      isSwitchingItem: switching, isSeeking: seeking, isLiveStream: false,
      nextItem: hasNext ? PlaybackIntent(item: BaseItemDto(id: "e2")) : nil, canLookUpNext: canLookUpNext)
  }

  func testEndingExtraDoesNotAdvanceAnEpisodeOrStartAnEpisodeLookup() {
    let action = MediaSession.endAction(
      isSwitchingItem: false, isSeeking: false, isLiveStream: false,
      nextItem: PlaybackIntent(item: BaseItemDto(id: "e2")), canLookUpNext: true, isExtra: true)
    guard case .exit = action else { return XCTFail("花絮结束不能视作本集看完") }
  }

  func testContinuesWithNextEpisode() {
    guard case .playNext(let next) = action() else { return XCTFail("应接着播下一集") }
    XCTAssertEqual(next.item.id, "e2")
  }

  func testEndingDuringManualSwitchWaitsForIt() {
    guard case .waitForSwitch = action(switching: true) else { return XCTFail("正在换集时不能退出") }
  }

  func testExitsWithoutNextEpisodeOrWhileSeeking() {
    guard case .exit = action(hasNext: false) else { return XCTFail("没有下一集应退出") }
    guard case .exit = action(seeking: true) else { return XCTFail("拖动中播完应退出") }
  }

  func testEpisodeQueueLooksUpNextAgainWhenItWasNotKnown() {
    // 按集播放：开播时下一集还没入库（或查询还没回来），播完时重新查一次，不直接退出。
    guard case .lookUpNext = action(hasNext: false, canLookUpNext: true) else { return XCTFail("应重新查下一集") }
    guard case .playNext = action(canLookUpNext: true) else { return XCTFail("已知下一集时直接播") }
    guard case .exit = action(hasNext: false) else { return XCTFail("没有下一集时退出") }
  }

  func testNextFoundBySkippingMissingEpisodesIsRecheckedAtTheEnd() {
    // 开播时第 2 集还没入库，队列记下的是第 3 集；播完时第 2 集可能已经入库，要按顺序先播它。
    let recheck = MediaSession.endAction(
      isSwitchingItem: false, isSeeking: false, isLiveStream: false,
      nextItem: PlaybackIntent(item: BaseItemDto(id: "e3")), canLookUpNext: true, nextNeedsRecheck: true)
    guard case .lookUpNext = recheck else { return XCTFail("应重新确认下一集，实际 \(recheck)") }
  }
}

// MARK: - 地址探测

final class PreferredReachabilityTests: XCTestCase {
  private struct Unreachable: Error {}

  private func probe(_ delays: [String: Duration], failing: Set<String> = []) -> @Sendable (String) async throws -> String {
    { candidate in
      try await Task.sleep(for: delays[candidate] ?? .zero)
      if failing.contains(candidate) { throw Unreachable() }
      return "server-" + candidate
    }
  }

  func testEarlierCandidateWinsWhenItAnswersWithinGrace() async {
    let result = await PreferredReachability.first(
      of: ["lan", "wan"], grace: .milliseconds(500), probe: probe(["lan": .milliseconds(100)]))
    XCTAssertEqual(try result.get(), "server-lan")
  }

  func testLaterCandidateIsUsedWhenEarlierFails() async {
    let result = await PreferredReachability.first(
      of: ["lan", "wan"], grace: .seconds(5), probe: probe(["lan": .milliseconds(50)], failing: ["lan"]))
    XCTAssertEqual(try result.get(), "server-wan")
  }

  func testLaterCandidateIsUsedAfterGraceWhenEarlierHangs() async {
    let started = ContinuousClock.now
    let result = await PreferredReachability.first(
      of: ["lan", "wan"], grace: .milliseconds(100), probe: probe(["lan": .seconds(10)]))
    XCTAssertEqual(try result.get(), "server-wan")
    XCTAssertLessThan(ContinuousClock.now - started, .seconds(5), "不等内网超时")
  }

  func testAllFailuresAreReported() async {
    let result = await PreferredReachability.first(
      of: ["lan", "wan"], grace: .milliseconds(100), probe: probe([:], failing: ["lan", "wan"]))
    guard case .failure(let failures) = result else { return XCTFail("应全部失败") }
    XCTAssertEqual(failures.errors.count, 2)
  }
}

// MARK: - Emby 客户端

@MainActor
final class EmbyClientTests: XCTestCase {
  override func setUp() {
    super.setUp()
    PlaybackURLProtocol.stub.reset()
  }

  private func client(_ base: String = "https://wan.playback-tests.local/emby", key: String = "k+&=y") -> EmbyClient {
    EmbyClient(
      baseURL: URL(string: base)!, apiKey: key, deviceID: "device-1", session: PlaybackURLProtocol.session)
  }

  func testPathsStayUnderReverseProxyPrefixAndIDsAreEncodedOnce() throws {
    let url = try client().url(["Users", "u 1", "Items", "a/b%c"])
    XCTAssertEqual(url.host, "wan.playback-tests.local")
    XCTAssertEqual(url.path(percentEncoded: true), "/emby/Users/u%201/Items/a%2Fb%25c")
    XCTAssertEqual(url.path, "/emby/Users/u 1/Items/a/b%c")
  }

  func testDirectStreamURLCarriesKeyAndSessionOnlyInQuery() throws {
    let selection = EmbyDirectPlay.Selection(
      source: EmbyMediaSource(id: "src&1", container: "mp4", mediaStreams: []), fileExtension: "mp4")
    let url = try client().directStreamURL(itemID: "m1", selection: selection, playSessionID: "ps 1")
    XCTAssertEqual(url.path, "/emby/Videos/m1/stream.mp4")
    let query = Dictionary(
      uniqueKeysWithValues: URLComponents(url: url, resolvingAgainstBaseURL: false)!.queryItems!.map {
        ($0.name, $0.value)
      })
    XCTAssertEqual(query["Static"], "true")
    XCTAssertEqual(query["MediaSourceId"], "src&1")
    XCTAssertEqual(query["PlaySessionId"], "ps 1")
    XCTAssertEqual(query["DeviceId"], "device-1")
    XCTAssertEqual(query["api_key"], "k+&=y")
  }

  func testRequestsAuthenticateByHeaderAndMissingItemIsNil() async throws {
    PlaybackURLProtocol.stub.configure { $0.users = #"[{"Id":"u1","Name":"admin"}]"# }
    let users = try await client().users()
    XCTAssertEqual(users.map(\.id), ["u1"])
    let request = try XCTUnwrap(PlaybackURLProtocol.stub.requests().last)
    XCTAssertEqual(request.headers["X-Emby-Token"], "k+&=y")
    XCTAssertTrue(request.headers["X-Emby-Authorization"]?.contains(#"DeviceId="device-1""#) == true)
    XCTAssertNil(request.url.query, "接口请求的密钥只走请求头，不进 URL")

    let missing = try await client().item(id: "nope", userID: "u1")
    XCTAssertNil(missing)
  }

  func testTransportErrorsDoNotExposeAddressOrKey() async {
    PlaybackURLProtocol.stub.configure { $0.unreachableHosts = ["wan.playback-tests.local"] }
    do {
      _ = try await client(key: "secret-key").users()
      XCTFail("应当连接失败")
    } catch {
      XCTAssertEqual(error as? EmbyClientError, .unreachable(transportSecurity: false))
      XCTAssertFalse(String(describing: error).contains("secret-key"))
      XCTAssertFalse(String(describing: error).contains("playback-tests"))
    }
  }

  func testPlaybackInfoAsksForDirectPlayOnly() async throws {
    PlaybackURLProtocol.stub.configure { $0.playbackInfo = #"{"MediaSources":[],"PlaySessionId":"p"}"# }
    let info = try await client().playbackInfo(itemID: "m1", userID: "u1")
    XCTAssertEqual(info.playSessionID, "p")
    let request = try XCTUnwrap(PlaybackURLProtocol.stub.requests().last)
    XCTAssertEqual(request.method, "POST")
    let query = Dictionary(
      uniqueKeysWithValues: URLComponents(url: request.url, resolvingAgainstBaseURL: false)!.queryItems!.map {
        ($0.name, $0.value ?? "")
      })
    XCTAssertEqual(query["UserId"], "u1")
    XCTAssertEqual(query["EnableTranscoding"], "false")
    XCTAssertEqual(query["EnableDirectStream"], "false")
    let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: request.body) as? [String: Any])
    let profile = try XCTUnwrap(body["DeviceProfile"] as? [String: Any])
    XCTAssertEqual((profile["TranscodingProfiles"] as? [Any])?.count, 0)
    let subtitleProfiles = try XCTUnwrap(profile["SubtitleProfiles"] as? [[String: Any]])
    let external = Set(
      subtitleProfiles.filter { $0["Method"] as? String == "External" }.compactMap { $0["Format"] as? String })
    XCTAssertEqual(
      external, ["srt", "subrip", "ass", "ssa", "vtt", "pgssub"],
      "只声明引擎能播的外挂格式；VobSub（sub / dvdsub / dvbsub）不声明")
    let embed = Set(
      subtitleProfiles.filter { $0["Method"] as? String == "Embed" }.compactMap { $0["Format"] as? String })
    XCTAssertEqual(
      embed, ["srt", "subrip", "ass", "ssa", "pgssub", "mov_text"],
      "内嵌 SRT 的 Codec 是 subrip，声明了才会按内嵌交付")
  }

  /// 外挂字幕的交付地址：Emby 实测是带真实 api_key 的相对路径，接反代前缀后去掉旧 api_key、只补本机密钥；
  /// 绝对地址原样使用，不碰路径、query 和本机密钥。
  func testSubtitleURLUsesServerPathWithOurKeyAndLeavesAbsoluteURLsAlone() throws {
    let resolved = try XCTUnwrap(
      client().subtitleURL(
        deliveryURL: "/Videos/400105/mediasource_400105/Subtitles/5/0/Stream.srt?api_key=server-key"))
    XCTAssertEqual(resolved.host, "wan.playback-tests.local")
    XCTAssertEqual(
      resolved.path(percentEncoded: true),
      "/emby/Videos/400105/mediasource_400105/Subtitles/5/0/Stream.srt", "路径接在反代前缀后面")
    let query = URLComponents(url: resolved, resolvingAgainstBaseURL: false)?.queryItems ?? []
    XCTAssertEqual(query.map(\.name), ["api_key"], "服务器给的 api_key 换成配置里的密钥")
    XCTAssertEqual(query.first?.value, "k+&=y", "密钥按 query 规则编码后往返保真")

    let duplicated = try XCTUnwrap(
      client().subtitleURL(deliveryURL: "/Videos/a.srt?api_key=old&apikey=old&start=0"))
    let duplicatedItems = URLComponents(url: duplicated, resolvingAgainstBaseURL: false)?.queryItems ?? []
    XCTAssertEqual(duplicatedItems.map(\.name), ["start", "api_key"], "重复和旧鉴权参数都去掉，只留一个")
    XCTAssertEqual(duplicatedItems.last?.value, "k+&=y")

    // 绝对地址原样使用：不改路径、不改 query、不加本机密钥。
    let absolutePlaceholder = try XCTUnwrap(
      client().subtitleURL(
        deliveryURL: "https://wan.playback-tests.local/emby/Videos/a.srt?api_key={emby-token}"))
    XCTAssertTrue(absolutePlaceholder.absoluteString.contains("emby-token"), "占位符原样保留")
    XCTAssertFalse(absolutePlaceholder.absoluteString.contains("k%2B"), "不把本机密钥带到绝对地址")
    for absolute in [
      "https://wan.playback-tests.local/Videos/a.srt?api_key=real-signature",
      "https://subs.example.com/a.srt?metadata=%7B%22id%22%3A1%7D",
    ] {
      XCTAssertEqual(client().subtitleURL(deliveryURL: absolute)?.absoluteString, absolute, "绝对地址原样使用")
    }

    XCTAssertNil(client().subtitleURL(deliveryURL: ""))
    XCTAssertNil(client().subtitleURL(deliveryURL: "  "))
    XCTAssertNil(client().subtitleURL(deliveryURL: "//other.example/a.srt"), "协议相对地址会换主机，不能带密钥")
    XCTAssertNil(client().subtitleURL(deliveryURL: "/http://other.example/a.srt"), "相对路径逃逸到别的主机时不能带密钥")
    XCTAssertNil(client().subtitleURL(deliveryURL: "file:///tmp/a.srt"), "非 http(s) 协议拒绝")
    XCTAssertNil(client().subtitleURL(deliveryURL: "data:text/plain,abc"), "非 http(s) 协议拒绝")
    XCTAssertNil(client().subtitleURL(deliveryURL: "https:///a.srt"), "绝对地址缺主机拒绝")
    XCTAssertEqual(
      client().subtitleURL(deliveryURL: "/Videos/a%20b.srt")?.path(percentEncoded: true),
      "/emby/Videos/a%20b.srt", "已编码的合法路径原样保留")
    let withoutFragment = try XCTUnwrap(client().subtitleURL(deliveryURL: "/Videos/a.srt?start=0#frag"))
    XCTAssertNil(withoutFragment.fragment, "相对地址的片段不留在请求里")
  }
}

// MARK: - 播放协调器（经 MoviePilot 与 Emby 替身走完整解析）

@MainActor
final class PlaybackCoordinatorTests: XCTestCase {
  private static let mpBase = "https://mp.playback-tests.local"
  private static let twoHours: Int64 = 7200 * 10_000_000
  /// 协调器弱引用 `APIService`（生产中由 `APIService` 经 `SessionScope` 持有协调器），测试期间由这里持有。
  private var services: [APIService] = []

  override func setUp() {
    super.setUp()
    XCTAssertTrue(APIService.installURLProtocolForTesting(PlaybackURLProtocol.self))
    PlaybackURLProtocol.stub.reset()
  }

  override func tearDown() {
    services = []
    APIService.removeURLProtocolForTesting(PlaybackURLProtocol.self)
    PlaybackURLProtocol.stub.reset()
    super.tearDown()
  }

  private func makeService(superUser: Bool = true) -> APIService {
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = Self.mpBase
    service.tokenForTesting = "mp-token"
    service.currentUserForTesting = Token(
      access_token: "mp-token", token_type: "bearer", super_user: FlexibleBool(superUser),
      permissions: nil, user_id: 1, user_name: "admin", avatar: nil)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: backendVersion)
    return service
  }

  /// 不经协调器的独立播放会话用的作用域；服务由 `services` 持有到用例结束，作用域不会因服务释放而失效。
  private func makePlaybackScope() -> PlaybackScope {
    let service = makeService()
    services.append(service)
    return PlaybackScope(apiService: service)
  }

  private var backendVersion: String? = "v3.2.6"
  /// 设置页「播放」里的应用内播放开关；不读真实的本机设置，免得测试之间互相影响。
  private var enabledInSettings = true

  private func makeCoordinator(
    _ service: APIService, prewarmTiming: PlaybackPrewarmTiming = PlaybackPrewarmTiming(),
    now: @escaping () -> Date = Date.init
  ) -> PlaybackCoordinator {
    services.append(service)
    let enabled = enabledInSettings
    return PlaybackCoordinator(
      apiService: service, mediaServerSession: PlaybackURLProtocol.session, isEnabledInSettings: { enabled },
      tmdbDirectory: OfflineTmdbDirectory(), prewarmTiming: prewarmTiming, now: now)
  }

  /// 测试不直接请求 TMDB。
  private struct OfflineTmdbDirectory: TmdbEpisodeDirectory {
    func findEpisodes(source: String, value: String, access: TmdbAccess?, deadline: ContinuousClock.Instant?)
      async throws -> [TmdbFoundEpisode]
    {
      throw access == nil ? TmdbDirectError.notCached : TmdbDirectError.unreachable
    }
    func seasonEpisodes(
      tvID: Int, season: Int, language: String, access: TmdbAccess?, deadline: ContinuousClock.Instant?
    ) async throws -> [TmdbEpisode] {
      throw access == nil ? TmdbDirectError.notCached : TmdbDirectError.unreachable
    }
    func originalLanguage(tvID: Int, access: TmdbAccess?, deadline: ContinuousClock.Instant?) async throws -> String? {
      throw access == nil ? TmdbDirectError.notCached : TmdbDirectError.unreachable
    }
  }

  private static func movie(
    id: String = "m1", type: String = "Movie", positionSeconds: Int64 = 0
  ) -> String {
    #"{"Id":"\#(id)","Name":"测试电影","Type":"\#(type)","RunTimeTicks":\#(twoHours),"UserData":{"PlaybackPositionTicks":\#(positionSeconds * 10_000_000),"IsFavorite":true}}"#
  }

  private static func playbackInfo(container: String = "mp4") -> String {
    #"{"PlaySessionId":"ps1","MediaSources":[{"Id":"src1","Container":"\#(container)","Protocol":"File","MediaStreams":[{"Type":"Video","Codec":"hevc"},{"Type":"Audio","Codec":"eac3"}]}]}"#
  }

  private static func embyServer(name: String, host: String, playHost: String? = nil, key: String = "emby-key") -> String {
    let play = playHost.map { #","play_host":"\#($0)""# } ?? ""
    return #"{"name":"\#(name)","type":"emby","enabled":true,"config":{"host":"\#(host)"\#(play),"apikey":"\#(key)","username":"admin"}}"#
  }

  private func streamURL(_ coordinator: PlaybackCoordinator) -> URL? {
    coordinator.session?.streamURL
  }

  private func run(_ coordinator: PlaybackCoordinator, _ target: PlaybackTarget, prewarm: Bool = false) async {
    coordinator.play(target, prewarm: prewarm)
    await coordinator.resolveTaskForTesting?.value
  }

  func testNonAdministratorCannotPlayAndSendsNoRequests() async {
    let coordinator = makeCoordinator(makeService(superUser: false))
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    XCTAssertEqual(coordinator.failure?.message, PlaybackError.notAllowed.errorDescription)
    XCTAssertFalse(coordinator.isResolving)
    XCTAssertNil(coordinator.session)
    XCTAssertTrue(PlaybackURLProtocol.stub.requests().isEmpty)
  }

  func testFallsBackToPlayHostAndPresentsDirectStream() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local:8096", playHost: "https://wan.playback-tests.local/emby/"))]"
      $0.unreachableHosts = ["lan.playback-tests.local"]
      $0.users = #"[{"Id":"u-guest","Name":"guest"},{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["wan.playback-tests.local|m1": Self.movie()]
      $0.playbackInfo = Self.playbackInfo()
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))

    XCTAssertNil(coordinator.failure)
    XCTAssertFalse(coordinator.isResolving)
    XCTAssertEqual(coordinator.session?.startSeconds, 0, "没有续播点时从头播")
    let url = try XCTUnwrap(streamURL(coordinator))
    XCTAssertEqual(url.host, "wan.playback-tests.local")
    XCTAssertEqual(url.path, "/emby/Videos/m1/stream.mp4")
    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    XCTAssertTrue(query.contains(URLQueryItem(name: "api_key", value: "emby-key")))
    XCTAssertTrue(query.contains(URLQueryItem(name: "MediaSourceId", value: "src1")))
    XCTAssertTrue(query.contains(URLQueryItem(name: "PlaySessionId", value: "ps1")))

    let itemRequest = PlaybackURLProtocol.stub.requests().first { $0.url.path.contains("/Items/m1") && $0.method == "GET" }
    XCTAssertEqual(itemRequest?.url.path, "/emby/Users/u-admin/Items/m1", "按 MoviePilot 配置的用户名选 Emby 用户")

    // 未起播就关闭不上报任何播放状态。
    coordinator.endCurrentSession()
    XCTAssertNil(coordinator.session)
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.contains("/Sessions/") })
  }

  private func mediaServerFetchCount() -> Int {
    PlaybackURLProtocol.stub.requests().filter { $0.url.path == "/api/v1/system/setting/MediaServers" }.count
  }

  func testStaleCachedServerConfigIsRefreshedOnceAfterFailure() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "old.playback-tests.local"))]"
      $0.unreachableHosts = ["old.playback-tests.local"]
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.movie()]
      $0.playbackInfo = Self.playbackInfo()
    }
    let service = makeService()
    let coordinator = makeCoordinator(service)
    _ = try await service.fetchCachedMediaServers()
    // MoviePilot 里改了 Emby 地址，缓存仍是旧的。
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
    }

    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))

    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(streamURL(coordinator)?.host, "lan.playback-tests.local")
    XCTAssertEqual(mediaServerFetchCount(), 2, "缓存命中一次，失败后重新读取一次")
    coordinator.endCurrentSession()

    // 新配置已写回缓存，下次播放不再读取。
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    XCTAssertNotNil(coordinator.session)
    XCTAssertEqual(mediaServerFetchCount(), 2)
    coordinator.endCurrentSession()
  }

  func testMediaServerConfigReadDropsSparseEntryInsteadOfFailingTheList() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = """
      [
        \(Self.embyServer(name: "emby", host: "lan.playback-tests.local")),
        {"type":"emby","enabled":true},
        {"name":null,"type":"emby","enabled":true}
      ]
      """
    }
    let servers = try await makeService().fetchCachedMediaServers(forceRefresh: true)
    XCTAssertEqual(servers.map(\.name), ["emby"])
  }

  func testMediaServerConfigReadTreatsNullValueAsEmpty() async throws {
    PlaybackURLProtocol.stub.configure { $0.mediaServers = "null" }
    let servers = try await makeService().fetchCachedMediaServers(forceRefresh: true)
    XCTAssertTrue(servers.isEmpty)
  }

  func testUnchangedServerConfigDoesNotRetryFailedPlayback() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.unreachableHosts = ["lan.playback-tests.local"]
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))

    XCTAssertEqual(
      coordinator.failure?.message,
      PlaybackError.unreachable(server: "emby", transportSecurity: false).errorDescription)
    XCTAssertEqual(mediaServerFetchCount(), 2)
    let probes = PlaybackURLProtocol.stub.requests().filter { $0.url.host == "lan.playback-tests.local" }
    XCTAssertEqual(probes.count, 1, "配置没变时不再重新探测")
  }

  func testSavedPositionResumesWithoutAsking() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local:8096"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.movie(positionSeconds: 1800)]
      $0.playbackInfo = Self.playbackInfo()
    }
    let coordinator = makeCoordinator(makeService())
    var returnedToIdle = false
    let phaseObserver = coordinator.$phase.dropFirst().sink {
      if case .idle = $0 { returnedToIdle = true }
    }
    defer { phaseObserver.cancel() }
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))

    let session = try XCTUnwrap(coordinator.session, "有续播点也直接起播，不询问")
    XCTAssertFalse(returnedToIdle, "准备成功后直接交给播放器，中途不能撤下详情页遮罩")
    XCTAssertEqual(session.startSeconds, 1800, "从上次的位置接着播")

    coordinator.play(.serverItem(serverName: "emby", itemID: "m1"))
    XCTAssertNil(coordinator.resolveTaskForTesting, "播放期间不重复开始解析")
    coordinator.endCurrentSession()
  }

  private func configureMovieWithCredits(resumeAt seconds: Int64, sourceHasRuntime: Bool = true) {
    let credits = (sourceHasRuntime ? #","RunTimeTicks":72000000000"# : "")
      + #","Chapters":[{"StartPositionTicks":57600000000,"MarkerType":"CreditsStart"}]"#
    let movie = #"{"Id":"m1","Name":"测试电影","Type":"Movie","RunTimeTicks":\#(Self.twoHours),"UserData":{"PlaybackPositionTicks":\#(seconds * 10_000_000),"Played":false}}"#
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|m1": movie]
      $0.playbackInfo =
        #"{"PlaySessionId":"ps1","MediaSources":[{"Id":"src1","Container":"mkv","Protocol":"File","MediaStreams":[]\#(credits)}]}"#
    }
  }

  func testExistingResumePointInCreditsMatchesDetailProgressAndSurvivesExit() async throws {
    configureMovieWithCredits(resumeAt: 5800)
    let target = PlaybackTarget.serverItem(serverName: "emby", itemID: "m1")
    let coordinator = makeCoordinator(makeService())
    let progress = await coordinator.movieWatchState(for: target)?.fraction
    XCTAssertEqual(try XCTUnwrap(progress), 5800.0 / 7200, accuracy: 0.0001)
    await run(coordinator, target)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.startSeconds, 5800)
    session.start()
    coordinator.endSession(session)
    await coordinator.reporterForTesting.waitForQueued()
    let saved = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/m1/UserData")
    XCTAssertEqual(saved["PlaybackPositionTicks"] as? Int64, 58_000_000_000)
    XCTAssertEqual(saved["Played"] as? Bool, false)
  }

  func testPreviewingCreditsKeepsTheLastWatchedPositionWhenBackgroundingAndExiting() async throws {
    configureMovieWithCredits(resumeAt: 1800)
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    let session = try XCTUnwrap(coordinator.session)
    session.onFailure = { _ in }
    session.start()
    let generation = try XCTUnwrap(session.player).generation
    session.handle(.positionConfirmed(3600, isPlaying: true), generation: generation)
    // 跳到片尾里预览了 2 秒（不到 3 秒），切到后台。
    session.handle(.seekStarted, generation: generation)
    session.handle(.positionConfirmed(5800, isPlaying: false), generation: generation)
    session.handle(.positionConfirmed(5801, isPlaying: true), generation: generation)
    session.handle(.positionConfirmed(5803, isPlaying: true), generation: generation)
    coordinator.saveProgressForBackground()
    await coordinator.reporterForTesting.waitForQueued()
    let background = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/m1/UserData")
    XCTAssertEqual(background["PlaybackPositionTicks"] as? Int64, 36_000_000_000)
    XCTAssertEqual(background["Played"] as? Bool, false)

    // 跳到片尾点前一点并播过片尾点（不到 3 秒），也保留跳转前的进度。
    session.handle(.seekStarted, generation: generation)
    session.handle(.positionConfirmed(5758, isPlaying: true), generation: generation)
    session.handle(.positionConfirmed(5760.5, isPlaying: true), generation: generation)
    coordinator.endSession(session)
    await coordinator.reporterForTesting.waitForQueued()
    let stopped = try lastPlaybackRequestBody(path: "/Sessions/Playing/Stopped")
    XCTAssertEqual(stopped["PositionTicks"] as? Int64, 36_000_000_000)
    let saved = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/m1/UserData")
    XCTAssertEqual(saved["PlaybackPositionTicks"] as? Int64, 36_000_000_000)
    XCTAssertEqual(saved["Played"] as? Bool, false)
  }

  func testDeferredSeekPublishesItsTargetBeforeBeganWithoutSavingIt() async throws {
    configureMovieWithCredits(resumeAt: 1800)
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    let session = try XCTUnwrap(coordinator.session)
    session.onFailure = { _ in }
    session.start()
    let player = try XCTUnwrap(session.player)

    func tick(_ position: Double, isBuffering: Bool = false) {
      player.clockDidChange(position, status: .playing, hasFirstFrame: true, isSeeking: false, isBuffering: isBuffering)
    }

    var scrubberPosition: Double?
    let positions = player.observePosition { scrubberPosition = $0 }
    defer { positions.cancel() }
    tick(3600)
    let succeeded = await player.seek(to: 5800) { target in
      tick(target)
      XCTAssertEqual(scrubberPosition, target, "进度条照常立即显示目标")
      player.seekDidChange(.init(id: 1, origin: .deferred, outcome: .began, target: target))
      player.seekDidChange(.init(id: 1, origin: .deferred, outcome: .superseded, target: target))
      player.seekDidChange(.init(id: 2, origin: .programmatic, outcome: .began, target: target))
      player.seekDidChange(.init(id: 2, origin: .programmatic, outcome: .stalled, target: target))
    }
    XCTAssertFalse(succeeded, "deferred 交接后，仍以实际跳转结果为准")

    tick(5800, isBuffering: true)
    coordinator.saveProgressForBackground()
    await coordinator.reporterForTesting.waitForQueued()
    let background = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/m1/UserData")
    XCTAssertEqual(background["PlaybackPositionTicks"] as? Int64, 36_000_000_000)
    XCTAssertEqual(background["Played"] as? Bool, false)

    // 引擎放弃原目标后可从别处继续播放，此路径不会再发该跳转的 landed。
    tick(3602)
    tick(3613)
    coordinator.endSession(session)
    await coordinator.reporterForTesting.waitForQueued()
    let stopped = try lastPlaybackRequestBody(path: "/Sessions/Playing/Stopped")
    XCTAssertEqual(stopped["PositionTicks"] as? Int64, 36_130_000_000)
    let saved = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/m1/UserData")
    XCTAssertEqual(saved["PlaybackPositionTicks"] as? Int64, 36_130_000_000)
    XCTAssertEqual(saved["Played"] as? Bool, false)
  }

  func testDeferredSeekWaitsForActualLandingAndRejectsSupersededProgrammaticSeek() async {
    let player = AetherPlayer()
    let landed = await player.seek(to: 200) { target in
      player.seekDidChange(.init(id: 1, origin: .deferred, outcome: .began, target: target))
      player.seekDidChange(.init(id: 1, origin: .deferred, outcome: .superseded, target: target))
      player.seekDidChange(.init(id: 2, origin: .programmatic, outcome: .began, target: target))
      player.seekDidChange(.init(id: 2, origin: .programmatic, outcome: .landed(renderedTime: target), target: target))
    }
    XCTAssertTrue(landed)

    let superseded = await player.seek(to: 300) { target in
      player.seekDidChange(.init(id: 3, origin: .programmatic, outcome: .began, target: target))
      player.seekDidChange(.init(id: 3, origin: .programmatic, outcome: .superseded, target: target))
    }
    XCTAssertFalse(superseded)
  }

  func testAudioWarningFollowsPipelineDropAndRecovery() {
    let player = AetherPlayer()
    player.audioDeliveryDidChange(.noAudioInSource)
    XCTAssertFalse(player.hasDroppedAudio)
    player.audioDeliveryDidChange(.droppedNoPipeline)
    XCTAssertTrue(player.hasDroppedAudio)
    player.audioDeliveryDidChange(.bridged)
    XCTAssertFalse(player.hasDroppedAudio)
    player.audioDeliveryDidChange(.droppedNoPipeline)
    player.stop()
    XCTAssertFalse(player.hasDroppedAudio)
  }

  func testContinuingThroughCreditsAfterWatchingTheMovieMarksItPlayed() async throws {
    configureMovieWithCredits(resumeAt: 1800)
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    let session = try XCTUnwrap(coordinator.session)
    session.start()
    let generation = try XCTUnwrap(session.player).generation
    session.handle(.positionConfirmed(3600, isPlaying: true), generation: generation)
    session.handle(.seekStarted, generation: generation)
    session.handle(.positionConfirmed(5740, isPlaying: true), generation: generation)
    session.handle(.positionConfirmed(5751, isPlaying: true), generation: generation)
    session.handle(.positionConfirmed(5761, isPlaying: true), generation: generation)
    coordinator.endSession(session)
    await coordinator.reporterForTesting.waitForQueued()
    let saved = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/m1/UserData")
    XCTAssertEqual(saved["PlaybackPositionTicks"] as? Int64, 0)
    XCTAssertEqual(saved["Played"] as? Bool, true)
  }

  /// 看到一半后跳过尾声、跳进片尾（或 90% 之后），接着连续看满 3 秒：是在看，不是预览，算看完。
  func testWatchingOnAfterSkippingIntoTheEndMarksItPlayed() async throws {
    for (name, landing) in [("跳进片尾（80% 起）", 5800.0), ("跳到 90% 之后", 6600.0)] {
      PlaybackURLProtocol.stub.reset()
      configureMovieWithCredits(resumeAt: 1800)
      let coordinator = makeCoordinator(makeService())
      await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
      let session = try XCTUnwrap(coordinator.session)
      session.onFailure = { _ in }
      session.start()
      let generation = try XCTUnwrap(session.player).generation
      session.handle(.positionConfirmed(3600, isPlaying: true), generation: generation)
      session.handle(.seekStarted, generation: generation)
      session.handle(.positionConfirmed(landing, isPlaying: true), generation: generation)
      session.handle(.positionConfirmed(landing + 2, isPlaying: true), generation: generation)
      session.handle(.positionConfirmed(landing + 3, isPlaying: true), generation: generation)
      coordinator.endSession(session)
      await coordinator.reporterForTesting.waitForQueued()
      let stopped = try lastPlaybackRequestBody(path: "/Sessions/Playing/Stopped")
      XCTAssertEqual(stopped["PositionTicks"] as? Int64, Int64((landing + 3) * 10_000_000), name)
      let saved = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/m1/UserData")
      XCTAssertEqual(saved["Played"] as? Bool, true, name)
      XCTAssertEqual(saved["PlaybackPositionTicks"] as? Int64, 0, name)
    }
  }

  private func lastPlaybackRequestBody(path: String) throws -> [String: Any] {
    let request = try XCTUnwrap(PlaybackURLProtocol.stub.requests().last { $0.method == "POST" && $0.url.path == path })
    return try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
  }

  /// 续播时首帧还没出来就退出：引擎这时的时钟是 0，停止上报和写回仍是原来的续播点。
  /// 走真实的播放界面和播放器；测试地址打不开，引擎始终到不了首帧，正好是这种情况。
  func testLeavingBeforeTheFirstFrameKeepsTheResumePoint() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.movie(positionSeconds: 1800)]
      $0.playbackInfo = Self.playbackInfo(container: "mkv")
    }
    let coordinator = makeCoordinator(makeService())
    let reporter = coordinator.reporterForTesting
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.startSeconds, 1800)
    session.onFailure = { _ in }
    let screen = MediaSession(
      session: session, onExit: { _ in }, onSwitchItem: { _, completion in completion(.discarded) })
    let before = PlaybackURLProtocol.stub.requests().count
    screen.start()
    XCTAssertEqual(session.player?.position, 0, "引擎载入时把时钟清零")

    coordinator.endSession(session)
    await reporter.waitForQueued()
    let requests = PlaybackURLProtocol.stub.requests().dropFirst(before)
    func body(_ path: String) throws -> [String: Any] {
      let request = try XCTUnwrap(requests.last { "\($0.method) \($0.url.path)" == path }, path)
      return try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
    }
    XCTAssertEqual(try body("POST /Sessions/Playing/Stopped")["PositionTicks"] as? Int64, 18_000_000_000)
    XCTAssertEqual(
      try body("POST /Users/u-admin/Items/m1/UserData")["PlaybackPositionTicks"] as? Int64, 18_000_000_000,
      "续播点不被写成 0")
  }

  /// 倍速菜单只有六档：每一档都原样生效；越界值仍被引擎支持范围夹住。
  func testPlaybackRateMenuStepsReachThePlayerAndClampToEngineRange() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.movie()]
      $0.playbackInfo = Self.playbackInfo(container: "mkv")
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    let session = try XCTUnwrap(coordinator.session)
    session.onFailure = { _ in }
    let screen = MediaSession(
      session: session, onExit: { _ in }, onSwitchItem: { _, completion in completion(.discarded) })
    defer { coordinator.endSession(session) }

    let engineRange: ClosedRange<Double> = 0.5 ... 2
    XCTAssertEqual(
      VideoPlayerDefaults.playbackRates,
      [0.5, 0.75, 1.0, 1.25, 1.5, 2.0],
      "菜单固定六档；少一档或多一档都是产品行为变化")
    XCTAssertTrue(
      VideoPlayerDefaults.playbackRates.allSatisfy(engineRange.contains),
      "菜单里的倍速都要在引擎范围内")

    for rate in VideoPlayerDefaults.playbackRates {
      screen.rate = rate
      XCTAssertEqual(screen.effectiveRate, rate, "\(rate) 应原样生效")
      XCTAssertEqual(screen.enginePlayer.rateForTesting, rate, "\(rate) 应送到播放器")
    }

    screen.rate = engineRange.upperBound + 1
    XCTAssertEqual(screen.effectiveRate, engineRange.upperBound, "超过引擎上限时夹到上限")
    XCTAssertEqual(screen.enginePlayer.rateForTesting, engineRange.upperBound, "播放器收到的是夹后的值")
    screen.rate = engineRange.lowerBound - 0.4
    XCTAssertEqual(screen.effectiveRate, engineRange.lowerBound, "低于引擎下限时夹到下限")
    XCTAssertEqual(screen.enginePlayer.rateForTesting, engineRange.lowerBound, "播放器收到的是夹后的值")
  }

  func testMKVPlaysDirectlyWithoutTranscoding() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.movie()]
      $0.playbackInfo = Self.playbackInfo(container: "mkv")
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    XCTAssertNil(coordinator.failure)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertNil(session.player, "播放器等播放界面出现再创建")
    let streamURL = try XCTUnwrap(session.streamURL)
    XCTAssertEqual(streamURL.path, "/Videos/m1/stream.mkv")
    let query = URLComponents(url: streamURL, resolvingAgainstBaseURL: false)?.queryItems ?? []
    XCTAssertTrue(query.contains(URLQueryItem(name: "Static", value: "true")))
    coordinator.endCurrentSession()
  }

  func testSTRMSamplesUseEmbyStaticStreamAndClassify500() async throws {
    // 对应 403422 / 403423 / 403425。路径、会话和凭据都用替身；额外提供直连地址和请求头，确保不会转交。
    let variants = [
      ("Http", "mkv", "http://127.0.0.1/source.mkv", "stream.mkv", "Emby 暂时读不到这个 STRM 指向的地址，请稍后再试"),
      ("File", "mkv", "/library/source.mkv", "stream.mkv", PlaybackFailureMessage.sourceRefused),
      ("Http", "strm", "http://missing.invalid/404", "stream", "Emby 读不到这个 STRM 指向的地址，请检查链接是否有效"),
    ]
    for (proto, container, path, last, expected) in variants {
      let info = """
        {"PlaySessionId":"ps","MediaSources":[{"Id":"source","Container":"\(container)","Protocol":"\(proto)",
          "SupportsDirectPlay":true,"Path":"\(path)","RequiredHttpHeaders":{"X-Origin":"private"},
          "DirectStreamUrl":"/videos/e1/original.mkv","MediaStreams":\(container == "strm" ? "[]" : #"[{"Type":"Video","Width":1920}]"#)}]}
        """
      let coordinator = makeCoordinator(makeService())
      let session = try await startEpisodeSession(coordinator, playbackInfo: info)
      let url = try XCTUnwrap(session.streamURL)
      XCTAssertEqual(url.host, "lan.playback-tests.local")
      XCTAssertEqual(url.path, "/Videos/e1/\(last)")
      let query = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
      XCTAssertTrue(query.contains(.init(name: "Static", value: "true")))
      XCTAssertTrue(query.contains(.init(name: "MediaSourceId", value: "source")))
      XCTAssertTrue(session.playback.stream.primary.payload.headers.isEmpty)
      session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "private")))
      XCTAssertEqual(coordinator.failure?.message, expected)
      XCTAssertNil(coordinator.session)
    }
  }

  func testUnprobedISODoesNotUseTrailerRuntimeForResumeOrWriteBack() async throws {
    let sources = #"""
      [{"Id":"trailer","Name":"预告片","Container":"mkv","RunTimeTicks":600000000},
       {"Id":"main","Name":"正片","Container":"mkv","RunTimeTicks":72000000000},
       {"Id":"disc","Container":"iso"}]
      """#
    for itemIncludesVersions in [true, false] {
      configureMovie(playbackInfo: #"{"MediaSources":\#(sources)}"#)
      let versions = itemIncludesVersions ? #","MediaSources":\#(sources)"# : ""
      PlaybackURLProtocol.stub.configure {
        $0.items["lan.playback-tests.local|m1"] = #"""
          {"Id":"m1","Type":"Movie","RunTimeTicks":600000000\#(versions),
           "UserData":{"Played":false,"PlayCount":1,"PlaybackPositionTicks":27000000000}}
          """#
      }
      let coordinator = makeCoordinator(makeService())
      await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
      let session = try XCTUnwrap(coordinator.session)
      XCTAssertEqual(session.mediaSource.id, "disc")
      XCTAssertEqual(PlaybackVersionPolicy.playable(session.mediaSources).map(\.role), [.extra, .regular, .regular])
      if itemIncludesVersions { XCTAssertNil(session.item.runtimeSeconds) }
      XCTAssertNil(session.playback.durationSeconds(playerSeconds: nil))
      XCTAssertEqual(session.playback.durationSeconds(playerSeconds: 7000), 7000)
      XCTAssertEqual(session.startSeconds, 2700)
      session.itemDidLoadForTesting()
      coordinator.endCurrentSession()
      await coordinator.reporterForTesting.waitForQueued()
      let body = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/m1/UserData")
      XCTAssertEqual(body["PlaybackPositionTicks"] as? Int, 27_000_000_000)
      XCTAssertEqual(body["Played"] as? Bool, false)
    }
  }

  /// 条目时长来自同条目里另一个已知版本时，未探测片长的原盘不能拿它当自己的片长：
  /// 只有预告片和原盘两个版本时也要保住正片续播点。
  func testUnprobedISODoesNotBorrowTrailerRuntimeWithoutAKnownMainVersion() async throws {
    let sources = #"""
      [{"Id":"trailer","Name":"预告片","Container":"mkv","RunTimeTicks":600000000},
       {"Id":"disc","Container":"iso"}]
      """#
    configureMovie(playbackInfo: #"{"MediaSources":\#(sources)}"#)
    PlaybackURLProtocol.stub.configure {
      $0.items["lan.playback-tests.local|m1"] = #"""
        {"Id":"m1","Type":"Movie","RunTimeTicks":600000000,
         "UserData":{"Played":false,"PlayCount":1,"PlaybackPositionTicks":27000000000}}
        """#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.mediaSource.id, "disc", "未探测片长的原盘仍优先于预告片")
    XCTAssertEqual(session.startSeconds, 2700, "条目时长是预告片的，不能把正片续播点判成看完")
    XCTAssertNil(session.playback.durationSeconds(playerSeconds: nil))
    XCTAssertEqual(session.playback.durationSeconds(playerSeconds: 7000), 7000, "起播后以播放器读到的时长为准")
    XCTAssertFalse(session.watchProgress(at: 2700).completed)
    session.itemDidLoadForTesting()
    coordinator.saveProgressForBackground()
    await coordinator.reporterForTesting.waitForQueued()
    let body = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/m1/UserData")
    XCTAssertEqual(body["PlaybackPositionTicks"] as? Int, 27_000_000_000, "后台写回保留原续播点")
    XCTAssertEqual(body["Played"] as? Bool, false)
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 条目时长来自同条目的已知正片版本时，未探测片长的 ISO 同样按未知处理：
  /// 不能借来的时长把续播点判成看完，也不能因此清掉正片的续播位置。
  func testUnprobedISOIgnoresKnownMainVersionRuntime() async throws {
    configureMovie(playbackInfo: #"""
      {"MediaSources":[
        {"Id":"main","Name":"正片","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"disc","Container":"iso"}]}
      """#)
    PlaybackURLProtocol.stub.configure {
      $0.items["lan.playback-tests.local|m1"] = #"""
        {"Id":"m1","Type":"Movie","RunTimeTicks":72000000000,
         "UserData":{"Played":false,"PlayCount":1,"PlaybackPositionTicks":69000000000}}
        """#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.mediaSource.id, "disc")
    XCTAssertEqual(session.startSeconds, 6900, "95% 的续播点不能按借来的正片时长判成看完")
    XCTAssertNil(session.playback.durationSeconds(playerSeconds: nil))
    XCTAssertFalse(session.watchProgress(at: 6900).completed)
    session.itemDidLoadForTesting()
    coordinator.saveProgressForBackground()
    await coordinator.reporterForTesting.waitForQueued()
    let body = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/m1/UserData")
    XCTAssertEqual(body["PlaybackPositionTicks"] as? Int, 69_000_000_000, "后台写回保留原续播点")
    XCTAssertEqual(body["Played"] as? Bool, false)
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// BDMV / DVD 文件夹同样算光盘源：未探测片长时不借用条目时长。
  func testUnprobedDiscFolderDoesNotBorrowItemRuntime() async throws {
    configureMovie(playbackInfo: #"""
      {"MediaSources":[
        {"Id":"bd","Name":"DISC1/Bluray","Container":"bluray"},
        {"Id":"film","Container":"mkv","RunTimeTicks":72000000000}]}
      """#)
    PlaybackURLProtocol.stub.configure {
      $0.items["lan.playback-tests.local|m1"] = #"""
        {"Id":"m1","Type":"Movie","RunTimeTicks":72000000000,
         "UserData":{"Played":false,"PlayCount":1,"PlaybackPositionTicks":69000000000}}
        """#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.mediaSource.id, "bd", "普通候选按服务器顺序选中未探测的蓝光文件夹")
    XCTAssertEqual(session.startSeconds, 6900, "未探测的文件夹不能借用普通版本的片长")
    XCTAssertNil(session.playback.durationSeconds(playerSeconds: nil))
    XCTAssertFalse(session.watchProgress(at: 6900).completed)
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 起播和详情页用同一条规则：条目时长只对上预告片、选中的普通版本又没有片长时，起播不借预告片的时长；
  /// 只有一个没片长的 STRM 时，条目时长来自 TMDB，照常用作片长。
  func testUnprobedOrdinaryVersionDoesNotBorrowTrailerRuntimeButSingleSTRMKeepsItemRuntime() async throws {
    let unprobed = #"{"Id":"main","Container":"mkv"}"#
    let strm = #"{"Id":"strm","Container":"mkv","Protocol":"Http"}"#
    let trailer = #"{"Id":"trailer","Name":"预告片","Container":"mkv","RunTimeTicks":600000000}"#
    for (sources, selected, itemTicks, expected) in [
      ("[\(unprobed),\(trailer)]", "main", "600000000", nil), ("[\(strm)]", "strm", "72000000000", 7200.0),
    ] as [(String, String, String, Double?)] {
      configureMovie(playbackInfo: #"{"MediaSources":\#(sources)}"#)
      PlaybackURLProtocol.stub.configure {
        $0.items["lan.playback-tests.local|m1"] = #"""
          {"Id":"m1","Type":"Movie","RunTimeTicks":\#(itemTicks),
           "UserData":{"Played":false,"PlayCount":1,"PlaybackPositionTicks":27000000000}}
          """#
      }
      let coordinator = makeCoordinator(makeService())
      await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
      let session = try XCTUnwrap(coordinator.session)
      XCTAssertEqual(session.mediaSource.id, selected)
      XCTAssertEqual(session.playback.durationSeconds(playerSeconds: nil), expected, sources)
      XCTAssertEqual(session.startSeconds, 2700, sources)
      XCTAssertFalse(session.watchProgress(at: 2700).completed, sources)
      coordinator.endCurrentSession()
      await coordinator.reporterForTesting.waitForQueued()
    }
  }

  /// 引擎报出比继承续播点更短的片长时按从头播处理：退出不能把没看过的位置配短版时长写回成已看完。
  func testResumeBeyondShorterDiscRestartsAndDoesNotMarkPlayed() async throws {
    configureMovie(playbackInfo: #"""
      {"MediaSources":[
        {"Id":"main","Name":"正片","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"disc","Container":"iso"}]}
      """#)
    PlaybackURLProtocol.stub.configure {
      $0.items["lan.playback-tests.local|m1"] = #"""
        {"Id":"m1","Type":"Movie","RunTimeTicks":72000000000,
         "UserData":{"Played":false,"PlayCount":1,"PlaybackPositionTicks":69000000000}}
        """#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.mediaSource.id, "disc")
    XCTAssertEqual(session.startSeconds, 6900)
    session.start()
    let player = try XCTUnwrap(session.player)
    XCTAssertEqual(player.loadedStartTime, 6900, "先按继承的续播点载入")

    player.settleLoadForTesting(duration: 3600)
    session.handleCurrent(.updated)
    XCTAssertEqual(session.startSeconds, 0, "超过实际片长的起播点按从头播")
    XCTAssertNil(player.loadedStartTime, "重载不带起播点")
    XCTAssertFalse(session.watchProgress(at: 0).completed)

    // 新载入还没确认位置：退后台仍写回继承来的续播点，不能用 0 覆盖。
    coordinator.saveProgressForBackground()
    await coordinator.reporterForTesting.waitForQueued()
    var body = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/m1/UserData")
    XCTAssertEqual(body["PlaybackPositionTicks"] as? Int, 69_000_000_000, "重载确认前保留原续播点")
    XCTAssertEqual(body["Played"] as? Bool, false, "不能把没看过的片标成已看完")

    // 新位置确认之后才按新版本自身进度写回。
    session.handleCurrent(.positionConfirmed(5, isPlaying: true))
    coordinator.saveProgressForBackground()
    await coordinator.reporterForTesting.waitForQueued()
    body = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/m1/UserData")
    XCTAssertEqual(body["PlaybackPositionTicks"] as? Int, 50_000_000)
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 引擎已经读到片长、更新回调还排在主队列时退后台：写回仍用继承的续播点，不能判成看完。
  func testBackgroundingBeforeOvershootUpdateKeepsInheritedProgress() async throws {
    configureMovie(playbackInfo: #"""
      {"MediaSources":[
        {"Id":"main","Name":"正片","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"disc","Container":"iso"}]}
      """#)
    PlaybackURLProtocol.stub.configure {
      $0.items["lan.playback-tests.local|m1"] = #"""
        {"Id":"m1","Type":"Movie","RunTimeTicks":72000000000,
         "UserData":{"Played":false,"PlayCount":1,"PlaybackPositionTicks":69000000000}}
        """#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.startSeconds, 6900)
    session.start()
    let player = try XCTUnwrap(session.player)
    // 引擎已经读到短盘片长，但越界校验的 `.updated` 还没派发到这里。
    player.settleLoadForTesting(duration: 3600)

    coordinator.saveProgressForBackground()
    await coordinator.reporterForTesting.waitForQueued()
    let body = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/m1/UserData")
    XCTAssertEqual(body["PlaybackPositionTicks"] as? Int, 69_000_000_000, "不能用短盘时长把续播点判成看完")
    XCTAssertEqual(body["Played"] as? Bool, false)
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 继承的续播点没超过片长、但已过 90% 时同样从头播：已知片长时 `resumePosition` 就是这么判的。
  func testResumeNearEndOfShorterDiscRestartsAndKeepsProgress() async throws {
    configureMovie(playbackInfo: #"""
      {"MediaSources":[
        {"Id":"main","Name":"正片","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"disc","Container":"iso"}]}
      """#)
    PlaybackURLProtocol.stub.configure {
      $0.items["lan.playback-tests.local|m1"] = #"""
        {"Id":"m1","Type":"Movie","RunTimeTicks":72000000000,
         "UserData":{"Played":false,"PlayCount":1,"PlaybackPositionTicks":34800000000}}
        """#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.mediaSource.id, "disc")
    XCTAssertEqual(session.startSeconds, 3480, "起播前还不知道片长")
    session.start()
    let player = try XCTUnwrap(session.player)

    player.settleLoadForTesting(duration: 3600)
    session.handleCurrent(.updated)
    XCTAssertEqual(session.startSeconds, 0, "58 / 60 已在短盘的 90% 之后，按从头播")
    coordinator.saveProgressForBackground()
    await coordinator.reporterForTesting.waitForQueued()
    let body = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/m1/UserData")
    XCTAssertEqual(body["PlaybackPositionTicks"] as? Int, 34_800_000_000, "重载确认前保留原续播点")
    XCTAssertEqual(body["Played"] as? Bool, false)
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 换版后上一版本的片长不能拿来判断：它会把更长版本的续播点错误地归零。新版本在载入返回、会话就绪前
  /// 先报出的片长也不拿来核对，核对在载入返回或就绪之后才做。
  /// 从花絮切回没探测片长的正片：沿用的是正片的第 115 分钟，刚才的花絮只有 15 分钟。
  func testSwitchedVersionIgnoresDurationsBeforeTheNewLoadSettles() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
      {"MediaSources":[
        {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"extra","Name":"花絮","Container":"mkv","RunTimeTicks":9000000000},
        {"Id":"long","Container":"mkv"}]}
      """#)
    PlaybackURLProtocol.stub.configure {
      $0.items["lan.playback-tests.local|e1"] =
        #"{"Id":"e1","Type":"Episode","SeriesId":"s1","UserData":{"Played":false,"PlayCount":1}}"#
    }
    session.onFailure = { _ in }
    let signals = EngineSignalsStandIn()
    session.usePlayerForTesting(AetherPlayer(signalsForTesting: signals.signals))
    let player = session.makePlayer()
    session.itemDidLoadForTesting()
    session.handleCurrent(.positionConfirmed(6900, isPlaying: true))
    XCTAssertEqual(session.startSeconds, 0, "起播前没有续播点")

    coordinator.switchItem(to: "e1", mediaSourceID: "extra", startPosition: 6900, in: session)
    await coordinator.switchTaskForTesting?.value
    XCTAssertTrue(session.isPlayingExtra)
    session.start()
    try await signals.waitUntilEngineTakesOver(player)
    signals.duration = 900
    signals.finishReading(chapters: [])
    XCTAssertEqual(player.settledDuration, 900, "花絮的 15 分钟属于花絮这次载入")
    session.handleCurrent(.positionConfirmed(20, isPlaying: true))

    coordinator.switchItem(to: "e1", mediaSourceID: "long", startPosition: 20, in: session)
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.mediaSource.id, "long")
    XCTAssertEqual(session.startSeconds, 6900, "从花絮切回后沿用正片的第 115 分钟")
    session.start()
    XCTAssertEqual(player.loadedStartTime, 6900)
    XCTAssertEqual(player.duration, 0, "上一次载入的片长不带进新载入")
    XCTAssertFalse(player.isPlaybackReady, "上一次载入的就绪不带进新载入")

    // 引擎接手新载入后、载入返回和会话就绪之前先报出 15 分钟：按它核对第 115 分钟会越界归零，这时还不能核对。
    try await signals.waitUntilEngineTakesOver(player)
    signals.duration = 900
    session.handleCurrent(.updated)
    XCTAssertEqual(session.startSeconds, 6900, "载入返回或就绪之前的片长不拿来核对")
    XCTAssertEqual(player.loadedStartTime, 6900, "没有重新载入")

    // 新载入返回、报出 150 分钟后再核对：第 115 分钟没有达到片长，继续沿用（换版按「超过片长」判，不按 90%）。
    player.settleLoadForTesting(duration: 9000)
    session.handleCurrent(.updated)
    XCTAssertEqual(session.startSeconds, 6900, "新片长下第 115 分钟没有越界")
    XCTAssertEqual(player.loadedStartTime, 6900, "没有重新载入")
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 已知片长的版本之间换版沿用当前位置：90% 的越界核对只针对片长未知的片源。
  /// 从 120 分钟版第 95 分钟换到片长已知的 100 分钟版，没有超过目标片长，不能拉回开头。
  func testSwitchingToAKnownRuntimeShorterVersionKeepsThePosition() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
      {"MediaSources":[
        {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"short","Container":"mkv","RunTimeTicks":60000000000}]}
      """#)
    PlaybackURLProtocol.stub.configure {
      $0.items["lan.playback-tests.local|e1"] =
        #"{"Id":"e1","Type":"Episode","SeriesId":"s1","UserData":{"Played":false,"PlayCount":1}}"#
    }
    let player = session.makePlayer()
    session.itemDidLoadForTesting()
    session.handleCurrent(.positionConfirmed(5700, isPlaying: true))

    coordinator.switchItem(to: "e1", mediaSourceID: "short", startPosition: 5700, in: session)
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.mediaSource.id, "short")
    XCTAssertEqual(session.startSeconds, 5700, "第 95 分钟没有超过目标版本的 100 分钟")
    session.start()
    XCTAssertEqual(player.loadedStartTime, 5700, "按换版位置起播")

    // 引擎报出 100 分钟：已过 90%，但片长已知，越界核对不参与，沿用换版位置。
    player.settleLoadForTesting(duration: 6000)
    session.handleCurrent(.updated)
    XCTAssertEqual(session.startSeconds, 5700, "片长已知时不做越界核对")
    XCTAssertEqual(player.loadedStartTime, 5700, "没有重新载入")
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 换版沿用当前位置的规则不看片长是服务器先给的还是引擎读出的：从 120 分钟版第 95 分钟换到没探测片长的版本，
  /// 引擎读出 100 分钟时接着播（和换到已知 100 分钟的版本一样）；读出的片长没到第 95 分钟才从头播。
  func testSwitchingToAnUnprobedVersionKeepsThePositionUnlessItIsPastTheEnd() async throws {
    for (duration, restarts) in [(6000.0, false), (5600.0, true)] {
      let coordinator = makeCoordinator(makeService())
      let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
        {"MediaSources":[
          {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
          {"Id":"unprobed","Container":"mkv"}]}
        """#)
      PlaybackURLProtocol.stub.configure {
        $0.items["lan.playback-tests.local|e1"] =
          #"{"Id":"e1","Type":"Episode","SeriesId":"s1","UserData":{"Played":false,"PlayCount":1}}"#
      }
      XCTAssertEqual(session.mediaSource.id, "main")
      let player = session.makePlayer()
      session.itemDidLoadForTesting()
      session.handleCurrent(.positionConfirmed(5700, isPlaying: true))

      coordinator.switchItem(to: "e1", mediaSourceID: "unprobed", startPosition: 5700, in: session)
      await coordinator.switchTaskForTesting?.value
      XCTAssertEqual(session.mediaSource.id, "unprobed")
      XCTAssertEqual(session.startSeconds, 5700)
      session.start()
      XCTAssertEqual(player.loadedStartTime, 5700)

      player.settleLoadForTesting(duration: duration)
      session.handleCurrent(.updated)
      XCTAssertEqual(session.startSeconds, restarts ? 0 : 5700, "片长 \(duration)")
      XCTAssertEqual(player.loadedStartTime, restarts ? nil : 5700, "片长 \(duration)")
      coordinator.endCurrentSession()
      await coordinator.reporterForTesting.waitForQueued()
    }
  }

  /// 起播点只在本次载入第一次确认位置前核对：确认之后引擎再报出更短的片长，不重载画面，
  /// 写回也不退回起播时的续播点。
  func testDurationChangeAfterConfirmationDoesNotRestartOrRevertProgress() async throws {
    configureMovie(playbackInfo: #"""
      {"MediaSources":[
        {"Id":"main","Name":"正片","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"disc","Container":"iso"}]}
      """#)
    PlaybackURLProtocol.stub.configure {
      $0.items["lan.playback-tests.local|m1"] = #"""
        {"Id":"m1","Type":"Movie","RunTimeTicks":72000000000,
         "UserData":{"Played":false,"PlayCount":1,"PlaybackPositionTicks":30000000000}}
        """#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.mediaSource.id, "disc")
    XCTAssertEqual(session.startSeconds, 3000)
    session.start()
    let player = try XCTUnwrap(session.player)

    player.settleLoadForTesting(duration: 7200)
    session.handleCurrent(.updated)
    XCTAssertEqual(session.startSeconds, 3000, "3000 / 7200 没过 90%")
    session.handleCurrent(.positionConfirmed(3010, isPlaying: true))
    // 往回跳到第 10 分钟接着看。
    session.handleCurrent(.seekStarted)
    session.handleCurrent(.positionConfirmed(600, isPlaying: true))
    session.handleCurrent(.positionConfirmed(612, isPlaying: true))

    // 之后引擎报出 3200 秒：按起播核对 3000 秒已过 90%，但已经在正常播放，不能再重载。
    player.settleLoadForTesting(duration: 3200)
    session.handleCurrent(.updated)
    XCTAssertEqual(session.startSeconds, 3000, "确认后不再核对起播点")
    XCTAssertEqual(player.loadedStartTime, 3000, "没有重新载入")
    coordinator.saveProgressForBackground()
    await coordinator.reporterForTesting.waitForQueued()
    let body = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/m1/UserData")
    XCTAssertEqual(body["PlaybackPositionTicks"] as? Int, 6_120_000_000, "写回实际看到的位置，不退回起播时的续播点")
    XCTAssertEqual(body["Played"] as? Bool, false)
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 片尾标记不算「看完」：从片尾标记之后续播是既有行为，片长到达后不能被拉回开头。
  /// 片源不带片长，起播后才按引擎报出的片长核对起播点。
  func testResumeInsideCreditsIsNotRestartedWhenDurationArrives() async throws {
    configureMovieWithCredits(resumeAt: 5800, sourceHasRuntime: false)
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, PlaybackTarget.serverItem(serverName: "emby", itemID: "m1"))
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertNil(session.mediaSource.runtimeSeconds, "片源不带片长，起播后才核对")
    XCTAssertEqual(session.mediaSource.creditsStartSeconds, 5760)
    XCTAssertEqual(session.startSeconds, 5800)
    session.start()
    let player = try XCTUnwrap(session.player)

    player.settleLoadForTesting(duration: 7200)
    session.handleCurrent(.updated)
    XCTAssertEqual(session.startSeconds, 5800, "5800 / 7200 没过 90%，片尾标记（5760 秒）不参与越界判断")
    XCTAssertEqual(player.loadedStartTime, 5800, "没有重新载入")
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testManualISOAndUnresolvedSTRMRemainAvailableAlongsideOrdinaryFile() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
      {"MediaSources":[{"Id":"broken","Protocol":"Http","Container":"strm","SupportsDirectPlay":false,"Path":"https://missing.invalid/video.iso"},
        {"Id":"iso","Container":"iso","Size":0,"MediaStreams":[]},
        {"Id":"film","Container":"mkv","RunTimeTicks":72000000000}]}
      """#)
    XCTAssertEqual(session.mediaSource.id, "iso", "未探测原盘优先于普通版本，未解析 STRM 仍保持可手动切换")
    XCTAssertEqual(session.streamURL?.lastPathComponent, "stream.iso")
    for (id, path, hasDuration) in [("film", "stream.mkv", true), ("broken", "stream", false)] {
      coordinator.switchItem(to: "e1", mediaSourceID: id, startPosition: 2700, in: session)
      await coordinator.switchTaskForTesting?.value
      XCTAssertEqual(session.mediaSource.id, id)
      XCTAssertEqual(session.streamURL?.lastPathComponent, path)
      XCTAssertEqual(session.startSeconds, 2700)
      if hasDuration {
        XCTAssertEqual(session.watchProgress(at: 2700).durationSeconds, 7200)
      } else {
        XCTAssertNil(session.watchProgress(at: 2700).durationSeconds)
      }
      XCTAssertFalse(session.watchProgress(at: 2700).completed)
    }
    coordinator.endCurrentSession()
  }

  func testSourceWithoutValidIDExplainsWhyWithoutPresenting() async {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.movie()]
      $0.playbackInfo = #"{"PlaySessionId":"ps1","MediaSources":[{"Id":" ","Container":"mp4","Protocol":"Http","MediaStreams":[]}]}"#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    XCTAssertEqual(coordinator.failure?.message, EmbyDirectPlay.Unsupported.noSource.message)
    XCTAssertNil(coordinator.session)
    XCTAssertFalse(coordinator.isResolving)
  }

  func testSeriesPlaysFirstEpisode() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|s1": #"{"Id":"s1","Name":"某剧","Type":"Series"}"#]
      $0.episodes = [
        "lan.playback-tests.local|s1":
          #"{"Items":[{"Id":"sp","Type":"Episode","ParentIndexNumber":0,"IndexNumber":1},{"Id":"e2","Type":"Episode","ParentIndexNumber":1,"IndexNumber":2},{"Id":"e1","Type":"Episode","SeriesName":"某剧","ParentIndexNumber":1,"IndexNumber":1,"RunTimeTicks":\#(Self.twoHours),"UserData":{"PlaybackPositionTicks":0}}]}"#
      ]
      $0.playbackInfo = Self.playbackInfo()
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "s1"))

    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(streamURL(coordinator)?.path, "/Videos/e1/stream.mp4")
    let episodesRequest = try XCTUnwrap(
      PlaybackURLProtocol.stub.requests().first { $0.url.path.hasSuffix("/Episodes") })
    let query = URLComponents(url: episodesRequest.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    XCTAssertTrue(query.contains(URLQueryItem(name: "UserId", value: "u-admin")))
    let playbackInfoRequest = PlaybackURLProtocol.stub.requests().first { $0.url.path.hasSuffix("/PlaybackInfo") }
    XCTAssertEqual(playbackInfoRequest?.url.path, "/Items/e1/PlaybackInfo")
    coordinator.endCurrentSession()
  }

  func testSeriesPlayedFromLibraryContinuesUpNext() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|s1": #"{"Id":"s1","Name":"某剧","Type":"Series"}"#]
      $0.episodes = [
        "lan.playback-tests.local|s1":
          #"{"Items":[{"Id":"e1","Type":"Episode","ParentIndexNumber":1,"IndexNumber":1,"UserData":{"Played":true}},{"Id":"e2","Type":"Episode","ParentIndexNumber":1,"IndexNumber":2,"RunTimeTicks":\#(Self.twoHours),"UserData":{"PlaybackPositionTicks":18000000000}}]}"#
      ]
      $0.playbackInfo = Self.playbackInfo()
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "s1"))
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.item.id, "e2", "接着看到一半的那一集")
    XCTAssertEqual(session.startSeconds, 1800)
    coordinator.endCurrentSession()
  }

  func testSeriesProgressReadsWatchStateFromTheLocatedSeries() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|s1": #"{"Id":"s1","Name":"某剧","Type":"Series"}"#]
      $0.episodes = [
        "lan.playback-tests.local|s1":
          #"{"Items":[{"Id":"e1","Type":"Episode","ParentIndexNumber":1,"IndexNumber":1,"UserData":{"Played":true}},{"Id":"e2","Type":"Episode","ParentIndexNumber":1,"IndexNumber":2,"RunTimeTicks":\#(Self.twoHours),"UserData":{"Played":false,"PlaybackPositionTicks":18000000000}},{"Id":"s2e1","Type":"Episode","ParentIndexNumber":2,"IndexNumber":1}]}"#
      ]
    }
    let coordinator = makeCoordinator(makeService())
    let progress = await coordinator.seriesProgress(for: .serverItem(serverName: "emby", itemID: "s1"))
    XCTAssertEqual(progress?.serverName, "emby")
    XCTAssertEqual(progress?.upNext?.episode.id, "e2")
    XCTAssertEqual(progress?.upNext?.resumes, true)
    XCTAssertEqual(progress?.latestSeason, 2)
    XCTAssertNil(coordinator.session, "只读进度，不起播")

    let notSeries = await coordinator.seriesProgress(for: .serverItem(serverName: "other", itemID: "s1"))
    XCTAssertNil(notSeries, "不是可播放的服务器时没有进度")
  }

  func testMovieProgressReadsTheResumePoint() async {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.movie(positionSeconds: 1800)]
    }
    let coordinator = makeCoordinator(makeService())
    let progress = await coordinator.movieWatchState(for: .serverItem(serverName: "emby", itemID: "m1"))?.fraction
    XCTAssertEqual(progress, 0.25, "两小时的片子看到 30 分钟")
    XCTAssertNil(coordinator.session, "只读进度，不起播")

    PlaybackURLProtocol.stub.configure { $0.items["lan.playback-tests.local|m1"] = Self.movie(positionSeconds: 0) }
    let unwatched = await coordinator.movieWatchState(for: .serverItem(serverName: "emby", itemID: "m1"))?.fraction
    XCTAssertNil(unwatched, "没看过不画进度条")
  }

  func testMovieProgressViaProviderSearchRequestsMediaSourcesAndUsesMainRuntime() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.providerSearch = [
        "lan.playback-tests.local|tmdb.555": #"""
          {"Id":"m1","Type":"Movie","ProviderIds":{"Tmdb":"555"},"RunTimeTicks":7200000000,
            "UserData":{"PlaybackPositionTicks":27000000000},"MediaSources":[
            {"Id":"extra","Name":"幕后花絮","Container":"mkv","RunTimeTicks":7200000000},
            {"Id":"main","Name":"正片","Container":"mkv","RunTimeTicks":72000000000}]}
          """#
      ]
    }
    let coordinator = makeCoordinator(makeService())
    let expected = LibraryItemExpectation(media: MediaInfo(tmdb_id: 555, type: "电影"))
    let progress = await coordinator.movieWatchState(for: .libraryItem(itemID: "m1", expected: expected, owner: "emby"))?.fraction
    XCTAssertEqual(progress, 0.375, "按外部编号查找电影也要带 MediaSources，花絮排首位时用正片片长算进度")
    let search = try XCTUnwrap(PlaybackURLProtocol.stub.requests().first { $0.url.path.hasSuffix("/Items") })
    let fields = URLComponents(url: search.url, resolvingAgainstBaseURL: false)?
      .queryItems?.first { $0.name == "Fields" }?.value?.split(separator: ",") ?? []
    XCTAssertTrue(fields.contains("MediaSources"))
    XCTAssertTrue(fields.contains("PartCount"))
  }

  func testSeriesWithoutPlayableEpisodesExplains() async {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|s1": #"{"Id":"s1","Type":"Series"}"#]
      $0.episodes = ["lan.playback-tests.local|s1": #"{"Items":[]}"#]
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "s1"))
    XCTAssertEqual(coordinator.failure?.message, PlaybackError.noEpisodes.errorDescription)
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/PlaybackInfo") })
  }

  func testOtherItemTypesAreRejected() async {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|b1": #"{"Id":"b1","Type":"BoxSet"}"#]
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "b1"))
    XCTAssertEqual(coordinator.failure?.message, PlaybackError.unsupportedItemType.errorDescription)
  }

  func testLibraryItemIsPlayedFromTheServerThatOwnsIt() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        "[\(Self.embyServer(name: "a", host: "lan.playback-tests.local")),\(Self.embyServer(name: "b", host: "wan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["wan.playback-tests.local|m1": Self.movie()]
      $0.playbackInfo = Self.playbackInfo()
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .libraryItem(itemID: "m1", expected: expectation()))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(streamURL(coordinator)?.host, "wan.playback-tests.local")
    coordinator.endCurrentSession()
  }

  func testLibraryItemSkipsSameIDOfAnotherTypeOnEarlierServer() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        "[\(Self.embyServer(name: "a", host: "lan.playback-tests.local")),\(Self.embyServer(name: "b", host: "wan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      // 两台 Emby 的数字 ID 撞号：a 上同号的是一集剧集，b 上才是要播的电影。
      $0.items = [
        "lan.playback-tests.local|m1": Self.movie(type: "Episode"),
        "wan.playback-tests.local|m1": Self.movie(),
      ]
      $0.playbackInfo = Self.playbackInfo()
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .libraryItem(itemID: "m1", expected: expectation()))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(streamURL(coordinator)?.host, "wan.playback-tests.local", "不能播 a 上同号的剧集")
    XCTAssertEqual(coordinator.session?.item.kind, .movie)
    coordinator.endCurrentSession()
  }

  func testLibraryItemPlaysEmbyItemFoundByExternalID() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "a", host: "lan.playback-tests.local")),\(Self.plexServer)]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.providerSearch = ["lan.playback-tests.local|tmdb.222": Self.movie(id: "731", tmdb: "222")]
      $0.items = ["lan.playback-tests.local|731": Self.movie(id: "731", tmdb: "222")]
      $0.playbackInfo = Self.playbackInfo()
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .libraryItem(itemID: "42", expected: expectation(tmdb: "222")))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(streamURL(coordinator)?.path, "/Videos/731/stream.mp4")
    coordinator.endCurrentSession()
  }

  /// 按外部编号找到的条目不再带版本列表：条目时长保留原值（可能正好是花絮的），
  /// 起播仍按播放信息里选中版本的片长，不把条目时长当正片时长。
  func testLibraryItemStartUsesTheSelectedSourceRuntimeWhenTheItemRuntimeLooksLikeAnExtra() async throws {
    let host = "lan.playback-tests.local"
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: host))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.providerSearch = [
        "\(host)|tmdb.555":
          #"{"Id":"m1","Type":"Movie","Name":"测试电影","ProviderIds":{"Tmdb":"555"},"RunTimeTicks":12000000000}"#
      ]
      $0.playbackInfo =
        #"{"PlaySessionId":"ps1","MediaSources":[{"Id":"extra","Name":"幕后花絮","Container":"mkv","Protocol":"File","RunTimeTicks":12000000000,"MediaStreams":[]},{"Id":"main","Name":"正片","Container":"mkv","Protocol":"File","RunTimeTicks":108000000000,"MediaStreams":[]}]}"#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .libraryItem(itemID: "m1", expected: expectation(tmdb: "555"), owner: "emby"))
    XCTAssertNil(coordinator.failure)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.item.runtimeSeconds, 1_200, "查找条目不再请求版本列表，条目时长保留原值")
    XCTAssertEqual(
      session.playback.durationSeconds(playerSeconds: nil), 10_800,
      "起播按播放信息里选中的正片时长，不用条目上的花絮时长")
    coordinator.endCurrentSession()
  }

  func testLibraryItemWatchStateIsReadFresh() async throws {
    let host = "lan.playback-tests.local"
    func movie(positionSeconds: Int64) -> String {
      #"{"Id":"731","Name":"测试电影","Type":"Movie","ProviderIds":{"Tmdb":"222"},"RunTimeTicks":\#(Self.twoHours),"UserData":{"PlaybackPositionTicks":\#(positionSeconds * 10_000_000)}}"#
    }
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "a", host: host))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.providerSearch = ["\(host)|tmdb.222": movie(positionSeconds: 1800)]
      $0.items = ["\(host)|731": movie(positionSeconds: 1800)]
      $0.playbackInfo = Self.playbackInfo()
    }
    let coordinator = makeCoordinator(makeService())
    let target = PlaybackTarget.libraryItem(itemID: "42", expected: expectation(tmdb: "222"))
    let first = await coordinator.movieWatchState(for: target)?.fraction
    XCTAssertEqual(first, 0.25)

    // 别处又看了一段：每次都按编号重新找，读到的是此刻的续播点。
    PlaybackURLProtocol.stub.configure { $0.providerSearch["\(host)|tmdb.222"] = movie(positionSeconds: 3600) }
    let second = await coordinator.movieWatchState(for: target)?.fraction
    XCTAssertEqual(second, 0.5)
    await run(coordinator, target)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.startSeconds, 3600)
    coordinator.endCurrentSession()
  }

  func testLocatedTargetIsVerifiedAgainWhenPlaying() async throws {
    // 两台服务器，详情页定位到 a 上的 731；之后 731 在服务器上被改认成别的片，真正的 222 是 800。
    let a = Self.embyServer(name: "a", host: "lan.playback-tests.local")
    let b = Self.embyServer(name: "b", host: "wan.playback-tests.local")
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(a),\(b)]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.providerSearch = ["lan.playback-tests.local|tmdb.222": Self.movie(id: "731", tmdb: "222")]
      $0.items = ["lan.playback-tests.local|731": Self.movie(id: "731", tmdb: "222")]
      $0.playbackInfo = Self.playbackInfo()
    }
    let coordinator = makeCoordinator(makeService())
    let located = await coordinator.locateLibraryItem("42", expected: expectation(tmdb: "222"))
    let target = try XCTUnwrap(located)
    PlaybackURLProtocol.stub.configure {
      $0.items = [
        "lan.playback-tests.local|731": Self.movie(id: "731", tmdb: "999"),
        "lan.playback-tests.local|800": Self.movie(id: "800", tmdb: "222"),
      ]
      $0.providerSearch = ["lan.playback-tests.local|tmdb.222": Self.movie(id: "800", tmdb: "222")]
    }
    await run(coordinator, target)
    XCTAssertEqual(streamURL(coordinator)?.path, "/Videos/800/stream.mp4", "起播时按编号重新核对，不播改认后的 731")
    coordinator.endCurrentSession()
  }

  func testReidentifiedMovieIsFoundAgain() async throws {
    let host = "lan.playback-tests.local"
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "a", host: host))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.providerSearch = ["\(host)|tmdb.222": Self.movie(id: "731", tmdb: "222")]
      $0.items = ["\(host)|731": Self.movie(id: "731", tmdb: "222")]
      $0.playbackInfo = Self.playbackInfo()
    }
    let coordinator = makeCoordinator(makeService())
    let target = PlaybackTarget.libraryItem(itemID: "42", expected: expectation(tmdb: "222"))
    _ = await coordinator.movieWatchState(for: target)?.fraction

    // 在服务器上把 731 改认成了别的片，真正的 222 是 800：ID 没变，但不能再播 731。
    PlaybackURLProtocol.stub.configure {
      $0.items = ["\(host)|731": Self.movie(id: "731", tmdb: "999"), "\(host)|800": Self.movie(id: "800", tmdb: "222")]
      $0.providerSearch = ["\(host)|tmdb.222": Self.movie(id: "800", tmdb: "222")]
    }
    await run(coordinator, target)
    XCTAssertEqual(streamURL(coordinator)?.path, "/Videos/800/stream.mp4")
    coordinator.endCurrentSession()
  }

  func testSeriesProgressCountsEveryCopyOnTheServer() async throws {
    let host = "lan.playback-tests.local"
    func series(_ id: String) -> String { #"{"Id":"\#(id)","Name":"某剧","Type":"Series","ProviderIds":{"Tmdb":"222"}}"# }
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "a", host: host))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.providerSearch = ["\(host)|tmdb.222": "\(series("hd")),\(series("uhd"))"]
      $0.episodes = [
        "\(host)|hd":
          #"{"Items":[{"Id":"hd1","Type":"Episode","ParentIndexNumber":1,"IndexNumber":1},{"Id":"hd2","Type":"Episode","ParentIndexNumber":1,"IndexNumber":2}]}"#,
        "\(host)|uhd":
          #"{"Items":[{"Id":"uhd1","Type":"Episode","ParentIndexNumber":1,"IndexNumber":1,"UserData":{"Played":true}},{"Id":"uhd2","Type":"Episode","ParentIndexNumber":1,"IndexNumber":2}]}"#,
      ]
    }
    let media = MediaInfo(tmdb_id: 222, source: "themoviedb", media_id: "222", title: "某剧", type: "电视剧")
    let context = try XCTUnwrap(
      EpisodePlaybackSource(libraryItem: MediaServerItemRef(itemID: "hd", server: "a"))
        .context(media: media, episodeGroup: nil, seasons: [1]))
    let coordinator = makeCoordinator(makeService())
    let progress = await coordinator.seriesProgress(
      for: .libraryItem(itemID: "hd", expected: context.expected, owner: "a"), context: context)
    XCTAssertEqual(progress?.upNext?.episode.seasonNumber, 1)
    XCTAssertEqual(progress?.upNext?.episode.episodeNumber, 2, "在 4K 那份上看完了第 1 集，接着看第 2 集")
  }

  func testReaddedMovieWithNewIDIsFoundAgain() async throws {
    let host = "lan.playback-tests.local"
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "a", host: host))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.providerSearch = ["\(host)|tmdb.222": Self.movie(id: "731", tmdb: "222")]
      $0.items = ["\(host)|731": Self.movie(id: "731", tmdb: "222")]
      $0.playbackInfo = Self.playbackInfo()
    }
    let coordinator = makeCoordinator(makeService())
    let target = PlaybackTarget.libraryItem(itemID: "42", expected: expectation(tmdb: "222"))
    _ = await coordinator.movieWatchState(for: target)?.fraction

    // 删掉重新入库后，服务器对旧 ID 回的是 500 而不是 404。
    PlaybackURLProtocol.stub.configure {
      $0.itemStatus["\(host)|731"] = 500
      $0.items["\(host)|800"] = Self.movie(id: "800", tmdb: "222")
      $0.providerSearch = ["\(host)|tmdb.222": Self.movie(id: "800", tmdb: "222")]
    }
    await run(coordinator, target)
    XCTAssertEqual(streamURL(coordinator)?.path, "/Videos/800/stream.mp4")
    coordinator.endCurrentSession()
  }

  func testPreferredFileIsTriedFirstOnItsServer() {
    let files = [ServerMediaItem(id: "hd5", kind: .episode), ServerMediaItem(id: "uhd5", kind: .episode)]
    let preferred = ServerFileRef(server: "a", itemID: "uhd5")
    XCTAssertEqual(
      EpisodeResolver.preferringFile(preferred, in: files, on: "a").map(\.id), ["uhd5", "hd5"],
      "有续播点的那一份先试")
    XCTAssertEqual(EpisodeResolver.preferringFile(preferred, in: files, on: "b").map(\.id), ["hd5", "uhd5"])
    XCTAssertEqual(
      EpisodeResolver.preferringFile(ServerFileRef(server: "a", itemID: "gone"), in: files, on: "a").map(\.id),
      ["hd5", "uhd5"], "不在确定的文件里时照常按顺序")
  }

  func testWatchStateChangeOnlyConcernsThePlayedMedia() {
    let episode = ServerMediaItem(id: "e1", kind: .episode, seriesID: "s1")
    let fromLibrary = WatchStateChange(episode, episode: nil)
    XCTAssertNil(fromLibrary.tmdbID)
    XCTAssertTrue(fromLibrary.concerns(tmdbID: 100, itemID: nil), "不知道播的是哪部时都重读")

    let known = WatchStateChange(tmdbID: 222, itemIDs: ["e1", "s1"])
    XCTAssertTrue(known.concerns(tmdbID: 222, itemID: nil))
    XCTAssertTrue(known.concerns(tmdbID: nil, itemID: "s1"), "详情页在服务器上找到的就是这部剧")
    XCTAssertFalse(known.concerns(tmdbID: 333, itemID: "s9"), "别的片的详情页不重读")
  }

  func testReaddedSeriesWithNewIDIsFoundAgain() async {
    let host = "lan.playback-tests.local"
    func series(_ id: String) -> String { #"{"Id":"\#(id)","Name":"某剧","Type":"Series","ProviderIds":{"Tmdb":"222"}}"# }
    let watched = #"{"Items":[{"Id":"e1","Type":"Episode","ParentIndexNumber":1,"IndexNumber":1,"UserData":{"Played":true}},{"Id":"e2","Type":"Episode","ParentIndexNumber":1,"IndexNumber":2}]}"#
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "a", host: host))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.providerSearch = ["\(host)|tmdb.222": series("s1")]
      $0.episodes = ["\(host)|s1": watched]
    }
    let coordinator = makeCoordinator(makeService())
    let target = PlaybackTarget.libraryItem(itemID: "s1", expected: expectation("电视剧", tmdb: "222"))
    let first = await coordinator.seriesProgress(for: target)
    XCTAssertEqual(first?.upNext?.episode.id, "e2")

    // 删掉重新入库，换了 ID：缓存里的 s1 读集是 404（当作没有集），要重新找到 s9。
    PlaybackURLProtocol.stub.configure {
      $0.providerSearch = ["\(host)|tmdb.222": series("s9")]
      $0.episodesStatus["\(host)|s1"] = 404
      $0.episodes = [
        "\(host)|s9":
          #"{"Items":[{"Id":"n1","Type":"Episode","ParentIndexNumber":1,"IndexNumber":1,"UserData":{"Played":true}},{"Id":"n2","Type":"Episode","ParentIndexNumber":1,"IndexNumber":2}]}"#
      ]
    }
    let second = await coordinator.seriesProgress(for: target)
    XCTAssertEqual(second?.upNext?.episode.id, "n2")
  }

  func testLibraryItemLinksTellDetailFromLibraryOnly() async {
    let host = "lan.playback-tests.local"
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "a", host: host))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = [
        "\(host)|731": Self.movie(id: "731", tmdb: "222"),
        "\(host)|800": Self.movie(id: "800", tmdb: nil),
        "\(host)|s1": #"{"Id":"s1","Name":"某剧","Type":"Series","ProviderIds":{"Tmdb":"333"}}"#,
      ]
    }
    let coordinator = makeCoordinator(makeService())
    let links = await coordinator.libraryItemLinks(serverName: "a", itemIDs: ["731", "800", "s1", "gone"])
    XCTAssertEqual(links?["731"], .detail(tmdbID: 222, mediaType: "电影"))
    XCTAssertEqual(links?["800"], .libraryOnly, "没刮到 TMDB 编号的直接播放")
    XCTAssertEqual(links?["s1"], .detail(tmdbID: 333, mediaType: "电视剧"))
    XCTAssertNil(links?["gone"], "不在服务器上的不知道，按标题识别")
    let reads = PlaybackURLProtocol.stub.requests().filter { $0.url.host == host && $0.url.path.hasSuffix("/Items") }
    XCTAssertEqual(reads.count, 1, "一次读完")

    let unknownServer = await coordinator.libraryItemLinks(serverName: "other", itemIDs: ["731"])
    XCTAssertNil(unknownServer)
  }

  func testSingleServerPlaysLibraryItemWithoutExternalID() async throws {
    // 只启用了一台服务器时 ID 只可能来自它，条目没刮削编号也照常播放。
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "a", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.movie()]
      $0.playbackInfo = Self.playbackInfo()
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .libraryItem(itemID: "m1", expected: expectation(tmdb: "222")))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(coordinator.session?.item.id, "m1")
    coordinator.endCurrentSession()
  }

  func testLibraryItemSkipsSameIDAndTypeWithOtherExternalID() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        "[\(Self.embyServer(name: "a", host: "lan.playback-tests.local")),\(Self.embyServer(name: "b", host: "wan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = [
        "lan.playback-tests.local|7": Self.movie(id: "7", tmdb: "111"),
        "wan.playback-tests.local|7": Self.movie(id: "7", tmdb: "222"),
      ]
      $0.playbackInfo = Self.playbackInfo()
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .libraryItem(itemID: "7", expected: expectation(tmdb: "222")))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(streamURL(coordinator)?.host, "wan.playback-tests.local", "不能播 a 上同号、外部编号不同的电影")
    coordinator.endCurrentSession()
  }

  func testHTTPDomainBlockedByTransportSecurityExplainsFix() async {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.transportSecurityHosts = ["lan.playback-tests.local"]
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    XCTAssertTrue(coordinator.failure?.message.contains("http 域名") == true)
  }

  func testNonEmbyServerIsRejectedBeforeContactingIt() async {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = #"[{"name":"jf","type":"jellyfin","enabled":true,"config":{"host":"lan.playback-tests.local","apikey":"k"}}]"#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "jf", itemID: "m1"))
    XCTAssertEqual(coordinator.failure?.message, PlaybackError.serverNotSupported("jf").errorDescription)
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.host == "lan.playback-tests.local" })
  }

  /// 起播焦点交接（`PlaybackFocusHandoff.play`）：起播被同步拒绝时不留焦点目标，接受了才留着；
  /// 已有播放在准备时这次不起播，也不把目标错改成后按的那个控件。
  func testFocusHandoffRegistersTargetOnlyWhenPlayIsAccepted() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.movie()]
      $0.playbackInfo = Self.playbackInfo()
    }
    let handoff = PlaybackFocusHandoff()
    let card = PlaybackFocusTarget.homeMedia(ownerID: UUID(), itemID: "m1")
    let target = PlaybackTarget.serverItem(serverName: "emby", itemID: "m1")

    // 设置里关了应用内播放：同步拒绝，目标不留给下一次播放。
    enabledInSettings = false
    let rejected = makeCoordinator(makeService())
    handoff.play(returningTo: card, on: rejected) { rejected.play(target) }
    XCTAssertFalse(rejected.isBusy)
    XCTAssertNil(handoff.target, "起播没被接受就不该留下焦点目标")

    enabledInSettings = true
    let coordinator = makeCoordinator(makeService())
    handoff.play(returningTo: card, on: coordinator) { coordinator.play(target) }
    XCTAssertTrue(coordinator.isBusy)
    XCTAssertEqual(handoff.target, card, "起播被接受：退出播放时焦点回到这张卡")

    let otherCard = PlaybackFocusTarget.homeMedia(ownerID: UUID(), itemID: "m2")
    var startedAgain = false
    handoff.play(returningTo: otherCard, on: coordinator) { startedAgain = true }
    XCTAssertFalse(startedAgain, "忙时不该再起播")
    XCTAssertEqual(handoff.target, card, "忙时不该改焦点目标")

    let task = coordinator.resolveTaskForTesting
    coordinator.cancelResolving()
    await task?.value
  }

  func testSessionChangeDuringResolveDropsResult() async throws {
    let coordinator = try await resolveDuringAccountUpdate(switchingUser: true)
    // Emby 请求可以跑完，旧账号的准备结果不能接管播放器。
    XCTAssertNil(coordinator.session)
  }

  func testSameAccountTokenRefreshDuringResolveStartsRequestedMovie() async throws {
    let coordinator = try await resolveDuringAccountUpdate(switchingUser: false)
    defer { coordinator.endCurrentSession() }
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.item.id, "m1")
    XCTAssertFalse(session.isStopped)
  }

  private func resolveDuringAccountUpdate(switchingUser: Bool) async throws -> PlaybackCoordinator {
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.movie()]
      $0.playbackInfo = Self.playbackInfo()
      $0.usersGate = gate
    }
    let service = makeService()
    let coordinator = makeCoordinator(service)
    coordinator.play(.serverItem(serverName: "emby", itemID: "m1"))
    let task = try XCTUnwrap(coordinator.resolveTaskForTesting)

    try await waitUntil { PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/Users") } }
    XCTAssertTrue(coordinator.isResolving)
    XCTAssertNil(coordinator.session)
    let original = service.session
    replacePlaybackAccount(on: service, switchingUser: switchingUser)
    XCTAssertNotEqual(service.session.credentialID, original.credentialID)
    XCTAssertEqual(service.session.instanceID == original.instanceID, !switchingUser)
    gate.signal()
    await task.value

    XCTAssertNil(coordinator.failure)
    XCTAssertFalse(coordinator.isResolving)
    return coordinator
  }

  func testConnectionIsReusedAcrossPlays() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.movie()]
      $0.playbackInfo = Self.playbackInfo()
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    coordinator.endCurrentSession()
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    XCTAssertNotNil(coordinator.session)
    coordinator.endCurrentSession()

    let paths = PlaybackURLProtocol.stub.requests().map(\.url.path)
    XCTAssertEqual(paths.filter { $0.hasSuffix("/System/Info/Public") }.count, 1, "第二次播放不再探测地址")
    XCTAssertEqual(paths.filter { $0.hasSuffix("/Users") }.count, 1, "第二次播放不再查询用户")
  }

  func testCachedAddressThatStopsRespondingIsReprobed() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local", playHost: "https://wan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = [
        "lan.playback-tests.local|m1": Self.movie(),
        "wan.playback-tests.local|m1": Self.movie(),
      ]
      $0.playbackInfo = Self.playbackInfo()
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    XCTAssertEqual(streamURL(coordinator)?.host, "lan.playback-tests.local", "内网和外网都通时用内网")
    coordinator.endCurrentSession()

    // 离开内网：缓存的内网地址连不上，重新探测后改用外网。
    PlaybackURLProtocol.stub.configure { $0.unreachableHosts = ["lan.playback-tests.local"] }
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(streamURL(coordinator)?.host, "wan.playback-tests.local")
    coordinator.endCurrentSession()
  }

  private static let plexServer =
    #"{"name":"plex","type":"plex","enabled":true,"config":{"host":"plex.playback-tests.local","token":"k"}}"#

  /// 配置播放目录读取的服务器列表（生产代码从 MoviePilot 配置读，测试从这里给同一份）。
  private func configurePlaybackServers(_ entries: String...) {
    PlaybackURLProtocol.stub.configure { $0.mediaServers = "[\(entries.joined(separator: ","))]" }
  }

  /// 详情页条目的期望：默认电影、不带外部编号（只比类型）。
  private func expectation(_ mediaType: String = "电影", tmdb: String? = nil) -> LibraryItemExpectation {
    LibraryItemExpectation(mediaType: mediaType, externalIDs: tmdb.map { ["tmdb": $0] } ?? [:])
  }

  private func located(
    _ coordinator: PlaybackCoordinator, itemID: String, expected: LibraryItemExpectation, owner: String
  ) throws -> PlaybackTarget {
    let destination = try XCTUnwrap(coordinator.serverPoolForTesting.currentServer(named: owner)?.destination)
    return .libraryItem(itemID: itemID, expected: expected, owner: owner, origin: .server(destination))
  }

  private static func movie(id: String, tmdb: String?) -> String {
    let providerIDs = tmdb.map { #","ProviderIds":{"Tmdb":"\#($0)"}"# } ?? ""
    return #"{"Id":"\#(id)","Name":"测试电影","Type":"Movie","RunTimeTicks":\#(twoHours)\#(providerIDs)}"#
  }

  func testDetailPageMatchesExternalIDWhenSameIDAndTypeCollide() async throws {
    configurePlaybackServers(
      Self.embyServer(name: "a", host: "lan.playback-tests.local"),
      Self.embyServer(name: "b", host: "wan.playback-tests.local"))
    PlaybackURLProtocol.stub.configure {
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      // 两台 Emby 上的 7 都是电影，只有外部编号能分清。
      $0.items = [
        "lan.playback-tests.local|7": Self.movie(id: "7", tmdb: "111"),
        "wan.playback-tests.local|7": Self.movie(id: "7", tmdb: "222"),
      ]
    }
    let coordinator = makeCoordinator(makeService())

    let second = await coordinator.locateLibraryItem("7", expected: expectation(tmdb: "222"))
    XCTAssertEqual(
      second, try located(coordinator, itemID: "7", expected: expectation(tmdb: "222"), owner: "b"), "a 上同号的电影外部编号对不上，不能选它")
    let first = await coordinator.locateLibraryItem("7", expected: expectation(tmdb: "111"))
    XCTAssertEqual(first, try located(coordinator, itemID: "7", expected: expectation(tmdb: "111"), owner: "a"))
    let neither = await coordinator.locateLibraryItem("7", expected: expectation(tmdb: "333"))
    XCTAssertNil(neither, "两台都对不上就不显示播放")
  }

  func testSeveralServersRequireExternalIDMatchNotJustType() async throws {
    configurePlaybackServers(
      Self.embyServer(name: "a", host: "lan.playback-tests.local"),
      Self.embyServer(name: "b", host: "wan.playback-tests.local"))
    PlaybackURLProtocol.stub.configure {
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      // a 上的 7 是没刮削的电影（没有 TMDB 编号），b 上的 7 才是 TMDB 222。
      $0.items = [
        "lan.playback-tests.local|7": Self.movie(id: "7"),
        "wan.playback-tests.local|7": Self.movie(id: "7", tmdb: "222"),
      ]
    }
    let coordinator = makeCoordinator(makeService())
    let target = await coordinator.locateLibraryItem("7", expected: expectation(tmdb: "222"))
    XCTAssertEqual(
      target, try located(coordinator, itemID: "7", expected: expectation(tmdb: "222"), owner: "b"), "多台服务器时只有类型相符不算找到")

    PlaybackURLProtocol.stub.configure { $0.items = ["lan.playback-tests.local|7": Self.movie(id: "7")] }
    let unconfirmed = await coordinator.locateLibraryItem("7", expected: expectation(tmdb: "222"))
    XCTAssertNil(unconfirmed, "编号对不上的条目不显示播放")
  }

  func testDetailPageFindsEmbyItemByExternalIDWhenServerIDsDiffer() async throws {
    // MoviePilot 给的 42 是 Plex 上的 ID；同一部片在 Emby 上是 731。
    configurePlaybackServers(Self.embyServer(name: "a", host: "lan.playback-tests.local"), Self.plexServer)
    PlaybackURLProtocol.stub.configure {
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.providerSearch = ["lan.playback-tests.local|tmdb.222": Self.movie(id: "731", tmdb: "222")]
    }
    let coordinator = makeCoordinator(makeService())
    let target = await coordinator.locateLibraryItem("42", expected: expectation(tmdb: "222"))
    XCTAssertEqual(
      target, try located(coordinator, itemID: "731", expected: expectation(tmdb: "222"), owner: "a"), "用 Emby 自己的条目 ID，带着身份条件")
    let search = try XCTUnwrap(PlaybackURLProtocol.stub.requests().first { $0.url.path.hasSuffix("/Items") })
    let query = URLComponents(url: search.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    XCTAssertTrue(query.contains(URLQueryItem(name: "AnyProviderIdEquals", value: "tmdb.222")))
    XCTAssertTrue(query.contains(URLQueryItem(name: "IncludeItemTypes", value: "Movie")))
  }

  func testDetailPageIgnoresSearchResultsThatDoNotMatch() async throws {
    // 不认识搜索参数的服务器会返回不相干的条目，要再核对编号。
    configurePlaybackServers(Self.embyServer(name: "a", host: "lan.playback-tests.local"), Self.plexServer)
    PlaybackURLProtocol.stub.configure {
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.providerSearch = ["lan.playback-tests.local|tmdb.222": Self.movie(id: "5", tmdb: "999")]
    }
    let coordinator = makeCoordinator(makeService())
    let target = await coordinator.locateLibraryItem("42", expected: expectation(tmdb: "222"))
    XCTAssertNil(target)
  }

  func testDetailPageFindsItemByValidExternalIDWhenDetailHasPlaceholderTMDB() async throws {
    // 详情的 TMDB 是 0、IMDb 有效；Emby 上的那部片 TMDB 222、IMDb 相同，要能找到。
    configurePlaybackServers(Self.embyServer(name: "a", host: "lan.playback-tests.local"), Self.plexServer)
    let found = #"{"Id":"731","Name":"测试电影","Type":"Movie","ProviderIds":{"Tmdb":"222","Imdb":"tt123456"}}"#
    PlaybackURLProtocol.stub.configure {
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.providerSearch = ["lan.playback-tests.local|imdb.tt123456": found]
    }
    let coordinator = makeCoordinator(makeService())
    let media = MediaInfo(tmdb_id: 0, imdb_id: "tt123456", type: "电影")
    let target = await coordinator.locateLibraryItem("42", expected: LibraryItemExpectation(media: media))
    XCTAssertEqual(target, try located(coordinator, itemID: "731", expected: LibraryItemExpectation(media: media), owner: "a"))
    let search = try XCTUnwrap(PlaybackURLProtocol.stub.requests().first { $0.url.path.hasSuffix("/Items") })
    let query = URLComponents(url: search.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    XCTAssertTrue(query.contains(URLQueryItem(name: "AnyProviderIdEquals", value: "imdb.tt123456")))
  }

  func testDetailPageSkipsEmbyLookupWhenOnlyEnabledServerIsPlayableEmby() async throws {
    configurePlaybackServers(
      Self.embyServer(name: "a", host: "lan.playback-tests.local"),
      #"{"name":"off","type":"plex","enabled":false}"#)
    let coordinator = makeCoordinator(makeService())
    let target = await coordinator.locateLibraryItem("m1", expected: expectation())
    let destination = try XCTUnwrap(coordinator.serverPoolForTesting.currentServer(named: "a")?.destination)
    XCTAssertEqual(target, .libraryItem(itemID: "m1", expected: expectation(), origin: .server(destination)), "起播时仍按类型确认")
    XCTAssertFalse(
      PlaybackURLProtocol.stub.requests().contains { $0.url.host == "lan.playback-tests.local" },
      "条目 ID 只可能来自这台 Emby，不必确认")
  }

  func testDetailPageConfirmsOwnerAmongSeveralEmbyServers() async throws {
    configurePlaybackServers(
      Self.embyServer(name: "a", host: "lan.playback-tests.local"),
      Self.embyServer(name: "b", host: "wan.playback-tests.local"))
    PlaybackURLProtocol.stub.configure {
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      // 两台 Emby 的数字 ID 撞号：a 上的 7 是剧集，b 上的 7 是电影。
      $0.items = [
        "lan.playback-tests.local|7": #"{"Id":"7","Type":"Series"}"#,
        "wan.playback-tests.local|7": Self.movie(id: "7"),
      ]
    }
    let coordinator = makeCoordinator(makeService())

    let movie = await coordinator.locateLibraryItem("7", expected: expectation())
    XCTAssertEqual(
      movie, try located(coordinator, itemID: "7", expected: expectation(), owner: "b"), "全是 Emby 也要逐台核对，不能播 a 上同号的剧集")
    let series = await coordinator.locateLibraryItem("7", expected: expectation("电视剧"))
    XCTAssertEqual(series, try located(coordinator, itemID: "7", expected: expectation("电视剧"), owner: "a"))
  }

  func testDetailPageLocatesLibraryItemOnEmbyWhenOtherServersAreEnabled() async throws {
    configurePlaybackServers(
      Self.embyServer(name: "a", host: "lan.playback-tests.local"),
      Self.embyServer(name: "b", host: "wan.playback-tests.local"),
      Self.plexServer)
    PlaybackURLProtocol.stub.configure {
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = [
        "wan.playback-tests.local|m1": Self.movie(),
        "lan.playback-tests.local|42": #"{"Id":"42","Type":"BoxSet"}"#,
      ]
    }
    let coordinator = makeCoordinator(makeService())

    let found = await coordinator.locateLibraryItem("m1", expected: expectation())
    XCTAssertEqual(found, try located(coordinator, itemID: "m1", expected: expectation(), owner: "b"))
    // 只在 Plex 上的条目：所有 Emby 都确认没有，不显示播放。
    let missing = await coordinator.locateLibraryItem("plex-only", expected: expectation())
    XCTAssertNil(missing)
    // Plex 的数字 ID 在 Emby 上撞到类型不符的条目，不算找到。
    let collided = await coordinator.locateLibraryItem("42", expected: expectation())
    XCTAssertNil(collided)
    // 连不上时无法确认，仍显示播放，点击后再说明原因。
    PlaybackURLProtocol.stub.configure { $0.unreachableHosts = ["lan.playback-tests.local", "wan.playback-tests.local"] }
    let uncertain = await coordinator.locateLibraryItem("x", expected: expectation())
    XCTAssertEqual(uncertain, .libraryItem(itemID: "x", expected: expectation(), origin: .unconfirmed))
  }

  func testConnectionExpiresAndReselectsUser() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.movie()]
      $0.playbackInfo = Self.playbackInfo()
    }
    var now = Date(timeIntervalSince1970: 1_000_000)
    let service = makeService()
    services.append(service)
    let coordinator = PlaybackCoordinator(
      apiService: service, mediaServerSession: PlaybackURLProtocol.session, isEnabledInSettings: { true },
      now: { now })
    func userLookups() -> Int {
      PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/Users") }.count
    }

    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    coordinator.endCurrentSession()
    now += PlaybackServerPool.connectionTTL - 1
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    coordinator.endCurrentSession()
    XCTAssertEqual(userLookups(), 1)

    // 到期后重新连接，Emby 端删改用户后能自行恢复。
    now += 2
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    coordinator.endCurrentSession()
    XCTAssertEqual(userLookups(), 2)
  }

  func testChangedMoviePilotUserNameReselectsEmbyUser() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        #"[{"name":"emby","type":"emby","enabled":true,"config":{"host":"lan.playback-tests.local","apikey":"k"}}]"#
      $0.users = #"[{"Id":"u-root","Name":"root","Policy":{"IsAdministrator":true}},{"Id":"u-bob","Name":"bob"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.movie()]
      $0.playbackInfo = Self.playbackInfo()
    }
    let service = makeService()
    let coordinator = makeCoordinator(service)
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    coordinator.endCurrentSession()

    service.currentUserForTesting = Token(
      access_token: "mp-token", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: nil, user_id: 1, user_name: "bob", avatar: nil)
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    let itemRequest = PlaybackURLProtocol.stub.requests().last { $0.url.path.contains("/Items/m1") && $0.method == "GET" }
    XCTAssertEqual(itemRequest?.url.path, "/Users/u-bob/Items/m1", "MoviePilot 用户名变了，重选同名 Emby 用户")
    coordinator.endCurrentSession()
  }

  func testLoggedInMoviePilotUserComesBeforeConfiguredUserName() async throws {
    // 与 MoviePilot 首页的继续观看相同：登录用户名和服务器配置的用户名在 Emby 里都有时，用登录的那个，
    // 播放写回的进度才会出现在首页的继续观看里。
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin","Policy":{"IsAdministrator":true}},{"Id":"u-bob","Name":"bob"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.movie()]
      $0.playbackInfo = Self.playbackInfo()
    }
    let service = makeService()
    service.currentUserForTesting = Token(
      access_token: "mp-token", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: nil, user_id: 1, user_name: "bob", avatar: nil)
    let coordinator = makeCoordinator(service)

    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))

    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.userID, "u-bob", "服务器配置的用户名是 admin，但登录的是 bob")
    coordinator.endCurrentSession()
  }

  /// 播放器报错经会话的 `onFailure` 交到协调器，提示按错误类别给出，不再一律说网络连接。
  func testPlayerFailureShowsMessageMatchingErrorKind() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSession(coordinator)

    // 软件解码路径上杜比视界 Profile 5（没有兼容的基础层）时引擎给的失败。
    session.handleCurrent(
      .failed(
        PlaybackFailure(
          kind: "dolbyVisionRequiresHardware",
          message: "Dolby Vision Profile 5 has no compatible base layer and cannot be color-correctly decoded")))

    XCTAssertEqual(coordinator.failure?.message, "该片源为杜比视界格式，这台设备无法硬件解码")
    XCTAssertNil(coordinator.session, "播放失败后结束会话")

    let other = makeCoordinator(makeService())
    let next = try await startEpisodeSession(other)
    var received: [String] = []
    next.onFailure = { received.append($0.message) }
    next.handleCurrent(
      .failed(
        PlaybackFailure(
          kind: "sourceOpenFailed", underlyingDomain: "AetherEngine.DemuxerError", underlyingCode: 0,
          ffmpegErrorCode: PlaybackFailureMessage.invalidDataCode, message: "Invalid data found when processing input")))
    next.handleCurrent(
      .failed(
        PlaybackFailure(
          kind: "sourceOpenFailed", underlyingDomain: NSURLErrorDomain, underlyingCode: -1004,
          message: "Could not connect to the server.")))
    next.handleCurrent(.statusChanged(.paused))
    next.handleCurrent(.updated)

    XCTAssertEqual(
      received, ["无法识别该片源的格式，文件可能已损坏", "无法从媒体服务器读取片源，请检查网络和服务器状态"],
      "格式无法识别不说网络；连不上服务器才提网络；其他事件不提示")
    other.endCurrentSession()
  }

  private func startEpisodeSession(
    _ coordinator: PlaybackCoordinator, playbackInfo: String = PlaybackCoordinatorTests.playbackInfo(container: "mkv"),
    itemJSON: String? = nil
  ) async throws -> PlaybackSession {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = [
        "lan.playback-tests.local|e1":
          itemJSON
          ?? #"{"Id":"e1","Type":"Episode","Name":"一","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":1}"#,
        "lan.playback-tests.local|e2": #"{"Id":"e2","Type":"Episode","Name":"二","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":2}"#,
      ]
      $0.playbackInfo = playbackInfo
    }
    await run(coordinator, .serverItem(serverName: "emby", itemID: "e1"))
    return try XCTUnwrap(coordinator.session)
  }

  func testEndingPlaybackPublishesWatchStateAfterProgressIsSaved() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSessionWithUserData(coordinator)
    session.itemDidLoadForTesting()
    await coordinator.reporterForTesting.waitForQueued()
    let fired = expectation(description: "观看进度更新")
    var savedBeforeNotice = false
    var change: WatchStateChange?
    let subscription = coordinator.watchStateUpdates.sink {
      change = $0
      savedBeforeNotice = PlaybackURLProtocol.stub.requests().contains {
        "\($0.method) \($0.url.path)" == "POST /Users/u-admin/Items/e1/UserData"
      }
      fired.fulfill()
    }
    coordinator.endSession(session)
    await fulfillment(of: [fired], timeout: 10)
    XCTAssertTrue(savedBeforeNotice, "进度写回发完之后才通知详情页重读")
    XCTAssertTrue(change?.itemIDs.contains("e1") == true, "带着刚播的是哪个条目，别的详情页不重读")
    subscription.cancel()
  }

  func testEndingPlaybackAnnouncesTheComingWatchStateChangeAtOnce() async throws {
    // 详情页要在写回发完之前就作废旧的「继续播放」结论：关播放器时立刻告知，不等写回。
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSessionWithUserData(coordinator)
    var changing: [WatchStateChange] = []
    let subscription = coordinator.watchStateChanging.sink { changing.append($0) }
    coordinator.endSession(session)
    XCTAssertTrue(changing.contains { $0.itemIDs.contains("e1") }, "同步发出")
    subscription.cancel()
  }

  func testReturningFromBackgroundDuringPlaybackRereadsEveryDetailPageWhenPlaybackEnds() async throws {
    // 应用内播放时按 Home 去 Emby App 看了别的片再回来：回来时还在播，不读；退出播放器时除了刚播的片，每个详情页都重读。
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSessionWithUserData(coordinator)
    var changes: [WatchStateChange] = []
    let subscription = coordinator.watchStateUpdates.sink { changes.append($0) }
    coordinator.noteEnteredBackground()
    coordinator.refreshWatchStateAfterReturningToForeground()
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(changes, [], "还在播，播完再读")

    coordinator.endSession(session)
    try await waitUntil { changes.count == 2 }
    XCTAssertTrue(changes.contains(.unknown))
    XCTAssertTrue(changes.contains { $0.itemIDs.contains("e1") })
    subscription.cancel()
  }

  private func stoppedItem(completed: Bool = false) -> PlaybackEnd {
    let item = ServerMediaItem(id: "e1", kind: .episode)
    let source = ServerMediaSource(id: "src1", container: "mkv")
    return PlaybackEnd(
      stream: PreparedStream(
        item: item, source: source, sources: [source], playSessionID: "ps1",
        primary: PlaybackRoute(
          kind: .embyDirect,
          payload: PlaybackPayload(media: .url(URL(string: "http://lan.playback-tests.local/Videos/e1/stream.mkv")!))),
        fallbacks: [], capabilities: .all),
      positionSeconds: 60,
      progress: WatchProgress(
        itemID: "e1", completed: completed, positionSeconds: 60, durationSeconds: nil, playedAt: Date(timeIntervalSince1970: 0)),
      tracks: .init())
  }

  private var stubEmbyConnection: EmbyServerConnection {
    EmbyServerConnection(
      serverName: "emby",
      client: EmbyClient(
        baseURL: URL(string: "http://lan.playback-tests.local")!, apiKey: "emby-key", deviceID: "device",
        session: PlaybackURLProtocol.session),
      userID: "u-admin")
  }

  /// 起播准备把所选版本的外挂字幕放进载荷：地址（反代前缀 / 本机密钥）已解析、格式提示正确、
  /// 服务器流序号带上（上报选轨用），引擎播不了的格式不注册。
  func testPrepareStreamAttachesPlayableExternalSubtitles() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.playbackInfo = #"""
        {"PlaySessionId":"ps1","MediaSources":[{"Id":"src1","Container":"mkv","Protocol":"File",
          "MediaStreams":[
            {"Type":"Video","Codec":"hevc","Index":0},
            {"Type":"Audio","Codec":"eac3","Index":1,"Language":"eng"},
            {"Type":"Subtitle","Codec":"subrip","Index":3,"Language":"chi","Title":"简体中文","IsExternal":true,
              "IsDefault":true,"DeliveryUrl":"/Videos/m1/src1/Subtitles/3/0/Stream.srt?api_key={emby-token}"},
            {"Type":"Subtitle","Codec":"pgssub","Index":4,"Language":"chi","IsForced":true,"IsExternal":true,
              "DisplayTitle":"Chinese (Forced External SUP)",
              "DeliveryUrl":"/Videos/m1/src1/Subtitles/4/0/Stream.sup"},
            {"Type":"Subtitle","Codec":"smi","Index":5,"Language":"eng","IsExternal":true,
              "DeliveryUrl":"/Videos/m1/src1/Subtitles/5/0/Stream.smi"}
          ]}]}
        """#
    }
    let stream = try await stubEmbyConnection.prepareStream(
      for: ServerMediaItem(id: "m1", kind: .movie), version: .automatic)
    let subtitles = stream.primary.payload.externalSubtitles
    XCTAssertEqual(subtitles.map(\.serverStreamIndex), [3, 4], "引擎不支持的 .smi 不注册")
    XCTAssertEqual(subtitles.map(\.formatHint), ["srt", "sup"], "PGS 必须提示 sup，否则会被当成文字字幕")
    XCTAssertEqual(subtitles.map(\.title), ["简体中文", nil], "只有服务器拼的 DisplayTitle 时不拿来当标题")
    XCTAssertEqual(subtitles.map(\.isForced), [false, true])
    XCTAssertEqual(subtitles.map(\.isDefault), [true, false])
    XCTAssertEqual(subtitles.first?.language, "chi")
    XCTAssertNil(subtitles.first?.headers, "同源字幕继承视频请求头，这里不另外设置")

    let url = try XCTUnwrap(subtitles.first?.url)
    XCTAssertEqual(url.host, "lan.playback-tests.local")
    XCTAssertEqual(url.path, "/Videos/m1/src1/Subtitles/3/0/Stream.srt")
    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    XCTAssertEqual(query.map(\.name), ["api_key"])
    XCTAssertEqual(query.first?.value, "emby-key", "服务器给的 api_key 换成本机密钥")
  }

  /// 片源轨道和播放载荷必须用同一份外挂字幕准入：交付地址解析不了的那条，两边都不能出现。
  func testUnresolvableExternalSubtitleIsDroppedFromTracksAndPayload() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.playbackInfo = #"""
        {"PlaySessionId":"ps1","MediaSources":[{"Id":"src1","Container":"mkv","Protocol":"File",
          "MediaStreams":[
            {"Type":"Video","Codec":"hevc","Index":0},
            {"Type":"Subtitle","Codec":"subrip","Index":3,"IsExternal":true,"DeliveryMethod":"External",
              "DeliveryUrl":"/Videos/m1/src1/Subtitles/3/0/Stream.srt"},
            {"Type":"Subtitle","Codec":"subrip","Index":4,"IsExternal":true,
              "DeliveryUrl":"//other.example/a.srt"},
            {"Type":"Subtitle","Codec":"subrip","Index":5,"IsExternal":true,"DeliveryMethod":"Drop",
              "DeliveryUrl":"/Videos/m1/src1/Subtitles/5/0/Stream.srt"}
          ]}]}
        """#
    }
    let stream = try await stubEmbyConnection.prepareStream(
      for: ServerMediaItem(id: "m1", kind: .movie), version: .automatic)
    XCTAssertEqual(
      stream.source.tracks.filter(\.isExternal).map(\.serverStreamIndex), [3],
      "地址不可用的外挂轨不能出现在片源轨道里")
    XCTAssertEqual(
      stream.primary.payload.externalSubtitles.map(\.serverStreamIndex), [3], "载荷和片源轨道用同一份准入")
    XCTAssertEqual(
      stream.sources.first?.tracks.filter(\.isExternal).map(\.serverStreamIndex), [3],
      "版本列表里的片源也按同一份判断")
  }

  func testStoppingWritesProgressOnTopOfFreshUserData() async throws {
    // 开播时的剧集来自剧集列表（Emby 列表里 PlayCount 恒为 0）；写回要以单条条目的真实数据为底，只改进度相关字段。
    PlaybackURLProtocol.stub.configure {
      $0.items = [
        "lan.playback-tests.local|e1":
          #"{"Id":"e1","Type":"Episode","UserData":{"PlayCount":3,"Played":true,"IsFavorite":true,"PlaybackPositionTicks":0,"Key":"k1"}}"#
      ]
    }
    let ending = stoppedItem()
    await stubEmbyConnection.finish(ending)

    let requests = PlaybackURLProtocol.stub.requests()
    XCTAssertEqual(
      requests.map { "\($0.method) \($0.url.path)" },
      ["POST /Sessions/Playing/Stopped", "GET /Users/u-admin/Items/e1", "POST /Users/u-admin/Items/e1/UserData"],
      "先上报停止，再读最新用户数据，最后写回")
    let body = try XCTUnwrap(
      JSONSerialization.jsonObject(with: XCTUnwrap(requests.last).body) as? [String: Any])
    XCTAssertEqual(body["PlayCount"] as? Int, 3, "不能把真实播放次数写成列表里的 0")
    XCTAssertEqual(body["IsFavorite"] as? Bool, true)
    XCTAssertEqual(body["Played"] as? Bool, true)
    XCTAssertEqual(body["Key"] as? String, "k1")
    XCTAssertEqual(body["PlaybackPositionTicks"] as? Int, 600_000_000)
    XCTAssertEqual(body["LastPlayedDate"] as? String, "1970-01-01T00:00:00Z")
  }

  func testStoppingAfterFinishingMarksPlayedAndClearsResumePoint() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.items = [
        "lan.playback-tests.local|e1":
          #"{"Id":"e1","Type":"Episode","UserData":{"PlayCount":1,"Played":false,"PlaybackPositionTicks":5000}}"#
      ]
    }
    let ending = stoppedItem(completed: true)
    await stubEmbyConnection.finish(ending)

    let body = try XCTUnwrap(
      JSONSerialization.jsonObject(with: XCTUnwrap(PlaybackURLProtocol.stub.requests().last).body) as? [String: Any])
    XCTAssertEqual(body["Played"] as? Bool, true)
    XCTAssertEqual(body["PlaybackPositionTicks"] as? Int, 0)
    XCTAssertEqual(body["PlayCount"] as? Int, 1)
  }

  func testStoppingDoesNotWriteWhenUserDataCannotBeRead() async {
    // 条目读不到，或回包里没有用户数据：不提交残缺对象，免得覆盖收藏等字段。
    PlaybackURLProtocol.stub.configure {
      $0.items = ["lan.playback-tests.local|e1": #"{"Id":"e1","Type":"Episode"}"#]
    }
    let ending = stoppedItem()
    await stubEmbyConnection.finish(ending)
    PlaybackURLProtocol.stub.configure { $0.items = [:] }
    let again = stoppedItem()
    await stubEmbyConnection.finish(again)

    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e1"] = #"{"Id":"other","Type":"Episode","UserData":{"IsFavorite":true,"PlayCount":37}}"#
    }
    await stubEmbyConnection.finish(stoppedItem())
    XCTAssertFalse(
      PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/UserData") },
      "读不到本条目的用户数据时不能写回，尤其不能写入另一条目的收藏和播放次数")
  }

  func testDiscExtrasFreezeMainAcrossBackgroundExitEpisodeAndVersionChanges() async throws {
    typealias PlaybackSettingsButton = VideoPlayer.PlaybackControls.Toolbar.ActionButtons.PlaybackSettings
    for next in ["exit", "episode", "version", "returnBeforeFrame"] {
      PlaybackURLProtocol.stub.reset()
      let service = makeService()
      let trackStore = TrackMemoryStore(profile: service.profileKey)
      let previousSettings = trackStore.settings
      trackStore.clear()
      trackStore.settings = .init(audio: .english)
      defer {
        trackStore.clear()
        trackStore.settings = previousSettings
      }
      let coordinator = makeCoordinator(service)
      let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
        {"MediaSources":[{"Id":"disc","Container":"iso","RunTimeTicks":72000000000},
          {"Id":"copy","Container":"iso","RunTimeTicks":72000000000}]}
        """#)
      PlaybackURLProtocol.stub.configure {
        $0.items["lan.playback-tests.local|e1"] =
          #"{"Id":"e1","Type":"Episode","SeriesId":"s1","UserData":{"Played":false,"PlayCount":1}}"#
      }
      let reporter = coordinator.reporterForTesting
      let (screen, signals) = try await startScreenWithEngineStandIn(session)
      let player = screen.enginePlayer
      signals.discTitles = [
        .init(id: 0, durationSeconds: 7200), .init(id: 1, durationSeconds: 300), .init(id: 2, durationSeconds: 100),
      ]
      signals.selectedDiscTitleID = 0
      signals.finishReading(chapters: [])
      try await waitUntil { screen.canControlPlayback }
      let mainKey = try XCTUnwrap(session.trackKey)
      let mainSub = PlayerTrack(id: 3, title: "中文字幕", language: "zh-Hans", codec: "pgssub")
      trackStore.remember(.subtitle(mainSub), for: mainKey)
      trackStore.remember(.audio(.init(id: 1, language: "ja", codec: "aac")), for: mainKey)
      XCTAssertFalse(session.selectDiscTitle(99))
      XCTAssertFalse(session.selectDiscTitle(0))
      session.handleCurrent(.positionConfirmed(2700, isPlaying: true))
      session.handleCurrent(.seekStarted)
      session.handleCurrent(.positionConfirmed(7100, isPlaying: true))
      for id in [1, 2] {
        let old = player.generation
        XCTAssertTrue(session.selectDiscTitle(id))
        XCTAssertEqual(player.loadedPayload?.discTitle, .id(id))
        XCTAssertEqual(player.loadedPreferences?.audioLanguages, ["en"], "副标题只读账号设置")
        // 同盘重载期间引擎 stopInternal 会临时清空标题与选中编号，界面应保留目标标题且不让按钮消失或变空。
        try await signals.waitUntilEngineTakesOver(player)
        signals.discTitles = []
        signals.selectedDiscTitleID = nil
        XCTAssertTrue(PlaybackSettingsButton.isAvailable(for: screen.playbackItem))
        XCTAssertEqual(screen.playbackItem?.selectedDiscTitleID, id)
        signals.discTitles = [
          .init(id: 0, durationSeconds: 7200), .init(id: 1, durationSeconds: 300), .init(id: 2, durationSeconds: 100),
        ]
        signals.selectedDiscTitleID = id
        signals.finishReading(chapters: [])
        session.handle(.positionConfirmed(7199, isPlaying: true), generation: old)
        session.handleCurrent(.positionConfirmed(id == 1 ? 299 : 99, isPlaying: true))
        session.handleCurrent(.statusChanged(.paused))
        session.handleCurrent(.statusChanged(.playing))
        session.handleCurrent(.tracksConfirmed(.subtitle(nil)))
        XCTAssertNil(session.trackKey)
        XCTAssertEqual(trackStore.memory(for: mainKey).subtitle, .track(TrackFeatures(mainSub)),
          "光盘花絮上的手动选轨不得覆盖正片记忆")
        let snapshot = session.watchProgress(at: 299)
        XCTAssertEqual(snapshot.positionSeconds, 2700)
        XCTAssertEqual(snapshot.durationSeconds, 7200)
        XCTAssertFalse(snapshot.completed)
        await reporter.waitForQueued()
      }
      session.saveProgress()
      await reporter.waitForQueued()
      func posts(_ path: String) -> [Data] {
        PlaybackURLProtocol.stub.requests().filter { $0.method == "POST" && $0.url.path == path }.map(\.body)
      }
      let userData = "/Users/u-admin/Items/e1/UserData"
      XCTAssertEqual(posts(userData).count, 2, "切离正片及退后台分别保存，花絮之间切换不保存")
      XCTAssertTrue(posts("/Sessions/Playing/Stopped").isEmpty)
      XCTAssertTrue(posts("/Sessions/Playing/Progress").isEmpty)
      if next == "returnBeforeFrame" {
        XCTAssertTrue(session.selectDiscTitle(0))
        XCTAssertEqual(player.loadedPayload?.discTitle, .id(0))
        XCTAssertEqual(player.loadedPreferences?.audioLanguages, ["ja", "en"], "回正片恢复作品记忆")
        try await signals.waitUntilEngineTakesOver(player)
        signals.selectedDiscTitleID = 0
        signals.finishReading(chapters: [])
        XCTAssertFalse(session.isPlayingSecondaryTitle, "章节已经属于返回的正片")
        XCTAssertEqual(session.trackKey, mainKey, "回到正片后即可记录手动选轨")
        let switchedSub = PlayerTrack(id: 4, title: "英文字幕", language: "en", codec: "pgssub")
        session.handleCurrent(.tracksConfirmed(.subtitle(switchedSub)))
        XCTAssertEqual(trackStore.memory(for: mainKey).subtitle, .track(TrackFeatures(switchedSub)))
        player.clockDidChange(0, status: .playing, hasFirstFrame: false, isSeeking: false, isBuffering: false)
        XCTAssertEqual(session.watchProgress(at: 0).positionSeconds, 2700, "返回正片还没出帧，不采用重载的零点")
        // 返回正片尚未确认位置时立刻跳转，仍须进入跳转后观察期，不直接采用落点。
        session.handleCurrent(.seekStarted)
        session.handleCurrent(.positionConfirmed(7150, isPlaying: true))
        XCTAssertEqual(session.watchProgress(at: 2700).positionSeconds, 2700)
      } else if next != "exit" {
        let version = next == "version"
        coordinator.switchItem(to: version ? "e1" : "e2", mediaSourceID: version ? "copy" : nil,
          startPosition: version ? 99 : 0, in: session)
        await coordinator.switchTaskForTesting?.value
        XCTAssertEqual(session.item.id, version ? "e1" : "e2")
        XCTAssertEqual(session.startSeconds, version ? 2700 : 0)
        XCTAssertFalse(session.isPlayingExtra)
      }
      screen.stop()
      coordinator.endCurrentSession()
      await reporter.waitForQueued()
      XCTAssertEqual(posts("/Sessions/Playing").count, 1)
      let stops = posts("/Sessions/Playing/Stopped")
      XCTAssertEqual(stops.count, 1)
      let stop = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(stops.first)) as? [String: Any])
      XCTAssertEqual(stop["PositionTicks"] as? Int, 27_000_000_000)
      XCTAssertEqual(posts(userData).count, 3)
      for data in posts(userData) {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(body["PlaybackPositionTicks"] as? Int, 27_000_000_000)
        XCTAssertEqual(body["Played"] as? Bool, false)
      }
    }
  }

  func testDiscSettingsButtonStaysAvailableOnSingleSourceDiscAcrossReloads() async throws {
    typealias PlaybackSettingsButton = VideoPlayer.PlaybackControls.Toolbar.ActionButtons.PlaybackSettings
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
      {"MediaSources":[{"Id":"disc","Container":"iso","RunTimeTicks":72000000000}]}
      """#)
    let (screen, signals) = try await startScreenWithEngineStandIn(session)
    let titles: [PlayerDiscTitle] = [.init(id: 0, durationSeconds: 7200), .init(id: 1, durationSeconds: 300)]
    let chapters = [
      ServerChapter(name: "章节 1", startSeconds: 0, discChapterID: 0),
      ServerChapter(name: "章节 2", startSeconds: 600, discChapterID: 1),
    ]
    signals.discTitles = titles
    signals.selectedDiscTitleID = 0
    signals.discChapters = chapters
    signals.finishReading(chapters: [])
    try await waitUntil { screen.canControlPlayback }
    XCTAssertTrue(PlaybackSettingsButton.isAvailable(for: screen.playbackItem))

    // 唯一版本 ISO 上切标题或引擎内部重建（换音轨、回前台）清空 discTitles 时，工具栏按钮保持可用、不闪空菜单。
    screen.selectDiscTitle(1)
    XCTAssertTrue(PlaybackSettingsButton.isAvailable(for: screen.playbackItem))
    XCTAssertEqual(screen.playbackItem?.selectedDiscTitleID, 1)
    try await signals.waitUntilEngineTakesOver(screen.enginePlayer)
    signals.discTitles = []
    signals.selectedDiscTitleID = nil
    XCTAssertTrue(PlaybackSettingsButton.isAvailable(for: screen.playbackItem))
    XCTAssertEqual(screen.playbackItem?.selectedDiscTitleID, 1)

    signals.discTitles = titles
    signals.selectedDiscTitleID = 1
    signals.discChapters = chapters
    signals.finishReading(chapters: [])
    try await waitUntil { screen.canControlPlayback }
    XCTAssertEqual(screen.playbackItem?.selectedDiscTitleID, 1)
    XCTAssertEqual(try ShownChapters(screen).panel?.chapters.first?.chapterInfo.discChapterID, 0)

    screen.stop()
    coordinator.endCurrentSession()
  }

  func testDiscSwitchBeforeFirstFrameOfShorterISODoesNotLeakLongerCutPosition() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
      {"MediaSources":[
        {"Id":"long","Name":"正片","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"short-iso","Name":"DISC2/ISO","Container":"iso","RunTimeTicks":30000000000}]}
      """#)
    XCTAssertEqual(session.mediaSource.id, "long")
    PlaybackURLProtocol.stub.configure {
      $0.items["lan.playback-tests.local|e1"] =
        #"{"Id":"e1","Type":"Episode","SeriesId":"s1","UserData":{"Played":false,"PlayCount":1}}"#
    }
    let reporter = coordinator.reporterForTesting
    let (screen, signals) = try await startScreenWithEngineStandIn(session)
    let player = screen.enginePlayer
    signals.finishReading(chapters: [])
    try await waitUntil { screen.canControlPlayback }
    session.handleCurrent(.positionConfirmed(5400, isPlaying: true))

    coordinator.switchItem(to: "e1", mediaSourceID: "short-iso", startPosition: 5400, in: session)
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.startSeconds, 0)
    session.start()
    try await signals.waitUntilEngineTakesOver(player)
    let titles: [PlayerDiscTitle] = [.init(id: 0, durationSeconds: 3600), .init(id: 1, durationSeconds: 300)]
    signals.discTitles = titles
    signals.selectedDiscTitleID = 0
    signals.finishReading(chapters: [])
    try await waitUntil { screen.canControlPlayback }

    // 尚未确认短 ISO 首帧就切去副标题，再切回主标题时不能拿上一版本 5400 秒去打开 3600 秒原盘。
    XCTAssertTrue(session.selectDiscTitle(1))
    XCTAssertEqual(session.watchProgress(at: 100).positionSeconds, 5400, "写回仍是切入短原盘前的正片进度")
    try await signals.waitUntilEngineTakesOver(player)
    signals.selectedDiscTitleID = 1
    signals.finishReading(chapters: [])
    XCTAssertTrue(session.selectDiscTitle(0))
    XCTAssertEqual(player.loadedPayload?.discTitle, .id(0))
    XCTAssertNil(player.loadedStartTime, "回到本盘正片从本盘的位置打开，不用上一版本的 5400 秒")
    await reporter.waitForQueued()
    let beforeExit = PlaybackURLProtocol.stub.requests().count
    screen.stop()
    coordinator.endCurrentSession()
    await reporter.waitForQueued()
    let posts = PlaybackURLProtocol.stub.requests().dropFirst(beforeExit).filter { $0.method == "POST" }
    let stopData = try XCTUnwrap(posts.first { $0.url.path == "/Sessions/Playing/Stopped" }?.body)
    let stopBody = try XCTUnwrap(JSONSerialization.jsonObject(with: stopData) as? [String: Any])
    XCTAssertEqual(stopBody["MediaSourceId"] as? String, "short-iso")
    XCTAssertEqual(stopBody["PositionTicks"] as? Int, 0, "停止位置不能超过当前短原盘的时长")
    let userData = try XCTUnwrap(posts.first { $0.url.path == "/Users/u-admin/Items/e1/UserData" }?.body)
    let userBody = try XCTUnwrap(JSONSerialization.jsonObject(with: userData) as? [String: Any])
    XCTAssertEqual(userBody["PlaybackPositionTicks"] as? Int, 54_000_000_000, "仍保留切入短原盘前的正片续播点")
  }

  func testEngineReportsHTTP500ForBothEmbyStreamPaths() async throws {
    let server = try await PlaybackHTTPFixture.start { _ in
      Data("HTTP/1.1 500 Internal Server Error\r\nContent-Type: text/plain\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
    }
    defer { server.cancel() }
    let port = try XCTUnwrap(server.port)
    for path in ["stream", "stream.mkv"] {
      let player = AetherPlayer()
      defer { player.stop() }
      var failure: PlaybackFailure?
      let observation = player.observe { event, _ in
        if case .failed(let error) = event { failure = error }
      }
      defer { observation.cancel() }
      let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)/Videos/e1/\(path)?Static=true"))
      player.load(PlaybackPayload(media: .url(url)), startTime: nil, selection: TrackSelectionPolicy())
      for _ in 0..<500 where failure == nil { try await Task.sleep(for: .milliseconds(20)) }
      XCTAssertEqual(failure?.kind, "sourceRefused", path)
      XCTAssertEqual(failure?.underlyingCode, 500, path)
    }
  }

  /// 本地合成 UDF 蓝光镜像（压缩存储），两个单片段播放列表分别长 24 秒和 12 秒，各有两章。
  /// 画面为 ffmpeg 生成的黑场，音频为静音 AC-3。这里实际经过光盘解析、选轨、章节时间轴和重载。
  func testDiscPlaybackReopensTitleReselectsTracksAndReturnsToMain() async throws {
    let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "disc-selection", withExtension: "deflate"))
    let compressed = try XCTUnwrap(NSData(contentsOf: fixture))
    let image = try compressed.decompressed(using: .zlib) as Data
    // 模拟实测的 Emby 响应。媒体类型 video/iso 本身不足以让引擎认盘，必须保留 URL 后缀。
    let server = try await PlaybackHTTPFixture.start { request in
      let field = request.split(whereSeparator: \.isNewline).first { $0.lowercased().hasPrefix("range:") }
      let bounds = field?.split(separator: "=").last?.split(separator: "-", omittingEmptySubsequences: false)
      let size = image.count
      guard let bounds, bounds.count == 2, let start = Int(bounds[0]), start >= 0, start < size else {
        return Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      let end = max(start, min(Int(bounds[1]) ?? size - 1, size - 1))
      let headers = "HTTP/1.1 206 Partial Content\r\nContent-Type: video/iso\r\nAccept-Ranges: bytes\r\n"
        + "Content-Range: bytes \(start)-\(end)/\(size)\r\nContent-Length: \(end - start + 1)\r\nConnection: close\r\n\r\n"
      return Data(headers.utf8) + image[start...end]
    }
    defer { server.cancel() }
    let port = try XCTUnwrap(server.port)
    let client = EmbyClient(
      baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)/emby")), apiKey: "fixture-key",
      deviceID: "fixture", session: PlaybackURLProtocol.session)
    let selection = try EmbyDirectPlay.select(from: [
      EmbyMediaSource(id: "image", container: "iso", mediaStreams: [])
    ]).get()
    let url = try client.directStreamURL(itemID: "e1", selection: selection, playSessionID: "disc")
    let source = selection.source.serverSource()
    let item = ServerMediaItem(id: "e1", kind: .episode)
    let stream = PreparedStream(
      item: item, source: source, sources: [source], playSessionID: "disc",
      primary: PlaybackRoute(kind: .embyDirect, payload: PlaybackPayload(media: .url(url))), fallbacks: [], capabilities: .all)
    let reporter = PlaybackReporter(scope: makePlaybackScope())
    let session = PlaybackSession(
      prepared: PreparedPlayback(connection: stubEmbyConnection, stream: stream), startPosition: 0,
      reporter: reporter, trackStore: TrackMemoryStore(profile: nil), startup: .init(requested: .now))
    let screen = MediaSession(
      session: session, onExit: { _ in session.stop() }, onSwitchItem: { _, completion in completion(.discarded) })
    let player = screen.enginePlayer
    var decisions: [Int] = []
    let observation = player.observe { event, _ in
      if event == .tracksConfirmed(nil), let id = player.selectedDiscTitleID { decisions.append(id) }
    }
    var failure: String?
    session.onFailure = { failure = $0.message }
    defer {
      observation.cancel()
      screen.stop()
    }
    func waitForDisc(_ ready: () -> Bool) async throws {
      for _ in 0..<500 where !ready() && failure == nil { try await Task.sleep(for: .milliseconds(20)) }
      XCTAssertNil(failure)
      XCTAssertTrue(ready(), "标题 \(String(describing: player.selectedDiscTitleID))，状态 \(player.status)，位置 \(player.position)，选轨 \(decisions)")
    }

    screen.start()
    try await waitForDisc { decisions == [0] && screen.canSeek && player.firstFrameAt != nil }
    let firstFrame = player.firstFrameAt
    XCTAssertGreaterThan(try XCTUnwrap(session.watchProgress(at: 12).durationSeconds), 20)
    XCTAssertFalse(session.watchProgress(at: 12).completed)
    XCTAssertTrue(session.watchProgress(at: 23).completed, "服务器没有片长时，按播放器给的正片时长判断")
    XCTAssertEqual(player.discTitles.map(\.id), [0, 1])
    XCTAssertEqual(player.discTitles.map(\.durationSeconds), [24, 12])
    let panel = try XCTUnwrap(ShownChapters(screen).panel)
    let first = try XCTUnwrap(panel.chapters.first)
    XCTAssertEqual(first.chapterInfo.discChapterID, 0)
    // 停在 0 秒后：普通位置跳转会因目标等于当前位置而去重，光盘章节仍应经引擎校正时间轴发起跳转。
    screen.setPlaybackRequestStatus(status: .paused)
    try await waitForDisc { player.status == .paused }
    if screen.seconds != .zero {
      screen.seek(to: .zero)
      try await waitForDisc { !screen.isSeeking && screen.seconds == .zero }
    }
    XCTAssertEqual(first.startSeconds, screen.seconds)
    XCTAssertTrue(screen.seek(to: first.startSeconds))
    XCTAssertFalse(screen.isSeeking)
    screen.selectChapter(first)
    XCTAssertTrue(screen.isSeeking, "光盘章节起点等于当前显示秒数时也不得被普通位置判等短路")
    try await waitForDisc { !screen.isSeeking && player.status == .playing }
    XCTAssertNil(screen.commandError)

    let second = try XCTUnwrap(panel.nextChapter(after: .zero))
    XCTAssertEqual(second.chapterInfo.discChapterID, 1)
    XCTAssertEqual(panel.previousChapter(before: .seconds(12))?.chapterInfo.discChapterID, 0)
    screen.selectChapter(second)
    try await waitForDisc { !screen.isSeeking && player.position >= 11 }
    XCTAssertNil(screen.commandError)
    // 跳转落定后模拟连续观看已满 3 秒，取确定的续播位置。
    session.handleCurrent(.positionConfirmed(2, isPlaying: true))
    session.handleCurrent(.positionConfirmed(12, isPlaying: true))
    screen.playbackItem?.subtitleOffset = .seconds(-1)
    screen.selectDiscTitle(1)
    XCTAssertTrue(session.isPlayingExtra)
    XCTAssertTrue(VideoPlayer.PlaybackControls.Toolbar.ActionButtons.PlaybackSettings.isAvailable(for: screen.playbackItem))
    XCTAssertEqual(screen.playbackItem?.selectedDiscTitleID, 1)
    XCTAssertEqual(screen.playbackItem?.subtitleOffset, .zero)
    XCTAssertEqual(player.subtitleAdvanceSecondsForTesting, 0)
    try await waitForDisc { decisions == [0, 1] && screen.canSeek && player.hasFirstFrame }
    XCTAssertEqual(try ShownChapters(screen).panel?.chapters.last?.startSeconds, .seconds(6))
    XCTAssertLessThan(player.position, 6)
    XCTAssertGreaterThan(try XCTUnwrap(session.watchProgress(at: 11).durationSeconds), 20)
    XCTAssertFalse(session.watchProgress(at: 11).completed, "在 12 秒花絮里不能按花絮片长判断正片看完")
    screen.selectDiscTitle(0)
    try await waitForDisc { decisions == [0, 1, 0] && !session.isPlayingExtra && player.position >= 11 }
    XCTAssertTrue(VideoPlayer.PlaybackControls.Toolbar.ActionButtons.PlaybackSettings.isAvailable(for: screen.playbackItem))
    XCTAssertEqual(screen.playbackItem?.selectedDiscTitleID, 0)
    XCTAssertEqual(player.firstFrameAt, firstFrame)
    screen.stop()
    await reporter.waitForQueued()
    let posts = PlaybackURLProtocol.stub.requests().filter { $0.method == "POST" }
    XCTAssertEqual(posts.filter { $0.url.path == "/Sessions/Playing" }.count, 1)
    XCTAssertEqual(posts.filter { $0.url.path == "/Sessions/Playing/Stopped" }.count, 1)
  }

  /// 引擎对越界 `discTitleID` 会夹取回有效编号：重载返回后必须同步界面显示标题，并继续放出 `.positionConfirmed`，
  /// 不得因为 `selectedDiscTitleID != requested` 而永久卡住冻结的正片进度。
  func testDiscClampedTitleSyncsDisplayedTitleAndUnfreezesMainProgress() async throws {
    let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "disc-selection", withExtension: "deflate"))
    let compressed = try XCTUnwrap(NSData(contentsOf: fixture))
    let image = try compressed.decompressed(using: .zlib) as Data
    let server = try await PlaybackHTTPFixture.start { request in
      let field = request.split(whereSeparator: \.isNewline).first { $0.lowercased().hasPrefix("range:") }
      let bounds = field?.split(separator: "=").last?.split(separator: "-", omittingEmptySubsequences: false)
      let size = image.count
      guard let bounds, bounds.count == 2, let start = Int(bounds[0]), start >= 0, start < size else {
        return Data("HTTP/1.1 416 Range Not Satisfiable\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".utf8)
      }
      let end = max(start, min(Int(bounds[1]) ?? size - 1, size - 1))
      let headers = "HTTP/1.1 206 Partial Content\r\nContent-Type: video/iso\r\nAccept-Ranges: bytes\r\n"
        + "Content-Range: bytes \(start)-\(end)/\(size)\r\nContent-Length: \(end - start + 1)\r\nConnection: close\r\n\r\n"
      return Data(headers.utf8) + image[start...end]
    }
    defer { server.cancel() }
    let port = try XCTUnwrap(server.port)
    let client = EmbyClient(
      baseURL: try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)/emby")), apiKey: "fixture-key",
      deviceID: "fixture", session: PlaybackURLProtocol.session)
    let selection = try EmbyDirectPlay.select(from: [
      EmbyMediaSource(id: "image", container: "iso", mediaStreams: [])
    ]).get()
    let url = try client.directStreamURL(itemID: "e1", selection: selection, playSessionID: "disc-clamp")
    let source = selection.source.serverSource()
    let item = ServerMediaItem(id: "e1", kind: .episode)
    let stream = PreparedStream(
      item: item, source: source, sources: [source], playSessionID: "disc-clamp",
      primary: PlaybackRoute(kind: .embyDirect, payload: PlaybackPayload(media: .url(url))), fallbacks: [], capabilities: .all)
    let reporter = PlaybackReporter(scope: makePlaybackScope())
    let session = PlaybackSession(
      prepared: PreparedPlayback(connection: stubEmbyConnection, stream: stream), startPosition: 0,
      reporter: reporter, trackStore: TrackMemoryStore(profile: nil), startup: .init(requested: .now))
    let screen = MediaSession(
      session: session, onExit: { _ in session.stop() }, onSwitchItem: { _, completion in completion(.discarded) })
    let player = screen.enginePlayer
    var confirmedPositions: [Double] = []
    let observation = player.observe { event, _ in
      if case .positionConfirmed(let seconds, _) = event { confirmedPositions.append(seconds) }
    }
    var failure: String?
    session.onFailure = { failure = $0.message }
    defer {
      observation.cancel()
      screen.stop()
    }
    func waitForDisc(_ ready: () -> Bool) async throws {
      for _ in 0..<500 where !ready() && failure == nil { try await Task.sleep(for: .milliseconds(20)) }
      XCTAssertNil(failure)
      XCTAssertTrue(ready(), "标题 \(String(describing: player.selectedDiscTitleID))，显示 \(String(describing: player.displayedDiscTitleID))")
    }

    screen.start()
    try await waitForDisc { player.selectedDiscTitleID == 0 && player.hasFirstFrame && screen.canSeek }
    session.handleCurrent(.positionConfirmed(12, isPlaying: true))
    screen.selectDiscTitle(1)
    try await waitForDisc { player.selectedDiscTitleID == 1 && player.hasFirstFrame }

    // 请求一个不存在的标题编号 99：引擎夹取回正片 0 后，不能直接拿 0 秒解冻，应按正片续播点重载并解冻。
    confirmedPositions.removeAll()
    var clampedPayload = stream.primary.payload
    clampedPayload.discTitle = .id(99)
    player.load(clampedPayload, startTime: nil, selection: TrackSelectionPolicy())
    try await waitForDisc {
      player.selectedDiscTitleID == 0 && player.displayedDiscTitleID == 0
        && player.loadedPayload?.discTitle == .id(0) && player.loadedStartTime == 12
        && !session.isPlayingExtra && !confirmedPositions.isEmpty
    }
    XCTAssertEqual(screen.playbackItem?.selectedDiscTitleID, 0)
    XCTAssertFalse(session.isPlayingExtra)
    XCTAssertGreaterThanOrEqual(player.position, 11, "夹取回正片后应从冻结的 12 秒续播，不能退回 0 秒")
    // 解冻后不再卡在冻结时的 12 秒，后续写入采用新确认的正片位置。
    XCTAssertEqual(session.watchProgress(at: 18).positionSeconds, 18)
    screen.stop()
    await reporter.waitForQueued()
  }

  func testDiscClampedToMainViaSelectDiscTitleRestoresMainContextAndProgress() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let trackStore = TrackMemoryStore(profile: "a", defaults: defaults)
    trackStore.settings = TrackSettings(audio: .english, subtitle: .simplified, mode: .on)
    let subtitleURL = try XCTUnwrap(URL(string: "http://lan.playback-tests.local/Videos/e1/Subtitles/5/Stream.srt?api_key=k"))
    let external = ExternalSubtitle(url: subtitleURL, language: "zh-Hans", formatHint: "srt", serverStreamIndex: 5)
    let source = ServerMediaSource(id: "iso", container: "iso", runtimeSeconds: 7200)
    let item = ServerMediaItem(id: "e1", kind: .movie, name: "片", runtimeSeconds: 7200, externalIDs: ["tmdb": "700"])
    let stream = PreparedStream(
      item: item, source: source, sources: [source], playSessionID: "disc-clamp-entry",
      primary: PlaybackRoute(
        kind: .embyDirect,
        payload: PlaybackPayload(
          media: .url(try XCTUnwrap(URL(string: "http://lan.playback-tests.local/Videos/e1/stream.iso?Static=true"))),
          externalSubtitles: [external])),
      fallbacks: [], capabilities: .all)
    let reporter = PlaybackReporter(scope: makePlaybackScope())
    let session = PlaybackSession(
      prepared: PreparedPlayback(connection: stubEmbyConnection, stream: stream), startPosition: 0,
      reporter: reporter, trackStore: trackStore, startup: .init(requested: .now))
    let (screen, signals) = try await startScreenWithEngineStandIn(session)
    let player = screen.enginePlayer
    defer { screen.stop() }
    signals.discTitles = [.init(id: 0, durationSeconds: 7200), .init(id: 1, durationSeconds: 300)]
    signals.selectedDiscTitleID = 0
    signals.finishReading(chapters: [])
    try await waitUntil { screen.canControlPlayback }

    let mainKey = try XCTUnwrap(session.trackKey)
    trackStore.remember(.audio(.init(id: 1, language: "ja", codec: "aac")), for: mainKey)
    session.handleCurrent(.positionConfirmed(1800, isPlaying: true))

    // 通过生产入口请求副标题 1：首轮载入不带续播点、外挂字幕和正片记忆。
    screen.selectDiscTitle(1)
    XCTAssertEqual(player.loadedPayload?.discTitle, .id(1))
    XCTAssertNil(player.loadedStartTime)
    XCTAssertTrue(player.loadedPayload?.externalSubtitles.isEmpty == true)
    XCTAssertEqual(player.loadedPreferences?.audioLanguages, ["en"])

    // 模拟引擎把副标题 1 夹取回主标题 0 并吐出 0 秒确认：不能用 0 秒解冻覆写 1800 秒，应自动按正片上下文重载主标题 0。
    let clampedGeneration = player.generation
    try await signals.waitUntilEngineTakesOver(player)
    signals.selectedDiscTitleID = 0
    signals.finishReading(chapters: [])
    session.handleCurrent(.positionConfirmed(0, isPlaying: true))
    try await waitUntil { player.generation != clampedGeneration && player.loadedPayload?.discTitle == .id(0) }
    XCTAssertEqual(player.loadedStartTime, 1800, "夹取回主标题后应带冻结的 1800 秒重载正片")
    XCTAssertEqual(player.loadedPayload?.externalSubtitles, [external], "应恢复正片外挂字幕")
    XCTAssertEqual(player.loadedPreferences?.audioLanguages, ["ja", "en"], "应恢复正片选轨记忆")
    XCTAssertTrue(session.isPlayingSecondaryTitle, "正片重载尚未确认回到主标题前继续保持隔离")
    XCTAssertEqual(session.watchProgress(at: 0).positionSeconds, 1800, "0 秒采样不能覆盖已冻结的正片进度")

    // 重载后的主标题就绪并确认正片位置，才解冻并更新进度。
    try await signals.waitUntilEngineTakesOver(player)
    signals.selectedDiscTitleID = 0
    signals.finishReading(chapters: [])
    XCTAssertFalse(session.isPlayingSecondaryTitle)
    session.handleCurrent(.positionConfirmed(1805, isPlaying: true))
    XCTAssertEqual(session.watchProgress(at: 1805).positionSeconds, 1805)
    screen.stop()
    await reporter.waitForQueued()
  }

  func testExtraFailureOnlyReturnsToPreviouslyPlayingVersion() async throws {
    for mainPlayed in [false, true] {
      let coordinator = makeCoordinator(makeService())
      let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
        {"MediaSources":[{"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
          {"Id":"alt","Container":"mkv","RunTimeTicks":72000000000},
          {"Id":"extra","Name":"花絮","Container":"mkv","RunTimeTicks":600000000}]}
        """#)
      session.itemDidLoadForTesting()
      if mainPlayed { session.handleCurrent(.positionConfirmed(188, isPlaying: true)) }
      coordinator.switchItem(to: "e1", mediaSourceID: "extra", in: session)
      await coordinator.switchTaskForTesting?.value
      session.itemDidLoadForTesting()
      XCTAssertTrue(session.isPlayingExtra)
      session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "")))
      await coordinator.switchTaskForTesting?.value
      if mainPlayed {
        XCTAssertEqual(coordinator.session?.mediaSource.id, "main")
        XCTAssertEqual(session.startSeconds, 188)
      } else {
        XCTAssertNil(coordinator.session)
        XCTAssertNotNil(coordinator.failure)
      }
      coordinator.endCurrentSession()
      await coordinator.reporterForTesting.waitForQueued()
    }
  }

  func testManualExtrasKeepMainProgressAndDoNotOverwriteSeriesMemory() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
      {"MediaSources":[
        {"Id":"x","Name":"花絮","Container":"mkv","RunTimeTicks":7200000000},
        {"Id":"main","Name":"正片","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"y","Name":"预告片","Container":"mkv","RunTimeTicks":600000000},
        {"Id":"cut","Name":"剪辑版","Container":"mkv","RunTimeTicks":9000000000}]}
      """#)
    PlaybackURLProtocol.stub.configure {
      $0.items["lan.playback-tests.local|e1"] =
        #"{"Id":"e1","Type":"Episode","SeriesId":"s1","UserData":{"Played":false,"PlayCount":1}}"#
    }
    let reporter = coordinator.reporterForTesting
    let before = PlaybackURLProtocol.stub.requests().count
    func switchTo(_ id: String, at position: Double) async {
      coordinator.switchItem(to: "e1", mediaSourceID: id, startPosition: position, in: session)
      await coordinator.switchTaskForTesting?.value
      XCTAssertEqual(session.mediaSource.id, id)
      session.itemDidLoadForTesting()
    }

    XCTAssertEqual(session.mediaSource.id, "main")
    let key = try XCTUnwrap(session.trackKey)
    session.itemDidLoadForTesting()
    session.handleCurrent(.positionConfirmed(2700, isPlaying: true))
    await switchTo("x", at: 2700)
    XCTAssertTrue(session.isPlayingExtra)
    XCTAssertNil(session.trackKey)
    XCTAssertEqual(session.startSeconds, 0)
    session.handleCurrent(.tracksConfirmed(.subtitle(nil)))
    session.handleCurrent(.positionConfirmed(710, isPlaying: true))
    session.handleCurrent(.statusChanged(.paused))
    session.saveProgress()
    await switchTo("y", at: 710)
    XCTAssertEqual(session.startSeconds, 0)
    session.handleCurrent(.positionConfirmed(58, isPlaying: true))
    await reporter.waitForQueued()
    let requests = PlaybackURLProtocol.stub.requests().dropFirst(before).filter { $0.method == "POST" }
    XCTAssertEqual(requests.filter { $0.url.path == "/Items/e1/PlaybackInfo" }.count, 2, "每次换版重新获取播放信息")
    let posts = requests.filter { $0.url.path != "/Items/e1/PlaybackInfo" }
    XCTAssertEqual(posts.map(\.url.path), ["/Sessions/Playing", "/Sessions/Playing/Stopped", "/Users/u-admin/Items/e1/UserData"])
    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(posts.last).body) as? [String: Any])
    XCTAssertEqual(body["PlaybackPositionTicks"] as? Int, 27_000_000_000)
    XCTAssertEqual(body["Played"] as? Bool, false)

    await switchTo("cut", at: 58)
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "")))
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.mediaSource.id, "y")
    session.itemDidLoadForTesting()
    session.handleCurrent(.positionConfirmed(12, isPlaying: true))
    await switchTo("main", at: 12)
    XCTAssertEqual(session.startSeconds, 2700, "连续切换花絮也要恢复到正片确认的位置")
    XCTAssertEqual(session.trackKey, key)
    await switchTo("cut", at: 2700)
    XCTAssertEqual(session.startSeconds, 0, "不能向 15 分钟剪辑版传入第 45 分钟")
    XCTAssertFalse(session.isPlayingExtra, "未标注的短版正常记进度")
    await switchTo("x", at: 50)
    await reporter.waitForQueued()
    let beforeExit = PlaybackURLProtocol.stub.requests().count
    coordinator.endCurrentSession()
    await reporter.waitForQueued()
    XCTAssertTrue(requestPaths(after: beforeExit).isEmpty, "退出花絮不再发停止或写回正片")

    // 跨条目切入花絮片源（无同条目正片快照）时，isPlayingExtra 仍以当前片源为准，不记进度也不写选轨记忆。
    let crossItemSession = try await startEpisodeSession(coordinator, playbackInfo: #"""
      {"MediaSources":[{"Id":"main","Name":"正片","Container":"mkv","RunTimeTicks":72000000000}]}
      """#)
    PlaybackURLProtocol.stub.configure {
      $0.items["lan.playback-tests.local|e2"] =
        #"{"Id":"e2","Type":"Episode","SeriesId":"s1","UserData":{"Played":false,"PlayCount":0}}"#
      $0.playbackInfo = #"""
        {"MediaSources":[
          {"Id":"main2","Name":"正片","Container":"mkv","RunTimeTicks":72000000000},
          {"Id":"x2","Name":"花絮","Container":"mkv","RunTimeTicks":3000000000}]}
        """#
    }
    coordinator.switchItem(to: "e2", mediaSourceID: "x2", startPosition: 45, in: crossItemSession)
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(crossItemSession.item.id, "e2")
    XCTAssertEqual(crossItemSession.mediaSource.id, "x2")
    XCTAssertTrue(crossItemSession.isPlayingExtra)
    XCTAssertEqual(crossItemSession.startSeconds, 0)
    XCTAssertNil(crossItemSession.trackKey)
    let beforeCrossExtra = PlaybackURLProtocol.stub.requests().count
    crossItemSession.itemDidLoadForTesting()
    crossItemSession.saveProgress()
    coordinator.endCurrentSession()
    await reporter.waitForQueued()
    XCTAssertTrue(requestPaths(after: beforeCrossExtra).isEmpty, "跨条目切入花絮同样不得上报开始、停止或写回进度")
  }

  /// 明确标注的花絮原盘按花絮处理：不上报、不写回正片进度、不写选轨和选版记忆。
  func testManualExtraImageSkipsReportsAndMemory() async throws {
    let service = makeService()
    let versions = PlaybackVersionStore(profile: service.profileKey)
    versions.clear()
    defer { versions.clear() }
    let coordinator = makeCoordinator(service)
    let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
      {"MediaSources":[
        {"Id":"main","Name":"正片","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"extraIso","Name":"花絮","Container":"iso","RunTimeTicks":600000000}]}
      """#)
    PlaybackURLProtocol.stub.configure {
      $0.items["lan.playback-tests.local|e1"] =
        #"{"Id":"e1","Type":"Episode","SeriesId":"s1","UserData":{"Played":false,"PlayCount":1}}"#
    }
    // 300 秒小于花絮原盘的 600 秒：旧分类下不会触发越界清零，起播点能区分两条路径。
    session.itemDidLoadForTesting()
    session.handleCurrent(.positionConfirmed(300, isPlaying: true))
    await coordinator.reporterForTesting.waitForQueued()

    coordinator.switchItem(to: "e1", mediaSourceID: "extraIso", startPosition: 300, in: session)
    await coordinator.switchTaskForTesting?.value
    // 换版先结束正片条目：那次停止和写回要先发完，再核对花絮上不再产生请求。
    await coordinator.reporterForTesting.waitForQueued()
    XCTAssertEqual(session.mediaSource.id, "extraIso")
    XCTAssertTrue(session.isPlayingExtra)
    XCTAssertEqual(session.startSeconds, 0)
    XCTAssertNil(session.trackKey)
    let before = PlaybackURLProtocol.stub.requests().count
    session.itemDidLoadForTesting()
    session.handleCurrent(.tracksConfirmed(.subtitle(nil)))
    session.handleCurrent(.positionConfirmed(30, isPlaying: true))
    session.saveProgress()
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
    XCTAssertTrue(requestPaths(after: before).isEmpty, "花絮原盘不上报开始、选轨和停止，也不写回进度")
    XCTAssertEqual(
      versions.preference(for: ServerFileRef(server: "emby", itemID: "e1")), .automatic, "花絮不写选版记忆")
  }

  func testUnconfirmedVersionDoesNotRecalculateCompletionWithShorterDuration() async throws {
    for viaExtra in [false, true] {
      let coordinator = makeCoordinator(makeService())
      let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
        {"MediaSources":[
          {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
          {"Id":"extra","Name":"花絮","Container":"mkv","RunTimeTicks":900000000},
          {"Id":"cut","Container":"mkv","RunTimeTicks":60000000000}]}
        """#)
      PlaybackURLProtocol.stub.configure {
        $0.items["lan.playback-tests.local|e1"] =
          #"{"Id":"e1","Type":"Episode","SeriesId":"s1","UserData":{"Played":false,"PlayCount":1}}"#
      }
      let reporter = coordinator.reporterForTesting
      session.itemDidLoadForTesting()
      session.handleCurrent(.positionConfirmed(5700, isPlaying: true))
      if viaExtra {
        coordinator.switchItem(to: "e1", mediaSourceID: "extra", startPosition: 5700, in: session)
        await coordinator.switchTaskForTesting?.value
        XCTAssertTrue(session.isPlayingExtra)
        session.itemDidLoadForTesting()
        session.handleCurrent(.positionConfirmed(20, isPlaying: true))
      }
      coordinator.switchItem(to: "e1", mediaSourceID: "cut", startPosition: viaExtra ? 20 : 5700, in: session)
      await coordinator.switchTaskForTesting?.value
      XCTAssertEqual(session.mediaSource.id, "cut")
      XCTAssertEqual(session.startSeconds, 5700, "第 95 分钟仍在 100 分钟版内")
      session.itemDidLoadForTesting()
      await reporter.waitForQueued()

      // 95 / 120 尚未看完，不能因新版尚未出帧就按 95 / 100 清零。
      for background in [true, false] {
        let before = PlaybackURLProtocol.stub.requests().count
        if background { coordinator.saveProgressForBackground() } else { coordinator.endCurrentSession() }
        await reporter.waitForQueued()
        let posts = PlaybackURLProtocol.stub.requests().dropFirst(before)
          .filter { $0.method == "POST" && $0.url.path == "/Users/u-admin/Items/e1/UserData" }
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(posts.last).body) as? [String: Any])
        XCTAssertEqual(body["Played"] as? Bool, false)
        XCTAssertEqual(body["PlaybackPositionTicks"] as? Int, 57_000_000_000)
      }
    }
  }

  func testExitingShortCutBeforeFirstFramePreservesMainProgress() async throws {
    let service = makeService()
    let versions = PlaybackVersionStore(profile: service.profileKey)
    defer { versions.clear() }
    let coordinator = makeCoordinator(service)
    let playbackInfo = #"""
      {"MediaSources":[
        {"Id":"main","Name":"正片","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"cut","Name":"剪辑版","Container":"mkv","RunTimeTicks":9000000000}]}
      """#
    let session = try await startEpisodeSession(coordinator, playbackInfo: playbackInfo)
    PlaybackURLProtocol.stub.configure {
      $0.items["lan.playback-tests.local|e1"] =
        #"{"Id":"e1","Type":"Episode","SeriesId":"s1","UserData":{"Played":false,"PlayCount":1}}"#
    }
    let reporter = coordinator.reporterForTesting
    session.itemDidLoadForTesting()
    session.handleCurrent(.positionConfirmed(2700, isPlaying: true))

    coordinator.switchItem(to: "e1", mediaSourceID: "cut", startPosition: 2700, in: session)
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.mediaSource.id, "cut")
    XCTAssertEqual(session.startSeconds, 0)
    await reporter.waitForQueued()
    let beforeLoad = PlaybackURLProtocol.stub.requests().count
    session.itemDidLoadForTesting()
    session.handleCurrent(.tracksConfirmed(nil))
    session.handleCurrent(.statusChanged(.paused))
    await reporter.waitForQueued()
    coordinator.saveProgressForBackground()
    await reporter.waitForQueued()
    let posts = PlaybackURLProtocol.stub.requests().dropFirst(beforeLoad).filter { $0.method == "POST" }
    XCTAssertEqual(posts.map(\.url.path), [
      "/Sessions/Playing", "/Sessions/Playing/Progress", "/Sessions/Playing/Progress", "/Users/u-admin/Items/e1/UserData",
    ], "后台写回应排在开始、选轨和暂停之后，不依赖退出播放器")
    let bodies = try posts.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0.body) as? [String: Any]) }
    XCTAssertEqual(bodies.compactMap { $0["PositionTicks"] as? Int }, [0, 0, 0], "会话上报只用短版的位置")
    XCTAssertEqual(bodies.compactMap { $0["EventName"] as? String }, ["TimeUpdate", "Pause"])
    XCTAssertEqual(bodies.last?["PlaybackPositionTicks"] as? Int, 27_000_000_000)
    XCTAssertEqual(bodies.last?["Played"] as? Bool, false)

    let beforeExit = PlaybackURLProtocol.stub.requests().count
    coordinator.endCurrentSession()
    await reporter.waitForQueued()
    let finish = PlaybackURLProtocol.stub.requests().dropFirst(beforeExit)
    let stopped = try XCTUnwrap(finish.last { $0.url.path == "/Sessions/Playing/Stopped" })
    let stopBody = try XCTUnwrap(JSONSerialization.jsonObject(with: stopped.body) as? [String: Any])
    XCTAssertEqual(stopBody["MediaSourceId"] as? String, "cut")
    XCTAssertEqual(stopBody["PositionTicks"] as? Int, 0, "首帧前停止仍上报短剪辑的位置")
    let userDataPosts = finish
      .filter { $0.method == "POST" && $0.url.path == "/Users/u-admin/Items/e1/UserData" }
      .compactMap { try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any] }
    XCTAssertFalse(userDataPosts.isEmpty)
    XCTAssertEqual(userDataPosts.last?["PlaybackPositionTicks"] as? Int, 27_000_000_000, "短剪辑首帧前退出不能把正片续播点清零")
    XCTAssertEqual(userDataPosts.last?["Played"] as? Bool, false)

    // 短剪辑首帧前直接切回正片时，应恢复正片原来的 2700 秒续播点，不能被短剪辑的 0 盖掉。
    let returnSession = try await startEpisodeSession(coordinator, playbackInfo: playbackInfo)
    PlaybackURLProtocol.stub.configure {
      $0.items["lan.playback-tests.local|e1"] =
        #"{"Id":"e1","Type":"Episode","SeriesId":"s1","UserData":{"Played":false,"PlayCount":1}}"#
    }
    returnSession.itemDidLoadForTesting()
    returnSession.handleCurrent(.positionConfirmed(2700, isPlaying: true))
    coordinator.switchItem(to: "e1", mediaSourceID: "cut", startPosition: 2700, in: returnSession)
    await coordinator.switchTaskForTesting?.value
    returnSession.itemDidLoadForTesting()
    coordinator.switchItem(to: "e1", mediaSourceID: "main", startPosition: 0, in: returnSession)
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(returnSession.mediaSource.id, "main")
    XCTAssertEqual(returnSession.startSeconds, 2700)
    coordinator.endCurrentSession()
    await reporter.waitForQueued()

    // 反向对照：短剪辑真正确认播出后退出，照常保存短剪辑进度。
    let confirmedSession = try await startEpisodeSession(coordinator, playbackInfo: playbackInfo)
    PlaybackURLProtocol.stub.configure {
      $0.items["lan.playback-tests.local|e1"] =
        #"{"Id":"e1","Type":"Episode","SeriesId":"s1","UserData":{"Played":false,"PlayCount":1}}"#
    }
    confirmedSession.itemDidLoadForTesting()
    confirmedSession.handleCurrent(.positionConfirmed(2700, isPlaying: true))
    coordinator.switchItem(to: "e1", mediaSourceID: "cut", startPosition: 2700, in: confirmedSession)
    await coordinator.switchTaskForTesting?.value
    confirmedSession.itemDidLoadForTesting()
    confirmedSession.handleCurrent(.positionConfirmed(120, isPlaying: true))
    coordinator.endCurrentSession()
    await reporter.waitForQueued()
    let afterConfirmed = PlaybackURLProtocol.stub.requests()
      .filter { $0.method == "POST" && $0.url.path == "/Users/u-admin/Items/e1/UserData" }
      .compactMap { try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any] }
    XCTAssertEqual(afterConfirmed.last?["PlaybackPositionTicks"] as? Int, 1_200_000_000)
    XCTAssertEqual(versions.preference(for: .init(server: "emby", itemID: "e1")), .remembered("cut"))
  }

  func testManualVersionPersistsOnlyAfterMainPlaybackAndFallsBackWhenUnavailable() async throws {
    let service = makeService()
    let store = PlaybackVersionStore(profile: service.profileKey)
    store.clear()
    defer { store.clear() }
    let file = ServerFileRef(server: "emby", itemID: "m1")
    let target = PlaybackTarget.serverItem(serverName: file.server, itemID: file.itemID)
    let versions = #"""
      {"MediaSources":[
        {"Id":"iso","Container":"iso","RunTimeTicks":72000000000},
        {"Id":"mkv","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"extra","Container":"mkv","Name":"花絮","RunTimeTicks":900000000}]}
      """#
    configureMovie(playbackInfo: versions)
    let coordinator = makeCoordinator(service)
    func open(_ id: String) async throws -> PlaybackSession {
      let before = PlaybackURLProtocol.stub.requests().count
      await run(coordinator, target)
      let session = try XCTUnwrap(coordinator.session)
      XCTAssertEqual(session.mediaSource.id, id)
      let requests = PlaybackURLProtocol.stub.requests().dropFirst(before)
      XCTAssertEqual(requests.filter { $0.url.path == "/Items/m1/PlaybackInfo" }.count, 1)
      session.itemDidLoadForTesting()
      return session
    }
    func close() async {
      coordinator.endCurrentSession()
      await coordinator.reporterForTesting.waitForQueued()
    }
    func select(_ id: String, in session: PlaybackSession) async {
      coordinator.switchItem(to: file.itemID, mediaSourceID: id, startPosition: 120, in: session)
      await coordinator.switchTaskForTesting?.value
      XCTAssertEqual(session.mediaSource.id, id)
      session.itemDidLoadForTesting()
    }

    let first = try await open("iso")
    first.handleCurrent(.positionConfirmed(120, isPlaying: true))
    XCTAssertEqual(store.preference(for: file), .automatic, "自动选原盘不写记忆")
    await select("mkv", in: first)
    first.handleCurrent(.tracksConfirmed(nil))
    XCTAssertEqual(store.preference(for: file), .automatic, "选轨确认不等于已经出画")
    first.handleCurrent(.positionConfirmed(121, isPlaying: true))
    XCTAssertEqual(store.preference(for: file), .remembered("mkv"))
    await select("extra", in: first)
    first.handleCurrent(.positionConfirmed(5, isPlaying: true))
    await close()
    XCTAssertEqual(store.preference(for: file), .remembered("mkv"))

    let second = try await open("mkv")
    XCTAssertEqual(second.streamURL?.lastPathComponent, "stream.mkv")
    await select("iso", in: second)
    await close()
    XCTAssertEqual(store.preference(for: file), .remembered("mkv"), "新版本首帧前退出保留原选择")

    configureMovie(playbackInfo: #"{"MediaSources":[{"Id":"iso","Container":"iso"}]}"#)
    _ = try await open("iso")
    await close()
    configureMovie(playbackInfo: versions)
    for transient in [
      PlaybackFailure(kind: "sourceOpenFailed", underlyingDomain: NSURLErrorDomain, underlyingCode: NSURLErrorTimedOut, message: "timeout"),
      PlaybackFailure(kind: "sourceRefused", underlyingCode: 401, message: "auth"),
      PlaybackFailure(kind: "sourceRefused", underlyingCode: 500, message: "server"),
      PlaybackFailure(kind: "sourceRefused", underlyingCode: 502, message: "proxy"),
      PlaybackFailure(kind: "sourceRefused", underlyingCode: 503, message: "busy"),
      PlaybackFailure(kind: "sourceRateLimited", underlyingCode: 429, message: "limit"),
      PlaybackFailure(kind: "audioSessionFailed", message: "audio"),
    ] {
      let retriable = try await open("mkv")
      retriable.handleCurrent(.failed(transient))
      if PlaybackFailureMessage.firstFrameRecovery(for: transient) == .switchVersion {
        try await waitUntil { retriable.mediaSource.id != "mkv" }
      } else {
        try await waitUntil { coordinator.failure != nil }
      }
      await close()
      XCTAssertEqual(
        store.preference(for: file), .remembered("mkv"), "临时网络、鉴权、服务端 5xx 或设备错误不应清除手动选版记忆")
    }
    for code in [404, 410] {
      store.remember("mkv", for: file)
      let failed = try await open("mkv")
      failed.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: code, message: "gone")))
      try await waitUntil { failed.mediaSource.id != "mkv" }
      await close()
      XCTAssertEqual(store.preference(for: file), .automatic, "确认片源已不存在时下次恢复自动选版（\(code)）")
    }
    _ = try await open("iso")
    await close()
  }

  /// 记住的版本首帧前遇到临时故障：保留记忆并改播下一版本；设备类失败不换版，照旧提示退出。
  func testRememberedVersionTransientFailureKeepsMemoryAndSwitchesVersion() async throws {
    let service = makeService()
    let store = PlaybackVersionStore(profile: service.profileKey)
    store.clear()
    defer { store.clear() }
    let file = ServerFileRef(server: "emby", itemID: "e1")
    let info = #"""
      {"MediaSources":[{"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"alt","Container":"mp4","RunTimeTicks":72000000000}]}
      """#
    let coordinator = makeCoordinator(service)

    store.remember("main", for: file)
    let transient = try await startEpisodeSession(coordinator, playbackInfo: info)
    XCTAssertEqual(transient.mediaSource.id, "main", "按记忆选中")
    transient.itemDidLoadForTesting()
    let serverError = PlaybackFailure(kind: "sourceRefused", underlyingCode: 500, message: "server")
    transient.handleCurrent(.failed(serverError))
    try await waitUntil { transient.mediaSource.id == "alt" }
    XCTAssertNil(coordinator.failure, "换到下一版本成功时不退出")
    XCTAssertEqual(store.preference(for: file), .remembered("main"))
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()

    // 设备空间不足这类问题换版本也没用：不换版，记忆照常保留。
    coordinator.failure = nil
    let device = try await startEpisodeSession(coordinator, playbackInfo: info)
    device.itemDidLoadForTesting()
    let storage = PlaybackFailure(kind: "storageExhausted", message: "disk full")
    device.handleCurrent(.failed(storage))
    XCTAssertEqual(
      coordinator.failure?.message, PlaybackFailureMessage.message(for: storage, source: device.mediaSource),
      "设备类失败照旧提示退出")
    XCTAssertEqual(device.mediaSource.id, "main", "设备类失败不换版")
    XCTAssertEqual(store.preference(for: file), .remembered("main"))

    // 只剩一个版本：不再尝试换版，直接按失败原因提示；记忆照常保留。
    coordinator.failure = nil
    let single = try await startEpisodeSession(
      coordinator, playbackInfo: #"{"MediaSources":[{"Id":"main","Container":"mkv","RunTimeTicks":72000000000}]}"#)
    XCTAssertEqual(single.playback.stream.versionPreference, .remembered("main"), "仍按记忆起播")
    single.itemDidLoadForTesting()
    single.handleCurrent(.failed(serverError))
    try await waitUntil { coordinator.failure != nil }
    XCTAssertEqual(
      coordinator.failure?.message, PlaybackFailureMessage.message(for: serverError, source: single.mediaSource),
      "只有一个版本时直接说明原因")
    XCTAssertEqual(store.preference(for: file), .remembered("main"))
  }

  /// 首帧前换版不能清掉续播点：被换掉的版本只上报停止、不写回，新版本从原位置起播。
  func testVersionFallbackBeforeFirstFrameKeepsResumePointAndStartsThere() async throws {
    let coordinator = makeCoordinator(makeService())
    let info = #"""
      {"PlaySessionId":"ps","MediaSources":[
        {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"alt","Container":"mp4","RunTimeTicks":72000000000}]}
      """#
    let item = #"{"Id":"e1","Type":"Episode","Name":"一","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":1,"UserData":{"Played":false,"PlaybackPositionTicks":27000000000}}"#
    let session = try await startEpisodeSession(coordinator, playbackInfo: info, itemJSON: item)
    XCTAssertEqual(session.startSeconds, 2700)
    session.itemDidLoadForTesting()
    let before = PlaybackURLProtocol.stub.requests().count
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "server")))
    try await waitUntil { session.mediaSource.id == "alt" }

    XCTAssertEqual(session.startSeconds, 2700, "换上的版本从原来的续播点起播")
    XCTAssertEqual(session.watchProgress(at: 0).positionSeconds, 2700, "换版不能把续播点清零")
    XCTAssertFalse(session.watchProgress(at: 0).completed, "首帧前换版不能判成已看完")
    await coordinator.reporterForTesting.waitForQueued()
    let firstWriteBack = PlaybackURLProtocol.stub.requests().dropFirst(before)
      .filter { $0.method == "POST" && $0.url.path == "/Users/u-admin/Items/e1/UserData" }
      .compactMap { try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any] }
    XCTAssertTrue(
      firstWriteBack.isEmpty, "被换掉的版本不写回观看进度：\(requestPaths(after: before))")

    session.itemDidLoadForTesting()
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
    let finalWriteBack = PlaybackURLProtocol.stub.requests()
      .filter { $0.method == "POST" && $0.url.path == "/Users/u-admin/Items/e1/UserData" }
      .compactMap { try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any] }
    XCTAssertEqual(finalWriteBack.last?["PlaybackPositionTicks"] as? Int, 27_000_000_000)
    XCTAssertEqual(finalWriteBack.last?["Played"] as? Bool, false)
  }

  /// 三个版本逐个失败：每个只试一次，最后按总数报告，没有跳转深链时仍用失败提示胶囊。
  func testVersionFallbackTriesEachVersionOnceAndReportsAllFailed() async throws {
    PlaybackURLProtocol.stub.configure { $0.mediaServerPlay = nil }
    let coordinator = makeCoordinator(makeService())
    let info = #"""
      {"PlaySessionId":"ps","MediaSources":[
        {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"alt1","Container":"mp4","RunTimeTicks":72000000000},
        {"Id":"alt2","Container":"mkv","RunTimeTicks":72000000000}]}
      """#
    let session = try await startEpisodeSession(coordinator, playbackInfo: info)
    session.itemDidLoadForTesting()
    let failure = PlaybackFailure(kind: "sourceRefused", underlyingCode: 500, message: "server")
    session.handleCurrent(.failed(failure))
    try await waitUntil { session.mediaSource.id == "alt1" }
    session.itemDidLoadForTesting()
    session.handleCurrent(.failed(failure))
    try await waitUntil { session.mediaSource.id == "alt2" }
    session.itemDidLoadForTesting()
    session.handleCurrent(.failed(failure))
    try await waitUntil { coordinator.failure != nil }

    XCTAssertEqual(coordinator.failure?.message, "已尝试全部 3 个版本，都无法播放")
    XCTAssertNil(coordinator.failure?.libraryAppURL, "没有可用的跳转深链时仍用提示胶囊")
    XCTAssertNil(coordinator.session)
    XCTAssertEqual(
      PlaybackURLProtocol.stub.requests().filter {
        $0.method == "POST" && $0.url.path == "/Items/e1/PlaybackInfo"
      }.count, 3, "首次和两次换版各准备一次；最后一个版本失败后已经没候选，不再多发一次请求")
  }

  /// 首帧前自动换版只试正片；明确标为花絮的版本不能被自动换上，仍留在菜单里手选。
  func testVersionFallbackDoesNotAutoPlayMarkedExtra() async throws {
    PlaybackURLProtocol.stub.configure { $0.mediaServerPlay = nil }
    let coordinator = makeCoordinator(makeService())
    let info = #"""
      {"PlaySessionId":"ps","MediaSources":[
        {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"extra","Name":"Extras","Container":"iso"}]}
      """#
    let session = try await startEpisodeSession(coordinator, playbackInfo: info)
    XCTAssertEqual(session.mediaSource.id, "main")
    session.itemDidLoadForTesting()
    let failure = PlaybackFailure(kind: "sourceRefused", underlyingCode: 500, message: "server")
    session.handleCurrent(.failed(failure))
    try await waitUntil { coordinator.failure != nil }

    XCTAssertEqual(session.mediaSource.id, "main", "不自动换到花絮版本")
    XCTAssertEqual(coordinator.failure?.message, PlaybackFailureMessage.message(for: failure, source: session.mediaSource))
  }

  func testFallbackKeepsShortDiscRoleAfterLongestVersionFails() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
      {"MediaSources":[
        {"Id":"long","Container":"mkv","RunTimeTicks":108000000000},
        {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"disc","Name":"DISC2","Container":"iso","RunTimeTicks":42000000000}]}
      """#)
    XCTAssertEqual(session.mediaSource.id, "long")
    session.itemDidLoadForTesting()
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "")))
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.mediaSource.id, "main", "70 分钟的短盘不能因 180 分钟版失败而获得原盘优先")
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 自动换版不清除续播点：首选版本按自己的片长判成「已看完」从 0 起播时，
  /// 换到更长的版本要回到服务器记录的原始续播位置，失败的那个版本也不写回观看进度。
  func testVersionFallbackKeepsOriginalResumePointForLongerVersion() async throws {
    PlaybackURLProtocol.stub.configure { $0.mediaServerPlay = nil }
    let coordinator = makeCoordinator(makeService())
    let info = #"""
      {"PlaySessionId":"ps","MediaSources":[
        {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"alt","Container":"mkv","RunTimeTicks":108000000000}]}
      """#
    let item = #"""
      {"Id":"e1","Type":"Episode","Name":"一","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":1,
       "UserData":{"Played":false,"PlaybackPositionTicks":69000000000}}
      """#
    let session = try await startEpisodeSession(coordinator, playbackInfo: info, itemJSON: item)
    XCTAssertEqual(session.startSeconds, 0, "首选版本 120 分钟，第 115 分钟算已看完，从 0 起播")

    session.itemDidLoadForTesting()
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "server")))
    // 准备下一个版本期间退后台：失败版本也不能把它的 0 写回。
    session.saveProgress()
    try await waitUntil { session.mediaSource.id == "alt" }

    XCTAssertEqual(
      session.startSeconds, 6900, "换到 180 分钟的版本要回到原始续播点，不被 120 分钟版的判断带偏")
    await coordinator.reporterForTesting.waitForQueued()
    let writes = PlaybackURLProtocol.stub.requests()
      .filter { $0.method == "POST" && $0.url.path == "/Users/u-admin/Items/e1/UserData" }
      .compactMap { try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any] }
    XCTAssertTrue(writes.isEmpty, "被换掉的版本不写回观看进度，不覆盖服务器上的续播点")
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 反向换版：首选 180 分钟版从 6900 秒续播，失败后换到 120 分钟版要按新版本片长重新判，从头播。
  func testVersionFallbackToShorterVersionAppliesResumeRuleAgain() async throws {
    PlaybackURLProtocol.stub.configure { $0.mediaServerPlay = nil }
    let coordinator = makeCoordinator(makeService())
    let info = #"""
      {"PlaySessionId":"ps","MediaSources":[
        {"Id":"main","Container":"mkv","RunTimeTicks":108000000000},
        {"Id":"alt","Container":"mkv","RunTimeTicks":72000000000}]}
      """#
    let item = #"""
      {"Id":"e1","Type":"Episode","Name":"一","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":1,
       "UserData":{"Played":false,"PlaybackPositionTicks":69000000000}}
      """#
    let session = try await startEpisodeSession(coordinator, playbackInfo: info, itemJSON: item)
    XCTAssertEqual(session.startSeconds, 6900, "180 分钟版的第 115 分钟还没看完，接着播")

    session.itemDidLoadForTesting()
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "server")))
    try await waitUntil { session.mediaSource.id == "alt" }

    XCTAssertEqual(session.startSeconds, 0, "120 分钟版的第 115 分钟已过 90%，换过来要从头播")
    session.itemDidLoadForTesting()
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "server")))
    try await waitUntil { coordinator.failure != nil }
    await coordinator.reporterForTesting.waitForQueued()
    let requests = PlaybackURLProtocol.stub.requests()
    let stops = try requests.filter { $0.url.path.hasSuffix("/Playing/Stopped") }.map {
      try XCTUnwrap(JSONSerialization.jsonObject(with: $0.body) as? [String: Any])
    }
    XCTAssertEqual(stops.compactMap { $0["MediaSourceId"] as? String }, ["main", "alt"])
    XCTAssertEqual(stops.compactMap { $0["PositionTicks"] as? Int }, [69000000000, 0])
    XCTAssertFalse(requests.contains { $0.url.path.hasSuffix("/UserData") })
  }

  /// 自动换版到片长未知的版本：引擎晚到的片长也要按首次起播的续播规则重新核对，不能从已看完的位置继续播。
  func testVersionFallbackChecksLateDurationWithResumeRule() async throws {
    PlaybackURLProtocol.stub.configure { $0.mediaServerPlay = nil }
    let coordinator = makeCoordinator(makeService())
    let info = #"""
      {"PlaySessionId":"ps","MediaSources":[
        {"Id":"main","Container":"mkv","RunTimeTicks":108000000000},
        {"Id":"alt","Container":"mkv"}]}
      """#
    let item = #"""
      {"Id":"e1","Type":"Episode","Name":"一","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":1,
       "UserData":{"Played":false,"PlaybackPositionTicks":69000000000}}
      """#
    let session = try await startEpisodeSession(coordinator, playbackInfo: info, itemJSON: item)
    let engine = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: engine.signals)
    session.usePlayerForTesting(player)
    XCTAssertEqual(session.startSeconds, 6900)
    session.itemDidLoadForTesting()

    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "server")))
    try await waitUntil { session.mediaSource.id == "alt" }
    XCTAssertEqual(session.startSeconds, 6900, "新版本片长还没报出来，先按原续播点起播")
    session.start()
    XCTAssertEqual(player.loadedStartTime, 6900)
    player.setAudioTracksForTesting([
      PlayerTrack(id: 1, language: "en", codec: "aac"), PlayerTrack(id: 2, language: "ja", codec: "aac"),
    ], selected: 1)
    session.handleCurrent(.failed(.init(kind: "audioBridgeProducedNoOutput", message: "")))
    XCTAssertEqual(player.loadedPreferences?.audioSourceStreamIndex, 2)

    player.settleLoadForTesting(duration: 7200)
    session.handleCurrent(.updated)

    XCTAssertNil(player.loadedStartTime)
    XCTAssertEqual(player.loadedPreferences?.audioSourceStreamIndex, 2, "校正起播点时不能又选回失败的音轨")
    XCTAssertEqual(session.startSeconds, 0, "晚到的 120 分钟片长说明第 115 分钟已看完，要回到开头")
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testExitDuringPendingFallbackOnlyReportsStop() async throws {
    let coordinator = makeCoordinator(makeService())
    let info = #"""
      {"PlaySessionId":"ps","MediaSources":[{"Id":"main","Container":"mkv"},{"Id":"alt","Container":"mp4"}]}
      """#
    let item = #"{"Id":"e1","Type":"Episode","SeriesId":"s1","UserData":{"PlaybackPositionTicks":27000000000}}"#
    let session = try await startEpisodeSession(coordinator, playbackInfo: info, itemJSON: item)
    session.itemDidLoadForTesting()
    await coordinator.reporterForTesting.waitForQueued()
    let before = PlaybackURLProtocol.stub.requests().count
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure { $0.playbackInfoGate = gate }
    defer { gate.signal() }
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "")))
    try await waitUntil { self.requestPaths(after: before).contains("POST /Items/e1/PlaybackInfo") }
    coordinator.saveProgressForBackground()
    await coordinator.reporterForTesting.waitForQueued()
    XCTAssertEqual(requestPaths(after: before), ["POST /Items/e1/PlaybackInfo"])
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
    XCTAssertEqual(requestPaths(after: before), ["POST /Items/e1/PlaybackInfo", "POST /Sessions/Playing/Stopped"])
    XCTAssertEqual(session.mediaSource.id, "main")
  }

  func testVersionFallbackDoesNotBorrowFailedVersionDurationForLongerFile() async throws {
    PlaybackURLProtocol.stub.configure { $0.mediaServerPlay = nil }
    let coordinator = makeCoordinator(makeService())
    let info = #"""
      {"PlaySessionId":"ps","MediaSources":[
        {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"alt","Container":"mkv"}]}
      """#
    let item = #"""
      {"Id":"e1","Type":"Episode","Name":"一","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":1,
       "RunTimeTicks":72000000000,"UserData":{"Played":false,"PlaybackPositionTicks":69000000000}}
      """#
    let session = try await startEpisodeSession(coordinator, playbackInfo: info, itemJSON: item)
    let engine = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: engine.signals)
    session.usePlayerForTesting(player)
    defer { coordinator.endCurrentSession() }
    XCTAssertEqual(session.startSeconds, 0)
    session.itemDidLoadForTesting()
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "server")))
    try await waitUntil { session.mediaSource.id == "alt" }
    session.start()
    XCTAssertEqual(player.loadedStartTime, 6900, "备用文件没有自己的片长，不能借用失败版本的片长")
    player.settleLoadForTesting(duration: 10800)
    session.handleCurrent(.updated)
    XCTAssertEqual(session.startSeconds, 6900)
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testEpisodeFallbackAndAutomaticChoicesLeaveSeriesFeaturesIntact() async throws {
    let service = makeService()
    let store = PlaybackVersionStore(profile: service.profileKey)
    store.clear()
    defer { store.clear() }
    let coordinator = makeCoordinator(service)
    let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
      {"MediaSources":[
        {"Id":"default","Name":"一 - 普通版","Container":"mkv","RunTimeTicks":24000000000},
        {"Id":"chosen","Name":"一 - 4K","Container":"mkv","RunTimeTicks":24000000000,
         "MediaStreams":[{"Type":"Video","Width":3840,"ExtendedVideoType":"Hdr10"}]},
        {"Id":"extra","Name":"一 - 花絮","Container":"mkv","RunTimeTicks":900000000}]}
      """#)
    let next = ServerFileRef(server: "emby", itemID: "e2")
    let series = try XCTUnwrap(TrackMemoryStore.Identity(item: session.item, server: next.server, workTMDBID: nil))
    func inherited() -> PlaybackVersionPolicy.Preference {
      store.preference(for: next, series: series, in: session.mediaSources)
    }
    func select(_ id: String) async {
      coordinator.switchItem(to: "e1", mediaSourceID: id, in: session)
      await coordinator.switchTaskForTesting?.value
      XCTAssertEqual(session.mediaSource.id, id)
      session.itemDidLoadForTesting()
    }
    session.itemDidLoadForTesting()
    session.handleCurrent(.positionConfirmed(2, isPlaying: true))
    XCTAssertEqual(inherited(), .automatic)
    await select("chosen")
    XCTAssertEqual(inherited(), .automatic, "版本加载完成还不算确认播放")
    session.handleCurrent(.positionConfirmed(3, isPlaying: true))
    XCTAssertEqual(inherited(), .remembered("chosen"))
    await select("extra")
    session.handleCurrent(.positionConfirmed(4, isPlaying: true))
    XCTAssertEqual(inherited(), .remembered("chosen"))
    await select("default")

    PlaybackURLProtocol.stub.configure {
      $0.playbackInfoByItem["\(Self.lan)|e2"] = #"""
        {"MediaSources":[
          {"Id":"normal","Name":"二 - 普通版","Container":"mkv"},
          {"Id":"hdr","Name":"二 - 高码率","Container":"mkv",
           "MediaStreams":[{"Type":"Video","Width":4096,"ExtendedVideoType":"Hdr10"}]}]}
        """#
    }
    coordinator.switchItem(to: "e2", in: session)
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.mediaSource.id, "hdr", "上一次手选未出画就换集，仍按已确认的 4K HDR10 偏好匹配")
    session.itemDidLoadForTesting()
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 404, message: "gone")))
    try await waitUntil { session.mediaSource.id == "normal" }
    session.itemDidLoadForTesting()
    session.handleCurrent(.positionConfirmed(6, isPlaying: true))
    XCTAssertEqual(store.preference(for: next), .automatic)
    XCTAssertEqual(inherited(), .remembered("hdr"), "单集失败和自动换版都不能改整剧偏好")
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()

    PlaybackURLProtocol.stub.configure {
      $0.playbackInfoByItem["\(Self.lan)|e2"] = #"""
        {"MediaSources":[{"Id":"normal","Name":"二 - 普通版","Container":"mkv"},
                         {"Id":"hd","Name":"二 - 720p","Container":"mkv"}]}
        """#
    }
    await run(coordinator, .serverItem(serverName: next.server, itemID: next.itemID))
    let unmatched = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(unmatched.mediaSource.id, "normal")
    unmatched.itemDidLoadForTesting()
    unmatched.handleCurrent(.positionConfirmed(7, isPlaying: true))
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
    PlaybackURLProtocol.stub.configure {
      $0.playbackInfoByItem["\(Self.lan)|e2"] = #"""
        {"MediaSources":[{"Id":"normal","Name":"二 - 普通版","Container":"mkv"},
                         {"Id":"replacement","Name":"二 - 4K","Container":"mkv"}]}
        """#
    }
    await run(coordinator, .serverItem(serverName: next.server, itemID: next.itemID))
    XCTAssertEqual(coordinator.session?.mediaSource.id, "replacement", "无匹配时自动选版不覆盖偏好")
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 换集后自动换版只能用这一集自己的续播点，不能沿用上一集的。
  func testVersionFallbackAfterEpisodeChangeUsesNewEpisodeResumePoint() async throws {
    PlaybackURLProtocol.stub.configure { $0.mediaServerPlay = nil }
    let coordinator = makeCoordinator(makeService())
    let info = #"""
      {"PlaySessionId":"ps","MediaSources":[
        {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"alt","Container":"mkv","RunTimeTicks":108000000000}]}
      """#
    let item = #"""
      {"Id":"e1","Type":"Episode","Name":"一","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":1,
       "UserData":{"Played":false,"PlaybackPositionTicks":18000000000}}
      """#
    let session = try await startEpisodeSession(coordinator, playbackInfo: info, itemJSON: item)
    XCTAssertEqual(session.startSeconds, 1800)
    session.itemDidLoadForTesting()

    coordinator.switchItem(to: "e2", in: session)
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.mediaSource.id, "main")
    session.itemDidLoadForTesting()
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "server")))
    try await waitUntil { session.mediaSource.id == "alt" }

    XCTAssertEqual(session.startSeconds, 0, "第 2 集没有续播点，不能沿用第 1 集的 1800 秒")
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 记忆里的花絮原盘（没探测到片长，角色仍是 regular）起播失败时，仍要试另一个可播正片版本。
  func testRememberedExtraVersionFallsBackToPlayableFeature() async throws {
    PlaybackURLProtocol.stub.configure { $0.mediaServerPlay = nil }
    let service = makeService()
    let store = PlaybackVersionStore(profile: service.profileKey)
    store.clear()
    defer { store.clear() }
    let file = ServerFileRef(server: "emby", itemID: "e1")
    store.remember("extras", for: file)
    let coordinator = makeCoordinator(service)
    let info = #"""
      {"PlaySessionId":"ps","MediaSources":[
        {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"extras","Name":"Extras","Container":"mkv"}]}
      """#
    let session = try await startEpisodeSession(coordinator, playbackInfo: info)
    XCTAssertEqual(session.mediaSource.id, "extras", "记忆优先，先播这张没探测片长的花絮")

    session.itemDidLoadForTesting()
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "server")))
    try await waitUntil { session.mediaSource.id == "main" }

    XCTAssertNil(coordinator.failure, "还有没试过的可播正片版本，不能直接说全部失败")
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 全部失败时只有详情页「跳转媒体库」的判断也能给出深链才弹 alert；只有一个版本时正文直接用失败原因。
  func testVersionFallbackAlertUsesLibraryJumpAndSingleVersionReason() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServerPlay =
        #"{"success":true,"data":{"url":"http://emby.local/web/index.html#!/item?id=e1&serverId=srv","item_id":"e1","server_id":"srv","server_type":"emby"}}"#
    }
    let twoVersions = #"""
      {"PlaySessionId":"ps","MediaSources":[
        {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"alt","Container":"mp4","RunTimeTicks":72000000000}]}
      """#
    let oneVersion = #"""
      {"PlaySessionId":"ps","MediaSources":[
        {"Id":"main","Container":"mkv","RunTimeTicks":72000000000}]}
      """#
    let failure = PlaybackFailure(kind: "sourceRefused", underlyingCode: 500, message: "server")

    let multiCoordinator = makeCoordinator(makeService())
    let multi = try await startEpisodeSession(multiCoordinator, playbackInfo: twoVersions)
    multi.itemDidLoadForTesting()
    multi.handleCurrent(.failed(failure))
    try await waitUntil { multi.mediaSource.id == "alt" }
    multi.itemDidLoadForTesting()
    multi.handleCurrent(.failed(failure))
    try await waitUntil { multiCoordinator.failure?.libraryAppURL != nil }
    XCTAssertTrue(PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/mediaserver/play/e1") })
    XCTAssertEqual(multiCoordinator.failure?.message, "已尝试全部 2 个版本，都无法播放")
    XCTAssertEqual(
      multiCoordinator.failure?.libraryAppURL?.absoluteString,
      "emby://items?serverId=srv&itemId=e1")

    let singleCoordinator = makeCoordinator(makeService())
    let single = try await startEpisodeSession(singleCoordinator, playbackInfo: oneVersion)
    single.itemDidLoadForTesting()
    single.handleCurrent(.failed(failure))
    try await waitUntil { singleCoordinator.failure?.libraryAppURL != nil }
    XCTAssertEqual(
      singleCoordinator.failure?.message,
      PlaybackFailureMessage.message(for: failure, source: single.mediaSource),
      "只有一个版本时直接用失败原因")
  }

  func testVersionFailureRejectsAnotherEmbysLinkForSameNumberWithoutProbingAgain() async throws {
    let service = makeService()
    let coordinator = makeCoordinator(service)
    let a = "a.playback-tests.local"
    let b = "b.playback-tests.local"
    let item = #"{"Id":"123","Type":"Movie","Name":"正片"}"#
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "A", host: a)),\(Self.embyServer(name: "B", host: b))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["\(a)|123": item, "\(b)|123": item]
      $0.publicSystemInfo = [a: #"{"Id":"server-a"}"#, b: #"{"Id":"server-b"}"#]
      $0.playbackInfo = Self.playbackInfo(container: "mkv")
      $0.mediaServerPlay = #"{"success":true,"data":{"item_id":"123","server_id":"server-a"}}"#
    }
    await run(coordinator, .serverItem(serverName: "B", itemID: "123"))
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.connection.serverID, "server-b")
    let probes = PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/System/Info/Public") }
    XCTAssertEqual(probes.map(\.url.host), [b])
    let ambiguous = await service.resolveMediaServerAppURL(serverName: "B", itemID: "123")
    XCTAssertEqual(ambiguous, .noItemLink, "仅有配置名不能证明同号条目归属")
    let interrupted = await service.resolveMediaServerAppURL(
      serverName: session.connection.serverName, itemID: session.item.id, serverID: session.connection.serverID)
    XCTAssertEqual(interrupted, .noItemLink)
    session.itemDidLoadForTesting()
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "")))
    try await waitUntil { coordinator.failure != nil }
    let failure = try XCTUnwrap(coordinator.failure)
    XCTAssertNil(failure.libraryAppURL)
    XCTAssertEqual(failure.message, PlaybackFailureMessage.sourceRefused)
    XCTAssertNil(coordinator.session)
    XCTAssertEqual(PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/System/Info/Public") }.count, 1)
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testEmbyLibraryLinkChecksItemAndServerIncludingURLFallback() async throws {
    let service = makeService()
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "A", host: Self.lan)),\(Self.embyServer(name: "B", host: "b.playback-tests.local"))]"
    }
    for (data, allowed) in [
      (#"{"item_id":"123","server_id":"server-b"}"#, true),
      (#"{"url":"https://b.playback-tests.local/web/index.html#!/item?id=123&serverId=server-b"}"#, true),
      (#"{"item_id":"123","url":"https://b.playback-tests.local/web/index.html#!/item?id=123&serverId=server-a"}"#, false),
      (#"{"item_id":"123"}"#, false),
      (#"{"item_id":"456","server_id":"server-b"}"#, false),
    ] {
      PlaybackURLProtocol.stub.configure { $0.mediaServerPlay = #"{"success":true,"data":\#(data)}"# }
      let result = await service.resolveMediaServerAppURL(serverName: "B", itemID: "123", serverID: "server-b")
      if allowed {
        XCTAssertEqual(result.url?.absoluteString, "emby://items?serverId=server-b&itemId=123")
      } else {
        XCTAssertEqual(result, .noItemLink)
      }
    }
  }

  /// 管理员但服务器类型不支持跳转：和详情页一样给不出深链，播放失败只能走提示胶囊。
  func testAdminOnUnsupportedServerUsesFailureToast() async {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        #"[{"name":"Jellyfin","type":"jellyfin","enabled":true,"config":{"host":"http://127.0.0.1:1","apikey":"key"}}]"#
    }
    let service = makeService()
    let result = await service.resolveMediaServerAppURL(serverName: "Jellyfin", itemID: "e1")
    XCTAssertEqual(result, .unsupportedServer)
    let presentation = PlaybackFailureMessage.versionFailurePresentation(
      reason: "媒体服务器拒绝提供片源，请检查服务器状态",
      attemptedCount: 2, libraryAppURL: result.url)
    XCTAssertNil(presentation.libraryAppURL)
    XCTAssertEqual(presentation.message, "已尝试全部 2 个版本，都无法播放")

    let nonAdmin = makeService(superUser: false)
    let nonAdminResult = await nonAdmin.resolveMediaServerAppURL(serverName: "Jellyfin", itemID: "e1")
    XCTAssertEqual(nonAdminResult, .unavailable, "非管理员不弹 alert，只留提示胶囊")
    let nonAdminPresentation = PlaybackFailureMessage.versionFailurePresentation(
      reason: "媒体服务器拒绝提供片源，请检查服务器状态",
      attemptedCount: 1, libraryAppURL: nonAdminResult.url)
    XCTAssertNil(nonAdminPresentation.libraryAppURL)
    XCTAssertEqual(nonAdminPresentation.message, "媒体服务器拒绝提供片源，请检查服务器状态")
  }

  func testNewPlayCancelsPreviousLibraryFailureWhileResolving() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSession(coordinator)
    let link = DispatchSemaphore(value: 0)
    let item = DispatchSemaphore(value: 0)
    defer { link.signal(); item.signal() }
    PlaybackURLProtocol.stub.configure {
      $0.mediaServerPlay =
        #"{"success":true,"data":{"url":"http://emby.local/web/index.html#!/item?id=e1&serverId=srv","item_id":"e1","server_id":"srv","server_type":"emby"}}"#
      $0.mediaServerPlayGate = link
    }
    session.itemDidLoadForTesting()
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "")))
    try await waitUntil { PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/mediaserver/play/e1") } }
    let old = try XCTUnwrap(coordinator.versionFailureTaskForTesting)
    PlaybackURLProtocol.stub.configure { $0.itemGate = item }
    coordinator.play(.serverItem(serverName: "emby", itemID: "e2"))
    XCTAssertTrue(coordinator.isResolving)
    link.signal()
    await old.value
    XCTAssertTrue(coordinator.isResolving)
    XCTAssertNil(coordinator.failure)
    item.signal()
    await coordinator.resolveTaskForTesting?.value
    XCTAssertEqual(coordinator.session?.item.id, "e2")
    XCTAssertNil(coordinator.failure)
    coordinator.endCurrentSession()
  }

  func testOldFileFailureCannotSupersedeUserEpisodeSwitch() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
      {"MediaSources":[{"Id":"main","Container":"mkv"},{"Id":"alt","Container":"mp4"}]}
      """#)
    session.itemDidLoadForTesting()
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.itemGate = gate }
    let before = PlaybackURLProtocol.stub.requests().count
    coordinator.switchItem(to: "e2", in: session)
    try await waitUntil { self.requestPaths(after: before).contains("GET /Users/u-admin/Items/e2") }
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "")))
    gate.signal()
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.item.id, "e2")
    XCTAssertNil(coordinator.failure)
    XCTAssertFalse(requestPaths(after: before).contains("POST /Items/e1/PlaybackInfo"))
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testPlayingFileFailureWaitsForRequestedEpisodeAndKeepsConfirmedProgress() async throws {
    for nextFails in [false, true] {
      let coordinator = makeCoordinator(makeService())
      let session = try await startEpisodeSession(coordinator, itemJSON: #"""
        {"Id":"e1","Type":"Episode","SeriesId":"s1","RunTimeTicks":72000000000,"UserData":{"Played":false}}
        """#)
      let (screen, engine) = partScreen(coordinator, session)
      try await engine.waitUntilEngineTakesOver(screen.enginePlayer)
      engine.finishReading(chapters: [])
      engine.hasFirstFrame = true
      session.handleCurrent(.positionConfirmed(83, isPlaying: true))
      let gate = DispatchSemaphore(value: 0)
      defer { gate.signal() }
      PlaybackURLProtocol.stub.configure {
        $0.playbackInfoGate = gate
        if nextFails { $0.playbackInfo = #"{"ErrorCode":"NotAllowed","MediaSources":[]}"# }
      }
      let before = PlaybackURLProtocol.stub.requests().count
      screen.playNewItem(intent: PlaybackIntent(item: BaseItemDto(id: "e2")))
      try await waitUntil { self.requestPaths(after: before).contains("POST /Items/e2/PlaybackInfo") }
      session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "")))
      XCTAssertTrue(coordinator.session === session)
      XCTAssertNil(coordinator.failure)
      session.handleCurrent(.positionConfirmed(0, isPlaying: true))
      XCTAssertNil(screen.interruptionMessage, "先等用户已发起的换集")
      PlaybackURLProtocol.stub.configure { $0.playbackInfoGate = nil }
      gate.signal()
      await coordinator.switchTaskForTesting?.value
      if nextFails {
        XCTAssertTrue(coordinator.session === session)
        XCTAssertEqual(session.interruption?.position, 83, "换集失败仍可重试播放中断的原集")
        XCTAssertEqual(screen.interruptionMessage, PlaybackFailureMessage.sourceRefused)
        XCTAssertNil(coordinator.failure)
      } else {
        XCTAssertEqual(coordinator.session?.item.id, "e2")
        XCTAssertNil(screen.interruptionMessage)
        XCTAssertNil(session.interruption)
        XCTAssertNil(coordinator.failure)
      }
      screen.stop()
      await coordinator.reporterForTesting.waitForQueued()
      let saved = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/e1/UserData")
      XCTAssertEqual(saved["PlaybackPositionTicks"] as? Int, 830000000)
    }
  }

  func testChainedManualSwitchReturnsToLastVersionWithAFrame() async throws {
    for middlePlayed in [false, true] {
      let coordinator = makeCoordinator(makeService())
      let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
        {"MediaSources":[{"Id":"a","Container":"mkv"},{"Id":"b","Container":"mp4"},{"Id":"c","Container":"mkv"}]}
        """#)
      XCTAssertEqual(session.mediaSource.id, "a")
      session.itemDidLoadForTesting()
      session.handleCurrent(.positionConfirmed(80, isPlaying: true))
      for id in ["b", "c"] {
        coordinator.switchItem(to: "e1", mediaSourceID: id, startPosition: 80, in: session)
        await coordinator.switchTaskForTesting?.value
        XCTAssertEqual(session.mediaSource.id, id)
        session.itemDidLoadForTesting()
        if id == "b", middlePlayed { session.handleCurrent(.positionConfirmed(99, isPlaying: true)) }
      }
      session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "")))
      await coordinator.switchTaskForTesting?.value
      XCTAssertEqual(session.mediaSource.id, middlePlayed ? "b" : "a")
      XCTAssertEqual(session.startSeconds, middlePlayed ? 99 : 80)
      XCTAssertNil(coordinator.failure)
      coordinator.endCurrentSession()
      await coordinator.reporterForTesting.waitForQueued()
    }
  }

  /// 网络、鉴权、限流、证书和设备类失败不换版本，仍按原来的失败提示退出。
  func testNonSwitchableFirstFrameFailuresDoNotChangeVersion() async throws {
    let failures = [
      PlaybackFailure(kind: "sourceOpenFailed", underlyingDomain: NSURLErrorDomain, underlyingCode: -1004, message: ""),
      PlaybackFailure(kind: "sourceRefused", underlyingCode: 401, message: ""),
      PlaybackFailure(kind: "sourceRefused", underlyingCode: 403, message: ""),
      PlaybackFailure(kind: "sourceRateLimited", underlyingCode: 429, message: ""),
      PlaybackFailure(kind: "sourceCertificateRejected", message: ""),
      PlaybackFailure(kind: "audioSessionFailed", message: ""),
      PlaybackFailure(kind: "storageExhausted", message: ""),
      PlaybackFailure(kind: "reloadFailed", message: ""),
      PlaybackFailure(kind: "audioTrackSwitchFailed", message: ""),
      PlaybackFailure(kind: PlaybackFailureMessage.initializationKind, message: ""),
    ]
    let info = #"""
      {"PlaySessionId":"ps","MediaSources":[
        {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"alt","Container":"mp4","RunTimeTicks":72000000000}]}
      """#
    for failure in failures {
      let coordinator = makeCoordinator(makeService())
      let session = try await startEpisodeSession(coordinator, playbackInfo: info)
      session.itemDidLoadForTesting()
      session.handleCurrent(.failed(failure))
      try await waitUntil { coordinator.failure != nil }
      XCTAssertEqual(session.mediaSource.id, "main", "\(failure.kind ?? "nil") 不应换版")
      XCTAssertNil(coordinator.session)
    }
  }

  /// 出画面后的失败留在播放器，等待用户选择。
  func testPostFirstFrameFailureDoesNotSwitchVersion() async throws {
    let coordinator = makeCoordinator(makeService())
    let info = #"""
      {"PlaySessionId":"ps","MediaSources":[
        {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"alt","Container":"mp4","RunTimeTicks":72000000000}]}
      """#
    let session = try await startEpisodeSession(coordinator, playbackInfo: info)
    let engine = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: engine.signals)
    session.usePlayerForTesting(player)
    session.itemDidLoadForTesting()
    engine.hasFirstFrame = true
    XCTAssertTrue(player.hasFirstFrame)
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "")))

    XCTAssertEqual(session.mediaSource.id, "main", "出画面后不换版")
    XCTAssertEqual(session.interruption?.message, PlaybackFailureMessage.sourceRefused)
    XCTAssertTrue(coordinator.session === session)
    XCTAssertNil(coordinator.failure)
    XCTAssertNil(coordinator.switchTaskForTesting)
    coordinator.endCurrentSession()
    XCTAssertNil(coordinator.session)
  }

  func testInterruptedPlaybackReopensSameFileAtExactTimeWithNewSessionAndTrackSettings() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSessionWithUserData(coordinator)
    let (screen, engine) = partScreen(coordinator, session)
    defer { screen.stop() }
    let player = screen.enginePlayer
    try await engine.waitUntilEngineTakesOver(player)
    engine.finishReading(chapters: [])
    try await waitUntil { screen.canSeek && player.loadReturnedAt != nil }
    let generation = player.generation
    engine.activeAudioTrackIndex = 5
    screen.playbackItem?.audioOffset = .milliseconds(250)
    screen.playbackItem?.subtitleOffset = .milliseconds(-500)
    screen.rate = 1.5
    player.clockDidChange(23.5, status: .playing, hasFirstFrame: true, isSeeking: false, isBuffering: false)
    engine.pause()
    try await waitUntil { screen.playbackRequestStatus == .paused }
    engine.activeAudioTrackIndex = nil
    engine.publishTransport(.error("模拟网络中断"))
    try await waitUntil { screen.state == .error }
    XCTAssertFalse(screen.canSeek)
    XCTAssertTrue(screen.alternativeVersions.isEmpty)
    XCTAssertNil(screen.startupCover)
    XCTAssertNotNil(screen.interruptionMessage)
    session.saveProgress()
    screen.handlePlayerEvent(.statusChanged(.ended), generation: generation)
    XCTAssertFalse(screen.isStopped)
    await coordinator.reporterForTesting.waitForQueued()
    let oldStop = try lastPlaybackRequestBody(path: "/Sessions/Playing/Stopped")
    XCTAssertEqual(oldStop["PlaySessionId"] as? String, "ps1")
    let saved = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/e1/UserData")
    XCTAssertEqual(saved["PlaybackPositionTicks"] as? Int, 235_000_000)
    PlaybackURLProtocol.stub.configure {
      $0.playbackInfo = Self.playbackInfo(container: "mkv").replacingOccurrences(of: "ps1", with: "ps2")
    }
    screen.retryPlayback()
    screen.retryPlayback()
    await coordinator.switchTaskForTesting?.value
    XCTAssertNotNil(screen.interruptionMessage)
    XCTAssertEqual(screen.state, .loadingItem)
    XCTAssertEqual(session.playback.stream.playSessionID, "ps2")
    XCTAssertEqual(player.generation, generation + 1)
    XCTAssertEqual(player.loadedStartTime, 23.5)
    XCTAssertEqual(player.loadedPreferences?.audioSourceStreamIndex, 5)
    XCTAssertEqual(screen.playbackItem?.audioOffset, .milliseconds(250))
    XCTAssertEqual(screen.playbackItem?.subtitleOffset, .milliseconds(-500))
    XCTAssertEqual(screen.rate, 1.5)
    try await engine.waitUntilEngineTakesOver(player)
    XCTAssertEqual(engine.requestedAutoplay, false)
    engine.becomeReadyPaused()
    try await waitUntil { player.loadReturnedAt != nil }
    XCTAssertEqual(player.subtitles.delay, -0.5)
    XCTAssertNotNil(screen.interruptionMessage, "暂停载入就绪还不能揭开面板")
    screen.retryPlayback()
    XCTAssertNil(coordinator.switchTaskForTesting)
    session.handle(.failed(.init(kind: "vodSourceFailed", message: "")), generation: generation)
    XCTAssertNil(session.interruption, "旧回调不应打断新会话")
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
    let requests = PlaybackURLProtocol.stub.requests()
    XCTAssertEqual(requests.filter { $0.url.path.hasSuffix("/PlaybackInfo") }.count, 2)
    XCTAssertEqual(requests.filter { $0.url.path.hasSuffix("/Stopped") }.count, 2)
    XCTAssertEqual(requests.filter { $0.url.path.hasSuffix("/UserData") && $0.method == "POST" }.count, 1)
  }

  func testInterruptedPausedPlaybackKeepsThePanelUntilNewFrameAndSavesOriginalPosition() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSessionWithUserData(coordinator)
    let (screen, engine) = partScreen(coordinator, session)
    let player = screen.enginePlayer
    try await engine.waitUntilEngineTakesOver(player)
    engine.finishReading(chapters: [])
    engine.hasFirstFrame = true
    player.clockDidChange(305, status: .playing, hasFirstFrame: true, isSeeking: false, isBuffering: false)
    engine.pause()
    try await waitUntil { screen.playbackRequestStatus == .paused }
    let generation = player.generation
    session.handleCurrent(.failed(.init(kind: "vodSourceFailed", message: "")))
    let message = try XCTUnwrap(screen.interruptionMessage)
    screen.retryPlayback()
    await coordinator.switchTaskForTesting?.value
    try await engine.waitUntilEngineTakesOver(player)
    engine.hasFirstFrame = false
    engine.becomeReadyPaused()
    try await waitUntil { player.loadReturnedAt != nil && player.isPlaybackReady }
    screen.handlePlayerEvent(.positionConfirmed(306, isPlaying: true), generation: generation)
    XCTAssertEqual(screen.interruptionMessage, message)
    XCTAssertEqual(screen.state, .loadingItem)
    XCTAssertFalse(screen.canControlPlayback)
    engine.hasFirstFrame = true
    try await waitUntil { screen.interruptionMessage == nil && screen.canControlPlayback }
    XCTAssertEqual(screen.playbackRequestStatus, .paused)
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
    let saved = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/e1/UserData")
    XCTAssertEqual(saved["PlaybackPositionTicks"] as? Int, 3_050_000_000)
  }

  func testInterruptedPlaybackUsesMeasuredDurationWhenServerRuntimeIsStale() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
      {"MediaSources":[{"Id":"main","Container":"mkv","RunTimeTicks":36000000000}]}
      """#)
    let (screen, engine) = partScreen(coordinator, session)
    defer { screen.stop() }
    let player = screen.enginePlayer
    try await engine.waitUntilEngineTakesOver(player)
    engine.duration = 5400
    engine.finishReading(chapters: [])
    try await waitUntil { player.settledDuration == 5400 }
    session.handleCurrent(.positionConfirmed(4000, isPlaying: true))
    session.handleCurrent(.failed(.init(kind: "vodSourceFailed", message: "")))
    screen.retryPlayback()
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(player.loadedStartTime, 4000)
    let generation = player.generation
    try await engine.waitUntilEngineTakesOver(player)
    engine.duration = 5400
    engine.finishReading(chapters: [])
    try await waitUntil { player.settledDuration == 5400 }
    XCTAssertEqual(player.generation, generation)
    session.handleCurrent(.positionConfirmed(4001, isPlaying: true))
    XCTAssertEqual(session.watchProgress(at: 4001).durationSeconds, 5400)
    XCTAssertFalse(session.watchProgress(at: 4001).completed)

    // 同一个地址换成了更短的文件时，等引擎确认越界才回到开头。
    session.handleCurrent(.failed(.init(kind: "vodSourceFailed", message: "")))
    screen.retryPlayback()
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(player.loadedStartTime, 4001)
    try await engine.waitUntilEngineTakesOver(player)
    let reopened = player.generation
    engine.duration = 3500
    engine.finishReading(chapters: [])
    try await waitUntil { player.generation != reopened }
    XCTAssertNil(player.loadedStartTime)
    XCTAssertEqual(session.watchProgress(at: 0).positionSeconds, 4001)
  }

  func testInterruptedPlaybackKeepsCreditsRuleAcrossRepeatedRetries() async throws {
    for saved: Int64 in [1800, 5800] {
      configureMovieWithCredits(resumeAt: saved)
      let coordinator = makeCoordinator(makeService())
      await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
      let session = try XCTUnwrap(coordinator.session)
      let (screen, engine) = partScreen(coordinator, session)
      for position in [5800.0, 5805.0] {
        try await engine.waitUntilEngineTakesOver(screen.enginePlayer)
        engine.finishReading(chapters: [])
        session.handleCurrent(.positionConfirmed(position, isPlaying: true))
        session.handleCurrent(.failed(.init(kind: "vodSourceFailed", message: "")))
        XCTAssertEqual(session.interruption?.progress?.completed, saved == 1800)
        screen.retryPlayback()
        await coordinator.switchTaskForTesting?.value
        XCTAssertEqual(screen.enginePlayer.loadedStartTime, position)
      }
      session.handleCurrent(.positionConfirmed(5810, isPlaying: true))
      screen.stop()
      await coordinator.reporterForTesting.waitForQueued()
      let data = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/m1/UserData")
      XCTAssertEqual(data["Played"] as? Bool, saved == 1800)
      XCTAssertEqual(data["PlaybackPositionTicks"] as? Int64, saved == 1800 ? 0 : 58_100_000_000)
    }
  }

  func testInterruptedPlaybackRetriesDiscExtraWithoutLosingItsPositionOrReportingItAsMain() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
      {"PlaySessionId":"initial","MediaSources":[{"Id":"disc","Container":"iso","RunTimeTicks":72000000000}]}
      """#)
    let (screen, engine) = partScreen(coordinator, session)
    let player = screen.enginePlayer
    try await engine.waitUntilEngineTakesOver(player)
    engine.discTitles = [.init(id: 0, durationSeconds: 7200), .init(id: 1, durationSeconds: 300)]
    engine.selectedDiscTitleID = 0
    engine.finishReading(chapters: [])
    try await waitUntil { screen.canControlPlayback }
    session.handleCurrent(.positionConfirmed(2700, isPlaying: true))
    screen.selectDiscTitle(1)
    try await engine.waitUntilEngineTakesOver(player)
    engine.selectedDiscTitleID = 1
    engine.finishReading(chapters: [])
    // 同盘重载保留正片的 loadReturnedAt，等副标题完成本轮选轨才会接收新时钟。
    try await waitUntil { player.isPlaybackReady && player.reportedTracks.subtitle == -1 }
    player.clockDidChange(87, status: .playing, hasFirstFrame: true, isSeeking: false, isBuffering: false)
    for id in ["second", "third"] {
      session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "")))
      XCTAssertEqual(session.interruption?.position, 87)
      PlaybackURLProtocol.stub.configure {
        $0.playbackInfo = #"{"PlaySessionId":"\#(id)","MediaSources":[{"Id":"disc","Container":"iso","RunTimeTicks":72000000000}]}"#
      }
      screen.retryPlayback()
      await coordinator.switchTaskForTesting?.value
      XCTAssertEqual(player.loadedPayload?.discTitle, .id(1))
      XCTAssertEqual(player.loadedStartTime, 87)
      try await engine.waitUntilEngineTakesOver(player)
    }
    engine.discTitles = [.init(id: 0, durationSeconds: 7200), .init(id: 1, durationSeconds: 300)]
    engine.selectedDiscTitleID = 1
    engine.finishReading(chapters: [])
    engine.hasFirstFrame = true
    try await waitUntil { screen.canControlPlayback }
    session.handleCurrent(.positionConfirmed(95, isPlaying: true))
    screen.selectDiscTitle(0)
    XCTAssertEqual(player.loadedStartTime, 2700)
    try await engine.waitUntilEngineTakesOver(player)
    engine.selectedDiscTitleID = 0
    engine.finishReading(chapters: [])
    session.handleCurrent(.positionConfirmed(2701, isPlaying: true))
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
    for id in ["second", "third"] {
      var events: [String] = []
      for request in PlaybackURLProtocol.stub.requests() where request.url.path.hasPrefix("/Sessions/Playing") {
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: request.body) as? [String: Any])
        guard body["PlaySessionId"] as? String == id else { continue }
        events.append(request.url.path)
        XCTAssertGreaterThanOrEqual(try XCTUnwrap(body["PositionTicks"] as? Int64), 27_000_000_000)
      }
      XCTAssertEqual(events.first, "/Sessions/Playing")
      XCTAssertEqual(events.last, "/Sessions/Playing/Stopped")
      XCTAssertEqual(events.filter { $0 == "/Sessions/Playing" }.count, 1)
    }
  }

  func testInterruptedPlaybackRequiresExplicitRetryAfterPreparationOrFirstFrameFailure() async throws {
    let service = makeService()
    let store = PlaybackVersionStore(profile: service.profileKey)
    defer { store.clear() }
    let coordinator = makeCoordinator(service)
    let info = #"""
      {"PlaySessionId":"ps","MediaSources":[
        {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"alt","Name":"备用","Container":"mp4","RunTimeTicks":72000000000},
        {"Id":"extra","Name":"花絮","Container":"mkv","RunTimeTicks":9000000000}]}
      """#
    let session = try await startEpisodeSession(coordinator, playbackInfo: info)
    let (screen, engine) = partScreen(coordinator, session)
    defer { screen.stop() }
    try await engine.waitUntilEngineTakesOver(screen.enginePlayer)
    engine.finishReading(chapters: [])
    let failure = PlaybackFailure(kind: "sourceRefused", underlyingCode: 500, message: "")
    session.handleCurrent(.positionConfirmed(95, isPlaying: true))
    session.handleCurrent(.failed(failure))
    XCTAssertEqual(screen.alternativeVersions.compactMap(\.id), ["alt"])
    screen.retryPlayback(versionID: "extra")
    XCTAssertNil(coordinator.switchTaskForTesting)
    PlaybackURLProtocol.stub.configure {
      $0.playbackInfo = #"{"MediaSources":[{"Id":"alt","Container":"mp4"}]}"#
    }
    screen.retryPlayback()
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(screen.state, .error)
    XCTAssertEqual(session.mediaSource.id, "main", "原文件消失也不能擅自改播")
    XCTAssertNotEqual(screen.interruptionMessage, PlaybackFailureMessage.sourceRefused)
    PlaybackURLProtocol.stub.configure { $0.playbackInfo = info }
    let previousMessage = try XCTUnwrap(screen.interruptionMessage)
    screen.retryPlayback()
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(screen.interruptionMessage, previousMessage)
    XCTAssertEqual(screen.state, .loadingItem)
    session.handleCurrent(.failed(failure))
    XCTAssertEqual(screen.interruptionMessage, PlaybackFailureMessage.sourceRefused)
    XCTAssertEqual(screen.state, .error)
    XCTAssertEqual(session.interruption?.position, 95)
    XCTAssertNil(coordinator.switchTaskForTesting)
    XCTAssertTrue(coordinator.session === session)
    screen.retryPlayback(versionID: "alt")
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.mediaSource.id, "alt")
    XCTAssertEqual(screen.enginePlayer.loadedStartTime, 95)
    let file = ServerFileRef(server: "emby", itemID: "e1")
    XCTAssertEqual(store.preference(for: file), .automatic)
    XCTAssertEqual(screen.state, .loadingItem)
    XCTAssertNotNil(screen.interruptionMessage)
    screen.enginePlayer.clockDidChange(96, status: .playing, hasFirstFrame: true, isSeeking: false, isBuffering: false)
    XCTAssertEqual(store.preference(for: file), .remembered("alt"))
    XCTAssertNil(coordinator.failure)
    XCTAssertNil(screen.interruptionMessage)
    session.handleCurrent(.failed(failure))
    XCTAssertEqual(session.playback.versionSource.id, "alt", "已出画后中断应当重试新版本")
    XCTAssertEqual(session.interruption?.position, 96)
    XCTAssertEqual(screen.interruptionMessage, PlaybackFailureMessage.sourceRefused)
  }

  func testInterruptedPlaybackRestartsOnlyTheCurrentAdditionalPart() async throws {
    configureMultipart(firstPlayed: true, secondSeconds: 75)
    let coordinator = makeCoordinator(makeService())
    let (screen, _) = try await readyPartScreen(coordinator)
    let session = screen.session
    session.handleCurrent(.positionConfirmed(88, isPlaying: true))
    session.handleCurrent(.seekStarted)
    session.handleCurrent(.seekLanded(110))
    session.handleCurrent(.failed(.init(kind: "vodSourceFailed", message: "")))
    XCTAssertEqual(screen.state, .error)
    XCTAssertTrue(screen.alternativeVersions.isEmpty, "不能把第一段当成其他版本")
    screen.retryPlayback()
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.playback.stream.item.id, "cd2")
    XCTAssertEqual(session.playback.versionSource.id, "src-cd1")
    XCTAssertEqual(screen.playbackItem?.selectedPartID, "cd2")
    XCTAssertEqual(screen.enginePlayer.loadedStartTime, 110)
    session.handleCurrent(.positionConfirmed(111, isPlaying: true))
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
    let requests = PlaybackURLProtocol.stub.requests()
    XCTAssertEqual(requests.filter { $0.url.path.hasSuffix("/PlaybackInfo") }.map(\.url.path),
      ["/Items/m1/PlaybackInfo", "/Items/cd2/PlaybackInfo", "/Items/cd2/PlaybackInfo"])
    XCTAssertFalse(requests.contains { $0.url.path.hasSuffix("/m1/UserData") })
    let saved = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/cd2/UserData")
    XCTAssertEqual(saved["PlaybackPositionTicks"] as? Int, 880_000_000, "跳转后未播满三秒，不能写回片尾预览")
  }

  func testInterruptedPlaybackBeforeFirstClockDoesNotOverwriteHistoryWithZero() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSession(coordinator, itemJSON: #"""
      {"Id":"e1","Type":"Episode","SeriesId":"s1","RunTimeTicks":72000000000,"UserData":{"PlaybackPositionTicks":420000000}}
      """#)
    let (screen, engine) = partScreen(coordinator, session)
    try await engine.waitUntilEngineTakesOver(screen.enginePlayer)
    engine.hasFirstFrame = true
    XCTAssertEqual(session.startSeconds, 0, "历史进度不足一分钟")
    session.handleCurrent(.failed(.init(kind: "vodSourceFailed", message: "")))
    XCTAssertEqual(screen.state, .error)
    session.saveProgress()
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
    XCTAssertFalse(requestPaths(after: 0).contains("POST /Users/u-admin/Items/e1/UserData"))
    XCTAssertTrue(requestPaths(after: 0).contains("POST /Sessions/Playing/Stopped"))
  }

  /// 中断点超过短版全长，连续改选时能区分沿用中断位置和误用短版起点。
  private func interruptedVersionScreen(_ coordinator: PlaybackCoordinator) async throws -> (MediaSession, EngineSignalsStandIn) {
    let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
      {"PlaySessionId":"original","MediaSources":[
       {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
       {"Id":"short","Container":"mkv","RunTimeTicks":2400000000},
       {"Id":"alt","Name":"备用版","Container":"mp4","RunTimeTicks":72000000000}]}
      """#, itemJSON: #"{"Id":"e1","Type":"Episode","SeriesId":"s1","UserData":{"PlayCount":1}}"#)
    let (screen, engine) = partScreen(coordinator, session)
    let player = screen.enginePlayer
    try await engine.waitUntilEngineTakesOver(player)
    engine.finishReading(chapters: [])
    engine.hasFirstFrame = true
    try await waitUntil { screen.canSeek && player.loadReturnedAt != nil }
    engine.activeAudioTrackIndex = 5
    screen.playbackItem?.audioOffset = .milliseconds(250)
    screen.playbackItem?.subtitleOffset = .milliseconds(-500)
    player.clockDidChange(305, status: .playing, hasFirstFrame: true, isSeeking: false, isBuffering: false)
    engine.pause()
    try await waitUntil { screen.playbackRequestStatus == .paused }
    session.handleCurrent(.failed(.init(kind: "vodSourceFailed", message: "")))
    XCTAssertEqual(screen.state, .error)
    XCTAssertEqual(session.interruption?.position, 305)
    return (screen, engine)
  }

  func testInterruptionNewVersionSupersedesDelayedPlaybackInfoAndIgnoresDuplicateChoice() async throws {
    let coordinator = makeCoordinator(makeService())
    let (screen, engine) = try await interruptedVersionScreen(coordinator)
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal(); gate.signal(); screen.stop() }
    let before = PlaybackURLProtocol.stub.requests().count
    let info = "POST /Items/e1/PlaybackInfo"
    PlaybackURLProtocol.stub.configure { $0.playbackInfoGate = gate }
    screen.retryPlayback()
    let retry = try XCTUnwrap(coordinator.switchTaskForTesting)
    try await waitUntil { self.requestPaths(after: before).filter { $0 == info }.count == 1 }
    screen.retryPlayback()
    screen.retryPlayback(versionID: "unknown")
    XCTAssertFalse(retry.isCancelled)
    screen.retryPlayback(versionID: "short")
    XCTAssertTrue(retry.isCancelled)
    let short = try XCTUnwrap(coordinator.switchTaskForTesting)
    try await waitUntil { self.requestPaths(after: before).filter { $0 == info }.count == 2 }
    XCTAssertEqual(screen.interruptionAction, .version("short"))
    XCTAssertEqual(screen.alternativeVersions.compactMap(\.id), ["main", "alt"])
    screen.retryPlayback(versionID: "short")
    XCTAssertFalse(short.isCancelled)
    PlaybackURLProtocol.stub.configure { $0.playbackInfoGate = nil }
    screen.retryPlayback(versionID: "alt")
    XCTAssertTrue(short.isCancelled)
    await coordinator.switchTaskForTesting?.value
    let player = screen.enginePlayer
    try await engine.waitUntilEngineTakesOver(player)
    let generation = player.generation
    gate.signal()
    gate.signal()
    await retry.value
    await short.value
    XCTAssertEqual(player.generation, generation)
    XCTAssertEqual(screen.session.mediaSource.id, "alt")
    XCTAssertEqual(player.loadedStartTime, 305)
    XCTAssertEqual(engine.requestedAutoplay, false)
    XCTAssertEqual(screen.interruptionAction, .version("alt"))
    XCTAssertNotNil(screen.interruptionMessage)
    engine.becomeReadyPaused()
    engine.hasFirstFrame = true
    try await waitUntil { screen.interruptionMessage == nil }
    XCTAssertNil(screen.interruptionAction)
    XCTAssertEqual(screen.playbackRequestStatus, .paused)
    XCTAssertEqual(self.requestPaths(after: before).filter { $0 == info }.count, 3)
  }

  func testInterruptionSwitchDuringEngineOpenKeepsOriginalPositionAndRejectsOldCallbacks() async throws {
    let service = makeService()
    let store = PlaybackVersionStore(profile: service.profileKey)
    defer { store.clear() }
    let file = ServerFileRef(server: "emby", itemID: "e1")
    let coordinator = makeCoordinator(service)
    let (screen, engine) = try await interruptedVersionScreen(coordinator)
    let player = screen.enginePlayer
    let session = screen.session
    screen.retryPlayback()
    await coordinator.switchTaskForTesting?.value
    try await engine.waitUntilEngineTakesOver(player)
    let retry = player.generation
    screen.retryPlayback(versionID: "short")
    XCTAssertGreaterThan(player.generation, retry, "不用等下一个版本的取流请求完成才停止旧载入")
    await coordinator.switchTaskForTesting?.value
    try await engine.waitUntilEngineTakesOver(player)
    XCTAssertEqual(session.mediaSource.id, "short")
    XCTAssertEqual(session.startSeconds, 0)
    let short = player.generation
    screen.retryPlayback(versionID: "alt")
    await coordinator.switchTaskForTesting?.value
    try await engine.waitUntilEngineTakesOver(player)
    XCTAssertEqual(session.mediaSource.id, "alt")
    XCTAssertEqual(player.loadedStartTime, 305)
    XCTAssertEqual(engine.requestedAutoplay, false)
    for old in [retry, short] {
      session.handle(.failed(.init(kind: "sourceRefused", message: "")), generation: old)
      session.handle(.positionConfirmed(1, isPlaying: true), generation: old)
      screen.handlePlayerEvent(.positionConfirmed(1, isPlaying: true), generation: old)
      screen.handlePlayerEvent(.statusChanged(.ended), generation: old)
    }
    XCTAssertEqual(screen.state, .loadingItem)
    XCTAssertNotNil(screen.interruptionMessage)
    XCTAssertEqual(store.preference(for: file), .automatic)
    await coordinator.reporterForTesting.waitForQueued()
    let paths = requestPaths(after: 0)
    XCTAssertEqual(paths.filter { $0 == "POST /Sessions/Playing/Stopped" }.count, 3)
    XCTAssertEqual(paths.filter { $0 == "POST /Users/u-admin/Items/e1/UserData" }.count, 1)
    let saved = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/e1/UserData")
    XCTAssertEqual(saved["PlaybackPositionTicks"] as? Int, 3_050_000_000)
    engine.becomeReadyPaused()
    engine.hasFirstFrame = true
    try await waitUntil { screen.canControlPlayback }
    player.clockDidChange(305, status: .paused, hasFirstFrame: true, isSeeking: false, isBuffering: false)
    XCTAssertEqual(store.preference(for: file), .remembered("alt"))
    XCTAssertNil(screen.interruptionMessage)
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
  }

  private func interruptedPartLoadingAlternate(_ coordinator: PlaybackCoordinator) async throws -> MediaSession {
    configureMultipart(firstPlayed: true, secondSeconds: 75)
    configureAlternateParts("m1", secondPlayed: false)
    PlaybackURLProtocol.stub.configure {
      $0.additionalParts["\(Self.lan)|version-b"] = Self.embyEpisodes(
        #"{"Id":"b-2","Type":"Video","RunTimeTicks":18000000000,"UserData":{"PlaybackPositionTicks":640000000}}"#)
    }
    let (screen, engine) = try await readyPartScreen(coordinator)
    let session = screen.session
    XCTAssertEqual(session.playback.stream.item.id, "cd2")
    session.handleCurrent(.positionConfirmed(88, isPlaying: true))
    session.handleCurrent(.failed(.init(kind: "vodSourceFailed", message: "")))
    screen.retryPlayback(versionID: "alt")
    await coordinator.switchTaskForTesting?.value
    try await engine.waitUntilEngineTakesOver(screen.enginePlayer)
    XCTAssertEqual(session.playback.stream.item.id, "b-2")
    XCTAssertEqual(screen.enginePlayer.loadedStartTime, 64)
    XCTAssertEqual(screen.interruptedItem?.selectedPartID, "cd2")
    XCTAssertEqual(screen.alternativeVersions.compactMap(\.id), ["main"])
    return screen
  }

  func testInterruptionVersionFailureBeforeFirstFrameKeepsOriginalPartAndRetryTarget() async throws {
    let coordinator = makeCoordinator(makeService())
    let screen = try await interruptedPartLoadingAlternate(coordinator)
    let session = screen.session
    let panel = PlaybackInterruptionView(mediaSession: screen)
    let hint = panel.resumeHint
    let original = try XCTUnwrap(screen.interruptedItem)
    let failedLoad = screen.enginePlayer.generation
    session.handleCurrent(.failed(.init(kind: "dolbyVisionRequiresHardware", message: "engine detail")))
    XCTAssertEqual(screen.state, .error)
    XCTAssertNil(screen.interruptionAction)
    XCTAssertNil(coordinator.switchTaskForTesting, "换版失败留在面板等待选择")
    XCTAssertEqual(screen.interruptionMessage, "「中字」无法播放：该片源为杜比视界格式，这台设备无法硬件解码")
    XCTAssertEqual(session.playback.versionSource.id, "main")
    XCTAssertEqual(session.playback.stream.item.id, "cd2")
    XCTAssertTrue(screen.playbackItem === original)
    XCTAssertEqual(screen.alternativeVersions.compactMap(\.id), ["alt"])
    XCTAssertEqual(session.interruption?.position, 88)
    XCTAssertEqual(panel.resumeHint, hint)
    screen.retryPlayback()
    await coordinator.switchTaskForTesting?.value
    screen.handlePlayerEvent(.positionConfirmed(65, isPlaying: true), generation: failedLoad)
    XCTAssertEqual(screen.interruptionAction, .retry)
    XCTAssertEqual(session.playback.stream.item.id, "cd2")
    XCTAssertEqual(screen.enginePlayer.loadedStartTime, 88)
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
    let paths = requestPaths(after: 0)
    XCTAssertEqual(paths.filter { $0 == "POST /Sessions/Playing/Stopped" }.count, 3)
    XCTAssertFalse(paths.contains("POST /Users/u-admin/Items/b-2/UserData"))
    XCTAssertEqual(paths.filter { $0 == "POST /Users/u-admin/Items/cd2/UserData" }.count, 1)
  }

  func testInterruptionSelectingOriginalDuringVersionLoadRestoresInterruptedPart() async throws {
    let coordinator = makeCoordinator(makeService())
    let screen = try await interruptedPartLoadingAlternate(coordinator)
    let session = screen.session
    let elapsed = screen.interruptionElapsed
    screen.retryPlayback(versionID: "main")
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(screen.interruptionAction, .retry)
    XCTAssertEqual(session.playback.stream.item.id, "cd2")
    XCTAssertEqual(screen.enginePlayer.loadedStartTime, 88)
    XCTAssertEqual(screen.interruptionElapsed, elapsed)
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
    let paths = requestPaths(after: 0)
    XCTAssertFalse(paths.contains("POST /Users/u-admin/Items/b-2/UserData"))
    XCTAssertEqual(paths.filter { $0 == "POST /Users/u-admin/Items/cd2/UserData" }.count, 1)
  }

  func testInterruptionFailedReplacementCanRetryOriginalWithTrackSettings() async throws {
    let coordinator = makeCoordinator(makeService())
    let (screen, engine) = try await interruptedVersionScreen(coordinator)
    let player = screen.enginePlayer
    screen.retryPlayback(versionID: "short")
    await coordinator.switchTaskForTesting?.value
    try await engine.waitUntilEngineTakesOver(player)
    PlaybackURLProtocol.stub.configure { $0.playbackInfo = #"{"MediaSources":[{"Id":"main","Container":"mkv"}]}"# }
    screen.retryPlayback(versionID: "alt")
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(screen.state, .error)
    XCTAssertEqual(screen.interruptionMessage, "「备用版」无法播放：所选版本已不可用，请重新选择版本")
    XCTAssertEqual(screen.session.mediaSource.id, "main")
    XCTAssertEqual(screen.session.interruption?.position, 305)
    XCTAssertEqual(screen.interruptionElapsed, .seconds(305))
    XCTAssertNil(screen.interruptionAction)
    screen.retryPlayback()
    await coordinator.switchTaskForTesting?.value
    try await engine.waitUntilEngineTakesOver(player)
    XCTAssertEqual(player.loadedStartTime, 305)
    XCTAssertEqual(player.loadedPreferences?.audioSourceStreamIndex, 5)
    XCTAssertEqual(screen.playbackItem?.audioOffset, .milliseconds(250))
    XCTAssertEqual(screen.playbackItem?.subtitleOffset, .milliseconds(-500))
    XCTAssertEqual(engine.requestedAutoplay, false)
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testInterruptionOpenLibraryCancelsRequestAndEngineAndAllowsRetryAfterRejection() async throws {
    let coordinator = makeCoordinator(makeService())
    let (screen, engine) = try await interruptedVersionScreen(coordinator)
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal(); screen.stop() }
    let library = try XCTUnwrap(URL(string: "emby://items?serverId=srv&itemId=e1"))
    let before = PlaybackURLProtocol.stub.requests().count
    PlaybackURLProtocol.stub.configure { $0.playbackInfoGate = gate }
    screen.retryPlayback()
    let retry = try XCTUnwrap(coordinator.switchTaskForTesting)
    try await waitUntil { self.requestPaths(after: before).contains("POST /Items/e1/PlaybackInfo") }
    var opened: [URL] = []
    screen.openLibrary(library, using: OpenURLAction { url in opened.append(url); return .discarded })
    try await waitUntil { screen.interruptionMessage == MediaLibraryAppLink.openFailureMessage }
    XCTAssertTrue(retry.isCancelled)
    gate.signal()
    await retry.value
    XCTAssertEqual(screen.state, .error)
    XCTAssertEqual(screen.session.interruption?.position, 305)
    PlaybackURLProtocol.stub.configure { $0.playbackInfoGate = nil }
    screen.retryPlayback(versionID: "short")
    await coordinator.switchTaskForTesting?.value
    try await engine.waitUntilEngineTakesOver(screen.enginePlayer)
    let generation = screen.enginePlayer.generation
    screen.openLibrary(library, using: OpenURLAction { url in opened.append(url); return .handled })
    try await waitUntil { screen.isStopped }
    XCTAssertEqual(opened, [library, library])
    XCTAssertGreaterThan(screen.enginePlayer.generation, generation)
    XCTAssertNil(coordinator.session)
    await coordinator.reporterForTesting.waitForQueued()
    let paths = requestPaths(after: 0)
    XCTAssertEqual(paths.filter { $0 == "POST /Sessions/Playing/Stopped" }.count, 2)
    XCTAssertEqual(paths.filter { $0 == "POST /Users/u-admin/Items/e1/UserData" }.count, 1)
  }

  func testInterruptedPlaybackExitCancelsPendingRestart() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSessionWithUserData(coordinator)
    let (screen, _) = partScreen(coordinator, session)
    session.handleCurrent(.positionConfirmed(183, isPlaying: true))
    session.handleCurrent(.failed(.init(kind: "vodSourceFailed", message: "")))
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.playbackInfoGate = gate }
    let before = PlaybackURLProtocol.stub.requests().count
    screen.retryPlayback()
    let task = try XCTUnwrap(coordinator.switchTaskForTesting)
    try await waitUntil { self.requestPaths(after: before).contains("POST /Items/e1/PlaybackInfo") }
    screen.stop()
    gate.signal()
    await task.value
    XCTAssertTrue(session.isStopped)
    XCTAssertNil(coordinator.session)
    XCTAssertNil(coordinator.failure)
    await coordinator.reporterForTesting.waitForQueued()
    let paths = requestPaths(after: 0)
    XCTAssertEqual(paths.filter { $0 == "POST /Sessions/Playing" }.count, 1)
    XCTAssertEqual(paths.filter { $0 == "POST /Sessions/Playing/Stopped" }.count, 1)
    XCTAssertEqual(paths.filter { $0 == "POST /Users/u-admin/Items/e1/UserData" }.count, 1)
  }

  func testInterruptedPlaybackCannotReopenUnderAnotherAccount() async throws {
    let service = makeSessionOwnedPlaybackService()
    let coordinator = service.sessionScope.playbackCoordinator
    let session = try await startEpisodeSessionWithUserData(coordinator)
    let (screen, _) = partScreen(coordinator, session)
    session.handleCurrent(.positionConfirmed(90, isPlaying: true))
    session.handleCurrent(.failed(.init(kind: "vodSourceFailed", message: "")))
    await coordinator.reporterForTesting.waitForQueued()
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.playbackInfoGate = gate }
    let before = PlaybackURLProtocol.stub.requests().count
    screen.retryPlayback()
    let task = try XCTUnwrap(coordinator.switchTaskForTesting)
    try await waitUntil { self.requestPaths(after: before).contains("POST /Items/e1/PlaybackInfo") }
    replacePlaybackAccount(on: service, switchingUser: true)
    gate.signal()
    await task.value
    screen.retryPlayback()
    XCTAssertTrue(session.isStopped)
    XCTAssertNil(coordinator.session)
    XCTAssertNil(service.sessionScope.playbackCoordinator.session)
    XCTAssertEqual(requestPaths(after: before), ["POST /Items/e1/PlaybackInfo"])
  }

  func testInterruptedPlaybackRendersActionsInsidePlayerWhileResolvingLibraryLink() async throws {
    let service = makeService()
    let coordinator = makeCoordinator(service)
    // 集名、版本标签都需要换行，四个操作仍应完整显示，媒体库入口加载完不抢焦点。
    let info = #"""
      {"PlaySessionId":"ps","MediaSources":[
        {"Id":"main","Name":"4K UHD BluRay REMUX Dolby Vision HDR10+ TrueHD Atmos 7.1","Container":"mkv"},
        {"Id":"alt","Name":"备用","Container":"mp4"}]}
      """#
    let item = #"""
      {"Id":"e1","Type":"Episode","SeriesName":"北纬三十度","ParentIndexNumber":2,"IndexNumber":12,
       "Name":"穿过冬天最后一场大雪，沿着旧铁路线回家"}
      """#
    let session = try await startEpisodeSession(coordinator, playbackInfo: info, itemJSON: item)
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal(); coordinator.endCurrentSession() }
    PlaybackURLProtocol.stub.configure {
      $0.mediaServerPlayGate = gate
      $0.mediaServerPlay =
        #"{"success":true,"data":{"url":"http://emby.local/web/index.html#!/item?id=e1&serverId=srv","item_id":"e1","server_id":"srv","server_type":"emby"}}"#
    }
    let engine = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: engine.signals, canSeek: true, openStream: engine.openStream)
    session.usePlayerForTesting(player)
    let view = InAppPlaybackScreen(
      session: session, onExit: { coordinator.endSession(session, notice: $0) },
      onSwitchItem: { coordinator.switchItem($0, in: session, completion: $1) })
      .environmentObject(service)
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first { $0.isKeyWindow }
    let window = UIWindow(windowScene: scene)
    window.rootViewController = UIHostingController(rootView: view)
    window.makeKeyAndVisible()
    defer {
      window.rootViewController?.dismiss(animated: false)
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await engine.waitUntilEngineTakesOver(player)
    engine.finishReading(chapters: [])
    engine.hasFirstFrame = true
    player.clockDidChange(305, status: .playing, hasFirstFrame: true, isSeeking: false, isBuffering: false)
    let failure = PlaybackFailure(
      kind: "vodSourceFailed", underlyingDomain: NSURLErrorDomain,
      underlyingCode: NSURLErrorNetworkConnectionLost, message: "")
    session.handleCurrent(.failed(failure))
    try await waitUntil { PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/mediaserver/play/e1") } }
    // SwiftUI 把整块 Sheet 包成一个焦点区，往里一层才是各个按钮。
    typealias Action = (item: any UIFocusItem, frame: CGRect)
    func actions(in container: any UIFocusItemContainer) -> [Action] {
      container.focusItems(in: container.coordinateSpace.bounds).flatMap { item -> [Action] in
        if let inner = item.focusItemContainer {
          let nested = actions(in: inner)
          if !nested.isEmpty { return nested }
        }
        return [(item, container.coordinateSpace.convert(item.frame, to: window))]
      }
    }
    let focus = try XCTUnwrap(UIFocusSystem.focusSystem(for: window))
    try await waitUntil { window.rootViewController?.presentedViewController?.view.focusItemContainer != nil }
    let sheet = try XCTUnwrap(window.rootViewController?.presentedViewController?.view.focusItemContainer)
    try await waitUntil { actions(in: sheet).count == 3 && focus.focusedItem != nil }
    let retry = try XCTUnwrap(focus.focusedItem)
    gate.signal()
    try await waitUntil { actions(in: sheet).count == 4 }
    // 焦点树先于按钮高亮更新，等 Sheet 的入场动画结束再核对焦点和截图。
    try await Task.sleep(for: .milliseconds(500))
    let buttons = actions(in: sheet)
    XCTAssertEqual(buttons.count, 4)
    XCTAssertTrue(focus.focusedItem === retry, "跳转入口加载完不能抢走重试焦点")
    XCTAssertTrue(buttons.allSatisfy { window.bounds.contains($0.frame) }, "所有按钮都应在屏幕内")
    XCTAssertTrue(buttons.min { $0.frame.minY < $1.frame.minY }?.item === retry, "焦点应在第一项重试")
    XCTAssertTrue(coordinator.session === session)
    let image = UIGraphicsImageRenderer(size: window.bounds.size).image { _ in
      window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
    }
    let attachment = XCTAttachment(image: image)
    attachment.name = "PlaybackInterruption"
    attachment.lifetime = .keepAlways
    add(attachment)
  }

  /// 记忆版本 404 / FFmpeg 认不出数据时改播下一版本并遗忘；续播定位失败保留记忆。
  func testRememberedVersionFailureForgetsOnlyGoneOrInvalidData() async throws {
    let info = #"""
      {"PlaySessionId":"ps","MediaSources":[
        {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"alt","Container":"mp4","RunTimeTicks":72000000000}]}
      """#
    let file = ServerFileRef(server: "emby", itemID: "e1")
    for failure in [
      PlaybackFailure(kind: "sourceRefused", underlyingCode: 404, message: "gone"),
      // 5xx 是上游临时故障（STRM 上游 500 的常见情形），换版本可能就好，用户的选版记忆要保留。
      PlaybackFailure(kind: "sourceRefused", underlyingCode: 500, message: "server"),
      PlaybackFailure(
        kind: "sourceOpenFailed", ffmpegErrorCode: PlaybackFailureMessage.invalidDataCode,
        message: "Invalid data found when processing input"),
      PlaybackFailure(
        kind: "sourceOpenFailed", underlyingDomain: "AetherEngine.DemuxerError", underlyingCode: 0,
        message: "Could not reposition source"),
    ] {
      let service = makeService()
      let store = PlaybackVersionStore(profile: service.profileKey)
      store.clear()
      defer { store.clear() }
      store.remember("main", for: file)
      let coordinator = makeCoordinator(service)
      let session = try await startEpisodeSession(coordinator, playbackInfo: info)
      session.itemDidLoadForTesting()
      session.handleCurrent(.failed(failure))
      try await waitUntil { session.mediaSource.id == "alt" }
      let shouldForget =
        (failure.underlyingCode == 404 || failure.ffmpegErrorCode == PlaybackFailureMessage.invalidDataCode)
      XCTAssertEqual(
        store.preference(for: file), shouldForget ? .automatic : .remembered("main"),
        "\(failure.kind ?? "nil") / \(failure.ffmpegErrorCode.map(String.init) ?? "nil")")
      coordinator.endCurrentSession()
      await coordinator.reporterForTesting.waitForQueued()
    }
  }

  /// 真实载入双音轨 MKV 和本地外挂。音频失败由会话事件注入，换轨、解码和字幕确认均走播放器。
  private func makeAudioReloadFixture(
    mode: TrackSettings.Mode = .on, sidecarText: String? = nil, player: AetherPlayer? = nil,
    externalIndex: Int? = 9
  ) throws -> (PlaybackSession, AetherPlayer, TrackMemoryStore) {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).srt")
    let text = sidecarText ?? "1\n00:00:00,000 --> 00:01:00,000\n车站\n"
    try text.write(to: file, atomically: true, encoding: .utf8)
    addTeardownBlock {
      UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: file)
    }
    let store = TrackMemoryStore(profile: "audio", defaults: defaults)
    store.settings = .init(audio: .english, subtitle: .english, mode: mode)
    let video = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "track-selection", withExtension: "mkv"))
    let source = ServerMediaSource(id: "v", container: "mkv", tracks: [
      ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "aac", language: "eng", isDefault: true),
      ServerTrack(kind: .audio, serverStreamIndex: 2, position: 2, codec: "aac", language: "jpn"),
      ServerTrack(kind: .subtitle, serverStreamIndex: 3, position: 3, codec: "srt", language: "eng", isDefault: true),
      ServerTrack(kind: .subtitle, serverStreamIndex: externalIndex, position: 4, codec: "srt", language: "chi", isExternal: true),
    ])
    let payload = PlaybackPayload(media: .url(video), externalSubtitles: [
      ExternalSubtitle(url: file, language: "zh", formatHint: "srt", serverStreamIndex: externalIndex)
    ])
    let stream = PreparedStream(
      item: ServerMediaItem(id: "m1", kind: .movie), source: source, sources: [source], playSessionID: "v",
      primary: .init(kind: .embyDirect, payload: payload), fallbacks: [], capabilities: [])
    let session = PlaybackSession(
      prepared: PreparedPlayback(connection: stubEmbyConnection, stream: stream), startPosition: 0,
      reporter: PlaybackReporter(scope: makePlaybackScope()), trackStore: store, startup: .init(requested: .now))
    if let player { session.usePlayerForTesting(player) }
    return (session, session.makePlayer(), store)
  }

  private func startAudioReloadFixture(
    mode: TrackSettings.Mode = .on, sidecarText: String? = nil
  ) async throws -> (PlaybackSession, AetherPlayer, TrackMemoryStore) {
    let (session, player, store) = try makeAudioReloadFixture(mode: mode, sidecarText: sidecarText)
    session.start()
    try await waitUntil { player.reportedTracks == .init(audio: 1, subtitle: mode == .off ? -1 : 3) }
    return (session, player, store)
  }

  /// 重新取流时在原字幕前插入另一条，原先的播放器轨号现在指向英文字幕。
  private func interruptAndInsertSubtitle(_ session: PlaybackSession, index: Int? = 10) throws {
    session.handleCurrent(.positionConfirmed(1, isPlaying: true))
    session.handleCurrent(.failed(.init(kind: "vodSourceFailed", message: "")))
    XCTAssertNotNil(session.interruption)
    let old = session.playback.stream
    var payload = old.primary.payload
    let other = ExternalSubtitle(
      url: try XCTUnwrap(payload.externalSubtitles.first?.url), language: "en", formatHint: "srt", serverStreamIndex: index)
    payload.externalSubtitles.insert(other, at: 0)
    let next = PreparedStream(
      item: old.item, source: old.source, sources: old.sources, playSessionID: "new",
      primary: .init(kind: .embyDirect, payload: payload), fallbacks: [], capabilities: [])
    session.replaceItem(
      with: PreparedPlayback(connection: session.connection, stream: next),
      transition: .restart(sameSource: true), startup: .init(requested: .now))
  }

  func testInterruptedPlaybackRestoresConfirmedSubtitleAndDelayWithLocalMovie() async throws {
    let (session, player, store) = try await startAudioReloadFixture()
    defer { session.stop() }
    let external = try XCTUnwrap(player.subtitleTracks.first(where: \.isExternal))
    player.selectSubtitleTrack(external.id)
    try await waitUntil { player.reportedTracks.subtitle == 9 }
    player.setSubtitleDelay(-0.25)
    player.setAudioDelay(0.5)
    player.clearEngineSubtitleForTesting()
    try interruptAndInsertSubtitle(session)
    session.start()
    try await waitUntil { player.isPlaybackReady && player.loadReturnedAt != nil && player.reportedTracks.subtitle == 9 }
    XCTAssertEqual(player.selectedSubtitleTrackID, PlayerTrack.externalSubtitleID(at: 1))
    XCTAssertEqual(player.engineAudioDelayForTesting, 0.5)
    XCTAssertEqual(player.subtitles.delay, -0.25)
    XCTAssertNil(store.memory(for: session.trackKey).audio)
  }

  func testInterruptedPlaybackDoesNotGuessMissingOrDuplicateExternalSubtitleIndex() async throws {
    for index: Int? in [nil, 9] {
      let (session, player, _) = try makeAudioReloadFixture(externalIndex: index)
      defer { session.stop() }
      session.start()
      try await waitUntil { player.isPlaybackReady && player.reportedTracks.subtitle == 3 }
      let external = try XCTUnwrap(player.subtitleTracks.first(where: \.isExternal))
      player.selectSubtitleTrack(external.id)
      try await waitUntil { player.selectedSubtitleTrackID == external.id }
      try interruptAndInsertSubtitle(session, index: index)
      session.start()
      try await waitUntil { player.isPlaybackReady && player.loadReturnedAt != nil && player.loadingSubtitleTrackID == nil }
      XCTAssertEqual(player.subtitleMode, .off)
      XCTAssertNil(player.selectedSubtitleTrackID)
    }
  }

  func testInterruptedPlaybackRemapsDisabledExternalSubtitleWhenReenabled() async throws {
    let (session, player, _) = try await startAudioReloadFixture()
    defer { session.stop() }
    let old = session.playback.stream
    let item = MediaPlayerItem(baseItem: BaseItemDto(id: old.item.id), source: old.source, player: player, startSeconds: 0)
    player.selectSubtitleTrack(PlayerTrack.externalSubtitleID(at: 0))
    try await waitUntil { player.reportedTracks.subtitle == 9 }
    item.setSubtitlesEnabled(false)
    XCTAssertEqual(item.subtitleTrackIndex(secondary: false), PlayerTrack.externalSubtitleID(at: 0))
    try interruptAndInsertSubtitle(session)
    let reopened = MediaPlayerItem(
      baseItem: item.baseItem, source: session.mediaSource, player: player, startSeconds: 1, previous: item)
    session.start()
    try await waitUntil { player.isPlaybackReady && player.loadReturnedAt != nil }
    XCTAssertFalse(reopened.subtitlesEnabled)
    XCTAssertEqual(reopened.subtitleTrackIndex(secondary: false), PlayerTrack.externalSubtitleID(at: 1))
    reopened.setSubtitlesEnabled(true)
    try await waitUntil { player.selectedSubtitleTrackID != nil }
    XCTAssertEqual(player.reportedTracks.subtitle, 9)
  }

  func testAudioFailureDuringInitialLoadStillSelectsAutomaticSubtitles() async throws {
    let (session, player, store) = try makeAudioReloadFixture()
    defer { session.stop() }
    session.start()
    XCTAssertNil(player.loadReturnedAt)
    player.setAudioTracksForTesting([
      PlayerTrack(id: 1, language: "en", codec: "aac"), PlayerTrack(id: 2, language: "ja", codec: "aac"),
    ], selected: 1)
    session.handleCurrent(.failed(.init(kind: "audioBridgeProducedNoOutput", message: "")))
    try await waitUntil { player.reportedTracks == .init(audio: 2, subtitle: 3) }
    XCTAssertEqual(player.subtitleMode, .on)
    XCTAssertNil(store.memory(for: session.trackKey).subtitle)
  }

  func testConsecutiveAudioReloadsKeepAdjustmentsAndDoNotRetryFailedTracks() async throws {
    let (session, player, store) = try await startAudioReloadFixture()
    defer { session.stop() }
    player.selectSubtitleTrack(nil)
    player.setAudioDelay(0.25)
    player.setSubtitleDelay(-0.4)
    let generation = player.generation
    // 样片有轨 1、2。加入一个先失败的轨号，模拟轨 1 的载入刚发出就又失败，选择器仍报旧轨号。
    let first = PlayerTrack(id: 7, language: "en", codec: "aac")
    player.setAudioTracksForTesting([first] + player.audioTracks, selected: first.id)
    let failure = PlaybackFailure(kind: "audioBridgeProducedNoOutput", message: "")
    session.handleCurrent(.failed(failure))
    XCTAssertEqual(player.loadedPreferences?.audioSourceStreamIndex, 1)
    session.handleCurrent(.failed(failure))
    XCTAssertEqual(player.loadedPreferences?.audioSourceStreamIndex, 2)
    XCTAssertEqual(player.generation, generation + 2)
    try await waitUntil { player.reportedTracks == .init(audio: 2, subtitle: -1) }
    XCTAssertEqual(player.engineAudioDelayForTesting, 0.25)
    XCTAssertEqual(player.subtitles.delay, -0.4)
    XCTAssertEqual(player.subtitleAdvanceSecondsForTesting, AetherPlayer.subtitleOffsetLimit)
    XCTAssertEqual(store.memory(for: session.trackKey).subtitle, .off)
    XCTAssertNil(store.memory(for: session.trackKey).audio)
    var error: String?
    session.onFailure = { error = $0.message }
    session.handleCurrent(.failed(failure))
    XCTAssertEqual(error, PlaybackFailureMessage.audioUndecodable)
    XCTAssertEqual(player.generation, generation + 2)
  }

  func testAutomaticAudioCorrectionFailureRetriesTheRestoredTrack() async throws {
    // 引擎先选 1，播放器按日语偏好校正到 2。重建失败时引擎上报的激活轨已回到 1。
    let signals = EngineSignalsStandIn()
    signals.activeAudioTrackIndex = 1
    let player = AetherPlayer(signalsForTesting: signals.signals)
    let (session, _, store) = try makeAudioReloadFixture(player: player)
    defer { session.stop() }
    store.settings = .init(audio: .japanese, mode: .off)
    session.start()
    try await waitUntil { player.loadReturnedAt != nil && player.audioTracks.count == 2 }
    signals.beginAudioReload()
    signals.activeAudioTrackIndex = 1
    let generation = player.generation
    session.handleCurrent(.failed(.init(kind: "audioBridgeProducedNoOutput", message: "")))
    XCTAssertEqual(player.generation, generation + 1)
    XCTAssertEqual(player.loadedPreferences?.audioSourceStreamIndex, 1)
    try await signals.waitUntilEngineTakesOver(player)
    signals.finishReading(chapters: [])
    try await waitUntil { player.reportedTracks.audio == 1 }
    XCTAssertNil(store.memory(for: session.trackKey).audio)
  }

  func testManualAudioFailureDoesNotForgetPreviousTrackOrReload() async throws {
    let (session, player, store) = try await startAudioReloadFixture()
    defer { session.stop() }
    let key = try XCTUnwrap(session.trackKey)
    let first = try XCTUnwrap(player.audioTracks.first { $0.id == 1 })
    store.remember(.audio(first), for: key, tracks: player.audioTracks)
    let generation = player.generation
    var error: String?
    session.onFailure = { error = $0.message }
    XCTAssertTrue(player.selectAudioTrack(2))
    XCTAssertEqual(player.selectedAudioTrackID, 1)
    session.handleCurrent(.failed(.init(kind: "audioBridgeProducedNoOutput", message: "")))
    XCTAssertEqual(error, PlaybackFailureMessage.audioUndecodable)
    XCTAssertEqual(store.memory(for: key).audio, TrackFeatures(first))
    XCTAssertEqual(player.generation, generation)
  }

  func testAudioReloadConfirmsPendingSidecarEnabledFromOff() async throws {
    let (session, player, store) = try await startAudioReloadFixture(mode: .off)
    defer { session.stop() }
    let track = try XCTUnwrap(player.subtitleTracks.first(where: \.isExternal))
    let generation = player.generation
    player.selectSubtitleTrack(track.id)
    XCTAssertEqual(player.loadingSubtitleTrackID, track.id)
    session.handleCurrent(.failed(.init(kind: "audioBridgeProducedNoOutput", message: "")))
    XCTAssertEqual(player.generation, generation + 1)
    try await waitUntil {
      player.isPlaybackReady && player.selectedAudioTrackID == 2 && player.selectedSubtitleTrackID == track.id
    }
    player.subtitles.update(time: 1)
    XCTAssertEqual(player.subtitles.snapshot?.text, "车站")
    XCTAssertEqual(player.subtitleMode, .on)
    XCTAssertFalse(player.subtitles.forcedOnly)
    XCTAssertEqual(player.reportedTracks, .init(audio: 2, subtitle: 9))
    XCTAssertEqual(store.memory(for: session.trackKey).subtitle, .track(TrackFeatures(track)))
    XCTAssertNil(store.memory(for: session.trackKey).audio)
  }

  func testAudioReloadRestoresConfirmedSubtitleAfterEngineClearsIndex() async throws {
    let (session, player, store) = try await startAudioReloadFixture()
    defer { session.stop() }
    let generation = player.generation
    XCTAssertTrue(session.selectTextStyle(.system("classic"), trackID: 3))
    player.setSubtitleDelay(-0.25)
    player.clearEngineSubtitleForTesting()
    XCTAssertNil(player.selectedSubtitleTrackID)
    XCTAssertEqual(player.lastConfirmedSubtitleTrackID, 3)
    session.handleCurrent(.failed(.init(kind: "audioBridgeProducedNoOutput", message: "")))
    XCTAssertEqual(player.generation, generation + 1)
    try await waitUntil { player.isPlaybackReady && player.loadReturnedAt != nil && player.selectedAudioTrackID == 2 }
    XCTAssertEqual(player.reportedTracks, .init(audio: 2, subtitle: 3))
    XCTAssertEqual(player.textStyleMenu?.selection, .system("classic"))
    XCTAssertEqual(player.subtitles.delay, -0.25)
    XCTAssertEqual(player.subtitleAdvanceSecondsForTesting, AetherPlayer.subtitleOffsetLimit)
    XCTAssertNil(store.memory(for: session.trackKey).subtitle)
  }

  func testAudioReloadFailedManualSidecarRestoresPreviousSubtitle() async throws {
    let (session, player, store) = try await startAudioReloadFixture(sidecarText: "没有可解码的字幕")
    defer { session.stop() }
    let track = try XCTUnwrap(player.subtitleTracks.first(where: \.isExternal))
    player.selectSubtitleTrack(track.id)
    XCTAssertEqual(player.loadingSubtitleTrackID, track.id)
    session.handleCurrent(.failed(.init(kind: "audioBridgeProducedNoOutput", message: "")))
    try await waitUntil { player.subtitleSelectionFailure != nil && player.isPlaybackReady }
    XCTAssertEqual(player.reportedTracks, .init(audio: 2, subtitle: 3))
    XCTAssertNil(store.memory(for: session.trackKey).subtitle)
  }

  func testAudioRecoveryDuringSeekUsesLandedPositionAndKeepsPausedProgressProtected() async throws {
    try await checkAudioRecoveryAfterSeek(nextTick: nil)
    try await checkAudioRecoveryAfterSeek(nextTick: 2402)
  }

  private func checkAudioRecoveryAfterSeek(nextTick: Double?) async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSessionWithUserData(coordinator)
    let (screen, engine) = partScreen(coordinator, session)
    defer { screen.stop() }
    let player = screen.enginePlayer
    try await engine.waitUntilEngineTakesOver(player)
    engine.finishReading(chapters: [])
    try await waitUntil { screen.canSeek }
    player.setAudioTracksForTesting([
      PlayerTrack(id: 1, language: "en", codec: "aac"), PlayerTrack(id: 2, language: "en", codec: "aac"),
    ], selected: 1)
    player.clockDidChange(1200, status: .playing, hasFirstFrame: true, isSeeking: false, isBuffering: false)
    engine.pause()
    try await waitUntil { screen.playbackRequestStatus == .paused }
    let landed = await player.seek(to: 2399) { target in
      player.seekDidChange(.init(id: 1, origin: .programmatic, outcome: .began, target: target))
      player.seekDidChange(.init(id: 1, origin: .programmatic, outcome: .landed(renderedTime: 2400), target: target))
    }
    XCTAssertTrue(landed)
    if let nextTick {
      player.clockDidChange(nextTick, status: .paused, hasFirstFrame: true, isSeeking: false, isBuffering: false)
    }
    session.handleCurrent(.failed(.init(kind: "audioBridgeProducedNoOutput", message: "")))
    try await engine.waitUntilEngineTakesOver(player)
    XCTAssertEqual(player.loadedStartTime, nextTick ?? 2400)
    XCTAssertEqual(engine.requestedAutoplay, false)
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
    let saved = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/e1/UserData")
    XCTAssertEqual(saved["PlaybackPositionTicks"] as? Int, 12_000_000_000)
  }

  /// 音频无输出：先换同语言，删掉失败音轨的记忆，自动换上的音轨不写新记忆。
  func testAudioNoOutputSwitchesSameLanguageAndDoesNotWriteMemory() async throws {
    let service = makeService()
    let trackStore = TrackMemoryStore(profile: service.profileKey)
    trackStore.clear()
    defer { trackStore.clear() }
    let coordinator = makeCoordinator(service)
    let session = try await startEpisodeSession(coordinator)
    let engine = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: engine.signals)
    session.usePlayerForTesting(player)
    let tracks = [
      PlayerTrack(id: 1, language: "en", codec: "aac"),
      PlayerTrack(id: 2, language: "en", codec: "eac3"),
      PlayerTrack(id: 3, language: "ja", codec: "aac"),
    ]
    player.setAudioTracksForTesting(tracks, selected: 1)
    let key = try XCTUnwrap(session.trackKey)
    trackStore.remember(.audio(tracks[0]), for: key, tracks: tracks)
    session.start()
    session.handleCurrent(.positionConfirmed(120, isPlaying: true))
    session.handleCurrent(.failed(.init(kind: "audioBridgeProducedNoOutput", message: "")))

    XCTAssertNil(coordinator.failure, "有别的音轨时不退出")
    XCTAssertEqual(player.loadedPreferences?.audioSourceStreamIndex, 2, "先换同语言")
    XCTAssertEqual(player.loadedStartTime, 120, "重新载入从失败的位置接着播")
    XCTAssertNil(trackStore.memory(for: key).audio, "失败音轨来自记忆时删掉这条记忆")
    session.handleCurrent(.positionConfirmed(10, isPlaying: true))
    XCTAssertNil(trackStore.memory(for: key).audio, "自动换上的音轨不写记忆")
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 没有同语言时换其他语言；失败音轨不来自记忆时不改记忆。
  func testAudioNoOutputFallsBackToAnotherLanguageAndKeepsUnrelatedMemory() async throws {
    let service = makeService()
    let trackStore = TrackMemoryStore(profile: service.profileKey)
    trackStore.clear()
    defer { trackStore.clear() }
    let coordinator = makeCoordinator(service)
    let session = try await startEpisodeSession(coordinator)
    let engine = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: engine.signals)
    session.usePlayerForTesting(player)
    let tracks = [
      PlayerTrack(id: 1, language: "en", codec: "aac"),
      PlayerTrack(id: 2, language: "ja", codec: "aac"),
    ]
    player.setAudioTracksForTesting(tracks, selected: 2)
    let key = try XCTUnwrap(session.trackKey)
    trackStore.remember(.audio(tracks[0]), for: key, tracks: tracks)
    session.start()
    session.handleCurrent(.failed(.init(kind: "audioBridgeProducedNoOutput", message: "")))

    XCTAssertEqual(player.loadedPreferences?.audioSourceStreamIndex, 1, "没有同语言时换其他语言")
    XCTAssertEqual(trackStore.memory(for: key).audio, TrackFeatures(tracks[0]), "不删无关的音轨记忆")
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 没有别的音轨：不再重载，按音频无法解码的提示退出。
  func testAudioNoOutputWithoutAnotherTrackFails() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSession(coordinator)
    let engine = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: engine.signals)
    session.usePlayerForTesting(player)
    let tracks = [PlayerTrack(id: 1, language: "en", codec: "aac")]
    player.setAudioTracksForTesting(tracks, selected: 1)
    session.start()
    session.handleCurrent(.failed(.init(kind: "audioBridgeProducedNoOutput", message: "")))

    XCTAssertEqual(coordinator.failure?.message, PlaybackFailureMessage.audioUndecodable)
    XCTAssertNil(coordinator.session)
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 花絮版本播放时音频无输出也换音轨：解不出来的是这一条轨，不是片源坏了。
  func testAudioNoOutputOnExtraVersionStillSwitchesTrack() async throws {
    let coordinator = makeCoordinator(makeService())
    let info = #"""
      {"PlaySessionId":"ps","MediaSources":[
        {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"extra","Name":"花絮","Container":"mkv","RunTimeTicks":9000000000}]}
      """#
    let session = try await startEpisodeSession(coordinator, playbackInfo: info)
    let engine = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: engine.signals)
    session.usePlayerForTesting(player)
    let tracks = [
      PlayerTrack(id: 1, language: "en", codec: "aac"),
      PlayerTrack(id: 2, language: "en", codec: "eac3"),
    ]
    session.itemDidLoadForTesting()
    coordinator.switchItem(to: "e1", mediaSourceID: "extra", in: session)
    await coordinator.switchTaskForTesting?.value
    XCTAssertTrue(session.isPlayingExtra, "在播明确标为花絮的版本")
    session.start()
    player.setAudioTracksForTesting(tracks, selected: 1)

    session.handleCurrent(.failed(.init(kind: "audioBridgeProducedNoOutput", message: "")))

    XCTAssertEqual(player.loadedPreferences?.audioSourceStreamIndex, 2, "花絮也换音轨，不直接退出")
    XCTAssertNil(coordinator.failure)
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 两条音轨特征完全相同、失败的是另一条：不能删掉用户记住的那条的选轨记忆。
  func testAudioNoOutputKeepsMemoryForIdenticalTrackThatDidNotFail() async throws {
    let service = makeService()
    let trackStore = TrackMemoryStore(profile: service.profileKey)
    trackStore.clear()
    defer { trackStore.clear() }
    let coordinator = makeCoordinator(service)
    let session = try await startEpisodeSession(coordinator)
    let engine = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: engine.signals)
    session.usePlayerForTesting(player)
    let tracks = [
      PlayerTrack(id: 1, language: "en", codec: "aac"),
      PlayerTrack(id: 2, language: "en", codec: "aac"),
    ]
    player.setAudioTracksForTesting(tracks, selected: 2)
    let key = try XCTUnwrap(session.trackKey)
    trackStore.remember(.audio(tracks[0]), for: key, tracks: tracks)
    session.start()

    session.handleCurrent(.failed(.init(kind: "audioBridgeProducedNoOutput", message: "")))

    XCTAssertEqual(player.loadedPreferences?.audioSourceStreamIndex, 1, "换到同语言的那条")
    XCTAssertEqual(
      trackStore.memory(for: key).audio, TrackFeatures(tracks[0]),
      "失败的是另一条同特征轨，不能删掉记忆里的那条")
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 自动换版后切轨确认、位置确认都不该把换上版本写成新的选版记忆。
  func testFallbackVersionIsNotRemembered() async throws {
    let service = makeService()
    let store = PlaybackVersionStore(profile: service.profileKey)
    store.clear()
    defer { store.clear() }
    let file = ServerFileRef(server: "emby", itemID: "e1")
    let info = #"""
      {"PlaySessionId":"ps","MediaSources":[
        {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"alt","Container":"mp4","RunTimeTicks":72000000000}]}
      """#
    let coordinator = makeCoordinator(service)
    let session = try await startEpisodeSession(coordinator, playbackInfo: info)
    session.itemDidLoadForTesting()
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "")))
    try await waitUntil { session.mediaSource.id == "alt" }
    session.itemDidLoadForTesting()
    session.handleCurrent(.tracksConfirmed(nil))
    session.handleCurrent(.positionConfirmed(120, isPlaying: true))
    XCTAssertEqual(store.preference(for: file), .automatic, "自动换上的版本不写选版记忆")
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 播放中手动换版的新版本首帧前失败：切回刚才在播的版本和离开时的位置，提示切回的是哪个版本，
  /// 不写选版记忆，也不按自动选版顺序继续往下换。
  func testManualVersionSwitchBackBeforeFirstFrameKeepsOriginalVersionAndPosition() async throws {
    let service = makeService()
    let store = PlaybackVersionStore(profile: service.profileKey)
    store.clear()
    defer { store.clear() }
    let file = ServerFileRef(server: "emby", itemID: "e1")
    let info = #"""
      {"PlaySessionId":"ps","MediaSources":[
        {"Id":"main","Name":"1080p","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"alt","Name":"4K","Container":"mp4","RunTimeTicks":72000000000}]}
      """#
    let coordinator = makeCoordinator(service)
    let session = try await startEpisodeSession(coordinator, playbackInfo: info)
    session.itemDidLoadForTesting()
    session.handleCurrent(.positionConfirmed(2700, isPlaying: true))

    coordinator.switchItem(to: "e1", mediaSourceID: "alt", startPosition: 2700, in: session)
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.mediaSource.id, "alt", "手动换版先换上新版本")
    session.itemDidLoadForTesting()

    await coordinator.reporterForTesting.waitForQueued()
    let before = PlaybackURLProtocol.stub.requests().count
    var notice: String?
    session.onNotice = { notice = $0 }
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "server")))
    try await waitUntil { session.mediaSource.id == "main" }

    await coordinator.reporterForTesting.waitForQueued()
    XCTAssertEqual(requestPaths(after: before), ["POST /Items/e1/PlaybackInfo", "POST /Sessions/Playing/Stopped"],
      "失败版本回切只上报停止，不读写观看记录")
    XCTAssertEqual(notice, "「4K」无法播放，已切回「1080p」")
    XCTAssertEqual(session.startSeconds, 2700, "从原版本离开的位置接着播")
    XCTAssertNil(coordinator.failure, "切回成功，不退出播放")
    XCTAssertEqual(store.preference(for: file), .automatic, "回切不写选版记忆")
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 切回原版本后首帧前又失败：不再回切也不换版，按现有失败流程退出。
  func testManualVersionSwitchBackFailureExits() async throws {
    let coordinator = makeCoordinator(makeService())
    let info = #"""
      {"PlaySessionId":"ps","MediaSources":[
        {"Id":"main","Name":"1080p","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"alt","Name":"4K","Container":"mp4","RunTimeTicks":72000000000}]}
      """#
    let session = try await startEpisodeSession(coordinator, playbackInfo: info)
    session.itemDidLoadForTesting()
    session.handleCurrent(.positionConfirmed(2700, isPlaying: true))
    coordinator.switchItem(to: "e1", mediaSourceID: "alt", startPosition: 2700, in: session)
    await coordinator.switchTaskForTesting?.value
    session.itemDidLoadForTesting()

    let failure = PlaybackFailure(kind: "sourceRefused", underlyingCode: 500, message: "server")
    session.handleCurrent(.failed(failure))
    try await waitUntil { session.mediaSource.id == "main" }
    session.itemDidLoadForTesting()
    session.handleCurrent(.failed(failure))
    try await waitUntil { coordinator.failure != nil }

    XCTAssertNil(coordinator.session)
    XCTAssertEqual(coordinator.failure?.message, PlaybackFailureMessage.sourceRefused, "不再回切，直接说明原因")
    XCTAssertNil(coordinator.failure?.libraryAppURL)
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 待核对期间记住的版本首帧前返回 404：保留磁盘选版记忆不改写，在当前实例内存里跳过该坏源，
  /// 立即改播其余可播正片版本，不再反复卡死。
  func testPendingBadVersion404SkipsInCurrentInstanceWithoutMutatingDiskAndSwitchesOnRetry() async throws {
    let service = makeService()
    let profile = try XCTUnwrap(service.profileKey)
    let versionKey = AccountPreferenceID.playbackVersionMemory.storageKey(profileKey: profile)
    let store = PlaybackVersionStore(accountData: service.accountData)
    store.clear()
    defer { store.clear() }
    let file = ServerFileRef(server: "emby", itemID: "e1")
    let info = #"""
      {"MediaSources":[{"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"alt","Container":"mp4","RunTimeTicks":72000000000}]}
      """#
    store.remember("alt", for: file)
    let persistedBeforePending = try XCTUnwrap(UserDefaults.standard.data(forKey: versionKey))

    // 同账号续期且归属接口暂不可用：保留同一实例并进入待核对。
    let renewed = Token(
      access_token: "mp-token-2", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: nil, user_id: 1, user_name: "admin", avatar: nil)
    service.fixtureManager.replaceSession(
      baseURL: Self.mpBase, token: renewed.access_token, currentUser: renewed,
      username: "admin", password: nil, persist: false, source: .renewal, check: nil)
    XCTAssertTrue(service.isValid)
    XCTAssertTrue(service.session.ownership.pending)

    let coordinator = makeCoordinator(service)
    let first = try await startEpisodeSession(coordinator, playbackInfo: info)
    XCTAssertEqual(first.mediaSource.id, "alt", "待核对期间仍按磁盘记忆选中原版本")
    first.itemDidLoadForTesting()
    let notFound = PlaybackFailure(kind: "sourceRefused", underlyingCode: 404, message: "gone")
    first.handleCurrent(.failed(notFound))
    try await waitUntil { first.mediaSource.id == "main" }

    XCTAssertEqual(
      UserDefaults.standard.data(forKey: versionKey), persistedBeforePending,
      "待核对期间坏版本 404 不得改写磁盘上的选版记忆")
    XCTAssertNil(coordinator.failure, "本实例已跳到坏源之外的版本，不退出播放")
    first.itemDidLoadForTesting()
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()

    coordinator.failure = nil
    let retried = try await startEpisodeSession(coordinator, playbackInfo: info)
    XCTAssertEqual(retried.mediaSource.id, "main", "重试应跳过刚才 404 的坏版本并切到另一可播版本")
    XCTAssertEqual(
      UserDefaults.standard.data(forKey: versionKey), persistedBeforePending,
      "切换播放期间磁盘记忆保持原样")
    XCTAssertEqual(
      PlaybackVersionStore(profile: profile).preference(for: file), .remembered("alt"),
      "磁盘中仍保留原账号的选版记忆")
  }

  func testRememberedVersionCannotOverrideExplicitSelectionOrRestoreAnExtra() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.playbackInfo = #"""
        {"MediaSources":[
          {"Id":"iso","Container":"iso","RunTimeTicks":72000000000},
          {"Id":"remote","Container":"mkv","Protocol":"Http"},
          {"Id":"extra","Container":"mkv","Name":"预告片","RunTimeTicks":600000000},
          {"Id":"dup","Container":"mp4"},{"Id":"dup","Container":"mkv"}]}
        """#
    }
    let item = ServerMediaItem(id: "m1", kind: .movie)
    for id in ["extra", "dup", "gone"] {
      let stream = try await stubEmbyConnection.prepareStream(for: item, version: .remembered(id))
      XCTAssertEqual(stream.source.id, "iso")
    }
    let remote = try await stubEmbyConnection.prepareStream(for: item, version: .remembered("remote"))
    XCTAssertEqual(remote.source.id, "remote", "已成功手动选过的远程版本优先于本地原盘")
    let extra = try await stubEmbyConnection.prepareStream(for: item, version: .manual("extra"))
    XCTAssertTrue(extra.isExtra, "明确点选花絮仍可播放")
  }

  func testDisappearingManualVersionDoesNotSilentlySelectAnotherFile() async throws {
    PlaybackURLProtocol.stub.configure { $0.playbackInfo = Self.playbackInfo() }
    do {
      _ = try await stubEmbyConnection.prepareStream(
        for: ServerMediaItem(id: "m1", kind: .movie), version: .manual("gone"))
      XCTFail("不能自动改播另一版本")
    } catch let error as PlaybackError {
      guard case .server = error else { return XCTFail("应提示重新选择版本") }
    }
  }

  func testSwitchingToAnotherVersionPlaysThatSource() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.movie()]
      $0.playbackInfo =
        #"{"PlaySessionId":"ps1","MediaSources":[{"Id":"src1","Name":"1080p","Container":"mp4","Protocol":"File","MediaStreams":[]},{"Id":"src2","Name":"4K","Container":"mkv","Protocol":"File","MediaStreams":[]}]}"#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.mediaSource.id, "src1")
    XCTAssertEqual(session.mediaSources.map(\.name), ["1080p", "4K"])

    var result: PlaybackCoordinator.SwitchResult?
    coordinator.switchItem(to: "m1", mediaSourceID: "src2", startPosition: 30, in: session) { result = $0 }
    await coordinator.switchTaskForTesting?.value

    guard case .switched = result else { return XCTFail("应切到另一个版本，实际 \(String(describing: result))") }
    XCTAssertTrue(coordinator.session === session, "同一个会话，全屏界面不重新弹出")
    XCTAssertEqual(session.mediaSource.id, "src2")
    XCTAssertEqual(session.streamURL?.path, "/Videos/m1/stream.mkv")
    XCTAssertEqual(session.startSeconds, 30)
    coordinator.endSession(session)
  }

  /// 从 Emby 的播放信息起播：默认的 AV1 版本换成同一剪辑的 HEVC 版本，版本列表仍保留全部；
  /// 手动切回 AV1 时播 AV1，不再被换成 HEVC。
  func testAutoPicksHardwareVersionButManualSwitchKeepsChoice() async throws {
    let video = #""Type":"Video","Width":3840,"ExtendedVideoType":"None""#
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.movie()]
      $0.playbackInfo =
        #"{"PlaySessionId":"ps1","MediaSources":[{"Id":"av1","Name":"AV1","Container":"mkv","Protocol":"File","RunTimeTicks":72000000000,"MediaStreams":[{\#(video),"Codec":"av1","Profile":"Main"}]},{"Id":"hevc","Name":"HEVC","Container":"mp4","Protocol":"File","RunTimeTicks":71900000000,"MediaStreams":[{\#(video),"Codec":"hevc","Profile":"Main 10"}]}]}"#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.mediaSource.id, "hevc", "默认版本要软件解码，换成同一剪辑的硬件版本")
    XCTAssertEqual(session.streamURL?.path, "/Videos/m1/stream.mp4")
    XCTAssertEqual(session.mediaSources.map(\.id), ["av1", "hevc"], "版本列表仍保留全部，可以手动切回")

    var result: PlaybackCoordinator.SwitchResult?
    coordinator.switchItem(to: "m1", mediaSourceID: "av1", startPosition: 30, in: session) { result = $0 }
    await coordinator.switchTaskForTesting?.value

    guard case .switched = result else { return XCTFail("应切回 AV1，实际 \(String(describing: result))") }
    XCTAssertEqual(session.mediaSource.id, "av1", "手动选的版本不再被换成硬件版本")
    XCTAssertEqual(session.streamURL?.path, "/Videos/m1/stream.mkv")
    coordinator.endSession(session)
  }

  func testResumePointUsesSelectedSourceRuntime() async throws {
    // 条目记的是 2 小时的版本，起播的是 3 小时的加长版，停在 1 小时 55 分：离片尾还远，应接着播。
    func startSeconds(sourceRuntime: String) async throws -> Double? {
      PlaybackURLProtocol.stub.reset()
      PlaybackURLProtocol.stub.configure {
        $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
        $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
        $0.items = ["lan.playback-tests.local|m1": Self.movie(positionSeconds: 6900)]
        $0.playbackInfo =
          #"{"PlaySessionId":"ps1","MediaSources":[{"Id":"src1","Container":"mkv","Protocol":"File"\#(sourceRuntime),"MediaStreams":[]}]}"#
      }
      let coordinator = makeCoordinator(makeService())
      await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
      defer { coordinator.endCurrentSession() }
      return coordinator.session?.startSeconds
    }

    let threeHours = #","RunTimeTicks":108000000000"#
    let extended = try await startSeconds(sourceRuntime: threeHours)
    XCTAssertEqual(extended, 6900, "按所选片源的 3 小时算，1 小时 55 分还没接近片尾")
    let unknown = try await startSeconds(sourceRuntime: "")
    XCTAssertEqual(unknown, 0, "片源没给时长时退回条目的 2 小时：已过 90%，直接从头播放")
  }

  /// 从播放界面换集：界面发起，协调器解析并替换会话条目，界面再起播新条目。走真实的 `MediaSession` 和 AetherEngine 播放器，
  /// 只证明三者交接正确；测试地址打不开，画面能否真正播出来要在模拟器或真机上看。
  func testSwitchFromPlayerScreenLoadsNewItemOnceAndDropsOldEvents() async throws {
    let coordinator = makeCoordinator(makeService())
    let reporter = coordinator.reporterForTesting
    let session = try await startEpisodeSession(coordinator)
    // 播放器打不开测试地址时会异步报失败，这里接住，免得结束会话；下面只在同步代码里比较前后次数。
    var failures: [String] = []
    session.onFailure = { failures.append($0.message) }
    let screen = MediaSession(
      session: session,
      onExit: { notice in coordinator.endSession(session, notice: notice) },
      onSwitchItem: { request, completion in
        coordinator.switchItem(request, in: session, completion: completion)
      })
    let player = try XCTUnwrap(session.player, "界面创建时建好播放器")
    let before = PlaybackURLProtocol.stub.requests().count

    screen.start()
    let firstGeneration = player.generation
    screen.playNewItem(intent: PlaybackIntent(item: BaseItemDto(id: "e2")))
    XCTAssertEqual(screen.state, .loadingItem, "解析期间显示加载中")
    await coordinator.switchTaskForTesting?.value
    await reporter.waitForQueued()

    XCTAssertEqual(session.item.id, "e2")
    XCTAssertEqual(screen.item.id, "e2", "界面的条目跟着换了")
    XCTAssertNotEqual(screen.state, .loadingItem, "新条目已起播，不再停在加载中")
    XCTAssertEqual(player.generation, firstGeneration + 1, "新条目只载入一次，旧条目不再额外停止")
    XCTAssertEqual(
      try XCTUnwrap(player.loadedPayload), session.playback.stream.primary.payload, "交给播放器的是新条目的载荷")
    XCTAssertEqual(
      player.loadedPreferences, TrackSelectionPolicy().loadPreferences(), "起播语言偏好由策略提供，不能在会话层丢失")
    let started = PlaybackURLProtocol.stub.requests().dropFirst(before)
      .filter { "\($0.method) \($0.url.path)" == "POST /Sessions/Playing" }
      .compactMap { (try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any])?["ItemId"] as? String }
    XCTAssertEqual(started, ["e1", "e2"], "每个条目各上报一次开始")

    // 上一条目还没读到的事件：播完、播放失败都不能算到新条目头上。
    let failuresBefore = failures.count
    screen.handlePlayerEvent(.statusChanged(.ended), generation: firstGeneration)
    XCTAssertNotEqual(screen.state, .stopped, "上一条目的播完不让新条目退出")
    XCTAssertNotEqual(screen.state, .loadingItem, "也不让新条目去接下一集")
    session.handle(.failed(PlaybackFailure(kind: "nativeItemFailed", message: "old")), generation: firstGeneration)
    XCTAssertEqual(failures.count, failuresBefore, "上一条目的失败不结束新条目")

    // 同样的事件属于当前条目时照常处理，说明上面确实是按代号丢弃的。
    session.handle(
      .failed(
        PlaybackFailure(
          kind: "nativeItemFailed", underlyingDomain: NSURLErrorDomain, underlyingCode: -1009,
          message: "now")),
      generation: player.generation)
    XCTAssertEqual(failures.count, failuresBefore + 1)
    screen.handlePlayerEvent(.statusChanged(.ended), generation: player.generation)
    XCTAssertTrue([.stopped, .loadingItem].contains(screen.state), "当前条目播完后退出或接下一集")

    screen.stop()
    coordinator.endCurrentSession()
    await reporter.waitForQueued()
  }

  /// 换集时上一集的内嵌章节不能带进新条目：旧条目读出章节后换到没有章节的新条目，
  /// 新条目载入期间「章节」不能还显示旧条目那几段（服务器没给章节、依赖文件内嵌时最容易触发）。
  func testSwitchItemDropsPreviousEmbeddedChaptersDuringLoad() async throws {
    let coordinator = makeCoordinator(makeService())
    let reporter = coordinator.reporterForTesting
    let session = try await startEpisodeSession(coordinator)
    session.onFailure = { _ in }
    let engine = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: engine.signals)
    session.usePlayerForTesting(player)
    let screen = MediaSession(
      session: session,
      onExit: { _ in coordinator.endSession(session) },
      onSwitchItem: { request, completion in
        coordinator.switchItem(request, in: session, completion: completion)
      })

    screen.start()
    try await engine.waitUntilEngineTakesOver(player)
    engine.finishReading(chapters: [
      ServerChapter(name: "序幕", startSeconds: 0), ServerChapter(name: "正片", startSeconds: 600),
    ])
    try await waitUntil { screen.state == .playback }
    let chaptersBefore: [ChapterInfo.FullInfo] = screen.chapters.loaded
    XCTAssertTrue(chaptersBefore.contains { $0.chapterInfo.name == "序幕" }, "旧条目读出内嵌章节")

    screen.playNewItem(intent: PlaybackIntent(item: BaseItemDto(id: "e2")))
    await coordinator.switchTaskForTesting?.value
    await reporter.waitForQueued()

    XCTAssertEqual(session.item.id, "e2")
    let chaptersAfter: [ChapterInfo.FullInfo] = screen.chapters.loaded
    let leaked = chaptersAfter.filter { $0.chapterInfo.name == "序幕" || $0.chapterInfo.name == "正片" }
    XCTAssertTrue(leaked.isEmpty, "换集载入期间不应显示上一集的内嵌章节")

    screen.stop()
    coordinator.endCurrentSession()
    await reporter.waitForQueued()
  }

  /// 新条目交给播放器后、交给引擎前（引擎下一轮主线程才开始载入），引擎还停在上一条目上。这时它再发来的就绪、
  /// 首帧、片长、光盘标题、章节和跳转都属于上一条目：播放器一律不收，新载入从「还没报」开始。
  /// 引擎接手后先报出的片长和光盘标题照常显示，但要等会话就绪（或载入返回）才交给起播核对。
  func testNewLoadIgnoresPreviousItemReadingsUntilEngineTakesOver() async throws {
    let signals = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: signals.signals)
    defer { player.stop() }
    let old = try XCTUnwrap(URL(string: "https://lan.playback-tests.local/old.iso"))
    let new = try XCTUnwrap(URL(string: "https://lan.playback-tests.local/new.iso"))
    let chapters = [ServerChapter(name: "序幕", startSeconds: 0), ServerChapter(name: "正片", startSeconds: 600)]
    player.load(PlaybackPayload(media: .url(old)), startTime: nil, selection: TrackSelectionPolicy())
    try await signals.waitUntilEngineTakesOver(player)
    signals.duration = 900
    signals.selectedDiscTitleID = 0
    signals.finishReading(chapters: chapters)
    signals.hasFirstFrame = true
    XCTAssertTrue(player.isPlaybackReady)
    XCTAssertTrue(player.hasFirstFrame)
    XCTAssertEqual(player.settledDuration, 900)
    XCTAssertEqual(player.settledDiscTitleID, 0)
    XCTAssertEqual(player.chapters?.count, 2)

    player.handOverForItemReplacement()
    player.load(PlaybackPayload(media: .url(new)), startTime: 6900, selection: TrackSelectionPolicy())
    XCTAssertFalse(player.isHandedToEngineForTesting, "引擎要到下一轮才开始载入新条目")
    XCTAssertEqual(player.duration, 0, "上一条目的片长不带进新载入")
    XCTAssertFalse(player.hasFirstFrame, "上一条目的首帧不算新条目的")
    XCTAssertNil(player.chapters, "上一条目的章节不带进新载入")

    // 上一条目在这一轮又报了一遍：片长、首帧、光盘标题、跳转、解码方式和章节、就绪。
    signals.duration = 1800
    signals.hasFirstFrame = true
    signals.selectedDiscTitleID = 3
    signals.isSeeking = true
    signals.finishReading(chapters: chapters)
    XCTAssertEqual(player.status, .loading, "上一条目的状态不算新条目的")
    XCTAssertFalse(player.isPlaybackReady, "上一条目的就绪不算新条目的")
    XCTAssertFalse(player.hasFirstFrame, "上一条目的首帧不算新条目的")
    XCTAssertEqual(player.duration, 0, "上一条目的片长不记进新载入")
    XCTAssertNil(player.selectedDiscTitleID, "上一条目的光盘标题不记进新载入")
    XCTAssertFalse(player.isSeeking, "上一条目的跳转不记进新载入")
    XCTAssertNil(player.chapters, "上一条目的解码方式和章节不记进新载入")
    XCTAssertNil(player.settledDuration)
    XCTAssertNil(player.settledDiscTitleID)

    // 引擎接手后读完文件，先报片长和选中的标题，会话还没就绪、载入也没返回：读数照常显示，但不交给起播核对。
    try await signals.waitUntilEngineTakesOver(player)
    signals.duration = 9000
    signals.selectedDiscTitleID = 0
    XCTAssertEqual(player.duration, 9000)
    XCTAssertEqual(player.selectedDiscTitleID, 0)
    XCTAssertNil(player.settledDuration, "就绪或返回之前不交给起播核对")
    XCTAssertNil(player.settledDiscTitleID)

    signals.becomeReadyPaused()
    XCTAssertTrue(player.isPlaybackReady)
    XCTAssertEqual(player.settledDuration, 9000)
    XCTAssertEqual(player.settledDiscTitleID, 0)
  }

  /// 换集、换版时同一轮里先交接、再把新条目交给播放器，引擎要到下一轮才开始载入新条目。上一条目若恰好这时报了暂停、
  /// 播完或出错，不能带着新条目的代号发出：界面会让新条目退出或去接下一集，会话会给服务器报新条目暂停。
  /// 引擎接手后报的状态照常发出，包括就绪之前用户按下的暂停。
  func testPreviousItemStatusBeforeEngineTakesOverIsNotTaggedAsTheNewItem() async throws {
    let signals = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: signals.signals)
    defer { player.stop() }
    var statuses: [(status: AetherPlayer.Status, generation: UInt64)] = []
    let observation = player.observe { event, generation in
      if case .statusChanged(let status) = event { statuses.append((status, generation)) }
    }
    defer { observation.cancel() }
    let old = try XCTUnwrap(URL(string: "https://lan.playback-tests.local/old.mkv"))
    let new = try XCTUnwrap(URL(string: "https://lan.playback-tests.local/new.mkv"))
    player.load(PlaybackPayload(media: .url(old)), startTime: nil, selection: TrackSelectionPolicy())
    try await signals.waitUntilEngineTakesOver(player)
    signals.finishReading(chapters: [])

    player.handOverForItemReplacement()
    player.load(PlaybackPayload(media: .url(new)), startTime: nil, selection: TrackSelectionPolicy())
    let newGeneration = player.generation
    func newItemStatuses() -> [AetherPlayer.Status] {
      statuses.filter { $0.generation == newGeneration }.map(\.status)
    }
    for state in [PlaybackState.paused, .ended, .error("上一条目读失败")] {
      signals.publishTransport(state)
      XCTAssertEqual(player.status, .loading, "上一条目的 \(state) 不算新条目的")
    }

    // 状态事件在下一轮主线程发出；等到新载入交给引擎时，上面几次若发了事件早已派发。
    try await signals.waitUntilEngineTakesOver(player)
    XCTAssertEqual(newItemStatuses(), [.loading], "上一条目的状态不能带着新条目的代号发出")

    // 引擎接手后、就绪之前用户按了暂停（引擎在起播途中就置暂停，就绪后不再重发），之后播完：都照常发出。
    signals.publishTransport(.paused)
    XCTAssertEqual(player.status, .paused, "引擎接手后报的暂停属于新条目")
    signals.publishTransport(.ended)
    XCTAssertEqual(player.status, .ended, "引擎接手后报的播完属于新条目")
    try await waitUntil { newItemStatuses() == [.loading, .paused, .ended] }
  }

  /// 换版窗口里上一版本报的暂停（比如跳转刚好落定）不能当成新版本的暂停上报给服务器；
  /// 引擎接手新版本后、就绪之前用户按下的暂停照常上报。
  func testPreviousSourcePauseBeforeEngineTakesOverIsNotReportedForTheNewVersion() async throws {
    let coordinator = makeCoordinator(makeService())
    let reporter = coordinator.reporterForTesting
    let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
      {"MediaSources":[
        {"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
        {"Id":"copy","Container":"mkv","RunTimeTicks":72000000000}]}
      """#)
    PlaybackURLProtocol.stub.configure {
      $0.items["lan.playback-tests.local|e1"] =
        #"{"Id":"e1","Type":"Episode","SeriesId":"s1","UserData":{"Played":false,"PlayCount":1}}"#
    }
    session.onFailure = { _ in }
    let signals = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: signals.signals)
    session.usePlayerForTesting(player)
    session.start()
    try await signals.waitUntilEngineTakesOver(player)
    signals.finishReading(chapters: [])
    session.handleCurrent(.positionConfirmed(600, isPlaying: true))

    coordinator.switchItem(to: "e1", mediaSourceID: "copy", startPosition: 600, in: session)
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.mediaSource.id, "copy")
    await reporter.waitForQueued()
    let before = PlaybackURLProtocol.stub.requests().count
    session.start()
    // 新版本交给播放器的同一轮，上一版本又报了一次暂停。
    signals.publishTransport(.paused)
    try await signals.waitUntilEngineTakesOver(player)
    await reporter.waitForQueued()
    XCTAssertEqual(progressEvents(after: before), [], "上一版本的暂停不能当成新版本的上报")

    signals.publishTransport(.paused)
    try await waitUntil { self.progressEvents(after: before) == ["Pause"] }
    coordinator.endCurrentSession()
    await reporter.waitForQueued()
  }

  /// 缓冲状态带进 `PlaybackState`：只有真的在缓冲且有百分比时才带，缓冲结束必须清掉，
  /// 否则控制条会停在最后一格进度上。走的是控制条真实的事件入口，不是直接读常量。
  func testPlaybackStateCarriesRebufferFractionOnlyWhileBuffering() async throws {
    let coordinator = makeCoordinator(makeService())
    let reporter = coordinator.reporterForTesting
    let session = try await startEpisodeSession(coordinator)
    session.onFailure = { _ in }
    let signals = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: signals.signals)
    session.usePlayerForTesting(player)
    let screen = MediaSession(
      session: session,
      onExit: { _ in coordinator.endSession(session) },
      onSwitchItem: { _, completion in completion(.discarded) })

    screen.start()
    try await signals.waitUntilEngineTakesOver(player)
    signals.finishReading(chapters: [])
    try await waitUntil { screen.state == .playback }

    // 缓冲中：百分比由发布的 `RebufferProgress` 算出，界面和生产代码走同一个来源。
    player.isBufferingForTesting = true
    signals.rebufferProgress = RebufferProgress(bufferedSeconds: 1, targetSeconds: 4)
    try await waitUntil { screen.playbackState.rebufferFraction == 0.25 }
    XCTAssertTrue(screen.playbackState.isBuffering)

    // 量不出恢复目标：仍在缓冲，但退回转圈。
    signals.rebufferProgress = RebufferProgress(bufferedSeconds: 2, targetSeconds: nil)
    try await waitUntil { screen.playbackState.rebufferFraction == nil }
    XCTAssertTrue(screen.playbackState.isBuffering, "量不出恢复目标时仍然算在缓冲")

    // 缓冲结束：即使读数里还有百分比，控制条也不能留着。
    player.isBufferingForTesting = false
    signals.rebufferProgress = RebufferProgress(bufferedSeconds: 3, targetSeconds: 4)
    try await waitUntil { !screen.playbackState.isBuffering && screen.playbackState.rebufferFraction == nil }

    screen.stop()
    coordinator.endCurrentSession()
    await reporter.waitForQueued()
  }

  /// 缓冲中的百分比只靠引擎的 `rebufferProgress` 发布值送到控制条：缓冲中 `isBuffering` 和时钟都不变，
  /// 这条订阅断掉时圆环会停在第一格。删掉 `AetherPlayer` 对 `signals.rebufferProgress` 的订阅，本用例必须转挂。
  func testRebufferProgressSubscriptionDrivesTheControls() async throws {
    let coordinator = makeCoordinator(makeService())
    let reporter = coordinator.reporterForTesting
    let session = try await startEpisodeSession(coordinator)
    session.onFailure = { _ in }
    let signals = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: signals.signals)
    session.usePlayerForTesting(player)
    let screen = MediaSession(
      session: session,
      onExit: { _ in coordinator.endSession(session) },
      onSwitchItem: { _, completion in completion(.discarded) })

    screen.start()
    try await signals.waitUntilEngineTakesOver(player)
    signals.finishReading(chapters: [])
    try await waitUntil { screen.state == .playback }

    // 只推百分比：`isBuffering` 和时钟都不动，控制条只能靠这条订阅刷新。
    player.isBufferingForTesting = true
    signals.rebufferProgress = RebufferProgress(bufferedSeconds: 1, targetSeconds: 4)
    try await waitUntil { screen.playbackState.rebufferFraction == 0.25 }

    signals.rebufferProgress = RebufferProgress(bufferedSeconds: 3, targetSeconds: 4)
    try await waitUntil { screen.playbackState.rebufferFraction == 0.75 }

    screen.stop()
    coordinator.endCurrentSession()
    await reporter.waitForQueued()
  }

  /// 起播遮挡超时撤下、以及播中持续缓冲时，控制条会自动露出进度条展示加载/缓冲指示；
  /// 短暂缓冲抖动不闪烁，用户主动收起或正在浏览补充面板时也不强行打断。
  func testBufferingAndStartupTimeoutRevealProgressWithoutFlicker() async throws {
    let coordinator = makeCoordinator(makeService())
    let reporter = coordinator.reporterForTesting
    let session = try await startEpisodeSession(coordinator)
    session.onFailure = { _ in }
    let signals = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: signals.signals)
    session.usePlayerForTesting(player)
    let shortStartup = DisplayModeGate.Timing(
      loadingResumeDelay: .milliseconds(20), blankLimit: .milliseconds(40),
      loadingTimeout: .milliseconds(50), poll: .milliseconds(10))
    let screen = MediaSession(
      session: session,
      startupTiming: shortStartup,
      onExit: { _ in coordinator.endSession(session) },
      onSwitchItem: { _, completion in completion(.discarded) })
    let viewState = VideoPlayer.ViewState(activityIndicatorDelay: .milliseconds(60))
    viewState.connect(mediaSession: screen)
    defer {
      viewState.disconnect()
      screen.stop()
      coordinator.endCurrentSession()
    }

    screen.start()
    XCTAssertNotNil(screen.startupCover)
    XCTAssertEqual(viewState.presentation, .hidden, "起播遮挡未撤前不提前露出进度条")

    // 起播遮挡超时撤下但播放器仍在加载：立刻接管并露出进度条转圈。
    try await waitUntil { screen.startupCover == nil && viewState.presentation == .progress }

    // 起播就绪并收起控制条。
    try await signals.waitUntilEngineTakesOver(player)
    signals.finishReading(chapters: [])
    try await waitUntil { screen.state == .playback && screen.activity == nil }
    viewState.hideControls()
    XCTAssertEqual(viewState.presentation, .hidden)

    // 短暂缓冲抖动（小于延迟阈值）：不闪烁露出进度条。
    player.isBufferingForTesting = true
    signals.rebufferProgress = RebufferProgress(bufferedSeconds: 1, targetSeconds: 4)
    try await waitUntil { screen.activity == .buffering }
    player.isBufferingForTesting = false
    signals.rebufferProgress = nil
    try await waitUntil { screen.activity == nil }
    try await Task.sleep(for: .milliseconds(90))
    XCTAssertEqual(viewState.presentation, .hidden, "瞬时缓冲恢复后不应闪出进度条")

    // 持续缓冲超过延迟阈值：自动露出进度条。
    player.isBufferingForTesting = true
    signals.rebufferProgress = RebufferProgress(bufferedSeconds: 1, targetSeconds: 4)
    try await waitUntil { viewState.presentation == .progress }

    // 同一轮缓冲中用户按返回键收起进度条：不再反复弹出对抗用户。
    viewState.hideControls()
    XCTAssertEqual(viewState.presentation, .hidden)
    try await Task.sleep(for: .milliseconds(90))
    XCTAssertEqual(viewState.presentation, .hidden)

    // 恢复播放，进入补充面板后再发生缓冲：不强行关闭正在浏览的面板。
    player.isBufferingForTesting = false
    signals.rebufferProgress = nil
    try await waitUntil { screen.activity == nil }
    let supplementID = try XCTUnwrap(viewState.supplements.first?.id)
    viewState.selectedSupplementID = supplementID
    XCTAssertEqual(viewState.presentation, .supplement(supplementID))
    player.isBufferingForTesting = true
    signals.rebufferProgress = RebufferProgress(bufferedSeconds: 1, targetSeconds: 4)
    try await waitUntil { screen.activity == .buffering }
    try await Task.sleep(for: .milliseconds(90))
    XCTAssertEqual(viewState.presentation, .supplement(supplementID), "浏览补充面板期间缓冲不能强行关闭面板")

    viewState.disconnect()
    screen.stop()
    coordinator.endCurrentSession()
    await reporter.waitForQueued()
  }

  func testEngineSeekWithoutPendingUserSeekUpdatesActivity() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSession(coordinator)
    let (screen, signals) = try await startScreenWithEngineStandIn(session, startupTiming: .init(loadingTimeout: .zero))
    let viewState = VideoPlayer.ViewState(activityIndicatorDelay: .zero)
    viewState.connect(mediaSession: screen)
    signals.finishReading(chapters: [])
    try await waitUntil { screen.state == .playback && screen.activity == nil && screen.startupCover == nil }
    signals.isSeeking = true
    try await waitUntil { viewState.showsSeekingIndicator }
    XCTAssertFalse(screen.isSeeking, "没有用户发起的待处理跳转")
    XCTAssertTrue(screen.playbackState.isSeeking)
    XCTAssertEqual(screen.activity, .seeking)
    signals.isSeeking = false
    try await waitUntil { !viewState.showsSeekingIndicator && screen.activity == nil }
    let player = try XCTUnwrap(session.player)
    signals.isSeeking = true
    XCTAssertTrue(player.isSeeking)
    player.handOverForItemReplacement()
    XCTAssertFalse(player.isSeeking, "换条目交接应同步清掉残留的跳转状态")
    signals.isSeeking = true
    XCTAssertTrue(player.isSeeking)
    player.stop()
    XCTAssertFalse(player.isSeeking, "停止播放应同步清掉残留的跳转状态")
    viewState.disconnect()
    screen.stop()
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  /// 慢跳转超过延迟阈值未落定时在进度条显示转圈，开始拖动或跳转落定后立即清除；快跳转在阈值内落定时不闪烁。
  func testDelayedSeekIndicatorShowsOnlyForSlowSeeksAndClearsOnLanding() async throws {
    let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "track-selection", withExtension: "mkv"))
    let prepared = PreparedPlayback(
      connection: stubEmbyConnection,
      stream: PreparedStream(
        item: ServerMediaItem(id: "m1", kind: .movie, name: "片", runtimeSeconds: 6),
        source: ServerMediaSource(id: "src1", container: "mkv", runtimeSeconds: 6),
        sources: [ServerMediaSource(id: "src1", container: "mkv", runtimeSeconds: 6)],
        playSessionID: "ps1",
        primary: PlaybackRoute(kind: .embyDirect, payload: PlaybackPayload(media: .url(fixture))),
        fallbacks: [], capabilities: .all),
      moviePilot: nil)
    let reporter = PlaybackReporter(scope: makePlaybackScope())
    let session = PlaybackSession(
      prepared: prepared, startPosition: 0, reporter: reporter,
      trackStore: TrackMemoryStore(profile: nil), startup: PlaybackStartup(requested: .now))
    let screen = MediaSession(
      session: session,
      onExit: { _ in session.stop() },
      onSwitchItem: { _, completion in completion(.discarded) })
    let slowViewState = VideoPlayer.ViewState(activityIndicatorDelay: .milliseconds(30))
    slowViewState.connect(mediaSession: screen)
    defer {
      slowViewState.disconnect()
      screen.stop()
    }

    screen.start()
    try await waitUntil { screen.state == .playback && screen.canSeek && screen.startupCover == nil }
    XCTAssertFalse(slowViewState.showsSeekingIndicator)

    // 真实跳转经 80ms 合并窗与引擎 seek，在 30ms 延迟阈值后会触发慢跳转转圈，落定后自动清掉。
    XCTAssertTrue(screen.seek(to: .seconds(2)))
    XCTAssertFalse(slowViewState.showsSeekingIndicator, "刚发起跳转时先不闪烁转圈")
    try await waitUntil { slowViewState.showsSeekingIndicator }
    try await waitUntil { !screen.isSeeking && screen.activity == nil && !slowViewState.showsSeekingIndicator }

    // 延迟阈值高于实际跳转耗时：快跳转不闪烁转圈。
    slowViewState.disconnect()
    let fastViewState = VideoPlayer.ViewState(activityIndicatorDelay: .seconds(5))
    fastViewState.connect(mediaSession: screen)
    defer { fastViewState.disconnect() }
    XCTAssertTrue(screen.seek(to: .seconds(3)))
    try await waitUntil { !screen.isSeeking && screen.activity == nil }
    XCTAssertFalse(fastViewState.showsSeekingIndicator, "在延迟阈值内落定的短跳转不应显示转圈")

    // 进入拖动状态会立即清掉慢跳转转圈，避免拖动中同时叠加跳转转圈。
    fastViewState.disconnect()
    let scrubViewState = VideoPlayer.ViewState(activityIndicatorDelay: .milliseconds(20))
    scrubViewState.connect(mediaSession: screen)
    defer { scrubViewState.disconnect() }
    XCTAssertTrue(screen.seek(to: .seconds(1)))
    try await waitUntil { scrubViewState.showsSeekingIndicator }
    scrubViewState.beginScrub()
    XCTAssertFalse(scrubViewState.showsSeekingIndicator, "开始拖动后立即清除慢跳转转圈")
    scrubViewState.discardScrub()

    scrubViewState.disconnect()
    screen.stop()
    await reporter.waitForQueued()
  }

  private func requestPaths(after count: Int) -> [String] {
    PlaybackURLProtocol.stub.requests().dropFirst(count).map { "\($0.method) \($0.url.path)" }
  }

  /// 等被卡住的请求到达替身（最多 2 秒），再多等一会儿，让不该提前发出的请求有机会出现。
  /// 不用固定时长：机器忙时请求可能晚到，固定等待会误判。
  private func waitUntilBlocked(on path: String, after count: Int) async throws {
    for _ in 0..<200 where !requestPaths(after: count).contains(path) {
      try await Task.sleep(for: .milliseconds(10))
    }
    try await Task.sleep(for: .milliseconds(200))
  }

  private func progressEvents(after count: Int) -> [String?] {
    PlaybackURLProtocol.stub.requests().dropFirst(count)
      .filter { $0.url.path.hasSuffix("/Progress") }
      .map { (try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any])?["EventName"] as? String }
  }

  /// 起播一集并让剧集回包带用户数据（停止后才写得回进度）。
  private func startEpisodeSessionWithUserData(
    _ coordinator: PlaybackCoordinator
  ) async throws -> PlaybackSession {
    let session = try await startEpisodeSession(coordinator)
    PlaybackURLProtocol.stub.configure {
      $0.items["lan.playback-tests.local|e1"] =
        #"{"Id":"e1","Type":"Episode","Name":"一","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":1,"UserData":{"PlayCount":1}}"#
    }
    return session
  }

  /// FFmpeg 打开 MKV 时遇到没编进来的封装压缩（zlib 压缩轨）报的错误。字幕轨由引擎自己解压，这行只进日志。
  private func recordCompressedSubtitleTrackWarning(in session: PlaybackSession) {
    session.recordEngineLog("[matroska,webm @ 0x10a8c4000] Unsupported encoding type")
  }

  func testCompressedSubtitleTrackWarningDoesNotChangeTheFailureMessage() async throws {
    // 字幕轨的 zlib 压缩由引擎解压，FFmpeg 仍会报这行；播放失败要按错误类别说，不能归因到 zlib。
    // 逐类覆盖旧实现会改写的失败类别。
    let failures: [(PlaybackFailure, String)] = [
      (
        PlaybackFailure(
          kind: "nativeItemFailed", underlyingDomain: "AVFoundationErrorDomain", underlyingCode: -11821,
          message: "Cannot Decode"), PlaybackFailureMessage.formatUnsupported
      ),
      (PlaybackFailure(kind: "softwarePipelineFailed", message: ""), PlaybackFailureMessage.decodeFailed),
      (PlaybackFailure(kind: "audioBridgeProducedNoOutput", message: ""), PlaybackFailureMessage.audioUndecodable),
      (
        PlaybackFailure(kind: "noPlayableTrackWithinBudget", message: ""),
        PlaybackFailureMessage.formatUnsupported
      ),
      (
        PlaybackFailure(kind: "masterPlaylistRejected", message: ""),
        PlaybackFailureMessage.formatUnsupported
      ),
    ]
    for (failure, expected) in failures {
      let coordinator = makeCoordinator(makeService())
      let session = try await startEpisodeSession(coordinator)
      recordCompressedSubtitleTrackWarning(in: session)
      session.handleCurrent(.failed(failure))

      XCTAssertEqual(coordinator.failure?.message, expected, "失败类别：\(failure.kind ?? "nil")")
      XCTAssertFalse(coordinator.failure?.message.contains("zlib") ?? true, "不能归因到 zlib")
      XCTAssertNil(coordinator.session, "播放失败后结束会话")
    }
  }

  func testTrackIndicesUseAllExternalStreamsBeforeTheVideo() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.playbackInfo = #"""
        {"MediaSources":[{"Id":"src","Protocol":"File","Container":"mkv","DefaultAudioStreamIndex":3,
          "MediaStreams":[
            {"Type":"Subtitle","Index":0,"Codec":"smi","IsExternal":true},
            {"Type":"Audio","Index":1,"Codec":"aac","IsExternal":true,"Language":"en"},
            {"Type":"Video","Index":2,"Codec":"h264"},
            {"Type":"Audio","Index":3,"Codec":"aac","Language":"eng","Title":"main"},
            {"Type":"Audio","Index":4,"Codec":"aac","Language":"eng","Title":"commentary"},
            {"Type":"Subtitle","Index":5,"Codec":"srt","Language":"eng"}]}]}
        """#
    }
    let stream = try await stubEmbyConnection.prepareStream(
      for: ServerMediaItem(id: "e1", kind: .episode), version: .automatic)
    XCTAssertEqual(stream.source.streams.count, 6)
    XCTAssertEqual(stream.source.tracks.map(\.serverStreamIndex), [3, 4, 5])
    XCTAssertEqual(TrackSelectionPolicy(source: stream.source).loadPreferences().audioSourceStreamIndex, 1)
    let map = PlaybackTrackIndexMap(
      source: stream.source, external: stream.primary.payload.externalSubtitles,
      audio: [
        PlayerTrack(id: 1, title: "main", language: "en", codec: "aac"),
        PlayerTrack(id: 2, title: "commentary", language: "en", codec: "aac", isCommentary: true),
      ], subtitles: [PlayerTrack(id: 3, language: "en", codec: "subrip")])
    XCTAssertEqual(map.playerID(3, kind: .audio), 1)
    XCTAssertEqual(map.serverIndex(2, kind: .audio), 4)
    XCTAssertEqual(map.serverIndex(3, kind: .subtitle), 5)
  }

  func testPausedSidecarStyleSwitchKeepsCurrentCueAndPlaybackSession() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).ass")
    defer {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: file)
    }
    let script = ASSSubtitleTests.assHeader + "\n"
      + #"Dialogue: 0,0:00:00.00,0:01:00.00,Default,,0,0,0,,{\pos(192,54)\an8\fs14\b1}车站"# + "\n"
    try script.write(to: file, atomically: true, encoding: .utf8)
    let store = TrackMemoryStore(profile: "a", defaults: defaults)
    store.settings = .init(audio: .english, subtitleStyle: .init(profileID: "large"))
    let video = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "subtitle-selection", withExtension: "mkv"))
    let source = ServerMediaSource(id: "v", container: "mkv")
    let payload = PlaybackPayload(media: .url(video), externalSubtitles: [
      ExternalSubtitle(url: file, language: "zh", formatHint: "ass", serverStreamIndex: 9)
    ])
    let stream = PreparedStream(
      item: ServerMediaItem(id: "m1", kind: .movie), source: source, sources: [source], playSessionID: "v",
      primary: .init(kind: .embyDirect, payload: payload), fallbacks: [], capabilities: .all)
    let reporter = PlaybackReporter(scope: makePlaybackScope())
    let session = PlaybackSession(
      prepared: PreparedPlayback(connection: stubEmbyConnection, stream: stream), startPosition: 0,
      reporter: reporter, trackStore: store, startup: .init(requested: .now))
    let player = session.makePlayer()
    session.start()
    defer { session.stop() }
    try await waitUntil { player.isPlaybackReady && player.textStyleMenu?.supportsEmbedded == true }
    player.pause()
    player.setSubtitleDelay(-0.25)
    try await waitUntil { !player.isPlaying && player.subtitles.snapshot?.text == "车站" }
    let trackID = try XCTUnwrap(player.selectedSubtitleTrackID)
    let generation = player.generation
    let position = player.position
    let before = try XCTUnwrap(player.subtitles.snapshot)
    XCTAssertEqual(before.texts.first?.position, CGPoint(x: 0.5, y: 0.25))
    XCTAssertEqual(before.texts.first?.spans.first?.isBold, true)
    XCTAssertNil(player.assRenderer)
    XCTAssertTrue(session.selectTextStyle(.embedded, trackID: trackID))
    XCTAssertEqual(player.textStyleMenu?.selection, .embedded)
    XCTAssertEqual(
      store.memory(for: session.trackKey).subtitleStyle,
      .init(prefersEmbedded: true, profileID: "large"))
    XCTAssertEqual(store.settings.subtitleStyle, .init(profileID: "large"), "播放器里切换不改账号默认")
    let renderer = try XCTUnwrap(player.assRenderer)
    // 自带样式按「片源时间 − 字幕偏移」取字幕；暂停时片源时间不动，改偏移只改变这一项。
    let timeAtOffset = player.assSubtitleTime
    player.setSubtitleDelay(0.75)
    XCTAssertEqual(player.assSubtitleTime, timeAtOffset - 1, accuracy: 0.0001)
    player.setSubtitleDelay(-0.25)
    XCTAssertEqual(player.assSubtitleTime, timeAtOffset, accuracy: 0.0001)
    let size = CGSize(width: 384, height: 216)
    renderer.setGeometry(frameSize: size, storageSize: size, pixelAspect: 1, scale: 1)
    guard case .image = renderer.render(at: player.assSubtitleTime, force: true) else {
      return XCTFail("暂停时切到自带样式应立即画出当前事件")
    }
    XCTAssertTrue(session.selectTextStyle(.system("classic"), trackID: trackID))
    XCTAssertFalse(player.isRenderingASSSubtitle)
    XCTAssertEqual(player.subtitles.snapshot, before)
    XCTAssertEqual(player.subtitles.delay, -0.25)
    XCTAssertEqual(player.selectedSubtitleTrackID, trackID)
    XCTAssertEqual(player.generation, generation)
    XCTAssertEqual(player.position, position, accuracy: 0.01)
    XCTAssertFalse(player.isPlaying)
    XCTAssertEqual(
      store.memory(for: session.trackKey).subtitleStyle,
      .init(profileID: "classic", hasChosenSystemStyle: true))
    XCTAssertEqual(store.settings.subtitleStyle, .init(profileID: "large"))
    XCTAssertEqual(store.settings.audio, .english)
    session.stop()
    XCTAssertFalse(session.selectTextStyle(.embedded, trackID: trackID))
    XCTAssertEqual(
      store.memory(for: session.trackKey).subtitleStyle?.defaultStyle, .system("classic"))
    XCTAssertEqual(store.settings.subtitleStyle.defaultStyle, .system("large"))
    await reporter.waitForQueued()
  }

  /// 开播后才完成账号核对、迁移补上系统样式：切换样式不能用开播时的快照把迁移结果覆盖掉。
  func testStyleSwitchKeepsStyleMigratedAfterPlaybackStart() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).ass")
    defer {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: file)
    }
    let script = ASSSubtitleTests.assHeader + "\n"
      + #"Dialogue: 0,0:00:00.00,0:01:00.00,Default,,0,0,0,,{\pos(192,54)}车站"# + "\n"
    try script.write(to: file, atomically: true, encoding: .utf8)
    let store = TrackMemoryStore(profile: "a", defaults: defaults)
    store.settings = .init(audio: .english, subtitleStyle: .init())
    let video = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "subtitle-selection", withExtension: "mkv"))
    let source = ServerMediaSource(id: "v", container: "mkv")
    let payload = PlaybackPayload(media: .url(video), externalSubtitles: [
      ExternalSubtitle(url: file, language: "zh", formatHint: "ass", serverStreamIndex: 9)
    ])
    let stream = PreparedStream(
      item: ServerMediaItem(id: "m1", kind: .movie), source: source, sources: [source], playSessionID: "v",
      primary: .init(kind: .embyDirect, payload: payload), fallbacks: [], capabilities: .all)
    let reporter = PlaybackReporter(scope: makePlaybackScope())
    let session = PlaybackSession(
      prepared: PreparedPlayback(connection: stubEmbyConnection, stream: stream), startPosition: 0,
      reporter: reporter, trackStore: store, startup: .init(requested: .now))
    let player = session.makePlayer()
    session.start()
    defer { session.stop() }
    try await waitUntil { player.isPlaybackReady && player.textStyleMenu?.supportsEmbedded == true }
    let trackID = try XCTUnwrap(player.selectedSubtitleTrackID)

    // 核对这时才完成：设备级旧样式可迁，但播放器的偏好仍是开播时的快照。
    defaults.set("large", forKey: "swiftfin.captionProfileID")
    XCTAssertTrue(session.selectTextStyle(.embedded, trackID: trackID))
    XCTAssertEqual(
      store.memory(for: session.trackKey).subtitleStyle,
      .init(prefersEmbedded: true, profileID: "large"),
      "不能拿开播时的快照覆盖刚迁移进来的系统样式")
    XCTAssertEqual(
      store.settings.subtitleStyle, .init(profileID: "large"), "迁移结果留在账号默认里")
    XCTAssertEqual(player.subtitleStyle.profileID, "large", "播放器也要跟上迁移后的值")
    XCTAssertNil(defaults.string(forKey: "swiftfin.captionProfileID"), "迁移落盘后删旧键")
    await reporter.waitForQueued()
  }

  /// SRT 轨上改系统样式不能取消这部片的「自带样式」偏好：同剧下一集的 ASS 轨还要按这个偏好走。
  func testSystemStyleOnTextTrackKeepsEmbeddedPreference() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(suite).srt")
    defer {
      defaults.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: file)
    }
    try "1\n00:00:00,000 --> 00:01:00,000\n车站\n".write(to: file, atomically: true, encoding: .utf8)
    let store = TrackMemoryStore(profile: "a", defaults: defaults)
    store.settings = .init(audio: .english, subtitleStyle: .init(prefersEmbedded: true, profileID: "large"))
    let video = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "subtitle-selection", withExtension: "mkv"))
    let source = ServerMediaSource(id: "v", container: "mkv")
    let payload = PlaybackPayload(media: .url(video), externalSubtitles: [
      ExternalSubtitle(url: file, language: "zh", formatHint: "srt", serverStreamIndex: 9)
    ])
    let stream = PreparedStream(
      item: ServerMediaItem(id: "m1", kind: .movie), source: source, sources: [source], playSessionID: "v",
      primary: .init(kind: .embyDirect, payload: payload), fallbacks: [], capabilities: .all)
    let reporter = PlaybackReporter(scope: makePlaybackScope())
    let session = PlaybackSession(
      prepared: PreparedPlayback(connection: stubEmbyConnection, stream: stream), startPosition: 0,
      reporter: reporter, trackStore: store, startup: .init(requested: .now))
    let player = session.makePlayer()
    session.start()
    defer { session.stop() }
    try await waitUntil { player.isPlaybackReady && player.textStyleMenu != nil }
    XCTAssertEqual(player.textStyleMenu?.supportsEmbedded, false, "SRT 轨没有自带样式")
    let trackID = try XCTUnwrap(player.selectedSubtitleTrackID)

    XCTAssertTrue(session.selectTextStyle(.system("classic"), trackID: trackID))
    XCTAssertEqual(
      store.memory(for: session.trackKey).subtitleStyle,
      .init(prefersEmbedded: true, profileID: "classic", hasChosenSystemStyle: true),
      "SRT 上改系统样式不能取消这部片的自带样式偏好")
    XCTAssertEqual(
      store.settings.subtitleStyle, .init(prefersEmbedded: true, profileID: "large"),
      "账号默认不变")
    XCTAssertTrue(player.subtitleStyle.prefersEmbedded, "播放器要保持同一结论")
    await reporter.waitForQueued()
  }

  /// 样式记忆按片生效：同一部片再播用上次选的样式，另一部片仍用设置里的默认。
  func testTextStyleMemoryIsUsedByTheSameTitleAndNotByAnother() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = TrackMemoryStore(profile: "a", defaults: defaults)
    store.settings = .init(audio: .english, subtitleStyle: .init(profileID: "large"))
    let movie = ServerMediaItem(id: "m1", kind: .movie)
    let identity = try XCTUnwrap(
      TrackMemoryStore.Identity(item: movie, server: stubEmbyConnection.serverName, workTMDBID: nil))
    store.rememberTextStyle(
      .init(prefersEmbedded: true, profileID: "large"),
      for: identity.key, serverKey: identity.serverKey)

    func makeSession(_ item: ServerMediaItem) -> (PlaybackSession, PlaybackReporter) {
      let source = ServerMediaSource(id: "v", container: "mkv")
      let payload = PlaybackPayload(
        media: .url(URL(string: "http://lan.playback-tests.local/Videos/\(item.id)/stream.mkv")!))
      let stream = PreparedStream(
        item: item, source: source, sources: [source], playSessionID: "style-\(item.id)",
        primary: PlaybackRoute(kind: .embyDirect, payload: payload), fallbacks: [],
        capabilities: .all)
      let reporter = PlaybackReporter(scope: makePlaybackScope())
      let session = PlaybackSession(
        prepared: PreparedPlayback(connection: stubEmbyConnection, stream: stream), startPosition: 0,
        reporter: reporter, trackStore: store, startup: .init(requested: .now))
      return (session, reporter)
    }

    let (same, sameReporter) = makeSession(movie)
    let (sameScreen, _) = try await startScreenWithEngineStandIn(same)
    XCTAssertEqual(
      same.player?.subtitleStyle, SubtitleStylePreference(prefersEmbedded: true, profileID: "large"),
      "同一部片再播沿用上次选的样式")
    sameScreen.stop()
    same.stop()
    await sameReporter.waitForQueued()

    let (other, otherReporter) = makeSession(ServerMediaItem(id: "m2", kind: .movie))
    let (otherScreen, _) = try await startScreenWithEngineStandIn(other)
    XCTAssertEqual(
      other.player?.subtitleStyle, SubtitleStylePreference(profileID: "large"),
      "另一部片仍用设置里的默认")
    otherScreen.stop()
    other.stop()
    await otherReporter.waitForQueued()
  }

  /// 样式记忆跟音轨字幕共用一条按片记录：同剧跨集共用，写样式不抹掉轨道，关字幕不抹掉样式。
  func testTextStyleMemorySharesTheSeriesEntryWithTrackMemory() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = TrackMemoryStore(profile: "a", defaults: defaults)
    let first = try XCTUnwrap(
      TrackMemoryStore.Identity(
        item: ServerMediaItem(id: "e1", kind: .episode, seriesID: "s1"), server: "emby",
        workTMDBID: nil))
    let second = try XCTUnwrap(
      TrackMemoryStore.Identity(
        item: ServerMediaItem(id: "e2", kind: .episode, seriesID: "s1"), server: "emby",
        workTMDBID: nil))
    XCTAssertEqual(first.key, second.key, "同一部剧的不同集共用按剧身份")
    let audio = PlayerTrack(id: 1, language: "ja", codec: "aac")
    store.remember(.audio(audio), for: first.key, serverKey: first.serverKey, tracks: [audio])
    store.rememberTextStyle(
      .init(prefersEmbedded: true, profileID: "large"),
      for: second.key, serverKey: second.serverKey)
    XCTAssertEqual(store.memory(for: first.key).audio?.language, "ja", "写样式不能抹掉音轨记忆")
    XCTAssertEqual(
      store.memory(for: second.key).subtitleStyle,
      SubtitleStylePreference(prefersEmbedded: true, profileID: "large"))
    store.remember(.subtitle(nil), for: first.key)
    XCTAssertEqual(
      store.memory(for: second.key).subtitleStyle,
      SubtitleStylePreference(prefersEmbedded: true, profileID: "large"),
      "关字幕不能抹掉样式记忆")
  }

  /// 认出 TMDB 编号后样式随条目从服务器键并进作品键。
  func testTextStyleMemoryFollowsMergedIdentity() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = TrackMemoryStore(profile: "a", defaults: defaults)
    let serverKey = TrackMemoryStore.Key.server(name: "emby", type: "movie", id: "m9")
    let workKey = TrackMemoryStore.Key.tmdb(TMDBRef(type: "movie", id: 9))
    store.rememberTextStyle(.init(prefersEmbedded: true, profileID: "large"), for: serverKey)
    let audio = PlayerTrack(id: 2, language: "eng", codec: "aac")
    store.remember(.audio(audio), for: workKey, serverKey: serverKey, tracks: [audio])
    XCTAssertEqual(
      store.memory(for: workKey).subtitleStyle,
      SubtitleStylePreference(prefersEmbedded: true, profileID: "large"),
      "作品身份接手时不能丢样式")
    XCTAssertEqual(
      store.memory(for: serverKey).subtitleStyle,
      SubtitleStylePreference(prefersEmbedded: true, profileID: "large"), "两种身份都读得到")
  }

  /// 记忆里只有「自带样式」、没落下系统样式时用账号默认补上（设备级旧样式的迁移可能晚到）。
  func testRememberedTextStyleTakesTheDefaultSystemStyleUntilOneIsChosen() async throws {
    XCTAssertEqual(
      SubtitleStylePreference(prefersEmbedded: true).adoptingSystemStyle(from: .init(profileID: "large")),
      .init(prefersEmbedded: true, profileID: "large"))
    XCTAssertEqual(
      SubtitleStylePreference(profileID: "classic").adoptingSystemStyle(from: .init(profileID: "large")),
      .init(profileID: "classic"), "选过的系统样式不被默认改写")
    XCTAssertEqual(
      SubtitleStylePreference(hasChosenSystemStyle: true).adoptingSystemStyle(
        from: .init(profileID: "large")),
      .init(hasChosenSystemStyle: true), "明确选了跟随系统也不补")

    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = TrackMemoryStore(profile: "a", defaults: defaults)
    store.settings = .init(subtitleStyle: .init(profileID: "large"))
    let movie = ServerMediaItem(id: "m5", kind: .movie)
    let identity = try XCTUnwrap(
      TrackMemoryStore.Identity(item: movie, server: stubEmbyConnection.serverName, workTMDBID: nil))
    store.rememberTextStyle(
      .init(prefersEmbedded: true), for: identity.key, serverKey: identity.serverKey)

    let source = ServerMediaSource(id: "v", container: "mkv")
    let payload = PlaybackPayload(
      media: .url(URL(string: "http://lan.playback-tests.local/Videos/m5/stream.mkv")!))
    let stream = PreparedStream(
      item: movie, source: source, sources: [source], playSessionID: "style-default",
      primary: PlaybackRoute(kind: .embyDirect, payload: payload), fallbacks: [], capabilities: .all)
    let reporter = PlaybackReporter(scope: makePlaybackScope())
    let session = PlaybackSession(
      prepared: PreparedPlayback(connection: stubEmbyConnection, stream: stream), startPosition: 0,
      reporter: reporter, trackStore: store, startup: .init(requested: .now))
    let (screen, _) = try await startScreenWithEngineStandIn(session)
    XCTAssertEqual(
      session.player?.subtitleStyle,
      SubtitleStylePreference(prefersEmbedded: true, profileID: "large"),
      "没记过系统样式时用账号默认补上")
    screen.stop()
    session.stop()
    await reporter.waitForQueued()
  }

  /// 账号补核后迁移补写的样式要跟到正在播放的播放器，不需要重新载入或再切一次样式。
  func testStyleMigratedAfterPlaybackStartReachesThePlayingPlayer() async throws {
    let service = APIService.isolatedTestingInstance()
    let account = Token(
      access_token: "style-live", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true, "subscribe": true, "manage": true],
      user_id: 71, user_name: "style-live", avatar: nil)
    service.replaceSessionForTesting(
      baseURL: "https://style-live.local", token: account.access_token, currentUser: account)
    let store = TrackMemoryStore(accountData: service.accountData)
    store.settings = .init(audio: .english)
    let source = ServerMediaSource(id: "v", container: "mkv")
    let payload = PlaybackPayload(
      media: .url(URL(string: "http://lan.playback-tests.local/Videos/m1/stream.mkv")!))
    let stream = PreparedStream(
      item: ServerMediaItem(id: "m1", kind: .movie), source: source, sources: [source],
      playSessionID: "style-live", primary: PlaybackRoute(kind: .embyDirect, payload: payload),
      fallbacks: [], capabilities: .all)
    let reporter = PlaybackReporter(scope: PlaybackScope(apiService: service))
    let session = PlaybackSession(
      prepared: PreparedPlayback(connection: stubEmbyConnection, stream: stream), startPosition: 0,
      reporter: reporter, trackStore: store, startup: .init(requested: .now))
    let (screen, _) = try await startScreenWithEngineStandIn(session)
    let player = screen.enginePlayer
    defer { screen.stop() }
    XCTAssertNil(player.subtitleStyle.profileID)

    // 补核完成，设备级旧样式迁进账号设置：正在播放的播放器要跟上，但不能算用户表过态。
    store.settings = .init(audio: .english, subtitleStyle: .init(profileID: "large"))
    try await waitUntil { player.subtitleStyle.profileID == "large" }
    XCTAssertFalse(player.subtitleStyle.hasChosenSystemStyle, "迁移补上的样式不算用户表过态")
    session.stop()
    await reporter.waitForQueued()
  }

  /// 光盘副标题上切文本样式不能写正片记忆，也不改账号默认。
  func testDiscSubtitleTextStyleSwitchKeepsMainTitleMemory() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = TrackMemoryStore(profile: "a", defaults: defaults)
    store.settings = .init(audio: .english, subtitleStyle: .init(profileID: "large"))
    let source = ServerMediaSource(id: "iso", container: "iso", runtimeSeconds: 7200)
    let item = ServerMediaItem(
      id: "e1", kind: .movie, name: "片", runtimeSeconds: 7200, externalIDs: ["tmdb": "700"])
    let stream = PreparedStream(
      item: item, source: source, sources: [source], playSessionID: "disc-style",
      primary: PlaybackRoute(
        kind: .embyDirect,
        payload: PlaybackPayload(
          media: .url(URL(string: "http://lan.playback-tests.local/Videos/e1/stream.iso?Static=true")!))),
      fallbacks: [], capabilities: .all)
    let reporter = PlaybackReporter(scope: makePlaybackScope())
    let session = PlaybackSession(
      prepared: PreparedPlayback(connection: stubEmbyConnection, stream: stream), startPosition: 0,
      reporter: reporter, trackStore: store, startup: .init(requested: .now))
    let (screen, signals) = try await startScreenWithEngineStandIn(session)
    let player = screen.enginePlayer
    defer { screen.stop() }
    signals.discTitles = [.init(id: 0, durationSeconds: 7200), .init(id: 1, durationSeconds: 300)]
    signals.selectedDiscTitleID = 0
    signals.finishReading(chapters: [])
    try await waitUntil { screen.canControlPlayback }
    let mainKey = try XCTUnwrap(session.trackKey)
    store.rememberTextStyle(
      .init(prefersEmbedded: true, profileID: "large"), for: mainKey)

    screen.selectDiscTitle(1)
    XCTAssertTrue(session.isPlayingExtra, "光盘副标题算离开正片")
    try await signals.waitUntilEngineTakesOver(player)
    XCTAssertEqual(
      player.subtitleStyle, SubtitleStylePreference(profileID: "large"), "副标题只看账号默认")

    let trackID = 9
    signals.subtitleTracks = [
      TrackInfo(id: trackID, name: "SRT", codec: "subrip", language: "zh", isDefault: true)
    ]
    player.selectSubtitleTrack(trackID)
    signals.activeSubtitleTrackIndex = trackID
    try await waitUntil { player.textStyleMenu != nil }
    XCTAssertTrue(session.selectTextStyle(.system("classic"), trackID: trackID))
    XCTAssertEqual(
      store.memory(for: mainKey).subtitleStyle,
      SubtitleStylePreference(prefersEmbedded: true, profileID: "large"),
      "副标题上切样式不能改正片记忆")
    XCTAssertEqual(store.settings.subtitleStyle, .init(profileID: "large"), "也不改账号默认")
    session.stop()
    await reporter.waitForQueued()
  }

  func testConflictingServerAudioChannelsFallBackToFileDefaultAndReportActualTrack() async throws {
    let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "track-selection", withExtension: "mkv"))
    let declared = #"""
      {"Id":"v","Container":"mkv","DefaultAudioStreamIndex":2,"MediaStreams":[
        {"Type":"Video","Index":0,"Codec":"h264"},
        {"Type":"Audio","Index":1,"Codec":"aac","Language":"eng","Channels":2,"IsDefault":true},
        {"Type":"Audio","Index":2,"Codec":"aac","Language":"jpn","Channels":6}]}
      """#
    let source = try JSONDecoder().decode(EmbyMediaSource.self, from: Data(declared.utf8)).serverSource()
    let stream = PreparedStream(
      item: ServerMediaItem(id: "e1", kind: .episode, seriesID: "s1"),
      source: source, sources: [source], playSessionID: "v",
      primary: .init(kind: .embyDirect, payload: PlaybackPayload(media: .url(fixture))), fallbacks: [], capabilities: .all)
    let reporter = PlaybackReporter(scope: makePlaybackScope())
    let session = PlaybackSession(prepared: PreparedPlayback(connection: stubEmbyConnection, stream: stream),
      startPosition: 0, reporter: reporter, trackStore: .init(profile: nil), startup: .init(requested: .now))
    let player = session.makePlayer()
    session.start()
    defer { session.stop() }
    XCTAssertEqual(player.loadedPreferences?.audioSourceStreamIndex, 2)
    try await waitUntil { player.isPlaybackReady && player.loadReturnedAt != nil && player.reportedTracks.audio != nil }
    XCTAssertEqual(player.audioTracks.first(where: { $0.id == 2 })?.channels, 2)
    XCTAssertEqual(source.tracks.first(where: { $0.serverStreamIndex == 2 })?.channels, 6)
    await reporter.waitForQueued()
    let report = try lastPlaybackRequestBody(path: "/Sessions/Playing/Progress")
    XCTAssertEqual(player.selectedAudioTrackID, 1)
    XCTAssertEqual(report["AudioStreamIndex"] as? Int, 1)
    session.stop()
    await reporter.waitForQueued()
    let stopped = try lastPlaybackRequestBody(path: "/Sessions/Playing/Stopped")
    XCTAssertEqual(stopped["AudioStreamIndex"] as? Int, 1)
  }

  /// duplicate-tracks.mkv 由 track-selection.mkv 复制一条字幕、将音轨和字幕语言均设为 chi 得到。
  /// 每类两条轨道只有文件默认标记不同，服务器无法提供一一对应的上报序号。
  func testSecondIdenticalAudioAndSubtitleSurviveReopeningThePlayer() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let fixture = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "duplicate-tracks", withExtension: "mkv"))
    let source = ServerMediaSource(id: "dup", container: "mkv", tracks: [
      ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "aac", language: "chi"),
      ServerTrack(kind: .audio, serverStreamIndex: 2, position: 2, codec: "aac", language: "chi"),
      ServerTrack(kind: .subtitle, serverStreamIndex: 3, position: 3, codec: "srt", language: "chi"),
      ServerTrack(kind: .subtitle, serverStreamIndex: 4, position: 4, codec: "srt", language: "chi"),
    ], defaultAudioStreamIndex: 1, defaultSubtitleStreamIndex: 3)
    let reporter = PlaybackReporter(scope: makePlaybackScope())
    for reopening in [false, true] {
      let store = TrackMemoryStore(profile: "a", defaults: defaults)
      let stream = PreparedStream(
        item: ServerMediaItem(id: "m1", kind: .movie), source: source, sources: [source], playSessionID: "dup",
        primary: .init(kind: .embyDirect, payload: PlaybackPayload(media: .url(fixture))), fallbacks: [], capabilities: .all)
      let session = PlaybackSession(
        prepared: PreparedPlayback(connection: stubEmbyConnection, stream: stream),
        startPosition: 0, reporter: reporter, trackStore: store, startup: .init(requested: .now))
      let player = session.makePlayer()
      let key = try XCTUnwrap(session.trackKey)
      defer { session.stop() }
      session.start()
      try await waitUntil {
        player.isPlaybackReady && player.loadReturnedAt != nil && player.selectedAudioTrackID == (reopening ? 2 : 1)
          && player.selectedSubtitleTrackID == (reopening ? 4 : 3)
      }
      if !reopening {
        let item = MediaPlayerItem(baseItem: BaseItemDto(id: "m1"), source: source, player: player, startSeconds: 0)
        item.setSubtitleTrack(index: 4, secondary: false)
        try await waitUntil { store.memory(for: key).subtitleOrdinal?.offset == 1 }
        item.selectedAudioStreamIndex = 2
        try await waitUntil { store.memory(for: key).audioOrdinal?.offset == 1 }
      }
      XCTAssertEqual(store.memory(for: key).audioOrdinal?.count, 2)
      XCTAssertEqual(store.memory(for: key).subtitleOrdinal?.count, 2)
      XCTAssertEqual(player.selectedAudioTrackID, 2)
      XCTAssertEqual(player.selectedSubtitleTrackID, 4)
      session.stop()
      await reporter.waitForQueued()
      let stop = try lastPlaybackRequestBody(path: "/Sessions/Playing/Stopped")
      XCTAssertNil(stop["AudioStreamIndex"])
      XCTAssertNil(stop["SubtitleStreamIndex"])
    }
  }

  // 沿用 subtitle-selection.mkv 的画面和字幕，另加英语（默认）和日语两条静音 AAC。
  func testTrackConfirmationMemoryReportingAndReloadThroughPlayer() async throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = TrackMemoryStore(profile: "a", defaults: defaults)
    store.settings = .init(audio: .french)
    let video = try XCTUnwrap(Bundle(for: Self.self).url(forResource: "track-selection", withExtension: "mkv"))
    func playback(_ item: String, _ version: String) -> PreparedPlayback {
      let source = ServerMediaSource(
        id: version, container: "mkv", tracks: [
          ServerTrack(kind: .audio, serverStreamIndex: 1, position: 1, codec: "aac", language: "eng", isDefault: true),
          ServerTrack(kind: .audio, serverStreamIndex: 2, position: 2, codec: "aac", language: "jpn"),
          ServerTrack(kind: .subtitle, serverStreamIndex: 3, position: 3, codec: "srt", language: "eng", isDefault: true),
        ], defaultAudioStreamIndex: 2, defaultSubtitleStreamIndex: 3)
      let stream = PreparedStream(
        item: ServerMediaItem(id: item, kind: .episode, seriesID: "s1"),
        source: source, sources: [source], playSessionID: version,
        primary: .init(kind: .embyDirect, payload: PlaybackPayload(media: .url(video))), fallbacks: [], capabilities: .all)
      return PreparedPlayback(connection: stubEmbyConnection, stream: stream)
    }
    let reporter = PlaybackReporter(scope: makePlaybackScope())
    let session = PlaybackSession(prepared: playback("e1", "v1"), startPosition: 0, reporter: reporter,
      trackStore: store, startup: .init(requested: .now))
    let player = session.makePlayer()
    defer { session.stop() }
    func reports(_ suffix: String) -> [[String: Any]] {
      PlaybackURLProtocol.stub.requests().filter { $0.url.path == "/Sessions/Playing" + suffix }
        .compactMap { try? JSONSerialization.jsonObject(with: $0.body) as? [String: Any] }
    }
    session.start()
    XCTAssertEqual(player.reportedTracks, .init(), "未决定的字幕不能上报为关闭")
    XCTAssertEqual(player.loadedPreferences?.audioSourceStreamIndex, 2, "片源音轨全标了语言且无法语时起播前直接用服务器默认轨")
    try await waitUntil { player.reportedTracks == .init(audio: 2, subtitle: 3) }
    await reporter.waitForQueued()
    let start = try XCTUnwrap(reports("").first)
    XCTAssertNil(start["AudioStreamIndex"])
    XCTAssertNil(start["SubtitleStreamIndex"])
    let initial = try XCTUnwrap(reports("/Progress").last)
    XCTAssertEqual(initial["EventName"] as? String, "TimeUpdate")
    XCTAssertEqual(initial["AudioStreamIndex"] as? Int, 2)
    XCTAssertEqual(initial["SubtitleStreamIndex"] as? Int, 3)
    XCTAssertEqual(store.memory(for: session.trackKey), .init(), "自动纠正不能形成记忆")
    let item = MediaPlayerItem(
      baseItem: BaseItemDto(id: "e1"), source: session.mediaSource, player: player, startSeconds: 0)
    item.setSubtitlesEnabled(false)
    XCTAssertEqual(store.memory(for: session.trackKey).subtitle, .off)
    item.selectedAudioStreamIndex = 1
    XCTAssertNil(player.reportedTracks.audio, "管线切换前不提前上报目标音轨")
    try await waitUntil { player.reportedTracks == .init(audio: 1, subtitle: -1) }
    XCTAssertEqual(store.memory(for: session.trackKey).audio?.language, "en")
    try await player.reloadAtCurrentPositionForTesting()
    try await waitUntil { player.reportedTracks == .init(audio: 1, subtitle: -1) }
    await reporter.waitForQueued()
    XCTAssertEqual(reports("").count, 1)
    let progress = reports("/Progress")
    XCTAssertEqual(progress.filter { $0["EventName"] as? String == "TimeUpdate" }.count, 1)
    let subtitle = try XCTUnwrap(progress.first { $0["EventName"] as? String == "SubtitleTrackChange" })
    XCTAssertEqual(subtitle["AudioStreamIndex"] as? Int, 2)
    XCTAssertEqual(subtitle["SubtitleStreamIndex"] as? Int, -1)
    let audio = try XCTUnwrap(progress.first { $0["EventName"] as? String == "AudioTrackChange" })
    XCTAssertEqual(audio["AudioStreamIndex"] as? Int, 1)
    XCTAssertEqual(audio["SubtitleStreamIndex"] as? Int, -1)
    for (id, version) in [("e2", "v2"), ("e2", "v3")] {
      session.replaceItem(with: playback(id, version), transition: .item(0), startup: .init(requested: .now))
      session.start()
      XCTAssertNil(player.firstFrameAt)
      XCTAssertEqual(player.reportedTracks, .init())
      XCTAssertEqual(player.loadedPreferences?.audioSourceStreamIndex, 1)
      try await waitUntil { player.reportedTracks == .init(audio: 1, subtitle: -1) }
    }
    session.stop()
    await reporter.waitForQueued()
    XCTAssertEqual(reports("").count, 3)
    let stops = reports("/Stopped")
    XCTAssertEqual(stops.compactMap { $0["PlaySessionId"] as? String }, ["v1", "v2", "v3"])
    XCTAssertEqual(stops.compactMap { $0["AudioStreamIndex"] as? Int }, [1, 1, 1])
    XCTAssertEqual(stops.compactMap { $0["SubtitleStreamIndex"] as? Int }, [-1, -1, -1])
  }

  func testQueuedTrackChangesSurviveTimeUpdatesAndStop() async throws {
    let reporter = PlaybackReporter(scope: makePlaybackScope())
    let item = PlaybackReporter.Item(server: stubEmbyConnection.reportingServer, userID: "u", itemID: "i")
    var sent: [String] = []
    reporter.enqueue(.start, for: item) { sent.append("start") }
    reporter.enqueue(.tracks, for: item) { sent.append("initial") }
    reporter.enqueue(.tracks, for: item) { sent.append("audio") }
    reporter.enqueue(.progress, for: item) { sent.append("time") }
    reporter.enqueue(.tracks, for: item) { sent.append("subtitle") }
    reporter.enqueue(.progress, for: item) { sent.append("time") }
    reporter.enqueue(.finish, for: item) { sent.append("stop") }
    await reporter.waitForQueued()
    XCTAssertEqual(sent, ["start", "initial", "audio", "subtitle", "stop"])
  }

  func testReportsOfOnePlaybackAreSentInOrderWithEventNames() async throws {
    let coordinator = makeCoordinator(makeService())
    let reporter = coordinator.reporterForTesting
    let session = try await startEpisodeSessionWithUserData(coordinator)
    let before = PlaybackURLProtocol.stub.requests().count

    session.itemDidLoadForTesting()
    await reporter.waitForQueued()
    session.handleCurrent(.statusChanged(.paused))
    await reporter.waitForQueued()
    session.handleCurrent(.statusChanged(.playing))
    await reporter.waitForQueued()
    coordinator.endSession(session)
    await reporter.waitForQueued()

    XCTAssertEqual(
      requestPaths(after: before),
      [
        "POST /Sessions/Playing", "POST /Sessions/Playing/Progress", "POST /Sessions/Playing/Progress",
        "POST /Sessions/Playing/Stopped", "GET /Users/u-admin/Items/e1", "POST /Users/u-admin/Items/e1/UserData",
      ])
    XCTAssertEqual(progressEvents(after: before), ["Pause", "Unpause"])
  }

  func testStopIsNotQueuedBehindStaleProgressWhileStartIsSlow() async throws {
    let coordinator = makeCoordinator(makeService())
    let reporter = coordinator.reporterForTesting
    let session = try await startEpisodeSessionWithUserData(coordinator)
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure { $0.reportStartGate = gate }
    let before = PlaybackURLProtocol.stub.requests().count

    // “开始”上报卡在网络上时连续暂停、继续，再退出。
    session.itemDidLoadForTesting()
    session.handleCurrent(.statusChanged(.paused))
    session.handleCurrent(.statusChanged(.playing))
    session.handleCurrent(.statusChanged(.paused))
    coordinator.endSession(session)
    try await waitUntilBlocked(on: "POST /Sessions/Playing", after: before)
    let whileBlocked = requestPaths(after: before)
    gate.signal()
    await reporter.waitForQueued()

    XCTAssertEqual(whileBlocked, ["POST /Sessions/Playing"], "开始上报没完成前，后面的上报都不能先发")
    XCTAssertEqual(
      requestPaths(after: before),
      [
        "POST /Sessions/Playing", "POST /Sessions/Playing/Stopped", "GET /Users/u-admin/Items/e1",
        "POST /Users/u-admin/Items/e1/UserData",
      ],
      "还没发出的进度被停止取代，停止上报不排在过期进度后面")
  }

  func testQueuedProgressKeepsOnlyTheLatest() async throws {
    let coordinator = makeCoordinator(makeService())
    let reporter = coordinator.reporterForTesting
    let session = try await startEpisodeSessionWithUserData(coordinator)
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure { $0.reportStartGate = gate }
    let before = PlaybackURLProtocol.stub.requests().count

    session.itemDidLoadForTesting()
    for isPaused in [true, false, true, false] {
      session.handleCurrent(.statusChanged(isPaused ? .paused : .playing))
    }
    gate.signal()
    await reporter.waitForQueued()

    XCTAssertEqual(
      requestPaths(after: before), ["POST /Sessions/Playing", "POST /Sessions/Playing/Progress"],
      "Emby 慢时积压的进度只发最新一条")
    XCTAssertEqual(progressEvents(after: before), ["Unpause"])
    coordinator.endSession(session)
    await reporter.waitForQueued()
  }

  func testNextPlaybackWaitsForPreviousWriteBack() async throws {
    let coordinator = makeCoordinator(makeService())
    let reporter = coordinator.reporterForTesting
    let first = try await startEpisodeSessionWithUserData(coordinator)
    first.itemDidLoadForTesting()
    await reporter.waitForQueued()
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure { $0.reportStoppedGate = gate }
    let before = PlaybackURLProtocol.stub.requests().count

    // 退出后马上重新播放同一集，而上一次的停止上报还卡在网络上。
    coordinator.endSession(first)
    coordinator.play(.serverItem(serverName: "emby", itemID: "e1"))
    let resolve = try XCTUnwrap(coordinator.resolveTaskForTesting)
    try await waitUntilBlocked(on: "POST /Sessions/Playing/Stopped", after: before)
    let whileBlocked = requestPaths(after: before)
    PlaybackURLProtocol.stub.configure { $0.reportStoppedGate = nil }
    gate.signal()
    await resolve.value
    let second = try XCTUnwrap(coordinator.session)
    second.itemDidLoadForTesting()
    await reporter.waitForQueued()

    XCTAssertEqual(whileBlocked, ["POST /Sessions/Playing/Stopped"], "上一次的写回没发完，这次不能先读条目的续播点")
    // 播放界面的信息要按剧的外部编号查 MoviePilot，先读剧条目；它和读播放信息同时进行，先后不定，单独核对。
    let paths = requestPaths(after: before)
    let seriesLookup = "GET /Users/u-admin/Items/s1"
    XCTAssertEqual(
      paths.filter { $0 != seriesLookup },
      [
        "POST /Sessions/Playing/Stopped", "GET /Users/u-admin/Items/e1", "POST /Users/u-admin/Items/e1/UserData",
        "GET /Users/u-admin/Items/e1", "POST /Items/e1/PlaybackInfo", "POST /Sessions/Playing",
      ])
    let lookupIndex = try XCTUnwrap(paths.firstIndex(of: seriesLookup))
    XCTAssertGreaterThan(lookupIndex, try XCTUnwrap(paths.lastIndex(of: "GET /Users/u-admin/Items/e1")), "也要等写回发完")
    coordinator.endSession(second)
    await reporter.waitForQueued()
  }

  func testCancellingWhileWaitingForPreviousWriteBackStopsAtOnce() async throws {
    let coordinator = makeCoordinator(makeService())
    let reporter = coordinator.reporterForTesting
    let first = try await startEpisodeSessionWithUserData(coordinator)
    first.itemDidLoadForTesting()
    await reporter.waitForQueued()
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure { $0.reportStoppedGate = gate }

    coordinator.endSession(first)
    coordinator.play(.serverItem(serverName: "emby", itemID: "e1"))
    let resolve = try XCTUnwrap(coordinator.resolveTaskForTesting)
    try await Task.sleep(for: .milliseconds(100))
    let clock = ContinuousClock()
    let cancelledAt = clock.now
    coordinator.cancelResolving()
    await resolve.value
    let elapsed = clock.now - cancelledAt
    gate.signal()
    await reporter.waitForQueued()

    XCTAssertLessThan(elapsed, .seconds(2), "取消不必等上一次的写回（最多 \(PlaybackCoordinator.pendingReportWait)）")
    XCTAssertNil(coordinator.session)
    XCTAssertNil(coordinator.failure)
  }

  func testLeavingForegroundSavesProgressWithoutStopping() async throws {
    let coordinator = makeCoordinator(makeService())
    let reporter = coordinator.reporterForTesting
    let session = try await startEpisodeSessionWithUserData(coordinator)
    session.itemDidLoadForTesting()
    await reporter.waitForQueued()
    let before = PlaybackURLProtocol.stub.requests().count

    coordinator.saveProgressForBackground()
    await reporter.waitForQueued()

    XCTAssertEqual(
      requestPaths(after: before), ["GET /Users/u-admin/Items/e1", "POST /Users/u-admin/Items/e1/UserData"],
      "只写回观看进度，不上报停止")
    XCTAssertTrue(coordinator.session === session, "播放继续")
    XCTAssertFalse(session.isStopped)

    coordinator.endSession(session)
    await reporter.waitForQueued()
    XCTAssertEqual(
      requestPaths(after: before).suffix(3),
      ["POST /Sessions/Playing/Stopped", "GET /Users/u-admin/Items/e1", "POST /Users/u-admin/Items/e1/UserData"],
      "之后退出照常上报停止并写回")
  }

  func testSwitchingEpisodeReplacesItemAndKeepsPlayerScreen() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSession(coordinator)
    let player = session.makePlayer()
    var result: PlaybackCoordinator.SwitchResult?

    coordinator.switchItem(to: "e2", startPosition: 0, in: session) { result = $0 }
    await coordinator.switchTaskForTesting?.value

    guard case .switched = result else { return XCTFail("应切到下一集，实际 \(String(describing: result))") }
    XCTAssertTrue(coordinator.session === session, "同一个会话，全屏界面不重新弹出")
    XCTAssertFalse(session.isStopped)
    XCTAssertTrue(session.player === player, "复用同一个播放器")
    XCTAssertEqual(session.streamURL?.path, "/Videos/e2/stream.mkv")
    XCTAssertEqual(session.item.id, "e2")
    XCTAssertNil(coordinator.failure)

    coordinator.endSession(session)
    XCTAssertNil(coordinator.session)
    XCTAssertTrue(session.isStopped)
  }

  func testRapidSecondSwitchSupersedesFirstWithoutEarlyCompletion() async throws {
    let coordinator = makeCoordinator(makeService())
    let first = try await startEpisodeSession(coordinator)
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure { $0.playbackInfoGate = gate }
    var results: [PlaybackCoordinator.SwitchResult] = []

    coordinator.switchItem(to: "e2", in: first) { results.append($0) }
    let replaced = try XCTUnwrap(coordinator.switchTaskForTesting)
    coordinator.switchItem(to: "e2", in: first) { results.append($0) }
    let latest = try XCTUnwrap(coordinator.switchTaskForTesting)
    await replaced.value

    XCTAssertTrue(results.isEmpty, "被替换的切换不回报，界面保持加载状态")
    XCTAssertEqual(coordinator.switchTaskForTesting, latest, "旧任务结束不能清掉新任务")
    XCTAssertEqual(first.item.id, "e1")
    gate.signal()
    gate.signal()
    await latest.value

    XCTAssertEqual(results.count, 1)
    guard case .switched = results.first else { return XCTFail("应切到下一集，实际 \(results)") }
    XCTAssertTrue(coordinator.session === first)
    XCTAssertEqual(first.item.id, "e2")
    XCTAssertNil(coordinator.switchTaskForTesting)
    coordinator.endCurrentSession()
  }

  func testAccountChangeDuringSwitchPublishesNothing() async throws {
    let (coordinator, first, result) = try await switchDuringAccountUpdate(switchingUser: true)
    defer { coordinator.endCurrentSession() }
    guard case .discarded = result else { return XCTFail("账号切换后不应发布，实际 \(String(describing: result))") }
    XCTAssertEqual(first.item.id, "e1", "没有换成新条目")
    XCTAssertFalse(first.isStopped)
  }

  func testSameAccountTokenRefreshDuringSwitchContinuesInOriginalSession() async throws {
    let (coordinator, first, result) = try await switchDuringAccountUpdate(switchingUser: false)
    defer { coordinator.endCurrentSession() }
    guard case .switched = result else { return XCTFail("同账号换票后应切到下一集，实际 \(String(describing: result))") }
    XCTAssertTrue(coordinator.session === first)
    XCTAssertEqual(first.item.id, "e2")
    XCTAssertFalse(first.isStopped)
    XCTAssertNil(coordinator.failure)
  }

  private func switchDuringAccountUpdate(switchingUser: Bool) async throws
    -> (PlaybackCoordinator, PlaybackSession, PlaybackCoordinator.SwitchResult?)
  {
    let service = makeService()
    let coordinator = makeCoordinator(service)
    let first = try await startEpisodeSession(coordinator)
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure { $0.playbackInfoGate = gate }
    let before = PlaybackURLProtocol.stub.requests().count
    var result: PlaybackCoordinator.SwitchResult?

    coordinator.switchItem(to: "e2", in: first) { result = $0 }
    let task = try XCTUnwrap(coordinator.switchTaskForTesting)
    try await waitUntil {
      PlaybackURLProtocol.stub.requests().dropFirst(before).contains { $0.url.path.hasSuffix("/Items/e2/PlaybackInfo") }
    }
    XCTAssertEqual(first.item.id, "e1")
    XCTAssertNil(result)
    let original = service.session
    replacePlaybackAccount(on: service, switchingUser: switchingUser)
    XCTAssertNotEqual(service.session.credentialID, original.credentialID)
    XCTAssertEqual(service.session.instanceID == original.instanceID, !switchingUser)
    gate.signal()
    await task.value

    XCTAssertNil(coordinator.switchTaskForTesting)
    return (coordinator, first, result)
  }

  func testCancelDuringResolveKeepsNothing() async throws {
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.movie()]
      $0.playbackInfo = Self.playbackInfo()
      $0.usersGate = gate
    }
    let coordinator = makeCoordinator(makeService())
    coordinator.play(.serverItem(serverName: "emby", itemID: "m1"))
    let task = try XCTUnwrap(coordinator.resolveTaskForTesting)
    coordinator.cancelResolving()
    XCTAssertFalse(coordinator.isResolving)
    gate.signal()
    await task.value
    XCTAssertNil(coordinator.session)
    XCTAssertNil(coordinator.failure)
    XCTAssertFalse(coordinator.isResolving)
  }
}

// MARK: - 按集播放（MoviePilot 集列表 + Emby 替身）

extension PlaybackCoordinatorTests {
  private static let lan = "lan.playback-tests.local"

  private static func series(id: String = "s1", tmdb: String = "100") -> String {
    #"{"Id":"\#(id)","Type":"Series","Name":"长风渡","ProviderIds":{"Tmdb":"\#(tmdb)"}}"#
  }

  /// Emby 上的一集：`tmdb` 是 TMDB 单集 ID，`season`/`episode` 是文件的季集号。
  private static func embyEpisode(_ id: String, season: Int, episode: Int, tmdb: Int?) -> String {
    let ids = tmdb.map { #","ProviderIds":{"Tmdb":"\#($0)"}"# } ?? ""
    return #"{"Id":"\#(id)","Type":"Episode","Name":"Emby 集名","SeriesName":"长风渡","ParentIndexNumber":\#(season),"IndexNumber":\#(episode)\#(ids)}"#
  }

  /// 适配器转换后的同一集。
  private static func serverEpisode(_ id: String, season: Int, episode: Int, tmdb: Int?) throws -> ServerMediaItem {
    try JSONDecoder().decode(EmbyItem.self, from: Data(embyEpisode(id, season: season, episode: episode, tmdb: tmdb).utf8))
      .serverItem(defaultKind: .episode)
  }

  private static func embyEpisodes(_ episodes: String...) -> String {
    #"{"Items":[\#(episodes.joined(separator: ","))]}"#
  }

  /// 剧集组第 1 季：组内第 10 集是 TMDB 单集 555（原第 2 季第 3 集），第 11 集是 556，第 12 集是 557。
  private static let groupSeason1 =
    #"[{"id":555,"season_number":2,"episode_number":10,"name":"重逢"},{"id":556,"season_number":2,"episode_number":11,"name":"离别"},{"id":557,"season_number":2,"episode_number":12,"name":"归来"}]"#

  /// 剧集组第 2 季：第 1 集（TMDB 601）还不在服务器上。
  private static let groupSeason2 = #"[{"id":601,"season_number":3,"episode_number":1,"name":"新篇"}]"#

  private func context(
    group: String? = "g1", libraryServer: String? = nil, libraryItemID: String = "s1"
  ) -> EpisodePlaybackContext {
    EpisodePlaybackContext(
      media: MediaInfo(tmdb_id: 100, source: "themoviedb", media_id: "100", title: "长风渡", type: "电视剧"),
      episodeGroup: group, seasons: [1, 2],
      libraryItem: libraryServer.map { MediaServerItemRef(itemID: libraryItemID, server: $0) })!
  }

  private func groupEpisode(_ index: Int) throws -> MoviePilotEpisode {
    try groupSeason1()[index]
  }

  /// 详情页剧集组第 1 季的集列表。
  private func groupSeason1() throws -> [MoviePilotEpisode] {
    let episodes = try JSONDecoder().decode([TmdbEpisode].self, from: Data(Self.groupSeason1.utf8))
    return MoviePilotEpisode.list(episodes, season: 1)
  }

  /// 详情页上选的组内第 `index` 集，带着它所在的那一季。
  private func queued(_ index: Int, _ context: EpisodePlaybackContext? = nil) throws -> QueuedEpisode {
    QueuedEpisode(context: context ?? self.context(), episode: try groupEpisode(index), seasonEpisodes: try groupSeason1())
  }

  private func queueEntry(_ index: Int, item: ServerMediaItem) throws -> EpisodeQueueEntry {
    EpisodeQueueEntry(episode: try groupEpisode(index), item: item, seasonEpisodes: try groupSeason1())
  }

  /// 一台 Emby：剧 s1 的文件按 TMDB 默认顺序命名，S1E10 是另一集（TMDB 777），S2E3 才是组内第 10 集（555）。
  private func configureDefaultOrderLibrary() {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.lan))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.providerSearch = ["\(Self.lan)|tmdb.100": Self.series()]
      $0.episodes = [
        "\(Self.lan)|s1": Self.embyEpisodes(
          Self.embyEpisode("e-s1e10", season: 1, episode: 10, tmdb: 777),
          Self.embyEpisode("e-s2e3", season: 2, episode: 3, tmdb: 555),
          Self.embyEpisode("e-s2e5", season: 2, episode: 5, tmdb: 557))
      ]
      // 起播前会重新读单条条目（续播点以此为准）。
      $0.items = [
        "\(Self.lan)|e-s1e10": Self.embyEpisode("e-s1e10", season: 1, episode: 10, tmdb: 777),
        "\(Self.lan)|e-s2e3": Self.embyEpisode("e-s2e3", season: 2, episode: 3, tmdb: 555),
        "\(Self.lan)|e-s2e5": Self.embyEpisode("e-s2e5", season: 2, episode: 5, tmdb: 557),
      ]
      $0.tmdbEpisodes = ["/api/v1/tmdb/100/1": Self.groupSeason1, "/api/v1/tmdb/100/2": Self.groupSeason2]
      $0.playbackInfo = Self.playbackInfo(container: "mkv")
    }
  }

  func testEpisodePlaysTheServerEpisodeWithTheSameTMDBEpisodeID() async throws {
    configureDefaultOrderLibrary()
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))

    XCTAssertNil(coordinator.failure)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.item.id, "e-s2e3", "按 TMDB 单集 ID 找，不按页面上的第 1 季第 10 集找")
    XCTAssertEqual(session.streamURL?.path, "/Videos/e-s2e3/stream.mkv")
    XCTAssertEqual(session.titles.primary, "第 1 季 第 10 集 · 重逢", "播放器标题与详情页编号一致")
    XCTAssertEqual(session.titles.secondary, "长风渡")
    // 播放界面读的是 `BaseItemDto`：标题、季集号、剧名与续播询问同一来源，都按详情页的编号。
    let shown = BaseItemDto.playback(session.playback)
    XCTAssertEqual(shown.name, "重逢")
    XCTAssertEqual(shown.parentIndexNumber, 1)
    XCTAssertEqual(shown.indexNumber, 10)
    XCTAssertEqual(shown.seriesName, "长风渡")
    let episodesRequest = try XCTUnwrap(
      PlaybackURLProtocol.stub.requests().first { $0.url.path.hasSuffix("/Episodes") })
    let fields = URLComponents(url: episodesRequest.url, resolvingAgainstBaseURL: false)?.queryItems?
      .first { $0.name == "Fields" }?.value
    XCTAssertEqual(
      fields, "ProviderIds,Path,PremiereDate,Overview,UserDataLastPlayedDate,PartCount", "集列表要带外部编号、路径、首播日期、简介、最后播放时间和分卷数量")
    coordinator.endCurrentSession()
  }

  func testEpisodesInThePlayerCarryTheirStillFromTheMoviePilotList() async throws {
    // 选集列表、上一集下一集的条目带上 MoviePilot 集列表里这一集的剧照，地址和详情页单集卡片的一样；
    // 集列表里没有剧照的集不带。
    configureDefaultOrderLibrary()
    let withStills =
      #"[{"id":555,"season_number":2,"episode_number":10,"name":"重逢","still_path":"/still-555.jpg"},{"id":556,"season_number":2,"episode_number":11,"name":"离别"},{"id":557,"season_number":2,"episode_number":12,"name":"归来","still_path":"/still-557.jpg"}]"#
    PlaybackURLProtocol.stub.configure { $0.tmdbEpisodes["/api/v1/tmdb/100/1"] = withStills }
    let season = MoviePilotEpisode.list(
      try JSONDecoder().decode([TmdbEpisode].self, from: Data(withStills.utf8)), season: 1)
    let service = makeService()
    let coordinator = makeCoordinator(service)
    await run(coordinator, .episode(QueuedEpisode(context: context(), episode: season[0], seasonEpisodes: season), accepting: .numberMatches))
    let session = try XCTUnwrap(coordinator.session)
    func still(_ path: String) throws -> URL {
      try XCTUnwrap(service.getSeasonPosterURL(posterPath: path, mediaPosterPath: nil))
    }

    let user = UserSession(session: session)
    let items = try await user.seasonEpisodes(seriesID: "100", seasonID: UserSession.queueSeasonID(1))
    XCTAssertEqual(items.map(\.id), ["e-s2e3", "e-s2e5"])
    XCTAssertEqual(items.map(\.landscapeImageURL), [try still("/still-555.jpg"), try still("/still-557.jpg")])
    XCTAssertEqual(
      items.first?.imageSources(for: .landscape, environment: .default).map(\.url), [try still("/still-555.jpg")],
      "选集卡片按横版取这张图")

    guard case .episode(let next, _) = try await user.adjacentEpisode(.next, itemID: "e-s2e3") else {
      return XCTFail("下一集是组内第 12 集")
    }
    XCTAssertEqual(next.landscapeImageURL, try still("/still-557.jpg"))

    let noStill = MoviePilotEpisode.list(
      try JSONDecoder().decode([TmdbEpisode].self, from: Data(Self.groupSeason1.utf8)), season: 1)
    XCTAssertNil(
      BaseItemDto.playback(
        session.item, episode: QueuedEpisode(context: context(), episode: noStill[0], seasonEpisodes: noStill), api: service
      ).landscapeImageURL, "集列表里没有剧照时不带")
    coordinator.endCurrentSession()
  }

  func testEpisodeNotOnServerExplainsWithoutPlaying() async throws {
    configureDefaultOrderLibrary()
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(1), accepting: .numberMatches))

    XCTAssertNil(coordinator.session)
    XCTAssertEqual(coordinator.failure?.message, "服务器上没有这一集")
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/PlaybackInfo") })
  }

  /// 默认顺序第 2 季的条目没有 TMDB 单集 ID（只用 TVDB 刮削），整理记录读不到：按季号集号对应。
  private func configureLibraryWithoutEpisodeIDs(_ episodes: String...) {
    configureDefaultOrderLibrary()
    PlaybackURLProtocol.stub.configure {
      $0.episodes = ["\(Self.lan)|s1": Self.embyEpisodes(episodes.joined(separator: ","))]
      for episode in episodes {
        guard let id = Self.itemID(episode) else { continue }
        $0.items["\(Self.lan)|\(id)"] = episode
      }
      $0.tmdbEpisodes["/api/v1/tmdb/100/2"] = Self.defaultSeason2
      $0.tmdbEpisodes["/api/v1/tmdb/100/1?episode_group=g1"] = Self.groupSeason1
      $0.tmdbEpisodes["/api/v1/tmdb/100/2?episode_group=g1"] = Self.groupSeason2
    }
  }

  private static func itemID(_ json: String) -> String? {
    (try? JSONDecoder().decode(EmbyItem.self, from: Data(json.utf8)))?.id
  }

  func testServerEpisodeWithoutTMDBIDIsMatchedByDefaultNumberingAndPlays() async throws {
    // 详情页看的是剧集组，文件按默认顺序命名为第 2 季第 3 集、没有 TMDB 单集 ID：按默认顺序对上组内第 10 集（555），不确定。
    configureLibraryWithoutEpisodeIDs(Self.embyEpisode("e-s2e3", season: 2, episode: 3, tmdb: nil))
    let coordinator = makeCoordinator(makeService())
    let availability = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    XCTAssertEqual(
      availability,
      [
        .uncertain(
          server: "emby",
          match: UncertainEpisodeMatch(
            season: 2, episode: 3, episodeGroup: nil, airDate: .unknown, serverHasNoMetadata: true))
      ])
    let historyRequest = try XCTUnwrap(
      PlaybackURLProtocol.stub.requests().first { $0.url.path == "/api/v1/history/transfer" }, "先查整理记录")
    let query = URLComponents(url: historyRequest.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    XCTAssertEqual(query.first { $0.name == "title" }?.value, "长风渡*", "先查标题以剧名开头的记录")
    XCTAssertEqual(query.first { $0.name == "status" }?.value, "true")

    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertNil(coordinator.failure, "整理记录读不到也照常按季号集号播")
    XCTAssertEqual(coordinator.session?.item.id, "e-s2e3")
    coordinator.endCurrentSession()
  }

  /// 网络请求等放行后才返回，返回过的记进“缓存”（之后不再发请求）；只读缓存时只有查过的。没列出的编号查空，季列表都没有。
  private actor ScriptedTmdbDirectory: TmdbEpisodeDirectory {
    let found: [String: [TmdbFoundEpisode]]
    private var released: Bool
    private var answered: Set<String> = []
    private(set) var networkCalls = 0

    init(found: [String: [TmdbFoundEpisode]] = [:], released: Bool = true) {
      self.found = found
      self.released = released
    }

    func release() { released = true }
    /// 之后的网络请求再卡住，直到 `release()`。
    func hold() { released = false }
    /// 只读缓存的查询先按当时的缓存定下结果，再卡住到 `releaseCacheReads()` 才返回（模拟建表读完补查依据后还没返回）。
    private var cacheReadsHeld = false
    private var cacheReadBatch = 0
    private(set) var heldCacheReads = 0
    func holdCacheReads() { cacheReadsHeld = true }
    func releaseCacheReads() { cacheReadsHeld = false }
    /// 放行已经卡住的那些，之后的仍然卡住。
    func releaseHeldCacheReads() { cacheReadBatch += 1 }

    func findEpisodes(source: String, value: String, access: TmdbAccess?, deadline: ContinuousClock.Instant?)
      async throws -> [TmdbFoundEpisode]
    {
      let key = "\(source) \(value)"
      // 和 `TmdbLookupStore` 一样：查过的直接用缓存，不再发请求。
      if access == nil, cacheReadsHeld {
        let cached = answered.contains(key)
        heldCacheReads += 1
        let batch = cacheReadBatch
        while cacheReadsHeld, batch == cacheReadBatch { try await Task.sleep(for: .milliseconds(20)) }
        if cached { return found[key] ?? [] }
        throw TmdbDirectError.notCached
      }
      if answered.contains(key) { return found[key] ?? [] }
      if access == nil { throw TmdbDirectError.notCached }
      networkCalls += 1
      while !released { try await Task.sleep(for: .milliseconds(20)) }
      answered.insert(key)
      return found[key] ?? []
    }
    func seasonEpisodes(
      tvID: Int, season: Int, language: String, access: TmdbAccess?, deadline: ContinuousClock.Instant?
    ) async throws -> [TmdbEpisode] {
      []
    }
    func originalLanguage(tvID: Int, access: TmdbAccess?, deadline: ContinuousClock.Instant?) async throws -> String? {
      nil
    }
  }

  /// 只用 TVDB 刮单集的媒体库，MoviePilot 给了 TMDB 的 key。
  private func configureTvdbOnlyLibraryWithTmdbAccess() {
    PlaybackURLProtocol.stub.configure {
      $0.virtualFolders[Self.lan] = #"""
        [{"Locations":["/emby"],"LibraryOptions":{"TypeOptions":[{"Type":"Episode","MetadataFetchers":["TheTVDB"]}]}}]
        """#
      $0.mediaDetails["/api/v1/system/env"] =
        #"{"success":true,"data":{"TMDB_API_KEY":"k","TMDB_API_DOMAIN":"api.themoviedb.org","TMDB_LOCALE":"zh"}}"#
    }
  }

  private func makeCoordinator(
    _ service: APIService, tmdb directory: any TmdbEpisodeDirectory,
    roundBudget: Duration = TmdbEpisodeEvidence.roundBudget,
    retryDelay: Duration = .seconds(EpisodeResolver.lookupRoundRetryInterval), now: @escaping () -> Date = Date.init
  ) -> PlaybackCoordinator {
    services.append(service)
    let enabled = enabledInSettings
    return PlaybackCoordinator(
      apiService: service, mediaServerSession: PlaybackURLProtocol.session, isEnabledInSettings: { enabled },
      tmdbDirectory: directory, lookupRoundBudget: roundBudget, lookupRetryDelay: retryDelay, now: now)
  }

  /// 先订阅、再触发：协调器这一轮补查结束时（一定会发通知）满足。
  private func lookupRoundEnd(_ coordinator: PlaybackCoordinator, tmdbID: Int = 100) -> (XCTestExpectation, AnyCancellable) {
    let ended = expectation(description: "一轮补查结束")
    ended.assertForOverFulfill = false
    let subscription = coordinator.evidenceUpdates.sink { id in
      if id == tmdbID { ended.fulfill() }
    }
    return (ended, subscription)
  }

  func testTmdbLookupRunsInTheBackgroundThenRefreshesTheEpisode() async throws {
    configureLibraryWithoutEpisodeIDs(
      #"{"Id":"e-bg","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"Name":"Other","Path":"/emby/长风渡/Season 2/03.mkv","ProviderIds":{"Tvdb":"8001"}}"#)
    configureTvdbOnlyLibraryWithTmdbAccess()
    let episode = try groupEpisode(0)
    let tmdbEpisodeID = try XCTUnwrap(episode.tmdbEpisodeID)
    let directory = ScriptedTmdbDirectory(
      found: ["tvdb 8001": [TmdbFoundEpisode(id: tmdbEpisodeID, showID: 100)]], released: false)
    let coordinator = makeCoordinator(makeService(), tmdb: directory)
    let (ended, subscription) = lookupRoundEnd(coordinator)
    defer { subscription.cancel() }

    let before = await coordinator.episodeAvailability(for: [episode], context: context())
    guard case .uncertain? = before?.first else { return XCTFail("TMDB 还没回来时先按本地结果显示，不等网络") }
    await directory.release()
    await fulfillment(of: [ended], timeout: 10)
    let after = await coordinator.episodeAvailability(for: [episode], context: context())
    XCTAssertEqual(after, [.playable(server: "emby")])
    let calls = await directory.networkCalls
    XCTAssertEqual(calls, 1)
  }

  func testOlderEmbyWithoutTheQueryEndpointStillGivesLibrarySettings() async throws {
    // 和 MoviePilot 一样先读 `Library/VirtualFolders/Query`；旧版 Emby 没有（404）时退回 `Library/VirtualFolders`。
    configureLibraryWithoutEpisodeIDs(
      #"{"Id":"e-bg","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"Name":"Other","Path":"/emby/长风渡/Season 2/03.mkv","ProviderIds":{"Tvdb":"8001"}}"#)
    configureTvdbOnlyLibraryWithTmdbAccess()
    PlaybackURLProtocol.stub.configure { $0.legacyVirtualFolders = [Self.lan] }
    let episode = try groupEpisode(0)
    let tmdbEpisodeID = try XCTUnwrap(episode.tmdbEpisodeID)
    let directory = ScriptedTmdbDirectory(found: ["tvdb 8001": [TmdbFoundEpisode(id: tmdbEpisodeID, showID: 100)]])
    let coordinator = makeCoordinator(makeService(), tmdb: directory)
    let (ended, subscription) = lookupRoundEnd(coordinator)
    defer { subscription.cancel() }
    _ = await coordinator.episodeAvailability(for: [episode], context: context())
    await fulfillment(of: [ended], timeout: 10)
    let after = await coordinator.episodeAvailability(for: [episode], context: context())
    XCTAssertEqual(after, [.playable(server: "emby")])
    let paths = PlaybackURLProtocol.stub.requests().map(\.url.path).filter { $0.contains("VirtualFolders") }
    XCTAssertEqual(paths, ["/Library/VirtualFolders/Query", "/Library/VirtualFolders"])
  }

  func testMissingEpisodeWaitsForTheLookupRoundBeforeOfferingTrial() async throws {
    // 没有 TMDB 单集编号、季号集号也对不上任何一集的文件：查清之前，第 2 季第 3 集先不说没有，试看也不放行。
    configureLibraryWithoutEpisodeIDs(
      #"{"Id":"far","Type":"Episode","ParentIndexNumber":2,"IndexNumber":38,"Path":"/emby/长风渡/Season 2/38.mkv","ProviderIds":{"Tvdb":"8038"}}"#)
    configureTvdbOnlyLibraryWithTmdbAccess()
    let episode = try groupEpisode(0)
    let directory = ScriptedTmdbDirectory(released: false)
    let coordinator = makeCoordinator(makeService(), tmdb: directory)
    let (ended, subscription) = lookupRoundEnd(coordinator)
    defer { subscription.cancel() }

    let checking = await coordinator.episodeAvailability(for: [episode], context: context(), forceRefresh: true)
    XCTAssertEqual(checking, [.checking(server: "emby", files: 1)], "第一次核对时不下结论")
    // 试看提交前的复查也是强制重读：沿用同一轮，不重开，照样挡住。
    let recheck = await coordinator.episodeAvailability(for: [episode], context: context(), forceRefresh: true)
    XCTAssertEqual(recheck?.first?.allowsTrial, false)
    await directory.release()
    await fulfillment(of: [ended], timeout: 10)
    let after = await coordinator.episodeAvailability(for: [episode], context: context(), forceRefresh: true)
    XCTAssertEqual(after, [.notOnServer], "编号明确查空：那个文件按它自己的编号不会是这一集")
    let calls = await directory.networkCalls
    XCTAssertEqual(calls, 1, "复查没有重开一轮")
  }

  func testLaterRoundsRunInTheBackgroundWithoutBlockingTrial() async throws {
    // 第一轮没查成（TMDB 一直卡着、到点结束）。冷却过后再查是后台重查：缺的集照样能试看，只提示可能已有。
    configureLibraryWithoutEpisodeIDs(
      #"{"Id":"far","Type":"Episode","ParentIndexNumber":2,"IndexNumber":38,"Path":"/emby/长风渡/Season 2/38.mkv","ProviderIds":{"Tvdb":"8038"}}"#)
    configureTvdbOnlyLibraryWithTmdbAccess()
    let episode = try groupEpisode(0)
    nonisolated(unsafe) var clock = Date()
    let directory = ScriptedTmdbDirectory(released: false)
    let coordinator = makeCoordinator(makeService(), tmdb: directory, roundBudget: .milliseconds(300), now: { clock })
    let (first, firstSubscription) = lookupRoundEnd(coordinator)
    _ = await coordinator.episodeAvailability(for: [episode], context: context())
    await fulfillment(of: [first], timeout: 5)
    firstSubscription.cancel()
    let firstCalls = await directory.networkCalls
    XCTAssertEqual(firstCalls, 1)

    let stillCooling = await coordinator.episodeAvailability(for: [episode], context: context(), forceRefresh: true)
    XCTAssertEqual(stillCooling, [.unverified(server: "emby", reason: .lookupIncomplete)])

    clock += EpisodeResolver.lookupRoundRetryInterval + 60
    let (second, secondSubscription) = lookupRoundEnd(coordinator)
    defer { secondSubscription.cancel() }
    let retried = await coordinator.episodeAvailability(for: [episode], context: context(), forceRefresh: true)
    XCTAssertEqual(retried, [.unverified(server: "emby", reason: .lookupIncomplete)])
    XCTAssertEqual(retried?.first?.allowsTrial, true, "重查不挡试看")
    await fulfillment(of: [second], timeout: 5)
    let secondCalls = await directory.networkCalls
    XCTAssertEqual(secondCalls, 2, "冷却过后确实又查了一轮，冷却期内没有")
  }

  func testIncompleteRoundAsksTheOpenPageToCheckAgainLater() async throws {
    // 第一轮没查全（TMDB 卡着、到点结束）：面板写着“稍后自动重试”，详情页一直开着也要在重查间隔后收到通知，
    // 重读时开下一轮。
    configureLibraryWithoutEpisodeIDs(
      #"{"Id":"far","Type":"Episode","ParentIndexNumber":2,"IndexNumber":38,"Path":"/emby/长风渡/Season 2/38.mkv","ProviderIds":{"Tvdb":"8038"}}"#)
    configureTvdbOnlyLibraryWithTmdbAccess()
    let episode = try groupEpisode(0)
    nonisolated(unsafe) var clock = Date()
    let directory = ScriptedTmdbDirectory(released: false)
    let coordinator = makeCoordinator(
      makeService(), tmdb: directory, roundBudget: .milliseconds(300), retryDelay: .milliseconds(300), now: { clock })
    let (first, firstSubscription) = lookupRoundEnd(coordinator)
    _ = await coordinator.episodeAvailability(for: [episode], context: context())
    await fulfillment(of: [first], timeout: 5)
    firstSubscription.cancel()

    clock += EpisodeResolver.lookupRoundRetryInterval + 1
    let (retry, retrySubscription) = lookupRoundEnd(coordinator)
    await fulfillment(of: [retry], timeout: 5)
    retrySubscription.cancel()
    let (second, secondSubscription) = lookupRoundEnd(coordinator)
    defer { secondSubscription.cancel() }
    _ = await coordinator.episodeAvailability(for: [episode], context: context())
    await fulfillment(of: [second], timeout: 5)
    let calls = await directory.networkCalls
    XCTAssertEqual(calls, 2, "收到通知重读时又查了一轮")
  }

  func testCompleteRoundDoesNotScheduleARetry() async throws {
    configureLibraryWithoutEpisodeIDs(
      #"{"Id":"far","Type":"Episode","ParentIndexNumber":2,"IndexNumber":38,"Path":"/emby/长风渡/Season 2/38.mkv","ProviderIds":{"Tvdb":"8038"}}"#)
    configureTvdbOnlyLibraryWithTmdbAccess()
    let episode = try groupEpisode(0)
    let coordinator = makeCoordinator(makeService(), tmdb: ScriptedTmdbDirectory(), retryDelay: .milliseconds(200))
    let (first, firstSubscription) = lookupRoundEnd(coordinator)
    _ = await coordinator.episodeAvailability(for: [episode], context: context())
    await fulfillment(of: [first], timeout: 5)
    firstSubscription.cancel()
    let (retry, retrySubscription) = lookupRoundEnd(coordinator)
    defer { retrySubscription.cancel() }
    retry.isInverted = true
    await fulfillment(of: [retry], timeout: 0.8)
  }

  func testNewFileStartsALookupWithoutWaitingForTheCooldown() async throws {
    // 第一轮查过的文件明确查空；之后新入库一集（带 TVDB 编号）：不等冷却就查它。
    let first = #"{"Id":"far","Type":"Episode","ParentIndexNumber":2,"IndexNumber":38,"Path":"/emby/长风渡/Season 2/38.mkv","ProviderIds":{"Tvdb":"8038"}}"#
    configureLibraryWithoutEpisodeIDs(first)
    configureTvdbOnlyLibraryWithTmdbAccess()
    let episode = try groupEpisode(0)
    let tmdbEpisodeID = try XCTUnwrap(episode.tmdbEpisodeID)
    let directory = ScriptedTmdbDirectory(found: ["tvdb 8039": [TmdbFoundEpisode(id: tmdbEpisodeID, showID: 100)]])
    let coordinator = makeCoordinator(makeService(), tmdb: directory)
    let (firstRound, firstSubscription) = lookupRoundEnd(coordinator)
    _ = await coordinator.episodeAvailability(for: [episode], context: context())
    await fulfillment(of: [firstRound], timeout: 10)
    firstSubscription.cancel()

    let added = #"{"Id":"new","Type":"Episode","ParentIndexNumber":2,"IndexNumber":39,"Path":"/emby/长风渡/Season 2/39.mkv","ProviderIds":{"Tvdb":"8039"}}"#
    configureLibraryWithoutEpisodeIDs(first, added)
    let (secondRound, secondSubscription) = lookupRoundEnd(coordinator)
    defer { secondSubscription.cancel() }
    _ = await coordinator.episodeAvailability(for: [episode], context: context(), forceRefresh: true)
    await fulfillment(of: [secondRound], timeout: 10)
    let after = await coordinator.episodeAvailability(for: [episode], context: context())
    XCTAssertEqual(after, [.playable(server: "emby")], "新文件反查到了这一集")
    let calls = await directory.networkCalls
    XCTAssertEqual(calls, 2, "只查新文件，旧文件用缓存")
  }

  func testNewFileIsCheckedBeforeTrialEvenAfterAnEarlierRound() async throws {
    // 第一轮没查清旧文件（到点结束），之后的重查不挡试看。新入库一集：服务器叫它第 2 季第 39 集，可能就是缺的第 2 季第 3 集；
    // 它还没核对过，查清之前同样先显示正在核对、不能试看，试看提交前的复查也挡住。
    let old = #"{"Id":"far","Type":"Episode","ParentIndexNumber":2,"IndexNumber":38,"Path":"/emby/长风渡/Season 2/38.mkv","ProviderIds":{"Tvdb":"8038"}}"#
    configureLibraryWithoutEpisodeIDs(old)
    configureTvdbOnlyLibraryWithTmdbAccess()
    let episode = try groupEpisode(0)
    let tmdbEpisodeID = try XCTUnwrap(episode.tmdbEpisodeID)
    let directory = ScriptedTmdbDirectory(
      found: ["tvdb 8039": [TmdbFoundEpisode(id: tmdbEpisodeID, showID: 100)]], released: false)
    let coordinator = makeCoordinator(makeService(), tmdb: directory, roundBudget: .seconds(1))
    let (first, firstSubscription) = lookupRoundEnd(coordinator)
    _ = await coordinator.episodeAvailability(for: [episode], context: context())
    await fulfillment(of: [first], timeout: 5)
    firstSubscription.cancel()
    let afterFirst = await coordinator.episodeAvailability(for: [episode], context: context(), forceRefresh: true)
    XCTAssertEqual(afterFirst, [.unverified(server: "emby", reason: .lookupIncomplete)], "旧文件核对过、没查清：可以试看")

    let added = #"{"Id":"new","Type":"Episode","ParentIndexNumber":2,"IndexNumber":39,"Path":"/emby/长风渡/Season 2/39.mkv","ProviderIds":{"Tvdb":"8039"}}"#
    configureLibraryWithoutEpisodeIDs(old, added)
    let (second, secondSubscription) = lookupRoundEnd(coordinator)
    defer { secondSubscription.cancel() }
    let checking = await coordinator.episodeAvailability(for: [episode], context: context(), forceRefresh: true)
    XCTAssertEqual(checking, [.checking(server: "emby", files: 1)], "只算没核对过的新文件")
    let recheck = await coordinator.episodeAvailability(for: [episode], context: context(), forceRefresh: true)
    XCTAssertEqual(recheck?.first?.allowsTrial, false, "提交前的复查也挡住")
    await directory.release()
    await fulfillment(of: [second], timeout: 5)
    let after = await coordinator.episodeAvailability(for: [episode], context: context())
    XCTAssertEqual(after, [.playable(server: "emby")], "新文件反查到了这一集")
  }

  func testNewFileWhoseIDWasAlreadyAnsweredDoesNotWaitForARound() async throws {
    // 这一集换了文件（洗版），服务器条目 ID 变了、TVDB 编号没变；这个编号以前反查出这部剧的两集（有歧义），已经缓存。
    // 新条目没核对过，但缓存里已经有答案：按没查清处理、可以试看，不显示一个不会结束的“正在核对”。
    let old = #"{"Id":"far","Type":"Episode","ParentIndexNumber":2,"IndexNumber":38,"Path":"/emby/长风渡/Season 2/38.mkv","ProviderIds":{"Tvdb":"8038"}}"#
    configureLibraryWithoutEpisodeIDs(old)
    configureTvdbOnlyLibraryWithTmdbAccess()
    let episode = try groupEpisode(0)
    let directory = ScriptedTmdbDirectory(
      found: ["tvdb 8038": [TmdbFoundEpisode(id: 556, showID: 100), TmdbFoundEpisode(id: 557, showID: 100)]])
    let coordinator = makeCoordinator(makeService(), tmdb: directory)
    let (first, firstSubscription) = lookupRoundEnd(coordinator)
    _ = await coordinator.episodeAvailability(for: [episode], context: context())
    await fulfillment(of: [first], timeout: 5)
    firstSubscription.cancel()

    configureLibraryWithoutEpisodeIDs(old.replacingOccurrences(of: #""Id":"far""#, with: #""Id":"far2""#))
    let replaced = await coordinator.episodeAvailability(for: [episode], context: context(), forceRefresh: true)
    XCTAssertEqual(replaced, [.unverified(server: "emby", reason: .idsDisagree)])
    let calls = await directory.networkCalls
    XCTAssertEqual(calls, 1, "编号查过，不再请求")
  }

  func testSameItemWithANewExternalIDIsCheckedAgain() async throws {
    // 条目 ID 没变（换了文件或重新刮削），TVDB 编号从 8038 变成 8039：新编号没核对过，查清前缺的集同样先显示正在核对，
    // 也不按重查间隔跳过。
    let item = #"{"Id":"far","Type":"Episode","ParentIndexNumber":2,"IndexNumber":38,"Path":"/emby/长风渡/Season 2/38.mkv","ProviderIds":{"Tvdb":"8038"}}"#
    configureLibraryWithoutEpisodeIDs(item)
    configureTvdbOnlyLibraryWithTmdbAccess()
    let episode = try groupEpisode(0)
    let tmdbEpisodeID = try XCTUnwrap(episode.tmdbEpisodeID)
    let directory = ScriptedTmdbDirectory(found: ["tvdb 8039": [TmdbFoundEpisode(id: tmdbEpisodeID, showID: 100)]])
    let coordinator = makeCoordinator(makeService(), tmdb: directory)
    let (first, firstSubscription) = lookupRoundEnd(coordinator)
    _ = await coordinator.episodeAvailability(for: [episode], context: context())
    await fulfillment(of: [first], timeout: 5)
    firstSubscription.cancel()

    await directory.hold()
    configureLibraryWithoutEpisodeIDs(item.replacingOccurrences(of: "8038", with: "8039"))
    let (second, secondSubscription) = lookupRoundEnd(coordinator)
    defer { secondSubscription.cancel() }
    let checking = await coordinator.episodeAvailability(for: [episode], context: context(), forceRefresh: true)
    XCTAssertEqual(checking, [.checking(server: "emby", files: 1)])
    await directory.release()
    await fulfillment(of: [second], timeout: 5)
    let after = await coordinator.episodeAvailability(for: [episode], context: context())
    XCTAssertEqual(after, [.playable(server: "emby")], "新编号反查到了这一集")
  }

  func testNumberMatchStartsWithACopyWhoseIDDoesNotPointToAnotherShow() async throws {
    // emby（排在前面）上这一集的文件 TVDB 编号在 TMDB 指向另一部剧，emby2 上同一集的文件没有冲突：
    // 面板按 emby2 说明，「仍要播放」也播 emby2 的，不先试冲突的那份。
    let conflicting =
      #"{"Id":"c1","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"Path":"/emby/长风渡/Season 2/03.mkv","ProviderIds":{"Tvdb":"8100"}}"#
    configureLibraryWithoutEpisodeIDs(conflicting)
    configureTvdbOnlyLibraryWithTmdbAccess()
    let second = "lan2.playback-tests.local"
    let clean = Self.embyEpisode("f1", season: 2, episode: 3, tmdb: nil)
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        "[\(Self.embyServer(name: "emby", host: Self.lan)),\(Self.embyServer(name: "emby2", host: second))]"
      $0.providerSearch["\(second)|tmdb.100"] = Self.series(id: "t1")
      $0.episodes["\(second)|t1"] = Self.embyEpisodes(clean)
      $0.items["\(second)|f1"] = clean
      $0.virtualFolders[second] = $0.virtualFolders[Self.lan]
    }
    let directory = ScriptedTmdbDirectory(found: ["tvdb 8100": [TmdbFoundEpisode(id: 999, showID: 4242)]])
    let coordinator = makeCoordinator(makeService(), tmdb: directory)
    let (ended, subscription) = lookupRoundEnd(coordinator)
    defer { subscription.cancel() }
    _ = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    await fulfillment(of: [ended], timeout: 10)
    let after = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    guard case .uncertain(let server, let match)? = after?.first else { return XCTFail("\(String(describing: after))") }
    XCTAssertEqual(server, "emby2")
    XCTAssertFalse(match.identityConflict)

    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(coordinator.session?.item.id, "f1")
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.contains("/Items/c1/PlaybackInfo") })
    coordinator.endCurrentSession()
  }

  func testContinuePermissionNeverFallsBackToACopyWithAnotherAirDate() async throws {
    // 同一集两份都没有 TMDB 单集编号：日期核对不了的那份（能不问就播）不能直连，另一份播出日期明显不对。
    // 「继续播放」的许可只试第一份，不换成日期对不上的那份；面板里按「仍要播放」（numberMatches）才试它。
    let unplayable = Self.embyEpisode("x-ok", season: 2, episode: 3, tmdb: nil)
    let otherDate =
      #"{"Id":"x-date","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"PremiereDate":"2020-01-01T00:00:00Z"}"#
    configureLibraryWithoutEpisodeIDs(unplayable, otherDate)
    PlaybackURLProtocol.stub.configure {
      $0.tmdbEpisodes["/api/v1/tmdb/100/2"] = Self.datedDefaultSeason2
      $0.playbackInfoByItem["\(Self.lan)|x-ok"] =
        #"{"MediaSources":[{"Id":"","Container":"mkv","Protocol":"Http","MediaStreams":[]}]}"#
    }
    let coordinator = makeCoordinator(makeService())
    let availability = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    guard case .uncertain(_, let match)? = availability?.first else { return XCTFail("\(String(describing: availability))") }
    XCTAssertTrue(match.hasNoContraryEvidence, "详情页看到的是日期核对不了的那份")

    await run(coordinator, .episode(try queued(0), accepting: .consistentNumberMatches))
    XCTAssertNil(coordinator.session, "不换成日期对不上的那份")
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.contains("/Items/x-date/PlaybackInfo") })

    coordinator.failure = nil
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertEqual(coordinator.session?.item.id, "x-date", "用户在面板里看过说明后才试它")
    coordinator.endCurrentSession()
  }

  /// 默认分季第 2 季第 3 集（TMDB 555，播出日期 2025-10-02）：「继续播放」只用默认分季。
  private static let datedDefaultSeason2 = #"[{"id":555,"season_number":2,"episode_number":3,"air_date":"2025-10-02"}]"#

  private func datedDefaultEpisode() throws -> QueuedEpisode {
    let season = MoviePilotEpisode.list(
      try JSONDecoder().decode([TmdbEpisode].self, from: Data(Self.datedDefaultSeason2.utf8)), season: 2)
    return QueuedEpisode(context: context(group: nil), episode: season[0], seasonEpisodes: season)
  }

  func testContinuePermissionChecksTheAirDateReadJustBeforePlaying() async throws {
    // 建索引时这份没有播出日期（没反证）；起播前重新读到的条目补上了明显对不上的日期：不问就播的许可下不播它。
    let undated = Self.embyEpisode("x-1", season: 2, episode: 3, tmdb: nil)
    configureLibraryWithoutEpisodeIDs(undated)
    PlaybackURLProtocol.stub.configure {
      $0.tmdbEpisodes["/api/v1/tmdb/100/2"] = Self.datedDefaultSeason2
    }
    let coordinator = makeCoordinator(makeService())
    let queued = try datedDefaultEpisode()
    _ = await coordinator.episodeAvailability(for: [queued.episode], context: queued.context)
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|x-1"] =
        #"{"Id":"x-1","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"PremiereDate":"2020-01-01T00:00:00Z"}"#
    }
    await run(coordinator, .episode(queued, accepting: .consistentNumberMatches))
    XCTAssertNil(coordinator.session)
    XCTAssertNotNil(coordinator.failure, "说明播出日期对不上，请到集列表里确认")
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.contains("/Items/x-1/PlaybackInfo") })
  }

  func testCredibleCopyListedSecondOnTheSameServerIsChosenAndPlayed() async throws {
    // 同一台上先列出日期对不上的那份、再列出没有反证的那份：详情页的结论和起播都以后者为准，直接播它。
    let otherDate =
      #"{"Id":"x-date","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"PremiereDate":"2020-01-01T00:00:00Z"}"#
    let undated = Self.embyEpisode("x-ok", season: 2, episode: 3, tmdb: nil)
    configureLibraryWithoutEpisodeIDs(otherDate, undated)
    PlaybackURLProtocol.stub.configure {
      $0.tmdbEpisodes["/api/v1/tmdb/100/2"] = Self.datedDefaultSeason2
    }
    let coordinator = makeCoordinator(makeService())
    let queued = try datedDefaultEpisode()
    let availability = await coordinator.episodeAvailability(for: [queued.episode], context: queued.context)
    guard case .uncertain(_, let match)? = availability?.first else { return XCTFail("\(String(describing: availability))") }
    XCTAssertTrue(match.hasNoContraryEvidence, "代表结果取没有反证的那份")

    await run(coordinator, .episode(queued, accepting: .consistentNumberMatches))
    XCTAssertEqual(coordinator.session?.item.id, "x-ok")
    coordinator.endCurrentSession()
  }

  func testContinueRecheckComparesAMultiEpisodeFileByItsFirstEpisode() async throws {
    // 第 2 季第 3、4 集在一个没有 TMDB 单集编号的文件里；要播第 4 集（晚一周播出）。建索引时文件还没有日期，
    // 起播前重新读到补上了第 3 集的日期：按建索引时核对这个文件用的日期（第一集的）比，不因为和第 4 集不同就拦下。
    let combined = #"{"Id":"x-34","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"IndexNumberEnd":4}"#
    configureLibraryWithoutEpisodeIDs(combined)
    let list =
      #"[{"id":555,"season_number":2,"episode_number":3,"air_date":"2025-10-02"},{"id":556,"season_number":2,"episode_number":4,"air_date":"2025-10-09"}]"#
    PlaybackURLProtocol.stub.configure { $0.tmdbEpisodes["/api/v1/tmdb/100/2"] = list }
    let season = MoviePilotEpisode.list(try JSONDecoder().decode([TmdbEpisode].self, from: Data(list.utf8)), season: 2)
    let queued = QueuedEpisode(context: context(group: nil), episode: season[1], seasonEpisodes: season)

    let coordinator = makeCoordinator(makeService())
    let availability = await coordinator.episodeAvailability(for: [season[1]], context: queued.context)
    guard case .uncertain(_, let match)? = availability?.first, match.hasNoContraryEvidence else {
      return XCTFail("第二集在这种文件里应按集号对上、没有反证：\(String(describing: availability))")
    }
    XCTAssertEqual(match.referenceAirDate, "2025-10-02", "索引按文件的第一集核对")
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|x-34"] =
        #"{"Id":"x-34","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"IndexNumberEnd":4,"PremiereDate":"2025-10-02T00:00:00Z"}"#
    }
    await run(coordinator, .episode(queued, accepting: .consistentNumberMatches))
    XCTAssertEqual(coordinator.session?.item.id, "x-34")
    coordinator.endCurrentSession()
  }

  func testContinueRecheckTrustsATMDBEpisodeIDAddedJustBeforePlaying() async throws {
    // 建索引时没有 TMDB 单集编号、也没有日期；起播前重新读到补上了这一集的编号（日期却是服务器那边的另一个日期）：
    // 编号确定了就是这一集，不再按日期拦。
    let undated = Self.embyEpisode("x-1", season: 2, episode: 3, tmdb: nil)
    configureLibraryWithoutEpisodeIDs(undated)
    PlaybackURLProtocol.stub.configure { $0.tmdbEpisodes["/api/v1/tmdb/100/2"] = Self.datedDefaultSeason2 }
    let coordinator = makeCoordinator(makeService())
    let queued = try datedDefaultEpisode()
    _ = await coordinator.episodeAvailability(for: [queued.episode], context: queued.context)
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|x-1"] =
        #"{"Id":"x-1","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"PremiereDate":"2020-01-01T00:00:00Z","ProviderIds":{"Tmdb":"555"}}"#
    }
    await run(coordinator, .episode(queued, accepting: .consistentNumberMatches))
    XCTAssertEqual(coordinator.session?.item.id, "x-1")
    coordinator.endCurrentSession()
  }

  func testCardProgressComesFromTheSameCopyThePanelDescribes() async throws {
    // 同一台上先列出日期对不上、看过一半的那份，再列出日期核对不了、没看过的那份：面板和起播以后者为准，
    // 集卡片的已播放进度也取后者（没有进度），不显示另一份的 50%。
    let otherDate =
      #"{"Id":"x-date","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"PremiereDate":"2020-01-01T00:00:00Z","RunTimeTicks":\#(Self.twoHours),"UserData":{"PlaybackPositionTicks":36000000000}}"#
    let undated = Self.embyEpisode("x-ok", season: 2, episode: 3, tmdb: nil)
    configureLibraryWithoutEpisodeIDs(otherDate, undated)
    PlaybackURLProtocol.stub.configure { $0.tmdbEpisodes["/api/v1/tmdb/100/2"] = Self.datedDefaultSeason2 }
    let coordinator = makeCoordinator(makeService())
    let queued = try datedDefaultEpisode()
    let lookup = await coordinator.episodePlaybackLookup(for: [queued.episode], context: queued.context)
    XCTAssertEqual(lookup?.watchProgress, [nil], "进度和面板代表的是同一份")
  }

  func testPanelCardAndPlaybackAgreeOnTheMostCredibleCopyAcrossServers() async throws {
    // emby（排在前面）上只有日期对不上、看过一半的那份；emby2 上有日期核对不了、没看过的那份。
    // 面板说明 emby2 的、集卡片不显示 emby 的 50%、面板「仍要播放」也先试 emby2 的。
    let otherDate =
      #"{"Id":"x-date","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"PremiereDate":"2020-01-01T00:00:00Z","RunTimeTicks":\#(Self.twoHours),"UserData":{"PlaybackPositionTicks":36000000000}}"#
    configureLibraryWithoutEpisodeIDs(otherDate)
    let second = "lan2.playback-tests.local"
    let clean = Self.embyEpisode("x-ok", season: 2, episode: 3, tmdb: nil)
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        "[\(Self.embyServer(name: "emby", host: Self.lan)),\(Self.embyServer(name: "emby2", host: second))]"
      $0.providerSearch["\(second)|tmdb.100"] = Self.series(id: "t1")
      $0.episodes["\(second)|t1"] = Self.embyEpisodes(clean)
      $0.items["\(second)|x-ok"] = clean
      $0.virtualFolders[second] = $0.virtualFolders[Self.lan]
      $0.tmdbEpisodes["/api/v1/tmdb/100/2"] = Self.datedDefaultSeason2
    }
    let coordinator = makeCoordinator(makeService())
    let queued = try datedDefaultEpisode()
    let lookup = await coordinator.episodePlaybackLookup(for: [queued.episode], context: queued.context)
    guard case .uncertain(let server, let match)? = lookup?.availability.first else {
      return XCTFail("\(String(describing: lookup?.availability))")
    }
    XCTAssertEqual(server, "emby2")
    XCTAssertTrue(match.hasNoContraryEvidence)
    XCTAssertEqual(lookup?.watchProgress, [nil], "集卡片的进度和面板代表的是同一份")

    await run(coordinator, .episode(queued, accepting: .numberMatches))
    XCTAssertEqual(coordinator.session?.item.id, "x-ok", "「仍要播放」先试没有反证的那份")
    coordinator.endCurrentSession()
  }

  func testRebuiltIndexCredibleCopyIsTriedAfterTheOldCopyTurnsOutStale() async throws {
    // 面板「仍要播放」时旧索引里只有日期对不上的那份；它已经删了，重建索引后找到一份没有反证的新副本：直接播新副本。
    let otherDate =
      #"{"Id":"x-date","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"PremiereDate":"2020-01-01T00:00:00Z"}"#
    configureLibraryWithoutEpisodeIDs(otherDate)
    PlaybackURLProtocol.stub.configure { $0.tmdbEpisodes["/api/v1/tmdb/100/2"] = Self.datedDefaultSeason2 }
    let coordinator = makeCoordinator(makeService())
    let queued = try datedDefaultEpisode()
    _ = await coordinator.episodeAvailability(for: [queued.episode], context: queued.context)

    let fresh = Self.embyEpisode("x-new", season: 2, episode: 3, tmdb: nil)
    PlaybackURLProtocol.stub.configure {
      $0.items = ["\(Self.lan)|x-new": fresh]
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(fresh)
    }
    await run(coordinator, .episode(queued, accepting: .numberMatches))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(coordinator.session?.item.id, "x-new", "重建后按当前许可重新考虑新索引里的候选")
    coordinator.endCurrentSession()
  }

  func testPanelPermissionIsNotWidenedWhenTheCleanCopyGoesOffline() async throws {
    // 面板按 emby2 上没有冲突的副本说明“可能不是这一集”，用户按「仍要播放」时 emby2 离线了：不换成 emby 上编号冲突的那份，
    // 报错让用户看到新的说明。面板改成说明编号冲突后再按，才播冲突的那份。
    let conflicting =
      #"{"Id":"c1","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"Path":"/emby/长风渡/Season 2/03.mkv","ProviderIds":{"Tvdb":"8100"}}"#
    configureLibraryWithoutEpisodeIDs(conflicting)
    configureTvdbOnlyLibraryWithTmdbAccess()
    let second = "lan2.playback-tests.local"
    let clean = Self.embyEpisode("f1", season: 2, episode: 3, tmdb: nil)
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        "[\(Self.embyServer(name: "emby", host: Self.lan)),\(Self.embyServer(name: "emby2", host: second))]"
      $0.providerSearch["\(second)|tmdb.100"] = Self.series(id: "t1")
      $0.episodes["\(second)|t1"] = Self.embyEpisodes(clean)
      $0.items["\(second)|f1"] = clean
      $0.virtualFolders[second] = $0.virtualFolders[Self.lan]
    }
    let directory = ScriptedTmdbDirectory(found: ["tvdb 8100": [TmdbFoundEpisode(id: 999, showID: 4242)]])
    let coordinator = makeCoordinator(makeService(), tmdb: directory)
    let (ended, subscription) = lookupRoundEnd(coordinator)
    defer { subscription.cancel() }
    _ = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    await fulfillment(of: [ended], timeout: 10)
    let shownList = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    let shown = try XCTUnwrap(shownList?.first)
    let acceptance = EpisodeEntry(availability: shown, trialBlock: nil).panelPlaybackAcceptance
    XCTAssertEqual(acceptance, .numberMatches, "面板说明的是没有冲突的副本")

    PlaybackURLProtocol.stub.configure { $0.unreachableHosts = [second] }
    await run(coordinator, .episode(try queued(0), accepting: acceptance))
    XCTAssertNotNil(coordinator.failure)
    XCTAssertNil(coordinator.session)
    XCTAssertFalse(
      PlaybackURLProtocol.stub.requests().contains { $0.url.path.contains("/Items/c1/PlaybackInfo") },
      "没给编号冲突的许可，冲突的那份一次都不试")

    coordinator.failure = nil
    let reshownList = await coordinator.episodeAvailability(
      for: [try groupEpisode(0)], context: context(), forceRefresh: true)
    let reshown = try XCTUnwrap(reshownList?.first)
    let conflictAcceptance = EpisodeEntry(availability: reshown, trialBlock: nil).panelPlaybackAcceptance
    XCTAssertEqual(conflictAcceptance, .identityConflicts, "emby2 读不到后，面板说明的是编号冲突")
    await run(coordinator, .episode(try queued(0), accepting: conflictAcceptance))
    XCTAssertEqual(coordinator.session?.item.id, "c1", "看过冲突说明后可以播")
    coordinator.endCurrentSession()
  }

  func testIndexReadThatOverlapsAFinishedRoundReturnsTheNewResult() async throws {
    // 强制重读读完补查依据（那时还没查到）后、返回之前，这部剧的一轮补查结束了：原来的调用方要拿到补查后的结果，
    // 不是补查前的。
    configureLibraryWithoutEpisodeIDs(
      #"{"Id":"e-bg","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"Name":"Other","Path":"/emby/长风渡/Season 2/03.mkv","ProviderIds":{"Tvdb":"8001"}}"#)
    configureTvdbOnlyLibraryWithTmdbAccess()
    let episode = try groupEpisode(0)
    let tmdbEpisodeID = try XCTUnwrap(episode.tmdbEpisodeID)
    let directory = ScriptedTmdbDirectory(
      found: ["tvdb 8001": [TmdbFoundEpisode(id: tmdbEpisodeID, showID: 100)]], released: false)
    let coordinator = makeCoordinator(makeService(), tmdb: directory)
    _ = await coordinator.episodeAvailability(for: [episode], context: context())
    // 等后台那轮读到媒体库配置、开始请求 TMDB：之后建表才会读补查缓存。
    for _ in 0..<300 {
      if await directory.networkCalls > 0 { break }
      try await Task.sleep(for: .milliseconds(10))
    }

    await directory.holdCacheReads()
    let reread = Task { await coordinator.episodeAvailability(for: [episode], context: context(), forceRefresh: true) }
    for _ in 0..<300 {
      if await directory.heldCacheReads > 0 { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    let held = await directory.heldCacheReads
    XCTAssertGreaterThan(held, 0, "重读卡在读补查依据之后")
    let (ended, subscription) = lookupRoundEnd(coordinator)
    defer { subscription.cancel() }
    await directory.release()
    await fulfillment(of: [ended], timeout: 10)
    await directory.releaseCacheReads()
    let result = await reread.value
    XCTAssertEqual(result, [.playable(server: "emby")])
  }

  func testIndexReadThatKeepsMissingNewResultsFailsInsteadOfReturningAStaleOne() async throws {
    // 几台服务器的补查先后结束，读集索引的每一次都碰上这部剧的补查版本变了：跟满次数后报读取失败，
    // 不把已知过期的结果交出去。
    configureLibraryWithoutEpisodeIDs(
      #"{"Id":"e-bg","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"Name":"Other","Path":"/emby/长风渡/Season 2/03.mkv","ProviderIds":{"Tvdb":"8001"}}"#)
    configureTvdbOnlyLibraryWithTmdbAccess()
    let episode = try groupEpisode(0)
    let directory = ScriptedTmdbDirectory(released: false)
    let coordinator = makeCoordinator(makeService(), tmdb: directory)
    _ = await coordinator.episodeAvailability(for: [episode], context: context())
    // 等后台那轮读到媒体库配置、开始请求 TMDB：之后建表才会读补查缓存。
    for _ in 0..<300 {
      if await directory.networkCalls > 0 { break }
      try await Task.sleep(for: .milliseconds(10))
    }

    await directory.holdCacheReads()
    let reread = Task { await coordinator.episodeAvailability(for: [episode], context: context(), forceRefresh: true) }
    for attempt in 1...EpisodeResolver.evidenceFollowLimit {
      for _ in 0..<300 {
        if await directory.heldCacheReads >= attempt { break }
        try await Task.sleep(for: .milliseconds(10))
      }
      let held = await directory.heldCacheReads
      XCTAssertEqual(held, attempt, "第 \(attempt) 次读取卡在读补查依据之后")
      coordinator.evidenceChanged(100)
      await directory.releaseHeldCacheReads()
    }
    let result = await reread.value
    await directory.releaseCacheReads()
    XCTAssertEqual(result, [.failed(EpisodeResolver.evidenceUnsettledMessage(server: "emby"))])
  }

  func testRescrapedNumberMatchWithAConflictingIDNeedsTheConflictPermission() async throws {
    // 面板说明“可能不是这一集”时，这份文件的 TVDB 编号还没有冲突；起播前服务器重新刮削，路径和季号集号没变，
    // TVDB 编号换成了已知指向另一部剧的编号：按新编号重建对应表，用面板给的许可不播它。面板改成说明编号冲突后才播。
    let file =
      #"{"Id":"c1","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"Path":"/emby/长风渡/Season 2/03.mkv","ProviderIds":{"Tvdb":"8200"}}"#
    let other =
      #"{"Id":"x1","Type":"Episode","ParentIndexNumber":2,"IndexNumber":38,"Path":"/emby/长风渡/Season 2/38.mkv","ProviderIds":{"Tvdb":"8100"}}"#
    configureLibraryWithoutEpisodeIDs(file, other)
    configureTvdbOnlyLibraryWithTmdbAccess()
    let directory = ScriptedTmdbDirectory(found: ["tvdb 8100": [TmdbFoundEpisode(id: 999, showID: 4242)]])
    let coordinator = makeCoordinator(makeService(), tmdb: directory)
    let (ended, subscription) = lookupRoundEnd(coordinator)
    defer { subscription.cancel() }
    _ = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    await fulfillment(of: [ended], timeout: 10)
    let shownList = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    let shown = try XCTUnwrap(shownList?.first)
    let acceptance = EpisodeEntry(availability: shown, trialBlock: nil).panelPlaybackAcceptance
    XCTAssertEqual(acceptance, .numberMatches, "面板显示时编号还没冲突")

    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|c1"] = file.replacingOccurrences(of: "8200", with: "8100")
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(file.replacingOccurrences(of: "8200", with: "8100") + "," + other)
    }
    await run(coordinator, .episode(try queued(0), accepting: acceptance))
    XCTAssertEqual(coordinator.failure?.message, EpisodeAvailability.identityConflictMessage(server: "emby"))
    XCTAssertNil(coordinator.session)
    XCTAssertFalse(
      PlaybackURLProtocol.stub.requests().contains { $0.url.path.contains("/Items/c1/PlaybackInfo") },
      "编号换成冲突的以后，没有冲突许可就不播")

    coordinator.failure = nil
    let reshownList = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    let reshown = try XCTUnwrap(reshownList?.first)
    let conflictAcceptance = EpisodeEntry(availability: reshown, trialBlock: nil).panelPlaybackAcceptance
    XCTAssertEqual(conflictAcceptance, .identityConflicts, "重建后的对应表按新编号说明编号冲突")
    await run(coordinator, .episode(try queued(0), accepting: conflictAcceptance))
    XCTAssertEqual(coordinator.session?.item.id, "c1")
    coordinator.endCurrentSession()
  }

  func testFinishedLookupRoundOnlyRebuildsThatShowsIndex() async throws {
    // 长风渡一轮补查结束：只让长风渡的集索引按新结果重建，另一部剧缓存着的集索引照常用，不重读。
    configureLibraryWithoutEpisodeIDs(
      #"{"Id":"far","Type":"Episode","ParentIndexNumber":2,"IndexNumber":38,"Path":"/emby/长风渡/Season 2/38.mkv","ProviderIds":{"Tvdb":"8038"}}"#)
    configureTvdbOnlyLibraryWithTmdbAccess()
    PlaybackURLProtocol.stub.configure {
      $0.providerSearch["\(Self.lan)|tmdb.200"] = Self.series(id: "s2", tmdb: "200")
      $0.episodes["\(Self.lan)|s2"] = Self.embyEpisodes(Self.embyEpisode("y1", season: 1, episode: 1, tmdb: 901))
    }
    let otherShow = try XCTUnwrap(
      EpisodePlaybackContext(
        media: MediaInfo(tmdb_id: 200, source: "themoviedb", media_id: "200", title: "另一部剧", type: "电视剧"),
        episodeGroup: nil, seasons: [1], libraryItem: nil))
    let otherEpisode = MoviePilotEpisode(TmdbEpisode(id: 901, episodeNumber: 1, seasonNumber: 1), season: 1, index: 0)
    let coordinator = makeCoordinator(makeService(), tmdb: ScriptedTmdbDirectory())
    let before = await coordinator.episodeAvailability(for: [otherEpisode], context: otherShow)
    XCTAssertEqual(before, [.playable(server: "emby")])
    func otherShowReads() -> Int {
      PlaybackURLProtocol.stub.requests().filter { $0.url.path.contains("s2") && $0.url.path.hasSuffix("/Episodes") }.count
    }
    let readsBefore = otherShowReads()

    let (ended, subscription) = lookupRoundEnd(coordinator)
    defer { subscription.cancel() }
    _ = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    await fulfillment(of: [ended], timeout: 10)
    _ = await coordinator.episodeAvailability(for: [otherEpisode], context: otherShow)
    XCTAssertEqual(otherShowReads(), readsBefore, "另一部剧的集索引没被作废")
  }

  func testRoundEndsAtTheDeadlineEvenIfARequestHangs() async throws {
    configureLibraryWithoutEpisodeIDs(
      #"{"Id":"far","Type":"Episode","ParentIndexNumber":2,"IndexNumber":38,"Path":"/emby/长风渡/Season 2/38.mkv","ProviderIds":{"Tvdb":"8038"}}"#)
    configureTvdbOnlyLibraryWithTmdbAccess()
    let episode = try groupEpisode(0)
    let coordinator = makeCoordinator(
      makeService(), tmdb: ScriptedTmdbDirectory(released: false), roundBudget: .milliseconds(400))
    let (ended, subscription) = lookupRoundEnd(coordinator)
    defer { subscription.cancel() }
    let started = ContinuousClock.now
    _ = await coordinator.episodeAvailability(for: [episode], context: context())
    await fulfillment(of: [ended], timeout: 5)
    XCTAssertLessThan(ContinuousClock.now - started, .seconds(3), "到点就结束，不等卡住的请求")
    let after = await coordinator.episodeAvailability(for: [episode], context: context(), forceRefresh: true)
    XCTAssertEqual(
      after, [.unverified(server: "emby", reason: .lookupIncomplete)], "没查成：可以试看，但先说明媒体库里可能已有")
  }

  func testUnreadableLibrarySettingsStillWarnThatTheEpisodeMayBeThere() async throws {
    // Emby 的媒体库配置读不到（这里没模拟那个接口，返回 404）：带编号的文件没法核对，缺的集不能直接说没有。
    configureLibraryWithoutEpisodeIDs(
      #"{"Id":"far","Type":"Episode","ParentIndexNumber":2,"IndexNumber":38,"Path":"/emby/长风渡/Season 2/38.mkv","ProviderIds":{"Tvdb":"8038"}}"#)
    let episode = try groupEpisode(0)
    let coordinator = makeCoordinator(makeService(), tmdb: ScriptedTmdbDirectory())
    let (ended, subscription) = lookupRoundEnd(coordinator)
    defer { subscription.cancel() }
    _ = await coordinator.episodeAvailability(for: [episode], context: context())
    await fulfillment(of: [ended], timeout: 10)
    let after = await coordinator.episodeAvailability(for: [episode], context: context(), forceRefresh: true)
    XCTAssertEqual(after, [.unverified(server: "emby", reason: .librarySettingsUnreadable)])
    XCTAssertEqual(after?.first?.allowsTrial, true, "提示之后仍可选择试看")
  }

  /// 没有 TMDB 单集 ID、Emby 也没解析出季号集号的文件，路径能对上 `transferRecord(mediaID: "100")`（挂载点不同）。
  private static let unnumberedFile =
    #"{"Id":"e-x","Type":"Episode","Name":"Emby 集名","SeriesName":"长风渡","Path":"/data/电视剧/长风渡 (2023)/Season 1/长风渡 - S01E10 - 第 10 集.mkv"}"#

  /// 一条成功的整理记录：剧集组 g1 第 1 季第 10 集。`mediaID` 是记录所属的剧，100 是长风渡。
  private static func transferRecord(mediaID: String, id: Int = 1) -> String {
    #"{"id":\#(id),"media_source":"themoviedb","media_id":"\#(mediaID)","type":"电视剧","seasons":"S01","episodes":"E10","episode_group":"g1","dest":"/media/tv/长风渡 (2023)/Season 1/长风渡 - S01E10 - 第 10 集.mkv","status":true}"#
  }

  /// 整理记录接口一页的 `data`。
  private static func transferPage(_ records: [String], total: Int?) -> String {
    #"{"list":[\#(records.joined(separator: ","))],"total":\#(total.map(String.init) ?? "null")}"#
  }

  /// 发出的整理记录查询，`title|page`。
  private func transferHistoryQueries() -> [String] {
    PlaybackURLProtocol.stub.requests().filter { $0.url.path == "/api/v1/history/transfer" }.map { request in
      let query = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
      func value(_ name: String) -> String { query.first { $0.name == name }?.value ?? "" }
      return "\(value("title"))|\(value("page"))"
    }
  }

  func testTransferRecordsAreLookedUpByTitlePrefixFirst() async throws {
    // MoviePilot 的 title 不带通配符时对标题和路径做分词包含匹配，短剧名会混进大量别的剧；先查标题以剧名开头的。
    configureLibraryWithoutEpisodeIDs(Self.unnumberedFile)
    PlaybackURLProtocol.stub.configure {
      $0.transferHistoryPages = ["长风渡*|1": Self.transferPage([Self.transferRecord(mediaID: "100")], total: 1)]
    }
    let coordinator = makeCoordinator(makeService())
    let availability = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    XCTAssertEqual(availability, [.playable(server: "emby")])
    XCTAssertEqual(transferHistoryQueries(), ["长风渡*|1"], "按开头查到了这部剧的记录，不再按包含查")
  }

  func testTransferRecordsFallBackToAContainingMatchWhenNoTitleStartsWithTheName() async throws {
    // 记录里存的标题可能和现在的剧名不同：按开头查到的记录里一条这部剧的都没有，才退回包含匹配。
    // 两种查法各自按整页条数和总数判断读完。
    configureLibraryWithoutEpisodeIDs(Self.unnumberedFile)
    let others = (1...100).map { Self.transferRecord(mediaID: "200", id: 1000 + $0) }
    PlaybackURLProtocol.stub.configure {
      $0.transferHistoryPages = [
        "长风渡*|1": Self.transferPage(others, total: 100),
        "长风渡|1": Self.transferPage(others, total: 101),
        "长风渡|2": Self.transferPage([Self.transferRecord(mediaID: "100")], total: 101),
      ]
    }
    let coordinator = makeCoordinator(makeService())
    let availability = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    XCTAssertEqual(availability, [.playable(server: "emby")])
    XCTAssertEqual(
      transferHistoryQueries(), ["长风渡*|1", "长风渡|1", "长风渡|2"],
      "按开头查：满页但总数只有 100 条就读完；包含匹配：第 1 页满页、总数 101，再读第 2 页，不足一页读完")
  }

  func testTitleWithWildcardCharactersFallsBackToAWildcardContainingMatch() async throws {
    // 剧名自带 `?`：MoviePilot 按通配符对整串匹配，原样传等于只认这个标题；退回时前后补 `*` 才是包含。
    configureLibraryWithoutEpisodeIDs(Self.unnumberedFile)
    PlaybackURLProtocol.stub.configure { $0.transferHistoryPages = ["Who?*|1": Self.transferPage([], total: 0)] }
    let coordinator = makeCoordinator(makeService())
    let context = try XCTUnwrap(
      EpisodePlaybackContext(
        media: MediaInfo(tmdb_id: 100, source: "themoviedb", media_id: "100", title: "Who?", type: "电视剧"),
        episodeGroup: "g1", seasons: [1, 2], libraryItem: nil))
    _ = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context)
    XCTAssertEqual(transferHistoryQueries(), ["Who?*|1", "*Who?*|1"])
  }

  func testTitleWithLikeCharactersIsSentAsIsForMoviePilotToEscape() async throws {
    // MoviePilot 按通配符查时把 `\`、`%`、`_` 转义成字面字符（`_glob_to_like`），TV 端原样传、只在末尾加 `*`；
    // 退回包含匹配时剧名里没有 `*`、`?`，原样传。
    configureLibraryWithoutEpisodeIDs(Self.unnumberedFile)
    let title = #"A\B_100%"#
    PlaybackURLProtocol.stub.configure { $0.transferHistoryPages = ["\(title)*|1": Self.transferPage([], total: 0)] }
    let coordinator = makeCoordinator(makeService())
    let context = try XCTUnwrap(
      EpisodePlaybackContext(
        media: MediaInfo(tmdb_id: 100, source: "themoviedb", media_id: "100", title: title, type: "电视剧"),
        episodeGroup: "g1", seasons: [1, 2], libraryItem: nil))
    _ = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context)
    XCTAssertEqual(transferHistoryQueries(), [title + "*|1", title + "|1"])
  }

  func testForcedRereadOnSeveralServersAsksForTransferRecordsOnce() async throws {
    // 两台服务器上的文件都没有 TMDB 单集编号：强制重读时两台的集都重读，这部剧的整理记录只重读一次，两台共用。
    configureLibraryWithoutEpisodeIDs(Self.embyEpisode("e-s2e3", season: 2, episode: 3, tmdb: nil))
    let second = "lan2.playback-tests.local"
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        "[\(Self.embyServer(name: "emby", host: Self.lan)),\(Self.embyServer(name: "emby2", host: second))]"
      $0.providerSearch["\(second)|tmdb.100"] = Self.series(id: "t1")
      $0.episodes["\(second)|t1"] = Self.embyEpisodes(Self.embyEpisode("f1", season: 2, episode: 4, tmdb: nil))
      $0.transferHistoryPages = ["长风渡*|1": Self.transferPage([Self.transferRecord(mediaID: "100")], total: 1)]
    }
    let coordinator = makeCoordinator(makeService())
    let episodes = try groupSeason1()
    _ = await coordinator.episodeAvailability(for: episodes, context: context())
    XCTAssertEqual(
      transferHistoryQueries().count, 2,
      "第二台的文件在第一台开始读时还没要过，读到的可能没有它们的记录，再增量读一次（一页）")

    _ = await coordinator.episodeAvailability(for: episodes, context: context(), forceRefresh: true)
    XCTAssertEqual(
      PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/Episodes") }.count, 4, "两台的集都重读了")
    XCTAssertEqual(transferHistoryQueries().count, 3, "整理记录这一轮只重读一次，不是每台各一次")
  }

  func testServerThatNeedsTransferRecordsWhileTheForcedRereadIsInFlightWaitsForIt() async throws {
    // 刚整理好的这一集只在第二台上，文件没有 TMDB 单集编号，要靠整理记录对上。强制重读时第一台先去重读整理记录，
    // 还没读完第二台也要了：第二台要等这次重读，不能拿缓存里这一轮以前的记录建索引（那样这一集对不上，还会缓存下来）。
    let second = "lan2.playback-tests.local"
    configureLibraryWithoutEpisodeIDs(
      #"{"Id":"e-y","Type":"Episode","Name":"Emby 集名","SeriesName":"长风渡","Path":"/data/电视剧/长风渡 (2023)/Season 1/长风渡 - S01E11 - 第 11 集.mkv"}"#
    )
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        "[\(Self.embyServer(name: "emby", host: Self.lan)),\(Self.embyServer(name: "emby2", host: second))]"
      $0.providerSearch["\(second)|tmdb.100"] = Self.series(id: "t1")
      $0.episodes["\(second)|t1"] = Self.embyEpisodes(Self.unnumberedFile)
      $0.transferHistoryPages = ["长风渡*|1": Self.transferPage([], total: 0)]
    }
    let coordinator = makeCoordinator(makeService())
    let episode = try groupEpisode(0)
    let before = await coordinator.episodeAvailability(for: [episode], context: context())
    XCTAssertNotEqual(before, [.playable(server: "emby2")], "整理之前两台都对不上")

    let records = DispatchSemaphore(value: 0)
    let secondEpisodes = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure {
      $0.transferHistoryPages = ["长风渡*|1": Self.transferPage([Self.transferRecord(mediaID: "100")], total: 1)]
      $0.transferHistoryGate = records
      $0.episodesGates[second] = secondEpisodes
    }
    let queriesBefore = transferHistoryQueries().count
    let reread = Task { await coordinator.episodeAvailability(for: [episode], context: context(), forceRefresh: true) }
    for _ in 0..<300 where transferHistoryQueries().count == queriesBefore {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(transferHistoryQueries().count, queriesBefore + 1, "第一台开始重读整理记录")
    secondEpisodes.signal()
    // 第二台读完集列表、要整理记录时，第一台的重读还没回来。
    try await Task.sleep(for: .milliseconds(300))
    records.signal()
    records.signal()
    let after = await reread.value
    XCTAssertEqual(after, [.playable(server: "emby2")])
    XCTAssertEqual(transferHistoryQueries().count, queriesBefore + 1, "第二台跟上第一台的重读，不另读")
  }

  /// 新入库的第 11 集：没有 TMDB 单集 ID，路径对得上 `transferRecordE11`。
  private static let unnumberedFileE11 =
    #"{"Id":"e-y","Type":"Episode","Name":"Emby 集名","SeriesName":"长风渡","Path":"/data/电视剧/长风渡 (2023)/Season 1/长风渡 - S01E11 - 第 11 集.mkv"}"#
  private static let transferRecordE11 =
    #"{"id":2,"media_source":"themoviedb","media_id":"100","type":"电视剧","seasons":"S01","episodes":"E11","episode_group":"g1","dest":"/media/tv/长风渡 (2023)/Season 1/长风渡 - S01E11 - 第 11 集.mkv","status":true}"#

  func testTransferRecordsAreReusedUntilANewFileAppearsThenReadIncrementally() async throws {
    configureLibraryWithoutEpisodeIDs(Self.unnumberedFile)
    PlaybackURLProtocol.stub.configure {
      $0.transferHistoryPages = ["长风渡*|1": Self.transferPage([Self.transferRecord(mediaID: "100")], total: 1)]
    }
    nonisolated(unsafe) var clock = Date()
    let coordinator = makeCoordinator(makeService(), now: { clock })
    let episodes = try groupSeason1()
    _ = await coordinator.episodeAvailability(for: episodes, context: context())
    XCTAssertEqual(transferHistoryQueries(), ["长风渡*|1"])

    clock += EpisodeResolver.episodeIndexTTL + 60
    let reused = await coordinator.episodeAvailability(for: episodes, context: context())
    XCTAssertEqual(reused?.first, .playable(server: "emby"))
    XCTAssertEqual(transferHistoryQueries().count, 1, "集索引过期重建，整理记录还在有效期内、文件没变，不重读")

    // 新整理入库第 11 集：MoviePilot 的第 1 页最前面是新记录，接着是读过的那条。
    configureLibraryWithoutEpisodeIDs(Self.unnumberedFile, Self.unnumberedFileE11)
    PlaybackURLProtocol.stub.configure {
      $0.transferHistoryPages = [
        "长风渡*|1": Self.transferPage([Self.transferRecordE11, Self.transferRecord(mediaID: "100")], total: 2)
      ]
    }
    clock += EpisodeResolver.episodeIndexTTL + 60
    let added = await coordinator.episodeAvailability(for: episodes, context: context())
    XCTAssertEqual(Array(added?.prefix(2) ?? []), [.playable(server: "emby"), .playable(server: "emby")])
    XCTAssertEqual(transferHistoryQueries(), ["长风渡*|1", "长风渡*|1"], "出现新文件就增量读，读到见过的记录为止")
  }

  func testIncrementalReadStartsOverWhenTheTotalShowsARecordWasRemoved() async throws {
    // 上次读到两条（第 10 集和别的剧的一条），总数 2。之后别的剧那条被删、新整理了第 11 集：第 1 页是新记录和第 10 集，
    // 总数仍是 2，对不上“上次 2 条 + 新出现 1 条”，从头重读，不留可能删掉的旧记录。
    configureLibraryWithoutEpisodeIDs(Self.unnumberedFile)
    PlaybackURLProtocol.stub.configure {
      $0.transferHistoryPages = [
        "长风渡*|1": Self.transferPage(
          [Self.transferRecord(mediaID: "100"), Self.transferRecord(mediaID: "200", id: 9)], total: 2)
      ]
    }
    let coordinator = makeCoordinator(makeService())
    _ = await coordinator.episodeAvailability(for: try groupSeason1(), context: context())
    PlaybackURLProtocol.stub.configure {
      $0.transferHistoryPages = [
        "长风渡*|1": Self.transferPage([Self.transferRecordE11, Self.transferRecord(mediaID: "100")], total: 2)
      ]
    }
    _ = await coordinator.episodeAvailability(for: try groupSeason1(), context: context(), forceRefresh: true)
    XCTAssertEqual(transferHistoryQueries(), ["长风渡*|1", "长风渡*|1", "长风渡*|1"], "增量读一页，总数对不上，从头再读")
  }

  func testShowWithoutTransferRecordsIsNotReReadOnEveryVisit() async throws {
    // 不是 MoviePilot 整理的剧：两种查法都没有这部剧的记录。查不到的结果也缓存；出现新文件时两种查法各增量读一页。
    configureLibraryWithoutEpisodeIDs(Self.unnumberedFile)
    let others = (1...100).map { Self.transferRecord(mediaID: "200", id: 1000 + $0) }
    PlaybackURLProtocol.stub.configure {
      $0.transferHistoryPages = [
        "长风渡*|1": Self.transferPage([], total: 0),
        "长风渡|1": Self.transferPage(others, total: 150),
        "长风渡|2": Self.transferPage(Array(others.prefix(50)).map { $0.replacingOccurrences(of: #""id":1"#, with: #""id":2"#) }, total: 150),
      ]
    }
    nonisolated(unsafe) var clock = Date()
    let coordinator = makeCoordinator(makeService(), now: { clock })
    _ = await coordinator.episodeAvailability(for: try groupSeason1(), context: context())
    XCTAssertEqual(transferHistoryQueries(), ["长风渡*|1", "长风渡|1", "长风渡|2"])

    clock += EpisodeResolver.episodeIndexTTL + 60
    _ = await coordinator.episodeAvailability(for: try groupSeason1(), context: context())
    XCTAssertEqual(transferHistoryQueries().count, 3, "查不到的结果也沿用")

    configureLibraryWithoutEpisodeIDs(Self.unnumberedFile, Self.unnumberedFileE11)
    clock += EpisodeResolver.episodeIndexTTL + 60
    _ = await coordinator.episodeAvailability(for: try groupSeason1(), context: context())
    XCTAssertEqual(
      transferHistoryQueries(), ["长风渡*|1", "长风渡|1", "长风渡|2", "长风渡*|1", "长风渡|1"],
      "新文件：按开头查还是空的（总数没变），按包含查第 1 页就遇到读过的，不再读第 2 页")
  }

  func testServerJoiningAnInFlightReadWithANewFileReadsAgain() async throws {
    // 第一台开始读整理记录（那时还没有第 11 集的记录）；第二台带着刚入库的第 11 集跟上这次在途的读取。
    // 读回来的结果不覆盖第二台的新文件，第二台再增量读一次，第 11 集对上记录。
    let second = "lan2.playback-tests.local"
    configureLibraryWithoutEpisodeIDs(Self.unnumberedFile)
    let records = DispatchSemaphore(value: 0)
    let secondEpisodes = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        "[\(Self.embyServer(name: "emby", host: Self.lan)),\(Self.embyServer(name: "emby2", host: second))]"
      $0.providerSearch["\(second)|tmdb.100"] = Self.series(id: "t1")
      $0.episodes["\(second)|t1"] = Self.embyEpisodes(Self.unnumberedFileE11)
      $0.transferHistoryPages = ["长风渡*|1": Self.transferPage([Self.transferRecord(mediaID: "100")], total: 1)]
      $0.transferHistoryGate = records
      $0.episodesGates[second] = secondEpisodes
    }
    let coordinator = makeCoordinator(makeService())
    let episodes = try groupSeason1()
    let load = Task { await coordinator.episodeAvailability(for: episodes, context: context()) }
    for _ in 0..<300 where transferHistoryQueries().isEmpty {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(transferHistoryQueries().count, 1, "第一台开始读")
    secondEpisodes.signal()
    try await Task.sleep(for: .milliseconds(300))
    // 第一台的那次请求已经按旧数据回了；之后的请求能读到新整理的第 11 集。
    PlaybackURLProtocol.stub.configure {
      $0.transferHistoryPages = [
        "长风渡*|1": Self.transferPage([Self.transferRecordE11, Self.transferRecord(mediaID: "100")], total: 2)
      ]
    }
    records.signal()
    records.signal()
    let availability = await load.value
    XCTAssertEqual(Array(availability?.prefix(2) ?? []), [.playable(server: "emby"), .playable(server: "emby2")])
    XCTAssertEqual(transferHistoryQueries().count, 2, "第二台再增量读一次")
  }

  func testSpecialsThatTMDBDoesNotHaveDoNotTurnEveryMissingEpisodeIntoAReadFailure() async throws {
    // 服务器上有特别篇（第 0 季，没有 TMDB 单集编号），TMDB 没有第 0 季，MoviePilot 的第 0 季集列表是空的。
    // 季列表里确实没有第 0 季：这个文件按集列表里没有那一集处理，缺的集照常是没有（可以试看），不是整部剧都读取失败。
    configureLibraryWithoutEpisodeIDs(
      Self.embyEpisode("e-s2e3", season: 2, episode: 3, tmdb: 555), Self.embyEpisode("sp1", season: 0, episode: 1, tmdb: nil))
    PlaybackURLProtocol.stub.configure {
      $0.tmdbEpisodes["/api/v1/tmdb/100/0"] = "[]"
      $0.mediaSeasons = #"[{"season_number":1,"name":"第 1 季"},{"season_number":2,"name":"第 2 季"}]"#
    }
    let coordinator = makeCoordinator(makeService())
    let availability = await coordinator.episodeAvailability(
      for: try defaultSeason2Episodes(), context: context(group: nil))
    XCTAssertEqual(availability, [.notOnServer, .playable(server: "emby"), .notOnServer, .notOnServer])
    let seasonsRequest = try XCTUnwrap(
      PlaybackURLProtocol.stub.requests().first { $0.url.path == "/api/v1/media/seasons" }, "集列表是空的才读季列表")
    let query = URLComponents(url: seasonsRequest.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    XCTAssertEqual(query.first { $0.name == "media_source" }?.value, "themoviedb", "按 TMDB 身份查，不按剧名识别")
    XCTAssertEqual(query.first { $0.name == "media_id" }?.value, "100")
  }

  func testSpecialsThatTMDBDoesNotHaveDoNotStopAutoplayAtAMissingEpisode() async throws {
    // 同样的特别篇：MoviePilot 的第 0 季集列表是空的、季列表里没有第 0 季，不算没读全。
    // 组内第 11 集不在服务器上，播完第 10 集照常跳过它接着播第 12 集，不停在“读取失败”上。
    configureDefaultOrderLibrary()
    PlaybackURLProtocol.stub.configure {
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(
        Self.embyEpisode("e-s2e3", season: 2, episode: 3, tmdb: 555),
        Self.embyEpisode("sp1", season: 0, episode: 1, tmdb: nil),
        Self.embyEpisode("e-s2e5", season: 2, episode: 5, tmdb: 557))
      $0.tmdbEpisodes["/api/v1/tmdb/100/0"] = "[]"
      $0.mediaSeasons = #"[{"season_number":1,"name":"第 1 季"},{"season_number":2,"name":"第 2 季"}]"#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    let session = try XCTUnwrap(coordinator.session)
    let next = try await coordinator.adjacentEpisode(.next, from: session.playback)
    XCTAssertEqual(
      next,
      .play(try queueEntry(2, item: try Self.serverEpisode("e-s2e5", season: 2, episode: 5, tmdb: 557)), skippedMissing: true))
    coordinator.endCurrentSession()
  }

  func testServerEpisodeMatchedByTransferRecordIsConfirmed() async throws {
    // 文件没有 TMDB 单集 ID，Emby 也没解析出季号集号；路径和整理记录对得上（挂载点不同）：按记录的剧集组编号确定是组内第 10 集。
    configureLibraryWithoutEpisodeIDs(Self.unnumberedFile)
    PlaybackURLProtocol.stub.configure {
      $0.transferHistory = """
        [{"id":2,"media_source":"themoviedb","media_id":"200","type":"电视剧","seasons":"S01","episodes":"E10","dest":"/media/别的剧/Season 1/长风渡 - S01E10 - 第 10 集.mkv","status":true},
         {"id":1,"media_source":"themoviedb","media_id":"100","type":"电视剧","seasons":"S01","episodes":"E10","episode_group":"g1","dest":"/media/tv/长风渡 (2023)/Season 1/长风渡 - S01E10 - 第 10 集.mkv","status":true}]
        """
    }
    let coordinator = makeCoordinator(makeService())
    let inGroup = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    XCTAssertEqual(inGroup, [.playable(server: "emby")])
    let defaultOrder = try defaultSeason2Episodes()
    let inDefault = await coordinator.episodeAvailability(for: [defaultOrder[1]], context: context(group: nil))
    XCTAssertEqual(inDefault, [.playable(server: "emby")], "详情页选不选剧集组都是同一集")

    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(coordinator.session?.item.id, "e-x")
    coordinator.endCurrentSession()
  }

  func testSameDirectoryVersionsBothRemainPlaybackCandidates() async throws {
    configureLibraryWithoutEpisodeIDs(
      #"{"Id":"original","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"Path":"/emby/长风渡/Season 2/03.mp4"}"#,
      #"{"Id":"alternate","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"Path":"/emby/长风渡/Season 2/03.mkv"}"#)
    PlaybackURLProtocol.stub.configure {
      $0.transferHistory = """
        [{"id":1,"media_source":"themoviedb","media_id":"100","type":"电视剧","seasons":"S02","episodes":"E03","dest":"/mp/长风渡/Season 2/03.mp4","status":true}]
        """
      $0.items.removeValue(forKey: "\(Self.lan)|original")
    }
    let coordinator = makeCoordinator(makeService())
    let availability = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    XCTAssertEqual(availability, [.playable(server: "emby")])
    await run(coordinator, .episode(try queued(0), accepting: .confirmedOnly))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(coordinator.session?.item.id, "alternate")
    let itemPaths = PlaybackURLProtocol.stub.requests().map(\.url.path)
    XCTAssertTrue(itemPaths.contains { $0.hasSuffix("/Items/original") })
    coordinator.endCurrentSession()
  }

  func testSpecificEpisodeTitleConfirmsPlaybackAndMustStillMatchAtStart() async throws {
    let item = #"{"Id":"e-title","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"Name":"重逢","PremiereDate":"2025-10-02T16:00:00Z","Path":"/emby/长风渡/Season 2/03.mkv","ProviderIds":{"Tvdb":"8001"}}"#
    configureLibraryWithoutEpisodeIDs(item)
    PlaybackURLProtocol.stub.configure {
      $0.tmdbEpisodes["/api/v1/tmdb/100/2"] =
        #"[{"id":555,"episode_number":3,"season_number":2,"name":"重逢","air_date":"2025-10-04"}]"#
    }
    // 媒体库配置读不到：服务器的标题可能是 TMDB 按季号集号给的，不能拿来核实。
    let unknownSource = makeCoordinator(makeService(), tmdb: ScriptedTmdbDirectory())
    let (unknownEnded, unknownSubscription) = lookupRoundEnd(unknownSource)
    defer { unknownSubscription.cancel() }
    _ = await unknownSource.episodeAvailability(for: [try groupEpisode(0)], context: context())
    await fulfillment(of: [unknownEnded], timeout: 10)
    let unverified = await unknownSource.episodeAvailability(for: [try groupEpisode(0)], context: context())
    guard case .uncertain? = unverified?.first else { return XCTFail("来源不明时只按季号集号") }

    // 只用 TVDB 刮单集，TVDB 编号在 TMDB 明确查空：标题才拿来核实。
    configureTvdbOnlyLibraryWithTmdbAccess()
    let coordinator = makeCoordinator(makeService(), tmdb: ScriptedTmdbDirectory())
    let (ended, subscription) = lookupRoundEnd(coordinator)
    defer { subscription.cancel() }
    let pending = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    guard case .uncertain? = pending?.first else { return XCTFail("编号还没查清时不用标题确认") }
    await fulfillment(of: [ended], timeout: 10)
    let availability = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    XCTAssertEqual(availability, [.playable(server: "emby")])
    XCTAssertEqual(EpisodeEntry(availability: availability?.first).primaryAction, .play)
    await run(coordinator, .episode(try queued(0), accepting: .confirmedOnly))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(coordinator.session?.item.id, "e-title")
    coordinator.endCurrentSession()

    PlaybackURLProtocol.stub.configure {
      let changed = item.replacingOccurrences(of: "重逢", with: "另一集")
      $0.items["\(Self.lan)|e-title"] = changed
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(changed)
    }
    await run(coordinator, .episode(try queued(0), accepting: .confirmedOnly))
    XCTAssertNil(coordinator.session, "起播前标题变化时不能绕过面板使用季集号兜底")
  }

  func testNextEpisodeMatchedOnlyByNumbersPlaysWithoutStopping() async throws {
    // 第 2 季第 3 集带编号，第 4 集没有：下一集照样接着播第 4 集的文件。
    configureLibraryWithoutEpisodeIDs(
      Self.embyEpisode("e-s2e3", season: 2, episode: 3, tmdb: 555),
      Self.embyEpisode("e-s2e4", season: 2, episode: 4, tmdb: nil))
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    let session = try XCTUnwrap(coordinator.session)
    let next = try await coordinator.adjacentEpisode(.next, from: session.playback)
    guard case .play(let entry, let skipped) = next else { return XCTFail("应接着播第 4 集，实际 \(next)") }
    XCTAssertEqual(entry.item.id, "e-s2e4")
    XCTAssertEqual(entry.episode.tmdbEpisodeID, 556)
    XCTAssertFalse(skipped)

    var result: PlaybackCoordinator.SwitchResult?
    coordinator.switchItem(
      to: entry.item.id,
      episode: QueuedEpisode(context: context(), episode: entry.episode, seasonEpisodes: entry.seasonEpisodes),
      in: session
    ) { result = $0 }
    await coordinator.switchTaskForTesting?.value
    guard case .switched = result else { return XCTFail("应换到第 4 集的文件，实际 \(String(describing: result))") }
    XCTAssertEqual(session.item.id, "e-s2e4")
    XCTAssertEqual(
      PlaybackURLProtocol.stub.requests().filter { $0.url.path == "/Shows/s1/Episodes" }.count, 1,
      "没有编号的条目按缓存的集索引核对，不重读整部剧")
    coordinator.endCurrentSession()
  }

  func testConfirmedEpisodeOnAnotherServerWinsOverANumberMatch() async throws {
    // 所属服务器 emby 上只按季号集号对上，emby2 上的文件带编号：以编号为准，播 emby2 的。
    configureLibraryWithoutEpisodeIDs(Self.embyEpisode("e-s2e3", season: 2, episode: 3, tmdb: nil))
    let second = "lan2.playback-tests.local"
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        "[\(Self.embyServer(name: "emby", host: Self.lan)),\(Self.embyServer(name: "emby2", host: second))]"
      $0.providerSearch["\(second)|tmdb.100"] = Self.series(id: "t1")
      $0.episodes["\(second)|t1"] = Self.embyEpisodes(Self.embyEpisode("f1", season: 2, episode: 3, tmdb: 555))
      $0.items["\(second)|f1"] = Self.embyEpisode("f1", season: 2, episode: 3, tmdb: 555)
    }
    let coordinator = makeCoordinator(makeService())
    let owned = context(libraryServer: "emby")
    let availability = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: owned)
    XCTAssertEqual(availability, [.playable(server: "emby2")])

    await run(coordinator, .episode(try queued(0, owned), accepting: .numberMatches))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(coordinator.session?.item.id, "f1")
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path == "/Items/e-s2e3/PlaybackInfo" })
    coordinator.endCurrentSession()
  }

  func testAvailabilityMarksEachEpisodeAndReusesTheServerIndex() async throws {
    configureDefaultOrderLibrary()
    let coordinator = makeCoordinator(makeService())
    let missingID = MoviePilotEpisode(TmdbEpisode(id: nil, episodeNumber: 13), season: 1, index: 3)
    let episodes = [try groupEpisode(0), try groupEpisode(1), try groupEpisode(2), missingID]
    let availability = await coordinator.episodeAvailability(for: episodes, context: context())
    XCTAssertEqual(
      availability, [.playable(server: "emby"), .notOnServer, .playable(server: "emby"), .unidentifiable(.missingEpisodeID)])

    _ = await coordinator.episodeAvailability(for: episodes, context: context())
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertEqual(
      PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/Episodes") }.count, 1,
      "详情页的每集状态和起播共用这部剧的集索引")
    coordinator.endCurrentSession()
  }

  /// 默认顺序的第 2 季：554–557 依次是第 2–5 集。
  private static let defaultSeason2 =
    #"[{"id":554,"season_number":2,"episode_number":2},{"id":555,"season_number":2,"episode_number":3},{"id":556,"season_number":2,"episode_number":4},{"id":557,"season_number":2,"episode_number":5}]"#

  /// 一个文件包含第 2 季第 3、4 集，服务器只给它记了第 3 集的 TMDB 单集 ID（555）。
  private static let multiEpisodeFile =
    #"{"Id":"e-s2e3-4","Type":"Episode","Name":"Emby 集名","SeriesName":"长风渡","ParentIndexNumber":2,"IndexNumber":3,"IndexNumberEnd":4,"ProviderIds":{"Tmdb":"555"}}"#

  // MARK: 叫媒体服务器入库

  private static let nas2 = "nas2.playback-tests.local"
  private static let organizedFile = TransferredFileLocation(
    path: "/media/电视剧/国产剧/长风渡 (2023)/Season 2/长风渡 - S02E05.mkv", category: "国产剧")

  /// 两台 Emby：第一台有这部剧（s1），第二台没有。
  private func configureTwoServersWithSeriesOnTheFirst() {
    configureDefaultOrderLibrary()
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.lan)),\(Self.embyServer(name: "nas2", host: Self.nas2))]"
    }
  }

  private func refreshRequests() -> [String] {
    PlaybackURLProtocol.stub.requests().filter { $0.method == "POST" && $0.url.path.hasSuffix("Refresh") }.map {
      "\($0.url.host ?? "")\($0.url.path)" + ($0.url.query.map { "?\($0)" } ?? "")
    }
  }

  func testLibraryScanRefreshesOnlyTheSeriesWhereItIsAlreadyOnTheServer() async throws {
    configureTwoServersWithSeriesOnTheFirst()
    let coordinator = makeCoordinator(makeService())
    await coordinator.requestLibraryScan(context: context(), scope: .located(Self.organizedFile))

    XCTAssertEqual(refreshRequests(), ["\(Self.lan)/Items/s1/Refresh?Recursive=true"], "已有这部剧的服务器只刷新这部剧")
    XCTAssertFalse(
      PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/Library/SelectableMediaFolders") },
      "有服务器已经有这部剧时，不去别的服务器找媒体库、也不刷新整个库")
  }

  func testLibraryScanWithoutTheSeriesRefreshesTheLibraryHoldingTheFile() async throws {
    configureTwoServersWithSeriesOnTheFirst()
    PlaybackURLProtocol.stub.configure {
      $0.providerSearch = [:]
      $0.mediaFolders = [
        Self.lan: #"[{"Id":"lib-movie","SubFolders":[{"Path":"/media/电影"}]},{"Id":"lib-tv","SubFolders":[{"Path":"/media/电视剧"}]}]"#,
        Self.nas2: #"[{"Id":"lib-other","SubFolders":[{"Path":"/volume1/影视"}]}]"#,
      ]
    }
    let coordinator = makeCoordinator(makeService())
    await coordinator.requestLibraryScan(context: context(), scope: .located(Self.organizedFile))

    XCTAssertEqual(
      refreshRequests(), ["\(Self.lan)/Items/lib-tv/Refresh?Recursive=true"],
      "哪台都没有这部剧时只刷新文件所在的媒体库，对不上的服务器不刷新")
  }

  func testLibraryScanRefreshesEveryWholeLibraryWhenThePathMatchesNowhere() async throws {
    // Docker 里 MoviePilot 和 Emby 挂载的路径不同：照 MoviePilot 的做法刷新整个库。
    configureTwoServersWithSeriesOnTheFirst()
    PlaybackURLProtocol.stub.configure {
      $0.providerSearch = [:]
      $0.mediaFolders = [Self.lan: #"[{"Id":"lib-tv","SubFolders":[{"Path":"/data/tv"}]}]"#]
    }
    let coordinator = makeCoordinator(makeService())
    await coordinator.requestLibraryScan(
      context: context(), scope: .located(TransferredFileLocation(path: Self.organizedFile.path, category: nil)))

    XCTAssertEqual(refreshRequests(), ["\(Self.lan)/Library/Refresh", "\(Self.nas2)/Library/Refresh"])
  }

  func testLibraryScanSkipsAServerThatCannotBeReached() async throws {
    configureTwoServersWithSeriesOnTheFirst()
    PlaybackURLProtocol.stub.configure {
      $0.providerSearch = [:]
      $0.unreachableHosts = [Self.nas2]
    }
    let coordinator = makeCoordinator(makeService())
    await coordinator.requestLibraryScan(
      context: context(), scope: .located(TransferredFileLocation(path: "/downloads/x.mkv", category: nil)))

    XCTAssertEqual(refreshRequests(), ["\(Self.lan)/Library/Refresh"], "连不上的服务器查不到有没有这部剧，不刷新它")
  }

  func testLibraryScanNeedsInAppPlayback() async throws {
    configureTwoServersWithSeriesOnTheFirst()
    let coordinator = makeCoordinator(makeService(superUser: false))
    await coordinator.requestLibraryScan(context: context(), scope: .located(Self.organizedFile))
    await coordinator.requestLibraryScan(context: context(), scope: .everything)
    XCTAssertTrue(PlaybackURLProtocol.stub.requests().isEmpty)
  }

  func testWholeLibraryFallbackRefreshesEveryServerWithoutLookingForTheSeries() async throws {
    // 试看服务的兜底：按位置刷新过还没入库，可能刷错了地方，有没有这部剧都每台刷新整个库。
    configureTwoServersWithSeriesOnTheFirst()
    let coordinator = makeCoordinator(makeService())
    await coordinator.requestLibraryScan(context: context(), scope: .everything)

    XCTAssertEqual(refreshRequests(), ["\(Self.lan)/Library/Refresh", "\(Self.nas2)/Library/Refresh"])
    XCTAssertFalse(
      PlaybackURLProtocol.stub.requests().contains { $0.method == "GET" && $0.url.path.hasSuffix("/Items") },
      "兜底不再查这部剧在哪")
  }

  private func configureMultiEpisodeFile() {
    configureDefaultOrderLibrary()
    PlaybackURLProtocol.stub.configure {
      $0.episodes = ["\(Self.lan)|s1": Self.embyEpisodes(Self.multiEpisodeFile)]
      $0.items["\(Self.lan)|e-s2e3-4"] = Self.multiEpisodeFile
      $0.tmdbEpisodes["/api/v1/tmdb/100/2"] = Self.defaultSeason2
    }
  }

  private func defaultSeason2Episodes() throws -> [MoviePilotEpisode] {
    MoviePilotEpisode.list(
      try JSONDecoder().decode([TmdbEpisode].self, from: Data(Self.defaultSeason2.utf8)), season: 2)
  }

  func testSecondEpisodeOfAMultiEpisodeFileIsPlayable() async throws {
    configureMultiEpisodeFile()
    let coordinator = makeCoordinator(makeService())
    let season = try defaultSeason2Episodes()
    let context = context(group: nil)
    let availability = await coordinator.episodeAvailability(for: season, context: context)
    XCTAssertEqual(
      availability, [.notOnServer, .playable(server: "emby"), .playable(server: "emby"), .notOnServer],
      "第 4 集在第 3 集的文件里，不能当成不在服务器上（否则会给它试看）")

    await run(coordinator, .episode(QueuedEpisode(context: context, episode: season[2], seasonEpisodes: season), accepting: .numberMatches))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(coordinator.session?.item.id, "e-s2e3-4", "播第 4 集就是播这个文件")
    coordinator.endCurrentSession()
  }

  func testGoingBackOntoTheSecondEpisodeOfAMultiEpisodeFilePlaysThatFile() async throws {
    configureMultiEpisodeFile()
    let e5 = Self.embyEpisode("e-s2e5", season: 2, episode: 5, tmdb: 557)
    PlaybackURLProtocol.stub.configure {
      $0.episodes = ["\(Self.lan)|s1": Self.embyEpisodes(Self.multiEpisodeFile, e5)]
      $0.items["\(Self.lan)|e-s2e5"] = e5
    }
    let coordinator = makeCoordinator(makeService())
    let season = try defaultSeason2Episodes()
    let context = context(group: nil)
    await run(coordinator, .episode(QueuedEpisode(context: context, episode: season[3], seasonEpisodes: season), accepting: .numberMatches))
    let session = try XCTUnwrap(coordinator.session)

    let previous = try await coordinator.adjacentEpisode(.previous, from: session.playback)
    guard case .play(let entry, _) = previous else { return XCTFail("应能回到第 4 集，实际 \(previous)") }
    XCTAssertEqual(entry.episode.tmdbEpisodeID, 556)
    XCTAssertEqual(entry.item.id, "e-s2e3-4")

    var result: PlaybackCoordinator.SwitchResult?
    coordinator.switchItem(
      to: entry.item.id,
      episode: QueuedEpisode(context: context, episode: entry.episode, seasonEpisodes: entry.seasonEpisodes),
      in: session
    ) { result = $0 }
    await coordinator.switchTaskForTesting?.value
    guard case .switched = result else { return XCTFail("应换到包含第 4 集的文件，实际 \(String(describing: result))") }
    XCTAssertEqual(session.item.id, "e-s2e3-4")
    coordinator.endCurrentSession()
  }

  func testMultiEpisodeFileThatCannotBeVerifiedIsNotTreatedAsMissing() async throws {
    configureMultiEpisodeFile()
    PlaybackURLProtocol.stub.configure { $0.tmdbEpisodes["/api/v1/tmdb/100/2"] = "[]" }
    let coordinator = makeCoordinator(makeService())
    let season = try defaultSeason2Episodes()
    let availability = await coordinator.episodeAvailability(for: season, context: context(group: nil))
    XCTAssertEqual(availability?[1], .playable(server: "emby"), "文件自己记着的那一集照常能播")
    guard case .failed(let message) = availability?[2] else {
      return XCTFail("读不到默认顺序列表时第 4 集无法确认：\(String(describing: availability))")
    }
    XCTAssertTrue(message.contains("第 2 季集列表是空的"), message)
  }

  func testDetailPageOffersEpisodeEntriesForASeriesNotInTheLibrary() async throws {
    // 整部剧还不在媒体库里：没有整剧播放入口，但集列表要能查每集（都不在库）并提供试看。
    enableInAppPlaybackPreferenceForTest()
    configureDefaultOrderLibrary()
    let service = makeService()
    services.append(service)
    let detail = MediaInfo(tmdb_id: 100, source: "themoviedb", media_id: "100", title: "长风渡", type: "电视剧")
    let viewModel = MediaDetailViewModel(detail: detail, apiService: service)
    viewModel.applyFullDetail(detail)
    try await waitUntil { viewModel.episodePlayback != nil }
    XCTAssertEqual(viewModel.episodePlayback, EpisodePlaybackSource(libraryItem: nil))
    XCTAssertNil(viewModel.inAppPlaybackTarget)
    viewModel.cancelForPop()
  }

  func testEpisodePlaybackNeedsBackend326() async throws {
    configureDefaultOrderLibrary()
    backendVersion = "v3.2.5"
    let coordinator = makeCoordinator(makeService())
    let availability = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    XCTAssertNil(availability, "旧后端不显示每集的播放状态")
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertEqual(coordinator.failure?.message, PlaybackError.backendTooOld.errorDescription)
    XCTAssertTrue(PlaybackURLProtocol.stub.requests().isEmpty, "不发任何请求")
  }

  func testEpisodeIsLookedUpOnTheServerMoviePilotNamesFirst() async throws {
    configureDefaultOrderLibrary()
    let second = "lan2.playback-tests.local"
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        "[\(Self.embyServer(name: "emby", host: Self.lan)),\(Self.embyServer(name: "emby2", host: second))]"
      $0.providerSearch["\(second)|tmdb.100"] = Self.series(id: "t1")
      $0.episodes["\(second)|t1"] = Self.embyEpisodes(Self.embyEpisode("f1", season: 1, episode: 10, tmdb: 555))
      $0.items["\(second)|f1"] = Self.embyEpisode("f1", season: 1, episode: 10, tmdb: 555)
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0, context(libraryServer: "emby2")), accepting: .numberMatches))

    XCTAssertEqual(coordinator.session?.item.id, "f1")
    XCTAssertFalse(
      PlaybackURLProtocol.stub.requests().contains { $0.url.host == Self.lan && $0.url.path.hasSuffix("/Episodes") },
      "入库查询说在 emby2，先查它，找到了就不再查别的服务器")
    coordinator.endCurrentSession()
  }

  func testNextEpisodeFollowsMoviePilotOrderOnTheCurrentServer() async throws {
    configureDefaultOrderLibrary()
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    let session = try XCTUnwrap(coordinator.session)

    let next = try await coordinator.adjacentEpisode(.next, from: session.playback)
    XCTAssertEqual(
      next,
      .play(
        try queueEntry(2, item: try Self.serverEpisode("e-s2e5", season: 2, episode: 5, tmdb: 557)),
        skippedMissing: true),
      "组内第 11 集服务器上没有，跳到第 12 集；不用 Emby 自己的相邻集（S2E4）")
    let previous = try await coordinator.adjacentEpisode(.previous, from: session.playback)
    XCTAssertEqual(previous, .end)
    let tmdbRequest = try XCTUnwrap(
      PlaybackURLProtocol.stub.requests().first { $0.url.path == "/api/v1/tmdb/100/1" })
    XCTAssertTrue(tmdbRequest.url.query?.contains("episode_group=g1") == true, "沿用开播时冻结的剧集组")

    // 换到下一集：沿用冻结的上下文，标题按详情页编号。
    var result: PlaybackCoordinator.SwitchResult?
    coordinator.switchItem(to: "e-s2e5", episode: try queued(2), in: session) { result = $0 }
    await coordinator.switchTaskForTesting?.value
    guard case .switched = result else { return XCTFail("应换到下一集，实际 \(String(describing: result))") }
    XCTAssertEqual(session.episode?.episode, try groupEpisode(2))
    XCTAssertEqual(session.episode?.context, context())
    XCTAssertEqual(session.titles.primary, "第 1 季 第 12 集 · 归来")
    coordinator.endCurrentSession()
  }

  func testNextEpisodeOnAnotherServerStopsTheQueue() async throws {
    configureDefaultOrderLibrary()
    let second = "lan2.playback-tests.local"
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        "[\(Self.embyServer(name: "emby", host: Self.lan)),\(Self.embyServer(name: "emby2", host: second))]"
      $0.providerSearch["\(second)|tmdb.100"] = Self.series(id: "t1")
      $0.episodes["\(second)|t1"] = Self.embyEpisodes(Self.embyEpisode("f2", season: 1, episode: 11, tmdb: 556))
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    let session = try XCTUnwrap(coordinator.session)

    let next = try await coordinator.adjacentEpisode(.next, from: session.playback)
    guard case .stop(let reason) = next else { return XCTFail("下一集只在另一台服务器上，要停下，实际 \(next)") }
    XCTAssertTrue(reason.contains("另一台媒体服务器"), reason)

    coordinator.endSession(session, notice: reason)
    XCTAssertNil(coordinator.session)
    XCTAssertEqual(coordinator.notice?.message, reason, "退出后告诉用户为什么没有接着播")
  }

  func testInAppPlaybackTurnedOffInSettingsOffersNothing() async throws {
    configureDefaultOrderLibrary()
    enabledInSettings = false
    let coordinator = makeCoordinator(makeService())
    let availability = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    XCTAssertNil(availability)
    let target = await coordinator.locateLibraryItem(
      "s1", expected: context().expected)
    XCTAssertNil(target, "设置里关掉后详情页不显示播放")
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertEqual(coordinator.failure?.message, PlaybackError.disabledInSettings.errorDescription)
    XCTAssertTrue(PlaybackURLProtocol.stub.requests().isEmpty, "不发任何请求")
  }

  func testEpisodeResumePointIsReadFreshBeforeStarting() async throws {
    configureDefaultOrderLibrary()
    let coordinator = makeCoordinator(makeService())
    _ = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    // 集索引是刚才读的（没有续播点）；之后在别处看到 30 分钟，Emby 上的单条条目已经更新。
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e-s2e3"] =
        #"{"Id":"e-s2e3","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"ProviderIds":{"Tmdb":"555"},"RunTimeTicks":\#(Self.twoHours),"UserData":{"PlaybackPositionTicks":18000000000}}"#
    }
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertEqual(coordinator.session?.startSeconds, 1800, "续播点以起播前重新读到的为准，不用集索引里的旧值")
    XCTAssertEqual(coordinator.session?.playback.title, "长风渡 · 第 1 季 第 10 集 · 重逢")
    coordinator.endCurrentSession()
  }

  func testResumeStartsTheCopyWithTheResumePointEvenIfTheIndexPredatesIt() async throws {
    configureDefaultOrderLibrary()
    let coordinator = makeCoordinator(makeService())
    // 集索引建的时候只有 s1 这一份。
    _ = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    // 之后另一个媒体库多了一份 4K（uhd），续播点在它上面；60 秒的集索引里还没有它。
    let uhdEpisode =
      #"{"Id":"x-uhd","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"ProviderIds":{"Tmdb":"555"},"RunTimeTicks":\#(Self.twoHours),"UserData":{"PlaybackPositionTicks":18000000000}}"#
    PlaybackURLProtocol.stub.configure {
      $0.providerSearch["\(Self.lan)|tmdb.100"] = [Self.series(), Self.series(id: "uhd")].joined(separator: ",")
      $0.episodes["\(Self.lan)|uhd"] = Self.embyEpisodes(uhdEpisode)
      $0.items["\(Self.lan)|x-uhd"] = uhdEpisode
    }
    var queued = try queued(0)
    queued.preferredFile = ServerFileRef(server: "emby", itemID: "x-uhd")
    await run(coordinator, .episode(queued, accepting: .confirmedOnly))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(coordinator.session?.item.id, "x-uhd", "播有续播点的那一份，不从头播旧索引里的另一份")
    XCTAssertEqual(coordinator.session?.startSeconds, 1800)
    coordinator.endCurrentSession()
  }

  func testUnplayableCopyFallsBackToAnotherCopyOnTheSameServer() async throws {
    configureDefaultOrderLibrary()
    PlaybackURLProtocol.stub.configure {
      // 同一部剧在两个媒体库：strm 库排在前面，本地文件库在后面。
      $0.providerSearch["\(Self.lan)|tmdb.100"] = [Self.series(id: "strm"), Self.series(id: "local")].joined(separator: ",")
      $0.episodes = [
        "\(Self.lan)|strm": Self.embyEpisodes(Self.embyEpisode("x-strm", season: 2, episode: 3, tmdb: 555)),
        "\(Self.lan)|local": Self.embyEpisodes(Self.embyEpisode("x-local", season: 2, episode: 3, tmdb: 555)),
      ]
      $0.items = [
        "\(Self.lan)|x-strm": Self.embyEpisode("x-strm", season: 2, episode: 3, tmdb: 555),
        "\(Self.lan)|x-local": Self.embyEpisode("x-local", season: 2, episode: 3, tmdb: 555),
      ]
      $0.playbackInfoByItem["\(Self.lan)|x-strm"] =
        #"{"MediaSources":[{"Id":"","Container":"mkv","Protocol":"Http","MediaStreams":[]}]}"#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(coordinator.session?.item.id, "x-local", "第一份不能直连时换同一台服务器上的另一份")
    coordinator.endCurrentSession()
  }

  func testJustArrivedEpisodeIsFoundWhenPlayedFromDetail() async throws {
    configureDefaultOrderLibrary()
    let coordinator = makeCoordinator(makeService())
    let availability = await coordinator.episodeAvailability(for: [try groupEpisode(1)], context: context())
    XCTAssertEqual(availability, [.notOnServer])
    PlaybackURLProtocol.stub.configure {
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(Self.embyEpisode("e-new", season: 2, episode: 4, tmdb: 556))
      $0.items["\(Self.lan)|e-new"] = Self.embyEpisode("e-new", season: 2, episode: 4, tmdb: 556)
    }
    await run(coordinator, .episode(try queued(1), accepting: .numberMatches))
    XCTAssertEqual(coordinator.session?.item.id, "e-new", "缓存里没有时重新读一次服务器")
    coordinator.endCurrentSession()
  }

  func testServerWithoutTheSeriesIsNotReadAgainWhenStarting() async throws {
    // 两台服务器，这部剧只在第二台上：第一台确认没有这部剧，起播时不再强制重读它。
    configureDefaultOrderLibrary()
    let second = "lan2.playback-tests.local"
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        "[\(Self.embyServer(name: "emby", host: Self.lan)),\(Self.embyServer(name: "emby2", host: second))]"
      $0.providerSearch = ["\(second)|tmdb.100": Self.series(id: "t1")]
      $0.episodes = ["\(second)|t1": Self.embyEpisodes(Self.embyEpisode("f1", season: 2, episode: 3, tmdb: 555))]
      $0.items = ["\(second)|f1": Self.embyEpisode("f1", season: 2, episode: 3, tmdb: 555)]
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertEqual(coordinator.session?.item.id, "f1")
    let searchesOnFirst = PlaybackURLProtocol.stub.requests().filter {
      $0.url.host == Self.lan && ($0.url.query ?? "").contains("AnyProviderIdEquals")
    }
    XCTAssertEqual(searchesOnFirst.count, 1, "第一台只搜一次")
    coordinator.endCurrentSession()
  }

  func testQueuePanelOnlyReadsTheCurrentServer() async throws {
    // 另一台服务器关机：面板只列当前服务器上的集，不为每个没入库的集去连它。
    configureDefaultOrderLibrary()
    let second = "lan2.playback-tests.local"
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        "[\(Self.embyServer(name: "emby", host: Self.lan)),\(Self.embyServer(name: "emby2", host: second))]"
      $0.unreachableHosts = [second]
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(Self.embyEpisode("e-s2e3", season: 2, episode: 3, tmdb: 555))
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    let session = try XCTUnwrap(coordinator.session)
    let requestsToSecond = { PlaybackURLProtocol.stub.requests().filter { $0.url.host == second }.count }
    let before = requestsToSecond()

    let entries = try await coordinator.playableEpisodes(inSeason: 1, from: session.playback)
    XCTAssertEqual(entries.map(\.item.id), ["e-s2e3"])
    XCTAssertEqual(requestsToSecond(), before, "第 11、12 集不在当前服务器上，也不去连另一台")
    coordinator.endCurrentSession()
  }

  func testQueueUsesSeriesLabelsUntilManualOrEpisodeChoiceOverridesThem() async throws {
    configureDefaultOrderLibrary()
    PlaybackURLProtocol.stub.configure {
      $0.playbackInfo = #"""
        {"MediaSources":[{"Id":"disc","Container":"iso","Name":"第 10 集 - 1080p/ISO"},
                         {"Id":"copy","Container":"mkv","Name":"第 10 集 - 4K"}]}
        """#
      $0.playbackInfoByItem["\(Self.lan)|e-s2e5"] = #"""
        {"MediaSources":[{"Id":"standard","Container":"iso","Name":"第 12 集 - 1080p/ISO"},
                         {"Id":"uhd","Container":"mkv","Name":"第 12 集 - 4K"}]}
        """#
    }
    let service = makeService()
    let versions = PlaybackVersionStore(profile: service.profileKey)
    versions.clear()
    defer { versions.clear() }
    let coordinator = makeCoordinator(service)
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    let session = try XCTUnwrap(coordinator.session)
    let firstID = session.item.id
    XCTAssertEqual(session.mediaSource.id, "disc")
    coordinator.switchItem(to: firstID, mediaSourceID: "copy", episode: try queued(0), in: session)
    await coordinator.switchTaskForTesting?.value
    session.itemDidLoadForTesting()
    session.handleCurrent(.positionConfirmed(3, isPlaying: true))
    XCTAssertEqual(versions.preference(for: .init(server: "emby", itemID: firstID)), .remembered("copy"))
    XCTAssertEqual(versions.preference(for: .init(server: "other", itemID: firstID)), .automatic)

    coordinator.switchItem(to: "e-s2e5", episode: try queued(2), in: session)
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.item.id, "e-s2e5")
    XCTAssertEqual(session.mediaSource.id, "uhd", "版本编号变了，整剧标签仍优先于自动选原盘")
    session.itemDidLoadForTesting()
    session.handleCurrent(.positionConfirmed(4, isPlaying: true))
    XCTAssertEqual(versions.preference(for: .init(server: "emby", itemID: "e-s2e5")), .automatic)

    coordinator.switchItem(to: "e-s2e5", mediaSourceID: "standard", episode: try queued(2), in: session)
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.mediaSource.id, "standard")
    session.itemDidLoadForTesting()
    session.handleCurrent(.positionConfirmed(5, isPlaying: true))
    let series = try XCTUnwrap(TrackMemoryStore.Identity(item: session.item, server: "emby", workTMDBID: 100))
    let next = ServerFileRef(server: "emby", itemID: "next")
    XCTAssertEqual(versions.preference(for: next, series: series, in: session.mediaSources), .remembered("standard"))

    coordinator.switchItem(to: firstID, episode: try queued(0), in: session)
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.item.id, firstID)
    XCTAssertEqual(session.mediaSource.id, "copy", "本集手选的 4K 优先于后来更新的整剧 1080p 偏好")
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()

    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertEqual(coordinator.session?.mediaSource.id, "copy")
    coordinator.endCurrentSession()
  }

  func testSwitchingEpisodePlaysTheRequestedItemWithoutRereadingTheSeries() async throws {
    // 看完一集（早过了集索引的 60 秒缓存）换下一集：要求的条目能直接播，就不先重读整部剧的集。
    configureDefaultOrderLibrary()
    var clock = Date()
    let coordinator = makeCoordinator(makeService(), now: { clock })
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    let session = try XCTUnwrap(coordinator.session)
    clock += 45 * 60
    let seriesReads = {
      PlaybackURLProtocol.stub.requests().filter {
        $0.url.path.hasSuffix("/Episodes") || ($0.url.query ?? "").contains("AnyProviderIdEquals")
      }.count
    }
    let before = seriesReads()

    var result: PlaybackCoordinator.SwitchResult?
    coordinator.switchItem(to: "e-s2e5", episode: try queued(2), in: session) { result = $0 }
    await coordinator.switchTaskForTesting?.value
    guard case .switched = result else { return XCTFail("应换到第 12 集，实际 \(String(describing: result))") }
    XCTAssertEqual(session.item.id, "e-s2e5")
    XCTAssertEqual(seriesReads(), before)
    coordinator.endCurrentSession()
  }

  func testSwitchingToAnUnplayableCopyFallsBackToAnotherCopy() async throws {
    // 第 12 集在两个媒体库各有一份，队列给的那份缺少片源编号：换同一台服务器上的另一份。
    configureDefaultOrderLibrary()
    PlaybackURLProtocol.stub.configure {
      $0.providerSearch["\(Self.lan)|tmdb.100"] = [Self.series(), Self.series(id: "strm")].joined(separator: ",")
      $0.episodes["\(Self.lan)|strm"] = Self.embyEpisodes(Self.embyEpisode("x-strm", season: 2, episode: 5, tmdb: 557))
      $0.items["\(Self.lan)|x-strm"] = Self.embyEpisode("x-strm", season: 2, episode: 5, tmdb: 557)
      $0.playbackInfoByItem["\(Self.lan)|x-strm"] =
        #"{"MediaSources":[{"Id":"","Container":"mkv","Protocol":"Http","MediaStreams":[]}]}"#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    let session = try XCTUnwrap(coordinator.session)

    var result: PlaybackCoordinator.SwitchResult?
    coordinator.switchItem(to: "x-strm", episode: try queued(2), in: session) { result = $0 }
    await coordinator.switchTaskForTesting?.value
    guard case .switched = result else { return XCTFail("应换到另一份，实际 \(String(describing: result))") }
    XCTAssertEqual(session.item.id, "e-s2e5")
    coordinator.endCurrentSession()
  }

  func testOwnerServerIsStillPreferredWhenTheDetailPageCouldNotConfirm() async throws {
    // 两台 Emby，入库查询说 7 属于 a，a 上的电影没刮到外部编号。进详情页时 a 连不上，只能判为不确定。
    let a = Self.embyServer(name: "a", host: "lan.playback-tests.local")
    let b = Self.embyServer(name: "b", host: "wan.playback-tests.local")
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(a),\(b)]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|7": Self.movie(id: "7", tmdb: nil)]
      $0.playbackInfo = Self.playbackInfo()
      $0.unreachableHosts = ["lan.playback-tests.local"]
    }
    let coordinator = makeCoordinator(makeService())
    let target = await coordinator.locateLibraryItem(
      "7", expected: expectation(tmdb: "222"), preferredServer: "a")
    XCTAssertEqual(target, try located(coordinator, itemID: "7", expected: expectation(tmdb: "222"), owner: "a"))

    // 点播放时 a 已经能连上：它自己的条目不要求外部编号对上。
    PlaybackURLProtocol.stub.configure { $0.unreachableHosts = [] }
    await run(coordinator, try XCTUnwrap(target))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(coordinator.session?.item.id, "7")
    XCTAssertEqual(coordinator.session?.connection.serverName, "a")
    coordinator.endCurrentSession()
  }

  func testNextEpisodeThatArrivesDuringPlaybackIsFoundWhenRefreshed() async throws {
    // 订阅还在下载：开播时第 11、12 集都不在，播放期间第 11 集下载入库。
    configureDefaultOrderLibrary()
    PlaybackURLProtocol.stub.configure {
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(Self.embyEpisode("e-s2e3", season: 2, episode: 3, tmdb: 555))
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    let session = try XCTUnwrap(coordinator.session)
    let before = try await coordinator.adjacentEpisode(.next, from: session.playback)
    XCTAssertEqual(before, .missing, "后面还有集，只是还没入库")

    PlaybackURLProtocol.stub.configure {
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(
        Self.embyEpisode("e-s2e3", season: 2, episode: 3, tmdb: 555),
        Self.embyEpisode("e-s2e4", season: 2, episode: 4, tmdb: 556))
    }
    let cached = try await coordinator.adjacentEpisode(.next, from: session.playback)
    XCTAssertEqual(cached, .missing, "不刷新时沿用缓存")
    let refreshed = try await coordinator.adjacentEpisode(.next, from: session.playback, refresh: true)
    XCTAssertEqual(
      refreshed,
      .play(
        try queueEntry(1, item: try Self.serverEpisode("e-s2e4", season: 2, episode: 4, tmdb: 556)),
        skippedMissing: false),
      "播完时重新读服务器，刚入库的下一集能接着播")
    coordinator.endCurrentSession()
  }

  func testNextIsFoundFromTheKnownSeasonWhenTheRefreshedListComesBackEmpty() async throws {
    // 播完时重新读集列表，MoviePilot 读 TMDB 失败、返回了空列表：下一集是组内第 12 集开播时就知道，服务器上有就接着播。
    configureDefaultOrderLibrary()
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    let session = try XCTUnwrap(coordinator.session)
    PlaybackURLProtocol.stub.configure { $0.tmdbEpisodes["/api/v1/tmdb/100/1"] = "[]" }

    let next = try await coordinator.adjacentEpisode(.next, from: session.playback, refresh: true)
    XCTAssertEqual(
      next, .play(try queueEntry(2, item: try Self.serverEpisode("e-s2e5", season: 2, episode: 5, tmdb: 557)), skippedMissing: true))
    let panel = try await coordinator.playableEpisodes(inSeason: 1, from: session.playback)
    XCTAssertEqual(panel.map(\.item.id), ["e-s2e3", "e-s2e5"], "队列面板同样按开播时的那份列")
    coordinator.endCurrentSession()
  }

  func testEpisodeStartReprobesACachedAddressThatStoppedResponding() async throws {
    // 详情页刚用内网地址读过集索引，点播放时已经离开内网：起播也要换外网地址重试，不能报“无法连接”。
    configureDefaultOrderLibrary()
    let wan = "wan.playback-tests.local"
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.lan, playHost: "https://\(wan)"))]"
      $0.providerSearch["\(wan)|tmdb.100"] = Self.series()
      $0.episodes["\(wan)|s1"] = $0.episodes["\(Self.lan)|s1"]
      for (key, value) in $0.items where key.hasPrefix(Self.lan) {
        $0.items[key.replacingOccurrences(of: Self.lan, with: wan)] = value
      }
    }
    let coordinator = makeCoordinator(makeService())
    let availability = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    XCTAssertEqual(availability, [.playable(server: "emby")])

    PlaybackURLProtocol.stub.configure { $0.unreachableHosts = [Self.lan] }
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(streamURL(coordinator)?.host, wan)
    coordinator.endCurrentSession()
  }

  /// 刚入库、Emby 还没刮削的文件：没有编号也没有季号集号。
  private static func unscannedEpisode(_ id: String) -> String {
    #"{"Id":"\#(id)","Type":"Episode","Name":"新入库","SeriesName":"长风渡"}"#
  }

  func testEpisodeFileWithoutTMDBIDIsSkippedAndExplainedWhenNothingFollows() async throws {
    // 组内第 11 集的文件刚入库，Emby 还没刮削（没有编号、季号集号，也没有整理记录）：照常往后找，接着播第 12 集；
    // 第 12 集之后再也接不上时，提示有认不出是哪一集的文件，可以刷新元数据。
    configureDefaultOrderLibrary()
    PlaybackURLProtocol.stub.configure {
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(
        Self.embyEpisode("e-s2e3", season: 2, episode: 3, tmdb: 555),
        Self.unscannedEpisode("e-new"),
        Self.embyEpisode("e-s2e5", season: 2, episode: 5, tmdb: 557))
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    let session = try XCTUnwrap(coordinator.session)
    let next = try await coordinator.adjacentEpisode(.next, from: session.playback)
    XCTAssertEqual(
      next, .play(try queueEntry(2, item: try Self.serverEpisode("e-s2e5", season: 2, episode: 5, tmdb: 557)), skippedMissing: true))
    coordinator.endCurrentSession()

    await run(coordinator, .episode(try queued(2), accepting: .numberMatches))
    let last = try XCTUnwrap(coordinator.session)
    let afterLast = try await coordinator.adjacentEpisode(.next, from: last.playback)
    XCTAssertEqual(afterLast, .stop(EpisodeAvailability.unmatchedMessage(server: "emby", noun: "下一集")))
    XCTAssertEqual(
      EpisodeAvailability.unmatchedMessage(server: "emby", noun: "下一集"),
      "下一集可能已经入库。有文件认不出是哪一集，刷新元数据后再检查")
    coordinator.endCurrentSession()

    await run(coordinator, .episode(try queued(1), accepting: .numberMatches))
    XCTAssertEqual(coordinator.failure?.message, EpisodeAvailability.unmatchedMessage(server: "emby"))
  }

  func testNextKeepsTheOtherServerNameWhenSomeFilesLackEpisodeIDs() async throws {
    configureDefaultOrderLibrary()
    let second = "lan2.playback-tests.local"
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        "[\(Self.embyServer(name: "emby", host: Self.lan)),\(Self.embyServer(name: "emby2", host: second))]"
      $0.providerSearch["\(second)|tmdb.100"] = Self.series(id: "t1")
      $0.episodes["\(second)|t1"] = Self.embyEpisodes(
        Self.embyEpisode("f1", season: 1, episode: 10, tmdb: 555),
        Self.unscannedEpisode("f2"))
    }
    let coordinator = makeCoordinator(makeService())
    let owned = context(libraryServer: "emby")
    await run(coordinator, .episode(try queued(0, owned), accepting: .numberMatches))
    let first = try XCTUnwrap(coordinator.session)
    let next = try await coordinator.adjacentEpisode(.next, from: first.playback)
    XCTAssertEqual(
      next, .play(try queueEntry(2, item: try Self.serverEpisode("e-s2e5", season: 2, episode: 5, tmdb: 557)), skippedMissing: true))
    coordinator.endCurrentSession()

    await run(coordinator, .episode(try queued(2, owned), accepting: .numberMatches))
    let last = try XCTUnwrap(coordinator.session)
    let afterLast = try await coordinator.adjacentEpisode(.next, from: last.playback)
    XCTAssertEqual(afterLast, .stop(EpisodeAvailability.unmatchedMessage(server: "emby2", noun: "下一集")))
    coordinator.endCurrentSession()
  }

  func testServerErrorWhileSearchingAnotherServerIsNotTreatedAsMissing() async throws {
    // 另一台服务器按外部编号搜索时报 500：不能当作它没有这部剧，把下一集当作哪里都没有而跳过。
    configureDefaultOrderLibrary()
    let second = "lan2.playback-tests.local"
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        "[\(Self.embyServer(name: "emby", host: Self.lan)),\(Self.embyServer(name: "emby2", host: second))]"
      $0.searchStatus[second] = 500
    }
    let coordinator = makeCoordinator(makeService())
    let owned = context(libraryServer: "emby")
    await run(coordinator, .episode(try queued(0, owned), accepting: .numberMatches))
    let session = try XCTUnwrap(coordinator.session)

    let failure = "媒体服务器“emby2”按外部编号查找失败：服务器出错（HTTP 500），请稍后重试"
    let next = try await coordinator.adjacentEpisode(.next, from: session.playback)
    XCTAssertEqual(next, .stop("无法确认下一集：\(failure)"))
    let availability = await coordinator.episodeAvailability(for: [try groupEpisode(1)], context: owned)
    XCTAssertEqual(availability, [.failed(failure)])
    coordinator.endCurrentSession()
  }

  func testOneLibraryCopyFailingToLoadDoesNotHideTheOtherCopy() async throws {
    // 同一部剧在两个媒体库各有一份，第一份的集读取失败：照样用第二份播；第二份里没有的集不能说服务器上没有。
    configureDefaultOrderLibrary()
    PlaybackURLProtocol.stub.configure {
      $0.providerSearch["\(Self.lan)|tmdb.100"] = [Self.series(id: "broken"), Self.series()].joined(separator: ",")
      $0.episodesStatus["\(Self.lan)|broken"] = 500
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(coordinator.session?.item.id, "e-s2e3")
    coordinator.endCurrentSession()

    let availability = await coordinator.episodeAvailability(for: [try groupEpisode(1)], context: context())
    XCTAssertEqual(availability, [.failed("媒体服务器“emby”读取剧集列表失败：服务器出错（HTTP 500），请稍后重试")])
  }

  func testRescrapedItemThatIsNowAnotherEpisodeIsNotPlayed() async throws {
    // 集索引是刚才读的：e-s2e3 是 TMDB 555。之后 Emby 重新刮削，e-s2e3 成了 999，555 是新条目 e-new。
    configureDefaultOrderLibrary()
    let coordinator = makeCoordinator(makeService())
    _ = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e-s2e3"] = Self.embyEpisode("e-s2e3", season: 2, episode: 3, tmdb: 999)
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(
        Self.embyEpisode("e-s2e3", season: 2, episode: 3, tmdb: 999),
        Self.embyEpisode("e-new", season: 2, episode: 3, tmdb: 555))
      $0.items["\(Self.lan)|e-new"] = Self.embyEpisode("e-new", season: 2, episode: 3, tmdb: 555)
    }
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(coordinator.session?.item.id, "e-new", "重新读到的已经是另一集：重读集索引，播现在的那一条")
    coordinator.endCurrentSession()
  }

  func testSwitchingToARescrapedItemPlaysTheCurrentCopy() async throws {
    // 队列给的第 12 集是 e-s2e5，换集前 Emby 重新刮削，它成了 999，557 换成了 e-557。
    configureDefaultOrderLibrary()
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    let session = try XCTUnwrap(coordinator.session)
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e-s2e5"] = Self.embyEpisode("e-s2e5", season: 2, episode: 5, tmdb: 999)
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(
        Self.embyEpisode("e-s2e3", season: 2, episode: 3, tmdb: 555),
        Self.embyEpisode("e-s2e5", season: 2, episode: 5, tmdb: 999),
        Self.embyEpisode("e-557", season: 2, episode: 6, tmdb: 557))
      $0.items["\(Self.lan)|e-557"] = Self.embyEpisode("e-557", season: 2, episode: 6, tmdb: 557)
    }
    var result: PlaybackCoordinator.SwitchResult?
    coordinator.switchItem(to: "e-s2e5", episode: try queued(2), in: session) { result = $0 }
    await coordinator.switchTaskForTesting?.value
    guard case .switched = result else { return XCTFail("应换到第 12 集现在的条目，实际 \(String(describing: result))") }
    XCTAssertEqual(session.item.id, "e-557")
    coordinator.endCurrentSession()
  }

  func testEpisodeWithoutAnIDOnTheFreshItemUsesTheConfirmedCopy() async throws {
    configureDefaultOrderLibrary()
    let coordinator = makeCoordinator(makeService())
    _ = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    PlaybackURLProtocol.stub.configure {
      let unidentified = Self.embyEpisode("e-s2e3", season: 2, episode: 3, tmdb: nil)
      let confirmed = Self.embyEpisode("e-new", season: 2, episode: 3, tmdb: 555)
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(unidentified, confirmed)
      $0.items["\(Self.lan)|e-s2e3"] = unidentified
      $0.items["\(Self.lan)|e-new"] = confirmed
    }

    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(coordinator.session?.item.id, "e-new")
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path == "/Items/e-s2e3/PlaybackInfo" })
    coordinator.endCurrentSession()
  }

  func testSwitchingEpisodeExplainsWhenTheFreshItemLacksAnIDAndHasNoConfirmedCopy() async throws {
    configureDefaultOrderLibrary()
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    let session = try XCTUnwrap(coordinator.session)
    // 集列表仍把条目列为 TMDB 557，单条详情已读不到这个编号。
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e-s2e5"] = Self.embyEpisode("e-s2e5", season: 2, episode: 5, tmdb: nil)
    }

    var result: PlaybackCoordinator.SwitchResult?
    coordinator.switchItem(to: "e-s2e5", episode: try queued(2), in: session) { result = $0 }
    await coordinator.switchTaskForTesting?.value
    guard case .failed(let reason) = result else { return XCTFail("无法确认时应报告切集失败") }
    let message = "无法确认这一集：媒体服务器“emby”重新读取的剧集条目缺少 TMDB 编号，可刷新元数据后重试"
    XCTAssertEqual(reason, message)
    XCTAssertEqual(session.item.id, "e-s2e3")
    XCTAssertEqual(PlaybackURLProtocol.stub.requests().filter { $0.url.path == "/Shows/s1/Episodes" }.count, 2)
    coordinator.endCurrentSession()

    await run(coordinator, .episode(try queued(2), accepting: .numberMatches))
    XCTAssertNil(coordinator.session)
    XCTAssertEqual(coordinator.failure?.message, message)
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path == "/Items/e-s2e5/PlaybackInfo" })
  }

  func testEpisodeCachedOnAnotherServerStartsWithoutRereadingTheOwner() async throws {
    // 所属服务器 emby 上有这部剧、没有组内第 11 集，emby2 上有。详情页刚读过两台：起播直接用 emby2，不先把 emby 上的整部剧重读一遍。
    configureDefaultOrderLibrary()
    let second = "lan2.playback-tests.local"
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        "[\(Self.embyServer(name: "emby", host: Self.lan)),\(Self.embyServer(name: "emby2", host: second))]"
      $0.providerSearch["\(second)|tmdb.100"] = Self.series(id: "t1")
      $0.episodes["\(second)|t1"] = Self.embyEpisodes(Self.embyEpisode("f2", season: 1, episode: 11, tmdb: 556))
      $0.items["\(second)|f2"] = Self.embyEpisode("f2", season: 1, episode: 11, tmdb: 556)
    }
    let coordinator = makeCoordinator(makeService())
    let owned = context(libraryServer: "emby")
    let availability = await coordinator.episodeAvailability(for: [try groupEpisode(1)], context: owned)
    XCTAssertEqual(availability, [.playable(server: "emby2")])
    let ownerReads = {
      PlaybackURLProtocol.stub.requests().filter { $0.url.host == Self.lan && $0.url.path.hasSuffix("/Episodes") }.count
    }
    let before = ownerReads()

    await run(coordinator, .episode(try queued(1, owned), accepting: .numberMatches))
    XCTAssertEqual(coordinator.session?.item.id, "f2")
    XCTAssertEqual(ownerReads(), before)
    coordinator.endCurrentSession()
  }

  func testLibraryItemIDOwnedByAnotherServerIsNotLookedUpByIDElsewhere() async throws {
    // 入库缓存说条目 7 属于已经停用的 a，只启用了 b。b 上的 7 是另一部没刮削编号的电影：不能按 ID 播它。
    let a = #"{"name":"a","type":"emby","enabled":false,"config":{"host":"lan.playback-tests.local","apikey":"k"}}"#
    let b = Self.embyServer(name: "b", host: "wan.playback-tests.local")
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(a),\(b)]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["wan.playback-tests.local|7": Self.movie(id: "7", tmdb: nil)]
      $0.playbackInfo = Self.playbackInfo()
    }
    let coordinator = makeCoordinator(makeService())
    let target = await coordinator.locateLibraryItem(
      "7", expected: expectation(tmdb: "222"), preferredServer: "a")
    XCTAssertNil(target, "b 上按外部编号找不到，就不显示播放")

    await run(coordinator, .libraryItem(itemID: "7", expected: expectation(tmdb: "222"), owner: "a"))
    XCTAssertNil(coordinator.session)
    XCTAssertEqual(coordinator.failure?.message, PlaybackError.notFound.errorDescription)
    XCTAssertFalse(
      PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/Items/7") }, "不在 b 上拿 a 的 ID 找")
  }

  // MARK: 错误分类

  func testSeasonListThatComesBackEmptyFallsBackToTheOneReadEarlier() async throws {
    configureDefaultOrderLibrary()
    let service = makeService()
    let coordinator = makeCoordinator(service)
    await run(coordinator, .episode(try queued(2), accepting: .numberMatches))
    let session = try XCTUnwrap(coordinator.session)
    let first = try await coordinator.adjacentEpisode(.next, from: session.playback)
    XCTAssertEqual(first, .missing, "第 2 季第 1 集还不在服务器上")

    // 之后 MoviePilot 读 TMDB 失败，第 2 季返回了空列表：用之前读到的那份，不停下。
    PlaybackURLProtocol.stub.configure { $0.tmdbEpisodes["/api/v1/tmdb/100/2"] = "[]" }
    _ = try await service.fetchTmdbEpisodes(tmdbID: 100, season: 2, episodeGroup: "g1", forceRefresh: true)
    let later = try await coordinator.adjacentEpisode(.next, from: session.playback)
    XCTAssertEqual(later, .missing)
    coordinator.endCurrentSession()

    // 从没读到过第 2 季：停下请用户重试，不说成“下一集还不在”。
    let fresh = makeCoordinator(makeService())
    await run(fresh, .episode(try queued(2), accepting: .numberMatches))
    let freshSession = try XCTUnwrap(fresh.session)
    let unavailable = try await fresh.adjacentEpisode(.next, from: freshSession.playback)
    XCTAssertEqual(unavailable, .stop("第 2 季集列表暂不可用，请重试"))
    fresh.endCurrentSession()
  }

  private func rotateCachedServerKey(_ service: APIService) async throws {
    _ = try await service.fetchCachedMediaServers()
    PlaybackURLProtocol.stub.configure {
      $0.rejectedKeys = ["emby-key"]
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.lan, key: "new-key"))]"
    }
  }

  private func rotatingSecondaryServer() async throws -> PlaybackCoordinator {
    configureTwoServersWithSeriesOnTheFirst()
    let service = makeService()
    let primary = Self.embyServer(name: "emby", host: Self.lan)
    let secondary = Self.embyServer(name: "nas2", host: Self.nas2, key: "old-b")
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(primary),\(secondary)]"
      $0.providerSearch["\(Self.nas2)|tmdb.100"] = Self.series(id: "t1")
      $0.episodes["\(Self.nas2)|t1"] = Self.embyEpisodes(Self.embyEpisode("f2", season: 1, episode: 11, tmdb: 556))
    }
    _ = try await service.fetchCachedMediaServers()
    PlaybackURLProtocol.stub.configure {
      $0.rejectedKeys = ["old-b"]
      $0.mediaServers = "[\(primary),\(Self.embyServer(name: "nas2", host: Self.nas2, key: "new-b"))]"
    }
    return makeCoordinator(service)
  }

  func testContinuationRecoversWhenOnlySecondaryServerRotatesItsKey() async throws {
    let coordinator = try await rotatingSecondaryServer()
    let continuation = await coordinator.seriesContinuation(context())
    let lookups = continuation?.lookups
    XCTAssertEqual(lookups?.map(\.serverName), ["emby", "nas2"])
    XCTAssertTrue(PlaybackURLProtocol.stub.requests().contains {
      $0.url.path.hasSuffix("/Episodes") && $0.headers["X-Emby-Token"] == "new-b"
    })
  }

  func testContinuationRecomputesProgressAndIndexesTogetherWhenPrimaryIsRemoved() async throws {
    configureTwoServersWithSeriesOnTheFirst()
    PlaybackURLProtocol.stub.configure {
      $0.providerSearch["\(Self.nas2)|tmdb.100"] = Self.series(id: "t1")
      $0.episodes["\(Self.nas2)|t1"] = Self.embyEpisodes(Self.embyEpisode("f2", season: 1, episode: 11, tmdb: 556))
    }
    let coordinator = makeCoordinator(makeService())
    var sources: [String] = []
    let continuation = await coordinator.seriesContinuation(context()) { progress, _ in
      sources.append(progress.serverName)
      guard progress.serverName == "emby" else { return }
      PlaybackURLProtocol.stub.configure {
        $0.mediaServers = "[\(Self.embyServer(name: "nas2", host: Self.nas2))]"
      }
      _ = try? await coordinator.playbackServerCatalog(forceRefresh: true)
    }
    XCTAssertEqual(sources, ["emby", "nas2"])
    XCTAssertEqual(continuation?.progress.serverName, "nas2")
    XCTAssertEqual(continuation?.progress.latestSeason, 1)
    XCTAssertEqual(continuation?.lookups.map(\.serverName), ["nas2"])
  }

  func testQueueFindsNextEpisodeAfterSecondaryServerRotatesItsKey() async throws {
    let coordinator = try await rotatingSecondaryServer()
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    let session = try XCTUnwrap(coordinator.session)
    defer { coordinator.endCurrentSession() }
    let next = try await coordinator.adjacentEpisode(.next, from: session.playback)
    guard case .stop(let reason) = next else { return XCTFail("下一集只在另一台服务器上，实际 \(next)") }
    XCTAssertTrue(reason.contains("另一台媒体服务器"), reason)
  }

  func testLocatedScanKeepsUnchangedTargetWhenAnotherServerIsReplaced() async throws {
    let coordinator = try await rotatingSecondaryServer()
    let replacement = "new.playback-tests.local"
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.lan)),\(Self.embyServer(name: "nas2", host: replacement))]"
    }
    await coordinator.requestLibraryScan(context: context(), scope: .located(Self.organizedFile))
    XCTAssertEqual(refreshRequests(), ["\(Self.lan)/Items/s1/Refresh?Recursive=true"])
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.host == replacement })
  }

  func testIncompleteLocatedScanDoesNotExpandToFullLibraries() async throws {
    let coordinator = try await rotatingSecondaryServer()
    let added = "added.playback-tests.local"
    PlaybackURLProtocol.stub.configure {
      $0.providerSearch = [:]
      let primary = Self.embyServer(name: "emby", host: Self.lan)
      let secondary = Self.embyServer(name: "nas2", host: Self.nas2, key: "new-b")
      $0.mediaServers = "[\(primary),\(secondary),\(Self.embyServer(name: "added", host: added))]"
    }
    await coordinator.requestLibraryScan(context: context(), scope: .located(Self.organizedFile))
    XCTAssertTrue(PlaybackURLProtocol.stub.requests().contains {
      $0.url.path.hasSuffix("/Library/SelectableMediaFolders") && $0.headers["X-Emby-Token"] == "new-b"
    })
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.host == added })
    XCTAssertTrue(refreshRequests().isEmpty)
  }

  func testDelayedRefreshUnauthorizedUsesAlreadyRotatedKey() async throws {
    configureDefaultOrderLibrary()
    let service = makeService()
    let coordinator = makeCoordinator(service)
    try await rotateCachedServerKey(service)
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure {
      $0.rejectKeyOnlyOnPathSuffix = "/Refresh"
      $0.rejectedKeyGate = gate
    }
    let task = Task { await coordinator.requestLibraryScan(context: context(), scope: .located(Self.organizedFile)) }
    try await waitUntil { !self.refreshRequests().isEmpty }
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true)
    gate.signal()
    await task.value
    let posts = PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/Refresh") }
    XCTAssertEqual(posts.compactMap { $0.headers["X-Emby-Token"] }, ["emby-key", "new-key"])
    XCTAssertEqual(mediaServerFetchCount(), 2)
  }

  func testDelayedCertificateErrorStillExcludesTheOriginAfterKeyRotation() async throws {
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    let host = "https://\(Self.lan)"
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: host))]"
      $0.certificateErrorHosts = [Self.lan]
      $0.certificateGate = gate
    }
    let coordinator = makeCoordinator(makeService())
    coordinator.play(.serverItem(serverName: "emby", itemID: "m1"))
    try await waitUntil { PlaybackURLProtocol.stub.requests().contains { $0.url.host == Self.lan } }
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: host, key: "new-key"))]"
      $0.certificateGate = nil
    }
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true)
    gate.signal()
    await coordinator.resolveTaskForTesting?.value
    XCTAssertTrue(coordinator.failure?.message.contains("证书") == true)
    XCTAssertEqual(PlaybackURLProtocol.stub.requests().filter { $0.url.host == Self.lan }.count, 1)
  }

  func testConcurrentReplacementCannotTakeOverDirectPlaybackByItemID() async throws {
    configureResumableEpisode()
    let coordinator = makeCoordinator(makeService())
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.itemGate = gate }
    coordinator.play(.serverItem(serverName: "emby", itemID: "e1"))
    try await waitUntil { PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/Items/e1") } }
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.nas2))]"
      $0.items["\(Self.nas2)|e1"] = Self.movie(id: "e1", tmdb: "222")
      $0.itemGate = nil
    }
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true)
    gate.signal()
    await coordinator.resolveTaskForTesting?.value
    XCTAssertNil(coordinator.session)
    XCTAssertNotNil(coordinator.failure)
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.host == Self.nas2 })
    coordinator.endCurrentSession()
  }

  private func playAcrossReplacement(owner: String?, replacementTMDB: String?) async throws -> PlaybackCoordinator {
    configureDefaultOrderLibrary()
    let coordinator = makeCoordinator(makeService())
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|7"] = Self.movie(id: "7", tmdb: "222")
      $0.itemGate = gate
    }
    coordinator.play(.libraryItem(itemID: "7", expected: expectation(tmdb: "222"), owner: owner))
    try await waitUntil { PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/Items/7") } }
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.nas2))]"
      $0.items["\(Self.nas2)|7"] = Self.movie(id: "7", tmdb: replacementTMDB)
      $0.itemGate = nil
    }
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true)
    gate.signal()
    await coordinator.resolveTaskForTesting?.value
    return coordinator
  }

  func testReplacementRequiresExternalIDDespiteKnownOwner() async throws {
    let coordinator = try await playAcrossReplacement(owner: "emby", replacementTMDB: nil)
    defer { coordinator.endCurrentSession() }
    XCTAssertNil(coordinator.session)
    XCTAssertNotNil(coordinator.failure)
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains {
      $0.url.host == Self.nas2 && $0.url.path.hasSuffix("/PlaybackInfo")
    })
  }

  func testReplacementRequiresExternalIDOnSingleServerWithoutOwner() async throws {
    let coordinator = try await playAcrossReplacement(owner: nil, replacementTMDB: nil)
    defer { coordinator.endCurrentSession() }
    XCTAssertNil(coordinator.session)
    XCTAssertNotNil(coordinator.failure)
  }

  func testReplacementCanStillProveMovieByExternalID() async throws {
    let coordinator = try await playAcrossReplacement(owner: "emby", replacementTMDB: "222")
    defer { coordinator.endCurrentSession() }
    XCTAssertEqual(streamURL(coordinator)?.host, Self.nas2)
  }

  func testReplacementCannotReuseAnUnverifiedSeriesID() async throws {
    configureDefaultOrderLibrary()
    let coordinator = makeCoordinator(makeService())
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.episodesGates[Self.lan] = gate }
    let episode = try groupEpisode(0)
    let read = Task { await coordinator.episodeAvailability(for: [episode], context: context(libraryServer: "emby")) }
    try await waitUntil { PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/Episodes") } }
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.nas2))]"
      $0.items["\(Self.nas2)|s1"] = #"{"Id":"s1","Type":"Series","Name":"其他剧"}"#
      $0.episodes["\(Self.nas2)|s1"] = Self.embyEpisodes(Self.embyEpisode("wrong", season: 2, episode: 3, tmdb: 555))
    }
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true)
    gate.signal()
    let availability = await read.value
    XCTAssertEqual(availability, [.notOnServer])
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.host == Self.nas2 && $0.url.path.hasSuffix("/Episodes") })
  }

  private func rotateKeyDuringWholeLibraryRefresh(beforePost: Bool) async throws -> [String] {
    configureDefaultOrderLibrary()
    let coordinator = makeCoordinator(makeService())
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure {
      if beforePost { $0.usersGate = gate } else { $0.refreshGate = gate }
    }
    let scan = Task { await coordinator.requestLibraryScan(context: context(), scope: .everything) }
    try await waitUntil {
      PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix(beforePost ? "/Users" : "/Library/Refresh") }
    }
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.lan, key: "new-key"))]"
      $0.usersGate = nil
      $0.refreshGate = nil
    }
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true)
    gate.signal()
    await scan.value
    return PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/Library/Refresh") }
      .compactMap { $0.headers["X-Emby-Token"] }
  }

  func testWholeLibraryRefreshFollowsRotationBeforePost() async throws {
    let tokens = try await rotateKeyDuringWholeLibraryRefresh(beforePost: true)
    XCTAssertEqual(tokens, ["new-key"])
  }

  func testWholeLibraryRefreshDoesNotReplayAfterPost() async throws {
    let tokens = try await rotateKeyDuringWholeLibraryRefresh(beforePost: false)
    XCTAssertEqual(tokens, ["emby-key"])
  }

  private func delayedLibraryRefresh(
    status: Int, whilePending change: (PlaybackServerPool, APIService) -> Void
  ) async throws -> Bool {
    configureDefaultOrderLibrary()
    let service = makeService()
    let coordinator = makeCoordinator(service)
    let pool = coordinator.serverPoolForTesting
    let scan = try pool.libraryRefresh(.all, on: entry(in: pool, key: "old"))
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure {
      $0.refreshStatus = status
      $0.refreshGate = gate
    }
    let pending = Task { try await scan.perform() }
    try await waitUntil { !self.refreshRequests().isEmpty }
    change(pool, service)
    gate.signal()
    defer { XCTAssertEqual(refreshRequests(), ["\(Self.lan)/Library/Refresh"]) }
    return try await pending.value
  }

  func testLibraryRefreshKeepsRedirectAfterKeyRotation() async throws {
    do {
      _ = try await delayedLibraryRefresh(status: 303) { pool, _ in _ = entry(in: pool, key: "new") }
      XCTFail("跳转不能当作扫描已受理")
    } catch let error as MediaServerError {
      XCTAssertEqual(error.operation, .refreshLibrary)
      XCTAssertEqual(error.reason, .untrustedRedirect(.init(reason: .unknown, writeUnconfirmed: true)))
      XCTAssertTrue(PlaybackError.message(for: error).contains("操作可能已经生效"))
    }
  }

  func testLibraryRefreshKeepsAcceptanceAfterKeyRotation() async throws {
    let accepted = try await delayedLibraryRefresh(status: 204) { pool, _ in _ = entry(in: pool, key: "new") }
    XCTAssertTrue(accepted)
  }

  func testLibraryRefreshDiscardsResponseAfterSessionTeardown() async throws {
    do {
      _ = try await delayedLibraryRefresh(status: 204) { pool, service in
        service.invalidate()
        pool.tearDown()
      }
      XCTFail("旧会话不能发布扫描结果")
    } catch is CancellationError {}
  }

  func testAuditTargetedRefreshGets401OnlyOnPost() async throws {
    configureDefaultOrderLibrary()
    let service = makeService()
    let coordinator = makeCoordinator(service)
    try await rotateCachedServerKey(service)
    PlaybackURLProtocol.stub.configure { $0.rejectKeyOnlyOnPathSuffix = "/Refresh" }
    await coordinator.requestLibraryScan(context: context(), scope: .located(Self.organizedFile))
    let refresh = PlaybackURLProtocol.stub.requests().filter { $0.method == "POST" && $0.url.path.hasSuffix("/Refresh") }
    XCTAssertEqual(refresh.map { $0.headers["X-Emby-Token"] ?? "none" }, ["emby-key", "new-key"])
    XCTAssertTrue(PlaybackURLProtocol.stub.requests().contains {
      $0.url.path.hasSuffix("/Users") && $0.headers["X-Emby-Token"] == "new-key"
    })
  }

  func testLibraryScanKeepsPendingTargetsAfterAnotherServerRotatesItsKey() async throws {
    let service = makeService()
    let coordinator = makeCoordinator(service)
    let hosts = [Self.lan, Self.nas2, "nas3.playback-tests.local"]
    func servers(_ prefix: String) -> String {
      let entries = hosts.enumerated().map { index, host in
        Self.embyServer(name: "server-\(index)", host: host, key: "\(prefix)-\(index)")
      }
      return "[\(entries.joined(separator: ","))]"
    }
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = servers("old")
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
    }
    _ = try await service.fetchCachedMediaServers()
    PlaybackURLProtocol.stub.configure {
      $0.rejectedKeys = ["old-1"]
      $0.rejectKeyOnlyOnPathSuffix = "/Refresh"
      $0.mediaServers = servers("new")
    }
    await coordinator.requestLibraryScan(context: context(), scope: .everything)
    let posts = PlaybackURLProtocol.stub.requests().filter { $0.method == "POST" && $0.url.path == "/Library/Refresh" }
    XCTAssertEqual(posts.compactMap { $0.headers["X-Emby-Token"] }, ["old-0", "old-1", "new-1", "new-2"])
    XCTAssertEqual(posts.compactMap { $0.url.host }, [hosts[0], hosts[1], hosts[1], hosts[2]])
  }

  func testLibraryRefreshDoesNotSendAnOldSeriesIDToAReplacementServer() async throws {
    configureDefaultOrderLibrary()
    let service = makeService()
    let coordinator = makeCoordinator(service)
    try await rotateCachedServerKey(service)
    PlaybackURLProtocol.stub.configure {
      $0.rejectKeyOnlyOnPathSuffix = "/Refresh"
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.nas2, key: "new-key"))]"
    }
    await coordinator.requestLibraryScan(context: context(), scope: .located(Self.organizedFile))
    XCTAssertEqual(refreshRequests(), ["\(Self.lan)/Items/s1/Refresh?Recursive=true"])
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.host == Self.nas2 })
  }

  private func prepareServersWithRotatedKeys(addingSecond: Bool) async throws -> PlaybackCoordinator {
    let service = makeService()
    let coordinator = makeCoordinator(service)
    let a = Self.embyServer(name: "a", host: Self.lan)
    let b = Self.embyServer(name: "b", host: Self.nas2)
    PlaybackURLProtocol.stub.configure { $0.mediaServers = addingSecond ? "[\(a)]" : "[\(a),\(b)]" }
    _ = try await service.fetchCachedMediaServers()
    let nextA = Self.embyServer(name: "a", host: Self.lan, key: "next-a")
    let nextB = Self.embyServer(name: "b", host: Self.nas2, key: "next-b")
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(nextA),\(nextB)]"
      $0.rejectedKeys = ["emby-key"]
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = [
        "\(Self.lan)|7": Self.movie(id: "7", tmdb: nil),
        "\(Self.nas2)|7": Self.movie(id: "7", tmdb: "222")
      ]
      $0.playbackInfo = Self.playbackInfo()
    }
    return coordinator
  }

  func testAuditRotatedKeyAndNewSecondServerMustRecheckStrict() async throws {
    let coordinator = try await prepareServersWithRotatedKeys(addingSecond: true)
    let target = PlaybackTarget.libraryItem(itemID: "7", expected: expectation(tmdb: "222"))
    await run(coordinator, target)
    XCTAssertEqual(streamURL(coordinator)?.host, Self.nas2, "第一次必须核对外部 ID，不能在 A 播没刮削的同号文件")
    coordinator.endCurrentSession()
    await run(coordinator, target)
    XCTAssertEqual(streamURL(coordinator)?.host, Self.nas2, "第二次")
    coordinator.endCurrentSession()
  }

  func testRemovingAServerCannotMakeAnAmbiguousItemIDTrustworthyDuringRetry() async throws {
    let coordinator = try await rotatingSecondaryServer()
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|7"] = Self.movie(id: "7", tmdb: nil)
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.lan))]"
    }
    await run(coordinator, .libraryItem(itemID: "7", expected: expectation(tmdb: "222")))
    defer { coordinator.endCurrentSession() }
    XCTAssertEqual(mediaServerFetchCount(), 2)
    XCTAssertNil(coordinator.session, "旧 ID 可能来自刚移除的服务器，不能因为只剩一台就接受无编号的同号电影")
    XCTAssertNotNil(coordinator.failure)
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/PlaybackInfo") })
  }

  func testAuditRotatedKeysBothServersSecondHoldsItem() async throws {
    let coordinator = try await prepareServersWithRotatedKeys(addingSecond: false)
    let target = PlaybackTarget.libraryItem(itemID: "7", expected: expectation(tmdb: "222"))
    await run(coordinator, target)
    XCTAssertEqual(streamURL(coordinator)?.host, Self.nas2, "第一次，错误 \(String(describing: coordinator.failure?.message))")
    coordinator.endCurrentSession()
    await run(coordinator, target)
    XCTAssertEqual(streamURL(coordinator)?.host, Self.nas2, "第二次")
    coordinator.endCurrentSession()
  }

  func testAuditRotatedKeysBothServersDetailLookup() async throws {
    let coordinator = try await prepareServersWithRotatedKeys(addingSecond: false)
    let first = await coordinator.locateLibraryItem("7", expected: expectation(tmdb: "222"))
    let second = await coordinator.locateLibraryItem("7", expected: expectation(tmdb: "222"))
    XCTAssertNotNil(second)
    XCTAssertEqual(first, second)
  }

  func testAuditOldIndexCompletionIsNotVisibleToNewConfiguration() async throws {
    configureDefaultOrderLibrary()
    let service = makeService()
    let coordinator = makeCoordinator(service)
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.episodesGates[Self.lan] = gate }
    let ep = try groupEpisode(0)
    let context = context()
    let slow = Task { await coordinator.episodeAvailability(for: [ep], context: context) }
    try await waitUntil { PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/Episodes") } }
    PlaybackURLProtocol.stub.configure {
      $0.episodesGates[Self.lan] = nil
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.lan, key: "rotated"))]"
      $0.episodes = [:]
    }
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true)
    gate.signal()
    let oldResult = await slow.value
    XCTAssertEqual(oldResult, [.notOnServer], "活跃的集列表要自己重读新配置，不能隐藏入口或显示旧身份的可播放状态")
    let fresh = await coordinator.episodeAvailability(for: [ep], context: context)
    let reads = PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/Episodes") }
    XCTAssertEqual(reads.count, 2, "新连接必须重建索引")
    let forced = await coordinator.episodeAvailability(for: [ep], context: context, forceRefresh: true)
    XCTAssertEqual(fresh, [.notOnServer])
    XCTAssertEqual(fresh, forced, "新连接不应继承旧索引")
  }

  func testAuditRotatedKeyAndFallbackToNumberMatch() async throws {
    configureLibraryWithoutEpisodeIDs(Self.embyEpisode("e-s2e3", season: 2, episode: 3, tmdb: nil))
    let service = makeService()
    let coordinator = makeCoordinator(service)
    try await rotateCachedServerKey(service)
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertTrue(PlaybackURLProtocol.stub.requests().contains {
      $0.url.path.hasSuffix("/Episodes") && $0.headers["X-Emby-Token"] == "new-key"
    })
    XCTAssertEqual(coordinator.session?.item.id, "e-s2e3", "第一按失败，提示 \(String(describing: coordinator.failure?.message))")
    coordinator.endCurrentSession()
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertEqual(coordinator.session?.item.id, "e-s2e3", "第二按")
    coordinator.endCurrentSession()
  }

  func testAuditRotatedKeyAndMissingEpisode() async throws {
    configureDefaultOrderLibrary()
    let service = makeService()
    let coordinator = makeCoordinator(service)
    try await rotateCachedServerKey(service)
    await run(coordinator, .episode(try queued(1), accepting: .numberMatches))
    XCTAssertNil(coordinator.session)
    XCTAssertEqual(coordinator.failure?.message, "服务器上没有这一集", "没有这集应有提示")
    await run(coordinator, .episode(try queued(1), accepting: .numberMatches))
    XCTAssertNotNil(coordinator.failure, "第二按也应有提示")
  }

  func testAuditConcurrentCatalogChangeDuringPrepare() async throws {
    configureResumableEpisode()
    let service = makeService()
    let coordinator = makeCoordinator(service)
    let gate = QueryGate()
    defer { gate.continuation?.resume() }
    coordinator.serverPoolForTesting.connectionOverrideForTesting = { server in
      if server.config?.apiKey == "emby-key" {
        await withCheckedContinuation { gate.continuation = $0 }
        throw MediaServerError(server: server.name, operation: .connect, reason: .unauthorized)
      }
      return self.stubEmbyConnection
    }
    coordinator.play(.serverItem(serverName: "emby", itemID: "e1"))
    try await waitUntil { gate.continuation != nil }
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.lan, key: "new-key"))]"
    }
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true)
    gate.continuation?.resume()
    gate.continuation = nil
    await coordinator.resolveTaskForTesting?.value
    XCTAssertEqual(coordinator.session?.item.id, "e1", "刷新密钥后本次播放应按新配置完成")
    coordinator.endCurrentSession()
    await run(coordinator, .serverItem(serverName: "emby", itemID: "e1"))
    XCTAssertEqual(coordinator.session?.item.id, "e1")
    coordinator.endCurrentSession()
  }

  func testAuditFolderQueryRotatesKeyThenNoFolderMatch() async throws {
    configureDefaultOrderLibrary()
    let service = makeService()
    let coordinator = makeCoordinator(service)
    try await rotateCachedServerKey(service)
    PlaybackURLProtocol.stub.configure {
      $0.rejectKeyOnlyOnPathSuffix = "/Library/SelectableMediaFolders"
      $0.providerSearch = [:]
      $0.mediaFolders = [Self.lan: #"[{"Id":"lib-tv","SubFolders":[{"Path":"/data/tv"}]}]"#]
    }
    await coordinator.requestLibraryScan(
      context: context(), scope: .located(TransferredFileLocation(path: Self.organizedFile.path, category: nil)))
    XCTAssertTrue(PlaybackURLProtocol.stub.requests().contains {
      $0.url.path.hasSuffix("/Library/SelectableMediaFolders") && $0.headers["X-Emby-Token"] == "new-key"
    })
    XCTAssertEqual(refreshRequests(), ["\(Self.lan)/Library/Refresh"])
  }

  func testRotatedKeyResumesEpisodeWithItsQueue() async throws {
    configureResumableEpisode()
    let service = makeService()
    let coordinator = makeCoordinator(service)
    try await rotateCachedServerKey(service)
    await run(coordinator, .serverEpisode(serverName: "emby", itemID: "e1"))
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.item.id, "e1")
    XCTAssertEqual(session.episode?.episode.tmdbEpisodeID, 12)
    coordinator.endCurrentSession()
  }

  func testRotatedKeyKeepsContinuationAndIndexTogether() async throws {
    configureDefaultOrderLibrary()
    let service = makeService()
    let coordinator = makeCoordinator(service)
    try await rotateCachedServerKey(service)
    let continuation = await coordinator.seriesContinuation(context())
    let lookups = continuation?.lookups
    XCTAssertEqual(lookups?.count, 1)
    XCTAssertEqual(lookups?.first?.serverName, "emby")
  }

  func testRotatedKeyRefreshesTheSeriesOnTheReconnectedServer() async throws {
    configureDefaultOrderLibrary()
    let service = makeService()
    let coordinator = makeCoordinator(service)
    try await rotateCachedServerKey(service)
    await coordinator.requestLibraryScan(context: context(), scope: .located(Self.organizedFile))
    XCTAssertEqual(refreshRequests(), ["\(Self.lan)/Items/s1/Refresh?Recursive=true"])
  }

  func testRejectedKeyCannotReconnectToDisabledServerWithNewKey() async throws {
    configureDefaultOrderLibrary()
    let service = makeService()
    let coordinator = makeCoordinator(service)
    _ = try await service.fetchCachedMediaServers()
    PlaybackURLProtocol.stub.configure {
      $0.rejectedKeys = ["emby-key"]
      $0.mediaServers = #"[{"name":"emby","type":"emby","enabled":false,"config":{"host":"\#(Self.lan)","apikey":"new-key"}}]"#
    }
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    XCTAssertNil(coordinator.session)
    let requests = PlaybackURLProtocol.stub.requests()
    XCTAssertTrue(requests.contains { $0.headers["X-Emby-Token"] == "emby-key" })
    XCTAssertFalse(requests.contains { $0.headers["X-Emby-Token"] == "new-key" }, "401 后不能向停用的服务器发请求")
  }

  func testRejectedKeyIsExplainedAndAKeyChangedInMoviePilotIsPickedUp() async throws {
    configureDefaultOrderLibrary()
    let service = makeService()
    let coordinator = makeCoordinator(service)
    _ = try await service.fetchCachedMediaServers()

    // MoviePilot 里的密钥没变，Emby 拒绝它：说明是密钥的问题。
    PlaybackURLProtocol.stub.configure { $0.rejectedKeys = ["emby-key"] }
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertNil(coordinator.session)
    XCTAssertEqual(
      coordinator.failure?.message,
      "媒体服务器“emby”读取用户失败：不接受 MoviePilot 中配置的 API Key，请检查媒体服务器设置里的密钥")

    // 密钥刚在 MoviePilot 里改过、TV 端缓存的还是旧的：重读一次配置，用新密钥接着读。
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.lan, key: "new-key"))]"
    }
    let availability = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    XCTAssertEqual(availability, [.playable(server: "emby")])
  }

  func testServerErrorOnOneCopyTriesTheOtherCopy() async throws {
    // 同一集在两个媒体库各有一份，第一份读条目时服务器出错：先试第二份；两份都出错时说明哪台、哪一步，请稍后重试。
    configureDefaultOrderLibrary()
    PlaybackURLProtocol.stub.configure {
      $0.providerSearch["\(Self.lan)|tmdb.100"] = [Self.series(id: "a"), Self.series(id: "b")].joined(separator: ",")
      $0.episodes = [
        "\(Self.lan)|a": Self.embyEpisodes(Self.embyEpisode("x-a", season: 2, episode: 3, tmdb: 555)),
        "\(Self.lan)|b": Self.embyEpisodes(Self.embyEpisode("x-b", season: 2, episode: 3, tmdb: 555)),
      ]
      $0.items = [
        "\(Self.lan)|x-a": Self.embyEpisode("x-a", season: 2, episode: 3, tmdb: 555),
        "\(Self.lan)|x-b": Self.embyEpisode("x-b", season: 2, episode: 3, tmdb: 555),
      ]
      $0.itemStatus["\(Self.lan)|x-a"] = 500
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(coordinator.session?.item.id, "x-b")
    coordinator.endCurrentSession()

    PlaybackURLProtocol.stub.configure { $0.itemStatus["\(Self.lan)|x-b"] = 500 }
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertNil(coordinator.session)
    XCTAssertEqual(coordinator.failure?.message, "媒体服务器“emby”读取条目失败：服务器出错（HTTP 500），请稍后重试")
  }

  func testBadRequestForAnItemIsNotTreatedAsMissing() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.lan))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.itemStatus["\(Self.lan)|m1"] = 400
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    XCTAssertEqual(coordinator.failure?.message, "媒体服务器“emby”读取条目失败：服务器不接受这个请求（HTTP 400）")
  }

  func testEpisodeListWithoutItemsIsAnUnrecognizedResponse() async throws {
    // 剧集列表回包里没有 Items：不当作这部剧没有集。
    configureDefaultOrderLibrary()
    PlaybackURLProtocol.stub.configure { $0.episodes["\(Self.lan)|s1"] = "{}" }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    XCTAssertEqual(
      coordinator.failure?.message, "媒体服务器“emby”读取剧集列表失败：返回的不是媒体服务器的数据，请检查地址或反向代理设置")
  }

  func testCertificateProblemAndLoginPageAreExplainedInsteadOfUnreachable() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "https://\(Self.lan)"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.certificateErrorHosts = [Self.lan]
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    XCTAssertEqual(
      coordinator.failure?.message, "媒体服务器“emby”连接失败：https 证书不受信任或加密连接失败，请换受信任的证书或改用内网地址")

    PlaybackURLProtocol.stub.configure {
      $0.certificateErrorHosts = []
      $0.htmlHosts = [Self.lan]
    }
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    XCTAssertEqual(
      coordinator.failure?.message, "媒体服务器“emby”连接失败：返回的不是媒体服务器的数据，请检查地址或反向代理设置")
  }

  func testCertificateFailureTriesOnlyTheNewlyConfiguredAddress() async throws {
    let oldHost = "old.playback-tests.local"
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "https://\(oldHost)"))]"
      $0.certificateErrorHosts = [oldHost]
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items["\(Self.lan)|m1"] = Self.movie()
      $0.playbackInfo = Self.playbackInfo()
    }
    let service = makeService()
    let coordinator = makeCoordinator(service)
    _ = try await service.fetchCachedMediaServers()
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "https://\(oldHost)", playHost: "https://\(Self.lan)"))]"
    }

    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(streamURL(coordinator)?.host, Self.lan)
    XCTAssertEqual(mediaServerFetchCount(), 2)
    XCTAssertEqual(PlaybackURLProtocol.stub.requests().filter { $0.url.host == oldHost }.count, 1)
    coordinator.endCurrentSession()
  }

  func testCertificateFailureDoesNotRetryTheSameEndpointAfterSettingsChange() async throws {
    let oldHost = "old.playback-tests.local"
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "https://\(oldHost)"))]"
      $0.certificateErrorHosts = [oldHost]
    }
    let service = makeService()
    let coordinator = makeCoordinator(service)
    _ = try await service.fetchCachedMediaServers()
    PlaybackURLProtocol.stub.configure {
      let sameEndpoint = Self.embyServer(name: "emby", host: "https://\(oldHost):443/emby", key: "new-key")
      $0.mediaServers = "[\(sameEndpoint),\(Self.embyServer(name: "other", host: Self.lan))]"
    }

    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    XCTAssertNil(coordinator.session)
    XCTAssertEqual(
      coordinator.failure?.message, "媒体服务器“emby”连接失败：https 证书不受信任或加密连接失败，请换受信任的证书或改用内网地址")
    XCTAssertEqual(mediaServerFetchCount(), 2)
    XCTAssertEqual(PlaybackURLProtocol.stub.requests().filter { $0.url.host == oldHost }.count, 1)
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.host == Self.lan })
  }

  func testEpisodeStartRecoversWithTheChangedAddressAfterMixedFailures() async throws {
    configureDefaultOrderLibrary()
    let oldHost = "old.playback-tests.local"
    let newHost = "new.playback-tests.local"
    let first = Self.embyServer(name: "emby", host: Self.lan)
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(first),\(Self.embyServer(name: "emby2", host: "https://\(oldHost)"))]"
      $0.certificateErrorHosts = [oldHost]
      $0.searchStatus[Self.lan] = 500
    }
    let service = makeService()
    let coordinator = makeCoordinator(service)
    _ = try await service.fetchCachedMediaServers()
    PlaybackURLProtocol.stub.configure {
      let updatedFirst = Self.embyServer(name: "emby", host: "updated.playback-tests.local")
      $0.mediaServers = "[\(updatedFirst),\(Self.embyServer(name: "emby2", host: newHost))]"
      $0.providerSearch["\(newHost)|tmdb.100"] = Self.series(id: "t1")
      let episode = Self.embyEpisode("f1", season: 1, episode: 10, tmdb: 555)
      $0.episodes["\(newHost)|t1"] = Self.embyEpisodes(episode)
      $0.items["\(newHost)|f1"] = episode
    }

    await run(coordinator, .episode(try queued(0, context(libraryServer: "emby")), accepting: .numberMatches))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(coordinator.session?.item.id, "f1")
    XCTAssertEqual(streamURL(coordinator)?.host, newHost)
    XCTAssertEqual(mediaServerFetchCount(), 2)
    XCTAssertEqual(PlaybackURLProtocol.stub.requests().filter { $0.url.host == oldHost }.count, 1)
    coordinator.endCurrentSession()
  }

  func testItemFoundByExternalIDIsKeptWhenTheOldLibraryIDFails() async throws {
    // 按外部编号已经在 a 上找到了 731；MoviePilot 缓存的旧 ID 42 读取会报 500，不能因此丢掉 731。
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "a", host: Self.lan)),\(Self.plexServer)]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.providerSearch = ["\(Self.lan)|tmdb.222": Self.movie(id: "731", tmdb: "222")]
      $0.items = ["\(Self.lan)|731": Self.movie(id: "731", tmdb: "222")]
      $0.itemStatus = ["\(Self.lan)|42": 500]
      $0.playbackInfo = Self.playbackInfo()
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .libraryItem(itemID: "42", expected: expectation(tmdb: "222"), owner: "a"))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(coordinator.session?.item.id, "731")
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/Items/42") }, "已经找到就不再按旧 ID 查")
    coordinator.endCurrentSession()

    // 读一部剧的集时，按旧 ID 补查失败只记下，按外部编号找到的那一份照常用。
    configureDefaultOrderLibrary()
    PlaybackURLProtocol.stub.configure { $0.itemStatus = ["\(Self.lan)|old-s": 500] }
    let episodes = makeCoordinator(makeService())
    await run(episodes, .episode(try queued(0, context(libraryServer: "emby", libraryItemID: "old-s")), accepting: .numberMatches))
    XCTAssertNil(episodes.failure)
    XCTAssertEqual(episodes.session?.item.id, "e-s2e3")
    XCTAssertTrue(
      PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/Items/old-s") }, "所属服务器上照常按旧 ID 补查")
    episodes.endCurrentSession()
  }

  func testSwitchExplainsAnIncompleteIndexInsteadOfSayingTheEpisodeIsGone() async throws {
    // 队列给的第 12 集条目删了，重读集索引时一个媒体库报 500、另一个里没有第 12 集：说明是哪一步失败，不说“已经找不到”。
    configureDefaultOrderLibrary()
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    let session = try XCTUnwrap(coordinator.session)
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e-s2e5"] = nil
      $0.providerSearch["\(Self.lan)|tmdb.100"] = [Self.series(), Self.series(id: "b")].joined(separator: ",")
      $0.episodesStatus["\(Self.lan)|s1"] = 500
      $0.episodes["\(Self.lan)|b"] = Self.embyEpisodes(Self.embyEpisode("x-b", season: 2, episode: 3, tmdb: 555))
    }
    var result: PlaybackCoordinator.SwitchResult?
    coordinator.switchItem(to: "e-s2e5", episode: try queued(2), in: session) { result = $0 }
    await coordinator.switchTaskForTesting?.value
    guard case .failed(let message) = result else { return XCTFail("应换集失败，实际 \(String(describing: result))") }
    XCTAssertEqual(message, "媒体服务器“emby”读取剧集列表失败：服务器出错（HTTP 500），请稍后重试")
    coordinator.endCurrentSession()
  }

  func testRefreshedSeasonIsUsedWhenRereadingTheServerFails() async throws {
    // 播完时重读 Emby 报错，MoviePilot 的季列表却读到了新顺序（第 12 集排到了第 11 集前面）：按新列表找下一集，
    // 不因为另一项失败退回旧列表。（本用例固定两项的结果，不复现两项先后完成的时序。）
    configureDefaultOrderLibrary()
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .numberMatches))
    let session = try XCTUnwrap(coordinator.session)
    let reordered =
      #"[{"id":555,"season_number":2,"episode_number":10,"name":"重逢"},{"id":557,"season_number":2,"episode_number":11,"name":"归来"},{"id":556,"season_number":2,"episode_number":12,"name":"离别"}]"#
    PlaybackURLProtocol.stub.configure {
      $0.episodesStatus["\(Self.lan)|s1"] = 500
      $0.tmdbEpisodes["/api/v1/tmdb/100/1"] = reordered
    }
    let next = try await coordinator.adjacentEpisode(.next, from: session.playback, refresh: true)
    let list = MoviePilotEpisode.list(
      try JSONDecoder().decode([TmdbEpisode].self, from: Data(reordered.utf8)), season: 1)
    XCTAssertEqual(
      next,
      .play(
        EpisodeQueueEntry(
          episode: list[1], item: try Self.serverEpisode("e-s2e5", season: 2, episode: 5, tmdb: 557), seasonEpisodes: list),
        skippedMissing: false))
    coordinator.endCurrentSession()
  }

  func testItemOwnedByTheNamedServerIsAcceptedWithoutExternalIDs() async throws {
    // 启用了两台服务器（另一台是不能在应用内播放的 Plex），Emby 上的剧没刮到外部编号，按编号也搜不到。
    // 入库查询已说明这个 ID 属于 emby，按 ID 兜底时不再要求编号对上。
    configureDefaultOrderLibrary()
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        "[\(Self.embyServer(name: "emby", host: Self.lan)),{\"name\":\"plex\",\"type\":\"plex\",\"enabled\":true}]"
      $0.providerSearch = [:]
      $0.items["\(Self.lan)|s1"] = #"{"Id":"s1","Type":"Series","Name":"长风渡"}"#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0, context(libraryServer: "emby")), accepting: .numberMatches))
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(coordinator.session?.item.id, "e-s2e3")
    coordinator.endCurrentSession()
  }

  func testDetailPageFollowsTheInAppPlaybackSwitch() async throws {
    // 详情页留在别的标签页里时，在设置里关掉或打开应用内播放，播放入口要跟着变。
    let key = PlaybackPreferences.inAppPlaybackKey
    let saved = UserDefaults.standard.object(forKey: key)
    defer {
      if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
    }
    UserDefaults.standard.set(true, forKey: key)
    configureDefaultOrderLibrary()
    PlaybackURLProtocol.stub.configure {
      $0.mediaServerExists = #"{"success":true,"data":{"item":{"id":"s1","server":"emby"}}}"#
    }
    let service = makeService()
    services.append(service)
    let detail = MediaInfo(tmdb_id: 100, source: "themoviedb", media_id: "100", title: "长风渡", type: "电视剧")
    let viewModel = MediaDetailViewModel(detail: detail, apiService: service)
    viewModel.applyFullDetail(detail)
    try await waitUntil { viewModel.inAppPlaybackTarget != nil }
    let origin = try XCTUnwrap(viewModel.inAppPlaybackTarget?.libraryOrigin)
    XCTAssertEqual(viewModel.episodePlayback?.libraryItem, MediaServerItemRef(itemID: "s1", server: "emby", origin: origin))

    PlaybackPreferences.setInAppPlaybackEnabled(false)
    try await waitUntil { viewModel.inAppPlaybackTarget == nil }
    XCTAssertNil(viewModel.episodePlayback)

    PlaybackPreferences.setInAppPlaybackEnabled(true)
    try await waitUntil { viewModel.inAppPlaybackTarget != nil }
    XCTAssertNotNil(viewModel.episodePlayback, "重新打开后补回入口")
    viewModel.cancelForPop()
  }

  func testDetailPageShowsLibraryAppJumpWithoutHoldingPlayback() async throws {
    // 已入库：播放按钮不等「跳转媒体库」的播放地址查询，跳转按钮查到后单独出现；关掉应用内播放时跳转按钮照样有。
    enableInAppPlaybackPreferenceForTest()
    configureDefaultOrderLibrary()
    let playGate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure {
      $0.mediaServerPlay =
        #"{"success":true,"data":{"url":"http://emby.local/web/index.html#!/item?id=s1&context=home&serverId=srv","item_id":"s1","server_id":"srv","server_type":"emby"}}"#
      $0.mediaServerPlayGate = playGate
    }
    let service = makeService()
    let viewModel = makeSeriesDetailViewModel(service)
    try await waitUntil { viewModel.inAppPlaybackTarget != nil }
    XCTAssertNil(viewModel.libraryAppURL, "播放地址还没回来")
    playGate.signal()
    try await waitUntil { viewModel.libraryAppURL != nil }
    XCTAssertEqual(viewModel.libraryAppURL?.absoluteString, "emby://items?serverId=srv&itemId=s1")
    viewModel.cancelForPop()
    PlaybackURLProtocol.stub.configure { $0.mediaServerPlayGate = nil }

    PlaybackPreferences.setInAppPlaybackEnabled(false)
    let withoutPlayback = makeSeriesDetailViewModel(service)
    try await waitUntil { withoutPlayback.libraryAppURL != nil }
    XCTAssertNil(withoutPlayback.inAppPlaybackTarget)
    withoutPlayback.cancelForPop()
  }

  /// 首页带播放线索进来：首帧是禁用的播放占位，核对出播放目标后占位收起，按钮由目标接着显示。
  func testPlayPlaceholderEndsOnceTargetIsConfirmed() async throws {
    enableInAppPlaybackPreferenceForTest()
    configureDefaultOrderLibrary()
    PlaybackURLProtocol.stub.configure {
      $0.mediaServerExists = #"{"success":true,"data":{"item":{"id":"s1","server":"emby"}}}"#
    }
    let service = makeService()
    services.append(service)
    let detail = MediaInfo(tmdb_id: 100, source: "themoviedb", media_id: "100", title: "长风渡", type: "电视剧")
    let viewModel = MediaDetailViewModel(
      detail: detail, apiService: service,
      libraryItemHint: MediaServerItemRef(itemID: "s1", server: "emby"))
    defer { viewModel.cancelForPop() }
    XCTAssertTrue(viewModel.showsPlayButtonPlaceholder)

    viewModel.applyFullDetail(detail)
    try await waitUntil { viewModel.inAppPlaybackTarget != nil }
    XCTAssertFalse(viewModel.showsPlayButtonPlaceholder, "核对已经结束，占位不再留着")
  }

  // MARK: 「最近添加」卡片带去详情页的跳转快照

  /// 按下时现读：条目自己带 TMDB 编号的卡片，跳转快照算已确认；按片名识别出编号的不算。
  /// 两张卡都带上自己的播放线索。
  func testLatestCardConfirmsJumpOnlyByItemOwnTmdbID() async throws {
    let (home, own, guessed) = try await makeLatestCardHome(listsLatestItems: false)
    let handler = MediaActionHandler(apiService: try XCTUnwrap(services.last))
    let itemReads = embyItemReadCount()

    let ownTarget = try await detailTarget(
      home.cardDestination(for: own, server: "a", using: handler, source: nil))
    XCTAssertGreaterThan(embyItemReadCount(), itemReads, "列表没读到，按下时现读条目")
    XCTAssertEqual(ownTarget.tmdb_id, 222)
    XCTAssertEqual(ownTarget.libraryJumpSnapshot?.isConfirmedByNavigation, true)
    XCTAssertEqual(
      ownTarget.libraryJumpSnapshot?.appLink?.absoluteString, "emby://items?serverId=srv&itemId=731")
    let origin = LibraryItemOrigin.server(try XCTUnwrap(home.mediaServerDestination(named: "a")))
    XCTAssertEqual(ownTarget.libraryItemHint, MediaServerItemRef(itemID: "731", server: "a", origin: origin))

    let guessedTarget = try await detailTarget(
      home.cardDestination(for: guessed, server: "a", using: handler, source: nil))
    XCTAssertEqual(guessedTarget.tmdb_id, 444, "条目没有编号，按片名识别")
    XCTAssertEqual(
      guessedTarget.libraryJumpSnapshot?.isConfirmedByNavigation, false,
      "按片名识别的作品可能是另一部同名作品，卡片链接要等详情页核对")
    XCTAssertEqual(guessedTarget.libraryItemHint, MediaServerItemRef(itemID: "800", server: "a", origin: origin))
  }

  /// 读列表时一起读好的结果：确认与否和现读一致，按下时不再读条目。
  func testPreloadedLatestLinksKeepConfirmation() async throws {
    let (home, own, guessed) = try await makeLatestCardHome(listsLatestItems: true)
    let handler = MediaActionHandler(apiService: try XCTUnwrap(services.last))
    try await waitUntil {
      home.libraryLink(for: own, server: "a") != nil && home.libraryLink(for: guessed, server: "a") != nil
    }
    let itemReads = embyItemReadCount()

    let ownTarget = try await detailTarget(
      home.cardDestination(for: own, server: "a", using: handler, source: nil))
    let guessedTarget = try await detailTarget(
      home.cardDestination(for: guessed, server: "a", using: handler, source: nil))

    XCTAssertEqual(embyItemReadCount(), itemReads, "用读列表时的结果，不再读条目")
    XCTAssertEqual(ownTarget.libraryJumpSnapshot?.isConfirmedByNavigation, true)
    XCTAssertEqual(guessedTarget.libraryJumpSnapshot?.isConfirmedByNavigation, false)
  }

  /// 按下时现读的片名识别还没回来，读列表先写好了同一张卡（条目这时已经刮到自己的 TMDB 编号）：
  /// 按下的结果沿用列表的结论，链接和「已确认」来自同一次读取，旧的识别结果不能覆盖进去。
  func testSlowRecognitionDoesNotOverwriteListedConfirmation() async throws {
    let (home, _, guessed) = try await makeLatestCardHome(listsLatestItems: false)
    let handler = MediaActionHandler(apiService: try XCTUnwrap(services.last))
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure { $0.mediaDetailGates["/api/v1/media/search"] = gate }
    defer { gate.signal() }

    let press = Task {
      await home.cardDestination(for: guessed, server: "a", using: handler, source: nil)
    }
    try await waitUntil {
      PlaybackURLProtocol.stub.requests().contains { $0.url.path == "/api/v1/media/search" }
    }

    // 识别卡住期间，条目刮到了自己的编号 555，读列表把这张卡写成已确认。
    let host = "lan.playback-tests.local"
    let guessedJSON =
      #"{"id":"800","item_id":"800","title":"同名电影","type":"电影","link":"http://\#(host)/web/index.html#!/item?id=800&serverId=srv","server_id":"srv","server_type":"emby"}"#
    PlaybackURLProtocol.stub.configure {
      $0.items["\(host)|800"] = Self.movie(id: "800", tmdb: "555")
      $0.mediaDetails["/api/v1/mediaserver/latest"] = "[\(guessedJSON)]"
    }
    await home.refreshData(includeContinueWatching: false)
    try await waitUntil {
      home.libraryLink(for: guessed, server: "a") == .detail(tmdbID: 555, mediaType: "电影")
    }

    gate.signal()
    let target = try detailTarget(await press.value)
    XCTAssertEqual(target.tmdb_id, 555, "沿用读列表写好的结论")
    XCTAssertEqual(target.libraryJumpSnapshot?.isConfirmedByNavigation, true)
    XCTAssertEqual(
      home.libraryLink(for: guessed, server: "a"), .detail(tmdbID: 555, mediaType: "电影"),
      "旧的识别结果不能覆盖进缓存")

    let again = try await detailTarget(
      home.cardDestination(for: guessed, server: "a", using: handler, source: nil))
    XCTAssertEqual(again.tmdb_id, 555)
    XCTAssertEqual(again.libraryJumpSnapshot?.isConfirmedByNavigation, true)
  }

  /// 读列表那批链接还在识别时，详情页核对出按片名识别的编号认错：这批结果不能再把它写回卡片。
  func testRejectionDuringLinkBatchKeepsRejectedLinkOut() async throws {
    let (home, _, guessed) = try await makeLatestCardHome(listsLatestItems: false)
    let handler = MediaActionHandler(apiService: try XCTUnwrap(services.last))
    let service = try XCTUnwrap(services.last)
    let gate = DispatchSemaphore(value: 0)
    let host = "lan.playback-tests.local"
    let guessedJSON =
      #"{"id":"800","item_id":"800","title":"同名电影","type":"电影","link":"http://\#(host)/web/index.html#!/item?id=800&serverId=srv","server_id":"srv","server_type":"emby"}"#
    PlaybackURLProtocol.stub.configure {
      $0.mediaDetailGates["/api/v1/media/search"] = gate
      $0.mediaDetails["/api/v1/mediaserver/latest"] = "[\(guessedJSON)]"
    }
    defer { gate.signal() }

    await home.refreshData(includeContinueWatching: false)
    try await waitUntil {
      PlaybackURLProtocol.stub.requests().contains { $0.url.path == "/api/v1/media/search" }
    }

    let origin = MediaRecognitionOrigin(identity: nil, title: guessed.title, year: guessed.subtitle, type: guessed.type)
    let check = try XCTUnwrap(
      NameRecognitionCheck(origin: origin, originYear: "2020", tmdbID: 444, tmdbType: "电影"))
    await service.rejectNameRecognition(check, serverKey: service.baseURL)
    // 排除通知在主队列上分发：等它处理完再放行卡住的识别。
    try await Task.sleep(for: .milliseconds(50))

    gate.signal()
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertNotEqual(
      home.libraryLink(for: guessed, server: "a"), .detail(tmdbID: 444, mediaType: "电影"),
      "认错的编号不能被那批识别写回")
  }

  /// 「最近添加」已有补图后，若 TMDB 对应关系暂时不可用且按片名重新查回空路径，
  /// 必须把旧路径和旧 URL 一起保留，不能写进空路径导致卡片和详情占位都取不到图。
  func testLatestPosterFallbackKeepsPreviousPathAndURLWhenUnlinkedLookupReturnsEmptyPath() async throws {
    let (home, own, _) = try await makeLatestCardHome(listsLatestItems: true)
    try await waitUntil {
      home.libraryLink(for: own, server: "a") == .detail(tmdbID: 222, mediaType: "电影")
    }

    let originalPath = "https://image.tmdb.org/t/p/original/own-poster.jpg"
    PlaybackURLProtocol.stub.configure {
      $0.mediaDetails["/api/v1/media/222"] =
        #"{"tmdb_id":222,"source":"themoviedb","media_id":"222","title":"测试电影","type":"电影","poster_path":"\#(originalPath)"}"#
    }
    let initialLoad = try XCTUnwrap(home.loadPosterFallback(for: own, server: "a"))
    await initialLoad.value
    XCTAssertEqual(home.posterFallbackSource(for: own, server: "a"), .mediaPoster(originalPath))
    let initialURL = try XCTUnwrap(home.posterFallbackURL(for: own, server: "a"))
    XCTAssertTrue(initialURL.absoluteString.contains("own-poster.jpg"))

    // 令条目暂时处于 link == nil，按片名重查返回空 poster_path。
    UserDefaults.standard.set(false, forKey: PlaybackPreferences.inAppPlaybackKey)
    PlaybackURLProtocol.stub.configure {
      $0.mediaDetails["/api/v1/media/search"] =
        #"[{"tmdb_id":999,"source":"themoviedb","media_id":"999","title":"测试电影","type":"电影"}]"#
      $0.mediaDetails["/api/v1/media/999"] =
        #"{"tmdb_id":999,"source":"themoviedb","media_id":"999","title":"测试电影","type":"电影","poster_path":""}"#
    }
    let fallbackReload = try XCTUnwrap(home.loadPosterFallback(for: own, server: "a"))
    await fallbackReload.value
    XCTAssertTrue(
      PlaybackURLProtocol.stub.requests().contains { $0.url.path == "/api/v1/media/999" },
      "应实际完成一次按片名重查详情的补图请求")

    XCTAssertEqual(
      home.posterFallbackSource(for: own, server: "a"), .mediaPoster(originalPath),
      "空路径不能覆盖之前有效的原始补图路径")
    let preservedURL = try XCTUnwrap(home.posterFallbackURL(for: own, server: "a"))
    XCTAssertTrue(preservedURL.absoluteString.contains("own-poster.jpg"), "原有补图地址应继续可用")

    services.last?.useImageCache = true
    let proxiedURL = try XCTUnwrap(home.posterFallbackURL(for: own, server: "a"))
    XCTAssertTrue(proxiedURL.absoluteString.contains("/api/v1/system/cache/image"))
  }

  /// 一台 Emby（a）上两张「最近添加」卡：731 自带 TMDB 222，800 没有编号、片名能识别成 TMDB 444。
  /// `listsLatestItems` 为 true 时「最近添加」接口返回这两张卡，读列表时就把链接读好。
  private func makeLatestCardHome(listsLatestItems: Bool) async throws
    -> (HomeViewModel, own: MediaServerPlayItem, guessed: MediaServerPlayItem)
  {
    enableInAppPlaybackPreferenceForTest()
    let host = "lan.playback-tests.local"
    let ownJSON =
      #"{"id":"731","item_id":"731","title":"测试电影","type":"电影","link":"http://\#(host)/web/index.html#!/item?id=731&serverId=srv","server_id":"srv","server_type":"emby"}"#
    let guessedJSON =
      #"{"id":"800","item_id":"800","title":"同名电影","type":"电影","link":"http://\#(host)/web/index.html#!/item?id=800&serverId=srv","server_id":"srv","server_type":"emby"}"#
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "a", host: host))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = [
        "\(host)|731": Self.movie(id: "731", tmdb: "222"),
        "\(host)|800": Self.movie(id: "800", tmdb: nil),
      ]
      $0.mediaDetails["/api/v1/media/search"] =
        #"[{"tmdb_id":444,"source":"themoviedb","media_id":"444","title":"同名电影","type":"电影"}]"#
      if listsLatestItems {
        $0.mediaDetails["/api/v1/mediaserver/latest"] = "[\(ownJSON),\(guessedJSON)]"
      }
    }
    let service = makeService()
    services.append(service)
    service.makePlaybackCoordinatorForTesting = {
      PlaybackCoordinator(
        apiService: $0, mediaServerSession: PlaybackURLProtocol.session, isEnabledInSettings: { true },
        tmdbDirectory: OfflineTmdbDirectory())
    }
    let home = HomeViewModel(apiService: service)
    await home.refreshData(includeContinueWatching: false)
    XCTAssertTrue(home.inAppPlayableServers.contains("a"))
    let decoder = JSONDecoder()
    return (
      home,
      try decoder.decode(MediaServerPlayItem.self, from: Data(ownJSON.utf8)),
      try decoder.decode(MediaServerPlayItem.self, from: Data(guessedJSON.utf8))
    )
  }

  private func detailTarget(_ destination: HomeViewModel.CardDestination?) throws -> MediaInfo {
    if case .detail(let target) = destination { return target }
    return try XCTUnwrap(nil as MediaInfo?, "应打开详情页，实际为 \(String(describing: destination))")
  }

  private func embyItemReadCount() -> Int {
    PlaybackURLProtocol.stub.requests().filter {
      $0.url.host == "lan.playback-tests.local" && $0.url.path.hasSuffix("/Items")
    }.count
  }

  /// 详情页读真实的本机开关：测试期间设为开，结束后还原。
  private func enableInAppPlaybackPreferenceForTest() {
    let key = PlaybackPreferences.inAppPlaybackKey
    let saved = UserDefaults.standard.object(forKey: key) as? Bool
    addTeardownBlock {
      if let saved { UserDefaults.standard.set(saved, forKey: key) } else { UserDefaults.standard.removeObject(forKey: key) }
    }
    UserDefaults.standard.set(true, forKey: key)
  }

  private func makeSeriesDetailViewModel(_ service: APIService) -> MediaDetailViewModel {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServerExists = #"{"success":true,"data":{"item":{"id":"s1","server":"emby"}}}"#
    }
    services.append(service)
    let detail = MediaInfo(tmdb_id: 100, source: "themoviedb", media_id: "100", title: "长风渡", type: "电视剧")
    let viewModel = MediaDetailViewModel(detail: detail, apiService: service)
    viewModel.applyFullDetail(detail)
    return viewModel
  }

  func testDetailPageOpenedBeforeSettingsArriveAddsPlaybackLater() async throws {
    // 从 Top Shelf 冷启动直接进详情页时，后端设置还没读到：先不显示播放，读到支持的版本后补回。
    enableInAppPlaybackPreferenceForTest()
    configureDefaultOrderLibrary()
    backendVersion = nil
    let service = makeService()
    let viewModel = makeSeriesDetailViewModel(service)
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertNil(viewModel.inAppPlaybackTarget)

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.6")
    try await waitUntil { viewModel.inAppPlaybackTarget != nil }
    XCTAssertNotNil(viewModel.episodePlayback)
    viewModel.cancelForPop()
  }

  /// 默认顺序第 1 季两集（TMDB 单集 11、12），带 `withSeason2` 时还有第 2 季两集（21、22）；Emby 上的集由 `episodes` 给出。
  /// 详情页带季信息，能按集对应。
  private func makeContinueWatchingDetailViewModel(
    _ episodes: String..., withSeason2: Bool = false, season2Readable: Bool = true, seasonInfo custom: String? = nil,
    prewarmTiming: PlaybackPrewarmTiming = .init(),
    configure: (inout PlaybackStub.Scenario) -> Void = { _ in }
  ) throws
    -> (MediaDetailViewModel, APIService)
  {
    enableInAppPlaybackPreferenceForTest()
    let seasonInfo =
      custom ?? (withSeason2
      ? #"[{"season_number":1,"episode_count":2},{"season_number":2,"episode_count":2}]"#
      : #"[{"season_number":1,"episode_count":2}]"#)
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.lan))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.providerSearch = ["\(Self.lan)|tmdb.100": Self.series()]
      $0.items = ["\(Self.lan)|s1": Self.series()]
      $0.episodes = ["\(Self.lan)|s1": Self.embyEpisodes(episodes.joined(separator: ","))]
      $0.tmdbEpisodes = ["/api/v1/tmdb/100/1": Self.twoEpisodeSeason1]
      if season2Readable { $0.tmdbEpisodes["/api/v1/tmdb/100/2"] = Self.twoEpisodeSeason2 }
      // MoviePilot 给的全部季（「继续播放」对集时用，和集索引一样）。
      $0.mediaSeasons = seasonInfo
      $0.mediaServerExists = #"{"success":true,"data":{"item":{"id":"s1","server":"emby"}}}"#
      configure(&$0)
    }
    let service = makeService()
    services.append(service)
    service.makePlaybackCoordinatorForTesting = {
      PlaybackCoordinator(
        apiService: $0, mediaServerSession: PlaybackURLProtocol.session, isEnabledInSettings: { true },
        tmdbDirectory: OfflineTmdbDirectory(), prewarmTiming: prewarmTiming)
    }
    let seasons = try JSONDecoder().decode([TmdbSeason].self, from: Data(seasonInfo.utf8))
    let detail = MediaInfo(
      tmdb_id: 100, source: "themoviedb", media_id: "100", title: "长风渡", type: "电视剧", season_info: seasons)
    let viewModel = MediaDetailViewModel(detail: detail, apiService: service)
    viewModel.applyFullDetail(detail)
    return (viewModel, service)
  }

  private static let twoEpisodeSeason1 =
    #"[{"id":11,"season_number":1,"episode_number":1},{"id":12,"season_number":1,"episode_number":2}]"#
  private static let twoEpisodeSeason2 =
    #"[{"id":21,"season_number":2,"episode_number":1},{"id":22,"season_number":2,"episode_number":2}]"#

  /// Emby 上第 1 季的一集（每集 2 小时），`position` 是续播点（秒）。
  private static func watchedEpisode(
    _ id: String, season: Int = 1, episode: Int, tmdb: Int, played: Bool = false, position: Int = 0
  ) -> String {
    let ticks = Int64(position) * 10_000_000
    return #"{"Id":"\#(id)","Type":"Episode","SeriesId":"s1","ParentIndexNumber":\#(season),"IndexNumber":\#(episode),"RunTimeTicks":\#(twoHours),"ProviderIds":{"Tmdb":"\#(tmdb)"},"UserData":{"Played":\#(played),"PlaybackPositionTicks":\#(ticks)}}"#
  }

  func testContinueJudgesTheWatchedFileFromTheSameServerRead() async throws {
    // 第一次打开时 Emby 上只有第 1 集；再打开时多了一份看到一半的第 2 集，带的 TMDB 编号是 999（别的集），而且之后再读
    // Emby 都会失败。观看记录和集索引共用这一次读取：缓存里的旧索引没有这份文件，就按这次读到的重建，照常认出编号对不上，
    // 打开第 2 集的面板，不把它当成对不到、没有反证直接续播；也不再读一次 Emby。
    let e1 = Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true)
    let e2 = Self.watchedEpisode("e2", episode: 2, tmdb: 999, position: 1800)
    let (first, service) = try makeContinueWatchingDetailViewModel(e1)
    try await waitUntil { first.seriesPlayAction != nil }
    let detail = first.detail
    first.cancelForPop()
    PlaybackURLProtocol.stub.configure {
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(e1 + "," + e2)
      $0.items["\(Self.lan)|e2"] = e2
      $0.playbackInfo = Self.playbackInfo()
      $0.successfulEpisodeReadsBeforeFailure = 1
    }
    let before = PlaybackURLProtocol.stub.requests().count
    let second = MediaDetailViewModel(detail: detail, apiService: service)
    defer { second.cancelForPop() }
    second.applyFullDetail(detail)
    try await waitUntil { second.seriesPlayAction != nil }
    XCTAssertEqual(second.seriesPlayAction?.action, .openEpisode)
    XCTAssertEqual(second.episodeRowHint, EpisodeRowHint(season: 1, tmdbEpisodeID: 12, episodeNumber: 2))
    let episodeReads = PlaybackURLProtocol.stub.requests().dropFirst(before).filter { $0.url.path.hasSuffix("/Episodes") }
    XCTAssertEqual(episodeReads.count, 1, "观看记录和集索引共用一次读取")
  }

  func testRetryReadsEachSeasonListOnceForTheDetailPageAndTheIndex() async throws {
    // 按「播放」重试的这一轮里，集索引和详情页都要第 1 季的集列表：只读一次，两边用同一份回包。MoviePilot 恰好在
    // 集索引读完、详情页还没读时恢复，详情页也不另读一份，结论和集索引一致（还是读不到集列表），不只打开面板。
    let file = #"{"Id":"e1","Type":"Episode","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":1}"#
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(file) {
      $0.tmdbEpisodes["/api/v1/tmdb/100/1"] = "[]"
      $0.transferHistory = "[]"
      $0.items["\(Self.lan)|e1"] = file
      $0.playbackInfo = Self.playbackInfo()
    }
    defer { viewModel.cancelForPop() }
    try await waitUntil { viewModel.seriesPlayAction != nil }
    guard case .explain? = viewModel.seriesPlayAction?.action else {
      return XCTFail("一开始读不到集列表：\(String(describing: viewModel.seriesPlayAction?.action))")
    }
    // 卡住季目录：详情页读完季目录才读集列表，让集索引先读第 1 季。
    let gate = DispatchSemaphore(value: 0)
    defer { for _ in 0..<4 { gate.signal() } }
    PlaybackURLProtocol.stub.configure { $0.mediaSeasonsGate = gate }
    let before = PlaybackURLProtocol.stub.requests().count
    let coordinator = service.sessionScope.playbackCoordinator
    viewModel.playFromHeader(try XCTUnwrap(viewModel.inAppPlaybackTarget))
    func listReads() -> Int {
      PlaybackURLProtocol.stub.requests().dropFirst(before).filter { $0.url.path == "/api/v1/tmdb/100/1" }.count
    }
    try await waitUntil { listReads() == 1 }
    try await Task.sleep(for: .milliseconds(150))
    PlaybackURLProtocol.stub.configure { $0.tmdbEpisodes["/api/v1/tmdb/100/1"] = Self.twoEpisodeSeason1 }
    for _ in 0..<4 { gate.signal() }
    try await waitUntil { !coordinator.isBusy }
    XCTAssertEqual(listReads(), 1)
    guard case .explain? = viewModel.seriesPlayAction?.action else {
      return XCTFail("和集索引同一份回包：\(String(describing: viewModel.seriesPlayAction?.action))")
    }
    XCTAssertNil(viewModel.episodePanelRequest)
    XCTAssertNil(coordinator.session)
  }

  func testConcurrentPagesEachJudgeTheirOwnServerRead() async throws {
    // 两页同时打开同一部剧：A 页读到的 Emby 上有一份第 2 集带着别的集的编号 999（还有一份第 2 季没编号的文件，
    // 它的集索引要等第 2 季的集列表）；A 页还没定下时 B 页打开，读到的已经换成编号正确的第 2 集。A 页按它自己读到的那批
    // 文件判断，不会配上 B 页的集索引：认出 999 那份对不上，打开第 2 集的面板，按头部也不给它创建播放会话。
    let e1 = Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true)
    let wrong = Self.watchedEpisode("wrong", episode: 2, tmdb: 999, position: 1800)
    let valid = Self.watchedEpisode("valid", episode: 2, tmdb: 12)
    let extra = #"{"Id":"extra","Type":"Episode","SeriesId":"s1","ParentIndexNumber":2,"IndexNumber":1}"#
    let (warm, service) = try makeContinueWatchingDetailViewModel(e1)
    try await waitUntil { warm.seriesPlayAction != nil }
    let detail = warm.detail
    warm.cancelForPop()
    let gate = DispatchSemaphore(value: 0)
    defer { for _ in 0..<4 { gate.signal() } }
    PlaybackURLProtocol.stub.configure {
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes([e1, wrong, extra].joined(separator: ","))
      $0.items["\(Self.lan)|wrong"] = wrong
      $0.playbackInfo = Self.playbackInfo()
      $0.transferHistory = "[]"
      $0.tmdbEpisodes["/api/v1/tmdb/100/2"] = Self.twoEpisodeSeason2
      $0.tmdbEpisodesGates["/api/v1/tmdb/100/2"] = gate
    }
    let a = MediaDetailViewModel(detail: detail, apiService: service)
    defer { a.cancelForPop() }
    a.applyFullDetail(detail)
    try await waitUntil { Self.seasonListRequests().contains("/api/v1/tmdb/100/2") }
    PlaybackURLProtocol.stub.configure { $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(e1 + "," + valid) }
    let b = MediaDetailViewModel(detail: detail, apiService: service)
    defer { b.cancelForPop() }
    b.applyFullDetail(detail)
    try await waitUntil { b.seriesPlayAction != nil }
    XCTAssertNil(a.seriesPlayAction)
    for _ in 0..<4 { gate.signal() }
    try await waitUntil { a.seriesPlayAction != nil }
    XCTAssertEqual(a.seriesPlayAction?.action, .openEpisode)
    XCTAssertEqual(a.episodeRowHint, EpisodeRowHint(season: 1, tmdbEpisodeID: 12, episodeNumber: 2))
    let coordinator = service.sessionScope.playbackCoordinator
    a.playFromHeader(try XCTUnwrap(a.inAppPlaybackTarget))
    try await waitUntil { a.episodePanelRequest != nil }
    XCTAssertNil(coordinator.session)
  }

  func testRetrySharesAFailedEpisodeListReadAndTheNextRetryRecovers() async throws {
    // 按「播放」重试的这一轮里，集索引先读第 1 季、MoviePilot 回 404；详情页随后要第 1 季时 MoviePilot 已经恢复，
    // 但同一轮不再读：两处看到同样的失败（读不到集列表），不会一处失败一处成功、只打开面板。下一次重试重新读，照常起播。
    let file = #"{"Id":"e1","Type":"Episode","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":1}"#
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(file) {
      $0.tmdbEpisodes["/api/v1/tmdb/100/1"] = "[]"
      $0.transferHistory = "[]"
      $0.items["\(Self.lan)|e1"] = file
      $0.playbackInfo = Self.playbackInfo()
    }
    defer { viewModel.cancelForPop() }
    try await waitUntil { viewModel.seriesPlayAction != nil }
    guard case .explain? = viewModel.seriesPlayAction?.action else {
      return XCTFail("一开始读不到集列表：\(String(describing: viewModel.seriesPlayAction?.action))")
    }
    // 卡住季目录：详情页读完季目录才读集列表，让集索引先读第 1 季。
    let gate = DispatchSemaphore(value: 0)
    defer { for _ in 0..<4 { gate.signal() } }
    PlaybackURLProtocol.stub.configure {
      $0.mediaSeasonsGate = gate
      $0.tmdbEpisodes.removeValue(forKey: "/api/v1/tmdb/100/1")
    }
    let before = PlaybackURLProtocol.stub.requests().count
    let coordinator = service.sessionScope.playbackCoordinator
    viewModel.playFromHeader(try XCTUnwrap(viewModel.inAppPlaybackTarget))
    func listReads() -> Int {
      PlaybackURLProtocol.stub.requests().dropFirst(before).filter { $0.url.path == "/api/v1/tmdb/100/1" }.count
    }
    try await waitUntil { listReads() == 1 }
    try await Task.sleep(for: .milliseconds(150))
    PlaybackURLProtocol.stub.configure {
      $0.tmdbEpisodes["/api/v1/tmdb/100/1"] = Self.twoEpisodeSeason1
      $0.mediaSeasonsGate = nil
    }
    for _ in 0..<4 { gate.signal() }
    try await waitUntil { !coordinator.isBusy }
    XCTAssertEqual(listReads(), 1)
    guard case .explain? = viewModel.seriesPlayAction?.action else {
      return XCTFail("和集索引看到同样的失败：\(String(describing: viewModel.seriesPlayAction?.action))")
    }
    XCTAssertNil(viewModel.episodePanelRequest)
    XCTAssertNil(coordinator.session)
    // 下一次重试：重新读，MoviePilot 已恢复，照常起播。
    viewModel.playFromHeader(try XCTUnwrap(viewModel.inAppPlaybackTarget))
    try await waitUntil { coordinator.session != nil || coordinator.failure != nil }
    XCTAssertEqual(coordinator.session?.item.id, "e1")
    coordinator.endCurrentSession()
  }

  /// 接着看到一半、没有单集编号的第 1 季第 3 集（集列表只有两集，对不到、没有反证）。
  private static let unlistedHalfWatched =
    #"{"Id":"e3","Type":"Episode","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":3,"RunTimeTicks":72000000000,"UserData":{"Played":false,"PlaybackPositionTicks":18000000000}}"#

  /// 对不到集列表也能续播的文件。两台服务器上的 ID 和季集号完全相同，只有目录能区分归属。
  private func makeUnlistedResume() async throws -> (MediaDetailViewModel, PlaybackCoordinator) {
    let (model, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true), Self.unlistedHalfWatched
    ) {
      $0.items["\(Self.lan)|e3"] = Self.unlistedHalfWatched
      $0.playbackInfo = Self.playbackInfo()
      $0.transferHistory = "[]"
    }
    try await waitUntil { model.seriesPlayAction != nil }
    XCTAssertEqual(Self.judgedServerFileID(model), "e3")
    return (model, service.sessionScope.playbackCoordinator)
  }

  /// 剩下的服务器既有同号电影，又有同号整剧，均没有可核对的外部编号。
  private func replaceLibraryServer(_ coordinator: PlaybackCoordinator, name: String = "emby") async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: name, host: Self.nas2, key: "new-key"))]"
      $0.items["\(Self.nas2)|m1"] = Self.movie(id: "m1", tmdb: nil)
      $0.items["\(Self.nas2)|s1"] = #"{"Id":"s1","Type":"Series","Name":"其他剧"}"#
      let episode = #"{"Id":"e1","Type":"Episode","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":1,"RunTimeTicks":72000000000,"UserData":{"PlaybackPositionTicks":18000000000}}"#
      $0.items["\(Self.nas2)|e1"] = episode
      $0.episodes["\(Self.nas2)|s1"] = Self.embyEpisodes(episode)
      $0.transferHistory = "[]"
      $0.playbackInfo = Self.playbackInfo()
    }
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true)
  }

  private func assertStalePlaybackStopped(_ coordinator: PlaybackCoordinator) {
    XCTAssertNil(coordinator.session)
    XCTAssertEqual(coordinator.failure?.message, "媒体服务器配置已变化，请重新进入页面后播放")
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains {
      $0.url.host == Self.nas2 && ["/Items/m1", "/Items/s1", "/Items/e1", "/Items/731", "/PlaybackInfo"].contains(where: $0.url.path.hasSuffix)
    })
  }

  func testUnconfirmedMovieStillRequiresExternalIDAfterRemovingServer() async throws {
    configureDefaultOrderLibrary()
    configurePlaybackServers(Self.embyServer(name: "emby", host: Self.lan), Self.embyServer(name: "nas2", host: Self.nas2))
    PlaybackURLProtocol.stub.configure { $0.searchStatus = [Self.lan: 500, Self.nas2: 500] }
    let coordinator = makeCoordinator(makeService())
    defer { coordinator.endCurrentSession() }
    let movie = await coordinator.locateLibraryItem("m1", expected: expectation(tmdb: "222"))
    PlaybackURLProtocol.stub.configure { $0.searchStatus = [:] }
    try await replaceLibraryServer(coordinator, name: "nas2")
    await run(coordinator, try XCTUnwrap(movie))
    XCTAssertNil(coordinator.session)
    XCTAssertTrue(playbackTokens("/PlaybackInfo").isEmpty)
  }

  func testUnownedSeriesStillRequiresExternalIDAfterRemovingServer() async throws {
    let (model, service) = try makeContinueWatchingDetailViewModel(Self.watchedEpisode("e1", episode: 1, tmdb: 11)) {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.lan)),\(Self.embyServer(name: "nas2", host: Self.nas2))]"
      $0.mediaServerExists = #"{"success":true,"data":{"item":{"id":"s1"}}}"#
    }
    let coordinator = service.sessionScope.playbackCoordinator
    defer {
      model.cancelForPop()
      coordinator.endCurrentSession()
    }
    try await waitUntil { model.seriesPlayAction != nil }
    guard case .play(.episode(let queued, _))? = model.seriesPlayAction?.action else { return XCTFail("应已定位单集") }
    XCTAssertNil(queued.preferredFile)
    try await replaceLibraryServer(coordinator, name: "nas2")
    model.playFromHeader(try XCTUnwrap(model.inAppPlaybackTarget))
    await coordinator.resolveTaskForTesting?.value
    XCTAssertNil(coordinator.session)
    XCTAssertTrue(playbackTokens("/PlaybackInfo").isEmpty)
  }

  func testRemovingLibraryOwnerKeepsResumeAndNextOnAnotherServer() async throws {
    let first = Self.watchedEpisode("e1", episode: 1, tmdb: 11, position: 1800)
    let second = Self.watchedEpisode("e2", episode: 2, tmdb: 12)
    let emby = Self.embyServer(name: "emby", host: Self.lan)
    let (model, service) = try makeContinueWatchingDetailViewModel(first, second) {
      $0.mediaServers = "[\(Self.embyServer(name: "nas2", host: Self.nas2)),\(emby)]"
      $0.mediaServerExists = #"{"success":true,"data":{"item":{"id":"other","server":"nas2"}}}"#
      $0.items["\(Self.lan)|e1"] = first
      $0.items["\(Self.lan)|e2"] = second
      $0.playbackInfo = Self.playbackInfo()
    }
    let coordinator = service.sessionScope.playbackCoordinator
    defer {
      model.cancelForPop()
      coordinator.endCurrentSession()
    }
    try await waitUntil { model.seriesPlayAction != nil }
    guard case .play(.episode(let queued, _))? = model.seriesPlayAction?.action else { return XCTFail("应已定位续播文件") }
    XCTAssertEqual(queued.preferredFile, ServerFileRef(server: "emby", itemID: "e1"))
    configurePlaybackServers(emby)
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true)
    model.playFromHeader(try XCTUnwrap(model.inAppPlaybackTarget))
    await coordinator.resolveTaskForTesting?.value
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.item.id, "e1")
    let next = try await coordinator.adjacentEpisode(.next, from: session.playback, refresh: true)
    guard case .play(let entry, _) = next else { return XCTFail("应能接下一集") }
    XCTAssertEqual(entry.item.id, "e2")
  }

  func testUncertainLookupRetainsOriginalServerDuringRetry() async throws {
    configureDefaultOrderLibrary()
    configurePlaybackServers(Self.embyServer(name: "emby", host: Self.lan), Self.plexServer)
    let coordinator = makeCoordinator(makeService())
    let gate = DispatchSemaphore(value: 0)
    defer {
      gate.signal()
      coordinator.endCurrentSession()
    }
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|m1"] = Self.movie(id: "m1", tmdb: "222")
      $0.itemGate = gate
    }
    let lookup = Task { await coordinator.locateLibraryItem("m1", expected: expectation(tmdb: "222"), preferredServer: "emby") }
    try await waitUntil { !playbackTokens("/Items/m1").isEmpty }
    PlaybackURLProtocol.stub.configure {
      $0.searchStatus[Self.nas2] = 500
      $0.itemGate = nil
    }
    try await replaceLibraryServer(coordinator)
    gate.signal()
    let target = await lookup.value
    PlaybackURLProtocol.stub.configure { $0.searchStatus = [:] }
    await run(coordinator, try XCTUnwrap(target))
    assertStalePlaybackStopped(coordinator)
  }

  func testLatestCardHintCannotMoveToReplacementBeforeDetailLoads() async throws {
    let (home, own, _) = try await makeLatestCardHome(listsLatestItems: false)
    let service = try XCTUnwrap(services.last)
    let coordinator = service.sessionScope.playbackCoordinator
    let target = try await detailTarget(home.cardDestination(for: own, server: "a", using: MediaActionHandler(apiService: service), source: nil))
    PlaybackURLProtocol.stub.configure {
      $0.mediaServerExists = #"{"success":true,"data":{"item":{}}}"#
      $0.items["\(Self.nas2)|731"] = Self.movie(id: "731", tmdb: nil)
    }
    try await replaceLibraryServer(coordinator, name: "a")
    let model = MediaDetailViewModel(detail: target, apiService: service, libraryItemHint: target.libraryItemHint)
    defer {
      model.cancelForPop()
      coordinator.endCurrentSession()
    }
    model.applyFullDetail(target)
    try await waitUntil { !model.showsPlayButtonPlaceholder }
    model.playFromHeader(try XCTUnwrap(model.inAppPlaybackTarget))
    await coordinator.resolveTaskForTesting?.value
    assertStalePlaybackStopped(coordinator)
  }

  func testLocatedMovieRejectsSameNameReplacement() async throws {
    configureDefaultOrderLibrary()
    let coordinator = makeCoordinator(makeService())
    defer { coordinator.endCurrentSession() }
    let movie = await coordinator.locateLibraryItem("m1", expected: expectation(tmdb: "222"), preferredServer: "emby")
    try await replaceLibraryServer(coordinator)
    await run(coordinator, try XCTUnwrap(movie))
    assertStalePlaybackStopped(coordinator)
  }

  func testMatchedEpisodeRejectsSameNameReplacement() async throws {
    let (model, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, position: 1800))
    let coordinator = service.sessionScope.playbackCoordinator
    defer {
      model.cancelForPop()
      coordinator.endCurrentSession()
    }
    try await waitUntil { model.seriesPlayAction != nil }
    guard case .play(.episode)? = model.seriesPlayAction?.action else { return XCTFail("应已匹配到单集") }
    try await replaceLibraryServer(coordinator)
    model.playFromHeader(try XCTUnwrap(model.inAppPlaybackTarget))
    await coordinator.resolveTaskForTesting?.value
    assertStalePlaybackStopped(coordinator)
  }

  func testForegroundProgressDoesNotRebindOldSeriesToSameNameReplacement() async throws {
    let (model, coordinator) = try await makeUnlistedResume()
    defer {
      model.cancelForPop()
      coordinator.endCurrentSession()
    }
    try await replaceLibraryServer(coordinator)
    let reads = model.seriesProgressLoadCountForTesting
    coordinator.noteEnteredBackground()
    coordinator.refreshWatchStateAfterReturningToForeground()
    try await waitUntil { model.seriesProgressLoadCountForTesting > reads }
    XCTAssertNil(coordinator.failure)
    model.playFromHeader(try XCTUnwrap(model.inAppPlaybackTarget))
    await coordinator.resolveTaskForTesting?.value
    assertStalePlaybackStopped(coordinator)
  }

  func testJudgedFileRejectsReplacedServerBeforeReadingItem() async throws {
    try await checkJudgedFileReplacement(name: "emby")
  }

  func testJudgedFileRelocatesAfterServerRename() async throws {
    try await checkJudgedFileReplacement(name: "renamed")
  }

  func testJudgedFileRelocatesAfterServerDisabled() async throws {
    try await checkJudgedFileReplacement(name: "other", keepDisabled: true)
  }

  private func checkJudgedFileReplacement(name: String, keepDisabled: Bool = false) async throws {
    let (model, coordinator) = try await makeUnlistedResume()
    defer { model.cancelForPop() }
    PlaybackURLProtocol.stub.configure {
      let disabled = keepDisabled ? #"{"name":"emby","type":"emby","enabled":false},"# : ""
      $0.mediaServers = "[\(disabled)\(Self.embyServer(name: name, host: Self.nas2, key: "new-key"))]"
      $0.items["\(Self.nas2)|e3"] = Self.unlistedHalfWatched
      $0.items["\(Self.nas2)|s1"] = #"{"Id":"s1","Type":"Series","Name":"同号的其他剧"}"#
      let fresh = Self.unlistedHalfWatched.replacingOccurrences(of: #""e3""#, with: #""new-file""#)
        .replacingOccurrences(of: #""s1""#, with: #""s2""#)
      $0.providerSearch["\(Self.nas2)|tmdb.100"] = Self.series(id: "s2")
      $0.episodes["\(Self.nas2)|s2"] = Self.embyEpisodes(fresh)
      $0.items["\(Self.nas2)|new-file"] = fresh
    }
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true)
    model.playFromHeader(try XCTUnwrap(model.inAppPlaybackTarget))
    await coordinator.resolveTaskForTesting?.value
    XCTAssertNil(coordinator.session)
    XCTAssertEqual(coordinator.failure?.message, PlaybackServerPool.CatalogChange.superseded.errorDescription)
    XCTAssertTrue(playbackTokens("/PlaybackInfo").isEmpty)
    // 重算完成只更新按钮。用户再按一次才播新服的文件。
    coordinator.failure = nil
    try await waitUntil { Self.judgedServerFileID(model, server: name) == "new-file" }
    XCTAssertNil(coordinator.session)
    model.playFromHeader(try XCTUnwrap(model.inAppPlaybackTarget))
    await coordinator.resolveTaskForTesting?.value
    XCTAssertEqual(coordinator.session?.item.id, "new-file")
    XCTAssertEqual(playbackTokens("/PlaybackInfo"), ["new-key"])
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains {
      $0.url.host == Self.nas2 && ($0.url.path.hasSuffix("/Items/e3") || $0.url.path.hasSuffix("/Items/s1"))
    })
    coordinator.endCurrentSession()
  }

  func testJudgedFileAcceptsKeyRotationAtSameDestination() async throws {
    let (model, coordinator) = try await makeUnlistedResume()
    defer { model.cancelForPop() }
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.lan, key: "new-key"))]"
    }
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true)
    model.playFromHeader(try XCTUnwrap(model.inAppPlaybackTarget))
    await coordinator.resolveTaskForTesting?.value
    XCTAssertEqual(coordinator.session?.item.id, "e3")
    XCTAssertEqual(playbackTokens("/PlaybackInfo"), ["new-key"])
    coordinator.endCurrentSession()
  }

  func testMissingJudgedFileRecomputesResumeWithoutAutoPlaying() async throws {
    let (model, coordinator) = try await makeUnlistedResume()
    defer { model.cancelForPop() }
    let fresh = Self.unlistedHalfWatched.replacingOccurrences(of: #""e3""#, with: #""new-file""#)
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e3"] = nil
      $0.items["\(Self.lan)|new-file"] = fresh
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(fresh)
    }
    model.playFromHeader(try XCTUnwrap(model.inAppPlaybackTarget))
    await coordinator.resolveTaskForTesting?.value
    try await waitUntil { Self.judgedServerFileID(model) == "new-file" }
    XCTAssertNil(coordinator.session)
    XCTAssertTrue(playbackTokens("/PlaybackInfo").isEmpty)
  }

  func testJudgedFileRejectsWrongIDWithSameEpisodeFields() async throws {
    let (model, coordinator) = try await makeUnlistedResume()
    defer { model.cancelForPop() }
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e3"] = Self.unlistedHalfWatched.replacingOccurrences(of: #""e3""#, with: #""other""#)
    }
    model.playFromHeader(try XCTUnwrap(model.inAppPlaybackTarget))
    await coordinator.resolveTaskForTesting?.value
    XCTAssertNil(coordinator.session)
    XCTAssertEqual(coordinator.failure?.message, PlaybackCoordinator.seriesFileChangedMessage)
    XCTAssertTrue(playbackTokens("/PlaybackInfo").isEmpty)
    coordinator.endCurrentSession()
  }

  func testJudgedFileUsesDecidedEpisodeWhenBudgetAndCacheAreGone() async throws {
    // 续播点在 e2a，编号确定的副本是 e2b。按文件续播仍沿用这次判断已匹配的集名，不重选副本或补挂队列。
    let file = #"{"Id":"e2a","Name":"服务器集名","Type":"Episode","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":2,"PremiereDate":"2025-09-01T00:00:00Z","RunTimeTicks":72000000000,"UserData":{"PlaybackPositionTicks":18000000000}}"#
    let (model, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true), file,
      Self.watchedEpisode("e2b", episode: 2, tmdb: 12), prewarmTiming: .init(metadataTimeout: .zero)
    ) {
      $0.items["\(Self.lan)|e2a"] = file
      $0.tmdbEpisodes["/api/v1/tmdb/100/1"] =
        #"[{"id":11,"episode_number":1},{"id":12,"episode_number":2,"name":"已匹配的集名","still_path":"/decided.jpg","air_date":"2025-09-01"}]"#
      $0.playbackInfo = Self.playbackInfo()
      $0.transferHistory = "[]"
    }
    defer { model.cancelForPop() }
    try await waitUntil { model.seriesPlayAction != nil }
    XCTAssertEqual(Self.judgedServerFileID(model), "e2a")
    service.sessionScope.tmdbEpisodesCache.invalidateAll()
    let before = Self.seasonListRequests()
    let coordinator = service.sessionScope.playbackCoordinator
    model.playFromHeader(try XCTUnwrap(model.inAppPlaybackTarget))
    await coordinator.resolveTaskForTesting?.value
    let session = try XCTUnwrap(coordinator.session)
    let shown = BaseItemDto.playback(session.playback)
    XCTAssertEqual(session.item.id, "e2a")
    XCTAssertNil(session.episode)
    XCTAssertEqual(shown.name, "已匹配的集名")
    XCTAssertEqual(shown.landscapeImageURL?.lastPathComponent, "decided.jpg")
    XCTAssertEqual(Self.seasonListRequests(), before)
    coordinator.endCurrentSession()
  }

  func testServerFileThatCannotBePlacedIsResumedAtLaunch() async throws {
    // 对不到集列表、没有反证的那份：照现有规则续播它，起播时核对编号没变，照常创建播放会话。
    let (viewModel, coordinator) = try await makeUnlistedResume()
    defer { viewModel.cancelForPop() }
    viewModel.playFromHeader(try XCTUnwrap(viewModel.inAppPlaybackTarget))
    try await waitUntil { coordinator.session != nil || coordinator.failure != nil }
    XCTAssertEqual(coordinator.session?.item.id, "e3")
    coordinator.endCurrentSession()
  }

  func testServerFileWhoseAirDateTurnsContradictoryIsNotResumedAsIs() async throws {
    // 第 2 集另有编号确定的副本（e2b），按钮按续播点在 e2a（只按季号集号对上，日期相符）定下。之后 e2a 的播出日期被改成
    // 和这一集明显对不上，季号集号、编号都没变：起播前和按集起播同一处复核，日期对不上就不原样播；详情页重新判断，
    // 改成按集播第 2 集（从编号确定的那份）。
    let file = #"{"Id":"e2a","Type":"Episode","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":2,"PremiereDate":"2025-09-01T00:00:00Z","RunTimeTicks":72000000000,"UserData":{"PlaybackPositionTicks":18000000000}}"#
    let first = Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true)
    let confirmed = Self.watchedEpisode("e2b", episode: 2, tmdb: 12)
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(first, file, confirmed) {
      $0.items["\(Self.lan)|e2a"] = file
      $0.tmdbEpisodes["/api/v1/tmdb/100/1"] =
        #"[{"id":11,"season_number":1,"episode_number":1},{"id":12,"season_number":1,"episode_number":2,"air_date":"2025-09-01"}]"#
      $0.playbackInfo = Self.playbackInfo()
      $0.transferHistory = "[]"
    }
    defer { viewModel.cancelForPop() }
    try await waitUntil { viewModel.seriesPlayAction != nil }
    XCTAssertEqual(Self.judgedServerFileID(viewModel), "e2a")
    let redated = file.replacingOccurrences(of: "2025-09-01", with: "2025-01-01")
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e2a"] = redated
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes([first, redated, confirmed].joined(separator: ","))
    }
    let coordinator = service.sessionScope.playbackCoordinator
    viewModel.playFromHeader(try XCTUnwrap(viewModel.inAppPlaybackTarget))
    try await waitUntil { coordinator.session != nil || coordinator.failure != nil }
    XCTAssertNil(coordinator.session)
    XCTAssertEqual(coordinator.failure?.message, PlaybackCoordinator.seriesFileChangedMessage)
    try await waitUntil {
      if case .play(.episode)? = viewModel.seriesPlayAction?.action { return true }
      return false
    }
    guard case .play(.episode(let queued, _))? = viewModel.seriesPlayAction?.action else { return }
    XCTAssertEqual(queued.episode.tmdbEpisodeID, 12)
  }

  func testLeavingTheDetailPageStopsDispatchingSeasonListReads() async throws {
    // 10 季、每季都有没编号的文件（集索引要读 10 份集列表，同时读 4 份）：读到第一批时离开详情页，放行这一批后
    // 不再发出后面的季。
    let show = Self.manySeasons(10)
    let files = (1...10).map { number in
      #"{"Id":"e\#(number)","Type":"Episode","SeriesId":"s1","ParentIndexNumber":\#(number),"IndexNumber":1}"#
    }
    let gate = DispatchSemaphore(value: 0)
    defer { for _ in 0..<8 { gate.signal() } }
    let (viewModel, _) = try makeContinueWatchingDetailViewModel(files[0], seasonInfo: show.seasonInfo) {
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(files.joined(separator: ","))
      $0.tmdbEpisodes = show.lists
      $0.transferHistory = "[]"
      $0.tmdbEpisodesGates = Dictionary(uniqueKeysWithValues: (1...4).map { ("/api/v1/tmdb/100/\($0)", gate) })
    }
    try await waitUntil { Set(Self.seasonListRequests()).count >= 4 }
    XCTAssertEqual(Set(Self.seasonListRequests()).count, 4)
    viewModel.cancelForPop()
    for _ in 0..<4 { gate.signal() }
    try await Task.sleep(for: .milliseconds(400))
    XCTAssertEqual(Set(Self.seasonListRequests()).count, 4, "\(Self.seasonListRequests())")
    XCTAssertNil(viewModel.seriesPlayAction)
  }

  func testLeavingTheDetailPageStopsDispatchingSecondaryServerSeasonListReads() async throws {
    // 两台服务器：观看记录在第一台；第二台（集索引走共享缓存）上第 2–11 季都有没编号的文件，它的集索引读第一批 4 份时
    // 离开详情页。没有别的页面在等这份集索引：放行这一批后，不再发出后面的季。
    let backup = "backup.playback-tests.local"
    let show = Self.manySeasons(11)
    let main = Self.watchedEpisode("e1", episode: 1, tmdb: 101)
    let files = (2...11).map { number in
      #"{"Id":"backup-e\#(number)","Type":"Episode","SeriesId":"s1","ParentIndexNumber":\#(number),"IndexNumber":1}"#
    }
    let gate = DispatchSemaphore(value: 0)
    defer { for _ in 0..<8 { gate.signal() } }
    let initial = Set((2...5).map { "/api/v1/tmdb/100/\($0)" })
    let (viewModel, _) = try makeContinueWatchingDetailViewModel(main, seasonInfo: show.seasonInfo) {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.lan)),\(Self.embyServer(name: "backup", host: backup))]"
      $0.providerSearch["\(backup)|tmdb.100"] = Self.series()
      $0.episodes["\(backup)|s1"] = Self.embyEpisodes(files.joined(separator: ","))
      $0.tmdbEpisodes = show.lists
      $0.transferHistory = "[]"
      $0.tmdbEpisodesGates = Dictionary(uniqueKeysWithValues: initial.map { ($0, gate) })
    }
    func secondaryListRequests() -> [String] {
      Self.seasonListRequests().filter { $0 != "/api/v1/tmdb/100/1" }
    }
    try await waitUntil { initial.isSubset(of: Set(secondaryListRequests())) }
    XCTAssertEqual(Set(secondaryListRequests()), initial)
    viewModel.cancelForPop()
    for _ in 0..<4 { gate.signal() }
    try await Task.sleep(for: .milliseconds(800))
    XCTAssertEqual(Set(secondaryListRequests()), initial, "\(secondaryListRequests())")
    XCTAssertNil(viewModel.seriesPlayAction)
  }

  func testEpisodeListRequestAsksEmbyForTheLastPlayedDate() async throws {
    // 同一集重新在看的判断要用最后播放时间：Emby 剧集列表默认不给，读观看记录的那次请求要点名要它，不逐集另发请求。
    let (viewModel, _) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true))
    defer { viewModel.cancelForPop() }
    try await waitUntil { viewModel.seriesPlayAction != nil }
    let reads = PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/Episodes") }
    XCTAssertFalse(reads.isEmpty)
    for read in reads {
      let fields = URLComponents(url: read.url, resolvingAgainstBaseURL: false)?.queryItems?
        .first { $0.name == "Fields" }?.value?.split(separator: ",").map(String.init) ?? []
      XCTAssertTrue(fields.contains("UserDataLastPlayedDate"), "\(read.url)")
    }
    XCTAssertTrue(PlaybackURLProtocol.stub.requests().filter { $0.url.path.contains("/Items/e1") }.isEmpty, "不逐集另读")
  }

  func testServerFileMovedToAnotherSeriesIsNotResumedAsIs() async throws {
    // 按钮定下要续播那份对不到集列表的文件之后，服务器把这个条目归到了另一部剧（季号集号、路径都没变）：
    // 起播前复核认出所属剧变了，不原样播。
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true), Self.unlistedHalfWatched
    ) {
      $0.items["\(Self.lan)|e3"] = Self.unlistedHalfWatched
      $0.playbackInfo = Self.playbackInfo()
      $0.transferHistory = "[]"
    }
    defer { viewModel.cancelForPop() }
    try await waitUntil { viewModel.seriesPlayAction != nil }
    XCTAssertEqual(Self.judgedServerFileID(viewModel), "e3")
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e3"] = Self.unlistedHalfWatched.replacingOccurrences(of: #""SeriesId":"s1""#, with: #""SeriesId":"other""#)
    }
    let coordinator = service.sessionScope.playbackCoordinator
    viewModel.playFromHeader(try XCTUnwrap(viewModel.inAppPlaybackTarget))
    try await waitUntil { coordinator.failure != nil || coordinator.session != nil }
    XCTAssertNil(coordinator.session)
    XCTAssertEqual(coordinator.failure?.message, PlaybackCoordinator.seriesFileChangedMessage)
  }

  func testServerFileRenumberedAfterTheDecisionIsNotPlayedAsIs() async throws {
    // 按钮定下要续播那份对不到集列表的文件之后，它被重新刮削成第 1 季第 2 集、编号 999（和集列表的第 2 集对不上）：
    // 起播时现读到编号变了，不原样播；详情页按新数据重新判断，认出对不上，改成打开第 2 集的面板。
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true), Self.unlistedHalfWatched
    ) {
      $0.items["\(Self.lan)|e3"] = Self.unlistedHalfWatched
      $0.playbackInfo = Self.playbackInfo()
      $0.transferHistory = "[]"
    }
    defer { viewModel.cancelForPop() }
    try await waitUntil { viewModel.seriesPlayAction != nil }
    XCTAssertEqual(Self.judgedServerFileID(viewModel), "e3")
    let renumbered = Self.watchedEpisode("e3", episode: 2, tmdb: 999, position: 1800)
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e3"] = renumbered
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(
        Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true) + "," + renumbered)
    }
    let coordinator = service.sessionScope.playbackCoordinator
    viewModel.playFromHeader(try XCTUnwrap(viewModel.inAppPlaybackTarget))
    try await waitUntil { coordinator.failure != nil || coordinator.session != nil }
    XCTAssertNil(coordinator.session)
    XCTAssertEqual(coordinator.failure?.message, PlaybackCoordinator.seriesFileChangedMessage)
    try await waitUntil { viewModel.seriesPlayAction?.action == .openEpisode }
    XCTAssertEqual(viewModel.episodeRowHint, EpisodeRowHint(season: 1, tmdbEpisodeID: 12, episodeNumber: 2))
  }

  func testRetryIndexReusesTheEpisodeListTheDetailPageJustRead() async throws {
    // 反过来的顺序：这一轮详情页先读到第 1 季（集索引还在等整理记录），集索引随后用同一份，不再读一次。
    let file = #"{"Id":"e1","Type":"Episode","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":1}"#
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(file) {
      $0.tmdbEpisodes["/api/v1/tmdb/100/1"] = "[]"
      $0.transferHistory = "[]"
      $0.items["\(Self.lan)|e1"] = file
      $0.playbackInfo = Self.playbackInfo()
    }
    defer { viewModel.cancelForPop() }
    try await waitUntil { viewModel.seriesPlayAction != nil }
    let gate = DispatchSemaphore(value: 0)
    defer { for _ in 0..<4 { gate.signal() } }
    PlaybackURLProtocol.stub.configure {
      $0.tmdbEpisodes["/api/v1/tmdb/100/1"] = Self.twoEpisodeSeason1
      $0.transferHistoryGate = gate
    }
    let before = PlaybackURLProtocol.stub.requests().count
    let coordinator = service.sessionScope.playbackCoordinator
    viewModel.playFromHeader(try XCTUnwrap(viewModel.inAppPlaybackTarget))
    func listReads() -> Int {
      PlaybackURLProtocol.stub.requests().dropFirst(before).filter { $0.url.path == "/api/v1/tmdb/100/1" }.count
    }
    try await waitUntil { listReads() == 1 }
    try await Task.sleep(for: .milliseconds(150))
    for _ in 0..<4 { gate.signal() }
    try await waitUntil { coordinator.session != nil || coordinator.failure != nil }
    XCTAssertEqual(coordinator.session?.item.id, "e1")
    XCTAssertEqual(listReads(), 1)
    coordinator.endCurrentSession()
  }

  func testRetryRebuildsTheEpisodeIndexFromTheRefreshedEpisodeList() async throws {
    // MoviePilot 一开始读不到第 1 季的集列表（空列表）；恢复后按「播放」重试：集索引也按新的集列表重建，照常起播，
    // 不因为索引仍用缓存里的空列表、说这一季没读全而只打开面板。
    let unnumbered = #"{"Id":"e1","Type":"Episode","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":1}"#
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(unnumbered) {
      $0.tmdbEpisodes["/api/v1/tmdb/100/1"] = "[]"
      $0.transferHistory = "[]"
      $0.items["\(Self.lan)|e1"] = unnumbered
      $0.playbackInfo = Self.playbackInfo()
    }
    defer { viewModel.cancelForPop() }
    try await waitUntil { viewModel.seriesPlayAction != nil }
    guard case .explain? = viewModel.seriesPlayAction?.action else {
      return XCTFail("一开始读不到集列表：\(String(describing: viewModel.seriesPlayAction?.action))")
    }
    // 卡住详情页这次重读的季目录（它读完季目录才读集列表）：集索引先重建完，不能靠详情页刚写进缓存的新列表。
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure {
      $0.tmdbEpisodes["/api/v1/tmdb/100/1"] = Self.twoEpisodeSeason1
      $0.mediaSeasonsGate = gate
    }
    let before = PlaybackURLProtocol.stub.requests().count
    let coordinator = service.sessionScope.playbackCoordinator
    viewModel.playFromHeader(try XCTUnwrap(viewModel.inAppPlaybackTarget))
    try await waitUntil {
      PlaybackURLProtocol.stub.requests().dropFirst(before).contains { $0.url.path == "/api/v1/tmdb/100/1" }
    }
    try await Task.sleep(for: .milliseconds(250))
    gate.signal()
    try await waitUntil { coordinator.session != nil || coordinator.failure != nil }
    XCTAssertEqual(coordinator.session?.item.id, "e1")
    XCTAssertNil(viewModel.episodePanelRequest)
    coordinator.endCurrentSession()
  }

  func testPartialSeasonCatalogIsNotTreatedAsTheWholeSeries() async throws {
    // 详情说有 2 季，MoviePilot 的季目录只给了第 1 季：看完第 1 季最后一集，不当成全剧看完从头播，说明有一季没读到；
    // 这份不完整的季目录也不交给集列表行（它自己补读、显示重试）。
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 12, played: true))
    viewModel.cancelForPop()
    let detail = try JSONDecoder().decode(
      MediaInfo.self, from: Data("""
        {"tmdb_id":100,"source":"themoviedb","media_id":"100","title":"长风渡","type":"电视剧",
        "number_of_seasons":2,"season_info":[{"season_number":1,"episode_count":2}]}
        """.utf8))
    let partial = MediaDetailViewModel(detail: detail, apiService: service)
    defer { partial.cancelForPop() }
    partial.applyFullDetail(detail)
    try await waitUntil { partial.seriesPlayAction != nil }
    guard case .explain? = partial.seriesPlayAction?.action else {
      return XCTFail("不从头播：\(String(describing: partial.seriesPlayAction?.action))")
    }
    XCTAssertNil(partial.episodeSeasons)
  }

  func testAnUnrelatedSlowSeasonDoesNotDelayTheNextEpisode() async throws {
    // 看完第 1 季第 1 集，集列表就能定下一集是第 1 季第 2 集；服务器上接着看的那份在第 20 季，第 20 季的集列表很慢：
    // 不等它，先定下结论。
    let show = Self.manySeasons(30)
    let slow = "/api/v1/tmdb/100/20"
    let gate = DispatchSemaphore(value: 0)
    let (viewModel, _) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 101, played: true),
      Self.watchedEpisode("far", season: 20, episode: 1, tmdb: 2001), seasonInfo: show.seasonInfo
    ) {
      $0.tmdbEpisodes = show.lists
      $0.tmdbEpisodesGates[slow] = gate
    }
    defer {
      gate.signal()
      viewModel.cancelForPop()
    }
    try await waitUntil { viewModel.seriesPlayAction != nil }
    XCTAssertEqual(viewModel.seriesPlayAction?.action, .openEpisode)
    XCTAssertEqual(viewModel.episodeRowHint?.tmdbEpisodeID, 102)
  }

  func testContinueDoesNotResumeAServerFileCarryingAnotherTMDBEpisodeID() async throws {
    // MoviePilot 的第 1 季第 2 集是 TMDB 单集 12；Emby 上标着第 1 季第 2 集、看到一半的文件带的是 999（别的集）。
    // 「继续播放」不能直接续播这份文件，打开第 2 集的面板。
    let (viewModel, _) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 999, position: 1800))
    try await waitUntil { viewModel.seriesPlayAction != nil }
    XCTAssertEqual(viewModel.seriesPlayAction?.action, .openEpisode)
    XCTAssertEqual(viewModel.episodeRowHint, EpisodeRowHint(season: 1, tmdbEpisodeID: 12, episodeNumber: 2))
    viewModel.cancelForPop()
  }

  func testContinueResumesTheEpisodeTheServerFileIDPointsToInAnotherSeason() async throws {
    // Emby 按别的顺序分季：标着第 1 季第 2 集、看到一半的文件带的是默认顺序第 2 季第 2 集（22）的编号。
    // 这份文件就是那一集，接着看它，不按同号映射成第 1 季第 2 集（12）。
    let (viewModel, _) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 22, position: 1800), withSeason2: true)
    try await waitUntil { viewModel.seriesPlayAction != nil }
    guard case .play(.episode(let queued, _))? = viewModel.seriesPlayAction?.action else {
      return XCTFail("按集续播：\(String(describing: viewModel.seriesPlayAction?.action))")
    }
    XCTAssertEqual(queued.episode.tmdbEpisodeID, 22)
    XCTAssertEqual(queued.preferredFile, ServerFileRef(server: "emby", itemID: "e2"), "先试有续播点的这份")
    XCTAssertNotNil(viewModel.seriesPlayAction?.progress)
    XCTAssertEqual(viewModel.episodeRowHint, EpisodeRowHint(season: 2, tmdbEpisodeID: 22, episodeNumber: 2))
    viewModel.cancelForPop()
  }

  func testContinueResumesTheServerFileWhoseIDMayBeInAnUnreadSeason() async throws {
    // 看到一半的那份带的编号（22）不在第 1 季，第 2 季没读到：编号可能就在第 2 季，没有反证。
    // 接着播这份（按钮不写集号），不当成第 1 季第 2 集，也不替用户改播第 1 季第 2 集的另一份。
    let (viewModel, _) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 22, position: 1800),
      Self.watchedEpisode("e2b", episode: 2, tmdb: 12), withSeason2: true, season2Readable: false)
    try await waitUntil { viewModel.seriesPlayAction != nil }
    XCTAssertEqual(Self.judgedServerFileID(viewModel), "e2")
    XCTAssertEqual(viewModel.seriesPlayAction?.accessibilityLabel, "继续播放")
    XCTAssertEqual(viewModel.episodeRowHint, EpisodeRowHint(season: 1))
    viewModel.cancelForPop()
  }

  func testHeaderPlayPressedBeforeWatchProgressLoadsFollowsTheContinueDecision() async throws {
    // 观看进度还没读完时按头部「播放」：不按服务器的观看记录直接播看到一半的那份（编号 999，不是第 2 集），
    // 先显示正在准备播放，读完按结论打开第 2 集的面板。
    let gate = DispatchSemaphore(value: 0)
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 999, position: 1800)
    ) {
      $0.episodesGates[Self.lan] = gate
      $0.items["\(Self.lan)|e2"] = Self.watchedEpisode("e2", episode: 2, tmdb: 999, position: 1800)
      $0.playbackInfo = Self.playbackInfo()
    }
    try await waitUntil { viewModel.inAppPlaybackTarget != nil }
    XCTAssertNil(viewModel.seriesPlayAction, "观看进度还没读完")
    let coordinator = service.sessionScope.playbackCoordinator
    viewModel.playFromHeader(try XCTUnwrap(viewModel.inAppPlaybackTarget))
    XCTAssertTrue(coordinator.isResolving, "先显示正在准备播放")

    for _ in 0..<20 { gate.signal() }
    try await waitUntil { viewModel.episodePanelRequest != nil }
    XCTAssertEqual(viewModel.episodePanelRequest?.hint, EpisodeRowHint(season: 1, tmdbEpisodeID: 12, episodeNumber: 2))
    try await waitUntil { !coordinator.isBusy }
    XCTAssertNil(coordinator.session, "不播编号对不上的那份")
    viewModel.cancelForPop()
  }

  func testHeaderPlayPressedWhileWatchProgressRereadsWaitsForTheNewDecision() async throws {
    // 上次读到的是「没看过」（整剧播放）。在 Emby App 里看了一部分编号 999 的那份再回来，重读还没完时按「播放」：
    // 不按上次的结论整剧播放（那会直接续播 999 那份），等这次读完，按结论打开第 2 集的面板。
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11),
      Self.watchedEpisode("e2", episode: 2, tmdb: 999)
    ) {
      $0.items["\(Self.lan)|e2"] = Self.watchedEpisode("e2", episode: 2, tmdb: 999, position: 1800)
      $0.playbackInfo = Self.playbackInfo()
    }
    try await waitUntil { viewModel.seriesPlayAction != nil }
    XCTAssertEqual(viewModel.seriesPlayAction?.title, "播放", "没看过：从第 1 集按集播放")
    XCTAssertTrue(viewModel.isPlayLabelReady)

    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure {
      $0.episodesGates[Self.lan] = gate
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(
        Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
        Self.watchedEpisode("e2", episode: 2, tmdb: 999, position: 1800))
    }
    let coordinator = service.sessionScope.playbackCoordinator
    let reads = PlaybackURLProtocol.stub.requests().count
    coordinator.noteEnteredBackground()
    coordinator.refreshWatchStateAfterReturningToForeground()
    try await waitUntil { PlaybackURLProtocol.stub.requests().count > reads }
    XCTAssertEqual(viewModel.seriesPlayAction?.title, "播放", "重读还没完，按钮还是上一次的")
    XCTAssertTrue(viewModel.isPlayLabelReady, "重读期间按钮照常显示上次的文字，不退回只有图标")
    viewModel.playFromHeader(try XCTUnwrap(viewModel.inAppPlaybackTarget))
    XCTAssertTrue(coordinator.isResolving, "等这次读完")

    for _ in 0..<20 { gate.signal() }
    try await waitUntil { viewModel.episodePanelRequest != nil }
    XCTAssertEqual(viewModel.episodePanelRequest?.hint, EpisodeRowHint(season: 1, tmdbEpisodeID: 12, episodeNumber: 2))
    try await waitUntil { !coordinator.isBusy }
    XCTAssertNil(coordinator.session, "不播编号对不上的那份")
    viewModel.cancelForPop()
  }

  func testHeaderPlayLabelWaitsForTheFirstWatchProgressRead() async throws {
    // 找到播放目标时观看进度还没读完：按钮先只有图标，读完一次写上集号和进度条，中间不先写「播放」。
    let gate = DispatchSemaphore(value: 0)
    let (viewModel, _) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11),
      Self.watchedEpisode("e2", episode: 2, tmdb: 12)
    ) {
      $0.episodesGates[Self.lan] = gate
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(
        Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
        Self.watchedEpisode("e2", episode: 2, tmdb: 12, position: 1800))
    }
    try await waitUntil { viewModel.inAppPlaybackTarget != nil }
    XCTAssertFalse(viewModel.isPlayLabelReady)
    XCTAssertNil(
      MediaDetailView.heroPlayLabel(
        isReady: viewModel.isPlayLabelReady, seriesAction: viewModel.seriesPlayAction, movieProgress: viewModel.movieProgress))

    for _ in 0..<20 { gate.signal() }
    try await waitUntil { viewModel.isPlayLabelReady }
    XCTAssertNotNil(viewModel.seriesPlayAction, "写上文字时结论已经定下，不会再从「播放」改成集号")
    viewModel.cancelForPop()
  }

  // MARK: 「继续播放」对到集列表的每种情况（见 `MediaDetailViewModel.ServerFilePlacement`）

  func testContinueResumesAServerFileWhoseIDMatchesNoEpisodeWithoutAnEpisodeNumber() async throws {
    // 看到一半的「第 1 季第 20 集」带的编号（999）MoviePilot 哪一季都没有，第 1 季又只有 2 集：对不到任何一集，
    // 但也没有反证（TMDB 集列表可能还没更新到）。接着播这份，按钮不写集号，不以集列表里某一集的名义播。
    let (viewModel, _) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e20", episode: 20, tmdb: 999, position: 1800))
    try await waitUntil { viewModel.seriesPlayAction != nil }
    XCTAssertEqual(Self.judgedServerFileID(viewModel), "e20")
    XCTAssertEqual(viewModel.seriesPlayAction?.title, "继续播放")
    XCTAssertEqual(viewModel.seriesPlayAction?.accessibilityLabel, "继续播放")
    XCTAssertEqual(viewModel.seriesPlayAction?.progress ?? 0, 0.25, accuracy: 0.001)
    XCTAssertEqual(viewModel.episodeRowHint, EpisodeRowHint(season: 1), "集列表不指向哪一集")
    viewModel.cancelForPop()
  }

  func testContinueResumesAServerFileWhoseIDMayBeInAnUnreadSeason() async throws {
    // 同上，但第 2 季没读到：编号可能在那一季，同样没有反证，接着播这份。
    let (viewModel, _) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e20", episode: 20, tmdb: 999, position: 1800), withSeason2: true, season2Readable: false)
    try await waitUntil { viewModel.seriesPlayAction != nil }
    XCTAssertEqual(Self.judgedServerFileID(viewModel), "e20")
    viewModel.cancelForPop()
  }

  func testContinueExplainsWhenTheWatchedEpisodeMatchesNoEpisodeAndNothingFollows() async throws {
    // 看完的「第 1 季第 20 集」对不到集列表，服务器上也没有接着看的那份：没法确定下一集，说明原因，不从头。
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e20", episode: 20, tmdb: 999, played: true))
    try await waitUntil { viewModel.seriesPlayAction != nil }
    guard case .explain(let message)? = viewModel.seriesPlayAction?.action else {
      return XCTFail("说明原因：\(String(describing: viewModel.seriesPlayAction?.action))")
    }
    XCTAssertTrue(message.contains("看完的那一集对不上集列表"), message)

    // 按下时不用缓存重读一次（情况可能变了），仍对不上就照样说明。
    let coordinator = service.sessionScope.playbackCoordinator
    viewModel.playFromHeader(try XCTUnwrap(viewModel.inAppPlaybackTarget))
    try await waitUntil { coordinator.notice != nil }
    XCTAssertEqual(coordinator.notice?.message, message)
    try await waitUntil { !coordinator.isBusy }
    XCTAssertNil(coordinator.session)
    viewModel.cancelForPop()
  }

  func testContinueResumesAnUnnumberedServerFileWhoseEpisodeIsNotInTheListYet() async throws {
    // 没有单集编号、集号也不在集列表里（TMDB 还没更新到刚播出的一集）：没有反证，接着播这份，不打断观看。
    let (viewModel, _) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      #"{"Id":"e3","Type":"Episode","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":3,"RunTimeTicks":\#(Self.twoHours),"UserData":{"PlaybackPositionTicks":18000000000}}"#)
    try await waitUntil { viewModel.seriesPlayAction != nil }
    XCTAssertEqual(Self.judgedServerFileID(viewModel), "e3")
    viewModel.cancelForPop()
  }

  func testContinueResumesTheServerFileWhenTheEpisodeListCannotBeRead() async throws {
    // MoviePilot 的集列表读不到：没法核对、也没有反证，接着播这份。
    let (viewModel, _) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 12, position: 1800)
    ) { $0.tmdbEpisodes = [:] }
    try await waitUntil { viewModel.seriesPlayAction != nil }
    XCTAssertEqual(Self.judgedServerFileID(viewModel), "e2")
    viewModel.cancelForPop()
  }

  func testContinuePlaysTheNextServerFileWhenTheEpisodeListCannotBeRead() async throws {
    // 同上，看完第 1 集、服务器上接着看的是第 2 集：没有反证，播第 2 集（按钮不写集号）。
    let (viewModel, _) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 12)
    ) { $0.tmdbEpisodes = [:] }
    try await waitUntil { viewModel.seriesPlayAction != nil }
    XCTAssertEqual(Self.judgedServerFileID(viewModel), "e2")
    XCTAssertEqual(viewModel.seriesPlayAction?.title, "播放")
    viewModel.cancelForPop()
  }

  func testContinuePlaysANewServerEpisodeTheListDoesNotHaveYet() async throws {
    // 集列表只有第 1、2 集，第 2 集看完了；Emby 上第 3 集刚入库、TMDB 还没更新到：播第 3 集，不从第 1 集重来。
    let (viewModel, _) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 12, played: true),
      #"{"Id":"e3","Type":"Episode","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":3,"RunTimeTicks":\#(Self.twoHours),"UserData":{"Played":false,"PlaybackPositionTicks":0}}"#)
    try await waitUntil { viewModel.seriesPlayAction != nil }
    XCTAssertEqual(Self.judgedServerFileID(viewModel), "e3")
    XCTAssertEqual(viewModel.seriesPlayAction?.title, "播放")
    viewModel.cancelForPop()
  }

  func testContinuePublishesTheSeasonCatalogItDecidedWith() async throws {
    // 详情缓存里只有第 1 季，MoviePilot 已经有第 2 季：看完第 1 季，下一集第 2 季第 1 集服务器上没有，打开它的面板。
    // 集列表行要能显示第 2 季：发布「继续播放」用的季目录，里面有第 2 季。
    let (viewModel, _) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 12, played: true),
      seasonInfo: #"[{"season_number":1,"episode_count":2}]"#
    ) {
      $0.mediaSeasons = #"[{"season_number":1,"episode_count":2},{"season_number":2,"episode_count":2}]"#
      $0.tmdbEpisodes["/api/v1/tmdb/100/2"] = Self.twoEpisodeSeason2
    }
    try await waitUntil { viewModel.seriesPlayAction != nil }
    XCTAssertEqual(viewModel.seriesPlayAction?.action, .openEpisode)
    XCTAssertEqual(viewModel.episodeRowHint, EpisodeRowHint(season: 2, tmdbEpisodeID: 21, episodeNumber: 1))
    XCTAssertEqual(viewModel.episodeSeasons?.compactMap(\.season_number), [1, 2])
    viewModel.cancelForPop()
  }

  func testHeaderPlayRetriesAnExplainedDecisionWithFreshLists() async throws {
    // 集列表读不到、服务器上也没有接着看的那份：说明原因。之后集列表能读了，再按「播放」不只重复上次的说明：
    // 不用缓存重读（空列表也会被缓存），按新结论从第 1 集开始播。
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 12, played: true)
    ) {
      $0.tmdbEpisodes = ["/api/v1/tmdb/100/1": "[]"]
      $0.items["\(Self.lan)|e1"] = Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true)
      $0.playbackInfo = Self.playbackInfo()
    }
    try await waitUntil { viewModel.seriesPlayAction != nil }
    guard case .explain? = viewModel.seriesPlayAction?.action else {
      return XCTFail("说明原因：\(String(describing: viewModel.seriesPlayAction?.action))")
    }
    PlaybackURLProtocol.stub.configure { $0.tmdbEpisodes["/api/v1/tmdb/100/1"] = Self.twoEpisodeSeason1 }
    let coordinator = service.sessionScope.playbackCoordinator
    viewModel.playFromHeader(try XCTUnwrap(viewModel.inAppPlaybackTarget))
    try await waitUntil { coordinator.session != nil || coordinator.notice != nil || coordinator.failure != nil }
    XCTAssertNil(coordinator.notice, "不重复上次的说明")
    XCTAssertEqual(coordinator.session?.item.id, "e1")
    coordinator.endCurrentSession()
    viewModel.cancelForPop()
  }

  /// 「继续播放」按服务器上的哪一份播（带着判断时读到的这份，起播时核对编号，见 `PlaybackTarget.seriesFile`）；
  /// 不是按服务器上的一份播时为 nil。
  private static func judgedServerFileID(_ viewModel: MediaDetailViewModel, server expected: String = "emby") -> String? {
    guard case .play(.seriesFile(let server, let judgement, let tmdbID, _, _))? = viewModel.seriesPlayAction?.action,
      server == expected, tmdbID == 100
    else { return nil }
    return judgement.file?.id
  }

  /// 一部 `count` 季的剧：每季两集，第 n 季第 k 集是 TMDB n*100+k。
  private static func manySeasons(_ count: Int) -> (seasonInfo: String, lists: [String: String]) {
    let info = (1...count).map { #"{"season_number":\#($0),"episode_count":2}"# }.joined(separator: ",")
    var lists: [String: String] = [:]
    for season in 1...count {
      lists["/api/v1/tmdb/100/\(season)"] =
        "[" + (1...2).map { #"{"id":\#(season * 100 + $0),"season_number":\#(season),"episode_number":\#($0)}"# }
        .joined(separator: ",") + "]"
    }
    return ("[\(info)]", lists)
  }

  private static func seasonListRequests() -> [String] {
    PlaybackURLProtocol.stub.requests().map(\.url.path).filter { $0.hasPrefix("/api/v1/tmdb/100/") }
  }

  func testContinueReadsOnlyTheSeasonsItNeeds() async throws {
    // 30 季的剧，接着看第 12 季第 1 集到一半：只读第 12 季的集列表，不等其他 29 季。
    let show = Self.manySeasons(30)
    let (viewModel, _) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e", season: 12, episode: 1, tmdb: 1201, position: 1800), seasonInfo: show.seasonInfo
    ) { $0.tmdbEpisodes = show.lists }
    try await waitUntil { viewModel.seriesPlayAction != nil }
    guard case .play(.episode(let queued, _))? = viewModel.seriesPlayAction?.action else {
      return XCTFail("接着看第 12 季第 1 集：\(String(describing: viewModel.seriesPlayAction?.action))")
    }
    XCTAssertEqual(queued.episode.tmdbEpisodeID, 1201)
    XCTAssertEqual(Set(Self.seasonListRequests()), ["/api/v1/tmdb/100/12"])
    viewModel.cancelForPop()
  }

  func testContinueDoesNotReadSeasonsForAServerFileTheDecisionIgnores() async throws {
    // 30 季的剧，看完第 1 季第 1 集，集列表的下一集是第 1 季第 2 集；Emby 上接着看的那份标着第 1 季第 2 集，
    // 单集编号却是第 25 季第 1 集。以集列表为准：只读先读的第 1、2 季，不为服务器上那份去找第 25 季。
    let show = Self.manySeasons(30)
    let (viewModel, _) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 101, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 2501), seasonInfo: show.seasonInfo
    ) { $0.tmdbEpisodes = show.lists }
    try await waitUntil { viewModel.seriesPlayAction != nil }
    XCTAssertEqual(viewModel.episodeRowHint?.season, 1)
    XCTAssertEqual(viewModel.episodeRowHint?.tmdbEpisodeID, 102)
    XCTAssertEqual(Set(Self.seasonListRequests()), ["/api/v1/tmdb/100/1", "/api/v1/tmdb/100/2"])
    viewModel.cancelForPop()
  }

  func testContinueStopsReadingSeasonListsAtTheLimit() async throws {
    // 100 季的剧，接着看到一半的那份带的单集编号哪一季都没有（要找遍所有季才知道）：最多读上限那么多季，
    // 剩下的当成没读到，照常续播这份（没有反证），不一下子读 100 季。
    let show = Self.manySeasons(100)
    let (viewModel, _) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e", season: 50, episode: 1, tmdb: 999_999, position: 1800), seasonInfo: show.seasonInfo
    ) { $0.tmdbEpisodes = show.lists }
    try await waitUntil { viewModel.seriesPlayAction != nil }
    guard let itemID = Self.judgedServerFileID(viewModel) else {
      return XCTFail("照常续播这份：\(String(describing: viewModel.seriesPlayAction?.action))")
    }
    XCTAssertEqual(itemID, "e")
    let reads = Self.seasonListRequests()
    XCTAssertEqual(reads.count, MediaDetailViewModel.continuationSeasonReadLimit, "\(reads)")
    // 离第 50 季近的先读。
    XCTAssertTrue(reads.contains("/api/v1/tmdb/100/50") && reads.contains("/api/v1/tmdb/100/45"), "\(reads)")
    XCTAssertFalse(reads.contains("/api/v1/tmdb/100/1"), "\(reads)")
    viewModel.cancelForPop()
  }

  func testContinueDoesNotWaitForASeasonThatHasNoEpisodesYet() async throws {
    // TMDB 已公布第 2 季、但还一集都没有（episode_count 为 0，集列表本来就是空的）：看完第 1 季不当成第 2 季没读到，
    // 按全看完从头播。
    let (viewModel, _) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 12, played: true),
      seasonInfo: #"[{"season_number":1,"episode_count":2},{"season_number":2,"episode_count":0}]"#)
    try await waitUntil { viewModel.seriesPlayAction != nil }
    guard case .play(.episode(let queued, _))? = viewModel.seriesPlayAction?.action else {
      return XCTFail("从头播第 1 集：\(String(describing: viewModel.seriesPlayAction?.action))")
    }
    XCTAssertEqual(queued.episode.tmdbEpisodeID, 11)
    XCTAssertEqual(viewModel.seriesPlayAction?.title, "播放")
    viewModel.cancelForPop()
  }

  func testContinueIsRecomputedWhenBackgroundVerificationChangesTheEpisodeIndex() async throws {
    // 起播后台核对完（集对应可能变了）：集卡片会跟着变，「继续播放」也重读重算，不停在旧结论上。
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 12, position: 1800), withSeason2: true)
    try await waitUntil { viewModel.seriesPlayAction?.progress != nil }
    PlaybackURLProtocol.stub.configure {
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(
        Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
        Self.watchedEpisode("e2", episode: 2, tmdb: 12, played: true))
    }
    service.sessionScope.playbackCoordinator.evidenceChanged(100)
    try await waitUntil { viewModel.seriesPlayAction?.action == .openEpisode }
    XCTAssertEqual(viewModel.episodeRowHint, EpisodeRowHint(season: 2, tmdbEpisodeID: 21, episodeNumber: 1))
    viewModel.cancelForPop()
  }

  func testContinueIsRecomputedWhenTheEpisodeRowForcesARecheck() async throws {
    // 集列表行按了重试（强制重读集索引）：「继续播放」也按新的集索引重算，头部和卡片不各说各的。
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 12, position: 1800), withSeason2: true)
    try await waitUntil { viewModel.seriesPlayAction?.progress != nil }
    PlaybackURLProtocol.stub.configure {
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(
        Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
        Self.watchedEpisode("e2", episode: 2, tmdb: 12, played: true))
    }
    let context = try XCTUnwrap(
      viewModel.episodePlayback?.context(media: viewModel.detail, episodeGroup: nil, seasons: [1, 2]))
    _ = await service.sessionScope.playbackCoordinator.episodeAvailability(
      for: [], context: context, forceRefresh: true)
    try await waitUntil { viewModel.seriesPlayAction?.action == .openEpisode }
    viewModel.cancelForPop()
  }

  func testIndexRefreshesDuringAReadDoNotRestartItAndRereadOnceAfterwards() async throws {
    // 试看等入库时每隔几秒强制重读集索引，每次都会通知详情页。读取途中来的通知不打断这次读取，读完再补读一次；
    // 每次都取消重来的话，通知比读取勤时「继续播放」一直算不完。
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 12, position: 1800), withSeason2: true)
    try await waitUntil { viewModel.seriesPlayAction?.progress != nil }
    let coordinator = service.sessionScope.playbackCoordinator
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure { $0.episodesGates[Self.lan] = gate }
    let reads = PlaybackURLProtocol.stub.requests().count
    let loads = viewModel.seriesProgressLoadCountForTesting
    coordinator.evidenceChanged(100)
    try await waitUntil { PlaybackURLProtocol.stub.requests().count > reads }
    XCTAssertEqual(viewModel.seriesProgressLoadCountForTesting, loads + 1)

    coordinator.episodeIndexRefreshes.send(100)
    coordinator.episodeIndexRefreshes.send(100)
    XCTAssertEqual(viewModel.seriesProgressLoadCountForTesting, loads + 1, "读取途中的通知不重新开始读取")

    // 第一次读取放行，补读卡在新的闸门上：补读期间头部「播放」直接按刚读完的结论做，不跟着补读等。
    let trailingGate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure { $0.episodesGates[Self.lan] = trailingGate }
    for _ in 0..<20 { gate.signal() }
    try await waitUntil { viewModel.seriesProgressLoadCountForTesting == loads + 2 }
    XCTAssertTrue(viewModel.isSeriesProgressDecidedForTesting, "补读期间刚读完的结论仍然有效")
    XCTAssertNotNil(viewModel.seriesPlayAction?.progress)

    PlaybackURLProtocol.stub.configure { $0.episodesGates[Self.lan] = nil }
    for _ in 0..<20 { trailingGate.signal() }
    try await waitUntil { viewModel.seriesPlayAction?.progress != nil && viewModel.isPlayLabelReady }
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(viewModel.seriesProgressLoadCountForTesting, loads + 2, "两次通知只补读一次")
    viewModel.cancelForPop()
  }

  func testIndexRefreshWhileIdleKeepsTheDecisionForTheHeaderPlay() async throws {
    // 没有在读时来了集索引通知：马上重算，但头部「播放」照样按刚读完的结论做，不必每隔几秒就重新等一次。
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 12, position: 1800), withSeason2: true)
    try await waitUntil { viewModel.isPlayLabelReady && viewModel.isSeriesProgressDecidedForTesting }
    let loads = viewModel.seriesProgressLoadCountForTesting
    service.sessionScope.playbackCoordinator.episodeIndexRefreshes.send(100)
    XCTAssertEqual(viewModel.seriesProgressLoadCountForTesting, loads + 1, "马上重算")
    XCTAssertTrue(viewModel.isSeriesProgressDecidedForTesting, "刚读完的结论仍然有效")
    viewModel.cancelForPop()
  }

  func testHeaderPlayGivesUpWhenReadsKeepFailingWhileIndexRefreshesKeepComing() async throws {
    // 观看进度一直读不到，试看等入库的集索引通知又一直来：补读也算重试，读两次还不行就说明原因，不能一直等。
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 999, position: 1800)
    ) {
      $0.episodesStatus["\(Self.lan)|s1"] = 500
      $0.items["\(Self.lan)|e2"] = Self.watchedEpisode("e2", episode: 2, tmdb: 999, position: 1800)
      $0.playbackInfo = Self.playbackInfo()
    }
    try await waitUntil { viewModel.inAppPlaybackTarget != nil && viewModel.isPlayLabelReady }
    let coordinator = service.sessionScope.playbackCoordinator
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure { $0.episodesGates[Self.lan] = gate }
    defer {
      PlaybackURLProtocol.stub.configure { $0.episodesGates[Self.lan] = nil }
      for _ in 0..<20 { gate.signal() }
    }
    let reads = { PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/Episodes") }.count }
    var seen = reads()
    viewModel.playFromHeader(try XCTUnwrap(viewModel.inAppPlaybackTarget))
    // 每次读取都卡在闸门上，趁它在读时来一次通知，再放行（读到 500）。
    for _ in 0..<6 {
      try await waitUntil { reads() > seen || coordinator.failure != nil }
      if coordinator.failure != nil { break }
      seen = reads()
      coordinator.episodeIndexRefreshes.send(100)
      gate.signal()
    }
    try await waitUntil { coordinator.failure != nil }
    XCTAssertTrue(coordinator.failure?.message.contains("读不到这部剧在媒体服务器上的观看记录") == true)
    XCTAssertNil(coordinator.session)
    viewModel.cancelForPop()
  }

  func testReadStartedBeforePlaybackEndsDoesNotWriteBackTheOldDecision() async throws {
    // 播放器关闭前开始的那次读取晚到：读到的是写回之前的观看记录，不能把结论写回来，等写回发完后的重读。
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 12, position: 1800), withSeason2: true)
    try await waitUntil { viewModel.seriesPlayAction?.progress != nil }
    let coordinator = service.sessionScope.playbackCoordinator
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure {
      $0.episodesGates[Self.lan] = gate
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(
        Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
        Self.watchedEpisode("e2", episode: 2, tmdb: 12, played: true))
    }
    let reads = PlaybackURLProtocol.stub.requests().count
    coordinator.evidenceChanged(100)
    try await waitUntil { PlaybackURLProtocol.stub.requests().count > reads }
    let change = WatchStateChange(tmdbID: 100, itemIDs: ["e2", "s1"])
    coordinator.watchStateChanging.send(change)
    for _ in 0..<20 { gate.signal() }
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertNotNil(viewModel.seriesPlayAction?.progress, "晚到的那次读取不写回")

    PlaybackURLProtocol.stub.configure { $0.episodesGates[Self.lan] = nil }
    coordinator.watchStateUpdates.send(change)
    try await waitUntil { viewModel.seriesPlayAction?.action == .openEpisode }
    viewModel.cancelForPop()
  }

  // MARK: 头部「播放」只按这一次读出的结论做

  func testHeaderPlayPressedWhileRereadingIgnoresTheOldContinueAction() async throws {
    // 上次的结论是续播第 1 季第 2 集。在 Emby App 里看完它再回来，重读还没完时按「播放」：不按旧结论播第 2 集，
    // 等这次读完：下一集第 2 季第 1 集服务器上没有，打开它的面板。
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 12, position: 1800), withSeason2: true
    ) {
      $0.items["\(Self.lan)|e2"] = Self.watchedEpisode("e2", episode: 2, tmdb: 12, played: true)
      $0.playbackInfo = Self.playbackInfo()
    }
    try await waitUntil { viewModel.seriesPlayAction?.progress != nil }

    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure {
      $0.episodesGates[Self.lan] = gate
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(
        Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
        Self.watchedEpisode("e2", episode: 2, tmdb: 12, played: true))
    }
    let coordinator = service.sessionScope.playbackCoordinator
    let reads = PlaybackURLProtocol.stub.requests().count
    coordinator.noteEnteredBackground()
    coordinator.refreshWatchStateAfterReturningToForeground()
    try await waitUntil { PlaybackURLProtocol.stub.requests().count > reads }
    XCTAssertNotNil(viewModel.seriesPlayAction?.progress, "重读还没完，按钮还是上一次的")
    viewModel.playFromHeader(try XCTUnwrap(viewModel.inAppPlaybackTarget))
    XCTAssertTrue(coordinator.isResolving, "等这次读完")

    for _ in 0..<20 { gate.signal() }
    try await waitUntil { viewModel.episodePanelRequest != nil }
    XCTAssertEqual(viewModel.episodePanelRequest?.hint, EpisodeRowHint(season: 2, tmdbEpisodeID: 21, episodeNumber: 1))
    try await waitUntil { !coordinator.isBusy }
    XCTAssertNil(coordinator.session, "不按旧结论重播看完的第 2 集")
    viewModel.cancelForPop()
  }

  func testHeaderPlayWaitingForTheDecisionStopsWhenThePageIsPopped() async throws {
    // 等结论时页面被外部导航（Top Shelf）弹出：不在出栈的页面上重读，也不起播、不报错。
    let gate = DispatchSemaphore(value: 0)
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 12, position: 1800)
    ) {
      $0.episodesGates[Self.lan] = gate
      $0.items["\(Self.lan)|e2"] = Self.watchedEpisode("e2", episode: 2, tmdb: 12, position: 1800)
      $0.playbackInfo = Self.playbackInfo()
    }
    try await waitUntil { viewModel.inAppPlaybackTarget != nil }
    let coordinator = service.sessionScope.playbackCoordinator
    let episodeReads = { PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/Episodes") }.count }
    // 详情页加载时那次观看进度读取要经过几次 await 才发到服务器：等它到达（被闸门挡住）再按播放、弹出页面，
    // 否则它在慢机器上晚于快照才记上，会被误算成出栈后的重读。
    try await waitUntil { episodeReads() > 0 }
    viewModel.playFromHeader(try XCTUnwrap(viewModel.inAppPlaybackTarget))
    XCTAssertTrue(coordinator.isResolving)
    viewModel.cancelForPop()
    let reads = episodeReads()
    for _ in 0..<20 { gate.signal() }
    try await waitUntil { !coordinator.isBusy }
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(episodeReads(), reads, "不再重读")
    XCTAssertNil(coordinator.session)
    XCTAssertNil(coordinator.failure)
  }

  func testHeaderPlayDoesNotFallBackToTheWholeSeriesWhenWatchProgressCannotBeRead() async throws {
    // 观看进度读了两次都读不到：不整剧播放（那会按服务器的观看记录直接播、不核对单集），说明原因。
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 999, position: 1800)
    ) {
      $0.episodesStatus["\(Self.lan)|s1"] = 500
      $0.items["\(Self.lan)|e2"] = Self.watchedEpisode("e2", episode: 2, tmdb: 999, position: 1800)
      $0.playbackInfo = Self.playbackInfo()
    }
    try await waitUntil { viewModel.inAppPlaybackTarget != nil }
    let coordinator = service.sessionScope.playbackCoordinator
    viewModel.playFromHeader(try XCTUnwrap(viewModel.inAppPlaybackTarget))
    try await waitUntil { coordinator.failure != nil }
    XCTAssertTrue(coordinator.failure?.message.contains("读不到这部剧在媒体服务器上的观看记录") == true)
    XCTAssertFalse(coordinator.isBusy)
    XCTAssertNil(coordinator.session)
    viewModel.cancelForPop()
  }

  func testHeaderPlayPressedBeforeWatchProgressLoadsStartsTheDecidedEpisode() async throws {
    // 同上，读完的结论是按集续播第 2 集：等到结论后直接起播，播的是有续播点的那份。
    let gate = DispatchSemaphore(value: 0)
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 12, position: 1800)
    ) {
      $0.episodesGates[Self.lan] = gate
      $0.items["\(Self.lan)|e2"] = Self.watchedEpisode("e2", episode: 2, tmdb: 12, position: 1800)
      $0.playbackInfo = Self.playbackInfo()
    }
    try await waitUntil { viewModel.inAppPlaybackTarget != nil }
    let coordinator = service.sessionScope.playbackCoordinator
    viewModel.playFromHeader(try XCTUnwrap(viewModel.inAppPlaybackTarget))
    XCTAssertTrue(coordinator.isResolving)

    for _ in 0..<20 { gate.signal() }
    try await waitUntil { coordinator.session != nil }
    XCTAssertEqual(coordinator.session?.item.id, "e2")
    XCTAssertEqual(coordinator.session?.episode?.episode.tmdbEpisodeID, 12, "按集起播，能接着播下一集")
    coordinator.endCurrentSession()
    viewModel.cancelForPop()
  }

  func testContinuePlaysTheMatchedEpisodeFromItsOwnCopyWhenTheResumedFileIsAnotherEpisode() async throws {
    // 看到一半的那份带的编号（999）MoviePilot 哪一季都没有；同号的第 2 集（12）在另一份文件上确定能播：播第 2 集，
    // 不先试编号对不上的那份（试不到还会重建集索引），按钮也不显示它的进度。
    let (viewModel, _) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 999, position: 1800),
      Self.watchedEpisode("e2b", episode: 2, tmdb: 12))
    try await waitUntil { viewModel.seriesPlayAction != nil }
    guard case .play(.episode(let queued, _))? = viewModel.seriesPlayAction?.action else {
      return XCTFail("按集播放第 2 集：\(String(describing: viewModel.seriesPlayAction?.action))")
    }
    XCTAssertEqual(queued.episode.tmdbEpisodeID, 12)
    XCTAssertNil(queued.preferredFile)
    XCTAssertNil(viewModel.seriesPlayAction?.progress)
    XCTAssertEqual(viewModel.seriesPlayAction?.accessibilityLabel, "播放 第 1 季第 2 集")
    viewModel.cancelForPop()
  }

  func testDetailPageRereadsWatchProgressAfterReturningFromAnotherApp() async throws {
    // 在详情页打开 Emby App 看了一部分第 2 集，回来时「继续播放」和集索引里的进度要跟着变。
    let (viewModel, service) = try makeContinueWatchingDetailViewModel(
      Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
      Self.watchedEpisode("e2", episode: 2, tmdb: 12))
    try await waitUntil { viewModel.seriesPlayAction != nil }
    let coordinator = service.sessionScope.playbackCoordinator
    let context = try XCTUnwrap(
      viewModel.episodePlayback?.context(media: viewModel.detail, episodeGroup: nil, seasons: [1]))
    let episodes = MoviePilotEpisode.list(
      try JSONDecoder().decode([TmdbEpisode].self, from: Data(Self.twoEpisodeSeason1.utf8)), season: 1)
    func cardProgress() async -> Double?? {
      await coordinator.episodePlaybackLookup(for: episodes, context: context)?.watchProgress.last
    }
    if case .play(.episode)? = viewModel.seriesPlayAction?.action {} else {
      XCTFail("看完第 1 集，按集播放第 2 集：\(String(describing: viewModel.seriesPlayAction?.action))")
    }
    XCTAssertNil(viewModel.seriesPlayAction?.progress)
    // 集卡片读过一次（集索引进了缓存；「继续播放」用的那份只在它自己的判断里用，不进缓存）。
    _ = await cardProgress()

    PlaybackURLProtocol.stub.configure {
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(
        Self.watchedEpisode("e1", episode: 1, tmdb: 11, played: true),
        Self.watchedEpisode("e2", episode: 2, tmdb: 12, position: 1800))
    }
    let cached = await cardProgress()
    XCTAssertEqual(cached, .some(nil), "集索引还在缓存里，第 2 集卡片仍是读到的旧进度")
    // 只是短暂不活跃（没进后台）不重读。
    coordinator.refreshWatchStateAfterReturningToForeground()
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertNil(viewModel.seriesPlayAction?.progress)

    coordinator.noteEnteredBackground()
    coordinator.refreshWatchStateAfterReturningToForeground()
    try await waitUntil { viewModel.seriesPlayAction?.progress != nil }
    XCTAssertEqual(viewModel.seriesPlayAction?.accessibilityLabel.hasPrefix("继续播放"), true)
    let refreshed = await cardProgress()
    XCTAssertNotNil(refreshed ?? nil, "集索引已作废，第 2 集卡片拿到新的进度")
    viewModel.cancelForPop()
  }

  func testPoppedDetailPageNoLongerFollowsPlaybackSettings() async throws {
    enableInAppPlaybackPreferenceForTest()
    configureDefaultOrderLibrary()
    let viewModel = makeSeriesDetailViewModel(makeService())
    try await waitUntil { viewModel.inAppPlaybackTarget != nil }
    // 播放目标和「跳转媒体库」的深链由同一次入库查询分出来：逐 2 毫秒采样的请求数曲线是
    // 0,1,2,5,6*，第 6 条和目标出现落在同一刻。用例 10 毫秒轮询等到目标就取基线，这一条可能还没
    // 落地（CI 上取到 5、随后补成 6 就红了）。先等请求数不再增长再取基线，否则基线本身还在涨，
    // 出栈后多出来的那条分不清是出栈前的余量还是开关又触发了什么。
    try await waitUntilStubRequestsSettle()

    viewModel.cancelForPop()
    let requestCount = PlaybackURLProtocol.stub.requests().count
    PlaybackPreferences.setInAppPlaybackEnabled(false)
    PlaybackPreferences.setInAppPlaybackEnabled(true)
    try await Task.sleep(for: .milliseconds(100))
    let requestsAfterPop = PlaybackURLProtocol.stub.requests()
    XCTAssertEqual(
      requestsAfterPop.count, requestCount,
      "出栈后不再查入库状态、不连媒体服务器；多出来的请求：\(requestsAfterPop.dropFirst(requestCount).map(\.url.absoluteString))")
  }

  /// 旧核对已写入剧集来源、但播放目标还没查完时被设置刷新取代，新的 /exists 又失败：
  /// 播放占位必须结束，剧集来源保留。
  func testExistsFailureAfterEpisodeSourceDoesNotLeavePlayPlaceholder() async throws {
    enableInAppPlaybackPreferenceForTest()
    // 媒体服务器的请求永远不回复：旧核对停在读服务器这一步，但不会阻塞 URLProtocol 队列。
    let heldSession = URLSession(configuration: {
      let configuration = URLSessionConfiguration.ephemeral
      configuration.protocolClasses = [HoldEmbyURLProtocol.self]
      return configuration
    }())
    defer { heldSession.invalidateAndCancel() }
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers =
        "[\(Self.embyServer(name: "emby", host: HoldEmbyURLProtocol.host)),\(Self.embyServer(name: "emby2", host: "emby2.playback-tests.local"))]"
      $0.mediaServerExists = #"{"success":true,"data":{"item":{"id":"s1","server":"emby"}}}"#
    }
    let service = makeService()
    services.append(service)
    service.makePlaybackCoordinatorForTesting = {
      PlaybackCoordinator(
        apiService: $0, mediaServerSession: heldSession,
        isEnabledInSettings: { true }, tmdbDirectory: OfflineTmdbDirectory())
    }
    let detail = MediaInfo(
      tmdb_id: 100, source: "themoviedb", media_id: "100", title: "长风渡", type: "电视剧")
    let viewModel = MediaDetailViewModel(
      detail: detail, apiService: service,
      libraryItemHint: MediaServerItemRef(itemID: "s1", server: "emby"))
    XCTAssertTrue(viewModel.showsPlayButtonPlaceholder)
    viewModel.applyFullDetail(detail)

    try await waitUntil { viewModel.episodePlayback != nil }
    XCTAssertNil(viewModel.inAppPlaybackTarget, "旧核对还没查到播放目标")
    XCTAssertTrue(viewModel.showsPlayButtonPlaceholder, "此时仍在核对，占位保留")
    let source = try XCTUnwrap(viewModel.episodePlayback?.libraryItem)
    XCTAssertEqual(source.itemID, "s1")
    XCTAssertEqual(source.server, "emby")

    // 新的 /exists 失败取代旧核对；旧任务还停在读媒体服务器。
    PlaybackURLProtocol.stub.configure { $0.mediaServerExists = "not json" }
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.7")
    try await waitUntil { !viewModel.showsPlayButtonPlaceholder }
    XCTAssertEqual(viewModel.episodePlayback?.libraryItem, source, "已有剧集来源照常保留")
    viewModel.cancelForPop()
  }

  /// 最多等 2 秒。
  private func waitUntil(_ condition: () -> Bool) async throws {
    for _ in 0..<200 where !condition() {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(condition(), "等待超时")
  }

  /// 等播放桩不再收到新请求：连续两次采样（间隔 100 毫秒）数量一样才算稳定，最多等 2 秒。
  /// 详情页自己的并行加载（演员、推荐、相似、跳转深链）不归出栈控制，只能等它们发完再取基线。
  private func waitUntilStubRequestsSettle() async throws {
    var last = PlaybackURLProtocol.stub.requests().count
    var quietSamples = 0
    for _ in 0..<20 {
      try await Task.sleep(for: .milliseconds(100))
      let current = PlaybackURLProtocol.stub.requests().count
      quietSamples = current == last ? quietSamples + 1 : 0
      if quietSamples >= 2 { return }
      last = current
    }
  }

  func testOtherEntriesHaveNoEpisodeQueue() async throws {
    configureDefaultOrderLibrary()
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "e-s2e5"))
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertNil(session.episode)
    let next = try await coordinator.adjacentEpisode(.next, from: session.playback)
    XCTAssertEqual(next, .end)
    XCTAssertEqual(session.titles.primary, "第 2 季 第 5 集 · Emby 集名", "没有集列表时按服务器的编号和集名")
    coordinator.endCurrentSession()
  }
}

// MARK: - 播放界面的条目信息（MoviePilot 为准，认不出时用媒体服务器的）

extension PlaybackCoordinatorTests {
  private static let mpMovieDetail =
    #"{"tmdb_id":222,"source":"themoviedb","type":"电影","title":"MP 片名","overview":"MP 简介","release_date":"2024-03-01","vote_average":8.1,"poster_path":"https://image.tmdb.org/t/p/original/mp-poster.jpg","backdrop_path":"https://image.tmdb.org/t/p/original/mp-backdrop.jpg"}"#

  private static func embyMovie(tmdb: String?) -> String {
    let ids = tmdb.map { #","ProviderIds":{"Tmdb":"\#($0)"}"# } ?? ""
    return #"{"Id":"m1","Type":"Movie","Name":"Emby 片名","Overview":"Emby 简介","CommunityRating":6.5,"OfficialRating":"PG-13","PremiereDate":"2023-01-01T00:00:00.0000000Z","RunTimeTicks":\#(twoHours),"ImageTags":{"Primary":"p1"},"BackdropImageTags":["b1"]\#(ids)}"#
  }

  private func configureRecentMovie(tmdb: String?) {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.embyMovie(tmdb: tmdb)]
      $0.playbackInfo = Self.playbackInfo()
    }
  }

  private func moviePilotDetailRequests() -> [URL] {
    PlaybackURLProtocol.stub.requests().map(\.url).filter {
      $0.host == "mp.playback-tests.local" && $0.path.hasPrefix("/api/v1/media/")
    }
  }

  func testRecentlyAddedMovieShowsMoviePilotDetail() async throws {
    configureRecentMovie(tmdb: "222")
    PlaybackURLProtocol.stub.configure { $0.mediaDetails = ["/api/v1/media/222": Self.mpMovieDetail] }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))

    let session = try XCTUnwrap(coordinator.session)
    let shown = BaseItemDto.playback(session.playback)
    XCTAssertEqual(shown.name, "MP 片名")
    XCTAssertEqual(session.playback.title, "MP 片名", "续播询问和播放界面同一个标题")
    XCTAssertEqual(shown.overview, "MP 简介")
    XCTAssertEqual(shown.premiereDateYear, "2024")
    XCTAssertEqual(shown.communityRating, 8.1)
    XCTAssertEqual(shown.officialRating, "PG-13", "MoviePilot 没有分级，用服务器的")
    XCTAssertEqual(shown.portraitImageURL?.lastPathComponent, "mp-poster.jpg")
    XCTAssertEqual(shown.landscapeImageURL?.lastPathComponent, "mp-backdrop.jpg")
    let query = try XCTUnwrap(moviePilotDetailRequests().first)
      .query.flatMap { URLComponents(string: "?\($0)")?.queryItems } ?? []
    XCTAssertTrue(query.contains(URLQueryItem(name: "media_source", value: "themoviedb")), "按服务器条目的 TMDB 编号查")
    XCTAssertTrue(query.contains(URLQueryItem(name: "type_name", value: "电影")))
    coordinator.endCurrentSession()
  }

  /// 手动下载的资源：服务器条目没有外部编号，或 MoviePilot 查不到。
  func testUnrecognizedMovieFallsBackToServerInfo() async throws {
    for tmdb in [nil, "999"] {
      PlaybackURLProtocol.stub.reset()
      configureRecentMovie(tmdb: tmdb)
      let coordinator = makeCoordinator(makeService())
      await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))

      let session = try XCTUnwrap(coordinator.session, "查不到 MoviePilot 信息照常播放")
      let shown = BaseItemDto.playback(session.playback)
      let label = tmdb == nil ? "没有外部编号" : "MoviePilot 查不到"
      XCTAssertEqual(shown.name, "Emby 片名", label)
      XCTAssertEqual(shown.overview, "Emby 简介", label)
      XCTAssertEqual(shown.communityRating, 6.5, label)
      XCTAssertEqual(shown.premiereDateYear, "2023", label)
      XCTAssertEqual(shown.portraitImageURL?.path, "/Items/m1/Images/Primary", label)
      XCTAssertEqual(shown.landscapeImageURL?.path, "/Items/m1/Images/Backdrop", label)
      XCTAssertEqual(moviePilotDetailRequests().count, tmdb == nil ? 0 : 1, "没有编号时不去 MoviePilot 查")
      coordinator.endCurrentSession()
    }
  }

  func testSlowMoviePilotDoesNotHoldPlaybackBack() async throws {
    configureRecentMovie(tmdb: "222")
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure {
      $0.mediaDetails = ["/api/v1/media/222": Self.mpMovieDetail]
      $0.mediaDetailGate = gate
    }
    defer { gate.signal() }
    let coordinator = makeCoordinator(makeService())
    let started = ContinuousClock.now
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))

    let session = try XCTUnwrap(coordinator.session)
    XCTAssertLessThan(ContinuousClock.now - started, PlaybackMetadataLookup.timeout + .seconds(2), "最多等到超时")
    XCTAssertEqual(BaseItemDto.playback(session.playback).name, "Emby 片名", "MoviePilot 太慢时先用服务器的")
    coordinator.endCurrentSession()
  }

  func testDetailPagePlayUsesItsOwnDetailWithoutLookup() async throws {
    configureRecentMovie(tmdb: "222")
    let detail = MediaInfo(
      tmdb_id: 222, source: "themoviedb", title: "详情页片名", type: "电影", overview: "详情页简介", vote_average: 7.7)
    let coordinator = makeCoordinator(makeService())
    coordinator.play(.serverItem(serverName: "emby", itemID: "m1"), media: detail)
    await coordinator.resolveTaskForTesting?.value

    let shown = BaseItemDto.playback(try XCTUnwrap(coordinator.session).playback)
    XCTAssertEqual(shown.name, "详情页片名")
    XCTAssertEqual(shown.overview, "详情页简介")
    XCTAssertEqual(shown.communityRating, 7.7)
    XCTAssertEqual(shown.portraitImageURL?.path, "/Items/m1/Images/Primary", "详情页没有海报时用服务器的")
    XCTAssertTrue(moviePilotDetailRequests().isEmpty, "已有详情，不再查")
    coordinator.endCurrentSession()
  }

  /// 详情页起播、条目是按外部编号在服务器上搜到的（单台 Emby 的详情页通常走这条）：详情缺的简介和海报用搜索结果里 Emby 的。
  func testDetailPagePlayOfSearchedItemFillsGapsFromEmby() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.providerSearch = [
        "lan.playback-tests.local|tmdb.222":
          #"{"Id":"731","Type":"Movie","Name":"Emby 片名","Overview":"Emby 简介","ProviderIds":{"Tmdb":"222"},"ImageTags":{"Primary":"p1"}}"#
      ]
      $0.playbackInfo = Self.playbackInfo()
    }
    let detail = MediaInfo(tmdb_id: 222, source: "themoviedb", title: "详情页片名", type: "电影")
    let coordinator = makeCoordinator(makeService())
    coordinator.play(.libraryItem(itemID: "m1", expected: expectation(tmdb: "222")), media: detail)
    await coordinator.resolveTaskForTesting?.value

    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.item.id, "731", "播的是搜到的条目")
    let shown = BaseItemDto.playback(session.playback)
    XCTAssertEqual(shown.name, "详情页片名")
    XCTAssertEqual(shown.overview, "Emby 简介", "详情页没有简介，用 Emby 的")
    XCTAssertEqual(shown.portraitImageURL?.path, "/Items/731/Images/Primary", "详情页没有海报，用 Emby 的")
    let search = try XCTUnwrap(PlaybackURLProtocol.stub.requests().first { $0.url.path.hasSuffix("/Items") })
    let fields = URLComponents(url: search.url, resolvingAgainstBaseURL: false)?.queryItems?
      .first { $0.name == "Fields" }?.value?.split(separator: ",").map(String.init) ?? []
    XCTAssertTrue(fields.contains("Overview"), "搜索也要带上简介")
    coordinator.endCurrentSession()
  }

  private func configureRecentEpisode(premiere: String) {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = [
        "lan.playback-tests.local|e1":
          #"{"Id":"e1","Type":"Episode","Name":"Emby 集名","SeriesId":"s1","SeriesName":"Emby 剧名","ParentIndexNumber":1,"IndexNumber":2,"PremiereDate":"\#(premiere)","Overview":"Emby 集简介","ImageTags":{"Primary":"t1"},"SeriesPrimaryImageTag":"sp"}"#,
        "lan.playback-tests.local|s1": #"{"Id":"s1","Type":"Series","Name":"Emby 剧名","ProviderIds":{"Tmdb":"100"}}"#,
      ]
      $0.mediaDetails = [
        "/api/v1/media/100":
          #"{"tmdb_id":100,"source":"themoviedb","type":"电视剧","title":"MP 剧名","poster_path":"https://image.tmdb.org/t/p/original/mp-series.jpg"}"#
      ]
      $0.tmdbEpisodes = [
        "/api/v1/tmdb/100/1":
          #"[{"id":11,"episode_number":1,"name":"第一集","air_date":"2024-01-01"},{"id":12,"episode_number":2,"name":"MP 集名","overview":"MP 集简介","air_date":"2024-01-08","still_path":"/mp-still.jpg","vote_average":7.5}]"#
      ]
      $0.playbackInfo = Self.playbackInfo()
    }
  }

  func testDirectEpisodeUsesResolvedShowIDAcrossServersWithOnePlaybackInfoRead() async throws {
    let service = makeService()
    let store = PlaybackVersionStore(profile: service.profileKey)
    store.clear()
    defer { store.clear() }
    let other = try XCTUnwrap(TrackMemoryStore.Identity(
      item: .init(id: "prior", kind: .episode, seriesID: "other-show"), server: "other", workTMDBID: 100))
    store.remember("old", for: .init(server: "other", itemID: "prior"), series: other,
                   in: [.init(id: "old", container: "mkv", versionLabel: "中字")])
    configureRecentEpisode(premiere: "2024-01-08T00:00:00.0000000Z")
    PlaybackURLProtocol.stub.configure {
      $0.playbackInfo = #"""
        {"MediaSources":[{"Id":"default","Container":"iso"},{"Id":"sub","Name":"第2集 - 中字","Container":"mkv"}]}
        """#
    }
    let coordinator = makeCoordinator(service)
    await run(coordinator, .serverItem(serverName: "emby", itemID: "e1"))
    XCTAssertEqual(coordinator.session?.mediaSource.id, "sub")
    XCTAssertEqual(PlaybackURLProtocol.stub.requests().filter { $0.url.path == "/Items/e1/PlaybackInfo" }.count, 1)
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testFileAndDetailShareTrackMemoryAcrossFailedSeriesLookups() async throws {
    let service = makeService()
    let store = TrackMemoryStore(profile: service.profileKey)
    store.clear()
    defer { store.clear() }
    let coordinator = makeCoordinator(service)
    let target = PlaybackTarget.serverItem(serverName: "emby", itemID: "e1")
    configureRecentEpisode(premiere: "2024-01-08T00:00:00.0000000Z")
    PlaybackURLProtocol.stub.configure { $0.items.removeValue(forKey: "lan.playback-tests.local|s1") }
    await run(coordinator, target)
    let first = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(first.trackKey, .server(name: "emby", type: "tv", id: "s1"))
    first.itemDidLoadForTesting()
    first.handleCurrent(.tracksConfirmed(.subtitle(nil)))
    first.handleCurrent(.tracksConfirmed(.audio(.init(id: 1, language: "chi", codec: "aac"))))
    XCTAssertEqual(store.memory(for: first.trackKey).subtitle, .off)
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
    configureRecentEpisode(premiere: "2024-01-08T00:00:00.0000000Z")
    coordinator.play(target, media: MediaInfo(tmdb_id: 100, type: "电视剧"))
    await coordinator.resolveTaskForTesting?.value
    let second = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(second.trackKey, .tmdb(TMDBRef(type: "tv", id: 100)))
    let (screen, _) = try await startScreenWithEngineStandIn(second)
    XCTAssertEqual(second.player?.loadedPreferences?.audioLanguages.first, "zh")
    second.handleCurrent(.tracksConfirmed(.audio(.init(id: 2, language: "jpn", codec: "aac"))))
    XCTAssertEqual(store.memory(for: second.trackKey).audio?.language, "ja")
    XCTAssertEqual(store.memory(for: second.trackKey).subtitle, .off)
    screen.stop()
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()

    PlaybackURLProtocol.stub.configure { $0.items.removeValue(forKey: "lan.playback-tests.local|s1") }
    await run(coordinator, target)
    let third = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(third.trackKey, first.trackKey)
    let (reopened, _) = try await startScreenWithEngineStandIn(third)
    XCTAssertEqual(third.player?.loadedPreferences?.audioLanguages.first, "ja")
    XCTAssertEqual(store.memory(for: third.trackKey).subtitle, .off)
    reopened.stop()
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testTrackMemorySavedWithTMDBSurvivesMissingSeriesMetadata() async throws {
    let service = makeService()
    let store = TrackMemoryStore(profile: service.profileKey)
    store.clear()
    defer { store.clear() }
    let coordinator = makeCoordinator(service)
    let target = PlaybackTarget.serverItem(serverName: "emby", itemID: "e1")
    configureRecentEpisode(premiere: "2024-01-08T00:00:00.0000000Z")
    PlaybackURLProtocol.stub.configure { $0.mediaDetails = [:] }
    await run(coordinator, target)
    let first = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(first.trackKey, .tmdb(TMDBRef(type: "tv", id: 100)), "已从 Emby 取得 TMDB 编号后，MP 详情失败仍保留身份")
    first.itemDidLoadForTesting()
    first.handleCurrent(.tracksConfirmed(.audio(.init(id: 1, language: "jpn", codec: "aac"))))
    XCTAssertEqual(store.memory(for: first.trackKey).audio?.language, "ja")
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
    PlaybackURLProtocol.stub.configure { $0.items.removeValue(forKey: "lan.playback-tests.local|s1") }
    await run(coordinator, target)
    let second = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(second.trackKey, .server(name: "emby", type: "tv", id: "s1"))
    let (screen, _) = try await startScreenWithEngineStandIn(second)
    XCTAssertEqual(second.player?.loadedPreferences?.audioLanguages.first, "ja")
    screen.stop()
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testSeriesIdentitySurvivesSeasonListTimeoutWithoutAnEpisodeQueue() async throws {
    configureRecentEpisode(premiere: "2024-01-08T00:00:00.0000000Z")
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    let path = "/api/v1/tmdb/100/1"
    PlaybackURLProtocol.stub.configure { $0.tmdbEpisodesGates[path] = gate }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "e1"))
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertTrue(PlaybackURLProtocol.stub.requests().contains { $0.url.path == path })
    XCTAssertNil(session.episode)
    XCTAssertNil(session.playback.moviePilot)
    XCTAssertEqual(session.trackKey, .tmdb(TMDBRef(type: "tv", id: 100)))
    coordinator.endCurrentSession()
  }

  func testRecentlyAddedEpisodeUsesMoviePilotEpisodeList() async throws {
    configureRecentEpisode(premiere: "2024-01-08T00:00:00.0000000Z")
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "e1"))

    let session = try XCTUnwrap(coordinator.session)
    let shown = BaseItemDto.playback(session.playback)
    XCTAssertNil(session.episode)
    XCTAssertEqual(session.trackKey, .tmdb(TMDBRef(type: "tv", id: 100)))
    XCTAssertEqual(session.titles.primary, "第 1 季 第 2 集 · MP 集名")
    XCTAssertEqual(session.titles.secondary, "MP 剧名")
    XCTAssertEqual(shown.name, "MP 集名")
    XCTAssertEqual(shown.seriesName, "MP 剧名")
    XCTAssertEqual(shown.overview, "MP 集简介")
    XCTAssertEqual(shown.communityRating, 7.5)
    XCTAssertEqual(shown.landscapeImageURL?.lastPathComponent, "mp-still.jpg")
    XCTAssertEqual(shown.portraitImageURL?.lastPathComponent, "mp-series.jpg")
    coordinator.endCurrentSession()
  }

  func testEpisodeNotMatchingMoviePilotListKeepsServerEpisodeInfo() async throws {
    // 服务器按别的顺序编号：第 2 集的播出日期和 MoviePilot 的第 2 集对不上。
    configureRecentEpisode(premiere: "2019-06-01T00:00:00.0000000Z")
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "e1"))

    let shown = BaseItemDto.playback(try XCTUnwrap(coordinator.session).playback)
    XCTAssertEqual(shown.name, "Emby 集名", "认不准是哪一集时不借用别的集的集名")
    XCTAssertEqual(shown.overview, "Emby 集简介")
    XCTAssertEqual(shown.landscapeImageURL?.path, "/Items/e1/Images/Primary")
    XCTAssertEqual(shown.seriesName, "MP 剧名", "剧还是认得出的，剧名和海报照样用 MoviePilot 的")
    XCTAssertEqual(shown.portraitImageURL?.lastPathComponent, "mp-series.jpg")
    coordinator.endCurrentSession()
  }

  /// 「继续观看」的单集：服务器上有这一集和它所属的整剧，MoviePilot 有整剧详情和这一季的集列表。
  /// `seriesProviderIDs` 给空对象时整剧认不出，用来验证退回直接播。
  private func configureResumableEpisode(
    seriesProviderIDs: String = #"{"Tmdb":"100"}"#, episodesStatus: Int? = nil
  ) {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.lan))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.providerSearch = ["\(Self.lan)|tmdb.100": Self.series()]
      // stub 里显式给了状态就一律回错误体，正常路径不能设。
      if let episodesStatus { $0.episodesStatus["\(Self.lan)|s1"] = episodesStatus }
      $0.items = [
        "\(Self.lan)|e1":
          #"{"Id":"e1","Type":"Episode","Name":"Emby 集名","SeriesId":"s1","SeriesName":"Emby 剧名","ParentIndexNumber":1,"IndexNumber":2,"PremiereDate":"2024-01-08T00:00:00.0000000Z","ProviderIds":{"Tmdb":"12"}}"#,
        "\(Self.lan)|s1": #"{"Id":"s1","Type":"Series","Name":"Emby 剧名","ProviderIds":\#(seriesProviderIDs)}"#,
      ]
      $0.episodes = [
        "\(Self.lan)|s1": Self.embyEpisodes(Self.embyEpisode("e1", season: 1, episode: 2, tmdb: 12))
      ]
      $0.mediaDetails = [
        "/api/v1/media/100":
          #"{"tmdb_id":100,"source":"themoviedb","type":"电视剧","title":"MP 剧名","poster_path":"/mp-series.jpg","season_info":[{"season_number":2},{"season_number":0},{"season_number":1},{"season_number":1},{"season_number":-1}]}"#
      ]
      $0.tmdbEpisodes = [
        "/api/v1/tmdb/100/1":
          #"[{"id":11,"episode_number":1,"name":"第一集","air_date":"2024-01-01"},{"id":12,"episode_number":2,"name":"MP 集名","air_date":"2024-01-08"}]"#
      ]
      $0.playbackInfo = Self.playbackInfo()
    }
  }

  /// 「继续观看」的单集起播前认出这一集：带剧集上下文，选集面板有内容，播的仍是续播点那份文件。
  func testServerEpisodeResolvesQueueContextAndPlaysTheResumeFile() async throws {
    configureResumableEpisode()
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverEpisode(serverName: "emby", itemID: "e1"))

    XCTAssertNil(coordinator.failure)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.item.id, "e1")
    let queued = try XCTUnwrap(session.episode, "认出这一集就要带队列上下文，否则选集面板是空的")
    XCTAssertEqual(queued.episode.tmdbEpisodeID, 12)
    XCTAssertEqual(session.trackKey, .tmdb(TMDBRef(type: "tv", id: 100)))
    XCTAssertEqual(queued.preferredFile, ServerFileRef(server: "emby", itemID: "e1"))
    XCTAssertEqual(
      queued.context.seasons, [1, 2, 0],
      "跨季连播按详情页那份季目录：去重、丢掉非法季号、特别篇排在最后")
    let panel = try await coordinator.playableEpisodes(inSeason: 1, from: session.playback)
    XCTAssertFalse(panel.isEmpty, "选集面板要有内容")
    coordinator.endCurrentSession()
  }

  /// 整剧认不出（没有 TMDB 编号）时退回直接播这份文件：仍能播，但没有队列上下文，
  /// 播放器据此不挂空的选集面板。
  func testServerEpisodeFallsBackToDirectPlayWhenSeriesUnrecognized() async throws {
    configureResumableEpisode(seriesProviderIDs: #"{}"#)
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverEpisode(serverName: "emby", itemID: "e1"))

    XCTAssertNil(coordinator.failure)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.item.id, "e1")
    XCTAssertNil(session.episode, "认不出整剧就不带上下文")
    XCTAssertEqual(session.trackKey, .server(name: "emby", type: "tv", id: "s1"))
    coordinator.endCurrentSession()
  }

  /// 集索引读不到（服务器报错）时仍然播用户点的那份文件：续播点就在它上面，不能因为读不到索引就报错。
  /// 上下文来自 TMDB，不依赖集索引，照样挂上去；选集面板打开时再自己读。
  func testServerEpisodePlaysTheClickedFileWhenTheEpisodeIndexFails() async throws {
    configureResumableEpisode(episodesStatus: 500)
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverEpisode(serverName: "emby", itemID: "e1"))

    XCTAssertNil(coordinator.failure, "本来能播的文件不能因为集索引读不到就报错")
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.item.id, "e1", "播的就是点的那份文件")
    XCTAssertNotNil(session.episode, "上下文来自 TMDB，不依赖集索引")
    coordinator.endCurrentSession()
  }

  /// 集索引里没有这一集（服务器上的编号与 TMDB 对不上）时仍然播这份文件。按集播放的身份门是给
  /// 「指定了哪一集、没指定文件」的详情页入口用的；续播入口没有集列表，拦下来只会报「请在集列表里确认」这种做不到的事。
  func testServerEpisodePlaysTheClickedFileWhenTheIndexDoesNotKnowThatEpisode() async throws {
    configureResumableEpisode()
    PlaybackURLProtocol.stub.configure {
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(Self.embyEpisode("e9", season: 1, episode: 9, tmdb: 99))
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverEpisode(serverName: "emby", itemID: "e1"))

    XCTAssertNil(coordinator.failure)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.item.id, "e1")
    XCTAssertEqual(session.episode?.episode.tmdbEpisodeID, 12, "上下文仍按 TMDB 认出是第 2 集")
    coordinator.endCurrentSession()
  }

  /// 「继续观看」的详情/搜索入口按服务器上的外部编号认出是哪部片：单集给的是所属整剧的编号，不是单集自己的。
  func testResumeItemIdentityUsesTheSeriesForAnEpisode() async throws {
    configureResumableEpisode()
    let coordinator = makeCoordinator(makeService())
    let resolved = await coordinator.resumeItemIdentity(serverName: "emby", itemID: "e1")
    let info = try XCTUnwrap(resolved)
    XCTAssertEqual(info.tmdb_id, 100, "12 是单集自己的编号，打开详情页要用整剧的 100")
    XCTAssertEqual(info.type, "电视剧")
  }

  func testResumeItemIdentityRejectsAnotherItem() async throws {
    configureResumableEpisode()
    PlaybackURLProtocol.stub.configure { $0.items["\(Self.lan)|e1"] = Self.movie(id: "wrong", tmdb: "222") }
    let coordinator = makeCoordinator(makeService())
    let resolved = await coordinator.resumeItemIdentity(serverName: "emby", itemID: "e1")
    XCTAssertNil(resolved)
  }

  /// 电影用条目自己的外部编号。
  func testResumeItemIdentityUsesTheItemsOwnExternalIDForAMovie() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.lan))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["\(Self.lan)|m1": #"{"Id":"m1","Type":"Movie","Name":"某片","ProviderIds":{"Tmdb":"777"}}"#]
    }
    let coordinator = makeCoordinator(makeService())
    let resolved = await coordinator.resumeItemIdentity(serverName: "emby", itemID: "m1")
    let info = try XCTUnwrap(resolved)
    XCTAssertEqual(info.tmdb_id, 777)
    XCTAssertEqual(info.type, "电影")
    XCTAssertEqual(info.title, "某片")
  }

  /// 应用内播放不可用（后端太旧）时也要能认出身份：详情入口正是这种时候才走的，
  /// 所以不能沿用要求应用内播放可用的 `libraryItemLinks`。
  func testResumeItemIdentityWorksWhenInAppPlaybackIsUnavailable() async throws {
    configureResumableEpisode()
    backendVersion = "v3.2.5"
    let service = makeService()
    let coordinator = makeCoordinator(service)
    let links = await coordinator.libraryItemLinks(serverName: "emby", itemIDs: ["s1"])
    XCTAssertNil(links, "应用内播放不可用时既有那条读不到")
    let resolved = await coordinator.resumeItemIdentity(serverName: "emby", itemID: "e1")
    let info = try XCTUnwrap(resolved)
    XCTAssertEqual(info.tmdb_id, 100)
  }

  /// 只有豆瓣编号的电影也按编号认：查 MoviePilot 详情（和单集查整剧同一跳），不退回按标题识别。
  func testResumeItemIdentityLooksUpADoubanOnlyMovie() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.lan))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["\(Self.lan)|m1": #"{"Id":"m1","Type":"Movie","Name":"某片","ProviderIds":{"Douban":"3541415"}}"#]
      $0.mediaDetails = [
        "/api/v1/media/3541415":
          #"{"tmdb_id":777,"douban_id":"3541415","source":"douban","type":"电影","title":"MP 片名"}"#
      ]
    }
    let coordinator = makeCoordinator(makeService())
    let resolved = await coordinator.resumeItemIdentity(serverName: "emby", itemID: "m1")
    let info = try XCTUnwrap(resolved, "有豆瓣编号就不该退回按标题")
    XCTAssertEqual(info.tmdb_id, 777)
    XCTAssertEqual(info.title, "MP 片名")
  }

  /// 服务器上的单集和 TMDB 集列表都没有单集编号（只能按集号对上）时，队列里的当前集必须是对上的那一集。
  /// 按编号在列表里再找一遍会 `nil == nil` 命中排在前面的第 1 集，播完就从第 1 集往下接、跳回第 2 集。
  func testServerEpisodeWithoutTmdbEpisodeIDsQueuesTheMatchedEpisode() async throws {
    configureResumableEpisode()
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e1"] =
        #"{"Id":"e1","Type":"Episode","Name":"Emby 集名","SeriesId":"s1","SeriesName":"Emby 剧名","ParentIndexNumber":1,"IndexNumber":2,"PremiereDate":"2024-01-08T00:00:00.0000000Z","ProviderIds":{}}"#
      $0.tmdbEpisodes["/api/v1/tmdb/100/1"] =
        #"[{"episode_number":1,"name":"第一集","air_date":"2024-01-01"},{"episode_number":2,"name":"MP 集名","air_date":"2024-01-08"}]"#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverEpisode(serverName: "emby", itemID: "e1"))

    XCTAssertNil(coordinator.failure)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.item.id, "e1")
    let queued = try XCTUnwrap(session.episode)
    XCTAssertEqual(queued.episode.episodeNumber, 2, "当前集要是按集号对上的第 2 集，不是排在前面的第 1 集")
    XCTAssertEqual(queued.episode.name, "MP 集名")
    coordinator.endCurrentSession()
  }

  // MARK: - 起播预热

  /// MoviePilot 详情（`/api/v1/media/100`）被请求了几次：预热命中时起播不该再查。
  private func mediaDetailReads() -> Int {
    PlaybackURLProtocol.stub.requests().filter { $0.url.path == "/api/v1/media/100" }.count
  }

  /// 整剧条目（`/Users/{用户}/Items/s1`）被读了几次：预热已读出剧集上下文时，起播不该再读一遍。
  private func seriesItemReads() -> Int {
    PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/Items/s1") }.count
  }

  private func waitForPrewarm(
    _ coordinator: PlaybackCoordinator, _ target: PlaybackTarget, _ state: PlaybackPrewarmState
  ) async throws {
    try await waitUntil { coordinator.prewarmStateForTesting(target) == state }
  }

  /// 聚焦停留后预热剧集上下文；同卡再聚焦不重复；起播命中后不再查 MoviePilot，也不提前请求播放信息或上报开始。
  func testFocusPrewarmLoadsEpisodeContextAndStartReusesIt() async throws {
    configureResumableEpisode()
    let coordinator = makeCoordinator(
      makeService(), prewarmTiming: PlaybackPrewarmTiming(focusDelay: .milliseconds(20)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitForPrewarm(coordinator, target, .hit)
    XCTAssertEqual(mediaDetailReads(), 1)
    XCTAssertEqual(seriesItemReads(), 1)

    coordinator.focusPrewarm(target)
    try await waitUntil { !coordinator.hasPendingPrewarmFocusForTesting }
    XCTAssertEqual(coordinator.prewarmStateForTesting(target), .hit, "同一张卡不重复预热")
    XCTAssertEqual(mediaDetailReads(), 1, "同一张卡不重复预热")
    XCTAssertFalse(
      PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/PlaybackInfo") },
      "预热不请求播放信息")
    XCTAssertFalse(
      PlaybackURLProtocol.stub.requests().contains { $0.url.path.contains("/Sessions/") },
      "预热不建会话、不上报开始")

    await run(coordinator, target, prewarm: true)
    XCTAssertNil(coordinator.failure)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.item.id, "e1")
    XCTAssertEqual(session.episode?.episode.tmdbEpisodeID, 12, "命中预热也要挂上剧集上下文")
    XCTAssertEqual(session.startupPrewarmForTesting, .hit)
    XCTAssertEqual(mediaDetailReads(), 1, "起播复用预热结果，不再查一遍 MoviePilot")
    XCTAssertEqual(seriesItemReads(), 1, "起播复用预热结果，不再读一遍整剧")
    coordinator.endCurrentSession()
  }

  /// 焦点在计时到点前移走：停掉计时，不发任何请求。
  func testFocusPrewarmCancelledBeforeTheDelaySendsNoRequest() async throws {
    configureResumableEpisode()
    let coordinator = makeCoordinator(
      makeService(), prewarmTiming: PlaybackPrewarmTiming(focusDelay: .milliseconds(300)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    coordinator.focusPrewarm(nil)
    XCTAssertFalse(coordinator.hasPendingPrewarmFocusForTesting, "移走焦点要停掉计时")
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertTrue(PlaybackURLProtocol.stub.requests().isEmpty, "\(PlaybackURLProtocol.stub.requests())")
  }

  /// 请求已经发出后焦点才移走：加载不取消，结果仍写进缓存，下次聚焦直接命中。
  func testPrewarmFocusMoveKeepsTheInFlightLoadAndCachesIt() async throws {
    configureResumableEpisode()
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure { $0.mediaDetailGate = gate }
    defer { gate.signal() }
    let coordinator = makeCoordinator(
      makeService(), prewarmTiming: PlaybackPrewarmTiming(focusDelay: .milliseconds(20)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitUntil { mediaDetailReads() == 1 }

    coordinator.focusPrewarm(nil)
    XCTAssertFalse(coordinator.hasPendingPrewarmFocusForTesting)
    gate.signal()
    try await waitForPrewarm(coordinator, target, .hit)
    XCTAssertEqual(mediaDetailReads(), 1, "移走焦点不取消已发出的加载，结果照常保存")
  }

  /// 预热还在途时按下播放：起播等的是同一个加载，不重复读条目和 MoviePilot。
  func testPlayWaitsForTheInFlightPrewarm() async throws {
    configureResumableEpisode()
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure { $0.mediaDetailGate = gate }
    defer { gate.signal() }
    let coordinator = makeCoordinator(
      makeService(), prewarmTiming: PlaybackPrewarmTiming(focusDelay: .milliseconds(20)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitUntil { mediaDetailReads() == 1 }
    XCTAssertEqual(coordinator.prewarmStateForTesting(target), .inFlight, "预热还在等 MoviePilot 详情")

    coordinator.play(target, prewarm: true)
    try await waitUntil { coordinator.isWaitingForPrewarmForTesting }
    XCTAssertNil(coordinator.session, "预热没完成前还在等同一个加载")
    gate.signal()
    await coordinator.resolveTaskForTesting?.value

    XCTAssertNil(coordinator.failure)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.episode?.episode.tmdbEpisodeID, 12)
    XCTAssertEqual(session.startupPrewarmForTesting, .inFlight, "按下时预热还在途，日志记在途")
    XCTAssertEqual(mediaDetailReads(), 1, "起播等的是同一个加载，不再查一遍")
    XCTAssertEqual(seriesItemReads(), 1, "起播等的是同一个加载，不再读一遍整剧")
    coordinator.endCurrentSession()
  }

  /// 预热在途超过按下播放后的预算：立即放行起播，不再补一次冷读。
  func testPrewarmTimeoutReleasesStartupWithoutAnotherLookup() async throws {
    configureResumableEpisode()
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure { $0.mediaDetailGate = gate }
    defer { gate.signal() }
    let coordinator = makeCoordinator(
      makeService(),
      prewarmTiming: PlaybackPrewarmTiming(focusDelay: .milliseconds(20), contextTimeout: .milliseconds(200)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitUntil { mediaDetailReads() == 1 }

    let requested = ContinuousClock.now
    await run(coordinator, target, prewarm: true)
    XCTAssertLessThan(requested.duration(to: ContinuousClock.now), .seconds(2), "超时就放行，不再补一次 5 秒冷读")
    XCTAssertNil(coordinator.failure)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertNil(session.episode, "预热没拿到上下文就先放行")
    XCTAssertEqual(session.startupPrewarmForTesting, .inFlight)
    XCTAssertEqual(mediaDetailReads(), 1, "不再补一次冷读")
    XCTAssertEqual(seriesItemReads(), 1, "不再补一次冷读")
    gate.signal()
    try await waitForPrewarm(coordinator, target, .hit)
    XCTAssertEqual(seriesItemReads(), 1, "共享加载完成后写缓存，起播仍没补冷读")
    coordinator.endCurrentSession()
  }

  /// 预热在途、放行时已经查不到（MoviePilot 详情为空）：等到的加载没结果，按超时直接放行，不再补冷读。
  func testInFlightPrewarmMissReleasesWithoutAnotherLookup() async throws {
    configureResumableEpisode()
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure {
      $0.mediaDetailGate = gate
      // 预热那次拿到解不出详情的空对象：跑完是「查不到」，不是超时。
      $0.mediaDetails["/api/v1/media/100"] = "{}"
    }
    defer { gate.signal() }
    let coordinator = makeCoordinator(
      makeService(), prewarmTiming: PlaybackPrewarmTiming(focusDelay: .milliseconds(20)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitUntil { mediaDetailReads() == 1 }

    coordinator.play(target, prewarm: true)
    try await waitUntil { coordinator.isWaitingForPrewarmForTesting }
    gate.signal()
    PlaybackURLProtocol.stub.configure { $0.mediaDetailGate = nil }
    await coordinator.resolveTaskForTesting?.value

    XCTAssertNil(coordinator.failure)
    XCTAssertNil(coordinator.session?.episode, "预热没查到剧集上下文")
    XCTAssertEqual(mediaDetailReads(), 1, "等到的加载没结果，直接放行，不再补冷读")
    XCTAssertEqual(coordinator.session?.startupPrewarmForTesting, .inFlight)
    coordinator.endCurrentSession()
  }

  /// 按下播放之前预热就已经失败/没查到：仍按原流程冷读一次。
  func testPrewarmMissBeforePlayStillFallsBackToTheNormalLookup() async throws {
    configureResumableEpisode()
    PlaybackURLProtocol.stub.configure { $0.mediaDetails = [:] }
    let coordinator = makeCoordinator(
      makeService(), prewarmTiming: PlaybackPrewarmTiming(focusDelay: .milliseconds(20)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitUntil { mediaDetailReads() == 1 }
    try await waitForPrewarm(coordinator, target, .cold)

    await run(coordinator, target, prewarm: true)
    XCTAssertNil(coordinator.failure)
    XCTAssertNil(coordinator.session?.episode)
    XCTAssertGreaterThan(mediaDetailReads(), 1, "按下播放前就没预热到，仍按原流程冷读")
    XCTAssertEqual(coordinator.session?.startupPrewarmForTesting, .cold)
    coordinator.endCurrentSession()
  }

  /// 预热查不到（MoviePilot 没有这部剧）不缓存：再聚焦会重新预热。
  func testPrewarmMissIsNotCachedAndRetriesOnTheNextFocus() async throws {
    configureResumableEpisode()
    PlaybackURLProtocol.stub.configure { $0.mediaDetails = [:] }
    let coordinator = makeCoordinator(
      makeService(), prewarmTiming: PlaybackPrewarmTiming(focusDelay: .milliseconds(20)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitUntil { mediaDetailReads() == 1 }
    try await waitForPrewarm(coordinator, target, .cold)
    XCTAssertEqual(mediaDetailReads(), 1, "查不到不算命中，也不写缓存")

    coordinator.focusPrewarm(target)
    try await waitUntil { mediaDetailReads() == 2 }
  }

  /// 回前台（可能在外面看过）后作废旧预热：再聚焦重新读。
  func testPrewarmIsInvalidatedAfterReturningToForeground() async throws {
    configureResumableEpisode()
    let coordinator = makeCoordinator(
      makeService(), prewarmTiming: PlaybackPrewarmTiming(focusDelay: .milliseconds(20)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitForPrewarm(coordinator, target, .hit)
    XCTAssertEqual(mediaDetailReads(), 1)

    var changes = [WatchStateChange]()
    let subscription = coordinator.watchStateUpdates.sink { changes.append($0) }
    defer { subscription.cancel() }
    coordinator.noteEnteredBackground()
    coordinator.refreshWatchStateAfterReturningToForeground()
    try await waitUntil { changes.count == 1 }
    XCTAssertEqual(changes.count, 1, "回前台要发一次观看进度可能变了")
    XCTAssertEqual(coordinator.prewarmStateForTesting(target), .cold)

    coordinator.focusPrewarm(target)
    try await waitUntil { seriesItemReads() == 2 }
  }

  /// 回前台作废旧预热时不能把刚排上的聚焦计时一起取消：之后仍按当前焦点重新预热。
  func testForegroundInvalidationKeepsThePendingFocusTimer() async throws {
    configureResumableEpisode()
    let coordinator = makeCoordinator(
      makeService(), prewarmTiming: PlaybackPrewarmTiming(focusDelay: .milliseconds(500)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    XCTAssertTrue(coordinator.hasPendingPrewarmFocusForTesting)

    var changes = [WatchStateChange]()
    let subscription = coordinator.watchStateUpdates.sink { changes.append($0) }
    defer { subscription.cancel() }
    coordinator.noteEnteredBackground()
    coordinator.refreshWatchStateAfterReturningToForeground()
    try await waitUntil { changes.count == 1 }
    XCTAssertTrue(coordinator.hasPendingPrewarmFocusForTesting, "作废不该取消还没到点的计时")

    try await waitForPrewarm(coordinator, target, .hit)
  }

  /// 焦点已经移走、加载还在途时又遇到作废：不再为这张卡重读一遍（已经发出的加载本身不取消）。
  func testInvalidatedPrewarmDoesNotReloadAfterFocusMoves() async throws {
    configureResumableEpisode()
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure { $0.mediaDetailGate = gate }
    defer { gate.signal() }
    let coordinator = makeCoordinator(
      makeService(), prewarmTiming: PlaybackPrewarmTiming(focusDelay: .milliseconds(20)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitUntil { mediaDetailReads() == 1 }

    coordinator.focusPrewarm(nil)
    coordinator.episodeIndexRefreshes.send(100)
    gate.signal()
    // 等这一次加载真的跑完（它最后会读 TMDB 集列表），再看有没有因为作废又重读一遍。
    try await waitUntil {
      PlaybackURLProtocol.stub.requests().contains { $0.url.path == "/api/v1/tmdb/100/1" }
    }
    try await Task.sleep(for: .milliseconds(150))
    XCTAssertEqual(mediaDetailReads(), 1, "焦点已经移走，作废后不该再为这张卡重读")
    XCTAssertEqual(coordinator.prewarmStateForTesting(target), .cold)
  }

  /// 预热结果 10 分钟后过期：再聚焦重新读。
  func testPrewarmExpiresAfterTenMinutes() async throws {
    configureResumableEpisode()
    nonisolated(unsafe) var clock = Date()
    let coordinator = makeCoordinator(
      makeService(), prewarmTiming: PlaybackPrewarmTiming(focusDelay: .milliseconds(20)), now: { clock })
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitForPrewarm(coordinator, target, .hit)
    XCTAssertEqual(seriesItemReads(), 1)

    clock += 601
    coordinator.focusPrewarm(target)
    try await waitUntil { seriesItemReads() == 2 }
  }

  /// tearDown 停掉还没到点的预热计时，之后不再发请求。
  func testTearDownStopsPendingPrewarmTimer() async throws {
    configureResumableEpisode()
    let coordinator = makeCoordinator(
      makeService(), prewarmTiming: PlaybackPrewarmTiming(focusDelay: .milliseconds(300)))
    coordinator.focusPrewarm(.serverEpisode(serverName: "emby", itemID: "e1"))
    XCTAssertTrue(coordinator.hasPendingPrewarmFocusForTesting)
    coordinator.tearDown()
    XCTAssertFalse(coordinator.hasPendingPrewarmFocusForTesting)
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertTrue(PlaybackURLProtocol.stub.requests().isEmpty, "拆除后不再预热")
  }

  /// 预热在途时拆会话：已经发出的请求不续发，结果不写缓存。
  func testTearDownDuringInFlightPrewarmStopsFurtherRequests() async throws {
    configureResumableEpisode()
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure { $0.mediaDetailGate = gate }
    defer { gate.signal() }
    let service = makeService()
    let coordinator = makeCoordinator(
      service, prewarmTiming: PlaybackPrewarmTiming(focusDelay: .milliseconds(20)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitUntil { mediaDetailReads() == 1 }
    let sent = PlaybackURLProtocol.stub.requests().count
    service.invalidate()
    coordinator.tearDown()
    gate.signal()
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(PlaybackURLProtocol.stub.requests().count, sent, "拆除后不再发请求")
    XCTAssertEqual(coordinator.prewarmStateForTesting(target), .cold, "拆除后旧结果不可用")
  }

  /// 播放被可用性检查拒绝时也要停掉已经排上的预热计时。
  func testRejectedPlayCancelsPendingPrewarm() async throws {
    configureResumableEpisode()
    let service = makeService()
    let coordinator = makeCoordinator(
      service, prewarmTiming: PlaybackPrewarmTiming(focusDelay: .milliseconds(300)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    XCTAssertTrue(coordinator.hasPendingPrewarmFocusForTesting)

    // 同一会话里确认的版本低于应用内播放要求：可用性拒绝也要先停掉预热计时。
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.5")
    coordinator.play(target, prewarm: true)
    XCTAssertEqual(coordinator.failure?.message, PlaybackError.backendTooOld.errorDescription)
    XCTAssertFalse(coordinator.hasPendingPrewarmFocusForTesting, "被拒绝的播放也要停掉预热计时")
  }

  /// 聚焦后、计时到点前应用内播放变为不可用（同一会话确认的版本过低）：到点也不该再预热。
  func testPrewarmStopsWhenInAppPlaybackBecomesUnavailableBeforeTheTimer() async throws {
    configureResumableEpisode()
    let service = makeService()
    let coordinator = makeCoordinator(
      service, prewarmTiming: PlaybackPrewarmTiming(focusDelay: .milliseconds(20)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    XCTAssertTrue(coordinator.hasPendingPrewarmFocusForTesting, "预热计时已经排上")
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.5")
    XCTAssertTrue(coordinator.reporterForTesting.scope.canContinue, "同一会话改设置不该作废作用域")

    try await Task.sleep(for: .milliseconds(300))
    XCTAssertTrue(
      PlaybackURLProtocol.stub.requests().isEmpty,
      "应用内播放不可用了，到点也不该再预热：\(PlaybackURLProtocol.stub.requests())")
  }

  /// 电影预热在途超时：放行起播，显示信息回退到媒体服务器，作品编号缺失。
  func testMoviePrewarmTimeoutFallsBackToServerMetadata() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = [
        "lan.playback-tests.local|m1":
          #"{"Id":"m1","Type":"Movie","Name":"Emby 片名","ProviderIds":{"Tmdb":"777"}}"#
      ]
      $0.mediaDetails = [
        "/api/v1/media/777": #"{"tmdb_id":777,"source":"themoviedb","type":"电影","title":"MP 片名"}"#
      ]
      $0.playbackInfo = Self.playbackInfo()
    }
    let gate = DispatchSemaphore(value: 0)
    PlaybackURLProtocol.stub.configure { $0.mediaDetailGate = gate }
    defer { gate.signal() }
    let coordinator = makeCoordinator(
      makeService(),
      prewarmTiming: PlaybackPrewarmTiming(focusDelay: .milliseconds(20), metadataTimeout: .milliseconds(200)))
    let target = PlaybackTarget.serverItem(serverName: "emby", itemID: "m1")
    coordinator.focusPrewarm(target)
    try await waitUntil { PlaybackURLProtocol.stub.requests().contains { $0.url.path == "/api/v1/media/777" } }

    coordinator.play(target, prewarm: true)
    try await waitUntil { coordinator.session != nil || coordinator.failure != nil }
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(coordinator.session?.titles.primary, "Emby 片名", "预热超时，显示信息回退到服务器")
    XCTAssertNil(coordinator.session?.playback.workTMDBID, "作品编号也随预热一起缺失")
    XCTAssertEqual(coordinator.session?.startupPrewarmForTesting, .inFlight)

    coordinator.endCurrentSession()
    gate.signal()
    PlaybackURLProtocol.stub.configure { $0.mediaDetailGate = nil }
    try await waitUntil { !coordinator.isWaitingForPrewarmForTesting }
  }

  /// 预热缓存期内条目类型变了（单集变电影）：起播不能把单集上下文挂到电影上。
  func testPrewarmEpisodeContextIsNotAttachedToAMovie() async throws {
    configureResumableEpisode()
    let coordinator = makeCoordinator(
      makeService(), prewarmTiming: PlaybackPrewarmTiming(focusDelay: .milliseconds(20)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitForPrewarm(coordinator, target, .hit)

    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e1"] =
        #"{"Id":"e1","Type":"Movie","Name":"变成电影","ProviderIds":{"Tmdb":"888"}}"#
    }
    await run(coordinator, target, prewarm: true)
    XCTAssertNil(coordinator.failure)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.item.kind, .movie)
    XCTAssertNil(session.episode, "类型变了就不能挂单集上下文")
    XCTAssertEqual(session.startupPrewarmForTesting, .cold, "上下文没挂上，日志不能写命中")
    coordinator.endCurrentSession()
  }

  /// 反向的类型变化：预热缓存的是电影信息，入口却是单集。不能把电影显示信息交给这一集，
  /// 也不能因此跳过这一集的剧集上下文。
  func testPrewarmMovieResultIsNotUsedForAnEpisodeEntry() async throws {
    configureResumableEpisode()
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e1"] =
        #"{"Id":"e1","Type":"Movie","Name":"Emby 电影","ProviderIds":{"Tmdb":"777"}}"#
      $0.mediaDetails["/api/v1/media/777"] =
        #"{"tmdb_id":777,"source":"themoviedb","type":"电影","title":"MP 电影","poster_path":"/mp-movie.jpg"}"#
    }
    let coordinator = makeCoordinator(
      makeService(), prewarmTiming: PlaybackPrewarmTiming(focusDelay: .milliseconds(20)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitForPrewarm(coordinator, target, .hit)

    // 10 分钟缓存期内条目变回单集：预热拿到的是电影信息，不能交给这个入口。
    configureResumableEpisode()
    await run(coordinator, target, prewarm: true)
    XCTAssertNil(coordinator.failure)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.item.kind, .episode)
    XCTAssertEqual(session.episode?.episode.tmdbEpisodeID, 12, "类型对不上要按冷起播重新认这一集")
    XCTAssertEqual(session.playback.workTMDBID, 100, "作品编号要来自这一集所属的剧")
    XCTAssertEqual(session.playback.moviePilot?.title, "MP 集名", "显示信息要来自这一集")
    XCTAssertEqual(session.startupPrewarmForTesting, .cold, "没用到预热结果，日志不能写命中")
    coordinator.endCurrentSession()
  }

  /// 电影聚焦预热只存显示信息：起播不再查 MoviePilot 详情。
  func testMoviePrewarmReusesResolvedMetadata() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = [
        "lan.playback-tests.local|m1":
          #"{"Id":"m1","Type":"Movie","Name":"Emby 片名","ProviderIds":{"Tmdb":"777"}}"#
      ]
      $0.mediaDetails = [
        "/api/v1/media/777": #"{"tmdb_id":777,"source":"themoviedb","type":"电影","title":"MP 片名"}"#
      ]
      $0.playbackInfo = Self.playbackInfo()
    }
    let service = makeService()
    let coordinator = makeCoordinator(
      service, prewarmTiming: PlaybackPrewarmTiming(focusDelay: .milliseconds(20)))
    let target = PlaybackTarget.serverItem(serverName: "emby", itemID: "m1")
    coordinator.focusPrewarm(target)
    try await waitForPrewarm(coordinator, target, .hit)
    // 预热之后让 MoviePilot 详情读不到：起播只能用预热的结果，现查会退回服务器的片名。
    service.sessionScope.mediaDetailCache.invalidateAll()
    PlaybackURLProtocol.stub.configure { $0.mediaDetails = [:] }

    await run(coordinator, target, prewarm: true)
    XCTAssertNil(coordinator.failure)
    XCTAssertEqual(coordinator.session?.titles.primary, "MP 片名", "显示信息来自预热，不是起播现查的")
    XCTAssertEqual(coordinator.session?.playback.workTMDBID, 777, "作品 TMDB 编号也来自预热")
    XCTAssertEqual(coordinator.session?.startupPrewarmForTesting, .hit)
    coordinator.endCurrentSession()
  }

  private func configurePrewarmMovie() {
    configureResumableEpisode()
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e1"] = #"{"Id":"e1","Type":"Movie","Name":"Emby 电影","ProviderIds":{"Tmdb":"777"}}"#
      $0.mediaDetails["/api/v1/media/777"] = #"{"tmdb_id":777,"source":"themoviedb","type":"电影","title":"MP 电影"}"#
    }
  }

  func testPrewarmedMovieCardResolvesFreshEpisodeMetadata() async throws {
    configurePrewarmMovie()
    let coordinator = makeCoordinator(makeService(), prewarmTiming: .init(focusDelay: .milliseconds(5)))
    let target = PlaybackTarget.serverItem(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitForPrewarm(coordinator, target, .hit)
    configureResumableEpisode()
    await run(coordinator, target, prewarm: true)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.item.kind, .episode)
    XCTAssertEqual(session.playback.moviePilot?.title, "MP 集名")
    XCTAssertEqual(session.trackKey, .tmdb(TMDBRef(type: "tv", id: 100)))
    XCTAssertEqual(session.startupPrewarmForTesting, .cold)
    coordinator.endCurrentSession()
  }

  func testMoviePrewarmRejectsChangedExternalID() async throws {
    configurePrewarmMovie()
    let coordinator = makeCoordinator(makeService(), prewarmTiming: .init(focusDelay: .milliseconds(5)))
    let target = PlaybackTarget.serverItem(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitForPrewarm(coordinator, target, .hit)
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e1"] = #"{"Id":"e1","Type":"Movie","Name":"Emby 新电影","ProviderIds":{"Tmdb":"888"}}"#
      $0.mediaDetails["/api/v1/media/888"] = #"{"tmdb_id":888,"source":"themoviedb","type":"电影","title":"新电影"}"#
    }
    await run(coordinator, target, prewarm: true)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.trackKey, .tmdb(TMDBRef(type: "movie", id: 888)))
    XCTAssertEqual(session.playback.moviePilot?.title, "新电影")
    XCTAssertEqual(session.playback.workTMDBID, 888)
    XCTAssertEqual(session.startupPrewarmForTesting, .cold)
    coordinator.endCurrentSession()
  }

  func testPlayRejectsWrongFileReturnedByServerAfterPrewarm() async throws {
    configurePrewarmMovie()
    let coordinator = makeCoordinator(makeService(), prewarmTiming: .init(focusDelay: .milliseconds(5)))
    let target = PlaybackTarget.serverItem(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitForPrewarm(coordinator, target, .hit)
    PlaybackURLProtocol.stub.configure { $0.items["\(Self.lan)|e1"] = Self.movie(id: "other") }
    await run(coordinator, target, prewarm: true)
    XCTAssertNil(coordinator.session)
    XCTAssertNotNil(coordinator.failure)
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/PlaybackInfo") })
  }

  private func checkMoviePlaybackInfoWhileDetailIsPending(warm: Bool) async throws {
    configurePrewarmMovie()
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.mediaDetailGate = gate }
    let coordinator = makeCoordinator(makeService(), prewarmTiming: .init(focusDelay: .milliseconds(5)))
    let target = PlaybackTarget.serverItem(serverName: "emby", itemID: "e1")
    func reading() -> Bool { PlaybackURLProtocol.stub.requests().contains { $0.url.path == "/api/v1/media/777" } }
    if warm {
      coordinator.focusPrewarm(target)
      try await waitUntil { reading() }
    }
    coordinator.play(target, prewarm: true)
    try await waitUntil {
      reading() && PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/PlaybackInfo") }
    }
    XCTAssertNil(coordinator.session, "收到辅助信息或达到等待上限后才交给播放器")
    gate.signal()
    await coordinator.resolveTaskForTesting?.value
    XCTAssertEqual(coordinator.session?.titles.primary, "MP 电影")
    coordinator.endCurrentSession()
  }

  func testColdMovieStartsPlaybackInfoBeforeMetadataReturns() async throws {
    try await checkMoviePlaybackInfoWhileDetailIsPending(warm: false)
  }

  func testInFlightMoviePrewarmDoesNotBlockPlaybackInfo() async throws {
    try await checkMoviePlaybackInfoWhileDetailIsPending(warm: true)
  }

  func testInvalidatedPrewarmDoesNotBypassNewFocusDelayOnSameCard() async throws {
    configureResumableEpisode()
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.mediaDetailGate = gate }
    let coordinator = makeCoordinator(makeService(), prewarmTiming: .init(focusDelay: .milliseconds(500)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitUntil { mediaDetailReads() == 1 }
    coordinator.focusPrewarm(nil)
    coordinator.episodeIndexRefreshes.send(100)
    XCTAssertEqual(coordinator.prewarmStateForTesting(target), .cold)
    coordinator.focusPrewarm(target)
    gate.signal()
    try await waitUntil {
      PlaybackURLProtocol.stub.requests().contains { $0.url.path == "/api/v1/tmdb/100/1" }
    }
    try await waitUntilStubRequestsSettle()
    XCTAssertTrue(coordinator.hasPendingPrewarmFocusForTesting)
    coordinator.focusPrewarm(nil)
    XCTAssertEqual(seriesItemReads(), 1, "新焦点在计时到点前移走，作废的旧任务不应再发起整剧请求")
    XCTAssertEqual(coordinator.prewarmStateForTesting(target), .cold)
  }

  func testPrewarmDoesNotCrossAccountSwitchBackToOriginalProfile() async throws {
    configureResumableEpisode()
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.mediaDetailGate = gate }
    let service = makeSessionOwnedPlaybackService()
    let coordinator = service.sessionScope.playbackCoordinator
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitUntil { mediaDetailReads() == 1 }
    let before = PlaybackURLProtocol.stub.requests().count
    replacePlaybackAccount(on: service, switchingUser: true)
    replacePlaybackAccount(on: service, switchingUser: false)
    let next = service.sessionScope.playbackCoordinator
    XCTAssertFalse(coordinator === next)
    gate.signal()
    try await waitUntilStubRequestsSettle()
    XCTAssertEqual(PlaybackURLProtocol.stub.requests().count, before)
    XCTAssertEqual(next.prewarmStateForTesting(target), .cold)
    XCTAssertEqual(coordinator.prewarmStateForTesting(target), .cold)
  }

  func testPrewarmUsesFreshPositionAndExpiresAfterWriteback() async throws {
    configureResumableEpisode()
    let coordinator = makeCoordinator(makeService(), prewarmTiming: .init(focusDelay: .milliseconds(5)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitForPrewarm(coordinator, target, .hit)
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e1"] = #"{"Id":"e1","Type":"Episode","Name":"Emby 集名","SeriesId":"s1","SeriesName":"Emby 剧名","ParentIndexNumber":1,"IndexNumber":2,"ProviderIds":{"Tmdb":"12"},"RunTimeTicks":72000000000,"UserData":{"PlaybackPositionTicks":4200000000,"IsFavorite":true}}"#
    }
    await run(coordinator, target, prewarm: true)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.startSeconds, 420)
    let panel = try await coordinator.playableEpisodes(inSeason: 1, from: session.playback)
    XCTAssertFalse(panel.isEmpty)
    session.itemDidLoadForTesting()
    await coordinator.reporterForTesting.waitForQueued()
    coordinator.endSession(session)
    try await waitForPrewarm(coordinator, target, .cold)
    XCTAssertTrue(PlaybackURLProtocol.stub.requests().contains { "\($0.method) \($0.url.path)" == "POST /Users/u-admin/Items/e1/UserData" })
    let previousReads = seriesItemReads()
    coordinator.focusPrewarm(target)
    try await waitForPrewarm(coordinator, target, .hit)
    XCTAssertEqual(seriesItemReads(), previousReads + 1)
  }

  /// 条目 ID、季号和集号都没变，所属剧变了。播完重查下一集也必须沿用起播时的正确剧集。
  private func checkReassignedEpisode(warm: Bool) async throws {
    configureResumableEpisode()
    let coordinator = makeCoordinator(makeService(), prewarmTiming: .init(focusDelay: .milliseconds(5)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    if warm {
      coordinator.focusPrewarm(target)
      try await waitForPrewarm(coordinator, target, .hit)
    }
    PlaybackURLProtocol.stub.configure {
      // 新条目没有单集 TMDB 编号，必须凭所属剧识别冲突。
      $0.items["\(Self.lan)|e1"] = #"{"Id":"e1","Type":"Episode","Name":"新剧第 2 集","SeriesId":"s2","SeriesName":"新剧","ParentIndexNumber":1,"IndexNumber":2}"#
      $0.items["\(Self.lan)|s2"] = Self.series(id: "s2", tmdb: "200")
      $0.providerSearch["\(Self.lan)|tmdb.200"] = Self.series(id: "s2", tmdb: "200")
      $0.mediaDetails["/api/v1/media/200"] = #"{"tmdb_id":200,"source":"themoviedb","type":"电视剧","title":"新剧","season_info":[{"season_number":1}]}"#
      $0.tmdbEpisodes["/api/v1/tmdb/100/1"] = #"[{"id":12,"episode_number":2,"name":"旧二"},{"id":13,"episode_number":3,"name":"旧三"}]"#
      $0.tmdbEpisodes["/api/v1/tmdb/200/1"] = #"[{"id":22,"episode_number":2,"name":"新二"},{"id":23,"episode_number":3,"name":"新三"}]"#
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(Self.embyEpisode("old3", season: 1, episode: 3, tmdb: 13))
      $0.episodes["\(Self.lan)|s2"] = Self.embyEpisodes(
        Self.embyEpisode("e1", season: 1, episode: 2, tmdb: 22), Self.embyEpisode("new3", season: 1, episode: 3, tmdb: 23))
    }
    await run(coordinator, target, prewarm: true)
    let session = try XCTUnwrap(coordinator.session)
    defer { coordinator.endCurrentSession() }
    XCTAssertEqual(session.item.seriesID, "s2")
    XCTAssertEqual(session.trackKey, .tmdb(TMDBRef(type: "tv", id: 200)))
    XCTAssertEqual(session.episode?.context.libraryItem?.itemID, "s2")
    let next = try await coordinator.adjacentEpisode(.next, from: session.playback, refresh: true)
    guard case .play(let entry, _) = next else { return XCTFail("应能接新剧第 3 集，实际 \(next)") }
    XCTAssertEqual(entry.item.id, "new3")
  }

  func testColdStartUsesNewSeriesForQueueAndTrackMemory() async throws {
    try await checkReassignedEpisode(warm: false)
  }

  func testPrewarmRejectsOldSeriesForQueueAndTrackMemory() async throws {
    try await checkReassignedEpisode(warm: true)
  }

  func testPrewarmRechecksNumbersAndDateWhenEpisodeIDIsMissing() async throws {
    let cases: [(Int, Int, String, Int?)] = [(1, 1, "2024-01-01", 11), (1, 2, "2024-06-08", nil), (2, 2, "2024-01-08", nil)]
    for (season, number, date, expected) in cases {
      configureResumableEpisode()
      let coordinator = makeCoordinator(makeService(), prewarmTiming: .init(focusDelay: .milliseconds(5)))
      defer { coordinator.endCurrentSession() }
      let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
      coordinator.focusPrewarm(target)
      try await waitForPrewarm(coordinator, target, .hit)
      PlaybackURLProtocol.stub.configure {
        $0.items["\(Self.lan)|e1"] =
          #"{"Id":"e1","Type":"Episode","SeriesId":"s1","ParentIndexNumber":\#(season),"IndexNumber":\#(number),"PremiereDate":"\#(date)"}"#
      }
      await run(coordinator, target, prewarm: true)
      let session = try XCTUnwrap(coordinator.session)
      XCTAssertEqual(session.startupPrewarmForTesting, .cold)
      XCTAssertEqual(session.episode?.episode.tmdbEpisodeID, expected)
    }
  }

  func testPrewarmRejectsChangedEpisodeIDWithinSameSeries() async throws {
    configureResumableEpisode()
    let coordinator = makeCoordinator(makeService(), prewarmTiming: .init(focusDelay: .milliseconds(5)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitForPrewarm(coordinator, target, .hit)
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e1"] = #"{"Id":"e1","Type":"Episode","SeriesId":"s1","ParentIndexNumber":1,"IndexNumber":2,"ProviderIds":{"Tmdb":"11"}}"#
    }
    await run(coordinator, target, prewarm: true)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.episode?.episode.tmdbEpisodeID, 11)
    XCTAssertEqual(session.playback.moviePilot?.title, "第一集")
    XCTAssertEqual(session.startupPrewarmForTesting, .cold)
    coordinator.endCurrentSession()
  }

  private enum PrewarmDuringConfiguration { case success, miss, timeout }

  /// 按下时的同一轮预热可以在读配置期间结束，也可能到起播时仍没有结果。
  private func checkPrewarmDuringConfiguration(_ outcome: PrewarmDuringConfiguration) async throws {
    configureResumableEpisode()
    let detail = DispatchSemaphore(value: 0)
    let config = DispatchSemaphore(value: 0)
    defer { detail.signal(); config.signal() }
    PlaybackURLProtocol.stub.configure {
      if outcome == .miss { $0.mediaDetails["/api/v1/media/100"] = "{}" }
      $0.mediaDetailGate = detail
    }
    let service = makeService()
    let coordinator = makeCoordinator(service, prewarmTiming: .init(focusDelay: .milliseconds(5), contextTimeout: .milliseconds(150)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitUntil { mediaDetailReads() == 1 }
    service.sessionScope.mediaServerConfigCache.invalidateAll()
    PlaybackURLProtocol.stub.configure { $0.mediaServersGate = config }
    XCTAssertEqual(coordinator.prewarmStateForTesting(target), .inFlight)
    coordinator.play(target, prewarm: true)
    try await waitUntil { PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/MediaServers") }.count == 2 }
    if outcome != .timeout {
      detail.signal()
      try await waitForPrewarm(coordinator, target, outcome == .success ? .hit : .cold)
    }
    PlaybackURLProtocol.stub.configure { $0.mediaDetailGate = nil; $0.mediaServersGate = nil }
    if outcome != .success { try await Task.sleep(for: .milliseconds(220)) }
    config.signal()
    if outcome == .timeout {
      try await waitUntil { coordinator.session != nil || coordinator.isWaitingForPrewarmForTesting }
      XCTAssertFalse(coordinator.isWaitingForPrewarmForTesting, "配置读取已用完预算，不能从此刻重新计时")
    }
    await coordinator.resolveTaskForTesting?.value
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.startupPrewarmForTesting, .inFlight)
    XCTAssertEqual(session.episode?.episode.tmdbEpisodeID, outcome == .success ? 12 : nil)
    XCTAssertEqual(seriesItemReads(), 1)
    XCTAssertEqual(mediaDetailReads(), 1)
    if outcome == .timeout {
      detail.signal()
      try await waitForPrewarm(coordinator, target, .hit)
      XCTAssertNil(session.episode, "超过等待预算后不再给本次播放补队列")
    }
    coordinator.endCurrentSession()
  }

  func testInFlightMissDuringConfigurationReadDoesNotStartColdLookup() async throws {
    try await checkPrewarmDuringConfiguration(.miss)
  }

  func testInFlightSuccessDuringConfigurationReadReusesQueue() async throws {
    try await checkPrewarmDuringConfiguration(.success)
  }

  func testInFlightTimeoutDuringConfigurationReadDoesNotRestart() async throws {
    try await checkPrewarmDuringConfiguration(.timeout)
  }

  func testCancelPlaybackWhileWaitingForPrewarmKeepsSharedLoad() async throws {
    configureResumableEpisode()
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.mediaDetailGate = gate }
    let coordinator = makeCoordinator(makeService(), prewarmTiming: .init(focusDelay: .milliseconds(5)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitUntil { mediaDetailReads() == 1 }
    coordinator.play(target, prewarm: true)
    let task = try XCTUnwrap(coordinator.resolveTaskForTesting)
    try await waitUntil { coordinator.isWaitingForPrewarmForTesting }
    coordinator.cancelResolving()
    await task.value
    XCTAssertNil(coordinator.session)
    XCTAssertNil(coordinator.failure)
    gate.signal()
    try await waitForPrewarm(coordinator, target, .hit)
    await run(coordinator, target, prewarm: true)
    XCTAssertEqual(coordinator.session?.startupPrewarmForTesting, .hit)
    XCTAssertEqual(coordinator.session?.episode?.episode.tmdbEpisodeID, 12)
    XCTAssertEqual(seriesItemReads(), 1)
    coordinator.endCurrentSession()
  }

  /// 两台同名服务器上的文件、剧和单集 ID 都一样，仅整剧的外部编号不同。
  private func configureReplacementSeries() {
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|s1"] = Self.series(tmdb: "200")
      $0.mediaDetails["/api/v1/media/200"] =
        #"{"tmdb_id":200,"source":"themoviedb","type":"电视剧","title":"新剧","season_info":[{"season_number":1}]}"#
      $0.tmdbEpisodes["/api/v1/tmdb/200/1"] =
        #"[{"id":12,"episode_number":2,"name":"新服务器集名","air_date":"2024-01-08"}]"#
    }
  }

  private func playbackTokens(_ suffix: String) -> [String] {
    PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix(suffix) }
      .compactMap { $0.headers["X-Emby-Token"] }
  }

  /// 第一轮已经命中，取流才被拒。重读目录后，原缓存不能再给新密钥对应的服务器使用。
  func testPrewarmHitIsRecheckedWhenPlaybackInfoRotatesKey() async throws {
    configureResumableEpisode()
    let service = makeService()
    let coordinator = makeCoordinator(service, prewarmTiming: .init(focusDelay: .milliseconds(5)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitForPrewarm(coordinator, target, .hit)
    try await rotateCachedServerKey(service)
    configureReplacementSeries()
    PlaybackURLProtocol.stub.configure { $0.rejectKeyOnlyOnPathSuffix = "/PlaybackInfo" }

    await run(coordinator, target, prewarm: true)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(playbackTokens("/PlaybackInfo"), ["emby-key", "new-key"])
    XCTAssertEqual(playbackTokens("/Items/s1"), ["emby-key", "new-key"])
    XCTAssertEqual(session.trackKey, .tmdb(TMDBRef(type: "tv", id: 200)))
    XCTAssertEqual(session.episode?.context.tmdbID, 200)
    XCTAssertEqual(session.playback.moviePilot?.title, "新服务器集名")
    XCTAssertEqual(session.startupPrewarmForTesting, .cold)
    coordinator.endCurrentSession()
  }

  /// 原轮还在查详情时换密钥，按下时捕获的旧加载不应占用新一轮的等待时间。
  func testInFlightPrewarmFromOldCatalogDoesNotBlockRetry() async throws {
    configureResumableEpisode()
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.mediaDetailGates["/api/v1/media/100"] = gate }
    let service = makeService()
    let coordinator = makeCoordinator(service, prewarmTiming: .init(focusDelay: .milliseconds(5)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitUntil { mediaDetailReads() == 1 }
    try await rotateCachedServerKey(service)
    configureReplacementSeries()
    coordinator.play(target, prewarm: true)
    try await waitUntil { coordinator.session != nil || coordinator.isWaitingForPrewarmForTesting }
    XCTAssertFalse(coordinator.isWaitingForPrewarmForTesting)
    gate.signal()
    await coordinator.resolveTaskForTesting?.value
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.episode?.context.tmdbID, 200)
    XCTAssertEqual(session.startupPrewarmForTesting, .cold)
    XCTAssertEqual(playbackTokens("/Items/s1"), ["emby-key", "new-key"])
    coordinator.endCurrentSession()
  }

  func testNewFocusDoesNotJoinAnOldServersInFlightLoad() async throws {
    configureResumableEpisode()
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.mediaDetailGates["/api/v1/media/100"] = gate }
    let service = makeService()
    let coordinator = makeCoordinator(service, prewarmTiming: .init(focusDelay: .milliseconds(5)))
    let target = PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitUntil { mediaDetailReads() == 1 }
    try await rotateCachedServerKey(service)
    configureReplacementSeries()
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true)
    XCTAssertEqual(coordinator.prewarmStateForTesting(target), .cold)
    coordinator.focusPrewarm(target)
    try await waitForPrewarm(coordinator, target, .hit)
    gate.signal()
    try await waitUntilStubRequestsSettle()
    await run(coordinator, target, prewarm: true)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.episode?.context.tmdbID, 200)
    XCTAssertEqual(session.startupPrewarmForTesting, .hit)
    XCTAssertEqual(playbackTokens("/Items/s1"), ["emby-key", "new-key"])
    coordinator.endCurrentSession()
  }

  func testMoviePrewarmDoesNotSurviveRemovalAndReadditionOfSameServer() async throws {
    configurePrewarmMovie()
    let service = makeService()
    let coordinator = makeCoordinator(service, prewarmTiming: .init(focusDelay: .milliseconds(5)))
    let target = PlaybackTarget.serverItem(serverName: "emby", itemID: "e1")
    coordinator.focusPrewarm(target)
    try await waitForPrewarm(coordinator, target, .hit)
    PlaybackURLProtocol.stub.configure { $0.mediaServers = "[]" }
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true)
    configurePrewarmMovie()
    service.sessionScope.mediaDetailCache.invalidateAll()
    PlaybackURLProtocol.stub.configure {
      $0.mediaDetails["/api/v1/media/777"] = #"{"tmdb_id":777,"source":"themoviedb","type":"电影","title":"重新加入"}"#
    }
    _ = try await coordinator.playbackServerCatalog(forceRefresh: true)
    await run(coordinator, target, prewarm: true)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.titles.primary, "重新加入")
    XCTAssertEqual(session.startupPrewarmForTesting, .cold)
    coordinator.endCurrentSession()
  }

  func testColdEpisodeMissingFromSeasonDoesNotReadSeriesTwice() async throws {
    configureResumableEpisode()
    PlaybackURLProtocol.stub.configure { $0.tmdbEpisodes["/api/v1/tmdb/100/1"] = "[]" }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverEpisode(serverName: "emby", itemID: "e1"), prewarm: true)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertNil(session.episode)
    XCTAssertEqual(session.playback.moviePilot?.seriesName, "MP 剧名")
    XCTAssertEqual(session.trackKey, .tmdb(TMDBRef(type: "tv", id: 100)))
    XCTAssertEqual(seriesItemReads(), 1)
    XCTAssertEqual(PlaybackURLProtocol.stub.requests().filter { $0.url.path == "/api/v1/tmdb/100/1" }.count, 1)
    coordinator.endCurrentSession()
  }

  private func checkColdDeadlineDuringCatalogRead(episode: Bool) async throws {
    if episode { configureResumableEpisode() } else { configurePrewarmMovie() }
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.mediaServersGate = gate }
    let coordinator = makeCoordinator(
      makeService(), prewarmTiming: .init(contextTimeout: .milliseconds(100), metadataTimeout: .milliseconds(100)))
    let target = episode
      ? PlaybackTarget.serverEpisode(serverName: "emby", itemID: "e1")
      : .serverItem(serverName: "emby", itemID: "e1")
    coordinator.play(target, prewarm: true)
    try await waitUntil { PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/MediaServers") } }
    try await Task.sleep(for: .milliseconds(150))
    gate.signal()
    await coordinator.resolveTaskForTesting?.value
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.startupPrewarmForTesting, .cold)
    XCTAssertNil(session.episode)
    XCTAssertNil(session.playback.moviePilot)
    XCTAssertEqual(seriesItemReads(), 0)
    XCTAssertTrue(moviePilotDetailRequests().isEmpty)
    XCTAssertEqual(playbackTokens("/PlaybackInfo"), ["emby-key"])
    coordinator.endCurrentSession()
  }

  func testColdEpisodeBudgetIncludesInitialCatalogRead() async throws {
    try await checkColdDeadlineDuringCatalogRead(episode: true)
  }

  func testColdMovieBudgetIncludesInitialCatalogRead() async throws {
    try await checkColdDeadlineDuringCatalogRead(episode: false)
  }

  func testColdRetryAfterKeyRotationUsesOriginalDeadline() async throws {
    configureResumableEpisode()
    let service = makeService()
    let coordinator = makeCoordinator(service, prewarmTiming: .init(contextTimeout: .milliseconds(150)))
    try await rotateCachedServerKey(service)
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.mediaServersGate = gate }
    coordinator.play(.serverEpisode(serverName: "emby", itemID: "e1"), prewarm: true)
    try await waitUntil { PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/MediaServers") }.count == 2 }
    try await Task.sleep(for: .milliseconds(200))
    gate.signal()
    await coordinator.resolveTaskForTesting?.value
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.startupPrewarmForTesting, .cold)
    XCTAssertNil(session.episode)
    XCTAssertEqual(seriesItemReads(), 0, "重算目录不能给新密钥再开一轮等待")
    XCTAssertEqual(playbackTokens("/PlaybackInfo"), ["new-key"])
    coordinator.endCurrentSession()
  }

  /// 已有的详情不需要发请求。服务器目录耗尽辅助查询时间后，仍应按详情页的信息显示。
  func testExpiredMetadataBudgetKeepsMovieDetailFromPage() async throws {
    configureRecentMovie(tmdb: "222")
    let detail = MediaInfo(
      tmdb_id: 222, source: "themoviedb", title: "详情页片名", type: "电影", overview: "详情页简介", vote_average: 7.7)
    let coordinator = makeCoordinator(makeService(), prewarmTiming: .init(metadataTimeout: .zero))
    coordinator.play(.serverItem(serverName: "emby", itemID: "m1"), media: detail)
    await coordinator.resolveTaskForTesting?.value
    let shown = BaseItemDto.playback(try XCTUnwrap(coordinator.session).playback)
    XCTAssertEqual(shown.name, "详情页片名")
    XCTAssertEqual(shown.overview, "详情页简介")
    XCTAssertEqual(shown.communityRating, 7.7)
    XCTAssertTrue(moviePilotDetailRequests().isEmpty)
    coordinator.endCurrentSession()
  }

  func testExpiredMetadataBudgetUsesOnlyMatchingCachedEpisode() async throws {
    let service = makeService()
    configureRecentEpisode(premiere: "2024-01-08T00:00:00.0000000Z")
    let detail = MediaInfo(tmdb_id: 100, source: "themoviedb", title: "详情页剧名", type: "电视剧")
    _ = try await service.fetchTmdbEpisodes(tmdbID: 100, season: 1, episodeGroup: nil)
    let coordinator = makeCoordinator(service, prewarmTiming: .init(metadataTimeout: .zero))
    for (premiere, name, still) in [
      ("2024-01-08", "MP 集名", "mp-still.jpg"),
      ("2019-06-01", "Emby 集名", "Primary"),
    ] {
      configureRecentEpisode(premiere: premiere + "T00:00:00.0000000Z")
      coordinator.play(.serverItem(serverName: "emby", itemID: "e1", fileOnly: true), media: detail)
      await coordinator.resolveTaskForTesting?.value
      let session = try XCTUnwrap(coordinator.session)
      let shown = BaseItemDto.playback(session.playback)
      XCTAssertEqual(shown.name, name)
      XCTAssertEqual(shown.landscapeImageURL?.lastPathComponent, still)
      XCTAssertEqual(shown.seriesName, "详情页剧名")
      XCTAssertNil(session.episode)
      coordinator.endCurrentSession()
    }
    XCTAssertEqual(Self.seasonListRequests(), ["/api/v1/tmdb/100/1"])
  }

  func testExpiredMetadataBudgetKeepsSeriesDetailWithoutSeasonLookup() async throws {
    configureResumableEpisode()
    let detail = MediaInfo(
      tmdb_id: 100, source: "themoviedb", title: "详情页剧名", type: "电视剧",
      poster_path: "https://image.tmdb.org/t/p/original/series-from-detail.jpg")
    let coordinator = makeCoordinator(makeService(), prewarmTiming: .init(metadataTimeout: .zero))
    coordinator.play(.serverItem(serverName: "emby", itemID: "e1"), media: detail)
    await coordinator.resolveTaskForTesting?.value
    let session = try XCTUnwrap(coordinator.session)
    let shown = BaseItemDto.playback(session.playback)
    XCTAssertEqual(shown.seriesName, "详情页剧名")
    XCTAssertEqual(shown.portraitImageURL?.lastPathComponent, "series-from-detail.jpg")
    XCTAssertEqual(shown.name, "Emby 集名")
    XCTAssertNil(session.episode)
    XCTAssertEqual(seriesItemReads(), 0)
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path == "/api/v1/tmdb/100/1" })
    coordinator.endCurrentSession()
  }

  private func checkResumeFileReplacedBySeries(warm: Bool, movie: Bool = false) async throws {
    if movie { configurePrewarmMovie() } else { configureResumableEpisode() }
    let coordinator = makeCoordinator(makeService(), prewarmTiming: .init(focusDelay: .milliseconds(5)))
    let target: PlaybackTarget = movie
      ? .serverItem(serverName: "emby", itemID: "e1", fileOnly: true)
      : .serverEpisode(serverName: "emby", itemID: "e1")
    if warm {
      coordinator.focusPrewarm(target)
      try await waitForPrewarm(coordinator, target, .hit)
    }
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e1"] = Self.series(id: "e1", tmdb: "200")
      $0.episodes["\(Self.lan)|e1"] = Self.embyEpisodes(Self.embyEpisode("other-file", season: 1, episode: 1, tmdb: 21))
    }
    await run(coordinator, target, prewarm: true)
    XCTAssertNil(coordinator.session)
    XCTAssertNotNil(coordinator.failure)
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains {
      $0.url.path.hasSuffix("/Episodes") || $0.url.path.hasSuffix("/PlaybackInfo")
    }, "续播文件消失后，不能按整剧重选另一份文件")
    coordinator.endCurrentSession()
  }

  func testPrewarmedEpisodeReplacedBySeriesDoesNotSelectAnotherFile() async throws {
    try await checkResumeFileReplacedBySeries(warm: true)
  }

  func testColdEpisodeReplacedBySeriesDoesNotSelectAnotherFile() async throws {
    try await checkResumeFileReplacedBySeries(warm: false)
  }

  func testPrewarmedMovieReplacedBySeriesDoesNotSelectAnotherFile() async throws {
    try await checkResumeFileReplacedBySeries(warm: true, movie: true)
  }

  func testDoubanHeaderResumeKeepsTheChosenFileWithoutPrewarming() async throws {
    enableInAppPlaybackPreferenceForTest()
    configureResumableEpisode()
    PlaybackURLProtocol.stub.configure {
      $0.mediaServerExists = #"{"success":true,"data":{"item":{"id":"s1","server":"emby"}}}"#
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(Self.watchedEpisode("e1", episode: 2, tmdb: 12, position: 1800))
    }
    let service = makeSessionOwnedPlaybackService()
    let detail = MediaInfo(
      tmdb_id: 100, douban_id: "3500", source: "douban", media_id: "3500", title: "长风渡", type: "电视剧")
    let model = MediaDetailViewModel(detail: detail, apiService: service)
    defer { model.cancelForPop() }
    model.applyFullDetail(detail)
    try await waitUntil { model.seriesPlayAction != nil }
    let coordinator = service.sessionScope.playbackCoordinator
    let destination = try XCTUnwrap(coordinator.serverPoolForTesting.currentServer(named: "emby")?.destination)
    guard case .play(let selected)? = model.seriesPlayAction?.action else { return XCTFail("应按观看进度续播") }
    XCTAssertEqual(selected, .serverItem(serverName: "emby", itemID: "e1", destination: destination, fileOnly: true))
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e1"] = Self.series(id: "e1", tmdb: "200")
      $0.episodes["\(Self.lan)|e1"] = Self.embyEpisodes(Self.embyEpisode("other-file", season: 1, episode: 1, tmdb: 21))
    }
    model.playFromHeader(try XCTUnwrap(model.inAppPlaybackTarget))
    try await waitUntil { coordinator.session != nil || coordinator.failure != nil }
    XCTAssertNil(coordinator.session)
    XCTAssertNotNil(coordinator.failure)
    XCTAssertTrue(playbackTokens("/PlaybackInfo").isEmpty)

    coordinator.failure = nil
    try await replaceLibraryServer(coordinator)
    model.playFromHeader(try XCTUnwrap(model.inAppPlaybackTarget))
    await coordinator.resolveTaskForTesting?.value
    assertStalePlaybackStopped(coordinator)
    coordinator.endCurrentSession()
  }

  /// 首页仍然显示旧卡。原地址读文件返回 401，重读配置后可能是原服务器的新密钥，也可能已经是另一台。
  private func checkHomeResumeAfterKeyRejection(focus: Bool, replaced: Bool) async throws {
    enableInAppPlaybackPreferenceForTest()
    configureResumableEpisode()
    PlaybackURLProtocol.stub.configure {
      $0.mediaDetails["/api/v1/mediaserver/playing"] =
        #"[{"id":"card","item_id":"e1","title":"原剧","type":"电视剧","server_type":"emby","percent":22}]"#
    }
    let service = makeSessionOwnedPlaybackService()
    let coordinator = service.sessionScope.playbackCoordinator
    let home = HomeViewModel(apiService: service)
    await home.refreshContinueWatching()
    let card = try XCTUnwrap(home.continueWatching.first)
    let origin = try XCTUnwrap(home.mediaServerDestination(named: "emby"))
    guard case .play(let target) = home.continueWatchingAction(for: card, server: "emby") else {
      return XCTFail("已显示的原剧单集应能在应用内续播")
    }
    try await rotateCachedServerKey(service)
    PlaybackURLProtocol.stub.configure {
      $0.rejectKeyOnlyOnPathSuffix = "/Items/e1"
      if replaced {
        $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.nas2, key: "new-key"))]"
        $0.items["\(Self.nas2)|e1"] =
          #"{"Id":"e1","Type":"Episode","Name":"另一部剧","SeriesId":"another","ParentIndexNumber":4,"IndexNumber":3,"ProviderIds":{"Tmdb":"6789"}}"#
        $0.items["\(Self.nas2)|another"] = Self.series(id: "another", tmdb: "222")
        $0.mediaDetails["/api/v1/media/222"] =
          #"{"tmdb_id":222,"source":"themoviedb","type":"电视剧","title":"另一部剧"}"#
      }
    }
    if focus {
      home.focusContinueWatchingPrewarm(card, server: "emby")
      try await waitUntil { !coordinator.hasPendingPrewarmFocusForTesting }
      XCTAssertEqual(playbackTokens("/Items/e1"), ["emby-key"])
      XCTAssertEqual(PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/MediaServers") }.count, 2)
      if replaced {
        home.focusContinueWatchingPrewarm(card, server: "emby")
        try await waitUntil { !coordinator.hasPendingPrewarmFocusForTesting }
        XCTAssertEqual(playbackTokens("/Items/e1"), ["emby-key"], "再次聚焦旧卡同样不能向新服发出旧 ID")
        let info = await home.continueWatchingMediaInfo(for: card, server: "emby")
        XCTAssertEqual(info?.title, "原剧", "旧卡长按详情或搜索应按原片名识别")
        XCTAssertNil(info?.tmdb_id)
        XCTAssertEqual(playbackTokens("/Items/e1"), ["emby-key"])
      }
    }
    await run(coordinator, target, prewarm: true)
    if replaced {
      XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.host == Self.nas2 })
      XCTAssertNil(coordinator.session)
      XCTAssertEqual(coordinator.failure?.message, PlaybackServerPool.CatalogChange.superseded.errorDescription)
      if focus {
        PlaybackURLProtocol.stub.configure {
          $0.mediaDetails["/api/v1/mediaserver/playing"] =
            #"[{"id":"card","item_id":"e1","title":"另一部剧","type":"电视剧","server_type":"emby","percent":22}]"#
        }
        await home.refreshContinueWatching()
        let stale = await home.continueWatchingMediaInfo(for: card, server: "emby", origin: origin)
        XCTAssertEqual(stale?.title, "原剧", "刷新后旧菜单仍然属于旧卡")
        XCTAssertEqual(playbackTokens("/Items/e1"), ["emby-key"])
        let fresh = try XCTUnwrap(home.continueWatching.first)
        let info = await home.continueWatchingMediaInfo(for: fresh, server: "emby")
        XCTAssertEqual(info?.tmdb_id, 222, "刷新后的新卡能识别到新服同号条目")
      }
    } else {
      XCTAssertEqual(playbackTokens("/PlaybackInfo"), ["new-key"])
      XCTAssertEqual(coordinator.session?.episode?.context.tmdbID, 100)
    }
    coordinator.endCurrentSession()
  }

  func testHomePrewarmUnauthorizedCannotTransferOldCardToNewAddress() async throws {
    try await checkHomeResumeAfterKeyRejection(focus: true, replaced: true)
  }

  func testHomeColdStartUnauthorizedCannotTransferOldCardToNewAddress() async throws {
    try await checkHomeResumeAfterKeyRejection(focus: false, replaced: true)
  }

  func testHomePrewarmUnauthorizedAllowsNewKeyAtSameAddress() async throws {
    try await checkHomeResumeAfterKeyRejection(focus: true, replaced: false)
  }

  /// 起播按外部编号查找条目时不请求版本列表。详情页计算电影进度仍需各版本的时长，
  /// 见 `testMovieProgressViaProviderSearchRequestsMediaSourcesAndUsesMainRuntime`。
  func testStartSearchDoesNotRequestMediaSources() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.providerSearch = [
        "lan.playback-tests.local|tmdb.555": #"{"Id":"m1","Type":"Movie","ProviderIds":{"Tmdb":"555"}}"#
      ]
      $0.playbackInfo = Self.playbackInfo()
    }
    let coordinator = makeCoordinator(makeService())
    let expected = LibraryItemExpectation(media: MediaInfo(tmdb_id: 555, type: "电影"))
    await run(coordinator, .libraryItem(itemID: "m1", expected: expected, owner: "emby"))
    let search = try XCTUnwrap(PlaybackURLProtocol.stub.requests().first { $0.url.path.hasSuffix("/Items") })
    let fields = URLComponents(url: search.url, resolvingAgainstBaseURL: false)?.queryItems?
      .first { $0.name == "Fields" }?.value?.split(separator: ",").map(String.init) ?? []
    XCTAssertTrue(fields.contains("ProviderIds"))
    XCTAssertFalse(fields.contains("MediaSources"), "起播查找不带版本列表")
    coordinator.endCurrentSession()
  }

  /// 条目记 2 小时、所选片源 3 小时：播放界面显示的片长、跳转上限读的片长和写回的看完判定都按 3 小时。
  /// 跳转本身要等播放器就绪才发，测试里播放器打不开测试地址，只能断言跳转上限读的那个值（`MediaSession.item.runtime`）。
  func testExtendedCutUsesSourceRuntimeForDisplaySeekAndWriteBack() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.movie()]
      $0.playbackInfo =
        #"{"PlaySessionId":"ps1","MediaSources":[{"Id":"src1","Container":"mkv","Protocol":"File","RunTimeTicks":108000000000,"MediaStreams":[]}]}"#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    let session = try XCTUnwrap(coordinator.session)
    let screen = MediaSession(session: session, onExit: { _ in }, onSwitchItem: { _, completion in completion(.discarded) })

    XCTAssertEqual(screen.item.runtime, .seconds(10_800), "进度条、剩余时间和跳转上限都读这个值")
    XCTAssertFalse(session.watchProgress(at: 7000).completed, "按条目的 2 小时算会误判看完（7000/7200）")
    XCTAssertTrue(session.watchProgress(at: 9800).completed, "按 3 小时的 90%")

    // 信息面板读播放界面建条目时的那份，片长在建条目时就按所选片源；
    // 起播后播放器读出的时长经 `runtime` 给出（测试里播放器打不开测试地址，读不到时长，取值顺序见 `PlaybackDuration` 的测试）。
    // 播放器的失败与这里无关，接住免得结束会话。
    session.onFailure = { _ in }
    let reporter = coordinator.reporterForTesting
    screen.start()
    let playing = try XCTUnwrap(screen.playbackItem)
    XCTAssertEqual(playing.baseItem.runtime, .seconds(10_800), "播放界面建条目时就按所选片源")
    let info = try XCTUnwrap(
      VideoPlayerSupplementType.info.makeSupplement(for: playing, queue: nil, chapters: screen.chapters)
        as? MediaInfoSupplement)
    XCTAssertEqual(info.item.runtime, .seconds(10_800), "按播放界面建面板的入口建出的信息面板")
    XCTAssertEqual(screen.runtime, .seconds(10_800), "面板的片长、结束时间和跳转上限读这个值")
    screen.stop()
    coordinator.endCurrentSession()
    // 起播上报了开始、退出排进了停止和写回：发完再结束，免得请求落到后面的用例里。
    await reporter.waitForQueued()
  }

  @MainActor
  @Observable
  fileprivate final class VideoSizeBox {
    nonisolated deinit {}
    var size: CGSize = .zero
  }

  /// 字幕延迟面板打开时按实际视频尺寸抬高；起播后刚读出宽银幕尺寸时容器自动跟着更新，切回其他面板时回落。
  func testSubtitleDelayContainerUpdatesHeightWithVideoSize() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.movie()]
      $0.playbackInfo =
        #"{"PlaySessionId":"ps1","MediaSources":[{"Id":"src1","Container":"mkv","Protocol":"File","RunTimeTicks":72000000000,"MediaStreams":[]}]}"#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    let session = try XCTUnwrap(coordinator.session)
    let mediaSession = MediaSession(
      session: session, onExit: { _ in }, onSwitchItem: { _, completion in completion(.discarded) })
    defer {
      mediaSession.stop()
      coordinator.endCurrentSession()
    }

    let box = VideoSizeBox()
    let viewState = VideoPlayer.ViewState()
    let container = VideoPlayer.UIContainerViewController(
      apiService: try XCTUnwrap(session.scope.apiService),
      viewState: viewState,
      mediaSession: mediaSession,
      videoSize: { box.size },
      player: { _ in Color.black.eraseToAnyView() },
      playbackControls: Color.clear.eraseToAnyView()
    )

    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let window = UIWindow(windowScene: scene)
    window.frame = CGRect(x: 0, y: 0, width: 1920, height: 1080)
    window.rootViewController = container
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
    }
    container.view.layoutIfNeeded()
    // 等 `viewDidAppear` 完成 `setupPlayerView()`（生产中在这之前有 `initialHitBlockView` 拦截交互）。
    try await Task.sleep(for: .milliseconds(50))

    let baseExpanded = PlayerPanelLayout.expandedHeight(bottomInset: ViewLayout.platformDefault.edgePadding)
    let baseSubtitleHeight = baseExpanded + PlayerPanelLayout.subtitleOffsetExtraHeight
    let scopeSubtitleHeight =
      baseExpanded
      + PlayerPanelLayout.subtitleAvoidanceExtraHeight(
        in: CGSize(width: 1920, height: 1080),
        videoSize: CGSize(width: 1920, height: 803))

    viewState.presentGuestSupplement(PlaybackAdjustmentSupplement.subtitleOffset)
    XCTAssertEqual(container.supplementHeightForTesting, baseSubtitleHeight, accuracy: 0.5, "尺寸未就绪先按 16:9 基准抬高")

    XCTAssertEqual(scopeSubtitleHeight - baseExpanded, 239.15, accuracy: 0.2, "2.39:1 额外高度 = 基准 114.5 + 黑边上移 124.65")

    // ObservationToken 在下一轮主线程才送达变化，轮询到目标高度或超时。
    func waitForHeight(_ target: CGFloat) async throws {
      for _ in 0 ..< 20 where abs(container.supplementHeightForTesting - target) > 0.5 {
        try await Task.sleep(for: .milliseconds(25))
      }
    }

    box.size = CGSize(width: 1920, height: 803)
    try await waitForHeight(scopeSubtitleHeight)
    XCTAssertEqual(container.supplementHeightForTesting, scopeSubtitleHeight, accuracy: 0.5, "读出 2.39:1 宽银幕尺寸后自动抬高")

    viewState.presentGuestSupplement(PlaybackAdjustmentSupplement.audioOffset)
    XCTAssertEqual(container.supplementHeightForTesting, baseExpanded, accuracy: 0.5, "切到音频延迟后回落到常规面板高度")
  }

  /// 播放界面上的章节：「章节」面板（不显示时为 nil）和播放界面持有的章节列表。
  @MainActor
  private struct ShownChapters {
    let panel: MediaChaptersSupplement?
    let loaded: [ChapterInfo]

    init(_ screen: MediaSession) throws {
      let playing = try XCTUnwrap(screen.playbackItem)
      panel = VideoPlayerSupplementType.chapters.makeSupplement(for: playing, queue: nil, chapters: screen.chapters)
        as? MediaChaptersSupplement
      loaded = screen.chapters.loaded.map(\.chapterInfo)
    }
  }

  /// 按播放界面的入口起播，读出播放器读完文件前、后的章节。
  /// 测试里真实引擎读不到文件，由引擎替身按起播顺序发布文件里的章节（`embedded`）并就绪，
  /// 经播放器的订阅和事件交给播放界面；片长按片源或条目的。
  private func playerChapters(
    _ coordinator: PlaybackCoordinator, _ session: PlaybackSession, embedded: [ServerChapter] = []
  ) async throws -> (beforeRead: ShownChapters, afterRead: ShownChapters) {
    let reporter = coordinator.reporterForTesting
    let (screen, engine) = try await startScreenWithEngineStandIn(session)
    let before = try ShownChapters(screen)
    engine.finishReading(chapters: embedded)
    try await waitUntil { screen.state == .playback }
    let after = try ShownChapters(screen)
    screen.stop()
    coordinator.endCurrentSession()
    await reporter.waitForQueued()
    return (before, after)
  }

  /// 按播放界面的入口起播，播放器的状态、就绪和章节由返回的引擎替身发出。返回时载入已交给引擎。
  private func startScreenWithEngineStandIn(
    _ session: PlaybackSession, startupTiming: DisplayModeGate.Timing = .init()
  ) async throws -> (MediaSession, EngineSignalsStandIn) {
    // 真实引擎打不开测试地址会报失败，与章节无关，接住免得结束会话。
    session.onFailure = { _ in }
    let engine = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: engine.signals)
    session.usePlayerForTesting(player)
    let screen = MediaSession(
      session: session, startupTiming: startupTiming, onExit: { _ in },
      onSwitchItem: { _, completion in completion(.discarded) })
    screen.start()
    try await engine.waitUntilEngineTakesOver(player)
    return (screen, engine)
  }

  /// 读完文件后引擎把章节换算到新的时间轴再发一次（软件解码的时钟按第一帧定下零点、播放中换了解码方式），
  /// 或就绪时还没有章节、之后才发：「章节」面板、进度条刻度和面板里各章节的跳转目标都跟着换。
  /// 引擎重建期间（换音轨不清章节；暂停时回前台会清空章节、先就绪再定下解码方式）显示上次的章节，
  /// 不闪成按片长分段；定下解码方式后跟上新的时间轴。
  func testEmbeddedChaptersRepublishedAfterReadyReachThePanelAndJumpTargets() async throws {
    configureMovie(
      playbackInfo:
        #"{"PlaySessionId":"ps1","MediaSources":[{"Id":"src1","ItemId":"m1","Container":"mkv","Protocol":"File","MediaStreams":[],"Chapters":[]}]}"#
    )
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    let session = try XCTUnwrap(coordinator.session)
    let reporter = coordinator.reporterForTesting
    let (screen, engine) = try await startScreenWithEngineStandIn(session)

    // 就绪时文件里的章节还没发（为空）：按 2 小时片长每 10 分钟分段。
    engine.finishReading(chapters: [])
    try await waitUntil { screen.state == .playback }
    XCTAssertEqual(try XCTUnwrap(ShownChapters(screen).panel).chapters.count, 12, "就绪时没有章节，先按片长分段")

    // 之后发来文件里的章节：替换分段。
    engine.publishChapters([
      ServerChapter(name: "序幕", startSeconds: 0), ServerChapter(name: "正片", startSeconds: 600),
      ServerChapter(name: "终章", startSeconds: 5400),
    ])
    try await waitUntil { (try? ShownChapters(screen).panel?.chapters.count) == 3 }
    let fromFile = try ShownChapters(screen)
    XCTAssertEqual(try XCTUnwrap(fromFile.panel).chapters.map(\.displayTitle), ["序幕", "正片", "终章"])

    // 软件解码的时钟定下零点，章节整体前移 2.5 秒：面板、刻度和跳转目标都换成新的起点。
    engine.publishChapters([
      ServerChapter(name: "序幕", startSeconds: 0), ServerChapter(name: "正片", startSeconds: 597.5),
      ServerChapter(name: "终章", startSeconds: 5397.5),
    ])
    let rebasedStarts: [Duration] = [.zero, .milliseconds(597_500), .milliseconds(5_397_500)]
    try await waitUntil { (try? ShownChapters(screen).panel?.chapters.map(\.startSeconds)) == rebasedStarts }
    let rebased = try ShownChapters(screen)
    let panel = try XCTUnwrap(rebased.panel)
    XCTAssertEqual(panel.chapters.map(\.chapterInfo.startSeconds), rebasedStarts.map(Optional.some), "选中章节时按这个起点跳转")
    XCTAssertEqual(rebased.loaded.map(\.startSeconds), rebasedStarts.map(Optional.some), "播放界面和面板同一份章节")
    XCTAssertEqual(panel.nextChapter(after: .seconds(10))?.startSeconds, .milliseconds(597_500), "跳到下一章的目标")
    XCTAssertEqual(panel.previousChapter(before: .seconds(5399))?.startSeconds, .milliseconds(597_500), "跳到上一章的目标")

    // 换音轨：重建期间显示上次的章节；重建完成后换了解码方式，章节换算回 600、5400 秒。
    let unshifted = [
      ServerChapter(name: "序幕", startSeconds: 0), ServerChapter(name: "正片", startSeconds: 600),
      ServerChapter(name: "终章", startSeconds: 5400),
    ]
    let unshiftedStarts: [Duration] = [.zero, .seconds(600), .seconds(5400)]
    engine.beginReopenKeepingChapters()
    try await waitUntil { screen.state == .preparing }
    XCTAssertEqual(try XCTUnwrap(ShownChapters(screen).panel).chapters.map(\.startSeconds), rebasedStarts, "换音轨期间保留上次的章节")
    engine.finishReopen(chapters: unshifted)
    try await waitUntil { (try? ShownChapters(screen).panel?.chapters.map(\.startSeconds)) == unshiftedStarts }

    // 暂停时回前台：引擎清空章节重新载入，先就绪（暂停），之后才定下解码方式、重新发布章节。
    engine.beginReloadAfterBackgroundTeardown()
    try await waitUntil { screen.state == .preparing }
    XCTAssertEqual(
      try XCTUnwrap(ShownChapters(screen).panel).chapters.map(\.startSeconds), unshiftedStarts, "重新载入时清空的章节不显示")
    engine.becomeReadyPaused()
    try await waitUntil { screen.state == .playback }
    XCTAssertEqual(
      try XCTUnwrap(ShownChapters(screen).panel).chapters.map(\.startSeconds), unshiftedStarts,
      "已就绪但还没定下解码方式：仍是上次的章节，不闪成按片长分段")
    engine.settleRoute(
      chapters: [
        ServerChapter(name: "序幕", startSeconds: 0), ServerChapter(name: "正片", startSeconds: 597.5),
        ServerChapter(name: "终章", startSeconds: 5397.5),
      ], route: .software)
    try await waitUntil { (try? ShownChapters(screen).panel?.chapters.map(\.startSeconds)) == rebasedStarts }

    screen.stop()
    coordinator.endCurrentSession()
    await reporter.waitForQueued()
  }

  private func configureMovie(playbackInfo: String) {
    PlaybackURLProtocol.stub.reset()
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: "lan.playback-tests.local"))]"
      $0.users = #"[{"Id":"u-admin","Name":"admin"}]"#
      $0.items = ["lan.playback-tests.local|m1": Self.movie()]
      $0.playbackInfo = playbackInfo
    }
  }

  private func movieChapters(
    sourceRuntime: String = "", chapters: String = "[]", embedded: [ServerChapter] = []
  ) async throws -> (beforeRead: ShownChapters, afterRead: ShownChapters) {
    configureMovie(
      playbackInfo:
        #"{"PlaySessionId":"ps1","MediaSources":[{"Id":"src1","ItemId":"m1","Container":"mkv","Protocol":"File"\#(sourceRuntime),"MediaStreams":[],"Chapters":\#(chapters)}]}"#
    )
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    return try await playerChapters(coordinator, try XCTUnwrap(coordinator.session), embedded: embedded)
  }

  /// Emby 的章节在所播版本的片源里：一起播就有，不等播放器。按起点排好，片头片尾检测的标记不算章节，
  /// 起点在片尾之后的（文件换了更短的版本、Emby 还没重新分析）不列，有截图的带上截图地址。
  func testEmbyChaptersOfThePlayedSourceShowInThePlayer() async throws {
    let shown = try await movieChapters(
      chapters: #"""
        [
          {"StartPositionTicks":13200000000,"Name":"片尾","MarkerType":"Chapter","ChapterIndex":3},
          {"StartPositionTicks":0,"Name":"片头","MarkerType":"Chapter","ChapterIndex":0},
          {"StartPositionTicks":900000000,"Name":"","MarkerType":"IntroEnd","ChapterIndex":1},
          {"StartPositionTicks":890000000,"Name":"正片","MarkerType":"Chapter","ChapterIndex":2,"ImageTag":"t2"},
          {"StartPositionTicks":108000000000,"Name":"旧版片尾","MarkerType":"Chapter","ChapterIndex":4}]
        """#)

    let chapters = try XCTUnwrap(shown.beforeRead.panel, "服务器有章节时一开始就显示").chapters
    XCTAssertFalse(try XCTUnwrap(shown.beforeRead.panel).isLoading)
    XCTAssertEqual(chapters.map(\.displayTitle), ["片头", "正片", "片尾"], "按起点排序；片头结束标记、2 小时片长之后的章节都不列")
    XCTAssertEqual(chapters.map(\.startSeconds), [.zero, .seconds(89), .seconds(1320)])
    let image = try XCTUnwrap(chapters[1].imageSource?.url)
    XCTAssertEqual(image.path, "/Items/m1/Images/Chapter/2", "截图按 Emby 给的章节序号取")
    XCTAssertEqual(URLComponents(url: image, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "tag" }?.value, "t2")
    XCTAssertNil(image.query?.range(of: "api_key"), "图片地址不带密钥")
    XCTAssertNil(chapters[0].imageSource, "没有截图的章节不带地址，卡片显示占位图标")
    XCTAssertEqual(chapters[0].systemImage, AppSymbol.movie)
    XCTAssertEqual(shown.beforeRead.loaded.map(\.name), ["片头", "正片", "片尾"], "播放界面和面板同一份章节")
    XCTAssertEqual(
      shown.afterRead.panel?.chapters.map(\.displayTitle), ["片头", "正片", "片尾"],
      "播放器读到的内嵌章节不替换服务器的")
  }

  /// 服务器给的默认英文章节名（Emby/Jellyfin/Plex 的 "Chapter 01"）按现有英文转中文规则本地化，真实章节名保真。
  func testDefaultEnglishServerChapterNamesAreLocalized() async throws {
    let shown = try await movieChapters(
      chapters: #"""
        [
          {"StartPositionTicks":0,"Name":"Chapter 01","MarkerType":"Chapter","ChapterIndex":0},
          {"StartPositionTicks":6000000000,"Name":"Chapter 02","MarkerType":"Chapter","ChapterIndex":1},
          {"StartPositionTicks":12000000000,"Name":"片尾","MarkerType":"Chapter","ChapterIndex":2}]
        """#)
    let chapters = try XCTUnwrap(shown.beforeRead.panel).chapters
    XCTAssertEqual(chapters.map(\.displayTitle), ["章节 1", "章节 2", "片尾"], "默认英文名本地化，真实章节名保真")
    XCTAssertEqual(shown.beforeRead.loaded.map(\.name), ["章节 1", "章节 2", "片尾"], "播放界面和面板同一份章节")
  }

  /// 老版本 Emby 不给 `ChapterIndex`、片源也不给 `ItemId`：截图序号按章节在服务器列表里的位置（读不出的条目也占位），
  /// 只有一个版本时截图挂在正在播的条目上。
  func testChapterImagesWithoutIndexOrItemIDFallBackToListPositionAndPlayedItem() async throws {
    configureMovie(
      playbackInfo: #"""
        {"PlaySessionId":"ps1","MediaSources":[{"Id":"src1","Container":"mkv","Protocol":"File","MediaStreams":[],"Chapters":[
          {"StartPositionTicks":0,"Name":"一"},null,
          {"StartPositionTicks":6000000000,"Name":"二","ImageTag":"t"}]}]}
        """#)
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "m1"))
    let shown = try await playerChapters(coordinator, try XCTUnwrap(coordinator.session))
    let chapters = try XCTUnwrap(shown.beforeRead.panel).chapters
    XCTAssertEqual(chapters.map(\.displayTitle), ["一", "二"])
    XCTAssertEqual(chapters[1].imageSource?.url?.path, "/Items/m1/Images/Chapter/2")
  }

  /// 服务器没有章节：「章节」先转圈，等播放器读完文件。文件里有章节就用，没有就按片长每 10 分钟分一段。
  func testWithoutServerChaptersThePlayerWaitsForEmbeddedChaptersThenSplitsEveryTenMinutes() async throws {
    let embedded = try await movieChapters(embedded: [
      ServerChapter(name: "序幕", startSeconds: 0), ServerChapter(name: nil, startSeconds: 1800),
      ServerChapter(name: "终章", startSeconds: 5400),
    ])
    let waiting = try XCTUnwrap(embedded.beforeRead.panel, "播放器读完文件前就显示「章节」，告诉用户会有章节")
    XCTAssertTrue(waiting.isLoading)
    XCTAssertTrue(waiting.chapters.isEmpty, "转圈时还没有章节")
    XCTAssertTrue(embedded.beforeRead.loaded.isEmpty)
    let fromFile = try XCTUnwrap(embedded.afterRead.panel)
    XCTAssertFalse(fromFile.isLoading)
    XCTAssertEqual(fromFile.chapters.map(\.displayTitle), ["序幕", "章节 2", "终章"], "文件里没写名字的按位置命名")
    XCTAssertEqual(embedded.afterRead.loaded.count, 3)

    // 文件里也没有：2 小时按 10 分钟分 12 段，没有截图。
    let none = try await movieChapters()
    let split = try XCTUnwrap(none.afterRead.panel).chapters
    XCTAssertEqual(split.count, 12)
    XCTAssertEqual(split.prefix(3).map(\.displayTitle), ["章节 1", "章节 2", "章节 3"])
    XCTAssertEqual(split.last?.startSeconds, .seconds(6600))
    XCTAssertTrue(split.allSatisfy { $0.imageSource == nil && $0.systemImage == AppSymbol.movie }, "没有截图，显示电影图标")

    // 服务器只给了一个章节：没有可跳的位置，按没有章节处理。
    let single = try await movieChapters(chapters: #"[{"StartPositionTicks":0,"Name":"Chapter 1","MarkerType":"Chapter"}]"#)
    XCTAssertTrue(try XCTUnwrap(single.beforeRead.panel).isLoading, "一个章节不算有章节，等播放器")
    XCTAssertEqual(try XCTUnwrap(single.afterRead.panel).chapters.count, 12)
  }

  /// 自动分段的边界：片尾不足 1 分钟并进前一段，恰好 1 分钟的单独成段；只分得出一段、片长离谱时都不分，「章节」随之消失。
  func testGeneratedChaptersMergeAShortTailAndSkipTooShortOrBrokenDurations() async throws {
    // 20 分 30 秒：0、10 分各一段，最后 30 秒并进第 2 段。
    let tailShown = try await movieChapters(sourceRuntime: #","RunTimeTicks":12300000000"#)
    let tail = try XCTUnwrap(tailShown.afterRead.panel)
    XCTAssertEqual(tail.chapters.map(\.startSeconds), [.zero, .seconds(600)])

    // 11 分、21 分：最后一段恰好 1 分钟，不并。
    let elevenShown = try await movieChapters(sourceRuntime: #","RunTimeTicks":6600000000"#)
    XCTAssertEqual(try XCTUnwrap(elevenShown.afterRead.panel).chapters.map(\.startSeconds), [.zero, .seconds(600)])
    let twentyOneShown = try await movieChapters(sourceRuntime: #","RunTimeTicks":12600000000"#)
    XCTAssertEqual(
      try XCTUnwrap(twentyOneShown.afterRead.panel).chapters.map(\.startSeconds), [.zero, .seconds(600), .seconds(1200)])

    let short = try await movieChapters(sourceRuntime: #","RunTimeTicks":6500000000"#)
    XCTAssertNotNil(short.beforeRead.panel, "读完前不知道文件里有没有章节")
    XCTAssertNil(short.afterRead.panel, "10 分 50 秒只分得出一段，不显示「章节」")
    XCTAssertTrue(short.afterRead.loaded.isEmpty, "没有可跳的章节时章节列表为空")

    // 1 万小时：超过 500 段的上限，当作坏片长。
    let broken = try await movieChapters(sourceRuntime: #","RunTimeTicks":360000000000000"#)
    XCTAssertNil(broken.afterRead.panel)
  }

  /// 没有截图的章节：剧集显示电视图标（电影的见上面的用例）。
  func testEpisodeChaptersWithoutImagesUseTheTVSymbol() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSession(
      coordinator,
      playbackInfo:
        #"{"PlaySessionId":"ps1","MediaSources":[{"Id":"src1","Container":"mkv","Protocol":"File","RunTimeTicks":15000000000,"MediaStreams":[]}]}"#
    )
    let episode = try await playerChapters(coordinator, session)
    let episodeChapters = try XCTUnwrap(episode.afterRead.panel).chapters
    XCTAssertEqual(episodeChapters.count, 3)
    XCTAssertTrue(episodeChapters.allSatisfy { $0.systemImage == AppSymbol.tv })
  }

  /// 读播放信息先失败了：协调器取消还在查的 MoviePilot 信息。查询本身不响应取消时，也要立即返回，失败提示不被拖住。
  /// 直接调用 `withinTimeout`：测试替身的请求都会响应取消，从协调器入口造不出“查询不响应取消”。
  /// 协调器靠 `async let` 在读播放信息失败时隐式取消查询，这一步不在本用例覆盖范围内。
  func testCancelledMetadataLookupReturnsWithoutWaitingForTheQuery() async throws {
    let gate = QueryGate()
    let lookup = Task { @MainActor in
      await PlaybackMetadataLookup.withinTimeout(.seconds(5)) { () async -> Int? in
        await withCheckedContinuation { gate.continuation = $0 }
        return 1
      }
    }
    while gate.continuation == nil { await Task.yield() }
    let cancelled = ContinuousClock.now
    lookup.cancel()
    let value = await lookup.value
    XCTAssertNil(value)
    XCTAssertLessThan(ContinuousClock.now - cancelled, .seconds(1), "不等查询停下，也不等超时")
    gate.continuation?.resume()
  }
}

/// 永远不回复的媒体服务器请求：让详情页的旧核对停在连接阶段。
private final class HoldEmbyURLProtocol: URLProtocol {
  static let host = "held.playback-tests.local"

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == host
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {}

  override func stopLoading() {}
}

@MainActor
private final class QueryGate {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  var continuation: CheckedContinuation<Void, Never>?
}

private extension PlaybackSession {
  /// 模拟播放器发来属于当前这次载入的事件。
  func handleCurrent(_ event: AetherPlayer.Event) {
    handle(event, generation: makePlayer().generation)
  }
}

private extension PlaybackCoordinator {
  func switchItem(
    to itemID: String, mediaSourceID: String? = nil, startPosition: Double = 0, episode: QueuedEpisode? = nil,
    in session: PlaybackSession, completion: @escaping (SwitchResult) -> Void = { _ in }
  ) {
    switchItem(.item(itemID, sourceID: mediaSourceID, position: startPosition, episode: episode), in: session, completion: completion)
  }

  /// 测试收尾：结束当前会话（生产代码只按会话结束，见 `endSession(_:)`）。
  func endCurrentSession() {
    if let session { endSession(session) }
  }
}

// MARK: - 服务器目录、能力位、播放作用域与写回接口

/// 服务器目录是“这台能不能播、走哪种访问方式”的唯一判断点：从管理员读到的配置里只会选出 Emby 直连。
@MainActor
final class PlaybackServerCatalogTests: XCTestCase {
  private func catalog(_ servers: [MediaServerConf]) -> PlaybackServerCatalog {
    PlaybackServerPool(apiService: APIService.isolatedTestingInstance()).catalog(in: servers)
  }

  private func server(
    _ name: String = "emby", type: String = "emby", enabled: Bool = true,
    apiKey: String? = "key", host: String? = "http://lan.example"
  ) -> MediaServerConf {
    MediaServerConf(
      name: name, type: type, enabled: FlexibleBool(enabled),
      config: MediaServerConnectionConfig(host: host, playHost: nil, apiKey: apiKey, username: "admin"))
  }

  func testDirectItemFollowsKeyRotationButNotDestinationReplacement() throws {
    let service = APIService.isolatedTestingInstance()
    let pool = PlaybackServerPool(apiService: service)
    let first = try pool.catalog(in: [server()]).serverForDirectItem(named: "emby")
    let refreshed = try pool.catalog(in: [server(apiKey: "new-key")])
      .serverForDirectItem(named: "emby", destination: first.destination)
    XCTAssertNotEqual(first.identity, refreshed.identity, "换密钥必须重建连接和预热")
    XCTAssertEqual(first.destination, refreshed.destination, "同一服务器原卡片仍可使用")

    let moved = pool.catalog(in: [server(host: "http://new.example")])
    XCTAssertThrowsError(try moved.serverForDirectItem(named: "emby", destination: first.destination))
    let back = pool.catalog(in: [server()])
    XCTAssertThrowsError(try back.serverForDirectItem(named: "emby", destination: first.destination))
    let current = try back.serverForDirectItem(named: "emby")
    _ = pool.catalog(in: [])
    let readded = pool.catalog(in: [server()])
    XCTAssertThrowsError(try readded.serverForDirectItem(named: "emby", destination: current.destination))
  }

  func testCompleteEmbyConfigurationIsTheOnlyDirectPlayRoute() {
    let entries = catalog([server(), server("jf", type: "jellyfin")]).servers
    XCTAssertEqual(entries.count, 2)
    let emby = entries[0]
    XCTAssertTrue(emby.isPlayable)
    XCTAssertEqual(emby.access, PlaybackServer.Access.embyDirect)
    XCTAssertNil(emby.unavailableReason)
    XCTAssertTrue(emby.isEnabled)
    let jellyfin = entries[1]
    XCTAssertFalse(jellyfin.isPlayable)
    XCTAssertNil(jellyfin.access)
    XCTAssertTrue(jellyfin.isEnabled)
    XCTAssertEqual(jellyfin.unavailableReason, .unsupportedType)
  }

  func testDisabledOrIncompleteConfigurationIsNotPlayableAndSaysWhy() {
    let disabled = catalog([server(enabled: false)]).servers[0]
    XCTAssertFalse(disabled.isPlayable)
    XCTAssertFalse(disabled.isEnabled)
    XCTAssertEqual(disabled.unavailableReason, .disabled)

    let noKey = catalog([server(apiKey: nil)]).servers[0]
    XCTAssertFalse(noKey.isPlayable)
    XCTAssertEqual(noKey.unavailableReason, .incompleteConfiguration)

    let noAddress = catalog([server(host: nil)]).servers[0]
    XCTAssertFalse(noAddress.isPlayable)
    XCTAssertEqual(noAddress.unavailableReason, .incompleteConfiguration)
  }

  func testPlayableServersKeepConfiguredOrderAndPutPreferredFirst() {
    let servers = [server("a"), server("b"), server("c"), server("jf", type: "jellyfin")]
    let catalog = self.catalog(servers)
    XCTAssertEqual(catalog.playable(preferring: nil).map(\.name), ["a", "b", "c"])
    XCTAssertEqual(catalog.playable(preferring: "c").map(\.name), ["c", "a", "b"])
    XCTAssertEqual(
      catalog.playable(preferring: "jf").map(\.name), ["a", "b", "c"], "不能播的服务器不会被提到前面")
  }

  func testPlayableNamesHasPlayableServerAndLookup() {
    let servers = [server("a"), server("jf", type: "jellyfin")]
    let catalog = self.catalog(servers)
    XCTAssertEqual(catalog.playableNames, ["a"])
    XCTAssertTrue(catalog.hasPlayableServer)
    XCTAssertFalse(self.catalog([server("jf", type: "jellyfin")]).hasPlayableServer)
    XCTAssertEqual(catalog.server(named: "jf")?.isPlayable, false)
    XCTAssertNil(catalog.server(named: "missing"))
    XCTAssertEqual(catalog.playableServer(named: "jf"), nil, "不能播的服务器查不到可播入口")
    XCTAssertEqual(catalog.playableServer(named: "a")?.name, "a")
    XCTAssertTrue(catalog.requiresStrictMatch, "启用了两台服务器时按 ID 兜底要求外部编号对上")
    XCTAssertFalse(self.catalog([server("a")]).requiresStrictMatch)
  }
}

extension PlaybackCoordinatorTests {
  /// 只有指定能力位的连接：验证上层按能力位降级，不发真实服务器请求。
  private final class CapabilityStubConnection: MediaServerConnection {
    let cacheIdentity = UUID()
    let serverName = "emby"
    let capabilities: ConnectionCapabilities
    let userID = "u-admin"
    var reportingServer: URL { URL(string: "http://lan.playback-tests.local")! }
    private let itemToReturn: ServerMediaItem?
    private(set) var batchLookupCalls = 0
    private(set) var itemLookupCalls = 0
    private(set) var matchingLookupCalls = 0

    init(capabilities: ConnectionCapabilities, item: ServerMediaItem? = nil) {
      self.capabilities = capabilities
      self.itemToReturn = item
    }

    func item(id: String, timeout: TimeInterval?) async throws -> ServerMediaItem? {
      itemLookupCalls += 1
      return itemToReturn
    }
    func items(ids: [String]) async throws -> [ServerMediaItem] {
      batchLookupCalls += 1
      return []
    }
    func items(matching expected: LibraryItemExpectation, includingMediaSources: Bool) async throws -> [ServerMediaItem] {
      matchingLookupCalls += 1
      return []
    }
    func episodes(seriesID: String) async throws -> [ServerMediaItem] { [] }
    func playbackVersions(for item: ServerMediaItem, isPlayback: Bool) async throws -> PlaybackVersions {
      throw PlaybackError.noPlayableServer
    }
    func report(
      _ event: PlaybackReportEvent, for stream: PreparedStream, positionSeconds: Double, isPaused: Bool,
      tracks: PlaybackTrackIndices
    ) async throws {}
    func finish(_ ending: PlaybackEnd) async {}
    func saveProgress(_ stream: PreparedStream, progress: WatchProgress) async {}
    func trickplayTileURL(itemID: String, width: Int, index: Int, mediaSourceID: String) -> URL? { nil }
  }

  private func cappedStream(_ capabilities: StreamCapabilities, itemID: String = "e1") -> PreparedStream {
    let source = ServerMediaSource(id: "src1", container: "mkv")
    return PreparedStream(
      item: ServerMediaItem(id: itemID, kind: .episode), source: source, sources: [source], playSessionID: "ps1",
      primary: PlaybackRoute(
        kind: .embyDirect,
        payload: PlaybackPayload(media: .url(URL(string: "http://lan.playback-tests.local/Videos/\(itemID)/stream.mkv")!))),
      fallbacks: [], capabilities: capabilities)
  }

  private func cappedSession(_ capabilities: StreamCapabilities) -> (PlaybackSession, PlaybackReporter) {
    let reporter = PlaybackReporter(scope: makePlaybackScope())
    let session = PlaybackSession(
      prepared: PreparedPlayback(connection: stubEmbyConnection, stream: cappedStream(capabilities)),
      startPosition: 0, reporter: reporter, trackStore: TrackMemoryStore(profile: nil),
      startup: .init(requested: .now))
    return (session, reporter)
  }

  func testEmbyConnectionAndPreparedStreamDeclareAllCapabilities() async throws {
    PlaybackURLProtocol.stub.configure { $0.playbackInfo = Self.playbackInfo(container: "mkv") }
    XCTAssertEqual(stubEmbyConnection.capabilities, .all)
    let stream = try await stubEmbyConnection.prepareStream(
      for: ServerMediaItem(id: "m1", kind: .movie), version: .automatic)
    XCTAssertEqual(stream.capabilities, .all)
  }

  func testStreamWithoutWriteCapabilitiesSendsNoReportsOrProgress() async throws {
    let (session, reporter) = cappedSession([])
    session.itemDidLoadForTesting()
    session.saveProgress()
    session.stop()
    await reporter.waitForQueued()
    XCTAssertTrue(PlaybackURLProtocol.stub.requests().isEmpty, "两条能力位都关时不发任何请求")
  }

  func testStreamReportsStopWithoutWritingProgress() async throws {
    let (session, reporter) = cappedSession([.reportsSession])
    session.itemDidLoadForTesting()
    session.saveProgress()
    session.stop()
    await reporter.waitForQueued()
    XCTAssertEqual(
      PlaybackURLProtocol.stub.requests().map { "\($0.method) \($0.url.path)" },
      ["POST /Sessions/Playing", "POST /Sessions/Playing/Stopped"],
      "只有上报能力时停止上报照发，不写观看进度")
  }

  func testStreamWritesProgressWithoutReportingSession() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.items["lan.playback-tests.local|e1"] =
        #"{"Id":"e1","Type":"Episode","UserData":{"PlayCount":1,"Played":false,"PlaybackPositionTicks":0}}"#
    }
    let (session, reporter) = cappedSession([.writesProgress])
    session.itemDidLoadForTesting()
    session.saveProgress()
    await reporter.waitForQueued()
    XCTAssertEqual(
      PlaybackURLProtocol.stub.requests().map { "\($0.method) \($0.url.path)" },
      ["GET /Users/u-admin/Items/e1", "POST /Users/u-admin/Items/e1/UserData"],
      "只有写回能力时不发开始/停止上报，只写观看进度")
  }

  func testStreamStopsWithoutReportCapabilityAndStillWritesProgress() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.items["lan.playback-tests.local|e1"] =
        #"{"Id":"e1","Type":"Episode","UserData":{"PlayCount":1,"Played":false,"PlaybackPositionTicks":0}}"#
    }
    let (session, reporter) = cappedSession([.writesProgress])
    session.itemDidLoadForTesting()
    session.stop()
    await reporter.waitForQueued()
    XCTAssertEqual(
      PlaybackURLProtocol.stub.requests().map { "\($0.method) \($0.url.path)" },
      ["GET /Users/u-admin/Items/e1", "POST /Users/u-admin/Items/e1/UserData"],
      "只有写回能力时，停止不报停止上报、仍写回观看进度")
  }

  func testConnectionWithoutExternalIDSearchFallsBackToItemID() async throws {
    configureDefaultOrderLibrary()
    let service = makeSessionOwnedPlaybackService()
    let coordinator = service.sessionScope.playbackCoordinator
    let item = ServerMediaItem(
      id: "m1", kind: .movie, name: "测试电影", runtimeSeconds: 7200, resumePositionSeconds: 60)
    let stub = CapabilityStubConnection(capabilities: [.batchItemLookup], item: item)
    coordinator.serverPoolForTesting.connectionOverrideForTesting = { _ in stub }

    let expected = LibraryItemExpectation(mediaType: "电影", externalIDs: ["tmdb": "100"])
    let fraction = await coordinator.movieWatchState(
      for: .libraryItem(itemID: "m1", expected: expected, owner: "emby"))?.fraction
    XCTAssertNotNil(fraction, "不支持外部编号搜索时按 MoviePilot 给的 ID 兜底找到条目")
    XCTAssertEqual(stub.itemLookupCalls, 1, "不发起外部编号搜索，只按 ID 读一次")
    XCTAssertEqual(stub.matchingLookupCalls, 0, "能力缺失时根本不发起外部编号搜索")
  }

  func testFinishAfterItemReplacementUsesTheSnapshotQueuedBeforeReplacement() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSessionWithUserData(coordinator)
    let reporter = coordinator.reporterForTesting
    let gate = QueryGate()
    defer { gate.continuation?.resume() }
    let blocker = PlaybackReporter.Item(server: session.connection.reportingServer, userID: "u-admin", itemID: "e1")
    reporter.enqueue(.start, for: blocker) {
      await withCheckedContinuation { gate.continuation = $0 }
    }
    try await waitUntil { gate.continuation != nil }
    let before = PlaybackURLProtocol.stub.requests().count

    // 只阻塞上报队列，让下一集正常取流。切换完成后才放行上一集的停止和写回。
    session.itemDidLoadForTesting()
    session.handleCurrent(.positionConfirmed(60, isPlaying: true))
    let previousSource = session.mediaSource.id
    PlaybackURLProtocol.stub.configure {
      $0.playbackInfo = #"{"PlaySessionId":"ps2","MediaSources":[{"Id":"new-source","Container":"mkv"}]}"#
    }
    coordinator.switchItem(to: "e2", mediaSourceID: "new-source", startPosition: 0, in: session)
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.item.id, "e2")
    XCTAssertEqual(session.mediaSource.id, "new-source")
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().dropFirst(before).contains { $0.url.path == "/Sessions/Playing/Stopped" })
    gate.continuation?.resume()
    gate.continuation = nil
    await reporter.waitForQueued()

    let stopped = try XCTUnwrap(
      PlaybackURLProtocol.stub.requests().dropFirst(before)
        .first { $0.url.path == "/Sessions/Playing/Stopped" })
    let body = try XCTUnwrap(JSONSerialization.jsonObject(with: stopped.body) as? [String: Any])
    XCTAssertEqual(body["ItemId"] as? String, "e1")
    XCTAssertEqual(body["PlaySessionId"] as? String, "ps1")
    XCTAssertEqual(body["MediaSourceId"] as? String, previousSource)
    XCTAssertEqual(body["PositionTicks"] as? Int, 600_000_000, "停止上报用换集前入队的位置")
    let userData = try XCTUnwrap(
      PlaybackURLProtocol.stub.requests().dropFirst(before)
        .first { $0.url.path == "/Users/u-admin/Items/e1/UserData" })
    let userBody = try XCTUnwrap(JSONSerialization.jsonObject(with: userData.body) as? [String: Any])
    XCTAssertEqual(userBody["PlaybackPositionTicks"] as? Int, 600_000_000, "写回用同一份入队快照")
  }

  func testReporterDropsQueuedJobsAfterScopeTeardown() async throws {
    let service = makeService()
    services.append(service)
    let scope = PlaybackScope(apiService: service)
    let reporter = PlaybackReporter(scope: scope)
    let item = PlaybackReporter.Item(server: URL(string: "http://lan.playback-tests.local")!, userID: "u", itemID: "i")
    let gate = QueryGate()
    defer { gate.continuation?.resume() }
    var ran: [String] = []
    reporter.enqueue(.start, for: item) {
      await withCheckedContinuation { gate.continuation = $0 }
      ran.append("blocked")
    }
    try await waitUntil { gate.continuation != nil }
    reporter.enqueue(.progress, for: item) { ran.append("queued") }

    service.invalidate()
    gate.continuation?.resume()
    gate.continuation = nil
    await reporter.waitForQueued()

    XCTAssertEqual(ran, ["blocked"], "作用域拆除后，已排队的上报不再发出")
    reporter.enqueue(.progress, for: item) { ran.append("after") }
    await reporter.waitForQueued()
    XCTAssertEqual(ran, ["blocked"], "拆除后新排入的也不发")
  }

  func testResolverDirectEntriesStaySilentAfterTearDown() async throws {
    configureDefaultOrderLibrary()
    let service = makeSessionOwnedPlaybackService()
    let coordinator = service.sessionScope.playbackCoordinator
    let resolver = coordinator.episodeResolverForTesting
    let episode = try groupEpisode(0)
    let context = context()
    var updates = [Int]()
    let subscription = coordinator.evidenceUpdates.sink { updates.append($0) }
    defer { subscription.cancel() }

    service.invalidate()
    let requestsBefore = PlaybackURLProtocol.stub.requests().count
    let availability = await resolver.episodeAvailability(for: [episode], context: context)
    let lookup = await resolver.episodePlaybackLookup(for: [episode], context: context, forceRefresh: true)
    let continuation = await resolver.seriesContinuation(context)
    resolver.evidenceChanged(100)
    XCTAssertNil(availability)
    XCTAssertNil(lookup)
    XCTAssertNil(continuation)
    XCTAssertEqual(PlaybackURLProtocol.stub.requests().count, requestsBefore, "拆除后直接调用单集解析也不发请求")
    XCTAssertTrue(updates.isEmpty, "拆除后不再通知详情页重读")
  }

  func testServerPoolReusesConnectionUntilIdentityChanges() async throws {
    let service = makeService()
    services.append(service)
    PlaybackURLProtocol.stub.configure { $0.users = #"[{"Id":"u-admin","Name":"admin"}]"# }
    let server = MediaServerConf(
      name: "emby", type: "emby", enabled: FlexibleBool(true),
      config: MediaServerConnectionConfig(
        host: "http://\(Self.lan)", playHost: nil, apiKey: "emby-key", username: "admin"))
    let pool = PlaybackServerPool(apiService: service, mediaServerSession: PlaybackURLProtocol.session)
    func userRequests() -> Int {
      PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/Users") }.count
    }

    let firstCatalog = pool.catalog(in: [server])
    let first = try await pool.withConnection(to: firstCatalog.servers[0]) { $0.userID }
    let afterFirst = userRequests()
    XCTAssertEqual(afterFirst, 1)
    let same = pool.catalog(in: [server])
    XCTAssertEqual(same, firstCatalog)
    _ = try await pool.withConnection(to: same.servers[0]) { $0.userID }
    XCTAssertEqual(userRequests(), afterFirst, "配置和 MoviePilot 用户名没变时沿用缓存连接")
    service.currentUserForTesting = Token(
      access_token: "mp-token", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: nil, user_id: 1, user_name: "other", avatar: nil)
    let changed = pool.catalog(in: [server])
    XCTAssertNotEqual(changed, firstCatalog)
    XCTAssertThrowsError(
      try changed.serverForDirectItem(named: server.name, destination: firstCatalog.servers[0].destination))
    _ = try await pool.withConnection(to: changed.servers[0]) { $0.userID }
    XCTAssertGreaterThan(userRequests(), afterFirst, "MoviePilot 用户名变了要重新连接、重选用户")
    XCTAssertEqual(first, "u-admin")
  }

  private func entry(in pool: PlaybackServerPool, key: String) -> PlaybackServer {
    pool.catalog(in: [
      MediaServerConf(
        name: "emby", type: "emby", enabled: FlexibleBool(true),
        config: .init(host: Self.lan, playHost: nil, apiKey: key, username: "admin"))
    ]).servers[0]
  }

  func testSameNameNewConfigurationDoesNotWaitForOldFailedConnection() async throws {
    let service = makeService()
    let pool = PlaybackServerPool(apiService: service)
    let gate = QueryGate()
    defer { gate.continuation?.resume() }
    let replacement = CapabilityStubConnection(capabilities: [.batchItemLookup])
    pool.connectionOverrideForTesting = { configuration in
      if configuration.config?.apiKey == "old" {
        await withCheckedContinuation { gate.continuation = $0 }
        throw MediaServerError(server: "emby", operation: .connect, reason: .unreachable)
      }
      return replacement
    }
    let old = entry(in: pool, key: "old")
    let pending = Task { try await pool.withConnection(to: old) { _ in XCTFail("旧连接不能执行操作") } }
    try await waitUntil { gate.continuation != nil }
    let current = entry(in: pool, key: "new")
    XCTAssertNotEqual(old.identity, current.identity)
    var connected = false
    let fresh = Task {
      try await pool.withConnection(to: current) { connected = $0.capabilities == [.batchItemLookup] }
    }
    try await waitUntil { connected }
    gate.continuation?.resume()
    gate.continuation = nil
    try await fresh.value
    guard case .failure(let error) = await pending.result else { return XCTFail("旧请求应失效") }
    XCTAssertTrue(error is PlaybackServerPool.CatalogChange)
  }

  func testOldUnreachableRequestCannotReplaceNewConnectionInFlight() async throws {
    let service = makeService()
    let pool = PlaybackServerPool(apiService: service)
    let gate = QueryGate()
    let newGate = QueryGate()
    defer {
      gate.continuation?.resume()
      newGate.continuation?.resume()
    }
    var attempts = 0
    pool.connectionOverrideForTesting = { configuration in
      attempts += 1
      if configuration.config?.apiKey == "new" {
        await withCheckedContinuation { newGate.continuation = $0 }
        return CapabilityStubConnection(capabilities: [.batchItemLookup])
      }
      return CapabilityStubConnection(capabilities: [])
    }
    let old = entry(in: pool, key: "old")
    let pending = Task {
      try await pool.withConnection(to: old) { _ -> Void in
        if attempts == 1 { await withCheckedContinuation { gate.continuation = $0 } }
        throw MediaServerError(server: "emby", operation: .connect, reason: .unreachable)
      }
    }
    try await waitUntil { gate.continuation != nil }
    let current = entry(in: pool, key: "new")
    let fresh = Task { try await pool.withConnection(to: current) { $0.capabilities } }
    try await waitUntil { newGate.continuation != nil }
    gate.continuation?.resume()
    gate.continuation = nil
    guard case .failure(let error) = await pending.result else { return XCTFail("旧请求应失效") }
    XCTAssertTrue(error is PlaybackServerPool.CatalogChange)
    newGate.continuation?.resume()
    newGate.continuation = nil
    let capabilities = try await fresh.value
    XCTAssertEqual(capabilities, [.batchItemLookup])
    XCTAssertEqual(attempts, 2)
  }

  func testConnectionWithoutBatchLookupFallsBackToTitleRecognition() async throws {
    configureDefaultOrderLibrary()
    let service = makeSessionOwnedPlaybackService()
    let coordinator = service.sessionScope.playbackCoordinator
    let stub = CapabilityStubConnection(capabilities: [.externalIDSearch])
    coordinator.serverPoolForTesting.connectionOverrideForTesting = { _ in stub }

    let links = await coordinator.libraryItemLinks(serverName: "emby", itemIDs: ["e1"])
    XCTAssertNil(links, "这条连接不能一次读多个条目时，交给调用方按标题识别")
    XCTAssertEqual(stub.batchLookupCalls, 0)
  }

  func testPlaybackServerCatalogIsBuiltThroughThePool() async throws {
    PlaybackURLProtocol.stub.configure {
      $0.mediaServers = """
        [\(Self.embyServer(name: "a", host: "lan.playback-tests.local")),
         \(Self.embyServer(name: "b", host: "wan.playback-tests.local")),
         \(Self.plexServer)]
        """
    }
    let coordinator = makeCoordinator(makeService())
    let catalog = try await coordinator.playbackServerCatalog()
    XCTAssertEqual(catalog.playableNames, ["a", "b"])
    XCTAssertEqual(catalog.enabledServerNames, ["a", "b", "plex"])
    XCTAssertTrue(catalog.requiresStrictMatch)
    XCTAssertEqual(catalog.server(named: "plex")?.isPlayable, false)
    XCTAssertEqual(catalog.playableServer(named: "plex"), nil)
    XCTAssertEqual(
      PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/MediaServers") }.count, 1,
      "目录由连接池读配置构造，页面不自己发配置请求")
  }

  func testAccountSwitchAwayAndBackDoesNotReuseOldPlaybackScope() async throws {
    let service = makeSessionOwnedPlaybackService()
    let coordinator = service.sessionScope.playbackCoordinator
    let reporter = coordinator.reporterForTesting
    let item = PlaybackReporter.Item(server: try XCTUnwrap(URL(string: Self.mpBase)), userID: "u-admin", itemID: "s1")
    var ran = 0
    reporter.enqueue(.progress, for: item) { ran += 1 }
    await reporter.waitForQueued()
    let ranBefore = ran

    replacePlaybackAccount(on: service, switchingUser: true)
    let second = service.sessionScope.playbackCoordinator
    XCTAssertFalse(coordinator === second)
    let token = "refreshed-token"
    service.replaceSessionForTesting(
      baseURL: Self.mpBase, token: token,
      currentUser: Token(
        access_token: token, token_type: "bearer", super_user: FlexibleBool(true), permissions: nil,
        user_id: 1, user_name: "admin", avatar: nil),
      username: "admin")
    let third = service.sessionScope.playbackCoordinator
    XCTAssertFalse(third === second)
    XCTAssertFalse(third === coordinator, "A→B→A 即使 profileKey 相同也不沿用旧作用域")
    XCTAssertFalse(reporter.scope.canContinue, "旧作用域已作废")
    reporter.enqueue(.progress, for: item) { ran += 1 }
    await reporter.waitForQueued()
    XCTAssertEqual(ran, ranBefore, "旧来源的任务不再执行")
  }

  func testLogoutAndPermissionChangeInvalidatePlaybackScope() async throws {
    // 登出或权限变化会重建页面并拆除原播放作用域，旧队列不能再上报。
    for change in ["logout", "permission"] {
      let service = makeSessionOwnedPlaybackService()
      let coordinator = service.sessionScope.playbackCoordinator
      let reporter = coordinator.reporterForTesting
      XCTAssertTrue(reporter.scope.canContinue)
      let token = "refreshed-token"
      let user = Token(
        access_token: token, token_type: "bearer", super_user: FlexibleBool(change == "permission" ? false : true),
        permissions: nil, user_id: 1, user_name: "admin", avatar: nil)
      if change == "logout" {
        service.replaceSessionForTesting(baseURL: Self.mpBase, token: nil, currentUser: nil)
      } else {
        service.replaceSessionForTesting(baseURL: Self.mpBase, token: token, currentUser: user)
      }
      let next = service.sessionScope.playbackCoordinator
      XCTAssertFalse(next === coordinator, "\(change)：旧协调器不再属于当前会话")
      XCTAssertFalse(reporter.scope.canContinue, "\(change)：旧播放作用域已作废")
      var ran = false
      let item = PlaybackReporter.Item(
        server: try XCTUnwrap(URL(string: Self.mpBase)), userID: "u-admin", itemID: "s1")
      reporter.enqueue(.progress, for: item) { ran = true }
      await reporter.waitForQueued()
      XCTAssertFalse(ran, "\(change)：旧作用域排入的上报不发")
    }
  }
}

// MARK: - 网络替身

private final class PlaybackStub: @unchecked Sendable {
  struct Recorded {
    let method: String
    let url: URL
    let headers: [String: String]
    let body: Data
  }

  struct Scenario {
    var mediaServers = "[]"
    var publicSystemInfo: [String: String] = [:]
    var unreachableHosts: Set<String> = []
    var transportSecurityHosts: Set<String> = []
    var users = "[]"
    /// `host|itemID` → 条目 JSON
    var items: [String: String] = [:]
    var playbackInfo = #"{"MediaSources":[]}"#
    /// `host|itemID` → 这个条目自己的 PlaybackInfo（没有时用 `playbackInfo`）
    var playbackInfoByItem: [String: String] = [:]
    var additionalParts: [String: String] = [:]
    var partsGate: DispatchSemaphore?
    /// `host|seriesID` → 剧集列表 JSON
    var episodes: [String: String] = [:]
    /// `host|tmdb.123` → 按外部编号搜索（`AnyProviderIdEquals`）能找到的条目 JSON
    var providerSearch: [String: String] = [:]
    /// host → 按外部编号搜索时回的 HTTP 错误码（模拟服务器报错）
    var searchStatus: [String: Int] = [:]
    /// `host|seriesID` → 读这部剧的集时回的 HTTP 错误码
    var episodesStatus: [String: Int] = [:]
    /// 读这部剧的集（`/Episodes`）成功这么多次后，之后每次都回 500；nil 时不限。
    var successfulEpisodeReadsBeforeFailure: Int?
    /// `host|itemID` → 读单个条目时回的 HTTP 错误码
    var itemStatus: [String: Int] = [:]
    /// 带这些密钥的 Emby 请求回 401（探测地址用的公开接口除外）
    var rejectKeyOnlyOnPathSuffix: String?
    var rejectedKeyGate: DispatchSemaphore?
    var certificateGate: DispatchSemaphore?
    var itemGate: DispatchSemaphore?
    var refreshGate: DispatchSemaphore?
    var refreshStatus = 204
    var rejectedKeys: Set<String> = []
    /// 这些主机的 https 证书不受信任
    var certificateErrorHosts: Set<String> = []
    /// 这些主机回的是网页（比如反向代理的登录页）
    var htmlHosts: Set<String> = []
    /// MoviePilot 路径（如 `/api/v1/tmdb/100/1`，或带查询的 `/api/v1/tmdb/100/1?episode_group=g1`）→ 季集列表 JSON。
    /// 带查询的优先，没有时按路径。
    var tmdbEpisodes: [String: String] = [:]
    /// 卡住这些集列表路径的回复，放开（或 10 秒）后才回。
    var tmdbEpisodesGates: [String: DispatchSemaphore] = [:]
    /// MoviePilot 整理记录（`/api/v1/history/transfer`）的 `list`，不论查什么都回它；nil 时回 404。
    var transferHistory: String?
    /// 按查询回整理记录：`title|page` → `data`（`{"list":[…],"total":…}`）。不为空时优先，没列出的查询回空的一页。
    var transferHistoryPages: [String: String] = [:]
    /// MoviePilot `/api/v1/media/seasons`（默认顺序的季列表）；nil 时回 404。
    var mediaSeasons: String?
    /// 卡住 `/api/v1/media/seasons` 的回复
    var mediaSeasonsGate: DispatchSemaphore?
    /// MoviePilot 媒体详情（`/api/v1/media/{id}`）：路径 → 详情 JSON；没列出的回 404。
    var mediaDetails: [String: String] = [:]
    /// 卡住 MoviePilot 媒体详情的查询
    var mediaDetailGate: DispatchSemaphore?
    /// 只卡住 `mediaDetails` 里某一个路径（如按片名识别的搜索），其余照常回
    var mediaDetailGates: [String: DispatchSemaphore] = [:]
    /// MoviePilot `/mediaserver/exists` 的回包
    var mediaServerExists = #"{"success":true,"data":{"item":{}}}"#
    /// MoviePilot `/mediaserver/play/{itemid}` 的回包；nil 时 404。
    var mediaServerPlay: String?
    /// 卡住 `/mediaserver/play/{itemid}` 的回复
    var mediaServerPlayGate: DispatchSemaphore?
    /// host → Emby `Library/SelectableMediaFolders` 的回包（没有时是空数组）
    var mediaFolders: [String: String] = [:]
    /// host → Emby 媒体库列表（顶层数组）。默认由 `Library/VirtualFolders/Query` 包在 `Items` 里回；没有时 404：媒体库配置读不到。
    var virtualFolders: [String: String] = [:]
    /// 这些 host 是旧版 Emby：没有 `Query` 接口，只有 `Library/VirtualFolders`。
    var legacyVirtualFolders: Set<String> = []
    var usersGate: DispatchSemaphore?
    var usersStatus = 200
    var mediaServersGate: DispatchSemaphore?
    /// 卡住“开始播放”上报（模拟网络慢）
    var reportStartGate: DispatchSemaphore?
    /// 卡住“停止播放”上报
    var reportStoppedGate: DispatchSemaphore?
    var playbackInfoGate: DispatchSemaphore?
    /// 卡住 MoviePilot 整理记录的查询
    var transferHistoryGate: DispatchSemaphore?
    var transferHistoryStatus = 200
    /// host → 卡住这台服务器读集列表
    var episodesGates: [String: DispatchSemaphore] = [:]
  }

  private let lock = NSLock()
  private var scenario = Scenario()
  private var recorded: [Recorded] = []

  func reset() {
    lock.lock()
    defer { lock.unlock() }
    scenario = Scenario()
    recorded = []
  }

  func configure(_ change: (inout Scenario) -> Void) {
    lock.lock()
    defer { lock.unlock() }
    change(&scenario)
  }

  func requests() -> [Recorded] {
    lock.lock()
    defer { lock.unlock() }
    return recorded
  }


  func record(_ request: Recorded) -> Scenario {
    lock.lock()
    defer { lock.unlock() }
    recorded.append(request)
    var response = scenario
    if request.url.path.hasSuffix("/Episodes"), let host = request.url.host,
      let remaining = scenario.successfulEpisodeReadsBeforeFailure
    {
      if remaining == 0 {
        let seriesID = request.url.deletingLastPathComponent().lastPathComponent
        response.episodesStatus["\(host)|\(seriesID)"] = 500
      } else {
        scenario.successfulEpisodeReadsBeforeFailure = remaining - 1
      }
    }
    return response
  }
}

private final class PlaybackURLProtocol: URLProtocol {
  static let stub = PlaybackStub()

  static let session: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [PlaybackURLProtocol.self]
    return URLSession(configuration: configuration)
  }()

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host?.hasSuffix("playback-tests.local") == true
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url, let host = url.host else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    let recorded = PlaybackStub.Recorded(
      method: request.httpMethod ?? "GET", url: url,
      headers: request.allHTTPHeaderFields ?? [:], body: Self.body(of: request))
    let scenario = Self.stub.record(recorded)

    if host == "mp.playback-tests.local" {
      if url.path == "/api/v1/system/setting/MediaServers" {
        respond(200, #"{"value":\#(scenario.mediaServers)}"#, after: scenario.mediaServersGate)
      } else if let episodes = url.query.flatMap({ scenario.tmdbEpisodes["\(url.path)?\($0)"] })
        ?? scenario.tmdbEpisodes[url.path]
      {
        respond(200, episodes, after: scenario.tmdbEpisodesGates[url.path])
      } else if url.path == "/api/v1/history/transfer", !scenario.transferHistoryPages.isEmpty {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let title = query.first { $0.name == "title" }?.value ?? ""
        let page = query.first { $0.name == "page" }?.value ?? ""
        let data = scenario.transferHistoryPages["\(title)|\(page)"] ?? #"{"list":[],"total":0}"#
        respond(scenario.transferHistoryStatus, #"{"success":true,"data":\#(data)}"#, after: scenario.transferHistoryGate)
      } else if url.path == "/api/v1/history/transfer", let list = scenario.transferHistory {
        respond(200, #"{"success":true,"data":{"list":\#(list),"total":null}}"#)
      } else if url.path == "/api/v1/media/seasons", let seasons = scenario.mediaSeasons {
        respond(200, seasons, after: scenario.mediaSeasonsGate)
      } else if url.path == "/api/v1/mediaserver/exists" {
        respond(200, scenario.mediaServerExists)
      } else if url.path.hasPrefix("/api/v1/mediaserver/play/"), let play = scenario.mediaServerPlay {
        respond(200, play, after: scenario.mediaServerPlayGate)
      } else if let detail = scenario.mediaDetails[url.path] {
        respond(200, detail, after: scenario.mediaDetailGates[url.path] ?? scenario.mediaDetailGate)
      } else {
        respond(404, "{}")
      }
      return
    }
    if scenario.unreachableHosts.contains(host) {
      client?.urlProtocol(self, didFailWithError: URLError(.cannotConnectToHost))
      return
    }
    if scenario.transportSecurityHosts.contains(host) {
      client?.urlProtocol(self, didFailWithError: URLError(.appTransportSecurityRequiresSecureConnection))
      return
    }
    if scenario.certificateErrorHosts.contains(host) {
      after(scenario.certificateGate) { loader in
        loader.client?.urlProtocol(loader, didFailWithError: URLError(.serverCertificateUntrusted))
      }
      return
    }
    if scenario.htmlHosts.contains(host) {
      respond(200, "<html><body>请先登录</body></html>")
      return
    }
    if !url.path.hasSuffix("/System/Info/Public"), let key = request.value(forHTTPHeaderField: "X-Emby-Token"),
      scenario.rejectedKeys.contains(key), (scenario.rejectKeyOnlyOnPathSuffix.map { url.path.hasSuffix($0) } ?? true)
    {
      respond(401, "", after: scenario.rejectedKeyGate)
      return
    }

    let path = url.path
    if path.hasSuffix("/System/Info/Public") {
      respond(200, scenario.publicSystemInfo[host] ?? #"{"Id":"srv","Version":"4.8.0.0"}"#)
    } else if path.hasSuffix("/Users") {
      respond(scenario.usersStatus, scenario.users, after: scenario.usersGate)
    } else if path.hasSuffix("/Episodes") {
      let seriesID = url.deletingLastPathComponent().lastPathComponent
      if let status = scenario.episodesStatus["\(host)|\(seriesID)"] {
        respond(status, "{}", after: scenario.episodesGates[host])
        return
      }
      respond(200, scenario.episodes["\(host)|\(seriesID)"] ?? #"{"Items":[]}"#, after: scenario.episodesGates[host])
    } else if path.hasSuffix("/AdditionalParts") {
      let itemID = url.deletingLastPathComponent().lastPathComponent
      let parts = scenario.additionalParts["\(host)|\(itemID)"]
      respond(parts == nil ? 500 : 200, parts ?? "{}", after: scenario.partsGate)
    } else if path.hasSuffix("/PlaybackInfo") {
      let itemID = url.deletingLastPathComponent().lastPathComponent
      // 等待换版的同时，暂停、退后台和停止上报仍能到达服务器。
      respond(200, scenario.playbackInfoByItem["\(host)|\(itemID)"] ?? scenario.playbackInfo, after: scenario.playbackInfoGate)
    } else if path.hasSuffix("/Sessions/Playing") {
      Self.pass(scenario.reportStartGate)
      respond(204, "")
    } else if path.hasSuffix("/Sessions/Playing/Stopped") {
      respond(204, "", after: scenario.reportStoppedGate)
    } else if path.hasSuffix("/Library/Refresh") {
      respond(scenario.refreshStatus, "", after: scenario.refreshGate)
    } else if path.hasSuffix("/Library/SelectableMediaFolders") {
      respond(200, scenario.mediaFolders[host] ?? "[]")
    } else if path.hasSuffix("/Library/VirtualFolders/Query") {
      // 旧版 Emby 没有这个接口：回 404，客户端退回 `Library/VirtualFolders`。
      if let folders = scenario.virtualFolders[host], !scenario.legacyVirtualFolders.contains(host) {
        respond(200, #"{"Items":\#(folders),"TotalRecordCount":1}"#)
      } else {
        respond(404, "")
      }
    } else if path.hasSuffix("/Library/VirtualFolders") {
      if let folders = scenario.virtualFolders[host], scenario.legacyVirtualFolders.contains(host) {
        respond(200, folders)
      } else {
        respond(404, "")
      }
    } else if recorded.method == "GET", path.hasSuffix("/Items") {
      if let status = scenario.searchStatus[host] {
        respond(status, "{}")
        return
      }
      let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
      if let ids = query.first(where: { $0.name == "Ids" })?.value?.split(separator: ",") {
        // 一次读多个条目：不在这台服务器上的不返回。
        let found = ids.compactMap { scenario.items["\(host)|\($0)"] }
        respond(200, #"{"Items":[\#(found.joined(separator: ","))]}"#)
        return
      }
      let keys = query.first { $0.name == "AnyProviderIdEquals" }?.value?.split(separator: ",") ?? []
      let found = keys.compactMap { scenario.providerSearch["\(host)|\($0)"] }
      respond(200, #"{"Items":[\#(found.joined(separator: ","))]}"#)
    } else if recorded.method == "GET", path.contains("/Items/") {
      let itemID = url.lastPathComponent
      if let status = scenario.itemStatus["\(host)|\(itemID)"] {
        respond(status, "{}")
      } else if let item = scenario.items["\(host)|\(itemID)"] {
        respond(200, item, after: scenario.itemGate)
      } else {
        respond(404, "")
      }
    } else {
      respond(204, "")
    }
  }

  override func stopLoading() {}

  /// 等测试放行卡住的请求。所有请求共用替身的同一个线程，漏放行时最多卡 10 秒，只让这个测试自己失败。
  private static func pass(_ gate: DispatchSemaphore?) {
    _ = gate?.wait(timeout: .now() + 10)
  }

  /// 等 `gate` 放行再回包。在别的队列上等，不卡住其他请求（`pass` 会卡住加载线程上排在后面的请求）。
  private func respond(_ status: Int, _ body: String, after gate: DispatchSemaphore?) {
    after(gate) { $0.respond(status, body) }
  }

  private func after(_ gate: DispatchSemaphore?, _ deliver: @escaping @Sendable (PlaybackURLProtocol) -> Void) {
    guard let gate else { return deliver(self) }
    DispatchQueue.global().async {
      Self.pass(gate)
      deliver(self)
    }
  }

  private func respond(_ status: Int, _ body: String) {
    let response = HTTPURLResponse(
      url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": "application/json"])!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(body.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  private static func body(of request: URLRequest) -> Data {
    if let body = request.httpBody { return body }
    guard let stream = request.httpBodyStream else { return Data() }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 4096)
    while stream.hasBytesAvailable {
      let count = stream.read(&buffer, maxLength: buffer.count)
      guard count > 0 else { break }
      data.append(buffer, count: count)
    }
    return data
  }
}

// MARK: - 拆除与入口门禁

extension PlaybackCoordinatorTests {
  func testAccountSwitchDuringReportWaitStopsSeriesContinuation() async throws {
    configureDefaultOrderLibrary()
    let service = makeSessionOwnedPlaybackService()
    let coordinator = service.sessionScope.playbackCoordinator
    let gate = QueryGate()
    let key = PlaybackReporter.Item(server: try XCTUnwrap(URL(string: Self.mpBase)), userID: "u-admin", itemID: "s1")
    coordinator.reporterForTesting.enqueue(.finish, for: key) {
      await withCheckedContinuation { gate.continuation = $0 }
    }
    defer { gate.continuation?.resume() }
    try await waitUntil { gate.continuation != nil }

    let context = context()
    var started = false
    let lookup = Task { @MainActor in
      started = true
      return await coordinator.seriesContinuation(context)
    }
    try await waitUntil { started }
    XCTAssertTrue(PlaybackURLProtocol.stub.requests().isEmpty)

    replacePlaybackAccount(on: service, switchingUser: true)
    XCTAssertFalse(coordinator === service.sessionScope.playbackCoordinator)
    gate.continuation?.resume()
    gate.continuation = nil
    let result = await lookup.value
    XCTAssertNil(result)
    XCTAssertTrue(PlaybackURLProtocol.stub.requests().isEmpty, "换账号后旧任务不再读取服务器配置")
  }

  func testAccountSwitchBeforeEpisode401DoesNotForceRefresh() async throws {
    configureDefaultOrderLibrary()
    let service = makeSessionOwnedPlaybackService()
    let coordinator = service.sessionScope.playbackCoordinator
    let episode = try groupEpisode(0)
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure {
      $0.episodesGates[Self.lan] = gate
      $0.episodesStatus["\(Self.lan)|s1"] = 401
    }
    let context = context()
    let lookup = Task { await coordinator.episodePlaybackLookup(for: [episode], context: context, forceRefresh: true) }
    try await waitUntil { PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/Episodes") } }
    let count = PlaybackURLProtocol.stub.requests().count
    replacePlaybackAccount(on: service, switchingUser: true)
    XCTAssertFalse(coordinator === service.sessionScope.playbackCoordinator)
    gate.signal()
    let result = await lookup.value
    XCTAssertNil(result)
    XCTAssertEqual(PlaybackURLProtocol.stub.requests().count, count, "迟到的 401 不发起重试")
  }

  func testAccountSwitchBeforeConnectionReturnsDiscardsLookupAndNotification() async throws {
    configureDefaultOrderLibrary()
    let service = makeSessionOwnedPlaybackService()
    let coordinator = service.sessionScope.playbackCoordinator
    let episode = try groupEpisode(0)
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.usersGate = gate }
    var refreshes = [Int]()
    let subscription = coordinator.episodeIndexRefreshes.sink { refreshes.append($0) }
    defer { subscription.cancel() }

    let context = context()
    let lookup = Task { await coordinator.episodePlaybackLookup(for: [episode], context: context, forceRefresh: true) }
    try await waitUntil { PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/Users") } }
    replacePlaybackAccount(on: service, switchingUser: true)
    XCTAssertFalse(coordinator === service.sessionScope.playbackCoordinator)
    gate.signal()
    let result = await lookup.value
    XCTAssertNil(result)
    XCTAssertTrue(refreshes.isEmpty)
  }

  func testAccountSwitchBeforeUsers500DiscardsLocateLibraryItem() async throws {
    configureDefaultOrderLibrary()
    let service = makeSessionOwnedPlaybackService()
    let coordinator = service.sessionScope.playbackCoordinator
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure {
      $0.usersGate = gate
      $0.usersStatus = 500
      $0.mediaServers = "[\(Self.embyServer(name: "emby", host: Self.lan)), \(Self.plexServer)]"
    }
    let expected = LibraryItemExpectation(mediaType: "电影", externalIDs: ["tmdb": "100"])
    let locate = Task { await coordinator.locateLibraryItem("m1", expected: expected) }
    try await waitUntil { PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/Users") } }
    replacePlaybackAccount(on: service, switchingUser: true)
    XCTAssertFalse(coordinator === service.sessionScope.playbackCoordinator)
    gate.signal()
    let result = await locate.value
    XCTAssertNil(result, "换账号后 /Users 迟到的 500 不应落成不确定结果返回")
  }

  func testSameAccountTokenRefreshDuring401KeepsSingleMediaServerRecheck() async throws {
    configureDefaultOrderLibrary()
    let service = makeSessionOwnedPlaybackService()
    let coordinator = service.sessionScope.playbackCoordinator
    let episode = try groupEpisode(0)
    let episodesGate = DispatchSemaphore(value: 0)
    let retryGate = DispatchSemaphore(value: 0)
    defer {
      episodesGate.signal()
      retryGate.signal()
    }
    PlaybackURLProtocol.stub.configure {
      $0.episodesGates[Self.lan] = episodesGate
      $0.episodesStatus["\(Self.lan)|s1"] = 401
    }
    var refreshes = [Int]()
    let subscription = coordinator.episodeIndexRefreshes.sink { refreshes.append($0) }
    defer { subscription.cancel() }

    let context = context()
    let lookup = Task { await coordinator.episodePlaybackLookup(for: [episode], context: context, forceRefresh: true) }
    try await waitUntil { PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/Episodes") } }
    let mediaServersBeforeRetry = PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/MediaServers") }.count
    PlaybackURLProtocol.stub.configure { $0.mediaServersGate = retryGate }
    episodesGate.signal()
    try await waitUntil {
      PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/MediaServers") }.count > mediaServersBeforeRetry
    }
    replacePlaybackAccount(on: service, switchingUser: false)
    XCTAssertTrue(coordinator === service.sessionScope.playbackCoordinator)
    PlaybackURLProtocol.stub.configure { $0.mediaServersGate = nil }
    retryGate.signal()

    let result = await lookup.value
    let reads = PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/MediaServers") }
    XCTAssertEqual(reads.count, mediaServersBeforeRetry + 1, "已在重新核对媒体服务器，同账号换票无需重复查询")
    guard case .failed(let message)? = result?.availability.first else {
      return XCTFail("重读确认同一密钥仍无效，应报告媒体服务器拒绝")
    }
    XCTAssertTrue(message.contains("API Key"))
    XCTAssertEqual(refreshes.count, 1)
  }

  func testEpisodeMetadataReturnsNilWhenScopeInvalidatedDuringSeasonRead() async throws {
    configureDefaultOrderLibrary()
    let service = makeSessionOwnedPlaybackService()
    let scope = PlaybackScope(apiService: service)
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    let seasonPath = "/api/v1/tmdb/100/2"
    PlaybackURLProtocol.stub.configure {
      $0.tmdbEpisodes[seasonPath] = #"[{"episode_number":1,"name":"第一集"}]"#
      $0.tmdbEpisodesGates[seasonPath] = gate
    }
    let connection = EmbyServerConnection(
      serverName: "emby",
      client: EmbyClient(baseURL: try XCTUnwrap(URL(string: "http://\(Self.lan)")), apiKey: "k", session: PlaybackURLProtocol.session),
      userID: "u-admin")
    let item = ServerMediaItem(
      id: "e1", kind: .episode, name: "第一集", seasonNumber: 2, episodeNumber: 1,
      externalIDs: ["tmdb": "1001"], seriesID: "s1")
    let media = MediaInfo(tmdb_id: 100, source: "themoviedb", title: "长风渡", type: "电视剧")

    let lookup = Task {
      await PlaybackMetadataLookup.metadata(for: item, media: media, on: connection, scope: scope)
    }
    try await waitUntil { PlaybackURLProtocol.stub.requests().contains { $0.url.path == seasonPath } }
    service.invalidate()
    gate.signal()
    let result = await lookup.value
    XCTAssertNil(result, "作用域在查季集列表期间失效时，不应返回半成品剧名元数据")
  }

  func testPlaybackLookupKeepsScopeAfterSameAccountTokenRefresh() async throws {
    configureDefaultOrderLibrary()
    let service = makeSessionOwnedPlaybackService()
    let coordinator = service.sessionScope.playbackCoordinator
    replacePlaybackAccount(on: service, switchingUser: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: backendVersion)
    XCTAssertTrue(coordinator === service.sessionScope.playbackCoordinator)
    let result = await coordinator.episodePlaybackLookup(for: [try groupEpisode(0)], context: context(), forceRefresh: true)
    XCTAssertEqual(result?.availability, [.playable(server: "emby")])
    XCTAssertTrue(PlaybackURLProtocol.stub.requests().contains {
      $0.url.path.hasSuffix("/MediaServers") && $0.headers["Authorization"] == "Bearer refreshed-token"
    })
  }

  func testTokenRefreshDuringTmdbAccessReadKeepsConfigurationWithinLookupRound() async throws {
    // 凭据变化没有改变账号和权限，沿用在途的配置读取，在同一轮完成 TMDB 补查。
    configureLibraryWithoutEpisodeIDs(
      #"{"Id":"e-bg","Type":"Episode","ParentIndexNumber":2,"IndexNumber":3,"Name":"Other","Path":"/emby/长风渡/Season 2/03.mkv","ProviderIds":{"Tvdb":"8001"}}"#)
    configureTvdbOnlyLibraryWithTmdbAccess()
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.mediaDetailGates["/api/v1/system/env"] = gate }
    let episode = try groupEpisode(0)
    let tmdbEpisodeID = try XCTUnwrap(episode.tmdbEpisodeID)
    let directory = ScriptedTmdbDirectory(found: ["tvdb 8001": [TmdbFoundEpisode(id: tmdbEpisodeID, showID: 100)]])
    let service = makeService()
    let coordinator = makeCoordinator(service, tmdb: directory, retryDelay: .milliseconds(300))
    let (first, firstSubscription) = lookupRoundEnd(coordinator)

    let checking = await coordinator.episodeAvailability(for: [episode], context: context())
    guard case .uncertain? = checking?.first else { return XCTFail("TMDB 配置还没读到时先按本地结果显示") }
    try await waitUntil { PlaybackURLProtocol.stub.requests().contains { $0.url.path == "/api/v1/system/env" } }
    replacePlaybackAccount(on: service, switchingUser: false)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: backendVersion)
    PlaybackURLProtocol.stub.configure { $0.mediaDetailGates["/api/v1/system/env"] = nil }
    gate.signal()
    await fulfillment(of: [first], timeout: 5)
    firstSubscription.cancel()
    let firstCalls = await directory.networkCalls
    XCTAssertEqual(firstCalls, 1)
    let after = await coordinator.episodeAvailability(for: [episode], context: context())
    XCTAssertEqual(after, [.playable(server: "emby")])
    XCTAssertEqual(PlaybackURLProtocol.stub.requests().filter { $0.url.path == "/api/v1/system/env" }.count, 1)
  }

  func testRejectedTransferLookupUsesRecordFromOneReplayAfterTokenRefresh() async throws {
    try await checkTransferLookupDuringRenewal(.recovered)
  }

  func testRejectedChildLookupDoesNotReportEpisodeMissingAfterTokenRefresh() async throws {
    try await checkTransferLookupDuringRenewal(.rejectedAgain)
  }

  func testCancelledLookupDoesNotReportEpisodeMissingAfterTokenRefresh() async throws {
    try await checkTransferLookupDuringRenewal(.cancelled)
  }

  private enum TransferLookupOutcome { case recovered, rejectedAgain, cancelled }

  private func checkTransferLookupDuringRenewal(_ outcome: TransferLookupOutcome) async throws {
    // 成功时只能靠重发拿到的整理记录匹配。再次被拒时还有服务器上的季集号可供判断。
    configureLibraryWithoutEpisodeIDs(outcome == .recovered
      ? Self.unnumberedFile : Self.embyEpisode("unnumbered", season: 2, episode: 3, tmdb: nil))
    let service = makeSessionOwnedPlaybackService()
    let coordinator = service.sessionScope.playbackCoordinator
    let episode = try groupEpisode(0)
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure {
      $0.transferHistoryPages["长风渡*|1"] = #"{"list":[],"total":0}"#
      $0.transferHistoryGate = gate
      $0.transferHistoryStatus = outcome == .cancelled ? 200 : 401
    }
    var refreshes = [Int]()
    let subscription = coordinator.episodeIndexRefreshes.sink { refreshes.append($0) }
    defer { subscription.cancel() }

    let context = context()
    let lookup = Task { await coordinator.episodePlaybackLookup(for: [episode], context: context, forceRefresh: true) }
    try await waitUntil { PlaybackURLProtocol.stub.requests().contains { $0.url.path == "/api/v1/history/transfer" } }
    replacePlaybackAccount(on: service, switchingUser: false)
    XCTAssertTrue(coordinator === service.sessionScope.playbackCoordinator)
    if outcome == .cancelled { lookup.cancel() }
    PlaybackURLProtocol.stub.configure {
      $0.transferHistoryGate = nil
      if outcome == .recovered {
        $0.transferHistoryStatus = 200
        $0.transferHistoryPages["长风渡*|1"] = Self.transferPage([Self.transferRecord(mediaID: "100")], total: 1)
      }
    }
    gate.signal()

    let result = await lookup.value
    let requests = PlaybackURLProtocol.stub.requests()
    XCTAssertFalse(requests.contains { ["/api/v1/login/access-token", "/api/v1/user/current"].contains($0.url.path) })
    if outcome == .cancelled {
      XCTAssertNil(result, "用户取消不能解释为媒体服务器上没有这一集")
      XCTAssertTrue(refreshes.isEmpty)
      return
    }
    let history = requests.filter { $0.url.path == "/api/v1/history/transfer" }
    XCTAssertEqual(history.map { $0.headers["Authorization"] }, ["Bearer mp-token", "Bearer refreshed-token"])
    XCTAssertEqual(transferHistoryQueries(), ["长风渡*|1", "长风渡*|1"])
    XCTAssertEqual(refreshes, [context.tmdbID])
    if outcome == .recovered {
      XCTAssertEqual(result?.availability, [.playable(server: "emby")])
    } else {
      guard case .uncertain(let server, _)? = result?.availability.first else {
        return XCTFail("整理记录再次被拒时应保留季集号匹配，不能误报缺集或确认可播")
      }
      XCTAssertEqual(server, "emby")
    }
  }

  private func makeSessionOwnedPlaybackService() -> APIService {
    let service = makeService()
    service.makePlaybackCoordinatorForTesting = {
      PlaybackCoordinator(
        apiService: $0, mediaServerSession: PlaybackURLProtocol.session, isEnabledInSettings: { true },
        tmdbDirectory: OfflineTmdbDirectory())
    }
    return service
  }

  private func replacePlaybackAccount(on service: APIService, switchingUser: Bool) {
    let name = switchingUser ? "viewer" : "admin"
    let token = "refreshed-token"
    service.replaceSessionForTesting(
      baseURL: Self.mpBase, token: token,
      currentUser: Token(
        access_token: token, token_type: "bearer", super_user: FlexibleBool(!switchingUser), permissions: nil,
        user_id: switchingUser ? 2 : 1, user_name: name, avatar: nil),
      username: name)
  }

  func testTearDownStopsLookupRoundsAndEpisodeLookups() async throws {
    configureLibraryWithoutEpisodeIDs(
      #"{"Id":"far","Type":"Episode","ParentIndexNumber":2,"IndexNumber":38,"Path":"/emby/长风渡/Season 2/38.mkv","ProviderIds":{"Tvdb":"8038"}}"#)
    configureTvdbOnlyLibraryWithTmdbAccess()
    let episode = try groupEpisode(0)
    let directory = ScriptedTmdbDirectory(released: false)
    let service = makeService()
    let coordinator = makeCoordinator(service, tmdb: directory)

    let noRoundEnd = expectation(description: "拆除后不再通知补查结束")
    noRoundEnd.isInverted = true
    let subscription = coordinator.evidenceUpdates.sink { _ in noRoundEnd.fulfill() }
    defer { subscription.cancel() }

    let checking = await coordinator.episodeAvailability(for: [episode], context: context(), forceRefresh: true)
    XCTAssertEqual(checking, [.checking(server: "emby", files: 1)], "先开一轮补查")

    for _ in 0..<300 {
      if await directory.networkCalls >= 1 { break }
      try await Task.sleep(for: .milliseconds(10))
    }
    let lookupsStarted = await directory.networkCalls
    XCTAssertGreaterThanOrEqual(lookupsStarted, 1, "补查已经发出请求")

    service.invalidate()
    coordinator.tearDown()
    await directory.release()
    await fulfillment(of: [noRoundEnd], timeout: 1)

    let afterTearDown = await coordinator.episodeAvailability(for: [episode], context: context())
    XCTAssertNil(afterTearDown)
    let afterTearDownLookup = await coordinator.episodePlaybackLookup(for: [episode], context: context())
    XCTAssertNil(afterTearDownLookup)
    let afterTearDownProgress = await coordinator.seriesProgress(
      for: .serverItem(serverName: "emby", itemID: "s1"), context: context())
    XCTAssertNil(afterTearDownProgress)

    let requestsBefore = PlaybackURLProtocol.stub.requests().count
    await coordinator.requestLibraryScan(context: context(), scope: .everything)
    XCTAssertEqual(PlaybackURLProtocol.stub.requests().count, requestsBefore, "拆除后不再发刷新请求")
  }

  func testServerPoolRejectsConnectionsAfterTearDown() async throws {
    configureDefaultOrderLibrary()
    let service = makeService()
    let pool = PlaybackServerPool(apiService: service, mediaServerSession: PlaybackURLProtocol.session)
    let catalog = try await pool.catalog()
    let server = try XCTUnwrap(catalog.playable.first)

    let connected = try await pool.withConnection(to: server) { _ in 1 }
    XCTAssertEqual(connected, 1, "拆除前可以正常建连")

    service.invalidate()
    pool.tearDown()
    let requestsBefore = PlaybackURLProtocol.stub.requests().count
    do {
      _ = try await pool.withConnection(to: server) { _ in 2 }
      XCTFail("拆除后不应再建连")
    } catch {
      XCTAssertTrue(error is CancellationError, "\(error)")
    }
    XCTAssertEqual(PlaybackURLProtocol.stub.requests().count, requestsBefore, "拆除后不再发建连请求")
  }

  func testEpisodeLookupsAreOffWhenInAppPlaybackIsUnavailable() async throws {
    configureDefaultOrderLibrary()
    let episode = try groupEpisode(0)
    let context = context()
    let target = PlaybackTarget.serverItem(serverName: "emby", itemID: "s1")

    backendVersion = "v3.2.5"
    await assertGated(makeCoordinator(makeService()), episode: episode, context: context, target: target)

    backendVersion = "v3.2.6"
    enabledInSettings = false
    await assertGated(makeCoordinator(makeService()), episode: episode, context: context, target: target)

    enabledInSettings = true
    await assertGated(makeCoordinator(makeService(superUser: false)), episode: episode, context: context, target: target)

    let allowed = makeCoordinator(makeService())
    let allowedAvailability = await allowed.episodeAvailability(for: [episode], context: context)
    XCTAssertEqual(allowedAvailability, [.playable(server: "emby")], "门禁放行时仍能正常判断")
    let allowedLookup = await allowed.episodePlaybackLookup(for: [episode], context: context)
    XCTAssertNotNil(allowedLookup)
    let allowedProgress = await allowed.seriesProgress(for: target, context: context)
    XCTAssertNotNil(allowedProgress)
    let allowedContinuation = await allowed.seriesContinuation(context)
    XCTAssertNotNil(allowedContinuation)

    let requestsBefore = PlaybackURLProtocol.stub.requests().count
    await allowed.requestLibraryScan(context: context, scope: .everything)
    XCTAssertGreaterThan(
      PlaybackURLProtocol.stub.requests().count, requestsBefore, "门禁放行时确实会叫服务器入库")
  }

  private func assertGated(
    _ coordinator: PlaybackCoordinator, episode: MoviePilotEpisode, context: EpisodePlaybackContext,
    target: PlaybackTarget
  ) async {
    let requestsBefore = PlaybackURLProtocol.stub.requests().count
    let availability = await coordinator.episodeAvailability(for: [episode], context: context)
    XCTAssertNil(availability)
    let lookup = await coordinator.episodePlaybackLookup(for: [episode], context: context)
    XCTAssertNil(lookup)
    let progress = await coordinator.seriesProgress(for: target, context: context)
    XCTAssertNil(progress)
    let continuation = await coordinator.seriesContinuation(context)
    XCTAssertNil(continuation)
    await coordinator.requestLibraryScan(context: context, scope: .everything)
    XCTAssertEqual(PlaybackURLProtocol.stub.requests().count, requestsBefore, "门禁拦截时五个入口都不应发请求")
  }

}

// MARK: - Emby 分卷

extension PlaybackCoordinatorTests {
  private var multipartMovie: PlaybackTarget { .serverItem(serverName: "emby", itemID: "m1") }

  /// 两段的长度与分卷样本相同。剧集只有主条目带季集和外部编号，第二段没有段号或媒体源。
  private func configureMultipart(
    episode: Bool = false, firstPlayed: Bool = false, firstSeconds: Int = 0,
    secondPlayed: Bool = false, secondSeconds: Int = 0
  ) {
    configureDefaultOrderLibrary()
    let id = episode ? "e-s2e3" : "m1"
    let kind = episode
      ? #""Type":"Episode","SeriesId":"s1","ParentIndexNumber":2,"IndexNumber":3,"ProviderIds":{"Tmdb":"555"}"#
      : #""Type":"Movie""#
    let first = """
      {"Id":"\(id)",\(kind),"Name":"正片","PartCount":2,"RunTimeTicks":1200920000,
       "UserData":{"Played":\(firstPlayed),"PlaybackPositionTicks":\(firstSeconds * 10000000)}}
      """
    let second = """
      {"Id":"cd2","Type":"Video","ExtraType":"AdditionalPart","RunTimeTicks":1199530000,
       "UserData":{"Played":\(secondPlayed),"PlaybackPositionTicks":\(secondSeconds * 10000000)}}
      """
    func source(_ name: String, audio: Int) -> String {
      """
      {"PlaySessionId":"ps-\(name)","MediaSources":[{"Id":"src-\(name)","Container":"mkv","Protocol":"File",
        "DefaultAudioStreamIndex":\(audio),"MediaStreams":[{"Type":"Video","Index":0,"Codec":"hevc"},
        {"Type":"Audio","Index":\(audio),"Codec":"aac","Language":"eng"},
        {"Type":"Subtitle","Index":\(audio + 1),"Codec":"srt","Language":"fra"}]}]}
      """
    }
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|\(id)"] = first
      $0.items["\(Self.lan)|cd2"] = second
      $0.additionalParts["\(Self.lan)|\(id)"] = Self.embyEpisodes(second)
      $0.playbackInfoByItem["\(Self.lan)|\(id)"] = source("cd1", audio: 1)
      $0.playbackInfoByItem["\(Self.lan)|cd2"] = source("cd2", audio: 3)
      if episode {
        let next = Self.embyEpisode("e-next", season: 2, episode: 4, tmdb: 556)
        $0.items["\(Self.lan)|e-next"] = next
        $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(first, next)
      }
    }
  }

  private var partRequests: [PlaybackStub.Recorded] {
    PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/AdditionalParts") }
  }

  private func partScreen(_ coordinator: PlaybackCoordinator, _ session: PlaybackSession) -> (MediaSession, EngineSignalsStandIn) {
    let engine = EngineSignalsStandIn()
    session.usePlayerForTesting(AetherPlayer(
      signalsForTesting: engine.signals, canSeek: true, openStream: engine.openStream))
    let screen = MediaSession(
      session: session, onExit: { coordinator.endSession(session, notice: $0) },
      onSwitchItem: { coordinator.switchItem($0, in: session, completion: $1) })
    screen.start()
    return (screen, engine)
  }

  private func readyPartScreen(_ coordinator: PlaybackCoordinator) async throws -> (MediaSession, EngineSignalsStandIn) {
    await run(coordinator, multipartMovie)
    let session = try XCTUnwrap(coordinator.session)
    let (screen, engine) = partScreen(coordinator, session)
    let player = screen.enginePlayer
    try await engine.waitUntilEngineTakesOver(player)
    await session.partLoad?.value
    engine.finishReading(chapters: [])
    try await waitUntil { screen.canSeek }
    return (screen, engine)
  }

  func testTimelineScrubAcrossPartsLoadsOnlyOnCommitAndReportsLocalTime() async throws {
    configureMultipart(secondSeconds: 81)
    let coordinator = makeCoordinator(makeService())
    let (screen, engine) = try await readyPartScreen(coordinator)
    let session = screen.session
    let viewState = VideoPlayer.ViewState()
    viewState.connect(mediaSession: screen)
    defer { viewState.disconnect(); screen.stop() }
    let player = screen.enginePlayer
    player.clockDidChange(77, status: .playing, hasFirstFrame: true, isSeeking: false, isBuffering: false)
    let timeline = try XCTUnwrap(screen.timeline)
    XCTAssertEqual(timeline.duration.seconds, 240.045, accuracy: 0.001)
    XCTAssertEqual(screen.timelineSeconds, .seconds(77))
    viewState.beginScrub()
    viewState.scrubbedSeconds = .seconds(150)
    XCTAssertFalse(screen.seekOnTimeline(to: .seconds(150), using: timeline, preview: true))
    viewState.cancelScrub()
    XCTAssertEqual(session.playback.stream.item.id, "m1")
    XCTAssertFalse(screen.isSeeking)
    XCTAssertEqual(screen.timelineSeconds, .seconds(77))

    viewState.beginScrub()
    let target = timeline.segments[1].start + .seconds(15)
    viewState.scrubbedSeconds = target
    viewState.commitScrub(resumePlayback: true)
    XCTAssertEqual(screen.timelineSeconds, target)
    XCTAssertEqual(screen.seconds, .seconds(77), "切换前原文件仍读段内时钟")
    try await waitUntil { session.playback.stream.item.id == "cd2" }
    XCTAssertEqual(session.startSeconds, 15, accuracy: 0.001)
    XCTAssertEqual(try XCTUnwrap(player.loadedStartTime), 15, accuracy: 0.001)
    XCTAssertEqual(PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/cd2/PlaybackInfo") }.count, 1)
    try await engine.waitUntilEngineTakesOver(player)
    engine.finishReading(chapters: [])
    try await waitUntil { screen.canSeek }
    session.saveProgress()
    await coordinator.reporterForTesting.waitForQueued()
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/cd2/UserData") })
    for position in [15.0, 22.0] {
      player.clockDidChange(position, status: .playing, hasFirstFrame: true, isSeeking: false, isBuffering: false)
    }
    XCTAssertEqual(screen.timelineSeconds.seconds, 142.092, accuracy: 0.001)
    XCTAssertEqual(screen.seconds, .seconds(22))
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
    let first = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/m1/UserData")
    let second = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/cd2/UserData")
    XCTAssertEqual(first["PlaybackPositionTicks"] as? Int, 770000000)
    XCTAssertEqual(second["PlaybackPositionTicks"] as? Int, 220000000)
    let stop = try lastPlaybackRequestBody(path: "/Sessions/Playing/Stopped")
    XCTAssertEqual(stop["ItemId"] as? String, "cd2")
    XCTAssertEqual(stop["PositionTicks"] as? Int, 220000000)
  }

  func testTimelineFreezesGestureAndKeepsMeasuredLengthOnCrossingBack() async throws {
    configureMultipart(firstPlayed: true, secondSeconds: 75)
    let coordinator = makeCoordinator(makeService())
    let (screen, engine) = try await readyPartScreen(coordinator)
    let viewState = VideoPlayer.ViewState()
    viewState.connect(mediaSession: screen)
    defer { viewState.disconnect(); screen.stop() }
    let player = screen.enginePlayer
    viewState.beginScrub()
    viewState.scrubbedSeconds = .seconds(50)
    viewState.commitScrub(resumePlayback: true)
    try await waitUntil { screen.session.playback.stream.item.id == "m1" }
    try await engine.waitUntilEngineTakesOver(player)
    engine.finishReading(chapters: [])
    try await waitUntil { screen.canSeek }
    viewState.beginScrub()
    let snapshot = try XCTUnwrap(viewState.progressTimeline)
    viewState.scrubbedSeconds = snapshot.segments[1].start + .seconds(8)
    engine.duration = 145
    try await waitUntil { screen.runtime == .seconds(145) }
    XCTAssertEqual(viewState.progressTimeline, snapshot)
    viewState.commitScrub(resumePlayback: true)
    try await waitUntil { screen.session.playback.stream.item.id == "cd2" }
    XCTAssertEqual(screen.session.startSeconds, 8, accuracy: 0.001)
    XCTAssertEqual(screen.timeline?.offset, .seconds(145))
    await coordinator.reporterForTesting.waitForQueued()
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/m1/UserData") })
  }

  func testTimelineSeekWinsOverOldPartEndingAndAvoidsStartingAtEOF() async throws {
    configureMultipart(secondSeconds: 65)
    let coordinator = makeCoordinator(makeService())
    let (screen, engine) = try await readyPartScreen(coordinator)
    defer { screen.stop() }
    let timeline = try XCTUnwrap(screen.timeline)
    XCTAssertFalse(screen.seekOnTimeline(to: .seconds(120), using: timeline, preview: true))
    XCTAssertTrue(screen.seekOnTimeline(to: timeline.duration, using: timeline))
    engine.publishTransport(.ended)
    try await waitUntil { screen.session.playback.stream.item.id == "cd2" }
    let expected = VideoPlayer.ViewState.Scan.upperBound(runtime: .seconds(119.953))
    XCTAssertEqual(screen.session.startSeconds, expected.seconds, accuracy: 0.001)
    XCTAssertEqual(PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/cd2/PlaybackInfo") }.count, 1)
  }

  func testTimelineRepeatedJumpsCoalesceAcrossBoundaryAndKeepPause() async throws {
    configureMultipart(firstPlayed: true, secondSeconds: 67)
    let coordinator = makeCoordinator(makeService())
    let (screen, engine) = try await readyPartScreen(coordinator)
    defer { screen.stop() }
    let player = screen.enginePlayer
    engine.pause()
    try await waitUntil { screen.playbackRequestStatus == .paused }
    player.clockDidChange(5, status: .paused, hasFirstFrame: true, isSeeking: false, isBuffering: false)
    let before = PlaybackURLProtocol.stub.requests().count
    XCTAssertTrue(screen.seek(by: .seconds(-10)))
    XCTAssertTrue(screen.seek(by: .seconds(-10)))
    XCTAssertEqual(screen.timelineSeconds.seconds, 105.092, accuracy: 0.001)
    try await waitUntil { screen.session.playback.stream.item.id == "m1" }
    XCTAssertEqual(screen.session.startSeconds, 105.092, accuracy: 0.001)
    try await engine.waitUntilEngineTakesOver(player)
    XCTAssertEqual(engine.requestedAutoplay, false)
    engine.becomeReadyPaused()
    try await waitUntil { screen.canSeek }
    XCTAssertEqual(screen.playbackRequestStatus, .paused)
    XCTAssertEqual(requestPaths(after: before).filter { $0.contains("/m1/PlaybackInfo") }.count, 1)
    await coordinator.reporterForTesting.waitForQueued()
    let started = try lastPlaybackRequestBody(path: "/Sessions/Playing")
    XCTAssertEqual(started["IsPaused"] as? Bool, true)
  }

  func testPartSeekPastShorterStreamRestartsPausedAndProtectsProgress() async throws {
    for known in [true, false] {
      PlaybackURLProtocol.stub.reset()
      configureMultipart(secondSeconds: 73)
      if known {
        PlaybackURLProtocol.stub.configure {
          $0.playbackInfoByItem["\(Self.lan)|cd2"] =
            #"{"MediaSources":[{"Id":"short","Container":"mkv","RunTimeTicks":800000000}]}"#
        }
      }
      let coordinator = makeCoordinator(makeService())
      let (screen, engine) = try await readyPartScreen(coordinator)
      defer { screen.stop() }
      let player = screen.enginePlayer
      engine.pause()
      try await waitUntil { screen.playbackRequestStatus == .paused }
      let timeline = try XCTUnwrap(screen.timeline)
      XCTAssertTrue(screen.seekOnTimeline(to: timeline.segments[1].start + .seconds(85), using: timeline))
      try await waitUntil { screen.session.playback.stream.item.id == "cd2" }
      try await engine.waitUntilEngineTakesOver(player)
      if !known {
        XCTAssertEqual(player.loadedStartTime, 85)
        let generation = player.generation
        engine.duration = 80
        engine.becomeReadyPaused()
        try await waitUntil { player.generation != generation }
        try await engine.waitUntilEngineTakesOver(player)
      }
      XCTAssertEqual(screen.session.startSeconds, 0)
      XCTAssertNil(player.loadedStartTime)
      XCTAssertEqual(engine.requestedAutoplay, false)
      engine.becomeReadyPaused()
      player.clockDidChange(0, status: .paused, hasFirstFrame: true, isSeeking: false, isBuffering: false)
      player.clockDidChange(1, status: .playing, hasFirstFrame: true, isSeeking: false, isBuffering: false)
      screen.stop()
      await coordinator.reporterForTesting.waitForQueued()
      XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/cd2/UserData") })
    }
  }

  func testChangingItemSupersedesPausedSeekBeforePlaybackCanResume() async throws {
    for changeVersion in [false, true] {
      PlaybackURLProtocol.stub.reset()
      configureMultipart()
      let coordinator = makeCoordinator(makeService())
      let (screen, engine) = try await readyPartScreen(coordinator)
      let gate = DispatchSemaphore(value: 0)
      defer { gate.signal(); screen.stop() }
      engine.pause()
      try await waitUntil { screen.playbackRequestStatus == .paused }
      screen.enginePlayer.clockDidChange(33, status: .paused, hasFirstFrame: true, isSeeking: false, isBuffering: false)
      PlaybackURLProtocol.stub.configure {
        $0.playbackInfoGate = gate
        $0.items["\(Self.lan)|e-next"] = Self.embyEpisode("e-next", season: 1, episode: 2, tmdb: 556)
      }
      XCTAssertTrue(screen.seekOnTimeline(to: .seconds(changeVersion ? 140 : 50), using: screen.timeline))
      screen.setPlaybackRequestStatus(status: .playing)
      XCTAssertTrue(screen.isSeeking)
      if changeVersion {
        var intent = try XCTUnwrap(screen.playbackItem).resumingIntent(at: screen.seconds)
        intent.configuration.selectMediaSource(id: "gone")
        screen.playNewItem(intent: intent)
      } else {
        screen.playNewItem(intent: PlaybackIntent(item: BaseItemDto(id: "e-next")))
      }
      XCTAssertFalse(screen.isSeeking)
      XCTAssertEqual(screen.playbackRequestStatus, .paused)
      XCTAssertEqual(screen.timelineSeconds, .seconds(33))
      try await Task.sleep(for: .milliseconds(120))
      XCTAssertEqual(screen.state, .loadingItem)
      XCTAssertEqual(screen.playbackRequestStatus, .paused)
      gate.signal()
      await coordinator.switchTaskForTesting?.value
      if changeVersion {
        XCTAssertNotNil(screen.commandError)
        XCTAssertEqual(screen.item.id, "m1")
        XCTAssertEqual(screen.playbackRequestStatus, .paused)
        XCTAssertEqual(screen.timelineSeconds, .seconds(33))
      } else {
        XCTAssertEqual(screen.item.id, "e-next")
        XCTAssertEqual(screen.playbackRequestStatus, .playing)
        XCTAssertEqual(screen.seconds, .zero)
      }
      XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/cd2/PlaybackInfo") })
      screen.stop()
      await coordinator.reporterForTesting.waitForQueued()
    }
  }

  func testTimelinePartPreparationFailureKeepsCurrentItemAndPosition() async throws {
    configureMultipart()
    let coordinator = makeCoordinator(makeService())
    let (screen, _) = try await readyPartScreen(coordinator)
    defer { screen.stop() }
    let player = screen.enginePlayer
    let generation = player.generation
    player.clockDidChange(108, status: .playing, hasFirstFrame: true, isSeeking: false, isBuffering: false)
    PlaybackURLProtocol.stub.configure {
      $0.playbackInfoByItem["\(Self.lan)|cd2"] = #"{"ErrorCode":"NotAllowed","MediaSources":[]}"#
    }
    XCTAssertTrue(screen.seekOnTimeline(to: .seconds(129), using: screen.timeline))
    try await waitUntil { screen.commandError != nil }
    XCTAssertFalse(screen.isStopped)
    XCTAssertFalse(screen.isSeeking)
    XCTAssertEqual(screen.session.playback.stream.item.id, "m1")
    XCTAssertEqual(screen.timelineSeconds, .seconds(108))
    XCTAssertEqual(player.generation, generation)
  }

  func testTimelineWithoutSecondDurationKeepsLocalSliderAndManualSelection() async throws {
    configureMultipart()
    PlaybackURLProtocol.stub.configure {
      $0.additionalParts["\(Self.lan)|m1"] = Self.embyEpisodes(#"{"Id":"cd2","Type":"Video"}"#)
    }
    let coordinator = makeCoordinator(makeService())
    let (screen, _) = try await readyPartScreen(coordinator)
    defer { screen.stop() }
    XCTAssertNil(screen.timeline)
    XCTAssertEqual(screen.timelineRuntime, screen.runtime)
    XCTAssertEqual(screen.playbackItem?.parts.count, 2)
    screen.selectPart("cd2")
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(screen.session.playback.stream.item.id, "cd2")
  }

  func testMultipartProgressRendersOneSliderWithUnequalParts() async throws {
    configureMultipart(firstPlayed: true, secondSeconds: 75)
    PlaybackURLProtocol.stub.configure {
      let key = "\(Self.lan)|m1"
      $0.items[key] = $0.items[key]?.replacingOccurrences(of: "\"PartCount\":2", with: "\"PartCount\":3")
      $0.additionalParts[key] = Self.embyEpisodes(
        #"{"Id":"cd2","Type":"Video","RunTimeTicks":1800000000,"UserData":{"PlaybackPositionTicks":750000000}}"#,
        #"{"Id":"cd3","Type":"Video","RunTimeTicks":900000000}"#)
    }
    let coordinator = makeCoordinator(makeService())
    let (screen, engine) = try await readyPartScreen(coordinator)
    let viewState = VideoPlayer.ViewState()
    viewState.connect(mediaSession: screen)
    defer { viewState.disconnect(); screen.stop() }
    engine.hasFirstFrame = true
    screen.enginePlayer.clockDidChange(75, status: .playing, hasFirstFrame: true, isSeeking: false, isBuffering: false)
    viewState.showProgress()
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first { $0.isKeyWindow }
    let view = VideoPlayer.PlaybackControls.PlaybackProgress()
      .environment(viewState).environment(screen)
      .environmentObject(viewState.focusCoordinator).environmentObject(viewState.toastProxy)
      .colorScheme(.dark).padding(.horizontal, 65)
      .frame(width: 1600, height: 180)
      .background(Color(red: 0.07, green: 0.10, blue: 0.15))
    let host = UIHostingController(rootView: view)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    func sliderCount(_ view: UIView) -> Int {
      if view is UISliderContainer<Double> { return 1 }
      return view.subviews.reduce(0) { $0 + sliderCount($1) }
    }
    host.view.layoutIfNeeded()
    try await waitUntil { sliderCount(window) > 0 }
    XCTAssertEqual(sliderCount(window), 1)
    try await Task.sleep(for: .milliseconds(500))
    let bounds = window.bounds
    let crop = CGRect(x: bounds.midX - 800, y: bounds.midY - 90, width: 1600, height: 180)
    let image = UIGraphicsImageRenderer(size: crop.size).image { _ in
      window.drawHierarchy(in: bounds.offsetBy(dx: -crop.minX, dy: -crop.minY), afterScreenUpdates: true)
    }
    let attachment = XCTAttachment(image: image)
    attachment.name = "MultipartTimeline"
    attachment.lifetime = .keepAlways
    add(attachment)
    XCTAssertEqual(viewState.progressTimeline?.ranges.count, 3)
    XCTAssertEqual(try XCTUnwrap(viewState.progressRuntime).seconds, 390.092, accuracy: 0.001)
    XCTAssertEqual(viewState.scrubbedSeconds.seconds, 195.092, accuracy: 0.001)
  }

  func testInterruptedPlaybackHintIncludesPreviousPartsAndSurvivesDismissal() async throws {
    configureMultipart(firstPlayed: true)
    let coordinator = makeCoordinator(makeService())
    let (screen, _) = try await readyPartScreen(coordinator)
    defer { screen.stop() }
    let panel = PlaybackInterruptionView(mediaSession: screen)
    let session = screen.session
    session.handleCurrent(.positionConfirmed(0.5, isPlaying: true))
    session.handleCurrent(.failed(.init(kind: "vodSourceFailed", message: "")))
    XCTAssertEqual(panel.resumeHint, "重试将从 2:01 继续播放")
    screen.retryPlayback()
    await coordinator.switchTaskForTesting?.value
    XCTAssertNil(session.interruption)
    XCTAssertEqual(panel.resumeHint, "重试将从 2:01 继续播放")
    session.handleCurrent(.positionConfirmed(65, isPlaying: true))
    session.handleCurrent(.failed(.init(kind: "vodSourceFailed", message: "")))
    XCTAssertEqual(panel.resumeHint, "重试将从 3:05 继续播放")
  }

  func testMultipartStartUsesSourceDurationEvenWithOnlyOneVersion() async throws {
    for (item, source) in [(7200, 9000), (9000, 7200)] {
      PlaybackURLProtocol.stub.reset()
      configureMultipart()
      PlaybackURLProtocol.stub.configure {
        $0.items["\(Self.lan)|m1"] = """
          {"Id":"m1","Type":"Movie","PartCount":2,"RunTimeTicks":\(item * 10000000),
           "UserData":{"Played":false,"PlaybackPositionTicks":66000000000}}
          """
        $0.playbackInfoByItem["\(Self.lan)|m1"] = """
          {"MediaSources":[{"Id":"main","ItemId":"m1","Container":"mkv","RunTimeTicks":\(source * 10000000)}]}
          """
      }
      let coordinator = makeCoordinator(makeService())
      let watch = await coordinator.movieWatchState(for: multipartMovie)
      let expected = source == 9000 ? 6600.0 : 7200.0
      XCTAssertEqual(watch?.watchedSeconds, expected)
      await run(coordinator, multipartMovie)
      let session = try XCTUnwrap(coordinator.session)
      let (screen, _) = partScreen(coordinator, session)
      await session.partLoad?.value
      XCTAssertEqual(session.playback.stream.item.id, source == 9000 ? "m1" : "cd2")
      XCTAssertEqual(session.startSeconds, source == 9000 ? 6600 : 0)
      XCTAssertEqual(session.item.parts.first?.runtimeSeconds, Double(source))
      screen.stop()
      await coordinator.reporterForTesting.waitForQueued()
    }
  }

  private func configureAlternateParts(_ id: String, secondPlayed: Bool, knownRuntime: Bool = true) {
    PlaybackURLProtocol.stub.configure {
      let duration = knownRuntime ? #","RunTimeTicks":90000000000"# : ""
      $0.playbackInfoByItem["\(Self.lan)|\(id)"] = """
        {"MediaSources":[{"Id":"main","ItemId":"\(id)","Container":"mkv","RunTimeTicks":72000000000},
          {"Id":"alt","ItemId":"version-b","Name":"第1集 - 中字","Container":"mkv"\(duration)}]}
        """
      $0.additionalParts["\(Self.lan)|version-b"] = Self.embyEpisodes(
        #"{"Id":"b-2","Type":"Video","RunTimeTicks":18000000000,"UserData":{"Played":\#(secondPlayed)}}"#)
      $0.playbackInfoByItem["\(Self.lan)|b-2"] =
        #"{"MediaSources":[{"Id":"b-p2","Container":"mkv","RunTimeTicks":18000000000}]}"#
    }
  }

  func testMultipartRememberedVersionWithoutItemIDNeverPlaysPrimaryParts() async throws {
    configureMultipart(firstPlayed: true, secondSeconds: 79)
    PlaybackURLProtocol.stub.configure {
      $0.playbackInfoByItem["\(Self.lan)|m1"] = #"""
        {"MediaSources":[{"Id":"main","ItemId":"m1","Container":"mkv","RunTimeTicks":1200000000},
                         {"Id":"alt","Container":"mp4","RunTimeTicks":1500000000}]}
        """#
    }
    let service = makeService()
    let store = PlaybackVersionStore(profile: service.profileKey)
    defer { store.clear() }
    store.remember("alt", for: .init(server: "emby", itemID: "m1"))
    let coordinator = makeCoordinator(service)
    let watch = await coordinator.movieWatchState(for: multipartMovie)
    XCTAssertEqual(watch?.completed, false)
    XCTAssertNil(watch?.duration)
    XCTAssertNil(watch?.fraction)
    await run(coordinator, multipartMovie)
    let session = try XCTUnwrap(coordinator.session)
    let (screen, _) = partScreen(coordinator, session)
    await session.partLoad?.value
    XCTAssertEqual(session.mediaSource.id, "alt")
    XCTAssertEqual(session.playback.stream.item.id, "m1")
    XCTAssertEqual(session.item.partCount, 2)
    XCTAssertTrue(session.item.parts.isEmpty)
    XCTAssertNil(screen.timeline)
    XCTAssertEqual(screen.consumePlaybackNotice(), "暂时无法获取分段信息，本次仅播放第一段")
    XCTAssertTrue(partRequests.isEmpty)
    XCTAssertFalse(requestPaths(after: 0).contains("POST /Items/cd2/PlaybackInfo"))
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
    XCTAssertFalse(requestPaths(after: 0).contains("POST /Users/u-admin/Items/cd2/UserData"))
  }

  func testMultipartDiscardedSourceCannotTurnAnotherVersionIntoTheOnlyVersion() async throws {
    configureMultipart(episode: true, firstPlayed: true, secondPlayed: true)
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|s1"] = Self.series()
      // 主版本缺少媒体源 Id 会被解码器丢弃，剩下的版本仍不能借用它的已看完分段。
      $0.playbackInfoByItem["\(Self.lan)|e-s2e3"] = #"""
        {"MediaSources":[{"ItemId":"e-s2e3","Container":"mkv"},{"Id":"alt","Container":"mp4"}]}
        """#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "s1"))
    defer { coordinator.endCurrentSession() }
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.item.id, "e-s2e3")
    XCTAssertEqual(session.mediaSource.id, "alt")
    XCTAssertFalse(session.item.watchState.completed)
    XCTAssertTrue(partRequests.isEmpty)
  }

  func testMultipartFallbackWithBlankItemIDDropsLoadedListAndKeepsDurationsSeparate() async throws {
    configureMultipart(firstSeconds: 60)
    PlaybackURLProtocol.stub.configure {
      $0.playbackInfoByItem["\(Self.lan)|m1"] = #"""
        {"MediaSources":[{"Id":"main","ItemId":"m1","Container":"mkv","RunTimeTicks":1200000000},
                         {"Id":"alt","ItemId":"  ","Name":"备用","Container":"mp4","RunTimeTicks":1500000000}]}
        """#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, multipartMovie)
    let session = try XCTUnwrap(coordinator.session)
    let (screen, _) = partScreen(coordinator, session)
    await session.partLoad?.value
    let original = session.item
    XCTAssertEqual(original.parts.map(\.id), ["m1", "cd2"])
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "")))
    await coordinator.switchTaskForTesting?.value
    await session.partLoad?.value
    XCTAssertEqual(session.mediaSource.id, "alt")
    XCTAssertEqual(session.startSeconds, 60)
    XCTAssertTrue(session.item.parts.isEmpty)
    XCTAssertNil(screen.timeline)
    XCTAssertEqual(partRequests.count, 1)
    session.handleCurrent(.positionConfirmed(80, isPlaying: true))
    await coordinator.reporterForTesting.waitForQueued()
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.reportStoppedGate = gate }
    screen.stop()
    let main = coordinator.reporterForTesting.progressRead.applying(to: original, on: session.connection)
    XCTAssertEqual(main.parts.first?.position, 80, "首段仍共享主条目的观看位置")
    XCTAssertEqual(main.parts.first?.runtimeSeconds, 120, "归属不明的备用版不能改写原版片长")
    gate.signal()
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testMultipartRememberedVersionNeverBorrowsShorterFirstPartDuration() async throws {
    for known in [true, false] {
      PlaybackURLProtocol.stub.reset()
      configureMultipart()
      PlaybackURLProtocol.stub.configure {
        $0.items["\(Self.lan)|m1"] = #"""
          {"Id":"m1","Type":"Movie","PartCount":2,"RunTimeTicks":72000000000,
           "UserData":{"Played":false,"PlaybackPositionTicks":66000000000}}
          """#
      }
      configureAlternateParts("m1", secondPlayed: false, knownRuntime: known)
      let service = makeService()
      let store = PlaybackVersionStore(profile: service.profileKey)
      defer { store.clear() }
      store.remember("alt", for: .init(server: "emby", itemID: "m1"))
      let coordinator = makeCoordinator(service)
      let watch = await coordinator.movieWatchState(for: multipartMovie)
      XCTAssertEqual(watch?.watchedSeconds, 6600)
      XCTAssertEqual(watch?.duration, known ? 10800 : nil)
      await run(coordinator, multipartMovie)
      let session = try XCTUnwrap(coordinator.session)
      let (screen, _) = partScreen(coordinator, session)
      await session.partLoad?.value
      XCTAssertEqual(session.playback.stream.source.id, "alt")
      XCTAssertEqual(session.startSeconds, 6600)
      XCTAssertEqual(session.item.parts.map(\.id), ["version-b", "b-2"])
      XCTAssertEqual(session.item.parts.first?.runtimeSeconds, known ? 9000 : nil)
      screen.stop()
      await coordinator.reporterForTesting.waitForQueued()
    }
  }

  func testMultipartMovieDetailFollowsRememberedVersionAndSelectionChanges() async throws {
    configureMultipart(firstPlayed: true)
    configureAlternateParts("m1", secondPlayed: true)
    let service = makeService()
    let store = PlaybackVersionStore(profile: service.profileKey)
    defer { store.clear() }
    let file = ServerFileRef(server: "emby", itemID: "m1")
    store.remember("alt", for: file)
    let coordinator = makeCoordinator(service)
    let watched = await coordinator.movieWatchState(for: multipartMovie)
    XCTAssertEqual(watched?.completed, true)
    XCTAssertEqual(watched?.resumes, false)
    store.remember("main", for: file)
    let unfinished = await coordinator.movieWatchState(for: multipartMovie)
    XCTAssertEqual(unfinished?.completed, false)
    XCTAssertEqual(unfinished?.resumes, true)
    XCTAssertEqual(partRequests.map(\.url.path), ["/Videos/version-b/AdditionalParts", "/Videos/m1/AdditionalParts"])
    XCTAssertTrue(PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/PlaybackInfo") }
      .allSatisfy { $0.url.query?.contains("IsPlayback=false") == true })
  }

  func testMultipartSeriesAndEpisodeCardsUseSelectedVersionsPartsBeforeChoosingNextEpisode() async throws {
    configureMultipart(episode: true, firstPlayed: true)
    configureAlternateParts("e-s2e3", secondPlayed: true)
    PlaybackURLProtocol.stub.configure { $0.items["\(Self.lan)|s1"] = Self.series() }
    let service = makeService()
    let store = PlaybackVersionStore(profile: service.profileKey)
    defer { store.clear() }
    store.remember("alt", for: .init(server: "emby", itemID: "e-s2e3"))
    let coordinator = makeCoordinator(service)
    let target = PlaybackTarget.serverItem(serverName: "emby", itemID: "s1")
    let series = await coordinator.seriesContinuation(context())
    let row = await coordinator.episodePlaybackLookup(for: try groupSeason1(), context: context())
    let progress = await coordinator.seriesProgress(for: target)
    XCTAssertEqual(series?.progress.upNext?.episode.id, "e-next")
    XCTAssertEqual(progress?.upNext?.episode.id, "e-next")
    XCTAssertNil(row?.watchProgress[0])
    XCTAssertEqual(row?.serverRuntimeSeconds[0], 10800)
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/e-next/PlaybackInfo") })
    await run(coordinator, target)
    XCTAssertEqual(coordinator.session?.item.id, "e-next")
    XCTAssertEqual(partRequests.map(\.url.path), ["/Videos/version-b/AdditionalParts"])
    coordinator.endCurrentSession()
  }

  func testFromBeginningSwitchesToFirstPartEvenWithoutTimeline() async throws {
    configureMultipart(firstPlayed: true, secondSeconds: 75)
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|m1"] = #"{"Id":"m1","Type":"Movie","PartCount":2,"UserData":{"Played":true}}"#
    }
    let coordinator = makeCoordinator(makeService())
    let (screen, engine) = try await readyPartScreen(coordinator)
    defer { screen.stop() }
    XCTAssertEqual(screen.session.playback.stream.item.id, "cd2")
    XCTAssertNil(screen.timeline)
    engine.pause()
    try await waitUntil { screen.playbackRequestStatus == .paused }
    screen.playFromBeginning()
    try await waitUntil { screen.session.playback.stream.item.id == "m1" }
    XCTAssertEqual(screen.session.startSeconds, 0)
    XCTAssertEqual(screen.playbackRequestStatus, .playing)
  }

  func testMultipartDetailResumesSecondWithoutStartingFirst() async throws {
    configureMultipart(firstPlayed: true, secondPlayed: true, secondSeconds: 60)
    let coordinator = makeCoordinator(makeService())
    let state = await coordinator.movieWatchState(for: multipartMovie)
    XCTAssertEqual(try XCTUnwrap(state?.fraction), 180.092 / 240.045, accuracy: 0.000001)
    XCTAssertEqual(state?.resumes, true)
    await run(coordinator, multipartMovie)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.streamURL?.path, "/Videos/cd2/stream.mkv")
    XCTAssertEqual(session.startSeconds, 60)
    XCTAssertEqual(session.item.id, "m1")
    XCTAssertEqual(session.trackKey, .server(name: "emby", type: "movie", id: "m1"))
    XCTAssertEqual(session.mediaSources.map(\.id), ["src-cd1"])
    XCTAssertEqual(session.mediaSource.id, "src-cd2")
    XCTAssertEqual(session.playback.durationSeconds(playerSeconds: nil), 119.953)
    XCTAssertEqual(partRequests.count, 1, "起播复用详情的分段，第一段仍然现读")
    let request = try XCTUnwrap(partRequests.first)
    XCTAssertEqual(request.method, "GET")
    XCTAssertEqual(request.url.path, "/Videos/m1/AdditionalParts")
    XCTAssertEqual(request.url.query, "UserId=u-admin")
    session.itemDidLoadForTesting()
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
    let start = try lastPlaybackRequestBody(path: "/Sessions/Playing")
    XCTAssertEqual(start["ItemId"] as? String, "cd2")
    XCTAssertEqual(start["PlaySessionId"] as? String, "ps-cd2")
    XCTAssertEqual(start["MediaSourceId"] as? String, "src-cd2")
    XCTAssertEqual(start["PositionTicks"] as? Int, 600000000)
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/m1/UserData") })
  }

  func testMultipartDelayedListStillChainsAndProtectsSecondBeforeConfirmation() async throws {
    configureMultipart(secondSeconds: 74)
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.partsGate = gate }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, multipartMovie)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertTrue(partRequests.isEmpty)
    let (screen, engine) = partScreen(coordinator, session)
    let player = try XCTUnwrap(session.player)
    try await engine.waitUntilEngineTakesOver(player)
    engine.finishReading(chapters: [])
    try await waitUntil { self.partRequests.count == 1 }
    XCTAssertTrue(session.item.parts.isEmpty)
    XCTAssertEqual(player.loadedPreferences?.audioSourceStreamIndex, 1)
    let old = player.generation
    session.handleCurrent(.positionConfirmed(119, isPlaying: true))
    engine.publishTransport(.ended)
    try await waitUntil { screen.state == .loadingItem }
    gate.signal()
    try await waitUntil { session.playback.stream.item.id == "cd2" }
    XCTAssertEqual(session.startSeconds, 0)
    XCTAssertEqual(player.loadedPreferences?.audioSourceStreamIndex, 3)
    XCTAssertEqual(player.reportedTracks, .init())
    XCTAssertEqual(screen.playbackItem?.selectedPartID, "cd2")
    XCTAssertEqual(screen.item.id, "m1")
    XCTAssertEqual(partRequests.count, 1)
    screen.handlePlayerEvent(.statusChanged(.ended), generation: old)
    XCTAssertFalse(screen.isStopped)
    session.saveProgress()
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
    let requests = PlaybackURLProtocol.stub.requests()
    let events = try requests.filter { ["/Sessions/Playing", "/Sessions/Playing/Stopped"].contains($0.url.path) }.map {
      try XCTUnwrap(JSONSerialization.jsonObject(with: $0.body) as? [String: Any])
    }
    XCTAssertEqual(events.compactMap { $0["ItemId"] as? String }, ["m1", "m1", "cd2", "cd2"])
    XCTAssertEqual(events.compactMap { $0["PlaySessionId"] as? String }, ["ps-cd1", "ps-cd1", "ps-cd2", "ps-cd2"])
    let first = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/m1/UserData")
    XCTAssertEqual(first["Played"] as? Bool, true)
    XCTAssertEqual(first["PlaybackPositionTicks"] as? Int, 0)
    let second = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/cd2/UserData")
    XCTAssertEqual(second["PlaybackPositionTicks"] as? Int, 740000000)
  }

  func testLastPartAdvancesWithoutMarkingSkippedFirstPartComplete() async throws {
    configureMultipart(episode: true, firstSeconds: 64, secondSeconds: 82)
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .confirmedOnly))
    let session = try XCTUnwrap(coordinator.session)
    let (screen, engine) = partScreen(coordinator, session)
    let player = try XCTUnwrap(session.player)
    await session.partLoad?.value
    let key = try XCTUnwrap(session.trackKey)
    XCTAssertEqual(session.startSeconds, 64)
    XCTAssertEqual(screen.playbackItem?.selectedPartID, "e-s2e3")
    XCTAssertTrue(VideoPlayer.PlaybackControls.Toolbar.ActionButtons.PlaybackSettings.isAvailable(for: screen.playbackItem))
    for (id, position, start) in [("cd2", 78.0, 82.0), ("e-s2e3", 95.0, 78.0), ("cd2", 80.0, 95.0)] {
      try await engine.waitUntilEngineTakesOver(player)
      engine.finishReading(chapters: [])
      try await waitUntil { screen.canControlPlayback }
      session.handleCurrent(.positionConfirmed(position, isPlaying: true))
      screen.selectPart(id)
      await coordinator.switchTaskForTesting?.value
      XCTAssertEqual(session.playback.stream.item.id, id)
      XCTAssertEqual(session.startSeconds, start)
      XCTAssertEqual(session.trackKey, key)
      XCTAssertEqual(screen.item.type, .episode)
      XCTAssertEqual(session.episode?.episode.tmdbEpisodeID, 555)
      XCTAssertNotNil(screen.queue)
    }
    try await engine.waitUntilEngineTakesOver(player)
    engine.finishReading(chapters: [])
    session.handleCurrent(.positionConfirmed(119, isPlaying: true))
    engine.publishTransport(.ended)
    try await waitUntil { session.item.id == "e-next" }
    XCTAssertEqual(PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/e-next/PlaybackInfo") }.count, 1)
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
    let first = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/e-s2e3/UserData")
    XCTAssertEqual(first["Played"] as? Bool, false)
    XCTAssertEqual(first["PlaybackPositionTicks"] as? Int, 800000000)
    let last = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/cd2/UserData")
    XCTAssertEqual(last["Played"] as? Bool, true)
  }

  func testQueueEpisodeRetryKeepsRequestedPositionInsteadOfServerResume() async throws {
    for requested in [0, 15] {
      PlaybackURLProtocol.stub.reset()
      configureMultipart(episode: true)
      PlaybackURLProtocol.stub.configure {
        $0.items["\(Self.lan)|e-next"] = #"""
          {"Id":"e-next","Type":"Episode","SeriesId":"s1","ParentIndexNumber":2,"IndexNumber":4,
           "ProviderIds":{"Tmdb":"556"},"UserData":{"PlaybackPositionTicks":12000000000}}
          """#
        $0.playbackInfoByItem["\(Self.lan)|e-next"] = #"""
          {"MediaSources":[{"Id":"main","Container":"mkv","RunTimeTicks":72000000000},
                           {"Id":"alt","Container":"mkv","RunTimeTicks":108000000000},
                           {"Id":"third","Container":"mkv","RunTimeTicks":108000000000}]}
          """#
      }
      let coordinator = makeCoordinator(makeService())
      await run(coordinator, .episode(try queued(0), accepting: .confirmedOnly))
      let session = try XCTUnwrap(coordinator.session)
      let (screen, engine) = partScreen(coordinator, session)
      defer { screen.stop() }
      try await engine.waitUntilEngineTakesOver(screen.enginePlayer)
      engine.finishReading(chapters: [])
      try await waitUntil { screen.queue?.nextItem?.item.id == "e-next" }
      var intent = try XCTUnwrap(screen.queue?.nextItem)
      XCTAssertEqual(intent.configuration.startSeconds, .zero)
      if requested != 0 { intent.configuration.startSeconds = .seconds(requested) }
      screen.playNewItem(intent: intent)
      await coordinator.switchTaskForTesting?.value
      XCTAssertEqual(session.playback.savedPosition, 1200)
      XCTAssertEqual(session.mediaSource.id, "main")
      XCTAssertEqual(session.startSeconds, Double(requested))
      session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "")))
      await coordinator.switchTaskForTesting?.value
      XCTAssertEqual(session.mediaSource.id, "alt")
      XCTAssertEqual(session.startSeconds, Double(requested))
      XCTAssertEqual(screen.enginePlayer.loadedStartTime ?? 0, Double(requested))
      if requested == 0 {
        XCTAssertEqual(session.watchProgress(at: 0).positionSeconds, 1200, "出画前仍保护历史进度，不能用它起播")
      }
      await coordinator.reporterForTesting.waitForQueued()
      let started = try lastPlaybackRequestBody(path: "/Sessions/Playing")
      XCTAssertEqual(started["ItemId"] as? String, "e-next")
      XCTAssertEqual(started["PositionTicks"] as? Int, requested * 10_000_000)
      XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/e-next/UserData") })
      var manual = try XCTUnwrap(screen.playbackItem).resumingIntent(at: screen.seconds)
      manual.configuration.selectMediaSource(id: "third")
      screen.playNewItem(intent: manual)
      await coordinator.switchTaskForTesting?.value
      XCTAssertEqual(session.mediaSource.id, "third")
      XCTAssertEqual(session.startSeconds, Double(requested))
      if requested == 0 { XCTAssertEqual(session.watchProgress(at: 0).positionSeconds, 1200) }
      screen.stop()
      await coordinator.reporterForTesting.waitForQueued()
    }
  }

  func testPartSeekRetryKeepsExactTargetAndBothPendingNotices() async throws {
    configureMultipart(firstPlayed: true, secondSeconds: 75)
    PlaybackURLProtocol.stub.configure {
      $0.playbackInfoByItem["\(Self.lan)|m1"] = #"""
        {"MediaSources":[{"Id":"main","ItemId":"m1","Container":"mkv"},
                         {"Id":"alt","Name":"备用","ItemId":"version-b","Container":"mkv"}]}
        """#
    }
    let coordinator = makeCoordinator(makeService())
    let (screen, engine) = try await readyPartScreen(coordinator)
    defer { screen.stop() }
    let session = screen.session
    XCTAssertEqual(session.playback.stream.item.id, "cd2")
    engine.pause()
    try await waitUntil { screen.playbackRequestStatus == .paused }
    XCTAssertTrue(screen.seekOnTimeline(to: .seconds(15), using: try XCTUnwrap(screen.timeline)))
    try await waitUntil { session.playback.stream.item.id == "m1" }
    XCTAssertEqual(session.startSeconds, 15)
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "")))
    await coordinator.switchTaskForTesting?.value
    await session.partLoad?.value
    XCTAssertEqual(session.mediaSource.id, "alt")
    XCTAssertEqual(screen.enginePlayer.loadedStartTime, 15)
    try await engine.waitUntilEngineTakesOver(screen.enginePlayer)
    XCTAssertEqual(engine.requestedAutoplay, false)
    XCTAssertEqual(screen.playbackRequestStatus, .paused)
    XCTAssertEqual(screen.consumePlaybackNotice(), "该版本无法播放，已改播「备用」。暂时无法获取分段信息，本次仅播放第一段")
    XCTAssertNil(screen.consumePlaybackNotice())
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/m1/UserData") })
  }

  func testMultipartQueueRetryReevaluatesOriginalResumeOnLongerFirstPart() async throws {
    configureMultipart(episode: true)
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|e-next"] = #"""
        {"Id":"e-next","Type":"Episode","SeriesId":"s1","ParentIndexNumber":2,"IndexNumber":4,
         "ProviderIds":{"Tmdb":"556"},"PartCount":2,"RunTimeTicks":72000000000,
         "UserData":{"PlaybackPositionTicks":69000000000}}
        """#
      $0.additionalParts["\(Self.lan)|e-next"] = Self.embyEpisodes(
        #"{"Id":"next-cd2","Type":"Video","RunTimeTicks":1200000000,"UserData":{"Played":true}}"#)
      $0.playbackInfoByItem["\(Self.lan)|e-next"] = #"""
        {"MediaSources":[{"Id":"main","ItemId":"e-next","Container":"mkv","RunTimeTicks":72000000000},
                         {"Id":"alt","ItemId":"version-b","Container":"mkv","RunTimeTicks":108000000000}]}
        """#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .confirmedOnly))
    let session = try XCTUnwrap(coordinator.session)
    let (screen, _) = partScreen(coordinator, session)
    defer { screen.stop() }
    try await waitUntil { screen.queue?.nextItem?.item.id == "e-next" }
    screen.playNewItem(intent: try XCTUnwrap(screen.queue?.nextItem))
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.item.parts.map(\.id), ["e-next", "next-cd2"])
    XCTAssertEqual(session.playback.savedPosition, 6900)
    XCTAssertEqual(session.startSeconds, 0)
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "")))
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.mediaSource.id, "alt")
    XCTAssertEqual(session.startSeconds, 6900)
    XCTAssertEqual(screen.enginePlayer.loadedStartTime, 6900)
    XCTAssertEqual(session.playback.stream.item.id, "e-next")
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testMultipartEpisodeContinuesAcrossSessionsThenAdvancesExactlyOnce() async throws {
    for resume in [false, true] {
      PlaybackURLProtocol.stub.reset()
      configureMultipart(episode: true, firstPlayed: resume)
      let coordinator = makeCoordinator(makeService())
      if resume {
        let series = await coordinator.seriesContinuation(context())
        let upNext = try XCTUnwrap(series?.progress.upNext)
        XCTAssertTrue(upNext.resumes)
        XCTAssertEqual(upNext.episode.id, "e-s2e3")
        let row = await coordinator.episodePlaybackLookup(for: try groupSeason1(), context: context())
        let progress = try XCTUnwrap(row?.watchProgress[0])
        XCTAssertEqual(progress, 120.092 / 240.045, accuracy: 0.000001)
        XCTAssertEqual(try XCTUnwrap(row?.serverRuntimeSeconds[0]), 240.045, accuracy: 0.000001)
        let label = SeriesPlayAction.labeled(.openEpisode, resumeFile: upNext.episode, season: 1, episode: 10)
        XCTAssertEqual(label.progress, progress)
        XCTAssertEqual(label.title, "第 1 季第 10 集")
      }
      await run(coordinator, .episode(try queued(0), accepting: .confirmedOnly))
      let session = try XCTUnwrap(coordinator.session)
      let (screen, engine) = partScreen(coordinator, session)
      let player = try XCTUnwrap(session.player)
      await session.partLoad?.value
      if !resume {
        try await engine.waitUntilEngineTakesOver(player)
        engine.finishReading(chapters: [])
        session.handleCurrent(.positionConfirmed(119, isPlaying: true))
        engine.publishTransport(.ended)
        try await waitUntil { session.playback.stream.item.id == "cd2" }
      }
      XCTAssertEqual(partRequests.count, 1)
      XCTAssertEqual(session.playback.stream.item.id, "cd2")
      XCTAssertEqual(session.item.id, "e-s2e3")
      XCTAssertEqual(session.startSeconds, 0)
      XCTAssertEqual(session.episode?.episode.tmdbEpisodeID, 555)
      try await engine.waitUntilEngineTakesOver(player)
      engine.finishReading(chapters: [])
      session.handleCurrent(.positionConfirmed(119, isPlaying: true))
      engine.publishTransport(.ended)
      try await waitUntil { session.item.id == "e-next" }
      XCTAssertEqual(session.episode?.episode.tmdbEpisodeID, 556)
      XCTAssertNil(screen.playbackItem?.selectedPartID)
      XCTAssertEqual(PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/e-next/PlaybackInfo") }.count, 1)
      screen.stop()
      await coordinator.reporterForTesting.waitForQueued()
    }
  }

  /// 服务器沿用旧片长，播放器读到的实际片长在 6600 秒的看完门槛另一侧。
  private func playFirstPart(
    _ coordinator: PlaybackCoordinator, episode: Bool, serverSeconds: Int, measuredSeconds: Double
  ) async throws -> MediaSession {
    configureMultipart(episode: episode, secondSeconds: 79)
    let id = episode ? "e-s2e3" : "m1"
    PlaybackURLProtocol.stub.configure {
      $0.playbackInfoByItem["\(Self.lan)|\(id)"] = """
        {"MediaSources":[{"Id":"main","ItemId":"\(id)","Container":"mkv","RunTimeTicks":\(serverSeconds * 10_000_000)}]}
        """
    }
    let target = episode ? PlaybackTarget.episode(try queued(0), accepting: .confirmedOnly) : multipartMovie
    await run(coordinator, target)
    let session = try XCTUnwrap(coordinator.session)
    let (screen, engine) = partScreen(coordinator, session)
    let player = screen.enginePlayer
    try await engine.waitUntilEngineTakesOver(player)
    await session.partLoad?.value
    engine.duration = measuredSeconds
    engine.finishReading(chapters: [])
    try await waitUntil { player.settledDuration == measuredSeconds }
    session.handleCurrent(.positionConfirmed(6600, isPlaying: true))
    XCTAssertEqual(session.watchProgress(at: 6600).durationSeconds, measuredSeconds)
    await coordinator.reporterForTesting.waitForQueued()
    return screen
  }

  func testMultipartReopenUsesPendingMeasuredDurationForFirstPartAndStartPosition() async throws {
    let coordinator = makeCoordinator(makeService())
    let screen = try await playFirstPart(coordinator, episode: false, serverSeconds: 7200, measuredSeconds: 9000)
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal(); coordinator.endCurrentSession() }
    PlaybackURLProtocol.stub.configure { $0.reportStoppedGate = gate }
    screen.stop()
    try await waitUntil { self.requestPaths(after: 0).contains("POST /Sessions/Playing/Stopped") }
    PlaybackURLProtocol.stub.configure { $0.reportStoppedGate = nil }
    let target = multipartMovie
    async let detail = coordinator.movieWatchState(for: target)
    await run(coordinator, target)
    let watch = await detail
    XCTAssertEqual(watch?.watchedSeconds, 6600)
    XCTAssertEqual(watch?.duration, 9000 + 119.953)
    XCTAssertTrue(coordinator.reporterForTesting.hasPendingProgress)
    XCTAssertNil(coordinator.failure)
    let reopened = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(reopened.playback.stream.item.id, "m1")
    XCTAssertEqual(reopened.startSeconds, 6600)
    let (next, engine) = partScreen(coordinator, reopened)
    await reopened.partLoad?.value
    let player = next.enginePlayer
    XCTAssertEqual(player.loadedStartTime, 6600)
    XCTAssertEqual(reopened.item.parts.first?.runtimeSeconds, 9000)
    XCTAssertFalse(requestPaths(after: 0).contains("POST /Items/cd2/PlaybackInfo"))

    // 本次实测优先于待写片长。替换成更短的文件后，确认新位置前不能把 0 写回。
    try await engine.waitUntilEngineTakesOver(player)
    let generation = player.generation
    engine.duration = 6000
    engine.finishReading(chapters: [])
    try await waitUntil { player.generation != generation }
    XCTAssertNil(player.loadedStartTime)
    XCTAssertEqual(reopened.watchProgress(at: 0).positionSeconds, 6600)
    next.stop()
    gate.signal()
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testMultipartQuickReturnUsesMeasuredFirstPartDurationOnlyForItsVersion() async throws {
    for (server, measured, otherVersion, file, start) in [
      (7200, 9000.0, false, "e-s2e3", 6600.0),
      (9000, 7200.0, false, "cd2", 79.0),
      (7200, 9000.0, true, "b-2", 68.0),
    ] {
      PlaybackURLProtocol.stub.reset()
      let coordinator = makeCoordinator(makeService())
      let screen = try await playFirstPart(coordinator, episode: true, serverSeconds: server, measuredSeconds: measured)
      let session = screen.session
      let gate = DispatchSemaphore(value: 0)
      defer { gate.signal(); screen.stop() }
      PlaybackURLProtocol.stub.configure { $0.reportStoppedGate = gate }
      coordinator.switchItem(to: "e-next", episode: try queued(1), in: session)
      await coordinator.switchTaskForTesting?.value
      XCTAssertEqual(session.item.id, "e-next")
      session.itemDidLoadForTesting()
      try await waitUntil { self.requestPaths(after: 0).contains("POST /Sessions/Playing/Stopped") }
      PlaybackURLProtocol.stub.configure {
        $0.reportStoppedGate = nil
        if otherVersion {
          $0.playbackInfoByItem["\(Self.lan)|e-s2e3"] = #"""
            {"MediaSources":[{"Id":"alt","ItemId":"version-b","Container":"mkv","RunTimeTicks":72000000000}]}
            """#
          $0.additionalParts["\(Self.lan)|version-b"] = Self.embyEpisodes(
            #"{"Id":"b-2","Type":"Video","RunTimeTicks":1200000000,"UserData":{"PlaybackPositionTicks":680000000}}"#)
          $0.playbackInfoByItem["\(Self.lan)|b-2"] = Self.playbackInfo(container: "mkv")
        }
      }
      coordinator.switchItem(to: "e-s2e3", episode: try queued(0), in: session) { result in
        if case .failed(let reason) = result { XCTFail(reason) }
      }
      await coordinator.switchTaskForTesting?.value
      XCTAssertTrue(coordinator.reporterForTesting.hasPendingProgress)
      XCTAssertEqual(session.playback.stream.item.id, file)
      XCTAssertEqual(session.startSeconds, start)
      session.start()
      await session.partLoad?.value
      XCTAssertEqual(session.item.parts.first?.runtimeSeconds, otherVersion ? 7200 : measured)
      screen.stop()
      gate.signal()
      await coordinator.reporterForTesting.waitForQueued()
    }
  }

  func testReturningBeforeStoppedFinishesUsesLatestPartAndDoesNotRollBackUserData() async throws {
    configureMultipart(episode: true, firstPlayed: true, secondSeconds: 61)
    try await checkQuickReturn(to: "cd2", expected: 95)
  }

  func testLatestFirstPartSurvivesUnavailablePartListAndQuickReturn() async throws {
    configureMultipart(episode: true, firstSeconds: 61)
    PlaybackURLProtocol.stub.configure { $0.additionalParts = [:] }
    try await checkQuickReturn(to: "e-s2e3", expected: 95, missingList: true)
  }

  func testPendingSecondPartDoesNotOverwriteNewerFirstPartFromServer() async throws {
    configureMultipart(episode: true, firstPlayed: true, secondSeconds: 61)
    try await checkQuickReturn(to: "e-s2e3", expected: 79) {
      self.configureMultipart(episode: true, firstSeconds: 79, secondSeconds: 61)
    }
  }

  private func checkQuickReturn(
    to file: String, expected: Int, missingList: Bool = false, beforeReturn: () -> Void = {}
  ) async throws {
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .confirmedOnly))
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.startSeconds, 61)
    if missingList {
      let engine = EngineSignalsStandIn()
      session.usePlayerForTesting(AetherPlayer(signalsForTesting: engine.signals))
      session.start()
      try await engine.waitUntilEngineTakesOver(try XCTUnwrap(session.player))
      await session.partLoad?.value
      XCTAssertFalse(partRequests.isEmpty)
      XCTAssertTrue(session.item.parts.isEmpty)
    } else {
      session.itemDidLoadForTesting()
    }
    session.handleCurrent(.positionConfirmed(95, isPlaying: true))
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.reportStoppedGate = gate }
    coordinator.switchItem(to: "e-next", episode: try queued(1), in: session)
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.item.id, "e-next")
    session.itemDidLoadForTesting()
    try await waitUntil { PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/Playing/Stopped") } }
    PlaybackURLProtocol.stub.configure { $0.reportStoppedGate = nil }
    beforeReturn()
    coordinator.switchItem(to: "e-s2e3", episode: try queued(0), in: session)
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.playback.stream.item.id, file)
    XCTAssertEqual(session.startSeconds, Double(expected))
    XCTAssertTrue(coordinator.reporterForTesting.hasPendingProgress)
    session.itemDidLoadForTesting()
    coordinator.endCurrentSession()
    gate.signal()
    await coordinator.reporterForTesting.waitForQueued()
    XCTAssertFalse(coordinator.reporterForTesting.hasPendingProgress)
    let saved = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/\(file)/UserData")
    XCTAssertEqual(saved["PlaybackPositionTicks"] as? Int, expected * 10_000_000)
  }

  func testPendingAlternateVersionProgressReachesEpisodeCardAndOriginalVersion() async throws {
    configureDefaultOrderLibrary()
    let episode = #"""
      {"Id":"e-s2e3","Type":"Episode","SeriesId":"s1","ParentIndexNumber":2,"IndexNumber":3,
       "ProviderIds":{"Tmdb":"555"},"RunTimeTicks":36000000000,"UserData":{"PlaybackPositionTicks":12000000000}}
      """#
    PlaybackURLProtocol.stub.configure {
      $0.episodes["\(Self.lan)|s1"] = Self.embyEpisodes(episode)
      $0.items["\(Self.lan)|e-s2e3"] = episode
      $0.playbackInfoByItem["\(Self.lan)|e-s2e3"] = #"""
        {"MediaSources":[{"Id":"main","Container":"mkv"},{"Id":"alt","ItemId":"version-b","Container":"mp4"}]}
        """#
    }
    let coordinator = makeCoordinator(makeService())
    let target = PlaybackTarget.episode(try queued(0), accepting: .confirmedOnly)
    await run(coordinator, target)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.startSeconds, 1200)
    session.itemDidLoadForTesting()
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "")))
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.playback.versionSource.itemID, "version-b")
    session.itemDidLoadForTesting()
    session.handleCurrent(.positionConfirmed(2400, isPlaying: true))
    // 先让首个失败版本的 Stopped 发完，只阻塞备用版本的写回。
    await coordinator.reporterForTesting.waitForQueued()
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.reportStoppedGate = gate }
    coordinator.endSession(session)
    let row = await coordinator.episodePlaybackLookup(for: try groupSeason1(), context: context())
    XCTAssertEqual(try XCTUnwrap(row?.watchProgress[0]), 2400 / 3600.0, accuracy: 0.000001)
    await run(coordinator, target)
    XCTAssertTrue(coordinator.reporterForTesting.hasPendingProgress)
    XCTAssertEqual(coordinator.session?.mediaSource.id, "main")
    XCTAssertEqual(coordinator.session?.startSeconds, 2400)
    XCTAssertTrue(partRequests.isEmpty)
    coordinator.endCurrentSession()
    gate.signal()
    await coordinator.reporterForTesting.waitForQueued()
    let saved = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/e-s2e3/UserData")
    XCTAssertEqual(saved["PlaybackPositionTicks"] as? Int, 24_000_000_000)
  }

  func testPendingPartIsBoundToServerUserVersionAndFile() async throws {
    configureMultipart(firstPlayed: true, secondSeconds: 61)
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, multipartMovie)
    let current = try XCTUnwrap(coordinator.session)
    let connection = try XCTUnwrap(current.connection as? EmbyServerConnection)
    let item = current.item
    current.itemDidLoadForTesting()
    current.handleCurrent(.positionConfirmed(95, isPlaying: true))
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.reportStoppedGate = gate }
    coordinator.endSession(current)
    let read = coordinator.reporterForTesting.progressRead
    let otherUser = EmbyServerConnection(serverName: "emby", client: connection.client, userID: "other")
    let otherServer = EmbyServerConnection(
      serverName: "emby", client: EmbyClient(
        baseURL: try XCTUnwrap(URL(string: "http://other.playback-tests.local")), apiKey: "key", deviceID: "device",
        session: PlaybackURLProtocol.session), userID: connection.userID)
    XCTAssertEqual(read.applying(to: item, on: connection).parts.last?.position, 95)
    XCTAssertEqual(read.applying(to: item, on: otherUser), item)
    XCTAssertEqual(read.applying(to: item, on: otherServer), item)
    XCTAssertEqual(read.applying(to: item, on: connection, versionItemID: "another"), item)
    var replaced = item
    replaced.parts[1] = PlaybackPart(.init(id: "replacement", kind: .other, resumePositionSeconds: 32))
    XCTAssertEqual(read.applying(to: replaced, on: connection), replaced)
    gate.signal()
    await coordinator.reporterForTesting.waitForQueued()
    XCTAssertEqual(coordinator.reporterForTesting.progressRead.applying(to: item, on: connection), item)
  }

  func testReopeningMovieAfterConnectionExpiryUsesPendingPartProgress() async throws {
    configureMultipart(firstPlayed: true, secondSeconds: 61)
    var now = Date()
    let coordinator = makeCoordinator(makeService(), now: { now })
    await run(coordinator, multipartMovie)
    let original = try XCTUnwrap(coordinator.session)
    original.itemDidLoadForTesting()
    original.handleCurrent(.positionConfirmed(95, isPlaying: true))
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.reportStoppedGate = gate }
    now.addTimeInterval(PlaybackServerPool.connectionTTL + 1)
    coordinator.endSession(original)
    await run(coordinator, multipartMovie)
    let reopened = try XCTUnwrap(coordinator.session)
    XCTAssertNotEqual(original.connection.cacheIdentity, reopened.connection.cacheIdentity)
    XCTAssertEqual(reopened.playback.stream.item.id, "cd2")
    XCTAssertEqual(reopened.startSeconds, 95)
    reopened.itemDidLoadForTesting()
    PlaybackURLProtocol.stub.configure { $0.reportStoppedGate = nil }
    coordinator.endSession(reopened)
    gate.signal()
    await coordinator.reporterForTesting.waitForQueued()
    let saved = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/cd2/UserData")
    XCTAssertEqual(saved["PlaybackPositionTicks"] as? Int, 950000000)
  }

  func testPendingLastPartCompletionSelectsNextEpisodeInSeriesAndDetail() async throws {
    configureMultipart(episode: true, firstPlayed: true, secondSeconds: 61)
    PlaybackURLProtocol.stub.configure { $0.items["\(Self.lan)|s1"] = Self.series() }
    let target = PlaybackTarget.serverItem(serverName: "emby", itemID: "s1")
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, target)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.playback.stream.item.id, "cd2")
    session.itemDidLoadForTesting()
    session.handleCurrent(.positionConfirmed(115, isPlaying: true))
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.reportStoppedGate = gate }
    coordinator.endSession(session)
    async let detail = coordinator.seriesProgress(for: target)
    await run(coordinator, target)
    let result = await detail
    XCTAssertEqual(result?.upNext?.episode.id, "e-next")
    XCTAssertEqual(result?.lastWatched?.id, "e-s2e3")
    XCTAssertEqual(coordinator.session?.item.id, "e-next")
    PlaybackURLProtocol.stub.configure { $0.reportStoppedGate = nil }
    coordinator.endCurrentSession()
    gate.signal()
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testFirstPartRecoveryAfterSwitchingBackUsesNewPosition() async throws {
    configureMultipart()
    PlaybackURLProtocol.stub.configure {
      $0.playbackInfoByItem["\(Self.lan)|m1"] = #"""
        {"MediaSources":[{"Id":"main","ItemId":"m1","Container":"mkv","RunTimeTicks":1200000000},
                         {"Id":"alt","ItemId":"version-b","Container":"mp4","RunTimeTicks":1500000000}]}
        """#
      $0.additionalParts["\(Self.lan)|version-b"] = #"{"Items":[{"Id":"b-2","Type":"Video"}]}"#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, multipartMovie)
    let session = try XCTUnwrap(coordinator.session)
    let (screen, engine) = partScreen(coordinator, session)
    let player = try XCTUnwrap(session.player)
    await session.partLoad?.value
    let original = session.item
    for (target, position) in [("cd2", 78.0), ("m1", 30.0)] {
      try await engine.waitUntilEngineTakesOver(player)
      engine.finishReading(chapters: [])
      try await waitUntil { screen.canControlPlayback }
      session.handleCurrent(.positionConfirmed(position, isPlaying: true))
      screen.selectPart(target)
      await coordinator.switchTaskForTesting?.value
      XCTAssertEqual(session.playback.stream.item.id, target)
    }
    XCTAssertEqual(session.startSeconds, 78)
    try await engine.waitUntilEngineTakesOver(player)
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "server")))
    await coordinator.switchTaskForTesting?.value
    await session.partLoad?.value
    XCTAssertEqual(session.mediaSource.id, "alt")
    XCTAssertEqual(session.startSeconds, 78)
    XCTAssertEqual(session.item.parts.first?.id, "version-b")
    session.handleCurrent(.positionConfirmed(80, isPlaying: true))
    await coordinator.reporterForTesting.waitForQueued()
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.reportStoppedGate = gate }
    screen.stop()
    let read = coordinator.reporterForTesting.progressRead
    let main = read.applying(to: original, on: session.connection)
    XCTAssertEqual(main.parts.first?.position, 80)
    XCTAssertEqual(main.parts.first?.runtimeSeconds, original.parts.first?.runtimeSeconds)
    let alternate = read.applying(to: session.item, on: session.connection, versionItemID: "version-b")
    XCTAssertEqual(alternate.parts.first?.runtimeSeconds, 150)
    gate.signal()
    await coordinator.reporterForTesting.waitForQueued()
    let saved = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/m1/UserData")
    XCTAssertEqual(saved["PlaybackPositionTicks"] as? Int, 800000000)
  }

  func testPartLookupSharesOneBudgetAndPrioritizesEpisodesWithProgress() async throws {
    let gate = DispatchSemaphore(value: 0)
    defer { for _ in 0..<12 { gate.signal() } }
    let service = makeService()
    let scope = PlaybackScope(apiService: service)
    let connection = stubEmbyConnection
    let items = (1...12).map { n -> ServerMediaItem in
      var item = ServerMediaItem(id: "e\(n)", kind: .episode, seasonNumber: 1, episodeNumber: n, played: n == 1)
      item.partCount = 2
      return item
    }
    PlaybackURLProtocol.stub.configure { scenario in
      scenario.partsGate = gate
      scenario.playbackInfo = Self.playbackInfo(container: "mkv")
      for item in items {
        scenario.additionalParts["\(Self.lan)|\(item.id)"] = Self.embyEpisodes(#"{"Id":"\#(item.id)-2","Type":"Video"}"#)
      }
    }
    let read = PlaybackReporter(scope: scope).progressRead
    let resolved = try await read.includingParts(items, on: connection, budget: .milliseconds(400))
    XCTAssertEqual(partRequests.count, 4)
    XCTAssertTrue(partRequests.contains { $0.url.path == "/Videos/e1/AdditionalParts" })
    XCTAssertEqual(resolved.map(\.id), items.map(\.id))
    XCTAssertTrue(resolved.allSatisfy { $0.parts.isEmpty && $0.hasMultipleParts })
  }

  func testMultipartSeriesRetriesFirstBatchAfterPreviewConsumesPartBudget() async throws {
    configureMultipart(episode: true, firstPlayed: true, secondSeconds: 79)
    let preview = DispatchSemaphore(value: 0)
    let parts = DispatchSemaphore(value: 0)
    defer { preview.signal(); parts.signal() }
    PlaybackURLProtocol.stub.configure {
      $0.items["\(Self.lan)|s1"] = Self.series()
      $0.playbackInfoGate = preview
      $0.partsGate = parts
    }
    let coordinator = makeCoordinator(makeService())
    coordinator.play(.serverItem(serverName: "emby", itemID: "s1"))
    defer { coordinator.endCurrentSession() }
    try await waitUntil {
      PlaybackURLProtocol.stub.requests().contains { $0.url.query?.contains("IsPlayback=false") == true }
    }
    // 确保先到的是预览共用的截止时间，而非 AdditionalParts 自身的网络超时。
    try await Task.sleep(for: .milliseconds(300))
    PlaybackURLProtocol.stub.configure { $0.playbackInfoGate = nil }
    preview.signal()
    try await waitUntil { self.partRequests.count == 1 }
    PlaybackURLProtocol.stub.configure { $0.partsGate = nil }
    await coordinator.resolveTaskForTesting?.value
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.playback.stream.item.id, "cd2")
    XCTAssertEqual(session.startSeconds, 79)
    XCTAssertEqual(partRequests.map(\.url.path), Array(repeating: "/Videos/e-s2e3/AdditionalParts", count: 2))
  }

  func testMultipartStartupTimeoutDoesNotStartAnotherBackgroundLookup() async throws {
    configureMultipart(firstPlayed: true, secondSeconds: 79)
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.partsGate = gate }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, multipartMovie)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.item.partList, .unavailable(versionItemID: "m1"))
    PlaybackURLProtocol.stub.configure { $0.partsGate = nil }
    let (screen, _) = partScreen(coordinator, session)
    await session.partLoad?.value
    XCTAssertEqual(partRequests.count, 1)
    XCTAssertEqual(session.playback.stream.item.id, "m1")
    XCTAssertEqual(screen.consumePlaybackNotice(), "暂时无法获取分段信息，本次仅播放第一段")
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testBatchTimeoutLeavesBothInitialAndQueuedPartsEligibleForStartup() async throws {
    let gate = DispatchSemaphore(value: 0)
    defer { for _ in 0..<5 { gate.signal() } }
    let read = PlaybackReporter(scope: makePlaybackScope()).progressRead
    let connection = stubEmbyConnection
    let items = (1...5).map { n -> ServerMediaItem in
      var item = ServerMediaItem(id: "e\(n)", kind: .episode, seasonNumber: 1, episodeNumber: n, played: true)
      item.partCount = 2
      return item
    }
    PlaybackURLProtocol.stub.configure { scenario in
      scenario.partsGate = gate
      scenario.playbackInfo = Self.playbackInfo(container: "mkv")
      for item in items {
        scenario.additionalParts["\(Self.lan)|\(item.id)"] = Self.embyEpisodes(#"{"Id":"\#(item.id)-2","Type":"Video"}"#)
      }
    }
    let batch = Task { try await read.includingParts(items, on: connection, budget: .seconds(1)) }
    try await waitUntil { self.partRequests.count == 4 }
    XCTAssertFalse(partRequests.contains { $0.url.path == "/Videos/e1/AdditionalParts" })
    gate.signal()
    try await waitUntil { self.partRequests.count == 5 }
    let resolved = try await batch.value
    XCTAssertEqual(resolved.dropFirst().filter { $0.parts.count == 2 }.count, 1)
    XCTAssertEqual(resolved.dropFirst().filter { $0.partList == .unresolved }.count, 3)
    XCTAssertEqual(resolved.first?.partList, .unresolved)
    PlaybackURLProtocol.stub.configure {
      $0.partsGate = nil
      $0.playbackInfo = Self.playbackInfo(container: "mkv")
      $0.additionalParts["\(Self.lan)|e1"] = Self.embyEpisodes(
        #"{"Id":"e1-2","Type":"Video","RunTimeTicks":1200000000,"UserData":{"PlaybackPositionTicks":810000000}}"#)
    }
    for _ in 0..<4 { gate.signal() }
    let first = try XCTUnwrap(resolved.first)
    let prepared = try await PlaybackPreparation.prepare(first, on: connection, read: read)
    let resumed = try await prepared.resumingParts(using: read)
    XCTAssertEqual(resumed.stream.item.id, "e1-2")
    XCTAssertEqual(resumed.resumePosition, 81)
  }

  func testPreparingFallbackFailsWithoutJumpOrClaimingAllVersionsFailed() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
      {"MediaSources":[{"Id":"main","Container":"mkv"},{"Id":"alt","Container":"mp4"}]}
      """#)
    session.itemDidLoadForTesting()
    PlaybackURLProtocol.stub.configure {
      $0.playbackInfo = #"{"ErrorCode":"NotAllowed","MediaSources":[]}"#
      $0.mediaServerPlay = #"{"success":true,"data":{"item_id":"e1","server_id":"srv","server_type":"emby"}}"#
    }
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "failure")))
    try await waitUntil { coordinator.failure != nil }
    let failure = try XCTUnwrap(coordinator.failure)
    XCTAssertNil(failure.libraryAppURL)
    XCTAssertFalse(failure.message.contains("已尝试全部"))
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.contains("/mediaserver/play/") })
    XCTAssertNil(coordinator.session)
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testManualVersionPreparationFailureKeepsPlayingCurrentFile() async throws {
    let coordinator = makeCoordinator(makeService())
    let session = try await startEpisodeSession(coordinator, playbackInfo: #"""
      {"MediaSources":[{"Id":"main","Container":"mkv"},{"Id":"alt","Container":"mp4"}]}
      """#)
    let (screen, engine) = partScreen(coordinator, session)
    let player = try XCTUnwrap(session.player)
    try await engine.waitUntilEngineTakesOver(player)
    engine.finishReading(chapters: [])
    session.handleCurrent(.positionConfirmed(91, isPlaying: true))
    let generation = player.generation
    PlaybackURLProtocol.stub.configure { $0.playbackInfo = #"{"MediaSources":[{"Id":"main","Container":"mkv"}]}"# }
    var intent = try XCTUnwrap(screen.playbackItem).resumingIntent(at: .seconds(91))
    intent.configuration.selectMediaSource(id: "alt")
    screen.playNewItem(intent: intent)
    await coordinator.switchTaskForTesting?.value
    XCTAssertTrue(coordinator.session === session)
    XCTAssertFalse(screen.isStopped)
    XCTAssertNotNil(screen.commandError)
    XCTAssertEqual(player.generation, generation)
    XCTAssertEqual(session.mediaSource.id, "main")
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/Playing/Stopped") })
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testMultipartReturningFromAnotherEpisodeUsesUpdatedSecondPart() async throws {
    configureMultipart(episode: true, firstPlayed: true, secondSeconds: 61)
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .episode(try queued(0), accepting: .confirmedOnly))
    let session = try XCTUnwrap(coordinator.session)
    let (screen, engine) = partScreen(coordinator, session)
    let player = try XCTUnwrap(session.player)
    try await engine.waitUntilEngineTakesOver(player)
    engine.finishReading(chapters: [])
    XCTAssertEqual(session.startSeconds, 61)
    session.handleCurrent(.positionConfirmed(119, isPlaying: true))
    engine.publishTransport(.ended)
    try await waitUntil { session.item.id == "e-next" }
    await coordinator.reporterForTesting.waitForQueued()
    let saved = try lastPlaybackRequestBody(path: "/Users/u-admin/Items/cd2/UserData")
    XCTAssertEqual(saved["Played"] as? Bool, true)
    XCTAssertEqual(saved["PlaybackPositionTicks"] as? Int, 0)
    // 服务端按刚才的写回返回最新记录，播放器没有退出。
    PlaybackURLProtocol.stub.configure {
      $0.additionalParts["\(Self.lan)|e-s2e3"] = Self.embyEpisodes(
        #"{"Id":"cd2","Type":"Video","RunTimeTicks":1199530000,"UserData":{"Played":true}}"#)
    }
    coordinator.switchItem(to: "e-s2e3", episode: try queued(0), in: session)
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.playback.stream.item.id, "e-s2e3")
    XCTAssertEqual(session.startSeconds, 0)
    XCTAssertEqual(partRequests.count, 2)
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testMultipartAllFinishedAndUnknownDurationsDoNotInventProgress() async throws {
    configureMultipart(firstPlayed: true, secondPlayed: true)
    let coordinator = makeCoordinator(makeService())
    let state = await coordinator.movieWatchState(for: multipartMovie)
    XCTAssertEqual(state?.completed, true)
    XCTAssertEqual(state?.resumes, false)
    XCTAssertNil(state?.fraction)
    await run(coordinator, multipartMovie)
    XCTAssertEqual(coordinator.session?.startSeconds, 0)
    XCTAssertEqual(coordinator.session?.streamURL?.path, "/Videos/m1/stream.mkv")
    coordinator.endCurrentSession()
    PlaybackURLProtocol.stub.configure {
      $0.additionalParts["\(Self.lan)|m1"] =
        #"{"Items":[{"Id":"cd2","Type":"Video","UserData":{"Played":false,"PlaybackPositionTicks":800000000}}]}"#
    }
    let other = makeCoordinator(makeService())
    let partial = await other.movieWatchState(for: multipartMovie)
    let watch = try XCTUnwrap(partial)
    XCTAssertTrue(watch.resumes)
    XCTAssertNil(watch.fraction)
    let label = MediaDetailView.heroPlayLabel(
      isReady: true, seriesAction: nil, movieProgress: watch.fraction, resumesMovie: watch.resumes)
    XCTAssertEqual(label?.title, "继续播放")
    XCTAssertNil(label?.progress)
    await run(other, multipartMovie)
    let second = try XCTUnwrap(other.session)
    XCTAssertEqual(second.startSeconds, 80)
    XCTAssertEqual(second.item.parts.last?.title(number: 2), "第 2 段")
    other.endCurrentSession()
  }

  func testMissingPartListKeepsMovieAndSeriesResumableAndRetriesOnNextRead() async throws {
    configureMultipart(firstPlayed: true)
    PlaybackURLProtocol.stub.configure { $0.additionalParts = [:] }
    let coordinator = makeCoordinator(makeService())
    let movie = await coordinator.movieWatchState(for: multipartMovie)
    XCTAssertEqual(movie?.resumes, true)
    XCTAssertEqual(movie?.completed, false)
    XCTAssertNil(movie?.duration)
    XCTAssertNil(movie?.fraction)
    configureMultipart(episode: true, firstPlayed: true)
    PlaybackURLProtocol.stub.configure { $0.additionalParts = [:] }
    let series = await coordinator.seriesContinuation(context())
    let episode = try XCTUnwrap(series?.progress.upNext?.episode)
    XCTAssertEqual(episode.id, "e-s2e3")
    XCTAssertEqual(episode.partCount, 2)
    XCTAssertTrue(episode.watchState.resumes)
    XCTAssertFalse(episode.watchState.completed)
    XCTAssertNil(series?.progress.lastWatched)
    configureMultipart(episode: true, firstPlayed: true, secondSeconds: 82)
    await run(coordinator, .episode(try queued(0), accepting: .confirmedOnly))
    XCTAssertEqual(coordinator.session?.playback.stream.item.id, "cd2")
    XCTAssertEqual(coordinator.session?.startSeconds, 82)
    coordinator.endCurrentSession()
  }

  func testPersistentlyUnavailablePartsExplainFirstPartAndNeverAdvanceEpisode() async throws {
    configureMultipart(episode: true, firstPlayed: true)
    PlaybackURLProtocol.stub.configure { $0.additionalParts = [:] }
    let coordinator = makeCoordinator(makeService())
    let series = await coordinator.seriesContinuation(context())
    XCTAssertEqual(series?.progress.upNext?.episode.id, "e-s2e3")
    XCTAssertEqual(series?.progress.upNext?.resumes, true)
    let reads = partRequests.count
    let target = PlaybackTarget.episode(try queued(0), accepting: .confirmedOnly)
    await run(coordinator, target)
    let session = try XCTUnwrap(coordinator.session)
    let (screen, engine) = partScreen(coordinator, session)
    defer { screen.stop() }
    try await engine.waitUntilEngineTakesOver(screen.enginePlayer)
    engine.finishReading(chapters: [])
    try await waitUntil { screen.queue?.nextItem?.item.id == "e-next" }
    XCTAssertEqual(partRequests.count, reads + 1)
    XCTAssertEqual(session.playback.stream.item.id, "e-s2e3")
    XCTAssertEqual(session.startSeconds, 0)
    XCTAssertNil(screen.playbackItem?.selectedPartID)
    XCTAssertEqual(screen.consumePlaybackNotice(), "暂时无法获取分段信息，本次仅播放第一段")
    XCTAssertNil(screen.consumePlaybackNotice())
    session.handleCurrent(.positionConfirmed(119, isPlaying: true))
    engine.publishTransport(.ended)
    try await waitUntil { screen.isStopped }
    await coordinator.reporterForTesting.waitForQueued()
    XCTAssertNil(coordinator.session)
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/e-next/PlaybackInfo") })

    configureMultipart(episode: true, firstPlayed: true, secondSeconds: 82)
    await run(coordinator, target)
    let resumed = try XCTUnwrap(coordinator.session)
    let (nextScreen, _) = partScreen(coordinator, resumed)
    XCTAssertEqual(resumed.playback.stream.item.id, "cd2")
    XCTAssertEqual(resumed.startSeconds, 82)
    XCTAssertNil(nextScreen.playbackNotice)
    nextScreen.stop()
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testBackgroundPartFailureNotifiesOnceAndKeepsFirstPartResume() async throws {
    configureMultipart(firstSeconds: 74)
    PlaybackURLProtocol.stub.configure { $0.additionalParts = [:] }
    let coordinator = makeCoordinator(makeService())
    let (screen, _) = try await readyPartScreen(coordinator)
    XCTAssertEqual(screen.session.startSeconds, 74)
    XCTAssertEqual(screen.consumePlaybackNotice(), "暂时无法获取分段信息，本次仅播放第一段")
    XCTAssertNil(screen.consumePlaybackNotice())
    XCTAssertEqual(partRequests.count, 1)
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testMultipartInvalidListsFallBackWithoutAcceptingUnrelatedVideo() async throws {
    let lists: [String?] = [
      nil, #"{"Items":[]}"#, #"{"Items":[{"Id":"m1"}]}"#, #"{"Items":[{"Id":" "}]}"#,
      #"{"Items":[{"Name":"missing"}]}"#, #"{"Items":[{"Id":"cd2"},{"Name":"broken"}]}"#,
      #"{"Items":[{"Id":"cd2"},{"Id":"cd2"}]}"#, #"{"Items":[{"Id":"cd2"},{"Id":"cd3"}]}"#,
    ]
    for list in lists {
      PlaybackURLProtocol.stub.reset()
      configureMultipart(firstPlayed: true)
      PlaybackURLProtocol.stub.configure { $0.additionalParts["\(Self.lan)|m1"] = list }
      let coordinator = makeCoordinator(makeService())
      await run(coordinator, multipartMovie)
      let session = try XCTUnwrap(coordinator.session)
      XCTAssertTrue(session.item.parts.isEmpty)
      XCTAssertFalse(session.playback.needsParts)
      XCTAssertEqual(session.streamURL?.path, "/Videos/m1/stream.mkv")
      XCTAssertEqual(partRequests.count, 1)
      coordinator.endCurrentSession()
    }
    PlaybackURLProtocol.stub.reset()
    configureMovie(playbackInfo: Self.playbackInfo())
    PlaybackURLProtocol.stub.configure { $0.items["\(Self.lan)|cd2"] = Self.movie(id: "cd2", type: "Video") }
    let coordinator = makeCoordinator(makeService())
    _ = await coordinator.movieWatchState(for: multipartMovie)
    await run(coordinator, multipartMovie)
    XCTAssertNotNil(coordinator.session)
    coordinator.endCurrentSession()
    await run(coordinator, .serverItem(serverName: "emby", itemID: "cd2"))
    XCTAssertNil(coordinator.session)
    XCTAssertNotNil(coordinator.failure)
    XCTAssertTrue(partRequests.isEmpty)
  }

  func testMultipartFirstPartFallbackLoadsReplacementPartsAndPreservesResume() async throws {
    configureMultipart(firstSeconds: 60)
    PlaybackURLProtocol.stub.configure {
      $0.playbackInfoByItem["\(Self.lan)|m1"] = #"""
        {"MediaSources":[{"Id":"main","ItemId":"m1","Container":"mkv"},
                         {"Id":"alt","ItemId":"version-b","Container":"mkv"}]}
        """#
      $0.additionalParts["\(Self.lan)|version-b"] = #"{"Items":[{"Id":"b-2","Type":"Video"}]}"#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, multipartMovie)
    let session = try XCTUnwrap(coordinator.session)
    let engine = EngineSignalsStandIn()
    session.usePlayerForTesting(AetherPlayer(signalsForTesting: engine.signals))
    session.itemDidLoadForTesting()
    XCTAssertEqual(session.mediaSource.id, "main")
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 500, message: "server")))
    try await waitUntil { session.mediaSource.id == "alt" }
    session.start()
    await session.partLoad?.value
    XCTAssertEqual(session.startSeconds, 60)
    XCTAssertEqual(session.item.parts.map(\.id), ["version-b", "b-2"])
    XCTAssertEqual(partRequests.map(\.url.path), ["/Videos/version-b/AdditionalParts"])
    await coordinator.reporterForTesting.waitForQueued()
    XCTAssertFalse(PlaybackURLProtocol.stub.requests().contains { $0.url.path.hasSuffix("/m1/UserData") })
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testMultipartResumedSecondPartFailureDoesNotRetryOrForgetPrimaryVersion() async throws {
    configureMultipart(firstPlayed: true, secondSeconds: 64)
    // 两个条目碰巧用了相同的源编号，第二段的 404 也不能淘汰主条目记忆。
    PlaybackURLProtocol.stub.configure {
      for id in ["m1", "cd2"] {
        $0.playbackInfoByItem["\(Self.lan)|\(id)"] = #"""
          {"MediaSources":[{"Id":"main","ItemId":"\#(id)","Container":"mkv"},{"Id":"alt","Container":"mp4"}]}
          """#
      }
    }
    let service = makeService()
    let store = PlaybackVersionStore(profile: service.profileKey)
    let file = ServerFileRef(server: "emby", itemID: "m1")
    store.remember("main", for: file)
    defer { store.clear() }
    let coordinator = makeCoordinator(service)
    await run(coordinator, multipartMovie)
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.playback.stream.item.id, "cd2")
    XCTAssertEqual(session.startSeconds, 64)
    session.itemDidLoadForTesting()
    session.handleCurrent(.failed(.init(kind: "sourceRefused", underlyingCode: 404, message: "gone")))
    XCTAssertNil(coordinator.session)
    XCTAssertNotNil(coordinator.failure)
    XCTAssertEqual(store.preference(for: file), .remembered("main"))
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
    let requests = PlaybackURLProtocol.stub.requests()
    XCTAssertEqual(requests.filter { $0.url.path.hasSuffix("/PlaybackInfo") }.map(\.url.path),
                   ["/Items/m1/PlaybackInfo", "/Items/cd2/PlaybackInfo"])
    XCTAssertFalse(requests.contains { $0.url.path.hasSuffix("/UserData") })
    let stopped = try lastPlaybackRequestBody(path: "/Sessions/Playing/Stopped")
    XCTAssertEqual(stopped["ItemId"] as? String, "cd2")
  }

  func testMultipartSwitchToSecondPartTriesAnotherAudioTrackBeforeExiting() async throws {
    configureMultipart()
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, multipartMovie)
    let session = try XCTUnwrap(coordinator.session)
    let engine = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: engine.signals)
    session.usePlayerForTesting(player)
    session.start()
    await session.partLoad?.value
    session.handleCurrent(.positionConfirmed(119, isPlaying: true))
    coordinator.switchItem(.part("cd2", .automatic), in: session) { _ in }
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.playback.stream.item.id, "cd2")
    session.start()
    player.setAudioTracksForTesting([
      PlayerTrack(id: 3, language: "en", codec: "aac"), PlayerTrack(id: 4, language: "en", codec: "eac3"),
    ], selected: 3)
    let generation = player.generation
    let failure = PlaybackFailure(kind: "audioBridgeProducedNoOutput", message: "")
    session.handleCurrent(.failed(failure))
    XCTAssertTrue(coordinator.session === session)
    XCTAssertEqual(player.generation, generation + 1)
    XCTAssertEqual(player.loadedPreferences?.audioSourceStreamIndex, 4)
    XCTAssertEqual(session.playback.stream.item.id, "cd2")
    XCTAssertNil(coordinator.switchTaskForTesting)
    session.handleCurrent(.failed(failure))
    XCTAssertNil(coordinator.session)
    XCTAssertNotNil(coordinator.failure)
    XCTAssertNil(coordinator.switchTaskForTesting)
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testLaterPartAudioRecoveryNotifiesOnlyAfterConfirmedLanguageChange() async throws {
    for language in ["eng", "zh-Hans"] {
      PlaybackURLProtocol.stub.reset()
      configureMultipart(firstPlayed: true, secondSeconds: 75)
      let coordinator = makeCoordinator(makeService())
      let (screen, engine) = try await readyPartScreen(coordinator)
      let player = screen.enginePlayer
      let session = screen.session
      let tracks = [
        PlayerTrack(id: 3, language: "zh", codec: "aac"),
        PlayerTrack(id: 5, title: "备用配音", language: language, codec: "aac"),
      ]
      session.handleCurrent(.positionConfirmed(88, isPlaying: true))
      try await waitUntil { player.loadReturnedAt != nil }
      player.setAudioTracksForTesting(tracks, selected: 3)
      engine.activeAudioTrackIndex = nil
      let generation = player.generation
      session.handleCurrent(.failed(.init(kind: "audioBridgeProducedNoOutput", message: "")))
      XCTAssertEqual(player.generation, generation + 1)
      XCTAssertEqual(player.loadedPreferences?.audioSourceStreamIndex, 5)
      XCTAssertEqual(player.loadedStartTime, 88)
      XCTAssertNil(screen.interruptionMessage)
      XCTAssertEqual(session.playback.stream.item.id, "cd2")
      try await engine.waitUntilEngineTakesOver(player)
      engine.activeAudioTrackIndex = 5
      engine.finishReading(chapters: [])
      try await waitUntil { player.isPlaybackReady && player.reportedTracks.subtitle == -1 }
      XCTAssertNil(screen.playbackNotice, "出画前不提示成功")
      engine.hasFirstFrame = true
      session.handleCurrent(.updated)
      XCTAssertEqual(screen.consumePlaybackNotice(), language == "eng" ? "原音轨无法播放，已改用「备用配音」" : nil)
      session.handleCurrent(.updated)
      XCTAssertNil(screen.consumePlaybackNotice())
      session.handleCurrent(.failed(.init(kind: "audioBridgeProducedNoOutput", message: "")))
      XCTAssertEqual(screen.state, .error, "播出后所有音轨都失败时留在中断面板")
      XCTAssertEqual(player.generation, generation + 1)
      screen.stop()
      await coordinator.reporterForTesting.waitForQueued()
    }
  }

  func testMultipartManualVersionResumingLaterPartRemembersMainVersionForNextEpisode() async throws {
    configureMultipart(episode: true, firstPlayed: true, secondSeconds: 60)
    PlaybackURLProtocol.stub.configure {
      $0.playbackInfoByItem["\(Self.lan)|e-s2e3"] = #"""
        {"MediaSources":[{"Id":"main","ItemId":"e-s2e3","Container":"mkv"},
                         {"Id":"alt","ItemId":"version-b","Name":"第1集 - 中字","Container":"mkv"}]}
        """#
      $0.additionalParts["\(Self.lan)|version-b"] = #"{"Items":[{"Id":"b-2","Type":"Video"}]}"#
      $0.playbackInfoByItem["\(Self.lan)|b-2"] = #"{"MediaSources":[{"Id":"part-source","Container":"mkv"}]}"#
      $0.playbackInfoByItem["\(Self.lan)|e-next"] = #"""
        {"MediaSources":[{"Id":"default","Container":"iso"},{"Id":"next-sub","Name":"第2集 - 中字","Container":"mkv"}]}
        """#
    }
    let service = makeService()
    let store = PlaybackVersionStore(profile: service.profileKey)
    store.clear()
    defer { store.clear() }
    let coordinator = makeCoordinator(service)
    await run(coordinator, .episode(try queued(0), accepting: .confirmedOnly))
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.playback.stream.item.id, "cd2")
    session.itemDidLoadForTesting()
    session.handleCurrent(.positionConfirmed(70, isPlaying: true))
    coordinator.switchItem(to: "e-s2e3", mediaSourceID: "alt", startPosition: 70, episode: try queued(0), in: session)
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.playback.stream.item.id, "b-2")
    XCTAssertEqual(session.startSeconds, 0)
    let file = ServerFileRef(server: "emby", itemID: "e-s2e3")
    session.itemDidLoadForTesting()
    XCTAssertEqual(store.preference(for: file), .automatic)
    session.handleCurrent(.positionConfirmed(4, isPlaying: true))
    XCTAssertEqual(store.preference(for: file), .remembered("alt"))
    XCTAssertEqual(store.preference(for: .init(server: "emby", itemID: "b-2")), .automatic)
    coordinator.switchItem(to: "e-next", episode: try queued(1), in: session)
    await coordinator.switchTaskForTesting?.value
    XCTAssertEqual(session.mediaSource.id, "next-sub")
    coordinator.endCurrentSession()
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testManualPartPreparationFailureStaysUntilAutomaticAdvanceFails() async throws {
    configureMultipart()
    PlaybackURLProtocol.stub.configure {
      $0.playbackInfoByItem["\(Self.lan)|m1"] = #"""
        {"MediaSources":[{"Id":"main","ItemId":"m1","Container":"mkv"},{"Id":"alt","Container":"mp4"}]}
        """#
      $0.playbackInfoByItem["\(Self.lan)|cd2"] = #"{"ErrorCode":"NotAllowed","MediaSources":[]}"#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, multipartMovie)
    let session = try XCTUnwrap(coordinator.session)
    let (screen, engine) = partScreen(coordinator, session)
    let player = try XCTUnwrap(session.player)
    try await engine.waitUntilEngineTakesOver(player)
    await session.partLoad?.value
    engine.finishReading(chapters: [])
    try await waitUntil { screen.canControlPlayback }
    let generation = player.generation
    player.clockDidChange(71, status: .playing, hasFirstFrame: true, isSeeking: false, isBuffering: false)
    screen.selectPart("cd2")
    await coordinator.switchTaskForTesting?.value
    XCTAssertTrue(coordinator.session === session)
    XCTAssertNotNil(screen.commandError)
    XCTAssertTrue(screen.canControlPlayback)
    XCTAssertEqual(player.generation, generation)
    XCTAssertEqual(screen.seconds, .seconds(71))
    guard !screen.isStopped else { return XCTFail("手动选段准备失败仍可播放原段") }
    engine.publishTransport(.ended)
    try await waitUntil { screen.isStopped }
    XCTAssertTrue(screen.isStopped)
    XCTAssertNil(coordinator.session)
    XCTAssertNotNil(coordinator.notice)
    XCTAssertEqual(
      PlaybackURLProtocol.stub.requests().filter { $0.url.path.hasSuffix("/PlaybackInfo") }.map(\.url.path),
      ["/Items/m1/PlaybackInfo", "/Items/cd2/PlaybackInfo", "/Items/cd2/PlaybackInfo"])
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testMultipartChangedVersionDropsOldListAndUsesVersionItemID() async throws {
    configureMultipart()
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure {
      $0.partsGate = gate
      $0.playbackInfoByItem["\(Self.lan)|m1"] =
        #"{"MediaSources":[{"Id":"main","ItemId":"m1","Container":"mkv"},{"Id":"src-b","ItemId":"version-b","Container":"mkv"}]}"#
      $0.additionalParts["\(Self.lan)|version-b"] = #"{"Items":[{"Id":"b-2","Type":"Video"}]}"#
    }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, multipartMovie)
    let session = try XCTUnwrap(coordinator.session)
    let (screen, _) = partScreen(coordinator, session)
    try await waitUntil { self.partRequests.count == 1 }
    let old = try XCTUnwrap(session.partLoad)
    PlaybackURLProtocol.stub.configure { $0.partsGate = nil }
    var intent = try XCTUnwrap(screen.playbackItem).resumingIntent(at: .zero)
    intent.configuration.selectMediaSource(id: "src-b")
    screen.playNewItem(intent: intent)
    await coordinator.switchTaskForTesting?.value
    gate.signal()
    await old.value
    await session.partLoad?.value
    XCTAssertEqual(partRequests.map(\.url.path), ["/Videos/m1/AdditionalParts", "/Videos/version-b/AdditionalParts"])
    XCTAssertEqual(session.item.parts.map(\.id), ["version-b", "b-2"])
    XCTAssertEqual(screen.playbackItem?.selectedPartID, "version-b")
    XCTAssertEqual(screen.playbackItem?.versionID, "src-b")
    screen.stop()
    await coordinator.reporterForTesting.waitForQueued()
  }

  func testMultipartThreePartsUseServerOrderAndRejectRepeatedIDs() async throws {
    for repeated in [false, true] {
      PlaybackURLProtocol.stub.reset()
      configureMultipart(firstPlayed: true)
      PlaybackURLProtocol.stub.configure {
        let key = "\(Self.lan)|m1"
        $0.items[key] = $0.items[key]?.replacingOccurrences(of: "\"PartCount\":2", with: "\"PartCount\":3")
        $0.additionalParts[key] = Self.embyEpisodes(
          #"{"Id":"z","Name":"part 3","Type":"Video","RunTimeTicks":1000000000,"UserData":{"Played":true}}"#,
          #"{"Id":"\#(repeated ? "z" : "a")","Name":"part 2","Type":"Video","RunTimeTicks":1200000000,"UserData":{"Played":false,"PlaybackPositionTicks":200000000}}"#)
      }
      let coordinator = makeCoordinator(makeService())
      await run(coordinator, multipartMovie)
      let session = try XCTUnwrap(coordinator.session)
      XCTAssertEqual(session.item.parts.map(\.id), repeated ? [] : ["m1", "z", "a"])
      XCTAssertEqual(session.playback.stream.item.id, repeated ? "m1" : "a")
      XCTAssertEqual(session.startSeconds, 0, "不足 60 秒从该段开头播放")
      if !repeated {
        XCTAssertEqual(try XCTUnwrap(session.item.watchState.fraction), 240.092 / 340.092, accuracy: 0.000001)
      }
      coordinator.endCurrentSession()
    }
  }

  func testMultipartAvailabilityAndCancelledSessionDoNotPublishParts() async throws {
    configureMultipart(episode: true)
    let service = makeService()
    let coordinator = makeCoordinator(service)
    let availability = await coordinator.episodeAvailability(for: [try groupEpisode(0)], context: context())
    XCTAssertNotNil(availability)
    XCTAssertTrue(partRequests.isEmpty, "单查可播性不需要分段")
    let gate = DispatchSemaphore(value: 0)
    defer { gate.signal() }
    PlaybackURLProtocol.stub.configure { $0.partsGate = gate }
    await run(coordinator, .episode(try queued(0), accepting: .confirmedOnly))
    let session = try XCTUnwrap(coordinator.session)
    let (screen, _) = partScreen(coordinator, session)
    try await waitUntil { self.partRequests.count == 1 }
    let load = try XCTUnwrap(session.partLoad)
    service.replaceSessionForTesting(baseURL: Self.mpBase, token: nil, currentUser: nil)
    coordinator.tearDown()
    gate.signal()
    await load.value
    XCTAssertTrue(session.isStopped)
    XCTAssertTrue(session.item.parts.isEmpty)
    XCTAssertNil(screen.playbackItem?.selectedPartID)
    screen.stop()
  }

  func testMultipartSeriesEntryKeepsPartsUsedForEpisodeSelection() async throws {
    configureMultipart(episode: true, firstPlayed: true, secondSeconds: 79)
    PlaybackURLProtocol.stub.configure { $0.items["\(Self.lan)|s1"] = Self.series() }
    let coordinator = makeCoordinator(makeService())
    await run(coordinator, .serverItem(serverName: "emby", itemID: "s1"))
    let session = try XCTUnwrap(coordinator.session)
    XCTAssertEqual(session.item.id, "e-s2e3")
    XCTAssertEqual(session.playback.stream.item.id, "cd2")
    XCTAssertEqual(session.startSeconds, 79)
    XCTAssertEqual(partRequests.count, 1)
    coordinator.endCurrentSession()
  }
}
