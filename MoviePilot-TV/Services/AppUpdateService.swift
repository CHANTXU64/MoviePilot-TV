import Foundation

/// GitHub 最新发布（`/releases/latest`，不含预发布和草稿）。只用于设置页的一行提示。
nonisolated struct AppUpdateRelease: Decodable, Equatable {
  let tagName: String?
  let publishedAt: String?
  let assets: [Asset]?

  struct Asset: Decodable, Equatable {
    let name: String?
  }

  enum CodingKeys: String, CodingKey {
    case tagName = "tag_name"
    case publishedAt = "published_at"
    case assets
  }
}

/// 更新检查的纯逻辑：版本比较与节流判定。
nonisolated enum AppUpdatePolicy {
  /// 两次检查的最小间隔。GitHub 匿名访问每个 IP 每小时 60 次，这个间隔完全够用。
  static let checkInterval: TimeInterval = 12 * 60 * 60

  /// 去掉首尾空白；空标签按没有处理。
  static func trimmedTag(_ rawTag: String?) -> String? {
    guard let tag = rawTag?.trimmingCharacters(in: .whitespacesAndNewlines), !tag.isEmpty else {
      return nil
    }
    return tag
  }

  /// 只接受纯三段 `vX.Y.Z`（`v` 可省略）；带 `-beta`、`+build`、热修复后缀或段数不对的一律返回 nil。
  /// 复用 `MoviePilotVersion` 的三段与前导零规则，返回带 `v` 的规范写法。
  static func releaseVersion(_ rawTag: String?) -> String? {
    guard let tag = trimmedTag(rawTag) else { return nil }
    var value = tag
    if value.hasPrefix("v") || value.hasPrefix("V") { value.removeFirst() }
    guard !value.isEmpty,
      !value.contains("-"), !value.contains("+"), !value.contains(" "),
      value.split(separator: ".", omittingEmptySubsequences: false).count == 3
    else { return nil }
    return MoviePilotVersion(tag)?.description
  }

  /// 有更新时返回可展示的最新版本号；相同、更旧或标签不是纯三段版本时返回 nil。
  static func updateVersion(latestTag: String?, currentVersion: String?) -> String? {
    guard let latest = releaseVersion(latestTag),
      AppVersionInfo.compareAppVersion(currentVersion, to: latest) == .orderedAscending
    else { return nil }
    return latest
  }

  /// 超过间隔才再查；上次检查时间晚于现在（设备时钟被往回调过）也重新查，否则会一直卡在节流里。
  static func shouldCheck(
    lastCheckedAt: Date?,
    now: Date,
    interval: TimeInterval = checkInterval
  ) -> Bool {
    guard let lastCheckedAt else { return true }
    let elapsed = now.timeIntervalSince(lastCheckedAt)
    return elapsed < 0 || elapsed >= interval
  }

  /// Release 先创建、构建完成后再上传 IPA：没有可安装资产时不提示，避免把用户带到还没有下载包的页面。
  static func hasInstallableAsset(_ release: AppUpdateRelease) -> Bool {
    release.assets?.contains { asset in
      (asset.name ?? "").lowercased().hasSuffix(".ipa")
    } ?? false
  }

  static func latestTag(fromReleaseData data: Data, statusCode: Int = 200) -> String? {
    guard (200..<300).contains(statusCode),
      let release = try? JSONDecoder().decode(AppUpdateRelease.self, from: data),
      hasInstallableAsset(release)
    else { return nil }
    return releaseVersion(release.tagName)
  }
}

/// 读取 MoviePilot-TV 在 GitHub 上的最新发布。失败时静默返回 nil，只写日志。
nonisolated enum AppUpdateClient {
  static let releasesEndpoint = URL(
    string: "https://api.github.com/repos/CHANTXU64/MoviePilot-TV/releases/latest")!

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

  static func fetchLatestTag(using session: URLSession = AppUpdateClient.session) async -> String? {
    var request = URLRequest(url: releasesEndpoint)
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    request.setValue("MoviePilot-TV", forHTTPHeaderField: "User-Agent")
    do {
      let (data, response) = try await session.data(for: request)
      guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
        Logger.info("[AppUpdate] GitHub 未返回可用发布，忽略本次检查")
        return nil
      }
      guard let tag = AppUpdatePolicy.latestTag(fromReleaseData: data) else {
        Logger.info("[AppUpdate] GitHub 最新发布没有可用的标签，忽略本次检查")
        return nil
      }
      return tag
    } catch {
      Logger.info("[AppUpdate] 检查 GitHub 最新版本失败：\(error.localizedDescription)")
      return nil
    }
  }
}

/// 更新检查的缓存与节流。只存“GitHub 上最新发布的版本号”，是否有更新在显示时再和当前版本比较，
/// 这样用户升级 App 后提示会立刻消失。
@MainActor
struct AppUpdateService {
  static let shared = AppUpdateService()

  private enum Keys {
    static let latestTag = "appUpdateLatestReleaseTag"
    static let lastCheckedAt = "appUpdateLastCheckedAt"
  }

  private static let inFlight = InFlightCheck<String?>()

  let defaults: UserDefaults
  let now: () -> Date
  let fetch: @Sendable () async -> String?

  init(
    defaults: UserDefaults = .standard,
    now: @escaping () -> Date = { Date() },
    fetch: @escaping @Sendable () async -> String? = { await AppUpdateClient.fetchLatestTag() }
  ) {
    self.defaults = defaults
    self.now = now
    self.fetch = fetch
  }

  var cachedLatestTag: String? {
    AppUpdatePolicy.trimmedTag(defaults.string(forKey: Keys.latestTag))
  }

  /// 节流期内直接返回缓存；否则请求一次。失败也记录检查时间，避免网络不好时反复请求。
  /// 同一实例在途时复用同一个请求：重建的设置页等结果，而不是再发一次、也不会让旧结果覆盖新结果。
  @discardableResult
  func refreshIfNeeded() async -> String? {
    let key = "app-update-\(ObjectIdentifier(defaults))"
    return await Self.inFlight.run(key) { await performRefresh() }
  }

  private func performRefresh() async -> String? {
    let cached = cachedLatestTag
    let checkedAt = now()
    let lastCheckedAt = defaults.object(forKey: Keys.lastCheckedAt) as? Date
    guard AppUpdatePolicy.shouldCheck(lastCheckedAt: lastCheckedAt, now: checkedAt) else {
      return cached
    }
    let tag = AppUpdatePolicy.trimmedTag(await fetch())
    defaults.set(now(), forKey: Keys.lastCheckedAt)
    guard let tag else { return cached }
    defaults.set(tag, forKey: Keys.latestTag)
    return tag
  }
}
