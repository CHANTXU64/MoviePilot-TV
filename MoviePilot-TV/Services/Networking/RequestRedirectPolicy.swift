import Foundation

/// 跳转策略只判断是否允许和拒绝原因。写入是否有待确认由发出请求的语义决定。
nonisolated enum RedirectRefusal: Error, Sendable, Equatable {
  /// 同主机 http→https，路径仍在同一个 API 前缀下：给出该填的服务器地址。
  case httpsUpgrade(suggestedServerURL: String)
  /// 同一端点从 https 换成 http。能收到这个跳转说明服务器本身支持 HTTPS，多半是反代没把协议告诉后端，
  /// 所以不建议改填 http 地址。
  case httpsDowngrade
  /// 请求在反代和后端之间来回跳转。
  case redirectLoop
  /// 不能改变请求端点或业务参数。
  case endpointChanged
  /// 跟随会重放操作或把结果页当作写入回执。
  case unsafeReplay
  /// 303 改用 GET 会丢失登录表单或查询参数。
  case postBodyRequired
  /// 同一服务器的相同端点多了反向代理前缀。
  case proxyPrefix(suggestedServerURL: String)
  /// 同主机、路径跳出了 API 前缀（缺反向代理前缀、跳到登录页或 SPA）。
  case nonAPIPath(location: String)
  /// 换主机或换端口：给出目标地址（含目标路径里的反向代理前缀），改不改由用户判断。
  case differentOrigin(origin: String)
  /// 媒体服务器的跳转目标可能包含密钥，只保留越界类型。
  case mediaServerChanged
  case mediaServerPrefixChanged
  case mediaServerDowngrade
  /// 拿不到目标地址等无法分类的情况。
  case unknown
}

/// 只允许保留请求方法和正文的跳转。播放取流由引擎处理。
nonisolated struct RequestRedirectPolicy: Sendable {
  enum Boundary: Sendable {
    /// 与 Top Shelf 共用同一服务器和 API 前缀校验。
    case moviePilot(baseURL: String)
    /// Emby 没有统一的 API 前缀，只校验服务器和配置的反代前缀。
    case mediaServer(baseURL: URL)
  }

  static let redirectStatusCodes: Set<Int> = [301, 302, 303, 307, 308]

  let boundary: Boundary

  /// 所有 API 最多规范化一次。批次详情等只读接口也不能代替写入回执。
  func refusal(
    from source: URL, to destination: URL, semantics: RequestSemantics, status: Int, isFirstRedirect: Bool
  ) -> RedirectRefusal? {
    // 303 的目标可以是正常的结果页，不能用它推断用户应改填的服务器地址。
    if semantics.hasSideEffects, status == 303 { return .unsafeReplay }
    guard isFirstRedirect, source != destination else { return .redirectLoop }

    // 同一端点只是降到 http：不论语义都拒绝，按协议问题提示，不归到端点或路径变化。
    if isHTTPSDowngrade(from: source, to: destination), isSameAPIEndpointRewrite(from: source, to: destination) {
      if case .mediaServer = boundary { return .mediaServerDowngrade }
      return .httpsDowngrade
    }
    let normalization = isAPIAddressNormalization(from: source, to: destination)
    if !normalization, let suggestion = proxySuggestion(from: source, to: destination) {
      return .proxyPrefix(suggestedServerURL: suggestion)
    }
    // 只有登录页能让用户当场修正地址，后台重登和普通请求可以跟随升级。
    let upgradesToHTTPS = source.scheme?.lowercased() == "http" && destination.scheme?.lowercased() == "https"
    if case .authentication(fromLoginPage: true) = semantics, upgradesToHTTPS {
      return refusal(for: destination, upgradeFrom: source)
    }
    guard allows(destination) else { return refusal(for: destination) }
    guard Self.redirectStatusCodes.contains(status) else { return .unknown }
    switch semantics {
    case .mutation, .openPlaybackSession:
      guard normalization else { return .endpointChanged }
      if status == 307 || status == 308 { return nil }
      if upgradesToHTTPS, case .moviePilot = boundary { return refusal(for: destination, upgradeFrom: source) }
      return .unsafeReplay
    case .queryPost, .authentication:
      if status == 303 { return .postBodyRequired }
      return normalization ? nil : .endpointChanged
    case .read, .freshRead:
      return normalization ? nil : .endpointChanged
    }
  }

  func allows(_ url: URL) -> Bool {
    switch boundary {
    case .moviePilot(let baseURL):
      return isMoviePilotAPIURL(url, baseURL: baseURL)
    case .mediaServer(let baseURL):
      return isSameAPIServer(url, as: baseURL)
        && isWithinConfiguredBasePath(url, baseURL: baseURL)
    }
  }

  /// 登录页升级提示与越界拒绝共用地址提取逻辑。
  func refusal(for destination: URL, upgradeFrom source: URL? = nil) -> RedirectRefusal {
    if case .mediaServer(let baseURL) = boundary {
      return isSameAPIServer(destination, as: baseURL) ? .mediaServerPrefixChanged : .mediaServerChanged
    }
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

    if let source {
      guard let endpoint = moviePilotEndpointSegments(source, baseURL: baseURL),
        moviePilotEndpointSegments(destination, baseURL: baseURL) == endpoint
      else { return .endpointChanged }
      // 用未解码的路径拼地址：`/mp%3Ftv` 解码后是 `/mp?tv`，拼进地址会变成查询参数。
      let serverPath = server.percentEncodedPath
        .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
      let suggestion = serverPath.isEmpty ? origin : "\(origin)/\(serverPath)"
      return .httpsUpgrade(suggestedServerURL: suggestion)
    }
    return .differentOrigin(origin: origin + Self.reverseProxyPrefix(in: target.percentEncodedPath))
  }

  /// 按候选地址重新解析相对端点，避免把其他接口或登录页误当作服务器地址。
  private func proxySuggestion(from source: URL, to destination: URL) -> String? {
    guard case .moviePilot(let baseURL) = boundary,
      isSameAPIServer(destination, as: source),
      source.scheme?.lowercased() != "https" || destination.scheme?.lowercased() == "https",
      let target = URLComponents(url: destination, resolvingAgainstBaseURL: false),
      let origin = Self.origin(of: target),
      let endpoint = moviePilotEndpointSegments(source, baseURL: baseURL),
      moviePilotEndpointSegments(destination, baseURL: baseURL) != endpoint
    else { return nil }
    let prefix = Self.reverseProxyPrefix(in: target.percentEncodedPath)
    let suggestion = origin + prefix
    guard !prefix.isEmpty, moviePilotEndpointSegments(destination, baseURL: suggestion) == endpoint
    else { return nil }
    return suggestion
  }

  /// `scheme://host[:port]`：拒绝带 userinfo 的地址，去掉 query 和 fragment，IPv6 主机补方括号，默认端口省略。
  private static func origin(of target: URLComponents) -> String? {
    guard let scheme = target.scheme?.lowercased(), ["http", "https"].contains(scheme),
      target.user == nil, target.password == nil,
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
