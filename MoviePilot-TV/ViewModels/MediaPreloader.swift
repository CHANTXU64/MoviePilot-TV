import Combine
import Foundation
import Kingfisher
import SwiftUI

enum MediaDetailBackgroundImage {
  nonisolated static let blurRadius: CGFloat = 60
  /// 详情背景按 2K 长边解码（2560×1440），不到 4K 屏幕也不上采样。
  nonisolated static let targetLongEdgePixels = MediaDetailImageSizing.longEdgePixels

  nonisolated static func downsampleScale(
    for pointSize: CGSize,
    screenScale: CGFloat
  ) -> CGFloat {
    let longEdge = max(pointSize.width, pointSize.height)
    guard longEdge > 0 else { return 1 }
    return min(screenScale, targetLongEdgePixels / longEdge)
  }

  nonisolated static func heroProcessor(
    for size: CGSize,
    usingPosterAsBackdrop: Bool,
    screenScale: CGFloat
  ) -> any ImageProcessor {
    usingPosterAsBackdrop
      ? posterFallbackProcessor(for: size, screenScale: screenScale)
      : heroDownsamplingProcessor(for: size, screenScale: screenScale)
  }

  nonisolated static func posterFallbackProcessor(
    for size: CGSize,
    screenScale: CGFloat
  ) -> any ImageProcessor {
    heroDownsamplingProcessor(for: size, screenScale: screenScale)
      |> BlurImageProcessor(blurRadius: blurRadius)
  }

  nonisolated static func heroDownsamplingProcessor(
    for size: CGSize,
    screenScale: CGFloat
  ) -> MediaDetailHeroDownsamplingProcessor {
    MediaDetailHeroDownsamplingProcessor(
      size: size,
      scale: downsampleScale(for: size, screenScale: screenScale)
    )
  }

  static func heroOptions(
    for size: CGSize,
    scaleFactor: CGFloat,
    usingPosterAsBackdrop: Bool
  ) -> KingfisherOptionsInfo {
    let scale = downsampleScale(for: size, screenScale: scaleFactor)
    return [
      .processor(
        heroProcessor(
          for: size,
          usingPosterAsBackdrop: usingPosterAsBackdrop,
          screenScale: scaleFactor
        )
      ),
      .scaleFactor(scale),
      TransientDecodedImage.skipMemoryCache,
    ]
  }

  nonisolated static func removePosterFallbackBackgroundFromMemory(
    for url: URL,
    size: CGSize,
    screenScale: CGFloat,
    cacheKey: String? = nil,
    cache: ImageCache = .default
  ) {
    cache.removeImage(
      forKey: cacheKey ?? url.cacheKey,
      processorIdentifier: posterFallbackProcessor(
        for: size,
        screenScale: screenScale
      ).identifier,
      fromMemory: true,
      fromDisk: false
    )
  }

  nonisolated static func removeFirstPageBackgroundFromMemory(
    for url: URL,
    size: CGSize,
    screenScale: CGFloat,
    cacheKey: String? = nil,
    cache: ImageCache = .default
  ) {
    cache.removeImage(
      forKey: cacheKey ?? url.cacheKey,
      processorIdentifier: heroProcessor(
        for: size,
        usingPosterAsBackdrop: false,
        screenScale: screenScale
      ).identifier,
      fromMemory: true,
      fromDisk: false
    )
  }

  nonisolated static func removeHeroFromMemory(
    for url: URL,
    size: CGSize,
    usingPosterAsBackdrop: Bool,
    screenScale: CGFloat,
    cacheKey: String? = nil,
    cache: ImageCache = .default
  ) {
    if usingPosterAsBackdrop {
      removePosterFallbackBackgroundFromMemory(
        for: url,
        size: size,
        screenScale: screenScale,
        cacheKey: cacheKey,
        cache: cache
      )
    } else {
      removeFirstPageBackgroundFromMemory(
        for: url,
        size: size,
        screenScale: screenScale,
        cacheKey: cacheKey,
        cache: cache
      )
    }
  }

  /// 预载可能写入主图和海报原图 fallback 两份处理后的 hero，释放时都要清。
  @MainActor
  static func backgroundHeroURLs(from detail: MediaInfo, using apiService: APIService) -> (
    urls: [URL], isPoster: Bool
  ) {
    let target = detail.imageURLs(using: apiService).backgroundTarget
    var urls: [URL] = []
    if let url = target.url {
      urls.append(url)
    }
    if let fallbackURL = target.fallbackURL, fallbackURL != target.url {
      urls.append(fallbackURL)
    }
    return (urls, target.isPoster)
  }
}

/// 按指定 scale 做 ImageIO 缩略图解码。identifier 带目标长边像素，避免沿用旧的 4K `DownsamplingImageProcessor` 磁盘缓存。
struct MediaDetailHeroDownsamplingProcessor: ImageProcessor {
  let size: CGSize
  let scale: CGFloat

  var identifier: String {
    let longEdgePixels = Int((max(size.width, size.height) * scale).rounded())
    return "com.moviepilot.hero-downsample(\(Int(size.width))x\(Int(size.height)),\(longEdgePixels))"
  }

  func process(
    item: ImageProcessItem,
    options _: KingfisherParsedOptionsInfo
  ) -> KFCrossPlatformImage? {
    let data: Data?
    switch item {
    case .image(let image):
      data = image.kf.data(format: .unknown)
    case .data(let dataValue):
      data = dataValue
    }
    guard let data else { return nil }
    return KingfisherWrapper.downsampledImage(data: data, to: size, scale: scale)
  }
}

// MARK: - 单个媒体的预加载任务

/// 预载启动范围。默认详情入口在确认 TMDB 目标期间只拉基础详情作为回退，
/// 分季、订阅和 TMDB 辅助识别等页面级数据等目标落定后再启动。
/// 已由焦点预载以 `.full` 启动的共享任务无法降级，确认期间仍按既有预载继续。
nonisolated enum MediaPreloadStartMode: Hashable {
  case full
  case baseDetailOnly
}

/// 管理单个媒体项的所有预加载数据。
/// 作为 DetailView 和右键菜单的唯一数据源 (Single Source of Truth)。
@MainActor
class MediaPreloadTask: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  let partialMedia: MediaInfo
  private weak var apiService: APIService?

  // ⭐ 首屏可展示状态：完整详情已加载，且背景/海报已预取或等待超时
  @Published var fullDetail: MediaInfo?
  @Published var isDetailReady = false
  @Published private(set) var isDetailFailed = false
  @Published private(set) var detailRetryNumber: Int?
  /// 详情终止加载的原因，供过渡画面说明。
  @Published private(set) var detailFailureReason: String?
  /// 由预加载器提供：当前是否有导航页面持有本任务。只在预加载器的 owner 表里记录一份。
  fileprivate var isNavigationOwned: @MainActor () -> Bool = { false }
  fileprivate var awaitingNavigationRead = false

  // 可选预加载数据（持久存在，加载完直接显示）
  /// 名称识别得到的 ID，用于 TMDB 跳转。只凭片名猜出，电影等直接订阅的条目不按它补查订阅状态。
  @Published var tmdbId: Int?
  /// TMDB 跳转和目标详情预载使用的完整目标，保留独立的类型和季号。
  var tmdbTarget: MediaInfo? { tmdbResolution?.target }
  /// 后端确认过的 TMDB 目标；名称识别猜出的不算。默认详情入口只接受这个。
  var backendConfirmedTMDBTarget: MediaInfo? {
    guard let resolution = tmdbResolution, !resolution.isNameRecognized else { return nil }
    return resolution.target
  }
  @Published private var tmdbResolution: TMDBTargetResolution?
  @Published var isTmdbRecognitionFinished = false
  /// 打开详情后才做的 TMDB 识别（按需查找，没找到再按名称识别）还没结束。
  @Published private(set) var isOpenedDetailTMDBPending = false
  /// 名称识别已确认没有匹配时用的片名、年份和类型。
  @Published private var unrecognizedQuery: RecognitionQuery?
  @Published var isSubscribed: Bool?
  /// 直接订阅状态已经查过至少一次（成功、失败、被取消都算）。
  @Published private(set) var hasFinishedDirectSubscriptionCheck = false
  /// 打开详情后的 TMDB 按需查找找到了映射目标，正按 TMDB 编号补查订阅状态。
  @Published private(set) var isRecheckingMappedSubscription = false
  /// 共享映射及其可能触发的电影订阅补查已经结束。
  @Published private var hasFinishedSharedMappingSubscriptionCheck = false
  /// 页面移除时冻结的等待态：取消随后才会落定，退场页面不能再看到变化。
  private var frozenDirectSubscriptionStatusPending: Bool?

  /// 页面被移除、任务即将取消前调用：先记下按钮此刻的等待态，再让取消去改其余状态。
  /// 取消清理与 SwiftUI 的 `onChange` / `onDisappear` 谁先到并不确定，
  /// 只有这里是同步早于取消的时机。只在 `MediaPreloader` 释放任务时调用。
  fileprivate func freezeDirectSubscriptionStatusPendingForRemoval() {
    guard frozenDirectSubscriptionStatusPending == nil else { return }
    frozenDirectSubscriptionStatusPending = isDirectSubscriptionStatusPending
  }

  /// 任务已随页面移除被冻结：不再发起查询，也不再改写订阅展示状态。
  private var isFrozenForRemoval: Bool { frozenDirectSubscriptionStatusPending != nil }

  /// 来源编号未确认已订阅时，等首次查询，以及能为当前电影找到已有订阅的映射和补查。
  var isDirectSubscriptionStatusPending: Bool {
    if let frozenDirectSubscriptionStatusPending { return frozenDirectSubscriptionStatusPending }
    guard !isDetailFailed, isSubscribed != true else { return false }
    if isSubscribed == nil && !hasFinishedDirectSubscriptionCheck { return true }

    let detail = fullDetail ?? partialMedia
    guard let apiService,
      let origin = movieSubscriptionMappingOrigin(for: detail, apiService: apiService)
    else { return false }
    if isOpenedDetailTMDBPending || isRecheckingMappedSubscription { return true }
    guard isStarted, !hasFinishedSharedMappingSubscriptionCheck,
      apiService.supportsSharedMediaMapping
    else { return false }
    if tmdbResolution != nil { return mappedMovieTarget(for: detail) != nil }

    let candidate = Self.canPreloadTMDBTarget(for: partialMedia) ? partialMedia : detail
    return Self.canPreloadTMDBTarget(for: candidate)
      && movieSubscriptionMappingOrigin(for: candidate, apiService: apiService) == origin
  }
  @Published var seasonViewModel: SubscribeSeasonViewModel? {
    didSet { observeSeasonViewModel() }
  }
  /// 嵌套 ObservableObject 的变化不会自动冒泡到 MediaPreloadTask；转发后详情页顶部
  /// 按钮与区块判定才能跟随分季 isLoading/hasSeasonLoadError/seasonInfos 刷新。
  private var seasonViewModelObservation: AnyCancellable?
  private func observeSeasonViewModel() {
    seasonViewModelObservation = seasonViewModel?.objectWillChange
      .sink { [weak self] _ in self?.objectWillChange.send() }
  }
  /// 分季数据是否已实际加载完毕（seasonViewModel 创建时 isLoading=true，loadData 完成后才设为 true）
  @Published var isSeasonDataLoaded = false

  private var entryPosterWarmTask: Task<Void, Never>?

  /// 编排识别、详情等待、分季、单集预览与订阅的任务（用于取消）
  private var internalTasks: [Task<Void, Never>] = []
  private var detailTask: Task<Void, Never>?
  /// 焦点候选的后台背景预载：只利用点开前的空闲时间下载，不阻塞 isDetailReady；
  /// 真正打开详情后由 cancelImageWarm 收尾，详情页自己加载大图。
  private var backgroundPrefetchTask: Task<Void, Never>?
  private var isStarted = false
  private var startMode: MediaPreloadStartMode = .full
  private var didStartAuxiliaryLoads = false
  private var subscriptionAccessObservation: AnyCancellable?
  private var subscriptionLoad: Task<Void, Never>?
  // 只有第一个接管这个预载的详情页可以沿用预载期间获取的订阅状态。
  private var subscriptionHandoffStart: ContinuousClock.Instant? = .now

  func takeSubscriptionHandoff() -> ContinuousClock.Instant {
    defer { subscriptionHandoffStart = nil }
    return subscriptionHandoffStart ?? .now
  }
  private var didStartEpisodePreview = false
  @Published private(set) var preloadsEpisodeGroups = false

  /// 当前正在进行的 Kingfisher 图片下载任务（用于取消时中断 HTTP 请求）
  /// nonisolated(unsafe) 因为需要在 withTaskCancellationHandler 的 onCancel 闭包中访问，
  /// 该闭包可能在任意线程执行。实际写入只在 @MainActor 隔离的方法中进行，读取仅在取消时（单次），无竞争风险。
  nonisolated(unsafe) private var activeImageDownload: DownloadTask?
  private let imageRetrieveState = ImageRetrieveContinuationBox()
  private let imageWarmer: MPImageWarmer?
  private var activeImageWarmHandle: MPImageWarmer.Handle?
  private var allowsImageWarm = true

  init(partialMedia: MediaInfo, apiService: APIService?) {
    self.partialMedia = partialMedia
    self.apiService = apiService
    // 任务创建于所属会话内，此处解析的预热器即该会话的实例。
    imageWarmer = apiService?.imageWarmer
  }

  /// 启动所有预加载任务（幂等，多次调用不会重复启动）。
  /// `baseDetailOnly` 只拉基础详情：默认详情入口在确认 TMDB 目标期间用它保留回退数据，
  /// 分季、订阅、单集预览和 TMDB 辅助识别都等 `resumeAuxiliaryLoads()` 再启动。
  /// 已经以 `.full` 启动的共享任务（常见于焦点预载）不会降级；此时辅助负载仍按既有预载继续。
  func start(mode: MediaPreloadStartMode = .full) {
    if !isStarted || mode == .full {
      startMode = mode
    }
    guard !isStarted else {
      if startMode == .full { startAuxiliaryLoadsIfNeeded() }
      return
    }
    isStarted = true

    // 只有带 collection_id 的合集走 CollectionDetailView，没有普通 media detail。
    // type 显示为合集但缺少 collection_id 时仍按普通媒体预加载，避免空合集 ID 卡住。
    guard partialMedia.shouldPreloadDetail else { return }

    if startMode == .full, let fullDetail {
      startEpisodePreviewIfNeeded(for: fullDetail)
    }
    let detailLoad = Task { await self.loadDetail() }
    detailTask = detailLoad
    if startMode == .full {
      startAuxiliaryLoads(after: detailLoad)
    }
  }

  /// 焦点只预热图片缓存，实际呈现由导航条目决定。
  fileprivate func warmEntryPoster(_ images: MediaInfo.ImageURLs) {
    guard entryPosterWarmTask == nil, let apiService else { return }
    let urls = MediaDetailPlaceholderImage.urls(primary: images.poster, fallback: images.posterFallback)
    guard !urls.isEmpty, MediaDetailPlaceholderImage.cachedImage(for: urls, apiService: apiService) == nil
    else { return }
    let session = apiService.sessionSnapshot()
    entryPosterWarmTask = Task { [weak self] in
      _ = await MediaDetailPlaceholderImage.load(urls: urls, apiService: apiService, session: session)
      if !Task.isCancelled { self?.entryPosterWarmTask = nil }
    }
  }

  /// 目标已落定在来源条目：补启动确认期间推迟的分季、订阅和辅助识别。
  func resumeAuxiliaryLoads() {
    startMode = .full
    guard isStarted else {
      start(mode: .full)
      return
    }
    startAuxiliaryLoadsIfNeeded()
  }

  private func startAuxiliaryLoadsIfNeeded() {
    guard isStarted else { return }
    startAuxiliaryLoads(after: detailTask)
  }

  private func startAuxiliaryLoads(after detailLoad: Task<Void, Never>?) {
    guard !didStartAuxiliaryLoads else { return }
    didStartAuxiliaryLoads = true
    internalTasks.append(
      Task { [weak self] in
        guard let self else { return }
        // 预读跳转映射，或对内置来源执行名称识别。打开详情后的按需查找独立运行。
        async let tmdbRecognition: Void = {
          if Self.canPreloadTMDBTarget(for: self.partialMedia) {
            try await self.preloadTMDBTarget(using: self.partialMedia)
          }
        }()
        // 识别可能先抛出取消；基础详情结束前必须保留其取消句柄。
        await detailLoad?.value
        self.detailTask = nil
        try? await tmdbRecognition
        guard !Task.isCancelled, let canonical = self.fullDetail else {
          self.hasFinishedSharedMappingSubscriptionCheck = true
          return
        }

        self.startEpisodePreviewIfNeeded(for: canonical)

        // 卡片缺少可识别身份时，用完整详情补查，让 TMDB 按钮能够结束加载。
        if self.tmdbId == nil, !self.isTmdbRecognitionFinished,
          Self.canPreloadTMDBTarget(for: canonical)
        {
          try? await self.preloadTMDBTarget(using: canonical)
        }

        guard !Task.isCancelled else { return }
        self.observeSubscriptionAccess(for: canonical)
      })
  }

  /// 取消所有预加载任务（包括正在进行的 Kingfisher 图片下载）
  func cancel() {
    imageRetrieveState.markOwnerReleased()
    subscriptionAccessObservation = nil
    subscriptionLoad?.cancel()
    subscriptionLoad = nil
    internalTasks.forEach { $0.cancel() }
    internalTasks.removeAll()
    detailTask?.cancel()
    detailTask = nil
    backgroundPrefetchTask?.cancel()
    backgroundPrefetchTask = nil
    // 主动中断 Kingfisher 下载，释放网络资源和内存
    activeImageDownload?.cancel()
    activeImageDownload = nil
    entryPosterWarmTask?.cancel()
    entryPosterWarmTask = nil
    cancelImageWarm()
  }

  var imageRetrieveGeneration: UInt {
    imageRetrieveState.generation
  }

  func shouldDiscardRetrievedBackground(generation: UInt) -> Bool {
    imageRetrieveState.shouldDiscardResult(generation: generation)
  }

  /// 当前媒体即将真正显示时，停止仅用于服务器缓存的 warm，并把已解码的候选背景交给前台复用。
  func cancelImageWarm() {
    allowsImageWarm = false
    // 焦点候选的后台预载到此为止：详情页自己下载大图，不再重复同一张。
    backgroundPrefetchTask?.cancel()
    backgroundPrefetchTask = nil
    if let activeImageWarmHandle, let imageWarmer {
      imageWarmer.cancel(activeImageWarmHandle)
      self.activeImageWarmHandle = nil
    }
    imageRetrieveState.keepResultInMemoryUnlessOwnerReleased()
  }

  func shouldWarmBackgroundImage() -> Bool {
    allowsImageWarm
  }

  func shouldReleasePreparedBackgroundFromMemory(preparedAsCandidate: Bool) -> Bool {
    preparedAsCandidate && allowsImageWarm
  }

  var shouldRemoveRetrievedBackgroundAfterCompletion: Bool {
    imageRetrieveState.shouldRemoveResultFromMemory
  }

  func markPreparedBackgroundForReleaseAfterCompletion() {
    imageRetrieveState.markCandidateResultForRemoval()
  }

  // MARK: - ① 加载完整媒体详情

  private func loadDetail() async {
    guard fullDetail == nil else { return }
    guard let owner = apiService?.sessionSnapshot(),
      partialMedia.identity != nil, trimmedNonEmpty([partialMedia.type]) != nil
    else {
      markDetailFailed(reason: nil)
      return
    }

    var delay: Duration = .milliseconds(1500)
    var attempt = 0
    awaitingNavigationRead = true
    defer { awaitingNavigationRead = false }
    while true {
      guard !Task.isCancelled, let apiService, apiService.isSessionUnchanged(from: owner) else { return }
      attempt += 1
      let snapshot = apiService.sessionSnapshot()
      do {
        let fetched = try await SessionOperation.$isBackground.withValue(attempt > 1 || SessionOperation.isBackground) {
          try await apiService.fetchMediaDetail(media: partialMedia)
        }
        try Task.checkCancellation()
        guard apiService.isSessionUnchanged(from: snapshot) else { throw CancellationError() }
        // 校验返回数据有效性：API 可能返回 200 但 body 是空/残缺 JSON
        // 此时 Codable 解码成功但所有字段为 nil，导致详情页显示 "Unknown" 空白页
        if fetched.hasDisplayableDetail {
          self.fullDetail = fetched
          if startMode == .full {
            startEpisodePreviewIfNeeded(for: fetched)
          }
          // 已点开的详情不等背景：只查本机缓存、最多等 100ms，大图由详情页自己下载。
          // 只是焦点候选时在后台真正下载/预热，既不配 100ms 上限也不阻塞 isDetailReady，
          // 点开前用空闲时间把背景图准备好；打开后再由 cancelImageWarm 收尾。
          if isNavigationOwned() {
            await self.prefetchBackgroundImage(for: fetched, timeout: .milliseconds(100))
          } else {
            backgroundPrefetchTask?.cancel()
            backgroundPrefetchTask = Task { [weak self] in
              await self?.prefetchBackgroundImage(for: fetched)
            }
          }
          try Task.checkCancellation()
          detailRetryNumber = nil
          self.isDetailReady = true
          return
        } else {
          Logger.warning(
            "第 \(attempt) 次请求详情返回空数据",
            metadata: ["title": partialMedia.title ?? "", "mediaId": partialMedia.id]
          )
        }
      } catch {
        guard !Task.isCancelled, apiService.isSessionUnchanged(from: owner) else { return }
        Logger.error(
          "加载详情失败（第 \(attempt) 次，\(type(of: error))）",
          metadata: ["title": partialMedia.title ?? "", "mediaId": partialMedia.id]
        )
        // 会话已更换时，旧请求的错误不代表当前结果，按可重试处理。
        if apiService.isSessionUnchanged(from: snapshot), !Self.canRetryDetail(after: error) {
          markDetailFailed(reason: Self.detailFailureReason(for: error))
          return
        }
      }
      // 焦点候选只短暂预载。实际打开的详情在导航 owner 存活期间继续等待。
      if isNavigationOwned() {
        // 用户可能在候选重试期间才打开详情。接手过一次后，定时重试仍按后台处理。
        awaitingNavigationRead = false
      } else if attempt >= 3 {
        markDetailFailed(reason: nil)
        return
      }
      detailRetryNumber = attempt
      do {
        try await Task.sleep(for: delay)
      } catch {
        return
      }
      delay = min(delay * 2, .seconds(8))
    }
  }

  private func markDetailFailed(reason: String?) {
    isDetailFailed = true
    detailRetryNumber = nil
    detailFailureReason = reason
  }

  /// 同账号换票可能打断旧详情读取。父任务取消和实例失效由加载循环提前拦截。
  nonisolated static func canRetryDetail(after error: Error) -> Bool {
    if let failure = error as? AuthenticationRecoveryFailure { return failure.canRetryRead }
    return error is CancellationError || (error as? APIError)?.canRetryRead == true
  }

  nonisolated static func detailFailureReason(for error: Error) -> String? {
    APIError.readFailureReason(error) ?? trimmedNonEmpty([(error as? LocalizedError)?.errorDescription])
  }

  // MARK: - ② 预热背景图

  private func prefetchBackgroundImage(for detail: MediaInfo, timeout: Duration? = nil) async {
    // 避免为已取消（生命周期释放）的任务发起无意义的图片请求
    guard !Task.isCancelled else { return }
    guard let apiService, let imageWarmer else { return }
    // 与 MediaInfo.ImageURLs.backgroundTarget 保持一致：backdrop 优先，无则 poster。
    // 海报-only 的最终画面是入口海报的 320 占位，不再为它预载 2K/blur 60 背景。
    let target = detail.imageURLs(using: apiService).backgroundTarget
    guard let url = target.url, !target.isPoster else { return }

    let preparedAsCandidate = shouldWarmBackgroundImage()

    let canWarmOnMoviePilot = MPImageWarmer.isWarmable(
      url,
      baseURL: apiService.baseURL,
      imageCacheEnabled: apiService.useImageCache
    )
    if preparedAsCandidate, canWarmOnMoviePilot {
      // 使用与正式显示完全相同的成员分区、原始 URL 和处理尺寸。磁盘查询不占用主线程。
      let source = apiService.imageSource(for: url)
      let processor = MediaDetailBackgroundImage.heroProcessor(
        for: UIScreen.main.bounds.size, usingPosterAsBackdrop: false, screenScale: UIScreen.main.scale)
      let hit = await ImageCache.default.imageCachedTypeAsync(
        forKey: source.cacheKey, processorIdentifier: processor.identifier)
      guard !hit.cached, !Task.isCancelled, shouldWarmBackgroundImage(),
        apiService.imageSource(for: url).cacheKey == source.cacheKey else { return }
      let handle = await imageWarmer.warm(url)
      guard !Task.isCancelled,
        shouldWarmBackgroundImage()
      else {
        if let handle {
          imageWarmer.cancel(handle)
        }
        return
      }
      activeImageWarmHandle = handle
      return
    }
    guard !Task.isCancelled else { return }

    if let timeout {
      // 限时预读只查缓存：超时会取消请求，若这里发了下载，详情页随后还要重新下载同一张图。
      await withTaskGroup(of: Void.self) { group in
        group.addTask {
          await self.retrieveHeroImage(url, fallbackURL: target.fallbackURL, onlyFromCache: true)
        }
        group.addTask {
          try? await Task.sleep(for: timeout)
        }

        await group.next()
        group.cancelAll()
      }
    } else {
      await retrieveHeroImage(url, fallbackURL: target.fallbackURL)
    }

    // 下载完成后清理引用
    activeImageDownload = nil

    // 仍停留在推荐页时才释放候选图；进入详情后保留同一份内存图供前台直接复用。
    guard
      shouldReleasePreparedBackgroundFromMemory(preparedAsCandidate: preparedAsCandidate),
      !Task.isCancelled
    else { return }
    markPreparedBackgroundForReleaseAfterCompletion()
    let size = UIScreen.main.bounds.size
    let screenScale = UIScreen.main.scale
    let heroes = MediaDetailBackgroundImage.backgroundHeroURLs(from: detail, using: apiService)
    for heroURL in heroes.urls {
      removePreparedHeroFromMemory(
        url: heroURL,
        isUsingPosterAsBackdrop: heroes.isPoster,
        size: size,
        screenScale: screenScale
      )
    }
  }

  private func retrieveHeroImage(_ url: URL, fallbackURL: URL?, onlyFromCache: Bool = false) async {
    guard let apiService else { return }
    let isUsingPosterAsBackdrop = (fullDetail ?? partialMedia).imageURLs(using: apiService).backgroundTarget.isPoster
    let succeeded = await retrieveHeroImage(
      url, isUsingPosterAsBackdrop: isUsingPosterAsBackdrop, onlyFromCache: onlyFromCache)
    guard !succeeded, !Task.isCancelled, let fallbackURL, fallbackURL != url else { return }
    _ = await retrieveHeroImage(
      fallbackURL, isUsingPosterAsBackdrop: isUsingPosterAsBackdrop, onlyFromCache: onlyFromCache)
  }

  private func retrieveHeroImage(
    _ url: URL,
    isUsingPosterAsBackdrop: Bool,
    onlyFromCache: Bool
  ) async -> Bool {
    let continuationBox = ImageRetrieveContinuationBox()
    let retrieveGeneration = imageRetrieveState.generation
    let size = UIScreen.main.bounds.size
    let screenScale = UIScreen.main.scale
    var options = MediaDetailBackgroundImage.heroOptions(
      for: size,
      scaleFactor: screenScale,
      usingPosterAsBackdrop: isUsingPosterAsBackdrop
    )
    guard let service = apiService else { return false }
    let source = service.imageSource(for: url)
    options.append(contentsOf: service.imageOptions(for: url))
    if onlyFromCache {
      options.append(.onlyFromCache)
    }

    // 使用 withTaskCancellationHandler 确保 Swift Task 取消时能中断 Kingfisher 的 HTTP 下载
    return await withTaskCancellationHandler {
      await withCheckedContinuation { (continuation: CheckedContinuation<Bool, Never>) in
        continuationBox.set(continuation)
        self.activeImageDownload = KingfisherManager.shared.retrieveImage(
          with: source,
          options: options
        ) { result in
          if self.imageRetrieveState.shouldDiscardResult(generation: retrieveGeneration) {
            MediaDetailBackgroundImage.removeHeroFromMemory(
              for: url,
              size: size,
              usingPosterAsBackdrop: isUsingPosterAsBackdrop,
              screenScale: screenScale,
              cacheKey: source.cacheKey
            )
          }
          switch result {
          case .success:
            continuationBox.resume(returning: true)
          case .failure:
            continuationBox.resume(returning: false)
          }
        }
      }
    } onCancel: {
      // 此闭包可能在任意线程执行，直接取消 Kingfisher 下载任务
      self.activeImageDownload?.cancel()
      continuationBox.resume(returning: false)
    }
  }

  private func removePreparedHeroFromMemory(
    url: URL,
    isUsingPosterAsBackdrop: Bool,
    size: CGSize,
    screenScale: CGFloat
  ) {
    guard let apiService else { return }
    MediaDetailBackgroundImage.removeHeroFromMemory(
      for: url,
      size: size,
      usingPosterAsBackdrop: isUsingPosterAsBackdrop,
      screenScale: screenScale,
      cacheKey: apiService.imageSource(for: url).cacheKey
    )
  }

  // MARK: - ③ 分季信息

  /// 版本核实可能晚于完整详情。只重启权限发生变化的订阅读取，沿用当前页面的详情和识别结果。
  private func observeSubscriptionAccess(for detail: MediaInfo) {
    guard let apiService else { return }
    subscriptionAccessObservation = apiService.backendVersionChanges
      .prepend(apiService.backendVersion)
      .map { [weak apiService] _ in apiService?.accessPolicy.canSubscribe(to: detail.subscriptionRequestType) == true }
      .removeDuplicates()
      .sink { [weak self] allowed in
        guard let self, !self.isFrozenForRemoval, self.apiService?.isValid == true else { return }
        self.subscriptionLoad?.cancel()
        self.subscriptionLoad = nil
        guard allowed else {
          self.seasonViewModel = nil
          self.isSeasonDataLoaded = false
          self.isSubscribed = false
          self.hasFinishedSharedMappingSubscriptionCheck = true
          self.startEpisodePreviewIfNeeded(for: detail)
          return
        }
        if detail.canDirectlySubscribe, self.isSubscribed == false {
          self.isSubscribed = nil
          self.hasFinishedDirectSubscriptionCheck = false
        }
        self.subscriptionLoad = Task { [weak self] in
          guard let self, !Task.isCancelled else { return }
          if detail.type == "电视剧" {
            await self.loadSeasonData(for: detail)
          } else {
            await self.loadInitialDirectSubscription(for: detail)
          }
        }
      }
  }

  private func loadSeasonData(for detail: MediaInfo) async {
    guard !Task.isCancelled, let apiService else { return }
    guard apiService.accessPolicy.canSubscribe(to: detail.subscriptionRequestType) else { return }
    guard detail.type == "电视剧" else { return }

    let vm = SubscribeSeasonViewModel(mediaInfo: detail, apiService: apiService)
    // 单季剧的首行取决于剧集组，和入库、订阅并行读。即使它很慢，也不延后详情揭示。
    preloadsEpisodeGroups = vm.detailSeasonPresentation() == .checking
    self.seasonViewModel = vm
    async let groups: Void = preloadGroupsIfNeeded(for: vm)
    await vm.loadData(forceRefreshSubscriptions: false)
    // 页面已离场、任务被取消：不要写"分季已加载"，退场里的「分季订阅」要停在转圈那一帧，
    // 也不能让分季信息被判定成"查不到"而闪成提示图标。
    guard !Task.isCancelled, seasonViewModel === vm, !isFrozenForRemoval else { return }
    self.isSeasonDataLoaded = true
    await groups
  }

  private func preloadGroupsIfNeeded(for seasons: SubscribeSeasonViewModel) async {
    guard preloadsEpisodeGroups, !Task.isCancelled else { return }
    do {
      try await seasons.loadEpisodeGroups()
    } catch {
      // 查询被缓存失效打断时，仍在展示的页面可以接着读取。
      if !Task.isCancelled { preloadsEpisodeGroups = false }
      return
    }
    guard !Task.isCancelled, seasons.detailSeasonPresentation().singleSeason != nil else { return }
    startEpisodePreviewIfNeeded(for: seasons.mediaInfo)
  }

  private func startEpisodePreviewIfNeeded(for detail: MediaInfo) {
    guard !didStartEpisodePreview else { return }
    guard let apiService, let tmdbID = MediaDetailEpisodeSeasons.tmdbID(for: detail) else { return }
    guard !MediaDetailView.shouldShowSeasonSubscriptionSection(
      canSubscribeMedia: apiService.accessPolicy.canSubscribe(to: detail.subscriptionRequestType), detail: detail
    ) || seasonViewModel?.detailSeasonPresentation().singleSeason != nil else { return }

    let seasons = MediaDetailEpisodeSeasons.selectable(detail.season_info ?? []).compactMap(\.season_number)
    guard let season = MediaDetailEpisodeSeasons.current(
      selected: MediaDetailEpisodeSeasons.initialSeason(for: detail, routeMedia: partialMedia),
      preferred: detail.season, available: seasons
    ) else { return }
    didStartEpisodePreview = true

    // 只预载首行的单集信息，进入详情后复用同一接口缓存。
    internalTasks.append(Task {
      do {
        try Task.checkCancellation()
        _ = try await apiService.fetchTmdbEpisodes(tmdbID: tmdbID, season: season, episodeGroup: nil)
      } catch is CancellationError {
        return
      } catch {
        Logger.debug("预载单集信息失败: \(type(of: error))")
      }
    })
  }

  // MARK: - ④ 订阅状态

  private func movieSubscriptionMappingOrigin(for media: MediaInfo, apiService: APIService)
    -> MediaIdentity?
  {
    guard media.canDirectlySubscribe, MediaIdentifier.validNumericIdentifier(media.tmdb_id) == nil,
      let type = media.type, apiService.normalizeMediaType(type) == "movie"
    else { return nil }
    return media.identity
  }

  /// 电影订阅补查只接受同一来源条目、后端确认过的同类型目标（共享映射或按需查找）。
  /// 名称识别可能猜中同名同年的另一部，原影片的订阅状态、新建与取消都不能按它走。
  func mappedMovieTarget(for media: MediaInfo) -> MediaInfo? {
    guard let apiService,
      let origin = movieSubscriptionMappingOrigin(for: media, apiService: apiService),
      let resolution = tmdbResolution, !resolution.isNameRecognized,
      resolution.origin == origin, resolution.target.type == "电影"
    else { return nil }
    return resolution.target
  }

  private func loadInitialDirectSubscription(for detail: MediaInfo) async {
    _ = await refreshDirectSubscription(for: detail)
    guard !Task.isCancelled, !isFrozenForRemoval else { return }
    hasFinishedSharedMappingSubscriptionCheck = true
  }

  func refreshDirectSubscription(
    for detail: MediaInfo, forceRefresh: Bool = false, verifiedSince: ContinuousClock.Instant? = nil
  ) async -> Bool {
    // 页面已离场、任务已冻结：不再发起查询，迟到的结果也不写回。
    guard !isFrozenForRemoval else { return false }
    guard let apiService else { return false }
    guard apiService.accessPolicy.canSubscribe(to: detail.subscriptionRequestType) else {
      isSubscribed = false
      return true
    }
    guard detail.canDirectlySubscribe else { return false }

    let snapshot = apiService.sessionSnapshot()
    let load = subscriptionLoad
    // 取消也结束这次等待；权限恢复已启动新查询时，旧查询不能替它结束等待。
    defer {
      if subscriptionLoad == nil || subscriptionLoad == load { hasFinishedDirectSubscriptionCheck = true }
    }
    func canPublish() -> Bool {
      !Task.isCancelled && !isFrozenForRemoval && subscriptionLoad == load
        && apiService.isSessionUnchanged(from: snapshot) && apiService.accessPolicy.canSubscribe(to: detail.subscriptionRequestType)
    }
    do {
      var subscribed = try await apiService.checkSubscription(
        media: detail, forceRefresh: forceRefresh, verifiedSince: verifiedSince
      )
      guard canPublish() else { return false }
      if !subscribed, let target = mappedMovieTarget(for: detail) {
        subscribed = try await apiService.checkSubscription(
          media: target, forceRefresh: forceRefresh, requireExactMovieIdentity: true, verifiedSince: verifiedSince
        )
      }
      guard canPublish() else { return false }
      isSubscribed = subscribed
      return true
    } catch {
      if canPublish(), !(error is CancellationError) {
        Logger.error("[MediaPreloadTask] 检查订阅状态失败: \(error)")
      }
      return false
    }
  }

  /// 外部触发刷新订阅状态（收到订阅变更通知时调用）
  func refreshSubscriptionStatus(forceRefreshSeasonSnapshot: Bool = true) async {
    guard let apiService else { return }
    let detail = fullDetail ?? partialMedia
    guard apiService.accessPolicy.canSubscribe(to: detail.subscriptionRequestType) else {
      self.isSubscribed = false
      return
    }
    if detail.canDirectlySubscribe {
      _ = await refreshDirectSubscription(for: detail, forceRefresh: true)
    } else if let seasonVM = seasonViewModel {
      // 电视剧：刷新分季订阅状态
      await seasonVM.checkSubscriptionStatus(forceRefresh: forceRefreshSeasonSnapshot)
    }
  }

  // MARK: - ⑤ TMDB 识别

  private nonisolated static func canPreloadTMDBTarget(for media: MediaInfo) -> Bool {
    MediaIdentifier.validNumericIdentifier(media.tmdb_id) == nil && media.canJumpToTMDB
  }

  private func preloadTMDBTarget(using media: MediaInfo) async throws {
    guard let apiService else { throw CancellationError() }
    // 页面已离场、任务被取消：不要写"识别结束"，退场里的 TMDB 按钮要停在转圈那一帧。
    defer { if !Task.isCancelled { isTmdbRecognitionFinished = true } }

    do {
      if let target = try await MediaActionHandler.sharedTMDBTarget(
        for: media,
        apiService: apiService
      ) {
        self.tmdbResolution = target
        // 默认详情入口启用时，命中共享映射就把焦点候选切到 TMDB 目标，避免同时预载两份完整详情。
        let candidate = self.partialMedia
        if TMDBDetailOpenPolicy.decision(
          for: candidate,
          isEnabled: SystemViewModel.shouldDefaultOpenTMDBDetail,
          hasRecognitionReporting: apiService.supportsTMDBRecognitionReporting
        ) != .openSource,
          TMDBDetailOpenPolicy.targetKeepsConfirmedSeason(target.target, for: candidate)
        {
          apiService.mediaPreloader.prepareTMDBTarget(target.target, for: candidate)
        }
        return
      }
    } catch is CancellationError {
      hasFinishedSharedMappingSubscriptionCheck = true
      throw CancellationError()
    } catch {
      Logger.error("[MediaPreloadTask] TMDB 共享映射查询失败: \(error)")
    }

    // 能按需查找的条目等打开详情后再查找，没有结果时才按名称识别；焦点预载不占后端的查找名额。
    isOpenedDetailTMDBPending = MediaActionHandler.canMatchTMDB(for: media, apiService: apiService)
    hasFinishedSharedMappingSubscriptionCheck = true
    guard !isOpenedDetailTMDBPending else { return }
    // 插件等其他来源不静默识别，用户按下 TMDB 时再识别。
    guard MediaActionHandler.hasBuiltInTMDBConversion(for: media) else { return }

    // 预加载识别失败静默处理：不弹提示，也不伪装 no-match。
    // 取消向上传播，避免取消后仍继续启动依赖任务（分季/订阅 fallback 补查）。
    let result: Int?
    do {
      result = try await apiService.cachedRecognizedTmdbId(
        title: media.title ?? "",
        year: media.year,
        type: media.type,
        originalTitle: media.original_title,
        season: media.season,
        origin: MediaRecognitionOrigin(media: media)
      )
    } catch is CancellationError {
      throw CancellationError()
    } catch {
      return
    }
    applyRecognition(result, for: media, apiService: apiService)
  }

  /// 写入名称识别结论：找到时同时记下带原来源身份的目标，没找到时记下已确认无匹配。
  private func applyRecognition(
    _ result: Int?, for media: MediaInfo, season: Int?? = nil, apiService: APIService
  ) {
    guard let tmdbId = MediaIdentifier.validNumericIdentifier(result) else {
      let query = RecognitionQuery(media, season: season ?? media.season)
      unrecognizedQuery = query.title.isEmpty ? nil : query
      return
    }
    self.tmdbId = tmdbId
    if let target = MediaActionHandler.recognizedTMDBTarget(
      for: media, tmdbId: tmdbId, season: season)
    {
      tmdbResolution = target
    }
  }

  /// 由已打开的详情页启动，分季和订阅的首次加载不等待这个长请求。
  /// 按需查找没有结果（含失败）时按名称识别，结论与预载识别写法相同。
  /// 离开页面被取消时保留待办，详情页再次显示时重新开始。同账号换票后仍可采用缓存层重读的结果。
  func matchTMDBForOpenedDetail(_ detail: MediaInfo) async {
    guard let apiService, isOpenedDetailTMDBPending else { return }
    guard MediaIdentifier.validNumericIdentifier(detail.tmdb_id) == nil, detail.canJumpToTMDB else {
      isOpenedDetailTMDBPending = false
      return
    }

    // 完整详情可能只返回整剧。来源与类型一致时保留卡片预读过的明确季号，映射按卡片的季查；
    // 名称识别仍用完整详情的片名和年份，卡片简称可能识别到另一部作品。
    let mappingMedia = MediaActionHandler.mappingMedia(for: detail, card: partialMedia)
    let snapshot = apiService.sessionSnapshot()
    do {
      if let target = try await MediaActionHandler.mappedTMDBTarget(
        for: mappingMedia, apiService: apiService)
      {
        try apiService.validateSessionSnapshot(snapshot)
        tmdbResolution = target
      } else {
        let result = try await apiService.cachedRecognizedTmdbId(
          title: detail.title ?? "", year: detail.year, type: detail.type,
          originalTitle: detail.original_title, season: mappingMedia.season,
          origin: MediaRecognitionOrigin(media: detail))
        try apiService.validateSessionSnapshot(snapshot)
        applyRecognition(
          result, for: detail, season: .some(mappingMedia.season), apiService: apiService)
      }
    } catch {
      // 离开页面打断：保留待办，页面再次显示时任务重新开始。
      if Task.isCancelled { return }
      // 页面任务只按媒体 ID 重启。查找最终没能交付结果时也要收起等待状态，
      // 让订阅按钮显示来源编号的查询结论，用户按下 TMDB 时可以再识别一次。
      if !(error is CancellationError) {
        // 失败不弹提示，用户按下 TMDB 时再识别一次。
        Logger.error("[MediaPreloadTask] TMDB 识别失败: \(error)")
      }
    }
    // 补查标记和清除待办在同一步写入，订阅按钮不会在两者之间闪一下「订阅」。
    let rechecksSubscription = isSubscribed != true && mappedMovieTarget(for: detail) != nil
    isRecheckingMappedSubscription = rechecksSubscription
    isOpenedDetailTMDBPending = false

    if rechecksSubscription {
      _ = await refreshDirectSubscription(for: detail)
      isRecheckingMappedSubscription = false
    }
  }

  /// 已确认按 `media` 当前的片名、年份和类型识别不到。卡片用简称没识别到时，
  /// 完整详情的正式片名还要再识别一次。
  /// `season` 要和写下结论时用的季号一致：打开详情后的识别按 `MediaActionHandler.mappingMedia` 的季号记，
  /// 完整详情自己常常没有季号。缺省用 `media` 自己的季号。
  func isTMDBUnrecognized(for media: MediaInfo, season: Int?? = nil) -> Bool {
    unrecognizedQuery != nil && unrecognizedQuery == RecognitionQuery(media, season: season ?? media.season)
  }

  #if TESTING
    func setTMDBResolutionForTesting(_ resolution: TMDBTargetResolution?) {
      tmdbResolution = resolution
    }
  #endif

  /// 反向缓存记下这个来源不是某个 TMDB 条目：手里按片名识别出的同一个结果作废，
  /// 下次按 TMDB 时重新识别（会排除它）。后端确认过的目标不动。
  func discardRejectedNameRecognition(_ check: NameRecognitionCheck) {
    guard MediaRecognitionOrigin(media: partialMedia) == check.origin
      || fullDetail.flatMap(MediaRecognitionOrigin.init(media:)) == check.origin
    else { return }
    if let resolution = tmdbResolution {
      guard resolution.isNameRecognized,
        MediaIdentifier.validNumericIdentifier(resolution.target.tmdb_id) == check.target.id,
        MediaTitleMatching.mediaKind(resolution.target.type) == check.target.type
      else { return }
    } else {
      // 条目类型认不出时建不了目标，预载只记下了名称识别的编号（`applyRecognition`）：同样作废。
      // 条目自己带 TMDB 编号的不是识别来的，不动。
      guard MediaIdentifier.validNumericIdentifier(partialMedia.tmdb_id) == nil,
        tmdbId == check.target.id
      else { return }
    }
    tmdbResolution = nil
    tmdbId = nil
  }

  /// 等预载和打开详情后的 TMDB 识别结束；调用方随后读取 `tmdbTarget` / `tmdbId`。
  func waitForTMDBIdentification() async {
    // 不给 Combine 传闭包：闭包会继承主线程隔离，而 Combine 在别的线程调用它。
    let states = $isTmdbRecognitionFinished.combineLatest($isOpenedDetailTMDBPending).values
    for await (finished, pending) in states where finished && !pending {
      return
    }
  }
}

/// 名称识别实际使用的参数（同 `APIService.cachedRecognizedTmdbId` 的输入），
/// 用来判断“没有匹配”的结论是否适用于另一份详情。
private struct RecognitionQuery: Equatable {
  let title: String
  let originalTitle: String?
  let year: String?
  let type: String?
  let season: Int?

  init(_ media: MediaInfo, season: Int?) {
    title = media.title?.trimmingCharacters(in: .whitespaces) ?? ""
    originalTitle = trimmedNonEmpty([media.original_title])
    year = media.year
    type = media.type
    self.season = season
  }
}

private final class ImageRetrieveContinuationBox: @unchecked Sendable {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  private let lock = NSLock()
  nonisolated(unsafe) private var continuation: CheckedContinuation<Bool, Never>?
  nonisolated(unsafe) private var pendingResult: Bool?
  nonisolated(unsafe) private var hasResumed = false
  nonisolated(unsafe) private var removeResultFromMemory = false
  nonisolated(unsafe) private var ownerReleased = false
  nonisolated(unsafe) private var retrieveGeneration: UInt = 0

  nonisolated var generation: UInt {
    lock.lock()
    defer { lock.unlock() }
    return retrieveGeneration
  }

  nonisolated var shouldRemoveResultFromMemory: Bool {
    lock.lock()
    defer { lock.unlock() }
    return removeResultFromMemory
  }

  nonisolated func shouldDiscardResult(generation: UInt) -> Bool {
    lock.lock()
    defer { lock.unlock() }
    return removeResultFromMemory || generation != retrieveGeneration
  }

  nonisolated func markOwnerReleased() {
    lock.lock()
    ownerReleased = true
    removeResultFromMemory = true
    retrieveGeneration &+= 1
    lock.unlock()
  }

  nonisolated func markCandidateResultForRemoval() {
    lock.lock()
    removeResultFromMemory = true
    lock.unlock()
  }

  nonisolated func keepResultInMemoryUnlessOwnerReleased() {
    lock.lock()
    if !ownerReleased {
      removeResultFromMemory = false
    }
    lock.unlock()
  }

  nonisolated func set(_ continuation: CheckedContinuation<Bool, Never>) {
    lock.lock()
    if let pendingResult {
      hasResumed = true
      self.pendingResult = nil
      lock.unlock()
      continuation.resume(returning: pendingResult)
      return
    }

    self.continuation = continuation
    lock.unlock()
  }

  nonisolated func resume(returning result: Bool) {
    lock.lock()
    guard !hasResumed else {
      lock.unlock()
      return
    }

    if let continuation {
      hasResumed = true
      self.continuation = nil
      lock.unlock()
      continuation.resume(returning: result)
    } else {
      pendingResult = result
      lock.unlock()
    }
  }
}

// MARK: - 预加载管理器

/// 管理所有媒体的预加载任务缓存。
/// MediaCard 聚焦时触发预加载，ContainerView 和右键菜单读取预加载结果。
/// 由 `SessionScope` 按会话持有：换账号或登出时整体拆除，因此这里不再自行监听会话变化。
@MainActor
class MediaPreloader: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 预加载任务缓存，key = MediaInfo.id
  private var cache: [String: MediaPreloadTask] = [:]
  /// 尚未进入详情页的临时焦点候选。新候选出现时立即释放旧候选。
  private var candidateKey: String?
  private var candidateStackID: UUID?
  /// 仍存在于导航栈中的详情页 owner；同一媒体可以在栈中出现多次。
  private var navigationOwners: [String: Set<UUID>] = [:]
  /// 当前实际挂载详情背景的 route owner；跨 Tab 共用，避免一个栈误删另一个栈的 hero。
  private var presentedHeroOwners: [String: Set<UUID>] = [:]
  private var presentedHeroKeyByOwner: [UUID: String] = [:]
  private var presentedHeroDetailByOwner: [UUID: MediaInfo] = [:]
  /// Pop 回列表后，阻止焦点恢复立即重新预载刚退出的媒体。
  private var suppressedFocusCandidateKeys: [UUID: String] = [:]
  /// 详情页附带预载（如 TMDB 跳转目标），不占用焦点 candidateKey。
  private var auxiliaryPreloads: [UUID: Set<String>] = [:]
  /// 焦点预载命中共享映射后，当前候选会从原来源切到 TMDB 目标；原来源任务随之释放，
  /// 这个关系只跟随当前焦点候选，切换候选、入栈接管或释放时清掉。
  private struct ConfirmedCandidateTarget {
    let sourceKey: String
    let target: MediaInfo
  }
  private var confirmedCandidateTarget: ConfirmedCandidateTarget?
  private static let legacyNavigationOwner = UUID()
  private var cancellables = Set<AnyCancellable>()
  private var subscriptionRefreshTask: Task<Void, Never>?
  // 服务拥有预载缓存；缓存及其子任务只在执行操作期间保留服务。
  private weak var apiService: APIService?

  init(apiService: APIService) {
    self.apiService = apiService
    // 监听订阅变更通知，刷新活跃详情页持有的 task 的订阅状态
    NotificationCenter.default.publisher(for: .subscriptionDidUpdate)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        guard let self else { return }
        self.subscriptionRefreshTask?.cancel()
        self.subscriptionRefreshTask = Task { [weak self] in
          await SessionOperation.$isBackground.withValue(true) {
            await self?.refreshAllSubscriptionStatus()
          }
        }
      }
      .store(in: &cancellables)
    // 名称识别核对出认错：拿着这个结果的预载任务丢掉它，返回来源页再按 TMDB 时重新识别。
    NotificationCenter.default.publisher(for: .nameRecognitionRejected)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] notification in
        guard let self,
          let check = NameRecognitionCheck(rejectionNotification: notification, from: self.apiService)
        else { return }
        for task in self.cache.values { task.discardRejectedNameRecognition(check) }
      }
      .store(in: &cancellables)
  }

  /// 会话结束时同步拆除：清空缓存并停止接收订阅变更通知。
  func tearDown() {
    clearAll()
    cancellables.removeAll()
  }

  /// 获取已有预加载任务，或创建并启动新任务
  @discardableResult
  func preload(
    for media: MediaInfo, startImmediately: Bool = true,
    mode: MediaPreloadStartMode = .full
  ) -> MediaPreloadTask {
    guard apiService?.accessPolicy.canViewDetails == true else {
      return MediaPreloadTask(partialMedia: media, apiService: nil)
    }
    let key = media.id
    if let existing = cache[key] {
      // 重启失败的候选预载，同时保留仍由导航栈持有的任务。
      if existing.isDetailFailed, navigationOwners[key] == nil {
        existing.cancel()
        cache.removeValue(forKey: key)
      } else {
        if startImmediately { existing.start(mode: mode) }
        return existing
      }
    }

    // 创建新任务
    let task = MediaPreloadTask(partialMedia: media, apiService: apiService)
    task.isNavigationOwned = { [weak self] in self?.navigationOwners[key] != nil }
    cache[key] = task
    if startImmediately { task.start(mode: mode) }

    return task
  }

  private func canPreload(_ media: MediaInfo) -> Bool {
    apiService?.accessPolicy.canViewDetails == true && media.shouldPreloadDetail
  }

  /// 仅为需要普通媒体详情的对象创建预加载任务。
  /// 合集由 CollectionDetailView 自己分页加载，不应进入普通详情预加载缓存。
  @discardableResult
  func preloadIfNeeded(
    for media: MediaInfo, stackID: UUID = MediaPreloader.legacyNavigationOwner
  ) -> MediaPreloadTask? {
    guard canPreload(media) else { return nil }
    replaceCandidate(with: media.id, stackID: stackID)
    let task = SessionOperation.$isBackground.withValue(true) { preload(for: media) }
    if let apiService { task.warmEntryPoster(media.imageURLs(using: apiService)) }
    return task
  }

  /// 给当前详情页附带预载，不抢走推荐页焦点候选。
  @discardableResult
  func preloadAuxiliary(for media: MediaInfo, owner: UUID) -> MediaPreloadTask? {
    guard canPreload(media) else { return nil }
    let key = media.id
    let previous = auxiliaryPreloads[owner] ?? []
    auxiliaryPreloads[owner] = [key]
    let task = SessionOperation.$isBackground.withValue(true) { preload(for: media) }
    for staleKey in previous where staleKey != key {
      releaseTask(
        forKey: staleKey,
        fallbackMedia: cache[staleKey]?.partialMedia,
        size: UIScreen.main.bounds.size
      )
    }
    return task
  }

  /// 焦点预载命中共享映射时，把当前候选从原来源切到 TMDB 目标：先释放原来源的详情预载，
  /// 再预载目标详情，避免同时加载两份完整详情。只有当前焦点候选才切换。
  func prepareTMDBTarget(_ target: MediaInfo, for source: MediaInfo) {
    let sourceKey = source.id
    // 目标已被另一个导航栈持有：不切焦点候选，避免释放原来源预载后记录一条没有候选的关系。
    guard sourceKey != target.id, candidateKey == sourceKey,
      navigationOwners[target.id] == nil
    else { return }

    confirmedCandidateTarget = nil
    let stackID = candidateStackID ?? Self.legacyNavigationOwner
    replaceCandidate(with: target.id, stackID: stackID)
    guard candidateKey == target.id else { return }
    confirmedCandidateTarget = ConfirmedCandidateTarget(sourceKey: sourceKey, target: target)
    _ = SessionOperation.$isBackground.withValue(true) { preload(for: target) }
  }

  /// 点击默认详情入口时读取：优先当前预载任务，其次当前焦点候选的临时确认关系。
  func confirmedTMDBTarget(for source: MediaInfo) -> MediaInfo? {
    if let target = cache[source.id]?.backendConfirmedTMDBTarget {
      return target
    }
    return switchedTMDBTarget(for: source)
  }

  /// 只有焦点预载真的把候选切到了 TMDB 目标时才返回；只查到共享映射不算。
  /// 快捷订阅等“跟随当前预载目标”的入口用这个判断，避免读了映射却用未预载的目标。
  func switchedTMDBTarget(for source: MediaInfo) -> MediaInfo? {
    guard let confirmed = confirmedCandidateTarget, confirmed.sourceKey == source.id else {
      return nil
    }
    return confirmed.target
  }

  func isFocusCandidate(_ key: String) -> Bool {
    candidateKey == key
  }

  /// 仅供焦点停留触发的预载。刚 Pop 的同一媒体会被抑制，显式点击不受影响。
  @discardableResult
  func preloadFocusedCandidateIfNeeded(
    for media: MediaInfo,
    stackID: UUID = MediaPreloader.legacyNavigationOwner
  ) -> MediaPreloadTask? {
    guard suppressedFocusCandidateKeys[stackID] != media.id else { return nil }
    return preloadIfNeeded(for: media, stackID: stackID)
  }

  /// 焦点真正移动到另一项后，解除上一次 Pop 的单次抑制。
  func focusDidMove(to key: String, stackID: UUID = MediaPreloader.legacyNavigationOwner) {
    guard let suppressedKey = suppressedFocusCandidateKeys[stackID], suppressedKey != key else {
      return
    }
    suppressedFocusCandidateKeys.removeValue(forKey: stackID)
  }

  func isFocusPreloadSuppressed(
    for key: String,
    stackID: UUID = MediaPreloader.legacyNavigationOwner
  ) -> Bool {
    suppressedFocusCandidateKeys[stackID] == key
  }

  /// 返回列表时抑制刚退出页面对应卡片的焦点预载。目标交接后
  /// `releaseNavigation` 登记的是目标媒体，而列表上的卡片仍是来源媒体；用它补登来源 key。
  func suppressFocusPreload(for media: MediaInfo, stackID: UUID) {
    suppressedFocusCandidateKeys[stackID] = media.id
  }

  /// 栈终态销毁后不会再回到原焦点，不保留其 Pop 抑制状态。
  func releaseStack(_ stackID: UUID) {
    suppressedFocusCandidateKeys.removeValue(forKey: stackID)
    if candidateStackID == stackID, let key = candidateKey {
      candidateKey = nil
      candidateStackID = nil
      confirmedCandidateTarget = nil
      releaseTask(forKey: key, fallbackMedia: cache[key]?.partialMedia, size: UIScreen.main.bounds.size)
    }
  }

  /// Push 前用稳定 route ID 获取预加载任务和所有权；不再等待 destination onAppear 交接。
  @discardableResult
  func acquireNavigation(
    for media: MediaInfo, owner: UUID, startImmediately: Bool = true,
    mode: MediaPreloadStartMode = .full
  ) -> MediaPreloadTask? {
    guard canPreload(media) else { return nil }
    replaceCandidate(with: media.id)
    let task = preload(for: media, startImmediately: startImmediately, mode: mode)
    pin(key: media.id, owner: owner)
    return task
  }

  /// 仅获取已有的预加载任务（不创建新的）。
  func getTask(for media: MediaInfo) -> MediaPreloadTask? {
    cache[media.id]
  }

  /// 纯读取：仅查询缓存中是否存在对应任务，不改变任何生命周期所有权。
  /// 可安全在 SwiftUI body / contextMenu @ViewBuilder 中使用。
  func peekTask(for media: MediaInfo) -> MediaPreloadTask? {
    return cache[media.id]
  }

  /// 同一详情可能由 Top Shelf 或焦点候选先发起。按共享读取的键判断有无刚打开的详情页。
  func hasForegroundRead(for query: SessionScope.DetailQuery) -> Bool {
    navigationOwners.keys.contains { key in
      guard let task = cache[key], task.awaitingNavigationRead else { return false }
      return task.partialMedia.identity == query.identity && task.partialMedia.type == query.type
    }
  }

  // MARK: - 导航生命周期

  /// 兼容现有测试和非导航调用；生产详情页应传入自己的 owner。
  func pin(key: String) {
    pin(key: key, owner: Self.legacyNavigationOwner)
  }

  func unpin(key: String) {
    unpin(key: key, owner: Self.legacyNavigationOwner)
  }

  /// 标记详情页仍存在于 NavigationPath 中。被子页面覆盖时不解除。
  func pin(key: String, owner: UUID) {
    // 首页/订阅等入口可能直接 append NavigationPath，没有经过焦点候选交接。
    // 新详情接管时立即释放旧的临时候选，避免它脱离任何生命周期长期留在缓存里。
    let previousCandidate = candidateKey
    candidateKey = nil
    candidateStackID = nil
    confirmedCandidateTarget = nil
    if let previousCandidate, previousCandidate != key {
      releaseTask(
        forKey: previousCandidate,
        fallbackMedia: cache[previousCandidate]?.partialMedia,
        size: UIScreen.main.bounds.size
      )
    }
    navigationOwners[key, default: []].insert(owner)
  }

  private func unpin(key: String, owner: UUID) {
    navigationOwners[key]?.remove(owner)
    if navigationOwners[key]?.isEmpty == true {
      navigationOwners.removeValue(forKey: key)
    }
  }

  /// typed route 被终态移除后释放 owner；同媒体仍被其他 route 持有时不会取消共享任务。
  func releaseNavigation(
    for media: MediaInfo,
    owner: UUID,
    stackID: UUID,
    size: CGSize,
    imageCache: ImageCache = .default
  ) {
    let key = media.id
    setHeroPresented(false, for: media, owner: owner, size: size, imageCache: imageCache)
    unpin(key: key, owner: owner)
    suppressedFocusCandidateKeys[stackID] = key
    if let confirmed = confirmedCandidateTarget,
      confirmed.target.id == key || confirmed.sourceKey == key
    {
      confirmedCandidateTarget = nil
    }
    releaseAuxiliaryPreloads(ownedBy: owner, size: size, imageCache: imageCache)
    releaseTask(forKey: key, fallbackMedia: media, size: size, imageCache: imageCache)
  }

  /// 默认详情入口在推入后确认到 TMDB 目标：把 owner 从来源任务移到目标。
  /// 这不是返回列表，所以不登记 Pop 焦点抑制；owner 的 auxiliary 预载一并释放。
  func releaseReplacedNavigation(
    for media: MediaInfo,
    owner: UUID,
    size: CGSize,
    imageCache: ImageCache = .default
  ) {
    let key = media.id
    setHeroPresented(false, for: media, owner: owner, size: size, imageCache: imageCache)
    unpin(key: key, owner: owner)
    if let confirmed = confirmedCandidateTarget,
      confirmed.target.id == key || confirmed.sourceKey == key
    {
      confirmedCandidateTarget = nil
    }
    releaseAuxiliaryPreloads(ownedBy: owner, size: size, imageCache: imageCache)
    releaseTask(forKey: key, fallbackMedia: media, size: size, imageCache: imageCache)
  }

  func setHeroPresented(
    _ isPresented: Bool,
    for detail: MediaInfo,
    owner: UUID,
    size: CGSize,
    screenScale: CGFloat = UIScreen.main.scale,
    imageCache: ImageCache = .default
  ) {
    let key = detail.id
    if isPresented {
      if let previousKey = presentedHeroKeyByOwner[owner], previousKey != key {
        releasePresentedHero(owner: owner, size: size, screenScale: screenScale, imageCache: imageCache)
      }
      presentedHeroOwners[key, default: []].insert(owner)
      presentedHeroKeyByOwner[owner] = key
      presentedHeroDetailByOwner[owner] = detail
      return
    }

    releasePresentedHero(owner: owner, size: size, screenScale: screenScale, imageCache: imageCache)
  }

  /// 同一部电影可能有多张不同来源的卡片。菜单优先读取已有预载，需同步所有匹配项。
  @discardableResult
  func markSubscribed(for media: MediaInfo, aliases: Set<MediaIdentity> = []) -> Bool {
    guard let identity = media.identity else { return false }
    var matched = false
    for task in cache.values {
      let card = task.partialMedia
      guard card.type == media.type, card.season == media.season, let source = card.identity else { continue }
      guard source == identity || aliases.contains(source) || task.mappedMovieTarget(for: card)?.identity == identity
      else { continue }
      if task.isSubscribed != true { task.isSubscribed = true }
      matched = true
    }
    return matched
  }

  // MARK: - 全局清理（登出/切换服务器时调用）

  /// 取消所有预加载任务并清空缓存。
  func clearAll() {
    subscriptionRefreshTask?.cancel()
    subscriptionRefreshTask = nil
    for task in cache.values {
      task.cancel()
    }
    cache.removeAll()
    candidateKey = nil
    candidateStackID = nil
    navigationOwners.removeAll()
    presentedHeroOwners.removeAll()
    presentedHeroKeyByOwner.removeAll()
    presentedHeroDetailByOwner.removeAll()
    auxiliaryPreloads.removeAll()
    confirmedCandidateTarget = nil
    suppressedFocusCandidateKeys.removeAll()
  }

  // MARK: - 订阅状态批量刷新

  /// 收到订阅变更通知后，刷新活跃详情页持有的 task 的订阅状态。
  /// 普通海报墙预加载缓存不主动强刷，避免浏览海报墙后一次通知触发大量订阅查询。
  private func refreshAllSubscriptionStatus() async {
    guard let apiService else { return }
    let snapshot = apiService.sessionSnapshot()
    let tasks = navigationOwners.keys.compactMap { cache[$0] }
    guard !tasks.isEmpty else { return }

    if tasks.contains(where: { $0.seasonViewModel != nil }) {
      do {
        _ = try await apiService.fetchSubscriptions(forceRefresh: true)
      } catch is CancellationError {
        return
      } catch {
        // 单个 task 随后仍可各自刷新；这里只负责预热共享订阅快照。
      }
    }
    guard !Task.isCancelled, apiService.isSessionUnchanged(from: snapshot) else { return }

    for task in tasks {
      guard !Task.isCancelled, apiService.isSessionUnchanged(from: snapshot) else { return }
      await task.refreshSubscriptionStatus(forceRefreshSeasonSnapshot: false)
    }
  }

  // MARK: - 临时候选与释放

  private func replaceCandidate(
    with key: String, stackID: UUID = MediaPreloader.legacyNavigationOwner
  ) {
    if candidateKey == key {
      candidateStackID = stackID
      return
    }
    let previousKey = candidateKey
    candidateKey = navigationOwners[key] == nil ? key : nil
    candidateStackID = candidateKey == nil ? nil : stackID
    confirmedCandidateTarget = nil
    if let previousKey {
      releaseTask(
        forKey: previousKey,
        fallbackMedia: cache[previousKey]?.partialMedia,
        size: UIScreen.main.bounds.size
      )
    }
  }


  private func releaseAuxiliaryPreloads(
    ownedBy owner: UUID,
    size: CGSize,
    imageCache: ImageCache
  ) {
    let keys = auxiliaryPreloads.removeValue(forKey: owner) ?? []
    for key in keys {
      releaseTask(
        forKey: key,
        fallbackMedia: cache[key]?.partialMedia,
        size: size,
        imageCache: imageCache
      )
    }
  }

  private func releasePresentedHero(
    owner: UUID,
    size: CGSize,
    screenScale: CGFloat,
    imageCache: ImageCache
  ) {
    guard let key = presentedHeroKeyByOwner.removeValue(forKey: owner) else { return }
    let detail = presentedHeroDetailByOwner.removeValue(forKey: owner)
    presentedHeroOwners[key]?.remove(owner)
    guard presentedHeroOwners[key]?.isEmpty != false else { return }
    presentedHeroOwners.removeValue(forKey: key)
    guard let resolvedDetail = cache[key]?.fullDetail ?? detail else { return }
    removeBackgroundTargetHeroesFromMemory(
      for: resolvedDetail,
      size: size,
      screenScale: screenScale,
      imageCache: imageCache
    )
  }

  func removeBackgroundTargetHeroesFromMemory(
    for detail: MediaInfo,
    size: CGSize,
    screenScale: CGFloat = UIScreen.main.scale,
    imageCache: ImageCache = .default
  ) {
    guard let apiService else { return }
    let heroes = MediaDetailBackgroundImage.backgroundHeroURLs(from: detail, using: apiService)
    for url in heroes.urls {
      let cacheKey = apiService.imageSource(for: url).cacheKey
      MediaDetailBackgroundImage.removeHeroFromMemory(
        for: url,
        size: size,
        usingPosterAsBackdrop: heroes.isPoster,
        screenScale: screenScale,
        cacheKey: cacheKey,
        cache: imageCache
      )
      if !heroes.isPoster {
        MediaDetailBackgroundImage.removePosterFallbackBackgroundFromMemory(
          for: url,
          size: size,
          screenScale: screenScale,
          cacheKey: cacheKey,
          cache: imageCache
        )
      }
    }
  }

  private func releaseTask(
    forKey key: String,
    fallbackMedia: MediaInfo?,
    size: CGSize,
    imageCache: ImageCache = .default
  ) {
    guard !isTaskRetained(key) else { return }
    let task = cache.removeValue(forKey: key)
    // 页面移除后转场里还会渲染：先冻结按钮的等待态，再让取消去落定查询状态。
    task?.freezeDirectSubscriptionStatusPendingForRemoval()
    let detail = task?.fullDetail ?? fallbackMedia ?? task?.partialMedia
    task?.cancel()

    guard let detail else { return }
    removeBackgroundTargetHeroesFromMemory(for: detail, size: size, imageCache: imageCache)
  }

  private func isTaskRetained(_ key: String) -> Bool {
    candidateKey == key
      || navigationOwners[key] != nil
      || auxiliaryPreloads.values.contains { $0.contains(key) }
  }
}
