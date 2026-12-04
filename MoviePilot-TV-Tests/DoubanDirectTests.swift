import XCTest

@testable import MoviePilot_TV

/// TV 端直连豆瓣的 IMDb 反查：只认「tt + 数字」，响应里的 `id` 是 URL，要取末尾数字；
/// key 被拒（104）时换下一个，网络或服务失败抛错由调用方回落名称识别。
final class DoubanDirectTests: XCTestCase {
  override func setUp() {
    super.setUp()
    DoubanDirectStubURLProtocol.reset()
  }

  override func tearDown() {
    DoubanDirectStubURLProtocol.reset()
    super.tearDown()
  }

  // MARK: - 解析

  func testResolvesNumericIDFromURLAndSendsAPIKey() async throws {
    DoubanDirectStubURLProtocol.enqueue(
      status: 200, body: #"{"id":"https://api.douban.com/movie/1292052","title":"The Shawshank Redemption"}"#)

    let doubanID = try await makeLookup().doubanID(forIMDbID: "tt0111161")

    XCTAssertEqual(doubanID, "1292052")
    XCTAssertEqual(DoubanDirectStubURLProtocol.calls.count, 1)
    XCTAssertEqual(DoubanDirectStubURLProtocol.calls.first?.apiKey, "key-one")
    XCTAssertEqual(DoubanDirectStubURLProtocol.calls.first?.method, "POST")
  }

  /// 200 但 `id` 不是可用的豆瓣编号：结构认不出，抛错而不是当成「确认没有」写负缓存。
  func testUnreadableIDThrowsInsteadOfCachingMiss() async throws {
    DoubanDirectStubURLProtocol.enqueue(
      status: 200, body: #"{"id":"https://api.douban.com/movie/unknown"}"#)

    do {
      _ = try await makeLookup().doubanID(forIMDbID: "tt0111161")
      XCTFail("认不出结构时必须抛错")
    } catch let error as DoubanDirectError {
      XCTAssertEqual(error, .unreadable)
    }
    XCTAssertEqual(DoubanDirectStubURLProtocol.calls.count, 1)
  }

  func testNotFoundIsMiss() async throws {
    DoubanDirectStubURLProtocol.enqueue(status: 404, body: #"{"msg":"not found"}"#)

    let doubanID = try await makeLookup().doubanID(forIMDbID: "tt9999999")

    XCTAssertNil(doubanID)
  }

  func testInvalidIMDbIDSkipsNetworkEntirely() async throws {
    let lookup = makeLookup()

    let missingPrefix = try await lookup.doubanID(forIMDbID: "0111161")
    let blank = try await lookup.doubanID(forIMDbID: "   ")

    XCTAssertNil(missingPrefix)
    XCTAssertNil(blank)
    XCTAssertTrue(DoubanDirectStubURLProtocol.calls.isEmpty)
  }

  /// 同一个 IMDb ID 的并发反查只发一次请求，后到的调用等同一个结果。
  func testConcurrentLookupsShareOneRequest() async throws {
    DoubanDirectStubURLProtocol.enqueue(
      status: 200, body: #"{"id":"https://api.douban.com/movie/1292052"}"#)
    let gate = DispatchSemaphore(value: 0)
    DoubanDirectStubURLProtocol.holdResponses(with: gate)
    let lookup = makeLookup()

    let first = Task { try await lookup.doubanID(forIMDbID: "tt0111161") }
    while DoubanDirectStubURLProtocol.calls.isEmpty { await Task.yield() }
    let second = Task { try await lookup.doubanID(forIMDbID: " tt0111161 ") }
    try await Task.sleep(for: .milliseconds(50))
    gate.signal()

    let firstValue = try await first.value
    let secondValue = try await second.value
    XCTAssertEqual(firstValue, "1292052")
    XCTAssertEqual(secondValue, "1292052")
    XCTAssertEqual(DoubanDirectStubURLProtocol.calls.count, 1, "同一 IMDb ID 的在途请求合并")
  }

  // MARK: - key 失效

  func testInvalidKeyFallsBackToNextKey() async throws {
    DoubanDirectStubURLProtocol.enqueue(
      status: 400, body: #"{"msg":"invalid_apikey","code":104}"#)
    DoubanDirectStubURLProtocol.enqueue(
      status: 200, body: #"{"id":"https://api.douban.com/movie/1292052"}"#)

    let doubanID = try await makeLookup().doubanID(forIMDbID: "tt0111161")

    XCTAssertEqual(doubanID, "1292052")
    XCTAssertEqual(DoubanDirectStubURLProtocol.calls.map(\.apiKey), ["key-one", "key-two"])
  }

  /// 豆瓣用 200 返回 invalid_apikey 时也要换下一个 key。
  func testInvalidKeyInsideSuccessStatusFallsBackToNextKey() async throws {
    DoubanDirectStubURLProtocol.enqueue(
      status: 200, body: #"{"msg":"invalid_apikey","code":104}"#)
    DoubanDirectStubURLProtocol.enqueue(
      status: 200, body: #"{"id":"https://api.douban.com/movie/1292052"}"#)

    let doubanID = try await makeLookup().doubanID(forIMDbID: "tt0111161")

    XCTAssertEqual(doubanID, "1292052")
    XCTAssertEqual(DoubanDirectStubURLProtocol.calls.map(\.apiKey), ["key-one", "key-two"])
  }

  func testAllKeysRejectedThrowsInvalidKey() async throws {
    DoubanDirectStubURLProtocol.enqueue(
      status: 400, body: #"{"msg":"invalid_apikey","code":104}"#)
    DoubanDirectStubURLProtocol.enqueue(
      status: 400, body: #"{"msg":"invalid_apikey","code":104}"#)

    do {
      _ = try await makeLookup().doubanID(forIMDbID: "tt0111161")
      XCTFail("所有 key 都被拒时必须抛错")
    } catch let error as DoubanDirectError {
      XCTAssertEqual(error, .invalidKey)
    }
  }

  // MARK: - 其它失败

  func testServerErrorPropagatesStatus() async throws {
    DoubanDirectStubURLProtocol.enqueue(status: 500, body: #"{"msg":"boom"}"#)

    do {
      _ = try await makeLookup().doubanID(forIMDbID: "tt0111161")
      XCTFail("非成功状态必须抛错")
    } catch let error as DoubanDirectError {
      XCTAssertEqual(error, .status(500))
    }
  }

  func testTransportFailureMapsToUnreachable() async throws {
    DoubanDirectStubURLProtocol.failWith(URLError(.notConnectedToInternet))

    do {
      _ = try await makeLookup().doubanID(forIMDbID: "tt0111161")
      XCTFail("连不上时必须抛错")
    } catch let error as DoubanDirectError {
      XCTAssertEqual(error, .unreachable)
    }
  }

  // MARK: - 缓存

  func testResolvedIDIsCachedPerIMDbID() async throws {
    DoubanDirectStubURLProtocol.enqueue(
      status: 200, body: #"{"id":"https://api.douban.com/movie/1292052"}"#)
    let lookup = makeLookup()

    let first = try await lookup.doubanID(forIMDbID: "tt0111161")
    let second = try await lookup.doubanID(forIMDbID: "TT0111161")

    XCTAssertEqual(first, "1292052")
    XCTAssertEqual(second, "1292052")
    XCTAssertEqual(DoubanDirectStubURLProtocol.calls.count, 1)
  }

  func testMissIsCachedSoRetryDoesNotHitNetwork() async throws {
    DoubanDirectStubURLProtocol.enqueue(status: 404, body: "{}")
    let lookup = makeLookup()

    let first = try await lookup.doubanID(forIMDbID: "tt9999999")
    let second = try await lookup.doubanID(forIMDbID: "tt9999999")

    XCTAssertNil(first)
    XCTAssertNil(second)
    XCTAssertEqual(DoubanDirectStubURLProtocol.calls.count, 1)
  }

  // MARK: - 辅助

  private func makeLookup() -> DoubanDirectLookup {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [DoubanDirectStubURLProtocol.self]
    let session = URLSession(configuration: configuration)
    return DoubanDirectLookup(session: session, apiKeys: ["key-one", "key-two"])
  }
}

private final class DoubanDirectStubURLProtocol: URLProtocol {
  struct StubResponse {
    let status: Int
    let body: Data
  }

  struct Call: Equatable {
    let apiKey: String?
    let method: String?
  }

  nonisolated(unsafe) static var responses: [StubResponse] = []
  nonisolated(unsafe) static var transportError: URLError?
  nonisolated(unsafe) static var calls: [Call] = []
  nonisolated(unsafe) static var responseGate: DispatchSemaphore?

  private static let lock = NSLock()

  static func reset() {
    lock.lock()
    defer { lock.unlock() }
    responses = []
    transportError = nil
    calls = []
    responseGate = nil
  }

  static func holdResponses(with semaphore: DispatchSemaphore) {
    lock.lock()
    defer { lock.unlock() }
    responseGate = semaphore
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
    request.url?.host == "api.douban.com"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    Self.record(Call(apiKey: Self.apiKey(in: request), method: request.httpMethod))
    Self.responseGate?.wait(timeout: .now() + 1)

    if let error = Self.transportError {
      client?.urlProtocol(self, didFailWithError: error)
      return
    }
    guard let url = request.url, let response = Self.nextResponse() else {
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

  /// 表单体 `apikey=...`；URLProtocol 拿到的请求常常只有 body 流。
  private static func apiKey(in request: URLRequest) -> String? {
    guard let data = body(of: request), let text = String(data: data, encoding: .utf8) else {
      return nil
    }
    for pair in text.split(separator: "&") {
      let parts = pair.split(separator: "=", maxSplits: 1).map(String.init)
      guard parts.count == 2, parts[0] == "apikey" else { continue }
      return parts[1].removingPercentEncoding ?? parts[1]
    }
    return nil
  }

  private static func body(of request: URLRequest) -> Data? {
    if let data = request.httpBody { return data }
    guard let stream = request.httpBodyStream else { return nil }
    stream.open()
    defer { stream.close() }
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 1024)
    while stream.hasBytesAvailable {
      let read = stream.read(&buffer, maxLength: buffer.count)
      if read <= 0 { break }
      data.append(buffer, count: read)
    }
    return data
  }
}
