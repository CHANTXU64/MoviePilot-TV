import Foundation

/// 每个客户端独占一次认证恢复。调用者只等当前尝试，下一次尝试由本实例调度。
@MainActor
final class AuthRecovery {
  nonisolated deinit {}

  enum Trigger {
    case startup, foreground, tabChange, write, challenge, backgroundChallenge, retry, businessSuccess

    var checksUser: Bool { self == .foreground || self == .tabChange || self == .startup }
    var canRestart: Bool { checksUser || self == .write || self == .challenge }
    var skipsBackoff: Bool { checksUser || self == .write }
  }

  enum Probe {
    case valid(Token)
    case rejected
    case unavailable(Error)
  }

  enum Outcome {
    case valid, renewed, sessionChanged
  }

  /// 认证与归属、版本补核分别计次。成功只清除相应的预算。
  private struct Budget {
    var attempts = 0
    var notBefore = Date.distantPast
    var retry: Date?
    var exhausted: Bool { attempts >= 5 }

    func allows(_ trigger: Trigger, at now: Date) -> Bool {
      now >= notBefore && (!exhausted || trigger.canRestart)
        && (trigger.skipsBackoff || now >= (retry ?? .distantPast))
    }

    mutating func failed(at now: Date, delays: [TimeInterval], retryAfter: Date?) {
      retry = nil
      attempts = exhausted ? 1 : attempts + 1
      notBefore = max(notBefore, retryAfter ?? .distantPast)
      if exhausted {
        notBefore = max(notBefore, now.addingTimeInterval(10))
        retry = nil
      } else if !delays.isEmpty {
        retry = max(notBefore, now.addingTimeInterval(delays[min(attempts - 1, delays.count - 1)]))
      }
    }
  }

  private final class Attempt<Value: Sendable> {
    nonisolated deinit {}
    let id = UUID()
    let completion = SharedResult<Value>()
    let task: Task<Void, Never>

    init(_ perform: @escaping @MainActor (UUID) async throws -> Value) {
      task = Task { [completion, id] in
        do {
          try Task.checkCancellation()
          let value = try await perform(id)
          completion.complete(with: .success(value))
        } catch {
          completion.complete(with: .failure(error))
        }
      }
    }

    func value() async throws -> Value { try await completion.wait().get() }
  }

  private weak var service: APIService?
  private var authentication: Attempt<Outcome>?
  private var checking: Attempt<Outcome>?
  private var login: Attempt<Token>?
  private var scheduled: Task<Void, Never>?
  private var bearer = Budget()
  private var supplement = Budget()
  private var lastFailure: Error?
  private var blocked: RedirectFailure?
  private var ambiguousChallenges = 0

  init(service: APIService) { self.service = service }

  #if TESTING
    var delaysForTesting: [TimeInterval]?
    var nowForTesting: () -> Date = Date.init
    var isRetryScheduled: Bool { scheduled != nil || authentication != nil }
    var waitingCallers: Int { authentication?.completion.waiterCount ?? 0 }
    private var now: Date { nowForTesting() }
  #else
    private var now: Date { Date() }
  #endif

  private var delays: [TimeInterval] {
    #if TESTING
      if let delaysForTesting { return delaysForTesting }
    #endif
    return [2, 5, 15, 30]
  }

  var isRenewing: Bool { login != nil }
  var isRecovering: Bool { authentication != nil || login != nil }
  var hasRecoveryAttempt: Bool { isRecovering || lastFailure != nil }
  var canReadBaseSettings: Bool { supplement.allows(.write, at: now) }

  func reset() {
    scheduled?.cancel()
    scheduled = nil
    authentication?.task.cancel()
    checking?.task.cancel()
    cancelRenewal()
    authentication = nil
    checking = nil
    supplement = Budget()
    confirmed()
  }

  private func confirmed() {
    bearer = Budget()
    lastFailure = nil
    blocked = nil
    ambiguousChallenges = 0
  }

  func cancelRenewal() {
    login?.task.cancel()
    login = nil
  }

  func waitForRenewal() async throws -> Token? { try await login?.value() }

  /// 设置页主动刷新和自动换票共享密码请求。登录的提交与密码、MFA 拒绝均由同一候选编号裁决。
  func renew() async throws -> Token {
    try Task.checkCancellation()
    if let login { return try await login.value() }
    try checkBudget(.write)
    guard let service, service.isValid, let manager = service.sessionManager,
      manager.candidate == nil else { throw CancellationError() }
    let credential = service.session.credentialID
    let attempt = Attempt<Token> { [self] id in
      defer {
        if login?.id == id {
          login = nil
          schedule()
        }
      }
      guard service.isValid, service.session.credentialID == credential, login?.id == id,
        manager.candidate == nil else { throw CancellationError() }
      do {
        return try await manager.renew(from: service, attempt: id)
      } catch {
        // 只在密码请求的发起处计次，等待它的自动恢复、设置页和写入不再各记一次。
        if service.isValid, service.session.credentialID == credential, login?.id == id, !Task.isCancelled {
          failed(error, service: service, automatically: service.session.ownership.credentialRejected == true)
        }
        throw error
      }
    }
    login = attempt
    return try await attempt.value()
  }

  private func checkBudget(_ trigger: Trigger) throws {
    guard bearer.allows(trigger, at: now) else {
      throw lastFailure ?? APIError.requestRejected("登录状态暂时无法核实，请稍后再试")
    }
  }

  /// 只有 /user/current 自身无法识别的质询计入无定论。设置页单独尝试换票失败不启动自动登录。
  private func failed(_ error: Error, service: APIService, automatically: Bool = true) {
    guard !(error is CancellationError) else { return }
    lastFailure = error
    let failure = error as? APIError
    // 无定论时再做有限核验。TLS、明确业务拒绝等不靠后台反复请求解决。
    let retryable = if case .authenticationChallenge = failure { true } else { failure?.isTemporary == true }
    bearer.failed(at: now, delays: retryable && automatically ? delays : [], retryAfter: failure?.retryAfter)
    guard automatically else { return }
    switch error {
    case APIError.untrustedRedirect(let failure):
      guard blocked == nil else { return }
      blocked = failure
      Logger.warning("[Auth] 自动恢复会话被跳转拒绝，停止重试")
      NotificationCenter.default.post(name: .sessionRecoveryBlocked, object: service)
    case APIError.authenticationChallenge:
      ambiguousChallenges += 1
      if ambiguousChallenges == 3 {
        NotificationCenter.default.post(name: .authenticationNeedsAttention, object: service)
      }
    default: break
    }
  }

  /// 同一份凭据因归属冲突被隔离时，新实例只接收本次核验失败的原因，独立安排余下核验。
  func resumeAfterIsolation(_ failure: Error) {
    guard let service, service.isValid, !service.hasVerifiedUser else { return }
    failed(failure, service: service)
  }

  /// 登录时已经做过一次归属和版本核对。后续同一轮的次数只在实际补查结束时增加。
  func receivedCheck(retryAfter: Date?) {
    guard let service else { return }
    supplement.notBefore = max(supplement.notBefore, retryAfter ?? .distantPast)
    if !service.needsVerification {
      supplement = Budget(notBefore: supplement.notBefore)
    } else if checking == nil && supplement.attempts == 0 {
      supplement.failed(at: now, delays: delays, retryAfter: retryAfter)
    }
  }

  /// 业务成功只唤起缺项补查，不替代主凭据验证。无在途补核或退避限制时才检查业务回执。
  func businessSucceeded(credential: UUID, accepted: @autoclosure () -> Bool = true) {
    guard let service, service.isValid, service.token != nil, service.session.credentialID == credential,
      service.needsVerification, supplement.attempts > 0, !delays.isEmpty, !isRecovering, checking == nil,
      supplement.allows(.businessSuccess, at: now), accepted() else { return }
    Task { [weak self, weak service] in
      guard let self, let service, service.session.credentialID == credential else { return }
      _ = try? await run(.businessSuccess)
    }
  }

  func schedule() {
    scheduled?.cancel()
    scheduled = nil
    guard let service, service.isValid, service.token != nil, !isRecovering, checking == nil,
      service.sessionManager?.candidate == nil, blocked == nil, !delays.isEmpty else { return }
    var due = bearer.retry
    if service.needsVerification, service.hasVerifiedUser {
      if supplement.attempts == 0 {
        supplement.failed(at: now, delays: delays, retryAfter: nil)
      }
      if let retry = supplement.retry {
        let date = max(retry, supplement.notBefore)
        due = min(date, due ?? date)
      }
    }
    guard let due else { return }
    let delay = max(0, due.timeIntervalSince(now))
    scheduled = Task { [weak self] in
      do { try await Task.sleep(for: .seconds(delay)) } catch { return }
      guard let self, !Task.isCancelled else { return }
      self.scheduled = nil
      _ = try? await self.run(.retry)
    }
  }

  @discardableResult
  func run(_ trigger: Trigger) async throws -> Outcome {
    try Task.checkCancellation()
    guard let service, service.isValid, service.token?.isEmpty == false,
      let manager = service.sessionManager else { throw CancellationError() }
    if let authentication {
      let includesLookup = authentication === checking
      let credential = service.session.credentialID
      let outcome = try await authentication.value()
      // 先遇到业务质询时，探测只确认主凭据。写入还需补齐本次未并行核对的项目。
      guard trigger == .write, case .valid = outcome, service.isValid,
        !includesLookup, service.needsVerification, service.session.credentialID == credential else { return outcome }
      if let checking { return try await checking.value() }
    }
    if let login {
      _ = try await login.value()
      return .renewed
    }
    guard manager.candidate == nil else { throw CancellationError() }
    if let blocked, !trigger.checksUser { throw APIError.untrustedRedirect(blocked) }
    let challenged = trigger == .challenge || trigger == .backgroundChallenge
    let retryUser = trigger == .retry && bearer.retry.map { $0 <= now } == true
    let probe = trigger.checksUser || challenged || retryUser || !service.hasVerifiedUser
      || (trigger == .write && !service.needsVerification)
    if probe { try checkBudget(trigger) }
    if !probe, let checking { return try await checking.value() }
    let lookup = !challenged && checking == nil && supplement.allows(trigger, at: now)
      && service.shouldCheckAccount(trigger)
    guard probe || lookup else { return .valid }

    scheduled?.cancel()
    scheduled = nil
    // 取走已经到期的定时任务。若传输随后取消，不能按原来的到期时间立即循环。
    if probe, let retry = bearer.retry, retry <= now { bearer.retry = nil }
    if lookup, let retry = supplement.retry, retry <= now { supplement.retry = nil }
    let credential = service.session.credentialID
    let attempt = Attempt<Outcome> { [self] id in
      defer {
        if authentication?.id == id || checking?.id == id {
          if authentication?.id == id { authentication = nil }
          if checking?.id == id { checking = nil }
          schedule()
        }
      }
      guard service.isValid, service.session.credentialID == credential, manager.candidate == nil else {
        throw CancellationError()
      }
      return try await perform(trigger, service: service, manager: manager, credential: credential,
        probe: probe, lookup: lookup)
    }
    if probe { authentication = attempt }
    if lookup { checking = attempt }
    return try await attempt.value()
  }

  private func perform(
    _ trigger: Trigger, service: APIService, manager: SessionManager, credential: UUID,
    probe: Bool, lookup: Bool
  ) async throws -> Outcome {
    func validate() throws {
      try Task.checkCancellation()
      guard service.isValid, service.session.credentialID == credential,
        manager.candidate == nil else { throw CancellationError() }
    }
    if service.session.ownership.credentialRejected == true {
      return try await recoverCredential(service, manager: manager, credential: credential)
    }

    async let account = lookup ? service.checkAccount(trigger, credential: credential) : nil
    var user: Token?
    var failure: Error?
    if probe {
      let result = await service.probeCurrentUser()
      try validate()
      switch result {
      case .valid(let token):
        user = token
      case .rejected:
        return try await recoverCredential(service, manager: manager, credential: credential)
      case .unavailable(let error):
        if error is CancellationError { throw CancellationError() }
        failure = error
      }
    }
    let result = await account
    try validate()
    try service.publishVerification(result, user: user, authenticationFailure: failure, credential: credential)
    // 用户资料或归属变化已在提交点换人。旧实例不再安排后台任务。
    if !service.isValid { return .sessionChanged }
    try validate()
    if lookup && service.needsVerification {
      supplement.failed(at: now, delays: delays, retryAfter: result?.check.retryAfter)
    }
    if let failure {
      failed(failure, service: service)
      throw failure
    }
    if user != nil { confirmed() }
    return .valid
  }

  private func recoverCredential(
    _ service: APIService, manager: SessionManager, credential: UUID
  ) async throws -> Outcome {
    let previous = service.backendVersion
    manager.rejectCredential(from: service)
    defer { service.publishCredentialRejection(from: previous, credential: credential) }
    do {
      _ = try await renew()
      return .renewed
    } catch {
      if service.isValid, service.session.credentialID != credential { return .renewed }
      guard service.isValid, manager.candidate == nil, !Task.isCancelled else { throw CancellationError() }
      if case APIError.credentialsUnavailable = error {
        manager.requireReauthentication(reason: .missingCredentials)
        throw CancellationError()
      }
      throw error
    }
  }
}
