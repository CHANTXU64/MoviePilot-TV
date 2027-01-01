import Kingfisher
import SwiftUI
import XCTest

@testable import MoviePilot_TV

@MainActor
final class CardImageReuseTests: XCTestCase {
  private lazy var api = APIService.isolatedTestingInstance()
  private let cache = KingfisherManager.shared.cache

  private func surface(in view: UIView) -> PageManagedImageView? {
    if let image = view as? PageManagedImageView, image.image != nil { return image }
    for child in view.subviews {
      if let image = surface(in: child) { return image }
    }
    return nil
  }

  func testFailedPosterRemountShowsFallbackBeforeRetryAndUpgradesToRecoveredPrimary() async throws {
    let primary = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
    let fallback = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
    let processor = MediaCard.posterProcessor(for: MediaCard.defaultPosterSize)
    let keys = [primary, fallback].map { api.imageSource(for: $0).cacheKey }
    defer {
      for key in keys { cache.removeImage(forKey: key, processorIdentifier: processor.identifier) }
    }
    let backup = try XCTUnwrap(UIImage(systemName: "film"))
    try await cache.store(backup, forKey: keys[1], processorIdentifier: processor.identifier, toDisk: false)
    var failures = 0
    func page(_ id: Int) -> some View {
      MediaCard(title: "搜索结果", posterUrl: primary, posterFallbackUrl: fallback,
        onPosterUnavailable: { failures += 1 }).id(id).environmentObject(api)
    }
    let host = UIHostingController(rootView: page(0))
    let window = try show(host)
    defer { window.isHidden = true; window.rootViewController = nil }
    for _ in 0..<300 where failures == 0 { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(failures, 1)
    XCTAssertTrue(surface(in: window)?.image === backup)
    // 第二次仍失败，第三次主图只在磁盘，最后一次主图已在内存。
    func remount(_ index: Int) {
      host.rootView = page(index)
      host.view.setNeedsLayout()
      host.view.layoutIfNeeded()
    }
    remount(1)
    XCTAssertTrue(surface(in: window)?.image === backup)
    XCTAssertEqual(failures, 1)
    for _ in 0..<300 where failures < 2 { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertEqual(failures, 2)
    let recovered = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 48)).image { context in
      UIColor.green.setFill()
      context.fill(CGRect(x: 0, y: 0, width: 32, height: 48))
    }
    try await cache.store(recovered, forKey: keys[0], processorIdentifier: processor.identifier)
    try await cache.removeImage(forKey: keys[0], processorIdentifier: processor.identifier, fromDisk: false)
    remount(2)
    XCTAssertTrue(surface(in: window)?.image === backup)
    for _ in 0..<300 where surface(in: window)?.image === backup { try await Task.sleep(for: .milliseconds(10)) }
    let original = try XCTUnwrap(surface(in: window)?.image)
    XCTAssertFalse(original === backup)
    remount(3)
    XCTAssertTrue(surface(in: window)?.image === original)
    XCTAssertEqual(failures, 2)
  }

  func testContinueWatchingAndBestResultUseOnlyTheirOwnCachedFallback() async throws {
    let primary = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
    let fallback = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
    let key = api.imageSource(for: fallback).cacheKey
    let still = DownsamplingImageProcessor(size: ContinueWatchingCard.stillSize)
    let poster = ResizingImageProcessor(referenceSize: CGSize(width: 100, height: 150), mode: .aspectFill)
    let wide = try XCTUnwrap(UIImage(systemName: "tv"))
    let tall = try XCTUnwrap(UIImage(systemName: "film"))
    defer {
      for id in [still.identifier, poster.identifier] { cache.removeImage(forKey: key, processorIdentifier: id) }
    }
    try await cache.store(wide, forKey: key, processorIdentifier: still.identifier, toDisk: false)
    try await cache.store(tall, forKey: key, processorIdentifier: poster.identifier, toDisk: false)
    for best in [true, false] {
      let host = FocusScrollHost(rootView: Group {
        if best {
          BestResultCard(title: "最佳", posterUrl: primary, posterFallbackUrl: fallback, action: {})
        } else {
          ContinueWatchingCard(title: "继续", stillURL: primary, fallbackURL: fallback, action: {})
        }
      }.environmentObject(api))
      let window = try show(host)
      defer { window.isHidden = true; window.rootViewController = nil }
      XCTAssertTrue(surface(in: window)?.image === (best ? tall : wide))
      XCTAssertEqual(surface(in: window)?.lastInstallFadeDuration, 0)
      for _ in 0..<300 where !host.appeared { try await Task.sleep(for: .milliseconds(10)) }
      XCTAssertTrue(host.appeared)
      XCTAssertTrue(surface(in: window)?.image === (best ? tall : wide))
    }
  }

  func testSharedPrimaryUsesEachCardsCurrentFallbackAndHonorsPageAndMemberRestrictions() async throws {
    api.baseURLForTesting = "https://images.invalid"
    let missing = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
    let member = try XCTUnwrap(URL(string: "https://images.invalid/api/v1/mediaserver/chapter-image?server=MoviePilot+Local&itemid=42&index=-4"))
    XCTAssertTrue(api.isLocalMediaArtwork(member))
    let urls = [missing.appendingPathExtension("one"), missing.appendingPathExtension("two"), member]
    let images = try ["film", "tv", "lock"].map { try XCTUnwrap(UIImage(systemName: $0)) }
    let processor = MediaCard.posterProcessor(for: MediaCard.defaultPosterSize)
    let keys = urls.map { api.imageSource(for: $0).cacheKey }
    defer {
      for key in keys { cache.removeImage(forKey: key, processorIdentifier: processor.identifier, fromDisk: false) }
    }
    for i in keys.indices {
      try await cache.store(images[i], forKey: keys[i], processorIdentifier: processor.identifier, toDisk: false)
    }
    let navigation = ImageNavigationCoordinator(apiService: api)
    navigation.setStackForeground(true)
    let views = [PageManagedImageView(apiService: api), PageManagedImageView(apiService: api)]
    let leases = [PageImageDemandLease(), PageImageDemandLease()]
    defer {
      for view in views { view.detach() }
      for lease in leases { lease.cancel() }
      navigation.retire()
    }
    func configure(_ i: Int, fallback: Int?, enabled: Bool = true) {
      views[i].configure(
        url: missing, processor: processor, isEnabled: enabled, role: .content, participatesInPageLifecycle: true,
        fallback: fallback.map { CardImageFallback(url: urls[$0], processor: processor) },
        skipsMemoryCache: false, loadsDiskFileSynchronously: false, fadeDuration: 0.25,
        onSuccess: { XCTFail("备用图不能算主图成功") }, onFailure: nil,
        lifecycle: navigation.rootLifecycle, gridImageDemandContext: nil, demandLease: leases[i])
    }
    configure(0, fallback: 0)
    configure(1, fallback: 1)
    XCTAssertTrue(views[0].image === images[0])
    XCTAssertTrue(views[1].image === images[1])
    configure(0, fallback: 1)
    XCTAssertTrue(views[0].image === images[1])
    configure(0, fallback: nil)
    XCTAssertNil(views[0].image)
    configure(0, fallback: 2)
    XCTAssertNil(views[0].image, "成员封面即使碰巧在缓存里也必须重新鉴权")
    configure(0, fallback: 0, enabled: false)
    XCTAssertNil(views[0].image)
    XCTAssertTrue(views[1].image === images[1])
    navigation.setStackForeground(false)
    configure(0, fallback: 0)
    XCTAssertNil(views[0].image)
    XCTAssertNil(views[1].image)
    navigation.setStackForeground(true)
    XCTAssertTrue(views[0].image === images[0])
    XCTAssertTrue(views[1].image === images[1])
  }

  func testLibraryCoverCanUseBlurredPosterWhileLoading() async throws {
    let json = #"{"id":"1","name":"影片","image":"https://example.invalid/\#(UUID()).jpg","image_list":["https://example.invalid/\#(UUID()).jpg"]}"#
    let info = try JSONDecoder().decode(MediaServerLibrary.self, from: Data(json.utf8))
    let library = MediaLibrary(server: .init(name: "库", destination: .init()), info: info)
    let size = CGSize(width: 64, height: 96)
    let poster = try XCTUnwrap(api.getMediaServerPosterImageURL(
      image: info.posters.first, useCookies: false, cardPosterPixelWidth: MediaCard.posterThumbnailMaxWidth(for: size)))
    let cover = try XCTUnwrap(api.getMediaServerPosterImageURL(
      image: info.image, useCookies: false, cardPosterPixelWidth: Int(MediaLibraryCard.size.width)))
    let blur = DownsamplingImageProcessor(size: size) |> BlurImageProcessor(blurRadius: 5)
    let main = AnimatedImageProcessor(size: MediaLibraryCard.size)
    let coverKey = api.imageSource(for: cover).cacheKey
    let key = api.imageSource(for: poster).cacheKey
    defer {
      cache.removeImage(forKey: key, processorIdentifier: blur.identifier)
      cache.removeImage(forKey: coverKey, processorIdentifier: main.identifier)
    }
    let backup = try XCTUnwrap(UIImage(systemName: "film"))
    try await cache.store(backup, forKey: key, processorIdentifier: blur.identifier, toDisk: false)
    let image = UIGraphicsImageRenderer(size: size).image { _ in UIColor.green.setFill(); UIRectFill(CGRect(origin: .zero, size: size)) }
    try await cache.store(image, forKey: coverKey, processorIdentifier: main.identifier)
    try await cache.removeImage(forKey: coverKey, processorIdentifier: main.identifier, fromDisk: false)
    let host = UIHostingController(rootView:
      MediaLibraryCard(library: library, showsServerName: true, loadsImage: true, action: {}).environmentObject(api))
    let window = try show(host)
    defer { window.isHidden = true; window.rootViewController = nil }
    XCTAssertTrue(surface(in: window)?.image === backup)
    for _ in 0..<300 where surface(in: window)?.image === backup { try await Task.sleep(for: .milliseconds(10)) }
    XCTAssertNotNil(surface(in: window)?.image)
    XCTAssertFalse(surface(in: window)?.image === backup)
  }

  private func show(_ host: UIViewController) throws -> UIWindow {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.isHidden = false
    window.layoutIfNeeded()
    host.view.layoutIfNeeded()
    return window
  }

  func testLibraryEpisodeRowsReuseStillsAcrossSeasonsAndPages() async throws {
    let series = LibrarySeries(server: .init(name: "库", destination: .init()), id: "show")
    for otherSeason in [1, 2] {
      try await checkReturn(processor: DownsamplingImageProcessor(size: EpisodeCardLayout.stillSize)) { index, urls in
        let file = ServerMediaItem(
          id: "file-\(index)", kind: .episode, seasonNumber: index == 0 ? 1 : otherSeason,
          episodeNumber: index == 0 || otherSeason == 2 ? 1 : 21, seriesID: series.id, thumbnailURL: urls[index])
        let directory = LibraryEpisodeDirectory(series: series, read: .init(items: [file]))
        let episodes = directory.rows.map { MoviePilotEpisode(library: $0, index: 0) }
        EpisodeShelfRow(episodes: episodes[...], focusedEpisodeID: nil) { episode, loads in
          EpisodeCard(
            episode: episode, stillURL: directory.rows[episode.index].item.thumbnailURL, stillSize: EpisodeCardLayout.stillSize,
            loadsImage: loads, status: nil, watchProgress: nil, accessibilityStatus: nil,
            onSelect: {}, onPlayPause: {}, onShowDetails: {}, onFocus: nil)
        }
        .id(EpisodeShelfHeader.RowID(groupID: file.seasonNumber.map(String.init), firstEpisodeID: episodes.first?.id))
      }
    }
  }

  func testSwitchingCastAndCrewRestoresPortraitOnFirstLayout() async throws {
    let people = try JSONDecoder().decode([Person].self, from: Data(#"[{"id":"1","name":"演员"},{"id":"2","name":"职员"}]"#.utf8))
    try await checkReturn(processor: PersonCard.imageProcessor()) { index, urls in
      let kind: MediaDetailCreditKind = index == 0 ? .cast : .crew
      DetailCreditsRow(
        cast: [people[0]], crew: [people[1]], kind: kind, selection: .constant(kind),
        castTail: .none, showsHeader: true, loadMoreCast: { _ in }, onRetryCast: {}, onOpen: { _ in },
        serverPortrait: { $0.id == people[0].id ? urls[0] : urls[1] })
    }
  }

  func testContinueWatchingAndLatestRestoreCardsWhenSwitchingServers() async throws {
    try await checkReturn(processor: DownsamplingImageProcessor(size: ContinueWatchingCard.stillSize)) { index, urls in
      HomeCardImageWindow(nearby: true, retain: false, server: "server-\(index)") { active in
        ContinueWatchingCard(title: "继续观看", stillURL: urls[index], loadsImage: active, action: {})
      }
      .id(index)
    }
    try await checkReturn(processor: MediaCard.posterProcessor(for: MediaCard.defaultPosterSize)) { index, urls in
      HomeCardImageWindow(nearby: true, retain: false, server: "server-\(index)") { active in
        MediaCard(title: "最近添加", posterUrl: urls[index], loadsImage: active)
      }
      .id(index)
    }
  }

  func testDistantShelfCardsRestorePostersWhenScrollingBack() async throws {
    let items = (0..<30).map { MediaInfo(tmdb_id: $0 + 1, title: "推荐\($0)", type: "电影") }
    try await checkReturn(processor: MediaCard.posterProcessor(for: MediaCard.defaultPosterSize)) { index, urls in
      HStack(spacing: 40) {
        let anchor = index == 0 ? 0 : items.count - 1
        FocusShelfCards(items: items, anchorID: items[anchor].id, width: MediaCard.defaultPosterSize.width) { offset, item in
          let loads = ImageLoadWindow.containsHorizontalItem(
            at: offset, itemCount: items.count, anchorIndex: anchor, cardKind: .media, usesFocusWindow: true)
          MediaCard(title: item.title ?? "", posterUrl: offset == anchor ? urls[index] : nil, loadsImage: loads)
        }
      }
    }
  }

  func testBestResultRecoversWhenOnlyFailedFallbackURLChanges() async throws {
    let processor = ResizingImageProcessor(referenceSize: CGSize(width: 100, height: 150), mode: .aspectFill)
    let recovered = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).jpg")
    let key = api.imageSource(for: recovered).cacheKey
    let poster = try XCTUnwrap(UIImage(systemName: "film"))
    try await cache.store(poster, forKey: key, processorIdentifier: processor.identifier, toDisk: false)
    defer { cache.removeImage(forKey: key, processorIdentifier: processor.identifier, fromDisk: false) }
    for hasPrimary in [false, true] {
      let coordinator = ImageNavigationCoordinator(apiService: api)
      coordinator.setStackForeground(true)
      let lifecycle = coordinator.rootLifecycle
      let primary = hasPrimary ? recovered.appendingPathExtension("primary") : nil
      let missing = recovered.appendingPathExtension("missing")
      let slotKey = PageManagedImageView.slotKey(
        url: missing, processor: processor, role: .content, skipsMemoryCache: false,
        fadeDuration: 0.25, scaleFactor: nil, apiService: api)
      let failed = lifecycle.retainedImageResource(for: slotKey) {
        PageImageSlot(
          key: slotKey, url: missing, processor: processor, role: .content, skipsMemoryCache: false,
          loadsDiskFileSynchronously: false, fadeDuration: 0.25, performsImageRetrieval: false,
          lifecycle: lifecycle, apiService: api)
      }
      func card(_ url: URL) -> some View {
        BestResultCard(title: "最佳结果", posterUrl: primary, posterFallbackUrl: url, action: {})
          .environment(\.pageImageLifecycle, lifecycle)
          .environmentObject(api)
      }
      let host = FocusScrollHost(rootView: card(missing))
      let window = try show(host)
      defer { window.isHidden = true; window.rootViewController = nil; coordinator.retire() }
      for _ in 0..<300 where !host.appeared || failed.retrievalStartCount == 0 {
        try await Task.sleep(for: .milliseconds(10))
      }
      XCTAssertEqual(failed.retrievalStartCount, 1)
      failed.acceptRetrievalFailure()
      await Task.yield()
      host.view.layoutIfNeeded()
      XCTAssertNil(surface(in: window))
      host.rootView = card(recovered)
      host.view.setNeedsLayout()
      host.view.layoutIfNeeded()
      XCTAssertTrue(surface(in: window)?.image === poster, "同一卡片更新备用图后应直接显示新图")
      XCTAssertEqual(surface(in: window)?.lastInstallFadeDuration, 0)
    }
  }

  func testBestResultCardsRestoreTheirOwnSizeWhenRemounted() async throws {
    let processor = ResizingImageProcessor(referenceSize: CGSize(width: 100, height: 150), mode: .aspectFill)
    try await checkReturn(processor: processor) { index, urls in
      BestResultCard(title: "结果", posterUrl: urls[index], action: {}).id(index)
    }
  }

  func testMoreCardRestoresBlurredPosterWhenRemounted() async throws {
    let processor = DownsamplingImageProcessor(size: CGSize(width: 64, height: 96)) |> BlurImageProcessor(blurRadius: 5)
    try await checkReturn(processor: processor) { index, urls in
      MoreCard(titleText: "查看全部", posterUrl: urls[index], action: {}).id(index)
    }
  }

  func testLibraryCardRestoresCoverWhenSwitchingServers() async throws {
    let libraries = try (0..<2).map { index in
      let data = Data(#"{"id":"1","name":"影片","image":"https://example.invalid/\#(UUID()).jpg"}"#.utf8)
      return MediaLibrary(
        server: .init(name: "server-\(index)", destination: .init()),
        info: try JSONDecoder().decode(MediaServerLibrary.self, from: data))
    }
    let covers = try libraries.map { library in
      try XCTUnwrap(api.getMediaServerPosterImageURL(
        image: library.info.image, useCookies: library.info.useCookies, cardPosterPixelWidth: Int(MediaLibraryCard.size.width)))
    }
    try await checkReturn(processor: AnimatedImageProcessor(size: MediaLibraryCard.size), urls: covers) { index, _ in
      MediaLibraryCard(library: libraries[index], showsServerName: true, loadsImage: true, action: {}).id(index)
    }
  }

  func testSubscriptionCalendarRestoresPosterAfterChangingDays() async throws {
    let days = try ["2026-12-24", "2026-12-25"].enumerated().map { index, date in
      let json = #"{"id":\#(index + 1),"name":"影片","type":"电影","media_source":"tmdb","media_id":"\#(index + 1)","state":"R"}"#
      let sub = try JSONDecoder().decode(Subscribe.self, from: Data(json.utf8))
      let target = try XCTUnwrap(sub.calendarTarget)
      return SubscriptionCalendarSchedule(
        cards: [SubscriptionCardItem(subscribe: sub, status: .checking, trial: nil)],
        airings: [target: [SubscriptionAiring(date: date, episodes: [])]], today: date)
    }
    try await checkReturn(processor: MediaCard.posterProcessor(for: MediaCard.defaultPosterSize)) { index, urls in
      SubscriptionCalendarView(schedule: days[index]) { item, loads, selected in
        MediaCard(title: item.card.subscribe.name, posterUrl: urls[index], dimsPoster: !selected, loadsImage: loads)
      }
    }
  }

  /// 首次显示只能从磁盘加载。切走后关闭页面图片权限，排除仍在屏幕上的图片或原 slot 造成的假命中。
  private func checkReturn<Content: View>(
    processor: any ImageProcessor,
    urls: [URL] = (0..<2).map { _ in FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).png") },
    file: StaticString = #filePath, line: UInt = #line,
    @ViewBuilder content: (Int, [URL]) -> Content
  ) async throws {
    let keys = urls.map { api.imageSource(for: $0).cacheKey }
    defer {
      for key in keys { cache.removeImage(forKey: key, processorIdentifier: processor.identifier) }
    }
    for (index, key) in keys.enumerated() {
      let image = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 64)).image { context in
        (index == 0 ? UIColor.blue : UIColor.red).setFill()
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
      }
      try await cache.store(image, forKey: key, processorIdentifier: processor.identifier)
      try await cache.removeImage(forKey: key, processorIdentifier: processor.identifier, fromDisk: false)
      XCTAssertEqual(cache.imageCachedType(forKey: key, processorIdentifier: processor.identifier), .disk)
    }
    let coordinator = ImageNavigationCoordinator(apiService: api)
    coordinator.setStackForeground(true)
    func page(_ index: Int) -> some View {
      content(index, urls)
        .environment(\.pageImageLifecycle, coordinator.rootLifecycle)
        .environmentObject(coordinator)
        .environmentObject(api)
    }
    let host = UIHostingController(rootView: page(0))
    let window = try self.show(host)
    defer {
      window.isHidden = true
      window.rootViewController = nil
      coordinator.retire()
    }
    func show(_ index: Int) {
      host.rootView = page(index)
      host.view.setNeedsLayout()
      host.view.layoutIfNeeded()
    }
    var images: [UIImage] = []
    for index in urls.indices {
      if index != 0 { show(index) }
      for _ in 0..<300 {
        if let image = surface(in: window)?.image, image !== images.last { break }
        try await Task.sleep(for: .milliseconds(10))
      }
      let image = try XCTUnwrap(surface(in: window)?.image, file: file, line: line)
      XCTAssertFalse(image === images.last, file: file, line: line)
      XCTAssertEqual(cache.imageCachedType(forKey: keys[index], processorIdentifier: processor.identifier), .memory,
        file: file, line: line)
      images.append(image)
    }
    coordinator.setStackForeground(false)
    XCTAssertNil(surface(in: window), file: file, line: line)
    show(0)
    XCTAssertNil(surface(in: window), file: file, line: line)
    coordinator.setStackForeground(true)
    for (step, index) in [0, 1, 0].enumerated() {
      if step > 0 { show(index) }
      let current = try XCTUnwrap(surface(in: window), file: file, line: line)
      XCTAssertTrue(current.image === images[index], "切回卡片的第一帧应直接显示缓存原图", file: file, line: line)
      XCTAssertEqual(current.lastInstallFadeDuration, 0, file: file, line: line)
    }
  }
}
