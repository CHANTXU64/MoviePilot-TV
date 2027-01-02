import Combine
import XCTest

@testable import MoviePilot_TV

@MainActor
extension SystemSessionBehaviorTests {
  func testFailedServerCandidateLoginKeepsExistingSessionUntouched() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setLoginFailure(statusCode: 401)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "account-a-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://account-a.local",
      token: user.access_token,
      currentUser: user
    )

    do {
      _ = try await sessionRoot.login(
        username: "account-b",
        password: "wrong",
        serverURL: "https://session-refresh-tests.local"
      )
      XCTFail("Expected candidate login to fail")
    } catch {}

    XCTAssertEqual(service.baseURL, "https://account-a.local")
    XCTAssertEqual(service.token, "account-a-token")
    XCTAssertEqual(service.currentUser?.user_id, 1)
    XCTAssertEqual(service.currentUser?.user_name, "account-a")
  }

  func testDelayedCandidateLoginCannotOverwriteNewerSession() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setHoldLoginResponses(true)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let accountA = sessionToken(userId: 1, accessToken: "account-a-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://account-a.local",
      token: accountA.access_token,
      currentUser: accountA
    )

    let loginTask = Task {
      try await sessionRoot.login(
        username: "candidate",
        password: "password",
        serverURL: "https://session-refresh-tests.local"
      )
    }
    await SessionRefreshURLProtocol.stub.waitForLoginRequest()

    let accountB = sessionToken(userId: 2, accessToken: "account-b-token", userName: "account-b")
    service.replaceSessionForTesting(
      baseURL: "https://account-b.local",
      token: accountB.access_token,
      currentUser: accountB
    )
    await SessionRefreshURLProtocol.stub.releaseLoginResponses()

    do {
      _ = try await loginTask.value
      XCTFail("Expected the stale candidate login to be cancelled")
    } catch is CancellationError {}

    XCTAssertEqual(service.baseURL, "https://account-b.local")
    XCTAssertEqual(service.token, "account-b-token")
    XCTAssertEqual(service.currentUser?.user_id, 2)
  }

  func testSessionInstanceRejectsABA() {
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let accountA = sessionToken(userId: 1, accessToken: "a-1", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://account.local",
      token: accountA.access_token,
      currentUser: accountA
    )
    let originalSnapshot = service.sessionSnapshot()
    let originalUIIdentity = service.session.instanceID

    let accountB = sessionToken(userId: 2, accessToken: "b-1", userName: "account-b")
    service.replaceSessionForTesting(
      baseURL: "https://account.local",
      token: accountB.access_token,
      currentUser: accountB
    )
    XCTAssertNotEqual(service.session.instanceID, originalUIIdentity)

    let refreshedAccountA = sessionToken(userId: 1, accessToken: "a-2", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://account.local",
      token: refreshedAccountA.access_token,
      currentUser: refreshedAccountA
    )
    XCTAssertNotEqual(service.session.instanceID, originalUIIdentity)
    XCTAssertFalse(service.isSessionUnchanged(from: originalSnapshot))
  }

  func testUnauthorizedMutationReloginsWithoutReplaying() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/subscribe")
    // 这份替身按 v3.2.9 加载设置；v3.0.0 起 MP 的令牌拒绝都是 401 + `WWW-Authenticate: Bearer`，
    // 文案不用旧版的「token校验不通过」。
    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(
      statusCode: 401,
      json: #"{"detail":"令牌身份或权限上下文不匹配"}"#,
      headers: ["WWW-Authenticate": "Bearer"]
    )
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "account-a-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    service.setStoredCredentialsForTesting(username: "account-a", password: "password")
    // 正常已加载设置的会话；未解析版本的保存路径由兼容测试单独覆盖。
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")

    do {
      _ = try await service.saveSubscription(
        original: Subscribe(id: 42, name: "测试", type: "电影"),
        draft: Subscribe(id: 42, name: "测试", type: "电影"))
      XCTFail("换票后应停止原写入")
    } catch APIError.writeNotSent {}

    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0.hasPrefix("/api/v1/subscribe") }.count, 1)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/login/access-token" }.count, 1)
    XCTAssertEqual(service.token, "fresh-token")
  }

  func testUnauthorizedReadReloginsAndReplaysOnce() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/dashboard/storage")
    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(statusCode: 403)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "expired-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    service.setStoredCredentialsForTesting(username: "account-a", password: "password")

    let storage = try await service.fetchStorage()
    XCTAssertEqual(storage.used_storage, 40)

    XCTAssertEqual(service.token, "fresh-token")
    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/dashboard/storage" }.count, 2)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/login/access-token" }.count, 1)
  }

  func testLibraryDirectoriesDecodeFollowsTheEndpointUsedAfterReloginVersionChange() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    // 第一次按 v3 发 `/storage/directories` 时凭据已过期；重登拿到的 `/system/global`
    // 是 v2.15.5，重发必须改走公开目录配置，并按 `{value:[...]}` 解码。
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/storage/directories")
    // 业务请求的 401 会先触发用户探测，只有探测也确认凭据过期才会重登。
    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(
      statusCode: 401, headers: ["WWW-Authenticate": "Bearer"])
    await SessionRefreshURLProtocol.stub.respond(
      "/system/setting/public/Directories",
      json: #"{"success":true,"data":{"value":[{"name":"v2","library_path":"/media/v2"}]}}"#)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "expired-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    service.setStoredCredentialsForTesting(username: "account-a", password: "password")
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.4")

    let directories = try await service.fetchLibraryDirectories()
    XCTAssertEqual(directories.map(\.library_path), ["/media/v2"])
    XCTAssertTrue(service.backendVersion.supportsReading("v2.15.5"))
    XCTAssertFalse(service.backendVersion.supportsReading("v3.0.0"))

    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/storage/directories" }.count, 1)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/user/current" }.count, 1)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/system/setting/public/Directories" }.count, 1)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/login/access-token" }.count, 1)
  }

  func testBusinessForbiddenKeepsSessionWhenCurrentUserProbeSucceeds() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath(
      "/api/v1/dashboard/storage",
      statusCode: 403
    )
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = Token(
      access_token: "valid-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true, "subscribe": false, "manage": false],
      user_id: 1,
      user_name: "token-only-user",
      avatar: nil
    )
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    service.setStoredCredentialsForTesting(username: "account-a", password: "password")

    do {
      _ = try await service.fetchStorage()
      XCTFail("Expected the original forbidden response")
    } catch APIError.confirmedForbidden(let statusCode, _) {
      XCTAssertEqual(statusCode, 403)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(service.token, "valid-token")
    XCTAssertNil(service.fixtureManager.loginDraft)
    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/user/current" }.count, 1)
    XCTAssertFalse(paths.contains("/api/v1/login/access-token"))
  }

  /// 开流遇到 401 后，用户探测也返回含义不明的 401。应保留服务端的错误文案，
  /// 等后台重试核对，不能据此登出或自动重登。
  func testSearchStreamUnresolvedProbeKeepsAuthenticationError() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/search/title")
    // 原文命中旧版名单，仍应保留本地化文案，且不能据此发送密码。
    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(
      statusCode: 401, json: #"{"detail_i18n":"无法验证当前账号","detail":"token校验不通过"}"#)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "valid-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    service.setStoredCredentialsForTesting(username: "account-a", password: "password")

    do {
      for try await _ in service.searchTitleStream(keyword: "a", sites: nil) {
        XCTFail("认证失败不能交付事件")
      }
      XCTFail("Expected the recovery failure")
    } catch let failure as AuthenticationRecoveryFailure {
      XCTAssertEqual(failure.message, "无法验证当前账号")
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(service.token, "valid-token", "探测无定论不能清掉会话")
    XCTAssertNil(service.fixtureManager.loginDraft)
    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/user/current" }.count, 1)
    XCTAssertFalse(paths.contains("/api/v1/login/access-token"), "无定论不能直接重登")
  }

  /// 探测被并发候选登录打断时仍是取消：搜索页不能因为恢复失败包装而显示系统取消文案。
  func testSearchStreamCancellationDuringProbeStaysCancellation() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/search/title")
    // 探测收到非定论 401；这一次响应先挂住，等候选登录在途再放行。
    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(
      statusCode: 401, json: #"{"detail":"unauthorized"}"#)
    await SessionRefreshURLProtocol.stub.holdCurrentUserResponse()
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "stale-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )

    let search = Task {
      for try await _ in service.searchTitleStream(keyword: "a", sites: nil) {
        XCTFail("认证失败不能交付事件")
      }
    }
    // 探测已经发出并卡住，再让候选登录先进在途。
    await SessionRefreshURLProtocol.stub.waitForRequest(path: "/api/v1/user/current")
    await SessionRefreshURLProtocol.stub.setHoldLoginResponses(true)
    let login = Task { try await sessionRoot.login(username: "account-b", password: "test-password") }
    await SessionRefreshURLProtocol.stub.waitForLoginRequest()

    // 放行探测：它在候选登录在途时收到 401，由请求通道转成取消。
    await SessionRefreshURLProtocol.stub.releaseCurrentUserResponses()

    do {
      try await search.value
      XCTFail("Expected a cancellation")
    } catch is CancellationError {
    } catch {
      XCTFail("并发候选登录引起的取消不能变成搜索错误: \(error)")
    }

    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(
      Array(paths.prefix(3)),
      ["/api/v1/search/title/stream", "/api/v1/user/current", "/api/v1/login/access-token"],
      "顺序必须是 开流失败 → 探测 → 候选登录"
    )

    await SessionRefreshURLProtocol.stub.releaseLoginResponses()
    _ = try? await login.value
  }

  /// 登录被限流时，降级重搜不能把同一个 401 再打一遍：只允许一次探测和一次登录。
  func testLegacyResourceSearchDoesNotFallBackAfterFailedAuthenticationRecovery() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/search/title")
    // 探测返回定论文案才会真的去登录；登录再被限流，恢复只能以「没完成」收尾。
    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(statusCode: 403)
    await SessionRefreshURLProtocol.stub.setLoginFailure(
      statusCode: 429,
      json: #"{"detail":"请求过于频繁"}"#,
      headers: ["Retry-After": "30"]
    )
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "stale-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    service.setStoredCredentialsForTesting(username: "account-a", password: "password")

    let viewModel = ResourceResultViewModel(keyword: "a", apiService: service)
    await viewModel.search()
    try await waitUntil { !viewModel.isLoading }

    XCTAssertNotNil(viewModel.errorMessage, "认证恢复没完成要显示原因，不能静默收尾")
    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(
      paths.filter { $0 == "/api/v1/login/access-token" }.count, 1, "降级重搜不能触发第二次登录")
    XCTAssertFalse(paths.contains("/api/v1/search/title"), "恢复没完成时不能降级重搜")
  }

  func testSearchStreamUnauthorizedReopensOnceAfterLogin() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/search/title")
    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(statusCode: 403)
    await SessionRefreshURLProtocol.stub.setResourceCookie("MoviePilot=h.eyJwdXJwb3NlIjoicmVzb3VyY2UifQ.new")
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "expired-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    service.setStoredCredentialsForTesting(username: "account-a", password: "password")

    var events: [String] = []
    for try await event in service.searchTitleStream(keyword: "a", sites: nil) {
      if let text = event.text { events.append(text) }
    }
    XCTAssertEqual(events, ["恢复后的搜索"])

    XCTAssertEqual(service.token, "fresh-token")
    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/search/title/stream" }.count, 2)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/user/current" }.count, 1)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/login/access-token" }.count, 1)
  }

  /// 已确认 v3 的业务权限 403 在开流阶段就定论：不探测、不重登、不降级。
  func testSearchStreamForbiddenOnV3StaysBusinessForbidden() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/search/title", statusCode: 403)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "valid-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    // 替换会话会清空 settings，版本要在之后设置。
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.1.2-1")
    let sessionBefore = service.sessionSnapshot()

    do {
      for try await _ in service.searchTitleStream(keyword: "a", sites: nil) {
        XCTFail("权限拒绝不能交付事件")
      }
      XCTFail("Expected a business forbidden response")
    } catch APIError.confirmedForbidden(let statusCode, let message) {
      XCTAssertEqual(statusCode, 403)
      XCTAssertEqual(message, "没有权限")
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(service.token, "valid-token")
    XCTAssertTrue(service.isSessionUnchanged(from: sessionBefore))
    XCTAssertNil(service.fixtureManager.loginDraft)
    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/user/current" }.count, 0, "v3 业务拒绝不探测")
    XCTAssertFalse(paths.contains("/api/v1/login/access-token"))
  }

  /// 未知版本或 v2 的资源流 403 可能只是资源 Cookie 失效：不能判成业务拒绝，普通搜索仍要能降级。
  func testSearchStreamForbiddenOnLegacyBackendKeepsSearchFallback() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/search/title", statusCode: 403)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    // 与 stub 的 `/user/current` 返回完全一致，探测不会替换会话、也不会结束这次搜索。
    let user = Token(
      access_token: "stale-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true, "subscribe": false, "manage": false],
      user_id: 1,
      user_name: "token-only-user",
      avatar: nil
    )
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )

    let viewModel = ResourceResultViewModel(keyword: "a", apiService: service)
    await viewModel.search()
    try await waitUntil { !viewModel.isLoading }

    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertTrue(paths.contains("/api/v1/search/title"), "403 不能挡住普通搜索降级")
    XCTAssertFalse(paths.contains("/api/v1/login/access-token"), "403 不该直接重登")
    XCTAssertNotNil(viewModel.errorMessage)
  }

  /// 探测成功也不能替换刚被用户刷新过的会话：候选登录在途时旧探测结果作废。
  func testSuccessfulProbeDoesNotSupersedeCandidateLogin() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/search/title")
    // 探测返回 200 且资料与本地不同：没有守卫时它会替换会话、把这次登录挤成过期。
    await SessionRefreshURLProtocol.stub.holdCurrentUserResponse()
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "stale-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )

    let search = Task {
      for try await _ in service.searchTitleStream(keyword: "a", sites: nil) {
        XCTFail("认证失败不能交付事件")
      }
    }
    await SessionRefreshURLProtocol.stub.waitForRequest(path: "/api/v1/user/current")
    await SessionRefreshURLProtocol.stub.setHoldLoginResponses(true)
    let login = Task { try await sessionRoot.login(username: "account-b", password: "test-password") }
    await SessionRefreshURLProtocol.stub.waitForLoginRequest()

    await SessionRefreshURLProtocol.stub.releaseCurrentUserResponses()

    do {
      try await search.value
      XCTFail("Expected a cancellation")
    } catch is CancellationError {
    } catch {
      XCTFail("候选登录在途时旧探测结果应当作废: \(error)")
    }

    await SessionRefreshURLProtocol.stub.releaseLoginResponses()
    let token = try await login.value
    XCTAssertEqual(token.access_token, "fresh-token", "旧探测不能把这次登录挤成过期")
    XCTAssertEqual(service.token, "fresh-token")
  }

  func testSearchAuthenticationRetryCannotSupersedeCredentialRenewal() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }
    let stub = SessionRefreshURLProtocol.stub
    await stub.reset()
    await stub.setUnauthorizedPath("/api/v1/search/title/stream")
    await stub.setCurrentUserFailure(statusCode: 503, json: #"{"detail":"暂时不可用"}"#)
    await stub.holdCurrentUserResponse(onRequest: 2)
    await stub.respond("/login/access-token", json: #"{"access_token":"fresh-token","token_type":"bearer","user_id":1,"user_name":"token-only-user","permissions":{"discovery":true,"search":true,"subscribe":false,"manage":false}}"#)
    await stub.setHoldLoginResponses(true)

    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    service.authenticationRetryDelaysForTesting = [0]
    // 重试会返回同一用户的新资料，允许写回就会推进会话代际。
    let user = Token(
      access_token: "valid-token", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true, "subscribe": false, "manage": false],
      user_id: 1, user_name: "token-only-user", avatar: "old-avatar"
    )
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local", token: user.access_token,
      currentUser: user, username: user.user_name, password: "saved-password"
    )
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.0.0")
    let initial = service.sessionSnapshot()
    let search = SearchViewModel(apiService: service)
    search.searchType = .resource
    search.query = "sample"
    await search.autoSearch()
    try await waitUntil { !search.isLoading }
    XCTAssertEqual(search.resourceErrorMessage, "服务器暂时不可用，请稍后再试")

    await stub.waitForRequest(path: "/api/v1/user/current", count: 2)
    await stub.setCurrentUserFailure(statusCode: nil)
    let refresh = Task { try await service.fixtureManager.reloginStoredSession() }
    await stub.waitForLoginRequest()
    let paths = await stub.requestPaths()
    XCTAssertEqual(paths, [
      "/api/v1/search/title/stream", "/api/v1/user/current", "/api/v1/user/current", "/api/v1/login/access-token",
    ])

    // 登录保持在途，等重试真正收尾后再允许登录提交。
    XCTAssertTrue(service.isAuthenticationRetryScheduledForTesting)
    await stub.releaseCurrentUserResponses()
    try await waitUntil { !service.isAuthenticationRetryScheduledForTesting }
    XCTAssertTrue(service.isSessionUnchanged(from: initial))
    await stub.releaseLoginResponses()
    _ = try await refresh.value
    XCTAssertEqual(service.token, "fresh-token")
  }

  func testPagedSearchReaderUnauthorizedReopensOnceAfterLogin() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/search/title")
    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(statusCode: 403)
    await SessionRefreshURLProtocol.stub.setResourceCookie("MoviePilot=h.eyJwdXJwb3NlIjoicmVzb3VyY2UifQ.new")
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "expired-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    service.setStoredCredentialsForTesting(username: "account-a", password: "password")

    var events: [String] = []
    try await service.readResourceSearchPage(
      query: ResourceSearchQuery(keyword: "a"), source: nil, page: 0, maximumEventBytes: { 8192 }
    ) { event, _ in
      if let text = event.text { events.append(text) }
    }
    XCTAssertEqual(events, ["恢复后的搜索"])

    XCTAssertEqual(service.token, "fresh-token")
    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/search/title/stream" }.count, 2)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/user/current" }.count, 1)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/login/access-token" }.count, 1)
  }

  func testAmbiguousCurrentUserProbeForbiddenStaysAuthenticationChallenge() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath(
      "/api/v1/dashboard/storage",
      statusCode: 403
    )
    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(
      statusCode: 403,
      json: #"{"detail":"无法识别的认证响应"}"#
    )
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = Token(
      access_token: "valid-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true, "subscribe": false, "manage": false],
      user_id: 1,
      user_name: "token-only-user",
      avatar: nil
    )
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )

    do {
      _ = try await service.fetchStorage()
      XCTFail("Expected an unresolved authentication challenge")
    } catch APIError.authenticationChallenge(let statusCode, _) {
      XCTAssertEqual(statusCode, 403)
    } catch APIError.confirmedForbidden {
      XCTFail("无法确认认证状态的 403 不能当成业务权限拒绝")
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(service.token, "valid-token")
    XCTAssertNil(service.fixtureManager.loginDraft)
    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/user/current" }.count, 1)
    XCTAssertFalse(paths.contains("/api/v1/login/access-token"))
  }

  func testCurrentUserChallengeDistinguishesSchemesAndConfirmedVersions() throws {
    let url = try XCTUnwrap(URL(string: "https://session-refresh-tests.local/api/v1/user/current"))
    func challenge(_ code: Int, _ header: String, _ messages: [String] = []) throws -> MPAuthenticationChallenge {
      let response = try XCTUnwrap(HTTPURLResponse(
        url: url, statusCode: code, httpVersion: nil, headerFields: ["WWW-Authenticate": header]))
      return MPAuthenticationChallenge(response: response, messages: messages)
    }
    let bearer = try challenge(401, #"Basic realm="a, \"b\"", bEaReR realm="mp", error="invalid_token""#)
    let basic = try challenge(401, #"Basic realm="proxy, Bearer access required""#, ["Not authenticated"])
    let legacy = try challenge(403, "Bearer", ["无法读取用户资料", "Token校验不通过"])
    let denied = try challenge(403, "Bearer", ["用户权限不足"])
    let v3 = BackendVersion("v3.0.0")
    for version in [BackendVersion("v2.15.6"), .unknown, v3.pending, v3.afterRefreshFailure] {
      let policy = AccessPolicy(user: nil, version: version)
      XCTAssertEqual(CredentialRejection(currentUser: bearer, policy: policy), .credentialRejected)
      XCTAssertEqual(CredentialRejection(currentUser: basic, policy: policy), .noConclusion)
      XCTAssertEqual(CredentialRejection(currentUser: legacy, policy: policy), .credentialRejected)
      XCTAssertEqual(CredentialRejection(currentUser: denied, policy: policy), .noConclusion)
    }
    let policy = AccessPolicy(user: nil, version: v3)
    XCTAssertEqual(CredentialRejection(currentUser: bearer, policy: policy), .credentialRejected)
    XCTAssertEqual(CredentialRejection(currentUser: basic, policy: policy), .noConclusion)
    XCTAssertEqual(CredentialRejection(currentUser: legacy, policy: policy), .businessRejected)
    XCTAssertEqual(CredentialRejection(currentUser: denied, policy: policy), .businessRejected)
  }

  /// v3 改了管理员标记后 `/user/current` 返回带 Bearer 头的 401「令牌身份或权限上下文不匹配」。
  /// 这句话不在旧文案名单里，带 Bearer 质询的 401 仍要重新登录。
  func testCurrentUserBearerChallengeReloginsWithoutConfirmedVersion() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/dashboard/storage")
    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(
      statusCode: 401,
      json: #"{"detail":"令牌身份或权限上下文不匹配"}"#,
      headers: ["WWW-Authenticate": "Bearer"]
    )
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "stale-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    service.setStoredCredentialsForTesting(username: "account-a", password: "saved-password")
    service.authenticationRetryDelaysForTesting = []
    // 用例名里的「未确认版本」是判定 401 的前提，失败时要先看到这一条。
    XCTAssertNil(service.backendVersion.confirmed)

    let storage = try await service.fetchStorage()
    XCTAssertEqual(storage.total_storage, 100)

    XCTAssertEqual(service.token, "fresh-token")
    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/user/current" }.count, 1)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/login/access-token" }.count, 1)
  }

  /// 没有 Bearer 质询头的 401 可能是反代的 Basic 认证或 HTML 错误页：不重登、不清会话，
  /// 也不能把保存的密码发出去。正文即使还在旧文案名单里也不作数。
  func testCurrentUserUnauthorizedWithoutBearerChallengeNeverSendsPassword() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    // 反代的 Basic 认证、正文不是 JSON 的 HTML 错误页，以及版本已确认的同一个 401：
    // 401 只看 Bearer 质询头，不看版本。
    let unauthorizedPage =
      "<html><head><title>401 Authorization Required</title></head><body>proxy</body></html>"
    let proxyFixtures: [(headers: [String: String], body: String, backendVersion: String?)] = [
      ([:], #"{"detail":"token校验不通过"}"#, nil),
      (["WWW-Authenticate": #"Basic realm="proxy""#], #"{"detail":"token校验不通过"}"#, nil),
      (["WWW-Authenticate": #"Basic realm="proxy, Bearer access required""#], "{}", "v3.3.5"),
      (["WWW-Authenticate": #"Basic realm="a \", Bearer, proxy""#], "{}", nil),
      (["WWW-Authenticate": #"Digest realm="proxy", bearer = "value""#], "{}", nil),
      (["Content-Type": "text/html"], unauthorizedPage, nil),
      ([:], #"{"detail":"token校验不通过"}"#, "v3.3.5"),
    ]
    for fixture in proxyFixtures {
      let label = "\(fixture.headers) \(fixture.backendVersion ?? "版本未知")"
      await SessionRefreshURLProtocol.stub.reset()
      await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/dashboard/storage")
      await SessionRefreshURLProtocol.stub.setCurrentUserFailure(
        statusCode: 401,
        json: fixture.body,
        headers: fixture.headers
      )
      let sessionRoot = APIService.isolatedManager()
      var service: APIService { sessionRoot.current }
      let snapshot = SystemSessionServiceSnapshot.capture(service: service)
      defer { snapshot.restore(to: service) }
      let user = sessionToken(userId: 1, accessToken: "stale-token", userName: "account-a")
      service.replaceSessionForTesting(
        baseURL: "https://session-refresh-tests.local",
        token: user.access_token,
        currentUser: user
      )
      service.setStoredCredentialsForTesting(username: "account-a", password: "saved-password")
      if let version = fixture.backendVersion {
        service.settingsForTesting = GlobalSettings(BACKEND_VERSION: version)
      }
      service.authenticationRetryDelaysForTesting = []

      do {
        _ = try await service.fetchStorage()
        XCTFail("Expected an unresolved authentication challenge: \(label)")
      } catch APIError.authenticationChallenge(let statusCode, _) {
        XCTAssertEqual(statusCode, 401, label)
      } catch {
        XCTFail("Unexpected error: \(error)")
      }

      XCTAssertEqual(service.token, "stale-token", label)
      XCTAssertNil(service.fixtureManager.loginDraft)
      let paths = await SessionRefreshURLProtocol.stub.requestPaths()
      XCTAssertEqual(paths.filter { $0 == "/api/v1/user/current" }.count, 1, label)
      XCTAssertFalse(
        paths.contains("/api/v1/login/access-token"), "无定论的 401 不能把密码发给反代：\(label)")
    }
  }

  func testCurrentUserForbiddenOnConfirmedV3IsNotTheOriginalEndpointRejection() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/dashboard/storage")
    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(
      statusCode: 403, json: #"{"detail_i18n":"无法读取用户资料","detail":"token校验不通过"}"#)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "stale-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    service.setStoredCredentialsForTesting(username: "account-a", password: "saved-password")
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.5")
    service.authenticationRetryDelaysForTesting = []
    XCTAssertNotNil(service.backendVersion.confirmed)

    do {
      _ = try await service.fetchStorage()
      XCTFail("探测失败不能返回存储信息")
    } catch let failure as AuthenticationRecoveryFailure {
      XCTAssertEqual(failure.message, "无法读取用户资料")
      guard case APIError.confirmedForbidden(403, _) = failure.underlying else {
        return XCTFail("应保留探测接口的业务拒绝结论")
      }
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(service.token, "stale-token")
    XCTAssertNil(service.fixtureManager.loginDraft)
    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/user/current" }.count, 1)
    XCTAssertFalse(paths.contains("/api/v1/login/access-token"), "已确认 v3 的 403 不能触发重登")
  }

  func testAutomaticReloginNetworkFailureKeepsSessionAndCredentials() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/dashboard/storage")
    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(statusCode: 403)
    await SessionRefreshURLProtocol.stub.setLoginTransportError(.notConnectedToInternet)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "expired-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    service.setStoredCredentialsForTesting(username: "account-a", password: "saved-password")

    do {
      _ = try await service.fetchStorage()
      XCTFail("Expected the network failure")
    } catch APIError.networkError(let error) {
      XCTAssertEqual((error as? URLError)?.code, .notConnectedToInternet)
    } catch {
      XCTFail("Unexpected error: \(error)")
    }

    XCTAssertEqual(service.token, "expired-token")
    XCTAssertEqual(service.currentUser?.user_name, "account-a")
    XCTAssertNil(service.fixtureManager.loginDraft)
  }

  func testLoginThrottlingPreservesSessionAndAllowsRecoveryAcrossEntryPoints() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    let messages = [
      "登录尝试过于频繁，请稍后重试",
      "Too many login attempts, please try again later",
      "登入嘗試過於頻繁，請稍後重試",
    ]
    for message in messages {
      for entry in ["login", "automatic"] {
        await SessionRefreshURLProtocol.stub.reset()
        await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/dashboard/storage")
        await SessionRefreshURLProtocol.stub.setCurrentUserFailure(statusCode: 403)
        await SessionRefreshURLProtocol.stub.setLoginFailure(
          statusCode: 429,
          json: "{\"success\":false,\"message\":\"\(message)\",\"data\":null}",
          headers: ["Retry-After": "30"]
        )
        let sessionRoot = APIService.isolatedManager()
        var service: APIService { sessionRoot.current }
        let snapshot = SystemSessionServiceSnapshot.capture(service: service)
        defer { snapshot.restore(to: service) }
        let user = sessionToken(userId: 1, accessToken: "expired-token", userName: "test-user")
        service.replaceSessionForTesting(
          baseURL: "https://session-refresh-tests.local",
          token: user.access_token,
          currentUser: user
        )
        service.setStoredCredentialsForTesting(username: "test-user", password: "saved-password")

        do {
          if entry == "automatic" {
            _ = try await service.fetchStorage()
          } else {
            _ = try await sessionRoot.login(username: "test-user", password: "saved-password")
          }
          XCTFail("Expected login throttling: \(entry), \(message)")
        } catch APIError.httpStatus(429, let reason, let retryAfter) {
          XCTAssertEqual(reason, message)
          XCTAssertNotNil(retryAfter)
        } catch {
          XCTFail("Unexpected error: \(error)")
        }

        XCTAssertEqual(service.token, "expired-token", entry)
        XCTAssertEqual(service.currentUser?.user_name, "test-user", entry)
        XCTAssertEqual(service.baseURL, "https://session-refresh-tests.local", entry)
        XCTAssertNil(service.fixtureManager.loginDraft, entry)
        let paths = await SessionRefreshURLProtocol.stub.requestPaths()
        XCTAssertEqual(paths.filter { $0 == "/api/v1/login/access-token" }.count, 1, entry)

        // 本实例的自动换票共享 Retry-After。独立候选登录不改变原会话的预算。
        await SessionRefreshURLProtocol.stub.setLoginFailure(statusCode: nil)
        if entry != "login" {
          do {
            _ = try await service.fixtureManager.reloginStoredSession()
            XCTFail("限流期间不应重新登录")
          } catch APIError.httpStatus(429, _, _) {}
          await service.verifyAccount(.foreground)
          let throttled = await SessionRefreshURLProtocol.stub.requestPaths()
          XCTAssertEqual(throttled.filter { $0 == "/api/v1/login/access-token" }.count, 1)
          XCTAssertEqual(throttled.filter { $0 == "/api/v1/user/current" }.count, 1)
          service.authRecovery.nowForTesting = { Date().addingTimeInterval(31) }
        }
        let recovered = try await service.fixtureManager.reloginStoredSession()
        XCTAssertEqual(recovered.access_token, "fresh-token", entry)
        XCTAssertEqual(service.token, "fresh-token", entry)
        XCTAssertNil(service.fixtureManager.loginDraft, entry)
      }
    }
  }

  func testAutomaticReloginRecognizesCredentialRejectionAcrossBackendLanguagesAndFields()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    let fixtures: [(label: String, json: String)] = [
      ("简体中文", #"{"detail":"用户名或密码错误"}"#),
      ("English", #"{"message":"Incorrect username or password"}"#),
      ("繁體中文", #"{"detail_i18n":"使用者名稱或密碼錯誤"}"#),
      (
        "未知翻译字段不遮蔽原始字段",
        #"{"message_i18n":"Unrecognized localized response","message":"用户名或密码错误"}"#
      ),
    ]

    for fixture in fixtures {
      await SessionRefreshURLProtocol.stub.reset()
      await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/dashboard/storage")
      await SessionRefreshURLProtocol.stub.setCurrentUserFailure(statusCode: 403)
      await SessionRefreshURLProtocol.stub.setLoginFailure(
        statusCode: 401,
        json: fixture.json
      )

      let sessionRoot = APIService.isolatedManager()
      var service: APIService { sessionRoot.current }
      let snapshot = SystemSessionServiceSnapshot.capture(service: service)
      do {
        defer { snapshot.restore(to: service) }
        let user = sessionToken(
          userId: 1,
          accessToken: "expired-token",
          userName: "account-a"
        )
        service.replaceSessionForTesting(
          baseURL: "https://session-refresh-tests.local",
          token: user.access_token,
          currentUser: user
        )
        service.setStoredCredentialsForTesting(
          username: "account-a",
          password: "saved-password"
        )

        do {
          _ = try await service.fetchStorage()
          XCTFail("Expected reauthentication for fixture: \(fixture.label)")
        } catch is CancellationError {}

        XCTAssertNil(service.token, fixture.label)
        XCTAssertEqual(service.fixtureManager.loginDraft?.reason, .credentialsRejected, fixture.label)
        XCTAssertEqual(service.fixtureManager.loginDraft?.username, "account-a", fixture.label)
        XCTAssertEqual(service.fixtureManager.loginDraft?.password, "saved-password", fixture.label)
      }
    }
  }

  func testRepeatedAmbiguousCurrentUserChallengesNotifyOnceAndResetAfterRecovery()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(
      statusCode: 403,
      json: #"{"detail":"无法识别的认证响应"}"#
    )
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = Token(
      access_token: "active-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true, "subscribe": false, "manage": false],
      user_id: 1,
      user_name: "token-only-user",
      avatar: nil
    )
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )

    let notifications = NotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .authenticationNeedsAttention,
      object: nil,
      queue: nil
    ) { _ in
      notifications.increment()
    }
    defer { NotificationCenter.default.removeObserver(observer) }
    let notificationManager = NotificationManager(manager: service.fixtureManager)

    for attempt in 1...4 {
      await service.refreshCurrentUserForStartup()
      XCTAssertEqual(notifications.count(), attempt < 3 ? 0 : 1)
    }

    try await waitUntil { notificationManager.isShowing }
    XCTAssertEqual(
      notificationManager.message,
      "登录状态多次验证失败，下次操作时会自动重试。若仍失败，请检查服务器连接或退出后重新登录。"
    )
    XCTAssertEqual(service.token, "active-token")
    XCTAssertNil(service.fixtureManager.loginDraft)

    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(statusCode: nil)
    await service.refreshCurrentUserForStartup()
    XCTAssertEqual(service.currentUser?.user_name, "token-only-user")

    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(
      statusCode: 403,
      json: #"{"detail":"无法识别的认证响应"}"#
    )
    await service.refreshCurrentUserForStartup()
    await service.refreshCurrentUserForStartup()
    XCTAssertEqual(notifications.count(), 1)
    await service.refreshCurrentUserForStartup()
    XCTAssertEqual(notifications.count(), 2)
  }

  func testRepeatedUnrecognizedLogin401DoesNotCountAsCurrentUserChallenge() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setLoginFailure(
      statusCode: 401,
      json: #"{"detail":"Unknown authentication response"}"#
    )
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "active-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://account-a.local",
      token: user.access_token,
      currentUser: user
    )

    let notifications = NotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .authenticationNeedsAttention,
      object: nil,
      queue: nil
    ) { _ in
      notifications.increment()
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    for _ in 1...4 {
      do {
        _ = try await sessionRoot.login(
          username: "candidate",
          password: "password",
          serverURL: "https://session-refresh-tests.local"
        )
        XCTFail("Expected an unrecognized login challenge")
      } catch APIError.httpStatus(401, _, _) {}
      XCTAssertEqual(notifications.count(), 0, "登录接口的 401 不能算作 /user/current 无定论")
    }

    XCTAssertEqual(service.baseURL, "https://account-a.local")
    XCTAssertEqual(service.token, "active-token")
    XCTAssertEqual(service.currentUser?.user_name, "account-a")
    XCTAssertNil(service.fixtureManager.loginDraft)
  }

  func testRepeatedAutomaticLogin401DoesNotCountAsCurrentUserChallenge()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/dashboard/storage")
    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(statusCode: 403)
    await SessionRefreshURLProtocol.stub.setLoginFailure(
      statusCode: 401,
      json: #"{"detail":"Unknown authentication response"}"#
    )
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "expired-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    service.setStoredCredentialsForTesting(username: "account-a", password: "saved-password")

    let notifications = NotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .authenticationNeedsAttention,
      object: nil,
      queue: nil
    ) { _ in
      notifications.increment()
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    do {
      _ = try await service.fetchStorage()
      XCTFail("应报告自动重登失败")
    } catch APIError.httpStatus(401, _, _) {}
    for _ in 2...4 {
      await service.refreshCurrentUserForStartup()
      XCTAssertEqual(notifications.count(), 0, "登录接口的 401 不能算作 /user/current 无定论")
    }
    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/dashboard/storage" }.count, 1)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/user/current" }.count, 1, "明确拒绝后不再重用原凭据")
    XCTAssertEqual(paths.filter { $0 == "/api/v1/login/access-token" }.count, 4)
    XCTAssertTrue(service.session.ownership.pending)

    XCTAssertEqual(service.token, "expired-token")
    XCTAssertEqual(service.currentUser?.user_name, "account-a")
    XCTAssertNil(service.fixtureManager.loginDraft)
  }

  func testStaleCredentialRejectionCannotResetNewSessionAuthenticationWarningState()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(
      statusCode: 403,
      json: #"{"detail":"无法识别的认证响应"}"#
    )
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let accountA = sessionToken(userId: 1, accessToken: "account-a-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: accountA.access_token,
      currentUser: accountA
    )

    await service.refreshCurrentUserForStartup()
    await service.refreshCurrentUserForStartup()

    await SessionRefreshURLProtocol.stub.setLoginFailure(statusCode: 401)
    await SessionRefreshURLProtocol.stub.setHoldLoginResponses(true)
    let staleLogin = Task {
      try await sessionRoot.login(
        username: "candidate",
        password: "wrong-password",
        serverURL: "https://session-refresh-tests.local"
      )
    }
    await SessionRefreshURLProtocol.stub.waitForLoginRequest()

    let accountB = sessionToken(userId: 2, accessToken: "account-b-token", userName: "account-b")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: accountB.access_token,
      currentUser: accountB
    )

    let notifications = NotificationCounter()
    let observer = NotificationCenter.default.addObserver(
      forName: .authenticationNeedsAttention,
      object: nil,
      queue: nil
    ) { _ in
      notifications.increment()
    }
    defer { NotificationCenter.default.removeObserver(observer) }

    await service.refreshCurrentUserForStartup()
    await service.refreshCurrentUserForStartup()

    await SessionRefreshURLProtocol.stub.releaseLoginResponses()
    do {
      _ = try await staleLogin.value
      XCTFail("过期的候选登录不得发布结果")
    } catch is CancellationError {}

    await service.refreshCurrentUserForStartup()
    XCTAssertEqual(notifications.count(), 1)
    XCTAssertEqual(service.token, "account-b-token")
    XCTAssertEqual(service.currentUser?.user_name, "account-b")
    XCTAssertNil(service.fixtureManager.loginDraft)
  }

  func testAutomaticReloginCredentialRejectionPreservesLoginDraft() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/dashboard/storage")
    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(statusCode: 403)
    await SessionRefreshURLProtocol.stub.setLoginFailure(statusCode: 401)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "expired-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    service.setStoredCredentialsForTesting(username: "account-a", password: "old-password")

    do {
      _ = try await service.fetchStorage()
      XCTFail("Expected reauthentication to end the old request")
    } catch is CancellationError {}

    XCTAssertNil(service.token)
    XCTAssertEqual(service.baseURL, "https://session-refresh-tests.local")
    XCTAssertEqual(service.fixtureManager.loginDraft?.username, "account-a")
    XCTAssertEqual(service.fixtureManager.loginDraft?.password, "old-password")
    XCTAssertEqual(service.fixtureManager.loginDraft?.reason, .credentialsRejected)
    let loginViewModel = LoginViewModel(manager: service.fixtureManager)
    XCTAssertEqual(loginViewModel.serverURL, "https://session-refresh-tests.local")
    XCTAssertEqual(loginViewModel.username, "account-a")
    XCTAssertEqual(loginViewModel.password, "old-password")
    XCTAssertNil(loginViewModel.errorMessage)
  }

  func testLoginPageStartsWithEmptyAddressUntilOneIsSaved() {
    let root = APIService.isolatedManager()
    XCTAssertEqual(LoginViewModel(manager: root).serverURL, "", "没保存过地址时显示示例，不用先删掉填好的文字")
    root.current.replaceSessionForTesting(baseURL: "http://192.168.1.1:3000", token: nil, currentUser: nil)
    XCTAssertEqual(LoginViewModel(manager: root).serverURL, "http://192.168.1.1:3000")
  }

  func testAutomaticReloginMFARequirementExitsWithUnsupportedNotice() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/dashboard/storage")
    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(statusCode: 403)
    await SessionRefreshURLProtocol.stub.setLoginFailure(
      statusCode: 401,
      json: #"{"detail":"需要二次验证","mfa_methods":["otp"]}"#,
      headers: ["X-MFA-Required": "true"]
    )
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "expired-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    service.setStoredCredentialsForTesting(username: "account-a", password: "saved-password")

    do {
      _ = try await service.fetchStorage()
      XCTFail("Expected MFA reauthentication")
    } catch is CancellationError {}

    XCTAssertNil(service.token)
    XCTAssertEqual(service.fixtureManager.loginDraft?.username, "account-a")
    XCTAssertEqual(service.fixtureManager.loginDraft?.password, "saved-password")
    XCTAssertEqual(service.fixtureManager.loginDraft?.reason, .mfaUnsupported)
    let loginViewModel = LoginViewModel(manager: service.fixtureManager)
    XCTAssertEqual(loginViewModel.errorMessage, "当前账号已开启 MFA，TV 端暂不支持，请关闭 MFA 后重试", "被自动退回登录页时也要说明原因")

    let didLogin = await loginViewModel.login()
    XCTAssertFalse(didLogin)
    XCTAssertEqual(
      loginViewModel.errorMessage,
      "当前账号已开启 MFA，TV 端暂不支持，请关闭 MFA 后重试"
    )

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setLoginFailure(statusCode: 401)
    let rejectedRetry = await loginViewModel.login()

    XCTAssertFalse(rejectedRetry)
    XCTAssertEqual(loginViewModel.errorMessage, "用户名或密码错误")
    XCTAssertEqual(service.fixtureManager.loginDraft?.reason, .credentialsRejected)
  }

  func testSuccessfulPasswordLoginAcceptsAuthenticatedUserWithoutFeaturePermissions()
    async throws
  {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setLoginNoAccessibleFeatureResponse(true)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let token = try await sessionRoot.login(
      username: "limited",
      password: "password",
      serverURL: "https://session-refresh-tests.local"
    )

    XCTAssertEqual(token.user_name, "locked")
    XCTAssertEqual(service.currentUser?.user_name, "locked")
    XCTAssertNotNil(service.token)
    XCTAssertFalse(service.currentUser?.hasLoginAccessibleFeature == true)
  }

  func testFailedAutomaticReloginRequiresPrefilledReauthentication() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath(
      "/api/v1/system/global/user",
      statusCode: 403
    )
    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(statusCode: 403)
    await SessionRefreshURLProtocol.stub.setLoginFailure(statusCode: 401)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "forbidden-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    service.setStoredCredentialsForTesting(username: "account-a", password: "wrong-password")

    do {
      _ = try await service.fetchSettings()
      XCTFail("Expected logout to cancel the stale settings load")
    } catch is CancellationError {
      // Expected: failed automatic login logs out and invalidates the old request.
    }

    XCTAssertNil(service.token)
    XCTAssertEqual(service.fixtureManager.loginDraft?.serverURL, "https://session-refresh-tests.local")
    XCTAssertEqual(service.fixtureManager.loginDraft?.username, "account-a")
    XCTAssertEqual(service.fixtureManager.loginDraft?.password, "wrong-password")
    XCTAssertEqual(service.fixtureManager.loginDraft?.reason, .credentialsRejected)
    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/system/global/user" }.count, 1)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/login/access-token" }.count, 1)
  }

  func testUnauthorizedWithoutStoredCredentialsRequiresReauthentication() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/dashboard/storage")
    await SessionRefreshURLProtocol.stub.setCurrentUserFailure(statusCode: 403)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let user = sessionToken(userId: 1, accessToken: "expired-token", userName: "account-a")
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: user.access_token,
      currentUser: user
    )
    service.setStoredCredentialsForTesting(username: nil, password: nil)

    do {
      _ = try await service.fetchStorage()
      XCTFail("Expected an unauthorized response")
    } catch is CancellationError {}

    XCTAssertNil(service.token)
    XCTAssertEqual(service.fixtureManager.loginDraft?.serverURL, "https://session-refresh-tests.local")
    XCTAssertEqual(service.fixtureManager.loginDraft?.username, "account-a")
    XCTAssertNil(service.fixtureManager.loginDraft?.password)
    XCTAssertEqual(service.fixtureManager.loginDraft?.reason, .missingCredentials)
    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/dashboard/storage" }.count, 1)
    XCTAssertFalse(paths.contains("/api/v1/login/access-token"))
  }

  func testStoredReloginKeepsAuthenticatedAccountWithoutAccessibleFeature() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setLoginNoAccessibleFeatureResponse(true)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: "stale-token",
      currentUser: sessionToken(
        userId: 2,
        accessToken: "stale-token",
        userName: "test-user"
      )
    )
    service.setStoredCredentialsForTesting(username: "test-user", password: "test-password")

    _ = try? await service.fixtureManager.reloginStoredSession()

    XCTAssertEqual(service.token, "fresh-token")
    XCTAssertEqual(service.currentUser?.user_name, "locked")
    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/login/access-token" }.count, 1)
  }

  func testStoredReloginRequiresReauthenticationWhenCredentialsAreRejected() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setLoginFailure(statusCode: 401)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let currentUser = sessionToken(
      userId: 1,
      accessToken: "stale-token",
      userName: "test-user"
    )
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: currentUser.access_token,
      currentUser: currentUser
    )
    service.setStoredCredentialsForTesting(username: "test-user", password: "wrong-password")

    _ = try? await service.fixtureManager.reloginStoredSession()

    XCTAssertNil(service.token)
    XCTAssertNil(service.currentUser)
    XCTAssertEqual(service.fixtureManager.loginDraft?.serverURL, "https://session-refresh-tests.local")
    XCTAssertEqual(service.fixtureManager.loginDraft?.username, "test-user")
    XCTAssertEqual(service.fixtureManager.loginDraft?.password, "wrong-password")
    XCTAssertEqual(service.fixtureManager.loginDraft?.reason, .credentialsRejected)
    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/login/access-token" }.count, 1)
  }

  func testStoredReloginRequiresReauthenticationWhenMFAIsRequired() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setLoginFailure(
      statusCode: 401,
      json: #"{"detail":"需要二次验证","mfa_methods":["otp"]}"#,
      headers: ["X-MFA-Required": "true"]
    )
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let currentUser = sessionToken(
      userId: 1,
      accessToken: "stale-token",
      userName: "test-user"
    )
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: currentUser.access_token,
      currentUser: currentUser
    )
    service.setStoredCredentialsForTesting(username: "test-user", password: "saved-password")

    _ = try? await service.fixtureManager.reloginStoredSession()

    XCTAssertNil(service.token)
    XCTAssertNil(service.currentUser)
    XCTAssertEqual(service.fixtureManager.loginDraft?.username, "test-user")
    XCTAssertEqual(service.fixtureManager.loginDraft?.password, "saved-password")
    XCTAssertEqual(service.fixtureManager.loginDraft?.reason, .mfaUnsupported)
  }

  func testSystemStorageDescriptionTracksSessionLogoutWithoutManualRefresh() {
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }
    let currentUser = sessionToken(
      userId: 1,
      accessToken: "stored-token",
      userName: "test-user"
    )
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: currentUser.access_token,
      currentUser: currentUser
    )

    let viewModel = SystemViewModel(apiService: service)
    XCTAssertNotEqual(viewModel.storageDescription, "未登录")

    service.fixtureManager.logout()

    XCTAssertEqual(viewModel.storageDescription, "未登录")
  }

  func testSilentValidationCannotInvalidateHeldCandidateRelogin() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/user/current")
    await SessionRefreshURLProtocol.stub.setHoldUnauthorizedResponses(true)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let currentUser = sessionToken(
      userId: 1,
      accessToken: "stale-token",
      userName: "test-user"
    )
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: currentUser.access_token,
      currentUser: currentUser
    )
    service.setStoredCredentialsForTesting(username: "test-user", password: "test-password")

    service.validateTokenSilently()
    await SessionRefreshURLProtocol.stub.waitForRequest(path: "/api/v1/user/current")

    await SessionRefreshURLProtocol.stub.setHoldLoginResponses(true)
    let reloginTask = Task { try await service.fixtureManager.reloginStoredSession() }
    await SessionRefreshURLProtocol.stub.waitForLoginRequest()

    await SessionRefreshURLProtocol.stub.releaseUnauthorizedResponses()
    try await Task.sleep(nanoseconds: 50_000_000)
    XCTAssertEqual(service.token, "stale-token")
    XCTAssertEqual(service.currentUser?.user_id, 1)

    service.validateTokenSilently()
    try await Task.sleep(nanoseconds: 20_000_000)
    let heldPaths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(heldPaths.filter { $0 == "/api/v1/user/current" }.count, 1)

    await SessionRefreshURLProtocol.stub.releaseLoginResponses()
    let refreshed = try await reloginTask.value
    XCTAssertEqual(refreshed.access_token, "fresh-token")
    XCTAssertEqual(service.token, "fresh-token")
    XCTAssertEqual(service.currentUser?.user_id, 1)
  }

  func testSystemInfoDoesNotFallBackUnderANewerAccount() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(SessionRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(SessionRefreshURLProtocol.self) }

    await SessionRefreshURLProtocol.stub.reset()
    await SessionRefreshURLProtocol.stub.setUnauthorizedPath("/api/v1/system/env")
    await SessionRefreshURLProtocol.stub.setHoldUnauthorizedResponses(true)
    let sessionRoot = APIService.isolatedManager()
    var service: APIService { sessionRoot.current }
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    let accountA = Token(
      access_token: "account-a-token",
      token_type: "bearer",
      super_user: FlexibleBool(true),
      permissions: nil,
      user_id: 1,
      user_name: "account-a",
      avatar: nil
    )
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: accountA.access_token,
      currentUser: accountA
    )

    let viewModel = SystemViewModel(apiService: service)
    let loadTask = Task { await viewModel.loadSystemInfo() }
    await SessionRefreshURLProtocol.stub.waitForRequest(path: "/api/v1/system/env")

    let accountB = sessionToken(
      userId: 2,
      accessToken: "account-b-token",
      userName: "account-b"
    )
    service.replaceSessionForTesting(
      baseURL: "https://session-refresh-tests.local",
      token: accountB.access_token,
      currentUser: accountB
    )
    await SessionRefreshURLProtocol.stub.releaseUnauthorizedResponses()
    await loadTask.value

    let paths = await SessionRefreshURLProtocol.stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/system/env" }.count, 1)
    XCTAssertFalse(paths.contains("/api/v1/system/global"))
    XCTAssertEqual(service.currentUser?.user_id, 2)
  }

  func testLoginRequestDoesNotReuseExistingAuthorizationOrCookie() async throws {
    let stub = SessionRefreshURLProtocol.stub
    await stub.reset()
    await stub.setResourceCookie("resource_cookie=account-a")
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}"#)
    await stub.respond("/system/global", json: #"{"success":true,"data":{"BACKEND_VERSION":"v3.3.5"}}"#)
    let manager = makeProductionSessionManager()
    let server = "https://session-refresh-tests.local"

    _ = try await manager.login(username: "account-a", password: "password", serverURL: server)
    XCTAssertEqual(manager.current.token, "fresh-token")
    XCTAssertEqual(manager.current.sessionCookies.map(\.value), ["account-a"])

    await stub.respond(
      "/login/access-token",
      json: #"{"access_token":"account-b-token","token_type":"bearer","user_id":2,"user_name":"account-b","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#,
      headers: ["Set-Cookie": "resource_cookie=account-b; Path=/api/v1; HttpOnly"]
    )
    _ = try await manager.login(username: "account-b", password: "password", serverURL: server)
    XCTAssertEqual(manager.current.token, "account-b-token")
    XCTAssertEqual(manager.current.sessionCookies.map(\.value), ["account-b"])

    let loginPath = "/api/v1/login/access-token"
    let authorization = await stub.header(named: "Authorization", forPath: loginPath)
    let cookie = await stub.header(named: "Cookie", forPath: loginPath)
    XCTAssertNil(authorization)
    XCTAssertNil(cookie)
    let loginRequests = await stub.requestPaths().filter { $0 == loginPath }
    XCTAssertEqual(loginRequests.count, 2)
  }

  func testNewAccountOnSameServerDoesNotInheritPreviousConfirmedVersion() async throws {
    let stub = SessionRefreshURLProtocol.stub
    await stub.reset()
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}"#)
    await stub.respond("/system/global", json: #"{"success":true,"data":{"BACKEND_VERSION":"v3.3.5"}}"#)
    await stub.respond(
      "/login/access-token",
      json: #"{"access_token":"account-a-token","token_type":"bearer","user_id":1,"user_name":"account-a","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#
    )
    let manager = makeProductionSessionManager()
    let server = "https://session-refresh-tests.local"

    _ = try await manager.login(username: "account-a", password: "password", serverURL: server)
    let previous = manager.current
    XCTAssertEqual(previous.backendVersion, BackendVersion("v3.3.5"))

    await stub.respond(
      "/login/access-token",
      json: #"{"access_token":"account-b-token","token_type":"bearer","user_id":2,"user_name":"account-b","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#
    )
    await stub.respond("/system/global", status: 500)
    _ = try await manager.login(username: "account-b", password: "password", serverURL: server)

    XCTAssertFalse(manager.current === previous)
    XCTAssertFalse(previous.isValid)
    XCTAssertEqual(manager.current.currentUser?.user_id, 2)
    XCTAssertEqual(manager.current.backendVersion, .unknown)
  }

  func testUnknownVersion403TokenFailureReloginsAndReplaysReadOnce() async throws {
    let stub = SessionRefreshURLProtocol.stub
    await stub.reset()
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}"#)
    await stub.respond("/system/global", json: #"{"success":true,"data":{}}"#)
    await stub.respond(
      "/login/access-token",
      json: #"{"access_token":"expired-token","token_type":"bearer","user_id":1,"user_name":"account-a","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#
    )
    let manager = makeProductionSessionManager()
    let server = "https://session-refresh-tests.local"

    _ = try await manager.login(username: "account-a", password: "password", serverURL: server)
    XCTAssertEqual(manager.current.backendVersion, .unknown)
    await stub.setUnauthorizedPath("/api/v1/dashboard/storage", statusCode: 403)
    await stub.setCurrentUserFailure(statusCode: 403, json: #"{"detail":"token校验不通过"}"#)
    await stub.respond(
      "/login/access-token",
      json: #"{"access_token":"fresh-token","token_type":"bearer","user_id":1,"user_name":"account-a","super_user":false,"permissions":{"discovery":true,"search":true,"subscribe":true,"manage":true}}"#
    )

    let storage = try await manager.current.fetchStorage()

    XCTAssertEqual(storage.used_storage, 40)
    XCTAssertEqual(manager.current.token, "fresh-token")
    let paths = await stub.requestPaths()
    XCTAssertEqual(paths.filter { $0 == "/api/v1/dashboard/storage" }.count, 2)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/login/access-token" }.count, 2)
    XCTAssertEqual(paths.filter { $0 == "/api/v1/user/current" }.count, 1)
  }

  func testPlaybackGateUsesPublishedSessionVersionBeforeSettingsCatchUp() async throws {
    let stub = SessionRefreshURLProtocol.stub
    await stub.reset()
    await stub.respond("/widget/context", json: #"{"success":true,"data":{"owner":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}"#)
    await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"v3.2.5"}"#)
    await stub.respond("/system/global/user", json: "{}")
    let manager = makeProductionSessionManager()
    _ = try await manager.login(username: "test-user", password: "password", serverURL: "https://session-refresh-tests.local")
    let api = manager.current
    let model = SystemViewModel(apiService: api)
    XCTAssertFalse(api.canRequestSuperUserEndpoints)
    XCTAssertFalse(model.backendSupportsInAppPlayback)

    // 在同一次基础设置提交中，版本流先同步发出，随后才发布 settings。
    var previousSettings: [String?] = []
    var availability: [Bool] = []
    let observation = api.backendVersionChanges.sink { _ in
      previousSettings.append(api.settings?.BACKEND_VERSION)
      availability.append(model.backendSupportsInAppPlayback)
    }
    defer { observation.cancel() }
    for version in ["v3.2.6", "v3.3.2", "v3.3.1"] {
      await stub.respond("/system/global", json: #"{"BACKEND_VERSION":"\#(version)"}"#)
      _ = try await api.fetchSettings()
      XCTAssertEqual(api.settings?.BACKEND_VERSION, version)
    }
    XCTAssertEqual(previousSettings, ["v3.2.5", "v3.2.6", "v3.3.2"])
    XCTAssertEqual(availability, [false, true, false])
  }

  private func makeProductionSessionManager() -> SessionManager {
    let suite = "APIServiceSessionTransitionTests.\(UUID().uuidString)"
    addTeardownBlock { UserDefaults().removePersistentDomain(forName: suite) }
    let defaults = UserDefaults(suiteName: suite)!
    let keychain = TestKeychain()
    keychain.canWrite = true
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [SessionRefreshURLProtocol.self]
    return SessionManager(
      store: SessionStore(defaults: defaults, keychain: keychain),
      sessionConfiguration: configuration
    )
  }

}
