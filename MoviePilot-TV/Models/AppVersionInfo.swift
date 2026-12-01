import Foundation

enum AppVersionInfo {
  nonisolated static var minimumCompatibleMoviePilotVersion: String {
    BackendCompatibilityRegistry.current.minimumVersion.description
  }

  nonisolated static var latestCompatibleMoviePilotVersion: String {
    BackendCompatibilityRegistry.current.latestVersion.description
  }

  nonisolated static func currentAppVersion(bundle: Bundle = .main) -> String {
    let shortVersion = bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
    return displayAppVersion(shortVersion: shortVersion)
  }

  nonisolated static func displayAppVersion(shortVersion: String?) -> String {
    guard let shortVersion else { return "未知" }
    let trimmedVersion = shortVersion.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedVersion.isEmpty else { return "未知" }
    return trimmedVersion.hasPrefix("v") ? trimmedVersion : "v\(trimmedVersion)"
  }

  /// 比较 MoviePilot-TV 自身的版本号（更新说明使用）。App 版本可能只有两段，
  /// 缺少的段按 0 处理；不能用只接受三段的 MoviePilot 后端版本解析。
  nonisolated static func compareAppVersion(_ lhs: String?, to rhs: String) -> ComparisonResult? {
    guard let lhsComponents = appVersionComponents(lhs),
      let rhsComponents = appVersionComponents(rhs)
    else { return nil }
    let length = max(lhsComponents.count, rhsComponents.count)
    for index in 0..<length {
      let lhsValue = index < lhsComponents.count ? lhsComponents[index] : 0
      let rhsValue = index < rhsComponents.count ? rhsComponents[index] : 0
      if lhsValue < rhsValue { return .orderedAscending }
      if lhsValue > rhsValue { return .orderedDescending }
    }
    return .orderedSame
  }

  nonisolated private static func appVersionComponents(_ version: String?) -> [Int]? {
    guard let version else { return nil }
    var normalized = version.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard !normalized.isEmpty, normalized != "未知" else { return nil }
    if normalized.hasPrefix("v") { normalized.removeFirst() }
    let core = normalized.split(
      omittingEmptySubsequences: false,
      whereSeparator: { $0 == "-" || $0 == "+" || $0 == " " }
    ).first
    guard let core, core.first?.isNumber == true else { return nil }
    let components = core.split(separator: ".", omittingEmptySubsequences: false).map { part -> Int? in
      guard !part.isEmpty, part.allSatisfy(\.isNumber) else { return nil }
      return Int(part)
    }
    guard components.allSatisfy({ $0 != nil }) else { return nil }
    let numericComponents = components.compactMap { $0 }
    return numericComponents.isEmpty ? nil : numericComponents
  }
}

/// 只在后端版本低于最早登记版本时提示一次；用户确认后，同一服务器的同一后端版本不再提示。
/// 比最新登记版本新、落在登记版本之间未登记或读不出版本号都不弹窗，只在设置页显示状态。
nonisolated struct BackendVersionWarning: Identifiable, Equatable {
  /// 去掉首尾空白后的原始版本号，用于正文展示。
  let backendVersion: String
  private let version: MoviePilotVersion
  private let minimumVersion: MoviePilotVersion

  init?(backendVersion: String?, registry: BackendCompatibilityRegistry = .current) {
    guard let trimmed = backendVersion?.trimmingCharacters(in: .whitespacesAndNewlines),
      let version = MoviePilotVersion(trimmed),
      version < registry.minimumVersion
    else { return nil }
    self.backendVersion = trimmed
    self.version = version
    self.minimumVersion = registry.minimumVersion
  }

  /// 只由后端版本决定：新增兼容版本或修改提示文字都不会让已确认的同一版本重新提示。
  var id: String { version.description }

  var title: String { "MoviePilot 后端版本过低" }

  var message: String {
    [
      "当前后端版本：\(backendVersion)",
      "MoviePilot-TV 最早兼容 \(minimumVersion)，低版本后端可能出现功能异常，建议升级后端。",
    ].joined(separator: "\n")
  }
}
