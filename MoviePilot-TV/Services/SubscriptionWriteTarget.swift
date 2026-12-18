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

  private func matchesMedia(_ row: Subscribe) -> Bool {
    row.id == id && row.identity == identity && (identity != nil || row.name == fallbackName)
      && (matchedTMDB == nil || row.tmdbid == matchedTMDB)
      && row.type == type && row.season == season && row.episode_group == episodeGroup
      && row.music_type == musicType
  }

  func matches(_ row: Subscribe) -> Bool {
    matchesMedia(row) && row.username == username && row.date == date
  }

  /// 创建接口只回编号，尚无创建时间可比。管理员能读到其他人的订阅，必须确认创建者。
  func matchesCreation(_ row: Subscribe, administrator: Bool) -> Bool {
    guard identity != nil, matchesMedia(row) else { return false }
    if let creator = row.username { return creator == username }
    return !administrator
  }
}

extension APIService {
  var subscriptionOrigin: SubscriptionWriteTarget.Origin {
    .init(snapshot: sessionSnapshot(), verifiedCredential: session.canMaintainAccount ? session.credentialID : nil)
  }

  /// 归属补核和闲置后的登录确认只能证明账号没换。等待期间或闲置期间其他设备可能改掉订阅，
  /// 按原编号重新读取后，还要再看本地列表或编辑器是否已变化。已核实且未闲置的同一份凭据不增加请求，
  /// 但重读没有通过的编号在通过之前每次都要重读，页面上的旧记录不能因为闲置计时已重置就直接写入。
  func withVerifiedSubscription<Result>(
    _ target: SubscriptionWriteTarget,
    requiring requirement: MutationRequirement = .fixed, from version: BackendVersion? = nil,
    isCurrent: () throws -> Bool = { true },
    perform: (Int) async throws -> Result
  ) async throws -> Result? {
    try validateSessionSnapshot(target.snapshot)
    // 在写入准备之前读取。闲置后的登录确认成功会重置计时。
    let wasPending = !session.canMaintainAccount || authRecovery.isRenewing || authRecovery.isIdle
      || (requirement.requiresVersion(for: currentUser) && backendVersion.confirmed == nil)
      || sessionScope.subscriptionsNeedingRecheck.contains(target.id)
    return try await withVerifiedMutation(requiring: requirement, from: version) {
      guard accessPolicy.canSubscribe, try isCurrent() else { return nil }
      if wasPending || target.origin.verifiedCredential != session.credentialID {
        // 读取失败、取消或记录不符都保留标记。
        sessionScope.subscriptionsNeedingRecheck.insert(target.id)
        _ = try await recheckSubscription(target)
        sessionScope.subscriptionsNeedingRecheck.remove(target.id)
        guard try isCurrent() else { throw Self.subscriptionChanged }
      }
      return try await perform(target.id)
    }
  }

  private static var subscriptionChanged: APIError {
    .requestRejected("订阅已变化或无法确认，请刷新后重新操作。")
  }

  /// 仅对已按原记录或创建回执核实的这一步更新凭据。保留发起实例和版本要求，下一步仍须自行核对。
  func withCheckedSubscriptionStep<Result>(
    credential: UUID, _ action: @MainActor () async throws -> Result
  ) async throws -> Result {
    guard session.credentialID == credential else { throw OwnershipUnconfirmed.credentialChanged }
    guard let original = SessionOperation.verifiedMutation, original.credentialID != credential else {
      return try await action()
    }
    let step = VerifiedMutation(snapshot: original.snapshot, credentialID: credential,
      version: original.version, requirement: original.requirement)
    return try await SessionOperation.$verifiedMutation.withValue(step, operation: action)
  }

  /// 分步写入之间也可能换票。读取只能确认本次核对使用的凭据，不能跨过又一次换票。
  func recheckSubscription(_ target: SubscriptionWriteTarget) async throws -> Subscribe {
    try validateSessionSnapshot(target.snapshot)
    guard session.canMaintainAccount else { throw OwnershipUnconfirmed.pending }
    guard accessPolicy.canSubscribe else { throw Self.subscriptionChanged }
    let credential = session.credentialID
    let row: Subscribe?
    do {
      row = try await fetchSubscriptionIfPresent(id: target.id)
    } catch where !(error is CancellationError) {
      // 核对失败时还没有提交这一步，不能把读取超时或畸形数据说成写入回执丢失。
      if let failure = VerificationFailure(error) { throw failure }
      if APIError.WriteFailure(error) == .unknown, (error as? APIError)?.configurationFailure == nil {
        throw Self.subscriptionChanged
      }
      throw error
    }
    try validateSessionSnapshot(target.snapshot)
    guard session.credentialID == credential, session.canMaintainAccount else { throw OwnershipUnconfirmed.pending }
    guard let row, row.identity != nil, target.matches(row), accessPolicy.canSubscribe,
      try sessionScope.episodeTrial.checkedTrialState(of: row) == nil
    else { throw Self.subscriptionChanged }
    return row
  }
}
