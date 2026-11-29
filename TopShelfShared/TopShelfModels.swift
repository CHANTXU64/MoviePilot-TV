import CryptoKit
import Foundation

/// 深链的账号边界。
///
/// `imageNamespace` 是每个会话新生成的随机 UUID，只能用来分区缓存和刷新凭据。用它判断
/// "这张卡片还能不能打开"，会让改权限、重登、切服后所有旧卡片一起失效，而主屏上的卡片
/// 生命周期比会话长得多，用户看到的就是"卡片点不动、App 只打开不跳详情"。
/// 这里用稳定的 profile key（服务地址 + 用户 ID）派生的短哈希做账号标识：同一账号的旧卡片
/// 仍然可以打开，换账号才失效。派生值本身不含服务地址和用户 ID。
nonisolated enum TopShelfAccountKey {
  static func make(from profileKey: String?) -> String? {
    guard let profileKey else { return nil }
    let value = profileKey.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return nil }
    return SHA256.hash(data: Data(value.utf8)).prefix(8)
      .map { String(format: "%02x", $0) }
      .joined()
  }

  /// 卡片和当前会话是否属于同一账号。旧卡片没有账号标识时，退回按会话号判断。
  static func matches(card: String?, current: String?, sessionID: String, currentSessionID: String)
    -> Bool
  {
    if let card, let current { return card == current }
    return sessionID == currentSessionID
  }
}

nonisolated enum TopShelfEntryOrigin: String, Codable, Sendable {
  case recommend
  case explore
}

nonisolated struct TopShelfSelection: Codable, Equatable, Hashable, Identifiable, Sendable {
  let shelfID: String
  let title: String

  var exploration: ExploreConfiguration? = nil

  var requestPath: String { exploration?.apiPath ?? shelfID }
  var isSubscriptionShare: Bool { exploration?.selectedSource == .subscriptionShare }
  var entryOrigin: TopShelfEntryOrigin { exploration == nil ? .recommend : .explore }

  init(shelfID: String, title: String, exploration: ExploreConfiguration? = nil) {
    self.shelfID = shelfID
    self.title = title
    self.exploration = exploration
  }

  init(exploration: ExploreConfiguration) {
    self.init(
      shelfID: exploration.apiPath, title: "探索 · \(exploration.selectedSource.title)",
      exploration: exploration)
  }

  var id: String { exploration == nil ? shelfID : "explore:\(shelfID)" }
}

nonisolated struct TopShelfRoutePayload: Codable, Equatable, Sendable {
  let sessionID: String
  let entryOrigin: TopShelfEntryOrigin
  /// 卡片所属账号的稳定标识；旧卡片没有这个字段，打开时退回 `sessionID` 判断。
  var accountKey: String? = nil
  let source: String?
  let mediaID: String?
  let mediaIDPrefix: String?
  let tmdbID: Int?
  let doubanID: String?
  let bangumiID: Int?
  let anilistID: Int?
  let imdbID: String?
  let tvdbID: Int?
  let title: String?
  let type: String?
  let year: String?
  let season: Int?
  let posterPath: String?
  let collectionID: Int?
  var overview: String? = nil
  var voteAverage: Double? = nil

  var cardIdentifier: String? {
    let identity = MediaIdentifier.resolve(
      mediaIdPrefix: mediaIDPrefix, source: source,
      mediaId: mediaID, tmdbId: tmdbID, doubanId: doubanID, bangumiId: bangumiID,
      anilistId: anilistID)
    let key = collectionID.map { "collection:\($0)" } ?? identity?.mediaKey
    guard let key else { return nil }
    return [key, type, season.map(String.init)].map { value in
      value.map { "s\($0.utf8.count):\($0)" } ?? "n"
    }.joined(separator: "|")
  }
}

nonisolated enum TopShelfDeepLink {
  static func scheme(in bundle: Bundle = .main) -> String? {
    guard let value = bundle.object(forInfoDictionaryKey: "TopShelfURLScheme") as? String else {
      return nil
    }
    let scheme = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard let first = scheme.utf8.first, (97...122).contains(first),
      scheme.utf8.allSatisfy({
        (97...122).contains($0) || (48...57).contains($0)
          || [43, 45, 46].contains($0)
      })
    else { return nil }
    return scheme
  }
  private static let host = "top-shelf"
  private static let mediaPath = "/media"
  private static let payloadName = "payload"

  static func url(for payload: TopShelfRoutePayload, bundle: Bundle = .main) throws -> URL {
    guard let scheme = scheme(in: bundle) else { throw TopShelfDeepLinkError.invalidURL }
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let encoded = try encoder.encode(payload)
    let value = encoded.base64EncodedString()
      .replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_")
      .replacingOccurrences(of: "=", with: "")
    var components = URLComponents()
    components.scheme = scheme
    components.host = host
    components.path = mediaPath
    components.queryItems = [URLQueryItem(name: payloadName, value: value)]
    guard let url = components.url else { throw TopShelfDeepLinkError.invalidURL }
    return url
  }

  static func payload(from url: URL, bundle: Bundle = .main) -> TopShelfRoutePayload? {
    guard let scheme = scheme(in: bundle),
      let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
      components.scheme?.lowercased() == scheme,
      components.host?.lowercased() == host,
      components.path == mediaPath
    else { return nil }

    let payloadItems = (components.queryItems ?? []).filter { $0.name == payloadName }
    guard payloadItems.count == 1, let value = payloadItems[0].value,
      !value.isEmpty
    else { return nil }

    var base64 =
      value
      .replacingOccurrences(of: "-", with: "+")
      .replacingOccurrences(of: "_", with: "/")
    let remainder = base64.count % 4
    if remainder != 0 {
      base64.append(String(repeating: "=", count: 4 - remainder))
    }
    guard let data = Data(base64Encoded: base64) else { return nil }
    return try? JSONDecoder().decode(TopShelfRoutePayload.self, from: data)
  }
}

nonisolated enum TopShelfDeepLinkError: Error, Equatable {
  case invalidURL
}

nonisolated struct TopShelfSnapshotItem: Codable, Equatable, Sendable {
  let identifier: String
  let title: String
  let imageRelativePath: String
  let displayURL: URL
  var detailRelativePath: String? = nil
  var backgroundRelativePath: String? = nil
  var backgroundIsPoster: Bool? = nil

  var resourcePaths: [String] {
    [imageRelativePath, detailRelativePath, backgroundRelativePath].compactMap { $0 }
  }
}

nonisolated struct TopShelfSnapshot: Codable, Equatable, Sendable {
  static let maximumItems = 6
  /// 系统可能在读取 state 后才异步取图，旧文件至少保留一天再回收。
  static let imageCleanupGracePeriod: TimeInterval = 24 * 60 * 60

  let sessionID: String
  let selection: TopShelfSelection
  let generatedAt: Date
  let items: [TopShelfSnapshotItem]
  var refreshConfiguration: TopShelfRefreshConfiguration? = nil

}

nonisolated struct TopShelfSharedState: Codable, Equatable, Sendable {
  static let currentSchemaVersion = 1

  var schemaVersion: Int
  let activeSessionID: String?
  let selection: TopShelfSelection?
  var snapshot: TopShelfSnapshot?
  var refreshConfiguration: TopShelfRefreshConfiguration? = nil
  /// 清理时保留上一批资源，不依赖调用者可能已经过期的快照。
  var previousSnapshot: TopShelfSnapshot? = nil

  static func disabled(selection: TopShelfSelection?) -> TopShelfSharedState {
    TopShelfSharedState(
      schemaVersion: currentSchemaVersion,
      activeSessionID: nil,
      selection: selection,
      snapshot: nil
    )
  }
}

nonisolated struct TopShelfImageResource: Equatable, Sendable {
  let data: Data
  let fileExtension: String
}

nonisolated struct TopShelfPresentationItem: Equatable, Sendable {
  let identifier: String
  let title: String
  let imageURL: URL
  let displayURL: URL
}

nonisolated struct TopShelfPresentation: Equatable, Sendable {
  let title: String
  let items: [TopShelfPresentationItem]
}
