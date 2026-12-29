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

/// 更新检查的缓存与节流。只存“GitHub 上最新发布的版本号”，是否有更新在显示时再和当前版本比较，
/// 这样用户升级 App 后提示会立刻消失。
@MainActor
struct AppUpdateService {
  #if TESTING
  static let shared = AppUpdateService(fetch: { .failed })
  #else
  static let shared = AppUpdateService()
  #endif

  private enum Keys {
    static let latestTag = "appUpdateLatestReleaseTag"
  }

  private static let inFlight = InFlightCheck<String?>()
  private static let schedule = VersionCheckSchedule(key: "appUpdateLastCheckedAt")

  let defaults: UserDefaults
  let now: () -> Date
  let fetch: @Sendable () async -> AppUpdateCheckResult

  init(
    defaults: UserDefaults = .standard,
    now: @escaping () -> Date = { Date() },
    fetch: @escaping @Sendable () async -> AppUpdateCheckResult = { await AppUpdateClient.check() }
  ) {
    self.defaults = defaults
    self.now = now
    self.fetch = fetch
  }

  var cachedLatestTag: String? {
    AppUpdatePolicy.releaseVersion(defaults.string(forKey: Keys.latestTag))
  }

  var hasRecentResult: Bool {
    Self.schedule.recentOutcome(defaults: defaults, now: now()) == .settled
  }

  /// 复用同一存储的在途检查。已确认的发布结果走常规间隔，等待 IPA 或检查失败时较早重查。
  @discardableResult
  func refreshIfNeeded() async -> String? {
    let key = "app-update-\(ObjectIdentifier(defaults))"
    return await Self.inFlight.run(key) { await performRefresh() }
  }

  private func performRefresh() async -> String? {
    let cached = cachedLatestTag
    guard Self.schedule.shouldCheck(defaults: defaults, now: now()) else { return cached }

    let result = await fetch()
    switch result {
    case .installable(let tag):
      defaults.set(tag, forKey: Keys.latestTag)
      Self.schedule.record(.settled, in: defaults, at: now())
      return tag
    case .noRelease:
      defaults.removeObject(forKey: Keys.latestTag)
      Self.schedule.record(.settled, in: defaults, at: now())
      return nil
    case .waitingForIPA:
      defaults.removeObject(forKey: Keys.latestTag)
      Self.schedule.record(.retrySoon, in: defaults, at: now())
      return nil
    case .failed:
      Self.schedule.record(.retrySoon, in: defaults, at: now())
      return cached
    }
  }
}

/// 清单和发布信息只属于当前 TV 版本。设置页和根视图共享结果，连接是否命中仍由各自的会话判断。
@MainActor
final class AppVersionChecks: ObservableObject {
  nonisolated deinit {}

  let appVersion: String
  private let manifestService: CompatibilityManifestService
  private let appUpdateService: AppUpdateService
  @Published private(set) var compatibility: CompatibilityManifest.Snapshot
  @Published private var latestReleaseTag: String?

  init(
    appVersion: String = AppVersionInfo.currentAppVersion(),
    manifestService: CompatibilityManifestService = .shared,
    appUpdateService: AppUpdateService = .shared
  ) {
    self.appVersion = appVersion
    self.manifestService = manifestService
    self.appUpdateService = appUpdateService
    compatibility = manifestService.cachedSnapshot(appVersion: appVersion)
    latestReleaseTag = appUpdateService.cachedLatestTag
  }

  func availableUpdate(for backend: MoviePilotVersion?) -> String? {
    guard let update = AppUpdatePolicy.updateVersion(latestTag: latestReleaseTag, currentVersion: appVersion)
    else { return nil }
    if let backend, compatibility.isIncompatible(backend, withUpdate: update) { return nil }
    return update
  }

  func compatibilityUpdate(for backend: MoviePilotVersion) -> String? {
    compatibility.isIncompatible(backend) ? availableUpdate(for: backend) : nil
  }

  /// 生成弹窗时必须有近期确认的安装包。已展示的提醒仍能在检查间隔到期后确认。
  func confirmedUpdate(for backend: MoviePilotVersion) -> String? {
    appUpdateService.hasRecentResult ? compatibilityUpdate(for: backend) : nil
  }

  func refreshManifest() async {
    let snapshot = await manifestService.refreshIfNeeded(appVersion: appVersion)
    guard !Task.isCancelled, snapshot != compatibility else { return }
    compatibility = snapshot
  }

  func refreshRelease() async {
    let tag = await appUpdateService.refreshIfNeeded()
    guard !Task.isCancelled, tag != latestReleaseTag else { return }
    latestReleaseTag = tag
  }
}
