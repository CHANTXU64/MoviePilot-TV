import Combine
import Foundation

/// GitHub 最新发布（`/releases/latest`，不含预发布和草稿）。
nonisolated struct AppUpdateRelease: Decodable, Equatable {
  let tagName: String
  let assets: [Asset]

  struct Asset: Decodable, Equatable {
    let name: String
    let state: String
  }

  enum CodingKeys: String, CodingKey {
    case tagName = "tag_name"
    case assets
  }
}

nonisolated enum AppUpdateCheckResult: Equatable, Sendable {
  /// 已经过 `AppUpdatePolicy.releaseVersion` 规范化的版本号。
  case installable(String)
  case noRelease
  case waitingForIPA
  case failed
}

/// 更新检查的纯逻辑：版本比较与发布响应判定。
nonisolated enum AppUpdatePolicy {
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

  /// Release 先创建，构建完成后才上传 IPA。
  static func checkResult(from data: Data, statusCode: Int) -> AppUpdateCheckResult {
    if statusCode == 404 { return .noRelease }
    guard (200..<300).contains(statusCode),
      let release = try? JSONDecoder().decode(AppUpdateRelease.self, from: data),
      let tag = releaseVersion(release.tagName)
    else { return .failed }
    let hasIPA = release.assets.contains { asset in
      asset.state == "uploaded" && asset.name.lowercased().hasSuffix(".ipa")
    }
    return hasIPA ? .installable(tag) : .waitingForIPA
  }
}

/// 读取 MoviePilot-TV 在 GitHub 上的最新发布。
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

  static func check(using session: URLSession = AppUpdateClient.session) async -> AppUpdateCheckResult {
    var request = URLRequest(url: releasesEndpoint)
    request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
    request.setValue("MoviePilot-TV", forHTTPHeaderField: "User-Agent")
    do {
      let (data, response) = try await session.data(for: request)
      guard let http = response as? HTTPURLResponse else { return .failed }
      let result = AppUpdatePolicy.checkResult(from: data, statusCode: http.statusCode)
      if result == .failed {
        Logger.info("[AppUpdate] GitHub 返回无效的发布响应，HTTP \(http.statusCode)")
      }
      return result
    } catch {
      Logger.info("[AppUpdate] 检查 GitHub 最新版本失败：\(error.localizedDescription)")
      return .failed
    }
  }
}

/// 清单与发布按本机 TV 版本一起检查、一起缓存。页面重建或切换标签时复用同一轮请求。
@MainActor
struct AppUpdateService {
  #if TESTING
  static let shared = AppUpdateService(fetchManifest: { .failed }, fetchRelease: { .failed })
  #else
  static let shared = AppUpdateService(
    fetchManifest: { await CompatibilityManifestClient.fetch() },
    fetchRelease: { await AppUpdateClient.check() })
  #endif

  struct Snapshot: Equatable, Sendable {
    let compatibility: CompatibilityManifest.Snapshot
    let latestTag: String?
    let schedule: VersionCheckSchedule?
  }

  private static let inFlight = InFlightCheck<Snapshot>()
  private static let storeKey = "compatibilityManifestSegmentsByTVVersion"
  private static let legacyStoreKey = "compatibilityManifestVersionsByTVVersion"

  private struct CachedSegment: Codable {
    var versions: [String] = []
    var wasExactMatch = false
    var incompatibleFrom: String?
    var updateRules: [String: CompatibilityManifest.UpdateRule]?
    var latestTag: String?
    var schedule: VersionCheckSchedule?

    var snapshot: Snapshot {
      let compatibility = CompatibilityManifest.Snapshot(
        versions: versions.compactMap { MoviePilotVersion($0) }.sorted(),
        incompatibleFrom: MoviePilotVersion(incompatibleFrom), updateRules: updateRules ?? [:])
      return Snapshot(compatibility: compatibility, latestTag: latestTag, schedule: schedule)
    }

    /// 各段独立保留上次有效值。精确段被移除后，不能再用系列兜底覆盖其撤销记录。
    mutating func apply(
      _ document: CompatibilityManifest.Document, to version: CompatibilityManifest.TVVersion
    ) -> Bool {
      var rules = updateRules ?? [:]
      for segment in document.segments {
        guard let tv = CompatibilityManifest.TVVersion(segment: segment.tvVersion),
          tv != version, let snapshot = segment.snapshot else { continue }
        rules[tv.key] = .init(incompatibleFrom: snapshot.incompatibleFrom?.description)
      }
      updateRules = rules

      guard let match = CompatibilityManifest.matchingSegment(in: document, appVersion: version),
        match.isExact || !wasExactMatch else { return true }
      guard let fetched = match.segment.snapshot else { return false }
      versions = fetched.versions.map(\.description)
      wasExactMatch = match.isExact
      incompatibleFrom = fetched.incompatibleFrom?.description
      return true
    }
  }

  private let defaults: UserDefaults
  let now: () -> Date
  private let fetchManifest: @Sendable () async -> CompatibilityManifestFetchResult
  private let fetchRelease: @Sendable () async -> AppUpdateCheckResult

  init(
    defaults: UserDefaults = .standard,
    now: @escaping () -> Date = { Date() },
    fetchManifest: @escaping @Sendable () async -> CompatibilityManifestFetchResult,
    fetchRelease: @escaping @Sendable () async -> AppUpdateCheckResult
  ) {
    self.defaults = defaults
    self.now = now
    self.fetchManifest = fetchManifest
    self.fetchRelease = fetchRelease
  }

  func cachedSnapshot(appVersion: String) -> Snapshot {
    guard let version = CompatibilityManifest.TVVersion(appVersion: appVersion) else { return CachedSegment().snapshot }
    return (storedSegments()[version.key] ?? CachedSegment()).snapshot
  }

  @discardableResult
  func refreshIfNeeded(appVersion: String) async -> Snapshot {
    guard let version = CompatibilityManifest.TVVersion(appVersion: appVersion) else { return CachedSegment().snapshot }
    let key = "\(ObjectIdentifier(defaults))-\(version.key)"
    return await Self.inFlight.run(key) {
      var cached = storedSegments()[version.key] ?? CachedSegment()
      guard cached.schedule?.recentOutcome(at: now()) == nil else { return cached.snapshot }

      async let manifestRequest = fetchManifest()
      async let releaseRequest = fetchRelease()
      let (manifest, release) = await (manifestRequest, releaseRequest)

      let validManifest: Bool
      if case .document(let data) = manifest, let document = CompatibilityManifest.supportedDocument(from: data) {
        validManifest = cached.apply(document, to: version)
      } else {
        validManifest = false
      }

      var retry = !validManifest && manifest != .notFound
      switch release {
      case .installable(let tag):
        // 不能拿旧清单为刚发现的新版做推荐。
        cached.latestTag = validManifest ? tag : nil
      case .noRelease, .waitingForIPA:
        cached.latestTag = nil
        retry = retry || release == .waitingForIPA
      case .failed:
        // 设置页可保留之前的更新提示，本轮不生成全局弹窗。
        retry = true
      }
      cached.schedule = VersionCheckSchedule(checkedAt: now(), outcome: retry ? .retrySoon : .settled)
      var store = storedSegments()
      store[version.key] = cached
      if let encoded = try? JSONEncoder().encode(store) {
        defaults.set(encoded, forKey: Self.storeKey)
      }
      return cached.snapshot
    }
  }

  private func storedSegments() -> [String: CachedSegment] {
    let decoder = JSONDecoder()
    if let data = defaults.data(forKey: Self.storeKey),
      let store = try? decoder.decode([String: CachedSegment].self, from: data)
    {
      return store
    }
    // 旧缓存未记录匹配来源。只允许新的精确段覆盖，保留可能已应用的撤销。
    guard let data = defaults.data(forKey: Self.legacyStoreKey),
      let legacy = try? decoder.decode([String: [String]].self, from: data)
    else { return [:] }
    return legacy.mapValues { CachedSegment(versions: $0, wasExactMatch: true) }
  }
}

/// 清单和发布信息只属于当前 TV 版本。设置页和根视图共享结果，连接是否命中仍由各自的会话判断。
@MainActor
final class AppVersionChecks: ObservableObject {
  nonisolated deinit {}

  let appVersion: String
  private let service: AppUpdateService
  @Published private var snapshot: AppUpdateService.Snapshot
  var compatibility: CompatibilityManifest.Snapshot { snapshot.compatibility }

  init(appVersion: String = AppVersionInfo.currentAppVersion(), service: AppUpdateService = .shared) {
    self.appVersion = appVersion
    self.service = service
    snapshot = service.cachedSnapshot(appVersion: appVersion)
  }

  func availableUpdate(for backend: MoviePilotVersion?) -> String? {
    guard let update = AppUpdatePolicy.updateVersion(latestTag: snapshot.latestTag, currentVersion: appVersion)
    else { return nil }
    if let backend, compatibility.isIncompatible(backend, withUpdate: update) { return nil }
    return update
  }

  func compatibilityUpdate(for backend: MoviePilotVersion) -> String? {
    compatibility.isIncompatible(backend) ? availableUpdate(for: backend) : nil
  }

  /// 生成弹窗时必须有近期确认的安装包。已展示的提醒仍能在检查间隔到期后确认。
  func confirmedUpdate(for backend: MoviePilotVersion) -> String? {
    guard snapshot.schedule?.recentOutcome(at: service.now()) == .settled else { return nil }
    return compatibilityUpdate(for: backend)
  }

  func refreshIfNeeded() async {
    let result = await service.refreshIfNeeded(appVersion: appVersion)
    guard !Task.isCancelled, result != snapshot else { return }
    snapshot = result
  }
}
