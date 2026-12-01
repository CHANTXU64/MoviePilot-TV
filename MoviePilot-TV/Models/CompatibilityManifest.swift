import Foundation

/// 仓库根目录 `compatibility.json` 的格式与匹配规则。
///
/// 远端清单只用于设置页展示：不发版也能更新“最新兼容 MoviePilot 版本”，并让已验证的版本不再显示“未经测试”。
/// 它不改变任何功能可用性，也不影响首页的“版本过低”弹窗。
nonisolated enum CompatibilityManifest {
  static let supportedSchemaVersion = 1

  struct Document: Decodable, Equatable {
    let schemaVersion: Int
    let segments: [Segment]
  }

  struct Segment: Decodable, Equatable {
    let tvVersion: String
    let latestCompatibleMoviePilotVersion: String
  }

  /// 返回本机 TV 版本段对应的最新兼容 MoviePilot 版本。
  /// 以下情况返回 nil：格式不对、没有匹配的段、版本不高于内置登记表的最新版本。
  /// 只看文档本身能不能用：格式正确且 schema 受支持。用于决定能否替换缓存。
  static func supportedDocument(from data: Data) -> Document? {
    guard let document = try? JSONDecoder().decode(Document.self, from: data),
      document.schemaVersion == supportedSchemaVersion
    else { return nil }
    return document
  }

  static func latestMoviePilotVersion(
    from data: Data,
    appVersion: String,
    baseline: MoviePilotVersion = BackendCompatibilityRegistry.current.latestVersion
  ) -> MoviePilotVersion? {
    guard let document = supportedDocument(from: data) else { return nil }

    var matched: (rank: Int, version: MoviePilotVersion)?
    for segment in document.segments {
      guard let rank = matchRank(segment.tvVersion, appVersion: appVersion),
        let version = MoviePilotVersion(segment.latestCompatibleMoviePilotVersion)
      else { continue }
      // 三段精确匹配优先；同等级先出现的段优先。
      if let matched, matched.rank >= rank { continue }
      matched = (rank, version)
    }
    guard let version = matched?.version, version > baseline else { return nil }
    return version
  }

  /// 在展示用登记表上追加远端已验证的版本。功能可用性仍只看 `.current`。
  static func displayRegistry(
    adding version: MoviePilotVersion?,
    to registry: BackendCompatibilityRegistry = .current
  ) -> BackendCompatibilityRegistry {
    guard let version, !registry.versions.contains(version), version > registry.latestVersion
    else { return registry }
    var versions = registry.versions
    versions.append(version)
    versions.sort()
    // 已排除重复且非空，满足 `BackendCompatibilityRegistry` 的约束。
    return BackendCompatibilityRegistry(versions: versions)
  }

  /// 三段精确匹配返回 2，两段版本段匹配返回 1，不匹配返回 nil。
  static func matchRank(_ segment: String, appVersion: String) -> Int? {
    guard let entry = numericComponents(segment), entry.count == 2 || entry.count == 3,
      let app = numericComponents(appVersion), app.count >= 2
    else { return nil }
    guard entry[0] == app[0], entry[1] == app[1] else { return nil }
    guard entry.count == 3 else { return 1 }
    guard app.count >= 3, entry[2] == app[2] else { return nil }
    return 2
  }

  /// 解析 `0.99`、`0.99.1`、`v0.99.1`、`0.99.x` 这类版本段；带后缀（如 `-beta`）时只比较数字部分。
  static func numericComponents(_ raw: String?) -> [Int]? {
    guard
      var value = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
      !value.isEmpty
    else { return nil }
    if value.hasPrefix("v") { value.removeFirst() }
    let core = value.split(whereSeparator: { $0 == "-" || $0 == "+" || $0 == " " }).first.map(String.init)
    guard let core, !core.isEmpty else { return nil }

    var parts = core.split(separator: ".", omittingEmptySubsequences: false).map(String.init)
    if parts.count == 3, ["x", "*"].contains(parts[2]) {
      parts.removeLast()
    }
    guard parts.count == 2 || parts.count == 3 else { return nil }

    var numbers: [Int] = []
    for part in parts {
      guard !part.isEmpty, part.utf8.allSatisfy({ (48...57).contains($0) }),
        part.count == 1 || part.first != "0",
        let number = Int(part)
      else { return nil }
      numbers.append(number)
    }
    return numbers
  }
}

/// 读取仓库里的 `compatibility.json`。失败静默返回 nil，只写日志。
nonisolated enum CompatibilityManifestClient {
  static let endpoint = URL(
    string: "https://raw.githubusercontent.com/CHANTXU64/MoviePilot-TV/main/compatibility.json")!

  /// 独立会话：不读取 MoviePilot 的 token、Cookie、baseURL 或图片代理，也不写共享缓存。
  static func makeSession() -> URLSession {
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

  static func fetch(using session: URLSession = makeSession()) async -> Data? {
    var request = URLRequest(url: endpoint)
    request.setValue("MoviePilot-TV", forHTTPHeaderField: "User-Agent")
    do {
      let (data, response) = try await session.data(for: request)
      guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
        Logger.info("[CompatibilityManifest] 远端清单未返回可用内容，沿用上次成功结果")
        return nil
      }
      return data
    } catch {
      Logger.info("[CompatibilityManifest] 拉取远端兼容清单失败：\(error.localizedDescription)")
      return nil
    }
  }
}

/// 远端清单的缓存与节流。缓存原始 JSON，换 TV 版本段后重新匹配。
@MainActor
struct CompatibilityManifestService {
  static let shared = CompatibilityManifestService()

  private enum Keys {
    static let cache = "compatibilityManifestCache"
    static let lastCheckedAt = "compatibilityManifestLastCheckedAt"
  }

  /// 两次拉取的最小间隔；清单只随发版或手工维护变化，不需要频繁请求。
  static let checkInterval: TimeInterval = 6 * 60 * 60

  let defaults: UserDefaults
  let now: () -> Date
  let fetch: @Sendable () async -> Data?

  init(
    defaults: UserDefaults = .standard,
    now: @escaping () -> Date = { Date() },
    fetch: @escaping @Sendable () async -> Data? = { await CompatibilityManifestClient.fetch() }
  ) {
    self.defaults = defaults
    self.now = now
    self.fetch = fetch
  }

  func cachedLatest(appVersion: String) -> MoviePilotVersion? {
    guard let data = defaults.data(forKey: Keys.cache) else { return nil }
    return CompatibilityManifest.latestMoviePilotVersion(from: data, appVersion: appVersion)
  }

  /// 节流期内直接复用缓存；拉取失败也记录检查时间，避免网络不好时反复请求。
  /// 检查时间在请求结束后才写入，在途期间重建的设置页会重新检查。
  @discardableResult
  func refreshIfNeeded(appVersion: String) async -> MoviePilotVersion? {
    let checkedAt = now()
    let lastCheckedAt = defaults.object(forKey: Keys.lastCheckedAt) as? Date
    // 与 App 更新检查共用同一节流判定：包含设备时钟被往回调时重新检查的分支。
    guard
      AppUpdatePolicy.shouldCheck(
        lastCheckedAt: lastCheckedAt, now: checkedAt, interval: Self.checkInterval)
    else { return cachedLatest(appVersion: appVersion) }

    let data = await fetch()
    defaults.set(now(), forKey: Keys.lastCheckedAt)

    // 坏数据不能覆盖已经生效的缓存。
    guard let data, CompatibilityManifest.supportedDocument(from: data) != nil else {
      return cachedLatest(appVersion: appVersion)
    }
    let cached = cachedLatest(appVersion: appVersion)
    let incoming = CompatibilityManifest.latestMoviePilotVersion(from: data, appVersion: appVersion)
    // 只增不减：合法但更低、或没有匹配段的清单也不覆盖已验证的缓存。
    if let cached {
      guard let incoming, incoming > cached else { return cached }
    }
    defaults.set(data, forKey: Keys.cache)
    return incoming
  }
}
