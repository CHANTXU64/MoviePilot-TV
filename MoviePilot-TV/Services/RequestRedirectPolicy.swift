import Foundation

/// 一次被拒绝的跳转怎么归类。
///
/// 拒绝的原因不同，用户要改的东西也不同：换 scheme、补反向代理前缀、改主机或端口，
/// 或者地址本身没问题但服务器在把连接降级。分类只在这里定一次，
/// 用户文案在 `APIError.untrustedRedirectText` 里按它生成。
nonisolated enum RedirectRefusal: Sendable, Equatable {
  /// 同主机 http→https，路径仍在同一个 API 前缀下：给出该填的服务器地址。
  case httpsUpgrade(suggestedServerURL: String)
  /// 同主机 https→http：拒绝降级，不给任何可用地址。
  case insecureDowngrade(origin: String)
  /// 同主机、路径跳出了 API 前缀（缺反向代理前缀、跳到登录页或 SPA）。
  case nonAPIPath(location: String)
  /// 换主机或换端口：给出目标 origin，改不改由用户判断。
  case differentOrigin(origin: String)
  /// 拿不到目标地址等无法分类的情况。
  case unknown
}

/// 一次请求跟随 HTTP 跳转的规则。
///
/// 系统的默认行为不能依赖：301/302/303 会把 POST 改成 GET（登录表单因此变成 GET 拿回一个 HTML 页面，
/// 解码失败只给出一句英文），跨主机的 `Authorization` / `Cookie` 是否重放由 Foundation 自己决定。
/// 这里把两件事都握在手里：只在同一个已配置边界内跟随，越界的跳转一律不跟随，由调用方按明确的错误失败；
/// 同边界的跳转沿用原请求的方法、正文和请求头，凭据按跳转目标重算。
///
/// 只用于应用自己发起的 API 请求。播放取流由引擎按 `RedirectHeaderPolicy` 自行处理，不经过这里。
nonisolated struct RequestRedirectPolicy: Sendable {
  enum Boundary: Sendable {
    /// MoviePilot：scheme / host / port 相同，且路径仍在配置地址的 `/api/v1/` 下（保留反向代理前缀）。
    /// 和 Top Shelf 那个 API 通道共用 `isMoviePilotAPIURL`，两边对「同一个 API 边界」的判断保持一致。
    case moviePilot(baseURL: String)
    /// 媒体服务器（Emby）：只要求 scheme / host / port 相同。Emby 的接口路径没有统一的 `/api/v1` 前缀。
    case serverOrigin(baseURL: URL)
  }

  /// 模板请求上的这些头一律先去掉，再按跳转目标重算，避免把凭据带到别的主机。
  static let credentialHeaderNames = [
    "Authorization", "Cookie", "X-Emby-Token", "X-Emby-Authorization",
  ]

  let boundary: Boundary
  /// 每一跳要重新补上的凭据头。越界的目标不会调用。
  let credentials: @Sendable (URL) -> [String: String]

  func allows(_ url: URL) -> Bool {
    switch boundary {
    case .moviePilot(let baseURL):
      return isMoviePilotAPIURL(url, baseURL: baseURL)
    case .serverOrigin(let baseURL):
      return MediaServerBaseURL.Origin(url) == MediaServerBaseURL.Origin(baseURL)
    }
  }

  /// 这次跳转被拒绝时怎么向用户解释。只在 `allows` 为 false 时调用。
  /// 只细分 MoviePilot 通道；Emby 的提示由 `EmbyClientError` 统一给，不在这里区分。
  func refusal(for destination: URL) -> RedirectRefusal {
    guard case .moviePilot(let baseURL) = boundary,
      let server = URLComponents(string: baseURL),
      let target = URLComponents(url: destination, resolvingAgainstBaseURL: false),
      let origin = Self.origin(of: target)
    else { return .unknown }

    let sameHost = server.host?.lowercased() == target.host?.lowercased()
    guard sameHost else { return .differentOrigin(origin: origin) }

    // 路径先判：它决定用户要不要补反向代理前缀，比换 scheme 更根本。
    guard isMoviePilotAPIPath(destination, baseURL: baseURL) else {
      return .nonAPIPath(location: origin + Self.displayPath(of: target))
    }

    let serverScheme = server.scheme?.lowercased()
    let targetScheme = target.scheme?.lowercased()
    if serverScheme == "http", targetScheme == "https" {
      let serverPath = server.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
      let suggestion = serverPath.isEmpty ? origin : "\(origin)/\(serverPath)"
      return .httpsUpgrade(suggestedServerURL: suggestion)
    }
    if serverScheme == "https", targetScheme == "http" {
      return .insecureDowngrade(origin: origin)
    }
    // 同主机、同 scheme、路径也在边界内，仍然被拒：只剩端口不同。
    return .differentOrigin(origin: origin)
  }

  /// `scheme://host[:port]`：去掉 userinfo、query 和 fragment，IPv6 主机补方括号，默认端口省略。
  private static func origin(of target: URLComponents) -> String? {
    guard let scheme = target.scheme?.lowercased(), !scheme.isEmpty,
      let host = target.host, !host.isEmpty
    else { return nil }
    let port: String = {
      guard let port = target.port else { return "" }
      return port == (scheme == "https" ? 443 : 80) ? "" : ":\(port)"
    }()
    let displayHost = host.contains(":") && !host.hasPrefix("[") ? "[\(host)]" : host
    return "\(scheme)://\(displayHost)\(port)"
  }

  /// 目标路径，只用于说明「跳去了哪」；空路径和只有 `/` 时返回空串。
  private static func displayPath(of target: URLComponents) -> String {
    let path = target.path
    return path == "/" ? "" : path
  }
}

/// 一次请求的跳转 delegate：`URLSession` 问要不要跟随时按 `RequestRedirectPolicy` 回答。
///
/// 每次请求单独创建，模板就是这次请求本身。被拒绝时按 `completionHandler(nil)` 结束跳转，
/// 调用方必须在读取结果前检查 `didRefuseRedirect`，不能把 3xx 响应当成正常结果。
nonisolated final class RequestRedirectDelegate: NSObject, URLSessionTaskDelegate,
  @unchecked Sendable
{
  private let template: URLRequest
  private let policy: RequestRedirectPolicy
  private let lock = NSLock()
  private var refused = false
  private var refusedRefusal: RedirectRefusal?

  /// 是否拒绝过跳转。为 true 时这次请求已经失败，调用方不能把响应当结果。
  var didRefuseRedirect: Bool {
    lock.lock()
    defer { lock.unlock() }
    return refused
  }

  /// 被拒绝跳转的分类与目标，只用于错误提示；没有拒绝过时为 nil。
  var refusal: RedirectRefusal? {
    lock.lock()
    defer { lock.unlock() }
    return refusedRefusal
  }

  init(template: URLRequest, policy: RequestRedirectPolicy) {
    self.template = template
    self.policy = policy
  }

  func urlSession(
    _ session: URLSession,
    task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest request: URLRequest,
    completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    guard let destination = request.url, policy.allows(destination) else {
      lock.lock()
      refused = true
      refusedRefusal = request.url.map { policy.refusal(for: $0) } ?? .unknown
      lock.unlock()
      completionHandler(nil)
      return
    }
    // 用模板重建：301/302/303 上系统已经把方法改成 GET 并丢掉正文，这里改回原方法、原正文和原请求头。
    // API 请求没有浏览器的“看别处”语义，改方法只会在服务端拿到 405 或一个页面。
    var redirected = template
    redirected.url = destination
    for name in RequestRedirectPolicy.credentialHeaderNames {
      redirected.setValue(nil, forHTTPHeaderField: name)
    }
    for (name, value) in policy.credentials(destination) {
      redirected.setValue(value, forHTTPHeaderField: name)
    }
    completionHandler(redirected)
  }
}
