import Combine
import SwiftUI
import XCTest

@testable import MoviePilot_TV

@MainActor
final class TopShelfRefreshClientTests: XCTestCase {
  @MainActor private lazy var fixtureClient = APIService.isolatedTestingInstance()

  private var directory: URL!
  private var store: TopShelfSharedStore!
  private var transport: URLSession!
  private var originalImageData = Data()
  private let selection = TopShelfSelection(
    shelfID: "recommend/custom?sort=hot&filter=A%2BB", title: "我的榜单")

  override func setUp() async throws {
    directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    store = TopShelfSharedStore(containerURL: directory)
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [TopShelfRefreshURLProtocol.self]
    config.httpShouldSetCookies = false
    config.httpCookieStorage = nil
    transport = URLSession(configuration: config)
    try store.saveState(
      TopShelfSharedState(
        schemaVersion: TopShelfSharedState.currentSchemaVersion, activeSessionID: "owner", selection: selection, snapshot: nil,
        refreshConfiguration: TopShelfRefreshConfiguration(
          sessionID: "owner", accountKey: "0011223344556677", baseURL: "http://shelf.local/mp",
          useImageCache: false, bangumiProxyEnabled: false, bangumiImageDomain: nil)))
    originalImageData = TopShelfTestArtwork.landscapeData()
    TopShelfRefreshURLProtocol.configure(image: originalImageData)
  }

  override func tearDown() async throws {
    transport.invalidateAndCancel()
    TopShelfRefreshURLProtocol.reset()
    try? FileManager.default.removeItem(at: directory)
  }

  private func refresh() async throws {
    try await TopShelfRefreshClient(
      store: store, transport: transport, readToken: { _ in "test-token" }
    ).refresh()
  }

  func testExtensionPreparesSixCardsWithBackdropsFromDetail() async throws {
    try await refresh()
    let state = try XCTUnwrap(store.loadState())
    XCTAssertEqual(state.selection, selection)
    let items = try XCTUnwrap(state.snapshot?.items)
    XCTAssertEqual(items.count, 6)
    for item in items {
      let payload = try XCTUnwrap(TopShelfDeepLink.payload(from: item.displayURL))
      XCTAssertEqual(payload.source, "custom")
      XCTAssertEqual(payload.title, item.title)
      XCTAssertNil(item.needsImageRetry)
      // 扩展内存上限约 25 MB，不缩放，直接存下载的原文件。
      let imageURL = try XCTUnwrap(store.cardImageURL(for: payload))
      XCTAssertEqual(try Data(contentsOf: imageURL), originalImageData)
    }
    XCTAssertTrue(
      imageRequestPaths().allSatisfy { $0.hasPrefix("/mp/api/v1/media/") }, "横图来自详情，不取列表里的海报")
    let imageDirectory = directory.appendingPathComponent("Library/Caches/TopShelf/images")
    let cachedFiles = try FileManager.default.contentsOfDirectory(
      at: imageDirectory, includingPropertiesForKeys: nil)
    XCTAssertEqual(cachedFiles.count, 6, "六张卡片各保存一份原文件")
    let requests = TopShelfRefreshURLProtocol.requests
    let recommendation = try XCTUnwrap(
      requests.first { $0.url?.path == "/mp/api/v1/recommend/custom" })
    XCTAssertTrue(
      URLComponents(url: recommendation.url!, resolvingAgainstBaseURL: false)!.percentEncodedQuery!
        .contains("filter=A%2BB"))
    let request = try XCTUnwrap(
      requests.first { $0.url?.path.hasPrefix("/mp/api/v1/media/") == true })
    XCTAssertEqual(
      URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.percentEncodedPath,
      "/mp/api/v1/media/id%2B0%2F%E4%B8%AD%E6%96%87")
    XCTAssertTrue(
      URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!.percentEncodedQuery!
        .contains("%2B"))
    let query = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
    XCTAssertEqual(query?.first(where: { $0.name == "media_source" })?.value, "custom")
    XCTAssertTrue(
      requests.filter { $0.url?.host == "image.local" }.allSatisfy {
        $0.value(forHTTPHeaderField: "Authorization") == nil
      })
  }

  /// 合法图片尾部补零到指定字节数；ImageIO 仍能读出尺寸，下载失败只能来自字节上限。
  private func validImage(byteCount: Int) throws -> Data {
    var data = originalImageData
    XCTAssertLessThan(data.count, byteCount)
    data.append(Data(count: byteCount - data.count))
    XCTAssertNoThrow(try TopShelfImageLoader.originalImage(from: data))
    return data
  }

  private func imageRequestPaths() -> [String] {
    TopShelfRefreshURLProtocol.requests.compactMap {
      $0.url?.host == "image.local" ? $0.url?.path : nil
    }
  }

  func testExtensionSkipsOnlyOversizedCardsAndAcceptsImagesAtTheByteLimit() async throws {
    let limit = TopShelfRefreshClient.maximumImageBytes
    let atLimit = try validImage(byteCount: limit)
    let oversized = try validImage(byteCount: limit + 1)
    for sendsContentLength in [false, true] {
      try configureImages(cache: false)
      TopShelfRefreshURLProtocol.configure(image: atLimit)
      TopShelfRefreshURLProtocol.sendsImageContentLength = sendsContentLength
      // 卡片 0、1 的背景图与海报都超限，其余卡片的图片恰好等于上限。
      TopShelfRefreshURLProtocol.imageOverride = { url in
        ["/0.jpg", "/1.jpg"].contains(url.path)
          || url.path.hasPrefix("/mp/api/v1/media/id+0/")
          || url.path.hasPrefix("/mp/api/v1/media/id+1/") ? oversized : nil
      }
      try await refresh()
      let items = try XCTUnwrap(store.loadState()?.snapshot?.items)
      XCTAssertEqual(
        items.map(\.title), (2...7).map { "卡片\($0)" }, "Content-Length: \(sendsContentLength)")
      for item in items {
        let url = try XCTUnwrap(store.imageURL(relativePath: item.imageRelativePath))
        XCTAssertEqual(try Data(contentsOf: url), atLimit)
        XCTAssertNil(item.needsImageRetry)
      }
      XCTAssertTrue(imageRequestPaths().contains("/0.jpg"), "超限背景图之后确实尝试过海报")
    }
  }

  func testExtensionKeepsPublishedBatchWhenEveryNewImageExceedsByteLimit() async throws {
    try await refresh()
    let published = try XCTUnwrap(store.loadState())
    XCTAssertEqual(published.snapshot?.items.count, 6)
    let files = try TopShelfTestArtwork.resourceFiles(in: directory)

    TopShelfRefreshURLProtocol.configure(
      image: try validImage(byteCount: TopShelfRefreshClient.maximumImageBytes + 1))
    TopShelfRefreshURLProtocol.offset = 100
    try await refresh()

    XCTAssertFalse(imageRequestPaths().isEmpty, "新一轮刷新确实下载过图片")
    XCTAssertEqual(try store.loadState(), published, "全部图片超限时不得发布空批次或替换旧批次")
    XCTAssertEqual(try TopShelfTestArtwork.resourceFiles(in: directory), files)
  }

  func testExtensionRetriesSmallerTMDBBackdropBeforeFallingBackToPoster() async throws {
    let oversized = try validImage(byteCount: TopShelfRefreshClient.maximumImageBytes + 1)
    TopShelfRefreshURLProtocol.imageHost = "http://image.local/t/p/original"
    TopShelfRefreshURLProtocol.imageOverride = { url in
      url.path.hasPrefix("/t/p/original/mp/api/v1/media/") ? oversized : nil
    }
    try await refresh()
    let items = try XCTUnwrap(store.loadState()?.snapshot?.items)
    XCTAssertEqual(items.count, 6)
    for item in items {
      XCTAssertNil(item.needsImageRetry)
      let url = try XCTUnwrap(store.imageURL(relativePath: item.imageRelativePath))
      XCTAssertEqual(try Data(contentsOf: url), originalImageData)
    }
    let paths = imageRequestPaths()
    XCTAssertEqual(paths.filter { $0.hasPrefix("/t/p/w1280/mp/api/v1/media/") }.count, 6)
    XCTAssertFalse(paths.contains { $0.hasSuffix("/0.jpg") }, "小一档背景图可用时不应退回海报")
  }

  func testExtensionUsesPosterWhenNonTMDBBackdropExceedsByteLimit() async throws {
    let oversized = try validImage(byteCount: TopShelfRefreshClient.maximumImageBytes + 1)
    TopShelfRefreshURLProtocol.imageOverride = { url in
      url.path.hasPrefix("/mp/api/v1/media/") ? oversized : nil
    }
    try await refresh()
    let snapshot = try XCTUnwrap(store.loadState()?.snapshot)
    let deadline = snapshot.generatedAt.addingTimeInterval(TopShelfSnapshot.freshness)
    XCTAssertEqual(snapshot.items.count, 6)
    for item in snapshot.items {
      XCTAssertNil(item.needsImageRetry)
      XCTAssertEqual(item.nextBackdropCheck, deadline)
      let url = try XCTUnwrap(store.imageURL(relativePath: item.imageRelativePath))
      XCTAssertEqual(try Data(contentsOf: url), originalImageData)
    }
    XCTAssertFalse(imageRequestPaths().contains { $0.contains("/t/p/w1280/") })
    TopShelfRefreshURLProtocol.configure(image: originalImageData)
    _ = await refreshClient().loadPresentation(at: deadline.addingTimeInterval(-1))
    XCTAssertTrue(TopShelfRefreshURLProtocol.requests.isEmpty)
    _ = await refreshClient().loadPresentation(at: deadline)
    XCTAssertEqual(imageRequestPaths().count, 6)
    XCTAssertTrue(imageRequestPaths().allSatisfy { $0.contains("/media/") })
    let renewed = try XCTUnwrap(store.loadState()?.snapshot)
    XCTAssertTrue(renewed.items.allSatisfy { $0.needsImageRetry == nil && $0.nextBackdropCheck == nil })
  }

  func testOversizedListBackdropDoesNotHideTransientDetailImageFailure() async throws {
    let oversized = try validImage(byteCount: TopShelfRefreshClient.maximumImageBytes + 1)
    TopShelfRefreshURLProtocol.listBackdrop = "http://image.local/list.jpg"
    TopShelfRefreshURLProtocol.imageOverride = { url in
      if url.path.contains("/media/") { return Data([0]) }
      return url.path == "/list.jpg" ? oversized : nil
    }
    try await refresh()
    let snapshot = try XCTUnwrap(store.loadState()?.snapshot)
    XCTAssertEqual(snapshot.items.count, 6)
    XCTAssertTrue(snapshot.items.allSatisfy { $0.needsImageRetry == true && $0.nextBackdropCheck == nil })
    TopShelfRefreshURLProtocol.configure(image: originalImageData)
    _ = await refreshClient().loadPresentation(
      at: snapshot.generatedAt.addingTimeInterval(TopShelfSnapshot.incompleteFreshness))
    XCTAssertEqual(imageRequestPaths().count, 6)
    XCTAssertTrue(imageRequestPaths().allSatisfy { $0.contains("/media/") })
  }

  func testReducedTMDBBackdropPathOnlyRewritesOriginalSizeSegment() {
    XCTAssertEqual(
      TopShelfRefreshClient.reducedTMDBBackdropPath("https://image.tmdb.org/t/p/original/a.jpg"),
      "https://image.tmdb.org/t/p/w1280/a.jpg")
    XCTAssertEqual(
      TopShelfRefreshClient.reducedTMDBBackdropPath(
        "https://mirror.local/t/p/original/a.jpg?sig=%2Ft%2Fp%2Foriginal%2F&x=1"),
      "https://mirror.local/t/p/w1280/a.jpg?sig=%2Ft%2Fp%2Foriginal%2F&x=1")
    for unchanged in [
      "https://image.tmdb.org/t/p/w500/a.jpg", "https://img1.doubanio.com/view/photo/l/p1.jpg",
      "/t/p/original/a.jpg", "https://img.local/a.jpg?u=/t/p/original/a.jpg",
    ] {
      XCTAssertNil(TopShelfRefreshClient.reducedTMDBBackdropPath(unchanged), unchanged)
    }
    XCTAssertNil(TopShelfRefreshClient.reducedTMDBBackdropPath(nil))
  }

  func testExtensionDownloadsCachedAndProxiedImagesWithItsOwnResourceCookie() async throws {
    for (host, cache, bangumi, expectedPath) in [
      ("http://image.local", true, false, "/mp/api/v1/system/cache/image"),
      ("https://img.doubanio.com", false, false, "/mp/api/v1/system/img/0"),
      ("https://lain.bgm.tv", false, true, "/mp/api/v1/system/img/1"),
    ] {
      TopShelfRefreshURLProtocol.configure(image: originalImageData)
      TopShelfRefreshURLProtocol.imageHost = host
      TopShelfRefreshURLProtocol.resourceCookie = "resource_cookie=owner; Path=/mp/api/v1/system"
      try configureImages(cache: cache, bangumi: bangumi)
      try await refresh()
      XCTAssertEqual(store.presentation(at: Date())?.items.count, 6, expectedPath)
      let images = TopShelfRefreshURLProtocol.requests.filter { $0.url?.path == expectedPath }
      XCTAssertEqual(images.count, 6, expectedPath)
      for image in images {
        XCTAssertEqual(image.value(forHTTPHeaderField: "Cookie"), "resource_cookie=owner")
        XCTAssertEqual(image.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
      }
    }
  }

  func testExtensionDoesNotReuseResourceCookiesFromPreviousRefresh() async throws {
    try configureImages(cache: true)
    TopShelfRefreshURLProtocol.resourceCookie = "resource_cookie=owner; Path=/"
    try await refresh()
    let previous = try XCTUnwrap(store.loadState())
    XCTAssertEqual(previous.snapshot?.items.count, 6)
    TopShelfRefreshURLProtocol.configure(image: originalImageData)
    TopShelfRefreshURLProtocol.offset = 100
    try await refresh()
    XCTAssertTrue(
      TopShelfRefreshURLProtocol.requests.contains { $0.url?.path.hasSuffix("/system/cache/image") == true })
    XCTAssertEqual(try store.loadState(), previous)
    XCTAssertTrue(
      TopShelfRefreshURLProtocol.requests.allSatisfy {
        $0.value(forHTTPHeaderField: "Cookie") == nil
      })
  }

  func testPartialExtensionRefreshKeepsPreviousBatchWhenResourceCookieIsRejected() async throws {
    try configureImages(cache: true)
    TopShelfRefreshURLProtocol.resourceCookie = "resource_cookie=owner; Path=/"
    try await refresh()
    let published = try XCTUnwrap(store.loadState()?.snapshot)
    XCTAssertEqual(published.items.count, 6)

    TopShelfRefreshURLProtocol.configure(image: originalImageData)
    TopShelfRefreshURLProtocol.resourceCookie = "resource_cookie=owner; Path=/"
    TopShelfRefreshURLProtocol.rejectSecondImage = true
    TopShelfRefreshURLProtocol.offset = 100
    try await refresh()
    let requests = TopShelfRefreshURLProtocol.requests
    XCTAssertEqual(requests.filter { $0.url?.path.hasSuffix("/system/cache/image") == true }.count, 2)
    XCTAssertFalse(requests.contains { $0.url?.path.hasSuffix("/user/current") == true })
    XCTAssertEqual(try store.loadState()?.snapshot, published)
  }

  func testExtensionUsesCDNCookieAfterLeavingProtectedImage() async throws {
    TopShelfRefreshURLProtocol.configure(image: originalImageData)
    TopShelfRefreshURLProtocol.resourceCookie = "resource_cookie=owner; Path=/"
    TopShelfRefreshURLProtocol.imageRedirectTarget = URL(string: "http://image.local/grant")
    try configureImages(cache: true)
    try await refresh()
    let grants = TopShelfRefreshURLProtocol.requests.filter { $0.url?.path == "/grant" }
    let posters = TopShelfRefreshURLProtocol.requests.filter { $0.url?.path == "/private/poster" }
    XCTAssertFalse(grants.isEmpty)
    XCTAssertEqual(posters.count, grants.count)
    XCTAssertTrue(grants.allSatisfy { $0.value(forHTTPHeaderField: "Cookie") == nil })
    XCTAssertTrue(posters.allSatisfy { $0.value(forHTTPHeaderField: "Cookie") == "poster=granted" })
    XCTAssertTrue((grants + posters).allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == nil })
  }

  func testExtensionImageRedirectKeepsCookieOnlyInsideProtectedBoundary() async throws {
    for target in [
      "http://shelf.local/mp/api/v1/system/img/0?redirected=true",
      "https://shelf.local/mp/api/v1/system/img/0?redirected=true",
      "http://image.local/redirected.jpg",
    ] {
      TopShelfRefreshURLProtocol.configure(image: originalImageData)
      TopShelfRefreshURLProtocol.resourceCookie = "resource_cookie=owner; Path=/"
      TopShelfRefreshURLProtocol.imageRedirectTarget = URL(string: target)
      try configureImages(cache: true)
      try await refresh()
      XCTAssertEqual(store.presentation(at: Date())?.items.count, 6)
      let redirected = try XCTUnwrap(
        TopShelfRefreshURLProtocol.requests.first {
          $0.url?.absoluteString == target
        })
      let protected = target.contains("/api/v1/system/")
      XCTAssertEqual(
        redirected.value(forHTTPHeaderField: "Cookie"),
        protected ? "resource_cookie=owner" : nil)
      XCTAssertEqual(
        redirected.value(forHTTPHeaderField: "Authorization"),
        protected ? "Bearer test-token" : nil)
    }
  }

  func testPresentationDeadlineCancelsStalledRequestsAndReturnsExistingCards() async throws {
    try await refresh()
    let previous = try XCTUnwrap(store.loadState())
    let cached = try XCTUnwrap(store.presentation(at: Date()))
    for stall in [TopShelfRefreshURLProtocol.Stall.recommendation, .imageHeaders, .imageBody] {
      TopShelfRefreshURLProtocol.configure(image: originalImageData)
      TopShelfRefreshURLProtocol.offset = 100
      TopShelfRefreshURLProtocol.stall = stall
      let start = ContinuousClock.now
      let presentation = await refreshClient().loadPresentation(
        refreshTimeout: .milliseconds(150), at: expired)
      XCTAssertLessThan(start.duration(to: .now), .seconds(1))
      XCTAssertEqual(presentation, cached)
      XCTAssertEqual(try store.loadState(), previous)
      XCTAssertFalse(TopShelfRefreshURLProtocol.stoppedRequests.isEmpty)
      let count = TopShelfRefreshURLProtocol.requests.count
      try await Task.sleep(for: .milliseconds(100))
      XCTAssertEqual(
        TopShelfRefreshURLProtocol.requests.count, count,
        "返回缓存后不能继续请求海报 fallback 或后续卡片")
    }
  }

  func testCancelledPartialRefreshKeepsPublishedImageBytesAndReclaimsUnpublishedFiles() async throws
  {
    try await refresh()
    let published = try XCTUnwrap(store.loadState())
    let files = try TopShelfTestArtwork.resourceFiles(in: directory)
    for round in 1...3 {
      TopShelfRefreshURLProtocol.configure(image: TopShelfTestArtwork.data)
      TopShelfRefreshURLProtocol.offset = 100 * round
      TopShelfRefreshURLProtocol.stall = .secondDetail
      let prepared = expectation(description: "第一张已落盘，第二张详情阻塞")
      TopShelfRefreshURLProtocol.onStall = { prepared.fulfill() }
      let client = refreshClient()
      let expired = expired
      let task = Task { await client.loadPresentation(refreshTimeout: .seconds(2), at: expired) }
      await fulfillment(of: [prepared], timeout: 3)
      let result = await task.value
      XCTAssertEqual(result?.items.count, 6)
      XCTAssertEqual(try store.loadState(), published)
      let remaining = try TopShelfTestArtwork.resourceFiles(in: directory)
      for (path, data) in files {
        XCTAssertTrue(remaining[path] == data, "旧资源实际字节必须保持不变：\(path)")
      }
      try TopShelfTestArtwork.ageResources(in: directory, by: 3 * 86400)
      TopShelfRefreshURLProtocol.failRequests = true
      _ = await client.loadPresentation(at: expired)
      XCTAssertEqual(
        Set(try TopShelfTestArtwork.resourceFiles(in: directory).keys), Set(files.keys),
        "超过宽限期的孤立文件必须在失败刷新中回收，不能等待成功发布")
    }
  }

  func testPresentationDeadlineAppliesToEntireBatchNotEachRequest() async throws {
    try await refresh()
    let previous = try XCTUnwrap(store.loadState())
    let cached = try XCTUnwrap(store.presentation(at: Date()))
    TopShelfRefreshURLProtocol.configure(image: TopShelfTestArtwork.data)
    TopShelfRefreshURLProtocol.offset = 100
    TopShelfRefreshURLProtocol.responseDelay = 0.04
    let start = ContinuousClock.now
    let presentation = await refreshClient().loadPresentation(
      refreshTimeout: .milliseconds(150), at: expired)
    XCTAssertLessThan(start.duration(to: .now), .seconds(1))
    XCTAssertGreaterThanOrEqual(TopShelfRefreshURLProtocol.requests.count, 2)
    XCTAssertLessThan(TopShelfRefreshURLProtocol.requests.count, 13)
    XCTAssertEqual(presentation, cached)
    XCTAssertEqual(try store.loadState(), previous, "超时后的半批内容不能替换已有整批")
  }

  func testPresentationReturnsRefreshedCardsWhenBatchFinishesWithinBudget() async throws {
    try await refresh()
    TopShelfRefreshURLProtocol.offset = 100
    let presentation = await refreshClient().loadPresentation(at: expired)
    XCTAssertEqual(presentation?.items.count, 6)
    XCTAssertEqual(presentation?.items.first?.title, "卡片100")
    XCTAssertEqual(store.presentation(at: Date()), presentation)
  }

  func testPresentationWithoutCacheReturnsNilAfterDeadline() async throws {
    TopShelfRefreshURLProtocol.stall = .recommendation
    let start = ContinuousClock.now
    let presentation = await refreshClient().loadPresentation(refreshTimeout: .milliseconds(150))
    XCTAssertLessThan(start.duration(to: .now), .seconds(1))
    XCTAssertNil(presentation)
    XCTAssertNil(try store.loadState()?.snapshot)
  }

  func testPresentationCancellationStopsRefreshAndRetainsExistingCards() async throws {
    try await refresh()
    let previous = try XCTUnwrap(store.loadState())
    let stalled = expectation(description: "刷新已开始等待网络")
    TopShelfRefreshURLProtocol.stall = .recommendation
    TopShelfRefreshURLProtocol.onStall = { stalled.fulfill() }
    let client = refreshClient()
    let expired = expired
    let task = Task { await client.loadPresentation(refreshTimeout: .seconds(5), at: expired) }
    await fulfillment(of: [stalled], timeout: 1)
    let start = ContinuousClock.now
    task.cancel()
    let presentation = await task.value
    XCTAssertLessThan(start.duration(to: .now), .seconds(1))
    XCTAssertEqual(presentation?.items.count, 6)
    XCTAssertEqual(try store.loadState(), previous)
  }

  func testPresentationNeverReturnsRevokedCacheAfterTimeout() async throws {
    try await refresh()
    let store = try XCTUnwrap(store)
    TopShelfRefreshURLProtocol.stall = .recommendation
    TopShelfRefreshURLProtocol.onStall = {
      try? store.invalidatePublishedState(.disabled(selection: nil))
    }
    let presentation = await refreshClient().loadPresentation(
      refreshTimeout: .milliseconds(150), at: expired)
    XCTAssertNil(presentation)
    XCTAssertNil(try store.loadState()?.activeSessionID)
  }

  func testBatchWithinSixHoursIsShownWithoutAnyRequest() async throws {
    try await refresh()
    let published = try XCTUnwrap(store.loadState())
    let generatedAt = try XCTUnwrap(published.snapshot?.generatedAt)
    TopShelfRefreshURLProtocol.configure(image: originalImageData)
    TopShelfRefreshURLProtocol.offset = 100
    let presentation = await refreshClient().loadPresentation(
      at: generatedAt.addingTimeInterval(TopShelfSnapshot.freshness - 1))
    XCTAssertEqual(presentation?.items.first?.title, "卡片0")
    XCTAssertTrue(TopShelfRefreshURLProtocol.requests.isEmpty)
    XCTAssertEqual(try store.loadState(), published)
  }

  func testExpiredBatchDownloadsOnlyCardsThatAreNew() async throws {
    try await refresh()
    let published = try XCTUnwrap(store.loadState()?.snapshot)
    TopShelfRefreshURLProtocol.configure(image: originalImageData)
    TopShelfRefreshURLProtocol.offset = 2
    _ = await refreshClient().loadPresentation(at: expired)
    let current = try XCTUnwrap(store.loadState()?.snapshot)
    XCTAssertEqual(current.items.map(\.title), (2...7).map { "卡片\($0)" })
    XCTAssertEqual(
      current.items.prefix(4).map(\.imageRelativePath), published.items.suffix(4).map(\.imageRelativePath))
    let details = TopShelfRefreshURLProtocol.requests.compactMap { request -> String? in
      guard request.url?.host == "shelf.local", let path = request.url?.path, path.contains("/media/")
      else { return nil }
      return path
    }
    XCTAssertEqual(details, ["/mp/api/v1/media/id+6/中文", "/mp/api/v1/media/id+7/中文"])
    XCTAssertEqual(imageRequestPaths().count, 2)
  }

  func testDifferentListBackdropRescuesFailedDetailImageBeforePoster() async throws {
    TopShelfRefreshURLProtocol.listBackdrop = "http://image.local/list.jpg"
    TopShelfRefreshURLProtocol.imageOverride = { url in
      url.path.contains("/media/") ? Data([0]) : nil
    }
    try await refresh()
    let paths = imageRequestPaths()
    XCTAssertEqual(paths.count, 12)
    XCTAssertTrue(paths.enumerated().allSatisfy { index, path in
      index.isMultiple(of: 2) ? path.contains("/media/") : path == "/list.jpg"
    })
    let items = try XCTUnwrap(store.loadState()?.snapshot?.items)
    XCTAssertEqual(items.count, 6)
    XCTAssertTrue(items.allSatisfy { $0.needsImageRetry == nil && $0.nextBackdropCheck == nil })
  }

  func testReducedListBackdropCompletesCardEvenWhenDetailFails() async throws {
    let oversized = try validImage(byteCount: TopShelfRefreshClient.maximumImageBytes + 1)
    TopShelfRefreshURLProtocol.failDetails = true
    TopShelfRefreshURLProtocol.listBackdrop = "http://image.local/t/p/original/list.jpg"
    TopShelfRefreshURLProtocol.imageOverride = { url in
      url.path == "/t/p/original/list.jpg" ? oversized : nil
    }
    try await refresh()
    let published = try XCTUnwrap(store.loadState()?.snapshot)
    XCTAssertEqual(published.items.count, 6)
    XCTAssertEqual(imageRequestPaths().filter { $0 == "/t/p/w1280/list.jpg" }.count, 6)
    XCTAssertTrue(published.items.allSatisfy { $0.needsImageRetry == nil && $0.nextBackdropCheck == nil })

    TopShelfRefreshURLProtocol.configure(image: originalImageData)
    _ = await refreshClient().loadPresentation(
      at: published.generatedAt.addingTimeInterval(TopShelfSnapshot.freshness - 1))
    XCTAssertTrue(TopShelfRefreshURLProtocol.requests.isEmpty)
  }

  func testPosterOnlyShelfChecksAgainAtSixHoursAndReusesPosterUntilThen() async throws {
    TopShelfRefreshURLProtocol.omitBackdrop = true
    try await refresh()
    let published = try XCTUnwrap(store.loadState()?.snapshot)
    XCTAssertEqual(imageRequestPaths(), (0...5).map { "/\($0).jpg" })
    let deadline = published.generatedAt.addingTimeInterval(TopShelfSnapshot.freshness)
    TopShelfRefreshURLProtocol.configure(image: originalImageData)
    _ = await refreshClient().loadPresentation(at: deadline.addingTimeInterval(-1))
    XCTAssertTrue(TopShelfRefreshURLProtocol.requests.isEmpty)
    _ = await refreshClient().loadPresentation(at: deadline)
    let renewed = try XCTUnwrap(store.loadState()?.snapshot)
    XCTAssertEqual(renewed.items.count, 6)
    XCTAssertEqual(imageRequestPaths().count, 6)
    XCTAssertTrue(imageRequestPaths().allSatisfy { $0.contains("/media/") })
    XCTAssertTrue(renewed.items.allSatisfy { $0.needsImageRetry == nil && $0.nextBackdropCheck == nil })
    XCTAssertNotEqual(renewed.items.map(\.imageRelativePath), published.items.map(\.imageRelativePath))
  }

  func testDetailFailureKeepsListPosterAcrossRetriesUntilBackdropArrives() async throws {
    TopShelfRefreshURLProtocol.failDetails = true
    try await refresh()
    let published = try XCTUnwrap(store.loadState()?.snapshot)
    XCTAssertEqual(published.items.count, 6, "取不到详情也要出卡片")
    XCTAssertTrue(published.items.allSatisfy { $0.needsImageRetry == true })
    XCTAssertEqual(imageRequestPaths(), (0...5).map { "/\($0).jpg" })

    TopShelfRefreshURLProtocol.configure(image: originalImageData)
    _ = await refreshClient().loadPresentation(
      at: published.generatedAt.addingTimeInterval(TopShelfSnapshot.incompleteFreshness - 1))
    XCTAssertTrue(TopShelfRefreshURLProtocol.requests.isEmpty)
    TopShelfRefreshURLProtocol.failDetails = true
    let retryDate = published.generatedAt.addingTimeInterval(TopShelfSnapshot.incompleteFreshness)
    _ = await refreshClient().loadPresentation(at: retryDate)
    let retried = try XCTUnwrap(store.loadState()?.snapshot)
    XCTAssertEqual(retried.generatedAt, retryDate)
    XCTAssertEqual(retried.items, published.items)
    XCTAssertTrue(imageRequestPaths().isEmpty, "详情仍失败时不重下列表海报")

    TopShelfRefreshURLProtocol.configure(image: originalImageData)
    _ = await refreshClient().loadPresentation(
      at: retryDate.addingTimeInterval(TopShelfSnapshot.incompleteFreshness))
    let recovered = try XCTUnwrap(store.loadState()?.snapshot)
    XCTAssertEqual(recovered.items.count, 6)
    XCTAssertTrue(recovered.items.allSatisfy { $0.needsImageRetry == nil })
    XCTAssertEqual(imageRequestPaths().count, 6)
    XCTAssertTrue(imageRequestPaths().allSatisfy { $0.hasPrefix("/mp/api/v1/media/") })
  }

  /// 上一批已经过期的时刻。
  private var expired: Date { Date().addingTimeInterval(TopShelfSnapshot.freshness + 60) }

  private func refreshClient() -> TopShelfRefreshClient {
    TopShelfRefreshClient(store: store, transport: transport, readToken: { _ in "test-token" })
  }

  private func configureImages(cache: Bool, bangumi: Bool = false) throws {
    try store.saveState(
      TopShelfSharedState(
        schemaVersion: TopShelfSharedState.currentSchemaVersion, activeSessionID: "owner", selection: selection, snapshot: nil,
        refreshConfiguration: TopShelfRefreshConfiguration(
          sessionID: "owner", baseURL: "http://shelf.local/mp", useImageCache: cache,
          bangumiProxyEnabled: bangumi, bangumiImageDomain: nil)))
  }

  func testExtensionExploreCardsRetainOriginWhenSelectionLaterChanges() async throws {
    let previous = try XCTUnwrap(store.loadState())
    var exploration = ExploreConfiguration()
    exploration.selectedType = .tvs
    exploration.tmdbLanguage = "zh"
    let selection = TopShelfSelection(exploration: exploration)
    try store.saveState(TopShelfSharedState(
      schemaVersion: TopShelfSharedState.currentSchemaVersion, activeSessionID: previous.activeSessionID, selection: selection,
      snapshot: nil, refreshConfiguration: previous.refreshConfiguration))
    try await refresh()
    let card = try XCTUnwrap(store.loadState()?.snapshot?.items.first)
    let payload = try XCTUnwrap(TopShelfDeepLink.payload(from: card.displayURL))
    XCTAssertEqual(payload.entryOrigin, .explore)
    XCTAssertEqual(PendingTopShelfRoute(payload: payload)?.targetTab, .explore)
    try store.saveState(previous)
    XCTAssertEqual(TopShelfDeepLink.payload(from: card.displayURL)?.entryOrigin, .explore)
    let request = try XCTUnwrap(TopShelfRefreshURLProtocol.requests.first {
      $0.url?.path.contains("discover/tmdb_tvs") == true
    })
    XCTAssertEqual(URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?
      .queryItems?.first { $0.name == "with_original_language" }?.value, "zh")
  }

  func testExtensionRecoversAfterEntireCachePurgeWithoutOpeningAppAndLogoutStaysRevoked()
    async throws
  {
    let suite = "top-shelf-recovery-\(UUID())"
    // 实体 Apple TV 上 synchronize() 返回 false，但值仍会写入；恢复不能依赖它的返回值。
    let defaults = try XCTUnwrap(UnsynchronizedDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let initial = try XCTUnwrap(store.loadState())
    store = TopShelfSharedStore(containerURL: directory, persistentDefaults: defaults)
    try store.saveState(initial)
    try await refresh()
    try FileManager.default.removeItem(at: directory.appendingPathComponent("Library/Caches"))
    store = TopShelfSharedStore(
      containerURL: directory,
      persistentDefaults: try XCTUnwrap(UnsynchronizedDefaults(suiteName: suite)))
    let recovered = try XCTUnwrap(store.loadState())
    XCTAssertEqual(recovered.activeSessionID, "owner")
    XCTAssertEqual(recovered.selection, selection)
    XCTAssertNil(recovered.snapshot)
    try await refresh()
    XCTAssertEqual(store.presentation(at: Date())?.items.count, 6)
    try store.invalidatePublishedState(.disabled(selection: nil))
    try FileManager.default.removeItem(at: directory.appendingPathComponent("Library/Caches"))
    store = TopShelfSharedStore(
      containerURL: directory,
      persistentDefaults: try XCTUnwrap(UnsynchronizedDefaults(suiteName: suite)))
    let requestCount = TopShelfRefreshURLProtocol.requests.count
    try await refresh()
    XCTAssertEqual(TopShelfRefreshURLProtocol.requests.count, requestCount)
    XCTAssertNil(try store.loadState()?.activeSessionID)
    XCTAssertNil(store.presentation(at: Date()))
  }

  func testAPIUpgradeWithExplicitDefaultResponsePortRetainsAuthorizationAndPublishes() async throws {
    let destination = URL(string: "https://shelf.local/mp/api/v1/recommend/custom/?sort=hot&filter=A%2BB&page=1")!
    TopShelfRefreshURLProtocol.redirectTarget = destination
    try await refresh()
    let request = try XCTUnwrap(TopShelfRefreshURLProtocol.requests.first { $0.url == destination })
    XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Bearer test-token")
    XCTAssertEqual(store.presentation(at: Date())?.items.count, 6)
  }

  func testRedirectCannotLeaveOriginOrAPIPathAndKeepsOldContent() async throws {
    // URLProtocol 在 delegate 拒绝跳转后仍会等待资源超时，缩短这个替身的等待时间。
    let configuration = transport.configuration
    configuration.timeoutIntervalForResource = 1
    transport.invalidateAndCancel()
    transport = URLSession(configuration: configuration)
    try await refresh()
    let old = try store.loadState()
    for destination in [
      "http://shelf.local/mp/api/v1/recommend/custom/",
      "http://shelf.local/mp/api/v1/recommend/custom/?sort=hot&filter=A%2BB&page=2",
      "http://other.local/mp/api/v1/recommend/custom/",
      "http://shelf.local:81/mp/api/v1/recommend/custom/",
      "http://shelf.local/mp/api/v1evil/recommend/custom/",
      "http://shelf.local/mp/api/v1/subscribe/search",
      "https://shelf.local/mp/api/v1/recommend/custom/",
    ] {
      let url = try XCTUnwrap(URL(string: destination))
      TopShelfRefreshURLProtocol.redirectTarget = url
      do {
        try await refresh()
        XCTFail("不允许跨出鉴权范围")
      } catch {}
      XCTAssertFalse(TopShelfRefreshURLProtocol.requests.contains { $0.url == url })
      XCTAssertEqual(try store.loadState(), old)
    }
  }

  /// 服务器地址是 https 时，同一端点降到 http 也不跟随：令牌不能明文发出。
  func testAPIDowngradeToHTTPIsRefusedWithoutSendingToken() async throws {
    let configuration = transport.configuration
    configuration.timeoutIntervalForResource = 1
    transport.invalidateAndCancel()
    transport = URLSession(configuration: configuration)
    try store.saveState(
      TopShelfSharedState(
        schemaVersion: TopShelfSharedState.currentSchemaVersion, activeSessionID: "owner", selection: selection, snapshot: nil,
        refreshConfiguration: TopShelfRefreshConfiguration(
          sessionID: "owner", accountKey: "0011223344556677", baseURL: "https://shelf.local/mp",
          useImageCache: false, bangumiProxyEnabled: false, bangumiImageDomain: nil)))
    let destination = try XCTUnwrap(
      URL(string: "http://shelf.local/mp/api/v1/recommend/custom/?sort=hot&filter=A%2BB&page=1"))
    TopShelfRefreshURLProtocol.redirectTarget = destination
    do {
      try await refresh()
      XCTFail("不允许降到 http")
    } catch {}
    let requests = TopShelfRefreshURLProtocol.requests
    XCTAssertEqual(requests.first?.url?.scheme, "https")
    XCTAssertFalse(requests.contains { $0.url?.host == "shelf.local" && $0.url?.scheme == "http" })
    XCTAssertNil(try store.loadState()?.snapshot)
  }

  func testAppAndExtensionUseSameSystemCardIdentifier() async throws {
    try await refresh()
    let extensionItem = try XCTUnwrap(store.loadState()?.snapshot?.items.first)
    let service = APIService.isolatedTestingInstance()
    let user = Token(
      access_token: "test", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["discovery": true], user_id: 802, user_name: "test", avatar: nil)
    service.replaceSessionForTesting(
      baseURL: "http://shelf.local/mp", token: "test", currentUser: user)
    service.settingsForTesting = try JSONDecoder().decode(GlobalSettings.self, from: Data("{}".utf8))
    let media = MediaInfo(
      tmdb_id: 1, source: "custom", media_id: "id+0/中文", title: "卡片0",
      type: "电影+原声", poster_path: "http://image.local/0.jpg")
    let manager = TopShelfManager(
      manager: service.fixtureManager, store: store,
      fetchSources: { [] }, fetchRecommendations: { _ in [media] }, fetchDetail: { $0 },
      fetchImage: { _ in TopShelfImageResource(data: TopShelfTestArtwork.data, fileExtension: "gif")
      },
      notifyChange: {})
    await manager.refreshNow()
    let appItem = try XCTUnwrap(store.loadState()?.snapshot?.items.first)
    XCTAssertEqual(appItem.identifier, extensionItem.identifier)
  }

  func testRefreshFailureRetainsOldContentWithoutExpiryOrChangingSelection() async throws {
    try await refresh()
    let previous = try XCTUnwrap(store.loadState())
    TopShelfRefreshURLProtocol.failRequests = true
    do {
      try await refresh()
      XCTFail("应报告请求失败")
    } catch {}
    XCTAssertEqual(try store.loadState(), previous)
    XCTAssertEqual(store.presentation(at: Date().addingTimeInterval(40 * 86400))?.items.count, 6)
  }

  func testCardFromReplacedBatchStillFindsItsImageAndMissingImageIsSkipped() async throws {
    try await refresh()
    let first = try XCTUnwrap(store.loadState()?.snapshot?.items.first)
    let payload = try XCTUnwrap(TopShelfDeepLink.payload(from: first.displayURL))
    TopShelfRefreshURLProtocol.offset = 100
    try await refresh()
    XCTAssertNotNil(store.cardImageURL(for: payload), "系统可能还显示着上一批")
    let current = try XCTUnwrap(store.loadState()?.snapshot?.items.first)
    try FileManager.default.removeItem(
      at: XCTUnwrap(store.imageURL(relativePath: current.imageRelativePath)))
    XCTAssertEqual(store.presentation(at: Date())?.items.count, 5)
    try store.invalidatePublishedState(.disabled(selection: selection))
    XCTAssertNil(store.cardImageURL(for: payload))
  }

  func testExtensionCannotPublishAfterLogoutDuringRequest() async throws {
    let store = try XCTUnwrap(store)
    TopShelfRefreshURLProtocol.onRecommendation = {
      try? store.invalidatePublishedState(.disabled(selection: nil))
    }
    do {
      try await refresh()
      XCTFail("旧请求应取消")
    } catch is CancellationError {}
    XCTAssertNil(try store.loadState()?.activeSessionID)
    XCTAssertNil(try store.loadState()?.snapshot)
  }

  func testStalePublisherCannotOverwriteAnotherPublishedBatch() async throws {
    let previous = try XCTUnwrap(store.loadState())
    try await refresh()
    let updated = try XCTUnwrap(store.loadState())
    XCTAssertThrowsError(try store.publish(XCTUnwrap(updated.snapshot), replacing: previous))
    XCTAssertEqual(try store.loadState(), updated)
  }

  func testForkSheetObservesHandlerAndRetiredHandlerCannotPresentAgain() async throws {
    let owner = TopShelfSheetOwner()
    let coordinator = ImageNavigationCoordinator(apiService: APIService.detailTestingInstance())
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: TopShelfSheetHost(owner: owner)
        .environmentObject(fixtureClient)
        .environmentObject(coordinator).environmentObject(NotificationManager(manager: fixtureClient.fixtureManager)))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await Task.sleep(for: .milliseconds(200))
    let share = try JSONDecoder().decode(
      SubscribeShare.self, from: Data(#"{"id":88,"share_title":"复用订阅回归"}"#.utf8))
    let previousHandler = owner.handler
    previousHandler.forkSheetRequest = share
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertNotNil(host.presentedViewController, "handler 的变化必须驱动正式 Fork Sheet 呈现")
    owner.handler = SubscriptionHandler(apiService: APIService.isolatedTestingInstance())
    try await Task.sleep(for: .milliseconds(700))
    XCTAssertNil(host.presentedViewController, "外部打开更换呈现 owner 后旧 Sheet 应关闭")
    previousHandler.forkSheetRequest = nil
    previousHandler.forkSheetRequest = share
    try await Task.sleep(for: .milliseconds(250))
    XCTAssertNil(host.presentedViewController, "旧异步回调只写旧 owner，不能覆盖新详情")
    owner.handler.forkSheetRequest = share
    try await Task.sleep(for: .milliseconds(500))
    XCTAssertNotNil(host.presentedViewController, "更换 owner 后正常复用订阅入口仍可用")
    owner.handler.forkSheetRequest = nil
    try await Task.sleep(for: .milliseconds(700))
  }

  func testRetainedSeasonDetailDismissesItsSubscriptionSheetOnExternalOpen() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(TopShelfRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(TopShelfRefreshURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let member = Token(
      access_token: "test", token_type: "bearer", super_user: FlexibleBool(false),
      permissions: ["subscribe": true], user_id: 803, user_name: "subscriber", avatar: nil)
    service.replaceSessionForTesting(baseURL: "http://shelf.local/mp", token: "test", currentUser: member)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.4.0")
    let model = SubscribeSeasonViewModel(
      mediaInfo: MediaInfo(tmdb_id: 42, title: "保留的分季页", type: "电视剧"), apiService: service)
    let coordinator = ImageNavigationCoordinator(apiService: service)
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(
      rootView: SubscribeSeasonContentView(viewModel: model)
        .environmentObject(service)
        .environmentObject(coordinator).environmentObject(NotificationManager(manager: service.fixtureManager)))
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await Task.sleep(for: .milliseconds(150))
    model.prepareSubscription(seasonNumber: 1)
    XCTAssertEqual(model.sheetSubscribe?.season, 1)
    _ = try await waitForPresentedController(on: host)
    NotificationCenter.default.post(
      name: .imageNavigationPresentationWillReset, object: service)
    for _ in 0..<60 {
      if host.presentedViewController == nil { break }
      try await Task.sleep(for: .milliseconds(50))
    }
    XCTAssertNil(model.sheetSubscribe)
    XCTAssertNil(model.showUnsubscribeConfirm)
    XCTAssertNil(host.presentedViewController)
    XCTAssertEqual(model.mediaInfo.title, "保留的分季页")
  }

  func testExternalCancellationDismissesMediaSearchSheetNestedAboveDownload() async throws {
    let snapshot = SystemSessionServiceSnapshot.capture(service: fixtureClient)
    defer { snapshot.restore(to: fixtureClient) }
    fixtureClient.replaceSessionForTesting(
      baseURL: "https://nested-sheet.local", token: nil, currentUser: nil)
    let owner = TopShelfNestedSheetOwner()
    let host = UIHostingController(rootView: TopShelfNestedSheetHost(owner: owner).environmentObject(fixtureClient))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previous?.makeKey()
    }
    try await Task.sleep(for: .milliseconds(100))
    owner.outer = true
    let outer = try await waitForPresentedController(on: host)
    owner.inner = true
    _ = try await waitForPresentedController(on: outer)
    XCTAssertNotNil(host.presentedViewController?.presentedViewController)
    NotificationCenter.default.post(
      name: .imageNavigationPresentationWillReset, object: fixtureClient)
    for _ in 0..<60 {
      if host.presentedViewController == nil { break }
      try await Task.sleep(for: .milliseconds(25))
    }
    XCTAssertNil(host.presentedViewController)
    XCTAssertFalse(owner.outer)
    XCTAssertFalse(owner.inner)
  }

  private func waitForPresentedController(on presenter: UIViewController) async throws
    -> UIViewController
  {
    for _ in 0..<60 {
      if let presented = presenter.presentedViewController,
        presented.viewIfLoaded?.window != nil, !presented.isBeingPresented,
        presented.transitionCoordinator == nil
      {
        return presented
      }
      try await Task.sleep(for: .milliseconds(50))
    }
    return try XCTUnwrap(nil as UIViewController?, "前置弹窗必须实际完成呈现")
  }

  func testSettingsRootAndSingleChoicePageRenderWithExistingRowStyle() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(TopShelfRefreshURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(TopShelfRefreshURLProtocol.self) }
    let service = APIService.isolatedTestingInstance()
    let token = Token(
      access_token: "test", token_type: "bearer", super_user: FlexibleBool(true),
      permissions: ["discovery": true, "search": true, "subscribe": true, "manage": true], user_id: 801,
      user_name: "preview", avatar: nil)
    service.replaceSessionForTesting(
      baseURL: "http://shelf.local/mp", token: "test", currentUser: token)
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.10")
    let manager = TopShelfManager(manager: service.fixtureManager, store: store)
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previous = scene.windows.first(where: \.isKeyWindow)
    let accounts = SettingsAccountBook()
    for page: SystemSettingsPage in [
      .root, .topShelfSelection, .topShelfRecommendations, .topShelfExplore,
      .topShelfExploreSources, .topShelfExploreField("sort"),
      .displayAndPages, .detail, .search, .about, .advanced, .playback, .playbackPreferences,
    ] {
      let window = UIWindow(windowScene: scene)
      let host = UIHostingController(
        rootView:
          SettingsInTabBar(service: service, page: page)
          .environment(\.accountBook, accounts)
          .environmentObject(service)
          .environmentObject(manager).background(Color(white: 0.1))
      )
      window.rootViewController = host
      window.makeKeyAndVisible()
      try await Task.sleep(for: .milliseconds(500))
      host.view.layoutIfNeeded()
      let image = UIGraphicsImageRenderer(bounds: window.bounds).image { _ in
        window.drawHierarchy(in: window.bounds, afterScreenUpdates: true)
      }
      let attachment = XCTAttachment(image: image)
      attachment.name = "TopShelf-settings-\(page)"
      attachment.lifetime = .keepAlways
      add(attachment)
      XCTAssertEqual(host.view.bounds.width, 1920, accuracy: 1)
      window.isHidden = true
      window.rootViewController = nil
    }
    previous?.makeKey()
  }
}

/// 设置页在真实界面里排在标签栏下面，截图也带上标签栏，才能看出一屏放得下多少。
private struct SettingsInTabBar: View {
  let service: APIService
  let page: SystemSettingsPage
  @State private var selection = "设置"

  var body: some View {
    TabView(selection: $selection) {
      ForEach(["媒体库", "订阅", "推荐", "探索"], id: \.self) { title in
        Tab(title, systemImage: AppSymbol.tabHome, value: title) { Color.clear }
      }
      Tab("设置", systemImage: AppSymbol.tabSettings, value: "设置") {
        SystemView(isSelected: false, apiService: service, initialPage: page)
      }
    }
  }
}

@MainActor @Observable
private final class SettingsAccountBook: AccountBook {
  nonisolated deinit {}

  let accounts = [
    AccountSummary(
      id: UUID(), loginID: UUID(), owner: nil, username: "preview", loginName: "preview",
      serverURL: "http://shelf.local/mp", avatar: nil, isAdministrator: false, credential: .keychain,
      backendVersion: "v3.3.10")
  ]
  var currentAccountID: UUID? { accounts[0].id }
  var lastUsedAccountID: UUID? { accounts[0].id }
  var selectsAccountAtLaunch = false
  let awaitsLaunchSelection = false
  let signInTarget: AccountSummary? = nil

  func switchAccount(to id: UUID) -> AccountSummary? { nil }
  func consumeSignInTarget() {}
  func addAccount(serverURL: String, username: String, password: String) async throws {}
  func relogin(_ account: AccountSummary, username: String, password: String) async throws {}
  func logout(_ account: AccountSummary) {}
  func remove(_ account: AccountSummary) -> Bool { false }
}

private final class UnsynchronizedDefaults: UserDefaults, @unchecked Sendable {
  override func synchronize() -> Bool { false }
}

private final class TopShelfRefreshURLProtocol: URLProtocol, @unchecked Sendable {
  enum Stall { case recommendation, imageHeaders, imageBody, secondDetail }
  private let workLock = NSLock()
  private var pendingResponse: DispatchWorkItem?
  private static let lock = NSLock()
  nonisolated(unsafe) static var responseDelay: TimeInterval = 0
  nonisolated(unsafe) static var stall: Stall?
  nonisolated(unsafe) static var onStall: (@Sendable () -> Void)?
  nonisolated(unsafe) private static var stopped: [URLRequest] = []
  static var stoppedRequests: [URLRequest] { lock.withLock { stopped } }
  nonisolated(unsafe) private static var image = Data()
  nonisolated(unsafe) private static var recorded: [URLRequest] = []
  nonisolated(unsafe) static var failRequests = false
  nonisolated(unsafe) static var failDetails = false
  nonisolated(unsafe) static var omitBackdrop = false
  nonisolated(unsafe) static var listBackdrop: String?
  nonisolated(unsafe) static var redirectTarget: URL?
  nonisolated(unsafe) static var imageHost = "http://image.local"
  nonisolated(unsafe) static var resourceCookie: String?
  nonisolated(unsafe) static var imageRedirectTarget: URL?
  nonisolated(unsafe) static var offset = 0
  nonisolated(unsafe) static var rejectSecondImage = false
  nonisolated(unsafe) static var onRecommendation: (@Sendable () -> Void)?
  /// 按图片地址返回不同字节；返回 nil 时使用默认图片。
  nonisolated(unsafe) static var imageOverride: (@Sendable (URL) -> Data?)?
  /// 图片响应是否带 Content-Length，用来分别覆盖按响应头拒绝与边下载边计数两条路径。
  nonisolated(unsafe) static var sendsImageContentLength = false
  static var requests: [URLRequest] { lock.withLock { recorded } }
  static func configure(image: Data) {
    lock.withLock {
      self.image = image
      recorded = []
      stopped = []
      responseDelay = 0
      stall = nil
      onStall = nil
      failRequests = false
      failDetails = false
      omitBackdrop = false
      listBackdrop = nil
      imageHost = "http://image.local"
      resourceCookie = nil
      imageRedirectTarget = nil
      offset = 0
      rejectSecondImage = false
      redirectTarget = nil
      onRecommendation = nil
      imageOverride = nil
      sendsImageContentLength = false
    }
  }
  static func reset() { configure(image: Data()) }
  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    let (delay, stall, onStall, image, offset) = Self.lock.withLock {
      Self.recorded.append(request)
      return (Self.responseDelay, Self.stall, Self.onStall, Self.image, Self.offset)
    }
    let isImage = request.url?.host == "image.local"
    if (stall == .recommendation && request.url!.path.contains("/recommend/"))
      || (isImage && (stall == .imageHeaders || stall == .imageBody))
      || (stall == .secondDetail && !isImage && request.url!.path.contains("/media/id+\(offset + 1)/"))
    {
      if stall == .imageBody {
        client?.urlProtocol(
          self,
          didReceive: HTTPURLResponse(
            url: request.url!, statusCode: 200, httpVersion: nil,
            headerFields: ["Content-Length": String(image.count)])!, cacheStoragePolicy: .notAllowed
        )
        client?.urlProtocol(self, didLoad: image.prefix(64))
      }
      onStall?()
      return
    }
    let work = DispatchWorkItem { [weak self] in self?.finishResponse() }
    workLock.withLock { pendingResponse = work }
    DispatchQueue.global().asyncAfter(deadline: .now() + delay, execute: work)
  }

  private func finishResponse() {
    let (image, failure, offset, callback, redirectTarget, imageHost, cookie, imageRedirect) = Self
      .lock.withLock {
      return (
          Self.image, Self.failRequests, Self.offset, Self.onRecommendation, Self.redirectTarget,
          Self.imageHost, Self.resourceCookie, Self.imageRedirectTarget
      )
    }
    let (imageOverride, sendsImageContentLength, failDetails, omitBackdrop, listBackdrop) = Self.lock.withLock {
      (Self.imageOverride, Self.sendsImageContentLength, Self.failDetails, Self.omitBackdrop, Self.listBackdrop)
    }
    let path = request.url!.path
    if URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.path
      == "/mp/api/v1/recommend/custom", let redirectTarget
    {
      // 模拟 URLSession 在响应地址上补全该协议的默认端口。
      var source = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
      source.port = source.scheme == "https" ? 443 : 80
      let response = HTTPURLResponse(
        url: source.url!, statusCode: 307, httpVersion: nil,
        headerFields: ["Location": redirectTarget.absoluteString])!
      client?.urlProtocol(
        self, wasRedirectedTo: URLRequest(url: redirectTarget), redirectResponse: response)
      return
    }
    if request.url?.host == "image.local", path == "/grant" {
      let target = URL(string: "http://image.local/private/poster")!
      let response = HTTPURLResponse(
        url: request.url!, statusCode: 302, httpVersion: nil,
        headerFields: ["Location": target.absoluteString, "Set-Cookie": "poster=granted; Path=/private"])!
      client?.urlProtocol(self, wasRedirectedTo: URLRequest(url: target), redirectResponse: response)
      return
    }
    let protectedImage = path.hasPrefix("/mp/api/v1/system/")
    let denied = Self.lock.withLock {
      Self.rejectSecondImage && Self.recorded.filter { $0.url?.path == path }.count == 2
    }
    let authenticatedImage = !denied && request.value(forHTTPHeaderField: "Cookie") == "resource_cookie=owner"
    if protectedImage, authenticatedImage, let imageRedirect, request.url != imageRedirect {
      let response = HTTPURLResponse(
        url: request.url!, statusCode: 302, httpVersion: nil,
        headerFields: ["Location": imageRedirect.absoluteString])!
      client?.urlProtocol(
        self, wasRedirectedTo: URLRequest(url: imageRedirect), redirectResponse: response)
      return
    }
    let data: Data
    let isImage = protectedImage || request.url!.host == "image.local"
    if isImage {
      data = imageOverride?(request.url!) ?? image
    } else if path.contains("/recommend/custom") || path.contains("/discover/tmdb_tvs") {
      callback?()
      let items: [[String: Any]] = (offset..<(offset + 10)).map { index in
        var item: [String: Any] = [
          "tmdb_id": index + 1, "media_source": "custom", "media_id": "id+\(index)/中文",
          "title": "卡片\(index)",
          "type": "电影+原声", "poster_path": "\(imageHost)/\(index).jpg",
        ]
        item["backdrop_path"] = listBackdrop
        return item
      }
      data = try! JSONSerialization.data(withJSONObject: ["success": true, "data": items])
    } else if path.contains("/media/") {
      let imagePath = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)!
        .percentEncodedPath
      var detail = ["title": "完整详情", "media_source": "custom", "media_id": "详情"]
      if !omitBackdrop { detail["backdrop_path"] = imageHost + imagePath + ".jpg" }
      data = try! JSONSerialization.data(withJSONObject: ["success": true, "data": detail])
    } else {
      data = Data("{}".utf8)
    }
    client?.urlProtocol(
      self,
      didReceive: HTTPURLResponse(
        url: request.url!,
        statusCode: failure || (failDetails && !isImage && path.contains("/media/")) ? 503 : (protectedImage && !authenticatedImage ? 401 : 200),
        httpVersion: nil,
        headerFields: !protectedImage && path.contains("/recommend/")
          ? cookie.map { ["Set-Cookie": $0] }
          : (isImage && sendsImageContentLength ? ["Content-Length": String(data.count)] : nil))!,
      cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {
    workLock.withLock { pendingResponse?.cancel() }
    Self.lock.withLock { Self.stopped.append(request) }
  }
}

@MainActor
private final class TopShelfSheetOwner: ObservableObject {
  @Published var handler = SubscriptionHandler(apiService: APIService.isolatedTestingInstance())
}

private struct TopShelfSheetHost: View {
  @ObservedObject var owner: TopShelfSheetOwner
  var body: some View { Text("根页保持不变").mediaSubscriptionAlerts(using: owner.handler) }
}

@MainActor
private final class TopShelfNestedSheetOwner: ObservableObject {
  @Published var outer = false
  @Published var inner = false
}

private struct TopShelfNestedSheetHost: View {
  @EnvironmentObject private var apiService: APIService
  @ObservedObject var owner: TopShelfNestedSheetOwner
  var body: some View {
    Text("底层页面")
      .sheet(isPresented: $owner.outer) {
        // 真实的嵌套：添加下载 Sheet 里的「媒体 ID」行会再弹出媒体搜索 Sheet。
        AddDownloadSheet(apiService: apiService, torrent: TorrentInfo(
          site: 1, site_name: "嵌套站点", site_order: 1, title: "待取消下载", description: "",
          enclosure: "https://example.test/nested", page_url: "https://example.test/nested",
          size: 1024, seeders: 1, peers: 0, pubdate: "2026-06-16 10:00:00",
          uploadvolumefactor: 1.0, downloadvolumefactor: 1.0, pri_order: 1, labels: [],
          volume_factor: "1x"
        ))
          .sheet(isPresented: $owner.inner) {
            ManualMediaSearchSheet(apiService: apiService, source: .themoviedb) { _, _ in }
          }
      }
  }
}
