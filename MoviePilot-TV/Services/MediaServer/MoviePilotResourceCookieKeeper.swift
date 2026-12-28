import Combine
import Foundation

/// 一条同源视频路由的请求头。探测、换票、退避都交给当前实例已有的认证恢复。
@MainActor
final class MoviePilotResourceCookieKeeper: PlaybackRouteCredentials {
  nonisolated deinit {}
  private let scope: PlaybackScope
  private let url: URL
  private var vault: ResourceCookieVault
  private var request: ResourceCookieVault.Request
  private var timer: (due: Date, task: Task<Void, Never>)?
  private var challenge: Task<Void, Never>?
  private var observation: AnyCancellable?
  #if TESTING
    var missingCookieDelayForTesting: TimeInterval?
  #endif
  var onChange: (@MainActor ([String: String]) -> Void)?

  init?(scope: PlaybackScope, url: URL, changed: (@MainActor ([String: String]) -> Void)? = nil) {
    guard let api = scope.apiService, isMoviePilotAPIURL(url, baseURL: api.baseURL),
      moviePilotEndpointSegments(url, baseURL: api.baseURL) == ["mediaserver", "stream"],
      url.scheme?.lowercased() == URL(string: api.baseURL)?.scheme?.lowercased() else { return nil }
    self.scope = scope
    self.url = url
    onChange = changed
    vault = api.requestCookieVault
    request = vault.request(for: url)
    observation = NotificationCenter.default.publisher(for: ResourceCookieVault.didChange)
      .sink { [weak self] notification in
        guard let updated = notification.object as? ResourceCookieVault else { return }
        Task { @MainActor [weak self] in self?.observe(updated) }
      }
    schedule()
  }

  var headers: [String: String] { request.header.map { ["Cookie": $0] } ?? [:] }
  var requestCookieVault: ResourceCookieVault? { vault }
  var isReady: Bool { request.hasResource }
  var isActive: Bool { observation != nil && scope.canContinue }

  private func observe(_ updated: ResourceCookieVault) {
    guard isActive, let api = scope.apiService, updated === api.requestCookieVault else { return }
    let latest = updated.request(for: url)
    let replaced = updated !== vault
    let credentialsChanged = replaced || updated.isRevoked || !latest.matchesResources(of: request)
    let headerChanged = latest.header != request.header
    vault = updated
    request = latest
    // 代理 Cookie 单独变化只影响下一次读取，不唤醒等候资源令牌的请求，也不重置续期定时器。
    guard credentialsChanged else { return }
    if headerChanged || replaced { onChange?(headers) }
    schedule()
  }

  private func schedule(recheckingAt retry: Date? = nil) {
    timer?.task.cancel()
    timer = nil
    guard !vault.isRevoked else { return }
    // 换票后旧保管库已撤销。新保管库缺少资源令牌时，立即向会话层申请一次。
    guard let due = retry ?? (request.hasResource ? request.renewalDate : Date()) else { return }
    timer = (due, Task { [weak self] in
      let delay = max(0, due.timeIntervalSinceNow)
      guard (try? await Task.sleep(for: .seconds(min(delay, 86400)))) != nil else { return }
      guard due <= Date() else { self?.schedule(recheckingAt: retry); return }
      await self?.renew(background: true, canRecheck: retry == nil)
    })
  }

  /// 只有原站拒绝当前请求头才探测凭据。403 是业务拒绝。
  @discardableResult func refused(_ status: Int, forCurrentHeaders: Bool = true) -> Task<Void, Never>? {
    guard status == 401, observation != nil else { return nil }
    if let challenge { return challenge }
    let original = vault
    let sent = request
    challenge = Task { [weak self] in
      guard let self else { return }
      defer { challenge = nil }
      guard isActive, let api = scope.apiService else { return }
      let deadline = Date().addingTimeInterval(MediaServerHTTP.videoAuthorizationTimeout)
      if forCurrentHeaders, original === vault, request.matchesResources(of: sent) {
        await renew(background: false)
      }
      guard isActive else { return }
      // 新 Cookie 可能已经入库，而变更通知还在主线程排队。先交付新头，再唤醒读取器。
      if sent.hasNewCredential(in: api.requestCookieVault) {
        observe(api.requestCookieVault)
        return
      }
      await api.authRecovery.waitForPendingAuthentication(until: deadline)
      guard isActive else { return }
      observe(api.requestCookieVault)
      // 换票成功但新保管库仍空时，等已经发起的即时补签。同库未发令牌时不等 30 秒后的例行补查。
      if !isReady, let timer, timer.due <= Date() {
        await timer.task.value
        guard isActive else { return }
        await api.authRecovery.waitForPendingAuthentication(until: deadline)
        if isActive { observe(api.requestCookieVault) }
      }
    }
    return challenge
  }

  var needsRenewal: Bool {
    guard observation != nil, let current = scope.apiService?.requestCookieVault else { return false }
    let latest = current.request(for: url)
    return current !== vault || !latest.matchesResources(of: request)
      || !latest.hasResource || latest.renewalDate.map { $0 <= Date() } == true
  }

  func beforeResume() async {
    guard let current = scope.apiService?.requestCookieVault else { return }
    observe(current)
    if needsRenewal { await renew(background: false) }
  }

  private func renew(background: Bool, canRecheck: Bool = true) async {
    guard isActive, !vault.isRevoked, let api = scope.apiService else { return }
    let original = vault
    let sent = request
    let renewed = await SessionOperation.$isBackground.withValue(background) {
      try? await api.renewResourceCookie(for: sent, in: original)
    }
    guard isActive else { return }
    observe(api.requestCookieVault)
    // 传输失败的退避由 AuthRecovery 负责。仅探测成功却没签发新令牌时补查一次。
    guard renewed == false, canRecheck, original === vault, request.matchesResources(of: sent),
      !request.hasResource || request.renewalDate.map({ $0 <= Date() }) == true else { return }
    var delay: TimeInterval = 30
    #if TESTING
      delay = missingCookieDelayForTesting ?? delay
    #endif
    schedule(recheckingAt: Date().addingTimeInterval(delay))
  }

  func stop() {
    onChange = nil
    observation = nil
    timer?.task.cancel()
    challenge?.cancel()
  }
}
