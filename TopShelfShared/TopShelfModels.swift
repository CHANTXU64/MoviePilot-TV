import CryptoKit
import Foundation

/// 一批卡片是哪个账号发布的，用账号归属键的短哈希表示，不含服务地址和用户 ID。
/// 只决定主屏该显示哪一批、能不能清掉它；点卡片打开详情不看它。
nonisolated enum TopShelfAccountKey {
  static func make(from profileKey: String?) -> String? {
    guard let profileKey else { return nil }
    let value = profileKey.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !value.isEmpty else { return nil }
    return SHA256.hash(data: Data(value.utf8)).prefix(8)
      .map { String(format: "%02x", $0) }
      .joined()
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

/// 卡片只说明要看哪部片，不带账号：谁在电视前点，就用谁的账号和权限打开。
/// 旧版本发布的卡片里还有账号和会话号，解码时忽略。
nonisolated struct TopShelfRoutePayload: Codable, Equatable, Sendable {
  let entryOrigin: TopShelfEntryOrigin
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
  /// 因详情或横图请求失败而暂用海报，半小时后重试。
  var needsImageRetry: Bool? = nil
  /// 详情正常但没有横图。其他卡片触发的提前刷新不能推迟或提前这张海报的复查。
  var nextBackdropCheck: Date? = nil

  func isBackdropCheckDue(at date: Date) -> Bool {
    guard let nextBackdropCheck else { return false }
    let remaining = nextBackdropCheck.timeIntervalSince(date)
    return remaining <= 0 || remaining > TopShelfSnapshot.freshness
  }

  func hasSamePresentation(as other: Self) -> Bool {
    identifier == other.identifier && title == other.title
      && imageRelativePath == other.imageRelativePath && displayURL == other.displayURL
  }

  private enum CodingKeys: String, CodingKey {
    case identifier, title, imageRelativePath, displayURL, nextBackdropCheck
    /// 沿用旧版本的键名：旧版本用它标记“用的是海报”，升级后这些卡片会重新取横图。
    case needsImageRetry = "backgroundIsPoster"
  }
}

nonisolated struct TopShelfSnapshot: Codable, Equatable, Sendable {
  static let maximumItems = 6
  /// 系统可能在读取 state 后才异步取图，旧文件至少保留一天再回收。
  static let imageCleanupGracePeriod: TimeInterval = 24 * 60 * 60
  /// 榜单在 MoviePilot 上缓存 24 小时，刷新得更勤也没有新内容，还容易在用户按下卡片时换掉它。
  static let freshness: TimeInterval = 6 * 60 * 60
  /// 有卡片缺图、用的是临时图或不满一排时，早点补齐。
  static let incompleteFreshness: TimeInterval = 30 * 60

  let sessionID: String
  let selection: TopShelfSelection
  let generatedAt: Date
  let items: [TopShelfSnapshotItem]
  var refreshConfiguration: TopShelfRefreshConfiguration? = nil

  func isFresh(at date: Date) -> Bool {
    guard !items.contains(where: { $0.isBackdropCheckDue(at: date) }) else { return false }
    let isComplete = items.count == Self.maximumItems && !items.contains { $0.needsImageRetry == true }
    let age = date.timeIntervalSince(generatedAt)
    return age >= 0 && age < (isComplete ? Self.freshness : Self.incompleteFreshness)
  }
}

nonisolated struct TopShelfSharedState: Codable, Equatable, Sendable {
  static let currentSchemaVersion = 2

  var schemaVersion: Int
  var activeSessionID: String?
  let selection: TopShelfSelection?
  var snapshot: TopShelfSnapshot?
  var refreshConfiguration: TopShelfRefreshConfiguration? = nil
  /// 清理时保留上一批资源，不依赖调用者可能已经过期的快照。
  var previousSnapshot: TopShelfSnapshot? = nil
  var refreshRevision: UUID? = nil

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
