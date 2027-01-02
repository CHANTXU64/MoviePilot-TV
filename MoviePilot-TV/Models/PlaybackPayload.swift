import Foundation

/// 一次播放交给播放器的内容：地址、请求头、光盘标题和外挂字幕。
/// Emby 直连只有地址（密钥在地址 query 里）；请求头、光盘标题和外挂字幕由各服务器连接按需填写。
nonisolated struct PlaybackPayload: Sendable, Equatable {
  enum Media: Sendable, Equatable {
    /// 按地址读取：本地文件、HTTP 地址。
    /// 仅当直连地址指向服务器明确声明的本地文件时携带媒体源编号。换线路时重新确认。
    case url(URL, verifiedMediaSourceID: String? = nil)
    case discDirectory(BluRayDisc)
  }

  /// 选轨来源只对正片有效。网络预读按本次播放入口和原始容器判断，独立进度和盘内切标题也保留。
  enum Origin: Sendable, Equatable {
    case standalone
    case library(container: String?)
    case trial(length: Int64)
  }

  var media: Media
  var origin: Origin = .standalone
  /// 仅在边下边播时指定。文件总长来自已核实的打开回执，所有读取都必须匹配。
  var trialLength: Int64? {
    guard case .trial(let length) = origin else { return nil }
    return length
  }

  var supportsNetworkReadAhead: Bool {
    guard !isM3UReplay else { return false }
    return switch origin {
    case .standalone: false
    case .library(let container): !Self.isPlaylist(container: container, url: url)
    case .trial: true  // 插件提供的是支持 Range 的单个视频文件。
    }
  }

  /// 仅供多版本代理使用。与所选版本等大的文件、未知大小均不参与判断。
  var otherVersionSizes: Set<Int64> = []
  /// HTTP 点播打开片源时等待首字节的秒数，nil 沿用引擎默认值。
  var firstByteTimeout: TimeInterval? = nil
  /// 初次取流无响应时，引擎再次尝试读取和确认文件大小的预算。
  var sizeProbeTimeout: TimeInterval? = nil
  /// Emby 从 STRM 文件解析的地址，每次 HTTP 跳转都要重新检查目标。
  var checksSTRMRedirects = false
  /// 视频请求头。Emby 为空（密钥在地址 query 里）；需要同源凭据的路由在这里放认证头。
  var headers: [String: String] = [:]
  /// M3U 回看可能是无后缀的 HLS。引擎需要原始 URL 才能解析相对分片和识别清单。
  var isM3UReplay = false
  /// 光盘标题，nil = 主正片。
  var discTitle: DiscTitle? = nil
  /// 外挂字幕。
  var externalSubtitles: [ExternalSubtitle] = []

  /// 按地址播放的地址；不是按地址读取的方式为 nil。
  var url: URL? {
    switch media {
    case .url(let url, _): url
    case .discDirectory: nil
    }
  }

  var disc: BluRayDisc? {
    if case .discDirectory(let value) = media { return value }
    return nil
  }

  /// MoviePilot 蓝光目录经网络分段读取，没有单一的视频 URL。
  var isNetworkSource: Bool {
    switch media {
    case .url(let url, _): ["http", "https"].contains(url.scheme?.lowercased() ?? "")
    case .discDirectory: true
    }
  }

  /// 服务器可能只在容器或最终选中的线路地址上标明播放列表。
  static func isPlaylist(container: String?, url: URL? = nil) -> Bool {
    ["m3u8", "m3u", "hls"].contains(container?.lowercased() ?? "")
      || ["m3u8", "m3u"].contains(url?.pathExtension.lowercased() ?? "")
  }
}

/// 光盘里的一个标题：按播放列表名或标题编号指定。
nonisolated enum DiscTitle: Sendable, Equatable {
  case playlist(String)
  case id(Int)
}

/// 一条外挂字幕。
nonisolated struct ExternalSubtitle: Sendable, Equatable {
  enum Delivery: Sendable, Equatable {
    case engine
    /// 选中后由 TV 下载，只向引擎登记本地文件。编号用于同文件内复用与重开时重识别。
    case download(id: String)
  }

  let url: URL
  let title: String?
  let language: String?
  let isForced: Bool
  let isHearingImpaired: Bool
  let isDefault: Bool
  /// nil = 同源时继承视频请求头（引擎规则）；`[:]` = 明确不继承。
  let headers: [String: String]?
  /// 地址看不出格式时的扩展名提示（srt、ass、vtt、ssa）。
  let formatHint: String?
  /// 服务器上的流序号。用于选轨和上报，不交给引擎。
  let serverStreamIndex: Int?
  let delivery: Delivery

  var downloadID: String? {
    guard case .download(let id) = delivery else { return nil }
    return id
  }

  init(
    url: URL, title: String? = nil, language: String? = nil, isForced: Bool = false,
    isHearingImpaired: Bool = false, isDefault: Bool = false, headers: [String: String]? = nil,
    formatHint: String? = nil, serverStreamIndex: Int? = nil, delivery: Delivery = .engine
  ) {
    self.url = url
    self.title = title
    self.language = language
    self.isForced = isForced
    self.isHearingImpaired = isHearingImpaired
    self.isDefault = isDefault
    self.headers = headers
    self.formatHint = formatHint
    self.serverStreamIndex = serverStreamIndex
    self.delivery = delivery
  }
}
