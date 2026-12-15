import Foundation
import Kingfisher
import XCTest

@testable import MoviePilot_TV

/// 两条 API 通道（MoviePilot 主通道、Emby）只在自己的边界内跟随跳转：
/// 读请求和已确认可重放的请求保留原方法/正文/凭据；写请求在 301/302 上不能重放；
/// 在 GET 上会改变业务状态的端点（下载启停、跑整理服务、v2 订阅搜索/重置）也不能重发；
/// 越界不跟随，并按拒绝原因给出不同的中文提示。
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

  /// 同主机跳转把 `/api/v1/` 的斜杠编码成 `%2F`：按 RFC 3986 它不是一个路径段分隔符，不能带凭据跟随。
  func testSameHostRedirectWithEncodedAPISlashIsRefused() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-tests.local/api%2Fv1/login/access-token?hop=2")
    }
    let service = makeService()

    do {
      _ = try await service.login(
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
    let service = makeService()

    do {
      _ = try await service.login(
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
      .differentOrigin(origin: "https://evil.example.com:8443"))

    XCTAssertEqual(
      policy.refusal(for: try XCTUnwrap(URL(string: "https://mp.example.com/login"))),
      .nonAPIPath(location: "https://mp.example.com/login"))
    XCTAssertEqual(
      policy.refusal(for: try XCTUnwrap(URL(string: "https://evil.example.com:8443/a"))),
      .differentOrigin(origin: "https://evil.example.com:8443"))

    // 反代前缀里有百分号编码：建议地址必须保留编码，不能解码成查询参数。
    let encoded = RequestRedirectPolicy(
      boundary: .moviePilot(baseURL: "http://mp.example.com/mp%3Ftv"), credentials: { _ in [:] })
    XCTAssertEqual(
      encoded.refusal(for: try XCTUnwrap(URL(string: "https://mp.example.com/mp%3Ftv/api/v1/login"))),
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
      boundary: .moviePilot(baseURL: "http://[::1]:3000"), credentials: { _ in [:] })
    XCTAssertEqual(
      ipv6.refusal(for: try XCTUnwrap(URL(string: "https://[::1]:3443/api/v1/login"))),
      .httpsUpgrade(suggestedServerURL: "https://[::1]:3443"))
  }

  /// 301 和 302 走同一套写请求规则；登录是同端点重放的已知例外。
  func testLoginFollowsPermanentRedirectAndKeepsPostBody() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-tests.local/api/v1/login/access-token?hop=2")
      $0.status = 301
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
  }

  /// 登录的正文只能回到同一个登录端点；即使目标仍在 API 边界内，也不能换端点重放。
  func testLoginRedirectToAnotherAPIEndpointIsRefused() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(
        string: "https://redirect-tests.local/api/v1/dashboard/statistic?hop=2")
    }
    let service = makeService()

    do {
      _ = try await service.login(
        username: "user", password: "pass", serverURL: "https://redirect-tests.local")
      XCTFail("不能把登录正文重放到另一个端点")
    } catch let error as APIError {
      XCTAssertEqual(
        error.localizedDescription,
        "服务器要求重新提交这个会修改数据的请求（https://redirect-tests.local/api/v1/dashboard/statistic），为避免重复操作已拒绝。请检查服务器地址或反向代理配置")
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
      XCTAssertEqual(
        error.localizedDescription,
        "服务器要求重新提交这个会修改数据的请求（https://redirect-tests.local/api/v1/transfer/manual），为避免重复操作已拒绝。请检查服务器地址或反向代理配置")
    }
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(requests.first?.httpMethod, "POST")
  }

  /// 307/308 由协议要求保留方法与正文；这里的写请求策略只拦截 301/302。
  func testMutation307KeepsPostMethodAndBody() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.manualTransfer = URL(
        string: "https://redirect-tests.local/api/v1/transfer/manual?hop=2")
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
    XCTAssertNotNil(followed.httpBody)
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
      XCTAssertEqual(
        error.localizedDescription,
        "服务器要求重新提交这个会修改数据的请求（https://redirect-tests.local/api/v1/download/stop/abc），为避免重复操作已拒绝。请检查服务器地址或反向代理配置")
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
      XCTAssertEqual(
        error.localizedDescription,
        "服务器要求重新提交这个会修改数据的请求（https://redirect-tests.local/api/v1/system/runscheduler），为避免重复操作已拒绝。请检查服务器地址或反向代理配置")
    }
    XCTAssertEqual(
      APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1)
  }

  /// 307/308 是服务器明确要求「到新地址重发」，和写请求一样照跟，方法仍是 GET。
  func testMutationGet307KeepsGetMethod() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.downloadControl = URL(
        string: "https://redirect-tests.local/api/v1/download/start/abc?hop=2")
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
      $0.statistic = URL(string: "https://redirect-tests.local/api/v1/dashboard/statistic?hop=2")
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
    service.settings = GlobalSettings(BACKEND_VERSION: "v2.13.14")

    do {
      _ = try await service.searchSubscription(id: 7)
      XCTFail("v2 的订阅搜索是 GET，不能在 301 上重放")
    } catch let error as APIError {
      XCTAssertEqual(
        error.localizedDescription,
        "服务器要求重新提交这个会修改数据的请求（https://redirect-tests.local/api/v1/subscribe/search/7），为避免重复操作已拒绝。请检查服务器地址或反向代理配置")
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
    service.settings = GlobalSettings(BACKEND_VERSION: "v2.13.14")

    do {
      _ = try await service.resetSubscription(id: 7)
      XCTFail("v2 的订阅重置是 GET，不能在 302 上重放")
    } catch let error as APIError {
      XCTAssertEqual(
        error.localizedDescription,
        "服务器要求重新提交这个会修改数据的请求（https://redirect-tests.local/api/v1/subscribe/reset/7），为避免重复操作已拒绝。请检查服务器地址或反向代理配置")
    }
    XCTAssertEqual(
      APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1)
  }

  /// 308 是服务器明确要求保留方法重发，与写请求一样照跟。
  func testMutationGet308IsFollowed() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.downloadControl = URL(
        string: "https://redirect-tests.local/api/v1/download/start/abc?hop=2")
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

  /// 303 是「已经处理过，去别处取结果」：换到别的端点就跟随，只有指回同一路径才算重放。
  func testMutationGet303ToAnotherEndpointIsFollowed() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.runscheduler = URL(string: "https://redirect-tests.local/api/v1/system/global?hop=2")
      $0.status = 303
    }
    let service = makeAuthorizedService()
    defer { clearSession(service) }

    let result = try await service.runDownloadTransfer()

    XCTAssertTrue(result.success)
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.count, 2)
    XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET"])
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
        "服务器要求重新提交这个会修改数据的请求（https://redirect-tests.local/api/v1/download/stop/abc），为避免重复操作已拒绝。请检查服务器地址或反向代理配置")
    }
    XCTAssertEqual(
      APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1)
  }

  /// v3 的订阅搜索是 POST：303 转成 GET 后这次写请求已经结束，后续 301/302 只是取结果，不能误拒。
  func testPostThen303Then301IsFollowed() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.subscriptionMaintenance = URL(
        string: "https://redirect-tests.local/api/v1/subscribe/result/7?hop=2")
      $0.status = 303
      $0.secondHopStatus = 301
      $0.secondHopTarget = URL(
        string: "https://redirect-tests.local/api/v1/subscribe/result/7?hop=3")
    }
    let service = makeAuthorizedService()
    defer { clearSession(service) }
    service.settings = GlobalSettings(BACKEND_VERSION: "v3.2.9")

    let accepted = try await service.searchSubscription(id: 7)

    XCTAssertTrue(accepted)
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.map(\.httpMethod), ["POST", "GET", "GET"])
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
    service.settings = GlobalSettings(BACKEND_VERSION: "v3.2.9")

    do {
      _ = try await service.searchSubscription(id: 7)
      XCTFail("303 指回同路径会把 POST 转成 GET 再执行一次")
    } catch let error as APIError {
      XCTAssertEqual(
        error.localizedDescription,
        "服务器要求重新提交这个会修改数据的请求（https://redirect-tests.local/api/v1/subscribe/search/7），为避免重复操作已拒绝。请检查服务器地址或反向代理配置")
    }
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(requests.first?.httpMethod, "POST")
  }

  /// 303 去别处之后又被指回最初那个写端点，同样是重放。
  func testMutationGet303ThenBackToOriginalEndpointIsRefused() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.runscheduler = URL(string: "https://redirect-tests.local/api/v1/system/global?hop=2")
      $0.status = 303
      $0.secondHopStatus = 301
      $0.secondHopTarget = URL(
        string: "https://redirect-tests.local/api/v1/system/runscheduler?jobid=transfer&hop=3")
    }
    let service = makeAuthorizedService()
    defer { clearSession(service) }

    do {
      _ = try await service.runDownloadTransfer()
      XCTFail("再回到最初写端点等于第二次执行")
    } catch let error as APIError {
      XCTAssertEqual(
        error.localizedDescription,
        "服务器要求重新提交这个会修改数据的请求（https://redirect-tests.local/api/v1/system/runscheduler），为避免重复操作已拒绝。请检查服务器地址或反向代理配置")
    }
    XCTAssertEqual(
      APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 2)
  }

  /// 边界判定优先于写语义：跳到别的服务器仍按“改服务器地址”提示，不能说成重复提交。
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
      XCTAssertEqual(
        error.localizedDescription,
        "服务器要求跳转到其他地址（https://redirect-elsewhere.local），已拒绝。如果这就是你的服务器地址，请改成它后重试")
    }
    XCTAssertEqual(
      APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local").count, 1)
  }

  /// 媒体服务器配置了反代前缀时，同源跳转也不能离开这个前缀；根路径部署仍只看同源。
  func testMediaServerBoundaryRequiresConfiguredPathPrefix() throws {
    let baseURL = try XCTUnwrap(URL(string: "https://emby.example.com/emby"))
    let policy = RequestRedirectPolicy(
      boundary: .mediaServer(baseURL: baseURL), credentials: { _ in [:] })

    for allowed in [
      "https://emby.example.com/emby",
      "https://emby.example.com/emby/",
      "https://emby.example.com/emby/Items/1/PlaybackInfo",
    ] {
      XCTAssertTrue(policy.allows(try XCTUnwrap(URL(string: allowed))), allowed)
    }
    for rejected in [
      "https://emby.example.com/other",
      "https://emby.example.com/emby%2FItems/1",
      "https://emby.example.com/emby/../other",
      "https://emby.example.com/emby/%2e%2e/other",
      "https://emby.example.com/embyevil/Items/1",
      "http://emby.example.com/emby/Items/1",
      "https://emby.example.com:8443/emby/Items/1",
      "https://evil.example.com/emby/Items/1",
    ] {
      XCTAssertFalse(policy.allows(try XCTUnwrap(URL(string: rejected))), rejected)
    }

    let root = RequestRedirectPolicy(
      boundary: .mediaServer(baseURL: try XCTUnwrap(URL(string: "https://emby.example.com"))),
      credentials: { _ in [:] })
    XCTAssertTrue(root.allows(try XCTUnwrap(URL(string: "https://emby.example.com/other"))))
    XCTAssertFalse(root.allows(try XCTUnwrap(URL(string: "http://emby.example.com/other"))))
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

  /// RFC 9110 §15.4.4：303 要求用 GET 取结果，不能把写请求连同正文重放一次。
  func testSeeOtherRedirectSwitchesToGetWithoutReplayingTheWrite() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-tests.local/api/v1/login/access-token?hop=2")
      $0.status = 303
    }
    let service = makeService()

    let token = try await service.login(
      username: "user", password: "pass", serverURL: "https://redirect-tests.local")

    XCTAssertEqual(token.access_token, "token-after-redirect")
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.count, 2)
    let followed = try XCTUnwrap(requests.last)
    XCTAssertEqual(followed.httpMethod, "GET")
    XCTAssertNil(followed.httpBody)
    XCTAssertNil(followed.value(forHTTPHeaderField: "Content-Type"))
  }

  /// 多跳时后续跳转要沿用上一跳实际发出的请求：POST → 303（转 GET）→ 307 不能把写请求恢复回来。
  func testLaterRedirectsReuseTheRequestAlreadySent() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.login = URL(string: "https://redirect-tests.local/api/v1/login/access-token?hop=2")
      $0.status = 303
      $0.secondHopStatus = 307
      $0.secondHopTarget = URL(
        string: "https://redirect-tests.local/api/v1/login/access-token?hop=3")
    }
    let service = makeService()

    let token = try await service.login(
      username: "user", password: "pass", serverURL: "https://redirect-tests.local")

    XCTAssertEqual(token.access_token, "token-after-redirect")
    let requests = APIRequestRedirectURLProtocol.requests(host: "redirect-tests.local")
    XCTAssertEqual(requests.count, 3)
    XCTAssertEqual(requests.map(\.httpMethod), ["POST", "GET", "GET"])
    XCTAssertNil(requests.last?.httpBody, "后续跳转不能把正文恢复回来")
  }

  /// 反代在 3xx 上换 Cookie 时，下一跳必须带上新的那个。
  func testRedirectResponseSetCookieIsSentOnTheNextHop() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.statistic = URL(string: "https://redirect-tests.local/api/v1/dashboard/statistic?hop=2")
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

  /// 受保护图片的跳转规则：https 降级拒绝，Cookie 只留在受保护边界内，离开一次后不再回挂。
  func testProtectedImageRedirectBlocksDowngradeAndKeepsCookieOnlyUntilLeavingBoundary() throws {
    let source = try XCTUnwrap(URL(string: "https://img.example.com/api/v1/system/img/0"))
    let response = try XCTUnwrap(
      HTTPURLResponse(url: source, statusCode: 302, httpVersion: nil, headerFields: nil))
    let tracker = ProtectedImageRedirectTracker(baseURL: "https://img.example.com") { _ in
      "c=inside"
    }

    let downgraded = URLRequest(url: try XCTUnwrap(URL(string: "http://img.example.com/a.jpg")))
    XCTAssertNil(tracker.adjustedRequest(downgraded, response: response), "https 降级不能跟随")

    let inside = URLRequest(
      url: try XCTUnwrap(URL(string: "https://img.example.com/api/v1/system/cache/image")))
    XCTAssertEqual(
      tracker.adjustedRequest(inside, response: response)?.value(forHTTPHeaderField: "Cookie"),
      "c=inside")

    var outside = URLRequest(url: try XCTUnwrap(URL(string: "https://cdn.example.com/a.jpg")))
    outside.setValue("c=inside", forHTTPHeaderField: "Cookie")
    XCTAssertNil(
      tracker.adjustedRequest(outside, response: response)?.value(forHTTPHeaderField: "Cookie"))

    // 离开一次之后再绕回受保护路径，也不再回挂凭据。
    XCTAssertNil(
      tracker.adjustedRequest(inside, response: response)?.value(forHTTPHeaderField: "Cookie"),
      "链条离开过受保护边界后，后面的跳转不能再带 Cookie")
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
    XCTAssertNil(
      service.imageRedirectHandler(
        for: try XCTUnwrap(URL(string: "https://cdn.example.com/a.jpg"))))
  }

  /// 同一底层下载任务的多跳共享「已离开边界」，另一个下载任务不受影响；多个 handler 共用同一份历史。
  func testProtectedImageRedirectCoordinatorKeepsStatePerDownloadTask() throws {
    let protected = try XCTUnwrap(URL(string: "https://img.example.com/api/v1/system/img/0"))
    let response = try XCTUnwrap(
      HTTPURLResponse(url: protected, statusCode: 302, httpVersion: nil, headerFields: nil))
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
    XCTAssertNil(
      firstHandler.coordinator.adjustedRequest(toCDN, response: response, downloadTask: firstTask)?
        .value(forHTTPHeaderField: "Cookie"))

    XCTAssertNil(
      firstHandler.coordinator.adjustedRequest(back, response: response, downloadTask: firstTask)?
        .value(forHTTPHeaderField: "Cookie"),
      "同一任务离开过受保护边界后，后面的跳转不能再带 Cookie")

    XCTAssertEqual(
      secondHandler.coordinator.adjustedRequest(back, response: response, downloadTask: otherTask)?
        .value(forHTTPHeaderField: "Cookie"),
      "c=inside",
      "另一个下载任务不继承前一个任务的跳转历史")

    XCTAssertNil(
      secondHandler.coordinator.adjustedRequest(
        URLRequest(url: try XCTUnwrap(URL(string: "http://img.example.com/a.jpg"))),
        response: response, downloadTask: otherTask),
      "https 降级不能跟随")
  }

  /// 实际下载器合并同一 URL 的并发加载时，跳转状态仍按底层任务保存：
  /// 初始请求带 Cookie，经 CDN 回到受保护地址的那一跳不能重新挂上 Cookie。
  func testProtectedImageDownloaderAppliesRedirectPolicyAcrossMergedLoads() async throws {
    APIRequestRedirectURLProtocol.holdImageStart()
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
    APIRequestRedirectURLProtocol.releaseImageStart()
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
    APIRequestRedirectURLProtocol.holdImageStart()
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
    APIRequestRedirectURLProtocol.releaseImageStart()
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
      XCTAssertEqual(error.reason, .untrustedRedirect)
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
      XCTAssertEqual(error, .untrustedRedirect)
    }
    let requests = APIRequestRedirectURLProtocol.requests(host: "emby-tests.local")
    XCTAssertEqual(requests.count, 1)
    XCTAssertEqual(requests.first?.url?.path, "/emby/Items/i3/PlaybackInfo")
  }

  func testEmbyRedirectInsideConfiguredPrefixKeepsPostAndKey() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.embyPlaybackInfo["i4"] = URL(
        string: "https://emby-tests.local/emby/Items/i4/PlaybackInfo?hop=2")
    }
    let client = makeEmbyClient(
      baseURL: URL(string: "https://emby-tests.local/emby")!)

    let info = try await client.playbackInfo(itemID: "i4", userID: "user-1")

    XCTAssertEqual(info.mediaSources.map(\.id), ["emby-source"])
    let requests = APIRequestRedirectURLProtocol.requests(host: "emby-tests.local")
    XCTAssertEqual(requests.count, 2)
    let followed = try XCTUnwrap(requests.last)
    XCTAssertEqual(followed.httpMethod, "POST")
    XCTAssertEqual(followed.value(forHTTPHeaderField: "X-Emby-Token"), "emby-key")
    XCTAssertEqual(followed.url?.path, "/emby/Items/i4/PlaybackInfo")
  }

  // MARK: - 自动会话恢复

  func testStartupRecoveryRedirectRefusalStopsRetryAndWarns() async throws {
    APIRequestRedirectURLProtocol.setRedirects {
      $0.currentUser = URL(string: "https://redirect-tests.local/login")
    }
    let service = makeService()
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
    let notificationManager = NotificationManager()

    await service.refreshCurrentUserForStartup()

    XCTAssertEqual(service.token, "session-token")
    XCTAssertEqual(service.currentUser?.user_id, 1)
    XCTAssertNil(service.loginDraft)
    try await waitUntil { notifications.count() == 1 }
    try await waitUntil { notificationManager.isShowing }
    XCTAssertEqual(
      notificationManager.message,
      "会话自动恢复被服务器跳转拦截，请前往设置的连接信息，检查服务器地址或反向代理后再刷新登录凭据。")
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertEqual(userCurrentRequestCount(), 1, "跳转拒绝后不应安排自动重试")

    APIRequestRedirectURLProtocol.setRedirects { $0.currentUser = nil }
    await service.refreshCurrentUserForStartup()
    XCTAssertEqual(service.currentUser?.user_name, "recovered-user")
    XCTAssertNil(service.loginDraft)
  }

  func testScheduledRecoveryStopsAfterRedirectRefusal() async throws {
    APIRequestRedirectURLProtocol.setRedirects { $0.currentUserStatus = 500 }
    let service = makeService()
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
      return APIService(sessionConfiguration: configuration)
    }
  }

  /// 已登录会话，供需要真实入口的用例使用；用完必须 `clearSession`，避免影响其它用例。
  private func makeAuthorizedService() -> APIService {
    let service = makeService()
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

  private func makeToken(userName: String = "redirect-user") -> Token {
    Token(
      access_token: "session-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true],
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

private final class APIRequestRedirectURLProtocol: URLProtocol, @unchecked Sendable {
  struct Redirects {
    var login: URL?
    var statistic: URL?
    var searchStream: URL?
    var manualTransfer: URL?
    var currentUser: URL?
    var currentUserStatus: Int?
    var embyPlaybackInfo: [String: URL] = [:]
    /// GET 上带副作用的端点：暂停/继续下载、跑整理服务、v2 的订阅搜索与重置。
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
  nonisolated(unsafe) private static var imageStartGate: DispatchSemaphore?
  nonisolated(unsafe) private static var imageCDNResponseGate: DispatchSemaphore?

  private static let tokenJSON =
    #"{"access_token":"token-after-redirect","token_type":"bearer","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true},"user_id":1,"user_name":"redirect-user","avatar":null}"#
  private static let playbackInfoJSON =
    #"{"MediaSources":[{"Id":"emby-source","Protocol":"File","Container":"mkv","SupportsDirectPlay":true}],"PlaySessionId":"play-session"}"#
  private static let currentUserJSON =
    #"{"id":1,"name":"recovered-user","is_superuser":false,"avatar":null,"permissions":{"discovery":true}}"#
  private static let imagePNG = Data(
    base64Encoded:
      "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII="
  )!

  static func reset() {
    lock.lock()
    recorded = []
    redirects = Redirects()
    let gate = imageStartGate
    imageStartGate = nil
    let cdnGate = imageCDNResponseGate
    imageCDNResponseGate = nil
    lock.unlock()
    gate?.signal()
    cdnGate?.signal()
  }

  /// 让受保护图片的首次请求停住，等测试把第二个同 URL 加载挂到同一个下载任务上再放行。
  static func holdImageStart() {
    lock.lock()
    imageStartGate = DispatchSemaphore(value: 0)
    lock.unlock()
  }

  static func releaseImageStart() {
    lock.lock()
    let gate = imageStartGate
    imageStartGate = nil
    lock.unlock()
    gate?.signal()
  }

  private static func waitForImageStart() {
    lock.lock()
    let gate = imageStartGate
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
      "redirect-tests.local", "redirect-elsewhere.local", "cdn-redirect-tests.local",
      "emby-tests.local", "emby-elsewhere.local",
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

    switch url.host {
    case "redirect-tests.local":
      switch url.path {
      case "/api/v1/login/access-token", "/mp/api/v1/login/access-token":
        switch query(url, "hop") {
        case "3":
          respond(statusCode: 200, contentType: "application/json", data: Data(Self.tokenJSON.utf8))
        case "2":
          if let status = redirects.secondHopStatus, let target = redirects.secondHopTarget {
            redirect(to: target, status: status)
          } else {
            respond(statusCode: 200, contentType: "application/json", data: Data(Self.tokenJSON.utf8))
          }
        default:
          if let target = redirects.login {
            redirect(to: target)
          } else {
            respond(statusCode: 200, contentType: "application/json", data: Data(Self.tokenJSON.utf8))
          }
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
      case "/api/v1/transfer/manual":
        if query(url, "hop") == "2" {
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
        if query(url, "hop") == "2" {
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
      case "/api/v1/system/global":
        if query(url, "hop") == "2", let status = redirects.secondHopStatus,
          let target = redirects.secondHopTarget
        {
          redirect(to: target, status: status)
        } else {
          respond(
            statusCode: 200, contentType: "application/json",
            data: Data(#"{"success":true}"#.utf8))
        }
      case let path where path.hasPrefix("/api/v1/subscribe/result/"):
        if query(url, "hop") == "2", let status = redirects.secondHopStatus,
          let target = redirects.secondHopTarget
        {
          redirect(to: target, status: status)
        } else {
          respond(
            statusCode: 200, contentType: "application/json",
            data: Data(#"{"success":true}"#.utf8))
        }
      case "/api/v1/user/current":
        if let target = redirects.currentUser {
          redirect(to: target)
        } else if let status = redirects.currentUserStatus {
          respond(statusCode: status, contentType: "application/json", data: Data("{}".utf8))
        } else {
          respond(
            statusCode: 200, contentType: "application/json",
            data: Data(Self.currentUserJSON.utf8))
        }
      case "/api/v1/system/img/0":
        if query(url, "hop") == "3" {
          respond(statusCode: 200, contentType: "image/png", data: Self.imagePNG)
        } else {
          Self.waitForImageStart()
          redirect(to: URL(string: "https://cdn-redirect-tests.local/a.jpg")!)
        }
      default:
        respond(statusCode: 404, contentType: "application/json", data: Data("{}".utf8))
      }
    case "cdn-redirect-tests.local":
      Self.waitForImageCDNResponse()
      redirect(to: URL(string: "https://redirect-tests.local/api/v1/system/img/0?hop=3")!)
    case "emby-tests.local":
      let allParts = url.path.split(separator: "/").map(String.init)
      let parts = allParts.first == "emby" ? Array(allParts.dropFirst()) : allParts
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
  let inner: ProtectedImageRedirectHandler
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
