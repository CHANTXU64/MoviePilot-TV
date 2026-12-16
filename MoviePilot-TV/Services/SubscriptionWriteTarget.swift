import Foundation

/// 订阅编号可能被复用。确认时记住服务端实际命中的记录，不能在换票后重新按片名或映射选一条。
nonisolated struct SubscriptionWriteTarget: Equatable, Sendable {
  /// 绑定读到订阅时的核实状态。补核结束或用户再次点击，都不能给旧记录补上新的凭据。
  struct Origin: Equatable, Sendable {
    let snapshot: APIServiceSessionSnapshot
    let verifiedCredential: UUID?
  }

  let id: Int
  let origin: Origin
  let identity: MediaIdentity?
  let fallbackName: String?
  let matchedTMDB: Int?
  let type: String
  let season: Int?
  let episodeGroup: String?
  let musicType: String?
  let username: String?
  let date: String?

  var snapshot: APIServiceSessionSnapshot { origin.snapshot }
}

extension SubscriptionWriteTarget {
  init?(_ row: Subscribe, origin: Origin) {
    guard let id = row.id, id > 0 else { return nil }
    let identity = row.identity
    self.init(
      id: id, origin: origin, identity: identity, fallbackName: identity == nil ? row.name : nil, matchedTMDB: nil,
      type: row.type, season: row.season, episodeGroup: row.episode_group,
      musicType: row.music_type, username: row.username, date: row.date)
  }

  func matches(_ row: Subscribe) -> Bool {
    row.id == id && row.identity == identity && (identity != nil || row.name == fallbackName)
      && (matchedTMDB == nil || row.tmdbid == matchedTMDB)
      && row.type == type && row.season == season && row.episode_group == episodeGroup
      && row.music_type == musicType && row.username == username && row.date == date
  }
}

extension APIService {
  var subscriptionOrigin: SubscriptionWriteTarget.Origin {
    .init(snapshot: sessionSnapshot(), verifiedCredential: session.canMaintainAccount ? session.credentialID : nil)
  }

  /// 归属补核只能证明账号没换。等待期间其他设备可能改掉订阅，按原编号重新读取后，
  /// 还要再看本地列表或编辑器是否已变化。已核实的同一份凭据不增加请求。
  func withVerifiedSubscription<Result>(
    _ target: SubscriptionWriteTarget,
    isCurrent: () -> Bool = { true },
    perform: (Int) async throws -> Result
  ) async throws -> Result? {
    try validateSessionSnapshot(target.snapshot)
    let wasPending = !session.canMaintainAccount
    return try await withVerifiedMutation {
      guard accessPolicy.canSubscribe, isCurrent() else { return nil }
      let credential = session.credentialID
      if wasPending || target.origin.verifiedCredential != credential {
        let row = try await fetchSubscriptionIfPresent(id: target.id)
        try validateSessionSnapshot(target.snapshot)
        guard session.credentialID == credential, session.canMaintainAccount else { throw OwnershipUnconfirmed() }
        guard let row, row.identity != nil, target.matches(row), sessionScope.episodeTrial.trialState(of: row) == nil,
          accessPolicy.canSubscribe, isCurrent()
        else { throw APIError.serverMessage("订阅已变化或无法确认，请刷新后重新操作。") }
      }
      return try await perform(target.id)
    }
  }
}
