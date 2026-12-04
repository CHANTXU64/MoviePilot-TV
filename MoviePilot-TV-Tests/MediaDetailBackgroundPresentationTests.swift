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
    ))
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
    let defaultDuration = MediaDetailView.heroBackdropFadeDuration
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
  func testMediaLibraryUsesDecodedThumbnailEvenWhenTheDetailURLDiffers() throws {
    let service = APIService.isolatedTestingInstance()
    service.settings = GlobalSettings(BACKEND_VERSION: "v3.2.6")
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
      target, loadingPosterURL: original, sourcePosterURLs: [thumbnail],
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
    let service = APIService.isolatedTestingInstance()
    let coordinator = ImageNavigationCoordinator(apiService: service)
    coordinator.setStackForeground(true)
    defer { coordinator.retire() }
    let fallback = temporaryPosterURL()
    let card = decodedCard(at: fallback, in: coordinator.rootLifecycle, service: service)
    defer { card.cancel() }
    let target = MediaInfo(tmdb_id: 456, source: "themoviedb", title: "媒体库详情", type: "电影")
    let entry = try XCTUnwrap(coordinator.push(
      target, loadingPosterURL: temporaryPosterURL(), sourcePosterURLs: [temporaryPosterURL(), fallback],
      ifCurrent: coordinator.sourceToken()))
    XCTAssertNotNil(coordinator.lifecycle(for: entry).detailPlaceholder)
  }

  func testDefaultTMDBDetailReusesTheCardsDisplayedOriginalPoster() async throws {
    let settingKey = "defaultOpenTMDBDetail"
    let originalSetting = UserDefaults.standard.object(forKey: settingKey)
    UserDefaults.standard.set(true, forKey: settingKey)
    defer {
      if let originalSetting {
        UserDefaults.standard.set(originalSetting, forKey: settingKey)
      } else {
        UserDefaults.standard.removeObject(forKey: settingKey)
      }
    }
    let service = APIService.isolatedTestingInstance()
    service.settings = GlobalSettings(BACKEND_VERSION: "v3.2.9")
    XCTAssertTrue(service.supportsTMDBRecognitionReporting)
    let item = try JSONDecoder().decode(
      MediaInfo.self, from: Data("""
        {"source":"douban","douban_id":"123","tmdb_id":456,"title":"豆瓣卡片","type":"电影","poster_path":"https://image.tmdb.org/t/p/original/\(UUID().uuidString).jpg"}
        """.utf8))
    let resized = try XCTUnwrap(item.imageURLs.poster)
    let original = try XCTUnwrap(item.imageURLs.posterFallback)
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
    let service = APIService.isolatedTestingInstance()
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
    let service = APIService.isolatedTestingInstance()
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
    let service = APIService.isolatedTestingInstance()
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
    let service = APIService.isolatedTestingInstance()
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
    let service = APIService.isolatedTestingInstance()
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
    let service = APIService.isolatedTestingInstance()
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
    let service = APIService.isolatedTestingInstance()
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
    let service = APIService.isolatedTestingInstance()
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
    let service = APIService.isolatedTestingInstance()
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
    XCTAssertEqual(task.detailFailureReason, "404: Not Found")
    XCTAssertNil(task.fullDetail)
    let poster = try XCTUnwrap(lifecycle.detailPlaceholder, "本地入口海报首帧就在")

    lifecycle.updateDetailBackground(MediaDetailBackgroundRequest(
      configuration: service.imageConfigurationIdentity, backdropURL: nil, posterURLs: [],
      allowsRequests: true, hasResolvedDetail: false, detailFailed: task.isDetailFailed, hasLocalBackground: false))
    XCTAssertTrue(lifecycle.detailPlaceholder === poster, "详情失败后本地入口海报就是最终画面")
  }

  func testConfigurationChangeDropsStaleRemoteEntryPosterBeforeFallingBack() async throws {
    let service = APIService.isolatedTestingInstance()
    let coordinator = ImageNavigationCoordinator(apiService: service)
    defer { coordinator.retire() }

    let oldEntryURL = try XCTUnwrap(URL(string: "https://image.example.invalid/\(UUID().uuidString).jpg"))
    let cache = KingfisherManager.shared.cache
    let key = service.imageSource(for: oldEntryURL).cacheKey
    let processor = MediaDetailPlaceholderImage.processor.identifier
    let oldPortrait = makePoster(size: CGSize(width: 200, height: 320))
    try await cache.store(oldPortrait, forKey: key, processorIdentifier: processor)
    defer { cache.removeImage(forKey: key, processorIdentifier: processor) }
    try await cache.removeImage(forKey: key, processorIdentifier: processor, fromDisk: false)

    let newDetailURL = try writePoster(size: CGSize(width: 600, height: 400))
    defer { try? FileManager.default.removeItem(at: newDetailURL) }
    let media = MediaInfo(tmdb_id: 456, source: "themoviedb", title: "详情", type: "电影")
    let lifecycle = coordinator.lifecycle(for: coordinator.push(media, loadingPosterURL: oldEntryURL))

    let oldRequest = backgroundRequest(configuration: "old", backdropURL: temporaryPosterURL())
    lifecycle.updateDetailBackground(oldRequest)
    lifecycle.detailBackdropDidDisplay(for: oldRequest.backdrop)
    XCTAssertEqual(lifecycle.detailBackdropPresentation, .displayed)
    XCTAssertNil(lifecycle.detailPlaceholder)

    let posterShown = expectation(description: "配置切换后直接使用新配置海报，不重试旧远程入口地址")
    let observer = lifecycle.$detailPlaceholder.compactMap { $0 }.first().sink { _ in posterShown.fulfill() }
    lifecycle.updateDetailBackground(backgroundRequest(
      configuration: "new", backdropURL: nil, posterURLs: [newDetailURL]))
    await fulfillment(of: [posterShown], timeout: 5)
    withExtendedLifetime(observer) {}

    let placeholder = try XCTUnwrap(lifecycle.detailPlaceholder)
    XCTAssertGreaterThan(placeholder.size.width, placeholder.size.height, "应加载新配置的横版海报，而非旧配置的竖版入口缓存")
  }

  func testDeferredEntryPosterUsesMemoryCacheWhenMediaLoadStarts() throws {
    let service = APIService.isolatedTestingInstance()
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

  func testPlaceholderURLsHelperIncludesOriginalFallbackOnlyForMatchingPoster() throws {
    let poster = try XCTUnwrap(URL(string: "https://image.example.invalid/w500/poster.jpg"))
    let original = try XCTUnwrap(URL(string: "https://image.example.invalid/original/poster.jpg"))
    let custom = try XCTUnwrap(URL(string: "https://image.example.invalid/custom/poster.jpg"))
    let images = MediaInfo.ImageURLs(poster: poster, posterFallback: original, backdrop: nil)

    XCTAssertEqual(MediaDetailPlaceholderImage.urls(for: images), [poster, original])
    XCTAssertEqual(MediaDetailPlaceholderImage.urls(for: images, primary: custom), [custom])
    XCTAssertEqual(
      MediaDetailPlaceholderImage.urls(for: MediaInfo.ImageURLs(poster: original, posterFallback: original, backdrop: nil)),
      [original]
    )
  }

  func testCrossSourceJumpEntriesPassSourcePosterURLsInSource() throws {
    let repositoryRoot = URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
    let contextMenu = try String(contentsOf: repositoryRoot.appendingPathComponent(
      "MoviePilot-TV/Views/Components/MediaContextMenu.swift"))
    let detailView = try String(contentsOf: repositoryRoot.appendingPathComponent(
      "MoviePilot-TV/Views/Pages/MediaDetailView.swift"))

    XCTAssertTrue(contextMenu.contains("sourcePosterURLs: MediaDetailPlaceholderImage.urls(for: images)"))
    XCTAssertEqual(
      detailView.components(separatedBy: "sourcePosterURLs: MediaDetailPlaceholderImage.urls(for: images)").count - 1,
      3,
      "详情页头部 TMDB、豆瓣、来源三个跨源跳转入口都应传递 sourcePosterURLs"
    )
  }

  private func temporaryPosterURL() -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("entry-poster-\(UUID().uuidString).png")
  }

  private func backgroundRequest(
    configuration: String = "current", backdropURL: URL? = nil, posterURLs: [URL] = []
  ) -> MediaDetailBackgroundRequest {
    MediaDetailBackgroundRequest(
      configuration: configuration, backdropURL: backdropURL, posterURLs: posterURLs,
      allowsRequests: true, hasResolvedDetail: true, detailFailed: false, hasLocalBackground: false)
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
    let surface = PageManagedImageView()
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
