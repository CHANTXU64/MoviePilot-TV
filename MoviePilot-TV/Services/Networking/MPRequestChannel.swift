import Foundation

/// 恢复依据是服务端用于校验该接口的凭据。同源请求可以同时携带 Bearer 和 Cookie。
nonisolated enum MPRequestAuthentication {
  case anonymous
  case bearer
  case resourceCookie
}

/// 只有已发送的读取因认证被拒、需要缓存重建时，才消耗重发机会。
nonisolated enum MPCachedRead { case initial, replay }
nonisolated struct RebuildAfterAuthentication: Error {}

/// 只由收到认证拒绝的单次传输抛出。保留实际发出的凭据，避免把迟到的拒绝算给新凭据。
nonisolated struct MPRequestRejection: Error {
  let status: Int
  let failure: Error
  let vault: ResourceCookieVault
  let resource: ResourceCookieVault.Request?
  let messages: [String]

  init(status: Int, failure: Error, vault: ResourceCookieVault, resource: ResourceCookieVault.Request? = nil,
    messages: [String] = []) {
    self.status = status
    self.failure = failure
    self.vault = vault
    self.resource = resource
    self.messages = messages
  }

  /// 只在版本或原凭据的探测结果已能证明业务拒绝时转换。图片保留下载器自己的错误。
  var forbidden: Error {
    switch failure {
    case APIError.authenticationChallenge(403, let message):
      return APIError.confirmedForbidden(statusCode: 403, message: message)
    case APIError.unauthorized:
      return APIError.confirmedForbidden(statusCode: 403, message: "没有权限")
    default: return failure
    }
  }
}

extension APIService {
  /// 播放器主动续期和受保护读取的质询共用这条路径。旧保管库的拒绝不能触发新凭据的探测。
  /// 只有目标地址能匹配到未随原请求发送的资源令牌时，才允许使用新凭据继续。
  func renewResourceCookie(
    for sent: ResourceCookieVault.Request, in vault: ResourceCookieVault
  ) async throws -> Bool {
    let snapshot = sessionSnapshot()
    try validateSessionSnapshot(snapshot)
    if vault === requestCookieVault, !sent.hasNewCredential(in: requestCookieVault) {
      try await recoverAuthentication(preserveOrigin: true)
      try validateSessionSnapshot(snapshot)
    }
    return sent.hasNewCredential(in: requestCookieVault)
  }

  /// 重发范围只有一次传输。缓存、业务编排、解码发布和已经打开的流均在外面。
  func performMPRequest<Value>(
    authentication: MPRequestAuthentication, semantics: RequestSemantics = .read,
    requiring requirement: MutationRequirement = .fixed, cachedRead: MPCachedRead? = nil,
    preserveRecoveryFailure: Bool = false,
    send: @MainActor () async throws -> Value
  ) async throws -> Value {
    let snapshot = sessionSnapshot()
    try validateSessionSnapshot(snapshot)
    let credential = session.credentialID
    let preserveOrigin = authentication == .resourceCookie || preserveRecoveryFailure
    if semantics.isMutation {
      try await prepareMutation(requiring: requirement)
    } else if authentication != .anonymous, session.ownership.credentialRejected == true {
      guard cachedRead != .replay, authRecovery.hasRecoveryAttempt else { throw CancellationError() }
      try await recoverAuthentication(preserveOrigin: preserveOrigin)
    }
    try validateSessionSnapshot(snapshot)
    if cachedRead != nil, credential != session.credentialID { throw CancellationError() }
    do {
      return try await send()
    } catch let rejection as MPRequestRejection {
      try validateSessionSnapshot(snapshot)
      if cachedRead == .replay { throw finalRejection(rejection, authentication: authentication) }
      guard authentication != .anonymous, token != nil,
        authenticationOwner?.candidate == nil || authRecovery.isRenewing else { throw CancellationError() }
      // v3 起 403 是业务拒绝，保留原因，不探测、不重登、不重发。
      if rejection.status == 403 && (accessPolicy.distinguishesForbidden || semantics == .openPlaybackSession) {
        if rejection.vault === requestCookieVault { refreshPermissionsAfterDenial(messages: rejection.messages) }
        throw rejection.forbidden
      }
      let renewed: Bool
      do {
        if let resource = rejection.resource {
          renewed = try await renewResourceCookie(for: resource, in: rejection.vault)
        } else {
          if rejection.vault === requestCookieVault {
            try await recoverAuthentication(preserveOrigin: preserveOrigin)
          }
          renewed = rejection.vault !== requestCookieVault
        }
      } catch let error where semantics.isMutation && !(error is CancellationError) {
        // 认证拒绝发生在业务处理之前。恢复失败时这次写入同样没有执行。
        let cause = (error as? AuthenticationRecoveryFailure)?.underlying ?? error
        throw VerificationFailure(cause) ?? AuthenticationRecoveryFailure(underlying: cause)
      }
      try validateSessionSnapshot(snapshot)
      // 原凭据已换下。写入没有进入业务处理，也不重发，由用户再操作一次。
      if semantics.isMutation, rejection.vault !== requestCookieVault { throw APIError.writeNotSent }
      guard !semantics.isMutation, session.ownership.credentialRejected != true, renewed else {
        // 旧版资源 Cookie 的 403 可能只是令牌失效，只有 Bearer 探测有效时才算业务拒绝。
        if rejection.status == 403, authentication == .bearer { throw rejection.forbidden }
        throw rejection.failure
      }
      // 换票已使这次加载失效，由现有等待者共用新凭据重新加载。
      if cachedRead != nil { throw RebuildAfterAuthentication() }
    }

    // 第二次拒绝直接返回给业务层，不再进入恢复。
    do {
      return try await send()
    } catch let rejection as MPRequestRejection {
      try validateSessionSnapshot(snapshot)
      throw finalRejection(rejection, authentication: authentication)
    }
  }

  private func finalRejection(_ rejection: MPRequestRejection, authentication: MPRequestAuthentication) -> Error {
    if rejection.status == 403 {
      // 已确认 v3，或重放后的 Bearer 请求收到明确的功能权限拒绝，按业务拒绝返回。
      // v2 令牌和旧版资源 Cookie 无效也返回 403，不能误判为权限不足。
      let isBearerPermissionDenial =
        authentication == .bearer && rejection.messages.contains(where: Self.permissionDenials.contains)
      return (accessPolicy.distinguishesForbidden || isBearerPermissionDenial)
        ? rejection.forbidden : rejection.failure
    }
    if case APIError.unauthorized = rejection.failure {
      return AuthenticationRecoveryFailure(underlying: rejection.failure)
    }
    return rejection.failure
  }

  private func recoverAuthentication(preserveOrigin: Bool) async throws {
    let credential = session.credentialID
    do {
      try await authRecovery.run(SessionOperation.challengeTrigger)
    } catch {
      try Task.checkCancellation()
      guard isValid else { throw CancellationError() }
      // 同实例提交会结束旧的探测任务，等候者应使用已经联合提交的新凭据和协议。
      if session.credentialID != credential { return }
      if error is CancellationError { throw error }
      throw authRecovery.requestFailure(error, preserveOrigin: preserveOrigin)
    }
  }
}
