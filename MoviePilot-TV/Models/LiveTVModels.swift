import Foundation

/// 用户填的直播源：一个 M3U 播放列表，节目单可以不填（用播放列表自带的）。
nonisolated struct LiveTVSource: Codable, Equatable, Sendable {
  var playlist: String
  var guide: String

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

/// 一个频道的一条播放线路。
nonisolated struct LiveTVStream: Codable, Hashable, Sendable {
  let url: URL
  /// 播放列表给线路起的名字；没有时界面按顺序叫「线路 1」。
  let label: String?
  let headers: [String: String]
}

nonisolated struct LiveTVChannel: Codable, Hashable, Identifiable, Sendable {
  /// 分组和频道名。地址会随播放列表更新，不能拿来认频道；地方台常有同名频道，所以带上分组。
  let id: String
  let name: String
  let groups: [String]
  let logo: URL?
  /// 播放列表里的 `tvg-id` 和 `tvg-name`，只用来对节目单。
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
}

nonisolated struct LiveTVProgram: Codable, Hashable, Sendable {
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
    }
  }
}
