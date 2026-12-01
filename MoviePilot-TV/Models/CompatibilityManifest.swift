import Foundation

/// 仓库根目录 `compatibility.json` 的格式与匹配规则。
///
/// 远端清单只用于设置页展示：不发版也能更新“最新兼容 MoviePilot 版本”，并让已验证的版本不再显示“未经测试”，
/// 包括补上内置登记表遗漏的中间版本。
/// 它不改变任何功能可用性，也不影响首页的“版本过低”弹窗。
nonisolated enum CompatibilityManifest {
  struct Document: Decodable, Equatable {
    let segments: [Segment]
  }

  struct Segment: Decodable, Equatable {
    let tvVersion: String
    /// 该 TV 版本段验证过的 MoviePilot 精确版本。远端有这一段时以它为准（删掉某个号即撤销）；
    /// 远端清理掉整段后，已拉取过的客户端沿用上次结果。
    let compatibleMoviePilotVersions: [String]
  }

  /// 只看文档本身能不能用：字段齐全。用于决定能否替换缓存。
  static func supportedDocument(from data: Data) -> Document? {
    try? JSONDecoder().decode(Document.self, from: data)
  }

  /// 返回本机 TV 版本段登记的全部精确版本，用来整体替换本机结果；空数组表示这一段把版本全部撤销了。
  /// 返回 nil 表示不能用来替换：文档不可用（格式错误、版本号非法），或远端已经没有本机 TV 版本的段。
  static func versions(from data: Data, appVersion: String) -> [MoviePilotVersion]? {
    guard let document = supportedDocument(from: data),
      let segment = matchingSegment(in: document, appVersion: appVersion)
    else { return nil }
    var versions: [MoviePilotVersion] = []
    var seen = Set<MoviePilotVersion>()
    for raw in segment.compatibleMoviePilotVersions {
      // 任一条版本号非法就整份作废，避免带着半份数据展示。
      guard let version = MoviePilotVersion(raw) else { return nil }
      if seen.insert(version).inserted {
        versions.append(version)
      }
    }
    return versions.sorted()
  }

  /// 三段精确匹配优先，其次两段版本段；同级取先出现的段。
  static func matchingSegment(in document: Document, appVersion: String) -> Segment? {
    var matched: (rank: Int, segment: Segment)?
    for segment in document.segments {
      guard let rank = matchRank(segment.tvVersion, appVersion: appVersion) else { continue }
      if let matched, matched.rank >= rank { continue }
      matched = (rank, segment)
    }
    return matched?.segment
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

  /// 缓存按 TV 版本分桶：去掉 `v` 和后缀，避免 `0.99.1-beta` 和 `0.99.1` 各存一份。
  static func cacheKey(for appVersion: String) -> String {
    guard let components = numericComponents(appVersion) else { return appVersion }
    return components.map { String($0) }.joined(separator: ".")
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

  static func fetch(using session: URLSession = CompatibilityManifestClient.session) async -> Data? {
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

/// 远端清单的缓存与节流。结果按 TV 版本分桶保存：远端有本机 TV 版本的段时整体替换（可以撤销错误登记），
/// 远端清理掉这一段、格式错误或拉取失败时沿用上次结果。
@MainActor
struct CompatibilityManifestService {
  static let shared = CompatibilityManifestService()

  private enum Keys {
    static let versionsByTVVersion = "compatibilityManifestVersionsByTVVersion"
    /// 按 TV 版本分开计时：升级 App 后新版本那份还是空的，不能被旧版本刚拉过的时间挡住。
    static func lastCheckedAt(bucket: String) -> String {
      "compatibilityManifestLastCheckedAt.\(bucket)"
    }
  }

  /// 两次拉取的最小间隔。
  static let checkInterval: TimeInterval = 12 * 60 * 60

  private static let inFlight = InFlightCheck<[MoviePilotVersion]>()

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

  func cachedVersions(appVersion: String) -> [MoviePilotVersion] {
    let bucket = CompatibilityManifest.cacheKey(for: appVersion)
    return (storedVersions()[bucket] ?? []).compactMap { MoviePilotVersion($0) }.sorted()
  }

  /// 同一实例在途时复用同一个请求：重建的设置页等结果，而不是再发一次。
  @discardableResult
  func refreshIfNeeded(appVersion: String) async -> [MoviePilotVersion] {
    let key = "compatibility-\(ObjectIdentifier(defaults))-\(appVersion)"
    return await Self.inFlight.run(key) { await performRefresh(appVersion: appVersion) }
  }

  private func performRefresh(appVersion: String) async -> [MoviePilotVersion] {
    let bucket = CompatibilityManifest.cacheKey(for: appVersion)
    let cached = cachedVersions(appVersion: appVersion)
    let checkedAt = now()
    let lastCheckedAtKey = Keys.lastCheckedAt(bucket: bucket)
    let lastCheckedAt = defaults.object(forKey: lastCheckedAtKey) as? Date
    // 与 App 更新检查共用同一节流判定：包含设备时钟被往回调时重新检查的分支。
    guard
      AppUpdatePolicy.shouldCheck(
        lastCheckedAt: lastCheckedAt, now: checkedAt, interval: Self.checkInterval)
    else { return cached }

    let data = await fetch()
    defaults.set(now(), forKey: lastCheckedAtKey)

    // 坏数据或远端已清理掉本段：沿用上次结果。远端还有本段：以远端为准，删掉的号随之撤销。
    guard let data, let fetched = CompatibilityManifest.versions(from: data, appVersion: appVersion)
    else { return cached }

    var store = storedVersions()
    store[bucket] = fetched.map(\.description)
    if let encoded = try? JSONEncoder().encode(store) {
      defaults.set(encoded, forKey: Keys.versionsByTVVersion)
    }
    return fetched
  }

  private func storedVersions() -> [String: [String]] {
    guard let data = defaults.data(forKey: Keys.versionsByTVVersion) else { return [:] }
    return (try? JSONDecoder().decode([String: [String]].self, from: data)) ?? [:]
  }
}
