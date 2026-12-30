import Kingfisher
import UIKit
import XCTest

@testable import MoviePilot_TV

@MainActor
final class MPImageWarmerTests: XCTestCase {
  @MainActor private lazy var fixtureClient = APIService.isolatedTestingInstance()

  func testOnlyMoviePilotDiskCacheRoutesCanBeWarmed() throws {
    let baseURL = "http://192.168.1.10:3000/mp"

    XCTAssertTrue(
      MPImageWarmer.isWarmable(
        try XCTUnwrap(
          URL(
            string:
              "http://192.168.1.10:3000/mp/api/v1/system/cache/image?url=https%3A%2F%2Fimage.tmdb.org%2Fposter.jpg"
          )
        ),
        baseURL: baseURL,
        imageCacheEnabled: true
      )
    )
    XCTAssertTrue(
      MPImageWarmer.isWarmable(
        try XCTUnwrap(
          URL(
            string:
              "http://192.168.1.10:3000/mp/api/v1/system/img/1?imgurl=https%3A%2F%2Flain.bgm.tv%2Fpic.jpg&cache=true"
          )
        ),
        baseURL: baseURL,
        imageCacheEnabled: true
      )
    )
    XCTAssertTrue(
      MPImageWarmer.isWarmable(
        try XCTUnwrap(
          URL(
            string:
              "http://192.168.1.10:3000/mp/api/v1/system/cache/image/?url=https%3A%2F%2Fimage.tmdb.org%2Fposter.jpg"
          )
        ),
        baseURL: baseURL,
        imageCacheEnabled: true
      ),
      "尾斜杠不能改变缓存图片端点的识别"
    )
    XCTAssertFalse(
      MPImageWarmer.isWarmable(
        try XCTUnwrap(
          URL(
            string:
              "http://192.168.1.10:3000/mp/api%2Fv1/system/img/1?imgurl=https%3A%2F%2Flain.bgm.tv%2Fpic.jpg&cache=true"
          )
        ),
        baseURL: baseURL,
        imageCacheEnabled: true
      ),
      "编码斜杠不是路径分隔符，不能算作受保护的缓存路由"
    )

    let rejectedURLs = [
      "https://image.tmdb.org/poster.jpg",
      "http://192.168.1.10:3000/mp/api/v1/system/img/0/api/v1/system/cache/image?url=poster.jpg",
      "http://192.168.1.10:3000/mp/api/v1/system/img/0/api/v1/system/img/1?imgurl=poster.jpg&cache=true",
      "http://192.168.1.10:3001/mp/api/v1/system/cache/image?url=https%3A%2F%2Fimage.tmdb.org%2Fposter.jpg",
      "http://192.168.1.10:3000/mp/api/v1/system/img/1?imgurl=https%3A%2F%2Flain.bgm.tv%2Fpic.jpg",
      "http://192.168.1.10:3000/mp/api/v1/system/img/0?imgurl=https%3A%2F%2Fexample.com%2Fpic.jpg",
    ]
    for value in rejectedURLs {
      XCTAssertFalse(
        MPImageWarmer.isWarmable(
          try XCTUnwrap(URL(string: value)),
          baseURL: baseURL,
          imageCacheEnabled: true
        ),
        value
      )
    }
    XCTAssertFalse(
      MPImageWarmer.isWarmable(
        try XCTUnwrap(
          URL(
            string:
              "http://192.168.1.10:3000/mp/api/v1/system/cache/image?url=https%3A%2F%2Fimage.tmdb.org%2Fposter.jpg"
          )
        ),
        baseURL: baseURL,
        imageCacheEnabled: false
      )
    )
  }

  func testWarmSessionAvoidsAppleTVURLCacheWithoutChangingConnectionLimit() {
    let defaults = URLSessionConfiguration.ephemeral
    let configuration = MPImageWarmer.makeConfiguration()

    XCTAssertNil(configuration.urlCache)
    XCTAssertEqual(configuration.requestCachePolicy, .reloadIgnoringLocalCacheData)
    XCTAssertFalse(configuration.httpShouldSetCookies)
    XCTAssertNil(configuration.httpCookieStorage)
    XCTAssertEqual(
      configuration.httpMaximumConnectionsPerHost,
      defaults.httpMaximumConnectionsPerHost
    )
  }

  func testWarmKeyIgnoresMoviePilotBaseURL() throws {
    let imageURL = "https%3A%2F%2Fimage.tmdb.org%2Ft%2Fp%2Fw500%2Fposter.jpg"
    let first = try XCTUnwrap(
      URL(string: "http://192.168.1.10:3000/api/v1/system/cache/image?url=\(imageURL)")
    )
    let second = try XCTUnwrap(
      URL(string: "https://moviepilot.example.com/api/v1/system/cache/image?url=\(imageURL)")
    )
    let trailingSlash = try XCTUnwrap(
      URL(string: "https://moviepilot.example.com/api/v1/system/cache/image/?url=\(imageURL)")
    )

    let base = "https://moviepilot.example.com"
    let key = try XCTUnwrap(MPImageWarmer.warmKey(for: second, baseURL: base))
    XCTAssertEqual(MPImageWarmer.warmKey(for: first, baseURL: "http://192.168.1.10:3000"), key)
    XCTAssertEqual(MPImageWarmer.warmKey(for: trailingSlash, baseURL: base), key)
    XCTAssertEqual(key, "https://image.tmdb.org/t/p/w500/poster.jpg")
  }

  func testInvalidNestedPathDoesNotDisplaceValidImageInBatch() async throws {
    MPImageWarmURLProtocol.reset(finishesImmediately: true)
    let configuration = MPImageWarmer.makeConfiguration()
    configuration.protocolClasses = [MPImageWarmURLProtocol.self]
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "https://warm.local/mp"
    service.useImageCache = true
    let warmer = MPImageWarmer(apiService: service, configuration: configuration)
    defer { warmer.tearDown() }
    let base = service.baseURL + "/api/v1/"
    let invalid = try XCTUnwrap(URL(string: base + "system/img/0/api/v1/system/cache/image?url=poster.jpg"))
    let valid = try XCTUnwrap(URL(string: base + "system/cache/image?url=poster.jpg"))
    let handles = await warmer.warm([invalid, valid, valid])
    XCTAssertEqual(handles.count, 1)
    try await waitUntil("warm completes") { warmer.cachedURLCount == 1 }
    XCTAssertEqual(MPImageWarmURLProtocol.requestCount(for: invalid), 0)
    XCTAssertEqual(MPImageWarmURLProtocol.requestCount(for: valid), 1)
  }

  func testMediaServerWarmRequestsKeepDistinctSizesAndDeduplicateTheSamePoster() async throws {
    MPImageWarmURLProtocol.reset(finishesImmediately: true)
    let configuration = MPImageWarmer.makeConfiguration()
    configuration.protocolClasses = [MPImageWarmURLProtocol.self]
    let service = APIService.isolatedTestingInstance()
    service.baseURLForTesting = "https://warm.local/mp"
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.6")
    service.useImageCache = true
    let warmer = MPImageWarmer(apiService: service, configuration: configuration)
    defer { warmer.tearDown() }
    let urls = try [384, 768].map { width in
      try XCTUnwrap(service.getMediaServerPosterImageURL(
        image: "https://emby.local/Items/1/Images/Primary", useCookies: true, cardPosterPixelWidth: width))
    }
    let handles = await warmer.warm(urls + urls)
    XCTAssertEqual(handles.count, 2)
    try await waitUntil("两种尺寸都完成预热") { warmer.cachedURLCount == 2 }
    for url in urls { XCTAssertEqual(MPImageWarmURLProtocol.requestCount(for: url), 1) }
  }

  func testResponseBodyIsCancelledImmediately() throws {
    let delegate = MPImageWarmSessionDelegate()
    let session = URLSession(configuration: .ephemeral)
    let url = try XCTUnwrap(URL(string: "https://example.com/image.jpg"))
    let task = session.dataTask(with: url)
    let response = try XCTUnwrap(
      HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "image/jpeg"]
      )
    )
    var disposition: URLSession.ResponseDisposition?

    delegate.urlSession(session, dataTask: task, didReceive: response) {
      disposition = $0
    }

    XCTAssertEqual(disposition, .cancel)
  }

  func testPublicImageRedirectFollowsBothSchemesWithoutCredentials() throws {
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let source = try XCTUnwrap(URL(string: "https://img.example.com/cover.jpg"))
    let response = try XCTUnwrap(HTTPURLResponse(url: source, statusCode: 302, httpVersion: nil, headerFields: nil))
    let task = session.dataTask(with: source)
    let delegate = MPImageWarmSessionDelegate()
    for scheme in ["https", "http"] {
      let target = try XCTUnwrap(URL(string: "\(scheme)://cdn.example.com/cover.jpg"))
      var request = URLRequest(url: target)
      request.setValue("private=1", forHTTPHeaderField: "Cookie")
      request.setValue("Bearer fixture", forHTTPHeaderField: "Authorization")
      let result = RedirectRequestBox()
      delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: request) {
        result.request = $0
      }
      XCTAssertEqual(result.request?.url, target)
      XCTAssertNil(result.request?.value(forHTTPHeaderField: "Cookie"))
      XCTAssertNil(result.request?.value(forHTTPHeaderField: "Authorization"))
    }
  }

  func testWarmDelegateAppliesProtectedImageRedirectPolicy() throws {
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let source = try XCTUnwrap(URL(string: "https://img.example.com/api/v1/system/img/0"))
    let task = session.dataTask(with: source)
    let delegate = MPImageWarmSessionDelegate()
    delegate.register(
      ImageRedirectDelegate(startedProtected: true, baseURL: "https://img.example.com") { _ in "c=1" },
      key: "poster.jpg", for: task)
    let response = try XCTUnwrap(
      HTTPURLResponse(url: source, statusCode: 302, httpVersion: nil, headerFields: nil))

    let followed = RedirectRequestBox()
    delegate.urlSession(
      session, task: task, willPerformHTTPRedirection: response,
      newRequest: URLRequest(
        url: try XCTUnwrap(URL(string: "https://img.example.com/api/v1/system/cache/image")))
    ) { followed.request = $0 }
    XCTAssertEqual(followed.request?.value(forHTTPHeaderField: "Cookie"), "c=1")

    let external = RedirectRequestBox()
    let cdn = try XCTUnwrap(URL(string: "https://plugin-cdn.example.com/cover.jpg"))
    delegate.urlSession(
      session, task: task, willPerformHTTPRedirection: response, newRequest: URLRequest(url: cdn)
    ) { external.request = $0 }
    XCTAssertEqual(external.request?.url, cdn)
    XCTAssertNil(external.request?.value(forHTTPHeaderField: "Cookie"))
  }

  func testWarmRedirectCookiesRespectHostPathSecureAndOriginalBoundary() throws {
    let session = URLSession(configuration: .ephemeral)
    defer { session.invalidateAndCancel() }
    let server = "https://mp.example.com"
    let protected = server + "/api/v1/system/cache/image"
    let task = session.dataTask(with: try XCTUnwrap(URL(string: protected)))
    let delegate = MPImageWarmSessionDelegate()
    let tracker = ImageRedirectDelegate(startedProtected: true, baseURL: server, token: "secret") { _ in "mp=private" }
    delegate.register(tracker, key: "poster", for: task)

    func hop(_ from: String, _ to: String, cookie: String? = nil) throws -> String? {
      let response = try XCTUnwrap(HTTPURLResponse(
        url: XCTUnwrap(URL(string: from)), statusCode: 302, httpVersion: nil,
        headerFields: cookie.map { ["Set-Cookie": $0] }))
      var proposed = URLRequest(url: try XCTUnwrap(URL(string: to)))
      proposed.setValue("mp=private", forHTTPHeaderField: "Cookie")
      proposed.setValue("Bearer secret", forHTTPHeaderField: "Authorization")
      let box = RedirectRequestBox()
      delegate.urlSession(session, task: task, willPerformHTTPRedirection: response, newRequest: proposed) {
        box.request = $0
      }
      let request = try XCTUnwrap(box.request)
      XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
      return request.value(forHTTPHeaderField: "Cookie")
    }

    let grant = "https://cdn.example.com/grant"
    let poster = "https://cdn.example.com/images/1"
    let insecure = "http://cdn.example.com/images/2"
    let other = "https://other.example.com/images/1"
    XCTAssertNil(try hop(protected, grant, cookie: "mp=private; Domain=example.com; Path=/"))
    XCTAssertEqual(try hop(grant, poster, cookie: "grant=ok; Secure; Path=/images"), "grant=ok")
    XCTAssertNil(try hop(poster, insecure))
    XCTAssertNil(try hop(insecure, grant))
    XCTAssertNil(try hop(grant, other, cookie: "parent=wide; Domain=example.com; Path=/"))
    XCTAssertNil(try hop(other, protected, cookie: "fake=mp; Domain=example.com; Path=/"))
  }

  func testInFlightWarmIsSharedUntilEveryOwnerCancels() async throws {
    MPImageWarmURLProtocol.reset(finishesImmediately: false)
    let configuration = MPImageWarmer.makeConfiguration()
    configuration.protocolClasses = [MPImageWarmURLProtocol.self]
    let warmer = MPImageWarmer(apiService: fixtureClient, configuration: configuration)
    let url = try XCTUnwrap(
      URL(
        string:
          "http://192.168.1.10:3000/api/v1/system/cache/image?url=https%3A%2F%2Fimage.tmdb.org%2Fin-flight.jpg"
      )
    )

    let firstHandle = await warmer.warm(
      url,
      baseURL: "http://192.168.1.10:3000",
      imageCacheEnabled: true
    )
    let secondHandle = await warmer.warm(
      url,
      baseURL: "http://192.168.1.10:3000",
      imageCacheEnabled: true
    )
    let first = try XCTUnwrap(firstHandle)
    let second = try XCTUnwrap(secondHandle)

    XCTAssertEqual(first.requestID, second.requestID)
    XCTAssertNotEqual(first.ownerID, second.ownerID)
    XCTAssertEqual(warmer.activeRequestCount, 1)

    warmer.cancel(first)
    XCTAssertEqual(warmer.activeRequestCount, 1)
    warmer.cancel(second)
    XCTAssertEqual(warmer.activeRequestCount, 0)
  }

  func testSuccessfulWarmURLIsSkippedUntilCacheExpires() async throws {
    MPImageWarmURLProtocol.reset(finishesImmediately: true)
    let configuration = MPImageWarmer.makeConfiguration()
    configuration.protocolClasses = [MPImageWarmURLProtocol.self]
    let clock = MPImageWarmTestClock()
    let warmer = MPImageWarmer(
      apiService: fixtureClient,
      configuration: configuration,
      recentWarmTTL: 60,
      now: { clock.now }
    )
    let url = try XCTUnwrap(
      URL(
        string:
          "http://192.168.1.10:3000/api/v1/system/cache/image?url=https%3A%2F%2Fimage.tmdb.org%2Fcached.jpg"
      )
    )

    let firstHandle = await warmer.warm(
      url,
      baseURL: "http://192.168.1.10:3000",
      imageCacheEnabled: true
    )
    XCTAssertNotNil(firstHandle)
    try await waitUntil("warm completes") {
      warmer.cachedURLCount == 1
    }

    let repeatedHandle = await warmer.warm(
      url,
      baseURL: "http://192.168.1.10:3000",
      imageCacheEnabled: true
    )
    XCTAssertNil(repeatedHandle)
    XCTAssertEqual(MPImageWarmURLProtocol.requestCount(for: url), 1)

    clock.advance(by: 61)
    let expiredHandle = await warmer.warm(
      url,
      baseURL: "http://192.168.1.10:3000",
      imageCacheEnabled: true
    )
    XCTAssertNotNil(expiredHandle)
    try await waitUntil("expired URL warms again") {
      MPImageWarmURLProtocol.requestCount(for: url) == 2
    }
  }

  func testTearDownStopsWarmingWhileClearKeepsWarmerUsable() async throws {
    MPImageWarmURLProtocol.reset(finishesImmediately: true)
    let configuration = MPImageWarmer.makeConfiguration()
    configuration.protocolClasses = [MPImageWarmURLProtocol.self]
    let warmer = MPImageWarmer(apiService: fixtureClient, configuration: configuration)
    let baseURL = "http://192.168.1.10:3000"
    func warmURL(_ name: String) throws -> URL {
      try XCTUnwrap(
        URL(
          string:
            "\(baseURL)/api/v1/system/cache/image?url=https%3A%2F%2Fimage.tmdb.org%2F\(name).jpg"
        )
      )
    }

    // clear() 只取消在途预热，预热器随后仍可使用。
    let clearedURL = try warmURL("cleared")
    let clearedHandle = await warmer.warm(
      clearedURL,
      baseURL: baseURL,
      imageCacheEnabled: true
    )
    XCTAssertNotNil(clearedHandle)
    warmer.clear()
    let reusableURL = try warmURL("reusable")
    let reusableHandle = await warmer.warm(
      reusableURL,
      baseURL: baseURL,
      imageCacheEnabled: true
    )
    XCTAssertNotNil(reusableHandle)
    try await waitUntil("clear 后仍能发起预热") {
      MPImageWarmURLProtocol.requestCount(for: reusableURL) == 1
    }

    // tearDown() 是终态：URLSession 失效后不再发出任何预热请求。
    warmer.tearDown()
    let afterTearDownURL = try warmURL("after-teardown")
    let afterTearDownHandle = await warmer.warm(
      afterTearDownURL,
      baseURL: baseURL,
      imageCacheEnabled: true
    )
    XCTAssertNil(afterTearDownHandle)
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(MPImageWarmURLProtocol.requestCount(for: afterTearDownURL), 0)
  }

  func testPosterFallbackBlurDoesNotChangeBackdropHeroProcessor() {
    let size = CGSize(width: 1920, height: 1080)
    let screenScale: CGFloat = 1
    let firstPage = MediaDetailBackgroundImage.heroProcessor(
      for: size,
      usingPosterAsBackdrop: false,
      screenScale: screenScale
    )
    let posterFallback = MediaDetailBackgroundImage.posterFallbackProcessor(
      for: size,
      screenScale: screenScale
    )
    let posterHero = MediaDetailBackgroundImage.heroProcessor(
      for: size,
      usingPosterAsBackdrop: true,
      screenScale: screenScale
    )

    XCTAssertTrue(firstPage.identifier.contains("com.moviepilot.hero-downsample"))
    XCTAssertFalse(firstPage.identifier.contains("DownsamplingImageProcessor"))
    XCTAssertFalse(firstPage.identifier.contains("BlurImageProcessor"))
    XCTAssertNotEqual(firstPage.identifier, posterFallback.identifier)
    XCTAssertEqual(posterHero.identifier, posterFallback.identifier)

    let downsamplingRange = try? XCTUnwrap(
      posterFallback.identifier.range(of: "com.moviepilot.hero-downsample")
    )
    let blurRange = try? XCTUnwrap(posterFallback.identifier.range(of: "BlurImageProcessor"))
    XCTAssertNotNil(downsamplingRange)
    XCTAssertNotNil(blurRange)
    if let downsamplingRange, let blurRange {
      XCTAssertLessThan(downsamplingRange.lowerBound, blurRange.lowerBound)
    }

    let heroOptions = KingfisherParsedOptionsInfo(
      MediaDetailBackgroundImage.heroOptions(
        for: size,
        scaleFactor: 1,
        usingPosterAsBackdrop: false
      )
    )
    XCTAssertEqual(heroOptions.processor.identifier, firstPage.identifier)
    XCTAssertFalse(heroOptions.cacheMemoryOnly)
    XCTAssertFalse(heroOptions.cacheOriginalImage)
    XCTAssertFalse(heroOptions.cacheSerializer.originalDataUsed)
    XCTAssertTrue(Self.skipsMemoryCache(heroOptions.memoryCacheExpiration))
    let posterOptions = KingfisherParsedOptionsInfo(
      MediaDetailBackgroundImage.heroOptions(
        for: size,
        scaleFactor: 1,
        usingPosterAsBackdrop: true
      )
    )
    XCTAssertFalse(posterOptions.cacheSerializer.originalDataUsed)
    XCTAssertTrue(Self.skipsMemoryCache(posterOptions.memoryCacheExpiration))
  }

  /// 背景预热不论何时完成都不会把解码大图写进内存缓存，页面放弃背景后无需再补删。
  func testHeroRetrievalNeverStoresDecodedBackgroundInMemory() async throws {
    let cache = ImageCache(name: "hero-retrieval-\(UUID().uuidString)")
    defer {
      cache.clearMemoryCache()
      cache.clearDiskCache()
    }
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent("hero-retrieval-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let fileURL = directory.appendingPathComponent("hero.png")
    let size = CGSize(width: 32, height: 18)
    let screenScale: CGFloat = 2
    let image = UIGraphicsImageRenderer(size: size).image { context in
      UIColor.green.setFill()
      context.cgContext.fill(CGRect(origin: .zero, size: size))
    }
    try XCTUnwrap(image.pngData()).write(to: fileURL)
    let provider = LocalFileImageDataProvider(fileURL: fileURL)
    var options = MediaDetailBackgroundImage.heroOptions(
      for: size,
      scaleFactor: screenScale,
      usingPosterAsBackdrop: false
    )
    options.append(.targetCache(cache))

    let result = try await KingfisherManager.shared.retrieveImage(
      with: .provider(provider),
      options: options
    )

    XCTAssertGreaterThan(result.image.size.width, 0)
    let processorIDs = [
      MediaDetailBackgroundImage.heroProcessor(
        for: size,
        usingPosterAsBackdrop: false,
        screenScale: screenScale
      ).identifier,
      DefaultImageProcessor.default.identifier,
    ]
    for processorID in processorIDs {
      XCTAssertNotEqual(
        cache.imageCachedType(forKey: provider.cacheKey, processorIdentifier: processorID),
        .memory
      )
    }
  }

  func testTransientDecodedImageSkipsMemoryCache() {
    let parsed = KingfisherParsedOptionsInfo([TransientDecodedImage.skipMemoryCache])
    XCTAssertTrue(Self.skipsMemoryCache(parsed.memoryCacheExpiration))
  }

  func testKingfisherMemoryCachePolicyChangesLimitOnExistingCache() {
    let cache = ImageCache(name: "memory-cache-policy-\(UUID().uuidString)")
    defer {
      cache.clearMemoryCache()
      cache.clearDiskCache()
    }

    KingfisherCachePolicy.apply(memoryOptimizationEnabled: false, to: cache)

    XCTAssertEqual(cache.memoryStorage.config.totalCostLimit, 300 * 1024 * 1024)
    KingfisherCachePolicy.apply(memoryOptimizationEnabled: true, to: cache)
    XCTAssertEqual(cache.memoryStorage.config.totalCostLimit, 250 * 1024 * 1024)
    guard case .seconds(let seconds) = cache.memoryStorage.config.expiration else {
      XCTFail("Expected a seconds-based memory cache expiration")
      return
    }
    XCTAssertEqual(seconds, 300)
  }

  func testKingfisherDiskCachePolicyUsesFixedTwoGigabyteDiskLimit() {
    let cache = ImageCache(name: "disk-cache-policy-\(UUID().uuidString)")
    defer {
      cache.clearMemoryCache()
      cache.clearDiskCache()
    }

    KingfisherCachePolicy.apply(memoryOptimizationEnabled: false, to: cache)
    XCTAssertEqual(cache.diskStorage.config.sizeLimit, 2 * 1024 * 1024 * 1024)

    KingfisherCachePolicy.apply(memoryOptimizationEnabled: true, to: cache)
    XCTAssertEqual(cache.diskStorage.config.sizeLimit, 2 * 1024 * 1024 * 1024)
  }

  func testDiskCacheCleanupScheduleRunsOncePerDay() throws {
    let suiteName = "disk-cache-schedule-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let schedule = DiskCacheCleanupSchedule(key: "cleanup")
    let now = Date()
    XCTAssertTrue(schedule.isDue(defaults: defaults, now: now))

    schedule.record(in: defaults, at: now)
    XCTAssertFalse(schedule.isDue(defaults: defaults, now: now.addingTimeInterval(23 * 60 * 60)))
    XCTAssertTrue(schedule.isDue(defaults: defaults, now: now.addingTimeInterval(25 * 60 * 60)))
    XCTAssertTrue(schedule.isDue(defaults: defaults, now: now.addingTimeInterval(-60)))
  }

  func testDiskCacheMaintenanceCleansWhenDueAndRecordsCompletion() async throws {
    let suiteName = "disk-cache-maintenance-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let now = Date()
    var sleptDurations: [Duration] = []
    var cleanCount = 0
    let runner = DiskCacheMaintenanceRunner(
      schedule: DiskCacheCleanupSchedule(key: "cleanup"),
      defaults: defaults,
      gate: DiskCacheCleanupGate(),
      now: { now },
      sleep: { duration in
        sleptDurations.append(duration)
        if sleptDurations.count > 1 { throw CancellationError() }
      },
      clean: { cleanCount += 1 }
    )

    await runner.run()

    XCTAssertEqual(cleanCount, 1)
    XCTAssertEqual(defaults.object(forKey: "cleanup") as? Date, now)
    XCTAssertEqual(
      sleptDurations,
      [KingfisherCachePolicy.launchCleanupDelay, KingfisherCachePolicy.cleanupInterval]
    )
  }

  func testDiskCacheMaintenanceSkipsCleanWhenNotDue() async throws {
    let suiteName = "disk-cache-maintenance-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let now = Date()
    DiskCacheCleanupSchedule(key: "cleanup").record(in: defaults, at: now)

    var sleptDurations: [Duration] = []
    var cleanCount = 0
    let runner = DiskCacheMaintenanceRunner(
      schedule: DiskCacheCleanupSchedule(key: "cleanup"),
      defaults: defaults,
      gate: DiskCacheCleanupGate(),
      now: { now },
      sleep: { duration in
        sleptDurations.append(duration)
        if sleptDurations.count > 1 { throw CancellationError() }
      },
      clean: { cleanCount += 1 }
    )

    await runner.run()

    XCTAssertEqual(cleanCount, 0)
    XCTAssertEqual(
      sleptDurations,
      [KingfisherCachePolicy.launchCleanupDelay, KingfisherCachePolicy.cleanupInterval]
    )
  }

  func testDiskCacheMaintenanceCleansAgainAfterInterval() async throws {
    let suiteName = "disk-cache-maintenance-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    var currentNow = Date()
    DiskCacheCleanupSchedule(key: "cleanup").record(in: defaults, at: currentNow)
    var refreshedNow = currentNow

    var sleptDurations: [Duration] = []
    var cleanCount = 0
    let runner = DiskCacheMaintenanceRunner(
      schedule: DiskCacheCleanupSchedule(key: "cleanup"),
      defaults: defaults,
      gate: DiskCacheCleanupGate(),
      now: { currentNow },
      sleep: { duration in
        sleptDurations.append(duration)
        if sleptDurations.count == 2 {
          currentNow = currentNow.addingTimeInterval(60)
          refreshedNow = currentNow
        }
        if sleptDurations.count > 2 { throw CancellationError() }
      },
      clean: { cleanCount += 1 }
    )

    await runner.run()

    XCTAssertEqual(cleanCount, 1)
    XCTAssertEqual(defaults.object(forKey: "cleanup") as? Date, refreshedNow)
    XCTAssertEqual(
      sleptDurations,
      [
        KingfisherCachePolicy.launchCleanupDelay, KingfisherCachePolicy.cleanupInterval,
        KingfisherCachePolicy.cleanupInterval,
      ]
    )
  }

  func testDiskCacheMaintenanceStopsWhenCancelledDuringLaunchDelay() async throws {
    let suiteName = "disk-cache-maintenance-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    var sleptDurations: [Duration] = []
    var cleanCount = 0
    let runner = DiskCacheMaintenanceRunner(
      schedule: DiskCacheCleanupSchedule(key: "cleanup"),
      defaults: defaults,
      gate: DiskCacheCleanupGate(),
      sleep: { duration in
        sleptDurations.append(duration)
        throw CancellationError()
      },
      clean: { cleanCount += 1 }
    )

    await runner.run()

    XCTAssertEqual(cleanCount, 0)
    XCTAssertNil(defaults.object(forKey: "cleanup"))
    XCTAssertEqual(sleptDurations, [KingfisherCachePolicy.launchCleanupDelay])
  }

  func testDiskCacheMaintenanceStopsWhenCancelledDuringIntervalWait() async throws {
    let suiteName = "disk-cache-maintenance-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    let now = Date()
    DiskCacheCleanupSchedule(key: "cleanup").record(in: defaults, at: now)

    var sleptDurations: [Duration] = []
    var cleanCount = 0
    let runner = DiskCacheMaintenanceRunner(
      schedule: DiskCacheCleanupSchedule(key: "cleanup"),
      defaults: defaults,
      gate: DiskCacheCleanupGate(),
      now: { now },
      sleep: { duration in
        sleptDurations.append(duration)
        if sleptDurations.count > 1 { throw CancellationError() }
      },
      clean: { cleanCount += 1 }
    )

    await runner.run()

    XCTAssertEqual(cleanCount, 0)
    XCTAssertEqual(
      sleptDurations,
      [KingfisherCachePolicy.launchCleanupDelay, KingfisherCachePolicy.cleanupInterval]
    )
  }

  func testDiskCacheCleanupGateSkipsWhileCleanupIsRunning() async {
    let gate = DiskCacheCleanupGate()
    let first = Task { @MainActor in
      await gate.run {
        try? await Task.sleep(for: .milliseconds(200))
      }
    }

    var spins = 0
    while !gate.isCleaning && spins < 1_000 {
      await Task.yield()
      spins += 1
    }
    XCTAssertTrue(gate.isCleaning)

    var secondRan = false
    let didRun = await gate.run { secondRan = true }
    XCTAssertFalse(didRun)
    XCTAssertFalse(secondRan)

    await first.value
    XCTAssertFalse(gate.isCleaning)
  }

  func testDiskCacheCleanupTrimsToHalfLimit() async throws {
    let cache = ImageCache(name: "disk-cache-cleanup-\(UUID().uuidString)")
    defer {
      cache.clearMemoryCache()
      try? FileManager.default.removeItem(at: cache.diskStorage.directoryURL)
    }

    let directory = cache.diskStorage.directoryURL
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    for index in 0..<3 {
      try writeUnexpiredCacheFile("trim-\(index)", in: directory)
    }
    setSizeLimit(2 * 1024, on: cache)

    await cache.cleanExpiredDiskCache()
    let trimmedSize = try cache.diskStorage.totalSize()
    XCTAssertEqual(trimmedSize, 1024)

    // 关掉上限后同样的条目不会被删，证明上一段走的是按尺寸裁剪而不是过期清理。
    try writeUnexpiredCacheFile("keep-0", in: directory)
    try writeUnexpiredCacheFile("keep-1", in: directory)
    setSizeLimit(0, on: cache)

    await cache.cleanExpiredDiskCache()
    let keptSize = try cache.diskStorage.totalSize()
    XCTAssertEqual(keptSize, 3 * 1024)
  }

  private func writeUnexpiredCacheFile(_ name: String, in directory: URL) throws {
    let fileURL = directory.appendingPathComponent(name)
    try Data(repeating: 0xAB, count: 1024).write(to: fileURL)
    // Kingfisher 把文件修改时间当作预计过期时间，这里写成未来，避免被过期清理提前删掉。
    try FileManager.default.setAttributes(
      [.modificationDate: Date().addingTimeInterval(60 * 60)],
      ofItemAtPath: fileURL.path)
  }

  private func setSizeLimit(_ bytes: UInt, on cache: ImageCache) {
    var config = cache.diskStorage.config
    config.sizeLimit = bytes
    cache.diskStorage.config = config
  }

  func testDetailHeroDownsamplesToTwoKLongEdge() {
    let size = CGSize(width: 1920, height: 1080)
    XCTAssertEqual(MediaDetailBackgroundImage.targetLongEdgePixels, 2560)
    XCTAssertEqual(
      MediaDetailBackgroundImage.downsampleScale(for: size, screenScale: 2),
      2560 / 1920,
      accuracy: 0.0001
    )
    XCTAssertEqual(
      MediaDetailBackgroundImage.downsampleScale(for: size, screenScale: 1),
      1
    )

    let processor = MediaDetailBackgroundImage.heroProcessor(
      for: size,
      usingPosterAsBackdrop: false,
      screenScale: 2
    )
    XCTAssertTrue(processor.identifier.contains("com.moviepilot.hero-downsample"))
    XCTAssertTrue(processor.identifier.contains(",2560)"))
    XCTAssertFalse(processor.identifier.contains("DownsamplingImageProcessor"))

    let options = KingfisherParsedOptionsInfo(
      MediaDetailBackgroundImage.heroOptions(
        for: size,
        scaleFactor: 2,
        usingPosterAsBackdrop: false
      )
    )
    XCTAssertEqual(options.scaleFactor, 2560 / 1920, accuracy: 0.0001)
    XCTAssertEqual(options.processor.identifier, processor.identifier)
    XCTAssertTrue(Self.skipsMemoryCache(options.memoryCacheExpiration))
  }

  func testReleasingDetailBackgroundsKeepsBothOnDisk() async throws {
    let cache = ImageCache(name: "released-detail-backgrounds-\(UUID().uuidString)")
    defer {
      cache.clearMemoryCache()
      cache.clearDiskCache()
    }
    let url = try XCTUnwrap(URL(string: "https://example.com/released-backdrop.jpg"))
    let size = CGSize(width: 32, height: 18)
    let screenScale: CGFloat = 2
    let processors = [
      MediaDetailBackgroundImage.heroProcessor(
        for: size,
        usingPosterAsBackdrop: false,
        screenScale: screenScale
      ),
      MediaDetailBackgroundImage.posterFallbackProcessor(
        for: size,
        screenScale: screenScale
      ),
    ]
    let image = UIGraphicsImageRenderer(size: size).image { context in
      UIColor.blue.setFill()
      context.cgContext.fill(CGRect(origin: .zero, size: size))
    }

    for processor in processors {
      try await cache.store(
        image,
        forKey: url.cacheKey,
        processorIdentifier: processor.identifier
      )
      XCTAssertEqual(
        cache.imageCachedType(
          forKey: url.cacheKey,
          processorIdentifier: processor.identifier
        ),
        .memory
      )
    }

    MediaDetailBackgroundImage.removeFirstPageBackgroundFromMemory(
      for: url,
      size: size,
      screenScale: screenScale,
      cache: cache
    )
    MediaDetailBackgroundImage.removePosterFallbackBackgroundFromMemory(
      for: url,
      size: size,
      screenScale: screenScale,
      cache: cache
    )

    XCTAssertEqual(
      cache.imageCachedType(
        forKey: url.cacheKey,
        processorIdentifier: processors[0].identifier
      ),
      .disk
    )
    XCTAssertEqual(
      cache.imageCachedType(
        forKey: url.cacheKey,
        processorIdentifier: processors[1].identifier
      ),
      .disk
    )
  }

  func testPopReleasesPosterFallbackHeroFromMemoryAndKeepsDisk() async throws {
    let client = fixtureClient
    let snapshot = SystemSessionServiceSnapshot.capture(service: client)
    defer { snapshot.restore(to: client) }
    client.baseURLForTesting = "http://moviepilot.local"
    client.useImageCache = true

    let apiService = APIService.detailTestingInstance()
    apiService.baseURLForTesting = "http://moviepilot.local"
    apiService.useImageCache = true
    let preloader = MediaPreloader(apiService: apiService)
    defer { preloader.clearAll() }
    let cache = ImageCache(name: "poster-fallback-hero-pop-\(UUID().uuidString)")
    defer {
      cache.clearMemoryCache()
      cache.clearDiskCache()
    }

    let media = MediaInfo(
      tmdb_id: 750_001,
      title: "海报原图回退",
      poster_path: "https://image.tmdb.org/t/p/original/poster.jpg",
      backdrop_path: nil
    )
    let target = media.imageURLs(using: apiService).backgroundTarget
    let primary = try XCTUnwrap(target.url)
    let fallback = try XCTUnwrap(target.fallbackURL)
    XCTAssertNotEqual(primary, fallback)
    XCTAssertTrue(target.isPoster)

    let size = CGSize(width: 32, height: 18)
    let processor = MediaDetailBackgroundImage.posterFallbackProcessor(
      for: size,
      screenScale: UIScreen.main.scale
    )
    let image = UIGraphicsImageRenderer(size: size).image { context in
      UIColor.purple.setFill()
      context.cgContext.fill(CGRect(origin: .zero, size: size))
    }

    for url in [primary, fallback] {
      let cacheKey = apiService.imageSource(for: url).cacheKey
      try await cache.store(
        image,
        forKey: cacheKey,
        processorIdentifier: processor.identifier
      )
      XCTAssertEqual(
        cache.imageCachedType(
          forKey: cacheKey,
          processorIdentifier: processor.identifier
        ),
        .memory
      )
    }

    let owner = UUID()
    let stackID = UUID()
    preloader.acquireNavigation(for: media, owner: owner)
    preloader.releaseNavigation(
      for: media,
      owner: owner,
      stackID: stackID,
      size: size,
      imageCache: cache
    )

    XCTAssertNil(preloader.peekTask(for: media))
    for url in [primary, fallback] {
      XCTAssertEqual(
        cache.imageCachedType(
          forKey: apiService.imageSource(for: url).cacheKey,
          processorIdentifier: processor.identifier
        ),
        .disk,
        url.absoluteString
      )
    }
  }

  func testOpeningDetailDisablesFutureBackgroundWarm() {
    let task = MediaPreloadTask(partialMedia: MediaInfo(tmdb_id: 1, type: "电影"), apiService: fixtureClient)
    let preparedAsCandidate = task.shouldWarmBackgroundImage()

    XCTAssertTrue(preparedAsCandidate)
    XCTAssertTrue(
      task.shouldReleasePreparedBackgroundFromMemory(preparedAsCandidate: preparedAsCandidate)
    )
    task.markPreparedBackgroundForReleaseAfterCompletion()
    XCTAssertTrue(task.shouldRemoveRetrievedBackgroundAfterCompletion)

    task.cancelImageWarm()

    XCTAssertFalse(task.shouldWarmBackgroundImage())
    XCTAssertFalse(task.shouldRemoveRetrievedBackgroundAfterCompletion)
    XCTAssertFalse(
      task.shouldReleasePreparedBackgroundFromMemory(preparedAsCandidate: preparedAsCandidate)
    )
  }

  func testCancelledPreloadRemovesLateBackgroundResultAfterCompletion() {
    let task = MediaPreloadTask(partialMedia: MediaInfo(tmdb_id: 2, type: "电影"), apiService: fixtureClient)
    let generation = task.imageRetrieveGeneration

    XCTAssertFalse(task.shouldDiscardRetrievedBackground(generation: generation))
    task.cancelImageWarm()
    XCTAssertFalse(task.shouldDiscardRetrievedBackground(generation: generation))

    task.cancel()

    XCTAssertTrue(task.shouldRemoveRetrievedBackgroundAfterCompletion)
    XCTAssertTrue(task.shouldDiscardRetrievedBackground(generation: generation))
    XCTAssertNotEqual(task.imageRetrieveGeneration, generation)
  }

  func testPersonCardProcessorUsesDownsamplingOnly() {
    let processor = PersonCard.imageProcessor()

    XCTAssertTrue(processor.identifier.contains("DownsamplingImageProcessor"))
    XCTAssertFalse(processor.identifier.contains("ResizingImageProcessor"))
  }

  func testPersonCardPassesRenderedSizeToImageProcessor() throws {
    let source = try source(at: "MoviePilot-TV/Views/Components/PersonCard.swift")

    XCTAssertTrue(source.contains("static func imageProcessor(for size: CGSize = imageSize)"))
    XCTAssertTrue(
      source.contains("Self.imageProcessor(for: CGSize(width: width, height: height))")
    )
  }

  func testNewCandidateImmediatelyReleasesPreviousCandidate() {
    let preloadService = APIService.detailTestingInstance()
    defer { withExtendedLifetime(preloadService) {} }
    let preloader = preloadService.mediaPreloader
    defer { preloader.clearAll() }
    let first = MediaInfo(tmdb_id: 710_001, title: "候选一", type: "合集")
    let second = MediaInfo(tmdb_id: 710_002, title: "候选二", type: "合集")

    XCTAssertNotNil(preloader.preloadIfNeeded(for: first))
    XCTAssertNotNil(preloader.peekTask(for: first))

    XCTAssertNotNil(preloader.preloadIfNeeded(for: second))

    XCTAssertNil(preloader.peekTask(for: first))
    XCTAssertNotNil(preloader.peekTask(for: second))
  }

  func testPopReleasesTaskOnlyAfterLastNavigationOwnerLeaves() {
    let preloadService = APIService.detailTestingInstance()
    defer { withExtendedLifetime(preloadService) {} }
    let preloader = preloadService.mediaPreloader
    defer { preloader.clearAll() }
    let media = MediaInfo(
      tmdb_id: 720_001,
      title: "重复导航详情",
      type: "合集",
      collection_id: 1
    )
    let firstOwner = UUID()
    let secondOwner = UUID()
    let stackID = UUID()

    preloader.preload(for: media)
    preloader.pin(key: media.id, owner: firstOwner)
    preloader.pin(key: media.id, owner: secondOwner)

    preloader.releaseNavigation(
      for: media,
      owner: firstOwner,
      stackID: stackID,
      size: .zero
    )
    XCTAssertNotNil(preloader.peekTask(for: media))

    preloader.releaseNavigation(
      for: media,
      owner: secondOwner,
      stackID: stackID,
      size: .zero
    )
    XCTAssertNil(preloader.peekTask(for: media))
  }

  func testCandidateReplacementDoesNotReleaseNavigationOwnedTask() {
    let preloadService = APIService.detailTestingInstance()
    defer { withExtendedLifetime(preloadService) {} }
    let preloader = preloadService.mediaPreloader
    defer { preloader.clearAll() }
    let navigationMedia = MediaInfo(tmdb_id: 730_001, title: "栈内详情", type: "合集")
    let candidateMedia = MediaInfo(tmdb_id: 730_002, title: "新候选", type: "合集")
    let owner = UUID()

    preloader.preloadIfNeeded(for: navigationMedia)
    preloader.pin(key: navigationMedia.id, owner: owner)
    preloader.preloadIfNeeded(for: candidateMedia)

    XCTAssertNotNil(preloader.peekTask(for: navigationMedia))
    XCTAssertNotNil(preloader.peekTask(for: candidateMedia))
  }

  func testAuxiliaryPreloadDoesNotReplaceFocusCandidateAndReleasesOnPop() {
    let preloadService = APIService.detailTestingInstance()
    defer { withExtendedLifetime(preloadService) {} }
    let preloader = preloadService.mediaPreloader
    defer { preloader.clearAll() }
    let focused = MediaInfo(tmdb_id: 760_301, title: "推荐焦点", type: "电影")
    let douban = MediaInfo(douban_id: "760302", title: "豆瓣详情", type: "电影")
    let tmdb = MediaInfo(tmdb_id: 760_303, title: "TMDB跳转", type: "电影")
    let owner = UUID()
    let stackID = UUID()

    preloader.preload(for: douban)
    preloader.pin(key: douban.id, owner: owner)
    XCTAssertNotNil(preloader.preloadAuxiliary(for: tmdb, owner: owner))
    XCTAssertFalse(preloader.isFocusCandidate(tmdb.id))
    XCTAssertNotNil(preloader.peekTask(for: tmdb))

    XCTAssertNotNil(preloader.preloadIfNeeded(for: focused))
    XCTAssertTrue(preloader.isFocusCandidate(focused.id))
    XCTAssertNotNil(preloader.peekTask(for: tmdb), "焦点候选替换不应清掉附带预载")
    XCTAssertNotNil(preloader.peekTask(for: douban))

    preloader.releaseNavigation(
      for: douban,
      owner: owner,
      stackID: stackID,
      size: .zero
    )

    XCTAssertNil(preloader.peekTask(for: douban))
    XCTAssertNil(preloader.peekTask(for: tmdb))
    XCTAssertNotNil(preloader.peekTask(for: focused))
    XCTAssertTrue(preloader.isFocusCandidate(focused.id))
  }

  func testAuxiliaryPreloadKeepsTaskWhenAnotherPageOwnsIt() {
    let preloadService = APIService.detailTestingInstance()
    defer { withExtendedLifetime(preloadService) {} }
    let preloader = preloadService.mediaPreloader
    defer { preloader.clearAll() }
    let parent = MediaInfo(douban_id: "760401", title: "父详情", type: "电影")
    let tmdb = MediaInfo(tmdb_id: 760_402, title: "TMDB子页", type: "电影")
    let parentOwner = UUID()
    let childOwner = UUID()
    let stackID = UUID()

    preloader.preload(for: parent)
    preloader.pin(key: parent.id, owner: parentOwner)
    XCTAssertNotNil(preloader.preloadAuxiliary(for: tmdb, owner: parentOwner))
    preloader.pin(key: tmdb.id, owner: childOwner)

    preloader.releaseNavigation(
      for: parent,
      owner: parentOwner,
      stackID: stackID,
      size: .zero
    )

    XCTAssertNil(preloader.peekTask(for: parent))
    XCTAssertNotNil(preloader.peekTask(for: tmdb))

    preloader.releaseNavigation(
      for: tmdb,
      owner: childOwner,
      stackID: stackID,
      size: .zero
    )
    XCTAssertNil(preloader.peekTask(for: tmdb))
  }

  func testAuxiliaryPreloadKeepsSharedTaskUntilAllOwnersAndCandidateRelease() throws {
    let preloadService = APIService.detailTestingInstance()
    defer { withExtendedLifetime(preloadService) {} }
    let preloader = preloadService.mediaPreloader
    defer { preloader.clearAll() }
    let firstParent = MediaInfo(douban_id: "760501", title: "父详情一", type: "电影")
    let secondParent = MediaInfo(douban_id: "760502", title: "父详情二", type: "电影")
    let shared = MediaInfo(tmdb_id: 760_503, title: "共享 TMDB 预载", type: "电影")
    let replacement = MediaInfo(tmdb_id: 760_504, title: "替换预载", type: "电影")
    let nextFocused = MediaInfo(tmdb_id: 760_505, title: "新焦点", type: "电影")
    let firstOwner = UUID()
    let secondOwner = UUID()
    let stackID = UUID()

    preloader.preload(for: firstParent)
    preloader.pin(key: firstParent.id, owner: firstOwner)
    preloader.preload(for: secondParent)
    preloader.pin(key: secondParent.id, owner: secondOwner)

    let sharedTask = try XCTUnwrap(
      preloader.preloadAuxiliary(for: shared, owner: firstOwner)
    )
    XCTAssertTrue(preloader.preloadAuxiliary(for: shared, owner: secondOwner) === sharedTask)
    XCTAssertTrue(preloader.preloadIfNeeded(for: shared) === sharedTask)

    XCTAssertNotNil(preloader.preloadAuxiliary(for: replacement, owner: firstOwner))
    XCTAssertTrue(preloader.peekTask(for: shared) === sharedTask)

    preloader.releaseNavigation(
      for: firstParent,
      owner: firstOwner,
      stackID: stackID,
      size: .zero
    )
    XCTAssertTrue(preloader.peekTask(for: shared) === sharedTask)
    XCTAssertNil(preloader.peekTask(for: replacement))

    preloader.releaseNavigation(
      for: secondParent,
      owner: secondOwner,
      stackID: stackID,
      size: .zero
    )
    XCTAssertTrue(preloader.peekTask(for: shared) === sharedTask)
    XCTAssertTrue(preloader.isFocusCandidate(shared.id))

    XCTAssertNotNil(preloader.preloadIfNeeded(for: nextFocused))
    XCTAssertNil(preloader.peekTask(for: shared))
    XCTAssertTrue(preloader.isFocusCandidate(nextFocused.id))
  }

  func testPoppedFocusedItemIsSuppressedUntilFocusMoves() {
    let preloadService = APIService.detailTestingInstance()
    defer { withExtendedLifetime(preloadService) {} }
    let preloader = preloadService.mediaPreloader
    defer { preloader.clearAll() }
    let popped = MediaInfo(tmdb_id: 740_001, title: "刚退出的 A", type: "合集")
    let next = MediaInfo(tmdb_id: 740_002, title: "移动到 B", type: "合集")
    let owner = UUID()
    let stackID = UUID()

    preloader.preload(for: popped)
    preloader.pin(key: popped.id, owner: owner)
    preloader.releaseNavigation(
      for: popped,
      owner: owner,
      stackID: stackID,
      size: .zero
    )

    XCTAssertTrue(preloader.isFocusPreloadSuppressed(for: popped.id, stackID: stackID))
    XCTAssertNil(preloader.preloadFocusedCandidateIfNeeded(for: popped, stackID: stackID))
    XCTAssertNotNil(preloader.preloadIfNeeded(for: popped), "显式点击 A 不应被焦点抑制拦截")

    preloader.focusDidMove(to: next.id, stackID: stackID)
    XCTAssertFalse(preloader.isFocusPreloadSuppressed(for: popped.id, stackID: stackID))
  }

  private static func skipsMemoryCache(_ expiration: StorageExpiration?) -> Bool {
    if case .expired = expiration {
      return true
    }
    return false
  }

  private func source(at path: String) throws -> String {
    let testFileURL = URL(fileURLWithPath: #filePath)
    let repositoryRoot = testFileURL.deletingLastPathComponent().deletingLastPathComponent()
    return try String(contentsOf: repositoryRoot.appendingPathComponent(path), encoding: .utf8)
  }

  private func waitUntil(
    _ description: String,
    timeout: Duration = .seconds(2),
    condition: @MainActor () -> Bool
  ) async throws {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while !condition() {
      if clock.now >= deadline {
        XCTFail("Timed out waiting for \(description)")
        return
      }
      try await Task.sleep(for: .milliseconds(10))
    }
  }
}

private final class MPImageWarmURLProtocol: URLProtocol, @unchecked Sendable {
  private static let lock = NSLock()
  nonisolated(unsafe) private static var storedRequestCounts: [String: Int] = [:]
  nonisolated(unsafe) private static var finishesImmediately = true

  static func requestCount(for url: URL) -> Int {
    lock.withLock { storedRequestCounts[url.absoluteString, default: 0] }
  }

  static func reset(finishesImmediately: Bool) {
    lock.withLock {
      storedRequestCounts.removeAll()
      Self.finishesImmediately = finishesImmediately
    }
  }

  override class func canInit(with request: URLRequest) -> Bool {
    true
  }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest {
    request
  }

  override func startLoading() {
    let shouldFinish = Self.lock.withLock {
      if let url = request.url {
        Self.storedRequestCounts[url.absoluteString, default: 0] += 1
      }
      return Self.finishesImmediately
    }
    guard shouldFinish else { return }
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: "HTTP/1.1",
        headerFields: ["Content-Type": "image/jpeg"]
      )
    else {
      return
    }

    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data([0xFF]))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

private final class MPImageWarmTestClock: @unchecked Sendable {
  private let lock = NSLock()
  private var value = Date(timeIntervalSince1970: 1_000)

  var now: Date {
    lock.withLock { value }
  }

  func advance(by interval: TimeInterval) {
    lock.withLock { value = value.addingTimeInterval(interval) }
  }
}

/// 测试里接 `@Sendable` 完成回调的结果。
private final class RedirectRequestBox: @unchecked Sendable {
  var request: URLRequest?
}
