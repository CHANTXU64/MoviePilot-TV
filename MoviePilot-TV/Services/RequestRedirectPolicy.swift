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
  /// 同边界内的写请求收到 301/302：没有明确的安全依据时拒绝重放。
  case writeReplayRefused(location: String)
  /// 同主机、路径跳出了 API 前缀（缺反向代理前缀、跳到登录页或 SPA）。
  case nonAPIPath(location: String)
  /// 换主机或换端口：给出目标地址（含目标路径里的反向代理前缀），改不改由用户判断。
  case differentOrigin(origin: String)
  /// 拿不到目标地址等无法分类的情况。
  case unknown
}

/// 一次请求跟随 HTTP 跳转的规则。
///
/// 系统的默认行为不能依赖：301/302 下 POST 会变成 GET，但 PUT/PATCH/DELETE 仍保留原方法和正文；
/// 跨主机的 `Authorization` / `Cookie` 是否重放也由 Foundation 自己决定。
/// 这里把边界、方法和凭据都握在手里：只在同一个已配置边界内跟随，越界的跳转一律拒绝；
/// 写请求只有在调用者明确证明可以重放、且目标仍是原端点时，才在 301/302 上沿用上一跳的方法和正文，
/// 其余写请求拒绝跟随，避免服务端二次受理 mutation。303 按协议改用 GET，307/308 按协议保留方法。
/// 凭据始终按跳转目标重算。
///
/// 只用于应用自己发起的 API 请求。播放取流由引擎按 `RedirectHeaderPolicy` 自行处理，不经过这里。
nonisolated struct RequestRedirectPolicy: Sendable {
  enum Boundary: Sendable {
    /// MoviePilot：scheme / host / port 相同，且路径仍在配置地址的 `/api/v1/` 下（保留反向代理前缀）。
    /// 和 Top Shelf 那个 API 通道共用 `isMoviePilotAPIURL`，两边对「同一个 API 边界」的判断保持一致。
    case moviePilot(baseURL: String)
    /// 媒体服务器（Emby）：scheme / host / port 相同，且路径仍在配置地址的路径前缀下；
    /// 根路径部署只看同源。Emby 的接口路径没有统一的 `/api/v1` 前缀。
    case mediaServer(baseURL: URL)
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
    case .mediaServer(let baseURL):
      return MediaServerBaseURL.Origin(url) == MediaServerBaseURL.Origin(baseURL)
        && isWithinConfiguredBasePath(url, baseURL: baseURL)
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
    guard sameHost else {
      // 换主机时从目标路径里把反向代理前缀带上，否则建议的地址会少一段、照样连不上。
      return .differentOrigin(origin: origin + Self.reverseProxyPrefix(in: target.percentEncodedPath))
    }

    // 路径先判：它决定用户要不要补反向代理前缀，比换 scheme 更根本。
    guard isMoviePilotAPIPath(destination, baseURL: baseURL) else {
      return .nonAPIPath(location: origin + Self.displayPath(of: target))
    }

    let serverScheme = server.scheme?.lowercased()
    let targetScheme = target.scheme?.lowercased()
    if serverScheme == "http", targetScheme == "https" {
      // 用未解码的路径拼地址：`/mp%3Ftv` 解码后是 `/mp?tv`，拼进地址会变成查询参数。
      let serverPath = server.percentEncodedPath
        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
      let suggestion = serverPath.isEmpty ? origin : "\(origin)/\(serverPath)"
      return .httpsUpgrade(suggestedServerURL: suggestion)
    }
    if serverScheme == "https", targetScheme == "http" {
      return .insecureDowngrade(origin: origin)
    }
    // 同主机、同 scheme、路径也在边界内，仍然被拒：只剩端口不同。
    return .differentOrigin(origin: origin + Self.reverseProxyPrefix(in: target.percentEncodedPath))
  }

  /// 301/302 上的写请求不能按原方法和正文重放时，告诉用户目标在哪。
  /// 只在边界已通过、因方法或端点不能重放而拒绝时调用。
  func writeReplayRefusal(for destination: URL) -> RedirectRefusal {
    guard let target = URLComponents(url: destination, resolvingAgainstBaseURL: false),
      let origin = Self.origin(of: target)
    else { return .unknown }
    return .writeReplayRefused(location: origin + Self.displayPath(of: target))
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

  /// 目标路径里最后一个 `/api/v1` 之前的那段反代前缀（`/mp`）；没有就返回空串。
  /// 反代前缀本身也可能含 `/api/v1/`（例如 `/api/v1/mp`），所以从后往前找。
  /// 路径段按 `moviePilotPathSegments` 的原始路径规则切分：只有完整的 `api`、`v1` 段对才算标记，
  /// `/api/v10`、路径参数里编码的 `%2F` 都不算。
  /// 返回值仍取原始编码片段，避免 `/mp%3Ftv` 变成查询参数。
  private static func reverseProxyPrefix(in percentEncodedPath: String) -> String {
    let path = moviePilotPathSegments(percentEncodedPath)
    guard path.normalized.count >= 2 else { return "" }
    for index in stride(from: path.normalized.count - 2, through: 0, by: -1) {
      guard path.normalized[index] == "api", path.normalized[index + 1] == "v1" else { continue }
      return encodedPrefix(
        of: path.raw, before: index, hasLeadingSlash: percentEncodedPath.hasPrefix("/"))
    }
    return ""
  }

  /// 拼回标记之前的原始编码前缀。
  private static func encodedPrefix(
    of segments: [String], before index: Int, hasLeadingSlash: Bool
  ) -> String {
    guard index > 0 else { return "" }
    let joined = segments[..<index].joined(separator: "/")
    return hasLeadingSlash ? "/\(joined)" : joined
  }

  /// 目标路径，只用于说明「跳去了哪」；用未解码的形式，避免 `%3F` 被显示成问号。
  private static func displayPath(of target: URLComponents) -> String {
    let path = target.percentEncodedPath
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
  /// 最近一跳实际发出的请求：多跳时下一跳要沿用它，不能回到最初的模板。
  private var current: URLRequest
  /// 最初请求的端点；写在 301/302 上的放行标记只对这个端点有效。
  private let originalURL: URL?
  private let policy: RequestRedirectPolicy
  /// 调用者已确认这个原始请求可以安全重放（登录或明确只读的 POST）。
  private let allowsWriteReplayOn301And302: Bool
  /// 中间响应的钩子：主通道用它把 3xx 上的 `Set-Cookie` 先吃进 cookie 库，下一跳才带得上。
  private let onRedirectResponse: (@Sendable (HTTPURLResponse, URL) -> Void)?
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

  init(
    template: URLRequest,
    policy: RequestRedirectPolicy,
    onRedirectResponse: (@Sendable (HTTPURLResponse, URL) -> Void)? = nil,
    allowsWriteReplayOn301And302: Bool = false
  ) {
    self.current = template
    self.originalURL = template.url
    self.policy = policy
    self.onRedirectResponse = onRedirectResponse
    self.allowsWriteReplayOn301And302 = allowsWriteReplayOn301And302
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
    // 先处理本跳的响应：反代可能在 3xx 上带 Set-Cookie，下一跳的凭据要含它。
    if let source = response.url, policy.allows(source) {
      onRedirectResponse?(response, source)
    }
    // 从上一跳实际发出的请求接着改（不是最初的模板）：POST → 303（转 GET）→ 307 时，
    // 第三跳必须沿用已经变成 GET 的请求，不能再把写请求和正文恢复回来。
    lock.lock()
    var redirected = current
    lock.unlock()
    let method = redirected.httpMethod?.uppercased() ?? "GET"
    if (response.statusCode == 301 || response.statusCode == 302),
      !Self.isSafeMethod(method),
      !canReplayWrite(to: destination)
    {
      lock.lock()
      refused = true
      refusedRefusal = policy.writeReplayRefusal(for: destination)
      lock.unlock()
      completionHandler(nil)
      return
    }
    redirected.url = destination
    // 303 是明确语义的「结果在别处，用 GET 取」（RFC 9110 §15.4.4）：重放写请求可能让服务端二次受理。
    if response.statusCode == 303, method != "GET", method != "HEAD" {
      redirected.httpMethod = "GET"
      redirected.httpBody = nil
      redirected.setValue(nil, forHTTPHeaderField: "Content-Type")
      redirected.setValue(nil, forHTTPHeaderField: "Content-Length")
    }
    for name in RequestRedirectPolicy.credentialHeaderNames {
      redirected.setValue(nil, forHTTPHeaderField: name)
    }
    for (name, value) in policy.credentials(destination) {
      redirected.setValue(value, forHTTPHeaderField: name)
    }
    lock.lock()
    current = redirected
    lock.unlock()
    completionHandler(redirected)
  }

  private func canReplayWrite(to destination: URL) -> Bool {
    guard allowsWriteReplayOn301And302, let originalURL else { return false }
    return isSameURLPath(originalURL, destination)
  }

  private static func isSafeMethod(_ method: String) -> Bool {
    switch method {
    case "GET", "HEAD", "OPTIONS", "TRACE": return true
    default: return false
    }
  }
}
