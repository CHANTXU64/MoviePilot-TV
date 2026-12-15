import XCTest

@testable import MoviePilot_TV

/// 第三方直连按服务提供的跳转获取结果。
final class TmdbDirectRedirectTests: XCTestCase {
  override func setUp() {
    super.setUp()
    TmdbDirectRedirectStubURLProtocol.reset()
  }

  override func tearDown() {
    TmdbDirectRedirectStubURLProtocol.reset()
    super.tearDown()
  }

  func testDirectLookupFollowsHTTPRedirect() async throws {
    let target = URL(
      string: "http://tmdb-redirect-tests.local/3/tv/1?api_key=secret-key")!
    TmdbDirectRedirectStubURLProtocol.setRedirect(to: target, status: 307)
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [TmdbDirectRedirectStubURLProtocol.self]
    configuration.timeoutIntervalForRequest = 1
    configuration.timeoutIntervalForResource = 1
    let store = TmdbLookupStore(
      fileURL: nil,
      transport: URLSessionTmdbTransport(configuration: configuration)
    )
    let access = TmdbAccess(apiKey: "secret-key", domain: "tmdb-redirect-tests.local")

    let language = try await store.originalLanguage(tvID: 1, access: access, deadline: nil)
    XCTAssertEqual(language, "ja")
    XCTAssertEqual(TmdbDirectRedirectStubURLProtocol.requests.compactMap { $0.url?.scheme }, ["https", "http"])
  }
}

private final class TmdbDirectRedirectStubURLProtocol: URLProtocol {
  nonisolated(unsafe) private static var redirect: (target: URL, status: Int)?
  nonisolated(unsafe) private static var recorded: [URLRequest] = []
  private static let lock = NSLock()

  static var requests: [URLRequest] {
    lock.lock()
    defer { lock.unlock() }
    return recorded
  }

  static func reset() {
    lock.lock()
    defer { lock.unlock() }
    redirect = nil
    recorded = []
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

  override class func canInit(with request: URLRequest) -> Bool {
    request.url?.host == "tmdb-redirect-tests.local"
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    Self.lock.lock()
    Self.recorded.append(request)
    Self.lock.unlock()
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    if let redirect = Self.currentRedirect(), url != redirect.target {
      let response = HTTPURLResponse(
        url: url,
        statusCode: redirect.status,
        httpVersion: nil,
        headerFields: ["Location": redirect.target.absoluteString]
      )!
      client?.urlProtocol(
        self, wasRedirectedTo: URLRequest(url: redirect.target), redirectResponse: response)
      return
    }
    let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(#"{"original_language":"ja"}"#.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}
