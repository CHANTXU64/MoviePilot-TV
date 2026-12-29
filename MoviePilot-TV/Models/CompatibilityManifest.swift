import Foundation

/// 仓库根目录 `compatibility.json` 的格式与匹配规则。
///
/// 精确登记用于设置页展示。只有明确标注的不兼容起点才会触发全局更新提醒。
/// 它不改变任何功能可用性，也不影响首页的“版本过低”弹窗。
nonisolated enum CompatibilityManifest {
  struct Document: Decodable, Equatable {
    let segments: [Segment]
  }

  struct Segment: Decodable, Equatable {
    let tvVersion: String
    let compatibleMoviePilotVersions: [String]
    let incompatibleMoviePilotFrom: String?

    var snapshot: Snapshot? {
      let versions = compatibleMoviePilotVersions.compactMap { MoviePilotVersion($0) }
      guard versions.count == compatibleMoviePilotVersions.count else { return nil }
      let threshold = MoviePilotVersion(incompatibleMoviePilotFrom)
      if incompatibleMoviePilotFrom != nil {
        guard let threshold, versions.allSatisfy({ $0 < threshold }) else { return nil }
      }
      return Snapshot(versions: Set(versions).sorted(), incompatibleFrom: threshold)
    }
  }

  struct Snapshot: Equatable, Sendable {
    let versions: [MoviePilotVersion]
    let incompatibleFrom: MoviePilotVersion?
    var updateRules: [String: UpdateRule] = [:]

    static let empty = Snapshot(versions: [], incompatibleFrom: nil)

    func isIncompatible(_ version: MoviePilotVersion) -> Bool {
      guard let incompatibleFrom else { return false }
      return version >= incompatibleFrom
    }

    func isIncompatible(_ version: MoviePilotVersion, withUpdate tag: String) -> Bool {
      guard let tv = TVVersion(appVersion: tag),
        let rule = updateRules[tv.key] ?? updateRules[tv.rangeKey],
        let threshold = MoviePilotVersion(rule.incompatibleFrom) else { return false }
      return version >= threshold
    }
  }

  /// 精确段即使没有起点也要保留，它会覆盖同系列的兜底规则。
  struct UpdateRule: Codable, Equatable, Sendable {
    let incompatibleFrom: String?
  }

  struct TVVersion: Hashable {
    let major: Int
    let minor: Int
    let patch: Int?

    init?(segment raw: String) {
      let parts = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        .split(separator: ".", omittingEmptySubsequences: false)
      let isRange = parts.count == 2 || (parts.count == 3 && ["x", "*"].contains(parts[2]))
      guard parts.count == 3 || isRange else { return nil }
      let core = isRange ? parts.prefix(2).joined(separator: ".") + ".0" : parts.joined(separator: ".")
      guard let version = MoviePilotVersion(core), version.hotfix == nil else { return nil }
      major = version.major
      minor = version.minor
      patch = isRange ? nil : version.patch
    }

    init?(appVersion raw: String) {
      guard let version = TVVersion(segment: raw), version.patch != nil else { return nil }
      self = version
    }

    var rangeKey: String { "\(major).\(minor)" }
    var key: String { rangeKey + (patch.map { ".\($0)" } ?? "") }

    func includes(_ appVersion: Self) -> Bool {
      major == appVersion.major && minor == appVersion.minor && (patch == nil || patch == appVersion.patch)
    }
  }

  struct Match {
    let segment: Segment
    let isExact: Bool
  }

  /// 同一版本段的不同写法共用同一个选择器，重复时保留上次有效结果。
  static func supportedDocument(from data: Data) -> Document? {
    guard let document = try? JSONDecoder().decode(Document.self, from: data) else { return nil }
    var seen = Set<TVVersion>()
    for segment in document.segments {
      guard let version = TVVersion(segment: segment.tvVersion), seen.insert(version).inserted else {
        return nil
      }
    }
    return document
  }

  static func matchingSegment(in document: Document, appVersion: TVVersion) -> Match? {
    var fallback: Match?
    for segment in document.segments {
      guard let version = TVVersion(segment: segment.tvVersion), version.includes(appVersion) else { continue }
      let match = Match(segment: segment, isExact: version.patch != nil)
      if match.isExact { return match }
      fallback = match
    }
    return fallback
  }

  /// 在展示用登记表上追加远端登记的精确版本，可以补内置表遗漏的中间版本。功能可用性仍只看 `.current`。
  /// 低于内置最早版本的号不追加：最低支持版本只随 TV 发版变化，否则设置页会和首页“版本过低”弹窗矛盾。
  static func displayRegistry(
    adding versions: [MoviePilotVersion],
    to registry: BackendCompatibilityRegistry = .current
  ) -> BackendCompatibilityRegistry {
    let additions = versions.filter { $0 >= registry.minimumVersion }
    guard !additions.isEmpty else { return registry }
    // 已按集合去重且原登记表非空，满足 `BackendCompatibilityRegistry` 的约束。
    let merged = Set(registry.versions).union(additions).sorted()
    return BackendCompatibilityRegistry(versions: merged)
  }
}

nonisolated enum CompatibilityManifestFetchResult: Equatable, Sendable {
  case document(Data)
  case notFound
  case failed

  init(data: Data, statusCode: Int) {
    switch statusCode {
    case 200..<300: self = .document(data)
    case 404: self = .notFound
    default: self = .failed
    }
  }
}

/// 读取仓库里的 `compatibility.json`。
nonisolated enum CompatibilityManifestClient {
  static let endpoint = URL(
    string: "https://raw.githubusercontent.com/CHANTXU64/MoviePilot-TV/main/compatibility.json")!

  /// 独立会话：不读取 MoviePilot 的 token、Cookie、baseURL 或图片代理，也不写共享缓存。
  static let session = makeSession()

  private static func makeSession() -> URLSession {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.timeoutIntervalForRequest = 8
    configuration.timeoutIntervalForResource = 12
    configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.urlCache = nil
    configuration.waitsForConnectivity = false
    return URLSession(configuration: configuration)
  }

  static func fetch(
    using session: URLSession = CompatibilityManifestClient.session
  ) async -> CompatibilityManifestFetchResult {
    var request = URLRequest(url: endpoint)
    request.setValue("MoviePilot-TV", forHTTPHeaderField: "User-Agent")
    do {
      let (data, response) = try await session.data(for: request)
      guard let http = response as? HTTPURLResponse else { return .failed }
      let result = CompatibilityManifestFetchResult(data: data, statusCode: http.statusCode)
      if result == .failed {
        Logger.info("[CompatibilityManifest] 远端清单 HTTP \(http.statusCode)，沿用上次成功结果")
      }
      return result
    } catch {
      Logger.info("[CompatibilityManifest] 拉取远端兼容清单失败：\(error.localizedDescription)")
      return .failed
    }
  }
}
