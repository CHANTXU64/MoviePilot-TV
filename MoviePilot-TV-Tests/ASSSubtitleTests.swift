import XCTest
import AetherEngine
import CoreText
import SwiftLibass

@testable import MoviePilot_TV

/// 验证 libass 字幕自带样式的读屏文字提取、载入参数、账号设置兼容和实际渲染。
final class ASSSubtitleTests: XCTestCase {

  func testLinkedLibassVersionMatchesNotice() {
    XCTAssertEqual(ass_library_version(), 0x01705000)
    XCTAssertEqual(ThirdPartyNotices.libassVersion, "0.17.5")
  }

  // MARK: - 读屏文字

  func testPlainTextDropsEventFieldsAndOverrideTags() {
    XCTAssertEqual(
      ASSSubtitleText.plainText(fromEventLine: "0,0,Default,,0,0,0,,{\\an8\\b1}Hello,\\Nworld"),
      "Hello,\nworld",
      "第 9 个字段里的逗号属于字幕文字")
    XCTAssertEqual(
      ASSSubtitleText.plainText(fromEventLine: "0,0,Default,,0,0,0,,{\\pos(1,2)}你好{\\i1}世界{\\i0}"),
      "你好世界")
    XCTAssertEqual(
      ASSSubtitleText.plainText(fromEventLine: "0,0,Default,,0,0,0,,第一行\\n第二行\\h空格"),
      "第一行\n第二行 空格")
    XCTAssertEqual(
      ASSSubtitleText.plainText(
        fromEventLine: "0,0,Default,,0,0,0,,上\n0,0,Default,,0,0,0,,下"),
      "上\n下",
      "同一 cue 里拼了多条事件行时逐条取文字，不能把下一行的字段当正文")
  }

  func testDrawingEventsAreFiltered() {
    XCTAssertEqual(
      ASSSubtitleText.plainText(fromEventLine: "0,0,Default,,0,0,0,,{\\p1}m 0 0 l 10 0 10 10{\\p0}文字"),
      "文字",
      "绘图结束后的文字仍要保留")
    XCTAssertNil(
      ASSSubtitleText.plainText(fromEventLine: "0,0,Default,,0,0,0,,{\\p1}m 0 0 l 10 0 10 10"),
      "整条绘图行没有可读文字")
    XCTAssertNil(
      ASSSubtitleText.plainText(fromEventLine: "0,0,Default,,0,0,0,,{\\p 1}m 0 0{\\r}还在绘图"),
      "\\r 不结束绘图，与引擎记录的 libass 行为一致")
    XCTAssertEqual(
      ASSSubtitleText.plainText(fromEventLine: "0,0,Default,,0,0,0,,{\\p1}m 0 0{\\p}文字"),
      "文字",
      "单独的 \\p 结束绘图")
  }

  func testNonEventLinesAreIgnored() {
    XCTAssertNil(ASSSubtitleText.plainText(fromEventLine: "plain text"))
    XCTAssertNil(
      ASSSubtitleText.plainText(fromEventLine: "a,b,c,d,e,f,g,h,不是事件"),
      "首字段不是 ReadOrder 的数字时不按 ASS 事件解析")
    XCTAssertTrue(ASSSubtitleText.isASS(codec: "ASS"))
    XCTAssertTrue(ASSSubtitleText.isASS(codec: "ssa"))
    XCTAssertFalse(ASSSubtitleText.isASS(codec: "subrip"))
  }

  func testPlainTextTrimsCueEdgesButKeepsInnerSpacing() {
    XCTAssertEqual(
      ASSSubtitleText.plainText(fromEventLine: "0,0,Default,,0,0,0,,{\\an8}你好\\N"),
      "你好",
      "行尾的 \\N 不属于正文，留着会让贴底的字幕多出一个空行")
    XCTAssertEqual(
      ASSSubtitleText.plainText(fromEventLine: "0,0,Default,,0,0,0,,  你好  "),
      "你好")
    XCTAssertEqual(
      ASSSubtitleText.plainText(fromEventLine: "0,0,Default,,0,0,0,,上\\h\\N\\h下\\h\\N"),
      "上 \n 下",
      "只裁句子首尾，中间的空白要留着")
    XCTAssertNil(
      ASSSubtitleText.plainText(fromEventLine: "0,0,Default,,0,0,0,,{\\an8}\\N   \\N"),
      "整句只有空白和换行时没有可读文字")
  }

  /// 标签之间用空格隔开是常见写法；没有闭合的 `{` 要按普通文字保留。
  @MainActor
  func testTagBlocksWithSpacesAndUnclosedBrace() {
    let spaced = ASSSubtitleText.Event(
      id: 0, raw: #"0,0,Default,,0,0,0,,{\an8 \b1}你好"#, resolution: CGSize(width: 384, height: 288))
    XCTAssertEqual(spaced.cue?.alignment, 8, "尾部空格不能让 \\an 失效")
    XCTAssertEqual(spaced.cue?.spans.first?.isBold, true, "尾部空格不能让 \\b 失效")
    XCTAssertEqual(spaced.cue?.text, "你好")
    XCTAssertEqual(
      ASSSubtitleText.plainText(fromEventLine: #"0,0,Default,,0,0,0,,{\b1 你好"#),
      "{\\b1 你好",
      "没有闭合的 `{` 按普通文字保留，不能吞掉后面的台词")
    XCTAssertEqual(
      ASSSubtitleText.plainText(fromEventLine: #"0,0,Default,,0,0,0,,第一行{未闭合\N第二行"#),
      "第一行{未闭合\n第二行",
      "未闭合的 `{` 后面的转义照常处理")
  }

  @MainActor
  func testEdgeTrimKeepsSpanStyles() {
    let event = ASSSubtitleText.Event(
      id: 0, raw: "0,0,Default,,0,0,0,,{\\i1}  甲  {\\i0}乙  ", resolution: CGSize(width: 384, height: 288))
    XCTAssertEqual(
      event.cue?.spans, [SubtitleSpan(text: "甲  ", isItalic: true), SubtitleSpan(text: "乙")],
      "只裁整句首尾，span 中间的空白和样式都要留着")
  }

  func testDrawingTagsAcceptSignSpaceAndTab() {
    for tag in ["p1", "p+1", " p1", "p\t1"] {
      let line = "0,0,Default,,0,0,0,,{\\" + tag + "}m 0 0 l 10 0 10 10{\\p0}台词"
      XCTAssertEqual(
        ASSSubtitleText.plainText(fromEventLine: line), "台词", "绘图标签的写法变体：\(tag)")
    }
    XCTAssertEqual(
      ASSSubtitleText.plainText(fromEventLine: "0,0,Default,,0,0,0,,{\\p-1}m 0 0{\\p0}台词"),
      "m 0 0台词",
      "负数的 \\p 不进入绘图模式，与 libass 的 strtoll 语义一致")
  }

  @MainActor
  func testNonEventContentFallsBackToPlainText() {
    // 外挂格式按文件名标注，引擎按真实内容解码：标成 ASS 的 SRT 拿到的是纯文本，不能整句丢掉。
    let plain = ASSSubtitleText.Event(
      id: 0, raw: "车站", resolution: CGSize(width: 384, height: 288))
    XCTAssertNil(plain.cue)
    XCTAssertEqual(plain.fallbackCue?.text, "车站")
    // 真正的 ASS 事件行整条是绘图时没有可读文字，也不能回退成绘图指令。
    let drawing = ASSSubtitleText.Event(
      id: 0, raw: "0,0,Default,,0,0,0,,{\\p1}m 0 0 l 10 0 10 10",
      resolution: CGSize(width: 384, height: 288))
    XCTAssertNil(drawing.cue)
    XCTAssertNil(drawing.fallbackCue)
  }

  @MainActor
  func testPlainFallbackKeepsEnginePlacement() {
    let event = ASSSubtitleText.Event(
      id: 1, raw: "车站", resolution: CGSize(width: 384, height: 288),
      alignment: 7, position: CGPoint(x: 0.25, y: 0.15))
    XCTAssertNil(event.cue)
    XCTAssertEqual(event.fallbackCue?.alignment, 7, "回退不能丢引擎给的对齐")
    XCTAssertEqual(event.fallbackCue?.position, CGPoint(x: 0.25, y: 0.15), "回退不能丢引擎给的位置")
  }

  /// 外挂格式标注错的方向各一条，走真实引擎：标成 ASS 的 SRT、标成 SRT 的 ASS。
  @MainActor
  func testMislabelledSidecarUsesActualContent() async throws {
    let srt = "1\n00:00:00,000 --> 00:01:00,000\n车站\n"
    let ass = Self.assHeader + "\n"
      + #"Dialogue: 0,0:00:00.00,0:01:00.00,Default,,0,0,0,,{\pos(192,54)}车站"# + "\n"
    let assLabelled = await Self.playSidecar(content: srt, hint: "ass")
    defer { assLabelled.stop() }
    XCTAssertEqual(assLabelled.subtitles.snapshot?.text, "车站", "标成 ASS 的 SRT 不能整句丢掉")
    let srtLabelled = await Self.playSidecar(content: ass, hint: "srt")
    defer { srtLabelled.stop() }
    XCTAssertEqual(srtLabelled.subtitles.snapshot?.text, "车站", "标成 SRT 的 ASS 不能把原始事件行发到屏幕上")
    XCTAssertEqual(
      srtLabelled.textStyleMenu?.supportsEmbedded, true, "脚本头能证明真实格式，仍要允许自带样式")

    // 真实是 SRT 且带 HTML 样式时，引擎交的是解析好的富文本，不能因为按 ASS 解析就丢掉整句。
    let styled = "1\n00:00:00,000 --> 00:01:00,000\n<i>车站</i>\n"
    let styledLabelled = await Self.playSidecar(content: styled, hint: "ass")
    defer { styledLabelled.stop() }
    XCTAssertEqual(styledLabelled.subtitles.snapshot?.text, "车站", "引擎解析好的富文本要照用")
  }

  // MARK: - 载入参数

  @MainActor
  func testLoadOptionsFollowTheSubtitleStyleSetting() {
    let payload = PlaybackPayload(media: .url(URL(string: "https://example.com/a.mkv")!))
    let styled = AetherPlayer.makeLoadOptions(
      payload: payload, preferences: LoadPreferences(), matchContentEnabled: false,
      usesEmbeddedSubtitleStyle: true)
    XCTAssertTrue(styled.preserveASSMarkup)
    XCTAssertFalse(styled.skipsContainerAttachments)
    XCTAssertTrue(styled.readsContainerAttachmentsAtFirstFrame)

    let system = AetherPlayer.makeLoadOptions(
      payload: payload, preferences: LoadPreferences(), matchContentEnabled: false,
      usesEmbeddedSubtitleStyle: false)
    XCTAssertTrue(system.preserveASSMarkup, "切换到自带样式需要保留原始事件")
    XCTAssertFalse(system.skipsContainerAttachments)
    XCTAssertFalse(system.readsContainerAttachmentsAtFirstFrame)
  }

  // MARK: - 按账号保存

  func testLegacyTrackSettingsKeepValuesAndDefaultToSystem() throws {
    let legacy = #"{"audio":"英语","subtitle":"繁体中文","mode":"关"}"#.data(using: .utf8)!
    let decoded = try JSONDecoder().decode(TrackSettings.self, from: legacy)
    XCTAssertEqual(decoded.audio, .english)
    XCTAssertEqual(decoded.subtitle, .traditional)
    XCTAssertEqual(decoded.mode, .off)
    XCTAssertFalse(decoded.subtitleStyle.prefersEmbedded)

    var styled = decoded
    styled.subtitleStyle.prefersEmbedded = true
    let roundTrip = try JSONDecoder().decode(
      TrackSettings.self, from: JSONEncoder().encode(styled))
    XCTAssertEqual(roundTrip, styled)
  }

  @MainActor
  func testStyleSettingIsPerAccountAndSurvivesTrackMemoryClear() throws {
    let suite = "ASSSubtitleTests-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let first = TrackMemoryStore(profile: "first", defaults: defaults)
    let second = TrackMemoryStore(profile: "second", defaults: defaults)
    first.settings = TrackSettings(
      audio: .english, subtitle: .traditional, mode: .on, subtitleStyle: .init(prefersEmbedded: true))
    XCTAssertTrue(first.settings.subtitleStyle.prefersEmbedded)
    XCTAssertFalse(second.settings.subtitleStyle.prefersEmbedded, "另一个账号不继承")
    first.clear()
    XCTAssertTrue(first.settings.subtitleStyle.prefersEmbedded, "清除选轨记忆不重置文本样式")
    XCTAssertEqual(first.settings.audio, .english)
  }

  func testASSSubtitleDecisionMatrix() {
    let regular = PlayerTrack(id: 2, codec: "ass", assHeader: "header")
    let external = PlayerTrack(id: 5, codec: "ass", isExternal: true)
    let forced = PlayerTrack(id: 3, codec: "ssa", isForced: true, assHeader: "header")
    XCTAssertEqual(
      ASSSubtitleSelection.decision(styleEnabled: false, mode: .on, track: regular, sidecarHeader: "h"),
      .none, "开关关闭")
    XCTAssertEqual(
      ASSSubtitleSelection.decision(styleEnabled: true, mode: .off, track: regular, sidecarHeader: "h"),
      .none, "字幕模式关闭")
    XCTAssertEqual(
      ASSSubtitleSelection.decision(styleEnabled: true, mode: .on, track: nil, sidecarHeader: "h"),
      .none, "没有激活轨")
    XCTAssertEqual(
      ASSSubtitleSelection.decision(
        styleEnabled: true, mode: .on, track: PlayerTrack(id: 4, codec: "subrip", assHeader: nil),
        sidecarHeader: "h"),
      .none, "SRT 不交给 libass")
    XCTAssertEqual(
      ASSSubtitleSelection.decision(
        styleEnabled: true, mode: .on, track: PlayerTrack(id: 4, codec: "subrip", assHeader: "header"),
        sidecarHeader: nil),
      .activate(trackID: 4, header: "header"), "格式标注错、但有脚本头时按真实格式交给 libass")
    XCTAssertEqual(
      ASSSubtitleSelection.decision(styleEnabled: true, mode: .on, track: regular, sidecarHeader: nil),
      .activate(trackID: 2, header: "header"), "内嵌 ASS 用轨道头")
    XCTAssertEqual(
      ASSSubtitleSelection.decision(styleEnabled: true, mode: .on, track: external, sidecarHeader: "sidecar"),
      .activate(trackID: 5, header: "sidecar"), "外挂 ASS 用 sidecar 头")
    XCTAssertEqual(
      ASSSubtitleSelection.decision(styleEnabled: true, mode: .on, track: external, sidecarHeader: nil),
      .none, "外挂头还没到")
    XCTAssertEqual(
      ASSSubtitleSelection.decision(
        styleEnabled: true, mode: .on, track: PlayerTrack(id: 6, codec: "ass", assHeader: " \n "),
        sidecarHeader: nil),
      .none, "空白脚本头")
    XCTAssertEqual(
      ASSSubtitleSelection.decision(
        styleEnabled: true, mode: .forcedOnly, track: regular, sidecarHeader: nil),
      .none, "仅强制不接受完整 ASS 轨")
    XCTAssertEqual(
      ASSSubtitleSelection.decision(styleEnabled: true, mode: .forcedOnly, track: forced, sidecarHeader: nil),
      .activate(trackID: 3, header: "header"), "仅强制接受标了强制的 ASS 轨")
    XCTAssertEqual(
      ASSSubtitleSelection.decision(
        styleEnabled: true, mode: .forcedOnly, track: external, sidecarHeader: "sidecar"),
      .none, "仅强制下外挂完整 ASS 轨不画")
  }

  @MainActor
  func testPlayerExposesPauseForSubtitleRefresh() {
    let signals = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: signals.signals)
    defer { player.stop() }
    signals.finishReading(chapters: [])
    XCTAssertTrue(player.isPlaying)
    signals.pause()
    XCTAssertFalse(player.isPlaying, "暂停要能驱动播放界面停掉逐帧字幕刷新")
  }

  @MainActor
  func testSelectedEmbeddedASSTrackActivatesLibass() async throws {
    let signals = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: signals.signals)
    defer { player.stop() }
    player.load(
      PlaybackPayload(media: .url(URL(string: "https://example.invalid/movie.mkv")!)),
      startTime: nil,
      selection: TrackSelectionPolicy(
        settings: TrackSettings(mode: .on, subtitleStyle: .init(prefersEmbedded: true))))
    try await signals.waitUntilEngineTakesOver(player)
    signals.subtitleTracks = [
      TrackInfo(
        id: 2, name: "简体中文", codec: "ass", language: "zh", isDefault: true,
        assHeader: Self.assHeader)
    ]
    player.selectSubtitleTrack(2)
    signals.activeSubtitleTrackIndex = 2
    XCTAssertTrue(player.isRenderingASSSubtitle)
    XCTAssertNotNil(player.assRenderer)
    signals.subtitleCues = [
      SubtitleCue(
        id: 10, startTime: 0, endTime: 5, body: .text("0,0,Default,,0,0,0,,Hello"))
    ]
    XCTAssertEqual(player.subtitles.snapshot?.text, "Hello", "ASS 原始事件行要转成读屏纯文字")
  }

  @MainActor
  func testLegacyStyleMigratesOnceAndPreservesOtherAccountSettings() throws {
    let suite = UUID().uuidString
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set("large", forKey: "swiftfin.captionProfileID")
    let old = #"{"audio":"英语","subtitle":"繁体中文","mode":"关","usesEmbeddedSubtitleStyle":true}"#
    defaults.set(Data(old.utf8), forKey: "playback.trackSettings.first")
    XCTAssertEqual(TrackMemoryStore(profile: nil, defaults: defaults).settings, .init())
    let store = TrackMemoryStore(profile: "first", defaults: defaults)
    XCTAssertEqual(store.settings.subtitleStyle, .init(prefersEmbedded: true, profileID: "large"))
    XCTAssertEqual(store.settings.mode, .off)
    XCTAssertEqual(store.settings.audio, .english)
    XCTAssertEqual(store.settings.subtitle, .traditional)
    XCTAssertEqual(TrackMemoryStore(profile: "second", defaults: defaults).settings.subtitleStyle.defaultStyle, .system(nil))
    store.settings.subtitleStyle.select(.system(nil), supportsEmbedded: true)
    XCTAssertEqual(store.settings.subtitleStyle, .init(hasChosenSystemStyle: true))
  }

  @MainActor
  func testSystemProjectionKeepsPositionAndInlineStyleButIgnoresFontSize() throws {
    let resolution = ASSSubtitleText.resolution(header: "PlayResX: 1920\r\nPlayResY: 1080\r\n")
    let raw = #"0,0,Sign,,0,0,0,,{\an8\pos(960,270)\fs10\1c&H112233&\b1\i1\u1\s1}车站{\r\fs80}入口"#
    let cue = try XCTUnwrap(ASSSubtitleText.Event(id: 5, raw: raw, resolution: resolution).cue)
    XCTAssertEqual(cue.position, CGPoint(x: 0.5, y: 0.25))
    XCTAssertEqual(cue.alignment, 8)
    XCTAssertEqual(cue.spans, [
      SubtitleSpan(text: "车站", color: .init(red: 51, green: 34, blue: 17),
        isBold: true, isItalic: true, isUnderlined: true, isStruckThrough: true),
      SubtitleSpan(text: "入口"),
    ])
    XCTAssertEqual(ASSSubtitleText.resolution(header: "PlayResX: inf\nPlayResY: 0"), CGSize(width: 384, height: 288))
    let invalid = ASSSubtitleText.Event(id: 5, raw: #"0,0,D,,0,0,0,,{\pos(inf,nan)}OK"#, resolution: resolution)
    XCTAssertNil(invalid.cue?.position)
  }

  @MainActor
  func testStyleMenuFollowsActiveTrackAndLateHeaderWithoutLosingPreference() async throws {
    let signals = EngineSignalsStandIn()
    let player = AetherPlayer(signalsForTesting: signals.signals)
    defer { player.stop() }
    player.load(
      PlaybackPayload(media: .url(URL(string: "https://example.invalid/movie.mkv")!)),
      startTime: nil, selection: TrackSelectionPolicy())
    try await signals.waitUntilEngineTakesOver(player)
    signals.subtitleTracks = [
      TrackInfo(id: 2, name: "ASS", codec: "ass", language: "zh", isDefault: true, assHeader: Self.assHeader),
      TrackInfo(id: 3, name: "SRT", codec: "subrip", language: "en", isDefault: false),
      TrackInfo(id: 4, name: "PGS", codec: "hdmv_pgs_subtitle", language: "zh", isDefault: false),
      TrackInfo(id: 5, name: "DVD", codec: "dvdsub", language: "zh", isDefault: false),
      TrackInfo(id: 6, name: "外挂", codec: "ass", language: "zh", isDefault: false, isExternal: true),
      TrackInfo(id: 7, name: "系统渲染", codec: "webvtt", language: "zh", isDefault: false, isNativelyRenderedSubtitle: true),
    ]
    func choose(_ id: Int) {
      player.selectSubtitleTrack(id)
      signals.activeSubtitleTrackIndex = id
    }
    signals.subtitleCues = [SubtitleCue(id: 1, startTime: 0, endTime: 5, body: .text("0,0,Default,,0,0,0,,第一句"))]
    XCTAssertNil(player.subtitles.snapshot, "轨道未激活时不能把原始事件交给读屏")
    XCTAssertNil(player.textStyleMenu)
    choose(2)
    XCTAssertEqual(player.subtitles.snapshot?.text, "第一句")
    XCTAssertNil(player.assRenderer)
    XCTAssertEqual(player.textStyleMenu, .init(trackID: 2, supportsEmbedded: true, selection: .system(nil)))
    XCTAssertTrue(player.selectTextStyle(.embedded, trackID: 2))
    choose(3)
    XCTAssertFalse(player.isRenderingASSSubtitle)
    XCTAssertEqual(player.textStyleMenu, .init(trackID: 3, supportsEmbedded: false, selection: .system(nil)))
    XCTAssertFalse(player.selectTextStyle(.embedded, trackID: 3))
    XCTAssertFalse(player.selectTextStyle(.system(nil), trackID: 2), "切轨前的菜单不能改当前轨")
    XCTAssertTrue(player.selectTextStyle(.system("large"), trackID: 3))
    XCTAssertEqual(
      player.subtitleStyle, .init(prefersEmbedded: true, profileID: "large", hasChosenSystemStyle: true))
    choose(4)
    XCTAssertNil(player.textStyleMenu)
    choose(5)
    XCTAssertNil(player.textStyleMenu)
    choose(7)
    XCTAssertNil(player.textStyleMenu)
    choose(6)
    signals.subtitleCues = [SubtitleCue(
      id: 3, startTime: 0, endTime: 5, body: .text(#"0,0,Default,,0,0,0,,{\pos(192,54)}路牌"#))]
    XCTAssertEqual(player.textStyleMenu?.selection, .system("large"))
    XCTAssertEqual(player.subtitles.snapshot?.text, "路牌")
    signals.sidecarASSHeader = Self.assHeader
    XCTAssertEqual(player.textStyleMenu?.selection, .embedded)
    XCTAssertEqual(player.subtitles.snapshot?.texts.first?.position, CGPoint(x: 0.5, y: 0.25))
    choose(2)
    XCTAssertTrue(player.isRenderingASSSubtitle)
    XCTAssertNil(player.subtitles.snapshot, "不能带入上一轨的原始事件")
    XCTAssertTrue(player.selectTextStyle(.system(nil), trackID: 2))
    XCTAssertEqual(player.subtitleStyle, .init(hasChosenSystemStyle: true))
    player.selectSubtitleTrack(nil)
    XCTAssertNil(player.textStyleMenu)
  }

  @MainActor
  func testOnlyEmbeddedStyleUsesAuthoredFontSize() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    let size = CGSize(width: 384, height: 216)
    renderer.setGeometry(frameSize: size, storageSize: size, pixelAspect: 1, scale: 1)
    func measure(_ fontSize: Int) throws -> (SubtitleSnapshot.TextCue, Int) {
      let raw = "0,0,Default,,0,0,0,,{\\an5\\pos(192,108)\\fs\(fontSize)}中文"
      let system = try XCTUnwrap(ASSSubtitleText.Event(id: 0, raw: raw, resolution: size).cue)
      renderer.activate(header: Self.assHeader, events: [.init(text: raw, start: 0, end: 5)])
      guard case .image(let frame) = renderer.render(at: 1, force: true) else {
        XCTFail("自带样式没有画出文字")
        return (system, 0)
      }
      return (system, frame.image.height)
    }
    let small = try measure(14)
    let large = try measure(48)
    XCTAssertEqual(small.0, large.0, "系统样式的文字与定位不随脚本字号改变")
    XCTAssertGreaterThan(large.1, small.1, "自带样式要按脚本字号实际绘制")
  }

  // MARK: - libass 渲染

  @MainActor
  func testRendererDrawsOnlyInsideTheCueRange() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    renderer.setGeometry(
      frameSize: CGSize(width: 384, height: 216), storageSize: CGSize(width: 384, height: 216),
      pixelAspect: 1, scale: 1)
    renderer.activate(
      header: Self.assHeader,
      events: [ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,Hello", start: 1, end: 3)])

    guard case .image(let frame) = renderer.render(at: 2, force: true) else {
      return XCTFail("播放时间内应有一帧字幕")
    }
    XCTAssertGreaterThan(frame.image.width, 0)
    XCTAssertGreaterThan(frame.image.height, 0)
    XCTAssertGreaterThan(frame.frame.width, 0)

    guard case .unchanged = renderer.render(at: 2) else {
      return XCTFail("同一时间重画应判定为没有变化")
    }
    guard case .cleared = renderer.render(at: 10, force: true) else {
      return XCTFail("字幕结束后应清空画面")
    }
    guard case .unchanged = renderer.render(at: 11) else {
      return XCTFail("画面已经清空，没有字幕的时段不应每帧再清一次")
    }
    guard case .cleared = renderer.render(at: 12, force: true) else {
      return XCTFail("强制重画时仍要清一次，新建的绘制层不能沿用旧画面")
    }
    guard case .image = renderer.render(at: 2) else {
      return XCTFail("清空后回到字幕时段应重新出图")
    }
    guard case .cleared = renderer.render(at: 10) else {
      return XCTFail("出过图之后离开字幕时段要清空画面")
    }
  }

  /// 引擎发布的是整份保留快照：结束时间被修正后，旧事件不能继续按旧时间显示。
  @MainActor
  func testRendererRebuildsWhenTheEngineShortensACueEnd() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    renderer.setGeometry(
      frameSize: CGSize(width: 384, height: 216), storageSize: CGSize(width: 384, height: 216),
      pixelAspect: 1, scale: 1)
    renderer.activate(
      header: Self.assHeader,
      events: [ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,Hello", start: 1, end: 100)])
    guard case .image = renderer.render(at: 5, force: true) else {
      return XCTFail("原事件应画出字幕")
    }

    renderer.consume([ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,Hello", start: 1, end: 2)])
    guard case .cleared = renderer.render(at: 5, force: true) else {
      return XCTFail("结束时间缩短后，旧事件不能继续显示")
    }
  }

  /// 引擎淘汰的历史事件留在 libass 里不重建；重发同一个事件并修正结束时间时才整轨重放。
  @MainActor
  func testRendererKeepsPrunedCuesUntilTheirEndIsCorrected() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    renderer.setGeometry(
      frameSize: CGSize(width: 384, height: 216), storageSize: CGSize(width: 384, height: 216),
      pixelAspect: 1, scale: 1)
    renderer.activate(
      header: Self.assHeader,
      events: [
        ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,旧", start: 0, end: 1),
        ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,新", start: 10, end: 20),
      ])
    XCTAssertEqual(renderer.appendedChunkCount, 2)

    // 引擎在 400 秒处淘汰 1 秒结束的旧事件：已经过期，忽略，不重建。
    _ = renderer.render(at: 400, force: true)
    renderer.consume([ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,新", start: 10, end: 20)])
    XCTAssertEqual(renderer.appendedChunkCount, 2, "淘汰不重建")
    guard case .image = renderer.render(at: 0.8, force: true) else {
      return XCTFail("保留下来的历史事件照常可画")
    }

    // 向后跳转后引擎重发旧事件并修正结束时间：必须替换掉旧的那条。
    renderer.consume([
      ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,旧", start: 0, end: 0.5),
      ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,新", start: 10, end: 20),
    ])
    XCTAssertEqual(renderer.appendedChunkCount, 2)
    guard case .cleared = renderer.render(at: 0.8, force: true) else {
      return XCTFail("修正后的结束时间要生效")
    }
    guard case .image = renderer.render(at: 12, force: true) else {
      return XCTFail("其他事件照常显示")
    }

    // 之后新增事件仍按增量追加。
    renderer.consume([
      ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,旧", start: 0, end: 0.5),
      ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,新", start: 10, end: 20),
      ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,后", start: 30, end: 40),
    ])
    XCTAssertEqual(renderer.appendedChunkCount, 3)
  }

  /// 事件行超过上限、且引擎已经淘汰过历史事件时，按快照兜底重建一次。
  @MainActor
  func testRendererDropsHistoryAfterTheChunkLimit() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer(chunkLimit: 2))
    renderer.setGeometry(
      frameSize: CGSize(width: 384, height: 216), storageSize: CGSize(width: 384, height: 216),
      pixelAspect: 1, scale: 1)
    renderer.activate(
      header: Self.assHeader,
      events: [
        ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,A", start: 0, end: 1),
        ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,B", start: 10, end: 20),
      ])
    XCTAssertEqual(renderer.appendedChunkCount, 2)

    _ = renderer.render(at: 12, force: true)
    renderer.consume([
      ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,B", start: 10, end: 20),
      ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,C", start: 30, end: 40),
    ])
    XCTAssertEqual(renderer.appendedChunkCount, 2, "超过上限后按快照丢掉 A")
    guard case .cleared = renderer.render(at: 0.5, force: true) else {
      return XCTFail("被丢掉的历史事件不再出图")
    }
    guard case .image = renderer.render(at: 12, force: true) else {
      return XCTFail("快照里的事件照常显示")
    }
  }

  /// 刚超过上限、只能回收一两条历史时不为它们重建整轨。
  @MainActor
  func testRendererSkipsSmallReclaims() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer(chunkLimit: 4))
    renderer.setGeometry(
      frameSize: CGSize(width: 384, height: 216), storageSize: CGSize(width: 384, height: 216),
      pixelAspect: 1, scale: 1)
    renderer.activate(
      header: Self.assHeader,
      events: [
        ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,A", start: 0, end: 1),
        ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,B", start: 10, end: 20),
        ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,C", start: 30, end: 40),
        ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,D", start: 50, end: 60),
      ])
    _ = renderer.render(at: 400, force: true)

    renderer.consume([
      ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,B", start: 10, end: 20),
      ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,C", start: 30, end: 40),
      ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,D", start: 50, end: 60),
      ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,E", start: 70, end: 80),
    ])
    XCTAssertEqual(renderer.appendedChunkCount, 5, "回收比例不足 25% 不重建")
    guard case .image = renderer.render(at: 75, force: true) else {
      return XCTFail("新事件照常显示")
    }
  }

  /// 引擎把结束时间改到过去后，在同一次发布里把它淘汰：本地不能继续按旧结束时间显示。
  @MainActor
  func testRendererDropsACueCorrectedIntoThePastAndPrunedInOneSnapshot() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    renderer.setGeometry(
      frameSize: CGSize(width: 384, height: 216), storageSize: CGSize(width: 384, height: 216),
      pixelAspect: 1, scale: 1)
    renderer.activate(
      header: Self.assHeader,
      events: [ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,长事件", start: 1, end: 4000)])
    guard case .image = renderer.render(at: 500, force: true) else {
      return XCTFail("旧结束时间下应显示")
    }

    // 500 秒时结束时间修正为 100 秒，超出 300 秒保留窗口被直接淘汰：快照里没有它。
    renderer.consume([])
    XCTAssertEqual(renderer.appendedChunkCount, 0)
    guard case .cleared = renderer.render(at: 500, force: true) else {
      return XCTFail("修正后已经过期的事件不能继续显示")
    }
  }

  /// 向后跳转时引擎整批换掉快照：历史事件不能当成「修正后即淘汰」逐条清掉。
  @MainActor
  func testBackwardSeekDoesNotMassDropHistory() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    renderer.setGeometry(
      frameSize: CGSize(width: 384, height: 216), storageSize: CGSize(width: 384, height: 216),
      pixelAspect: 1, scale: 1)
    renderer.activate(
      header: Self.assHeader,
      events: [
        ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,A", start: 0, end: 1),
        ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,B", start: 10, end: 20),
        ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,C", start: 30, end: 40),
      ])
    // 正常播到 4000 秒，快照仍是这三条。
    _ = renderer.render(at: 4000, force: true)
    renderer.consume([
      ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,A", start: 0, end: 1),
      ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,B", start: 10, end: 20),
      ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,C", start: 30, end: 40),
    ])
    let generation = renderer.invalidationGeneration

    // 跳回开头：快照整批换成开头附近的事件，B、C 都不在画面上，不能当修正处理。
    _ = renderer.render(at: 0.5, force: true)
    renderer.consume([ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,A", start: 0, end: 1)])
    XCTAssertEqual(renderer.appendedChunkCount, 3, "历史事件保留，不逐条清理")
    XCTAssertEqual(renderer.invalidationGeneration, generation, "向后跳转不重建")
    guard case .image = renderer.render(at: 0.5, force: true) else {
      return XCTFail("开头的事件照常显示")
    }
  }

  @MainActor
  func testEmbeddedFontsAreExtractedOnlyOncePerScriptAcrossTrackRebuilds() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    renderer.setGeometry(
      frameSize: CGSize(width: 384, height: 216), storageSize: CGSize(width: 384, height: 216),
      pixelAspect: 1, scale: 1)
    // 故意用两个同名等长、可提取但打不开的字体。libass 在首次渲染新入库的字体时逐一报告，
    // 因而能从原生回调判断是否漏提取或重复入库，不依赖渲染器内部的去重记录。
    let header = Self.assHeader + "\n[Fonts]\nfontname: subset.ttf\n"
    let first = header + "!!!!\n"
    let second = header + "!!!#\n"
    let line = ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,Hello", start: 0, end: 3)
    var count = 0
    withUnsafeMutablePointer(to: &count) { observed in
      ass_set_message_cb(renderer.libraryForTesting, { _, format, _, context in
        if let format, let context, String(cString: format).hasPrefix("Error opening memory font") {
          context.assumingMemoryBound(to: Int.self).pointee += 1
        }
      }, observed)
      defer { ass_set_message_cb(renderer.libraryForTesting, { _, _, _, _ in }, nil) }
      for (script, expected) in [(first, 1), (first, 1), (second, 2), (first, 2)] {
        renderer.activate(header: script, events: [line])
        renderer.consume([ASSSubtitleEvent(text: line.text, start: 0, end: 4)])
        guard case .image = renderer.render(at: 3.5, force: true) else {
          return XCTFail("复用字体仍应重建样式和事件")
        }
        XCTAssertEqual(observed.pointee, expected)
        renderer.deactivate()
      }
    }
  }

  /// 注入一份真实的系统字体附件后再渲染：验证 `ass_add_font` → 重新 `ass_set_fonts` 的注入路径
  /// 不影响后续排版。系统字体路径只在模拟器可读，读不到时跳过。
  @MainActor
  func testFontInjectionKeepsRendering() throws {
    let fontData = try Self.systemFontData()
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    renderer.setFonts([ASSSubtitleFont(name: "Injected.ttc", data: fontData)])
    renderer.setGeometry(
      frameSize: CGSize(width: 384, height: 216), storageSize: CGSize(width: 384, height: 216),
      pixelAspect: 1, scale: 1)
    renderer.activate(
      header: Self.assHeader,
      events: [ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,Hello", start: 1, end: 3)])
    guard case .image = renderer.render(at: 2, force: true) else {
      return XCTFail("注入字体后仍应渲染出字幕")
    }
  }

  /// 字体在句子中途到达时不能改当前这句：等这句结束再应用，句子中途字形不能突然变化。
  @MainActor
  func testLateFontsWaitForTheNextCue() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    renderer.setGeometry(
      frameSize: CGSize(width: 384, height: 216), storageSize: CGSize(width: 384, height: 216),
      pixelAspect: 1, scale: 1)
    renderer.activate(
      header: Self.assHeader,
      events: [
        ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,Hello", start: 1, end: 3),
        ASSSubtitleEvent(text: "1,0,Default,,0,0,0,,World", start: 4, end: 6),
      ])
    guard case .image = renderer.render(at: 2, force: true) else {
      return XCTFail("播放时间内应有一帧字幕")
    }
    let generation = renderer.invalidationGeneration
    renderer.setFonts([ASSSubtitleFont(name: "Injected.ttc", data: try Self.systemFontData())])
    XCTAssertEqual(renderer.invalidationGeneration, generation, "句子中途不能换字体")
    guard case .unchanged = renderer.render(at: 2.5) else {
      return XCTFail("字体晚到时当前这句要保持原样")
    }

    guard case .cleared = renderer.render(at: 3.1) else {
      return XCTFail("这句结束后才换字体，空档里应清空画面")
    }
    XCTAssertNotEqual(renderer.invalidationGeneration, generation, "换句时应用新字体")
    guard case .image = renderer.render(at: 4.5) else {
      return XCTFail("下一句要用新字体画出来")
    }
  }

  /// 边界按毫秒比：2.9996 秒取整就是 3000 毫秒，libass 这一刻已经画出 3 秒开始的下一句，
  /// 字体必须当场应用，不能拖到下一帧。
  @MainActor
  func testLateFontsApplyOnTheSameMillisecondBoundary() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    renderer.setGeometry(
      frameSize: CGSize(width: 384, height: 216), storageSize: CGSize(width: 384, height: 216),
      pixelAspect: 1, scale: 1)
    renderer.activate(
      header: Self.assHeader,
      events: [
        ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,Hello", start: 1, end: 3),
        ASSSubtitleEvent(text: "1,0,Default,,0,0,0,,World", start: 3, end: 5),
      ])
    guard case .image = renderer.render(at: 2, force: true) else {
      return XCTFail("播放时间内应有一帧字幕")
    }
    let generation = renderer.invalidationGeneration
    renderer.setFonts([ASSSubtitleFont(name: "Injected.ttc", data: try Self.systemFontData())])
    XCTAssertEqual(renderer.invalidationGeneration, generation, "句子中途不能换字体")

    guard case .image = renderer.render(at: 2.9996) else {
      return XCTFail("这一刻已经画出下一句，应带新字体出图")
    }
    XCTAssertNotEqual(renderer.invalidationGeneration, generation, "毫秒边界上就要应用，不能等下一帧")
  }

  /// 水印、长特效这类事件能横跨整部片：晚到的字体不能一直等它，到上限就换。
  @MainActor
  func testLateFontsStopWaitingAtTheDelayLimit() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    renderer.setGeometry(
      frameSize: CGSize(width: 384, height: 216), storageSize: CGSize(width: 384, height: 216),
      pixelAspect: 1, scale: 1)
    renderer.activate(
      header: Self.assHeader,
      events: [
        ASSSubtitleEvent(text: #"0,0,Default,,0,0,0,,{\pos(192,108)}水印"#, start: 0, end: 1800)
      ])
    guard case .image = renderer.render(at: 5, force: true) else {
      return XCTFail("长事件应先画出来")
    }
    let generation = renderer.invalidationGeneration
    renderer.setFonts([ASSSubtitleFont(name: "Injected.ttc", data: try Self.systemFontData())])
    XCTAssertEqual(renderer.invalidationGeneration, generation, "字体到达时先在当前事件里等")

    guard case .unchanged = renderer.render(at: 6) else {
      return XCTFail("上限之内画面保持原样")
    }
    guard case .unchanged = renderer.render(at: 7) else {
      return XCTFail("上限之内画面保持原样")
    }
    XCTAssertEqual(renderer.invalidationGeneration, generation, "上限之内不换字体")
    _ = renderer.render(at: 8, force: true)
    XCTAssertNotEqual(renderer.invalidationGeneration, generation, "到上限就必须换字体")
  }

  /// 上一帧还没把事件画出来时，屏幕上没有这句，字体直接应用，不进延后分支。
  @MainActor
  func testFontsArrivingBeforeTheFrameIsDrawnApplyImmediately() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    renderer.setGeometry(
      frameSize: CGSize(width: 384, height: 216), storageSize: CGSize(width: 384, height: 216),
      pixelAspect: 1, scale: 1)
    renderer.activate(
      header: Self.assHeader,
      events: [ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,Hello", start: 1, end: 3)])
    // 一帧都还没渲染：lastFrameHasImage 是 false，不能因为 chunks 里有这句就延后。
    let generation = renderer.invalidationGeneration
    renderer.setFonts([ASSSubtitleFont(name: "Injected.ttc", data: try Self.systemFontData())])
    XCTAssertNotEqual(renderer.invalidationGeneration, generation, "画面上没有字幕时字体直接应用")
  }

  /// 字体到达后才上屏的重叠事件（标语、水印）不能在原定边界被换字体：边界顺延到它结束。
  @MainActor
  func testOverlappingCueAfterFontArrivalDefersTheBoundary() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    renderer.setGeometry(
      frameSize: CGSize(width: 384, height: 216), storageSize: CGSize(width: 384, height: 216),
      pixelAspect: 1, scale: 1)
    renderer.activate(
      header: Self.assHeader,
      events: [
        ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,Hello", start: 1, end: 3),
        ASSSubtitleEvent(text: "1,0,Default,,0,0,0,,Sign", start: 2.5, end: 5.5),
      ])
    guard case .image = renderer.render(at: 2, force: true) else {
      return XCTFail("播放时间内应有一帧字幕")
    }
    let generation = renderer.invalidationGeneration
    renderer.setFonts([ASSSubtitleFont(name: "Injected.ttc", data: try Self.systemFontData())])
    XCTAssertEqual(renderer.invalidationGeneration, generation, "句子中途不能换字体")

    // 到 3 秒时 Hello 结束，但 Sign 还在显示，边界要顺延到它结束。
    _ = renderer.render(at: 2.5)
    _ = renderer.render(at: 3.1)
    XCTAssertEqual(renderer.invalidationGeneration, generation, "重叠事件还在显示，不能换字体")

    _ = renderer.render(at: 3.9)
    _ = renderer.render(at: 4.8)
    _ = renderer.render(at: 5.6)
    XCTAssertNotEqual(renderer.invalidationGeneration, generation, "重叠事件结束后才应用新字体")
  }

  /// 字体在空档里到达时没有「当前这句」要保护，直接应用。
  @MainActor
  func testFontsArrivingInAGapApplyImmediately() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    renderer.setGeometry(
      frameSize: CGSize(width: 384, height: 216), storageSize: CGSize(width: 384, height: 216),
      pixelAspect: 1, scale: 1)
    renderer.activate(
      header: Self.assHeader,
      events: [ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,Hello", start: 1, end: 2)])
    guard case .image = renderer.render(at: 1.5, force: true) else {
      return XCTFail("播放时间内应有一帧字幕")
    }
    guard case .cleared = renderer.render(at: 3, force: true) else {
      return XCTFail("这句结束后应清空画面")
    }
    let generation = renderer.invalidationGeneration
    renderer.setFonts([ASSSubtitleFont(name: "Injected.ttc", data: try Self.systemFontData())])
    XCTAssertNotEqual(renderer.invalidationGeneration, generation, "没有在画的时候直接应用字体")
  }

  /// 负起始时间要保留原值：截到 0 会把「-1 秒到 1 秒」拖成「0 秒到 2 秒」。
  @MainActor
  func testNegativeStartKeepsTheAuthoredEnd() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    let size = CGSize(width: 384, height: 216)
    renderer.setGeometry(frameSize: size, storageSize: size, pixelAspect: 1, scale: 1)
    renderer.activate(
      header: Self.assHeader,
      events: [ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,Hello", start: -1, end: 1)])

    guard case .image = renderer.render(at: 0.5, force: true) else {
      return XCTFail("负起始时间的字幕在 0.5 秒应显示")
    }
    guard case .cleared = renderer.render(at: 1.5, force: true) else {
      return XCTFail("原来到 1 秒结束的字幕不能在 1.5 秒还显示")
    }
  }

  /// 预读的未来字幕只应让 libass 检查一次，不应重新合成当前这张位图。
  @MainActor
  func testPreloadedFutureEventDoesNotRepaint() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    let size = CGSize(width: 384, height: 216)
    renderer.setGeometry(frameSize: size, storageSize: size, pixelAspect: 1, scale: 1)
    renderer.activate(
      header: Self.assHeader,
      events: [ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,now", start: 0, end: 4)])
    guard case .image = renderer.render(at: 2, force: true) else {
      return XCTFail("当前字幕应正常显示")
    }

    // 引擎发的是整份快照：预读的未来事件和当前这句一起送来。
    renderer.consume([
      ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,now", start: 0, end: 4),
      ASSSubtitleEvent(text: "1,0,Default,,0,0,0,,future", start: 30, end: 31),
    ])
    guard case .unchanged = renderer.render(at: 2) else {
      return XCTFail("预读未来字幕不应让当前画面重新合成")
    }
  }

  /// 换句恰好和预读同时发生时，libass 报告的换句不能被吞掉，否则屏上会停在上一句。
  @MainActor
  func testBoundaryChangeWithPreloadStillRepaints() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    let size = CGSize(width: 384, height: 216)
    renderer.setGeometry(frameSize: size, storageSize: size, pixelAspect: 1, scale: 1)
    renderer.activate(
      header: Self.assHeader,
      events: [
        ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,first", start: 0, end: 1),
        ASSSubtitleEvent(text: "1,0,Default,,0,0,0,,second", start: 1, end: 4),
      ])
    guard case .image = renderer.render(at: 0.9, force: true) else {
      return XCTFail("第一句应正常显示")
    }

    renderer.consume([
      ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,first", start: 0, end: 1),
      ASSSubtitleEvent(text: "1,0,Default,,0,0,0,,second", start: 1, end: 4),
      ASSSubtitleEvent(text: "2,0,Default,,0,0,0,,future", start: 30, end: 31),
    ])
    guard case .image = renderer.render(at: 1.0) else {
      return XCTFail("换句和预读同时发生时仍要重画")
    }
  }

  /// 新事件到达后立刻追加，不依赖整份脚本重读：暂停或跳转后迟到的字幕也要能显示。
  @MainActor
  func testConsumedEventAppearsWithoutReload() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    let size = CGSize(width: 384, height: 216)
    renderer.setGeometry(frameSize: size, storageSize: size, pixelAspect: 1, scale: 1)
    renderer.activate(header: Self.assHeader, events: [])
    guard case .cleared = renderer.render(at: 2, force: true) else {
      return XCTFail("还没有事件时应该没有画面")
    }

    renderer.consume([ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,Hello", start: 1, end: 3)])
    XCTAssertEqual(renderer.appendedChunkCount, 1)
    guard case .image = renderer.render(at: 2, force: true) else {
      return XCTFail("追加的事件要立刻显示出画面")
    }
  }

  /// 跳转后引擎会重发同一批事件，按内容去重不能重复追加。
  @MainActor
  func testDuplicateEventsAreIgnored() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    let size = CGSize(width: 384, height: 216)
    renderer.setGeometry(frameSize: size, storageSize: size, pixelAspect: 1, scale: 1)
    renderer.activate(header: Self.assHeader, events: [])
    let event = ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,Hello", start: 1, end: 3)
    renderer.consume([event])
    renderer.consume([event])
    XCTAssertEqual(renderer.appendedChunkCount, 1, "同一事件重发不能重复追加")
  }

  /// 刚追加过事件后马上跳转，落点只有半秒的短字幕也要出现（以前要等 1 秒节流，整句会错过）。
  @MainActor
  func testShortCueAfterSeekAppearsImmediately() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    let size = CGSize(width: 384, height: 216)
    renderer.setGeometry(frameSize: size, storageSize: size, pixelAspect: 1, scale: 1)
    renderer.activate(
      header: Self.assHeader,
      events: [ASSSubtitleEvent(text: "0,0,Default,,0,0,0,,first", start: 0, end: 0.4)])
    guard case .image = renderer.render(at: 0.2, force: true) else {
      return XCTFail("第一句应正常显示")
    }

    renderer.consume([ASSSubtitleEvent(text: "1,0,Default,,0,0,0,,short", start: 120, end: 120.5)])
    guard case .image = renderer.render(at: 120.1, force: true) else {
      return XCTFail("跳转后的短字幕要立刻出现")
    }
  }

  /// 系统苹方是新格式（HVF），libass 经 FreeType 取字形。读不了这份字体时中/我/文
  /// 会退化成同一个方框；这里要求三个字画出不同的位图。
  @MainActor
  func testSystemChineseFontRendersDistinctGlyphs() throws {
    let renderer = try XCTUnwrap(ASSPlaybackRenderer())
    let size = CGSize(width: 384, height: 216)
    renderer.setGeometry(frameSize: size, storageSize: size, pixelAspect: 1, scale: 1)

    var bitmaps: [Data] = []
    for (index, character) in ["中", "我", "文"].enumerated() {
      renderer.activate(
        header: Self.assHeader,
        events: [
          ASSSubtitleEvent(
            text: "0,0,Default,,0,0,0,,\(character)",
            start: Double(index), end: Double(index) + 1)
        ])
      guard case .image(let frame) = renderer.render(at: Double(index) + 0.5, force: true),
        let data = frame.image.dataProvider?.data as Data?
      else {
        return XCTFail("中文字幕没有渲染出画面：\(character)")
      }
      bitmaps.append(data)
    }

    XCTAssertEqual(Set(bitmaps).count, bitmaps.count, "中/我/文 应画出不同的字形，而不是同一个方框")
  }

  /// 用真实引擎播放一条只有外挂字幕的片源，等外挂被选上。
  @MainActor
  private static func playSidecar(content: String, hint: String) async -> AetherPlayer {
    let file = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString).appendingPathExtension(hint)
    let player = AetherPlayer()
    do {
      try content.write(to: file, atomically: true, encoding: .utf8)
      let video = try XCTUnwrap(
        Bundle(for: ASSSubtitleTests.self).url(forResource: "subtitle-selection", withExtension: "mkv"))
      player.load(
        PlaybackPayload(
          media: .url(video),
          externalSubtitles: [
            ExternalSubtitle(url: file, language: "zh", formatHint: hint, serverStreamIndex: 9)
          ]),
        startTime: 0, selection: TrackSelectionPolicy())
    } catch {
      XCTFail("准备外挂字幕失败：\(error)")
      return player
    }
    for _ in 0..<600 {
      if player.isPlaybackReady,
        player.selectedSubtitleTrackID == PlayerTrack.externalSubtitleID(at: 0),
        player.loadingSubtitleTrackID == nil
      {
        player.pause()
        try? await Task.sleep(for: .milliseconds(100))
        return player
      }
      try? await Task.sleep(for: .milliseconds(10))
    }
    XCTFail("外挂字幕没有在超时内选上")
    return player
  }

  /// 系统字体的实际文件地址在模拟器运行时与固定路径不同，通过 CoreText 取。
  private static func systemFontData() throws -> Data {
    let descriptor = CTFontDescriptorCreateWithNameAndSize("Helvetica" as CFString, 12)
    let fontURL = CTFontDescriptorCopyAttribute(descriptor, kCTFontURLAttribute) as? URL
    guard let fontURL, let fontData = try? Data(contentsOf: fontURL), !fontData.isEmpty else {
      throw XCTSkip("当前环境读不到系统字体文件")
    }
    return fontData
  }

  static let assHeader = """
    [Script Info]
    ScriptType: v4.00+
    PlayResX: 384
    PlayResY: 216

    [V4+ Styles]
    Format: Name, Fontname, Fontsize, PrimaryColour, SecondaryColour, OutlineColour, BackColour, Bold, Italic, Underline, StrikeOut, ScaleX, ScaleY, Spacing, Angle, BorderStyle, Outline, Shadow, Alignment, MarginL, MarginR, MarginV, Encoding
    Style: Default,PingFang SC,20,&H00FFFFFF,&H000000FF,&H00000000,&H00000000,0,0,0,0,100,100,0,0,1,1,0,2,10,10,10,1

    [Events]
    Format: Layer, Start, End, Style, Name, MarginL, MarginR, MarginV, Effect, Text
    """
}
