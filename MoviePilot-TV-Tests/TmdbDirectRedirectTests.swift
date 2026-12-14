import XCTest

@testable import MoviePilot_TV

/// TMDB 直连把 API key 放在 query 里；HTTPS 被要求降级成 HTTP 时不能跟随。
final class TmdbDirectRedirectTests: XCTestCase {
  override func setUp() {
    super.setUp()
    TmdbDirectRedirectStubURLProtocol.reset()
  }

  override func tearDown() {
    TmdbDirectRedirectStubURLProtocol.reset()
    super.tearDown()
  }

  func testHTTPSDowngradeRedirectIsRejectedWithoutSecondRequest() async throws {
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

    do {
      _ = try await store.originalLanguage(tvID: 1, access: access, deadline: nil)
      XCTFail("HTTPS 降级跳转不能跟随")
    } catch let error as TmdbDirectError {
      XCTAssertEqual(error, .insecureRedirect)
    }
    XCTAssertEqual(TmdbDirectRedirectStubURLProtocol.requests.count, 1)
    XCTAssertEqual(TmdbDirectRedirectStubURLProtocol.requests.first?.url?.scheme, "https")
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
    client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
  }

  override func stopLoading() {}
}
