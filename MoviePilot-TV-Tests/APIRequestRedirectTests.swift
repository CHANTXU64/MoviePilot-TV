import XCTest

@testable import MoviePilot_TV

/// 两条 API 通道（MoviePilot 主通道、Emby）只在自己的边界内跟随跳转：
/// 同边界保留原方法、正文和凭据；越界不跟随，并按拒绝原因给出不同的中文提示。
@MainActor
final class APIRequestRedirectTests: XCTestCase {
  private var persistence: APIServicePersistenceSnapshot?

  override func setUp() async throws {
    try await super.setUp()
    XCTAssertTrue(APIService.installURLProtocolForTesting(APIRequestRedirectURLProtocol.self))
    APIRequestRedirectURLProtocol.reset()
  }

  override func tearDown() async throws {
    APIService.removeURLProtocolForTesting(APIRequestRedirectURLProtocol.self)
    persistence?.restore()
    persistence = nil
    try await super.tearDown()
  }

  // MARK: - MoviePilot 主通道

  func testLoginFollowsSameBoundaryRedirectAndKeepsPostBody() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-tests.local/api/v1/login/access-token?hop=2")
    }
    let service = makeService()

    let token = try await service.login(
      username: "user", password: "pass", serverURL: "https://redirect-tests.local")

    XCTAssertEqual(token.access_token, "token-after-redirect")
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.count, 2)
    let followed = try XCTUnwrap(requests.last)
    XCTAssertEqual(followed.httpMethod, "POST")
    XCTAssertEqual(
      followed.httpBody.flatMap { String(data: $0, encoding: .utf8) },
      "username=user&password=pass")
    XCTAssertEqual(
      followed.value(forHTTPHeaderField: "Content-Type"), "application/x-www-form-urlencoded")
  }

  func testLoginThroughCrossHostRedirectShowsActionableChineseMessage() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-elsewhere.local/api/v1/login/access-token?hop=2")
    }
    let service = makeService()
    let viewModel = LoginViewModel(apiService: service)
    viewModel.serverURL = "https://redirect-tests.local"
    viewModel.username = "user"
    viewModel.password = "pass"

    let loggedIn = await viewModel.login()

    XCTAssertFalse(loggedIn)
    XCTAssertEqual(
      viewModel.errorMessage,
      "登录失败: 服务器要求跳转到其他地址（https://redirect-elsewhere.local），已拒绝。如果这就是你的服务器地址，请改成它后重试")
    XCTAssertTrue(
      APIRequestRedirectURLProtocol.requests(host: "redirect-elsewhere.local").isEmpty,
      "越界跳转不能把登录表单发给别的主机")
  }

  func testHTTPSRedirectToHTTPIsRefused() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "http://redirect-tests.local/api/v1/login/access-token?hop=2")
    }
    let service = makeService()

    do {
      _ = try await service.login(
        username: "user", password: "pass", serverURL: "https://redirect-tests.local")
      XCTFail("不降级到 http 的跳转不应被跟随")
    } catch let error as APIError {
      XCTAssertEqual(
        error.localizedDescription,
        "服务器要求把连接降级为 http（http://redirect-tests.local），已拒绝。请检查服务器地址或反向代理配置")
    }
    XCTAssertEqual(
      APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1,
      "被拒绝的跳转不能发出第二跳")
  }

  func testHTTPToHTTPSUpgradeSuggestsHTTPSAddressWithReverseProxyPrefix() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-tests.local/mp/api/v1/login/access-token?hop=2")
    }
    let service = makeService()
    let viewModel = LoginViewModel(apiService: service)
    viewModel.serverURL = "http://redirect-tests.local/mp"
    viewModel.username = "user"
    viewModel.password = "pass"

    let loggedIn = await viewModel.login()

    XCTAssertFalse(loggedIn)
    XCTAssertEqual(
      viewModel.errorMessage,
      "登录失败: 服务器使用 https，请把服务器地址改成 https://redirect-tests.local/mp 后重试")
    XCTAssertEqual(
      APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1,
      "被拒绝的升级跳转不能发出第二跳")
  }

  func testHTTPToHTTPSUpgradeOnAnotherHostIsDifferentOrigin() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-elsewhere.local/api/v1/login/access-token?hop=2")
    }
    let service = makeService()
    let viewModel = LoginViewModel(apiService: service)
    viewModel.serverURL = "http://redirect-tests.local"
    viewModel.username = "user"
    viewModel.password = "pass"

    let loggedIn = await viewModel.login()

    XCTAssertFalse(loggedIn)
    XCTAssertEqual(
      viewModel.errorMessage,
      "登录失败: 服务器要求跳转到其他地址（https://redirect-elsewhere.local），已拒绝。如果这就是你的服务器地址，请改成它后重试")
    XCTAssertTrue(APIRequestRedirectURLProtocol.requests(host: "redirect-elsewhere.local").isEmpty)
  }

  func testSameHostRedirectToNonAPIPathShowsWhereItWent() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-tests.local/login?next=/api/v1/login/access-token")
    }
    let service = makeService()

    do {
      _ = try await service.login(
        username: "user", password: "pass", serverURL: "https://redirect-tests.local")
      XCTFail("跳到非 API 地址不应被跟随")
    } catch let error as APIError {
      XCTAssertEqual(
        error.localizedDescription,
        "服务器把这个请求重定向到了别的路径（https://redirect-tests.local/login），请检查服务器地址是否缺少反向代理前缀")
    }
    XCTAssertEqual(
      APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1)
  }

  func testDifferentOriginKeepsNonDefaultPort() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-elsewhere.local:8443/api/v1/login/access-token?hop=2")
    }
    let service = makeService()

    do {
      _ = try await service.login(
        username: "user", password: "pass", serverURL: "https://redirect-tests.local")
      XCTFail("换端口不应被当作同一个边界")
    } catch let error as APIError {
      XCTAssertEqual(
        error.localizedDescription,
        "服务器要求跳转到其他地址（https://redirect-elsewhere.local:8443），已拒绝。如果这就是你的服务器地址，请改成它后重试")
    }
  }

  /// 边界与分类的纯函数矩阵：这些判定是安全前提，经 HTTP 替身跑一遍覆盖不到。
  func testRedirectPolicyBoundaryMatrix() throws {
    let policy = RequestRedirectPolicy(
      boundary: .moviePilot(baseURL: "https://MP.Example.com"), credentials: { _ in [:] })

    for allowed in [
      "https://mp.example.com/api/v1/x",
      "https://mp.example.com:443/api/v1/x",
    ] {
      XCTAssertTrue(policy.allows(try XCTUnwrap(URL(string: allowed))), allowed)
    }
    for rejected in [
      "https://mp.example.com/api/v1foo",
      "https://mp.example.com/api/v1/../secret",
      "https://mp.example.com/other/api/v1/x",
      "http://mp.example.com/api/v1/x",
      "https://mp.example.com:8443/api/v1/x",
      "https://evil.example.com/api/v1/x",
    ] {
      XCTAssertFalse(policy.allows(try XCTUnwrap(URL(string: rejected))), rejected)
    }

    let prefixed = RequestRedirectPolicy(
      boundary: .moviePilot(baseURL: "https://mp.example.com/mp"), credentials: { _ in [:] })
    XCTAssertTrue(prefixed.allows(try XCTUnwrap(URL(string: "https://mp.example.com/mp/api/v1/x"))))
    XCTAssertFalse(prefixed.allows(try XCTUnwrap(URL(string: "https://mp.example.com/api/v1/x"))))

    // 目标本身是 API 路径、但不在配置的前缀下：归类同上，文案不再说「不是 API 地址」。
    XCTAssertEqual(
      policy.refusal(for: try XCTUnwrap(URL(string: "https://mp.example.com/mp/api/v1/x"))),
      .nonAPIPath(location: "https://mp.example.com/mp/api/v1/x"))

    // 百分号编码的 .. 解码后仍然要挡住。
    XCTAssertFalse(policy.allows(try XCTUnwrap(URL(string: "https://mp.example.com/api/v1/%2e%2e/secret"))))

    // 建议地址里不能带 userinfo。
    XCTAssertEqual(
      policy.refusal(for: try XCTUnwrap(URL(string: "https://user:pw@evil.example.com:8443/x"))),
      .differentOrigin(origin: "https://evil.example.com:8443"))

    XCTAssertEqual(
      policy.refusal(for: try XCTUnwrap(URL(string: "https://mp.example.com/login"))),
      .nonAPIPath(location: "https://mp.example.com/login"))
    XCTAssertEqual(
      policy.refusal(for: try XCTUnwrap(URL(string: "https://evil.example.com:8443/a"))),
      .differentOrigin(origin: "https://evil.example.com:8443"))

    // IPv6 主机在建议地址里要带方括号，否则拼出来不是合法 URL。
    let ipv6 = RequestRedirectPolicy(
      boundary: .moviePilot(baseURL: "http://[::1]:3000"), credentials: { _ in [:] })
    XCTAssertEqual(
      ipv6.refusal(for: try XCTUnwrap(URL(string: "https://[::1]:3443/api/v1/login"))),
      .httpsUpgrade(suggestedServerURL: "https://[::1]:3443"))
  }

  func testSearchStreamRefusesCrossHostRedirect() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.searchStream = URL(
        string: "https://redirect-elsewhere.local/api/v1/search/title/stream?hop=2")
    }
    let service = makeService()
    let user = Token(
      access_token: "session-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true],
      user_id: 21,
      user_name: "redirect-user",
      avatar: nil
    )
    service.replaceSessionForTesting(
      baseURL: "https://redirect-tests.local", token: "session-token", currentUser: user)

    do {
      for try await _ in service.searchTitleStream(keyword: "x", sites: nil) {}
      XCTFail("SSE 通道的越界跳转不应被跟随")
    } catch let error as APIError {
      XCTAssertEqual(
        error.localizedDescription,
        "服务器要求跳转到其他地址（https://redirect-elsewhere.local），已拒绝。如果这就是你的服务器地址，请改成它后重试")
    }
    XCTAssertTrue(APIRequestRedirectURLProtocol.requests(host: "redirect-elsewhere.local").isEmpty)
  }

  func testSameBoundaryRedirectReattachesSessionCredentials() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.statistic = URL(string: "https://redirect-tests.local/api/v1/dashboard/statistic?hop=2")
    }
    let service = makeService()
    let cookie = try XCTUnwrap(
      HTTPCookie(properties: [
        .domain: "redirect-tests.local", .path: "/api/v1", .name: "resource_token",
        .value: "cookie-value", .secure: "TRUE",
      ]))
    let user = Token(
      access_token: "session-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true],
      user_id: 12,
      user_name: "redirect-user",
      avatar: nil
    )
    service.replaceSessionForTesting(
      baseURL: "https://redirect-tests.local", token: "session-token", currentUser: user,
      cookies: [cookie])

    let statistic = try await service.fetchStatistic()

    XCTAssertEqual(statistic.movie_count, 3)
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.count, 2)
    let followed = try XCTUnwrap(requests.last)
    XCTAssertEqual(followed.httpMethod, "GET")
    XCTAssertEqual(followed.value(forHTTPHeaderField: "Authorization"), "Bearer session-token")
    XCTAssertEqual(followed.value(forHTTPHeaderField: "Cookie"), "resource_token=cookie-value")
  }

  // MARK: - Emby 通道

  func testEmbyPlaybackInfoFollowsSameOriginRedirectAndKeepsPostAndKey() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.embyPlaybackInfo["i1"] =
        URL(string: "https://emby-tests.local/Items/i1/PlaybackInfo?hop=2")
    }
    let client = makeEmbyClient()

    let info = try await client.playbackInfo(itemID: "i1", userID: "user-1")

    XCTAssertEqual(info.mediaSources.map(\.id), ["emby-source"])
    let requests = APIRequestRedirectURLProtocol.requests(host: "emby-tests.local")
    XCTAssertEqual(requests.count, 2)
    let followed = try XCTUnwrap(requests.last)
    XCTAssertEqual(followed.httpMethod, "POST")
    XCTAssertEqual(followed.value(forHTTPHeaderField: "X-Emby-Token"), "emby-key")
    XCTAssertEqual(
      followed.value(forHTTPHeaderField: "X-Emby-Authorization")?.contains("Token=\"emby-key\""),
      true)
  }

  func testEmbyCrossHostRedirectIsRefused() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.embyPlaybackInfo["i2"] =
        URL(string: "https://emby-elsewhere.local/Items/i2/PlaybackInfo?hop=2")
    }
    let client = makeEmbyClient()

    do {
      _ = try await client.playbackInfo(itemID: "i2", userID: "user-1")
      XCTFail("跨主机跳转不应被跟随")
    } catch let error as EmbyClientError {
      XCTAssertEqual(error, .untrustedRedirect)
      XCTAssertEqual(error.reason, .invalidResponse)
    }
    XCTAssertTrue(
      APIRequestRedirectURLProtocol.requests(host: "emby-elsewhere.local").isEmpty,
      "越界跳转不能把 Emby 密钥发给别的主机")
  }

  // MARK: - 辅助

  private func makeService() -> APIService {
    let snapshot = APIServicePersistenceSnapshot.capture()
    APIServicePersistenceSnapshot.clearForTesting()
    persistence = snapshot
    return APIService.isolatedTestingInstance { configuration in
      // 被拒绝的跳转在 URLProtocol 替身里不会立即结束，会一直等到超时；真实网络下系统立即把
      // 3xx 交给 delegate（本机实测 0.008 秒）。压到 1 秒，资源超时同时压住登录请求自带的 10 秒。
      configuration.timeoutIntervalForRequest = 1
      configuration.timeoutIntervalForResource = 1
      return APIService(sessionConfiguration: configuration)
    }
  }

  private func makeEmbyClient() -> EmbyClient {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [APIRequestRedirectURLProtocol.self]
    // 同上：被拒绝的跳转在替身里要等超时，压到 1 秒。
    configuration.timeoutIntervalForRequest = 1
    configuration.timeoutIntervalForResource = 1
    return EmbyClient(
      baseURL: URL(string: "https://emby-tests.local")!,
      apiKey: "emby-key",
      deviceID: "device-1",
      session: URLSession(configuration: configuration)
    )
  }
}

private final class APIRequestRedirectURLProtocol: URLProtocol, @unchecked Sendable {
  struct Redirects {
    var login: URL?
    var statistic: URL?
    var searchStream: URL?
    var embyPlaybackInfo: [String: URL] = [:]
  }

  private static let lock = NSLock()
  nonisolated(unsafe) private static var recorded: [URLRequest] = []
  nonisolated(unsafe) private static var redirects = Redirects()

  private static let tokenJSON =
    #"{"access_token":"token-after-redirect","token_type":"bearer","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true},"user_id":1,"user_name":"redirect-user","avatar":null}"#
  private static let playbackInfoJSON =
    #"{"MediaSources":[{"Id":"emby-source","Protocol":"File","Container":"mkv","SupportsDirectPlay":true}],"PlaySessionId":"play-session"}"#

  static func reset() {
    lock.lock()
    recorded = []
    redirects = Redirects()
    lock.unlock()
  }

  static func setRedirects(_ update: (inout Redirects) -> Void) {
    lock.lock()
    update(&redirects)
    lock.unlock()
  }

  static func requests(host: String) -> [URLRequest] {
    lock.lock()
    defer { lock.unlock() }
    return recorded.filter { $0.url?.host == host }
  }

  override class func canInit(with request: URLRequest) -> Bool {
    ["redirect-tests.local", "redirect-elsewhere.local", "emby-tests.local", "emby-elsewhere.local"]
      .contains(request.url?.host ?? "")
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    record(request)
    let redirects = currentRedirects()

    switch url.host {
    case "redirect-tests.local":
      switch url.path {
      case "/api/v1/login/access-token", "/mp/api/v1/login/access-token":
        if query(url, "hop") == "2" {
          respond(statusCode: 200, contentType: "application/json", data: Data(Self.tokenJSON.utf8))
        } else if let target = redirects.login {
          redirect(to: target)
        } else {
          respond(statusCode: 200, contentType: "application/json", data: Data(Self.tokenJSON.utf8))
        }
      case "/api/v1/dashboard/statistic":
        let body = #"{"movie_count":3,"tv_count":4}"#
        if query(url, "hop") == "2" {
          respond(statusCode: 200, contentType: "application/json", data: Data(body.utf8))
        } else if let target = redirects.statistic {
          redirect(to: target)
        } else {
          respond(statusCode: 200, contentType: "application/json", data: Data(body.utf8))
        }
      case "/api/v1/search/title/stream":
        if let target = redirects.searchStream {
          redirect(to: target)
        } else {
          respond(statusCode: 200, contentType: "text/event-stream", data: Data())
        }
      default:
        respond(statusCode: 404, contentType: "application/json", data: Data("{}".utf8))
      }
    case "emby-tests.local":
      let parts = url.path.split(separator: "/")
      if parts.count == 3, parts[0] == "Items", parts[2] == "PlaybackInfo" {
        let itemID = String(parts[1])
        if query(url, "hop") == "2" {
          respond(
            statusCode: 200, contentType: "application/json",
            data: Data(Self.playbackInfoJSON.utf8))
        } else if let target = redirects.embyPlaybackInfo[itemID] {
          redirect(to: target)
        } else {
          respond(
            statusCode: 200, contentType: "application/json",
            data: Data(Self.playbackInfoJSON.utf8))
        }
      } else {
        respond(statusCode: 404, contentType: "application/json", data: Data("{}".utf8))
      }
    default:
      respond(
        statusCode: 200, contentType: "text/html",
        data: Data("<html>reverse proxy login page</html>".utf8))
    }
  }

  override func stopLoading() {}

  private func record(_ request: URLRequest) {
    Self.lock.lock()
    Self.recorded.append(request)
    Self.lock.unlock()
  }

  private func currentRedirects() -> Redirects {
    Self.lock.lock()
    defer { Self.lock.unlock() }
    return Self.redirects
  }

  private func query(_ url: URL, _ name: String) -> String? {
    URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
      .first(where: { $0.name == name })?.value
  }

  private func redirect(to target: URL) {
    let response = HTTPURLResponse(
      url: request.url!,
      statusCode: 302,
      httpVersion: "HTTP/1.1",
      headerFields: ["Location": target.absoluteString]
    )!
    client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
  }

  private func respond(statusCode: Int, contentType: String, data: Data) {
    let response = HTTPURLResponse(
      url: request.url!,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": contentType]
    )!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }
}
