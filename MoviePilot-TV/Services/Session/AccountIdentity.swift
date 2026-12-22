import Foundation

/// 已核实过的分区。未取得归属与确认服务器不提供 owner 是两种不同的状态。
nonisolated enum AccountOwner: Codable, Equatable {
  case verified(String)
  case unsupported

  static func isValid(_ value: String) -> Bool {
    value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
}

struct AccountIdentity: Codable, Equatable {
  let profileKey: String
  let owner: AccountOwner

  var key: String {
    switch owner {
    case .verified(let id): "account.v1|\(profileKey)|owner:\(id)"
    case .unsupported: "account.v1|\(profileKey)|unsupported"
    }
  }

  var trialKey: String { "episodeTrial.v3.\(key)" }
  var shelfKey: String? { TopShelfAccountKey.make(from: key) }
}

struct AccountOwnership: Codable, Equatable {
  var lastConfirmed: AccountOwner?
  var pending = true
  /// 只有原凭据可以认领尚未绑定目标的来源。来源是当前分区时，保留将来迁出的资格。
  var migrationSource: String?
  /// 来源与目标一同持久化。归属异常时可以清空 lastConfirmed，不会丢失已开始的迁移。
  struct TrialMigration: Codable, Equatable {
    let source: String
    let destination: String
  }
  var trialMigration: TrialMigration?
  var credentialRejected: Bool?

  mutating func bindTrialMigration(to account: AccountIdentity) {
    if let trialMigration {
      // 只允许原目标续迁。确认换人后也不能将来源退回可认领状态。
      if trialMigration.destination != account.trialKey { self.trialMigration = nil }
      return
    }
    guard let source = migrationSource, source != account.trialKey else { return }
    trialMigration = TrialMigration(source: source, destination: account.trialKey)
    migrationSource = nil
  }

  static func upgrade(profile: String?) -> Self {
    Self(migrationSource: profile.map { "episodeTrial.v2.\($0)" })
  }
}

enum OwnerEvidence: Equatable {
  static let minimumBackendVersion = "v3.2.0"

  case owner(String)
  case denied(Int)
  case unavailable
  case malformed

  func resolve(version: String?, authenticated: Bool) -> AccountOwner? {
    let backend = BackendVersion(version)
    if backend.confirmed != nil, !backend.confirmedSupports(Self.minimumBackendVersion) {
      return .unsupported
    }
    switch self {
    case .owner(let id): return .verified(id)
    // 主凭据已经核实，归属接口明确拒绝时按服务器和用户编号区分账号。
    // 写入所需的协议版本仍由 MutationRequirement 单独核实。
    case .denied where authenticated: return .unsupported
    default: return nil
    }
  }
}

enum SessionOperation {
  @TaskLocal static var isBackground = false
  @TaskLocal static var verifiedMutation: VerifiedMutation?

  /// 焦点预载可能在请求发出后才被用户打开。收到质询时再看是否已有前台使用者。
  @TaskLocal static var hasForegroundOwner: (@MainActor @Sendable () -> Bool)?

  @MainActor static var challengeTrigger: AuthRecovery.Trigger {
    isBackground && hasForegroundOwner?() != true ? .backgroundChallenge : .challenge
  }
}

/// 本次写入未能沿用发起时的账号归属。
enum OwnershipUnconfirmed: LocalizedError {
  case pending
  case credentialChanged
  case firstVerified

  var errorDescription: String? {
    switch self {
    case .pending: "暂时无法核实当前账号，这次操作没有执行，请稍后再试"
    case .credentialChanged: "登录凭据已刷新，这次操作没有执行，请重新操作"
    case .firstVerified: "账号已核实，这次操作没有执行，请重新操作"
    }
  }
}
