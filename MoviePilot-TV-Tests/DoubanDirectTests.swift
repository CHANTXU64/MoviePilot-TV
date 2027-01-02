import XCTest

@testable import MoviePilot_TV

/// TV 端用 IMDb 编号搜豆瓣：只认「tt + 数字」，有且只有一条影视条目才采用；
/// 网络、服务失败或认不出的回包抛错，由调用方回落名称识别。
final class DoubanDirectTests: XCTestCase {
  private static let shawshank =
    #"{"total":1,"start":0,"count":5,"items":[{"layout":"subject","target":{"id":"1292052","title":"肖申克的救赎","year":"1994"},"target_id":"1292052","target_type":"movie","type_name":"电影"}]}"#
  private static let noItems = #"{"total":0,"start":0,"count":5,"items":[]}"#

  override func setUp() {
    super.setUp()
    DoubanDirectStubURLProtocol.reset()
  }

  override func tearDown() {
    DoubanDirectStubURLProtocol.reset()
    super.tearDown()
  }

  // MARK: - 请求

  /// 签名和后端 `DoubanApi.__sign` 对同一天算出的一致，且结果里的特殊字符必须转义。
  func testSearchRequestCarriesIMDbNumberAndBackendCompatibleSignature() async throws {
    DoubanDirectStubURLProtocol.enqueue(status: 200, body: Self.shawshank)
    // 北京时间 2027-01-02 00:30，UTC 还是前一天。
    let date = Date(timeIntervalSince1970: 1_798_821_000)

    let doubanID = try await makeLookup(now: date).doubanID(forIMDbID: "TT0111161")

    XCTAssertEqual(doubanID, "1292052")
    let call = try XCTUnwrap(DoubanDirectStubURLProtocol.calls.first)
    XCTAssertEqual(DoubanDirectStubURLProtocol.calls.count, 1)
    XCTAssertEqual(call.method, "GET")
    XCTAssertTrue(call.userAgent?.contains("com.douban.frodo") == true)
    let components = try XCTUnwrap(URLComponents(url: call.url, resolvingAgainstBaseURL: false))
    XCTAssertEqual(components.path, "/api/v2/search/weixin")
    let query = Dictionary(uniqueKeysWithValues: (components.queryItems ?? []).map { ($0.name, $0.value) })
    XCTAssertEqual(query["q"], "tt0111161")
    XCTAssertEqual(query["_ts"], "20270102")
    XCTAssertEqual(query["_sig"], "W0sNbi6UT8OTwJ4RkVgwjWB6utc=")
    XCTAssertTrue(components.percentEncodedQuery?.contains("_sig=W0sNbi6UT8OTwJ4RkVgwjWB6utc%3D") == true)
  }

  func testDirectLookupFollowsHTTPRedirect() async throws {
    DoubanDirectStubURLProtocol.setRedirect(
      to: URL(string: "https://frodo.douban.com/next")!, status: 302)
    DoubanDirectStubURLProtocol.enqueue(status: 200, body: Self.shawshank)
    let id = try await makeLookup(timeout: 1).doubanID(forIMDbID: "tt0111161")
    XCTAssertEqual(id, "1292052")
    XCTAssertEqual(DoubanDirectStubURLProtocol.calls.count, 2)
  }

  func testInvalidIMDbIDSkipsNetworkEntirely() async throws {
    let lookup = makeLookup()

    let missingPrefix = try await lookup.doubanID(forIMDbID: "0111161")
    let blank = try await lookup.doubanID(forIMDbID: "   ")

    XCTAssertNil(missingPrefix)
    XCTAssertNil(blank)
    XCTAssertTrue(DoubanDirectStubURLProtocol.calls.isEmpty)
  }

  // MARK: - 选条目

  func testEmptyResultIsMiss() async throws {
    DoubanDirectStubURLProtocol.enqueue(status: 200, body: Self.noItems)

    let doubanID = try await makeLookup().doubanID(forIMDbID: "tt9999999")

    XCTAssertNil(doubanID)
  }

  /// 只看电影和电视剧：同时搜到的书、音乐等不算，也不影响唯一的影视条目。
  func testIgnoresNonVideoItemsAndInvalidIDs() async throws {
    DoubanDirectStubURLProtocol.enqueue(
      status: 200,
      body: #"{"items":[{"type_name":"图书","target":{"id":"1"}},{"type_name":"电视剧","target":{"id":"0"}},{"type_name":"电影"},{"type_name":"电视剧","target":{"id":"30210221"}}]}"#)

    let doubanID = try await makeLookup().doubanID(forIMDbID: "tt9335498")

    XCTAssertEqual(doubanID, "30210221")
  }

  /// 搜到多个不同条目时不猜，交给名称识别。
  func testSeveralDifferentEntriesAreNotGuessed() async throws {
    DoubanDirectStubURLProtocol.enqueue(
      status: 200,
      body: #"{"items":[{"type_name":"电影","target":{"id":"1292052"}},{"type_name":"电视剧","target":{"id":"30210221"}}]}"#)

    let doubanID = try await makeLookup().doubanID(forIMDbID: "tt0111161")

    XCTAssertNil(doubanID)
  }

  // MARK: - 失败

  /// 200 但没有 `items`：是错误说明，抛错而不是当成「没有条目」写负缓存。
  func testUnreadableResponseThrowsInsteadOfCachingMiss() async throws {
    DoubanDirectStubURLProtocol.enqueue(status: 200, body: #"{"msg":"need_login","code":103}"#)
    DoubanDirectStubURLProtocol.enqueue(status: 200, body: Self.shawshank)
    let lookup = makeLookup()

    await assertThrows(.unreadable) { try await lookup.doubanID(forIMDbID: "tt0111161") }
    let retried = try await lookup.doubanID(forIMDbID: "tt0111161")

    XCTAssertEqual(retried, "1292052")
  }

  /// 搜得太密时豆瓣返回 403 要求登录；接口下线时是 404。都不能当成「没有条目」。
  func testErrorStatusPropagatesAndIsNotCached() async throws {
    DoubanDirectStubURLProtocol.enqueue(status: 403, body: #"{"msg":"need_login","code":103}"#)
    DoubanDirectStubURLProtocol.enqueue(status: 404, body: "{}")
    DoubanDirectStubURLProtocol.enqueue(status: 200, body: Self.shawshank)
    let lookup = makeLookup()

    await assertThrows(.status(403)) { try await lookup.doubanID(forIMDbID: "tt0111161") }
    await assertThrows(.status(404)) { try await lookup.doubanID(forIMDbID: "tt0111161") }
    let retried = try await lookup.doubanID(forIMDbID: "tt0111161")

    XCTAssertEqual(retried, "1292052")
  }

  func testTransportFailureMapsToUnreachable() async throws {
    DoubanDirectStubURLProtocol.failWith(URLError(.notConnectedToInternet))
    let lookup = makeLookup()

    await assertThrows(.unreachable) { try await lookup.doubanID(forIMDbID: "tt0111161") }
  }

  // MARK: - 缓存

  func testResolvedIDIsCachedPerIMDbID() async throws {
    DoubanDirectStubURLProtocol.enqueue(status: 200, body: Self.shawshank)
    let lookup = makeLookup()

    let first = try await lookup.doubanID(forIMDbID: "tt0111161")
    let second = try await lookup.doubanID(forIMDbID: "TT0111161")

    XCTAssertEqual(first, "1292052")
    XCTAssertEqual(second, "1292052")
    XCTAssertEqual(DoubanDirectStubURLProtocol.calls.count, 1)
  }

  func testMissIsCachedSoRetryDoesNotHitNetwork() async throws {
    DoubanDirectStubURLProtocol.enqueue(status: 200, body: Self.noItems)
    let lookup = makeLookup()

    let first = try await lookup.doubanID(forIMDbID: "tt9999999")
    let second = try await lookup.doubanID(forIMDbID: "tt9999999")

    XCTAssertNil(first)
    XCTAssertNil(second)
    XCTAssertEqual(DoubanDirectStubURLProtocol.calls.count, 1)
  }

  // MARK: - 辅助

  private func assertThrows(
    _ expected: DoubanDirectError, file: StaticString = #filePath, line: UInt = #line,
    _ work: () async throws -> String?
  ) async {
    do {
      _ = try await work()
      XCTFail("必须抛错", file: file, line: line)
    } catch {
      XCTAssertEqual(error as? DoubanDirectError, expected, file: file, line: line)
    }
  }

  private func makeLookup(timeout: TimeInterval? = nil, now: Date = Date()) -> DoubanDirectLookup {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [DoubanDirectStubURLProtocol.self]
    if let timeout {
      configuration.timeoutIntervalForRequest = timeout
      configuration.timeoutIntervalForResource = timeout
    }
    return DoubanDirectLookup(session: URLSession(configuration: configuration), now: { now })
  }
}

private final class DoubanDirectStubURLProtocol: URLProtocol {
  struct StubResponse {
    let status: Int
    let body: Data
  }

  struct Call: Equatable {
    let url: URL
    let method: String?
    let userAgent: String?
  }

  nonisolated(unsafe) static var responses: [StubResponse] = []
  nonisolated(unsafe) static var transportError: URLError?
  nonisolated(unsafe) static var calls: [Call] = []
  nonisolated(unsafe) private static var redirect: (target: URL, status: Int)?

  private static let lock = NSLock()

  static func reset() {
    lock.lock()
    defer { lock.unlock() }
    responses = []
    transportError = nil
    calls = []
    redirect = nil
  }

  static func enqueue(status: Int, body: String) {
    lock.lock()
    defer { lock.unlock() }
    responses.append(StubResponse(status: status, body: Data(body.utf8)))
  }

  static func failWith(_ error: URLError) {
    lock.lock()
    defer { lock.unlock() }
    transportError = error
  }

  static func setRedirect(to target: URL, status: Int) {
    lock.lock()
    defer { lock.unlock() }
    redirect = (target, status)
  }

  private static func currentRedirect() -> (target: URL, status: Int)? {
    lock.lock()
    defer { lock.unlock() }
    return redirect
  }

  private static func nextResponse() -> StubResponse? {
    lock.lock()
    defer { lock.unlock() }
    return responses.isEmpty ? nil : responses.removeFirst()
  }

  private static func record(_ call: Call) {
    lock.lock()
    defer { lock.unlock() }
    calls.append(call)
  }

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "frodo.douban.com"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    if let error = Self.transportError {
      client?.urlProtocol(self, didFailWithError: error)
      return
    }
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    Self.record(
      Call(url: url, method: request.httpMethod, userAgent: request.value(forHTTPHeaderField: "User-Agent")))
    if let redirect = Self.currentRedirect(), url != redirect.target {
      let http = HTTPURLResponse(
        url: url,
        statusCode: redirect.status,
        httpVersion: nil,
        headerFields: ["Location": redirect.target.absoluteString]
      )!
      client?.urlProtocol(
        self, wasRedirectedTo: URLRequest(url: redirect.target), redirectResponse: http)
      return
    }
    guard let response = Self.nextResponse() else {
      client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
      return
    }
    let http = HTTPURLResponse(
      url: url,
      statusCode: response.status,
      httpVersion: nil,
      headerFields: ["Content-Type": "application/json"]
    )!
    client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: response.body)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}
