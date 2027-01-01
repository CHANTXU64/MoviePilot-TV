import Foundation
import Kingfisher
import Network
import XCTest

@testable import MoviePilot_TV

/// 两条 API 通道（MoviePilot 主通道、Emby）只在自己的边界内跟随跳转：
/// 读请求和已确认可重放的请求保留原方法/正文/凭据；写请求在 301/302 上不能重放；
/// 在 GET 上会改变业务状态的端点（下载启停、跑整理服务、v2 订阅搜索/重置）也不能重发；
/// 越界不跟随，并按拒绝原因给出不同的中文提示。
@MainActor
final class APIRequestRedirectTests: XCTestCase {
  private let writeWarning = "操作可能已经生效。请先检查操作结果，避免重复提交。"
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

  func testLoginRejectsWebPageURLsBeforeSendingCredentials() async throws {
    let model = LoginViewModel(manager: makeService().fixtureManager)
    model.username = "user"
    model.password = "pass"
    model.serverURL = "192.0.2.10:3000"
    let loggedInWithoutScheme = await model.login()
    XCTAssertFalse(loggedInWithoutScheme)
    let hint = try XCTUnwrap(model.errorMessage)
    XCTAssertTrue(hint.contains("http://") && hint.contains("https://"))
    XCTAssertTrue(APIRequestRedirectURLProtocol.requests(host: "192.0.2.10").isEmpty)
    for suffix in ["?lang=zh", "/#/dashboard", "#", "?", "?lang=%FF", "#%FF"] {
      model.serverURL = "https://redirect-tests.local/mp" + suffix
      let loggedIn = await model.login()
      XCTAssertFalse(loggedIn)
      XCTAssertTrue(model.errorMessage?.contains("服务器根地址") == true)
      XCTAssertTrue(model.errorMessage?.contains("查询参数和 # 片段") == true)
    }
    XCTAssertTrue(APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").isEmpty)
    XCTAssertEqual(SessionStore.normalizedBaseURL(" https://redirect-tests.local/mp%3F%23/sub/ "),
      "https://redirect-tests.local/mp%3F%23/sub")
  }

  func testLoginFollowsSameBoundaryRedirectAndKeepsPostBody() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-tests.local/api/v1/login/access-token/")
    }
    let sessionRoot = makeService().fixtureManager
    var service: APIService { sessionRoot.current }

    let token = try await service.fixtureManager.login(
      username: "user", password: "pass", serverURL: "https://redirect-tests.local")

    XCTAssertEqual(token.access_token, "token-after-redirect")
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
      .filter { $0.url?.path.contains("/login/access-token") == true }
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
    let viewModel = LoginViewModel(manager: service.fixtureManager)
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

  /// 填的是 https，服务器把同一端点跳到 http：密码不能明文重发，也不建议改填 http 地址。
  func testLoginPageRefusesHTTPSRedirectToHTTPOnSameServer() async throws {
    let service = makeService()
    defer { clearSession(service) }
    let model = LoginViewModel(manager: service.fixtureManager)
    model.serverURL = "https://redirect-tests.local"
    model.username = "user"
    model.password = "pass"
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "http://redirect-tests.local/api/v1/login/access-token")
    }
    let loggedIn = await model.login()
    XCTAssertFalse(loggedIn)
    XCTAssertEqual(model.errorMessage, "登录失败: 服务器要求改用不加密的 HTTP 连接，已拒绝。请检查反向代理配置。")
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.compactMap { $0.url?.scheme }, ["https"], "登录表单不能明文发出第二跳")
  }

  /// 后台重登没有用户在场，也不能把保存的密码明文发出去。
  func testStoredCredentialsRefuseDowngradeOutsideLoginPage() async throws {
    let sessionRoot = makeService().fixtureManager
    var service: APIService { sessionRoot.current }
    defer { clearSession(service) }
    let server = "https://redirect-tests.local"
    _ = try await service.fixtureManager.login(username: "user", password: "pass", serverURL: server)
    APIRequestRedirectURLProtocol.reset()
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "http://redirect-tests.local/api/v1/login/access-token")
    }
    do {
      _ = try await service.fixtureManager.reloginStoredSession()
      XCTFail("后台重登不能跟随降级跳转")
    } catch let error as APIError {
      XCTAssertEqual(error.configurationFailure, .httpsDowngrade)
    }
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.compactMap { $0.url?.scheme }, ["https"])
  }

  func testStoredCredentialsFollowUpgradeOutsideLoginPage() async throws {
    let sessionRoot = makeService().fixtureManager
    var service: APIService { sessionRoot.current }
    defer { clearSession(service) }
    let server = "http://redirect-tests.local"
    _ = try await service.fixtureManager.login(username: "user", password: "pass", serverURL: server)
    APIRequestRedirectURLProtocol.reset()
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-tests.local/api/v1/login/access-token")
    }
    let token = try await service.fixtureManager.reloginStoredSession()
    XCTAssertEqual(token.access_token, "token-after-redirect")
    XCTAssertEqual(service.baseURL, server)
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
      .filter { $0.url?.path.contains("/login/access-token") == true }
    XCTAssertEqual(requests.compactMap { $0.url?.scheme }, ["http", "https"])
    XCTAssertEqual(requests.last?.httpMethod, "POST")
  }

  /// 读取可以跟随同一端点升级到 https；降到 http 会明文发送令牌，拒绝。
  func testMoviePilotReadsFollowHTTPSUpgradeButRefuseDowngrade() async throws {
    let service = makeService()
    defer { clearSession(service) }
    service.replaceSessionForTesting(
      baseURL: "http://redirect-tests.local", token: "session-token", currentUser: makeToken())
    APIRequestRedirectURLProtocol.setRedirects {
      $0.statistic = URL(string: "https://redirect-tests.local/api/v1/dashboard/statistic")
    }
    let statistic = try await service.fetchStatistic()
    XCTAssertEqual(statistic.movie_count, 3)
    var requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.compactMap { $0.url?.scheme }, ["http", "https"])
    XCTAssertEqual(requests.last?.value(forHTTPHeaderField: "Authorization"), "Bearer session-token")

    APIRequestRedirectURLProtocol.reset()
    service.replaceSessionForTesting(
      baseURL: "https://redirect-tests.local", token: "session-token", currentUser: makeToken())
    APIRequestRedirectURLProtocol.setRedirects {
      $0.statistic = URL(string: "http://redirect-tests.local/api/v1/dashboard/statistic/")
    }
    do {
      _ = try await service.fetchStatistic()
      XCTFail("降级跳转不能跟随")
    } catch let error as APIError {
      XCTAssertEqual(error.configurationFailure, .httpsDowngrade)
      XCTAssertEqual(error.localizedDescription, "服务器要求改用不加密的 HTTP 连接，已拒绝。请检查反向代理配置。")
    }
    requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.compactMap { $0.url?.scheme }, ["https"], "令牌不能明文发出第二跳")
  }

  /// 降级判断的纯函数矩阵：同一端点换成 http 时，不论语义和跳转码都拒绝；升级和同协议规范化照旧。
  func testHTTPSDowngradeIsRefusedForEverySemantics() throws {
    let moviePilot = RequestRedirectPolicy(boundary: .moviePilot(baseURL: "https://mp.example.com/mp"))
    let source = try XCTUnwrap(URL(string: "https://mp.example.com/mp/api/v1/subscribe/?page=1"))
    let downgraded = try XCTUnwrap(URL(string: "http://mp.example.com/mp/api/v1/subscribe?page=1"))
    let mediaServer = RequestRedirectPolicy(
      boundary: .mediaServer(baseURL: try XCTUnwrap(URL(string: "https://emby.example.com/emby"))))
    let embySource = try XCTUnwrap(URL(string: "https://emby.example.com/emby/Items/1/PlaybackInfo?UserId=u"))
    let embyDowngraded = try XCTUnwrap(URL(string: "http://emby.example.com/emby/Items/1/PlaybackInfo/?UserId=u"))
    let semantics: [RequestSemantics] = [
      .read, .queryPost, .authentication(fromLoginPage: true), .authentication(fromLoginPage: false),
      .mutation(method: "POST"), .mutation(method: "GET"), .openPlaybackSession,
    ]
    for item in semantics {
      for status in [301, 302, 307, 308] {
        XCTAssertEqual(
          moviePilot.refusal(from: source, to: downgraded, semantics: item, status: status, isFirstRedirect: true),
          .httpsDowngrade, "\(item) \(status)")
        XCTAssertEqual(
          mediaServer.refusal(
            from: embySource, to: embyDowngraded, semantics: item, status: status, isFirstRedirect: true),
          .mediaServerDowngrade, "\(item) \(status)")
      }
    }

    let upgradeSource = try XCTUnwrap(URL(string: "http://mp.example.com/mp/api/v1/subscribe/?page=1"))
    let upgraded = try XCTUnwrap(URL(string: "https://mp.example.com/mp/api/v1/subscribe?page=1"))
    let plain = RequestRedirectPolicy(boundary: .moviePilot(baseURL: "http://mp.example.com/mp"))
    XCTAssertNil(plain.refusal(from: upgradeSource, to: upgraded, semantics: .read, status: 301, isFirstRedirect: true))
    XCTAssertNil(
      moviePilot.refusal(
        from: source, to: try XCTUnwrap(URL(string: "https://mp.example.com/mp/api/v1/subscribe?page=1")),
        semantics: .read, status: 301, isFirstRedirect: true))

    // 写入被拦下时结果未确认，先提示核对结果。
    XCTAssertEqual(
      RedirectFailure(reason: .httpsDowngrade, writeUnconfirmed: true).message,
      writeWarning + "服务器要求改用不加密的 HTTP 连接，已拒绝。请检查反向代理配置。")
    XCTAssertEqual(
      RedirectFailure(reason: .mediaServerDowngrade, writeUnconfirmed: false).message,
      "媒体服务器要求改用不加密的 HTTP 连接，已拒绝。请检查媒体服务器的反向代理配置。")
  }

  func testLocalStreamRedirectPreservesCredentialsAndRejectsAChangedVersion() async throws {
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    let query = "server=MoviePilot%20Local&itemid=42&media_source_id=A"
    let endpoint = "/mediaserver/stream-info"
    let normalized = "https://redirect-tests.local/api/v1\(endpoint)/?"
    APIRequestRedirectURLProtocol.setRedirects {
      $0.streamInfo = URL(string: normalized + query)
      $0.status = 307
    }
    _ = try await service.bearerRequest(endpoint: endpoint + "?" + query, semantics: .openPlaybackSession)
    let sent = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(sent.map(\.httpMethod), ["GET", "GET"])
    XCTAssertEqual(sent.last?.url?.absoluteString, normalized + query)
    XCTAssertEqual(sent.last?.value(forHTTPHeaderField: "Authorization"), "Bearer session-token")
    XCTAssertEqual(sent.last?.cachePolicy, .reloadIgnoringLocalCacheData)

    APIRequestRedirectURLProtocol.setRedirects {
      $0.streamInfo = URL(string: normalized + query.replacingOccurrences(of: "=A", with: "=B"))
    }
    do {
      _ = try await service.bearerRequest(endpoint: endpoint + "?" + query, semantics: .openPlaybackSession)
      XCTFail("不能携带凭据跳到其他片源")
    } catch APIError.untrustedRedirect(let failure) {
      XCTAssertEqual(failure.reason, .endpointChanged)
      XCTAssertTrue(failure.writeUnconfirmed)
    }
    XCTAssertEqual(APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 3)
  }

  func testPlaybackSessionCanOnlyFollowOneMethodPreservingNormalization() throws {
    let policy = RequestRedirectPolicy(boundary: .moviePilot(baseURL: "https://mp.example.com/mp"))
    let base = "https://mp.example.com/mp/api/v1/mediaserver/stream-info"
    let source = try XCTUnwrap(URL(string: base + "?itemid=42"))
    let normalized = try XCTUnwrap(URL(string: base + "/?itemid=42"))
    let changed = try XCTUnwrap(URL(string: base + "/?itemid=43"))
    for status in [301, 302, 303] {
      XCTAssertEqual(policy.refusal(from: source, to: normalized, semantics: .openPlaybackSession,
        status: status, isFirstRedirect: true), .unsafeReplay)
    }
    for status in [307, 308] {
      XCTAssertNil(policy.refusal(from: source, to: normalized, semantics: .openPlaybackSession,
        status: status, isFirstRedirect: true))
      XCTAssertEqual(policy.refusal(from: source, to: changed, semantics: .openPlaybackSession,
        status: status, isFirstRedirect: true), .endpointChanged)
      XCTAssertEqual(policy.refusal(from: normalized, to: source, semantics: .openPlaybackSession,
        status: status, isFirstRedirect: false), .redirectLoop)
    }
  }

  /// 同主机跳转把 `/api/v1/` 的斜杠编码成 `%2F`：按 RFC 3986 它不是一个路径段分隔符，不能带凭据跟随。
  func testSameHostRedirectWithEncodedAPISlashIsRefused() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-tests.local/api%2Fv1/login/access-token?hop=2")
    }
    let sessionRoot = makeService().fixtureManager
    var service: APIService { sessionRoot.current }

    do {
      _ = try await service.fixtureManager.login(
        username: "user", password: "pass", serverURL: "https://redirect-tests.local")
      XCTFail("编码斜杠不能当作 /api/v1/ 的分隔符")
    } catch let error as APIError {
      XCTAssertEqual(
        error.localizedDescription,
        "服务器把这个请求重定向到了别的路径（https://redirect-tests.local/api%2Fv1/login/access-token），请检查服务器地址是否缺少反向代理前缀")
    }
    XCTAssertEqual(
      APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1,
      "被拒绝的编码斜杠跳转不能发出第二跳")
  }

  /// 原始路径段在 `/api/v1/` 内，但反代先解码再规范化后会出现父目录段：不能带凭据跟随。
  func testSameHostRedirectWithDecodedParentTraversalIsRefused() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-tests.local/api/v1/foo%2F..%2F..%2Fsecret")
    }
    let sessionRoot = makeService().fixtureManager
    var service: APIService { sessionRoot.current }

    do {
      _ = try await service.fixtureManager.login(
        username: "user", password: "pass", serverURL: "https://redirect-tests.local")
      XCTFail("解码后的父目录段不能留在 API 边界内")
    } catch let error as APIError {
      XCTAssertEqual(
        error.localizedDescription,
        "服务器把这个请求重定向到了别的路径（https://redirect-tests.local/api/v1/foo%2F..%2F..%2Fsecret），请检查服务器地址是否缺少反向代理前缀")
    }
    XCTAssertEqual(
      APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1,
      "被拒绝的父目录跳转不能发出第二跳")
  }

  func testHTTPToHTTPSUpgradeSuggestsHTTPSAddressWithReverseProxyPrefix() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-tests.local/mp/api/v1/login/access-token?hop=2")
    }
    let service = makeService()
    let viewModel = LoginViewModel(manager: service.fixtureManager)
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

  func testLoginSuggestsExactProxyAddressOnlyForTheOriginalEndpoint() async throws {
    let service = makeService()
    defer { clearSession(service) }
    let model = LoginViewModel(manager: service.fixtureManager)
    model.username = "user"
    model.password = "pass"
    for scheme in ["https", "http"] {
      APIRequestRedirectURLProtocol.reset()
      model.serverURL = "\(scheme)://redirect-tests.local"
      APIRequestRedirectURLProtocol.setRedirects {
        $0.login = URL(string: "https://redirect-tests.local/team/mp%3Ftv/api/v1/login/access-token/?key=private#fragment")
      }
      let loggedIn = await model.login()
      XCTAssertFalse(loggedIn)
      XCTAssertEqual(
        model.errorMessage,
        "登录失败: 服务器使用了反向代理前缀，请将服务器地址改为 https://redirect-tests.local/team/mp%3Ftv 后重试。")
      XCTAssertEqual(APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1)
    }
    APIRequestRedirectURLProtocol.reset()
    model.serverURL = "https://redirect-tests.local"
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-tests.local/team/api/v1/user/current")
    }
    let loggedIn = await model.login()
    XCTAssertFalse(loggedIn)
    XCTAssertFalse(try XCTUnwrap(model.errorMessage).contains("请将服务器地址改为"))
    XCTAssertEqual(APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1)
  }

  func testLoginDoesNotRecommendUnsupportedOrMisleadingRedirects() async throws {
    let service = makeService()
    defer { clearSession(service) }
    let model = LoginViewModel(manager: service.fixtureManager)
    model.serverURL = "http://redirect-tests.local"
    model.username = "user"
    model.password = "pass"
    let cases: [(String, RedirectRefusal)] = [
      ("ftp://redirect-elsewhere.local/api/v1/login/access-token", .unknown),
      ("https://name:secret@redirect-tests.local/api/v1/login/access-token", .unknown),
      ("https://redirect-tests.local/api/v1/user/current", .endpointChanged),
    ]
    for (location, reason) in cases {
      APIRequestRedirectURLProtocol.reset()
      APIRequestRedirectURLProtocol.setRedirects { $0.login = URL(string: location) }
      let success = await model.login()
      XCTAssertFalse(success)
      XCTAssertEqual(model.errorMessage, "登录失败: " + RedirectFailure(reason: reason, writeUnconfirmed: false).message)
      XCTAssertEqual(APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1)
      XCTAssertNil(service.token)
    }
  }

  func testHTTPToHTTPSUpgradeOnAnotherHostIsDifferentOrigin() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-elsewhere.local/api/v1/login/access-token?hop=2")
    }
    let service = makeService()
    let viewModel = LoginViewModel(manager: service.fixtureManager)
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
    let sessionRoot = makeService().fixtureManager
    var service: APIService { sessionRoot.current }

    do {
      _ = try await service.fixtureManager.login(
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
    let sessionRoot = makeService().fixtureManager
    var service: APIService { sessionRoot.current }

    do {
      _ = try await service.fixtureManager.login(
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
      boundary: .moviePilot(baseURL: "https://MP.Example.com"))

    for allowed in [
      "https://mp.example.com/api/v1/x",
      "https://mp.example.com:443/api/v1/x",
      "http://mp.example.com/api/v1/x",
      "http://mp.example.com:80/api/v1/x",
    ] {
      XCTAssertTrue(policy.allows(try XCTUnwrap(URL(string: allowed))), allowed)
    }
    for rejected in [
      "https://mp.example.com/api/v1foo",
      "https://mp.example.com/api/v1/../secret",
      "https://mp.example.com/other/api/v1/x",
      "https://mp.example.com:8443/api/v1/x",
      "https://evil.example.com/api/v1/x",
    ] {
      XCTAssertFalse(policy.allows(try XCTUnwrap(URL(string: rejected))), rejected)
    }

    let prefixed = RequestRedirectPolicy(
      boundary: .moviePilot(baseURL: "https://mp.example.com/mp"))
    XCTAssertTrue(prefixed.allows(try XCTUnwrap(URL(string: "https://mp.example.com/mp/api/v1/x"))))
    XCTAssertFalse(prefixed.allows(try XCTUnwrap(URL(string: "https://mp.example.com/api/v1/x"))))
    // 边界和前缀提取都按原始路径段比较：编码的 unreserved 字符还原，`%2F` 仍是段内数据。
    XCTAssertTrue(
      prefixed.allows(try XCTUnwrap(URL(string: "https://mp.example.com/mp/%61pi/v1/x"))))
    XCTAssertFalse(
      prefixed.allows(try XCTUnwrap(URL(string: "https://mp.example.com/mp/api%2Fv1/x"))))
    XCTAssertFalse(
      prefixed.allows(
        try XCTUnwrap(URL(string: "https://mp.example.com/mp/api/v1/foo%2F..%2F..%2Fsecret"))))

    // 目标本身是 API 路径、但不在配置的前缀下：归类同上，文案不再说「不是 API 地址」。
    XCTAssertEqual(
      policy.refusal(for: try XCTUnwrap(URL(string: "https://mp.example.com/mp/api/v1/x"))),
      .nonAPIPath(location: "https://mp.example.com/mp/api/v1/x"))

    // 百分号编码的 .. 解码后仍然要挡住。
    XCTAssertFalse(policy.allows(try XCTUnwrap(URL(string: "https://mp.example.com/api/v1/%2e%2e/secret"))))

    // 建议地址里不能带 userinfo。
    XCTAssertEqual(
      policy.refusal(for: try XCTUnwrap(URL(string: "https://user:pw@evil.example.com:8443/x"))),
      .unknown)

    XCTAssertEqual(
      policy.refusal(for: try XCTUnwrap(URL(string: "https://mp.example.com/login"))),
      .nonAPIPath(location: "https://mp.example.com/login"))
    XCTAssertEqual(
      policy.refusal(for: try XCTUnwrap(URL(string: "https://evil.example.com:8443/a"))),
      .differentOrigin(origin: "https://evil.example.com:8443"))

    // 反代前缀里有百分号编码：建议地址必须保留编码，不能解码成查询参数。
    let encoded = RequestRedirectPolicy(
      boundary: .moviePilot(baseURL: "http://mp.example.com/mp%3Ftv"))
    XCTAssertEqual(
      encoded.refusal(
        for: try XCTUnwrap(URL(string: "https://mp.example.com/mp%3Ftv/api/v1/login")),
        upgradeFrom: try XCTUnwrap(URL(string: "http://mp.example.com/mp%3Ftv/api/v1/login"))),
      .httpsUpgrade(suggestedServerURL: "https://mp.example.com/mp%3Ftv"))

    // 换主机时把目标路径里的反代前缀带上，否则建议的地址照样连不上。
    XCTAssertEqual(
      policy.refusal(for: try XCTUnwrap(URL(string: "https://evil.example.com/mp/api/v1/x"))),
      .differentOrigin(origin: "https://evil.example.com/mp"))

    // 反代前缀本身含 `/api/v1/`：要从最后一个 `/api/v1/` 往前截。
    XCTAssertEqual(
      policy.refusal(
        for: try XCTUnwrap(
          URL(string: "https://evil.example.com/api/v1/mp/api/v1/dashboard/statistic"))),
      .differentOrigin(origin: "https://evil.example.com/api/v1/mp"))
    // 目标正好以 /api/v1 结尾时，这一组段也是标记，不能退回更早的那组。
    XCTAssertEqual(
      policy.refusal(
        for: try XCTUnwrap(URL(string: "https://evil.example.com/api/v1/mp/api/v1"))),
      .differentOrigin(origin: "https://evil.example.com/api/v1/mp"))
    XCTAssertEqual(
      policy.refusal(
        for: try XCTUnwrap(URL(string: "https://evil.example.com/a/api/v1/b/api/v1"))),
      .differentOrigin(origin: "https://evil.example.com/a/api/v1/b"))

    // 目标路径的 `/api/v1` 标记本身被百分号编码时，建议地址不能丢前缀。
    XCTAssertEqual(
      policy.refusal(for: try XCTUnwrap(URL(string: "https://evil.example.com/mp/%61pi/v1/x"))),
      .differentOrigin(origin: "https://evil.example.com/mp"))
    // `%2F` 是保留字符，不当作路径分隔符：路径参数里的 `/api/v1` 不能把前缀截短。
    XCTAssertEqual(
      policy.refusal(
        for: try XCTUnwrap(
          URL(string: "https://evil.example.com/mp/api/v1/plugin/item%2Fapi%2Fv1%2Fname"))),
      .differentOrigin(origin: "https://evil.example.com/mp"))
    // 无尾斜杠的 `/api/v1` 只有正好在路径末尾才算标记；`/api/v10` 不是。
    XCTAssertEqual(
      policy.refusal(
        for: try XCTUnwrap(URL(string: "https://evil.example.com/mp/api/v10/login/access-token"))),
      .differentOrigin(origin: "https://evil.example.com"))
    XCTAssertEqual(
      policy.refusal(for: try XCTUnwrap(URL(string: "https://evil.example.com/mp/api/v1"))),
      .differentOrigin(origin: "https://evil.example.com/mp"))
    // 前缀自身的编码要原样保留。
    XCTAssertEqual(
      policy.refusal(for: try XCTUnwrap(URL(string: "https://evil.example.com/mp%3Ftv/api/v1/x"))),
      .differentOrigin(origin: "https://evil.example.com/mp%3Ftv"))
    // 同主机换端口也走同一个前缀查找。
    XCTAssertEqual(
      prefixed.refusal(
        for: try XCTUnwrap(URL(string: "https://mp.example.com:8443/mp/%61pi/v1/x"))),
      .differentOrigin(origin: "https://mp.example.com:8443/mp"))

    // IPv6 主机在建议地址里要带方括号，否则拼出来不是合法 URL。
    let ipv6 = RequestRedirectPolicy(
      boundary: .moviePilot(baseURL: "http://[::1]:3000"))
    XCTAssertEqual(
      ipv6.refusal(
        for: try XCTUnwrap(URL(string: "https://[::1]:3443/api/v1/login")),
        upgradeFrom: try XCTUnwrap(URL(string: "http://[::1]:3000/api/v1/login"))),
      .httpsUpgrade(suggestedServerURL: "https://[::1]:3443"))
  }

  /// 301 和 302 走同一套写请求规则；登录是同端点重放的已知例外。
  func testLoginFollowsPermanentRedirectAndKeepsPostBody() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-tests.local/api/v1/login/access-token/")
      $0.status = 301
    }
    let sessionRoot = makeService().fixtureManager
    var service: APIService { sessionRoot.current }

    let token = try await service.fixtureManager.login(
      username: "user", password: "pass", serverURL: "https://redirect-tests.local")

    XCTAssertEqual(token.access_token, "token-after-redirect")
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
      .filter { $0.url?.path.contains("/login/access-token") == true }
    XCTAssertEqual(requests.count, 2)
    let followed = try XCTUnwrap(requests.last)
    XCTAssertEqual(followed.httpMethod, "POST")
    XCTAssertEqual(
      followed.httpBody.flatMap { String(data: $0, encoding: .utf8) },
      "username=user&password=pass")
  }

  /// 登录的正文只能回到同一个登录端点；即使目标仍在 API 边界内，也不能换端点重放。
  func testLoginRedirectToAnotherAPIEndpointIsRefused() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(
        string: "https://redirect-tests.local/api/v1/dashboard/statistic/")
    }
    let sessionRoot = makeService().fixtureManager
    var service: APIService { sessionRoot.current }

    do {
      _ = try await service.fixtureManager.login(
        username: "user", password: "pass", serverURL: "https://redirect-tests.local")
      XCTFail("不能把登录正文重放到另一个端点")
    } catch let error as APIError {
      XCTAssertEqual(
        error.localizedDescription,
        "服务器要求更改接口或请求参数，已拒绝跳转。请检查服务器地址或反向代理配置。")
    }
    XCTAssertEqual(
      APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1)
  }

  /// 非只读 mutation 收到 301/302 不能自动重放：直接拒绝，不降级成 GET。
  func testMutationRedirectIsRefusedInsteadOfReplayed() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.manualTransfer = URL(
        string: "https://redirect-tests.local/api/v1/transfer/manual?hop=2")
    }
    let service = makeService()
    service.replaceSessionForTesting(
      baseURL: "https://redirect-tests.local",
      token: "session-token",
      currentUser: makeToken()
    )
    defer {
      service.replaceSessionForTesting(
        baseURL: "https://redirect-tests.local", token: nil, currentUser: nil)
    }

    do {
      _ = try await service.manualTransfer(form: makeTransferForm(), background: true)
      XCTFail("mutation 不能重放")
    } catch let error as APIError {
      XCTAssertEqual(error.configurationFailure, .endpointChanged)
      XCTAssertTrue(error.localizedDescription.contains(writeWarning))
      XCTAssertFalse(error.localizedDescription.contains("重试"))
    }
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(requests.first?.httpMethod, "POST")
  }

  /// 同一端点补尾斜杠时保留 POST 方法、正文和查询参数。
  func testMutation307KeepsPostMethodAndBody() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.manualTransfer = URL(
        string: "https://redirect-tests.local/api/v1/transfer/manual/?background=true")
      $0.status = 307
    }
    let service = makeService()
    service.replaceSessionForTesting(
      baseURL: "https://redirect-tests.local",
      token: "session-token",
      currentUser: makeToken()
    )
    defer {
      service.replaceSessionForTesting(
        baseURL: "https://redirect-tests.local", token: nil, currentUser: nil)
    }

    let result = try await service.manualTransfer(form: makeTransferForm(), background: true)

    XCTAssertTrue(result.success)
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.count, 2)
    let followed = try XCTUnwrap(requests.last)
    XCTAssertEqual(followed.httpMethod, "POST")
    XCTAssertEqual(query(of: followed, name: "background"), "true")
    let actual = try JSONSerialization.jsonObject(with: XCTUnwrap(followed.httpBody)) as? NSDictionary
    let expected = try JSONSerialization.jsonObject(with: JSONEncoder().encode(makeTransferForm())) as? NSDictionary
    XCTAssertEqual(try XCTUnwrap(actual), try XCTUnwrap(expected))
  }

  func testWriteUpgrade301And302KeepsUnknownResultAndShowsHTTPSAddress() async throws {
    let service = makeService()
    defer { clearSession(service) }
    service.replaceSessionForTesting(
      baseURL: "http://redirect-tests.local/mp", token: "session-token", currentUser: makeToken())
    for status in [301, 302] {
      APIRequestRedirectURLProtocol.reset()
      APIRequestRedirectURLProtocol.setRedirects {
        $0.status = status
        $0.manualTransfer = URL(string: "https://redirect-tests.local/mp/api/v1/transfer/manual?background=true")
      }
      do {
        _ = try await service.manualTransfer(form: makeTransferForm(), background: true)
        XCTFail("301/302 不应重放整理请求")
      } catch let error as APIError {
        XCTAssertEqual(
          APIError.failureText(error, fallback: "请重试"),
          "\(writeWarning)服务器要求使用 HTTPS，请退出登录，在登录页将服务器地址改为 https://redirect-tests.local/mp。")
      }
      XCTAssertEqual(APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").map(\.httpMethod), ["POST"])
    }
  }

  func testDefaultPortAndHostCaseAloneCanNormalizeOnce() throws {
    let original = try XCTUnwrap(URL(string: "https://mp.example.com/api/v1/download/?name=A%2BB"))
    let policy = RequestRedirectPolicy(boundary: .moviePilot(baseURL: "https://mp.example.com"))
    for host in ["MP.Example.com", "mp.example.com:443"] {
      let target = try XCTUnwrap(URL(string: "https://\(host)/api/v1/download/?name=A%2BB"))
      for (source, destination) in [(original, target), (target, original)] {
        XCTAssertNil(policy.refusal(
          from: source, to: destination, semantics: .read, status: 301, isFirstRedirect: true))
        XCTAssertEqual(policy.refusal(
          from: source, to: destination, semantics: .read, status: 301, isFirstRedirect: false), .redirectLoop)
      }
    }
    let changed = try XCTUnwrap(URL(string: "https://mp.example.com:443/api/v1/download/?name=other"))
    XCTAssertEqual(policy.refusal(
      from: original, to: changed, semantics: .read, status: 301, isFirstRedirect: true), .endpointChanged)
    XCTAssertEqual(policy.refusal(
      from: original, to: original, semantics: .read, status: 301, isFirstRedirect: true), .redirectLoop)
  }

  func testWriteRedirectKeepsConfigurationAdviceWithoutInvitingRetry() async throws {
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    for (target, advice) in [
      ("https://redirect-tests.local/mp/api/v1/transfer/manual?background=true", "https://redirect-tests.local/mp"),
      ("https://redirect-tests.local/api/v1/transfer/manual?background=false", "接口或请求参数"),
      ("https://redirect-tests.local/login", "反向代理"),
      ("https://redirect-tests.local/api/v1/transfer/manual?background=true", "反复跳转"),
    ] {
      APIRequestRedirectURLProtocol.reset()
      APIRequestRedirectURLProtocol.setRedirects { $0.manualTransfer = URL(string: target) }
      do {
        _ = try await service.manualTransfer(form: makeTransferForm(), background: true)
        XCTFail("不能重放整理请求")
      } catch let error as APIError {
        let message = error.localizedDescription
        XCTAssertTrue(message.contains(writeWarning), message)
        XCTAssertTrue(message.contains(advice), message)
        XCTAssertFalse(message.contains("重试"), message)
      }
      XCTAssertEqual(APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1)
    }
  }

  func testMutationOnlyNormalizesTheAddressOnce() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.status = 307
      $0.manualTransfer = URL(string: "https://redirect-tests.local/api/v1/transfer/manual/?background=true")
      $0.secondHopStatus = 308
      $0.secondHopTarget = URL(string: "https://redirect-tests.local/api/v1/transfer/manual?background=true")
    }
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    do {
      _ = try await service.manualTransfer(form: makeTransferForm(), background: true)
      XCTFail("第二次跳转不能继续发送写请求")
    } catch let error as APIError {
      XCTAssertEqual(error.configurationFailure, .redirectLoop)
      XCTAssertTrue(error.localizedDescription.contains(writeWarning))
      XCTAssertTrue(error.localizedDescription.contains("反复跳转"))
    }
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.map(\.httpMethod), ["POST", "POST"])
    XCTAssertEqual(requests.compactMap { $0.url?.hasDirectoryPath }, [false, true])
  }

  func testExplicitHTTPStillWorksButOtherHTTPHostIsNotRecommended() async throws {
    let sessionRoot = makeService().fixtureManager
    var service: APIService { sessionRoot.current }
    defer { clearSession(service) }
    let server = "http://redirect-tests.local"
    let token = try await service.fixtureManager.login(username: "user", password: "pass", serverURL: server)
    XCTAssertEqual(token.access_token, "token-after-redirect")
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "http://redirect-elsewhere.local/api/v1/login/access-token")
    }
    do {
      _ = try await service.fixtureManager.login(username: "user", password: "pass", serverURL: server)
      XCTFail("换主机不应重发登录")
    } catch let error as APIError {
      XCTAssertTrue(error.localizedDescription.contains("优先使用 HTTPS"))
      XCTAssertFalse(error.localizedDescription.contains("http://"))
    }
    XCTAssertTrue(APIRequestRedirectURLProtocol.requests(host: "redirect-elsewhere.local").isEmpty)
  }

  // MARK: - GET 上带副作用的端点

  /// 方法安全不等于请求无副作用：暂停/继续下载、跑整理服务都是 GET。301/302 会让客户端把
  /// 可能已经执行过一次的请求换个地址再发，这类端点一律不跟。
  func testStopDownloadRedirectIsRefusedInsteadOfReplayed() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.downloadControl = URL(
        string: "https://redirect-tests.local/api/v1/download/stop/abc?hop=2")
      $0.status = 301
    }
    let service = makeAuthorizedService()
    defer { clearSession(service) }

    do {
      _ = try await service.stopDownload(clientName: "qb", hash: "abc")
      XCTFail("带副作用的 GET 不能在 301 上重放")
    } catch let error as APIError {
      XCTAssertEqual(error.configurationFailure, .endpointChanged)
      XCTAssertTrue(error.localizedDescription.contains(writeWarning))
      XCTAssertFalse(error.localizedDescription.contains("重试"))
    }
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(requests.first?.httpMethod, "GET")
  }

  /// 302 同理：`/system/runscheduler` 在服务端会真的跑一次整理服务。
  func testRunschedulerRedirectIsRefused() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.runscheduler = URL(
        string: "https://redirect-tests.local/api/v1/system/runscheduler?jobid=transfer&hop=2")
    }
    let service = makeAuthorizedService()
    defer { clearSession(service) }

    do {
      _ = try await service.runDownloadTransfer()
      XCTFail("带副作用的 GET 不能在 302 上重放")
    } catch let error as APIError {
      XCTAssertEqual(error.configurationFailure, .endpointChanged)
      XCTAssertTrue(error.localizedDescription.contains(writeWarning))
      XCTAssertFalse(error.localizedDescription.contains("重试"))
    }
    XCTAssertEqual(
      APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1)
  }

  /// 写语义的 GET 也允许同一下载器、同一任务的路径规范化。
  func testMutationGet307KeepsGetMethod() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.downloadControl = URL(
        string: "https://redirect-tests.local/api/v1/download/start/abc/?name=qb")
      $0.status = 307
    }
    let service = makeAuthorizedService()
    defer { clearSession(service) }

    let result = try await service.startDownload(clientName: "qb", hash: "abc")

    XCTAssertTrue(result.success)
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.count, 2)
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET"])
  }

  /// 普通读取请求的 301 不受影响，仍然在这个边界内跟随。
  func testReadGetFollows301Redirect() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.statistic = URL(string: "https://redirect-tests.local/api/v1/dashboard/statistic/")
      $0.status = 301
    }
    let service = makeAuthorizedService()
    defer { clearSession(service) }

    let statistic = try await service.fetchStatistic()

    XCTAssertEqual(statistic.movie_count, 3)
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.count, 2)
    XCTAssertEqual(requests.last?.httpMethod, "GET")
  }

  /// v2 的订阅搜索与重置是 GET（v3 是 POST，本来就走写请求规则）。
  func testV2SubscriptionMaintenanceRedirectIsRefused() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.subscriptionMaintenance = URL(
        string: "https://redirect-tests.local/api/v1/subscribe/search/7?hop=2")
    }
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.13.14")

    do {
      _ = try await service.searchSubscription(id: 7)
      XCTFail("v2 的订阅搜索是 GET，不能在 301 上重放")
    } catch let error as APIError {
      XCTAssertEqual(error.configurationFailure, .endpointChanged)
      XCTAssertTrue(error.localizedDescription.contains(writeWarning))
      XCTAssertFalse(error.localizedDescription.contains("重试"))
    }
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(requests.first?.httpMethod, "GET", "v2 的订阅维护接口必须是 GET")
  }

  /// v2 的订阅重置同样不能重放（302）。
  func testV2SubscriptionResetRedirectIsRefused() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.subscriptionMaintenance = URL(
        string: "https://redirect-tests.local/api/v1/subscribe/reset/7?hop=2")
    }
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v2.13.14")

    do {
      _ = try await service.resetSubscription(id: 7)
      XCTFail("v2 的订阅重置是 GET，不能在 302 上重放")
    } catch let error as APIError {
      XCTAssertEqual(error.configurationFailure, .endpointChanged)
      XCTAssertTrue(error.localizedDescription.contains(writeWarning))
      XCTAssertFalse(error.localizedDescription.contains("重试"))
    }
    XCTAssertEqual(
      APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1)
  }

  /// 308 保留原下载器和方法。
  func testMutationGet308IsFollowed() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.downloadControl = URL(
        string: "https://redirect-tests.local/api/v1/download/start/abc/?name=qb")
      $0.status = 308
    }
    let service = makeAuthorizedService()
    defer { clearSession(service) }

    let result = try await service.startDownload(clientName: "qb", hash: "abc")

    XCTAssertTrue(result.success)
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.count, 2)
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET"])
  }

  func testSchedulerCannotTreatGlobalSettingsAsAReceipt() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.runscheduler = URL(string: "https://redirect-tests.local/api/v1/system/global?hop=2")
      $0.status = 303
    }
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    try await assertRefused { _ = try await service.runDownloadTransfer() }
  }

  /// 指回同一路径的 303 等于再执行一次同一个动作，必须拒绝。
  func testMutationGet303BackToSamePathIsRefused() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.downloadControl = URL(
        string: "https://redirect-tests.local/api/v1/download/stop/abc?hop=2")
      $0.status = 303
    }
    let service = makeAuthorizedService()
    defer { clearSession(service) }

    do {
      _ = try await service.stopDownload(clientName: "qb", hash: "abc")
      XCTFail("自指 303 就是重放")
    } catch let error as APIError {
      XCTAssertEqual(
        error.localizedDescription,
        "服务器返回了重定向，\(writeWarning)")
    }
    XCTAssertEqual(
      APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1)
  }

  func testSearchCannotUseBatchStatusAsSubmissionReceipt() async throws {
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    for version in ["v2.13.14", "v3.3.3"] {
      service.settingsForTesting = GlobalSettings(BACKEND_VERSION: version)
      APIRequestRedirectURLProtocol.reset()
      APIRequestRedirectURLProtocol.setRedirects {
        $0.status = 303
        $0.subscriptionMaintenance = URL(
          string: "https://redirect-tests.local/api/v1/subscribe/execution/batches/0123456789abcdef0123456789abcdef")
      }
      try await assertRefused { _ = try await service.searchSubscription(id: 7) }
    }
  }

  /// v3 的订阅搜索/重置是 POST，但后端还留着 GET 兼容路由：303 指回同一路径转成 GET 就是再执行一次。
  func testPost303BackToSamePathIsRefused() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.subscriptionMaintenance = URL(
        string: "https://redirect-tests.local/api/v1/subscribe/search/7?hop=2")
      $0.status = 303
    }
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")

    do {
      _ = try await service.searchSubscription(id: 7)
      XCTFail("303 指回同路径会把 POST 转成 GET 再执行一次")
    } catch let error as APIError {
      XCTAssertEqual(
        error.localizedDescription,
        "服务器返回了重定向，\(writeWarning)")
    }
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(requests.first?.httpMethod, "POST")
  }

  func testSavedSubscriptionDoesNotClaimSearchFailedAfter303() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.status = 303
      $0.subscriptionMaintenance = URL(string: "https://redirect-tests.local/api/v1/subscribe/search/7/")
    }
    let service = makeService()
    defer { clearSession(service) }
    service.replaceSessionForTesting(
      baseURL: "https://redirect-tests.local", token: "session-token",
      currentUser: makeToken(permissions: ["subscribe": true]))
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    let viewModel = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 7, name: "已有订阅", type: "电影", tmdbid: 123458), apiService: service)

    let saved = await viewModel.save()

    XCTAssertTrue(saved)
    XCTAssertTrue(viewModel.isSaved)
    XCTAssertEqual(
      viewModel.errorMessage,
      "订阅已保存。搜索时服务器返回了重定向，\(writeWarning)")
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.map(\.httpMethod), ["PUT", "POST"])
    XCTAssertEqual(requests.map { $0.url?.path }, ["/api/v1/subscribe", "/api/v1/subscribe/search/7"])
  }

  func testConfirmedCancellationDistinguishesUnconfirmedWriteFromOrdinaryFailure() async throws {
    let service = makeService()
    defer { clearSession(service) }
    service.replaceSessionForTesting(
      baseURL: "https://redirect-tests.local", token: "session-token",
      currentUser: makeToken(permissions: ["subscribe": true]))
    let detail = MediaInfo(tmdb_id: 123458, title: "已有订阅", type: "电影")
    let viewModel = MediaDetailViewModel(detail: detail, apiService: service)
    let target = try XCTUnwrap(SubscriptionWriteTarget(
      Subscribe(id: 7, name: "已有订阅", type: "电影", tmdbid: 123458), origin: service.subscriptionOrigin))
    let confirmation = MediaDetailViewModel.UnsubscribeConfirmation(message: "是否取消订阅？", target: target)

    APIRequestRedirectURLProtocol.setRedirects { $0.finalStatus = 303 }
    let cancelled = await viewModel.cancelSubscription(confirmation: confirmation)
    XCTAssertFalse(cancelled)
    let warning = try XCTUnwrap(viewModel.unsubscribeFailureMessage)
    XCTAssertTrue(warning.contains(writeWarning))
    XCTAssertFalse(warning.contains("请重试"))
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.map(\.httpMethod), ["DELETE"])
    XCTAssertEqual(requests.first?.url?.path, "/api/v1/subscribe/7")

    APIRequestRedirectURLProtocol.setRedirects { $0.finalStatus = 400 }
    let cancelledAgain = await viewModel.cancelSubscription(confirmation: confirmation)
    XCTAssertFalse(cancelledAgain)
    XCTAssertEqual(viewModel.unsubscribeFailureMessage, "取消订阅失败，请重试")
  }

  /// 跨主机的 302 仍然提示检查服务器地址。
  func testMutationGetCrossHostRedirectKeepsDifferentOriginRefusal() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.downloadControl = URL(
        string: "https://redirect-elsewhere.local/api/v1/download/stop/abc")
    }
    let service = makeAuthorizedService()
    defer { clearSession(service) }

    do {
      _ = try await service.stopDownload(clientName: "qb", hash: "abc")
      XCTFail("跨主机跳转不能跟随")
    } catch let error as APIError {
      let message = APIError.failureText(error, fallback: "暂停失败，请重试。")
      XCTAssertTrue(message.contains("https://redirect-elsewhere.local"))
      XCTAssertTrue(message.contains(writeWarning))
      XCTAssertFalse(message.contains("重试"))
      XCTAssertEqual(message, error.localizedDescription)
    }
    XCTAssertEqual(APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1)
    XCTAssertTrue(APIRequestRedirectURLProtocol.requests(host: "redirect-elsewhere.local").isEmpty)
  }

  /// 媒体服务器切换协议时也要保留反代前缀。
  func testMediaServerBoundaryRequiresConfiguredPathPrefix() throws {
    let baseURL = try XCTUnwrap(URL(string: "https://emby.example.com/emby"))
    let policy = RequestRedirectPolicy(
      boundary: .mediaServer(baseURL: baseURL))

    for allowed in [
      "https://emby.example.com/emby",
      "https://emby.example.com/emby/",
      "https://emby.example.com/emby/Items/1/PlaybackInfo",
      "http://emby.example.com/emby/Items/1",
    ] {
      XCTAssertTrue(policy.allows(try XCTUnwrap(URL(string: allowed))), allowed)
    }
    for rejected in [
      "https://emby.example.com/other",
      "https://emby.example.com/emby%2FItems/1",
      "https://emby.example.com/emby/../other",
      "https://emby.example.com/emby/%2e%2e/other",
      "https://emby.example.com/embyevil/Items/1",
      "https://emby.example.com:8443/emby/Items/1",
      "https://evil.example.com/emby/Items/1",
    ] {
      XCTAssertFalse(policy.allows(try XCTUnwrap(URL(string: rejected))), rejected)
    }

    let root = RequestRedirectPolicy(
      boundary: .mediaServer(baseURL: try XCTUnwrap(URL(string: "https://emby.example.com"))))
    XCTAssertTrue(root.allows(try XCTUnwrap(URL(string: "https://emby.example.com/other"))))
    XCTAssertTrue(root.allows(try XCTUnwrap(URL(string: "http://emby.example.com/other"))))
  }

  func testPlaybackSubtitleRejectsForeignOrWrongEndpointBeforeSending() async throws {
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    for address in [
      "https://redirect-elsewhere.local/api/v1/mediaserver/stream-subtitle?itemid=42",
      "http://redirect-tests.local/api/v1/mediaserver/stream-subtitle?itemid=42",
      "https://redirect-tests.local/api/v1/mediaserver/stream?itemid=42",
      "https://redirect-tests.local/other/api/v1/mediaserver/stream-subtitle?itemid=42",
    ] {
      let url = try XCTUnwrap(URL(string: address))
      do {
        _ = try await service.playbackSubtitle(limit: 1024, address: { url })
        XCTFail("非本实例字幕端点不得收到凭据")
      } catch APIError.invalidURL {}
    }
    XCTAssertTrue(APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").isEmpty)
    XCTAssertTrue(APIRequestRedirectURLProtocol.requests(host: "redirect-elsewhere.local").isEmpty)
  }

  func testPlaybackSubtitleRejectsRedirectWithoutWaitingForBody() async throws {
    let service = makeAuthorizedService(timeout: 5)
    defer { clearSession(service) }
    let url = try XCTUnwrap(URL(string: "https://redirect-tests.local/api/v1/mediaserver/stream-subtitle?itemid=42"))
    APIRequestRedirectURLProtocol.setRedirects {
      $0.finalStatus = 302
      $0.holdFinalBody = true
    }
    let start = ContinuousClock.now
    do {
      _ = try await service.playbackSubtitle(limit: 1024, address: { url })
      XCTFail("缺少 Location 的跳转不能作为字幕交付")
    } catch APIError.untrustedRedirect(let failure) {
      XCTAssertEqual(failure.reason, .unknown)
      XCTAssertLessThan(start.duration(to: .now), .milliseconds(1500), "拒绝跳转无需等两秒的错误正文超时")
    }
    XCTAssertEqual(APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1)
  }

  func testPlaybackSubtitleKeepsBearerWithoutVideoCookieAndRejectsCrossHost() async throws {
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    let path = "/api/v1/mediaserver/stream-subtitle?server=mp&itemid=42&subtitle_id=film.srt"
    let url = try XCTUnwrap(URL(string: "https://redirect-tests.local" + path))
    let cookie = "mp=header.eyJwdXJwb3NlIjoicmVzb3VyY2UifQ.video; Path=/api/v1; Secure"
    let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: ["Set-Cookie": cookie]))
    service.requestCookieVault.update(from: response, for: url)
    let proxy = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil,
      headerFields: ["Set-Cookie": "front=first; Path=/api/v1; Secure"]))
    service.requestCookieVault.update(from: proxy, for: url)
    APIRequestRedirectURLProtocol.setRedirects {
      $0.setCookie = "front=second; Path=/api/v1; Secure"
      $0.subtitle = URL(string: url.absoluteString.replacingOccurrences(of: "subtitle?", with: "subtitle/?"))
    }
    let file = try await service.playbackSubtitle(limit: 1024, address: { url })
    XCTAssertEqual(try Data(contentsOf: file.url), Data("字幕".utf8))
    let hops = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(hops.count, 2)
    XCTAssertEqual(hops.compactMap { $0.value(forHTTPHeaderField: "Cookie") }, ["front=first", "front=second"])
    XCTAssertEqual(hops.first?.cachePolicy, .reloadIgnoringLocalCacheData)
    for hop in hops {
      XCTAssertEqual(hop.timeoutInterval, 90)
      XCTAssertNil(hop.value(forHTTPHeaderField: "Range"))
      XCTAssertNil(hop.value(forHTTPHeaderField: "If-Range"))
      XCTAssertEqual(hop.value(forHTTPHeaderField: "Accept"), "*/*")
      XCTAssertEqual(hop.value(forHTTPHeaderField: "Authorization"), "Bearer session-token")
    }
    XCTAssertTrue(service.requestCookieVault.request(for: url).hasResource)
    APIRequestRedirectURLProtocol.setRedirects {
      $0.subtitle = URL(string: url.absoluteString + "&hop=2")
    }
    do {
      _ = try await service.playbackSubtitle(limit: 1024, address: { url })
      XCTFail("同一地址的字幕参数也不能在重定向时改变")
    } catch APIError.untrustedRedirect(let failure) {
      XCTAssertEqual(failure.reason, .endpointChanged)
    }
    APIRequestRedirectURLProtocol.setRedirects {
      $0.subtitle = URL(string: "https://redirect-elsewhere.local" + path)
    }
    do {
      _ = try await service.playbackSubtitle(limit: 1024, address: { url })
      XCTFail("不能把字幕凭据带到另一主机")
    } catch APIError.untrustedRedirect {}
    XCTAssertTrue(APIRequestRedirectURLProtocol.requests(host: "redirect-elsewhere.local").isEmpty)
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

  func testOptionLoadFailuresShowActionableRedirectReason() async throws {
    let service = makeService()
    defer { clearSession(service) }
    service.replaceSessionForTesting(
      baseURL: "https://redirect-tests.local", token: "session-token",
      currentUser: makeToken(permissions: ["subscribe": true, "manage": true]))
    APIRequestRedirectURLProtocol.setRedirects { $0.finalStatus = 302 }
    let expected = RedirectFailure(reason: .unknown, writeUnconfirmed: false).message
    let sheet = SubscribeSheetViewModel(
      subscribe: Subscribe(id: 7, name: "已有订阅", type: "电影", tmdbid: 123458), apiService: service)
    let loaded = await sheet.loadData()
    XCTAssertFalse(loaded)
    XCTAssertEqual(sheet.loadErrorMessage, expected)
    let reorganize = ReorganizeViewModel(logIds: [81], fileItem: nil, apiService: service)
    await reorganize.loadConfig()
    XCTAssertEqual(reorganize.loadErrorMessage, expected)
  }

  func testFinalRedirectResponseWithoutLocationIsNotAnOrdinaryWriteFailure() async throws {
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    for code in [301, 302, 303, 307, 308, 304] {
      APIRequestRedirectURLProtocol.setRedirects { $0.finalStatus = code }
      do {
        _ = try await service.manualTransfer(form: makeTransferForm(), background: true)
        XCTFail("不应把 3xx 当作写入回执")
      } catch let error as APIError {
        XCTAssertEqual(error.configurationFailure, code == 304 ? nil : .unknown)
        XCTAssertEqual(error.isUnconfirmedWriteRedirect, code != 304)
      }
    }
  }

  func testSSEClassifiesRedirectWithoutLocation() async throws {
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    APIRequestRedirectURLProtocol.setRedirects { $0.finalStatus = 302 }
    try await assertRefused {
      for try await _ in service.searchTitleStream(keyword: "x", sites: nil) {}
    }
  }

  func testEmbyClassifiesRedirectWithoutLocation() async throws {
    APIRequestRedirectURLProtocol.setRedirects { $0.finalStatus = 302 }
    do {
      _ = try await makeEmbyClient().playbackInfo(itemID: "i1", userID: "user-1")
      XCTFail("无目标的重定向不能打开播放")
    } catch EmbyClientError.untrustedRedirect {}
    XCTAssertEqual(APIRequestRedirectURLProtocol.requests(host: "emby-tests.local").count, 1)
  }

  func testLogin303CannotTurnTheFormIntoGET() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-tests.local/api/v1/login/access-token/")
      $0.status = 303
    }
    let service = makeService()
    defer { clearSession(service) }
    let model = LoginViewModel(manager: service.fixtureManager)
    model.serverURL = "https://redirect-tests.local"
    model.username = "user"
    model.password = "pass"
    let result = await model.login()
    XCTAssertFalse(result)
    XCTAssertTrue(try XCTUnwrap(model.errorMessage).contains("请求内容"))
    XCTAssertNil(service.token)
    XCTAssertEqual(APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").map(\.httpMethod), ["POST"])
  }

  func testPreview303CannotDropFormEvenWhenOnlySlashChanges() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.manualTransfer = URL(string: "https://redirect-tests.local/api/v1/transfer/manual/?background=false")
      $0.status = 303
    }
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    try await assertRefused { _ = try await service.previewManualTransfer(form: makeTransferForm()) }
  }

  func testEmbyPlaybackInfo303CannotDropDeviceProfile() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.embyPlaybackInfo["i1"] = URL(string: "https://emby-tests.local/Items/i1/PlaybackInfo/")
      $0.status = 303
    }
    do {
      _ = try await makeEmbyClient().playbackInfo(itemID: "i1", userID: "user-1")
      XCTFail("不能丢掉播放配置")
    } catch let error as EmbyClientError {
      XCTAssertEqual(error, .untrustedRedirect(.init(reason: .postBodyRequired, writeUnconfirmed: false)))
      XCTAssertFalse(error.localizedDescription.contains(writeWarning))
    }
    XCTAssertEqual(APIRequestRedirectURLProtocol.requests(host: "emby-tests.local").map(\.httpMethod), ["POST"])
  }

  func testRead303StillFollowsPathNormalization() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.statistic = URL(string: "https://redirect-tests.local/api/v1/dashboard/statistic/")
      $0.status = 303
    }
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    let statistic = try await service.fetchStatistic()
    XCTAssertEqual(statistic.movie_count, 3)
    XCTAssertEqual(APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").map(\.httpMethod), ["GET", "GET"])
  }

  func testNormalizedResponseURLDoesNotConsumeTheFirstRedirect() async throws {
    let server = "https://redirect-tests.local"
    let original = try XCTUnwrap(URL(string: server + "/api/v1/media/a%2Bb"))
    let normalized = try XCTUnwrap(URL(string: "https://redirect-tests.local:443/api/v1/media/a%2bb"))
    let destination = try XCTUnwrap(URL(string: server + "/api/v1/media/a%2Bb/"))
    let session = URLSession(configuration: Self.redirectConfiguration())
    defer { session.invalidateAndCancel() }
    let task = session.dataTask(with: original)
    let delegate = RequestRedirectDelegate(
      template: URLRequest(url: original), semantics: .read, boundary: .moviePilot(baseURL: server),
      credentials: { _ in ["Authorization": "Bearer fixture"] })
    func follow(from source: URL, to target: URL) async -> URLRequest? {
      let response = HTTPURLResponse(url: source, statusCode: 307, httpVersion: nil, headerFields: nil)!
      return await withCheckedContinuation { continuation in
        delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: URLRequest(url: target)) {
          continuation.resume(returning: $0)
        }
      }
    }

    let first = await follow(from: normalized, to: destination)
    XCTAssertEqual(first?.url, destination)
    XCTAssertEqual(first?.value(forHTTPHeaderField: "Authorization"), "Bearer fixture")
    XCTAssertNil(delegate.refusal)
    let second = await follow(from: original, to: destination)
    XCTAssertNil(second)
    XCTAssertEqual(delegate.refusal, .redirectLoop)
  }

  func testMutation303WarnsAboutUnknownResultEvenOutsideAPI() async throws {
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    for target in ["https://redirect-tests.local/result?token=private", "https://redirect-elsewhere.local/login"] {
      APIRequestRedirectURLProtocol.reset()
      APIRequestRedirectURLProtocol.setRedirects {
        $0.manualTransfer = URL(string: target)
        $0.status = 303
      }
      do {
        _ = try await service.manualTransfer(form: makeTransferForm(), background: true)
        XCTFail("不能把跳转当作写入成功")
      } catch let error as APIError {
        XCTAssertEqual(
          APIError.failureText(error, fallback: "整理失败，请重试。"),
          "服务器返回了重定向，\(writeWarning)")
      }
      XCTAssertEqual(APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1)
      XCTAssertTrue(APIRequestRedirectURLProtocol.requests(host: "redirect-elsewhere.local").isEmpty)
    }
  }

  func testLoginSlashLoopStopsAfterOneNormalization() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-tests.local/api/v1/login/access-token/")
      $0.secondHopStatus = 302
      $0.secondHopTarget = URL(string: "https://redirect-tests.local/api/v1/login/access-token")
    }
    let sessionRoot = makeService().fixtureManager
    var service: APIService { sessionRoot.current }
    try await assertRefused(requestCount: 2) {
      _ = try await service.fixtureManager.login(username: "user", password: "pass", serverURL: "https://redirect-tests.local")
    }
  }

  func testRecoverySlashLoopWarnsOnceAndStops() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.currentUser = URL(string: "https://redirect-tests.local/api/v1/user/current/")
      $0.secondHopTarget = URL(string: "https://redirect-tests.local/api/v1/user/current")
    }
    let sessionRoot = makeAuthorizedService().fixtureManager
    var service: APIService { sessionRoot.current }
    defer { clearSession(service) }
    service.authenticationRetryDelaysForTesting = [0.05]
    let notifications = NotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .sessionRecoveryBlocked, object: nil, queue: nil
    ) { _ in notifications.increment() }
    defer { NotificationCenter.default.removeObserver(observer) }
    await service.refreshCurrentUserForStartup()
    await service.refreshCurrentUserForStartup()
    try await Task.sleep(for: .milliseconds(180))
    XCTAssertEqual(userCurrentRequestCount(), 4)
    XCTAssertEqual(notifications.count(), 1)
    XCTAssertEqual(service.token, "session-token")
  }

  func testBackgroundReadAfterRejectedCredentialPreservesLoginRedirectGuidance() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-elsewhere.local/login")
    }
    let api = makeAuthorizedService()
    defer { clearSession(api) }
    api.setStoredCredentialsForTesting(username: "redirect-user", password: "password")
    api.fixtureManager.rejectCredential(from: api)
    await api.verifyAccount(.foreground)
    do {
      _ = try await SessionOperation.$isBackground.withValue(true) { try await api.fetchStatistic() }
      XCTFail("换票被反代拒绝后不能发出读取")
    } catch {
      XCTAssertNotNil((error as? APIError)?.configurationFailure)
      XCTAssertEqual(APIError.failureText(error, fallback: "读取失败", prefix: "查询失败，"),
        "查询失败，" + error.localizedDescription)
    }
    do {
      _ = try await SessionOperation.$isBackground.withValue(true) {
        try await api.fetchCollection(collectionId: 7, page: 1, title: "合集")
      }
      XCTFail("换票失败时不能继续读取合集")
    } catch let failure as AuthenticationRecoveryFailure {
      XCTAssertNotNil((failure.underlying as? APIError)?.configurationFailure)
      XCTAssertFalse(failure.canRetryRead)
      XCTAssertEqual(APIError.failureText(failure, fallback: "读取失败", prefix: "查询失败，"),
        "查询失败，" + failure.localizedDescription)
    }
    let paths = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").map { $0.url?.path }
    XCTAssertEqual(paths, ["/api/v1/login/access-token"])
  }

  func testRedirectCannotRestoreRejectedCredentialCookie() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.statistic = URL(string: "https://redirect-tests.local/api/v1/dashboard/statistic/")
      $0.status = 307
      $0.setCookie = "resource_token=rotated; Path=/api/v1; Secure"
    }
    let service = makeAuthorizedService()
    APIRequestRedirectURLProtocol.holdRequestStart()
    let load = Task { try await service.fetchStatistic() }
    for _ in 0..<100 {
      if !APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").isEmpty { break }
      try await Task.sleep(for: .milliseconds(5))
    }
    XCTAssertEqual(APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1)
    service.fixtureManager.rejectCredential(from: service)
    XCTAssertTrue(service.sessionCookies.isEmpty)
    APIRequestRedirectURLProtocol.releaseRequestStart()
    _ = await load.result
    XCTAssertTrue(service.session.ownership.credentialRejected == true)
    XCTAssertTrue(service.sessionCookies.isEmpty, "凭据已拒绝，跳转不能恢复 Cookie")
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.count, 1, "拒绝凭据后不再带旧 token 发下一跳")
  }

  /// 反代在 3xx 上换 Cookie 时，下一跳必须带上新的那个。
  func testRedirectResponseSetCookieIsSentOnTheNextHop() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.statistic = URL(string: "https://redirect-tests.local/api/v1/dashboard/statistic/")
      $0.setCookie = "resource_token=rotated; Path=/api/v1; Secure"
    }
    let service = makeService()
    let user = Token(
      access_token: "session-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true],
      user_id: 31,
      user_name: "redirect-user",
      avatar: nil
    )
    service.replaceSessionForTesting(
      baseURL: "https://redirect-tests.local", token: "session-token", currentUser: user)

    _ = try await service.fetchStatistic()

    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.count, 2)
    XCTAssertEqual(
      requests.last?.value(forHTTPHeaderField: "Cookie"), "resource_token=rotated",
      "3xx 上设置的 Cookie 要出现在下一跳")
  }

  private func imageRedirect(from source: URLRequest) throws -> HTTPURLResponse {
    try XCTUnwrap(HTTPURLResponse(url: XCTUnwrap(source.url), statusCode: 302, httpVersion: nil, headerFields: nil))
  }

  /// MoviePilot Cookie 只留在受保护边界内，离开一次后不再回挂。
  func testProtectedImageRedirectKeepsCookieOnlyUntilLeavingBoundary() throws {
    let tracker = ImageRedirectDelegate(startedProtected: true, baseURL: "https://img.example.com") { _ in
      "c=inside"
    }

    let inside = URLRequest(
      url: try XCTUnwrap(URL(string: "https://img.example.com/api/v1/system/cache/image")))
    XCTAssertEqual(
      try tracker.adjustedRequest(inside, response: imageRedirect(from: inside))?.value(forHTTPHeaderField: "Cookie"),
      "c=inside")

    var outside = URLRequest(url: try XCTUnwrap(URL(string: "https://cdn.example.com/a.jpg")))
    outside.setValue("c=inside", forHTTPHeaderField: "Cookie")
    outside.setValue("Bearer private", forHTTPHeaderField: "Authorization")
    let forwarded = try XCTUnwrap(tracker.adjustedRequest(outside, response: imageRedirect(from: inside)))
    XCTAssertEqual(forwarded.url, outside.url)
    XCTAssertNil(forwarded.value(forHTTPHeaderField: "Cookie"))
    XCTAssertNil(forwarded.value(forHTTPHeaderField: "Authorization"))

    // 离开一次之后再绕回受保护路径，也不再回挂凭据。
    XCTAssertNil(
      try tracker.adjustedRequest(inside, response: imageRedirect(from: outside))?.value(forHTTPHeaderField: "Cookie"),
      "链条离开过受保护边界后，后面的跳转不能再带 Cookie")
  }

  /// 受保护图片可以在同一服务器上升到 https 并保留凭据。从 MoviePilot 服务器发出的降级一律不跟：
  /// 图片代理地址里可能带着 Plex 等媒体服务器的令牌，反代改端口、去前缀或换主机都可能原样带上。
  /// 跳到第三方之后，由第三方发出的降级照常跟随。
  func testProtectedImageNeverDowngradesFromMoviePilotHost() throws {
    let query = "imgurl=http%3A%2F%2Fplex.local%2Fthumb%3FX-Plex-Token%3Dsecret"
    func request(_ string: String) throws -> URLRequest { URLRequest(url: try XCTUnwrap(URL(string: string))) }
    func delegate(_ baseURL: String) -> ImageRedirectDelegate {
      ImageRedirectDelegate(startedProtected: true, baseURL: baseURL, token: "private") { _ in "c=inside" }
    }
    let secure = try request("https://img.example.com/api/v1/system/img/0?" + query)

    // 服务器配置为 http：同一个下载任务先升到 https，再降回 http。
    let insecure = try request("http://img.example.com/api/v1/system/img/0?" + query)
    let chain = delegate("http://img.example.com")
    let upgraded = try XCTUnwrap(chain.adjustedRequest(secure, response: imageRedirect(from: insecure)))
    XCTAssertEqual(upgraded.value(forHTTPHeaderField: "Authorization"), "Bearer private")
    XCTAssertEqual(upgraded.value(forHTTPHeaderField: "Cookie"), "c=inside")
    XCTAssertNil(try chain.adjustedRequest(insecure, response: imageRedirect(from: secure)))

    // 服务器配置为 https：原样降级、改端口、去掉反代前缀、换到别的主机都不跟。
    XCTAssertNil(try delegate("https://img.example.com").adjustedRequest(insecure, response: imageRedirect(from: secure)))
    let ported = try request("https://img.example.com:8443/api/v1/system/img/0?" + query)
    XCTAssertNil(
      try delegate("https://img.example.com:8443").adjustedRequest(
        request("http://img.example.com:8080/api/v1/system/img/0?" + query), response: imageRedirect(from: ported)))
    let prefixed = try request("https://img.example.com/mp/api/v1/system/img/0?" + query)
    XCTAssertNil(
      try delegate("https://img.example.com/mp").adjustedRequest(insecure, response: imageRedirect(from: prefixed)))
    XCTAssertNil(
      try delegate("https://img.example.com").adjustedRequest(
        request("http://cdn.example.com/a.jpg?" + query), response: imageRedirect(from: secure)))

    // 先跳到 https 的第三方，第三方再降级：照常跟随，不带 MoviePilot 凭据。
    let viaCDN = delegate("https://img.example.com")
    let cdn = try request("https://cdn.example.com/a.jpg")
    _ = try XCTUnwrap(viaCDN.adjustedRequest(cdn, response: imageRedirect(from: secure)))
    let plain = try request("http://cdn.example.com/a.jpg")
    let forwarded = try XCTUnwrap(viaCDN.adjustedRequest(plain, response: imageRedirect(from: cdn)))
    XCTAssertEqual(forwarded.url, plain.url)
    XCTAssertNil(forwarded.value(forHTTPHeaderField: "Authorization"))
    XCTAssertNil(forwarded.value(forHTTPHeaderField: "Cookie"))
  }

  /// 受保护图片的选项要挂统一的跳转处理；多次加载拿到的 handler 共用同一个协调器，状态按底层下载任务区分。
  func testProtectedImageOptionsShareTheRedirectCoordinator() throws {
    let service = makeService()
    service.replaceSessionForTesting(
      baseURL: "https://img.example.com", token: "token", currentUser: nil)
    let protected = try XCTUnwrap(URL(string: "https://img.example.com/api/v1/system/img/0"))
    XCTAssertTrue(
      service.imageOptions(for: protected).contains { item in
        if case .redirectHandler = item { return true }
        return false
      })
    let first = try XCTUnwrap(service.imageRedirectHandler(for: protected))
    let second = try XCTUnwrap(service.imageRedirectHandler(for: protected))
    XCTAssertTrue(first.coordinator === second.coordinator)
  }

  /// URLProtocol 的跳转替身不会经过系统的 Cookie 存储，使用仅监听本机的 HTTP 服务。
  func testPublicPosterKeepsThirdPartyCookieAcrossSameSiteRedirect() async throws {
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    let parameters = NWParameters.tcp
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
    let listener = try NWListener(using: parameters)
    defer { listener.cancel() }
    let queue = DispatchQueue(label: "APIRequestRedirectTests.poster")
    let png = APIRequestRedirectURLProtocol.imagePNG
    listener.newConnectionHandler = { connection in
      connection.start(queue: queue)
      Self.servePoster(connection, png: png)
    }
    listener.start(queue: queue)
    try await waitUntil { (listener.port?.rawValue ?? 0) > 0 }
    let port = try XCTUnwrap(listener.port)
    let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(port.rawValue)/poster"))
    let downloader = ImageDownloader(name: UUID().uuidString)
    downloader.downloadTimeout = 5
    let result = try await downloader.downloadImage(with: url, options: service.imageOptions(for: url))
    XCTAssertEqual(result.image.size.width, 1)
  }

  private nonisolated static func servePoster(_ connection: NWConnection, png: Data, pending: Data = Data()) {
    connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { data, _, complete, error in
      guard let data, error == nil else { connection.cancel(); return }
      let header = pending + data
      let request = String(decoding: header, as: UTF8.self).lowercased()
      guard request.contains("\r\n\r\n") else {
        if complete || header.count > 8192 { connection.cancel(); return }
        servePoster(connection, png: png, pending: header)
        return
      }
      let status: String
      var body = Data()
      if request.hasPrefix("get /poster ") {
        status = "302 Found\r\nLocation: /final\r\nSet-Cookie: poster=granted; Path=/"
      } else if request.hasPrefix("get /final "), request.contains("\r\ncookie: poster=granted\r\n"),
        !request.contains("\r\nauthorization:")
      {
        status = "200 OK\r\nContent-Type: image/png"
        body = png
      } else {
        status = "403 Forbidden"
      }
      let response = "HTTP/1.1 \(status)\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
      connection.send(content: Data(response.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }
  }

  func testPluginPosterFollowsHTTPRedirectWithAndWithoutMoviePilotImageCache() async throws {
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    let media = try await service.fetchRecommend(path: "recommend/unknown-plugin")
    let item = try XCTUnwrap(media.first)
    let downloader = ImageDownloader(name: UUID().uuidString)
    downloader.sessionConfiguration = Self.redirectConfiguration()
    for cached in [false, true] {
      APIRequestRedirectURLProtocol.reset()
      service.useImageCache = cached
      let url = try XCTUnwrap(service.getPosterImageUrl(item))
      XCTAssertEqual(service.isProtectedImageURL(url), cached)
      let transport = service.imageDownloader(for: url) ?? downloader
      let result = try await transport.downloadImage(with: url, options: service.imageOptions(for: url))
      XCTAssertEqual(result.image.size.width, 1)
      let final = try XCTUnwrap(APIRequestRedirectURLProtocol.requests(host: "redirect-elsewhere.local").last)
      XCTAssertEqual(final.url?.absoluteString, "http://redirect-elsewhere.local/poster.jpg?sig=a%2Bb%26c")
      XCTAssertNil(final.value(forHTTPHeaderField: "Cookie"))
      XCTAssertNil(final.value(forHTTPHeaderField: "Authorization"))
    }
  }

  private static func redirectConfiguration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [APIRequestRedirectURLProtocol.self]
    configuration.timeoutIntervalForRequest = 1
    configuration.timeoutIntervalForResource = 1
    return configuration
  }

  func testAppUpdateAndCompatibilityRequestsFollowHTTPRedirects() async throws {
    let session = URLSession(configuration: Self.redirectConfiguration())
    defer { session.invalidateAndCancel() }
    let update = await AppUpdateClient.check(using: session)
    let manifest = await CompatibilityManifestClient.fetch(using: session)
    XCTAssertEqual(update, .waitingForIPA)
    XCTAssertEqual(manifest, .document(Data(#"{"tag_name":"v1.2.3","assets":[]}"#.utf8)))
    let followed = APIRequestRedirectURLProtocol.requests(host: "redirect-elsewhere.local")
    XCTAssertEqual(followed.count, 2)
    XCTAssertTrue(followed.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
  }

  /// 同一底层下载任务的多跳共享「已离开边界」，另一个下载任务不受影响；多个 handler 共用同一份历史。
  func testProtectedImageRedirectCoordinatorKeepsStatePerDownloadTask() throws {
    let protected = try XCTUnwrap(URL(string: "https://img.example.com/api/v1/system/img/0"))
    let coordinator = ProtectedImageRedirectCoordinator(baseURL: "https://img.example.com") { _ in
      "c=inside"
    }
    let firstHandler = coordinator.handler()
    let secondHandler = coordinator.handler()
    XCTAssertTrue(firstHandler.coordinator === secondHandler.coordinator)
    let firstTask = NSObject()
    let otherTask = NSObject()

    let toCDN = URLRequest(url: try XCTUnwrap(URL(string: "https://cdn.example.com/a.jpg")))
    let back = URLRequest(url: protected)
    let origin = try imageRedirect(from: back)
    let cdn = try imageRedirect(from: toCDN)
    XCTAssertNil(
      firstHandler.coordinator.adjustedRequest(toCDN, response: origin, downloadTask: firstTask)?
        .value(forHTTPHeaderField: "Cookie"))

    XCTAssertNil(
      firstHandler.coordinator.adjustedRequest(back, response: cdn, downloadTask: firstTask)?
        .value(forHTTPHeaderField: "Cookie"),
      "同一任务离开过受保护边界后，后面的跳转不能再带 Cookie")

    XCTAssertEqual(
      secondHandler.coordinator.adjustedRequest(back, response: origin, downloadTask: otherTask)?
        .value(forHTTPHeaderField: "Cookie"),
      "c=inside",
      "另一个下载任务不继承前一个任务的跳转历史")

    let publicPath = try XCTUnwrap(URL(string: "https://img.example.com/a.jpg"))
    let redirected = try XCTUnwrap(secondHandler.coordinator.adjustedRequest(
      URLRequest(url: publicPath), response: origin, downloadTask: otherTask))
    XCTAssertEqual(redirected.url, publicPath)
    XCTAssertNil(redirected.value(forHTTPHeaderField: "Cookie"))
  }

  /// 经主界面真实的图片下载入口：受保护图片被反代原样降到 http 时，地址里的 Plex 令牌不能明文发出。
  func testProtectedImageDownloadRefusesDowngradeFromMoviePilotHost() async throws {
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    let url = try XCTUnwrap(
      URL(string: "https://redirect-tests.local/api/v1/system/img/0?hop=downgrade&imgurl=http%3A%2F%2Fplex.local%2Fthumb%3FX-Plex-Token%3Dsecret"))
    XCTAssertTrue(service.isProtectedImageURL(url))
    let downloader = try XCTUnwrap(service.imageDownloader(for: url))
    do {
      _ = try await downloader.downloadImage(with: url, options: service.imageOptions(for: url))
      XCTFail("降级跳转不能取到图片")
    } catch {}
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.compactMap { $0.url?.scheme }, ["https"], "令牌不能随 http 那一跳明文发出")
  }

  /// 外层下载句柄会先返回。等两个订阅者都绑定到底层下载后，才允许首个请求返回跳转。
  private func releaseMergedImageRedirect(for service: APIService) async throws {
    defer { APIRequestRedirectURLProtocol.releaseRequestStart() }
    try await waitUntil { service.imageRedirectCoordinator.bindingsForTesting == 2 }
  }

  func testMergedProtectedImageRedirectUsesTheStartingCookieAfterRenewal() async throws {
    let service = makeService(timeout: 5)
    defer { clearSession(service) }
    let base = "https://redirect-tests.local"
    let url = try XCTUnwrap(URL(string: base + "/api/v1/system/img/0?hop=renew"))
    func install(_ value: String) throws {
      let cookie = try XCTUnwrap(HTTPCookie(properties: [
        .domain: "redirect-tests.local", .path: "/api/v1", .name: "resource_token",
        .value: value, .secure: "TRUE",
      ]))
      let user = Token(access_token: value, token_type: "bearer", super_user: FlexibleBool(false),
        permissions: ["discovery": true], user_id: 1, user_name: "redirect-user", avatar: nil)
      service.replaceSessionForTesting(baseURL: base, token: value, currentUser: user, cookies: [cookie])
    }
    try install("original")
    let downloader = try XCTUnwrap(service.imageDownloader(for: url))
    APIRequestRedirectURLProtocol.holdRequestStart()
    defer { APIRequestRedirectURLProtocol.releaseRequestStart() }
    let done = expectation(description: "两次加载共用换票前开始的图片下载")
    done.expectedFulfillmentCount = 2
    let completion = SendableExpectation(done)
    func download() {
      let options = KingfisherParsedOptionsInfo(service.imageOptions(for: url))
      _ = downloader.downloadImage(with: url, options: options) { _ in completion.fulfill() }
    }
    download()
    try await waitUntil { !APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").isEmpty }
    try install("renewed")
    XCTAssertTrue(service.imageDownloader(for: url) === downloader)
    download()
    try await releaseMergedImageRedirect(for: service)
    await fulfillment(of: [done], timeout: 5)
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.map { query(of: $0) }, ["renew", "3"])
    XCTAssertEqual(requests.map { $0.value(forHTTPHeaderField: "Cookie") },
      ["resource_token=original", "resource_token=original"])
    let next = service.imageRequestModifier(for: url)?.modified(for: URLRequest(url: url))
    XCTAssertEqual(next?.value(forHTTPHeaderField: "Cookie"), "resource_token=renewed")
  }

  /// 实际下载器合并同一 URL 的并发加载时，跳转状态仍按底层任务保存：
  /// 初始请求带 Cookie，经 CDN 回到受保护地址的那一跳不能重新挂上 Cookie。
  func testProtectedImageDownloaderAppliesRedirectPolicyAcrossMergedLoads() async throws {
    APIRequestRedirectURLProtocol.holdRequestStart()
    APIRequestRedirectURLProtocol.holdImageCDNDelivery()
    let service = makeService(timeout: 5)
    let cookie = try XCTUnwrap(
      HTTPCookie(properties: [
        .domain: "redirect-tests.local", .path: "/api/v1", .name: "resource_token",
        .value: "cookie-value", .secure: "TRUE",
      ]))
    service.replaceSessionForTesting(
      baseURL: "https://redirect-tests.local", token: "session-token", currentUser: nil,
      cookies: [cookie])
    let url = try XCTUnwrap(URL(string: "https://redirect-tests.local/api/v1/system/img/0"))
    let downloader = try XCTUnwrap(service.imageDownloader(for: url))
    // 两个调用分别取 options，得到两个 handler；它们必须共用同一份按下载任务保存的历史。
    let firstOptions = KingfisherParsedOptionsInfo(service.imageOptions(for: url))
    let secondOptions = KingfisherParsedOptionsInfo(service.imageOptions(for: url))
    let firstDone = expectation(description: "第一次图片加载完成")
    let secondDone = expectation(description: "第二次图片加载完成")
    let firstFulfillment = SendableExpectation(firstDone)
    let secondFulfillment = SendableExpectation(secondDone)

    let firstTask = downloader.downloadImage(with: url, options: firstOptions) { _ in
      firstFulfillment.fulfill()
    }
    _ = downloader.downloadImage(with: url, options: secondOptions) { _ in
      secondFulfillment.fulfill()
    }
    try await releaseMergedImageRedirect(for: service)
    for _ in 0..<500 {
      if !APIRequestRedirectURLProtocol.requests(host: "cdn-redirect-tests.local").isEmpty {
        break
      }
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertEqual(
      APIRequestRedirectURLProtocol.requests(host: "cdn-redirect-tests.local").count, 1,
      "首跳完成后应已发出 CDN 请求")
    // 首跳后取消一个订阅者；剩下的回调接手后面的跳转，已离开边界的历史不能丢。
    firstTask.cancel()
    APIRequestRedirectURLProtocol.releaseImageCDNResponse()
    await fulfillment(of: [firstDone, secondDone], timeout: 5)

    let protectedRequests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    let initial = protectedRequests.filter { $0.url?.query == nil }
    let final = protectedRequests.filter { query(of: $0) == "3" }
    let cdnRequests = APIRequestRedirectURLProtocol.requests(host: "cdn-redirect-tests.local")
    XCTAssertEqual(initial.count, 1, "同一 URL 的两次加载应合并成一个下载任务")
    XCTAssertEqual(
      initial.first?.value(forHTTPHeaderField: "Cookie"), "resource_token=cookie-value")
    XCTAssertEqual(cdnRequests.count, 1)
    XCTAssertNil(
      cdnRequests.first?.value(forHTTPHeaderField: "Cookie"),
      "离开受保护边界的那一跳不能把 Cookie 发给 CDN")
    XCTAssertEqual(final.count, 1)
    XCTAssertNil(
      final.first?.value(forHTTPHeaderField: "Cookie"),
      "离开过受保护边界后回到受保护地址不能再挂 Cookie")
  }

  /// 首跳的 handler 所属回调在链条中途取消后，下一跳换另一个回调的 handler；
  /// 状态按底层任务共享，所以回到受保护地址时仍记得已经离开过边界。
  func testProtectedImageRedirectStateSurvivesCallbackHandoff() async throws {
    APIRequestRedirectURLProtocol.holdRequestStart()
    APIRequestRedirectURLProtocol.holdImageCDNDelivery()
    let service = makeService(timeout: 5)
    let cookie = try XCTUnwrap(
      HTTPCookie(properties: [
        .domain: "redirect-tests.local", .path: "/api/v1", .name: "resource_token",
        .value: "cookie-value", .secure: "TRUE",
      ]))
    service.replaceSessionForTesting(
      baseURL: "https://redirect-tests.local", token: "session-token", currentUser: nil,
      cookies: [cookie])
    let url = try XCTUnwrap(URL(string: "https://redirect-tests.local/api/v1/system/img/0"))
    let downloader = try XCTUnwrap(service.imageDownloader(for: url))
    let recorder = RedirectHandlerCallRecorder()
    let firstInner = try XCTUnwrap(service.imageRedirectHandler(for: url))
    let secondInner = try XCTUnwrap(service.imageRedirectHandler(for: url))
    let firstOptions = KingfisherParsedOptionsInfo(
      service.imageOptions(for: url) + [
        .redirectHandler(
          RecordingImageRedirectHandler(name: "first", inner: firstInner, recorder: recorder))
      ])
    let secondOptions = KingfisherParsedOptionsInfo(
      service.imageOptions(for: url) + [
        .redirectHandler(
          RecordingImageRedirectHandler(name: "second", inner: secondInner, recorder: recorder))
      ])
    let firstDone = expectation(description: "被取消的回调完成")
    let secondDone = expectation(description: "接手的回调完成")
    let firstFulfillment = SendableExpectation(firstDone)
    let secondFulfillment = SendableExpectation(secondDone)

    let firstTask = downloader.downloadImage(with: url, options: firstOptions) { _ in
      firstFulfillment.fulfill()
    }
    let secondTask = downloader.downloadImage(with: url, options: secondOptions) { _ in
      secondFulfillment.fulfill()
    }
    try await releaseMergedImageRedirect(for: service)
    for _ in 0..<500 {
      if !APIRequestRedirectURLProtocol.requests(host: "cdn-redirect-tests.local").isEmpty {
        break
      }
      try await Task.sleep(for: .milliseconds(10))
    }
    let firstHopHandler = try XCTUnwrap(recorder.names.last, "首跳应已交给一个回调的 handler")
    if firstHopHandler == "first" {
      firstTask.cancel()
    } else {
      secondTask.cancel()
    }
    APIRequestRedirectURLProtocol.releaseImageCDNResponse()
    await fulfillment(of: [firstDone, secondDone], timeout: 5)

    let handledNames = recorder.names
    XCTAssertEqual(handledNames.count, 2)
    XCTAssertNotEqual(handledNames[0], handledNames[1], "第二跳必须由另一个回调的 handler 接手")
    let final = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
      .filter { query(of: $0) == "3" }
    XCTAssertEqual(final.count, 1)
    XCTAssertNil(
      final.first?.value(forHTTPHeaderField: "Cookie"),
      "换了 handler 也不能重新挂上离开边界前的 Cookie")
  }

  func testSameBoundaryRedirectReattachesSessionCredentials() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.statistic = URL(string: "https://redirect-tests.local/api/v1/dashboard/statistic/")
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

  func testCrossHostDowngradeNeverSuggestsAnHTTPAddress() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "http://redirect-elsewhere.local/login?unwanted=value")
    }
    let service = makeService()
    let model = LoginViewModel(manager: service.fixtureManager)
    model.serverURL = "https://redirect-tests.local"
    model.username = "user"
    model.password = "pass"
    let loggedIn = await model.login()
    XCTAssertFalse(loggedIn)
    XCTAssertEqual(model.errorMessage, "登录失败: 服务器要求跳转到其他 HTTP 地址，已拒绝。请核对服务器地址，优先使用 HTTPS。")
    XCTAssertTrue(APIRequestRedirectURLProtocol.requests(host: "redirect-elsewhere.local").isEmpty)
  }

  private func assertRefused(
    requestCount: Int = 1, file: StaticString = #filePath, line: UInt = #line,
    _ action: () async throws -> Void
  ) async throws {
    do {
      try await action()
      XCTFail("应拒绝跳转", file: file, line: line)
    } catch APIError.untrustedRedirect {}
    XCTAssertEqual(
      APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, requestCount, file: file, line: line)
  }

  func testReadCannotStartSubscriptionSearch() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.statistic = URL(string: "https://redirect-tests.local/api/v1/subscribe/search/7?hop=2")
    }
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    try await assertRefused { _ = try await service.fetchStatistic() }
  }

  func testSingleSearchCannotRedirectToAllSubscriptions() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.status = 303
      $0.subscriptionMaintenance = URL(string: "https://redirect-tests.local/api/v1/subscribe/search")
    }
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.3")
    try await assertRefused { _ = try await service.searchSubscription(id: 7) }
  }

  func testTrialSearchRejects303BackToGETCompatibilityRoute() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.status = 303
      $0.subscriptionMaintenance = URL(string: "https://redirect-tests.local/api/v1/subscribe/search/7?hop=2")
    }
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    try await assertRefused { _ = try await service.searchEpisodeTrialSubscription(id: 7) }
    XCTAssertEqual(APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").first?.httpMethod, "POST")
  }

  func testReadCannotReplaceRemoveOrAppendDownloadClient() async throws {
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    for suffix in ["?name=B", "", "?name=A&name=B"] {
      APIRequestRedirectURLProtocol.reset()
      APIRequestRedirectURLProtocol.setRedirects {
        $0.downloadList = URL(string: "https://redirect-tests.local/api/v1/download\(suffix)")
      }
      try await assertRefused { _ = try await service.fetchDownloading(clientName: "A") }
    }
  }

  func testReadPreservesEncodedQueryDuringNormalization() async throws {
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    APIRequestRedirectURLProtocol.setRedirects {
      $0.downloadList = URL(string: "https://redirect-tests.local/api/v1/download?name=A%2BB%26C")
    }
    _ = try await service.fetchDownloading(clientName: "A+B&C")
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.count, 2)
    XCTAssertEqual(requests.last.flatMap { query(of: $0, name: "name") }, "A+B&C")
  }

  func testDownloadRedirectCannotReverseTheActionOrChangeTheClient() async throws {
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    for (status, path) in [(303, "start/abc"), (307, "stop/abc"), (308, "stop/def")] {
      APIRequestRedirectURLProtocol.reset()
      APIRequestRedirectURLProtocol.setRedirects {
        $0.status = status
        $0.downloadControl = URL(string: "https://redirect-tests.local/api/v1/download/\(path)?name=other&hop=2")
      }
      do {
        _ = try await service.stopDownload(clientName: "qb", hash: "abc")
        XCTFail("不能重发到其他动作、下载器或任务")
      } catch let error as APIError {
        XCTAssertEqual(error.configurationFailure, status == 303 ? .unsafeReplay : .endpointChanged)
        XCTAssertTrue(error.localizedDescription.contains(writeWarning))
        XCTAssertFalse(error.localizedDescription.contains("重试"))
      }
      XCTAssertEqual(APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1)
    }
  }

  // MARK: - Emby 通道

  func testEmbyProgressRedirectDistinguishesReadingUserDataFromWritingIt() async throws {
    let client = makeEmbyClient()
    for write in [false, true] {
      APIRequestRedirectURLProtocol.reset()
      APIRequestRedirectURLProtocol.setRedirects { $0.finalStatus = 303 }
      do {
        try await EmbyServerConnection.perform(.saveProgress, on: "家里") {
          if write {
            try await client.updateUserData(userID: "u1", itemID: "i1", userData: [:])
          } else {
            _ = try await client.item(id: "i1", userID: "u1")
          }
        }
        XCTFail("不能把无目标的 303 当成读写成功")
      } catch let error as MediaServerError {
        XCTAssertEqual(error.reason, .untrustedRedirect(.init(reason: .unknown, writeUnconfirmed: write)))
        XCTAssertEqual(error.operation, .saveProgress)
        XCTAssertFalse(error.reason.isServerWide)
        XCTAssertEqual(error.localizedDescription.contains(writeWarning), write)
        XCTAssertEqual(error.localizedDescription.contains("保存观看进度失败"), !write)
      }
      let requests = APIRequestRedirectURLProtocol.requests(host: "emby-tests.local")
      XCTAssertEqual(requests.map(\.httpMethod), [write ? "POST" : "GET"])
    }
  }

  func testEmbyScanRedirectPreservesReasonWithoutLeakingTargetOrReplaying() async throws {
    let client = makeEmbyClient()
    APIRequestRedirectURLProtocol.setRedirects {
      $0.status = 307
      $0.embyRedirect = URL(string: "https://emby-elsewhere.local/signed-path?api_key=secret-token")
    }
    do {
      try await EmbyServerConnection.perform(.refreshLibrary, on: "家里") {
        try await client.refreshAllLibraries()
      }
      XCTFail("不能把越界跳转当作扫描已受理")
    } catch let error as MediaServerError {
      XCTAssertEqual(error.reason, .untrustedRedirect(.init(reason: .mediaServerChanged, writeUnconfirmed: true)))
      let message = PlaybackError.message(for: error)
      XCTAssertTrue(message.contains("刷新媒体库"))
      XCTAssertTrue(message.contains(writeWarning))
      XCTAssertFalse(message.contains("刷新媒体库失败"))
      XCTAssertFalse(message.contains("重试"))
      XCTAssertFalse(error.reason.isServerWide)
      for secret in ["emby-key", "emby-elsewhere.local", "emby-tests.local", "signed-path", "secret-token"] {
        XCTAssertFalse(message.contains(secret))
        XCTAssertFalse(String(describing: error).contains(secret))
      }
    }
    let requests = APIRequestRedirectURLProtocol.requests(host: "emby-tests.local")
    XCTAssertEqual(requests.map { $0.url?.path }, ["/Library/Refresh"])
    XCTAssertTrue(APIRequestRedirectURLProtocol.requests(host: "emby-elsewhere.local").isEmpty)
  }

  func testEmbyReportRedirectKeepsOriginalReasonAndUnconfirmedWrite() async throws {
    let client = makeEmbyClient()
    let cases: [(Int, String, RedirectRefusal)] = [
      (303, "result", .unsafeReplay), (307, "Sessions/Playing/Progress", .endpointChanged),
      (308, "Sessions/Playing/Stopped", .redirectLoop),
    ]
    for (status, path, reason) in cases {
      APIRequestRedirectURLProtocol.reset()
      APIRequestRedirectURLProtocol.setRedirects {
        $0.status = status
        $0.embyRedirect = URL(string: "https://emby-tests.local/\(path)")
      }
      do {
        try await client.report(.stopped, body: [:])
        XCTFail("播放停止上报不能重放")
      } catch let error as EmbyClientError {
        let failure = RedirectFailure(reason: reason, writeUnconfirmed: true)
        XCTAssertEqual(error, .untrustedRedirect(failure))
        XCTAssertEqual(error.reason, .untrustedRedirect(failure))
        XCTAssertTrue(error.localizedDescription.contains(writeWarning))
        XCTAssertTrue(error.reason.text.contains(writeWarning))
      }
      let requests = APIRequestRedirectURLProtocol.requests(host: "emby-tests.local")
      XCTAssertEqual(requests.map { $0.url?.path }, ["/Sessions/Playing/Stopped"])
    }
  }

  func testEmbyPlaybackInfoFollowsSameOriginRedirectAndKeepsPostAndKey() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.embyPlaybackInfo["i1"] =
        URL(string: "https://emby-tests.local/Items/i1/PlaybackInfo/")
    }
    let client = makeEmbyClient()

    let info = try await client.playbackInfo(itemID: "i1", userID: "user-1")

    XCTAssertEqual(info.mediaSources.map(\.id), ["emby-source"])
    let requests = APIRequestRedirectURLProtocol.requests(host: "emby-tests.local")
    XCTAssertEqual(requests.count, 2)
    let followed = try XCTUnwrap(requests.last)
    XCTAssertEqual(followed.httpMethod, "POST")
    XCTAssertEqual(query(of: followed, name: "UserId"), "user-1")
    XCTAssertEqual(followed.url?.query, requests.first?.url?.query)
    XCTAssertEqual(followed.value(forHTTPHeaderField: "X-Emby-Token"), "emby-key")
    XCTAssertEqual(
      followed.value(forHTTPHeaderField: "X-Emby-Authorization")?.contains("Token=\"emby-key\""),
      true)
  }

  func testPlaybackInfoCannotDropUserOrChangePlaybackOptions() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.embyPlaybackInfo["i1"] = URL(string: "https://emby-tests.local/Items/i1/PlaybackInfo/?IsPlayback=true")
    }
    do {
      _ = try await makeEmbyClient().playbackInfo(itemID: "i1", userID: "user-1")
      XCTFail("不能接受丢失用户和播放选项的跳转")
    } catch EmbyClientError.untrustedRedirect {}
    XCTAssertEqual(APIRequestRedirectURLProtocol.requests(host: "emby-tests.local").count, 1)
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
      let failure = RedirectFailure(reason: .mediaServerChanged, writeUnconfirmed: false)
      XCTAssertEqual(error, .untrustedRedirect(failure))
      XCTAssertEqual(error.reason, .untrustedRedirect(failure))
      XCTAssertFalse(error.localizedDescription.contains(writeWarning))
    }
    XCTAssertTrue(
      APIRequestRedirectURLProtocol.requests(host: "emby-elsewhere.local").isEmpty,
      "越界跳转不能把 Emby 密钥发给别的主机")
  }

  func testEmbyRedirectOutsideConfiguredPrefixIsRefused() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.embyPlaybackInfo["i3"] = URL(
        string: "https://emby-tests.local/other/Items/i3/PlaybackInfo?hop=2")
    }
    let client = makeEmbyClient(
      baseURL: URL(string: "https://emby-tests.local/emby")!)

    do {
      _ = try await client.playbackInfo(itemID: "i3", userID: "user-1")
      XCTFail("同源但离开配置前缀的跳转不应被跟随")
    } catch let error as EmbyClientError {
      XCTAssertEqual(error, .untrustedRedirect(.init(reason: .mediaServerPrefixChanged, writeUnconfirmed: false)))
      XCTAssertTrue(error.localizedDescription.contains("反向代理前缀"))
    }
    let requests = APIRequestRedirectURLProtocol.requests(host: "emby-tests.local")
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(requests.first?.url?.path, "/emby/Items/i3/PlaybackInfo")
  }

  func testEmbyRedirectInsideConfiguredPrefixKeepsPostAndKey() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.embyPlaybackInfo["i4"] = URL(
        string: "https://emby-tests.local/emby/Items/i4/PlaybackInfo/")
    }
    let client = makeEmbyClient(
      baseURL: URL(string: "https://emby-tests.local/emby")!)

    let info = try await client.playbackInfo(itemID: "i4", userID: "user-1")

    XCTAssertEqual(info.mediaSources.map(\.id), ["emby-source"])
    let requests = APIRequestRedirectURLProtocol.requests(host: "emby-tests.local")
    XCTAssertEqual(requests.count, 2)
    let followed = try XCTUnwrap(requests.last)
    XCTAssertEqual(followed.httpMethod, "POST")
    XCTAssertEqual(query(of: followed, name: "UserId"), "user-1")
    XCTAssertEqual(followed.url?.query, requests.first?.url?.query)
    XCTAssertEqual(followed.value(forHTTPHeaderField: "X-Emby-Token"), "emby-key")
    XCTAssertEqual(followed.url?.path, "/emby/Items/i4/PlaybackInfo")
  }

  /// 同一端点降到 http 会明文发送 Emby 密钥：拒绝，且不在提示里给出目标地址。
  func testEmbyRefusesHTTPSRedirectToHTTPWithoutSendingKey() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.embyPlaybackInfo["i5"] = URL(string: "http://emby-tests.local/Items/i5/PlaybackInfo/")
    }
    do {
      _ = try await makeEmbyClient().playbackInfo(itemID: "i5", userID: "user-1")
      XCTFail("降级跳转不能跟随")
    } catch let error as EmbyClientError {
      XCTAssertEqual(error, .untrustedRedirect(.init(reason: .mediaServerDowngrade, writeUnconfirmed: false)))
      XCTAssertFalse(error.localizedDescription.contains("emby-tests.local"))
    }
    let requests = APIRequestRedirectURLProtocol.requests(host: "emby-tests.local")
    XCTAssertEqual(requests.compactMap { $0.url?.scheme }, ["https"], "Emby 密钥不能明文发出第二跳")
  }

  // MARK: - 自动会话恢复

  func testStartupRedirectWithoutLocationStopsAutomaticRecovery() async throws {
    APIRequestRedirectURLProtocol.setRedirects { $0.currentUserStatus = 303 }
    let sessionRoot = makeAuthorizedService().fixtureManager
    var service: APIService { sessionRoot.current }
    defer { clearSession(service) }
    service.authenticationRetryDelaysForTesting = [0.05]
    let notifications = NotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .sessionRecoveryBlocked, object: nil, queue: nil
    ) { _ in notifications.increment() }
    defer { NotificationCenter.default.removeObserver(observer) }

    await service.refreshCurrentUserForStartup()
    await service.refreshCurrentUserForStartup()
    try await Task.sleep(for: .milliseconds(180))

    XCTAssertEqual(notifications.count(), 1)
    XCTAssertEqual(userCurrentRequestCount(), 2)
    XCTAssertEqual(service.token, "session-token")
  }

  func testStartupRecoveryRedirectRefusalStopsRetryAndWarns() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.currentUser = URL(string: "https://redirect-tests.local/login")
    }
    let sessionRoot = makeService().fixtureManager
    var service: APIService { sessionRoot.current }
    service.authenticationRetryDelaysForTesting = [0.2, 0.2, 0.2, 0.2, 0.2]
    service.replaceSessionForTesting(
      baseURL: "https://redirect-tests.local",
      token: "session-token",
      currentUser: makeToken()
    )
    defer {
      service.replaceSessionForTesting(
        baseURL: "https://redirect-tests.local", token: nil, currentUser: nil)
    }

    let notifications = NotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .sessionRecoveryBlocked,
      object: nil,
      queue: nil
    ) { _ in
      notifications.increment()
    }
    defer { NotificationCenter.default.removeObserver(observer) }
    let notificationManager = NotificationManager(manager: sessionRoot)

    await service.refreshCurrentUserForStartup()

    XCTAssertEqual(service.token, "session-token")
    XCTAssertEqual(service.currentUser?.user_id, 1)
    XCTAssertNil(service.fixtureManager.loginDraft)
    try await waitUntil { notifications.count() == 1 }
    try await waitUntil { notificationManager.isShowing }
    XCTAssertEqual(
      notificationManager.message,
      "服务器要求跳转，登录验证已暂停。请在设置中核对服务器地址。如需修改地址，请添加账号。修好后下次操作时会自动重试。")
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(userCurrentRequestCount(), 1, "跳转拒绝后不应安排自动重试")

    APIRequestRedirectURLProtocol.setRedirects { $0.currentUser = nil }
    await service.refreshCurrentUserForStartup()
    XCTAssertEqual(service.currentUser?.user_name, "recovered-user")
    XCTAssertNil(service.fixtureManager.loginDraft)
  }

  func testScheduledRecoveryStopsAfterRedirectRefusal() async throws {
    APIRequestRedirectURLProtocol.setRedirects { $0.currentUserStatus = 500 }
    let sessionRoot = makeService().fixtureManager
    var service: APIService { sessionRoot.current }
    service.authenticationRetryDelaysForTesting = [0.2, 0.2, 0.2, 0.2, 0.2]
    service.replaceSessionForTesting(
      baseURL: "https://redirect-tests.local",
      token: "session-token",
      currentUser: makeToken()
    )
    defer {
      service.replaceSessionForTesting(
        baseURL: "https://redirect-tests.local", token: nil, currentUser: nil)
    }

    let notifications = NotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .sessionRecoveryBlocked,
      object: nil,
      queue: nil
    ) { _ in
      notifications.increment()
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    await service.refreshCurrentUserForStartup()
    XCTAssertEqual(userCurrentRequestCount(), 1)

    APIRequestRedirectURLProtocol.setRedirects {
      $0.currentUserStatus = nil
      $0.currentUser = URL(string: "https://redirect-tests.local/login")
    }

    try await waitUntil(timeout: 4) { notifications.count() == 1 }
    XCTAssertEqual(userCurrentRequestCount(), 2)
    try await Task.sleep(for: .milliseconds(600))
    XCTAssertEqual(userCurrentRequestCount(), 2, "重试循环遇到跳转拒绝后要停止")
    XCTAssertEqual(service.token, "session-token")
    XCTAssertEqual(service.currentUser?.user_id, 1)
  }

  func testForegroundRefusalAllowsNextForegroundProbeWithoutRepeatingWarning() async throws {
    let sessionRoot = makeAuthorizedService().fixtureManager
    var service: APIService { sessionRoot.current }
    defer { clearSession(service) }
    let notices = NotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .sessionRecoveryBlocked, object: nil, queue: nil
    ) { _ in notices.increment() }
    defer { NotificationCenter.default.removeObserver(observer) }
    APIRequestRedirectURLProtocol.setRedirects { $0.currentUser = URL(string: "https://redirect-tests.local/login") }
    XCTAssertTrue(service.session.canMaintainAccount)
    await service.refreshCurrentUserForStartup()
    XCTAssertEqual(notices.count(), 1)
    XCTAssertTrue(service.session.canMaintainAccount, "跳转被拒不能撤销原凭据已核实的归属")
    await service.verifyAccount(.foreground)
    XCTAssertTrue(service.session.canMaintainAccount)
    _ = try await service.fetchStatistic()
    XCTAssertEqual(userCurrentRequestCount(), 2)
    APIRequestRedirectURLProtocol.setRedirects { $0.currentUser = nil }
    _ = try await service.fixtureManager.login(username: "user", password: "pass")
    service.validateTokenSilently()
    try await waitUntil { self.userCurrentRequestCount() >= 3 }
    XCTAssertEqual(userCurrentRequestCount(), 3)
    XCTAssertEqual(notices.count(), 1)
  }

  func testRecoveryRefusalCancelsExistingRetryAndIgnoresLaterTransientFailures() async throws {
    let sessionRoot = makeAuthorizedService().fixtureManager
    var service: APIService { sessionRoot.current }
    defer { clearSession(service) }
    service.authenticationRetryDelaysForTesting = [1.5]
    APIRequestRedirectURLProtocol.setRedirects { $0.currentUserStatus = 500 }
    await service.refreshCurrentUserForStartup()
    XCTAssertEqual(userCurrentRequestCount(), 1)
    APIRequestRedirectURLProtocol.setRedirects { $0.currentUser = URL(string: "https://redirect-tests.local/login") }
    await service.refreshCurrentUserForStartup()
    APIRequestRedirectURLProtocol.setRedirects { $0.currentUser = nil }
    await service.refreshCurrentUserForStartup()
    try await Task.sleep(for: .milliseconds(1700))
    XCTAssertEqual(userCurrentRequestCount(), 3, "阻止期间不应有定时重试")
    APIRequestRedirectURLProtocol.setRedirects { $0.currentUserStatus = nil }
    await service.refreshCurrentUserForStartup()
    XCTAssertEqual(service.currentUser?.user_name, "recovered-user")
    service.authenticationRetryDelaysForTesting = [0.05]
    APIRequestRedirectURLProtocol.setRedirects { $0.currentUserStatus = 500 }
    await service.refreshCurrentUserForStartup()
    APIRequestRedirectURLProtocol.setRedirects { $0.currentUserStatus = nil }
    try await waitUntil { self.userCurrentRequestCount() >= 6 }
  }

  // MARK: - 辅助

  private func makeService(timeout: TimeInterval = 1) -> APIService {
    let snapshot = APIServicePersistenceSnapshot.capture()
    APIServicePersistenceSnapshot.clearForTesting()
    persistence = snapshot
    return APIService.isolatedTestingInstance { configuration in
      // 被拒绝的跳转在 URLProtocol 替身里不会立即结束，会一直等到超时；真实网络下系统立即把
      // 3xx 交给 delegate（本机实测 0.008 秒）。默认压到 1 秒，资源超时同时压住登录请求自带的 10 秒；
      // 需要人为停住请求的图片合并用例传入更长的超时。
      configuration.timeoutIntervalForRequest = timeout
      configuration.timeoutIntervalForResource = timeout
      return APIService.testingManager(configuration: configuration).current
    }
  }

  /// 已登录会话，供需要真实入口的用例使用；用完必须 `clearSession`，避免影响其它用例。
  private func makeAuthorizedService(timeout: TimeInterval = 1) -> APIService {
    let service = makeService(timeout: timeout)
    service.replaceSessionForTesting(
      baseURL: "https://redirect-tests.local",
      token: "session-token",
      currentUser: makeToken()
    )
    return service
  }

  private func clearSession(_ service: APIService) {
    service.replaceSessionForTesting(
      baseURL: "https://redirect-tests.local", token: nil, currentUser: nil)
  }

  private func query(of request: URLRequest, name: String = "hop") -> String? {
    guard let url = request.url else { return nil }
    return URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
      .first(where: { $0.name == name })?.value
  }

  private func userCurrentRequestCount() -> Int {
    APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
      .filter { $0.url?.path == "/api/v1/user/current" }
      .count
  }

  private func makeTransferForm() -> ReorganizeForm {
    ReorganizeForm(
      fileitem: nil,
      logid: 1,
      target_storage: "local",
      transfer_type: "copy",
      target_path: "/library",
      min_filesize: 0,
      scrape: false,
      from_history: true,
      type_name: "电视剧"
    )
  }

  private func makeToken(
    userName: String = "redirect-user", permissions: [String: Bool] = ["discovery": true]
  ) -> Token {
    Token(
      access_token: "session-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: permissions,
      user_id: 1,
      user_name: userName,
      avatar: nil
    )
  }

  private func makeEmbyClient(
    baseURL: URL = URL(string: "https://emby-tests.local")!
  ) -> EmbyClient {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [APIRequestRedirectURLProtocol.self]
    // 同上：被拒绝的跳转在替身里要等超时，压到 1 秒。
    configuration.timeoutIntervalForRequest = 1
    configuration.timeoutIntervalForResource = 1
    return EmbyClient(
      baseURL: baseURL,
      apiKey: "emby-key",
      deviceID: "device-1",
      session: URLSession(configuration: configuration)
    )
  }

  private func waitUntil(
    timeout: TimeInterval = 3, _ condition: @escaping @MainActor () -> Bool
  ) async throws {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
      if condition() { return }
      try await Task.sleep(nanoseconds: 10_000_000)
    }
    XCTAssertTrue(condition(), "等待超时")
  }
}

private final class APIRequestRedirectURLProtocol: URLProtocol {
  struct Redirects {
    var login: URL?
    var statistic: URL?
    var streamInfo: URL?
    var searchStream: URL?
    var subtitle: URL?
    var manualTransfer: URL?
    var currentUser: URL?
    var currentUserStatus: Int?
    var finalStatus: Int?
    var holdFinalBody = false
    var embyRedirect: URL?
    var embyPlaybackInfo: [String: URL] = [:]
    /// GET 上带副作用的端点：暂停/继续下载、跑整理服务、v2 的订阅搜索与重置。
    var downloadList: URL?
    var downloadControl: URL?
    var runscheduler: URL?
    var subscriptionMaintenance: URL?
    var status = 302
    var setCookie: String?
    var secondHopStatus: Int?
    var secondHopTarget: URL?
  }

  private static let lock = NSLock()
  nonisolated(unsafe) private static var recorded: [URLRequest] = []
  nonisolated(unsafe) private static var redirects = Redirects()
  nonisolated(unsafe) private static var requestStartGate: DispatchSemaphore?
  nonisolated(unsafe) private static var imageCDNResponseGate: DispatchSemaphore?

  private static let tokenJSON =
    #"{"access_token":"token-after-redirect","token_type":"bearer","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true},"user_id":1,"user_name":"redirect-user","avatar":null}"#
  private static let playbackInfoJSON =
    #"{"MediaSources":[{"Id":"emby-source","Protocol":"File","Container":"mkv","SupportsDirectPlay":true}],"PlaySessionId":"play-session"}"#
  private static let currentUserJSON =
    #"{"id":1,"name":"recovered-user","is_superuser":false,"avatar":null,"permissions":{"discovery":true}}"#
  fileprivate static let imagePNG = Data(
    base64Encoded:
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
  )!

  static func reset() {
    lock.lock()
    recorded = []
    redirects = Redirects()
    let gate = requestStartGate
    requestStartGate = nil
    let cdnGate = imageCDNResponseGate
    imageCDNResponseGate = nil
    lock.unlock()
    gate?.signal()
    cdnGate?.signal()
  }

  /// 在送回跳转前挂起首个请求，供测试撤销凭据或合并相同 URL 的图片加载。
  static func holdRequestStart() {
    lock.lock()
    requestStartGate = DispatchSemaphore(value: 0)
    lock.unlock()
  }

  static func releaseRequestStart() {
    lock.lock()
    let gate = requestStartGate
    requestStartGate = nil
    lock.unlock()
    gate?.signal()
  }

  private static func waitForRequestStart() {
    lock.lock()
    let gate = requestStartGate
    lock.unlock()
    _ = gate?.wait(timeout: .now() + 5)
  }

  /// 首跳的 CDN 请求到达后停住，等测试取消一个订阅者再放行回到受保护地址的那一跳。
  static func holdImageCDNDelivery() {
    lock.lock()
    imageCDNResponseGate = DispatchSemaphore(value: 0)
    lock.unlock()
  }

  static func releaseImageCDNResponse() {
    lock.lock()
    let gate = imageCDNResponseGate
    imageCDNResponseGate = nil
    lock.unlock()
    gate?.signal()
  }

  private static func waitForImageCDNResponse() {
    lock.lock()
    let gate = imageCDNResponseGate
    lock.unlock()
    _ = gate?.wait(timeout: .now() + 5)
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
    [
      "redirect-tests.local", "redirect-elsewhere.local", "cdn-redirect-tests.local", "192.0.2.10",
      "emby-tests.local", "emby-elsewhere.local", "api.github.com", "raw.githubusercontent.com",
    ]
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
    if let status = redirects.finalStatus {
      respond(statusCode: status, contentType: "application/json", data: Data(), holdBody: redirects.holdFinalBody)
      return
    }

    switch url.host {
    case "redirect-tests.local":
      switch url.path {
      case "/api/v1/login/access-token", "/mp/api/v1/login/access-token":
        if url.hasDirectoryPath, let target = redirects.secondHopTarget {
          redirect(to: target, status: redirects.secondHopStatus)
        } else if !url.hasDirectoryPath, let target = redirects.login, target != url {
          redirect(to: target)
        } else {
          respond(statusCode: 200, contentType: "application/json", data: Data(Self.tokenJSON.utf8))
        }
      case "/api/v1/download":
        if url.hasDirectoryPath, let target = redirects.downloadList {
          redirect(to: target)
        } else {
          respond(statusCode: 200, contentType: "application/json", data: Data("[]".utf8))
        }
      case "/api/v1/dashboard/statistic":
        let body = #"{"movie_count":3,"tv_count":4}"#
        if url.hasDirectoryPath {
          respond(statusCode: 200, contentType: "application/json", data: Data(body.utf8))
        } else if let target = redirects.statistic, target != url {
          Self.waitForRequestStart()
          redirect(to: target)
        } else {
          respond(statusCode: 200, contentType: "application/json", data: Data(body.utf8))
        }
      case "/api/v1/mediaserver/stream-info":
        if let target = redirects.streamInfo, target != url {
          redirect(to: target)
        } else {
          respond(statusCode: 200, contentType: "application/json", data: Data(#"{"play_session_id":"42"}"#.utf8))
        }
      case "/api/v1/mediaserver/stream-subtitle":
        if let target = redirects.subtitle, target != url {
          redirect(to: target)
        } else {
          respond(statusCode: 200, contentType: "text/plain", data: Data("字幕".utf8))
        }
      case "/api/v1/search/title/stream":
        if let target = redirects.searchStream {
          redirect(to: target)
        } else {
          respond(statusCode: 200, contentType: "text/event-stream", data: Data())
        }
      case "/api/v1/transfer/manual", "/mp/api/v1/transfer/manual":
        if url.hasDirectoryPath, let status = redirects.secondHopStatus, let target = redirects.secondHopTarget {
          redirect(to: target, status: status)
        } else if url.hasDirectoryPath || query(url, "hop") == "2" {
          respond(
            statusCode: 200, contentType: "application/json",
            data: Data(#"{"success":true}"#.utf8))
        } else if let target = redirects.manualTransfer {
          redirect(to: target)
        } else {
          respond(
            statusCode: 200, contentType: "application/json",
            data: Data(#"{"success":true}"#.utf8))
        }
      case let path where path.hasPrefix("/api/v1/download/start/")
        || path.hasPrefix("/api/v1/download/stop/"):
        if url.hasDirectoryPath || query(url, "hop") == "2" {
          respond(
            statusCode: 200, contentType: "application/json",
            data: Data(#"{"success":true}"#.utf8))
        } else if let target = redirects.downloadControl {
          redirect(to: target)
        } else {
          respond(
            statusCode: 200, contentType: "application/json",
            data: Data(#"{"success":true}"#.utf8))
        }
      case "/api/v1/system/runscheduler":
        if query(url, "hop") == "2" {
          respond(
            statusCode: 200, contentType: "application/json",
            data: Data(#"{"success":true}"#.utf8))
        } else if let target = redirects.runscheduler {
          redirect(to: target)
        } else {
          respond(
            statusCode: 200, contentType: "application/json",
            data: Data(#"{"success":true}"#.utf8))
        }
      case "/api/v1/subscribe" where request.httpMethod == "PUT":
        respond(statusCode: 200, contentType: "application/json", data: Data(#"{"success":true}"#.utf8))
      case let path where path.hasPrefix("/api/v1/subscribe/search/")
        || path.hasPrefix("/api/v1/subscribe/reset/"):
        if query(url, "hop") == "3" {
          respond(
            statusCode: 200, contentType: "application/json",
            data: Data(#"{"success":true}"#.utf8))
        } else if query(url, "hop") == "2" {
          if let status = redirects.secondHopStatus, let target = redirects.secondHopTarget {
            redirect(to: target, status: status)
          } else {
            respond(
              statusCode: 200, contentType: "application/json",
              data: Data(#"{"success":true}"#.utf8))
          }
        } else if let target = redirects.subscriptionMaintenance {
          redirect(to: target)
        } else {
          respond(
            statusCode: 200, contentType: "application/json",
            data: Data(#"{"success":true}"#.utf8))
        }
      case "/api/v1/widget/context":
        respond(statusCode: 404, contentType: "application/json", data: Data("{}".utf8))
      case "/api/v1/system/global":
        if query(url, "hop") == "2", let status = redirects.secondHopStatus,
          let target = redirects.secondHopTarget
        {
          redirect(to: target, status: status)
        } else {
          respond(
            statusCode: 200, contentType: "application/json",
            data: Data(#"{"success":true,"data":{"BACKEND_VERSION":"v3.3.5"}}"#.utf8))
        }
      case let path where path.hasPrefix("/api/v1/subscribe/execution/batches/"):
        let batch = #"{"success":true,"data":{"batch_id":"0123456789abcdef0123456789abcdef","state":"running","total_count":1,"finished_count":0,"download_counts":{}}}"#
        respond(statusCode: 200, contentType: "application/json", data: Data(batch.utf8))
      case "/api/v1/user/current":
        if let target = url.hasDirectoryPath ? redirects.secondHopTarget : redirects.currentUser {
          redirect(to: target)
        } else if let status = redirects.currentUserStatus {
          respond(statusCode: status, contentType: "application/json", data: Data("{}".utf8))
        } else {
          respond(
            statusCode: 200, contentType: "application/json",
            data: Data(Self.currentUserJSON.utf8))
        }
      case "/api/v1/recommend/unknown-plugin":
        let items = #"[{"media_source":"custom","media_id":"p1","title":"插件电影","type":"电影","poster_path":"https://cdn-redirect-tests.local/poster.jpg"}]"#
        respond(statusCode: 200, contentType: "application/json", data: Data(items.utf8))
      case "/api/v1/system/cache/image":
        redirect(to: URL(string: "https://cdn-redirect-tests.local/poster.jpg")!)
      case "/api/v1/system/img/0":
        if query(url, "hop") == "3" {
          respond(statusCode: 200, contentType: "image/png", data: Self.imagePNG)
        } else if query(url, "hop") == "renew" {
          Self.waitForRequestStart()
          redirect(to: URL(string: "https://redirect-tests.local/api/v1/system/img/0?hop=3")!)
        } else if query(url, "hop") == "downgrade" {
          // 反代把图片代理地址原样搬到 http；http 那一跳能取到图，修复前下载会成功。
          if url.scheme == "https" {
            var components = URLComponents(url: url, resolvingAgainstBaseURL: false)!
            components.scheme = "http"
            redirect(to: components.url!)
          } else {
            respond(statusCode: 200, contentType: "image/png", data: Self.imagePNG)
          }
        } else {
          Self.waitForRequestStart()
          redirect(to: URL(string: "https://cdn-redirect-tests.local/a.jpg")!)
        }
      default:
        respond(statusCode: 404, contentType: "application/json", data: Data("{}".utf8))
      }
    case "api.github.com", "raw.githubusercontent.com":
      redirect(to: URL(string: "http://redirect-elsewhere.local/metadata")!)
    case "cdn-redirect-tests.local" where url.path == "/poster.jpg":
      redirect(to: URL(string: "http://redirect-elsewhere.local/poster.jpg?sig=a%2Bb%26c")!)
    case "redirect-elsewhere.local" where url.path == "/poster.jpg":
      respond(statusCode: 200, contentType: "image/png", data: Self.imagePNG)
    case "redirect-elsewhere.local" where url.path == "/metadata":
      let json = #"{"tag_name":"v1.2.3","assets":[]}"#
      respond(statusCode: 200, contentType: "application/json", data: Data(json.utf8))
    case "cdn-redirect-tests.local":
      Self.waitForImageCDNResponse()
      redirect(to: URL(string: "https://redirect-tests.local/api/v1/system/img/0?hop=3")!)
    case "emby-tests.local":
      if let target = redirects.embyRedirect {
        redirect(to: target)
        return
      }
      let allParts = url.path.split(separator: "/").map(String.init)
      let parts = allParts.first == "emby" ? Array(allParts.dropFirst()) : allParts
      if parts.count == 3, parts[0] == "Items", parts[2] == "PlaybackInfo" {
        let itemID = String(parts[1])
        if !url.hasDirectoryPath, let target = redirects.embyPlaybackInfo[itemID] {
          var components = URLComponents(url: target, resolvingAgainstBaseURL: false)!
          if target.hasDirectoryPath, target.query == nil {
            components.percentEncodedQuery = url.query(percentEncoded: true)
          }
          redirect(to: components.url!)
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

  private func redirect(to target: URL, status: Int? = nil) {
    let redirects = currentRedirects()
    var headers = ["Location": target.absoluteString]
    if let cookie = redirects.setCookie { headers["Set-Cookie"] = cookie }
    let response = HTTPURLResponse(
      url: request.url!,
      statusCode: status ?? redirects.status,
      httpVersion: "HTTP/1.1",
      headerFields: headers
    )!
    client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
  }

  private func respond(statusCode: Int, contentType: String, data: Data, holdBody: Bool = false) {
    let response = HTTPURLResponse(
      url: request.url!,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: ["Content-Type": contentType]
    )!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    if holdBody { return }
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }
}

/// 把 `XCTestExpectation` 带进 `@Sendable` 完成回调。
private final class SendableExpectation: @unchecked Sendable {
  private let expectation: XCTestExpectation

  init(_ expectation: XCTestExpectation) {
    self.expectation = expectation
  }

  func fulfill() {
    expectation.fulfill()
  }
}

private final class RedirectHandlerCallRecorder: @unchecked Sendable {
  private let lock = NSLock()
  private var recorded: [String] = []

  func record(_ name: String) {
    lock.lock()
    recorded.append(name)
    lock.unlock()
  }

  var names: [String] {
    lock.lock()
    defer { lock.unlock() }
    return recorded
  }
}

/// 测试用：先记下哪个回调的 handler 被 Kingfisher 选中，再把请求交给真实的受保护图片跳转处理。
private struct RecordingImageRedirectHandler: ImageDownloadRedirectHandler {
  let name: String
  let inner: any ImageDownloadRedirectHandler
  let recorder: RedirectHandlerCallRecorder

  func handleHTTPRedirection(
    for task: SessionDataTask,
    response: HTTPURLResponse,
    newRequest: URLRequest
  ) async -> URLRequest? {
    recorder.record(name)
    return await inner.handleHTTPRedirection(
      for: task, response: response, newRequest: newRequest)
  }
}
