import Foundation

nonisolated final class ResourceCookieVault: @unchecked Sendable {
  private let lock = NSLock()
  private var cookies: [HTTPCookie] = []
  private var revoked = false

  /// 每份凭据独占一个保管库。撤销后，迟到的普通响应、跳转和流响应都不能再填回 Cookie。
  func revoke() {
    lock.withLock {
      revoked = true
      cookies.removeAll()
    }
  }

  var isRevoked: Bool { lock.withLock { revoked } }

  func update(from response: HTTPURLResponse, for url: URL) {
    let fields = response.allHeaderFields.reduce(into: [String: String]()) { result, entry in
      guard let key = entry.key as? String else { return }
      result[key] = String(describing: entry.value)
    }
    let received = HTTPCookie.cookies(withResponseHeaderFields: fields, for: url)
    guard !received.isEmpty else { return }

    lock.lock()
    defer { lock.unlock() }
    guard !revoked else { return }
    for cookie in received {
      cookies.removeAll {
        $0.name == cookie.name && $0.domain == cookie.domain && $0.path == cookie.path
      }
      if cookie.expiresDate.map({ $0 > Date() }) ?? true {
        cookies.append(cookie)
      }
    }
  }

  /// 从同一次匹配取得实际发送的头和资源令牌。代理 Cookie 的更新、过期和删除不能触发重发。
  struct Request: Sendable {
    let url: URL
    let header: String?
    fileprivate let sent: [String]

    func hasNewCredential(in vault: ResourceCookieVault) -> Bool {
      vault.matchingCookies(for: url).contains { cookie in
        !sent.contains(cookie.value) && ResourceCookieVault.isResource(cookie.value)
      }
    }
  }

  func request(for url: URL) -> Request {
    let matched = matchingCookies(for: url)
    return Request(url: url, header: Self.header(matched), sent: matched.map(\.value))
  }

  /// 项目名（即 Cookie 名）可配置。用途只用于辨认新签发的资源令牌，不作为登录或授权依据。
  private static func isResource(_ value: String) -> Bool {
    let parts = value.split(separator: ".")
    guard parts.count == 3 else { return false }
    var encoded = parts[1].replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    encoded += String(repeating: "=", count: (4 - encoded.count % 4) % 4)
    guard let data = Data(base64Encoded: encoded),
      let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return false }
    return payload["purpose"] as? String == "resource"
  }

  private static func header(_ matched: [HTTPCookie]) -> String? {
    guard !matched.isEmpty else { return nil }
    return HTTPCookie.requestHeaderFields(with: matched)["Cookie"]
  }

  func cookieHeader(for url: URL, excludingResource: Bool = false) -> String? {
    let matched = matchingCookies(for: url)
    return Self.header(excludingResource ? matched.filter { !Self.isResource($0.value) } : matched)
  }

  private func matchingCookies(for url: URL) -> [HTTPCookie] {
    lock.lock()
    defer { lock.unlock() }
    cookies.removeAll { !($0.expiresDate.map { $0 > Date() } ?? true) }
    return cookies.filter { cookie in
      guard let host = url.host?.lowercased() else { return false }
      let domain = cookie.domain.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
      guard host == domain || host.hasSuffix(".\(domain)") else { return false }
      guard !cookie.isSecure || url.scheme?.lowercased() == "https" else { return false }
      let path = cookie.path.isEmpty ? "/" : cookie.path
      guard url.path.hasPrefix(path) else { return false }
      return path.hasSuffix("/") || url.path.count == path.count
        || url.path.dropFirst(path.count).first == "/"
    }
  }

  func snapshot() -> [HTTPCookie] {
    lock.lock()
    defer { lock.unlock() }
    return cookies
  }

  func replace(with cookies: [HTTPCookie]) {
    lock.lock()
    if !revoked { self.cookies = cookies }
    lock.unlock()
  }
}
