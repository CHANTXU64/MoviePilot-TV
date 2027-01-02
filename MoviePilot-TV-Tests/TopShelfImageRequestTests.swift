import ImageIO
import Kingfisher
import SwiftUI
import TVServices
import UIKit
import XCTest

@testable import MoviePilot_TV

@MainActor
final class TopShelfImageRequestTests: XCTestCase {
  override func setUp() async throws {
    try await super.setUp()
    XCTAssertTrue(APIService.installURLProtocolForTesting(TopShelfImageURLProtocol.self))
    TopShelfImageURLProtocol.reset()
  }

  override func tearDown() async throws {
    APIService.removeURLProtocolForTesting(TopShelfImageURLProtocol.self)
    try await super.tearDown()
  }

  func testLocalCoverRechecksResourceCookieWithoutStoringMemberArtwork() async throws {
    let (service, url) = try await memberCover()
    try await assertMemberImageRequiresAuthorization(url, service: service)
  }

  func testCardRemountReauthorizesMemberCoverWithoutCachingThumbnail() async throws {
    let (service, url) = try await memberCover()
    let processor = MediaCard.posterProcessor(for: MediaCard.defaultPosterSize)
    let key = service.imageSource(for: url).cacheKey
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let navigation = ImageNavigationCoordinator(apiService: service)
    navigation.setStackForeground(true)
    defer { navigation.retire() }
    for retention in [CardImageRetention.shared, .shared, .episodeShelf, .episodeShelf] {
      for _ in 0..<100 where navigation.rootLifecycle.retainedImageResourceCount > 0 {
        try await Task.sleep(for: .milliseconds(10))
      }
      XCTAssertEqual(navigation.rootLifecycle.retainedImageResourceCount, 0)
      TopShelfImageURLProtocol.reset()
      let loaded = expectation(description: "成员封面已显示")
      let card = PageManagedImage(
        url: url, processor: processor, isEnabled: true, participatesInPageLifecycle: true,
        onSuccess: { loaded.fulfill() }, onFailure: { XCTFail("成员封面加载失败") })
      let window = UIWindow(windowScene: scene)
      window.rootViewController = UIHostingController(rootView: card
        .environment(\.cardImageRetention, retention)
        .environment(\.pageImageLifecycle, navigation.rootLifecycle)
        .environmentObject(service))
      window.isHidden = false
      defer {
        window.isHidden = true
        window.rootViewController = nil
      }
      await fulfillment(of: [loaded], timeout: 3)
      let request = try XCTUnwrap(TopShelfImageURLProtocol.receivedRequest(named: "chapter"))
      XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "resource_cookie=session-a")
      XCTAssertFalse(ImageCache.default.isCached(forKey: key, processorIdentifier: processor.identifier))
      let slotKey = PageManagedImageView.slotKey(url: url, processor: processor, role: .content,
        retention: retention, fadeDuration: 0.25, scaleFactor: nil, apiService: service)
      XCTAssertNil(navigation.rootLifecycle.episodeShelfImage(for: slotKey))
    }
  }

  private func memberCover() async throws -> (APIService, URL) {
    let service = makeService()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0")
    _ = try await service.fetchRecommend(path: "seed-cookie")
    let raw = "/api/v1/mediaserver/chapter-image?server=MoviePilot+Local&itemid=0123456789abcdef0123456789abcdef&index=-4"
    let url = try XCTUnwrap(service.getMediaServerPosterImageURL(image: raw, useCookies: nil))
    return (service, url)
  }

  func testLocalChapterRechecksAuthorizationWhileExternalChaptersKeepSharedKeys() async throws {
    let service = makeService()
    let other = makeService()
    _ = try await service.fetchRecommend(path: "seed-cookie")
    let path = "https://image-test.local/api/v1/mediaserver/chapter-image?itemid=42&media_source_id=B&index=0&server="
    for server in ["MoviePilot%20Local", "MoviePilot+Local"] {
      let url = try XCTUnwrap(URL(string: path + server))
      XCTAssertNotEqual(service.imageSource(for: url).cacheKey, other.imageSource(for: url).cacheKey)
      try await assertMemberImageRequiresAuthorization(url, service: service)
    }
    for server in ["Emby", "MoviePilot%2BLocal"] {
      let url = try XCTUnwrap(URL(string: path + server))
      XCTAssertEqual(service.imageSource(for: url).cacheKey, other.imageSource(for: url).cacheKey)
      XCTAssertFalse(service.isLocalMediaArtwork(url))
    }
  }

  private func assertMemberImageRequiresAuthorization(_ url: URL, service: APIService) async throws {
    let source = service.imageSource(for: url)
    for _ in 0..<2 {
      TopShelfImageURLProtocol.reset()
      let loaded = try await KingfisherManager.shared.retrieveImage(
        with: source, options: service.imageOptions(for: url) + [.waitForCache])
      XCTAssertEqual(loaded.image.size.width, 1)
      let request = try XCTUnwrap(TopShelfImageURLProtocol.receivedRequest(named: "chapter"))
      XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "resource_cookie=session-a")
      XCTAssertFalse(ImageCache.default.isCached(forKey: source.cacheKey))
    }
  }

  func testChapterImagesUseProtectedTransportOnlyOnExactMoviePilotEndpoint() async throws {
    let service = makeService()
    _ = try await service.fetchRecommend(path: "seed-cookie")
    let base = "https://image-test.local"
    let path = "/api/v1/mediaserver/chapter-image"
    let url = try XCTUnwrap(URL(string: base + path + "?server=mp&itemid=42&index=3"))
    let resource = try await service.fetchTopShelfImageResource(at: url)
    XCTAssertEqual(resource.data, TopShelfTestArtwork.data)
    let request = try XCTUnwrap(TopShelfImageURLProtocol.receivedRequest(named: "chapter"))
    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer image-token")
    XCTAssertEqual(request.value(forHTTPHeaderField: "Cookie"), "resource_cookie=session-a")
    for address in [base + path + "/other", "http://image-test.local" + path, "https://other" + path,
                    base + "/api/v1/mediaserver/stream", base + "/api/v1/mediaserver/stream-subtitle"] {
      XCTAssertFalse(isProtectedMoviePilotImageURL(try XCTUnwrap(URL(string: address)), baseURL: base))
    }
  }

  func testProtectedImageUsesFrozenSessionCredentialsAndPreservesOriginalBytes() async throws {
    let service = makeService()
    _ = try await service.fetchRecommend(path: "seed-cookie")

    let resource = try await service.fetchTopShelfImageResource(
      at: URL(string: "https://image-test.local/api/v1/system/cache/image?case=direct")!
    )

    let final = try XCTUnwrap(TopShelfImageURLProtocol.receivedRequest(named: "direct"))
    XCTAssertEqual(final.value(forHTTPHeaderField: "Authorization"), "Bearer image-token")
    XCTAssertEqual(final.value(forHTTPHeaderField: "Cookie"), "resource_cookie=session-a")
    XCTAssertEqual(resource.fileExtension, "gif")
    XCTAssertEqual(resource.data, TopShelfTestArtwork.data)
    XCTAssertFalse(resource.data.isEmpty)
  }

  func testTopShelfAndProtectedPostersUseOnlyCookiesIssuedByCDNForThisDownload() async throws {
    let service = makeService()
    _ = try await service.fetchRecommend(path: "seed-cookie")
    let protected = try XCTUnwrap(URL(string: "https://image-test.local/api/v1/system/cache/image?case=cdn-cookie"))
    let publicURL = try XCTUnwrap(URL(string: "https://third-image.local/grant"))
    for source in [publicURL, protected] {
      TopShelfImageURLProtocol.reset()
      _ = try await service.fetchTopShelfImageResource(at: source)
      try assertCDNRequests()
    }
    TopShelfImageURLProtocol.reset()
    let downloader = try XCTUnwrap(service.imageDownloader(for: protected))
    let result = try await downloader.downloadImage(with: protected, options: service.imageOptions(for: protected))
    XCTAssertEqual(result.image.size.width, 1)
    try assertCDNRequests()

    TopShelfImageURLProtocol.reset()
    _ = try await service.fetchTopShelfImageResource(at: URL(string: "https://third-image.local/private/poster")!)
    XCTAssertNotNil(TopShelfImageURLProtocol.receivedRequest(named: "cdn-poster"))
    XCTAssertNil(TopShelfImageURLProtocol.receivedRequest(named: "cdn-poster")?.value(forHTTPHeaderField: "Cookie"))
  }

  private func assertCDNRequests() throws {
    let first = try XCTUnwrap(TopShelfImageURLProtocol.receivedRequest(named: "cdn-grant"))
    let final = try XCTUnwrap(TopShelfImageURLProtocol.receivedRequest(named: "cdn-poster"))
    XCTAssertNil(first.value(forHTTPHeaderField: "Authorization"))
    XCTAssertNil(first.value(forHTTPHeaderField: "Cookie"))
    XCTAssertNil(final.value(forHTTPHeaderField: "Authorization"))
    XCTAssertEqual(final.value(forHTTPHeaderField: "Cookie"), "poster=granted")
  }

  func testDeniedImageAfterLeavingMPAndReturningNeverStartsRecovery() async throws {
    let service = makeService()
    let url = try XCTUnwrap(URL(string: "https://image-test.local/api/v1/system/cache/image?case=leave-and-return"))
    do {
      _ = try await service.fetchTopShelfImageResource(at: url)
      XCTFail()
    } catch TopShelfImageError.httpStatus(401) {}
    do {
      _ = try await KingfisherManager.shared.retrieveImage(
        with: service.imageSource(for: url), options: service.imageOptions(for: url))
      XCTFail()
    } catch KingfisherError.responseError(.invalidHTTPStatusCode(let response)) {
      XCTAssertEqual(response.statusCode, 401)
    }
    let final = try XCTUnwrap(TopShelfImageURLProtocol.receivedRequest(named: "returned"))
    XCTAssertNil(final.value(forHTTPHeaderField: "Authorization"))
    XCTAssertNil(final.value(forHTTPHeaderField: "Cookie"))
    XCTAssertNil(TopShelfImageURLProtocol.receivedRequest(named: "probe"))
  }

  func testProtectedRedirectToThirdPartyStripsCredentialsAtFinalReceiver() async throws {
    let service = makeService()
    _ = try await service.fetchRecommend(path: "seed-cookie")

    _ = try await service.fetchTopShelfImageResource(
      at: URL(
        string: "https://image-test.local/api/v1/system/cache/image?case=redirect-third"
      )!
    )

    let final = try XCTUnwrap(TopShelfImageURLProtocol.receivedRequest(named: "third-final"))
    XCTAssertNil(final.value(forHTTPHeaderField: "Authorization"))
    XCTAssertNil(final.value(forHTTPHeaderField: "Cookie"))
  }

  func testProtectedRedirectToSameOriginNonProtectedPathStripsCredentials() async throws {
    let service = makeService()
    _ = try await service.fetchRecommend(path: "seed-cookie")

    _ = try await service.fetchTopShelfImageResource(
      at: URL(
        string: "https://image-test.local/api/v1/system/cache/image?case=redirect-public-path"
      )!
    )

    let final = try XCTUnwrap(TopShelfImageURLProtocol.receivedRequest(named: "public-final"))
    XCTAssertNil(final.value(forHTTPHeaderField: "Authorization"))
    XCTAssertNil(final.value(forHTTPHeaderField: "Cookie"))
  }

  func testPublicRedirectIntoProtectedPathNeverEscalatesCredentials() async throws {
    let service = makeService()
    _ = try await service.fetchRecommend(path: "seed-cookie")

    _ = try await service.fetchTopShelfImageResource(
      at: URL(string: "https://public-image.local/public-to-protected")!
    )

    let final = try XCTUnwrap(
      TopShelfImageURLProtocol.receivedRequest(named: "public-to-protected-final")
    )
    XCTAssertNil(final.value(forHTTPHeaderField: "Authorization"))
    XCTAssertNil(final.value(forHTTPHeaderField: "Cookie"))
  }

  /// 受保护图片先跳到 https 的第三方，第三方再降到 http：照常交付，不带 MoviePilot 凭据。
  /// 从 MoviePilot 服务器直接降级的跳转不跟，见 `APIRequestRedirectTests.testProtectedImageNeverDowngradesFromMoviePilotHost`。
  func testThirdPartyHTTPSRedirectToHTTPDeliversImageWithoutMoviePilotCredentials() async throws {
    let service = makeService()
    _ = try await service.fetchRecommend(path: "seed-cookie")
    let resource = try await service.fetchTopShelfImageResource(
      at: URL(string: "https://image-test.local/api/v1/system/cache/image?case=downgrade")!)
    XCTAssertEqual(resource.data, TopShelfTestArtwork.data)
    let final = try XCTUnwrap(TopShelfImageURLProtocol.receivedRequest(named: "downgrade-final"))
    XCTAssertEqual(final.url?.scheme, "http")
    XCTAssertNil(final.value(forHTTPHeaderField: "Authorization"))
    XCTAssertNil(final.value(forHTTPHeaderField: "Cookie"))
  }

  func testSuccessfulHTTPWithFakeImagePayloadIsRejected() async throws {
    let service = makeService()

    do {
      _ = try await service.fetchTopShelfImageResource(
        at: URL(string: "https://public-image.local/fake-image")!
      )
      XCTFail("伪造 MIME 的文本不应进入 Top Shelf 快照")
    } catch let error as TopShelfImageError {
      XCTAssertEqual(error, .invalidImage)
    }
  }

  func testDeclaredOversizedImageIsRejectedBeforeBodyIsAccepted() async throws {
    let service = makeService()

    do {
      _ = try await service.fetchTopShelfImageResource(
        at: URL(string: "https://public-image.local/oversized")!
      )
      XCTFail("超出上限的图片不应进入内存快照")
    } catch let error as TopShelfImageError {
      XCTAssertEqual(error, .tooLarge)
    }
  }

  func testStreamingBodyWithoutContentLengthStopsAtByteLimit() async throws {
    let service = makeService()

    do {
      _ = try await service.fetchTopShelfImageResource(
        at: URL(string: "https://public-image.local/body-too-large")!,
        maximumBytes: 4
      )
      XCTFail("没有 Content-Length 的响应也必须执行流式字节上限")
    } catch let error as TopShelfImageError {
      XCTAssertEqual(error, .tooLarge)
    }
  }

  func testDecodedPixelLimitRejectsOtherwiseValidImage() async throws {
    let service = makeService()

    do {
      _ = try await service.fetchTopShelfImageResource(
        at: URL(string: "https://public-image.local/valid-image")!,
        maximumPixels: 0
      )
      XCTFail("有效编码也不能绕过像素上限")
    } catch let error as TopShelfImageError {
      XCTAssertEqual(error, .tooLarge)
    }
  }

  func testLandscapeIsDownsampledToCardSize() async throws {
    let card = try await TopShelfImageLoader.cardImage(from: TopShelfTestArtwork.landscapeData())
    XCTAssertEqual(TopShelfImageLoader.cardShape, .hdtv)
    let image = try XCTUnwrap(UIImage(data: card.data)?.cgImage)
    XCTAssertLessThanOrEqual(image.width, Int(ceil(TopShelfImageLoader.cardSize.width * 2)))
    XCTAssertEqual(Double(image.width) / Double(image.height), 16.0 / 9.0, accuracy: 0.01)
  }

  func testCardImageDoesNotUpscaleSmallSources() async throws {
    let card = try await TopShelfImageLoader.cardImage(from: TopShelfTestArtwork.data)
    let image = try XCTUnwrap(UIImage(data: card.data)?.cgImage)
    XCTAssertEqual(image.width, 1)
    XCTAssertEqual(image.height, 1)
  }

  private func makeService() -> APIService {
    let service = APIService.isolatedTestingInstance()
    let user = Token(
      access_token: "image-token",
      token_type: "bearer",
      super_user: FlexibleBool(false),
      permissions: ["discovery": true],
      user_id: 700,
      user_name: "image-user",
      avatar: nil
    )
    service.replaceSessionForTesting(
      baseURL: "https://image-test.local",
      token: "image-token",
      currentUser: user
    )
    return service
  }
}

private final class TopShelfImageURLProtocol: URLProtocol, @unchecked Sendable {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var received: [String: URLRequest] = [:]
  private static let imageData = Data(
    base64Encoded: "R0lGODlhAQABAIAAAAAAAP///ywAAAAAAQABAAACAUwAOw=="
  )!

  static func reset() {
    lock.lock()
    received = [:]
    lock.unlock()
  }

  static func receivedRequest(named name: String) -> URLRequest? {
    lock.lock()
    defer { lock.unlock() }
    return received[name]
  }

  override class func canInit(with request: URLRequest) -> Bool {
    ["image-test.local", "public-image.local", "third-image.local"].contains(
      request.url?.host ?? ""
    )
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }

    if url.path == "/api/v1/seed-cookie" {
      respond(
        statusCode: 200,
        headers: [
          "Content-Type": "application/json",
          "Set-Cookie": "resource_cookie=session-a; Path=/",
        ],
        data: Data("[]".utf8)
      )
      return
    }

    let item = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
      .first(where: { $0.name == "case" })?.value
    switch item {
    case "leave-and-return":
      redirect(to: URL(string: "https://third-image.local/return")!)
    case "returned":
      record("returned")
      respond(statusCode: 401, headers: [:], data: Data())
    case "cdn-cookie":
      redirect(to: URL(string: "https://third-image.local/grant")!, cookie: "mp=private; Path=/")
    case "redirect-third":
      redirect(to: URL(string: "https://third-image.local/third-final")!)
    case "redirect-public-path":
      redirect(to: URL(string: "https://image-test.local/public-final")!)
    case "downgrade":
      redirect(to: URL(string: "https://third-image.local/to-http")!)
    default:
      switch (url.host, url.path) {
      case ("public-image.local", "/public-to-protected"):
        redirect(
          to: URL(
            string:
              "https://image-test.local/api/v1/system/cache/image?case=public-to-protected-final"
          )!
        )
      case ("public-image.local", "/fake-image"):
        respond(
          statusCode: 200,
          headers: ["Content-Type": "image/jpeg"],
          data: Data("not an image".utf8)
        )
      case ("public-image.local", "/oversized"):
        respond(
          statusCode: 200,
          headers: [
            "Content-Type": "image/jpeg",
            "Content-Length": "9000001",
          ],
          data: Self.imageData
        )
      case ("public-image.local", "/body-too-large"):
        respond(
          statusCode: 200,
          headers: ["Content-Type": "image/gif"],
          data: Self.imageData
        )
      case ("public-image.local", "/valid-image"):
        imageResponse()
      case ("image-test.local", "/api/v1/user/current"):
        record("probe")
        respond(statusCode: 503, headers: [:], data: Data())
      case ("third-image.local", "/return"):
        redirect(to: URL(string: "https://image-test.local/api/v1/system/cache/image?case=returned")!)
      case ("third-image.local", "/grant"):
        record("cdn-grant")
        redirect(to: URL(string: "https://third-image.local/private/poster")!,
          cookie: "poster=granted; Path=/private; Secure")
      case ("third-image.local", "/private/poster"):
        record("cdn-poster")
        imageResponse()
      case ("third-image.local", "/third-final"):
        record("third-final")
        imageResponse()
      case ("third-image.local", "/to-http"):
        redirect(to: URL(string: "http://third-image.local/downgrade-final")!)
      case ("third-image.local", "/downgrade-final"):
        record("downgrade-final")
        imageResponse()
      case ("image-test.local", "/public-final"):
        record("public-final")
        imageResponse()
      case ("image-test.local", "/api/v1/mediaserver/chapter-image"):
        record("chapter")
        imageResponse()
      case ("image-test.local", "/api/v1/system/cache/image"):
        record(item == "public-to-protected-final" ? "public-to-protected-final" : "direct")
        imageResponse()
      default:
        respond(statusCode: 404, headers: [:], data: Data())
      }
    }
  }

  override func stopLoading() {}

  private func record(_ name: String) {
    Self.lock.lock()
    Self.received[name] = request
    Self.lock.unlock()
  }

  private func imageResponse() {
    respond(
      statusCode: 200,
      headers: ["Content-Type": "image/gif"],
      data: Self.imageData
    )
  }

  private func redirect(to url: URL, cookie: String? = nil) {
    var headers = ["Location": url.absoluteString]
    headers["Set-Cookie"] = cookie
    let response = HTTPURLResponse(
      url: request.url!,
      statusCode: 302,
      httpVersion: "HTTP/1.1",
      headerFields: headers
    )!
    client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: url), redirectResponse: response)
  }

  private func respond(statusCode: Int, headers: [String: String], data: Data) {
    let response = HTTPURLResponse(
      url: request.url!,
      statusCode: statusCode,
      httpVersion: "HTTP/1.1",
      headerFields: headers
    )!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    if !data.isEmpty {
      client?.urlProtocol(self, didLoad: data)
    }
    client?.urlProtocolDidFinishLoading(self)
  }
}
