import Foundation

/// 直播从哪里来。
nonisolated enum LiveTVSource: Codable, Equatable, Sendable {
  /// 用户自己填的 M3U 播放列表。
  case playlist(LiveTVPlaylistAddress)
  /// MoviePilot 里配置的 Emby，按配置名称找。
  case emby(server: String)
  case dispatcharr(DispatcharrServer)

  enum Kind: CaseIterable, Hashable, Sendable {
    case playlist, emby, dispatcharr

    var title: String {
      switch self {
      case .playlist: "M3U 播放列表"
      case .emby: "Emby"
      case .dispatcharr: "Dispatcharr"
      }
    }
  }

  /// 去掉密钥后的样子，也就是存到本地的样子。
  var withoutSecrets: LiveTVSource {
    guard case .dispatcharr(let server) = self else { return self }
    return .dispatcharr(DispatcharrServer(address: server.address))
  }

  var kind: Kind {
    switch self {
    case .playlist: .playlist
    case .emby: .emby
    case .dispatcharr: .dispatcharr
    }
  }
}

/// 播放列表的地址，节目单可以不填（用播放列表自带的）。
nonisolated struct LiveTVPlaylistAddress: Codable, Equatable, Sendable {
  var playlist = ""
  var guide = ""

  var playlistURL: URL? { Self.url(from: playlist) }
  /// 填了节目单就只用它，没填用播放列表里写的。
  var guideURL: URL? { Self.url(from: guide) }

  /// 遥控器输入网址很慢，省略的 `http://` 替用户补上。
  static func url(from text: String) -> URL? {
    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return nil }
    let address = trimmed.contains("://") ? trimmed : "http://\(trimmed)"
    guard let url = URL(string: address), let scheme = url.scheme?.lowercased(),
      scheme == "http" || scheme == "https", url.host()?.isEmpty == false
    else { return nil }
    return url
  }
}

nonisolated struct DispatcharrServer: Codable, Equatable, Sendable {
  var address = ""
  /// 只存在钥匙串里，不跟着地址写进偏好设置和本地缓存。
  var apiKey = ""

  init(address: String = "", apiKey: String = "") {
    self.address = address
    self.apiKey = apiKey
  }

  private enum CodingKeys: String, CodingKey { case address }

  init(from decoder: Decoder) throws {
    address = try decoder.container(keyedBy: CodingKeys.self).decode(String.self, forKey: .address)
  }

  /// 已存的密钥只对原地址有效，改端口或反代前缀也要重新输入。
  func resolved(using saved: LiveTVSource?) -> Self {
    var result = self
    result.apiKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
    if result.apiKey.isEmpty, case .dispatcharr(let server) = saved, let baseURL, baseURL == server.baseURL {
      result.apiKey = server.apiKey
    }
    return result
  }

  var baseURL: URL? { MediaServerBaseURL.normalized(address).flatMap { MediaServerBaseURL.httpURL($0.absoluteString) } }
}

/// 一个频道的一条播放线路。
nonisolated struct LiveTVStream: Codable, Hashable, Sendable {
  /// 要服务器现开的频道没有固定地址，为 nil。
  let url: URL?
  /// 播放列表给线路起的名字；没有时界面按顺序叫「线路 1」。
  let label: String?
  let headers: [String: String]
  /// 不能回看时为 nil。
  var replay: LiveTVReplay? = nil
}

nonisolated struct LiveTVChannel: Codable, Hashable, Identifiable, Sendable {
  /// 媒体服务器上的频道用服务器的编号。播放列表里的用分组和频道名：地址会随播放列表更新，不能拿来认频道；
  /// 地方台常有同名频道，所以带上分组。
  let id: String
  let name: String
  let groups: [String]
  let logo: URL?
  /// 播放列表里的 `tvg-id` 和 `tvg-name`，用来对节目单。Dispatcharr 的频道用它给的节目单编号。
  let guideID: String?
  let guideName: String?
  /// 至少一条。同一分组里同名的几条地址合并成一个频道的多条线路。
  var streams: [LiveTVStream]

  func streamTitle(at index: Int) -> String {
    streams.indices.contains(index) ? streams[index].label ?? "线路 \(index + 1)" : "线路 \(index + 1)"
  }
}

nonisolated struct LiveTVPlaylist: Equatable, Sendable {
  let channels: [LiveTVChannel]
  /// 播放列表自带的节目单地址。
  let guideURLs: [URL]
  /// 频道能看，但有一部分信息没有读到，过一会儿要再读。
  var isIncomplete = false
}

nonisolated struct LiveTVProgram: Codable, Hashable, Sendable {
  /// 媒体服务器上的节目编号，预约录制要用。
  var id: String? = nil
  let title: String
  let subtitle: String?
  let overview: String?
  let category: String?
  let start: Date
  let end: Date

  func isAiring(at now: Date) -> Bool { start <= now && now < end }

  func progress(at now: Date) -> Double {
    let length = end.timeIntervalSince(start)
    return length > 0 ? min(1, max(0, now.timeIntervalSince(start) / length)) : 0
  }
}

/// 直播页左侧的分类。
nonisolated enum LiveTVCategory: Hashable, Sendable {
  case favorites
  case all
  case group(String)

  var title: String {
    switch self {
    case .favorites: "收藏"
    case .all: "全部"
    case .group(let name): name
    }
  }
}

nonisolated enum LiveTVSourceError: Error, Equatable {
  case invalidAddress
  case unreachable
  case refused(status: Int)
  case tooLarge
  case notPlaylist
  /// 填的是某个频道自己的播放地址，不是频道列表。
  case singleStream
  case emptyPlaylist
  case unreadableGuide
  /// 媒体服务器给出的原因，直接显示。
  case server(String)
  /// 改动已经发出，但没有收到答复。
  case unconfirmed
  case recordingChanged
  case seriesPartiallyCancelled
  case notFound

  var message: String {
    switch self {
    case .invalidAddress: "地址不正确，请填写 http 或 https 开头的网址"
    case .unreachable: "连不上这个地址，请检查网址和网络"
    case .refused(let status): "服务器拒绝了请求（\(status)），请检查网址是否过期"
    case .tooLarge: "文件太大，无法载入"
    case .notPlaylist: "这个地址返回的不是 M3U 播放列表"
    case .singleStream: "这是单个频道的播放地址，请填写包含频道列表的 M3U 地址"
    case .emptyPlaylist: "播放列表里没有频道"
    case .unreadableGuide: "节目单格式无法识别，请使用 XMLTV 节目单"
    case .server(let message): message
    case .recordingChanged: "录制状态已变化，请确认最新的预约后再操作"
    case .seriesPartiallyCancelled: "整剧规则已取消，部分预约未能确认取消，请在录像列表中查看"
    case .unconfirmed: "没有收到服务器的答复，不确定有没有成功，请查看录像列表"
    case .notFound: "服务器上找不到这一项，请更新后重试"
    }
  }

  static func message(for error: Error) -> String {
    switch error {
    case let error as LiveTVSourceError: error.message
    case let error as MediaServerError: PlaybackError.message(for: error)
    case let error as PlaybackError: PlaybackError.message(for: error)
    default: "载入失败，请稍后再试"
    }
  }
}
