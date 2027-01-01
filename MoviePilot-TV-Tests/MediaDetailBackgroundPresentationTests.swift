import Combine
import Kingfisher
import SwiftUI
import UIKit
import XCTest

@testable import MoviePilot_TV

final class MediaDetailBackgroundPresentationTests: XCTestCase {
  @MainActor
  func testReadyBlurredBackdropFadesWithTheAnimatedPageChange() async throws {
    let firstPage = expectation(description: "首屏背景已挂载")
    let secondPage = expectation(description: "读取翻页时各层的动画事务")
    secondPage.expectedFulfillmentCount = 3
    let page = BackdropTestPage()
    var animations: [BackdropAnimationProbe.Layer: Bool] = [:]
    let host = UIHostingController(rootView: BackdropAnimationTestView(
      page: page,
      didAppear: { firstPage.fulfill() },
      report: { layer, animated in
        guard animations[layer] == nil else { return }
        animations[layer] = animated
        secondPage.fulfill()
      }
    ).environmentObject(APIService.detailTestingInstance()))
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previousWindow = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousWindow?.makeKey()
    }

    await fulfillment(of: [firstPage], timeout: 5)
    page.showingContent = true
    await fulfillment(of: [secondPage], timeout: 5)

    XCTAssertEqual(animations[.page], true, "翻页事务带有动画")
    XCTAssertEqual(animations[.blurred], true, "就绪的模糊层随翻页淡入，不是一下子换上")
    XCTAssertEqual(animations[.clear], true, "清晰层等模糊层淡入完再藏起，不是立即消失")
  }

  func testClearBackdropOnlyStaysUnderBlurredBackdropDuringThePageChange() {
    typealias Transition = MediaDetailBackgroundPresentation.ClearBackdropTransition
    XCTAssertEqual(MediaDetailBackgroundPresentation.clearBackdropTransition(
      showsBlurredBackdrop: true, hasBlurredBackdrop: true), Transition.hidesAfterBlurredFadeIn,
      "模糊图淡入期间清晰图垫着，淡入完再藏起")
    XCTAssertEqual(MediaDetailBackgroundPresentation.clearBackdropTransition(
      showsBlurredBackdrop: false, hasBlurredBackdrop: true), Transition.showsImmediately,
      "翻回首屏时清晰图立即垫回，模糊图在上面淡出")
    XCTAssertEqual(MediaDetailBackgroundPresentation.clearBackdropTransition(
      showsBlurredBackdrop: true, hasBlurredBackdrop: false), Transition.followsPage)
    XCTAssertEqual(MediaDetailBackgroundPresentation.clearBackdropTransition(
      showsBlurredBackdrop: false, hasBlurredBackdrop: false), Transition.followsPage)
  }

  func testContentPageSelectsBlurredBackdropWithoutWaitingForThePreview() {
    XCTAssertTrue(MediaDetailBackgroundPresentation.usesBlurredBackdrop(
      showingContentPage: true, providesBlurredBackdrop: true))
    XCTAssertFalse(MediaDetailBackgroundPresentation.usesBlurredBackdrop(
      showingContentPage: false, providesBlurredBackdrop: true))
    XCTAssertFalse(MediaDetailBackgroundPresentation.usesBlurredBackdrop(
      showingContentPage: true, providesBlurredBackdrop: false))
  }

  func testDimFollowsPlaceholderOnlyBeforeBackdropIsDisplayed() {
    XCTAssertEqual(
      MediaDetailBackgroundPresentation.dimOpacity(
        hasPlaceholder: true, backdrop: .initial, showingContentPage: false),
      0.22
    )
    for (hasPlaceholder, backdrop, showingContentPage) in [
      (false, MediaDetailBackdropPresentation.initial, false),
      (true, .initial, true),
      (true, .displayed, false),
      (true, .restoring, false),
    ] {
      XCTAssertEqual(
        MediaDetailBackgroundPresentation.dimOpacity(
          hasPlaceholder: hasPlaceholder, backdrop: backdrop, showingContentPage: showingContentPage),
        0
      )
    }
  }

  func testRestoringBackdropInstallsImmediatelyWithoutInnerFade() {
    let defaultDuration = DetailPageBackground.heroBackdropFadeDuration
    XCTAssertEqual(
      MediaDetailBackgroundPresentation.backdropInstallFadeDuration(
        defaultFadeDuration: defaultDuration, presentation: .initial),
      defaultDuration
    )
    XCTAssertEqual(
      MediaDetailBackgroundPresentation.backdropInstallFadeDuration(
        defaultFadeDuration: defaultDuration, presentation: .displayed),
      defaultDuration
    )
    XCTAssertEqual(
      MediaDetailBackgroundPresentation.backdropInstallFadeDuration(
        defaultFadeDuration: defaultDuration, presentation: .restoring),
      0
    )
  }
}

@MainActor
private final class BackdropTestPage: ObservableObject {
  @Published var showingContent = false
}

private struct BackdropAnimationTestView: View {
  @ObservedObject var page: BackdropTestPage
  let didAppear: () -> Void
  let report: (BackdropAnimationProbe.Layer, Bool) -> Void

  var body: some View {
    ZStack {
      MediaDetailBackdropLayers(showsBlurredBackdrop: page.showingContent, hasBlurredBackdrop: true) {
        probe(.clear)
      } blurredBackdrop: {
        probe(.blurred)
      }
      probe(.page)
        .opacity(page.showingContent ? 1 : 0.5)
    }
    .animation(.linear(duration: 0.4), value: page.showingContent)
    .onAppear(perform: didAppear)
  }

  private func probe(_ layer: BackdropAnimationProbe.Layer) -> some View {
    BackdropAnimationProbe(layer: layer, reportsAnimation: page.showingContent, report: report)
  }
}

private struct BackdropAnimationProbe: UIViewRepresentable {
  typealias UIViewType = UIView
  enum Layer: Hashable { case page, clear, blurred }

  let layer: Layer
  let reportsAnimation: Bool
  let report: (Layer, Bool) -> Void

  func makeUIView(context: UIViewRepresentableContext<Self>) -> UIView { UIView() }

  func updateUIView(_ uiView: UIView, context: UIViewRepresentableContext<Self>) {
    if reportsAnimation { report(layer, context.transaction.animation != nil) }
  }
}

@MainActor
final class MediaDetailEntryPlaceholderTests: XCTestCase {
  func testLibraryMovieReusesServerThumbnailWithoutOrdinaryDetailPreload() throws {
    let service = APIService.detailTestingInstance()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.3.10")
    let url = "https://media.example.invalid/\(UUID().uuidString).jpg"
    let thumbnail = try XCTUnwrap(service.getMediaServerPosterImageURL(
      image: url, useCookies: true, cardPosterPixelWidth: MediaServerPosterCard.posterPixelWidth))
    let stack = ImageNavigationCoordinator(apiService: service)
    stack.setStackForeground(true)
    defer { stack.retire() }
    let visible = decodedCard(at: thumbnail, in: stack.rootLifecycle, service: service)
    defer { visible.cancel() }
    let card = try JSONDecoder().decode(MediaServerPlayItem.self, from: Data(
      #"{"item_id":"42","title":"电影","type":"电影","image":"\#(url)","use_cookies":true}"#.utf8))
    let movie = LibraryMovie(server: MediaLibraryServer(name: "a", destination: .init()),
      itemID: "42", card: card, library: nil)
    let entry = stack.push(movie)
    let placeholder = try XCTUnwrap(stack.lifecycle(for: entry).detailPlaceholder)
    XCTAssertEqual(max(placeholder.size.width, placeholder.size.height), 320, accuracy: 1)
    XCTAssertNil(stack.preloadTask(for: entry))
  }

  func testMediaLibraryUsesDecodedThumbnailEvenWhenTheDetailURLDiffers() throws {
    let service = APIService.detailTestingInstance()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.6")
    let origin = "https://media.example.invalid/\(UUID().uuidString).jpg"
    let width = MediaCard.posterThumbnailMaxWidth(for: MediaCard.defaultPosterSize)
    let original = try XCTUnwrap(service.getMediaServerPosterImageURL(image: origin, useCookies: true))
    let thumbnail = try XCTUnwrap(service.getMediaServerPosterImageURL(
      image: origin, useCookies: true, cardPosterPixelWidth: width))
    XCTAssertNotEqual(original, thumbnail)

    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackForeground(true)
    defer { coordinator.retire() }
    let card = decodedCard(at: thumbnail, in: coordinator.rootLifecycle, service: service)
    let target = MediaInfo(tmdb_id: 456, source: "themoviedb", title: "媒体库详情", type: "电影")
    let entry = try XCTUnwrap(coordinator.push(
      target, loadingPosterURL: original,
      sourcePosterSources: [
        .mediaServer(image: origin, useCookies: true, cardPosterPixelWidth: width),
        .mediaServer(image: origin, useCookies: true, cardPosterPixelWidth: nil),
      ],
      ifCurrent: coordinator.sourceToken()))
    let lifecycle = coordinator.lifecycle(for: entry)
    let placeholder = try XCTUnwrap(lifecycle.detailPlaceholder)
    XCTAssertEqual(max(placeholder.size.width, placeholder.size.height), 320, accuracy: 1)

    card.cancel()
    let request = backgroundRequest(backdropURL: temporaryPosterURL())
    lifecycle.updateDetailBackground(request)
    lifecycle.setDetailBackdropVisible(true)
    lifecycle.detailBackdropDidDisplay(for: request.backdrop)
    lifecycle.setDetailBackdropVisible(false)
    lifecycle.setDetailBackdropVisible(true)
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .restoring)
    lifecycle.detailBackdropDidFail(for: request.backdrop)
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .initial)
    XCTAssertTrue(lifecycle.detailPlaceholder === placeholder)
  }

  func testMediaLibraryUsesDisplayedFallbackWhenServerThumbnailIsMissing() throws {
    let service = APIService.detailTestingInstance()
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackForeground(true)
    defer { coordinator.retire() }
    let missingImage = "https://media.example.invalid/\(UUID().uuidString).jpg"
    let fallbackPath = "https://image.tmdb.org/t/p/original/\(UUID().uuidString).jpg"
    let fallback = try XCTUnwrap(service.getPosterImageUrl(posterPath: fallbackPath))
    let card = decodedCard(at: fallback, in: coordinator.rootLifecycle, service: service)
    defer { card.cancel() }
    let target = MediaInfo(tmdb_id: 456, source: "themoviedb", title: "媒体库详情", type: "电影")
    let entry = try XCTUnwrap(coordinator.push(
      target, loadingPosterURL: service.getMediaServerPosterImageURL(image: missingImage, useCookies: true),
      sourcePosterSources: [
        .mediaServer(
          image: missingImage, useCookies: true,
          cardPosterPixelWidth: MediaCard.posterThumbnailMaxWidth(for: MediaCard.defaultPosterSize)),
        .mediaPoster(fallbackPath),
        .mediaServer(image: missingImage, useCookies: true, cardPosterPixelWidth: nil),
      ],
      ifCurrent: coordinator.sourceToken()))
    XCTAssertNotNil(coordinator.lifecycle(for: entry).detailPlaceholder)
  }

  func testDefaultTMDBDetailReusesTheCardsDisplayedOriginalPoster() async throws {
    let settingKey = SystemViewModel.defaultOpenTMDBDetailKey
    let originalSetting = UserDefaults.standard.object(forKey: settingKey)
    UserDefaults.standard.set(true, forKey: settingKey)
    defer {
      if let originalSetting {
        UserDefaults.standard.set(originalSetting, forKey: settingKey)
      } else {
        UserDefaults.standard.removeObject(forKey: settingKey)
      }
    }
    let service = APIService.detailTestingInstance()
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    XCTAssertTrue(service.supportsTMDBRecognitionReporting)
    let item = try JSONDecoder().decode(
      MediaInfo.self, from: Data("""
        {"source":"douban","douban_id":"123","tmdb_id":456,"title":"豆瓣卡片","type":"电影","poster_path":"https://image.tmdb.org/t/p/original/\(UUID().uuidString).jpg"}
        """.utf8))
    let resized = try XCTUnwrap(item.imageURLs(using: service).poster)
    let original = try XCTUnwrap(item.imageURLs(using: service).posterFallback)
    XCTAssertNotEqual(resized, original)

    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackForeground(true)
    defer { coordinator.retire() }
    // 卡片的缩小尺寸海报读不到，正在显示原图。
    let card = decodedCard(at: original, in: coordinator.rootLifecycle, service: service)
    defer { card.cancel() }

    let entry = await MediaActionHandler(apiService: service).openMediaDetail(
      item, in: coordinator, sourceToken: coordinator.sourceToken(), loadingPosterURL: resized)
    let opened = try XCTUnwrap(entry)
    guard case .media(let target) = opened.route else { return XCTFail("应打开媒体详情") }
    XCTAssertEqual(target.tmdb_id, 456, "默认直达 TMDB 详情")
    XCTAssertNotNil(coordinator.lifecycle(for: opened).detailPlaceholder, "复用卡片正在显示的原图")
  }

  func testDecodedCardReusesItsWarmHeroThumbnail() throws {
    let service = APIService.detailTestingInstance()
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackForeground(true)
    defer { coordinator.retire() }
    let url = temporaryPosterURL()
    let warmImage = makePoster(size: CGSize(width: 200, height: 320))
    let cache = KingfisherManager.shared.cache
    let key = service.imageSource(for: url).cacheKey
    let processor = MediaDetailPlaceholderImage.processor.identifier
    cache.store(warmImage, forKey: key, processorIdentifier: processor, toDisk: false)
    defer { cache.removeImage(forKey: key, processorIdentifier: processor, fromDisk: false) }
    let card = decodedCard(at: url, in: coordinator.rootLifecycle, service: service)
    defer { card.cancel() }

    let target = MediaInfo(tmdb_id: 456, source: "themoviedb", title: "媒体库详情", type: "电影")
    let entry = coordinator.push(target, loadingPosterURL: url)
    XCTAssertTrue(coordinator.lifecycle(for: entry).detailPlaceholder === warmImage)
  }

  func testSubscriptionUsesDecodedCardBeforeDetailWithNoPosterPathLoads() async throws {
    let service = APIService.detailTestingInstance()
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackForeground(true)
    defer { coordinator.retire() }
    let url = "https://image.example.invalid/\(UUID().uuidString).jpg"
    let subscription = try JSONDecoder().decode(
      Subscribe.self, from: Data("""
        {"id":1,"name":"订阅详情","type":"电影","tmdbid":456,"poster":"\(url)"}
        """.utf8))
    let target = subscription.navigationMediaInfo()
    XCTAssertNil(target.poster_path)
    let poster = try XCTUnwrap(service.getSubscribePosterImageUrl(subscription))
    let card = decodedCard(at: poster, in: coordinator.rootLifecycle, service: service)
    defer { card.cancel() }

    let entry = await MediaActionHandler(apiService: service).openMediaDetail(
      target, in: coordinator, sourceToken: coordinator.sourceToken(), loadingPosterURL: poster)
    let lifecycle = coordinator.lifecycle(for: try XCTUnwrap(entry))
    XCTAssertNotNil(lifecycle.detailPlaceholder)
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .initial)
  }

  func testDirectTargetUsesWarmEntryPosterBeforeTheFirstFrame() throws {
    let service = APIService.detailTestingInstance()
    let coordinator = ImageNavigationCoordinator(apiService: service)
    defer { coordinator.retire() }
    let entryURL = temporaryPosterURL()
    let image = try XCTUnwrap(UIImage(systemName: "star"))
    let key = service.imageSource(for: entryURL).cacheKey
    let processor = MediaDetailPlaceholderImage.processor.identifier
    let cache = KingfisherManager.shared.cache
    cache.store(image, forKey: key, processorIdentifier: processor, toDisk: false)
    defer { cache.removeImage(forKey: key, processorIdentifier: processor, fromDisk: false) }

    let source = MediaInfo(bangumi_id: 123, source: "bangumi", title: "来源", type: "电影")
    let target = MediaActionHandler.tmdbJumpTarget(for: source, tmdbId: 456)
    let entry = coordinator.push(target, loadingPosterURL: entryURL)

    let lifecycle = coordinator.lifecycle(for: entry)
    XCTAssertTrue(lifecycle.detailPlaceholder === image)
    lifecycle.updateDetailBackground(backgroundRequest(posterURLs: [temporaryPosterURL()]))
    XCTAssertTrue(lifecycle.detailPlaceholder === image, "最终只有海报时保持已经显示的入口占位")
  }

  func testColdHandoffUsesFinalPosterWithOriginalURLFallback() async throws {
    let service = APIService.detailTestingInstance()
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackPresentation(isSelected: true, scenePhase: .active)
    defer { coordinator.retire() }

    let source = MediaInfo(bangumi_id: 123, source: "bangumi", title: "来源", type: "电影")
    let target = MediaActionHandler.tmdbJumpTarget(for: source, tmdbId: 456)
    let entry = try XCTUnwrap(coordinator.push(
      source, loadingPosterURL: temporaryPosterURL(), ifCurrent: coordinator.sourceToken(),
      awaitsTargetResolution: true))
    let lifecycle = coordinator.lifecycle(for: entry)
    XCTAssertNil(lifecycle.detailPlaceholder)

    coordinator.startDetailTargetResolution(entryID: entry.id) { target }
    await waitForHandoff(coordinator, entry: entry)
    coordinator.detailTargetHandoffHostDidFocus(entryID: entry.id)

    XCTAssertEqual(coordinator.detailTarget(for: entry)?.id, target.id)
    XCTAssertTrue(coordinator.lifecycle(for: entry) === lifecycle)
    XCTAssertNil(lifecycle.detailPlaceholder)
    XCTAssertNil(target.poster_path)

    let originalURL = try writePoster()
    defer { try? FileManager.default.removeItem(at: originalURL) }
    let posterShown = expectation(description: "最终海报解码后呈现")
    let observer = lifecycle.$detailPlaceholder.compactMap { $0 }.first().sink { _ in
      posterShown.fulfill()
    }
    // 详情目标本身没有卡片海报，完整详情的降尺寸 URL 失败后仍有原图。
    lifecycle.updateDetailBackground(backgroundRequest(posterURLs: [temporaryPosterURL(), originalURL]))
    await fulfillment(of: [posterShown], timeout: 5)
    withExtendedLifetime(observer) {}

    let image = try XCTUnwrap(lifecycle.detailPlaceholder)
    XCTAssertEqual(max(image.size.width, image.size.height), 320, accuracy: 1)
    lifecycle.updateDetailBackground(backgroundRequest(posterURLs: [temporaryPosterURL()]))
    XCTAssertTrue(lifecycle.detailPlaceholder === image)
  }

  func testLateRemoteEntryPosterTakesPriorityOverTheDetailPoster() async throws {
    try await assertLateRemoteEntryPosterIsUsed(afterRestoringBackdrop: false)
  }

  func testBackdropReloadFailureCanLoadTheEntryPosterWhenFirstFrameHadNone() async throws {
    try await assertLateRemoteEntryPosterIsUsed(afterRestoringBackdrop: true)
  }

  private func assertLateRemoteEntryPosterIsUsed(afterRestoringBackdrop: Bool) async throws {
    let service = APIService.detailTestingInstance()
    let coordinator = ImageNavigationCoordinator(apiService: service)
    defer { coordinator.retire() }
    let entryURL = try XCTUnwrap(URL(string: "https://image.example.invalid/\(UUID().uuidString).jpg"))
    let cache = KingfisherManager.shared.cache
    let key = service.imageSource(for: entryURL).cacheKey
    let processor = MediaDetailPlaceholderImage.processor.identifier
    let portrait = makePoster(size: CGSize(width: 200, height: 320))
    try await cache.store(portrait, forKey: key, processorIdentifier: processor)
    defer { cache.removeImage(forKey: key, processorIdentifier: processor) }
    try await cache.removeImage(forKey: key, processorIdentifier: processor, fromDisk: false)
    XCTAssertEqual(cache.imageCachedType(forKey: key, processorIdentifier: processor), .disk)

    let detailURL = try writePoster(size: CGSize(width: 600, height: 400))
    defer { try? FileManager.default.removeItem(at: detailURL) }
    let media = MediaInfo(tmdb_id: 456, source: "themoviedb", title: "详情", type: "电影")
    let entry = coordinator.push(media, loadingPosterURL: entryURL)
    let lifecycle = coordinator.lifecycle(for: entry)
    XCTAssertNil(lifecycle.detailPlaceholder)
    let request = backgroundRequest(
      backdropURL: afterRestoringBackdrop ? temporaryPosterURL() : nil, posterURLs: [detailURL])
    if afterRestoringBackdrop {
      lifecycle.updateDetailBackground(request)
      lifecycle.setDetailBackdropVisible(true)
      lifecycle.detailBackdropDidDisplay(for: request.backdrop)
      lifecycle.setDetailBackdropVisible(false)
      lifecycle.setDetailBackdropVisible(true)
      XCTAssertEqual(lifecycle.detailBackdropPresentation, .restoring)
    }

    let posterShown = expectation(description: "晚到的入口海报优先作为占位")
    let observer = lifecycle.$detailPlaceholder.compactMap { $0 }.first().sink { _ in
      posterShown.fulfill()
    }
    // 在入口的磁盘缓存读取之前就确定没有大图，不能先显示可用的横版详情海报。
    if afterRestoringBackdrop {
      lifecycle.detailBackdropDidFail(for: request.backdrop)
    } else {
      lifecycle.updateDetailBackground(request)
    }
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .initial)
    await fulfillment(of: [posterShown], timeout: 5)
    withExtendedLifetime(observer) {}
    let placeholder = try XCTUnwrap(lifecycle.detailPlaceholder)
    XCTAssertGreaterThan(placeholder.size.height, placeholder.size.width)
  }

  func testRefreshedBackdropCanFallBackAfterPreviousBackdropDisplayed() async throws {
    let service = APIService.detailTestingInstance()
    let coordinator = ImageNavigationCoordinator(apiService: service)
    defer { coordinator.retire() }
    let media = MediaInfo(tmdb_id: 456, source: "themoviedb", title: "详情", type: "电影")
    let lifecycle = coordinator.lifecycle(for: coordinator.push(media))
    let backdropURL = temporaryPosterURL()
    let oldRequest = backgroundRequest(backdropURL: backdropURL)
    lifecycle.updateDetailBackground(oldRequest)
    lifecycle.detailBackdropDidDisplay(for: oldRequest.backdrop)
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .displayed)

    let posterURL = try writePoster()
    defer { try? FileManager.default.removeItem(at: posterURL) }
    let newRequest = backgroundRequest(configuration: "new", backdropURL: backdropURL, posterURLs: [posterURL])
    lifecycle.updateDetailBackground(newRequest)
    lifecycle.detailBackdropDidDisplay(for: oldRequest.backdrop)
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .initial)
    XCTAssertNil(lifecycle.detailPlaceholder)

    let posterShown = expectation(description: "新配置的大图失败后显示新海报")
    let observer = lifecycle.$detailPlaceholder.compactMap { $0 }.first().sink { _ in posterShown.fulfill() }
    lifecycle.detailBackdropDidFail(for: newRequest.backdrop)
    await fulfillment(of: [posterShown], timeout: 5)
    withExtendedLifetime(observer) {}
    XCTAssertNotNil(lifecycle.detailPlaceholder)
  }

  func testRefreshedPosterCandidatesReplaceAnEarlierFallbackRequest() async throws {
    let service = APIService.detailTestingInstance()
    let coordinator = ImageNavigationCoordinator(apiService: service)
    defer { coordinator.retire() }
    let media = MediaInfo(tmdb_id: 456, source: "themoviedb", title: "详情", type: "电影")
    let lifecycle = coordinator.lifecycle(for: coordinator.push(media))
    lifecycle.updateDetailBackground(backgroundRequest(posterURLs: [temporaryPosterURL()]))
    XCTAssertNil(lifecycle.detailPlaceholder)

    let posterURL = try writePoster()
    defer { try? FileManager.default.removeItem(at: posterURL) }
    let posterShown = expectation(description: "新海报候选可以接管旧候选的请求")
    let observer = lifecycle.$detailPlaceholder.compactMap { $0 }.first().sink { _ in posterShown.fulfill() }
    lifecycle.updateDetailBackground(backgroundRequest(posterURLs: [posterURL]))
    await fulfillment(of: [posterShown], timeout: 5)
    withExtendedLifetime(observer) {}
    XCTAssertNotNil(lifecycle.detailPlaceholder)
  }

  func testTopShelfLocalPosterIsShownFromTheFirstFrame() throws {
    let service = APIService.detailTestingInstance()
    let coordinator = ImageNavigationCoordinator(apiService: service)
    defer { coordinator.retire() }
    let url = try writePoster()
    let detailURL = try writePoster(size: CGSize(width: 600, height: 400))
    defer { try? FileManager.default.removeItem(at: url) }
    defer { try? FileManager.default.removeItem(at: detailURL) }
    let media = MediaInfo(tmdb_id: 42, source: "themoviedb", title: "直达", type: "电影")
    let entry = ImageNavigationEntry(route: .media(media), loadingPosterURL: url, presentationStyle: .direct)

    coordinator.openExternal(entry, startsMediaLoad: false)
    let lifecycle = coordinator.lifecycle(for: entry)
    let image = try XCTUnwrap(lifecycle.detailPlaceholder, "本地海报入栈时同步读出，首帧就有占位")
    XCTAssertEqual(image.size.height, MediaDetailPlaceholderImage.longEdge, "只读长边 320 的缩略图")
    XCTAssertGreaterThan(image.size.height, image.size.width)

    lifecycle.updateDetailBackground(backgroundRequest(posterURLs: [detailURL]))
    XCTAssertTrue(lifecycle.detailPlaceholder === image, "最终只有海报时保持首帧的本地海报，不换成详情海报")
  }

  func testTopShelfShowsLocalEntryPosterAfterDetailReturnsNotFound() async throws {
    XCTAssertTrue(APIService.installURLProtocolForTesting(EntryDetailNotFoundURLProtocol.self))
    defer { APIService.removeURLProtocolForTesting(EntryDetailNotFoundURLProtocol.self) }
    let service = APIService.detailTestingInstance()
    service.baseURLForTesting = "https://\(EntryDetailNotFoundURLProtocol.host)"
    service.tokenForTesting = "test-token"
    let coordinator = ImageNavigationCoordinator(apiService: service)
    defer { coordinator.retire() }
    let url = try writePoster()
    defer { try? FileManager.default.removeItem(at: url) }
    let media = MediaInfo(tmdb_id: 42, source: "themoviedb", title: "直达", type: "电影")
    let entry = ImageNavigationEntry(route: .media(media), loadingPosterURL: url, presentationStyle: .direct)

    coordinator.openExternal(entry, startsMediaLoad: true)
    let task = try XCTUnwrap(coordinator.preloadTask(for: entry))
    let lifecycle = coordinator.lifecycle(for: entry)
    let detailFailed = expectation(description: "详情收到 404 并结束请求")
    let failureObserver = task.$isDetailFailed.filter { $0 }.first().sink { _ in detailFailed.fulfill() }
    await fulfillment(of: [detailFailed], timeout: 5)
    withExtendedLifetime(failureObserver) {}
    XCTAssertEqual(task.detailFailureReason, "Not Found")
    XCTAssertNil(task.fullDetail)
    let poster = try XCTUnwrap(lifecycle.detailPlaceholder, "本地入口海报首帧就在")

    lifecycle.updateDetailBackground(MediaDetailBackgroundRequest(
      configuration: service.imageConfigurationIdentity, backdropURL: nil, posterURLs: [],
      allowsRequests: true, hasResolvedDetail: false, detailFailed: task.isDetailFailed))
    XCTAssertTrue(lifecycle.detailPlaceholder === poster, "详情失败后本地入口海报就是最终画面")
  }

  func testUnchangedEntryPosterSurvivesMediaServerThumbnailConfigurationRefresh() async throws {
    let oldConfiguration = ImageDownloader.default.sessionConfiguration
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [EntryPosterGateURLProtocol.self]
    ImageDownloader.default.sessionConfiguration = configuration
    let firstRequest = expectation(description: "入口海报已发出首个请求")
    let gate = EntryPosterGate(
      imageData: try XCTUnwrap(makePoster(size: CGSize(width: 200, height: 320)).pngData()),
      firstRequest: firstRequest
    )
    EntryPosterGateURLProtocol.gate = gate
    defer {
      gate.release()
      EntryPosterGateURLProtocol.gate = nil
      ImageDownloader.default.sessionConfiguration = oldConfiguration
    }

    let service = APIService.detailTestingInstance()
    service.baseURLForTesting = "https://mp.example.invalid"
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.5")
    let initialConfiguration = service.imageConfigurationIdentity

    let posterPath = "https://\(EntryPosterGateURLProtocol.host)/\(UUID().uuidString).png"
    let posterURL = try XCTUnwrap(URL(string: posterPath))
    let cache = KingfisherManager.shared.cache
    let cacheKey = service.imageSource(for: posterURL).cacheKey
    let processor = MediaDetailPlaceholderImage.processor.identifier
    defer { cache.removeImage(forKey: cacheKey, processorIdentifier: processor) }

    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackForeground(true)
    defer { coordinator.retire() }
    let source = MediaInfo(
      anilist_id: 100, source: "anilist", title: "AniList", type: "电视剧", poster_path: posterPath)
    let target = MediaActionHandler.tmdbJumpTarget(for: source, tmdbId: 456)
    let entry = try XCTUnwrap(coordinator.push(
      target, loadingPosterURL: posterURL,
      sourcePosterSources: MediaDetailPlaceholderImage.posterSources(for: source, using: service),
      ifCurrent: coordinator.sourceToken()))
    let lifecycle = coordinator.lifecycle(for: entry)
    lifecycle.updateDetailBackground(MediaDetailBackgroundRequest(
      configuration: initialConfiguration, backdropURL: nil, posterURLs: [],
      allowsRequests: true, hasResolvedDetail: false, detailFailed: false))

    await fulfillment(of: [firstRequest], timeout: 5)

    // 仅媒体服务器缩略图能力变化（后端版本从 v3.2.5 更新为 v3.2.9），AniList 入口海报地址未变。
    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    let updatedConfiguration = service.imageConfigurationIdentity
    XCTAssertNotEqual(updatedConfiguration, initialConfiguration)
    lifecycle.updateDetailBackground(MediaDetailBackgroundRequest(
      configuration: updatedConfiguration, backdropURL: nil, posterURLs: [],
      allowsRequests: true, hasResolvedDetail: false, detailFailed: false))

    // 随后目标详情失败且无自己的图片，页面应继续等待并显示仍在读取的 AniList 入口海报。
    let posterShown = expectation(description: "配置刷新后地址不变的入口海报继续完成并显示")
    let observer = lifecycle.$detailPlaceholder.compactMap { $0 }.first().sink { _ in posterShown.fulfill() }
    lifecycle.updateDetailBackground(MediaDetailBackgroundRequest(
      configuration: updatedConfiguration, backdropURL: nil, posterURLs: [],
      allowsRequests: true, hasResolvedDetail: false, detailFailed: true))
    gate.release()
    await fulfillment(of: [posterShown], timeout: 5)
    withExtendedLifetime(observer) {}

    XCTAssertNotNil(lifecycle.detailPlaceholder, "入口海报地址未变时不应丢弃占位退回纯色底")
    XCTAssertEqual(gate.requestCount, 1, "正在读取的入口海报不应被取消重发")
    XCTAssertEqual(gate.cancelCount, 0)
  }

  func testConfigurationChangeReResolvesEntryPosterForUpdatedImageCache() async throws {
    let service = APIService.detailTestingInstance()
    service.baseURLForTesting = "https://mp.example.invalid"
    service.useImageCache = false
    let initialConfiguration = service.imageConfigurationIdentity

    let posterPath = "https://image.tmdb.org/t/p/original/\(UUID().uuidString).jpg"
    let oldDirectURL = try XCTUnwrap(service.getPosterImageUrl(posterPath: posterPath))
    let cache = KingfisherManager.shared.cache
    let processor = MediaDetailPlaceholderImage.processor.identifier
    let oldKey = service.imageSource(for: oldDirectURL).cacheKey
    try await cache.store(makePoster(size: CGSize(width: 200, height: 320)), forKey: oldKey, processorIdentifier: processor)
    defer { cache.removeImage(forKey: oldKey, processorIdentifier: processor) }
    try await cache.removeImage(forKey: oldKey, processorIdentifier: processor, fromDisk: false)

    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackForeground(true)
    defer { coordinator.retire() }
    let source = MediaInfo(
      douban_id: "123", source: "douban", title: "豆瓣来源", type: "电影", poster_path: posterPath)
    let target = MediaActionHandler.tmdbJumpTarget(for: source, tmdbId: 456)
    let entry = try XCTUnwrap(coordinator.push(
      target, loadingPosterURL: oldDirectURL,
      sourcePosterSources: MediaDetailPlaceholderImage.posterSources(for: source, using: service),
      ifCurrent: coordinator.sourceToken()))
    let lifecycle = coordinator.lifecycle(for: entry)

    let oldRequest = backgroundRequest(configuration: initialConfiguration, backdropURL: temporaryPosterURL())
    lifecycle.updateDetailBackground(oldRequest)
    lifecycle.detailBackdropDidDisplay(for: oldRequest.backdrop)
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .displayed)
    XCTAssertNil(lifecycle.detailPlaceholder)

    // 开启图片代理后，同一来源按新配置重算为代理地址；目标无图时使用新代理入口海报。
    service.useImageCache = true
    let newProxiedURL = try XCTUnwrap(service.getPosterImageUrl(posterPath: posterPath))
    XCTAssertNotEqual(newProxiedURL, oldDirectURL)
    let newKey = service.imageSource(for: newProxiedURL).cacheKey
    try await cache.store(makePoster(size: CGSize(width: 600, height: 400)), forKey: newKey, processorIdentifier: processor)
    defer { cache.removeImage(forKey: newKey, processorIdentifier: processor) }
    try await cache.removeImage(forKey: newKey, processorIdentifier: processor, fromDisk: false)

    let posterShown = expectation(description: "配置切换后按新代理地址重新加载入口海报")
    let observer = lifecycle.$detailPlaceholder.compactMap { $0 }.first().sink { _ in posterShown.fulfill() }
    lifecycle.updateDetailBackground(backgroundRequest(
      configuration: service.imageConfigurationIdentity, backdropURL: nil, posterURLs: []))
    await fulfillment(of: [posterShown], timeout: 5)
    withExtendedLifetime(observer) {}

    let placeholder = try XCTUnwrap(lifecycle.detailPlaceholder)
    XCTAssertGreaterThan(placeholder.size.width, placeholder.size.height, "应加载重算后的新代理地址，而非旧直连地址缓存")
  }

  func testConfigurationChangeBeforeFirstBackgroundUpdateReResolvesEntryPoster() async throws {
    let service = APIService.detailTestingInstance()
    service.baseURLForTesting = "https://mp.example.invalid"
    let posterPath = "https://image.tmdb.org/t/p/original/\(UUID().uuidString).jpg"
    let cache = KingfisherManager.shared.cache
    let processor = MediaDetailPlaceholderImage.processor.identifier

    // 预先在磁盘缓存中为旧直连地址（竖图）与新代理地址（横图）分别写入不同比例的图片。
    service.useImageCache = false
    let oldDirectURL = try XCTUnwrap(service.getPosterImageUrl(posterPath: posterPath))
    let oldKey = service.imageSource(for: oldDirectURL).cacheKey
    try await cache.store(makePoster(size: CGSize(width: 200, height: 320)), forKey: oldKey, processorIdentifier: processor)
    defer { cache.removeImage(forKey: oldKey, processorIdentifier: processor) }
    try await cache.removeImage(forKey: oldKey, processorIdentifier: processor, fromDisk: false)

    service.useImageCache = true
    let newProxiedURL = try XCTUnwrap(service.getPosterImageUrl(posterPath: posterPath))
    XCTAssertNotEqual(newProxiedURL, oldDirectURL)
    let newKey = service.imageSource(for: newProxiedURL).cacheKey
    try await cache.store(makePoster(size: CGSize(width: 600, height: 400)), forKey: newKey, processorIdentifier: processor)
    defer { cache.removeImage(forKey: newKey, processorIdentifier: processor) }
    try await cache.removeImage(forKey: newKey, processorIdentifier: processor, fromDisk: false)

    // 入栈时仍处于旧配置（关闭图片代理）。
    service.useImageCache = false
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackForeground(true)
    defer { coordinator.retire() }
    let source = MediaInfo(
      douban_id: "123", source: "douban", title: "豆瓣来源", type: "电影", poster_path: posterPath)
    let target = MediaActionHandler.tmdbJumpTarget(for: source, tmdbId: 456)
    let entry = try XCTUnwrap(coordinator.push(
      target, loadingPosterURL: oldDirectURL,
      sourcePosterSources: MediaDetailPlaceholderImage.posterSources(for: source, using: service),
      ifCurrent: coordinator.sourceToken()))
    let lifecycle = coordinator.lifecycle(for: entry)
    XCTAssertNil(lifecycle.detailPlaceholder)

    // 在详情首次提交背景状态（previousBackdrop == nil）之前就切换图片代理。
    service.useImageCache = true
    let posterShown = expectation(description: "首帧前配置已变化时按新代理地址加载入口海报")
    let observer = lifecycle.$detailPlaceholder.compactMap { $0 }.first().sink { _ in posterShown.fulfill() }
    lifecycle.updateDetailBackground(backgroundRequest(
      configuration: service.imageConfigurationIdentity, backdropURL: nil, posterURLs: []))
    await fulfillment(of: [posterShown], timeout: 5)
    withExtendedLifetime(observer) {}

    let placeholder = try XCTUnwrap(lifecycle.detailPlaceholder)
    XCTAssertGreaterThan(placeholder.size.width, placeholder.size.height, "首次背景更新前配置变化也应重算入口地址，不能沿用旧直连缓存")
  }

  func testDeferredStartAfterConfigurationChangeCancelsStaleRequestAndLoadsUpdatedURL() async throws {
    let oldConfiguration = ImageDownloader.default.sessionConfiguration
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [EntryPosterGateURLProtocol.self]
    ImageDownloader.default.sessionConfiguration = configuration

    let portraitData = try XCTUnwrap(makePoster(size: CGSize(width: 200, height: 320)).pngData())
    let landscapeData = try XCTUnwrap(makePoster(size: CGSize(width: 600, height: 400)).pngData())
    let firstRequest = expectation(description: "初始旧地址已发出首个请求")
    let secondRequest = expectation(description: "延后启动看到新配置后立即发出新代理地址请求")
    let firstCancel = expectation(description: "旧地址的在途请求被取消")
    let gate = EntryPosterGate(
      imageData: portraitData,
      firstRequest: firstRequest,
      secondRequest: secondRequest,
      firstCancel: firstCancel,
      imageDataForURL: { url in
        url.path.contains("/api/v1/system/cache/image") ? landscapeData : portraitData
      }
    )
    EntryPosterGateURLProtocol.gate = gate
    defer {
      gate.release()
      EntryPosterGateURLProtocol.gate = nil
      ImageDownloader.default.sessionConfiguration = oldConfiguration
    }

    let service = APIService.detailTestingInstance()
    service.baseURLForTesting = "https://\(EntryPosterGateURLProtocol.host)"
    service.useImageCache = false
    let posterPath = "https://\(EntryPosterGateURLProtocol.host)/\(UUID().uuidString).png"
    let oldDirectURL = try XCTUnwrap(service.getPosterImageUrl(posterPath: posterPath))
    let cache = KingfisherManager.shared.cache
    let processor = MediaDetailPlaceholderImage.processor.identifier
    let oldKey = service.imageSource(for: oldDirectURL).cacheKey
    defer { cache.removeImage(forKey: oldKey, processorIdentifier: processor) }

    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackForeground(true)
    defer { coordinator.retire() }
    let source = MediaInfo(
      anilist_id: 100, source: "anilist", title: "AniList", type: "电视剧", poster_path: posterPath)
    let target = MediaActionHandler.tmdbJumpTarget(for: source, tmdbId: 456)
    let entry = try XCTUnwrap(coordinator.push(
      target, loadingPosterURL: oldDirectURL,
      sourcePosterSources: MediaDetailPlaceholderImage.posterSources(for: source, using: service),
      ifCurrent: coordinator.sourceToken()))
    let lifecycle = coordinator.lifecycle(for: entry)

    await fulfillment(of: [firstRequest], timeout: 5)
    XCTAssertEqual(gate.requestedURLs, [oldDirectURL])

    // 切换图片代理后，在详情提交背景更新前先触发延后启动（如推荐/探索页的 startDeferredMediaLoads）。
    service.useImageCache = true
    let newProxiedURL = try XCTUnwrap(service.getPosterImageUrl(posterPath: posterPath))
    XCTAssertNotEqual(newProxiedURL, oldDirectURL)
    let protectedDownloader = try XCTUnwrap(service.imageDownloader(for: newProxiedURL))
    protectedDownloader.sessionConfiguration = configuration
    let newKey = service.imageSource(for: newProxiedURL).cacheKey
    defer { cache.removeImage(forKey: newKey, processorIdentifier: processor) }

    coordinator.startDeferredMediaLoads()
    await fulfillment(of: [firstCancel, secondRequest], timeout: 5)
    XCTAssertEqual(gate.cancelCount, 1, "延后启动先看到配置变化时应同步取消旧地址的在途请求")
    XCTAssertEqual(gate.requestedURLs.last, newProxiedURL, "延后启动应按新代理地址重新发起请求")

    // 随后详情更新背景并确认无图；放行网络门后应显示新代理地址的横图，而不是被旧请求接管或停在纯色底。
    let posterShown = expectation(description: "延后启动重算后的新代理入口海报完成并显示")
    let observer = lifecycle.$detailPlaceholder.compactMap { $0 }.first().sink { _ in posterShown.fulfill() }
    lifecycle.updateDetailBackground(MediaDetailBackgroundRequest(
      configuration: service.imageConfigurationIdentity, backdropURL: nil, posterURLs: [],
      allowsRequests: true, hasResolvedDetail: false, detailFailed: true))
    gate.release()
    await fulfillment(of: [posterShown], timeout: 5)
    withExtendedLifetime(observer) {}

    let placeholder = try XCTUnwrap(lifecycle.detailPlaceholder)
    XCTAssertGreaterThan(placeholder.size.width, placeholder.size.height, "应展示新代理地址返回的横图")
  }

  func testConfigurationChangeWhileWaitingForBackdropImmediatelyStartsUpdatedEntryPosterLoad() async throws {
    let oldConfiguration = ImageDownloader.default.sessionConfiguration
    let configuration = URLSessionConfiguration.ephemeral
    configuration.protocolClasses = [EntryPosterGateURLProtocol.self]
    ImageDownloader.default.sessionConfiguration = configuration

    let firstRequest = expectation(description: "初始旧地址已发出请求")
    let secondRequest = expectation(description: "背景仍在加载时配置更新立即重启新地址读取")
    let firstCancel = expectation(description: "旧地址请求被取消")
    let gate = EntryPosterGate(
      imageData: try XCTUnwrap(makePoster(size: CGSize(width: 200, height: 320)).pngData()),
      firstRequest: firstRequest,
      secondRequest: secondRequest,
      firstCancel: firstCancel
    )
    EntryPosterGateURLProtocol.gate = gate
    defer {
      gate.release()
      EntryPosterGateURLProtocol.gate = nil
      ImageDownloader.default.sessionConfiguration = oldConfiguration
    }

    let service = APIService.detailTestingInstance()
    service.baseURLForTesting = "https://\(EntryPosterGateURLProtocol.host)"
    service.useImageCache = false
    let posterPath = "https://\(EntryPosterGateURLProtocol.host)/\(UUID().uuidString).png"
    let oldDirectURL = try XCTUnwrap(service.getPosterImageUrl(posterPath: posterPath))
    let cache = KingfisherManager.shared.cache
    let processor = MediaDetailPlaceholderImage.processor.identifier
    let oldKey = service.imageSource(for: oldDirectURL).cacheKey
    defer { cache.removeImage(forKey: oldKey, processorIdentifier: processor) }

    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackForeground(true)
    defer { coordinator.retire() }
    let source = MediaInfo(
      anilist_id: 101, source: "anilist", title: "AniList", type: "电影", poster_path: posterPath)
    let target = MediaActionHandler.tmdbJumpTarget(for: source, tmdbId: 789)
    let entry = try XCTUnwrap(coordinator.push(
      target, loadingPosterURL: oldDirectURL,
      sourcePosterSources: MediaDetailPlaceholderImage.posterSources(for: source, using: service),
      ifCurrent: coordinator.sourceToken()))
    let lifecycle = coordinator.lifecycle(for: entry)

    await fulfillment(of: [firstRequest], timeout: 5)

    // 详情与大图尚未完成（revealsPosterWithoutBackdrop == false），此时切换图片代理。
    service.useImageCache = true
    let newProxiedURL = try XCTUnwrap(service.getPosterImageUrl(posterPath: posterPath))
    let protectedDownloader = try XCTUnwrap(service.imageDownloader(for: newProxiedURL))
    protectedDownloader.sessionConfiguration = configuration
    let newKey = service.imageSource(for: newProxiedURL).cacheKey
    defer { cache.removeImage(forKey: newKey, processorIdentifier: processor) }

    lifecycle.updateDetailBackground(MediaDetailBackgroundRequest(
      configuration: service.imageConfigurationIdentity, backdropURL: nil, posterURLs: [],
      allowsRequests: true, hasResolvedDetail: false, detailFailed: false))
    await fulfillment(of: [firstCancel, secondRequest], timeout: 5)
    XCTAssertEqual(gate.cancelCount, 1)
    XCTAssertEqual(gate.requestedURLs.last, newProxiedURL, "入口地址更新后无需等大图失败就应立即按新地址预读")
  }

  func testMediaServerEntryPosterReResolvesWhenThumbnailSupportChanges() throws {
    let service = APIService.detailTestingInstance()
    service.baseURLForTesting = "https://mp.example.invalid"
    let source = MediaDetailEntryPosterSource.mediaServer(
      image: "http://emby.local/poster.jpg", useCookies: true, cardPosterPixelWidth: 440)

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.6")
    let withThumb = try XCTUnwrap(source.resolveURLs(using: service).first)
    XCTAssertTrue(withThumb.absoluteString.contains("maxWidth=440"))

    service.settingsForTesting = GlobalSettings(BACKEND_VERSION: "v3.2.5")
    let withoutThumb = try XCTUnwrap(source.resolveURLs(using: service).first)
    XCTAssertFalse(withoutThumb.absoluteString.contains("maxWidth="))
  }

  func testDeferredEntryPosterUsesMemoryCacheWhenMediaLoadStarts() throws {
    let service = APIService.detailTestingInstance()
    let coordinator = ImageNavigationCoordinator(apiService: service)
    defer { coordinator.retire() }
    let remoteURL = try XCTUnwrap(URL(string: "https://image.example.invalid/\(UUID().uuidString).jpg"))
    let warmImage = makePoster(size: CGSize(width: 200, height: 320))
    let cache = KingfisherManager.shared.cache
    let key = service.imageSource(for: remoteURL).cacheKey
    let processor = MediaDetailPlaceholderImage.processor.identifier
    cache.store(warmImage, forKey: key, processorIdentifier: processor, toDisk: false)
    defer { cache.removeImage(forKey: key, processorIdentifier: processor, fromDisk: false) }

    let media = MediaInfo(tmdb_id: 42, source: "themoviedb", title: "延后启动", type: "电影")
    let entry = ImageNavigationEntry(route: .media(media), loadingPosterURL: remoteURL, presentationStyle: .direct)
    coordinator.openExternal(entry, startsMediaLoad: false)
    let lifecycle = coordinator.lifecycle(for: entry)
    XCTAssertNil(lifecycle.detailPlaceholder, "登录验证完成前不读取远程入口缓存")

    coordinator.startDeferredMediaLoads()
    XCTAssertTrue(lifecycle.detailPlaceholder === warmImage, "延后加载放行后立即复用内存中的入口占位")
  }

  func testPosterSourcesResolveAndDeduplicateEntryCandidates() throws {
    let service = APIService.detailTestingInstance()
    service.baseURLForTesting = "https://mp.example.invalid"
    service.useImageCache = false
    let tmdbPath = "https://image.tmdb.org/t/p/original/\(UUID().uuidString).jpg"
    let media = MediaInfo(tmdb_id: 456, source: "themoviedb", title: "海报测试", type: "电影", poster_path: tmdbPath)
    let resized = try XCTUnwrap(service.getPosterImageUrl(posterPath: tmdbPath))
    let original = try XCTUnwrap(service.getPosterImageUrlOriginal(posterPath: tmdbPath))
    let custom = try XCTUnwrap(URL(string: "https://image.example.invalid/custom/poster.jpg"))

    let defaultSources = MediaDetailPlaceholderImage.posterSources(for: media, using: service)
    XCTAssertEqual(defaultSources, [.mediaPoster(tmdbPath)])
    XCTAssertEqual(MediaDetailPlaceholderImage.resolveURLs(from: defaultSources, using: service), [resized, original])
    XCTAssertEqual(
      MediaDetailPlaceholderImage.posterSources(for: media, explicitPosterURL: resized, using: service),
      [.mediaPoster(tmdbPath)]
    )
    XCTAssertEqual(
      MediaDetailPlaceholderImage.posterSources(for: media, explicitPosterURL: custom, using: service),
      [.fixed(custom)]
    )
    XCTAssertEqual(
      MediaDetailPlaceholderImage.resolveURLs(from: [.mediaPoster(tmdbPath), .fixed(resized)], using: service),
      [resized, original]
    )

    let nonTMDBPath = "https://image.example.invalid/poster.jpg"
    let nonTMDBURL = try XCTUnwrap(URL(string: nonTMDBPath))
    XCTAssertEqual(
      MediaDetailPlaceholderImage.resolveURLs(from: [.mediaPoster(nonTMDBPath)], using: service),
      [nonTMDBURL]
    )

    let backdropSource = MediaDetailEntryPosterSource.backdrop(tmdbPath)
    let directBackdrop = try XCTUnwrap(backdropSource.resolveURLs(using: service).first)
    XCTAssertEqual(directBackdrop, original)
    service.useImageCache = true
    let proxiedBackdrop = try XCTUnwrap(backdropSource.resolveURLs(using: service).first)
    XCTAssertNotEqual(proxiedBackdrop, directBackdrop)
    XCTAssertTrue(proxiedBackdrop.absoluteString.contains("/api/v1/system/cache/image"))
  }

  func testCrossSourceJumpEntriesPassSourcePosterSourcesInSource() throws {
    let repositoryRoot = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let contextMenu = try String(contentsOf: repositoryRoot.appendingPathComponent(
      "MoviePilot-TV/Views/Components/MediaContextMenu.swift"), encoding: .utf8)
    let detailView = try String(contentsOf: repositoryRoot.appendingPathComponent(
      "MoviePilot-TV/Views/Pages/MediaDetailView.swift"), encoding: .utf8)
    let subscriptionsView = try String(contentsOf: repositoryRoot.appendingPathComponent(
      "MoviePilot-TV/Views/Pages/SubscriptionsView.swift"), encoding: .utf8)
    let homeView = try String(contentsOf: repositoryRoot.appendingPathComponent(
      "MoviePilot-TV/Views/Pages/HomeView.swift"), encoding: .utf8)

    XCTAssertTrue(contextMenu.contains("sourcePosterSources: MediaDetailPlaceholderImage.posterSources("))
    let links = try XCTUnwrap(sourceBlock(startingWith: "private var heroLinks:", in: detailView))
    let tmdb = try XCTUnwrap(sourceBlock(startingWith: "if canJumpToTMDB {", in: links))
    let douban = try XCTUnwrap(sourceBlock(startingWith: "if douban != .hidden {", in: links))
    let source = try XCTUnwrap(sourceBlock(startingWith: "if let target = viewModel.sourceJumpTarget,", in: links))
    XCTAssertTrue(containsTokensInOrder(tmdb, ["id: .tmdb,", "open: openTMDB"]))
    XCTAssertTrue(containsTokensInOrder(douban, ["id: .douban,", "viewModel.doubanJumpTarget", "openLinkedDetail(target)"]))
    XCTAssertTrue(containsTokensInOrder(source, ["id: .source,", "openLinkedDetail(target)"]))
    for name in ["openTMDB", "openLinkedDetail"] {
      let action = try XCTUnwrap(sourceBlock(startingWith: "private func \(name)(", in: detailView))
      XCTAssertTrue(containsTokensInOrder(action, [
        "navigationCoordinator.push(", "sourcePosterSources: MediaDetailPlaceholderImage.posterSources(",
        "for: viewModel.detail, using: apiService)",
      ]), "\(name) 跳转时应从原详情重新计算海报来源")
    }
    XCTAssertEqual(
      subscriptionsView.components(separatedBy: "sourcePosterSources:").count - 1,
      2,
      "订阅列表默认详情和原来源详情入口都应传递可重算的 sourcePosterSources"
    )
    XCTAssertTrue(homeView.contains("sourcePosterSources: sourcePosterSources"))
  }

  private func temporaryPosterURL() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("entry-poster-\(UUID().uuidString).png")
  }

  private func backgroundRequest(
    configuration: String = "current", backdropURL: URL? = nil, posterURLs: [URL] = []
  ) -> MediaDetailBackgroundRequest {
    MediaDetailBackgroundRequest(
      configuration: configuration, backdropURL: backdropURL, posterURLs: posterURLs,
      allowsRequests: true, hasResolvedDetail: true, detailFailed: false)
  }

  private func decodedCard(
    at url: URL, in lifecycle: PageImageLifecycle, service: APIService
  ) -> PageImageDemandLease {
    let key = UUID().uuidString
    let slot = lifecycle.retainedImageResource(for: key) {
      PageImageSlot(
        key: key, url: url,
        processor: MediaCard.posterProcessor(for: MediaCard.defaultPosterSize), role: .content,
        skipsMemoryCache: true, loadsDiskFileSynchronously: false, fadeDuration: 0,
        performsImageRetrieval: false, lifecycle: lifecycle, apiService: service)
    }
    let lease = PageImageDemandLease()
    let surface = PageManagedImageView(apiService: service)
    lease.bind(to: slot, isEnabled: true)
    slot.attach(surface, demandID: lease.id)
    let image = makePoster(size: MediaCard.defaultPosterSize)
    slot.acceptRetrievedImage(image)
    XCTAssertTrue(surface.image === image)
    slot.detach(surface)
    return lease
  }

  private func writePoster(size: CGSize = CGSize(width: 400, height: 600)) throws -> URL {
    let url = temporaryPosterURL()
    try XCTUnwrap(makePoster(size: size).pngData()).write(to: url)
    return url
  }

  private func makePoster(size: CGSize) -> UIImage {
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let rect = CGRect(origin: .zero, size: size)
    return UIGraphicsImageRenderer(size: rect.size, format: format).image { context in
      UIColor.red.setFill()
      context.fill(rect)
    }
  }

  private func waitForHandoff(_ coordinator: ImageNavigationCoordinator, entry: ImageNavigationEntry) async {
    let clock = ContinuousClock()
    let deadline = clock.now + .seconds(3)
    while !coordinator.isHandingOffDetailTarget(entryID: entry.id), clock.now < deadline {
      try? await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(coordinator.isHandingOffDetailTarget(entryID: entry.id))
  }
}

private final class EntryDetailNotFoundURLProtocol: URLProtocol {
  static let host = "entry-detail-not-found.test"

  override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let url = request.url,
      let response = HTTPURLResponse(
        url: url, statusCode: 404, httpVersion: nil, headerFields: ["Content-Type": "application/json"])
    else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: Data(#"{"detail":"Not Found"}"#.utf8))
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {}
}

private nonisolated final class EntryPosterGate: @unchecked Sendable {
  let imageData: Data
  private let lock = NSLock()
  private let firstRequest: XCTestExpectation?
  private let secondRequest: XCTestExpectation?
  private let firstCancel: XCTestExpectation?
  private let imageDataForURL: (@Sendable (URL) -> Data)?
  private var isReleased = false
  private var pendingDeliveries: [@Sendable () -> Void] = []
  private var _requestedURLs: [URL] = []
  private var _requestCount = 0
  private var _cancelCount = 0

  init(
    imageData: Data,
    firstRequest: XCTestExpectation? = nil,
    secondRequest: XCTestExpectation? = nil,
    firstCancel: XCTestExpectation? = nil,
    imageDataForURL: (@Sendable (URL) -> Data)? = nil
  ) {
    self.imageData = imageData
    self.firstRequest = firstRequest
    self.secondRequest = secondRequest
    self.firstCancel = firstCancel
    self.imageDataForURL = imageDataForURL
  }

  var requestCount: Int { lock.withLock { _requestCount } }
  var cancelCount: Int { lock.withLock { _cancelCount } }
  var requestedURLs: [URL] { lock.withLock { _requestedURLs } }

  func data(for url: URL) -> Data {
    imageDataForURL?(url) ?? imageData
  }

  func register(url: URL, deliver: @escaping @Sendable () -> Void) {
    let count: Int
    let deliverImmediately: Bool
    lock.lock()
    _requestCount += 1
    count = _requestCount
    _requestedURLs.append(url)
    deliverImmediately = isReleased
    if !isReleased {
      pendingDeliveries.append(deliver)
    }
    lock.unlock()
    if count == 1 { firstRequest?.fulfill() }
    if count == 2 { secondRequest?.fulfill() }
    if deliverImmediately { deliver() }
  }

  func markCancelled() {
    let count = lock.withLock { () -> Int in
      _cancelCount += 1
      return _cancelCount
    }
    if count == 1 { firstCancel?.fulfill() }
  }

  func release() {
    let deliveries: [@Sendable () -> Void]
    lock.lock()
    isReleased = true
    deliveries = pendingDeliveries
    pendingDeliveries.removeAll()
    lock.unlock()
    deliveries.forEach { $0() }
  }
}

private nonisolated final class EntryPosterProtocolBox: @unchecked Sendable {
  weak var target: EntryPosterGateURLProtocol?
  init(_ target: EntryPosterGateURLProtocol) { self.target = target }
}

private nonisolated final class EntryPosterGateURLProtocol: URLProtocol {
  static let host = "anilist-entry-gate.test"
  nonisolated(unsafe) static var gate: EntryPosterGate?
  private let stateLock = NSLock()
  private var isCancelled = false
  private var isFinished = false

  override class func canInit(with request: URLRequest) -> Bool { request.url?.host == host }

  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

  override func startLoading() {
    guard let gate = Self.gate, let url = request.url else {
      client?.urlProtocol(self, didFailWithError: URLError(.badURL))
      return
    }
    let box = EntryPosterProtocolBox(self)
    gate.register(url: url) {
      box.target?.deliver(url: url, data: gate.data(for: url))
    }
  }

  func deliver(url: URL, data: Data) {
    let canFinish = stateLock.withLock { () -> Bool in
      if isCancelled || isFinished { return false }
      isFinished = true
      return true
    }
    guard canFinish,
      let response = HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "image/png"])
    else { return }
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    client?.urlProtocol(self, didLoad: data)
    client?.urlProtocolDidFinishLoading(self)
  }

  override func stopLoading() {
    let shouldCount = stateLock.withLock {
      if isCancelled || isFinished { return false }
      isCancelled = true
      return true
    }
    if shouldCount {
      Self.gate?.markCancelled()
    }
  }
}

@MainActor
final class AppBackgroundRenderingTests: XCTestCase {
  /// 底色是共用的普通图片层：不再为每个显示中的底色单独占一块全屏绘制画布。
  func testBackgroundRendersAsSharedImageInsteadOfFullScreenDrawing() async throws {
    let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.first as? UIWindowScene)
    let previousWindow = scene.windows.first(where: \.isKeyWindow)
    let window = UIWindow(windowScene: scene)
    let host = UIHostingController(rootView: AppBackground())
    window.rootViewController = host
    window.makeKeyAndVisible()
    defer {
      window.isHidden = true
      window.rootViewController = nil
      previousWindow?.makeKey()
    }
    for _ in 0..<5 {
      CATransaction.flush()
      try await Task.sleep(for: .milliseconds(50))
    }

    var drawingLayers: [String] = []
    var hasImageContents = false
    func visit(_ layer: CALayer) {
      let name = String(describing: type(of: layer))
      if name.hasPrefix("RB"), layer.bounds.width >= window.bounds.width / 2 { drawingLayers.append(name) }
      if layer.contents != nil { hasImageContents = true }
      layer.sublayers?.forEach(visit)
    }
    visit(host.view.layer)

    XCTAssertEqual(drawingLayers, [], "底色不应由全屏绘制层实时画出")
    XCTAssertTrue(hasImageContents, "底色应显示预渲染的图片")
  }
}
