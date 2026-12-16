import Foundation

/// 已核实过的分区。未取得归属与确认服务器不提供 owner 是两种不同的状态。
enum AccountOwner: Codable, Equatable {
  case verified(String)
  case unsupported

  static func isValid(_ value: String) -> Bool {
    value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
}

struct AccountIdentity: Equatable {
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
  case owner(String)
  case denied(Int)
  case unavailable
  case malformed

  func resolve(version: String?, authenticated: Bool) -> AccountOwner? {
    if MoviePilotVersion(version) != nil,
      !BackendVersionGate.isAvailable(since: "v3.2.0", backendVersion: version)
    {
      return .unsupported
    }
    switch self {
    case .owner(let id): return .verified(id)
    case .denied where authenticated && MoviePilotVersion(version) != nil: return .unsupported
    default: return nil
    }
  }
}

enum SessionOperation {
  @TaskLocal static var isBackground = false
  @TaskLocal static var verifiedMutation: APIServiceSessionSnapshot?
}

struct OwnershipUnconfirmed: LocalizedError {
  var errorDescription: String? { "暂时无法核实当前账号，这次操作没有执行，请稍后再试" }
}
