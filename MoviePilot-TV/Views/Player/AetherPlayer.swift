import AVFoundation
import AetherEngine
import Combine
import CoreMedia
import Foundation
import Observation
import SwiftUI
import UIKit
import os

// 播放会话和播放界面经 `AetherPlayer` 读写播放器，
// 引擎的类型在这里换成与引擎无关的值（`PlaybackFailure`、`PlayerTrack`、`SubtitleSnapshot`）。

// MARK: - 与引擎无关的值

private extension PlaybackTuning.Animation {
  nonisolated var lineArtMode: LineArtSettings.Mode? {
    switch self {
    case .off: nil
    case .restore: .restore
    case .soft: .restoreSoft
    case .denoise: .denoise
    case .upscaleOnly: .upscaleOnly
    }
  }
}

private extension PlaybackTuning.ModelSize {
  nonisolated var lineArtSize: LineArtSettings.Size {
    switch self {
    case .small: .small
    case .medium: .medium
    case .large: .large
    }
  }
}

extension DiscScanReport {
  nonisolated init(_ inventory: DiscPlaylistInventory) {
    stopReason = switch inventory.scanStop {
    case .fileLimit: "播放列表数量超限"
    case .byteLimit: "播放列表总大小超限"
    case .playItemLimit: "片段数量超限"
    case .unreadableRun: "连续读取失败"
    case .directoryIncomplete: "目录未读完"
    case .preferredPlaylistOnly: "只扫描了指定列表"
    case nil: nil
    }
    excluded = inventory.excluded.map { entry in
      let reason = switch entry.reason {
      case .tooShort: "时长不足 10 秒"
      case .repeatedClipDecoy: "大量重复片段"
      case .unreadable: "无法读取"
      case .unparsable: "格式无效"
      case .tooLarge: "列表文件过大"
      case .notScanned: "未完成扫描"
      }
      // 光盘清单来自片源，只展示标准的蓝光文件名。
      let name = entry.playlist.wholeMatch(of: /[0-9]{5}\.(?i:mpls)/) == nil ? "非标准列表名" : entry.playlist
      return Entry(name: name, reason: reason)
    }
  }
}

/// 标题编号由引擎提供，和服务器的片源编号、章节编号各自独立。
nonisolated struct PlayerDiscTitle: Identifiable, Hashable, Sendable {
  let id: Int
  let durationSeconds: Double

  /// 0 号是引擎认定的正片，其余按编号叫「标题 N」。
  var name: String {
    id == 0 ? "正片" : "标题 \(id + 1)"
  }

  /// 片长；引擎读不出时为 nil。
  var durationText: String? {
    guard durationSeconds.isFinite, durationSeconds > 0 else { return nil }
    return Duration.seconds(durationSeconds).formatted(.runtime)
  }
}

/// 播放失败。由引擎的 `PlaybackErrorInfo` 转来；给用户的提示按 `kind` 分类，见 `PlaybackFailureMessage`。
nonisolated struct PlaybackFailure: Equatable, Sendable {
  /// 引擎的失败类别（`PlaybackErrorKind.rawValue`，引擎承诺取值不变）；引擎没给类别时为 nil。
  var kind: String?
  var underlyingDomain: String?
  var underlyingCode: Int?
  /// 解封装失败时 FFmpeg 的原始错误码（负数）。
  var ffmpegErrorCode: Int?
  /// 引擎给的原文。一部分是引擎的英文句子，一部分是系统按设备语言翻译的 AVFoundation 错误，只写日志、不拿来分类。
  var message: String

  init(
    kind: String? = nil, underlyingDomain: String? = nil, underlyingCode: Int? = nil, ffmpegErrorCode: Int? = nil,
    message: String
  ) {
    self.kind = kind
    self.underlyingDomain = underlyingDomain
    self.underlyingCode = underlyingCode
    self.ffmpegErrorCode = ffmpegErrorCode
    self.message = message
  }
}

/// 仅向界面和日志交付固定文案，网络错误的原文可能包含签名地址。
nonisolated enum SubtitleLoadFailure: Error, Equatable, Sendable {
  case tooLarge, timeout, denied, invalid, storage, unavailable

  init(_ error: Error) {
    switch error {
    case APIError.unauthorized, APIError.credentialsRejected, APIError.credentialsUnavailable,
      APIError.authenticationChallenge, APIError.confirmedForbidden, APIError.httpStatus(401, _, _),
      APIError.httpStatus(403, _, _):
      self = .denied
    case let recovery as AuthenticationRecoveryFailure: self.init(recovery.underlying)
    case APIError.networkError(let cause): self.init(cause)
    case APIError.httpStatus(408, _, _), APIError.httpStatus(504, _, _): self = .timeout
    case let url as URLError:
      switch url.code {
      case .dataLengthExceedsMaximum: self = .tooLarge
      case .timedOut: self = .timeout
      case .cannotDecodeContentData, .zeroByteResource: self = .invalid
      case .cannotCreateFile, .cannotWriteToFile: self = .storage
      default: self = .unavailable
      }
    case is CocoaError: self = .storage
    default: self = .unavailable
    }
  }

  var message: String {
    switch self {
    case .tooLarge: "字幕文件过大，请选择其他字幕。"
    case .timeout: "字幕下载超时，请在「字幕」菜单中重试。"
    case .denied: "无法访问字幕，请检查登录状态和权限。"
    case .invalid: "字幕为空或无法解码，请重试或选择其他字幕。"
    case .storage: "无法保存字幕，请检查设备可用空间。"
    case .unavailable: L10n.subtitleLoadFailed
    }
  }
}

nonisolated struct SubtitleFailureNotice: Equatable {
  let id = UUID()
  let reason: SubtitleLoadFailure
}

/// 一条音轨或字幕轨。
nonisolated struct PlayerTrack: Equatable, Identifiable, Sendable {
  /// 引擎的轨道编号（文件里的流序号），选轨时交回引擎。
  let id: Int
  /// 片源写的轨道标题；没写时为 nil。
  let title: String?
  let language: String?
  /// libavcodec 的解码器名，如 `aac`、`subrip`、`pgssub`。
  let codec: String
  let isDefault: Bool
  let isForced: Bool
  let isExternal: Bool
  let isHearingImpaired: Bool
  let isCommentary: Bool
  let isVisualImpaired: Bool
  let channels: Int?
  /// ASS / SSA 轨的脚本头（`[Script Info]` + `[V4+ Styles]`），只有内嵌轨有；其他轨为 nil。
  let assHeader: String?
  let isNativelyRenderedSubtitle: Bool

  init(
    id: Int, title: String? = nil, language: String? = nil, codec: String, isDefault: Bool = false,
    isForced: Bool = false, isExternal: Bool = false, isHearingImpaired: Bool = false,
    isCommentary: Bool = false, isVisualImpaired: Bool = false, channels: Int? = nil,
    assHeader: String? = nil, isNativelyRenderedSubtitle: Bool = false
  ) {
    self.id = id
    self.title = title
    self.language = language
    self.codec = codec
    self.isDefault = isDefault
    self.isForced = isForced
    self.isExternal = isExternal
    self.isHearingImpaired = isHearingImpaired
    self.isCommentary = isCommentary
    self.isVisualImpaired = isVisualImpaired
    self.channels = channels.flatMap { $0 > 0 ? $0 : nil }
    self.assHeader = assHeader
    self.isNativelyRenderedSubtitle = isNativelyRenderedSubtitle
  }

  /// 引擎给轨道的名字：片源写了标题就是标题，没写时是它自己拼的「ENG (subrip)」「Track 3 (subrip)」。
  /// 外挂轨没标题时引擎还会用「External 1」或本地化语言名顶上；只有外挂轨要过滤这些默认名，
  /// 内嵌轨的标题是片源真写的，哪怕恰好是「简体中文」也不能丢。
  static func title(fromEngineName name: String, language: String?, codec: String, isExternal: Bool) -> String? {
    let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { return nil }
    if let language, name == "\(language.uppercased()) (\(codec))" { return nil }
    let generated = "^Track \\d+ \\(" + NSRegularExpression.escapedPattern(for: codec) + "\\)$"
    if name.range(of: generated, options: .regularExpression) != nil { return nil }
    if isExternal {
      if let language, name == Locale.current.localizedString(forIdentifier: language) { return nil }
      if name.range(of: #"^External \d+$"#, options: .regularExpression) != nil { return nil }
    }
    return name
  }
}

/// 此刻该显示的字幕。引擎把 SRT、ASS 等文字字幕和 PGS 等图片字幕都交给应用绘制。
nonisolated struct SubtitleSnapshot: Equatable {
  struct TextCue: Equatable, Identifiable {
    let id: Int
    let spans: [SubtitleSpan]
    /// ASS 小键盘对齐（1 左下 … 9 右上）；nil 时放在画面底部居中。
    let alignment: Int?
    /// ASS `\pos` 给的锚点，按画面归一化（y 从上往下）；nil 时按对齐放。
    let position: CGPoint?

    var text: String { spans.map(\.text).joined() }
  }

  struct ImageCue: Equatable, Identifiable {
    let id: Int
    let image: CGImage
    /// 在画面里的位置，按画面宽高归一化。
    let frame: CGRect
    /// 引擎读出的图片字幕文字（读屏和系统字幕上报用）；nil 表示没开识别或还没读出来。
    let recognizedText: String?
    /// 这一张图是片源标的强制字幕（画外音、外语对白上的标注）。只对图片字幕有意义，文字字幕恒为 false。
    let isForced: Bool

    init(id: Int, image: CGImage, frame: CGRect, recognizedText: String?, isForced: Bool = false) {
      self.id = id
      self.image = image
      self.frame = frame
      self.recognizedText = recognizedText
      self.isForced = isForced
    }

    static func == (lhs: ImageCue, rhs: ImageCue) -> Bool {
      lhs.id == rhs.id && lhs.frame == rhs.frame && lhs.recognizedText == rhs.recognizedText
        && lhs.isForced == rhs.isForced
    }
  }

  var texts: [TextCue] = []
  var images: [ImageCue] = []

  var isEmpty: Bool { texts.isEmpty && images.isEmpty }
  /// 此刻能读出来的字幕文字：文字字幕全文，加上图片字幕的识别文字；空白串不算可读内容。
  var captionTexts: [String] {
    (texts.map(\.text) + images.compactMap(\.recognizedText))
      .compactMap { $0.nilIfBlank }
  }

  /// 读屏和系统字幕上报用的全文。
  var text: String { captionTexts.joined(separator: "\n") }
}

/// 一段同样式的字幕文字。
nonisolated struct SubtitleSpan: Equatable, Sendable {
  struct Color: Equatable, Sendable {
    let red: UInt8
    let green: UInt8
    let blue: UInt8
  }

  var text: String
  var color: Color? = nil
  var isBold = false
  var isItalic = false
  var isUnderlined = false
  var isStruckThrough = false
}

// MARK: - 播放器

/// 一次全屏播放用的播放器：包着一个 AetherEngine（每个播放会话一个，会话结束时 `stop()`）。
/// 状态由引擎的发布值同步过来；播放会话和播放界面经 `observe` 收事件。状态、刷新和失败事件在下一轮主线程发出：
/// 引擎的发布值在赋值前通知，这时同步处理（比如播完就退出、停掉引擎）会重入引擎正在进行的赋值。
/// 「开始跳转」和「位置已确认」同步发出，处理方只记位置、不碰引擎，退出时读得到最后一次采样。
/// 事件带发生时所属载入的 `generation`，换条目后才处理到的上一条目的事件按它丢弃。
@MainActor
@Observable
final class AetherPlayer {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  enum Status: Equatable {
    case idle
    case loading
    case playing
    case paused
    case seeking
    case ended
    case failed
  }

  enum Event: Equatable {
    case statusChanged(Status)
    /// 只读事件，同步交给会话冻结当下的轨道。nil 是自动决策确认，非 nil 才来自用户操作。
    case tracksConfirmed(ManualTrackChoice?)
    /// 就绪、可跳转、缓冲、时长、首帧、显示模式切换或章节有变化（合并到下一轮主线程再发，那时引擎的值都已更新）。
    case updated
    /// 播放失败。载入期间的失败在载入返回时报，之后的失败在状态变成出错时报，每次载入只报一次。
    case failed(PlaybackFailure)
    /// 包含引擎接到的系统拖动和应用内跳转。
    case seekStarted
    /// 暂停时落点之后不一定马上有时钟采样。供故障恢复与手动片段操作使用，不计入连续观看时间。
    case seekLanded(Double)
    /// 已出画面且未处于跳转中的位置。同步交给进度上报，退出时可以读到最后一次采样。
    case positionConfirmed(Double, isPlaying: Bool)
  }

  /// 播放器跟随的引擎发布值：状态、会话就绪、片长、首帧、跳转、解码方式、文件里的章节、缓冲百分比和字幕。
  /// 平时取自引擎；
  /// 测试换成自己的 `@Published` 替身（同样在赋值前发出新值），经同一套订阅进入播放器。
  struct EngineSignals {
    var state: AnyPublisher<PlaybackState, Never>
    var startupProgress: AnyPublisher<StartupProgress?, Never>
    var playbackPhase: AnyPublisher<PlaybackPhase, Never>
    var softwarePathEscalations: AnyPublisher<SoftwarePathEscalationEvent, Never>
    var attachmentReadState: AnyPublisher<AttachmentReadState, Never>
    var sourceAuthorizationRefused: AnyPublisher<Int, Never>?
    var isSessionReady: AnyPublisher<Bool, Never>
    var duration: AnyPublisher<Double, Never>
    var hasFirstFrame: AnyPublisher<Bool, Never>
    var isSeeking: AnyPublisher<Bool, Never>
    var videoRoute: AnyPublisher<VideoRoute, Never>
    var maxSupportedRate: AnyPublisher<Float, Never>
    var playbackRate: AnyPublisher<Float, Never>
    var upscale: AnyPublisher<Upscale, Never>
    var activeAudioTrackIndex: AnyPublisher<Int?, Never>
    /// 引擎的 `mediaChapters`，逐条经 `AetherPlayer.fileChapter` 换好。
    var mediaChapters: AnyPublisher<[ServerChapter], Never>
    var discChapters: AnyPublisher<[ServerChapter], Never>
    var discScan: AnyPublisher<DiscScanReport?, Never>
    var discTitles: AnyPublisher<[PlayerDiscTitle], Never>
    var selectedDiscTitleID: AnyPublisher<Int?, Never>
    /// 缓冲百分比。缓冲中 `isBuffering` 和时钟都不变，控制条的圆环只靠这个发布值刷新。
    var rebufferProgress: AnyPublisher<RebufferProgress?, Never>
    /// 字幕轨道表、原始 cue、外挂 ASS 脚本头、内嵌字体和当前激活轨。
    var subtitleTracks: AnyPublisher<[TrackInfo], Never>
    var subtitleCues: AnyPublisher<[SubtitleCue], Never>
    var sidecarASSHeader: AnyPublisher<String?, Never>
    var fontAttachments: AnyPublisher<[FontAttachment], Never>
    var activeSubtitleTrackIndex: AnyPublisher<Int?, Never>?

    init(
      state: AnyPublisher<PlaybackState, Never>, isSessionReady: AnyPublisher<Bool, Never>,
      startupProgress: AnyPublisher<StartupProgress?, Never>,
      playbackPhase: AnyPublisher<PlaybackPhase, Never>,
      softwarePathEscalations: AnyPublisher<SoftwarePathEscalationEvent, Never>,
      attachmentReadState: AnyPublisher<AttachmentReadState, Never>,
      duration: AnyPublisher<Double, Never>, hasFirstFrame: AnyPublisher<Bool, Never>,
      isSeeking: AnyPublisher<Bool, Never>, videoRoute: AnyPublisher<VideoRoute, Never>,
      maxSupportedRate: AnyPublisher<Float, Never>, playbackRate: AnyPublisher<Float, Never>,
      upscale: AnyPublisher<Upscale, Never>,
      activeAudioTrackIndex: AnyPublisher<Int?, Never>,
      mediaChapters: AnyPublisher<[ServerChapter], Never>,
      discChapters: AnyPublisher<[ServerChapter], Never>, discTitles: AnyPublisher<[PlayerDiscTitle], Never>,
      discScan: AnyPublisher<DiscScanReport?, Never>,
      selectedDiscTitleID: AnyPublisher<Int?, Never>, rebufferProgress: AnyPublisher<RebufferProgress?, Never>,
      subtitleTracks: AnyPublisher<[TrackInfo], Never>, subtitleCues: AnyPublisher<[SubtitleCue], Never>,
      sidecarASSHeader: AnyPublisher<String?, Never>, fontAttachments: AnyPublisher<[FontAttachment], Never>,
      activeSubtitleTrackIndex: AnyPublisher<Int?, Never>
    ) {
      self.state = state
      self.isSessionReady = isSessionReady
      self.startupProgress = startupProgress
      self.playbackPhase = playbackPhase
      self.softwarePathEscalations = softwarePathEscalations
      self.attachmentReadState = attachmentReadState
      self.duration = duration
      self.hasFirstFrame = hasFirstFrame
      self.isSeeking = isSeeking
      self.videoRoute = videoRoute
      self.maxSupportedRate = maxSupportedRate
      self.playbackRate = playbackRate
      self.upscale = upscale
      self.activeAudioTrackIndex = activeAudioTrackIndex
      self.mediaChapters = mediaChapters
      self.discChapters = discChapters
      self.discTitles = discTitles
      self.discScan = discScan
      self.selectedDiscTitleID = selectedDiscTitleID
      self.rebufferProgress = rebufferProgress
      self.subtitleTracks = subtitleTracks
      self.subtitleCues = subtitleCues
      self.sidecarASSHeader = sidecarASSHeader
      self.fontAttachments = fontAttachments
      self.activeSubtitleTrackIndex = activeSubtitleTrackIndex
    }

    init(_ engine: AetherEngine) {
      // 引擎的章节类型与 Swiftfin 的 `ChapterInfo` 同名，引擎模块又与引擎类同名，写不出它的类型，就地换掉。
      self.init(
        state: engine.$state.eraseToAnyPublisher(), isSessionReady: engine.$isSessionReady.eraseToAnyPublisher(),
        startupProgress: engine.$startupProgress.eraseToAnyPublisher(),
        playbackPhase: engine.$playbackPhase.eraseToAnyPublisher(),
        softwarePathEscalations: engine.softwarePathEscalations.eraseToAnyPublisher(),
        attachmentReadState: engine.$attachmentReadState.eraseToAnyPublisher(),
        duration: engine.$duration.eraseToAnyPublisher(),
        hasFirstFrame: engine.$hasFirstFrameReadyForDisplay.eraseToAnyPublisher(),
        isSeeking: engine.$isSeeking.eraseToAnyPublisher(), videoRoute: engine.$videoRoute.eraseToAnyPublisher(),
        maxSupportedRate: engine.$maxSupportedRate.eraseToAnyPublisher(),
        playbackRate: engine.$playbackRate.eraseToAnyPublisher(),
        upscale: engine.$activeUpscale.map { status in
          Upscale(lineArt: status?.lineArt, disabled: status?.disabledReason != nil, degraded: status?.degraded == true)
        }.eraseToAnyPublisher(),
        activeAudioTrackIndex: engine.$activeAudioTrackIndex.eraseToAnyPublisher(),
        mediaChapters: engine.$mediaChapters
          .map { $0.map { AetherPlayer.fileChapter(name: $0.name, startSeconds: $0.startSeconds) } }
          .eraseToAnyPublisher(),
        discChapters: engine.$discChapters
          .map { $0.map { ServerChapter(name: $0.name, startSeconds: $0.startSeconds, discChapterID: $0.id) } }
          .eraseToAnyPublisher(),
        discTitles: engine.$discTitles
          .map { $0.map { PlayerDiscTitle(id: $0.id, durationSeconds: $0.durationSeconds) } }
          .eraseToAnyPublisher(),
        discScan: engine.$discPlaylistInventory.map { $0.map(DiscScanReport.init) }.eraseToAnyPublisher(),
        selectedDiscTitleID: engine.$selectedDiscTitle.map { $0?.id }.eraseToAnyPublisher(),
        rebufferProgress: engine.$rebufferProgress.eraseToAnyPublisher(),
        subtitleTracks: engine.$subtitleTracks.eraseToAnyPublisher(),
        subtitleCues: engine.$subtitleCues.eraseToAnyPublisher(),
        sidecarASSHeader: engine.$sidecarASSHeader.eraseToAnyPublisher(),
        fontAttachments: engine.$fontAttachments.eraseToAnyPublisher(),
        activeSubtitleTrackIndex: engine.$activeSubtitleTrackIndex.eraseToAnyPublisher())
    }
  }

  /// 引擎给的一条文件章节。没写名字的章节引擎给空字符串，`ServerChapter` 把它当作没有名字（界面按位置命名）。
  nonisolated static func fileChapter(name: String, startSeconds: Double) -> ServerChapter {
    ServerChapter(name: name, startSeconds: startSeconds)
  }

  /// 字幕偏移能调到的最大幅度（秒），与播放界面的调节范围一致。
  static let subtitleOffsetLimit: Double = 5
  /// 音频偏移能调到的最大幅度（秒）：引擎把音频延迟限制在 ±2 秒。
  static let audioOffsetLimit: Double = 2

  /// 跳过附件后无法在切换样式时补读。直连地址与流表须指向同一份本地 MKV，且每条字幕都不依赖字体。
  /// MoviePilot 的版本编号不能排除远端 STRM，中转也可能回退到条目路径。
  private static func canSkipSubtitleFonts(_ source: ServerMediaSource?, payload: PlaybackPayload) -> Bool {
    guard let source, case .url(_, let verifiedID?) = payload.media, verifiedID == source.id,
      !source.isRemote, !source.droppedMediaStreams, source.container?.lowercased() == "mkv",
      payload.discTitle == nil, payload.externalSubtitles.isEmpty,
      source.streams.contains(where: { $0.type == "video" }),
      source.streams.contains(where: { $0.type == "audio" }),
      source.streams.allSatisfy({ !$0.isExternal && ["video", "audio", "subtitle", "attachment"].contains($0.type ?? "") }),
      source.streams.compactMap(\.index).sorted() == Array(source.streams.indices)
    else { return false }
    let subtitles = source.tracks.filter { $0.kind == .subtitle }
    let indices = source.streams.filter { $0.type == "subtitle" }.compactMap(\.index)
    guard !indices.isEmpty, subtitles.count == indices.count,
      subtitles.compactMap(\.serverStreamIndex).sorted() == indices.sorted() else { return false }
    return subtitles.allSatisfy {
      guard !$0.isExternal, let codec = $0.codec else { return false }
      return ["srt", "vtt", "pgs", "dvd", "dvb", "xsub"].contains(TrackFeatures.codec(codec))
    }
  }

  /// 一次载入的选项。抽成生产方法，测试直接断言最终传给引擎的值，而不是只测一句布尔判断。
  /// `recognizesBitmapSubtitleText`：让引擎把 PGS 等图片字幕识别成文字，供读屏和系统字幕上报使用；
  /// 由调用方按读屏状态决定，识别在本机跑，不开读屏时不付这份开销。
  /// `upscaleSupported`：本机有没有引擎的放大阶段，生产用 `UpscaleAvailability.isSupported`，测试注入用。
  static func makeLoadOptions(
    payload: PlaybackPayload, preferences: LoadPreferences,
    matchContentEnabled: Bool,
    source: ServerMediaSource? = nil,
    usesEmbeddedSubtitleStyle: Bool = false,
    recognizesBitmapSubtitleText: Bool = false,
    upscaleSupported: Bool = UpscaleAvailability.isSupported,
    losslessAudioPreference: Bool = PlaybackPreferences.losslessSurroundAudio,
    tuning: PlaybackTuning = .read()
  ) -> LoadOptions {
    var options = LoadOptions()
    options.httpHeaders = payload.headers
    options.externalSubtitles = payload.externalSubtitles.filter { $0.delivery == .engine }.map { subtitle in
      ExternalSubtitleTrack(
        url: subtitle.url, name: subtitle.title, language: subtitle.language, isForced: subtitle.isForced,
        isHearingImpaired: subtitle.isHearingImpaired, isDefault: subtitle.isDefault,
        httpHeaders: subtitle.headers, formatHint: subtitle.formatHint)
    }
    options.preferredAudioLanguages = preferences.audioLanguages
    // 动态注册外挂时由 TV 应用已确认的选择，防止引擎在登记过程中自动改轨。
    options.preferredSubtitleLanguages = payload.externalSubtitles.contains { $0.delivery != .engine }
      ? [] : preferences.subtitleLanguages
    // 样式随时可切换。原始事件只影响 ASS/SSA，字体默认等首帧后缓冲充足再读。
    options.preserveASSMarkup = true
    options.skipsContainerAttachments = payload.trialLength != nil || canSkipSubtitleFonts(source, payload: payload)
    options.readsContainerAttachmentsAtFirstFrame = usesEmbeddedSubtitleStyle && !options.skipsContainerAttachments
    #if DEBUG || TESTING
      options.nativeVideoFrameDiagnostics = UserDefaults.standard.bool(forKey: PlaybackPreferences.nativeVideoFrameDiagnosticsKey)
    #endif
    // 只在用户拖动时从缓存取帧，避免空闲时另开一路读取。
    options.generatesBackgroundScrubPreviews = false
    options.matchContentEnabled = matchContentEnabled
    options.convertsHDR10PlusToDolbyVision = tuning.convertsHDR10PlusToDolbyVision
    // 编入 DolbyVisionFelCurves 后引擎默认启用，应用仍由用户选择。
    options.foldsDolbyVisionFEL = tuning.foldsDolbyVisionFEL
    options.nativeVideoFrameRecovery = tuning.nativeVideoFrameRecovery
    options.recognizesBitmapSubtitleText = recognizesBitmapSubtitleText
    // 当前设备用不了时不传：存量偏好可能是 true，而引擎在这样的平台上仍会把它算成「要放大」并切到软件解码。
    let upscaling = UpscaleAvailability.resolved(preference: tuning.upscaling, isSupported: upscaleSupported)
    // 分辨率和缩放算法由引擎按实际画面判断，也覆盖播放中分辨率变化的情况。
    options.upscalesFullHDVideo = upscaling
    options.upscalesLowResolutionVideo = upscaling
    if upscaling, let mode = tuning.animeMode.lineArtMode {
      options.upscaleScaler = .lineArt
      options.lineArt = LineArtSettings(mode: mode, size: tuning.modelSize.lineArtSize)
    } else if upscaling {
      options.ewaLanczos = EWALanczosSettings()
    }
    options.upscaleYieldsToAtmos = upscaling && tuning.preferAtmos
    if payload.url != nil, payload.isNetworkSource {
      if payload.firstByteTimeout != nil || payload.sizeProbeTimeout != nil {
        let defaults = options.sourceOpenPolicy
        options.sourceOpenPolicy = .init(
          firstByteTimeout: payload.firstByteTimeout ?? defaults.firstByteTimeout,
          sizeProbeTimeout: payload.sizeProbeTimeout ?? defaults.sizeProbeTimeout)
      }
      options.boundsResumedHeadFetch = tuning.fastStart
      options.vodStartsPromptly = tuning.fastStart
      if payload.supportsNetworkReadAhead {
        options.forwardBufferSegments = tuning.readAhead.forwardBufferSegments
      }
      options.sharesSourceBytes = true
      options.sourceByteStoreMemoryBytes = 32 << 20
    }
    // 目录输入不走引擎 HTTP 取头，转为本地 VOD 后仍可采用快速起播策略。
    if payload.disc != nil {
      options.vodStartsPromptly = tuning.fastStart
      options.forwardBufferSegments = tuning.readAhead.forwardBufferSegments
    }
    options.audioBridgeMode = losslessAudioPreference ? .lossless : .surroundCompat
    return options
  }

  /// 字幕：引擎交来的字幕按播放时间筛出此刻要显示的。
  let subtitles = SubtitlePresentation()

  // 轨道表和当前音轨不随 `begin` 清零：引擎在载入开头就会清掉；建映射、核对音轨和上报都在载入返回之后，
  // 界面换轨要等 `isPlaybackReady`，读不到上一条目的。单独放也免得它们一变，读字幕状态的界面跟着刷新。
  private(set) var audioTracks: [PlayerTrack] = []
  private(set) var subtitleTracks: [PlayerTrack] = []
  private(set) var selectedAudioTrackID: Int?
  /// 画面显示的尺寸（已按像素宽高比换算）；还没读到时为零。
  private(set) var videoSize: CGSize = .zero
  @ObservationIgnored private(set) var status: Status = .idle
  /// 当前是否正在播放。`status` 不参与观察，播放界面用它决定是否停掉逐帧字幕刷新。
  private(set) var isPlaying = false

  /// 首次显示自带样式时创建，切回系统样式后保留已注册的字体，换条目时释放。
  private(set) var assRenderer: ASSPlaybackRenderer?
  /// 当前字幕是否交给 libass 绘制；播放界面据此在两种字幕层之间切换。
  private(set) var isRenderingASSSubtitle = false
  /// 视频存储尺寸和像素宽高比，libass 排版要用。
  private(set) var videoStorageSize: CGSize = .zero
  private(set) var videoPixelAspect: CGFloat = 1
  private(set) var subtitleStyle = SubtitleStylePreference()
  @ObservationIgnored private var latestSubtitleCues: [SubtitleCue] = []
  /// 引擎是否给应用投递过非空字幕。远程 HLS 注入成功时由 AVPlayer 画、不会投递，注入失败回退到
  /// 应用绘制才投递；播放界面靠它决定样式菜单要不要出现，所以要可观察。
  private(set) var hasOverlaySubtitleDelivery = false
  private var sidecarASSHeader: String?
  @ObservationIgnored private var activeASSTrackID: Int?
  @ObservationIgnored private var activeASSHeader: String?
  @ObservationIgnored private var latestFontAttachments: [ASSSubtitleFont] = []
  @ObservationIgnored private var latestSourceTime: Double = 0
  /// libass 初始化失败后本次条目不再重试，避免每个 cue 都建一次库并重复写日志。
  private var assRendererCreationFailed = false

  private struct PendingAudio {
    let id: Int
    let manual: Bool
    var sawLoading = false
  }

  private typealias SubtitleChoice = TrackSelectionPolicy.SubtitleDecision

  /// 引擎重建时会清空激活轨号，用户的选择和上次确认的轨道跟随播放条目保留。
  private enum SubtitleIntent {
    case automatic(excluding: Set<Int>)
    case manual(id: Int, restore: SubtitleChoice)
    case restoring(SubtitleChoice)
    case settled(SubtitleChoice)

    var confirmed: SubtitleChoice? {
      switch self {
      case .automatic: nil
      case .manual(_, let previous), .restoring(let previous), .settled(let previous): previous
      }
    }
  }

  /// 同一文件重载时，字幕要等轨道表重新就绪再应用。中途再次换轨沿用同一份选择。
  private struct ReloadState {
    let subtitle: SubtitleIntent
    let disabledSubtitleID: Int?
    let subtitleDelay: Double
    let lineArtOverride: LineArtSettings?
  }

  /// 用户重试同一个文件时保留的选择。播放地址、请求头、字幕地址一律从新载荷取。
  struct RestartSettings {
    fileprivate let audio: Int32?
    fileprivate let audioDelay: Double
    fileprivate let subtitle: TrackSelectionPolicy.SubtitleDecision?
    fileprivate let disabledSubtitleID: Int?
    fileprivate let externalIDs: [Int: Int]
    fileprivate let downloadedIDs: [Int: String]
    fileprivate let subtitleDelay: Double
    fileprivate let style: SubtitleStylePreference
    fileprivate let discTitle: DiscTitle?
    fileprivate let lineArtOverride: LineArtSettings?

    var audioTrackID: Int? { audio.map(Int.init) }
  }

  var restartSettings: RestartSettings {
    let choice = (active.reloadState?.subtitle ?? active.subtitleIntent).confirmed
    // 探测阶段已经会发布默认音轨，载入返回后才会按完整轨道表复核偏好。
    // 尚未选定时让备用路由完成复核，音频无输出时指定的强制轨仍须保留。
    let audio = active.isReturned && active.pendingAudio == nil ? active.lastAudio : nil
    return RestartSettings(
      audio: audio ?? active.selection.forcedAudioStreamIndex,
      audioDelay: active.audioDelay, subtitle: choice, disabledSubtitleID: disabledSubtitleTrackID,
      externalIDs: PlaybackTrackIndexMap.externalSubtitleIDs(
        active.payload?.externalSubtitles ?? [], source: active.selection.source),
      downloadedIDs: active.deferredSubtitles.compactMapValues(\.downloadID),
      subtitleDelay: active.reloadState?.subtitleDelay ?? subtitles.delay,
      style: subtitleStyle, discTitle: active.payload?.discTitle, lineArtOverride: active.lineArtOverride)
  }

  /// 只属于一次 TV 载入的状态。`load` 整份换新，换光盘标题时只沿用 `load` 里列出的几项；换条目交接和停止换成空的。
  /// 新增只属于一次载入的状态放这里，不在各入口逐个清零。引擎读数（就绪、片长、首帧、跳转、解码方式、章节、缓冲）也在这里：
  /// 新载入从「还没报」开始，上一条目留下的读数不会被当成这一次的。
  private struct ActiveLoad {
    /// 每次载入或停止加一，事件带上它。换条目交接不加，紧接着的 `load` 加。
    let generation: UInt64
    /// 交给引擎的内容，可能含密钥，不得写入日志。
    var payload: PlaybackPayload?
    var diagnostics: PlaybackDiagnostics?
    var sourceStall: SourceStall?
    var videoReader: ProtectedVideoReader?
    var readerReconnecting = false
    var discReader: MoviePilotDiscDirectoryReader?
    var transfer = PlaybackMediaInfo.Transfer()
    var readerBytes: Int64? { videoReader?.sourceBytesFetched ?? discReader?.sourceBytesFetched }
    var validatingDisc = false
    var startTime: Double?
    var preferences: LoadPreferences?
    var selection = TrackSelectionPolicy()
    /// 已交给引擎。引擎载入开头会先停掉上一条目；在那之前引擎还停在上一条目上，它发来的都不属于这次载入（见 `receive`）。
    var isHandedToEngine = false
    /// 载入已返回。返回前的出错由载入自己报，返回后的由状态变成出错时报。
    var isReturned = false
    var isFailureReported = false
    var needsHeaderReload = false
    /// 回前台默认暂停。用户在续期或重建期间的操作优先于引擎的过渡状态。
    var resumeIntent: Bool?
    var downloadedSubtitle: (track: ExternalSubtitle, id: Int, result: Result<URL, SubtitleLoadFailure>)?
    /// 起播耗时与首帧记录。换光盘标题沿用：首帧属于这次起播。
    var returnedAt: ContinuousClock.Instant?
    var firstFrameAt: ContinuousClock.Instant?
    var startupWait: Task<Void, Never>?
    /// 音频偏移随条目回到 0，换光盘标题沿用。
    var audioDelay: Double = 0

    var trackMap = PlaybackTrackIndexMap()
    var pendingAudio: PendingAudio?
    var lastAudio: Int32?
    var failedAudioTrackIDs: Set<Int> = []
    /// 连续换轨只比较最初失败的语言和最终确认的语言。
    var previousAudioLanguage: String?
    var didConfirmInitialTracks = false
    var subtitleIntent: SubtitleIntent = .automatic(excluding: [])
    var subtitleLoadID: UUID?
    var deferredSubtitles: [Int: ExternalSubtitle] = [:]
    struct Registration {
      let engineID: Int
      var confirmed = false
    }
    var registrations: [Int: Registration] = [:]
    /// 当前文件重载后，待轨道表就绪才可应用的字幕选择和偏移。
    var reloadState: ReloadState?

    /// 引擎的会话已就绪（`AetherEngine.isSessionReady`）。引擎每次载入先置 false，就绪后再置 true。
    var isSessionReady = false
    /// 引擎报出的片长（秒）；还没读到时为 0。引擎每次载入先归零。
    var duration: Double = 0
    /// 首帧已经可以显示（`AetherEngine.hasFirstFrameReadyForDisplay`），引擎与会话就绪同时复位。
    var hasFirstFrame = false
    var isSeeking = false
    /// 载入中也可能从本地转封装切到原生 HLS，或反向切回。
    var videoRoute: VideoRoute = .none
    var hasVideoRoute: Bool { videoRoute != .none }
    /// 引擎放大跟不上帧率，自己关掉了超分。它关掉后会重载一次并清空 `activeUpscale`，所以记在这里。
    var isUpscaleDisabled = false
    /// 同片重试只带用户选过的参数。引擎实际运行的档位随新画面重新确认。
    var lineArtOverride: LineArtSettings?
    var deliveredLineArt: LineArtSettings?
    var pendingLineArt: Set<LineArtSettings> = []
    var fileChapters: [ServerChapter] = []
    var discChapters: [ServerChapter] = []
    #if DEBUG || TESTING
    /// 引擎当前读数。展示中的清单可在同盘重建时暂时沿用，直到这次探测完成。
    var discScan: DiscScanReport?
    #endif
    /// 最近一次发布的缓冲读数。百分比从这里算，界面和测试走同一个来源，不再另读引擎。
    var rebufferProgress: RebufferProgress?

    init(generation: UInt64) {
      self.generation = generation
    }
  }

  /// 一次载入里界面要跟着变的状态（字幕选择、丢音频、光盘标题），与 `ActiveLoad` 同时换新。
  private struct LoadPresentation {
    /// 同片重载延续最近的播放意图，载入中、跳转和出错都不改变它。
    var wantsPlayback = true
    var startupStage: StartupStage?
    var selectedLineArt: LineArtSettings?
    var subtitleMode: TrackSettings.Mode = .off
    var selectedSubtitleTrackID: Int?
    var disabledSubtitleTrackID: Int?
    var loadingSubtitleTrackID: Int?
    var subtitleSelectionFailure: SubtitleFailureNotice?
    var hasDroppedAudio = false
    var discTitles: [PlayerDiscTitle] = []
    #if DEBUG || TESTING
    var discScan: DiscScanReport?
    #endif
    var selectedDiscTitleID: Int?
    var displayedDiscTitleID: Int?
  }

  @ObservationIgnored private var active = ActiveLoad(generation: 0)
  private var presentation = LoadPresentation()
  var wantsPlayback: Bool { presentation.wantsPlayback }

  private let playbackID = UUID()
  @ObservationIgnored var diagnosticLog: PlaybackDiagnostics.Log = { level, line in
    if level == .warning { Logger.warning(line) } else { Logger.info(line) }
  }

  fileprivate func recordNativeFrame(_ line: String) {
    guard active.isHandedToEngine, active.videoRoute == .loopback, !active.isFailureReported else { return }
    active.diagnostics?.recordNativeFrame(line)
  }

  /// 回调绑定发出请求时的载入，不能在网络线程回查当前播放器。
  var recordSource: @Sendable (PlaybackSourceSample) -> Void {
    { [weak diagnostics = active.diagnostics] sample in diagnostics?.record(sample) }
  }

  func initialConnectionError(for failure: PlaybackFailure) -> Int? {
    active.diagnostics?.initialConnectionError(for: failure)
  }

  static let preparingMessage = "正在准备播放"

  /// 建立播放会话后保持同一句提示，直到 DisplayModeGate 允许出画。
  var startupMessage: String {
    switch presentation.startupStage {
    case .connecting: "正在连接片源"
    case .openingContainer: "正在打开媒体文件"
    case .analyzingStreams: "正在分析音视频流"
    case .preparingDisplay: "正在匹配显示模式"
    case .selectingRoute: "正在选择解码方式"
    case nil, .buildingSession, .preparingPlayback, .awaitingFirstFrame, .presenting: Self.preparingMessage
    }
  }

  var hasDroppedAudio: Bool { presentation.hasDroppedAudio }
  /// 正在显示的字幕轨；字幕关闭时为 nil。
  var selectedSubtitleTrackID: Int? { presentation.selectedSubtitleTrackID }
  /// 关闭字幕时保留的轨道。与正在显示的轨道一起随载荷重映射或清除。
  var disabledSubtitleTrackID: Int? {
    get { presentation.disabledSubtitleTrackID }
    set { presentation.disabledSubtitleTrackID = newValue }
  }
  var loadingSubtitleTrackID: Int? { presentation.loadingSubtitleTrackID }
  var subtitleSelectionFailure: SubtitleFailureNotice? { presentation.subtitleSelectionFailure }
  var subtitleMode: TrackSettings.Mode { presentation.subtitleMode }
  var lastConfirmedSubtitleTrackID: Int? { active.subtitleIntent.confirmed?.id }
  var loadReturnedAt: ContinuousClock.Instant? { active.returnedAt }
  var firstFrameAt: ContinuousClock.Instant? { active.firstFrameAt }

  /// 文件里内嵌的章节（Matroska、MP4），与进度条同一时间轴；空表示文件里没有章节。
  /// nil 表示还不知道：引擎还没定下解码方式（载入、重建中）。引擎定下解码方式时才把章节换算到那条时间轴上发出，
  /// 在那之前给的空列表不代表没有章节，就绪也不代表已经定下（暂停方式重建时先就绪）。
  /// 定下后引擎还可能换算后再发一次（软件解码的时钟按第一帧定下零点、播放中换了解码方式）。这两样变了都发 `.updated`。
  var chapters: [ServerChapter]? {
    guard active.hasVideoRoute else { return nil }
    return active.discChapters.isEmpty ? active.fileChapters : active.discChapters
  }
  var discTitles: [PlayerDiscTitle] { presentation.discTitles }
  #if DEBUG || TESTING
  var discScan: DiscScanReport? { presentation.discScan }
  #endif
  /// 引擎已确认的当前光盘标题编号；同盘重载期间会先变 nil 再由探测回填。
  var selectedDiscTitleID: Int? { presentation.selectedDiscTitleID }
  /// 界面菜单展示用的标题编号：同盘重载（切标题、换音轨、回前台）期间保留目标或当前标题，避免菜单闪烁或变空。
  var displayedDiscTitleID: Int? { presentation.displayedDiscTitleID }
  /// 每次载入或停止加一，事件带上它。
  var generation: UInt64 { active.generation }
  /// 本次载入交给引擎的内容，可能含密钥，不得写入日志。
  var loadedPayload: PlaybackPayload? { active.payload }
  /// 本次载入交给引擎的起播位置（秒）。
  var loadedStartTime: Double? { active.startTime }
  /// 本次起播实际交给引擎的偏好。
  var loadedPreferences: LoadPreferences? { active.preferences }
  /// 初始选轨已结束，包括指定轨道不可用、已回退的情况。
  var didConfirmInitialTracks: Bool { active.didConfirmInitialTracks }
  @ObservationIgnored private let engine = AetherEngine()
  @ObservationIgnored private weak var trailerCaptions: TrailerCaptions?
  private let upscaleSupported: Bool
  @ObservationIgnored weak var routeCredentials: (any PlaybackRouteCredentials)?
  @ObservationIgnored var subtitleFiles: PlaybackSubtitleFiles?
  @ObservationIgnored private var subtitleDownload: Task<Void, Never>?
  @ObservationIgnored private var retiredSubtitleFiles: [PlaybackSubtitleFiles] = []
  #if TESTING
    @ObservationIgnored var installHeadersForTesting: (([String: String]) -> RequestHeaderUpdateOutcome)?
    @ObservationIgnored var reloadHeadersForTesting: (() async throws -> Void)?
    @ObservationIgnored var restoreVideoForTesting: ((Bool) async throws -> Void)?
    @ObservationIgnored var seekRequestForTesting: (@MainActor (Double) async -> Void)?
    var hasDownloadedSubtitleForTesting: Bool { active.downloadedSubtitle != nil }
  #endif
  @ObservationIgnored private var resumeTask: Task<Void, Never>?
  @ObservationIgnored private let events = PassthroughSubject<(Event, UInt64), Never>()
  @ObservationIgnored private let positions = PassthroughSubject<Double, Never>()
  @ObservationIgnored private var subscriptions: [AnyCancellable] = []
  @ObservationIgnored private var loadTask: Task<Void, Never>?
  @ObservationIgnored private var startupTimeout: Duration = .seconds(30)
  @ObservationIgnored private var isUpdateScheduled = false
  /// 换集时沿用用户选择。实际速度和可选范围由引擎发布，暂停不重置。
  private(set) var requestedRate: Double = 1
  private(set) var playbackRate: Double = 1
  private static let defaultRates: ClosedRange<Double> = 0.5...2
  private(set) var supportedRates = AetherPlayer.defaultRates
  private struct SeekWaiter {
    let continuation: CheckedContinuation<Bool, Never>
    let timeout: Task<Void, Never>
    /// 为 nil 时等首次开始，或等 deferred 交接后的实际跳转。
    var eventID: UInt64?
  }
  @ObservationIgnored private var seekWaiter: SeekWaiter?
  @ObservationIgnored private var seekWaiterID: UInt64 = 0

  /// 测试用：替换引擎的「正在缓冲」标志。真实播放时保持 nil，始终读引擎。
  @ObservationIgnored var isBufferingForTesting: Bool?
  /// 分段测试由替身打开流，避免真实引擎访问测试地址。其余测试仍可只替换状态发布值。
  @ObservationIgnored private var openStreamForTesting: ((LoadOptions) async throws -> Void)?
  @ObservationIgnored private var isSeekableForTesting: Bool?

  convenience init() {
    self.init(signals: nil)
  }

  /// 测试用：状态、会话就绪、片长、首帧、跳转、解码方式、章节和缓冲读数改由 `signals` 发出，引擎的这几项不再跟随；其余照常读引擎。
  convenience init(
    signalsForTesting signals: EngineSignals, canSeek: Bool? = nil, startupTimeout: Duration? = nil,
    upscaleSupported: Bool = UpscaleAvailability.isSupported,
    openStream: ((LoadOptions) async throws -> Void)? = nil
  ) {
    self.init(signals: signals, upscaleSupported: upscaleSupported)
    if let startupTimeout { self.startupTimeout = startupTimeout }
    isSeekableForTesting = canSeek
    openStreamForTesting = openStream
  }

  private init(signals: EngineSignals?, upscaleSupported: Bool = UpscaleAvailability.isSupported) {
    self.upscaleSupported = upscaleSupported
    // 应用自己不放别的声音：停止播放时交还音频会话，功放不会一直循环最后一帧 Atmos。
    engine.deactivatesAudioSessionOnStop = true
    // 播放界面是裸 `AVPlayerLayer`（`AetherPlayerSurface`），没有 AVKit 视图在 `play()` 时替我们激活会话。
    // 让引擎在播放门之后、第一次起播之前激活：在显示模式切换之后协商 HDMI 音频链路，中断恢复和远程 Play 也会补激活。
    engine.nativeAudioSessionActivationEnabled = true
    // 字幕偏移前后各能调到 `subtitleOffsetLimit` 秒。往后调只需要身后已有的字幕，不额外读取；
    // 往前调要靠引擎的前向预读先把字幕解码出来，而那个读器会把远端片源再读一遍，
    // 所以起播时按单向声明，等用户真的往负偏移调时再由 `setSubtitleDelay` 临时打开（见那里的说明）。
    // 图片轨（PGS 等）在起播和跳转落点仍会补读一次，远端可能为此额外传输一个 32 MiB 的 Range。
    engine.maximumSubtitleDelaySeconds = Self.subtitleOffsetLimit
    engine.maximumSubtitleAdvanceSeconds = 0
    subscribe(to: engine, signals: signals ?? EngineSignals(engine))
  }

  // MARK: 读数

  var isPlaybackReady: Bool {
    guard active.isSessionReady else { return false }
    switch status {
    case .playing, .paused, .seeking, .ended: return true
    case .idle, .loading, .failed: return false
    }
  }

  var isSeekable: Bool { isSeekableForTesting ?? engine.canSeek }
  enum SourceStall {
    case reconnecting, exhausted
  }

  var sourceStall: SourceStall? { active.readerReconnecting ? .reconnecting : active.sourceStall }

  // 引擎在自定义读指针重连期间仍可能报告缓冲或跳转。界面和统计只认合并后的中断状态。
  private func sourceStallChanged() {
    active.diagnostics?.recordStall(sourceStall)
    scheduleUpdate()
  }

  var isBuffering: Bool { isBufferingForTesting ?? engine.isBuffering }

  /// 引擎自己取流时平常存着 8 到 16 MiB，不到这么多就是数据没跟上。
  private static let shortSourceBytes = 1 << 20
  /// 停下来缓冲时，片源的数据是不是还没到。读不出来的片源（如引擎直接读的光盘镜像）按没缺算。
  var isShortOfSourceData: Bool {
    #if TESTING
      if let isShortOfSourceDataForTesting { return isShortOfSourceDataForTesting }
    #endif
    if let reader = active.videoReader { return reader.isShortOfData }
    // 远程 HLS 由 AVPlayer 直接取流，停下来就是缺数据。
    if active.videoRoute == .remoteBypass { return true }
    guard let ahead = engine.liveTelemetry?.readerWindowAheadBytes else { return false }
    return ahead < Self.shortSourceBytes
  }
  #if TESTING
    @ObservationIgnored var isShortOfSourceDataForTesting: Bool?
  #endif

  struct PreviewFrame {
    let image: CGImage
    let validRange: Range<Double>?
  }
  @ObservationIgnored private var previewSource: UUID?
  @ObservationIgnored private var previewRelease: Task<Void, Never>?
  #if TESTING
    @ObservationIgnored var scrubPreviewForTesting: ((Double) async -> PreviewFrame?)?
    @ObservationIgnored var releasePreviewForTesting: (() async -> Void)?
  #endif

  /// 只取引擎已有数据里的预览帧。未命中时不另开连接，也不移动播放时钟。
  func scrubPreview(at position: Duration) async -> PreviewFrame? {
    // 连续两次拖动间，等上一轮清理结束再让引擎打开新解码器。播放和跳转不等待清理。
    let load = generation
    await previewRelease?.value
    guard !Task.isCancelled, generation == load, active.isHandedToEngine else { return nil }
    previewSource = engine.scrubPreviewSourceGeneration
    #if TESTING
      if let scrubPreviewForTesting { return await scrubPreviewForTesting(position.seconds) }
    #endif
    // 软解取帧在引擎自己的队列执行，那里读不到发起任务的取消状态。
    let cancelled = OSAllocatedUnfairLock(initialState: false)
    return await withTaskCancellationHandler {
      guard let frame = await engine.scrubPreviewFrame(
        atSeconds: position.seconds, refined: false, maxWidth: 360, isCancelled: { cancelled.withLock { $0 } })
      else { return nil }
      return PreviewFrame(image: frame.image, validRange: frame.validRange)
    } onCancel: {
      cancelled.withLock { $0 = true }
    }
  }

  /// 只在整个手势结束时释放，跨段或本次未命中不反复关闭。换片后旧管线由引擎自行拆除。
  func endScrubPreview() {
    guard let source = previewSource else { return }
    previewSource = nil
    previewRelease = Task { [weak self] in
      guard let self, self.engine.scrubPreviewSourceGeneration == source else { return }
      #if TESTING
        if let release = self.releasePreviewForTesting { await release(); return }
      #endif
      await self.engine.releaseScrubPreviewDecoders()
    }
  }

  /// 缓冲已走到恢复阈值的百分比（0…1）；引擎量不出目标的路径为 nil，界面退回转圈。
  /// 引擎只在软件解码路径和直播的 `liveRebufferResumeSeconds` 下给得出目标，原生点播路径始终是 nil。
  var rebufferFraction: Double? { active.rebufferProgress?.fraction }
  var isSeeking: Bool { active.isSeeking }
  /// 本次载入引擎报出的片长（秒）；还没读到时为 0。
  var duration: Double { active.duration }
  /// 本次载入已返回或会话已就绪之后的片长；在那之前或还没读到时为 nil。起播点核对只用它。
  var settledDuration: Double? {
    hasSettledReadings && active.duration.isFinite && active.duration > 0 ? active.duration : nil
  }
  /// 本次载入已返回或会话已就绪之后引擎选中的光盘标题；在那之前为 nil。
  var settledDiscTitleID: Int? { hasSettledReadings ? presentation.selectedDiscTitleID : nil }
  private var hasSettledReadings: Bool { active.isReturned || isPlaybackReady }
  /// 播放位置（秒），与进度条同一轴。
  var position: Double { engine.clock.currentTime }

  var trialWait: ProtectedVideoReader.TrialWait? { active.videoReader?.trialWait }
  var nextTrialOffset: Int64? { active.videoReader?.nextTrialOffset }
  @ObservationIgnored var trialTransferExpiry: Date? {
    didSet {
      if let trialTransferExpiry { active.videoReader?.deferTrialReaderForTransfer(expires: trialTransferExpiry) }
    }
  }
  @ObservationIgnored var trialRead: ProtectedVideoReader.TrialRead? {
    didSet {
      if let trialRead { active.videoReader?.useTrialFile(trialRead) }
    }
  }
  var trialVideoRoute: VideoRoute { active.videoRoute }
  func setTrialMuted(_ muted: Bool) { engine.volume = muted ? 0 : 1 }
  // 缓冲、进度和重开使用从片头开始的显示时间。只有可确认的同轴画面允许自动跳过。
  var trialProgressClock: (picture: Double, buffered: Double)? {
    guard active.hasFirstFrame, !active.isSeeking else { return nil }
    return trialClock ?? Self.trialDisplayClock(position: position, buffered: engine.clock.bufferedPosition)
  }

  static func trialDisplayClock(position: Double, buffered: Double) -> (picture: Double, buffered: Double)? {
    guard position.isFinite, position >= 0, position < Double(Int64.max / 1000) else { return nil }
    return (position, buffered.isFinite ? max(position, buffered) : position)
  }

  var trialClock: (picture: Double, buffered: Double)? {
    guard active.hasFirstFrame, !active.isSeeking, engine.sourceTimeFollowsPicture else { return nil }
    let picture = engine.clock.sourceTime
    let buffered = engine.clock.bufferedPosition
    // 只接受片头归零、画面与起播位置同轴的样本。
    guard picture.isFinite, picture >= 0, buffered.isFinite, abs(picture - position) < 0.3 else { return nil }
    return (picture, max(picture, buffered))
  }

  /// 首帧已经可以显示（每次载入重新计）。
  var hasFirstFrame: Bool { active.hasFirstFrame }
  /// 起播正等电视切换显示模式（「匹配内容」或 SDR/HDR 切换）。
  var isAwaitingDisplaySwitch: Bool { engine.isAwaitingDisplaySwitch }

  /// 播放画面。
  var surface: some View {
    AetherPlayerSurface(engine: engine)
  }

  // MARK: 事件

  /// 收播放器事件，返回值释放即停止。事件在主线程发出。
  func observe(_ handler: @escaping @MainActor (Event, UInt64) -> Void) -> AnyCancellable {
    events.sink { event, generation in handler(event, generation) }
  }

  /// 收播放位置（约每秒 10 次）。
  func observePosition(_ handler: @escaping @MainActor (Double) -> Void) -> AnyCancellable {
    positions.sink { handler($0) }
  }

  func bindTrailerCaptions(_ captions: TrailerCaptions) -> AnyCancellable {
    trailerCaptions = captions
    return engine.$currentAVPlayerItem.sink { [weak captions] item in
      captions?.attach(to: item)
    }
  }

  private func emit(_ event: Event) {
    post(event, generation: generation)
  }

  /// 下一轮主线程发出事件，按发出顺序到达。
  private func post(_ event: Event, generation eventGeneration: UInt64) {
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated { self?.events.send((event, eventGeneration)) }
    }
  }

  // MARK: 控制

  /// 换集时只根据新片源算起播偏好。暂停时跨段跳转也要保持暂停。
  func load(
    _ payload: PlaybackPayload, startTime: Double?, selection: TrackSelectionPolicy, autoplay: Bool = true,
    restarting settings: RestartSettings? = nil
  ) {
    guard let settings else {
      load(payload, startTime: startTime, selection: selection, autoplay: autoplay, restoring: nil)
      return
    }
    var payload = payload
    payload.discTitle = settings.discTitle
    var selection = selection
    selection.forcedAudioStreamIndex = settings.audio
    selection.memory.subtitleStyle = settings.style
    let externalIDs = PlaybackTrackIndexMap.externalSubtitleIDs(payload.externalSubtitles, source: selection.source)
    func restoredID(_ id: Int) -> Int? {
      guard id >= PlayerTrack.externalSubtitleID(at: 0) else { return id }
      if let key = settings.downloadedIDs[id] {
        return payload.externalSubtitles.enumerated().first { $0.element.downloadID == key }
          .map { $0.element.menuID(at: $0.offset) }
      }
      guard let index = settings.externalIDs.first(where: { $0.value == id })?.key else { return nil }
      return externalIDs[index]
    }
    let choice = settings.subtitle.map { previous -> SubtitleChoice in
      guard let id = previous.id else { return previous }
      guard let restored = restoredID(id) else { return .off }
      return SubtitleChoice(id: restored, mode: previous.mode, filterImages: previous.filterImages)
    }
    let state = ReloadState(
      subtitle: choice.map(SubtitleIntent.settled) ?? .automatic(excluding: []),
      disabledSubtitleID: settings.disabledSubtitleID.flatMap(restoredID), subtitleDelay: settings.subtitleDelay,
      lineArtOverride: settings.lineArtOverride)
    load(payload, startTime: startTime, selection: selection, autoplay: autoplay,
      restoring: state, audioDelay: settings.audioDelay)
  }

  private func load(
    _ payload: PlaybackPayload, startTime: Double?, selection: TrackSelectionPolicy, autoplay: Bool,
    restoring reload: ReloadState?, audioDelay: Double? = nil
  ) {
    // 记忆里还没落下系统样式时，用账号默认补上（设备级旧样式的迁移可能晚于上一次记样式）。
    let defaultStyle = selection.settings.subtitleStyle
    subtitleStyle =
      selection.memory.subtitleStyle?.adoptingSystemStyle(from: defaultStyle) ?? defaultStyle
    let preferences = selection.loadPreferences()
    var next = ActiveLoad(generation: active.generation &+ 1)
    next.payload = payload
    next.diagnostics = PlaybackDiagnostics(playbackID: playbackID, log: diagnosticLog)
    next.validatingDisc = payload.disc != nil
    for (offset, track) in payload.externalSubtitles.enumerated() where track.delivery != .engine {
      next.deferredSubtitles[track.menuID(at: offset)] = track
    }
    next.startTime = startTime
    next.preferences = preferences
    next.selection = selection
    var nextPresentation = LoadPresentation(wantsPlayback: autoplay)
    if let reload {
      next.failedAudioTrackIDs = active.failedAudioTrackIDs
      next.previousAudioLanguage = active.previousAudioLanguage
      next.reloadState = reload
      next.lineArtOverride = reload.lineArtOverride
      nextPresentation.subtitleMode = presentation.subtitleMode
      nextPresentation.disabledSubtitleTrackID = reload.disabledSubtitleID
      nextPresentation.hasDroppedAudio = presentation.hasDroppedAudio
    }
    // 同盘换标题与同片重载都延续本次起播。换条目才清除首帧记录和音频偏移。
    if payload.discTitle != nil || reload != nil {
      #if DEBUG || TESTING
      if payload.media == active.payload?.media { nextPresentation.discScan = presentation.discScan }
      #endif
      next.returnedAt = active.returnedAt
      next.firstFrameAt = active.firstFrameAt
      next.audioDelay = audioDelay ?? active.audioDelay
    }
    if payload.discTitle != nil {
      nextPresentation.discTitles = presentation.discTitles
      nextPresentation.displayedDiscTitleID = presentation.displayedDiscTitleID
      if case .id(let id) = payload.discTitle { nextPresentation.displayedDiscTitleID = id }
    }
    // 引擎在异步载入开头才清掉上一条目的读数；新载入从「还没报」开始，旧条目的就绪、片长、章节不带进来，
    // 交给引擎之前引擎发来的也不收（见 `receive`）。
    begin(next, presentation: nextPresentation)
    let loadGeneration = next.generation
    // 上一条目的就绪和播完状态不留给新条目。
    setStatus(.loading)
    subtitles.reset()
    discardASSSubtitleRendering()
    // 换集走原位交接时引擎尚未执行 `stopInternal`，图片字幕若正处于负延迟，这里会短暂触发一次落点补读，
    // 随后立刻被下面异步 `engine.load` 取消；必须在 `engine.load` 自动选字幕前清零，避免新条目继续前向预读。
    resetSubtitleAdvance()
    // 读屏状态在载入时取一次：播放中切换不为它重载画面（会打断），
    // 回前台重建会按当时的系统状态同步（见 `reloadVideo`）。
    var options = Self.makeLoadOptions(
      payload: payload, preferences: preferences,
      matchContentEnabled: DisplayModeGate.matchContentEnabled, source: selection.source,
      usesEmbeddedSubtitleStyle: subtitleStyle.prefersEmbedded,
      recognizesBitmapSubtitleText: UIAccessibility.isVoiceOverRunning, upscaleSupported: upscaleSupported)
    if options.upscaleScaler == .lineArt, let selected = next.lineArtOverride {
      options.lineArt = selected
    }
    options.audioDelaySeconds = next.audioDelay
    options.sourceDiagnosticsContext = next.diagnostics?.context
    options.autoplay = autoplay
    let (discTitleID, discPlaylist): (Int?, String?) =
      switch payload.discTitle {
      case .id(let id): (id, nil)
      case .playlist(let playlist): (nil, playlist)
      case nil: (nil, nil)
      }
    loadTask = Task { [weak self, engine] in
      do {
        guard !Task.isCancelled, self?.handToEngine(loadGeneration) == true else { return }
        options.httpHeaders = self?.active.payload?.headers ?? payload.headers
        if let openStream = self?.openStreamForTesting {
          try await openStream(options)
        } else {
          switch payload.media {
          case .discDirectory(let disc):
            let title = try disc.title(id: discTitleID)
            let reader = disc.makeReader()
            self?.active.discReader = reader
            options.httpHeaders = [:]
            options.autoplay = false
            try await engine.load(source: .custom(reader), startPosition: startTime, options: options,
              audioSourceStreamIndex: preferences.audioSourceStreamIndex, discTitleID: title.id)
            guard !Task.isCancelled, self?.generation == loadGeneration else { reader.close(); return }
            try disc.verify(engine.selectedDiscTitle, expected: title)
            if let failure = reader.failure.error { throw failure }
            self?.active.validatingDisc = false
            if case .ended = engine.state {
              self?.engineStateWillChange(to: .ended)
            } else if self?.wantsPlayback == true { engine.play() } else { self?.setStatus(.paused) }
          case .url(let url, _):
            if !url.isFileURL, payload.trialLength != nil || payload.checksSTRMRedirects || self?.routeCredentials != nil
              || (!options.httpHeaders.isEmpty && !payload.isM3UReplay) || !payload.otherVersionSizes.isEmpty {
              // 切到副标题会移除正片的选轨来源，盘内重开仍须识别无后缀镜像。
              let probeDisc = payload.discTitle != nil || selection.probesDiscImage
              self?.active.videoReader = ProtectedVideoReader(
                url: url, headers: options.httpHeaders, cookieVault: self?.routeCredentials?.requestCookieVault,
                probeDisc: probeDisc, otherVersionSizes: payload.otherVersionSizes,
                sharedByteLimit: options.sharesSourceBytes ? (options.sourceByteStoreMemoryBytes ?? 0) : 0,
                boundsInitialFetch: options.boundsResumedHeadFetch && (startTime ?? 0) > 0
                  && !options.isLive && !options.heldSourceConnection,
                strmPolicy: payload.checksSTRMRedirects ? options.sourceOpenPolicy : nil,
                trialLength: payload.trialLength, resumingTrial: payload.trialLength != nil && startTime != nil,
                diagnostics: self?.active.diagnostics,
                refused: self?.videoRenewal(for: loadGeneration))
              if let read = self?.trialRead { self?.active.videoReader?.useTrialFile(read) }
              else if let expiry = self?.trialTransferExpiry {
                self?.active.videoReader?.deferTrialReaderForTransfer(expires: expiry)
              }
              self?.active.videoReader?.observeReconnections { [weak self] reconnecting in
                guard let self, self.generation == loadGeneration, self.active.videoReader != nil else { return }
                self.active.readerReconnecting = reconnecting
                self.sourceStallChanged()
              }
              options.httpHeaders = [:]
            }
            try await engine.load(
              source: self?.active.videoReader.map { .custom($0) } ?? .url(url), startPosition: startTime, options: options,
              audioSourceStreamIndex: preferences.audioSourceStreamIndex, discTitleID: discTitleID,
              discPlaylist: discPlaylist)
          }
        }
        guard !Task.isCancelled else { return }
        self?.loadDidReturn(loadGeneration)
      } catch is CancellationError {
        // 被更新的载入或停止取代，不算失败。
      } catch {
        guard !Task.isCancelled else { return }
        self?.loadDidFail(error, generation: loadGeneration)
      }
    }
  }

  /// 停止当前条目。`keepsDisplayMode` 为真时电视保持当前显示模式，留给下一次载入；否则还原并交还音频会话。
  func stop(keepsDisplayMode: Bool = false) {
    // 还没开始执行的载入不再开始：停止之后再起播就没人管了。
    begin(ActiveLoad(generation: active.generation &+ 1), presentation: LoadPresentation())
    subtitles.reset()
    discardASSSubtitleRendering()
    engine.stop(resetDisplayCriteria: !keepsDisplayMode, finalTeardown: !keepsDisplayMode)
    endFileRequests()
    releaseRetiredFiles()
    // 放在引擎停止之后：图片字幕正处于负延迟时，先清零会同步触发引擎从前向预读重建为落点补读，
    // 刚起一个后台任务又立刻被停止。
    resetSubtitleAdvance()
  }

  /// 换条目：停住当前画面，交给下一次载入原位替换。原生解码（`VideoRoute.loopback`/`.remoteBypass`）旧画面保留到新条目就绪、不出黑帧；
  /// 软件解码（`.software`）不支持原位交接，新条目就绪前可能短暂黑屏。
  /// 引擎的原位交接不暂停播放，旧条目会一直播到新条目替换，这里先停住。
  func handOverForItemReplacement() {
    // 与 stop 一致：还在途的旧载入不再返回发布，避免它抢在新条目载入前写回旧状态。
    // 代际不变：交接后同一轮就会 `load` 新条目，由它加一。
    begin(ActiveLoad(generation: active.generation), presentation: LoadPresentation())
    engine.pause()
    engine.prepareForItemReplacement()
  }

  /// 这次载入即将交给引擎（随后同步调用 `engine.load`），从这里起收引擎发来的（见 `receive`）。
  /// 已被更新的载入或停止取代时返回 false。
  private func handToEngine(_ loadGeneration: UInt64) -> Bool {
    guard generation == loadGeneration else { return false }
    active.isHandedToEngine = true
    if isOpeningSTRM { updateStartupWait() }
    return true
  }

  /// 换下当前载入：在途的载入不再返回发布，等待中的跳转按失败结束，单次载入的状态整份换成 `next`。
  private func begin(_ next: ActiveLoad, presentation nextPresentation: LoadPresentation) {
    if active.isHandedToEngine, !active.isFailureReported { active.diagnostics?.finishLoad("中止") }
    active.startupWait?.cancel()
    active.discReader?.close()
    active.videoReader?.retire()
    loadTask?.cancel()
    loadTask = nil
    cancelSubtitleDownload()
    resumeTask?.cancel()
    resumeTask = nil
    resolveSeekWaiter(false)
    active = next
    PlaybackEngineLog.bindSource(to: self)
    presentation = nextPresentation
  }

  func retryRoute(_ payload: PlaybackPayload) {
    load(payload, startTime: active.startTime, selection: active.selection,
      autoplay: wantsPlayback, restarting: restartSettings)
  }

  @ObservationIgnored var trialRenewal: ProtectedVideoReader.Renewal?

  private func videoRenewal(for loadGeneration: UInt64) -> ProtectedVideoReader.Renewal? {
    if active.payload?.trialLength != nil, let trialRenewal {
      return { [weak self] sent in
        guard let self, generation == loadGeneration, active.videoReader != nil,
          active.payload?.headers == sent else { return }
        await trialRenewal(sent)
      }
    }
    guard routeCredentials != nil else { return nil }
    return { [weak self] sent in
      guard let self, generation == loadGeneration, active.videoReader != nil,
        let routeCredentials, routeCredentials.isActive else { return }
      let current = active.payload?.headers == sent
      guard current || !routeCredentials.isReady else { return }
      try? await routeCredentials.refused(401, forCurrentHeaders: current)?.value()
    }
  }

  func updateRequestHeaders(_ headers: [String: String]) {
    guard active.payload != nil, active.payload?.headers != headers || active.videoReader != nil else { return }
    active.payload?.headers = headers
    guard active.isHandedToEngine else { return }
    if let reader = active.videoReader {
      reader.update(headers: headers, isReady: routeCredentials?.isReady != false, cookieVault: routeCredentials?.requestCookieVault)
      return
    }
    #if TESTING
      let outcome = installHeadersForTesting?(headers) ?? engine.updateRequestHeaders(headers)
    #else
      let outcome = engine.updateRequestHeaders(headers)
    #endif
    // 撤销旧凭据要立刻清头，固定请求则等新凭据就绪后再重开。
    active.needsHeaderReload = outcome == .installedForNextRebuild && routeCredentials?.isReady != false
    resumeIfNeeded()
  }

  private var needsVideoRestore: Bool {
    #if TESTING
      if restoreVideoForTesting != nil { return true }
    #endif
    return engine.needsForegroundVideoRestore
  }

  func togglePlayPause() {
    if wantsPlayback { pause() } else { play() }
  }

  func play() {
    presentation.wantsPlayback = true
    guard !active.validatingDisc else { return }
    guard needsVideoRestore || resumeTask != nil || routeCredentials?.needsRenewal == true else {
      engine.play()
      return
    }
    active.resumeIntent = true
    resumeIfNeeded()
  }

  func pause() {
    presentation.wantsPlayback = false
    if active.resumeIntent != nil || resumeTask != nil { active.resumeIntent = false }
    engine.pause()
  }

  /// 回前台、手动恢复和固定请求头共用一次重建。等音轨重建接手已安装的头，再处理途中到达的新头。
  private func resumeIfNeeded() {
    guard resumeTask == nil, active.isReturned, !active.isFailureReported,
      active.resumeIntent != nil || (active.needsHeaderReload && !needsVideoRestore),
      active.pendingAudio == nil || needsVideoRestore else { return }
    resumeTask = Task { [weak self, generation] in
      guard let self, !Task.isCancelled, self.generation == generation else { return }
      defer {
        if !Task.isCancelled, self.generation == generation {
          self.resumeTask = nil
          self.installDownloadedSubtitleIfReady()
        }
      }
      if self.active.resumeIntent != nil, let credentials = self.routeCredentials {
        await credentials.beforeResume()
        guard credentials.isActive, self.routeCredentials === credentials else { return }
      }
      while !Task.isCancelled, self.generation == generation, !self.active.isFailureReported {
        let restore = self.needsVideoRestore
        if restore && self.active.resumeIntent == nil { return }
        if !restore && self.active.pendingAudio != nil { return }
        let intent = self.active.resumeIntent
        if !restore && !self.active.needsHeaderReload {
          self.active.resumeIntent = nil
          if let intent {
            if intent { self.engine.play() } else { self.engine.pause() }
          }
          return
        }
        if restore { self.active.resumeIntent = nil }
        self.active.needsHeaderReload = false
        do {
          try await self.reloadVideo(on: self.engine, playing: restore ? intent : nil)
        } catch {
          guard !Task.isCancelled, self.generation == generation else { return }
          if restore {
            Logger.warning("[Playback] 回到前台后重建画面失败: \(PlaybackEngineLog.redacted(String(describing: error)))")
          } else {
            self.loadDidFail(error, generation: generation)
          }
          return
        }
      }
    }
  }

  private func reloadVideo(on engine: AetherEngine, playing: Bool?) async throws {
    if let playing {
      #if TESTING
        if let restore = restoreVideoForTesting { try await restore(playing); return }
      #endif
      try await engine.reloadAtCurrentPosition(applying: {
        $0.autoplay = playing
        $0.recognizesBitmapSubtitleText = UIAccessibility.isVoiceOverRunning
      })
    } else {
      #if TESTING
        if let reload = reloadHeadersForTesting { try await reload(); return }
      #endif
      try await engine.reloadAtCurrentPosition()
    }
  }

  struct Upscale {
    let lineArt: LineArtSettings?
    let disabled: Bool
    var degraded = false
  }

  struct Anime4K: Equatable {
    let generation: UInt64
    let mode: PlaybackTuning.Animation
    let size: PlaybackTuning.ModelSize
  }

  /// 首次放大后才显示菜单。勾选立即跟随已受理的选择，确认降档后跟随实际画面。
  var anime4K: Anime4K? {
    guard let settings = presentation.selectedLineArt,
      let mode = PlaybackTuning.Animation.allCases.first(where: { $0.lineArtMode == settings.mode }),
      let size = PlaybackTuning.ModelSize.allCases.first(where: { $0.lineArtSize == settings.size })
    else { return nil }
    return Anime4K(generation: generation, mode: mode, size: size)
  }

  enum Anime4KChange {
    case mode(PlaybackTuning.Animation)
    case size(PlaybackTuning.ModelSize)
  }

  #if TESTING
    @ObservationIgnored var setLineArtForTesting: ((LineArtSettings) -> Bool)?
  #endif

  /// 暂停或模型还在编译时，连续调模式和大小要合并到上一次已受理的请求上。
  func changeAnime4K(_ change: Anime4KChange) -> Bool {
    guard var next = presentation.selectedLineArt, isPlaybackReady else { return false }
    switch change {
    case .mode(let mode):
      guard let value = mode.lineArtMode else { return false }
      next.mode = value
    case .size(let size):
      next.size = size.lineArtSize
    }
    guard setLineArt(next) else { return false }
    active.lineArtOverride = next
    active.pendingLineArt.insert(next)
    presentation.selectedLineArt = next
    return true
  }

  private func setLineArt(_ settings: LineArtSettings) -> Bool {
    #if TESTING
      if let setLineArtForTesting { return setLineArtForTesting(settings) }
    #endif
    return engine.setLineArt(settings)
  }

  private func upscaleDidChange(_ status: Upscale) {
    let previous = active.deliveredLineArt
    if status.disabled { active.isUpscaleDisabled = true }
    active.deliveredLineArt = active.isUpscaleDisabled ? nil : status.lineArt
    guard let delivered = active.deliveredLineArt, let latest = active.lineArtOverride,
      !active.pendingLineArt.isEmpty, delivered != latest
    else {
      active.pendingLineArt.removeAll()
      presentation.selectedLineArt = active.deliveredLineArt
      return
    }
    // 即使用户改回当前档位，编译中的其他模型也可能先出画，不能让它覆盖刚才的选择。
    guard status.degraded else {
      active.pendingLineArt.remove(delivered)
      return
    }
    // 引擎按同模式逐级缩小，修复模式还可能退到「仅放大·小」。
    func canDegradeToDelivered(_ request: LineArtSettings) -> Bool {
      if request.mode == delivered.mode { return request.size > delivered.size }
      return delivered.mode == .upscaleOnly && delivered.size == .small
        && (request.mode == .restore || request.mode == .restoreSoft)
    }
    guard canDegradeToDelivered(latest) else { return }
    // 新模型编译时旧模型仍可自行降档。回报没有请求编号，来源不明时只再确认一次最新选择。
    func isOlderCandidate(_ request: LineArtSettings) -> Bool {
      request != latest && canDegradeToDelivered(request)
    }
    let ambiguous = previous.map(isOlderCandidate) == true || active.pendingLineArt.contains(where: isOlderCandidate)
    active.pendingLineArt.removeAll()
    if ambiguous, setLineArt(latest) {
      active.pendingLineArt.insert(latest)
    } else {
      presentation.selectedLineArt = delivered
    }
  }

  func setRate(_ rate: Double) {
    guard rate.isFinite else { return }
    requestedRate = min(max(rate, supportedRates.lowerBound), supportedRates.upperBound)
    applyRequestedRate()
  }

  private func applyRequestedRate() {
    engine.setRate(Float(min(requestedRate, supportedRates.upperBound)))
  }

  /// 音频偏移（秒），正数让声音晚出。引擎在原生路径上为此原位重载一次。
  func setAudioDelay(_ seconds: Double) {
    let clamped = min(max(seconds, -Self.audioOffsetLimit), Self.audioOffsetLimit)
    guard clamped != active.audioDelay else { return }
    active.audioDelay = clamped
    engine.setAudioDelay(clamped)
  }

  /// 字幕延迟（秒），正数让字幕晚出。字幕仍由应用自己按片源时间绘制，调这个值不会重载片源。
  ///
  /// 往前调（负数）要引擎提前解码出还没播到的字幕：设 `maximumSubtitleAdvanceSeconds` 会立刻开启
  /// 前向预读（引擎在 `didSet` 里同步）。**只要负延迟保持不放回，这次播放剩余的时间里远端片源
  /// 都会被并发多读一遍**，不是一次性的代价；调回 0 或正数才停。文字字幕此后仍由主读取器提供，
  /// 停掉的是前向预读；图片轨（PGS 等）会在调回当下立刻按当前位置重建一次 15 秒落点补读，之后退回
  /// 「每次跳转落点补读 15 秒」的角色，也不是零成本。刚拖到负值的头几句仍可能要等读器追上。
  func setSubtitleDelay(_ seconds: Double) {
    let clamped = min(max(seconds, -Self.subtitleOffsetLimit), Self.subtitleOffsetLimit)
    if let trailerCaptions, !trailerCaptions.usesNative {
      trailerCaptions.setDelay(clamped)
      return
    }
    subtitles.delay = clamped

    let advance = clamped < 0 ? Self.subtitleOffsetLimit : 0
    if engine.maximumSubtitleAdvanceSeconds != advance {
      engine.maximumSubtitleAdvanceSeconds = advance
    }
  }

  /// 延迟随条目回到 0：换集、退出时把为负延迟打开的前向预读停掉，否则下一次载入会继续多读一遍远端片源。
  private func resetSubtitleAdvance() {
    if engine.maximumSubtitleAdvanceSeconds != 0 {
      engine.maximumSubtitleAdvanceSeconds = 0
    }
  }

  /// 测试用：当前向引擎声明的字幕前向预读窗口（秒）。
  var subtitleAdvanceSecondsForTesting: Double {
    engine.maximumSubtitleAdvanceSeconds
  }

  /// 只有菜单走这个入口。换音轨需要异步重建，不能把请求编号直接当成已选。
  @discardableResult
  func selectAudioTrack(_ id: Int) -> Bool {
    guard engine.videoRoute != .remoteBypass, audioTracks.contains(where: { $0.id == id }) else {
      return false
    }
    // 引擎出错后停在 `.error`，换轨请求会被直接丢掉；不能返回成功让调用方以为已经换过去了。
    guard status != .failed else { return false }
    if id == selectedAudioTrackID, active.pendingAudio == nil { return false }
    active.pendingAudio = PendingAudio(id: id, manual: true)
    engine.selectAudioTrack(index: id)
    return true
  }

  /// 引擎重建失败会先恢复旧轨号。自动校正和载入中看目标轨，载入返回后看实际轨，手动请求不重试。
  var failedAudioTrackID: Int? {
    if let pending = active.pendingAudio { return pending.manual ? nil : pending.id }
    if !active.isReturned, let forced = active.selection.forcedAudioStreamIndex { return Int(forced) }
    return selectedAudioTrackID ?? active.lastAudio.map(Int.init)
  }

  /// 失败列表只在当前文件、当前光盘标题的重载间传递。换集、换版、切标题都由新载入自然清空。
  func retryAudio(after failedID: Int, at position: Double) -> Bool {
    guard let payload = active.payload else { return false }
    active.failedAudioTrackIDs.insert(failedID)
    let candidates = audioTracks.filter { !active.failedAudioTrackIDs.contains($0.id) }
    let language = audioTracks.first(where: { $0.id == failedID }).map(TrackFeatures.init)?.language
    let preferred = language.flatMap { wanted in
      candidates.first { TrackSelectionPolicy.sameAudioLanguage(TrackFeatures($0).language, as: wanted) }
    }
    guard let next = preferred ?? candidates.first, let index = Int32(exactly: next.id) else { return false }

    if active.previousAudioLanguage == nil { active.previousAudioLanguage = language }
    Logger.warning("[Playback] 音频无输出，换音轨 \(failedID) -> \(next.id) 并重新载入")
    reload(payload, at: position, audioIndex: index)
    return true
  }

  /// 换轨请求本身不代表恢复成功。等新文件出画且引擎实际选中目标轨后，只通知一次。
  func consumeAudioLanguageChange() -> String? {
    guard let previous = active.previousAudioLanguage, active.isReturned, active.hasFirstFrame,
      isPlaybackReady, !presentation.hasDroppedAudio, active.pendingAudio == nil,
      let target = active.selection.forcedAudioStreamIndex, selectedAudioTrackID == Int(target),
      let index = audioTracks.firstIndex(where: { $0.id == Int(target) })
    else { return nil }
    active.previousAudioLanguage = nil
    let track = audioTracks[index]
    guard let language = TrackFeatures(track).language,
      !TrackSelectionPolicy.sameAudioLanguage(language, as: previous) else { return nil }
    return PlayerTrackLabel.text(for: track, index: index)
  }

  /// 实测片长让续播位置越界时，沿用当前管线的选轨结果和已经排除的音轨。
  func restartFromBeginning() {
    guard let payload = active.payload else { return }
    reload(payload, at: 0, audioIndex: active.selection.forcedAudioStreamIndex)
  }

  private func reload(_ payload: PlaybackPayload, at position: Double, audioIndex: Int32?) {
    var selection = active.selection
    selection.forcedAudioStreamIndex = audioIndex
    selection.memory.subtitleStyle = subtitleStyle
    let state = active.reloadState ?? ReloadState(
      subtitle: active.isReturned ? active.subtitleIntent : .automatic(excluding: []),
      disabledSubtitleID: disabledSubtitleTrackID,
      subtitleDelay: subtitles.delay, lineArtOverride: active.lineArtOverride)
    load(payload, startTime: position > 0 ? position : nil, selection: selection, autoplay: wantsPlayback, restoring: state)
  }

  #if TESTING
    /// 测试用：注入引擎的轨道表和当前音轨，替代真实引擎的读数。
    func setAudioTracksForTesting(_ tracks: [PlayerTrack], selected: Int?) {
      audioTracks = tracks
      selectedAudioTrackID = selected
      active.lastAudio = selected.flatMap(Int32.init(exactly:))
      scheduleUpdate()
    }
  #endif

  private func confirmAudioIfReady() {
    guard active.isReturned, isPlaybackReady else { return }
    if let pending = active.pendingAudio {
      if pending.id == selectedAudioTrackID,
        let track = audioTracks.first(where: { $0.id == pending.id })
      {
        active.pendingAudio = nil
        if pending.manual {
          confirmTracks(manual: .audio(track))
          return
        }
      } else if pending.sawLoading, active.hasVideoRoute {
        // 引擎完成重建并定下解码方式后仍回落到另一条音轨：结束等待、不写记忆，后续上报按实际音轨发送。
        // 暂停态走软件解码重建时会先就绪、稍后才定下解码方式并写回 `activeAudioTrackIndex`，
        // 解码方式未定前不能提前清空等待。
        active.pendingAudio = nil
      } else {
        return
      }
    }
    confirmTracks()
  }

  private var canConfirmInitialTracks: Bool {
    guard !active.didConfirmInitialTracks, active.isReturned, active.pendingAudio == nil,
      isPlaybackReady, presentation.loadingSubtitleTrackID == nil, case .settled = active.subtitleIntent
    else { return false }
    return true
  }

  /// 播放中改选只替换同类的面板选择。另一类仍在加载时，等它稳定后单独确认。
  private func confirmTracks(manual: ManualTrackChoice? = nil) {
    if let manual { active.selection.requested.removeRequest(for: manual) }
    if canConfirmInitialTracks {
      active.didConfirmInitialTracks = true
      let requested = confirmedRequests
      if manual == nil && requested.isEmpty { events.send((.tracksConfirmed(nil), generation)) }
      for choice in requested { events.send((.tracksConfirmed(choice), generation)) }
    }
    if let manual { events.send((.tracksConfirmed(manual), generation)) }
  }

  /// 起播前指定、现在确实在用的轨道。和播放中手动选的一样交给会话记下，自动选中的不算。
  private var confirmedRequests: [ManualTrackChoice] {
    let selection = active.selection
    var choices: [ManualTrackChoice] = []
    if let id = selection.requestedAudioID(tracks: audioTracks, map: active.trackMap), id == selectedAudioTrackID,
      let track = audioTracks.first(where: { $0.id == id })
    {
      choices.append(.audio(track))
    }
    if case .settled(let choice) = active.subtitleIntent,
      let requested = selection.requestedSubtitle(tracks: subtitleTracks, map: active.trackMap), requested.id == choice.id
    {
      choices.append(.subtitle(subtitleTracks.first { $0.id == requested.id }))
    }
    return choices
  }

  /// 重建期间引擎会暂时清空激活轨。已确认关闭、尚未决策和无法映射分别处理。
  var reportedTracks: PlaybackTrackIndices {
    guard active.isReturned else { return .init() }
    var indices = PlaybackTrackIndices()
    if active.pendingAudio == nil, isPlaybackReady {
      indices.audio = active.trackMap.serverIndex(selectedAudioTrackID, kind: .audio)
    }
    // 引擎暂时清空激活轨时，仍上报最近确认的整份选择。
    if case .settled(let choice) = active.subtitleIntent {
      indices.subtitle = choice.mode == .off ? -1 : active.trackMap.serverIndex(choice.id, kind: .subtitle)
    }
    return indices
  }

  /// 从「仅强制」切到「开」时要启用的字幕轨：
  /// 用完整图片轨过滤强制画面时保留当前轨（去掉过滤）；当前是独立强制轨时，按「开」的规则重新挑首选语言的完整轨。
  func fullSubtitleTrackID(fallback: Int?) -> Int? {
    if subtitles.forcedOnly {
      return presentation.selectedSubtitleTrackID ?? presentation.loadingSubtitleTrackID ?? fallback
    }
    var full = active.selection
    full.settings.mode = .on
    full.memory.subtitle = nil
    full.requested.subtitle = nil
    return full.subtitleDecision(tracks: subtitleTracks, map: active.trackMap).id ?? fallback
  }

  /// 手动选字幕失败时，连同上一次的强制字幕过滤方式一起恢复。
  func selectSubtitleTrack(_ id: Int?) {
    if let id {
      guard id != presentation.loadingSubtitleTrackID || presentation.subtitleMode == .forcedOnly else { return }
      guard subtitleTracks.contains(where: { $0.id == id }) else { return }
    }
    // 改选后旧解码结果不会再送达。尚未确认的文字文件不能留作下次选择的缓存。
    if let pending = presentation.loadingSubtitleTrackID, pending != id,
      active.registrations[pending]?.confirmed == false
    {
      discardTextSidecar(pending, on: engine)
    }
    if let id {
      applySubtitle(.manual(id: id, restore: active.subtitleIntent.confirmed ?? .off), on: engine)
    } else {
      closeSubtitles(on: engine, confirmInitial: false)
      confirmTracks(manual: .subtitle(nil))
    }
  }

  private func closeSubtitles(on engine: AetherEngine, confirmInitial: Bool = true) {
    cancelSubtitleDownload()
    active.subtitleIntent = .settled(.off)
    presentation.subtitleMode = .off
    presentation.loadingSubtitleTrackID = nil
    presentation.selectedSubtitleTrackID = nil
    engine.clearSubtitle()
    // 外挂还在加载时关字幕，引擎报回的空轨号会让 subtitleTrackDidChange 的「换轨」分支跳过清理，
    // 旧事件和投递结论会漏到下一次选轨；这里显式清掉。
    latestSubtitleCues = []
    sidecarASSHeader = nil
    hasOverlaySubtitleDelivery = false
    subtitles.forcedOnly = false
    if confirmInitial { confirmTracks() }
    refreshASSSubtitleRendering()
  }

  // MARK: - 字幕自带样式

  /// libass 用的字幕时间：连续片源时间减字幕偏移。
  var assSubtitleTime: Double { continuousSourceTime() - subtitles.delay }

  /// 逐帧可读的片源时间。`clock.$sourceTime` 只有约 10 Hz（原生）/ 4 Hz（软解），特效字幕会跳；
  /// 这里按播放路径直接读连续时钟，取不到时退回 `sourceTime`（它同时是跳转期间保持屏上帧的那份）。
  private func continuousSourceTime() -> Double {
    guard status != .seeking, !active.isSeeking, engine.sourceTimeFollowsPicture else {
      return latestSourceTime
    }
    if let timebase = engine.softwarePresentationTimebase {
      let seconds = CMTimebaseGetTime(timebase).seconds
      if seconds.isFinite { return seconds }
    }
    if let item = engine.currentAVPlayerItem {
      let seconds = item.currentTime().seconds
      if seconds.isFinite,
        let source = engine.presentationAxisMap.sourceSeconds(forItemSeconds: seconds)
      {
        return source
      }
    }
    return latestSourceTime
  }

  /// 当前字幕轨。外挂解码完成到确认选轨之间也要按目标轨解释，
  /// 否则原始 ASS 事件行会被当成纯文字发布出去。
  private var activeSubtitleTrack: PlayerTrack? {
    if let id = selectedSubtitleTrackID, let track = subtitleTracks.first(where: { $0.id == id }) {
      return track
    }
    if let id = presentation.loadingSubtitleTrackID {
      return subtitleTracks.first { $0.id == id }
    }
    return nil
  }

  private var availableASS: ASSSubtitleSelection.Decision {
    ASSSubtitleSelection.decision(
      styleEnabled: !assRendererCreationFailed, mode: subtitleMode, track: activeSubtitleTrack,
      sidecarHeader: sidecarASSHeader)
  }

  struct TextStyleMenu: Equatable {
    let trackID: Int
    let supportsEmbedded: Bool
    let selection: SubtitleTextStyle
  }

  /// 显示当前实际生效的样式。轨道还在切换或图片字幕没有可调整的文字时不显示菜单。
  var textStyleMenu: TextStyleMenu? {
    // 远程 HLS 的字幕由 AVPlayer 画（引擎把外挂注入成 WebVTT rendition）时改样式无效，偏好却会
    // 记进这一部片的记忆，所以不提供菜单。注入失败回退到应用绘制时引擎照常投递 cue，那时菜单仍然可用。
    // 用的是可观察的投递状态，外挂晚到后菜单会自己出现。
    if engine.videoRoute == .remoteBypass, !hasOverlaySubtitleDelivery { return nil }
    guard subtitleMode != .off, loadingSubtitleTrackID == nil, let track = activeSubtitleTrack,
      !track.isNativelyRenderedSubtitle, !TrackFeatures(track).isBitmap else { return nil }
    return TextStyleMenu(
      trackID: track.id, supportsEmbedded: availableASS != .none,
      selection: isRenderingASSSubtitle ? .embedded : .system(subtitleStyle.profileID))
  }

  /// 存储里可能有播放器不知道的值（刚迁移进来的系统样式）：同步过来，菜单和后续选择都按最新值。
  /// `prefersEmbedded` 保持不动，它是用户这次选择的结果，已经在播放器里生效。
  func adoptStoredStyle(_ style: SubtitleStylePreference) {
    var next = subtitleStyle
    next.profileID = style.profileID
    next.hasChosenSystemStyle = style.hasChosenSystemStyle
    if next != subtitleStyle { subtitleStyle = next }
  }

  @discardableResult
  func selectTextStyle(_ style: SubtitleTextStyle, trackID: Int) -> Bool {
    guard let menu = textStyleMenu, menu.trackID == trackID,
      style != .embedded || menu.supportsEmbedded else { return false }
    var next = subtitleStyle
    next.select(style, supportsEmbedded: menu.supportsEmbedded)
    let previous = subtitleStyle
    subtitleStyle = next
    if next.prefersEmbedded != previous.prefersEmbedded {
      updateASSRenderer()
      if style == .embedded, !isRenderingASSSubtitle {
        subtitleStyle = previous
        return false
      }
    }
    return true
  }

  /// 两种样式使用同一份带时间和偏移的快照。切样式只切绘制层，不需要重新选轨、加载或等下一句。
  private func refreshASSSubtitleRendering() {
    guard subtitleMode != .off, let track = activeSubtitleTrack else {
      // 原始事件可能先于轨道表送达。等能确定格式后再交给界面和读屏。
      subtitles.update(cues: [])
      stopASSSubtitleRendering()
      return
    }
    let header = track.assHeader ?? (track.isExternal ? sidecarASSHeader : nil)
    // 外挂轨只有两个信号：`TrackInfo.codec`（文件名/格式提示给的标签，可能撒谎）和脚本头
    // （引擎按真实格式解码后才会发布，头不是 UTF-8 时也没有）。两者都不可信时无法区分
    // 「标成 ASS 的纯文本」和「没有脚本头的真实 ASS」，这里按标签优先：
    // 前者的常见形态是正常句子，会按纯文本回退；只有恰好长成事件行的文本会被误读成 ASS。
    // 要彻底消掉这个取舍，需要引擎把真实解码格式暴露给宿主。
    if ASSSubtitleText.isASS(codec: track.codec) || header != nil {
      let resolution = ASSSubtitleText.resolution(header: header)
      subtitles.update(cues: latestSubtitleCues.compactMap { TimedSubtitle(assEvent: $0, resolution: resolution) })
    } else {
      subtitles.update(cues: latestSubtitleCues.map(TimedSubtitle.init))
    }
    updateASSRenderer()
  }

  private func updateASSRenderer() {
    switch subtitleStyle.prefersEmbedded ? availableASS : .none {
    case .none:
      stopASSSubtitleRendering()
    case .activate(let trackID, let header):
      if assRenderer == nil {
        guard let renderer = ASSPlaybackRenderer() else {
          assRendererCreationFailed = true
          Logger.warning("[Playback] libass 初始化失败，ASS 字幕改用系统样式")
          stopASSSubtitleRendering()
          return
        }
        renderer.setFonts(latestFontAttachments)
        assRenderer = renderer
      }
      guard let renderer = assRenderer else { return }
      let events = latestSubtitleCues.compactMap(ASSSubtitleEvent.init)
      if activeASSTrackID != trackID || activeASSHeader != header {
        activeASSTrackID = trackID
        activeASSHeader = header
        renderer.activate(header: header, events: events)
      } else {
        renderer.consume(events)
      }
      isRenderingASSSubtitle = true
    }
  }

  private func stopASSSubtitleRendering() {
    guard isRenderingASSSubtitle || activeASSTrackID != nil else { return }
    activeASSTrackID = nil
    activeASSHeader = nil
    assRenderer?.deactivate()
    isRenderingASSSubtitle = false
  }

  /// 新条目或停止播放时连 libass 库一起释放，字体等资源不跨条目留着。
  private func discardASSSubtitleRendering() {
    latestSubtitleCues = []
    hasOverlaySubtitleDelivery = false
    sidecarASSHeader = nil
    activeASSTrackID = nil
    activeASSHeader = nil
    isRenderingASSSubtitle = false
    assRenderer?.deactivate()
    assRenderer = nil
    latestFontAttachments = []
    latestSourceTime = 0
    assRendererCreationFailed = false
    videoStorageSize = .zero
    videoPixelAspect = 1
    subtitles.update(cues: [])
  }

  /// 引擎发布轨道编号时，动态加入的文字外挂还可能在解码，原生 HLS 视频也能走这条字幕路径。
  private func subtitleTrackDidChange(_ id: Int?, on engine: AetherEngine) {
    // 重建会先清空再恢复旧轨，不能用这些事件确认或结束尚未交给引擎的选择。
    guard subtitleDownload == nil else { return }
    // 外挂切轨时引擎先报新轨号，再清空旧的事件和脚本头，不能拿旧轨内容按新轨格式解释。
    if let previous = selectedSubtitleTrackID ?? loadingSubtitleTrackID, previous != id {
      latestSubtitleCues = []
      sidecarASSHeader = nil
      // 投递状态跟着当前轨走：注入给 AVPlayer 的轨不会投递字幕，从别的轨切回来时不能沿用上一轨的结论。
      hasOverlaySubtitleDelivery = false
    }
    active.subtitleLoadID = nil
    presentation.loadingSubtitleTrackID = nil
    if let id, waitsForTextSidecar(id, on: engine) {
      presentation.loadingSubtitleTrackID = id
      presentation.selectedSubtitleTrackID = nil
    } else if let id {
      confirmSubtitle(id)
    } else {
      presentation.selectedSubtitleTrackID = nil
      // 管线重建也会清空激活轨。只有显式关闭或确认新选择才能改变已确认的轨道。
    }
    refreshASSSubtitleRendering()
  }

  private func waitsForTextSidecar(_ id: Int, on engine: AetherEngine) -> Bool {
    guard active.videoRoute != .remoteBypass || active.registrations[id] != nil,
      let track = engine.subtitleTracks.first(where: { $0.id == engineID(id) })
    else { return false }
    return track.isExternal && ["subrip", "ass", "webvtt"].contains(track.codec)
  }

  private func confirmSubtitle(_ id: Int) {
    active.registrations[id]?.confirmed = true
    presentation.loadingSubtitleTrackID = nil
    presentation.selectedSubtitleTrackID = id
    let intent = active.subtitleIntent
    active.subtitleIntent = .settled(SubtitleChoice(
      id: id, mode: presentation.subtitleMode, filterImages: subtitles.forcedOnly))
    if case .manual(let requested, _) = intent, requested == id,
      let track = subtitleTracks.first(where: { $0.id == id })
    {
      confirmTracks(manual: .subtitle(track))
    } else {
      confirmTracks()
    }
    refreshASSSubtitleRendering()
  }

  private func subtitleLoadingDidChange(_ isLoading: Bool, on engine: AetherEngine) {
    guard subtitleDownload == nil, let id = presentation.loadingSubtitleTrackID,
      engine.activeSubtitleTrackIndex == engineID(id) else { return }
    if isLoading {
      active.subtitleLoadID = UUID()
      return
    }
    if let loadID = active.subtitleLoadID {
      // 引擎在完成文字外挂解码时一次性交付全文件的 cues，然后才结束 loading。
      // 即使当前播放位置没有字幕，这里仍然读得到该文件解出的全部字幕。
      let delivered = !engine.subtitleCues.isEmpty
      let loadGeneration = generation
      DispatchQueue.main.async { [weak self, weak engine] in
        guard let self, let engine, self.generation == loadGeneration,
          self.presentation.loadingSubtitleTrackID == id, self.active.subtitleLoadID == loadID,
          engine.activeSubtitleTrackIndex == self.engineID(id), !engine.isLoadingSubtitles else { return }
        self.active.subtitleLoadID = nil
        // 引擎直取的字幕在网络失败和解码失败时都会返回空结果。只有本地文件已确认下载成功。
        let failure: SubtitleLoadFailure = self.active.deferredSubtitles[id] == nil ? .unavailable : .invalid
        self.finishTextSidecar(id, delivered: delivered, on: engine, failure: failure)
      }
      return
    }
    if !engine.subtitleCues.isEmpty {
      confirmSubtitle(id)
    } else if active.videoRoute == .remoteBypass {
      // HLS 重建会把已登记的文字轨注入播放列表，在解码前就发布选中和 loading=false。
      // 未验证的文件等重建结束后从本地缓存重新登记，走能交付整份 cues 的动态轨。
      if active.registrations[id]?.confirmed == false, let track = active.deferredSubtitles[id] {
        downloadSubtitle(track, id: id)
      } else {
        confirmSubtitle(id)
      }
    }
  }

  private func discardTextSidecar(_ id: Int, on engine: AetherEngine) {
    guard let track = active.deferredSubtitles[id], let registered = active.registrations.removeValue(forKey: id)
    else { return }
    engine.removeExternalSubtitleTrack(id: registered.engineID)
    subtitleFiles?.discard(track)
  }

  private func finishTextSidecar(
    _ id: Int, delivered: Bool, on engine: AetherEngine, failure: SubtitleLoadFailure
  ) {
    if delivered {
      confirmSubtitle(id)
      return
    }
    diagnosticLog(.warning, "[Playback] 外挂字幕加载失败，\(failure.message)")
    discardTextSidecar(id, on: engine)
    switch active.subtitleIntent {
    case .automatic(var excluding):
      // 指定的字幕加载不出来要说一声，再照常换别的；自动选的那条换了不用说。
      if active.selection.requestedSubtitle(tracks: subtitleTracks, map: active.trackMap)?.id == id {
        presentation.subtitleSelectionFailure = .init(reason: failure)
      }
      excluding.insert(id)
      applySubtitle(.automatic(excluding: excluding), on: engine)
      return
    case .manual(_, let previous):
      presentation.subtitleSelectionFailure = .init(reason: failure)
      if let restore = previous.id, restore != id, subtitleTracks.contains(where: { $0.id == restore }) {
        applySubtitle(.restoring(previous), on: engine)
        return
      }
    case .settled:
      // 已生效的外挂字幕在管线重建（换音轨、回前台）时重载失败：提示并关闭，不回跳到更早弃用的轨道。
      presentation.subtitleSelectionFailure = .init(reason: failure)
    case .restoring:
      break
    }
    closeSubtitles(on: engine)
  }

  private func cancelSubtitleDownload() {
    subtitleDownload?.cancel()
    subtitleDownload = nil
    active.downloadedSubtitle = nil
  }

  /// 交接只会暂停旧引擎。下一次 load 接管或 stop 完成前，引擎仍可能重新打开旧字幕。
  func endFileRequests() {
    active.discReader?.close()
    active.videoReader?.retire()
    resumeTask?.cancel()
    resumeTask = nil
    active.resumeIntent = nil
    active.needsHeaderReload = false
    cancelSubtitleDownload()
    guard let files = subtitleFiles else { return }
    files.retire()
    retiredSubtitleFiles.append(files)
    subtitleFiles = nil
  }

  private func releaseRetiredFiles() {
    retiredSubtitleFiles.forEach { $0.close() }
    retiredSubtitleFiles.removeAll()
  }

  private func installSubtitleMenu(_ tracks: [TrackInfo]) {
    guard !active.deferredSubtitles.isEmpty else {
      subtitleTracks = tracks.map(PlayerTrack.init)
      return
    }
    let external = (active.payload?.externalSubtitles ?? []).enumerated().map { $0.element.menuTrack(at: $0.offset) }
    subtitleTracks = tracks.filter { !$0.isExternal }.map(PlayerTrack.init) + external
  }

  private func engineID(_ menuID: Int) -> Int { active.registrations[menuID]?.engineID ?? menuID }

  private func downloadSubtitle(_ track: ExternalSubtitle, id: Int) {
    presentation.loadingSubtitleTrackID = id
    subtitleDownload = Task { [weak self, generation, subtitleFiles] in
      let result: Result<URL, SubtitleLoadFailure>
      do {
        guard let subtitleFiles else { throw PlaybackError.notFound }
        result = .success(try await subtitleFiles.localFile(for: track))
      } catch {
        result = .failure(SubtitleLoadFailure(error))
      }
      guard let self, !Task.isCancelled, self.generation == generation else { return }
      self.active.downloadedSubtitle = (track, id, result)
      self.installDownloadedSubtitleIfReady()
    }
  }

  /// 引擎重建完成时会恢复重建前的外挂注册表。期间只保留下载结果，待新会话就绪再登记。
  private func installDownloadedSubtitleIfReady() {
    guard let (track, id, result) = active.downloadedSubtitle, active.isReturned,
      isPlaybackReady, !active.isFailureReported, resumeTask == nil, !active.needsHeaderReload,
      active.pendingAudio == nil, !needsVideoRestore else { return }
    // 移除 HLS 恢复的旧编号时会同步发布清轨事件。此时仍由 subtitleDownload 持有本次选择。
    if let previous = active.registrations.removeValue(forKey: id) {
      engine.removeExternalSubtitleTrack(id: previous.engineID)
    }
    active.downloadedSubtitle = nil
    subtitleDownload = nil
    presentation.loadingSubtitleTrackID = nil
    let file: URL
    switch result {
    case .success(let url): file = url
    case .failure(let reason):
      finishTextSidecar(id, delivered: false, on: engine, failure: reason)
      return
    }
    let actual = engine.addExternalSubtitleTrack(ExternalSubtitleTrack(
      url: file, name: track.title, language: track.language, isForced: track.isForced,
      isHearingImpaired: track.isHearingImpaired, isDefault: track.isDefault, httpHeaders: [:],
      formatHint: track.formatHint))
    active.registrations[id] = .init(engineID: actual.id)
    applySubtitle(active.subtitleIntent, on: engine)
  }

  /// 自动选轨、手动选择和重载走同一条路径。只有选轨失败才应用原来的模式和过滤方式。
  private func applySubtitle(_ intent: SubtitleIntent, on engine: AetherEngine) {
    let choice: SubtitleChoice
    switch intent {
    case .automatic(let excluding):
      choice = active.selection.subtitleDecision(tracks: subtitleTracks, map: active.trackMap, excluding: excluding)
    case .manual(let id, _):
      choice = SubtitleChoice(id: id, mode: .on)
    case .settled(let confirmed), .restoring(let confirmed):
      choice = confirmed
    }
    guard let id = choice.id else {
      closeSubtitles(on: engine)
      return
    }
    active.subtitleIntent = intent
    guard subtitleTracks.contains(where: { $0.id == id }) else {
      finishTextSidecar(id, delivered: false, on: engine, failure: .unavailable)
      return
    }
    cancelSubtitleDownload()
    if let subtitle = active.deferredSubtitles[id], active.registrations[id] == nil {
      downloadSubtitle(subtitle, id: id)
      return
    }
    presentation.subtitleMode = choice.mode
    subtitles.forcedOnly = choice.filterImages
    if presentation.selectedSubtitleTrackID == id {
      confirmSubtitle(id)
    } else if presentation.loadingSubtitleTrackID != id {
      engine.selectSubtitleTrack(index: engineID(id))
    }
    refreshASSSubtitleRendering()
  }

  /// 预告片的 HLS 轨道可能晚于载入完成。沿用正片的语言、强制轨和默认轨规则。
  func selectNativeTrailerSubtitle() {
    guard trailerCaptions?.usesNative == true, active.isReturned else { return }
    applySubtitle(.automatic(excluding: []), on: engine)
  }

  /// 跳到 `seconds`，等跳转落定（或被拒、卡住、被取代）后返回是否成功。一次只等一个跳转。
  func seek(to seconds: Double, discChapterID: Int? = nil) async -> Bool {
    #if TESTING
      if let seekRequestForTesting { return await seek(to: seconds, request: seekRequestForTesting) }
    #endif
    if let discChapterID {
      // 引擎会根据播放管线校正章节起点。无效编号没有跳转事件，不进入等待。
      guard engine.discChapters.contains(where: { $0.id == discChapterID }) else { return false }
      return await seek(to: seconds) { [engine] _ in engine.selectChapter(id: discChapterID) }
    }
    return await seek(to: seconds) { [engine] target in
      // AV1 软件路径需要指定精确模式，章节、片头和快进快退才能按指定位置落点。
      await engine.seek(to: target, exact: true)
    }
  }

  /// 回调可由测试驱动引擎事件的发布顺序。
  func seek(to seconds: Double, request: @escaping @MainActor (Double) async -> Void) async -> Bool {
    guard seconds.isFinite, !Task.isCancelled else { return false }
    resolveSeekWaiter(false)
    seekWaiterID &+= 1
    let id = seekWaiterID
    return await withTaskCancellationHandler {
      await withCheckedContinuation { continuation in
        // 原生跳转最坏约 44 秒才报卡住。只在引擎一直没有给出结果时使用这个兜底。
        let timeout = Task { [weak self] in
          guard (try? await Task.sleep(for: .seconds(60))) != nil, let self, self.seekWaiterID == id else { return }
          self.resolveSeekWaiter(false)
        }
        seekWaiter = SeekWaiter(continuation: continuation, timeout: timeout)
        Task { [weak self] in
          guard let self, self.seekWaiterID == id, self.seekWaiter != nil else { return }
          await request(seconds)
        }
      }
    } onCancel: {
      Task { @MainActor [weak self] in
        guard let self, self.seekWaiterID == id else { return }
        self.resolveSeekWaiter(false)
      }
    }
  }

  private func resolveSeekWaiter(_ succeeded: Bool) {
    guard let waiter = seekWaiter else { return }
    seekWaiter = nil
    waiter.timeout.cancel()
    waiter.continuation.resume(returning: succeeded)
  }

  // MARK: 引擎回调

  private func subscribe(to engine: AetherEngine, signals: EngineSignals) {
    receive(signals.sourceAuthorizationRefused ?? engine.sourceAuthorizationRefused) { player, status in
      guard player.active.isHandedToEngine, player.active.videoReader == nil else { return }
      player.routeCredentials?.refused(status, forCurrentHeaders: true)
    }
    // `@Published` 在赋值前发出新值：这里只用传进来的值，或合并到下一轮主线程再读引擎。
    receive(signals.state) { $0.engineStateWillChange(to: $1) }
    receive(engine.diagnostics.$liveTelemetry) { player, telemetry in
      guard let telemetry else {
        player.active.transfer = .init()
        return
      }
      let bytes = player.active.payload?.isNetworkSource == true
        ? player.active.readerBytes ?? telemetry.demuxerBytesFetched : nil
      player.active.transfer.record(
        route: player.active.videoRoute, sourceBytes: bytes, playerBytes: telemetry.networkTransferredBytes)
    }
    receive(signals.maxSupportedRate) { player, limit in
      let minimum = Self.defaultRates.lowerBound
      player.supportedRates = limit.isFinite ? minimum...max(minimum, Double(limit)) : Self.defaultRates
    }
    receive(signals.playbackRate) { $0.playbackRate = Double($1) }
    receive(signals.startupProgress) { player, progress in
      player.presentation.startupStage = progress?.stage
      player.active.diagnostics?.record(progress)
    }
    receive(signals.playbackPhase) { player, phase in
      let stall: SourceStall?
      if case .stalled(let reconnecting) = phase {
        stall = reconnecting ? .reconnecting : .exhausted
      } else {
        stall = nil
      }
      guard player.active.sourceStall != stall else { return }
      player.active.sourceStall = stall
      player.sourceStallChanged()
    }
    receive(signals.softwarePathEscalations) { $0.active.diagnostics?.record($1) }
    receive(signals.attachmentReadState) { $0.active.diagnostics?.record($1) }
    receive(signals.isSessionReady) { player, ready in
      player.active.isSessionReady = ready
      // 引擎可以在同一轮内拆除并重建会话，新画面不能沿用旧会话的截止时间。
      if !ready, !player.isOpeningSTRM { player.cancelStartupWait() }
      player.scheduleUpdate()
    }
    receive(signals.duration) { player, duration in
      player.active.duration = duration
      player.scheduleUpdate()
    }
    receive(signals.isSeeking) { player, seeking in
      player.active.isSeeking = seeking
      player.scheduleUpdate()
    }
    receive(signals.videoRoute) { $0.videoRouteDidChange($1) }
    receive(signals.mediaChapters) { $0.mediaChaptersDidChange($1) }
    receive(signals.discChapters) { player, chapters in
      player.active.discChapters = chapters
      player.scheduleUpdate()
    }
    receive(signals.discTitles) { player, titles in
      // 同条目重载（切标题、换音轨、回前台）期间引擎会先清空再回填；保留当前光盘列表避免工具栏按钮闪烁或丢焦点。
      if !titles.isEmpty {
        player.presentation.discTitles = titles
      } else if player.status == .idle {
        player.presentation.discTitles = []
      }
    }
    #if DEBUG || TESTING
    if UserDefaults.standard.bool(forKey: PlaybackPreferences.discScanDiagnosticsKey) {
      receive(signals.discScan) { player, report in
        player.active.discScan = report
        // stopInternal 先撤销就绪再发布 nil。播放中单独撤回的报告则立即移除。
        if report != nil || player.isPlaybackReady {
          player.presentation.discScan = report
        }
      }
    }
    #endif
    receive(signals.selectedDiscTitleID) { player, id in
      player.presentation.selectedDiscTitleID = id
      if let id { player.presentation.displayedDiscTitleID = id }
      player.scheduleUpdate()
    }
    for publisher in [
      engine.$isBuffering.map { _ in () }.eraseToAnyPublisher(),
      engine.$isSourceSeekable.map { _ in () }.eraseToAnyPublisher(),
      engine.$isAwaitingDisplaySwitch.map { _ in () }.eraseToAnyPublisher(),
      engine.$sourceVideoWidth.map { _ in () }.eraseToAnyPublisher(),
      engine.$sourceVideoHeight.map { _ in () }.eraseToAnyPublisher(),
      engine.$softwareDisplaySize.map { _ in () }.eraseToAnyPublisher(),
    ] {
      receive(publisher) { player, _ in player.scheduleUpdate() }
    }
    // 缓冲中 `isBuffering` 和时钟都不变，控制条的圆环只靠这个发布值刷新。引擎按缓冲变化的最小步长自己节流，
    // 这里只存下读数（结构体拷贝），刷新仍由 `scheduleUpdate` 合并到下一轮主线程。
    receive(signals.rebufferProgress) { player, progress in
      player.active.rebufferProgress = progress
      player.scheduleUpdate()
    }
    receive(engine.seekEvents) { $0.seekDidChange($1) }
    receive(engine.clock.$currentTime) { [weak engine] player, time in
      guard let engine else { return }
      player.clockDidChange(
        time, status: player.status, hasFirstFrame: player.active.hasFirstFrame,
        isSeeking: player.active.isSeeking, isBuffering: engine.isBuffering)
    }
    receive(engine.clock.$sourceTime) { $0.sourceTimeDidChange($1) }
    receive(signals.subtitleCues) { player, cues in
      player.latestSubtitleCues = cues
      if !cues.isEmpty { player.hasOverlaySubtitleDelivery = true }
      player.refreshASSSubtitleRendering()
    }
    receive(engine.$audioDelivery) { $0.audioDeliveryDidChange($1) }
    receive(signals.upscale) { player, status in
      guard player.active.isHandedToEngine else { return }
      player.upscaleDidChange(status)
    }
    receive(engine.$audioTracks) { player, tracks in
      player.audioTracks = tracks.map(PlayerTrack.init)
      player.scheduleUpdate()
    }
    receive(signals.subtitleTracks) { player, tracks in
      player.installSubtitleMenu(tracks)
      player.refreshASSSubtitleRendering()
      player.scheduleUpdate()
    }
    receive(signals.fontAttachments) { player, fonts in
      player.latestFontAttachments = fonts.map { ASSSubtitleFont(name: $0.filename, data: $0.data) }
      player.assRenderer?.setFonts(player.latestFontAttachments)
    }
    receive(signals.sidecarASSHeader) { player, header in
      player.sidecarASSHeader = header
      player.refreshASSSubtitleRendering()
    }
    receive(signals.hasFirstFrame.dropFirst()) { player, ready in
      player.active.hasFirstFrame = ready
      // 引擎载入开头先复位首帧；换光盘标题沿用这次起播的首帧记录（载入已返回过）。
      if !ready, player.active.returnedAt == nil { player.active.firstFrameAt = nil }
      if ready {
        if player.active.firstFrameAt == nil { player.active.firstFrameAt = .now }
        player.active.videoReader?.didPresentFirstFrame()
      }
      player.scheduleUpdate()
    }
    receive(signals.activeAudioTrackIndex) { player, id in
      if let id { player.active.lastAudio = Int32(exactly: id) }
      player.selectedAudioTrackID = id
      player.scheduleUpdate()
    }
    receive(signals.activeSubtitleTrackIndex ?? engine.$activeSubtitleTrackIndex.eraseToAnyPublisher()) { [weak engine] player, id in
      guard let engine else { return }
      if player.trailerCaptions != nil { player.scheduleUpdate() }
      if let id, !player.active.deferredSubtitles.isEmpty {
        if let menu = player.active.registrations.first(where: { $0.value.engineID == id })?.key {
          player.subtitleTrackDidChange(menu, on: engine)
          return
        }
        // 原生 HLS 字幕也使用合成编号。只接受此次载入的原生轨或已登记的外挂。
        guard player.subtitleTracks.contains(where: { $0.id == id && !$0.isExternal }) else { return }
      }
      player.subtitleTrackDidChange(id, on: engine)
    }
    receive(engine.$isLoadingSubtitles) { [weak engine] player, isLoading in
      guard let engine else { return }
      player.subtitleLoadingDidChange(isLoading, on: engine)
    }
    NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in self?.cancelStartupWait() }
      .store(in: &subscriptions)
    NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        guard let self, !self.active.isFailureReported else { return }
        self.scheduleUpdate()
        guard self.needsVideoRestore else { return }
        if self.active.resumeIntent == nil { self.active.resumeIntent = false }
        self.resumeIfNeeded()
      }
      .store(in: &subscriptions)
  }

  /// 引擎发来的状态、读数和事件都从这里收。新载入交给播放器之后、交给引擎之前（`load` 到下一轮主线程），
  /// 引擎还停在上一条目上，这时发来的都属于上一条目，一律不收：记进新载入或带着新代号发出，
  /// 新条目会读到旧的片长和就绪，上一条目的暂停、播完也会算到新条目头上。
  /// 引擎载入开头会同步停掉上一条目、复位这些读数并重新发布，交给引擎之后收到的都属于这次载入。
  private func receive<P: Publisher>(
    _ publisher: P, _ handler: @escaping @MainActor (AetherPlayer, P.Output) -> Void
  ) where P.Failure == Never {
    publisher.sink { [weak self] value in
      guard let self, !self.isAwaitingEngine else { return }
      handler(self, value)
    }
    .store(in: &subscriptions)
  }

  /// 有一次载入在等引擎接手。停止、换条目交接之后和首次载入之前没有载入在等（`payload` 为 nil），照常接收；
  /// 引擎内部重建（回前台、换音轨）不是新的载入，也照常接收。
  private var isAwaitingEngine: Bool { active.payload != nil && !active.isHandedToEngine }

  /// 引擎在同一次赋值里先改解码方式、再发换算好的章节；合并到下一轮主线程再发事件，界面读到的是两样都更新后的值。
  private func videoRouteDidChange(_ route: VideoRoute) {
    guard route != active.videoRoute else { return }
    active.videoRoute = route
    scheduleUpdate()
  }

  private func mediaChaptersDidChange(_ next: [ServerChapter]) {
    guard next != active.fileChapters else { return }
    active.fileChapters = next
    scheduleUpdate()
  }

  func audioDeliveryDidChange(_ delivery: AudioDelivery) {
    let dropped = delivery == .droppedNoPipeline
    if presentation.hasDroppedAudio != dropped { presentation.hasDroppedAudio = dropped }
  }

  /// 跳转时画面可能仍停在上一帧，字幕跟随引擎的片源时钟。
  func sourceTimeDidChange(_ time: Double) {
    latestSourceTime = time
    subtitles.update(time: time)
    trailerCaptions?.update(time: time)
  }

  /// 跳转目标照常给进度条。引擎可能先发布 deferred 目标再发「开始」，观看记录从请求发出时就开始等。
  /// 引擎在原位置重建（换音轨、调音频延迟、回前台）时会先把时钟清零，新条目出画面后才恢复，这段时间进度条停在原处。
  func clockDidChange(_ time: Double, status: Status, hasFirstFrame: Bool, isSeeking: Bool, isBuffering: Bool) {
    guard !active.validatingDisc else { return }
    let restoringPosition = active.reloadState != nil && (active.startTime ?? 0) > 0
    let isRebuilding = (active.isReturned || restoringPosition) && !hasFirstFrame && !isSeeking && seekWaiter == nil
    if !isRebuilding { positions.send(time) }
    guard time.isFinite, hasFirstFrame, !isSeeking, seekWaiter == nil else { return }
    // 切标题重载返回前拦截旧标题残留的时钟采样；返回后以引擎实际选中的标题为准，避免引擎夹取标题编号时永久阻塞进度确认。
    if active.payload?.discTitle != nil {
      guard active.isReturned else { return }
    }
    switch status {
    case .playing, .paused, .ended:
      events.send((.positionConfirmed(max(0, time), isPlaying: status == .playing && !isBuffering), generation))
    case .idle, .loading, .seeking, .failed: break
    }
  }

  private func setStatus(_ next: Status) {
    if active.validatingDisc && (next == .playing || next == .paused || next == .ended) { return }
    if next == .playing || next == .paused, wantsPlayback != (next == .playing) {
      presentation.wantsPlayback = next == .playing
    }
    guard status != next else { return }
    status = next
    isPlaying = next == .playing
    emit(.statusChanged(next))
    if !active.hasFirstFrame || active.videoRoute == .remoteBypass { scheduleUpdate() }
  }

  private func engineStateWillChange(to state: PlaybackState) {
    let next: Status
    switch state {
    case .idle: next = .idle
    case .loading: next = .loading
    case .playing: next = .playing
    case .paused: next = .paused
    case .seeking: next = .seeking
    case .ended:
      let revoked = active.payload?.disc?.revoked == true
      if let failure = active.discReader?.failure.error ?? (revoked ? DiscError.scope : nil) {
        reportFailure(PlaybackFailure(kind: "bdmv", message: failure.localizedDescription), generation: generation)
        next = .failed
      } else {
        next = .ended
      }
    case .error(let message):
      next = .failed
      // `errorInfo` 先于 `state` 赋值，这里读到的就是这次失败的。
      if active.isReturned {
        reportFailure(Self.failure(engine.errorInfo, message: message), generation: generation)
      }
    }
    if next == .loading, active.pendingAudio?.sawLoading == false {
      active.pendingAudio?.sawLoading = true
      active.needsHeaderReload = false
    }
    setStatus(next)
    #if DEBUG || TESTING
    if next == .failed || next == .idle {
      presentation.discScan = nil
    } else if presentation.discScan != nil {
      scheduleUpdate()
    }
    #endif
    if active.pendingAudio != nil || !active.didConfirmInitialTracks || active.downloadedSubtitle != nil { scheduleUpdate() }
  }

  private func loadDidReturn(_ loadGeneration: UInt64) {
    guard loadGeneration == generation else { return }
    releaseRetiredFiles()
    if active.returnedAt == nil { active.returnedAt = .now }
    if case .error(let message) = engine.state {
      reportFailure(Self.failure(engine.errorInfo, message: message), generation: loadGeneration)
      return
    }
    // 即使没有请求纯音频，探测不到视频轨时引擎也会自动走音频路线。
    if engine.playbackBackend == .audio {
      failStartup(kind: PlaybackFailureMessage.missingVideoKind)
      return
    }
    if case .id(let requested) = active.payload?.discTitle, presentation.selectedDiscTitleID != requested {
      Logger.warning(
        "[Playback] 请求的光盘标题 \(requested) 与引擎实际选中的标题 \(presentation.selectedDiscTitleID.map(String.init) ?? "无") 不一致")
      presentation.displayedDiscTitleID = presentation.selectedDiscTitleID
    }
    // 同盘重载期间 `signals.discTitles` 刻意保留旧列表防菜单闪烁；AetherEngine 在 `load` 返回前同步发布
    // 本次探测到的标题与选中编号，返回后若仍无选中标题（非光盘或未识别出标题），在此兜底清空残留列表。
    if presentation.selectedDiscTitleID == nil {
      presentation.discTitles = []
      presentation.displayedDiscTitleID = nil
    }
    #if DEBUG || TESTING
    presentation.discScan = active.discScan
    #endif
    if requestedRate != 1 { applyRequestedRate() }
    if !active.deferredSubtitles.isEmpty { installSubtitleMenu(engine.subtitleTracks) }
    if let source = active.selection.source {
      active.trackMap = PlaybackTrackIndexMap(
        source: source, external: active.payload?.externalSubtitles ?? [], audio: audioTracks, subtitles: subtitleTracks)
    }
    // 引擎的音轨重建在下一轮主线程开始，届时会一并保存刚选好的字幕。
    if active.pendingAudio == nil, engine.videoRoute != .remoteBypass,
      let id = active.selection.audioDecision(tracks: audioTracks, map: active.trackMap, selected: selectedAudioTrackID),
      id != selectedAudioTrackID {
      active.pendingAudio = PendingAudio(id: id, manual: false)
      engine.selectAudioTrack(index: id)
    }
    active.isReturned = true
    resumeIfNeeded()
    if let reload = active.reloadState {
      active.reloadState = nil
      setSubtitleDelay(reload.subtitleDelay)
      applySubtitle(reload.subtitle, on: engine)
    } else if trailerCaptions?.usesNative == false {
      closeSubtitles(on: engine)
    } else if case .automatic = active.subtitleIntent {
      applySubtitle(active.subtitleIntent, on: engine)
    }
    confirmAudioIfReady()
    scheduleUpdate()
  }

  /// 直链可能已经收到首包，但在打开容器或后续 Range 上停住。首帧前共用一次起播等待。
  private var isOpeningSTRM: Bool {
    active.isHandedToEngine && active.payload?.checksSTRMRedirects == true && active.firstFrameAt == nil
  }

  private var isWaitingForPlaybackStart: Bool {
    guard !active.isFailureReported,
      !isSeeking, !isAwaitingDisplaySwitch, UIApplication.shared.applicationState == .active
    else { return false }
    if isOpeningSTRM { return true }
    // 其他线路和同片重载仍从当前管线就绪后计时。
    guard active.isReturned, active.isSessionReady else { return false }
    switch status {
    case .playing, .paused: return !active.hasFirstFrame
    // 远端 HLS 可以已有画面但仍在等待 AVPlayer 开始播放，首帧到达不重置这段等待。
    case .loading: return active.videoRoute == .remoteBypass
    case .idle, .seeking, .ended, .failed: return false
    }
  }

  private func updateStartupWait() {
    guard isWaitingForPlaybackStart else {
      cancelStartupWait()
      return
    }
    guard active.startupWait == nil else { return }
    active.startupWait = Task { [weak self, generation, startupTimeout] in
      guard (try? await Task.sleep(for: startupTimeout)) != nil, !Task.isCancelled,
        let self, self.generation == generation else { return }
      self.active.startupWait = nil
      guard self.isWaitingForPlaybackStart else { return }
      self.failStartup(kind: self.active.hasFirstFrame
        ? PlaybackFailureMessage.playbackStartTimeoutKind : PlaybackFailureMessage.firstFrameTimeoutKind)
    }
  }

  private func cancelStartupWait() {
    active.startupWait?.cancel()
    active.startupWait = nil
  }

  private func failStartup(kind: String) {
    // 自动换版还要重新解析地址。先停掉仍在出声的引擎，保留本次载入的编号交给会话处理失败。
    reportFailure(PlaybackFailure(kind: kind, message: kind), generation: generation)
    if isOpeningSTRM, !active.isReturned {
      loadTask?.cancel()
      active.videoReader?.retire()
    }
    engine.stop(resetDisplayCriteria: false)
    setStatus(.failed)
  }

  private func loadDidFail(_ error: any Error, generation loadGeneration: UInt64) {
    if let error = error as? DiscError, generation == loadGeneration {
      active.discReader?.close()
      engine.stop(resetDisplayCriteria: false, finalTeardown: false)
      presentation.discTitles = []
      presentation.selectedDiscTitleID = nil
      presentation.displayedDiscTitleID = nil
      releaseRetiredFiles()
      reportFailure(PlaybackFailure(kind: "bdmv", message: error.localizedDescription), generation: loadGeneration)
      return
    }
    guard loadGeneration == generation else { return }
    releaseRetiredFiles()
    let info = engine.errorInfo
    reportFailure(Self.failure(info, message: info?.message ?? String(describing: error)), generation: loadGeneration)
  }

  private func reportFailure(_ failure: PlaybackFailure, generation failedGeneration: UInt64) {
    guard failedGeneration == generation, !active.isFailureReported else { return }
    cancelStartupWait()
    active.isFailureReported = true
    active.diagnostics?.finishLoad("失败")
    if let error = active.discReader?.failure.error {
      post(.failed(PlaybackFailure(kind: "bdmv", message: error.localizedDescription)), generation: failedGeneration)
    } else {
      post(.failed(active.videoReader?.failure ?? failure), generation: failedGeneration)
    }
  }

  private static func failure(_ info: PlaybackErrorInfo?, message: String) -> PlaybackFailure {
    PlaybackFailure(
      kind: info?.kind.rawValue, underlyingDomain: info?.underlyingDomain, underlyingCode: info?.underlyingCode,
      ffmpegErrorCode: info?.ffmpegErrorCode, message: info?.message ?? message)
  }

  private func scheduleUpdate() {
    guard !isUpdateScheduled else { return }
    isUpdateScheduled = true
    DispatchQueue.main.async { [weak self] in
      MainActor.assumeIsolated {
        guard let self else { return }
        self.isUpdateScheduled = false
        #if DEBUG || TESTING
        // 引擎内部换轨或回前台不走 loadDidReturn。合并同一轮的回填后再确认清单是否已撤回。
        if self.presentation.discScan != nil, self.active.discScan == nil,
          self.isPlaybackReady, self.active.hasVideoRoute {
          self.presentation.discScan = nil
        }
        #endif
        self.updateStartupWait()
        self.refreshVideoSize()
        self.confirmAudioIfReady()
        self.resumeIfNeeded()
        self.installDownloadedSubtitleIfReady()
        self.events.send((.updated, self.generation))
      }
    }
  }

  /// 画面尺寸：软件解码路径用它实际显示的尺寸，原生路径用编码尺寸乘像素宽高比。
  private func refreshVideoSize() {
    let coded = CGSize(width: CGFloat(engine.sourceVideoWidth), height: CGFloat(engine.sourceVideoHeight))
    subtitles.codedVideoSize = coded
    if videoStorageSize != coded { videoStorageSize = coded }
    let pixelAspect = CGFloat(engine.sourceVideoPixelAspectRatio)
    if pixelAspect.isFinite, pixelAspect > 0, videoPixelAspect != pixelAspect {
      videoPixelAspect = pixelAspect
    }
    let size =
      engine.softwareDisplaySize
      ?? CGSize(width: coded.width * CGFloat(engine.sourceVideoPixelAspectRatio), height: coded.height)
    if videoSize != size { videoSize = size }
  }

  /// Deferred 交接会结束旧编号，随后才开始实际跳转。只有实际落定才向命令调用方返回成功。
  func seekDidChange(_ event: SeekEvent) {
    if event.outcome == .began { events.send((.seekStarted, generation)) }
    if case .landed(let time) = event.outcome, time.isFinite {
      events.send((.seekLanded(max(0, time)), generation))
    }
    guard let waiter = seekWaiter, event.origin != .nativeScrub else { return }
    guard let awaitedEventID = waiter.eventID else {
      switch event.outcome {
      case .began:
        seekWaiter?.eventID = event.id
      case .rejected:
        resolveSeekWaiter(false)
      case .landed, .stalled, .superseded:
        break
      }
      return
    }
    guard event.id == awaitedEventID else { return }
    switch event.outcome {
    case .landed(let time):
      // 暂停时落点可能是最后一次位置通知。只更新进度条，观看记录仍等播放时钟确认。
      if time.isFinite, !active.validatingDisc { positions.send(max(0, time)) }
      resolveSeekWaiter(true)
    case .superseded where event.origin == .deferred: seekWaiter?.eventID = nil
    case .stalled, .rejected, .superseded: resolveSeekWaiter(false)
    case .began: break
    }
  }

  /// 片源参数和播放状况，界面显示时每秒读一次。没就绪时为 nil：引擎还停在上一条目或正在重建，读数不属于当前画面。
  func readMediaInfo() -> PlaybackMediaInfo? {
    guard isPlaybackReady, active.hasVideoRoute, let payload = active.payload else { return nil }
    typealias Info = PlaybackMediaInfo
    var info = Info()

    let width = Int(engine.sourceVideoWidth)
    let height = Int(engine.sourceVideoHeight)
    let isInterlaced = engine.sourceVideoScan.isInterlaced
    info.video.title = Info.videoTitle(
      width: width, height: height, range: engine.sourceVideoFormat, dolbyVisionProfile: engine.sourceDVProfile,
      isInterlaced: isInterlaced)
    info.video.size = Info.size(width: width, height: height)
    if isInterlaced { info.video.scan = "隔行扫描" }
    info.video.codec = Info.videoCodec(
      engine.sourceVideoCodecName, bitDepth: engine.sourceVideoStreamFormat?.bitDepth)
    info.video.frameRate = Info.frameRate(engine.sourceVideoFrameRate)
    info.video.bitrate = Info.bitrate(Double(engine.sourceVideoBitrate))
    info.video.decoding = Info.decoding(engine.activeVideoDecoder)
    info.video.setDynamicRange(
      engine.dynamicRangeState, conversion: engine.dolbyVisionConversion, fold: engine.dolbyVisionFoldState)
    info.video.upscale = Info.upscale(
      to: active.isUpscaleDisabled ? nil : engine.activeUpscale?.targetSize, wasDisabled: active.isUpscaleDisabled)

    if let track = engine.audioTracks.first(where: { $0.id == selectedAudioTrackID }) {
      info.audio = Info.Audio(
        format: Info.audioFormat(track), channels: Info.channels(track),
        name: Info.audioName(PlayerTrack(track)),
        bitrate: Info.bitrate(Double(track.bitrate)),
        output: Info.audioOutput(engine.audioDelivery, track: track, pipeline: engine.activeAudioDecoder))
    } else if hasDroppedAudio {
      info.audio = Info.Audio(output: Info.Audio.unplayable)
    }
    // 外挂字幕选中后要先下载，这期间已经算开着。
    let subtitleID = loadingSubtitleTrackID ?? selectedSubtitleTrackID
    if let index = subtitleTracks.firstIndex(where: { $0.id == subtitleID }) {
      let track = subtitleTracks[index]
      info.subtitle = Info.Subtitle(
        name: PlayerTrackLabel.name(for: track, index: index), format: Info.subtitleFormat(track))
    } else if !subtitleTracks.isEmpty {
      info.subtitle = .off
    }
    info.container = Info.container(engine.sourceContainerFormat)
    info.audioTrackCount = audioTracks.count
    info.subtitleTrackCount = subtitleTracks.count

    let telemetry = engine.liveTelemetry
    if active.videoRoute != .audio {
      info.bitrate = Info.bitrate(telemetry?.instantBitrateMbps.map { $0 * 1_000_000 }) ?? "—"
      info.droppedFrames = telemetry?.droppedFrameCount.map { "\($0)" } ?? "—"
    }
    info.buffered = Info.buffered(until: engine.clock.bufferedPosition, from: engine.clock.currentTime)
    info.setTransfer(
      route: active.videoRoute, isNetworkSource: payload.isNetworkSource, transfer: active.transfer,
      readerBytes: active.readerBytes, cachedBytes: telemetry?.cachedBytes, hits: telemetry?.softwareCacheSeekHits,
      misses: telemetry?.softwareCacheSeekMisses)
    info.memory = Info.memory(Info.memoryFootprint())
    return info
  }

  #if TESTING
    var engineAudioDelayForTesting: Double { engine.audioDelaySeconds }
    var hasTelemetryForTesting: Bool { engine.liveTelemetry != nil }
    var sampledSourceBytesForTesting: Int64? { active.transfer.bytesFetched(for: active.videoRoute) }

    /// 模拟引擎重建管线时清空激活字幕轨，保留用户的字幕选择。
    func clearEngineSubtitleForTesting() { engine.clearSubtitle() }

    /// 复现 HLS 重建时对已注册轨道先清空再恢复、尚未等待注入字幕就发布 false 的顺序。
    func replayInjectedSubtitleForTesting(_ id: Int) -> Bool {
      guard engine.activeSubtitleTrackIndex == engineID(id) else { return false }
      subtitleTrackDidChange(nil, on: engine)
      subtitleTrackDidChange(id, on: engine)
      subtitleLoadingDidChange(false, on: engine)
      return true
    }

    /// 测试用：在当前位置重建引擎管线（模拟换音轨或回前台恢复）。
    func reloadAtCurrentPositionForTesting() async throws {
      try await engine.reloadAtCurrentPosition()
    }

    /// 测试用：这次载入已经交给引擎（引擎已开始停掉上一条目、载入这一条）。
    var isHandedToEngineForTesting: Bool { active.isHandedToEngine }

    /// 测试用：真实引擎在测试地址上载入不会返回，也读不到片长。把当前这次载入记为已返回并报出 `duration`，
    /// 只作用于这一次载入：之后的 `load`、换条目交接和停止都会换掉它。
    func settleLoadForTesting(duration: Double) {
      active.isReturned = true
      active.duration = duration
    }
  #endif
}

extension PlayerTrack {
  @MainActor static func externalSubtitleID(at offset: Int) -> Int {
    AetherEngine.externalSubtitleTrackIDBase + offset
  }

  fileprivate init(_ track: TrackInfo) {
    self.init(
      id: track.id,
      title: Self.title(
        fromEngineName: track.name, language: track.language, codec: track.codec, isExternal: track.isExternal),
      language: track.language, codec: track.codec, isDefault: track.isDefault, isForced: track.isForced,
      isExternal: track.isExternal, isHearingImpaired: track.isHearingImpaired,
      isCommentary: track.isCommentary, isVisualImpaired: track.isVisualImpaired,
      channels: track.channels > 0 ? track.channels : nil, assHeader: track.assHeader,
      isNativelyRenderedSubtitle: track.isNativelyRenderedSubtitle)
  }
}

// MARK: - 字幕

/// 此刻要显示的字幕：引擎交来的字幕（按片源时间戳）减去字幕偏移后，和画面的片源时间比。
/// 片源时间约每秒更新 10 次；显示的字幕没变时不发布，界面不跟着重建。
@MainActor
@Observable
final class SubtitlePresentation {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  private(set) var snapshot: SubtitleSnapshot?
  /// 仅在用完整的 PGS / DVD 轨代替独立强制轨时开启。读屏和系统上报也共用过滤后的快照。
  @ObservationIgnored var forcedOnly = false {
    didSet { if forcedOnly != oldValue { refresh() } }
  }

  /// 字幕偏移（秒），正数让字幕晚出。
  @ObservationIgnored var delay: Double = 0 {
    didSet { refresh() }
  }
  /// 视频的编码尺寸。图片字幕的位置按字幕画布给出，要先换算到画面上。
  @ObservationIgnored var codedVideoSize: CGSize = .zero {
    didSet { if codedVideoSize != oldValue { refresh() } }
  }
  @ObservationIgnored private var cues: [TimedSubtitle] = []
  @ObservationIgnored private var time: Double = 0

  func update(cues: [TimedSubtitle]) {
    self.cues = cues
    refresh()
  }

  func update(time: Double) {
    self.time = time
    refresh()
  }

  func reset() {
    cues = []
    forcedOnly = false
    delay = 0
    if snapshot != nil { snapshot = nil }
  }

  private func refresh() {
    let now = time - delay
    var next = SubtitleSnapshot()
    for cue in cues where cue.start <= now && now < cue.end {
      switch cue.content {
      case .text(let text):
        if !forcedOnly { next.texts.append(text) }
      case .ass(let event):
        if !forcedOnly, let cue = event.cue ?? event.fallbackCue { next.texts.append(cue) }
      case .image(let id, let image, let position, let canvas, let recognizedText, let isForced):
        guard !forcedOnly || isForced else { continue }
        next.images.append(
          SubtitleSnapshot.ImageCue(
            id: id, image: image,
            frame: Self.pictureFrame(of: position, canvas: canvas, codedVideo: codedVideoSize),
            recognizedText: recognizedText, isForced: isForced))
      }
    }
    let shown = next.isEmpty ? nil : next
    if snapshot != shown { snapshot = shown }
  }

  /// 图片字幕在画面里的归一化位置。字幕画布按宽度对齐、上下居中放到编码画面上，再按编码画面归一化；
  /// 画布或画面尺寸未知时当作画布就是画面。
  nonisolated static func pictureFrame(of position: CGRect, canvas: CGSize, codedVideo: CGSize) -> CGRect {
    guard canvas.width > 0, canvas.height > 0, codedVideo.width > 0, codedVideo.height > 0 else { return position }
    let scale = codedVideo.width / canvas.width
    let canvasHeight = canvas.height * scale
    let top = (codedVideo.height - canvasHeight) / 2
    return CGRect(
      x: position.minX,
      y: (top + position.minY * canvasHeight) / codedVideo.height,
      width: position.width,
      height: position.height * canvasHeight / codedVideo.height)
  }
}

/// 引擎交来的一条字幕：片源时间戳上的起止，和文字或图片内容。
nonisolated struct TimedSubtitle {
  enum Content {
    case text(SubtitleSnapshot.TextCue)
    case ass(ASSSubtitleText.Event)
    /// `position` 按字幕画布归一化，`canvas` 是画布的编码像素尺寸（未知时为零）。
    /// `recognizedText` 是引擎读出的字幕文字，没开识别或还没读出来时为 nil。
    /// `isForced` 是片源标在图片上的强制标记。
    case image(
      id: Int, image: CGImage, position: CGRect, canvas: CGSize, recognizedText: String?, isForced: Bool)
  }

  let start: Double
  let end: Double
  let content: Content
}

extension TimedSubtitle {
  init(_ cue: SubtitleCue) {
    start = cue.startTime
    end = cue.endTime
    content = Self.content(of: cue)
  }

  /// 引擎交来的内容按原样映射：纯文字、它自己解析好的富文本，或图片。
  private static func content(of cue: SubtitleCue) -> Content {
    switch cue.body {
    case .text(let text):
      return .text(
        SubtitleSnapshot.TextCue(
          id: cue.id, spans: [SubtitleSpan(text: text)], alignment: cue.placement?.alignment,
          position: cue.placement?.position))
    case .richText(let runs):
      return .text(
        SubtitleSnapshot.TextCue(
          id: cue.id, spans: runs.map(SubtitleSpan.init), alignment: cue.placement?.alignment,
          position: cue.placement?.position))
    case .image(let image):
      return .image(
        id: cue.id, image: image.cgImage, position: image.position, canvas: image.canvasSize,
        recognizedText: image.recognizedText?.text, isForced: cue.isForced)
    }
  }
}

extension SubtitleSpan {
  fileprivate init(_ run: SubtitleTextRun) {
    self.init(
      text: run.text, color: run.color.map { Color(red: $0.r, green: $0.g, blue: $0.b) }, isBold: run.isBold,
      isItalic: run.isItalic, isUnderlined: run.isUnderlined, isStruckThrough: run.isStruckThrough)
  }
}

extension TimedSubtitle {
  @MainActor
  init?(assEvent cue: SubtitleCue, resolution: CGSize) {
    start = cue.startTime
    end = cue.endTime
    guard case .text(let raw) = cue.body else {
      // 引擎已经按真实格式解析好的富文本（外挂标注错、真实是 SRT 时走的就是这条路）和图片，
      // 带着自己的样式和定位，直接照用，不能因为选错解析分支就整句丢掉。
      content = Self.content(of: cue)
      return
    }
    content = .ass(
      ASSSubtitleText.Event(
        id: cue.id, raw: raw, resolution: resolution,
        alignment: cue.placement?.alignment, position: cue.placement?.position))
  }
}

extension ASSSubtitleEvent {
  init?(_ cue: SubtitleCue) {
    guard case .text(let raw) = cue.body else { return nil }
    text = raw
    start = cue.startTime
    end = cue.endTime
  }
}

// MARK: - 日志

/// AetherEngine 里 FFmpeg 报的警告和错误转给当前播放会话写日志（见 `PlaybackSession.recordEngineLog`）。
/// 引擎的日志回调是全局的，在解封装、本地服务器等线程上调用，不能阻塞，所以转到主线程再交给会话。
/// 原生帧观察只取停顿和恢复，其余引擎流水日志需要时用 Console.app 按 `de.superuser404.AetherEngine` 看。
enum PlaybackEngineLog {
  private static weak var sink: PlaybackSession?
  private static var isInstalled = false

  static func attach(_ session: PlaybackSession) {
    sink = session
    guard !isInstalled else { return }
    isInstalled = true
    EngineLog.structuredHandler = { @Sendable line, category, _ in
      // 原生帧观察器在主线程同步上报。直接归到当前载入，不让旧回调排队跨过换集。
      if category == .engine, line.hasPrefix("[NativeVideoFrames] event="), Thread.isMainThread {
        MainActor.assumeIsolated { sink?.player?.recordNativeFrame(line) }
        return
      }
      guard category == .ffmpeg else { return }
      DispatchQueue.main.async {
        MainActor.assumeIsolated { sink?.recordEngineLog(line) }
      }
    }
  }

  static func bindSource(to player: AetherPlayer) {
    guard sink?.player === player else { return }
    let record = player.recordSource
    SourceNetworkDiagnostics.handler = { event in
      if let sample = PlaybackSourceSample(event) { record(sample) }
    }
  }

  static func detach(_ session: PlaybackSession) {
    guard sink === session else { return }
    sink = nil
    SourceNetworkDiagnostics.handler = nil
  }

  /// 引擎写系统日志时只认得出 `api_key` 这类常见密钥名，服务器主机名、设备标识和请求头里的凭据会原样留下。
  /// 起播时把播放内容里这几样登记给引擎遮盖，返回登记成功的值，停止或换条目时交回 `unregister`。
  static func register(secretsIn payload: PlaybackPayload, routeKind: PlaybackRouteKind, redactPath: Bool = false) -> [String] {
    secrets(in: payload, routeKind: routeKind, redactPath: redactPath).filter { EngineLog.registerSecret($0) }
  }

  nonisolated static func unregister(_ secrets: [String]) {
    secrets.forEach { EngineLog.unregisterSecret($0) }
  }

  nonisolated static func redacted(_ message: String) -> String {
    EngineLog.redacted(PlaybackLog.redacted(message))
  }

  /// 遮盖视频和字幕的主机名、敏感参数和请求头凭据，以及可能携带凭据的 STRM 路径。
  /// 普通请求头（`User-Agent`、`Referer` 等）不是密钥，不登记。
  nonisolated static func secrets(in payload: PlaybackPayload, routeKind: PlaybackRouteKind, redactPath: Bool = false) -> [String] {
    var seen = Set<String>()
    var values: [String] = []
    func add(_ next: [String]) {
      for value in next where !value.isEmpty && seen.insert(value).inserted { values.append(value) }
    }
    // 按读取方式逐种登记；加新的读取方式时编译器会要求在这里决定遮盖哪些值，不能静默漏掉主机名。
    switch payload.media {
    case .discDirectory: break
    case .url(let url, _):
      let includesPath = switch routeKind {
      case .strmDirect: true
      case .mediaServer, .moviePilotProxy: redactPath || payload.isM3UReplay
      }
      if includesPath {
        // STRM 和临时播放清单的访问令牌可能只在路径里。引擎也会单独输出文件名。
        add([url.absoluteString])
        let path = url.path(percentEncoded: true)
        if !path.isEmpty, path != "/" {
          add([path, url.path(percentEncoded: false), url.lastPathComponent])
        }
      } else if url.query != nil {
        add([url.absoluteString])
      }
      add(secrets(in: url))
    }
    add(sensitiveHeaderValues(payload.headers))
    for (key, value) in payload.headers where key.lowercased() == "cookie" {
      add(value.split(separator: ";").compactMap { pair in
        let parts = pair.split(separator: "=", maxSplits: 1)
        return parts.count == 2 ? parts[1].trimmingCharacters(in: .whitespaces) : nil
      })
    }
    for subtitle in payload.externalSubtitles {
      add(secrets(in: subtitle.url))
      add(sensitiveHeaderValues(subtitle.headers ?? [:]))
    }
    return values
  }

  /// 流地址里不该进系统日志的值：主机名、设备标识和访问密钥。
  nonisolated static func secrets(in url: URL) -> [String] {
    let sensitiveKeys: Set<String> = ["deviceid", "api_key", "x-emby-token", "x-mediabrowser-token", "x-plex-token", "token", "signature", "sign", "sig", "x-amz-signature", "access_token"]
    let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
    let values = query.filter { sensitiveKeys.contains($0.name.lowercased()) }.compactMap(\.value)
    var seen = Set<String>()
    return ([url.host(percentEncoded: false)].compactMap { $0 } + values)
      .filter { !$0.isEmpty && seen.insert($0).inserted }
  }

  /// 请求头里带凭据的头（大小写不敏感）。
  nonisolated private static let sensitiveHeaderNames: Set<String> = [
    "x-trial-ticket", "cookie", "authorization", "x-emby-token", "x-mediabrowser-token", "token", "x-api-key", "x-emby-authorization", "x-plex-token",
  ]

  nonisolated private static func sensitiveHeaderValues(_ headers: [String: String]) -> [String] {
    headers.filter { sensitiveHeaderNames.contains($0.key.lowercased()) }.map(\.value)
  }
}
