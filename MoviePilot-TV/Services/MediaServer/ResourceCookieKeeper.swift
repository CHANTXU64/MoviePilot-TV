import Combine
import Foundation

/// 一条同源视频路由的请求头。探测、换票、退避都交给当前实例已有的认证恢复。
@MainActor
final class ResourceCookieKeeper {
  nonisolated deinit {}
  private let scope: PlaybackScope
  private let url: URL
  private var vault: ResourceCookieVault
  private var request: ResourceCookieVault.Request
  private var timer: Task<Void, Never>?
  private var challenge: Task<Void, Never>?
  private var observation: AnyCancellable?
  private let changed: @MainActor ([String: String]) -> Void

  init?(scope: PlaybackScope, url: URL, changed: @escaping @MainActor ([String: String]) -> Void) {
    guard let api = scope.apiService, isMoviePilotAPIURL(url, baseURL: api.baseURL),
      moviePilotEndpointSegments(url, baseURL: api.baseURL) == ["mediaserver", "stream"],
      url.scheme?.lowercased() == URL(string: api.baseURL)?.scheme?.lowercased() else { return nil }
    self.scope = scope
    self.url = url
    self.changed = changed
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

  private func observe(_ updated: ResourceCookieVault) {
    guard observation != nil, scope.canContinue, let api = scope.apiService, updated === api.requestCookieVault else { return }
    let latest = updated.request(for: url)
    guard updated !== vault || !latest.matchesResources(of: request) else { return }
    let previous = headers
    vault = updated
    request = latest
    if previous != headers { changed(headers) }
    schedule()
  }

  private func schedule() {
    timer?.cancel()
    guard let due = request.renewalDate else { return }
    timer = Task { [weak self] in
      let delay = max(0, due.timeIntervalSinceNow)
      guard (try? await Task.sleep(for: .seconds(min(delay, 86400)))) != nil else { return }
      guard due <= Date() else { self?.schedule(); return }
      await self?.renew(background: true)
    }
  }

  /// 引擎仅在当前请求头首次被拒时通知一次。403 是业务拒绝。
  /// AetherEngine 7.82.0 只给状态码。同源代理跳转到异源后，目标站的 401 也会触发 MP 探测。
  /// 需要引擎按实际响应来源过滤拒绝，或同时提供响应地址，才能确认拒绝来自原站。
  func refused(_ status: Int) {
    guard status == 401, observation != nil, challenge == nil else { return }
    challenge = Task { [weak self] in
      await self?.renew(background: false)
      self?.challenge = nil
    }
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

  private func renew(background: Bool) async {
    guard observation != nil, scope.canContinue, let api = scope.apiService else { return }
    let renewed = await SessionOperation.$isBackground.withValue(background) { [request, vault] in
      try? await api.renewResourceCookie(for: request, in: vault)
    }
    guard renewed == true, observation != nil, scope.canContinue else { return }
    observe(api.requestCookieVault)
  }

  func stop() {
    observation = nil
    timer?.cancel()
    challenge?.cancel()
  }
}
