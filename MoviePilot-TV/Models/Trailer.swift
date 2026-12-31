import Foundation

/// 仅保存公开的单条视频编号，不保留来源链接中的列表、追踪参数或凭据。
nonisolated struct TrailerVideoID: Equatable, Sendable {
  let value: String

  init?(_ raw: String?) {
    guard let raw, raw.utf8.count == 11,
      raw.utf8.allSatisfy({ (65...90).contains($0) || (97...122).contains($0) || (48...57).contains($0) || $0 == 45 || $0 == 95 })
    else { return nil }
    value = raw
  }

  init?(link: String) {
    guard let url = MediaServerBaseURL.httpURL(link), let host = url.host?.lowercased(),
      url.user == nil, url.password == nil, url.port == nil else { return nil }
    let parts = url.path.split(separator: "/")
    if host == "youtu.be", parts.count == 1 {
      self.init(String(parts[0]))
      return
    }
    guard ["youtube.com", "www.youtube.com", "m.youtube.com", "www.youtube-nocookie.com"].contains(host) else { return nil }
    if parts.count == 2, ["embed", "shorts", "v"].contains(String(parts[0])) {
      self.init(String(parts[1]))
      return
    }
    guard url.path == "/watch",
      let ids = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.filter({ $0.name == "v" }),
      ids.count == 1 else { return nil }
    self.init(ids[0].value)
  }

  var appURL: URL { URL(string: "youtube://watch/\(value)")! }
}

nonisolated struct TrailerTitle: Equatable, Sendable {
  enum Kind: String, Sendable { case movie, tv }
  let kind: Kind
  let tmdbID: Int
  let season: Int?

  init?(kind: Kind, tmdbID: Int?, season: Int?) {
    guard let id = MediaIdentifier.validNumericIdentifier(tmdbID) else { return nil }
    self.kind = kind
    self.tmdbID = id
    self.season = kind == .tv ? season.flatMap { $0 >= 0 ? $0 : nil } : nil
  }

  var paths: [[String]] {
    let root = [kind.rawValue, String(tmdbID)]
    let seasons = season.map { [root + ["season", String($0), "videos"]] } ?? []
    return seasons + [root + ["videos"]]
  }
}

nonisolated struct TrailerVideos: Decodable, Sendable {
  struct Video: Decodable, Sendable {
    let key: String
    let site: String
    let type: String
    let official: Bool?
    let iso_639_1: String?
  }
  private enum CodingKeys: CodingKey { case results }
  let results: [Video]

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    results = try LossyDecodable<Video>.decodeArray(in: container, forKey: .results)
  }

  var preferred: TrailerVideoID? {
    var best: (Int, TrailerVideoID)?
    for video in results {
      guard video.site == "YouTube", ["Trailer", "Teaser"].contains(video.type),
        let id = TrailerVideoID(video.key) else { continue }
      let score = (video.type == "Trailer" ? 4 : 0) + (video.official == true ? 2 : 0) + (video.iso_639_1 == "zh" ? 1 : 0)
      if score > (best?.0 ?? -1) { best = (score, id) }
    }
    return best?.1
  }
}
