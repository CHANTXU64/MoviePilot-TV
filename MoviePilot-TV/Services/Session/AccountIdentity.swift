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

/// 仅同一份原始凭据可以认领来源中的数据。换票不可从 owner 缺失反推该资格。
struct AccountOwnership: Codable, Equatable {
  var lastConfirmed: AccountOwner?
  var pending = true
  /// 尚无目标或来源就是当前分区时，只代表原凭据的迁移资格。
  /// 已有不同的目标分区时，代表绑定该账号、尚未完成的迁入。
  var migrationSource: String?
  var credentialRejected: Bool?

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
