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

  init(status: Int, failure: Error, vault: ResourceCookieVault, resource: ResourceCookieVault.Request? = nil) {
    self.status = status
    self.failure = failure
    self.vault = vault
    self.resource = resource
  }

  func hasNewCredential(in current: ResourceCookieVault) -> Bool {
    if let resource { return resource.hasNewCredential(in: current) }
    return vault !== current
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
      if cachedRead == .replay { throw finalRejection(rejection) }
      guard authentication != .anonymous, token != nil,
        sessionManager?.candidate == nil || authRecovery.isRenewing else { throw CancellationError() }
      let businessForbidden = rejection.status == 403 && accessPolicy.distinguishesForbidden
      if businessForbidden, authentication == .resourceCookie { throw rejection.forbidden }
      if rejection.vault === requestCookieVault, !rejection.hasNewCredential(in: requestCookieVault) {
        try await recoverAuthentication(preserveOrigin: preserveOrigin)
      }
      try validateSessionSnapshot(snapshot)
      // 原凭据已换下，多步写入必须停在当前步骤，不能把旧质询当作业务回执。
      if semantics.isMutation, rejection.vault !== requestCookieVault { throw CancellationError() }
      if businessForbidden { throw rejection.forbidden }
      guard !semantics.isMutation, session.ownership.credentialRejected != true,
        rejection.hasNewCredential(in: requestCookieVault) else {
        if rejection.status == 403, authentication == .bearer || accessPolicy.distinguishesForbidden {
          throw rejection.forbidden
        }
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
      throw finalRejection(rejection)
    }
  }

  private func finalRejection(_ rejection: MPRequestRejection) -> Error {
    if rejection.status == 403 {
      // 旧版资源 Cookie 无效也返回 403，普通 Bearer 搜索仍可能可用。
      return accessPolicy.distinguishesForbidden ? rejection.forbidden : rejection.failure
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
