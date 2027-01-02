import AetherEngine
import Darwin
import Foundation

/// 「媒体信息」面板显示的内容，读一次播放器得到一份。
/// 都是写好的文字：每秒读一次，文字没变时整份相等，界面不重算。不适用的项为 nil，等待采样的读数用「—」占位。
nonisolated struct PlaybackMediaInfo: Equatable {
  struct Video: Equatable {
    /// 清晰度和动态范围，如「4K 杜比视界」。
    var title: String?
    var size: String?
    /// 隔行扫描的片源才有，逐行扫描不提。
    var scan: String?
    var codec: String?
    var frameRate: String?
    var bitrate: String?
    /// 硬件解码还是软件解码。
    var decoding: String?
    /// 播放器送出的信号和电视是否确认，独立于片源格式与转换。
    var output: String?
    var conversion: String?
    /// 「超分辨率」正在放大到的尺寸；这部片没有放大时为 nil。
    var upscale: String?

    mutating func setDynamicRange(
      _ state: VideoDynamicRangeState, conversion: DolbyVisionConversion?, fold: DolbyVisionFoldState?
    ) {
      switch state {
      case .confirmed(let format): output = PlaybackMediaInfo.rangeName(format)
      case .unconfirmedSent(let format): output = PlaybackMediaInfo.rangeName(format) + "（待确认）"
      }
      switch conversion {
      case nil:
        self.conversion = nil
      case .hdr10PlusToProfile81:
        self.conversion = "HDR10+ → 杜比视界 P8.1"
      case .profile7ToProfile81:
        let status: String? = switch fold {
        case .active: "增强中"
        case .off(.loadOption): "已关闭"
        case .off: "未启用"
        case .notBuilt: "不可用"
        case .notApplicable: "不适用"
        case .paused: "已暂停"
        case .failed: "增强失败"
        case nil: nil
        }
        self.conversion = "P7 → P8.1" + (status.map { " · FEL " + $0 } ?? "")
      }
    }
  }

  struct Audio: Equatable {
    var format: String?
    var channels: String?
    var name: String?
    var bitrate: String?
    var output: String?

    /// 引擎放不出声音、只播画面时的 `output`。软件解码仍会给出选中的音轨，原生路径一条都不给。
    static let unplayable = "无法播放"
    var isUnplayable: Bool { output == Self.unplayable }
  }

  struct Subtitle: Equatable {
    var name: String
    var format: String?

    static let off = Subtitle(name: "未开启")
  }

  var video = Video()
  var audio: Audio?
  /// 片源没有字幕时为 nil，有字幕但没开时是 `off`。
  var subtitle: Subtitle?
  var container: String?
  var fileSize: String?
  var audioTrackCount = 0
  var subtitleTrackCount = 0
  /// 从哪里取流，见 `PlaybackRoute.sourceDescription`。
  var source: String?
  var bitrate: String?
  var buffered: String?
  var sourceBytes: String?
  var downloadSpeed: String?
  var downloadSpeedTitle = "下载速度"
  var localThroughput: String?
  var cacheSize: String?
  var cacheHits: String?
  var droppedFrames: String?
  var memory: String?

  var audioTracks: String? { audioTrackCount > 0 ? "\(audioTrackCount) 条音轨" : nil }
  var subtitleTracks: String? { subtitleTrackCount > 0 ? "\(subtitleTrackCount) 条字幕" : nil }

  var waitingForReadings: Self {
    var info = self
    if bitrate != nil { info.bitrate = "—" }
    if downloadSpeed != nil { info.downloadSpeed = "—" }
    if localThroughput != nil { info.localThroughput = "—" }
    return info
  }

  /// 按引擎每秒发布的累计字节算速率。取样跟随数据到达，打开面板或重复读取不会改变采样间隔。
  struct Transfer {
    private var previous: (time: ContinuousClock.Instant, route: VideoRoute, source: Int64?, local: Int64?)?
    private var download: Double?
    private var local: Double?

    func bytesFetched(for route: VideoRoute) -> Int64? {
      previous?.route == route ? previous?.source : nil
    }

    mutating func record(
      route: VideoRoute, sourceBytes: Int64?, playerBytes: Int64?, at time: ContinuousClock.Instant = .now
    ) {
      // 只有系统直接播放远端 HLS 时，AVPlayer 拉取的才是片源。
      let source = route == .remoteBypass ? playerBytes : sourceBytes
      let loopback = route == .loopback ? playerBytes : nil
      defer { previous = (time, route, source, loopback) }
      func rate(_ total: Int64?, since old: Int64?) -> Double? {
        guard let previous, previous.route == route, let total, let old, old >= 0, total > old else { return nil }
        let elapsed = previous.time.duration(to: time).seconds
        guard elapsed > 0, elapsed < 2 else { return nil }
        return Double(total - old) * 8 / elapsed
      }
      download = rate(source, since: previous?.source)
      local = rate(loopback, since: previous?.local)
    }

    func rates(for route: VideoRoute, at time: ContinuousClock.Instant = .now) -> (download: Double?, local: Double?) {
      guard let previous, previous.route == route, previous.time.duration(to: time) < .seconds(2) else { return (nil, nil) }
      return (download, local)
    }
  }
}

// MARK: - 文字

nonisolated extension PlaybackMediaInfo {
  @MainActor mutating func setTransfer(
    route: VideoRoute, isNetworkSource: Bool, transfer: Transfer, readerBytes: Int64? = nil,
    cachedBytes: Int64?, hits: UInt64?, misses: UInt64?, at time: ContinuousClock.Instant = .now
  ) {
    // 引擎就绪和首份采样可以分开发生，按取流方式决定哪些行适用。
    let hasCache = route == .loopback || route == .software
    let hasDownload = isNetworkSource && (hasCache || route == .remoteBypass)
    let rates = transfer.rates(for: route, at: time)
    let readerTotal = route == .remoteBypass ? nil : readerBytes
    let bytesFetched = readerTotal ?? transfer.bytesFetched(for: route)
    downloadSpeed = hasDownload ? Self.bitrate(rates.download) ?? "—" : nil
    localThroughput = route == .loopback ? Self.bitrate(rates.local) ?? "—" : nil
    sourceBytes = hasDownload ? bytesFetched.flatMap { $0 > 0 ? $0.formattedBytes() : nil } ?? "—" : nil
    cacheSize = hasCache ? cachedBytes.flatMap { $0 >= 0 ? $0.formattedBytes() : nil } ?? "—" : nil
    cacheHits = nil
    if route == .software, let hits, let misses, hits <= UInt64.max - misses, hits + misses > 0 {
      cacheHits = "跳转命中 \(hits)/\(hits + misses)"
    }
  }

  static func videoTitle(
    width: Int, height: Int, range: VideoFormat, dolbyVisionProfile: Int? = nil, isInterlaced: Bool = false
  ) -> String? {
    guard width > 0, height > 0 else { return nil }
    // 上下有黑边的片源高度不足，按宽度算；像素不是正方形的片源宽度不足（1440 × 1080、2880 × 2160），按高度算。
    let resolutionWidth = max(width, height * 16 / 9)
    // 版本菜单把 1440p 归在 1080p 里，这里下面就写着实际尺寸，要分开。
    var resolution =
      (2500..<3800).contains(resolutionWidth)
      ? "1440p" : PlaybackVersionPolicy.Resolution(width: resolutionWidth)?.menuLabel ?? "\(height)p"
    if isInterlaced, resolution.hasSuffix("p") { resolution = resolution.dropLast() + "i" }
    let profile = range == .dolbyVision ? dolbyVisionProfile.map { "P\($0)" } : nil
    return [resolution, rangeName(range), profile].compactMap { $0 }.joined(separator: " ")
  }

  static func size(width: Int, height: Int) -> String? {
    width > 0 && height > 0 ? "\(width) × \(height)" : nil
  }

  /// `target`：正在放大到的尺寸，没有放大时为 nil。`wasDisabled`：引擎放大跟不上帧率时自己关掉过，之后按原尺寸输出。
  static func upscale(to target: CGSize?, wasDisabled: Bool) -> String? {
    guard let target else { return wasDisabled ? "超分已自动关闭" : nil }
    return size(width: Int(target.width), height: Int(target.height)).map { "超分到 \($0)" }
  }

  static func rangeName(_ range: VideoFormat) -> String {
    switch range {
    case .sdr: "SDR"
    case .hdr10: "HDR10"
    case .hdr10Plus: "HDR10+"
    case .dolbyVision: "杜比视界"
    case .hlg: "HLG"
    }
  }

  static func videoCodec(_ codec: String?, bitDepth: Int?) -> String? {
    guard let codec = codec?.nilIfBlank else { return nil }
    let name =
      switch codec.lowercased() {
      case "h264": "H.264"
      case "mpeg2video": "MPEG-2"
      case "mpeg4": "MPEG-4"
      case "vc1": "VC-1"
      default: codec.uppercased()
      }
    return [name, bitDepth.flatMap { $0 > 0 ? "\($0) bit" : nil }].compactMap { $0 }.joined(separator: " ")
  }

  static func frameRate(_ value: Double?) -> String? {
    guard let value, value.isFinite, value > 0 else { return nil }
    return "\(value.formatted(.number.precision(.fractionLength(0...3)))) 帧/秒"
  }

  static func bitrate(_ bitsPerSecond: Double?) -> String? {
    // 片源里写的码率可能是乱填的数，超出整数范围时不显示。
    guard let value = bitsPerSecond.flatMap({ Int(exactly: $0.rounded()) }), value > 0 else { return nil }
    return value.formatted(.bitRate)
  }

  /// 引擎只公开解码器名，硬解、软解写在末尾。
  static func decoding(_ decoder: String?) -> String? {
    guard let decoder else { return nil }
    if decoder.hasSuffix("(HW)") { return "硬件解码" }
    if decoder.hasSuffix("(SW)") { return "软件解码" }
    return nil
  }

  /// 编码是解码器的名字（DTS 是 `dca`，MP3 是 `mp3float`），DTS-HD、TrueHD 全景声只写在档次里。
  static func audioFormat(_ track: TrackInfo) -> String? {
    audioFormat(
      codec: track.codec, profile: track.profile, isObjectAudio: isObjectAudio(track), isDTSX: track.isDTSX)
  }

  private static func audioFormat(codec: String, profile: String?, isObjectAudio: Bool, isDTSX: Bool) -> String? {
    switch codec.lowercased() {
    case "", "unknown": return nil
    case "truehd": return isObjectAudio ? "TrueHD 全景声" : "TrueHD"
    case "eac3": return isObjectAudio ? "E-AC-3 全景声" : "E-AC-3"
    case "ac3": return "AC-3"
    case "dca", "dts":
      if isDTSX { return "DTS:X" }
      return profile.flatMap { $0.hasPrefix("DTS") ? $0 : nil } ?? "DTS"
    case "aac_latm": return "AAC"
    case let codec where codec.hasPrefix("pcm_"): return "PCM"
    case let codec where codec.hasSuffix("float"): return codec.dropLast("float".count).uppercased()
    case let codec: return codec.uppercased()
    }
  }

  /// 与音轨菜单一致，先用片源写的标题：国语和粤语常常都标成「中文」，只有标题分得清。
  @MainActor static func audioName(_ track: PlayerTrack) -> String? {
    track.title ?? PlayerTrackLabel.languageName(track.language == "und" ? nil : track.language)
  }

  /// 带对象的音轨：杜比全景声和 DTS:X。
  static func isObjectAudio(_ track: TrackInfo) -> Bool {
    track.isAtmos || track.isDTSX || track.profile?.localizedCaseInsensitiveContains("atmos") == true
  }

  static func channels(_ track: TrackInfo) -> String? { channels(track.channels, layout: track.channelLayout) }

  private static func channels(_ count: Int, layout: String?) -> String? {
    switch count {
    case ...0: return nil
    case 1: return "单声道"
    case 2: return "立体声"
    default: break
    }
    // 布局可能带后缀，如「5.1(side)」。
    if let layout = layout?.prefix(while: { $0.isNumber || $0 == "." }), layout.contains(".") {
      return "\(layout) 声道"
    }
    return switch count {
    case 6: "5.1 声道"
    case 8: "7.1 声道"
    default: "\(count) 声道"
    }
  }

  /// `pipeline`：引擎写的声音处理过程，如「TrueHD → FLAC bridge」，转成了什么格式只写在这里面。
  /// 有些 E-AC-3 全景声在系统解码器里没有声音，引擎改放 5.1 核心声道，这时仍报原样输出，也只有这里看得出来。
  static func audioOutput(_ delivery: AudioDelivery, track: TrackInfo, pipeline: String?) -> String? {
    let format: String?
    switch delivery {
    case .streamCopy: return pipeline?.contains("5.1 core") == true ? "只输出 5.1 声道，没有全景声" : "原样输出"
    case .droppedNoPipeline: return Audio.unplayable
    case .none, .noAudioInSource, .playerManaged: return nil
    case .decoded: format = "PCM"
    case .bridged:
      format = [("EAC3", "E-AC-3"), ("FLAC", "FLAC"), ("PCM", "PCM")]
        .first { pipeline?.contains("→ \($0.0)") == true }?.1
    }
    // 本应用没开引擎的对象渲染组件，转换后只剩声道。
    if isObjectAudio(track) { return format.map { "转为 \($0) 普通环绕声" } ?? "转为普通环绕声" }
    return format.map { "转为 \($0)" } ?? "转换后输出"
  }

  static func subtitleFormat(_ track: PlayerTrack) -> String? {
    let format: String? =
      switch track.codec.lowercased() {
      case "", "unknown": nil
      case "subrip", "srt": "SRT"
      case "ass", "ssa": "ASS"
      case "pgssub", "hdmv_pgs_subtitle": "PGS"
      case "dvdsub", "dvd_subtitle", "vobsub": "VobSub"
      case "webvtt", "vtt": "WebVTT"
      case "mov_text": "MP4 字幕"
      case "dvbsub", "dvb_subtitle": "DVB 字幕"
      case let codec where codec.contains("teletext"): "图文电视字幕"
      case let codec: codec.uppercased()
      }
    let parts = [format, track.isForced ? "强制" : nil, track.isExternal ? "外挂" : nil].compactMap { $0 }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }

  static func container(_ container: String?) -> String? {
    guard let container = container?.nilIfBlank else { return nil }
    if let image = ServerMediaSource.discImageFormat(container) { return "\(image.uppercased()) 原盘" }
    if container.lowercased() == "bluray" { return "蓝光原盘" }
    if container.lowercased() == "mpegts" { return "TS" }
    return PlaybackVersionPolicy.fileExtension(for: container).uppercased()
  }

  /// `opened`：引擎打开文件后认出的格式。服务器写的更细（MOV 和 MP4、WebM 和 MKV 分得开），有就用服务器的。
  /// STRM 只是链接文件，不是视频的格式。
  static func container(_ declared: String?, opened: String?) -> String? {
    declared?.lowercased() == "strm" ? opened : container(declared) ?? opened
  }

  /// 服务器没给时可能是 0；STRM 给的可能是链接文件自己的大小（几百字节），不是视频的。
  @MainActor static func fileSize(_ bytes: Int64?) -> String? {
    guard let bytes, bytes >= 1_048_576 else { return nil }
    return bytes.formattedBytes()
  }

  static func buffered(until end: Double, from position: Double) -> String? {
    guard let duration = Int(exactly: (end - position).rounded(.towardZero)) else { return nil }
    if duration >= 3600 { return "\(duration / 3600) 小时 \(duration / 60 % 60) 分" }
    if duration >= 60 { return "\(duration / 60) 分 \(duration % 60) 秒" }
    return "\(max(0, duration)) 秒"
  }

  static func memory(_ bytes: UInt64?) -> String? {
    bytes.map { "\($0 / 1_048_576) MB" }
  }

  /// 本 App 占用的内存，与 Xcode 显示、系统判断是否关闭 App 用的是同一个值；引擎给的是常驻内存，口径不同。
  static func memoryFootprint() -> UInt64? {
    var info = task_vm_info_data_t()
    var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<integer_t>.size)
    let result = withUnsafeMutablePointer(to: &info) {
      $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
        task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
      }
    }
    return result == KERN_SUCCESS ? info.phys_footprint : nil
  }
}

// MARK: - 起播前

/// 单集面板里的说明，只有服务器给的参数，缺的项不写。
@MainActor
extension PlaybackMediaInfo {
  /// `isBrief`：菜单里一行放不下全部，只留区分版本最有用的几项。
  static func versionDetail(_ source: ServerMediaSource, isBrief: Bool = false) -> String? {
    let video = source.video
    // 版本名里已经写了「杜比视界」时不重复。
    let range = source.dynamicRange.map(rangeName).flatMap { source.name?.contains($0) == true ? nil : $0 }
    let codec = videoCodec(video?.codec, bitDepth: video?.bitDepth)
    let size = fileSize(source.fileSize)
    if isBrief { return joined([range, codec, size]) }
    return joined([
      range, codec, Self.size(width: video?.width ?? 0, height: video?.height ?? 0),
      video?.isInterlaced == true ? "隔行扫描" : nil, frameRate(video?.frameRate),
      bitrate(video?.bitrate.map(Double.init)), size,
    ])
  }

  static func trackDetail(_ track: ServerTrack) -> String? {
    switch track.kind {
    case .audio:
      let profile = track.profile
      let isDTSX = profile?.localizedCaseInsensitiveContains("DTS:X") == true
      let format = audioFormat(
        codec: track.codec ?? "", profile: profile,
        isObjectAudio: isDTSX || profile?.localizedCaseInsensitiveContains("atmos") == true, isDTSX: isDTSX)
      return joined([
        language(of: track), format, channels(track.channels ?? 0, layout: track.channelLayout),
        bitrate(track.bitrate.map(Double.init)),
      ])
    case .subtitle:
      return joined([
        language(of: track), subtitleFormat(PlayerTrack(track, id: 0)), track.isHearingImpaired == true ? "听障" : nil,
      ])
    }
  }

  /// 轨道名用了片源写的标题时补上语言；标题里已经有的不重复。
  private static func language(of track: ServerTrack) -> String? {
    guard let title = track.title, track.language != "und",
      let language = PlayerTrackLabel.languageName(track.language), !title.contains(language)
    else { return nil }
    return language
  }

  private static func rangeName(_ range: PlaybackVersionPolicy.DynamicRange) -> String {
    switch range {
    case .sdr: "SDR"
    case .hdr: "HDR"
    case .hdr10: "HDR10"
    case .hdr10Plus: "HDR10+"
    case .hlg: "HLG"
    case .dolbyVision: "杜比视界"
    }
  }

  private static func joined(_ parts: [String?]) -> String? {
    let parts = parts.compactMap { $0 }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }
}

extension MediaSession {
  /// 此刻的媒体信息；播放器还没就绪（起播、重建中）时为 nil。不向服务器发请求。
  func readMediaInfo() -> PlaybackMediaInfo? {
    guard var info = enginePlayer.readMediaInfo() else { return nil }
    info.container = PlaybackMediaInfo.container(playbackItem?.mediaSource.container, opened: info.container)
    // 起播时随片源一起读到的，这里不再向服务器要。
    info.fileSize = PlaybackMediaInfo.fileSize(playbackItem?.mediaSource.fileSize)
    if trial != nil {
      // 这里只能测量电视收到的视频数据，和下载器从 BT 网络获取分片的速度无关。
      info.source = enginePlayer.trialRead == nil ? "边下边播插件" : "已整理文件"
      info.downloadSpeedTitle = "取流速度"
    } else {
      info.source = librarySession?.sourceDescription
    }
    if let captions = overlayCaptions {
      info.subtitle = captions.label.map { captions.enabled ? .init(name: $0) : .off }
      info.subtitleTrackCount = info.subtitle == nil ? 0 : 1
    }
    return info
  }
}
