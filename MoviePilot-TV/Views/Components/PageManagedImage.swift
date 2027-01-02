import Kingfisher
import SwiftUI
import UIKit

enum CardImageRetention: String {
  case transient
  case episodeShelf
  case shared
}

extension EnvironmentValues {
  @Entry var cardImageRetention: CardImageRetention = .transient
}

/// 卡片共用的可释放图片 surface。
///
/// `PageImageLifecycle` 会直接调用底层 UIImageView 清图，因此被 NavigationStack 隐藏的页面
/// 不需要先重新求值 SwiftUI body，也能同步释放解码图片和渲染层。
struct PageManagedImage: View {
  @Environment(\.pageImageLifecycle) private var pageImageLifecycle
  @Environment(\.gridImageDemandContext) private var gridImageDemandContext
  @Environment(\.cardImageRetention) private var cardImageRetention
  @State private var demandLease = PageImageDemandLease()

  let url: URL?
  let processor: any ImageProcessor
  let isEnabled: Bool
  var role: PageImageRole = .content
  let participatesInPageLifecycle: Bool
  /// 主图还没到时，只用当前卡片指定、已在内存里的备用图垫底。
  var cachedFallbackURL: URL? = nil
  var cachedFallbackProcessor: (any ImageProcessor)? = nil
  /// 普通卡片按所在横排的策略复用。大图和播放器显式指定各自的缓存策略。
  var skipsMemoryCache: Bool? = nil
  var scaleFactor: CGFloat? = nil
  var loadsDiskFileSynchronously = false
  var fadeDuration: TimeInterval = 0.25
  /// 按比例完整显示（留空的地方透明）；默认按比例填满、裁掉多出的部分。
  var fitsWholeImage = false
  /// 动图是否播放，需要搭配 `AnimatedImageProcessor`。关掉时停在当前这一帧。
  var playsAnimation = false
  var onSuccess: (() -> Void)?
  var onFailure: (() -> Void)?

  var body: some View {
    PageManagedImageSurface(
      url: url,
      processor: processor,
      isEnabled: isEnabled,
      role: role,
      participatesInPageLifecycle: participatesInPageLifecycle,
      fallback: role == .content ? cachedFallbackURL.flatMap {
        let fallbackProcessor = cachedFallbackProcessor ?? processor
        guard $0 != url || fallbackProcessor.identifier != processor.identifier else { return nil }
        return CardImageFallback(url: $0, processor: fallbackProcessor)
      } : nil,
      retention: skipsMemoryCache.map { $0 ? .transient : .shared } ?? cardImageRetention,
      scaleFactor: scaleFactor,
      loadsDiskFileSynchronously: loadsDiskFileSynchronously,
      fadeDuration: fadeDuration,
      fitsWholeImage: fitsWholeImage,
      playsAnimation: playsAnimation,
      onSuccess: onSuccess,
      onFailure: onFailure,
      lifecycle: pageImageLifecycle,
      gridImageDemandContext: gridImageDemandContext,
      demandLease: demandLease
    )
  }
}

struct CardImageFallback: Equatable {
  let url: URL
  let processor: any ImageProcessor

  static func == (lhs: Self, rhs: Self) -> Bool {
    lhs.url == rhs.url && lhs.processor.identifier == rhs.processor.identifier
  }
}

private struct PageManagedImageSurface: UIViewRepresentable {
  typealias UIViewType = UIView
  @EnvironmentObject private var apiService: APIService

  let url: URL?
  let processor: any ImageProcessor
  let isEnabled: Bool
  let role: PageImageRole
  let participatesInPageLifecycle: Bool
  let fallback: CardImageFallback?
  let retention: CardImageRetention
  let scaleFactor: CGFloat?
  let loadsDiskFileSynchronously: Bool
  let fadeDuration: TimeInterval
  let fitsWholeImage: Bool
  let playsAnimation: Bool
  let onSuccess: (() -> Void)?
  let onFailure: (() -> Void)?
  let lifecycle: PageImageLifecycle?
  let gridImageDemandContext: GridImageDemandContext?
  let demandLease: PageImageDemandLease

  func makeUIView(context _: UIViewRepresentableContext<PageManagedImageSurface>) -> UIView {
    let imageView = PageManagedImageView(apiService: apiService)
    imageView.contentMode = .scaleAspectFill
    imageView.clipsToBounds = true
    return imageView
  }

  func updateUIView(
    _ uiView: UIView,
    context _: UIViewRepresentableContext<PageManagedImageSurface>
  ) {
    guard let imageView = uiView as? PageManagedImageView else { return }
    imageView.contentMode = fitsWholeImage ? .scaleAspectFit : .scaleAspectFill
    imageView.playsAnimation = playsAnimation
    imageView.configure(
      url: url,
      processor: processor,
      isEnabled: isEnabled,
      role: role,
      participatesInPageLifecycle: participatesInPageLifecycle,
      fallback: fallback,
      retention: retention,
      loadsDiskFileSynchronously: loadsDiskFileSynchronously,
      fadeDuration: fadeDuration,
      scaleFactor: scaleFactor,
      onSuccess: onSuccess,
      onFailure: onFailure,
      lifecycle: lifecycle,
      gridImageDemandContext: gridImageDemandContext,
      demandLease: demandLease
    )
  }

  /// 图片只填满调用方给的框，不按图片自身尺寸撑大布局：比例和卡片不同的图（如 4:3 的章节截图）
  /// 否则会把所在的 ZStack 撑高，压在图片上的角标被挤出卡片。
  func sizeThatFits(
    _ proposal: ProposedViewSize,
    uiView _: UIView,
    context _: UIViewRepresentableContext<PageManagedImageSurface>
  ) -> CGSize? {
    guard let width = proposal.width, let height = proposal.height,
      width.isFinite, height.isFinite
    else { return nil }
    return CGSize(width: width, height: height)
  }

  static func dismantleUIView(_ uiView: UIView, coordinator _: Void) {
    (uiView as? PageManagedImageView)?.detach()
  }
}

/// 逻辑图片需求的稳定身份。它属于 SwiftUI 图片节点，而不属于可能被 Lazy 容器销毁的 UIView。
/// 因此页面被导航隐藏后仍能保留预热清单，数据项真正删除时又会随节点销毁而撤销需求。
@MainActor
final class PageImageDemandLease {
  let id = UUID()

  private weak var slot: PageImageSlot?

  func bind(to newSlot: PageImageSlot?, isEnabled: Bool) {
    if slot !== newSlot {
      slot?.removeDemand(id: id)
      slot = newSlot
    }
    newSlot?.setDemand(id: id, isEnabled: isEnabled)
  }

  func cancel() {
    slot?.removeDemand(id: id)
    slot = nil
  }

  // 显式非隔离析构。tvOS 18 的隔离析构回部署会在 TaskLocal 里释放未分配指针。
  nonisolated deinit {
    MainActor.assumeIsolated {
      slot?.removeDemand(id: id)
    }
  }
}

@MainActor
final class PageImageSlot: PageImageResource, GridImageDemandResource {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  let key: String

  private weak var service: APIService?
  struct SourceIdentity: Equatable {
    let configuration: String
    let cacheKey: String

    @MainActor
    init(url: URL, apiService: APIService) {
      configuration = apiService.imageConfigurationIdentity
      cacheKey = apiService.imageSource(for: url).cacheKey
    }
  }

  let sourceIdentity: SourceIdentity
  private let url: URL
  private let processor: any ImageProcessor
  let role: PageImageRole
  private let retention: CardImageRetention
  private let loadsDiskFileSynchronously: Bool
  private let fadeDuration: TimeInterval
  private let scaleFactor: CGFloat?
  private let performsImageRetrieval: Bool
  private weak var lifecycle: PageImageLifecycle?
  private weak var gridImageController: GridImageLifecycleController?
  private var gridImageListIdentity: GridListIdentity?
  private var gridImageItemIndex: Int?
  private var requiresGridImagePermission = false
  private var surfaces: [ObjectIdentifier: WeakPageManagedImageView] = [:]
  private var surfaceDemandIDs: [ObjectIdentifier: UUID] = [:]
  private var demands: [UUID: Bool] = [:]
  private var pageImageAllowed = true
  private(set) var decodedImage: UIImage?
  private var downloadTask: DownloadTask?
  private var isRetrieving = false
  private var generation: UInt = 0
  private var didFail = false
  private(set) var retrievalStartCount = 0

  init(
    key: String,
    url: URL,
    processor: any ImageProcessor,
    role: PageImageRole,
    retention: CardImageRetention,
    loadsDiskFileSynchronously: Bool,
    fadeDuration: TimeInterval,
    scaleFactor: CGFloat? = nil,
    performsImageRetrieval: Bool = true,
    lifecycle: PageImageLifecycle? = nil,
    apiService: APIService
  ) {
    self.key = key
    self.service = apiService
    self.sourceIdentity = SourceIdentity(url: url, apiService: apiService)
    self.url = url
    self.processor = processor
    self.role = role
    self.retention = retention
    self.loadsDiskFileSynchronously = loadsDiskFileSynchronously
    self.fadeDuration = fadeDuration
    self.scaleFactor = scaleFactor
    self.performsImageRetrieval = performsImageRetrieval
    self.lifecycle = lifecycle
  }

  var hasLoadedPageImage: Bool {
    decodedImage != nil
  }

  func attach(_ surface: PageManagedImageView, demandID: UUID) {
    let id = ObjectIdentifier(surface)
    surfaces[id] = WeakPageManagedImageView(surface)
    surfaceDemandIDs[id] = demandID
    if demands[demandID] == true, pageAllowsImage {
      if let decodedImage {
        surface.install(decodedImage, fadeDuration: 0)
        scheduleNotifySuccess(on: surface, generation: generation)
      } else if didFail {
        scheduleNotifyFailure(on: surface, generation: generation)
      }
    } else {
      surface.clearRenderedImage()
    }
    updateLoading()
  }

  func setDemand(id: UUID, isEnabled: Bool) {
    let wasEnabled = demands[id] == true
    demands[id] = isEnabled
    if isEnabled {
      if !wasEnabled {
        if didFail {
          didFail = false
        }
        restoreDecodedImage(for: id)
      }
    } else {
      clearSurfaces(for: id)
    }
    updateLoading()
  }

  func removeDemand(id: UUID) {
    demands.removeValue(forKey: id)
    clearSurfaces(for: id)
    updateLoading()
    discardIfUnused()
  }

  func detach(_ surface: PageManagedImageView) {
    let id = ObjectIdentifier(surface)
    surfaces.removeValue(forKey: id)
    surfaceDemandIDs.removeValue(forKey: id)
    surface.clearRenderedImage()
    updateLoading()
    discardIfUnused()
  }

  func setPageImageAllowed(_ isAllowed: Bool) {
    pageImageAllowed = isAllowed
    updateLoading()
  }

  func setGridImageDemandContext(_ context: GridImageDemandContext?) {
    if let context,
      gridImageController === context.controller,
      gridImageListIdentity == context.listIdentity,
      gridImageItemIndex == context.itemIndex
    {
      return
    }
    if context == nil, !requiresGridImagePermission {
      return
    }

    gridImageController?.unregister(self)
    gridImageController = context?.controller
    gridImageListIdentity = context?.listIdentity
    gridImageItemIndex = context?.itemIndex
    requiresGridImagePermission = context != nil

    if let context {
      if let itemIDs = context.itemIDs {
        context.controller.reconcileEventSnapshot(
          listIdentity: context.listIdentity,
          itemIDs: itemIDs
        )
      }
      context.controller.register(
        self,
        listIdentity: context.listIdentity,
        itemIndex: context.itemIndex
      )
    } else {
      updateLoading()
    }
  }

  func gridImageDemandPermissionDidChange() {
    updateLoading()
  }

  private var isRequested: Bool {
    demands.values.contains(true)
  }

  private var cachesGridImageInMemory: Bool {
    gridImageController?.usesFocusWindow == false
  }

  private var episodeShelfPage: PageImageLifecycle? {
    guard retention == .episodeShelf, role == .content, let service, service.isValid,
      !service.isLocalMediaArtwork(url) else { return nil }
    return lifecycle
  }

  private var shouldLoadImage: Bool {
    guard isRequested, pageAllowsImage else { return false }
    // 海报墙的视图回收后，解码图由有容量限制的缓存持有。
    return !cachesGridImageInMemory || !liveDemandingSurfaces.isEmpty
  }

  private var pageAllowsImage: Bool {
    guard pageImageAllowed else { return false }
    guard requiresGridImagePermission else { return true }
    guard let gridImageController, let gridImageListIdentity, let gridImageItemIndex else {
      return false
    }
    return gridImageController.allowsImages(
      listIdentity: gridImageListIdentity,
      itemIndex: gridImageItemIndex
    )
  }

  private func updateLoading() {
    removeDeadSurfaces()
    let shouldLoad = shouldLoadImage
    if !shouldLoad {
      releaseDecodedImage()
    }
    if role.isDetailBackdrop, decodedImage == nil {
      renderBackdropPreview()
    }
    // 先给主图同步命中的机会。共享同一主图的卡片可能有不同的备用图。
    defer {
      if shouldLoad, role == .content, decodedImage == nil {
        for surface in liveDemandingSurfaces { surface.showCachedFallback() }
      }
    }
    guard shouldLoad, decodedImage == nil, !isRetrieving, !didFail else { return }

    if let image = episodeShelfPage?.episodeShelfImage(for: key) {
      acceptRetrievedImage(image, cached: true)
      return
    }
    generation &+= 1
    let requestGeneration = generation
    isRetrieving = true
    retrievalStartCount += 1
    // 单元测试只验证 slot 状态机，不应因此发起外部图片请求。
    guard performsImageRetrieval else { return }
    guard let service, service.isValid else { isRetrieving = false; return }
    var options = service.imageOptions(for: url)
    options.append(.processor(processor))
    if let serializer = processor as? any CacheSerializer {
      // 等写进磁盘再显示：动图要从缓存文件里读。
      options += [.cacheSerializer(serializer), .waitForCache]
    }
    if let scaleFactor {
      options.append(.scaleFactor(scaleFactor))
    }
    if retention != .shared && !cachesGridImageInMemory {
      options += [TransientDecodedImage.skipMemoryCache, .memoryCacheAccessExtendingExpiration(.none)]
    }
    if loadsDiskFileSynchronously {
      options.append(.loadDiskFileSynchronously)
    }

    // 卡片命中内存时在本次 UIView 更新中装图。读盘和下载仍由 Kingfisher 在后台完成。
    options.append(.callbackQueue(role == .content ? .mainCurrentOrAsync : .mainAsync))
    downloadTask = KingfisherManager.shared.retrieveImage(
      with: service.imageSource(for: url),
      options: options
    ) { [weak self] result in
      MainActor.assumeIsolated {
        guard let self, requestGeneration == self.generation else { return }
        switch result {
        case .success(let value):
          self.episodeShelfPage?.rememberEpisodeShelfImage(value.image, for: self.key)
          self.acceptRetrievedImage(value.image, cached: value.cacheType.cached)
        case .failure:
          self.acceptRetrievalFailure()
        }
      }
    }
  }

  /// 接收一次有效解码结果。下载回调与状态机测试共用同一生产转换入口。
  func acceptRetrievedImage(_ image: UIImage, cached: Bool = false) {
    downloadTask = nil
    isRetrieving = false
    didFail = false
    guard shouldLoadImage else { return }
    decodedImage = image
    // 返回时垫着的模糊缩略图换成原图时淡入，不是突然一跳。
    let preview = role.isDetailBackdrop ? lifecycle?.backdropPreview(for: key) : nil
    // 每次解码都按这张图重做缩略图；上面已经拿到正在显示的旧缩略图，下面仍从它淡入新原图。
    prepareBackdropPreviewIfNeeded(from: image, refreshesSameKey: true)
    let cachedCard = role == .content && cached
    let imageFadeDuration: TimeInterval
    if role.isDetailBackdrop, let lifecycle {
      imageFadeDuration = MediaDetailBackgroundPresentation.backdropInstallFadeDuration(
        defaultFadeDuration: fadeDuration,
        presentation: lifecycle.detailBackdropPresentation
      )
    } else {
      imageFadeDuration = cachedCard ? 0 : fadeDuration
    }
    for surface in liveDemandingSurfaces {
      if let preview, surface.image === preview {
        surface.install(image, fadeDuration: Self.backdropPreviewCrossfadeDuration, replacesCurrentImage: true)
      } else {
        surface.install(image, fadeDuration: imageFadeDuration)
      }
      if cachedCard {
        scheduleNotifySuccess(on: surface, generation: generation)
      } else {
        surface.notifySuccess(for: key)
      }
    }
  }

  /// 读出动图的帧；静态图返回 nil。
  func loadAnimation() async -> AnimatedImageFrames? {
    guard let processor = processor as? AnimatedImageProcessor, let service else { return nil }
    return await processor.frames(cacheKey: service.imageSource(for: url).cacheKey, scale: scaleFactor ?? 1)
  }

  /// 接收一次失败结果。下载回调与状态机测试共用同一生产转换入口。
  func acceptRetrievalFailure() {
    downloadTask = nil
    isRetrieving = false
    guard shouldLoadImage else { return }
    didFail = true
    for surface in liveDemandingSurfaces {
      scheduleNotifyFailure(on: surface, generation: generation)
    }
  }

  /// 详情背景的缩略图：长边 320 像素并模糊过，放大到全屏也只是柔和的模糊背景，不会像马赛克。
  /// 返回详情页时先垫上，也直接用作第二页的模糊背景；模糊半径约合原图上 80 像素。
  private static let backdropPreviewCrossfadeDuration: TimeInterval = 0.25

  private func prepareBackdropPreviewIfNeeded(from image: UIImage, refreshesSameKey: Bool = false) {
    guard role.isDetailBackdrop else { return }
    lifecycle?.prepareBackdropPreview(for: key, role: role, refreshesSameKey: refreshesSameKey) {
      MediaDetailPlaceholderImage.thumbnail(from: image)
    }
  }

  private func renderBackdropPreview() {
    let preview = lifecycle?.keepsContentImages == true
      ? lifecycle?.backdropPreview(for: key) : nil
    for surface in liveDemandingSurfaces where surface.image !== preview {
      if let preview {
        surface.install(preview, fadeDuration: 0)
      } else {
        surface.clearRenderedImage()
      }
    }
  }

  private func releaseDecodedImage() {
    generation &+= 1
    downloadTask?.cancel()
    downloadTask = nil
    isRetrieving = false
    decodedImage = nil
    didFail = false
    for surface in liveSurfaces {
      surface.clearRenderedImage()
    }
  }

  private var liveSurfaces: [PageManagedImageView] {
    surfaces.values.compactMap(\.value)
  }

  private var liveDemandingSurfaces: [PageManagedImageView] {
    surfaces.compactMap { id, surface in
      guard let demandID = surfaceDemandIDs[id], demands[demandID] == true else { return nil }
      return surface.value
    }
  }

  private func clearSurfaces(for demandID: UUID) {
    for (surfaceID, surface) in surfaces where surfaceDemandIDs[surfaceID] == demandID {
      surface.value?.clearRenderedImage()
    }
  }

  private func restoreDecodedImage(for demandID: UUID) {
    guard pageAllowsImage, let decodedImage else { return }
    for (surfaceID, surface) in surfaces where surfaceDemandIDs[surfaceID] == demandID {
      guard let surface = surface.value else { continue }
      surface.install(decodedImage, fadeDuration: 0)
      scheduleNotifySuccess(on: surface, generation: generation)
    }
  }

  private func isSurfaceActivelyDemanding(_ surface: PageManagedImageView) -> Bool {
    let id = ObjectIdentifier(surface)
    guard pageAllowsImage, surfaces[id]?.value === surface,
      let demandID = surfaceDemandIDs[id], demands[demandID] == true
    else { return false }
    return true
  }

  /// 复装已解码或已失败状态时延后到下一轮主线程回调，避免在 SwiftUI `updateUIView` 期间同步改状态。
  private func scheduleNotifySuccess(on surface: PageManagedImageView, generation expectedGeneration: UInt) {
    let key = self.key
    Task { @MainActor [weak self, weak surface] in
      guard let self, let surface, self.generation == expectedGeneration,
        self.decodedImage != nil, self.isSurfaceActivelyDemanding(surface)
      else { return }
      surface.notifySuccess(for: key)
    }
  }

  private func scheduleNotifyFailure(on surface: PageManagedImageView, generation expectedGeneration: UInt) {
    let key = self.key
    Task { @MainActor [weak self, weak surface] in
      guard let self, let surface, self.generation == expectedGeneration,
        self.didFail, self.isSurfaceActivelyDemanding(surface)
      else { return }
      surface.notifyFailure(for: key)
    }
  }

  private func removeDeadSurfaces() {
    let deadIDs = surfaces.compactMap { id, surface in
      surface.value == nil ? id : nil
    }
    for id in deadIDs {
      surfaces.removeValue(forKey: id)
      surfaceDemandIDs.removeValue(forKey: id)
    }
  }

  private func discardIfUnused() {
    guard surfaces.isEmpty, demands.isEmpty else { return }
    gridImageController?.unregister(self)
    gridImageController = nil
    lifecycle?.discardRetainedImageResource(for: key, matching: self)
  }
}

private final class WeakPageManagedImageView {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  weak var value: PageManagedImageView?

  init(_ value: PageManagedImageView) {
    self.value = value
  }
}

@MainActor
final class PageManagedImageView: UIImageView {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  private let apiService: APIService

  init(apiService: APIService) {
    self.apiService = apiService
    super.init(frame: .zero)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError() }

  private weak var lifecycle: PageImageLifecycle?
  private var slot: PageImageSlot?
  private weak var demandLease: PageImageDemandLease?
  private var fallback: CardImageFallback?
  private var successHandler: (() -> Void)?
  private var failureHandler: (() -> Void)?
  private(set) var lastInstallFadeDuration: TimeInterval?

  /// 关掉时停在当前这一帧，再打开时接着播。
  var playsAnimation = false {
    didSet { if playsAnimation != oldValue { updatePlayback() } }
  }
  /// 图片已经完整显示出来（淡入结束），可以开始换帧。
  private var isImageSettled = false
  private var frameIndex = 0
  private var playback: Task<Void, Never>?

  func configure(
    url: URL?,
    processor: any ImageProcessor,
    isEnabled: Bool,
    role: PageImageRole,
    participatesInPageLifecycle: Bool,
    fallback: CardImageFallback? = nil,
    retention: CardImageRetention,
    loadsDiskFileSynchronously: Bool,
    fadeDuration: TimeInterval,
    scaleFactor: CGFloat? = nil,
    onSuccess: (() -> Void)?,
    onFailure: (() -> Void)?,
    lifecycle: PageImageLifecycle?,
    gridImageDemandContext: GridImageDemandContext?,
    demandLease: PageImageDemandLease
  ) {
    successHandler = onSuccess
    failureHandler = onFailure
    let fallback = role == .content ? fallback : nil
    if self.fallback != fallback {
      if self.fallback != nil, slot?.decodedImage == nil { clearRenderedImage() }
      self.fallback = fallback
    }
    let managedLifecycle = participatesInPageLifecycle ? lifecycle : nil
    let managedGridContext = participatesInPageLifecycle ? gridImageDemandContext : nil
    guard let url else {
      replaceSlot(
        with: nil,
        lifecycle: managedLifecycle,
        demandLease: demandLease,
        isEnabled: false
      )
      return
    }

    let key = Self.slotKey(
      url: url, processor: processor, role: role, gridImageDemandContext: managedGridContext,
      loadsDiskFileSynchronously: loadsDiskFileSynchronously, retention: retention,
      fadeDuration: fadeDuration, scaleFactor: scaleFactor, apiService: apiService
    )

    if slot?.key == key, self.lifecycle === managedLifecycle, self.demandLease === demandLease {
      slot?.setGridImageDemandContext(managedGridContext)
      demandLease.bind(to: slot, isEnabled: isEnabled)
      return
    }

    let newSlot: PageImageSlot
    if let managedLifecycle {
      newSlot = managedLifecycle.retainedImageResource(for: key) {
        PageImageSlot(
          key: key,
          url: url,
          processor: processor,
          role: role,
          retention: retention,
          loadsDiskFileSynchronously: loadsDiskFileSynchronously,
          fadeDuration: fadeDuration,
          scaleFactor: scaleFactor,
          lifecycle: managedLifecycle, apiService: apiService
        )
      }
    } else {
      newSlot = PageImageSlot(
        key: key,
        url: url,
        processor: processor,
        role: role,
        retention: retention,
        loadsDiskFileSynchronously: loadsDiskFileSynchronously,
        fadeDuration: fadeDuration,
        scaleFactor: scaleFactor, apiService: apiService
      )
    }
    newSlot.setGridImageDemandContext(managedGridContext)
    replaceSlot(
      with: newSlot,
      lifecycle: managedLifecycle,
      demandLease: demandLease,
      isEnabled: isEnabled
    )
  }

  /// 图片 slot 的身份：图片配置、来源、处理方式和显示参数都相同才是同一张图。
  /// 详情页第二页按它取当前背景的缩略图，图片配置刷新或换了背景后不会用到旧图。
  static func slotKey(
    url: URL,
    processor: any ImageProcessor,
    role: PageImageRole,
    gridImageDemandContext: GridImageDemandContext? = nil,
    loadsDiskFileSynchronously: Bool = false,
    retention: CardImageRetention,
    fadeDuration: TimeInterval,
    scaleFactor: CGFloat?, apiService: APIService
  ) -> String {
    let source = PageImageSlot.SourceIdentity(url: url, apiService: apiService)
    let gridKey = gridImageDemandContext.map {
      "grid:\($0.listIdentity.id.uuidString):\($0.listIdentity.generation):\($0.itemID):\($0.itemIndex)"
    } ?? "grid:none"
    let scaleKey = scaleFactor.map { "\($0)" } ?? "default"
    return "\(source.configuration)|\(source.cacheKey)|\(processor.identifier)|\(role.rawValue)|\(gridKey)|disk:\(loadsDiskFileSynchronously)|retention:\(retention.rawValue)|fade:\(fadeDuration)|scale:\(scaleKey)"
  }

  func detach() {
    slot?.detach(self)
    slot = nil
    lifecycle = nil
    demandLease = nil
    fallback = nil
    successHandler = nil
    failureHandler = nil
    clearRenderedImage()
  }

  /// `replacesCurrentImage` 为 true 时，已有画面也淡入替换（缩略图换原图）；否则只有空白时才淡入。
  fileprivate func install(_ image: UIImage, fadeDuration: TimeInterval, replacesCurrentImage: Bool = false) {
    layer.removeAllAnimations()
    lastInstallFadeDuration = fadeDuration
    isImageSettled = false
    frameIndex = 0
    updatePlayback()
    guard fadeDuration > 0, self.image == nil || replacesCurrentImage else {
      self.image = image
      isImageSettled = true
      updatePlayback()
      return
    }
    UIView.transition(
      with: self,
      duration: fadeDuration,
      options: .transitionCrossDissolve,
      animations: { self.image = image },
      completion: { [weak self] _ in
        // 淡入时换帧看不到，淡入完再播，免得一下跳过好几帧。
        guard let self, self.image === image else { return }
        self.isImageSettled = true
        self.updatePlayback()
      }
    )
  }

  /// 备用图不完成主图请求，不触发成功回调，也不启动主图的动图播放。
  fileprivate func showCachedFallback() {
    guard image == nil, let fallback, apiService.isValid, !apiService.isLocalMediaArtwork(fallback.url),
      let cached = KingfisherManager.shared.cache.retrieveImageInMemoryCache(
        forKey: apiService.imageSource(for: fallback.url).cacheKey,
        options: [.processor(fallback.processor), .memoryCacheAccessExtendingExpiration(.none)])
    else { return }
    lastInstallFadeDuration = 0
    image = cached
  }

  fileprivate func clearRenderedImage() {
    layer.removeAllAnimations()
    lastInstallFadeDuration = nil
    isImageSettled = false
    updatePlayback()
    image = nil
    layer.contents = nil
  }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    updatePlayback()
  }

  /// 每次播放现读动图，停下就释放。封面要一直动，不看文件里写的循环次数。
  private func updatePlayback() {
    playback?.cancel()
    playback = nil
    guard playsAnimation, isImageSettled, window != nil, let slot else { return }
    playback = Task { [weak self, weak slot, frameIndex] in
      guard let animation = await slot?.loadAnimation() else { return }
      var index = frameIndex % animation.delays.count
      while !Task.isCancelled {
        let due = ContinuousClock.now + .seconds(animation.delays[index])
        index = (index + 1) % animation.delays.count
        // 趁上一帧还在显示先解好下一帧；解不出来就停在当前画面。
        guard let frame = await animation.frame(at: index) else { return }
        try? await Task.sleep(until: due, clock: .continuous)
        guard !Task.isCancelled, let self else { return }
        self.image = frame
        self.frameIndex = index
      }
    }
  }

  fileprivate func notifySuccess(for key: String) {
    guard slot?.key == key else { return }
    successHandler?()
  }

  fileprivate func notifyFailure(for key: String) {
    guard slot?.key == key else { return }
    failureHandler?()
  }

  private func replaceSlot(
    with newSlot: PageImageSlot?,
    lifecycle newLifecycle: PageImageLifecycle?,
    demandLease newDemandLease: PageImageDemandLease,
    isEnabled: Bool
  ) {
    if demandLease !== newDemandLease {
      demandLease?.cancel()
    }
    slot?.detach(self)
    lifecycle = newLifecycle
    slot = newSlot
    demandLease = newDemandLease
    newDemandLease.bind(to: newSlot, isEnabled: isEnabled)
    newSlot?.attach(self, demandID: newDemandLease.id)
    if newSlot == nil {
      clearRenderedImage()
    }
  }
}
