import Foundation

/// 认证恢复只负责核实与换票。是否持久化、是否切换前台实例由各自的登录负责。
@MainActor
protocol AuthenticationOwner: AnyObject {
  var candidate: UUID? { get }
  func renew(from service: APIService, attempt: UUID) async throws -> Token
  func rejectCredential(from service: APIService)
  func requireReauthentication(reason: LoginDraftReason)
  func acceptProbe(from service: APIService, credential: UUID, user: Token?, check: AccountCheck?) throws
  func acceptBaseSettings(
    _ basic: GlobalSettings?, from service: APIService, credential: UUID, failure: VerificationFailure?
  ) throws
}

extension SessionManager: AuthenticationOwner {}

/// 每个客户端独占一次认证恢复。调用者只等当前尝试，下一次尝试由本实例调度。
@MainActor
final class AuthRecovery {
  nonisolated deinit {}

  enum Trigger {
    case startup, foreground, tabChange, write, challenge, backgroundChallenge, retry, businessSuccess

    var checksUser: Bool { self == .foreground || self == .tabChange || self == .startup }
    var requiresAccountCheck: Bool { checksUser || self == .write }
    var canRestart: Bool { requiresAccountCheck || self == .challenge }
    var skipsBackoff: Bool { requiresAccountCheck }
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

  private weak var service: APIService?
  private var authentication: SharedAttempt<Outcome>?
  private var checking: (attempt: SharedAttempt<Outcome>, trigger: Trigger)?
  private var login: SharedAttempt<Token>?
  private var scheduled: SharedAttempt<Void>?
  private var bearer = Budget()
  private var supplement = Budget()
  private var lastFailure: Error?
  private var blocked: RedirectFailure?
  private var ambiguousChallenges = 0
  /// 当前实例上次确认凭据有效的时刻：认证业务请求成功、探测成功或换票成功。
  /// 新实例从创建时算起，冷启动和登录后紧接着就有核验和页面请求。
  private var lastAuthenticated = Date()

  init(service: APIService) { self.service = service }

  #if TESTING
    var delaysForTesting: [TimeInterval]?
    var nowForTesting: () -> Date = Date.init
    var isRetryScheduled: Bool { scheduled != nil || authentication != nil }
    var waitingCallers: Int { authentication?.completion.waiterCount ?? 0 }
    var waitingForAccount: Int { checking?.attempt.completion.waiterCount ?? 0 }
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
  var hasPendingVerification: Bool { scheduled != nil || checking != nil || isRecovering }
  var lastFailureWasTemporary: Bool { (lastFailure as? APIError)?.isTemporary == true }

  /// 超过 10 分钟没有成功的 MP 认证请求（含后台请求），用户首次写入先确认登录。阈值尚未经实测。
  var isIdle: Bool { now.timeIntervalSince(lastAuthenticated) > 600 }

  func noteAuthenticated() { lastAuthenticated = now }

  var isRecovering: Bool { authentication != nil || login != nil }
  var hasRecoveryAttempt: Bool { isRecovering || lastFailure != nil }
  var canReadBaseSettings: Bool { supplement.allows(.write, at: now) }

  /// 普通请求保留配置提示和可继续恢复的临时错误。暂停后不能让读取循环用上次错误无限重试，
  /// 探测的 404 和权限拒绝也不能当作原接口的回执。资源、详情和合集还要区分单项失败与整批认证失败。
  func requestFailure(_ error: Error, preserveOrigin: Bool) -> Error {
    let failure = error as? APIError
    let retryable = failure?.isTemporary == true && !bearer.exhausted
    if preserveOrigin || failure?.isEndpointRejection == true || (failure?.canRetryRead == true && !retryable) {
      return AuthenticationRecoveryFailure(underlying: error, canRetryRead: retryable)
    }
    return error
  }

  func reset() {
    scheduled?.task.cancel()
    scheduled = nil
    authentication?.task.cancel()
    checking?.attempt.task.cancel()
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

  /// 只跟随会话已经发起或排定的凭据恢复。截止时间限制加入下一轮，不中止其他请求共享的认证。
  func waitForPendingAuthentication(until deadline: Date) async {
    while !Task.isCancelled, deadline > Date() {
      if let authentication {
        _ = try? await authentication.value()
      } else if let login {
        _ = try? await login.value()
      } else if let retry = bearer.retry, retry.timeIntervalSince(now) < deadline.timeIntervalSinceNow {
        // 独立补查在途时，schedule() 要等它结束才能安装已经排定的认证重试。
        if let checking {
          _ = try? await checking.attempt.value()
        } else if let scheduled {
          _ = try? await scheduled.value()
        } else {
          return
        }
      } else {
        return
      }
    }
  }

  /// 并发调用共享密码请求。登录的提交与密码、MFA 拒绝均由同一候选编号裁决。
  func renew() async throws -> Token {
    try Task.checkCancellation()
    if let login { return try await login.value() }
    try checkBudget(.write)
    guard let service, service.isValid, let manager = service.authenticationOwner,
      manager.candidate == nil else { throw CancellationError() }
    let credential = service.session.credentialID
    let attempt = SharedAttempt<Token> { [self] id in
      defer {
        if login?.id == id {
          login = nil
          schedule()
        }
      }
      guard service.isValid, service.session.credentialID == credential, login?.id == id,
        manager.candidate == nil else { throw CancellationError() }
      do {
        let token = try await manager.renew(from: service, attempt: id)
        noteAuthenticated()
        return token
      } catch {
        // 只在密码请求的发起处计次，等待它的调用方不再各记一次。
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

  /// 只有 /user/current 自身无法识别的质询计入无定论。原凭据未被拒绝时换票失败不启动自动登录。
  private func failed(_ error: Error, service: APIService, automatically: Bool = true) {
    guard !(error is CancellationError) else { return }
    // 缺少保存的密码时没有发起登录，已有的主凭据探测和退避仍然有效。
    if case APIError.credentialsUnavailable = error { return }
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
      if service.backgroundLogin == nil { NotificationCenter.default.post(name: .sessionRecoveryBlocked, object: service) }
    case APIError.authenticationChallenge:
      ambiguousChallenges += 1
      if ambiguousChallenges == 3, service.backgroundLogin == nil {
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

  /// 同一个成功回执更新闲置时间并按需唤起补查，不替代主凭据验证。
  func businessSucceeded(credential: UUID) {
    guard let service, service.isValid, service.token != nil, service.session.credentialID == credential,
      service.session.ownership.credentialRejected != true else { return }
    noteAuthenticated()
    guard service.needsVerification, supplement.attempts > 0, !delays.isEmpty, !isRecovering, checking == nil,
      supplement.allows(.businessSuccess, at: now) else { return }
    Task { [weak self, weak service] in
      guard let self, let service, service.session.credentialID == credential else { return }
      _ = try? await run(.businessSuccess)
    }
  }

  func schedule() {
    scheduled?.task.cancel()
    scheduled = nil
    guard let service, service.isValid, service.token != nil, !isRecovering, checking == nil,
      service.authenticationOwner?.candidate == nil, blocked == nil, !delays.isEmpty else { return }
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
    scheduled = SharedAttempt { [weak self] _ in
      do { try await Task.sleep(for: .seconds(delay)) } catch { return }
      guard let self, !Task.isCancelled else { return }
      self.scheduled = nil
      // 睡眠按经过时间计算，Retry-After 等截止时间按系统时间计算。回拨后继续等剩余时间。
      guard self.now >= due else {
        self.schedule()
        return
      }
      _ = try? await self.run(.retry)
    }
  }

  @discardableResult
  func run(_ trigger: Trigger) async throws -> Outcome {
    try Task.checkCancellation()
    guard let service, service.isValid, service.token?.isEmpty == false,
      let manager = service.authenticationOwner else { throw CancellationError() }
    let credential = service.session.credentialID
    let pendingCheck = checking?.attempt
    func wait(for attempt: SharedAttempt<Outcome>) async throws -> Outcome {
      let outcome = try await attempt.value()
      // 用户探测和已开始的独立补查可以并行，需要账号结论的入口等待两者完成。
      guard trigger.requiresAccountCheck, let pendingCheck, pendingCheck !== attempt,
        case .valid = outcome, service.isValid, service.session.credentialID == credential else { return outcome }
      return try await pendingCheck.value()
    }
    func needsLookup() -> Bool {
      checking == nil && supplement.allows(trigger, at: now) && service.shouldCheckAccount(trigger)
    }
    if let authentication {
      // 加入业务质询时把缺少的核对交给同一次探测。即使探测失败，仍须据归属冲突隔离旧分区。
      if trigger.requiresAccountCheck, login == nil, service.session.ownership.credentialRejected != true,
        needsLookup() {
        checking = (authentication, trigger)
      }
      return try await wait(for: authentication)
    }
    if let login {
      _ = try await login.value()
      return .renewed
    }
    guard manager.candidate == nil else { throw CancellationError() }
    if let blocked, !trigger.canRestart { throw APIError.untrustedRedirect(blocked) }
    let challenged = trigger == .challenge || trigger == .backgroundChallenge
    let retryUser = trigger == .retry && bearer.retry.map { $0 <= now } == true
    let probe = trigger.checksUser || challenged || retryUser || !service.hasVerifiedUser
      // 登录资料缺少有效 `user_id` 时建不起账号分区，写入前仍会用默认 `.write` 核验。
      // 这时可能没有待补核的项（`needsVerification` 为 false），仍须探测 `/user/current` 确认凭据没被拒。
      || (trigger == .write && (isIdle || blocked != nil || !service.needsVerification))
    if probe { try checkBudget(trigger) }
    if !probe, let pendingCheck { return try await pendingCheck.value() }
    let lookup = !challenged && needsLookup()
    guard probe || lookup else { return .valid }

    scheduled?.task.cancel()
    scheduled = nil
    // 取走已经到期的定时任务。若传输随后取消，不能按原来的到期时间立即循环。
    if probe, let retry = bearer.retry, retry <= now { bearer.retry = nil }
    if lookup, let retry = supplement.retry, retry <= now { supplement.retry = nil }
    let attempt = SharedAttempt<Outcome> { [self] id in
      defer {
        if authentication?.id == id || checking?.attempt.id == id {
          if authentication?.id == id { authentication = nil }
          if checking?.attempt.id == id { checking = nil }
          schedule()
        }
      }
      guard service.isValid, service.session.credentialID == credential, manager.candidate == nil else {
        throw CancellationError()
      }
      return try await perform(id, service: service, manager: manager, credential: credential, probe: probe)
    }
    if probe { authentication = attempt }
    if lookup { checking = (attempt, trigger) }
    return try await wait(for: attempt)
  }

  private func perform(
    _ id: UUID, service: APIService, manager: any AuthenticationOwner, credential: UUID, probe: Bool
  ) async throws -> Outcome {
    func validate() throws {
      try Task.checkCancellation()
      guard service.isValid, service.session.credentialID == credential,
        manager.candidate == nil else { throw CancellationError() }
    }
    if service.session.ownership.credentialRejected == true {
      return try await recoverCredential(service, manager: manager, credential: credential)
    }

    func lookupTrigger() -> Trigger? { checking?.attempt.id == id ? checking?.trigger : nil }
    let initialLookup = lookupTrigger()
    async let account: APIService.AccountLookup? = {
      guard let initialLookup else { return nil }
      return await service.checkAccount(initialLookup, credential: credential)
    }()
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
    var result = await account
    if initialLookup == nil, let joined = lookupTrigger() {
      try validate()
      result = await service.checkAccount(joined, credential: credential)
    }
    try validate()
    try service.publishVerification(result, user: user, authenticationFailure: failure, credential: credential)
    // 用户资料或归属变化已在提交点换人。旧实例不再安排后台任务。
    if !service.isValid { return .sessionChanged }
    try validate()
    if result != nil && service.needsVerification {
      supplement.failed(at: now, delays: delays, retryAfter: result?.check.retryAfter)
    }
    if let failure {
      failed(failure, service: service)
      throw failure
    }
    if user != nil {
      confirmed()
      noteAuthenticated()
    }
    return .valid
  }

  private func recoverCredential(
    _ service: APIService, manager: any AuthenticationOwner, credential: UUID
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
