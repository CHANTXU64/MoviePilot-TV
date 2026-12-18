import XCTest
import Kingfisher

@testable import MoviePilot_TV

@MainActor
final class SystemSessionBehaviorTests: XCTestCase {
  func testPersistedCurrentUserDefaultsFallbackDoesNotDuplicateAccessToken() {
    let service = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.currentUserForTesting = Token(
      access_token: "sensitive-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true],
      user_name: "fallback-user",
      avatar: nil
    )

    XCTAssertFalse(UserDefaults.standard.string(forKey: "currentUser")?.contains("sensitive-token") ?? false)
  }

  func persistStoredCurrentUserJSON(_ json: String) {
    if !KeychainHelper.shared.save(json, service: "MoviePilot-TV", account: "currentUser") {
      UserDefaults.standard.set(json, forKey: "currentUser")
    }
  }

  func sessionToken(userId: Int, accessToken: String, userName: String) -> Token {
    Token(
      access_token: accessToken,
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true, "search": true, "subscribe": true, "manage": true],
      user_id: userId,
      user_name: userName,
      avatar: nil
    )
  }

  func testAPIServiceLogoutClearsMediaPreloaderCache() async throws {
    let service = APIService.isolatedTestingInstance()
    let snapshot = SystemSessionServiceSnapshot.capture(service: service)
    defer { snapshot.restore(to: service) }

    service.replaceSessionForTesting(
      baseURL: "https://logout.local", token: "cached",
      currentUser: sessionToken(userId: 1, accessToken: "cached", userName: "viewer"))
    let preloader = service.mediaPreloader
    preloader.clearAll()
    defer { preloader.clearAll() }

    let media = MediaInfo(title: "登出缓存清理", type: "collection", collection_id: 9_001)
    _ = preloader.preload(for: media)

    XCTAssertNotNil(preloader.peekTask(for: media))

    service.fixtureManager.logout()

    try await waitUntil {
      preloader.peekTask(for: media) == nil
    }
  }

  /// 失败原因要短到能放进一行，且区分「值得重试」和「该去登录」两类。
  func testWriteFailureSeparatesLocalChecksFromMissingReceipts() {
    for error: APIError in [.requestRejected("订阅已变化"), .invalidURL, .credentialsUnavailable, .backendVersionUnavailable] {
      XCTAssertEqual(APIError.WriteFailure(error), .notSent)
    }
    for error: APIError in [.networkError(URLError(.timedOut)), .invalidResponse("缺少回执"), .unknown] {
      XCTAssertEqual(APIError.WriteFailure(error), .unknown)
    }
    XCTAssertEqual(APIError.WriteFailure(APIError.serverMessage("500: 保存失败")), .businessFailure)
  }

  /// 只有确定没有执行才说“没有执行”，发出后结果不明时先让用户核对。
  func testWriteFeedbackSeparatesNotExecutedFromUnconfirmedResults() {
    func network(_ code: URLError.Code) -> APIError { .networkError(URLError(code)) }
    let recovered = AuthenticationRecoveryFailure(underlying: APIError.httpStatus(statusCode: 404, message: "登录接口不存在"))
    for error: Error in [APIError.writeNotSent, recovered, network(.notConnectedToInternet), network(.cannotConnectToHost)] {
      XCTAssertEqual(APIError.WriteFailure(error), .notSent, "\(error)")
    }
    XCTAssertEqual(APIError.WriteFailure(network(.networkConnectionLost)), .unknown)

    let fallback = "删除失败，请稍后重试。"
    let cases: [(Error, String)] = [
      (APIError.writeNotSent, "登录已自动恢复，这次操作没有执行，请再操作一次"),
      (network(.notConnectedToInternet), "网络连接不可用，这次操作没有执行，请检查网络"),
      (APIError.httpStatus(statusCode: 429, message: nil), "请求过于频繁，这次操作没有执行，请稍后再试"),
      (network(.timedOut), "操作结果暂时无法确认，请刷新后检查"),
      (network(.networkConnectionLost), "操作结果暂时无法确认，请刷新后检查"),
      (APIError.httpStatus(statusCode: 504, message: nil), "操作结果暂时无法确认，请刷新后检查"),
      (AuthenticationRecoveryFailure(underlying: network(.timedOut)), "服务器暂时没有响应，这次操作没有执行，请稍后再试"),
      (recovered, fallback),
      (APIError.serverMessage("订阅不存在"), fallback),
    ]
    for (error, expected) in cases {
      XCTAssertEqual(APIError.failureText(error, fallback: fallback), expected, "\(error)")
    }

    let read = "加载失败，请重试。"
    XCTAssertEqual(APIError.readFailureText(network(.timedOut), fallback: read), "服务器暂时没有响应，请稍后再试")
    XCTAssertEqual(APIError.readFailureText(network(.notConnectedToInternet), fallback: read), "网络连接不可用，请检查网络")
    XCTAssertEqual(APIError.readFailureText(APIError.httpStatus(statusCode: 502, message: nil), fallback: read), "服务器暂时不可用，请稍后再试")
    XCTAssertEqual(APIError.readFailureText(APIError.httpStatus(statusCode: 429, message: nil), fallback: read), "请求过于频繁，请稍后再试")
    XCTAssertEqual(APIError.readFailureText(APIError.serverMessage("没有数据"), fallback: read), read)
  }

  func waitUntil(
    timeout: TimeInterval = 1,
    pollInterval: UInt64 = 10_000_000,
    condition: @escaping @MainActor () -> Bool
  ) async throws {
    let deadline = Date().addingTimeInterval(timeout)

    while Date() < deadline {
      if condition() {
        return
      }
      try await Task.sleep(nanoseconds: pollInterval)
    }

    XCTAssertTrue(condition())
  }

  func restoreUserDefaultsString(_ value: String?, forKey key: String) {
    if let value {
      UserDefaults.standard.set(value, forKey: key)
    } else {
      UserDefaults.standard.removeObject(forKey: key)
    }
  }

  func restoreUserDefaultsArray(_ value: [Any]?, forKey key: String) {
    if let value {
      UserDefaults.standard.set(value, forKey: key)
    } else {
      UserDefaults.standard.removeObject(forKey: key)
    }
  }

  func effectiveCredential(account: String) -> String? {
    KeychainHelper.shared.read(service: "MoviePilot-TV", account: account)
      ?? UserDefaults.standard.string(forKey: account)
  }

  func clearCredential(account: String) {
    _ = KeychainHelper.shared.delete(service: "MoviePilot-TV", account: account)
    UserDefaults.standard.removeObject(forKey: account)
  }
}
