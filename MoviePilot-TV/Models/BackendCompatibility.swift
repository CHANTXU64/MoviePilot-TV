import Foundation

/// 两个发行版共用数字版本。标准版的系统设置没有 APP_EDITION。
nonisolated enum MoviePilotEdition: Sendable {
  case standard, lite

  init(_ value: String?) {
    self = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "lite" ? .lite : .standard
  }

  var name: String { self == .lite ? "MoviePilot Lite" : "MoviePilot" }

  func versionText(_ version: String) -> String {
    self == .lite ? "Lite " + version : version
  }
}

/// MoviePilot 的纯数字后缀表示稳定热修复；预发布和未知后缀不推断为稳定版本。
nonisolated struct MoviePilotVersion: Hashable, Comparable, Sendable, CustomStringConvertible {
  let major: Int
  let minor: Int
  let patch: Int
  let hotfix: Int?

  init?(_ rawValue: String?) {
    guard var value = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines),
      !value.isEmpty
    else { return nil }
    if value.hasPrefix("v") || value.hasPrefix("V") { value.removeFirst() }
    let release = value.split(separator: "-", omittingEmptySubsequences: false)
    guard release.count == 1 || release.count == 2 else { return nil }
    let core = release[0].split(separator: ".", omittingEmptySubsequences: false)
    guard core.count == 3,
      let major = Self.decimal(core[0]),
      let minor = Self.decimal(core[1]),
      let patch = Self.decimal(core[2])
    else { return nil }
    let hotfix: Int?
    if release.count == 2 {
      guard let revision = Self.decimal(release[1]), revision > 0 else { return nil }
      hotfix = revision
    } else {
      hotfix = nil
    }
    self.major = major
    self.minor = minor
    self.patch = patch
    self.hotfix = hotfix
  }

  private static func decimal(_ value: Substring) -> Int? {
    guard !value.isEmpty, value.utf8.allSatisfy({ (48...57).contains($0) }),
      value.count == 1 || value.first != "0"
    else { return nil }
    return Int(value)
  }

  var description: String {
    "v\(major).\(minor).\(patch)" + (hotfix.map { "-\($0)" } ?? "")
  }

  fileprivate func isAtLeast(_ minimum: String) -> Bool {
    guard let threshold = MoviePilotVersion(minimum) else { return false }
    return self >= threshold
  }

  static func < (lhs: Self, rhs: Self) -> Bool {
    if lhs.major != rhs.major { return lhs.major < rhs.major }
    if lhs.minor != rhs.minor { return lhs.minor < rhs.minor }
    if lhs.patch != rhs.patch { return lhs.patch < rhs.patch }
    return (lhs.hotfix ?? 0) < (rhs.hotfix ?? 0)
  }
}

/// 普通读取可沿用历史版本。只有原凭据下的临时失败可以保留原读取范围，写入始终按本轮结果复核。
nonisolated enum BackendVersion: Equatable, Sendable {
  case confirmed(MoviePilotVersion)
  case provisional(MoviePilotVersion, sameCredential: Bool = false)
  case unknown

  init(_ raw: String?) {
    self = MoviePilotVersion(raw).map(Self.confirmed) ?? .unknown
  }

  var readable: MoviePilotVersion? {
    switch self {
    case .confirmed(let version), .provisional(let version, _): version
    case .unknown: nil
    }
  }

  var confirmed: MoviePilotVersion? {
    if case .confirmed(let version) = self { return version }
    return nil
  }

  /// 冷启动、换票时不继承上一份凭据的读取范围。
  var pending: Self { readable.map { .provisional($0) } ?? .unknown }

  /// 连续刷新失败不能把冷启动的历史版本提升为当前凭据核实过的版本。
  var afterRefreshFailure: Self {
    guard let confirmed else { return self }
    return .provisional(confirmed, sameCredential: true)
  }

  var lastConfirmedForCredential: MoviePilotVersion? {
    if case .provisional(let version, sameCredential: true) = self { return version }
    return confirmed
  }

  /// 同一凭据刷新失败时保留原读取范围，写入仍使用 confirmedSupports 复核。
  func supportsReadScope(since minimum: String) -> Bool {
    lastConfirmedForCredential?.isAtLeast(minimum) == true
  }

  var endpoints: any BackendEndpointBuilding {
    BackendEndpoints.resolve(version: readable)
  }

  /// 入口展示、普通读取、表单预填和二次确认入口可以沿用上次确认的版本。实际写入前由 `MutationRequirement` 按 `confirmedSupports` 复核。
  /// 破坏性副作用提示的极性相反，用 `BackendVersionGate.mayHaveSideEffect`。
  func supportsReading(_ minimum: String) -> Bool {
    readable?.isAtLeast(minimum) == true
  }

  /// 判断本轮权限、范围和写入能力时，待核实的版本不能证明支持。
  func confirmedSupports(_ minimum: String) -> Bool {
    BackendVersionGate.isAvailable(since: minimum, version: self)
  }
}

/// 按后端版本开放新行为、或提示从某版本起才有的副作用。两种极性相反，不能混用（`.agents/engineering-invariants.md` §7）；
/// 起始版本登记在各自的使用处。已知缺陷版本门禁按缺陷区间判断，不走这里（见 `BackendCapability`）。
nonisolated enum BackendVersionGate {
  /// 入口和普通读取只比较可用的版本号，包含待核实的历史值。缺失或无法解析时不开放。
  static func isAvailableForReading(since minimum: String, version: BackendVersion) -> Bool {
    version.supportsReading(minimum)
  }

  /// 需要本轮确认的能力不能用历史值开放，即使它能解析且达到最低版本。
  static func isAvailable(since minimum: String, version: BackendVersion) -> Bool {
    version.confirmed?.isAtLeast(minimum) == true
  }

  /// 只有本轮已确认低于 `minimum` 才能排除破坏性副作用。待核实、缺失或无法解析时仍提示风险。
  static func mayHaveSideEffect(since minimum: String, version: BackendVersion) -> Bool {
    guard let actual = version.confirmed, let minimum = MoviePilotVersion(minimum) else { return true }
    return actual >= minimum
  }
}

nonisolated enum BackendCompatibilityStatus: String, Sendable {
  case belowMinimum
  case unregistered
  case newerThanRegistry
  case unparseable
  case registered
}

/// 已兼容的 MoviePilot 精确版本。按官方源码核对 TV 实际用到的接口和写回字段没有影响即可登记，
/// 不要求真实后端实测；未登记的中间版本不推断为兼容。核对依据见 docs/backend-version-compatibility.md。
nonisolated struct BackendCompatibilityRegistry: Equatable, Sendable {
  let versions: [MoviePilotVersion]

  init(versions: [MoviePilotVersion]) {
    precondition(!versions.isEmpty, "至少登记一个兼容版本")
    precondition(Set(versions).count == versions.count, "兼容版本不能重复")
    self.versions = versions.sorted()
  }

  var minimumVersion: MoviePilotVersion { versions[0] }
  var latestVersion: MoviePilotVersion { versions[versions.count - 1] }

  func status(for rawVersion: String?) -> BackendCompatibilityStatus {
    guard let version = MoviePilotVersion(rawVersion) else { return .unparseable }
    if versions.contains(version) { return .registered }
    if version < minimumVersion { return .belowMinimum }
    if version > latestVersion { return .newerThanRegistry }
    return .unregistered
  }

  /// Lite 单独核对。同号标准版的内置及远端登记不能证明 Lite 兼容。
  static let lite = BackendCompatibilityRegistry(versions: [MoviePilotVersion("v3.4.0")!])

  static let current = BackendCompatibilityRegistry(
    versions: [
      "v2.15.6",
      "v3.0.4", "v3.0.5", "v3.0.7", "v3.0.10", "v3.0.10-1", "v3.1.0", "v3.1.1", "v3.1.2", "v3.1.2-1",
      "v3.1.4", "v3.1.6", "v3.1.7", "v3.1.8", "v3.1.9", "v3.2.0", "v3.2.1", "v3.2.2", "v3.2.3",
      "v3.2.4",
      "v3.2.5",
      "v3.2.6",
      "v3.2.7",
      "v3.2.8",
      "v3.2.9",
      "v3.2.10",
      "v3.2.11",
      "v3.2.12",
      "v3.2.13",
      "v3.2.14",
      "v3.2.15",
      "v3.2.16",
      "v3.2.17",
      "v3.2.18",
      "v3.3.0",
      "v3.3.1",
      "v3.3.2",
      "v3.3.3",
      "v3.3.4",
      "v3.3.5",
      "v3.3.6",
      "v3.3.7",
      "v3.3.8",
      "v3.3.9",
      "v3.3.10",
      "v3.4.0",
      "v3.4.1",
      "v3.4.2",
    ].map { MoviePilotVersion($0)! }
  )
}

nonisolated enum BackendFeature: Equatable, Sendable {
  case forkSubscription
}

nonisolated struct BackendCapability: Equatable, Sendable {
  let unavailableReason: String?
  let unavailableHint: String?
  var isAvailable: Bool { unavailableReason == nil }
}

/// 已证实的功能缺陷独立于兼容登记：未登记、未知或未来版本不因此禁用。
nonisolated enum BackendCapabilities {
  private struct KnownDefect: Sendable {
    let feature: BackendFeature
    let firstAffected: MoviePilotVersion
    let firstFixed: MoviePilotVersion
    let reason: @Sendable (MoviePilotVersion) -> String
    /// 入口置灰时替代原标题的短提示。
    let hint: String
  }

  private static let knownDefects = [
    KnownDefect(
      feature: .forkSubscription,
      firstAffected: MoviePilotVersion("v3.0.0")!,
      firstFixed: MoviePilotVersion("v3.0.5")!,
      reason: { version in
        "当前 MoviePilot \(version) 的复用订阅接口存在已知问题，可能创建成功却返回失败。为避免重复创建，此版本暂不可复用；升级到 v3.0.5 或更高版本后即可使用。普通订阅与编辑仍可使用。"
      },
      hint: "复用订阅（需升级至 v3.0.5）"
    )
  ]

  static func capability(for feature: BackendFeature, version: BackendVersion) -> BackendCapability {
    // 上次已确认命中缺陷时，版本暂时读不到不能解除拦截。没有可用版本时仍按未知放行。
    guard let readable = version.readable,
      let defect = knownDefects.first(where: {
        $0.feature == feature && readable >= $0.firstAffected && readable < $0.firstFixed
      })
    else { return BackendCapability(unavailableReason: nil, unavailableHint: nil) }
    if case .provisional = version {
      return BackendCapability(
        unavailableReason: "上次确认的 MoviePilot \(readable) 存在复用订阅后误报失败的问题。请等服务器版本核实后再操作。",
        unavailableHint: "复用订阅（版本待核实）")
    }
    return BackendCapability(unavailableReason: defect.reason(readable), unavailableHint: defect.hint)
  }
}
