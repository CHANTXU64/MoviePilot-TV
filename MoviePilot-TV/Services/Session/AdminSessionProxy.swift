import Combine
import Foundation
import Observation

/// 代当前普通账号执行受限的管理员操作。每次会话至多选定一位同服管理员，登录只在此文件内使用，
/// 客户端只在读盘、NFO 和整理记录的闭包里使用，不交给界面。
@MainActor
final class AdminSessionProxy {
  nonisolated deinit {}

  enum Status: Equatable {
    case absent, checking, unavailable, signInRequired, ready

    var reason: String? {
      switch self {
      case .absent: "请先在这台 Apple TV 登录同一台 MoviePilot 的管理员账号"
      case .checking: "正在核实本机管理员登录"
      case .unavailable: "暂时无法核实本机管理员登录，请稍后再试"
      case .signInRequired: "请在这台 Apple TV 重新登录 MoviePilot 管理员账号"
      case .ready: nil
      }
    }
  }

  private weak var member: APIService?
  private weak var manager: SessionManager?
  private var login: BackgroundAdminLogin?
  private var selectedAccountID: UUID?
  private var selected: Bool { selectedAccountID != nil }
  private var stopped = false
  private var rejected: Set<UUID> = []
  private var checking: SharedAttempt<Void>?
  /// SwiftUI 在读取 availability 时只跟踪登录状态，无需把凭据和后台请求暴露给视图。
  @Observable fileprivate final class LoginState {
    nonisolated deinit {}
    var status: Status = .absent
  }
  private let state = LoginState()
  private(set) var status: Status {
    get { state.status }
    set {
      guard newValue != state.status else { return }
      state.status = newValue
      changes.send(availability)
    }
  }
  let changes = PassthroughSubject<Status, Never>()

  init(member: APIService, manager: SessionManager) {
    self.member = member
    self.manager = manager
    status = .absent
    if !candidates.isEmpty { status = .checking }
  }

  private var candidates: [StoredAccount] {
    guard let member, let manager else { return [] }
    return manager.store.index.accounts.filter {
      $0.baseURL == member.baseURL && $0.profileKey != member.session.profileKey && $0.isAdministrator
    }
  }

  private var currentMember: APIService? {
    guard let member, member.isValid, member === manager?.current,
      !member.canRequestSuperUserEndpoints else { return nil }
    return member
  }

  private var active: Bool {
    guard !stopped, let currentMember, currentMember.session.ownership.credentialRejected != true else { return false }
    return currentMember.backendVersion.confirmedSupports(InAppPlaybackAvailability.moviePilotMinimumVersion)
  }

  /// 登录状态只描述后台账号。对外的可用性还要同时核对前台账号。
  var availability: Status {
    guard status == .ready else { return status }
    return active && login?.ready == true ? .ready : .unavailable
  }

  func memberConditionsChanged() {
    guard !stopped else { return }
    changes.send(availability)
    if active, status == .unavailable { resume() }
  }

  var allowsFinishingPlayback: Bool {
    let minimum = InAppPlaybackAvailability.moviePilotMinimumVersion
    guard currentMember?.backendVersion.supportsReading(minimum) == true else { return false }
    if removed { return true }
    return (status == .ready || status == .unavailable)
      && login?.client.backendVersion.supportsReading(minimum) == true
  }

  private func begin(_ trigger: AuthRecovery.Trigger) -> SharedAttempt<Void>? {
    guard active else { return nil }
    if let checking { return checking }
    guard status != .absent, status != .signInRequired else { return nil }
    let attempt = SharedAttempt<Void> { [weak self] id in
      guard let self else { return }
      defer { if checking?.id == id { checking = nil } }
      await verify(trigger)
    }
    checking = attempt
    return attempt
  }

  func resume() {
    _ = begin(.foreground)
  }

  /// 仅检查过查找按钮是否可见时，还没有要恢复的后台登录。
  func resumeIfStarted() {
    if login != nil || checking != nil { resume() }
  }

  func resetPlaybackConfiguration() {
    failedConfigurations.removeAll()
    login?.client.mediaServerConfigCache.invalidateAll()
  }

  func prepare(retry: Bool = false) async {
    if retry, status == .unavailable {
      // 已有续登时目录可以立即退回本人连接，不能让一次强刷阻塞正在播放的条目。
      guard checking == nil, login?.client.authRecovery.isRecovering != true else { return }
      try? await begin(.foreground)?.value()
    } else if status == .checking || checking != nil {
      try? await begin(.startup)?.value()
    }
  }

  private func verify(_ trigger: AuthRecovery.Trigger) async {
    guard let manager else { return }
    while active && !Task.isCancelled {
      if login == nil {
        guard !selected, let row = candidates.first(where: { !rejected.contains($0.id) }) else {
          status = .signInRequired
          return
        }
        guard let stored = manager.store.readAccount(row) else {
          rejected.insert(row.id)
          continue
        }
        login = BackgroundAdminLogin(row: row, stored: stored, manager: manager) { [weak self] login in
          self?.updated(login)
        }
      }
      guard let current = login else { return }
      await current.client.verifyAccount(trigger)
      guard active, !Task.isCancelled else { return }
      if login !== current { continue }
      updated(current)
      if status != .ready { status = .unavailable }
      return
    }
  }

  private func updated(_ source: BackgroundAdminLogin) {
    guard source === login, !stopped else { return }
    if !source.client.isValid {
      rejected.insert(source.row.id)
      login = nil
      status = selected ? .signInRequired : .checking
      if !selected { _ = begin(.startup) }
    } else if source.ready {
      selectedAccountID = source.row.id
      status = .ready
    } else if selected {
      status = .unavailable
    }
  }

  func removingAccount(_ id: UUID) {
    rejected.insert(id)
    if selectedAccountID == id || login?.row.id == id || (!selected && login == nil && !candidates.contains(where: { $0.id != id })) {
      stop(removed: true)
    }
  }

  private var configurations: [String: MediaServerConnectionConfig] = [:]
  private var revisions: [String: UUID] = [:]
  private var failedConfigurations: [String: MediaServerConnectionConfig] = [:]
  private(set) var removed = false

  func stop(removed: Bool = false) {
    guard !stopped else { return }
    stopped = true
    self.removed = removed
    checking?.task.cancel()
    checking = nil
    login?.client.invalidate()
    login = nil
    configurations.removeAll()
    failedConfigurations.removeAll()
    status = removed ? .absent : .signInRequired
  }

  var isReady: Bool { availability == .ready }

  /// 只供已核实的原盘继续读取。换票、归属待核实和初次连接不能借用旧版本。
  var discAuthorization: DiscAuthorization {
    guard !stopped, selected, let member = currentMember, let login, let reader = login.client, reader.isValid else { return .revoked }
    let minimum = InAppPlaybackAvailability.moviePilotMinimumVersion
    let states = [member, reader].map { DiscAuthorization.status(for: $0, since: minimum) }
    if states.contains(.revoked) { return .revoked }
    return login.canContinueDisc && !states.contains(.waiting) ? .valid : .waiting
  }

  var isRenewingAdminCredential: Bool {
    guard active, status == .unavailable, let client = login?.client else { return false }
    return client.isValid && client.session.ownership.credentialRejected == true && client.authRecovery.isRecovering
  }

  func waitForCurrentAdminRenewal() async {
    guard isRenewingAdminCredential, let client = login?.client else { return }
    _ = try? await client.authRecovery.run(SessionOperation.challengeTrigger)
  }

  /// 断线时保留跟踪，等正常登录核实。管理员已被移除或要求重新登录时直接结束。
  var canKeepTrackingDownloads: Bool {
    switch availability {
    case .absent, .signInRequired: return false
    case .checking, .ready: return true
    case .unavailable:
      return checking != nil || [member, login?.client].compactMap { $0 }.contains {
        $0.authRecovery.hasPendingVerification || $0.verificationInterrupted
      }
    }
  }

  /// 不继承普通账号正在执行的写入。回包也必须来自同一次仍有效的登录。
  fileprivate func use<T>(_ work: (APIService) async throws -> T) async throws -> T {
    await prepare()
    try Task.checkCancellation()
    guard isReady, let login else { throw APIError.requestRejected(status.reason ?? "管理员登录不可用") }
    let result = try await SessionOperation.$verifiedMutation.withValue(nil) { try await work(login.client) }
    try Task.checkCancellation()
    guard self.login === login, isReady else { throw CancellationError() }
    return result
  }

  /// 服务器名来自本人的 /clients。完整配置和故障指纹只保留在本次授权内。
  func connect(
    server: PlaybackServer, scope: PlaybackScope, previous: EmbyPlaybackAccount?, previousServerID: String?,
    session: URLSession, forceRefresh: Bool, onStaleConfiguration: (APIError) -> Void,
    validate: @escaping @MainActor @Sendable () throws -> Void
  ) async throws -> EmbyServerConnection? {
    guard server.type.lowercased() == "emby", server.isEnabled, scope.apiService === member,
      !PlaybackPreferences.moviePilotOnly else { return nil }
    return try await use { api in
      let name = server.name
      let config: MediaServerConnectionConfig
      do {
        let all = try await api.fetchCachedMediaServers(forceRefresh: forceRefresh)
        try validate()
        let matches = all.filter { $0.name == name && $0.type.lowercased() == "emby" && $0.isEnabled }
        guard matches.count == 1, let value = matches.first?.config else {
          configurations[name] = nil
          return nil
        }
        config = value
        if configurations[name] != value { revisions[name] = UUID() }
        configurations[name] = value
      } catch {
        try validate()
        guard let failure = error as? APIError, failure.isTemporary, let prior = configurations[name] else { throw error }
        api.mediaServerConfigCache.removeCachedValue(forKey: "MediaServers")
        onStaleConfiguration(failure)
        config = prior
      }
      guard isReady, !PlaybackPreferences.moviePilotOnly, config.apiKey != nil, !config.candidateBaseURLs.isEmpty
      else { return nil }
      if let failed = failedConfigurations[name], failed.apiKey == config.apiKey,
        failed.candidateBaseURLs == config.candidateBaseURLs { return nil }
      failedConfigurations[name] = nil
      // 先用本人的凭据核对本轮绑定。没绑定时与 MP 一样，按本人用户名、配置用户名、管理员选用户。
      // 读取失败和重名时不探测 Emby，也不查用户列表。
      let entries = try await scope.fetchMediaServerBindings(checking: name).filter {
        $0.server == name && $0.serverType == "emby"
      }
      try validate()
      guard entries.count == 1, let binding = entries.first?.binding, binding.isReadable,
        binding.isPersonal || binding.status == .unbound
      else { return nil }
      let connector = EmbyConnector(scope: scope, previous: previous, previousServerID: previousServerID,
        authorization: DelegatedPlaybackAuthorization(destination: server.destination, revision: revisions[name]),
        verifiedBinding: binding)
      let connection = try await connector.connect(
        server: MediaServerConf(name: name, type: server.type, enabled: FlexibleBool(true)), config: config,
        candidateBaseURLs: config.candidateBaseURLs, preferredUserName: scope.apiService?.currentUserName, session: session, validate: validate)
      return connection as? EmbyServerConnection
    }
  }

  func rejectConfiguration(named name: String) { failedConfigurations[name] = configurations[name] }

  /// 只提供已核实代查账号的分区标识，管理员变更后不沿用原账号的整理记录。
  var transferPartition: String? {
    guard isReady, let account = login?.client.session.account else { return nil }
    return LibraryRecognitionHistory.digest([account.key])
  }

  /// 点播和用户主动查找需要这次核实的结果。已有核实时加入它，失败后再次操作才主动重连。
  fileprivate func prepareForDisc() async throws {
    if !isReady { try await begin(.foreground)?.value() }
  }

  fileprivate var discFailure: DiscError { availability.reason.map(DiscError.adminLogin) ?? .unavailable }

  /// 播放只接受由本人媒体连接核实的电影或单集，调用方拿不到管理员凭据。读盘规则和管理员自己播放时一样。
  func prepareBluRayPlayback(for target: VerifiedPlaybackTarget) async throws -> BluRayDisc {
    guard let member = currentMember, member === target.scope.apiService else { throw DiscError.scope }
    try await prepareForDisc()
    try target.scope.check()
    guard isReady, let login else { throw DiscLookupMiss(reason: discFailure) }
    func locate() async throws -> BluRayDisc {
      // 新请求必须已就绪。准备期间及交付时由同一份 DiscAccess 等待续登并复核双方身份。
      try await SessionOperation.$verifiedMutation.withValue(nil) {
        try await MoviePilotDiscLocator.prepare(target, using: login.client, proxy: self) { [weak self, weak login] in
          guard let self, let login, self.discAuthorization == .valid, self.login === login,
            self.currentMember === target.scope.apiService else { throw DiscError.scope }
        }
      }
    }
    guard let access = target.connection.delegatedAuthorization else { return try await locate() }
    return try await access.duringDiscPreparation(locate)
  }

  func supplement(
    _ request: ExternalEvidenceRequest, directory: any TmdbEpisodeDirectory, deadline: ContinuousClock.Instant
  ) async throws -> (locale: String?, complete: Bool) {
    try await use { api in
      let access = try await api.fetchTmdbAccess()
      let evidence = await TmdbEpisodeEvidence.collect(request, access: access, directory: directory, deadline: deadline)
      return (access.locale, evidence.isComplete)
    }
  }

  #if TESTING
    var createdSessionScope: Bool { login?.client.hasSessionScopeForTesting == true }
    var verificationPendingForTesting: Bool { login?.client.authRecovery.hasPendingVerification == true }
    func setVerificationTimingForTesting(delays: [TimeInterval], now: @escaping () -> Date) {
      login?.client.authRecovery.delaysForTesting = delays
      login?.client.authRecovery.nowForTesting = now
    }
  #endif
}

/// 后台只沿用认证流程。票据更新、拒绝和退避都局限于内存，不选人、不持久化。
@MainActor
private final class BackgroundAdminLogin: AuthenticationOwner {
  nonisolated deinit {}
  let row: StoredAccount
  private let stored: InitialSession
  private let changed: (BackgroundAdminLogin) -> Void
  private(set) var client: APIService!
  private(set) var candidate: UUID?
  private var verifiedUser = false

  init(row: StoredAccount, stored: InitialSession, manager: SessionManager, changed: @escaping (BackgroundAdminLogin) -> Void) {
    self.row = row
    self.stored = stored
    self.changed = changed
    client = manager.backgroundClient(for: stored.state, login: self)
  }

  var canContinueDisc: Bool {
    client.isValid && verifiedUser && client.session.canMaintainAccount && client.canRequestSuperUserEndpoints
  }

  var ready: Bool {
    canContinueDisc && client.backendVersion.confirmedSupports(InAppPlaybackAvailability.moviePilotMinimumVersion)
  }

  func requireReauthentication(reason: LoginDraftReason) {
    client.invalidate()
    changed(self)
  }

  func rejectCredential(from service: APIService) {
    guard service === client, service.isValid else { return }
    verifiedUser = false
    var state = service.session
    state.ownership.pending = true
    state.ownership.credentialRejected = true
    state.backendVersion = state.backendVersion.pending
    service.markCredentialRejected(state)
    changed(self)
  }

  func renew(from service: APIService, attempt: UUID) async throws -> Token {
    guard service === client, client.isValid, candidate == nil else { throw CancellationError() }
    guard let username = stored.username?.nilIfBlank, let password = stored.password, !password.isEmpty else {
      throw APIError.credentialsUnavailable
    }
    candidate = attempt
    defer {
      candidate = nil
      if service.isValid { service.authRecovery.schedule() }
    }
    let result: APIServiceLoginResult
    do {
      result = try await service.performLoginRequest(
        username: username, password: password, fromLoginPage: false, attempt: attempt)
    } catch {
      guard service.isValid, !Task.isCancelled else { throw CancellationError() }
      switch error {
      case APIError.credentialsRejected: requireReauthentication(reason: .credentialsRejected)
      case APIError.mfaUnsupported: requireReauthentication(reason: .mfaUnsupported)
      default: break
      }
      throw error
    }
    try Task.checkCancellation()
    guard service.isValid else { throw CancellationError() }
    try install(user: result.token, check: result.check, renewal: result)
    return result.token
  }

  func acceptProbe(from service: APIService, credential: UUID, user: Token?, check: AccountCheck?) throws {
    guard service === client, service.isValid, service.session.credentialID == credential, candidate == nil,
      service.session.ownership.credentialRejected != true else { throw CancellationError() }
    try install(user: user, check: check)
  }

  private func install(user: Token?, check: AccountCheck?, renewal: APIServiceLoginResult? = nil) throws {
    let old = client.session
    let nextUser = user ?? old.currentUser
    let transition = SessionManager.SessionTransition(
      from: old, baseURL: old.baseURL, user: nextUser, source: renewal == nil ? .probe : .renewal, check: check)
    guard APIServiceSessionState.profile(baseURL: old.baseURL, user: nextUser) == row.profileKey,
      nextUser?.canRequestSuperUserEndpoints == true,
      old.ownership.lastConfirmed == nil || transition.ownership.lastConfirmed == old.ownership.lastConfirmed
    else {
      requireReauthentication(reason: .credentialsRejected)
      throw CancellationError()
    }
    if user != nil { verifiedUser = true }
    let version = old.version(after: check, isProbe: renewal == nil)
    let next = APIServiceSessionState(
      baseURL: old.baseURL, token: renewal?.token.access_token ?? old.token, currentUser: nextUser,
      imageNamespace: old.imageNamespace, ownership: transition.ownership, backendVersion: version,
      instanceID: old.instanceID, credentialID: renewal == nil ? old.credentialID : UUID())
    client.install(next, cookies: renewal?.cookies ?? [], check: check, probe: renewal == nil)
    changed(self)
  }

  func acceptBaseSettings(
    _ basic: GlobalSettings?, from service: APIService, credential: UUID, failure: VerificationFailure?
  ) throws {
    guard service === client, service.isValid, service.session.credentialID == credential else { throw CancellationError() }
    var state = service.session
    state.backendVersion = basic.map { BackendVersion($0.BACKEND_VERSION) } ?? state.backendVersion.afterRefreshFailure
    service.installBaseSettings(basic, state: state, failure: failure)
    changed(self)
  }
}

extension APIService {
  /// 找盘、整理记录和 NFO 都由这里选读取账号：本机有可用的同服管理员登录就用管理员，没有才用本人权限。
  /// 管理员自己登录时没有代理，直接用本人。
  /// `retry` 用于用户主动查找：管理员登录暂时不可用时先重新核实一次。
  func readingDiscs<T>(retry: Bool = false, _ body: (APIService) async throws -> T) async throws -> T {
    if let proxy = adminSessionProxy {
      if retry { try await proxy.prepareForDisc() } else { await proxy.prepare() }
      if proxy.isReady { return try await proxy.use(body) }
    }
    guard canReadLocalDisc else { throw adminSessionProxy?.discFailure ?? .unavailable }
    return try await body(self)
  }

  /// 需要按读取账号分区缓存时，先加入本机管理员的登录核实。本人有权限时不启动后台登录。
  func prepareTransferHistory() async -> Bool {
    if !accessPolicy.canViewHistory { await adminSessionProxy?.prepare() }
    return canReadTransferHistory
  }

  /// MP 给每个有权限的账号返回同样的整理记录。本人能看就用本人，不能看时由本机的同服管理员登录代查。
  func readingTransferHistory<T>(_ body: (APIService) async throws -> T) async throws -> T {
    if accessPolicy.canViewHistory { return try await body(self) }
    guard let adminSessionProxy else { throw CancellationError() }
    return try await adminSessionProxy.use(body)
  }
}

/// 试看只接收匹配范围内的回执和进度。全服查重与后续跟踪使用同一可见范围。
@MainActor
struct EpisodeTrialLookup {
  private let member: APIService
  init(_ member: APIService) { self.member = member }

  private func query<T>(_ body: (APIService) async throws -> T) async throws -> T {
    if member.canRequestSuperUserEndpoints { return try await body(member) }
    guard let proxy = member.adminSessionProxy, member.accessPolicy.canSubscribe,
      member.playbackAvailability.isEnabled() else { throw CancellationError() }
    return try await proxy.use(body)
  }

  func conflict(for request: EpisodeTrialRequest, excluding markers: Set<String>) async throws -> EpisodeTrialProgress? {
    try await query { api in
      let all = try await api.fetchSubscriptions(forceRefresh: true)
      return Self.conflict(
        for: request, subscriptions: all, excluding: markers, member: member.currentUserName,
        isAdministrator: member.canRequestSuperUserEndpoints)
    }
  }

  /// 管理员建订阅按全服查重。普通账号的占位订阅只与本人冲突。
  private static func conflict(
    for request: EpisodeTrialRequest, subscriptions: [Subscribe], excluding ownMarkers: Set<String>,
    member: String?, isAdministrator: Bool
  ) -> EpisodeTrialProgress? {
    let related = subscriptions.filter { row in
      guard isRelated(row, to: request), !ownMarkers.contains(row.filter ?? "") else { return false }
      return isAdministrator || !row.hasEpisodeTrialMarker || row.username == member
    }
    if let row = related.first(where: {
      $0.season == request.season && trimmedNonEmpty([$0.episode_group]) == request.episodeGroup
        && $0.identity.map(request.knownIdentities.contains) == true
    }) {
      return existingSubscription(row, member: member, isAdministrator: isAdministrator)
    }
    return related.isEmpty ? nil : .unavailable("已有相关订阅，无法确认与当前季集使用同一套编号")
  }

  static func existingSubscription(
    _ row: Subscribe, member: String?, isAdministrator: Bool
  ) -> EpisodeTrialProgress {
    if isAdministrator, row.hasEpisodeTrialMarker, row.username != member {
      return .unavailable("其他家人正在试看这一季，请到订阅列表查看，或切回发起账号处理")
    }
    return row.state == "S" ? .subscriptionPaused : .waitingForSubscription
  }

  private static func isRelated(_ row: Subscribe, to request: EpisodeTrialRequest) -> Bool {
    guard row.type == "电视剧", row.season == nil || row.season == request.season else { return false }
    let names = [request.media.title, request.media.original_title].compactMap { trimmedNonEmpty([$0]) }
    let rowName = trimmedNonEmpty([row.name])
    let sameTitle = rowName.map { name in names.contains { $0.caseInsensitiveCompare(name) == .orderedSame } } ?? false
    // 年份可能是空字符串，和没有年份一样处理。
    let rowYear = trimmedNonEmpty([row.year])
    let mediaYear = trimmedNonEmpty([request.media.year])
    if let identity = row.identity {
      if request.knownIdentities.contains(identity) { return true }
      // 同一个来源的编号对不上：多半是另一部剧（比如同名翻拍，年份不同）。但 TMDB 合并重复条目后，旧订阅会留着旧编号，
      // MoviePilot 不会把它和新的试看订阅合并；片名和年份都对得上时仍算同一部，免得重复下载。
      // 任一边没有年份时不认：宁可漏挡一条旧编号的订阅，也不把同名的另一部剧当成同一部挡住试看。
      if request.knownIdentities.contains(where: { $0.source == identity.source }) {
        return sameTitle && rowYear != nil && rowYear == mediaYear
      }
    }
    // 跨来源认不出时看片名和年份。
    return sameTitle && (rowYear == nil || mediaYear == nil || rowYear == mediaYear)
  }

  func rule() async throws -> EpisodeTrialRule {
    try await query { api in
      guard let account = api.session.account else { throw OwnershipUnconfirmed.pending }
      guard let data = api.accountData.readTrialData(.rule, for: account) else { return EpisodeTrialRule() }
      return (try? JSONDecoder().decode(EpisodeTrialRule.self, from: data)) ?? EpisodeTrialRule()
    }
  }

  /// 本人订阅完成后不再出现在可见列表里。只核对本机记录的单条补搜回执，不返回批次内的资源。
  func submittedDownload(for credential: EpisodeTrialCredential) async throws -> Bool? {
    guard credential.subscriptionID != nil, let batchID = credential.batchID,
      credential.owner == member.currentUserName else { return nil }
    return try await query { api in
      let batch = try await api.fetchEpisodeTrialBatch(id: batchID)
      guard batch.total_count == 1, batch.isFinished || batch.submittedCount > 0 else { return nil }
      return batch.submittedCount > 0
    }
  }

  func globalGroups() async throws -> [String] {
    try await query { try await $0.fetchSubscribeFilterRuleGroups() }
  }

  func downloadHistory(
    page: Int, target: EpisodeTrialTarget, request: EpisodeTrialRequest?
  ) async throws -> (records: [EpisodeTrialHistoryRecord], hasMore: Bool) {
    try await query { api in
      let batch = try await api.fetchEpisodeTrialDownloadHistory(page: page)
      let matching = batch.filter { record in request.map { record.matches($0) } ?? record.matches(target) }
      return (matching, batch.count >= APIService.episodeTrialHistoryPageSize)
    }
  }

  typealias TransferPages = TransferRecordPages<EpisodeTrialHistoryRecord>

  enum TransferRead {
    case found(EpisodeTrialHistoryRecord)
    case empty
    case more(TransferPages.Prefix)
    case inconsistent
  }

  /// 分页在管理员查询边界内完成，只交付本次回执的记录和续读所需的编号。
  func transferHistory(
    title: String?, target: EpisodeTrialTarget, receipt: EpisodeTrialService.DownloadReceipt,
    resume: TransferPages.Prefix?, pageLimit: Int, check: () throws -> Void
  ) async throws -> TransferRead {
    func matches(_ record: EpisodeTrialHistoryRecord) -> Bool {
      guard record.download_hash == receipt.hash, record.matches(target) else { return false }
      guard let submitted = receipt.date else { return true }
      return record.date.map { $0 >= submitted } ?? false
    }
    var pages = TransferPages(pageSize: APIService.episodeTrialHistoryPageSize, resuming: resume)
    let budget = TransferRecordQuery.Budget(pageLimit)
    while await budget.take() {
      try check()
      let page = pages.page
      let batch = try await query { api in
        try await api.fetchEpisodeTrialTransferHistory(title: title, page: page)
      }
      try check()
      // 同秒记录可能跨页，只有严格早于下载时间才能停止。
      let earlier: Bool
      if let submitted = receipt.date, let last = batch.records.last?.date, last < submitted {
        let stamp = /[0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2}:[0-9]{2}/
        earlier = submitted.wholeMatch(of: stamp) != nil && last.wholeMatch(of: stamp) != nil
      } else { earlier = false }
      pages.consume(batch, id: { $0.id }, keeping: matches, stopAfterPage: { earlier || !$0.isEmpty })
      if let record = pages.records.first, record.status == true || pages.complete { return .found(record) }
      guard pages.consistent else { return .inconsistent }
      if pages.complete { return .empty }
    }
    guard let prefix = pages.prefix else { return .inconsistent }
    return .more(prefix)
  }

  func queuedDownloads(
    target: EpisodeTrialTarget, receipts: [EpisodeTrialService.DownloadReceipt]
  ) async throws -> [Set<String>] {
    try await query { api in
      let jobs = try await api.fetchEpisodeTrialTransferQueue()
      return receipts.map { receipt in
        Set(jobs.flatMap { $0.downloaders(for: target, hash: receipt.hash, among: receipt.possibleDownloaders) })
      }
    }
  }

  struct Progress {
    let hash: String
    let season_episode: String?
    let state: String?
    let progress: Double?
    let dlspeed: String?
    let selectedSize: Double?
    let left_time: String?
  }

  func downloads(on client: String, matching hashes: Set<String>) async throws -> [Progress] {
    try await query { api in
      try await api.fetchDownloading(clientName: client).compactMap { task in
        guard let hash = task.hash, hashes.contains(hash) else { return nil }
        return Progress(hash: hash, season_episode: task.season_episode, state: task.state,
          progress: task.progress, dlspeed: task.dlspeed, selectedSize: task.selectedSize, left_time: task.left_time)
      }
    }
  }

  func enabledClients() async throws -> [String] {
    try await query { api in
      try await api.fetchEpisodeTrialDownloadClients(forceRefresh: true).filter { $0.enabled?.value != false }.map(\.name)
    }
  }

  func warmClientTypes() async throws {
    try await query { api in _ = try await api.fetchEpisodeTrialDownloadClients() }
  }

  func requestOrganization() async throws -> Bool {
    try await query { api in try await api.runDownloadTransfer().success }
  }
}

extension AdminSessionProxy {
  func downloaderType(_ name: String, allowExpired: Bool) -> String? {
    guard isReady else { return nil }
    return login?.client.cachedEpisodeTrialDownloadClients(allowExpired: allowExpired)?.first { $0.name == name }?.type
  }
}
