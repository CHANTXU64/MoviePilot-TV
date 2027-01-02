import Combine
import Kingfisher
import SwiftUI

extension APIService {
  var navigationResets: AnyPublisher<Notification, Never> {
    NotificationCenter.default.publisher(for: .imageNavigationPresentationWillReset, object: self)
      .filter { [weak self] _ in self?.isValid == true }
      .eraseToAnyPublisher()
  }
}

extension Notification.Name {
  static let imageNavigationPresentationWillReset = Notification.Name(
    "imageNavigationPresentationWillReset"
  )
}

enum PageImagePhase: Equatable {
  case active
  case adjacent
  case released
}

enum PageImageRole: String {
  case content
  case activePage
  case detailBackdrop

  var isDetailBackdrop: Bool {
    self == .detailBackdrop
  }
}

/// 返回详情页时，父页的全屏背景是否等子页背景释放后再加载。
///
/// 内存优化开启时等：两张全屏大图不同时在内存里，等待期间先垫父页的模糊缩略图。
/// 关闭时不等：按下返回就开始加载，缩略图只是一闪；代价是转场那一两秒里两张大图同时在内存。
/// 由 `ContentView` 跟随内存优化设置更新；默认等，与开启优化时一致。
@MainActor
enum DetailBackdropReturnPolicy {
  static var waitsForRemovedPageBackdrop = true
}

/// 页面图片的实际渲染资源。生命周期直接驱动 surface，不依赖隐藏的 SwiftUI 页面重算 body。
@MainActor
protocol PageImageResource: AnyObject {
  var role: PageImageRole { get }
  var hasLoadedPageImage: Bool { get }
  func setPageImageAllowed(_ isAllowed: Bool)
}

/// NavigationStack 的图片展示状态；普通导航深度只改变 PageImagePhase，不改变该状态。
struct PageImageStackState: Equatable {
  let isInteractive: Bool
  let isForeground: Bool
  let releaseEpoch: UInt
}

@MainActor
protocol PageImageStackObserver: AnyObject {
  func pageImageStackStateDidChange(_ state: PageImageStackState)
}

private final class WeakPageImageStackObserver {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  weak var value: (any PageImageStackObserver)?

  init(_ value: any PageImageStackObserver) {
    self.value = value
  }
}

/// 一个可导航页面唯一的图片生命周期。页面只读取保留策略，不自行判断 Push 或 Pop。
@MainActor
final class PageImageLifecycle: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  let id: UUID

  @Published private(set) var phase: PageImagePhase
  @Published private(set) var isStackForeground = false
  @Published private(set) var retainsImagesForSceneReturn = false
  @Published private(set) var isRemoved = false
  @Published private(set) var stackReleaseEpoch: UInt = 0
  @Published private var isDetailBackdropVisible = false
  @Published private var isDetailBackdropBlocked = false
  private(set) var isStackInteractive = false
  /// 页面强持有图片 slot 的请求描述；UIView 可以销毁，slot 仍能在 adjacent 时预热。
  private var imageResources: [String: any PageImageResource] = [:]
  /// 切换编排时复用最近的季海报和剧照。只属于当前详情页，不跨页面保留。
  private var episodeShelfImages: NSCache<NSString, UIImage>?

  func episodeShelfImage(for key: String) -> UIImage? {
    episodeShelfImages?.object(forKey: key as NSString)
  }

  func rememberEpisodeShelfImage(_ image: UIImage, for key: String) {
    guard keepsActivePageImages, !isRemoved else { return }
    if episodeShelfImages == nil {
      let cache = NSCache<NSString, UIImage>()
      // 两组各约 11 张季卡和 9 张剧照，每张解码后约 0.38 MiB。
      cache.totalCostLimit = 16 * 1024 * 1024
      episodeShelfImages = cache
    }
    episodeShelfImages?.setObject(image, forKey: key as NSString, cost: image.cacheCost)
  }

  private var detailBackdropPreview: (key: String, role: PageImageRole, image: UIImage)? {
    didSet {
      if currentBackdropPreview?.key != detailBackdropPreview?.key
        || currentBackdropPreview?.image !== detailBackdropPreview?.image
      {
        currentBackdropPreview = detailBackdropPreview.map { BackdropPreview(key: $0.key, image: $0.image) }
      }
    }
  }
  /// 这一页背景的模糊缩略图和它所属图片 slot 的 key：返回时先垫上，也用作第二页的模糊背景。
  /// 使用方要按当前背景的 key 核对，图片配置刷新或换了背景后旧缩略图不能再用。
  @Published private(set) var currentBackdropPreview: BackdropPreview?

  struct BackdropPreview {
    let key: String
    let image: UIImage
  }

  /// 首屏占位随导航条目存活，详情目标和预载任务可以独立替换。
  @Published private(set) var detailPlaceholder: UIImage?
  @Published private(set) var detailBackdropPresentation: MediaDetailBackdropPresentation = .initial
  private weak var detailImageService: APIService?
  private var backgroundRequest: MediaDetailBackgroundRequest?
  private var entryPosterConfiguration: String?
  private var entryPosterSources: [MediaDetailEntryPosterSource] = []
  private var entryPosterURLs: [URL] = []
  private var requestedPosterURLs: [URL] = []
  private var preparedEntryPoster: UIImage?
  /// 确认没有大图后允许显示入口海报。入口失败时再尝试这些详情海报地址。
  private var finalPosterFallbackURLs: [URL]?
  private var detailPosterTask: Task<Void, Never>?

  fileprivate func prepareDetailPoster(
    sources: [MediaDetailEntryPosterSource],
    urls: [URL], cardPoster: UIImage?, apiService: APIService, startsMediaLoad: Bool
  ) {
    detailImageService = apiService
    entryPosterConfiguration = apiService.imageConfigurationIdentity
    entryPosterSources = sources
    entryPosterURLs = urls
    if let cardPoster {
      detailPlaceholder = cardPoster
      return
    }
    if startsMediaLoad,
      let cached = MediaDetailPlaceholderImage.cachedImage(for: urls, apiService: apiService)
    {
      detailPlaceholder = cached
      return
    }
    if let local = MediaDetailPlaceholderImage.localThumbnail(for: urls) {
      detailPlaceholder = local
      return
    }
    if startsMediaLoad {
      loadDetailPoster(urls: entryPosterURLs)
    }
  }

  /// 按最新图片配置重算入口海报候选；只有地址确实变化时才失效旧请求与已备好的旧图，
  /// 地址不变时继续复用在途请求。
  @discardableResult
  private func refreshEntryPosterSources(for configuration: String) -> Bool {
    guard entryPosterConfiguration != configuration else { return false }
    entryPosterConfiguration = configuration
    guard let detailImageService else { return false }
    let refreshedEntryURLs = MediaDetailPlaceholderImage.resolveURLs(
      from: entryPosterSources, using: detailImageService)
    guard refreshedEntryURLs != entryPosterURLs else { return false }
    entryPosterURLs = refreshedEntryURLs
    resetDetailPosterLoad()
    return true
  }

  fileprivate func startEntryPosterLoad() {
    guard !isRemoved else { return }
    if let detailImageService {
      refreshEntryPosterSources(for: detailImageService.imageConfigurationIdentity)
    }
    guard detailBackdropPresentation == .initial, detailPlaceholder == nil,
      finalPosterFallbackURLs == nil,
      detailPosterTask == nil, preparedEntryPoster == nil,
      requestedPosterURLs != entryPosterURLs
    else { return }
    if let detailImageService,
      let cached = MediaDetailPlaceholderImage.cachedImage(
        for: entryPosterURLs, apiService: detailImageService)
    {
      detailPlaceholder = cached
      return
    }
    loadDetailPoster(urls: entryPosterURLs)
  }

  func updateDetailBackground(_ request: MediaDetailBackgroundRequest) {
    guard !isRemoved else { return }
    let previousBackdrop = backgroundRequest?.backdrop
    backgroundRequest = request

    // 设置可能在导航入栈后、详情首次提交背景状态前就已经刷新；
    // 与延后启动共用同一套重算与失效逻辑，避免两处状态脱节。
    let entryURLsChanged = refreshEntryPosterSources(for: request.backdrop.configuration)

    if !entryURLsChanged, let previousBackdrop, previousBackdrop != request.backdrop,
      finalPosterFallbackURLs != nil, !request.revealsPosterWithoutBackdrop
    {
      // 新配置或新详情带来了大图候选，但入口地址本身不变：只撤回旧详情回退，
      // 保留仍在读或已备好的入口海报，等新大图真正失败时再显示。
      if requestedPosterURLs != entryPosterURLs {
        detailPosterTask?.cancel()
        detailPosterTask = nil
        requestedPosterURLs = entryPosterURLs
      }
      finalPosterFallbackURLs = nil
    }

    if let previousBackdrop, previousBackdrop != request.backdrop {
      // 从第二页返回时继续等当前大图。新请求的结果决定何时结束等待。
      if detailBackdropPresentation == .displayed
        || (detailBackdropPresentation == .restoring && request.backdrop.url == nil)
      {
        detailBackdropPresentation = .initial
      }
    }
    if request.revealsPosterWithoutBackdrop || finalPosterFallbackURLs != nil {
      revealFinalDetailPoster(urls: request.posterURLs)
    } else if entryURLsChanged, request.allowsRequests {
      // 入口候选地址随配置更新后，若仍处于首屏等待且允许发起请求，立即按新地址查缓存并开始预读。
      startEntryPosterLoad()
    }
  }

  func detailBackdropDidFail(for backdrop: MediaDetailBackgroundRequest.BackdropIdentity) {
    guard backdrop.url != nil, let backgroundRequest, backgroundRequest.backdrop == backdrop else { return }
    revealFinalDetailPoster(urls: backgroundRequest.posterURLs)
  }

  /// 最终没有大图时，底色可以升级成一张海报。已有的首屏占位保持原样。
  private func revealFinalDetailPoster(urls: [URL]) {
    guard !isRemoved else { return }
    if detailBackdropPresentation != .initial {
      detailBackdropPresentation = .initial
    }
    guard detailPlaceholder == nil else { return }
    let fallbackURLs = urls.filter { !entryPosterURLs.contains($0) }
    guard finalPosterFallbackURLs != fallbackURLs else { return }
    if finalPosterFallbackURLs != nil, requestedPosterURLs != entryPosterURLs {
      // 详情地址换了。已经尝试完的入口海报无需重试，过期的详情请求也不再显示。
      detailPosterTask?.cancel()
      detailPosterTask = nil
      requestedPosterURLs = entryPosterURLs
    }
    finalPosterFallbackURLs = fallbackURLs
    if let preparedEntryPoster {
      detailPlaceholder = preparedEntryPoster
    } else if detailPosterTask == nil {
      // 入口已读完但失败时直接尝试详情海报。入口仍在读时，等结果回来再决定是否回退。
      loadDetailPoster(urls: requestedPosterURLs.isEmpty && !entryPosterURLs.isEmpty
        ? entryPosterURLs : fallbackURLs)
    }
    preparedEntryPoster = nil
  }

  private func loadDetailPoster(urls: [URL]) {
    guard !isRemoved, detailBackdropPresentation == .initial, detailPosterTask == nil,
      !urls.isEmpty, requestedPosterURLs != urls, let detailImageService
    else { return }
    requestedPosterURLs = urls
    let session = detailImageService.sessionSnapshot()
    detailPosterTask = Task { [weak self] in
      let image = await MediaDetailPlaceholderImage.load(
        urls: urls, apiService: detailImageService, session: session)
      guard !Task.isCancelled, let self, !self.isRemoved else { return }
      self.detailPosterTask = nil
      guard detailImageService.isSessionUnchanged(from: session) else { return }
      if let fallbackURLs = self.finalPosterFallbackURLs {
        if let image {
          self.detailPlaceholder = image
        } else if urls == self.entryPosterURLs {
          self.loadDetailPoster(urls: fallbackURLs)
        }
      } else {
        self.preparedEntryPoster = image
      }
    }
  }

  func detailBackdropDidDisplay(for backdrop: MediaDetailBackgroundRequest.BackdropIdentity) {
    guard !isRemoved, backdrop.url != nil, backgroundRequest?.backdrop == backdrop,
      detailBackdropPresentation != .displayed
    else { return }
    detailBackdropPresentation = .displayed
    resetDetailPosterLoad()
  }

  private func resetDetailPosterLoad() {
    detailPosterTask?.cancel()
    detailPosterTask = nil
    preparedEntryPoster = nil
    requestedPosterURLs = []
    finalPosterFallbackURLs = nil
  }

  private var stackObservers: [ObjectIdentifier: WeakPageImageStackObserver] = [:]

  init(id: UUID = UUID(), phase: PageImagePhase = .active) {
    self.id = id
    self.phase = phase
  }

  /// 海报墙和横向行在当前页、直接父页保留。
  var keepsContentImages: Bool {
    keepsStackImages && phase != .released
  }

  /// 人物头图和加载海报只在当前页保留。
  var keepsActivePageImages: Bool {
    keepsStackImages && phase == .active
  }

  var keepsDetailBackdrop: Bool {
    keepsActivePageImages && isDetailBackdropVisible && !isDetailBackdropBlocked
  }

  func setDetailBackdropVisible(_ isVisible: Bool) {
    guard !isRemoved, isDetailBackdropVisible != isVisible else { return }
    isDetailBackdropVisible = isVisible
    if !isVisible {
      detailBackdropPreview = nil
      if detailBackdropPresentation == .displayed {
        detailBackdropPresentation = .restoring
      }
    }
    for resource in imageResources.values where resource.role.isDetailBackdrop {
      updateImageResource(resource)
    }
  }

  func backdropPreview(for key: String) -> UIImage? {
    guard detailBackdropPreview?.key == key else { return nil }
    return detailBackdropPreview?.image
  }

  /// `refreshesSameKey`：同一张背景重新解码时也重做缩略图。同一地址的图片内容可能已经换了，
  /// 缩略图又是第二页的模糊背景，不能沿用旧的。
  func prepareBackdropPreview(
    for key: String, role: PageImageRole, refreshesSameKey: Bool = false, makePreview: () -> UIImage?
  ) {
    guard !isRemoved, isDetailBackdropVisible, refreshesSameKey || detailBackdropPreview?.key != key else { return }
    guard let image = makePreview() else { return }
    detailBackdropPreview = (key, role, image)
  }

  private var keepsStackImages: Bool {
    isStackForeground || retainsImagesForSceneReturn
  }

  /// 只读调试快照：当前仍强持有解码图的注册 surface 数量。
  var loadedImageResourceCount: Int {
    imageResources.values.reduce(into: 0) { count, resource in
      if resource.hasLoadedPageImage {
        count += 1
      }
    }
  }

  var retainedImageResourceCount: Int {
    imageResources.count
  }

  func register(_ resource: any PageImageResource) {
    imageResources["object:\(ObjectIdentifier(resource))"] = resource
    updateImageResource(resource)
  }

  func unregister(_ resource: any PageImageResource) {
    imageResources.removeValue(forKey: "object:\(ObjectIdentifier(resource))")
  }

  func registerStackObserver(_ observer: any PageImageStackObserver) {
    stackObservers[ObjectIdentifier(observer)] = WeakPageImageStackObserver(observer)
    observer.pageImageStackStateDidChange(stackState)
  }

  func unregisterStackObserver(_ observer: any PageImageStackObserver) {
    stackObservers.removeValue(forKey: ObjectIdentifier(observer))
  }

  func retainedImageResource<Resource: PageImageResource>(
    for key: String,
    create: () -> Resource
  ) -> Resource {
    if let resource = imageResources[key] as? Resource {
      return resource
    }
    let resource = create()
    imageResources[key] = resource
    updateImageResource(resource)
    return resource
  }

  /// 同一张卡片已有 Hero 缓存时直接复用，缺失时才用已解码图生成占位。
  fileprivate func detailPosterFromCard(for urls: [URL], apiService: APIService) -> UIImage? {
    for url in urls {
      let source = PageImageSlot.SourceIdentity(url: url, apiService: apiService)
      for case let slot as PageImageSlot in imageResources.values
      where slot.role == .content && slot.sourceIdentity == source {
        if let image = slot.decodedImage {
          return MediaDetailPlaceholderImage.cachedImage(for: [url], apiService: apiService)
            ?? MediaDetailPlaceholderImage.thumbnail(from: image)
        }
      }
    }
    return nil
  }

  func discardRetainedImageResource(
    for key: String,
    matching resource: any PageImageResource
  ) {
    guard let retained = imageResources[key], retained === resource else { return }
    imageResources.removeValue(forKey: key)
  }

  fileprivate func update(
    phase: PageImagePhase,
    isStackForeground: Bool,
    isStackInteractive: Bool,
    retainsImagesForSceneReturn: Bool,
    isDetailBackdropBlocked: Bool = false
  ) {
    let previousContentPermission = keepsContentImages
    let previousActivePermission = keepsActivePageImages
    let previousBackdropPermission = keepsDetailBackdrop
    let previousStackState = stackState
    let previouslyKeptStackImages = keepsStackImages
    if self.phase != phase {
      self.phase = phase
    }
    if self.isStackForeground != isStackForeground {
      self.isStackForeground = isStackForeground
    }
    self.isStackInteractive = isStackInteractive
    if self.retainsImagesForSceneReturn != retainsImagesForSceneReturn {
      self.retainsImagesForSceneReturn = retainsImagesForSceneReturn
    }
    if self.isDetailBackdropBlocked != isDetailBackdropBlocked {
      self.isDetailBackdropBlocked = isDetailBackdropBlocked
    }
    if previouslyKeptStackImages, !keepsStackImages {
      stackReleaseEpoch &+= 1
    }
    if !keepsActivePageImages { episodeShelfImages = nil }
    let newStackState = stackState
    if previousStackState != newStackState {
      notifyStackObservers(newStackState)
    }
    if previousContentPermission != keepsContentImages
      || previousActivePermission != keepsActivePageImages
      || previousBackdropPermission != keepsDetailBackdrop
    {
      for resource in imageResources.values {
        updateImageResource(resource)
      }
    }
  }

  /// removed 是终态；保留移除前的挂载状态，避免 tvOS Pop 转场中的源画面突然变空。
  fileprivate func markRemoved() {
    guard !isRemoved else { return }
    isRemoved = true
    episodeShelfImages = nil
    detailPosterTask?.cancel()
    detailPosterTask = nil
    preparedEntryPoster = nil
  }

  /// Pop 动画结束后的终态。即使 SwiftUI 继续持有旧 destination，也会同步清空其图片 surface。
  fileprivate func finishRemoval() {
    detailBackdropPreview = nil
    detailPlaceholder = nil
    update(
      phase: .released,
      isStackForeground: false,
      isStackInteractive: false,
      retainsImagesForSceneReturn: false
    )
    imageResources.removeAll()
  }

  private var stackState: PageImageStackState {
    PageImageStackState(
      isInteractive: isStackInteractive,
      isForeground: isStackForeground,
      releaseEpoch: stackReleaseEpoch
    )
  }

  private func updateImageResource(_ resource: any PageImageResource) {
    let isAllowed = switch resource.role {
    case .content: keepsContentImages
    case .activePage: keepsActivePageImages
    case .detailBackdrop: keepsDetailBackdrop
    }
    resource.setPageImageAllowed(isAllowed)
  }

  private func notifyStackObservers(_ state: PageImageStackState) {
    let deadIDs = stackObservers.compactMap { id, observer in
      observer.value == nil ? id : nil
    }
    for id in deadIDs {
      stackObservers.removeValue(forKey: id)
    }
    for observer in stackObservers.values {
      observer.value?.pageImageStackStateDidChange(state)
    }
  }
}

private struct PageImageLifecycleEnvironmentKey: EnvironmentKey {
  static let defaultValue: PageImageLifecycle? = nil
}

extension EnvironmentValues {
  var pageImageLifecycle: PageImageLifecycle? {
    get { self[PageImageLifecycleEnvironmentKey.self] }
    set { self[PageImageLifecycleEnvironmentKey.self] = newValue }
  }
}

enum ImageNavigationRoute: Hashable {
  case media(MediaInfo)
  case person(Person)
  case resourceSearch(ResourceSearchRequest)
  case subtitleSearch(SubtitleSearchRequest)
  case subscribeSeason(SubscribeSeasonRequest)
  case mediaEpisodes(MediaEpisodeGridRequest)
  case mediaLibrary(MediaLibraryBrowseRequest)
  case libraryMovie(LibraryMovie)
}

struct ImageNavigationEntry: Identifiable, Hashable {
  let id: UUID
  let route: ImageNavigationRoute
  let loadingPosterURL: URL?
  let presentationStyle: MediaDetailPresentationStyle

  var usesDetailDissolve: Bool {
    if case .libraryMovie = route { return presentationStyle == .standard }
    guard case .media(let media) = route else { return false }
    return presentationStyle == .standard && media.collection_id == nil
  }

  init(
    id: UUID = UUID(),
    route: ImageNavigationRoute,
    loadingPosterURL: URL? = nil,
    presentationStyle: MediaDetailPresentationStyle = .standard
  ) {
    self.id = id
    self.route = route
    self.loadingPosterURL = loadingPosterURL
    self.presentationStyle = presentationStyle
  }
}

struct ImageNavigationSourceToken: Equatable {
  let stackID: UUID
  fileprivate let revision: UInt
  fileprivate let topEntryID: UUID?
}

/// 一个 NavigationStack 对应一个协调器。它同时拥有 typed route 和页面图片生命周期。
@MainActor
final class ImageNavigationCoordinator: ObservableObject {
  let id = UUID()
  let rootLifecycle = PageImageLifecycle()

  @Published var path = NavigationPath() {
    didSet {
      reconcilePathMutation()
    }
  }

  private var entries: [ImageNavigationEntry] = []
  var topEntryID: UUID? { entries.last?.id }

  /// 该入口是否仍在当前栈里。入口可能已经被子页面覆盖，不能用栈顶判断。
  func containsEntry(id: UUID) -> Bool {
    entries.contains { $0.id == id }
  }
  private var lifecycles: [UUID: PageImageLifecycle] = [:]
  /// 每个已推入媒体详情条目的唯一状态：确认中的 TMDB 目标、当前呈现媒体、预载任务和焦点交接。
  /// 目标切换只在这里改，页面释放、预载释放和 Top Shelf 交接都读同一份状态。
  private struct DetailResolution {
    let id: UUID
    var token: ImageNavigationSourceToken
    let sessionSnapshot: APIServiceSessionSnapshot
    var target: MediaInfo?
    var task: Task<Void, Never>?
    /// 主屏入口确认中断后，回到前台可以重启。冷启动预览要等允许加载时才确定这项动作。
    var resumableResolve: (@MainActor () async -> MediaInfo?)?
  }
  private struct DetailEntryState {
    let source: MediaInfo
    var media: MediaInfo
    var resolution: DetailResolution?
    var preloadTask: MediaPreloadTask?
    var startMode: MediaPreloadStartMode
    /// 账号核对完之前不能发请求。
    var allowsMediaLoad: Bool

    enum HandoffPhase {
      case none
      /// 已开始交接，等待跨子树焦点宿主真正获焦；此时还没换页。
      case waitingForHost
      /// 已换到目标，等待目标页写回首焦点。
      case waitingForTarget
    }
    var handoffPhase: HandoffPhase = .none
    /// 目标交接各阶段的超时兜底任务（等待宿主获焦 / 等待新目标页获焦）；切换阶段或退出时取消。
    var handoffFallbackTask: Task<Void, Never>?

    var isHandingOff: Bool { handoffPhase != .none }

    mutating func cancelHandoffFallback() {
      handoffFallbackTask?.cancel()
      handoffFallbackTask = nil
    }
  }
  @Published private var detailStates: [UUID: DetailEntryState] = [:]
  private var removedLifecycleCleanupTasks: [UUID: Task<Void, Never>] = [:]
  private var stackForegroundReleaseTask: Task<Void, Never>?
  private var isStackForeground = false
  private var isRetired = false
  private var retainsImagesForSceneReturn = false
  @Published private(set) var isStackInteractive = false
  private var navigationRevision: UInt = 0
  private let apiService: APIService
  private let injectedMediaPreloader: MediaPreloader?
  /// 调用时解析当前会话的预载器，避免持有已拆除作用域里的旧实例。
  private var mediaPreloader: MediaPreloader {
    injectedMediaPreloader ?? apiService.mediaPreloader
  }
  private let removedLifecycleRetention: Duration
  private let tabTransitionImageRetention: Duration
  /// 焦点宿主获焦确认的兜底上限。正常路径由宿主获焦回调立即换页；
  /// 这个超时只防止焦点写入被系统丢弃时页面一直停在骨架。
  private let detailHandoffHostFocusFallback: Duration
  /// 新目标页接走焦点的兜底上限。正常路径由新页的首焦点回调立即撤掉焦点宿主；
  /// 超时只防止首焦写入被系统丢弃或目标详情失败时透明宿主一直留在页面中央。
  private let detailHandoffTargetFocusFallback: Duration
  private var cancellables = Set<AnyCancellable>()

  init(
    apiService: APIService,
    mediaPreloader: MediaPreloader? = nil,
    removedLifecycleRetention: Duration = PresentationTransitionRetention.duration,
    tabTransitionImageRetention: Duration = PresentationTransitionRetention.duration,
    detailHandoffHostFocusFallback: Duration = .milliseconds(250),
    detailHandoffTargetFocusFallback: Duration = .seconds(1),
    initialEntry: ImageNavigationEntry? = nil,
    startsInitialMediaLoad: Bool = true
  ) {
    self.apiService = apiService
    self.injectedMediaPreloader = mediaPreloader
    self.removedLifecycleRetention = removedLifecycleRetention
    self.tabTransitionImageRetention = tabTransitionImageRetention
    self.detailHandoffHostFocusFallback = detailHandoffHostFocusFallback
    self.detailHandoffTargetFocusFallback = detailHandoffTargetFocusFallback
    rootLifecycle.objectWillChange
      .sink { [weak self] _ in self?.objectWillChange.send() }
      .store(in: &cancellables)
    apiService.navigationResets
      .sink { [weak self] _ in self?.navigationRevision &+= 1 }
      .store(in: &cancellables)
    if let initialEntry {
      append(initialEntry, startsMediaLoad: startsInitialMediaLoad)
    }
  }

  // 显式非隔离析构。tvOS 18 的隔离析构回部署会在 TaskLocal 里释放未分配指针。
  nonisolated deinit {
    MainActor.assumeIsolated {
      retire()
    }
  }

  /// 外部导航接管时立即使旧动作和资源失效，不等待慢任务释放最后一个栈引用。
  func retire() {
    guard !isRetired else { return }
    isRetired = true
    isStackInteractive = false
    isStackForeground = false
    retainsImagesForSceneReturn = false
    navigationRevision &+= 1
    stackForegroundReleaseTask?.cancel()
    stackForegroundReleaseTask = nil
    removedLifecycleCleanupTasks.values.forEach { $0.cancel() }
    // 整棵导航树被替换时不会发生 path pop，仍需释放它持有的每个 owner。
    cancelAndReleaseDetailStates()
    mediaPreloader.releaseStack(id)
    for lifecycle in [rootLifecycle] + Array(lifecycles.values) {
      lifecycle.markRemoved()
      lifecycle.finishRemoval()
    }
    entries.removeAll()
    lifecycles.removeAll()
    removedLifecycleCleanupTasks.removeAll()
    cancellables.removeAll()
    path = NavigationPath()
  }

  /// 外部打开只清除详情历史，根页及其他 Tab 的页面状态继续保留。
  func resetDetailHistory() {
    releaseDetailHistory()
    path = NavigationPath()
  }

  private func releaseDetailHistory() {
    guard !isRetired else { return }
    navigationRevision &+= 1
    removedLifecycleCleanupTasks.values.forEach { $0.cancel() }
    cancelAndReleaseDetailStates()
    mediaPreloader.releaseStack(id)
    for lifecycle in lifecycles.values {
      lifecycle.markRemoved()
      lifecycle.finishRemoval()
    }
    entries.removeAll()
    lifecycles.removeAll()
    removedLifecycleCleanupTasks.removeAll()
  }

  /// 终态释放：取消确认任务，按“当前呈现目标”释放预载 owner。
  private func cancelAndReleaseDetailStates() {
    let size = UIScreen.main.bounds.size
    for (entryID, state) in detailStates {
      state.resolution?.task?.cancel()
      state.handoffFallbackTask?.cancel()
      if state.media.shouldPreloadDetail {
        mediaPreloader.releaseNavigation(
          for: state.media, owner: entryID, stackID: id, size: size)
      }
    }
    detailStates.removeAll()
  }

  var canViewDetails: Bool { apiService.accessPolicy.canViewDetails }

  private func permits(_ entry: ImageNavigationEntry) -> Bool {
    switch entry.route {
    case .libraryMovie: apiService.playbackAvailability.canReadMediaRows
    case .media, .mediaEpisodes: apiService.requireDetailAccess()
    case .person, .resourceSearch, .subtitleSearch, .subscribeSeason, .mediaLibrary: true
    }
  }

  /// `resolveTarget` 用来确认 TMDB 目标，页面可以操作、也允许发请求时才执行。
  func openExternal(
    _ entry: ImageNavigationEntry, startsMediaLoad: Bool,
    sourcePosterSources: [MediaDetailEntryPosterSource] = [],
    resolveTarget: (@MainActor () async -> MediaInfo?)? = nil
  ) {
    guard !isRetired, permits(entry) else { return }
    releaseDetailHistory()
    prepareEntry(
      entry, startsMediaLoad: startsMediaLoad, sourcePosterSources: sourcePosterSources,
      awaitsTargetResolution: !startsMediaLoad || resolveTarget != nil)
    detailStates[entry.id]?.resolution?.resumableResolve = resolveTarget
    var replacement = NavigationPath()
    replacement.append(entry)
    path = replacement
    resumeTargetResolutions()
  }

  func startDeferredMediaLoads() {
    for entry in entries {
      lifecycles[entry.id]?.startEntryPosterLoad()
      guard var state = detailStates[entry.id], !state.allowsMediaLoad else { continue }
      state.allowsMediaLoad = true
      if let resolution = state.resolution, resolution.resumableResolve == nil {
        let opening = MediaActionHandler.detailOpening(for: state.source, using: apiService)
        if opening.media.id != state.source.id {
          // 预览可能已获焦。沿用同一条目的焦点交接，不启动原来源的详情请求。
          state.resolution?.resumableResolve = { opening.media }
          detailStates[entry.id] = state
          continue
        }
        if let resolve = opening.resolveTarget {
          state.resolution?.resumableResolve = resolve
        } else {
          state.resolution = nil
          state.startMode = .full
        }
      }
      detailStates[entry.id] = state
      state.preloadTask?.start(mode: state.startMode)
    }
    resumeTargetResolutions()
  }

  private func resumeTargetResolutions() {
    guard isStackInteractive else { return }
    for (entryID, state) in detailStates {
      guard state.allowsMediaLoad, let resolution = state.resolution, resolution.task == nil,
        let resolve = resolution.resumableResolve
      else { continue }
      // 栈每次变为可操作都会换代，确认结果按这一次核对。
      detailStates[entryID]?.resolution?.token = ImageNavigationSourceToken(
        stackID: id, revision: navigationRevision, topEntryID: entryID)
      startDetailTargetResolution(entryID: entryID, resolve: resolve)
    }
  }

  /// 测试及非 Tab 容器使用的立即切换入口。
  func setStackForeground(_ isForeground: Bool) {
    guard !isRetired else { return }
    cancelStackForegroundRelease()
    updateStackInteraction(isForeground)
    applyStackPresentation(
      isForeground: isForeground,
      retainsImagesForSceneReturn: false
    )
  }

  /// Tab 切换先关闭交互并在转场后释放；App 退后台只保留当前选中栈的现有图片。
  func setStackPresentation(isSelected: Bool, scenePhase: ScenePhase) {
    guard !isRetired else { return }
    let shouldBeInteractive = isSelected && scenePhase == .active
    updateStackInteraction(shouldBeInteractive)

    if shouldBeInteractive {
      cancelStackForegroundRelease()
      applyStackPresentation(
        isForeground: true,
        retainsImagesForSceneReturn: false
      )
    } else if scenePhase == .active {
      if retainsImagesForSceneReturn {
        cancelStackForegroundRelease()
        applyStackPresentation(
          isForeground: false,
          retainsImagesForSceneReturn: false
        )
      } else {
        scheduleStackForegroundRelease()
      }
    } else {
      cancelStackForegroundRelease()
      let shouldRetainImages = isSelected
        && (isStackForeground || retainsImagesForSceneReturn)
      applyStackPresentation(
        isForeground: false,
        retainsImagesForSceneReturn: shouldRetainImages
      )
    }
  }

  private func updateStackInteraction(_ isInteractive: Bool) {
    guard isStackInteractive != isInteractive else { return }
    isStackInteractive = isInteractive
    navigationRevision &+= 1
    if isInteractive {
      resumeTargetResolutions()
    } else {
      // 失去交互后待确认的任务已无法提交；立即结算到来源，别让用户切回来还看骨架等超时。
      settlePendingDetailResolutions()
    }
    reconcileLifecycles()
  }

  private func settlePendingDetailResolutions() {
    let entryIDs = detailStates.compactMap { id, state in
      state.resolution != nil || state.handoffPhase != .none ? id : nil
    }
    for entryID in entryIDs {
      guard var state = detailStates[entryID] else { continue }
      if let resolution = state.resolution {
        resolution.task?.cancel()
        if !state.allowsMediaLoad || resolution.resumableResolve != nil {
          state.cancelHandoffFallback()
          state.handoffPhase = .none
          state.resolution?.task = nil
          state.resolution?.target = nil
          detailStates[entryID] = state
          continue
        }
        settleDetailTargetToSource(entryID: entryID, state: &state)
      } else if state.handoffPhase != .none {
        state.cancelHandoffFallback()
        state.handoffPhase = .none
        detailStates[entryID] = state
      }
    }
  }

  private func applyStackPresentation(
    isForeground: Bool,
    retainsImagesForSceneReturn: Bool
  ) {
    guard isStackForeground != isForeground
      || self.retainsImagesForSceneReturn != retainsImagesForSceneReturn
    else { return }
    isStackForeground = isForeground
    self.retainsImagesForSceneReturn = retainsImagesForSceneReturn
    if !isForeground {
      finishRemovedLifecyclesImmediately()
    }
    reconcileLifecycles()
  }

  private func scheduleStackForegroundRelease() {
    guard isStackForeground, stackForegroundReleaseTask == nil else { return }
    let retention = tabTransitionImageRetention
    stackForegroundReleaseTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: retention)
      guard !Task.isCancelled, let self, !self.isStackInteractive else { return }
      self.stackForegroundReleaseTask = nil
      self.applyStackPresentation(
        isForeground: false,
        retainsImagesForSceneReturn: false
      )
    }
  }

  private func cancelStackForegroundRelease() {
    stackForegroundReleaseTask?.cancel()
    stackForegroundReleaseTask = nil
  }

  /// 默认详情入口推入后开始确认 TMDB 目标。确认任务归本条目的详情状态所有：
  /// 离开页面、整栈替换或另一个入口接管时由协调器取消，迟到结果不再发布。
  func startDetailTargetResolution(
    entryID: UUID,
    resolve: @escaping @MainActor () async -> MediaInfo?
  ) {
    guard !isRetired, var state = detailStates[entryID],
      var resolution = state.resolution, resolution.task == nil
    else { return }
    let resolutionID = resolution.id
    resolution.task = Task { @MainActor [weak self] in
      let target = await resolve()
      guard !Task.isCancelled, let self else { return }
      self.finishDetailTargetResolution(
        entryID: entryID, resolutionID: resolutionID, target: target)
    }
    state.resolution = resolution
    detailStates[entryID] = state
  }

  /// 跨子树焦点宿主已经真正获焦：这时才提交目标切换。
  func detailTargetHandoffHostDidFocus(entryID: UUID) {
    guard let state = detailStates[entryID], state.handoffPhase == .waitingForHost else {
      return
    }
    commitDetailTargetHandoff(entryID: entryID)
  }

  /// 新详情页已经把焦点接走，撤掉跨目标存活的焦点宿主。
  /// 只接受交接已经提交后的目标页回调；等待宿主阶段来源页自己报获焦不能撤交接。
  func detailTargetHandoffDidFocus(entryID: UUID, pageMediaID: MediaInfo.ID) {
    guard var state = detailStates[entryID],
      state.handoffPhase == .waitingForTarget,
      state.media.id == pageMediaID
    else { return }
    state.cancelHandoffFallback()
    state.handoffPhase = .none
    detailStates[entryID] = state
  }

  private func finishDetailTargetResolution(
    entryID: UUID, resolutionID: UUID, target: MediaInfo?
  ) {
    guard !isRetired, entries.contains(where: { $0.id == entryID }),
      var state = detailStates[entryID],
      let resolution = state.resolution, resolution.id == resolutionID
    else { return }

    // 已离页、切换 Tab、栈不再可交互或会话已换：只回退来源，不改页、不动其他栈的候选。
    guard isCurrent(resolution.token),
      apiService.isSessionUnchanged(from: resolution.sessionSnapshot),
      let target, target.id != state.media.id
    else {
      settleDetailTargetToSource(entryID: entryID, state: &state)
      return
    }

    // 两阶段交接：先让焦点宿主获焦，再由宿主回调提交目标切换；
    // 超时兜底只防焦点写入被系统丢弃。
    state.resolution?.target = target
    state.handoffPhase = .waitingForHost
    state.cancelHandoffFallback()
    state.handoffFallbackTask = makeHostFocusFallbackTask(entryID: entryID)
    detailStates[entryID] = state
  }

  private func makeHostFocusFallbackTask(entryID: UUID) -> Task<Void, Never> {
    let fallback = detailHandoffHostFocusFallback
    return Task { @MainActor [weak self] in
      try? await Task.sleep(for: fallback)
      guard let self, !Task.isCancelled else { return }
      self.commitDetailTargetHandoff(entryID: entryID)
    }
  }

  private func makeTargetFocusFallbackTask(entryID: UUID) -> Task<Void, Never> {
    let fallback = detailHandoffTargetFocusFallback
    return Task { @MainActor [weak self] in
      try? await Task.sleep(for: fallback)
      guard let self, !Task.isCancelled else { return }
      self.finishDetailTargetHandoffOnTimeout(entryID: entryID)
    }
  }

  private func finishDetailTargetHandoffOnTimeout(entryID: UUID) {
    guard !isRetired, entries.contains(where: { $0.id == entryID }),
      var state = detailStates[entryID],
      state.handoffPhase == .waitingForTarget
    else { return }
    state.handoffFallbackTask = nil
    state.handoffPhase = .none
    detailStates[entryID] = state
  }

  private func commitDetailTargetHandoff(entryID: UUID) {
    guard !isRetired, entries.contains(where: { $0.id == entryID }),
      var state = detailStates[entryID],
      state.handoffPhase == .waitingForHost,
      let resolution = state.resolution,
      isCurrent(resolution.token),
      apiService.isSessionUnchanged(from: resolution.sessionSnapshot),
      let target = resolution.target
    else {
      // 页面已经移除：状态保留到 Pop 转场结束，不能在动画中把加载封面揭示成来源内容。
      // 仍在栈里但已失效：只回退来源，不改页。
      guard entries.contains(where: { $0.id == entryID }),
        var failedState = detailStates[entryID],
        failedState.handoffPhase == .waitingForHost
      else { return }
      settleDetailTargetToSource(entryID: entryID, state: &failedState)
      return
    }

    guard let targetTask = mediaPreloader.acquireNavigation(for: target, owner: entryID) else {
      settleDetailTargetToSource(entryID: entryID, state: &state)
      return
    }

    // 来源只作为回退，目标接管后立即释放它的 owner；这不是 Pop，不登记焦点抑制。
    mediaPreloader.releaseReplacedNavigation(
      for: state.source, owner: entryID, size: UIScreen.main.bounds.size)

    state.cancelHandoffFallback()
    state.media = target
    state.preloadTask = targetTask
    state.startMode = .full
    state.resolution = nil
    // 目标已切换，等目标页写回首焦点后再撤掉焦点宿主；超时兜底防止焦点宿主永久滞留。
    state.handoffPhase = .waitingForTarget
    state.handoffFallbackTask = makeTargetFocusFallbackTask(entryID: entryID)
    detailStates[entryID] = state
    // 旧页面的 source token 随目标切换失效，避免旧内容继续发布动作。
    navigationRevision &+= 1
  }

  private func settleDetailTargetToSource(
    entryID: UUID, state: inout DetailEntryState
  ) {
    state.cancelHandoffFallback()
    state.resolution = nil
    state.handoffPhase = .none
    if state.startMode == .baseDetailOnly {
      state.startMode = .full
      if entries.contains(where: { $0.id == entryID }) {
        state.preloadTask?.resumeAuxiliaryLoads()
      }
    }
    detailStates[entryID] = state
  }

  func sourceToken() -> ImageNavigationSourceToken {
    ImageNavigationSourceToken(
      stackID: id,
      revision: navigationRevision,
      topEntryID: entries.last?.id
    )
  }

  @discardableResult
  func push(
    _ media: MediaInfo,
    loadingPosterURL: URL? = nil,
    sourcePosterSources: [MediaDetailEntryPosterSource] = []
  ) -> ImageNavigationEntry {
    push(.media(media), loadingPosterURL: loadingPosterURL, sourcePosterSources: sourcePosterSources)
  }

  @discardableResult
  func push(
    _ media: MediaInfo,
    loadingPosterURL: URL? = nil,
    sourcePosterSources: [MediaDetailEntryPosterSource] = [],
    ifCurrent source: ImageNavigationSourceToken,
    awaitsTargetResolution: Bool = false
  ) -> ImageNavigationEntry? {
    guard isCurrent(source), apiService.requireDetailAccess() else { return nil }
    return push(
      .media(media),
      loadingPosterURL: loadingPosterURL,
      sourcePosterSources: sourcePosterSources,
      awaitsTargetResolution: awaitsTargetResolution
    )
  }

  @discardableResult
  func push(_ person: Person) -> ImageNavigationEntry {
    push(.person(person))
  }

  @discardableResult
  func push(_ request: ResourceSearchRequest) -> ImageNavigationEntry {
    push(.resourceSearch(request))
  }

  @discardableResult
  func push(
    _ request: ResourceSearchRequest,
    ifCurrent source: ImageNavigationSourceToken
  ) -> ImageNavigationEntry? {
    guard isCurrent(source) else { return nil }
    return push(request)
  }

  @discardableResult
  func push(_ request: SubtitleSearchRequest) -> ImageNavigationEntry {
    push(.subtitleSearch(request))
  }

  @discardableResult
  func push(
    _ request: SubtitleSearchRequest,
    ifCurrent source: ImageNavigationSourceToken
  ) -> ImageNavigationEntry? {
    guard isCurrent(source) else { return nil }
    return push(request)
  }

  @discardableResult
  func push(_ request: SubscribeSeasonRequest) -> ImageNavigationEntry {
    push(.subscribeSeason(request))
  }

  @discardableResult
  func push(_ request: MediaEpisodeGridRequest) -> ImageNavigationEntry {
    push(.mediaEpisodes(request))
  }

  /// 只在媒体库页的导航栈里用：浏览页沿用首页的 `HomeViewModel` 处理卡片。
  @discardableResult
  func push(_ request: MediaLibraryBrowseRequest) -> ImageNavigationEntry {
    push(.mediaLibrary(request))
  }

  @discardableResult
  func push(_ movie: LibraryMovie) -> ImageNavigationEntry {
    push(.libraryMovie(movie))
  }

  func lifecycle(for entry: ImageNavigationEntry) -> PageImageLifecycle {
    if let lifecycle = lifecycles[entry.id] {
      return lifecycle
    }

    // SwiftUI 在 Pop 转场中可能再次求值已移除的 destination。
    let lifecycle = PageImageLifecycle(id: entry.id, phase: .released)
    lifecycle.update(
      phase: .released,
      isStackForeground: false,
      isStackInteractive: false,
      retainsImagesForSceneReturn: false
    )
    lifecycle.markRemoved()
    return lifecycle
  }

  /// destination 只能读取 Push 时取得的 task，禁止在 View init 中重新创建。
  func preloadTask(for entry: ImageNavigationEntry) -> MediaPreloadTask? {
    detailStates[entry.id]?.preloadTask
  }

  /// 当前呈现目标。默认入口确认到 TMDB 后返回目标，其余条目返回推入时的媒体。
  func detailTarget(for entry: ImageNavigationEntry) -> MediaInfo? {
    detailStates[entry.id]?.media
  }

  func detailTarget(forEntryID id: UUID) -> MediaInfo? {
    detailStates[id]?.media
  }

  func isResolvingDetailTarget(entryID: UUID) -> Bool {
    detailStates[entryID]?.resolution != nil
  }

  func isHandingOffDetailTarget(entryID: UUID) -> Bool {
    detailStates[entryID]?.isHandingOff == true
  }

  /// 来源页刚被目标页替换、目标页还没写回首焦点时，返回被替换的来源条目（确认期间来源页显示的就是它）。
  /// 目标页据此在首帧照来源页摆跳转按钮，再动画换成自己的。
  func replacedDetailSource(entryID: UUID) -> MediaInfo? {
    guard let state = detailStates[entryID], state.handoffPhase == .waitingForTarget else { return nil }
    return state.source
  }

  /// 该条目已经从来源切换到确认过的目标。旧页面在目标交接后不会走 Pop，需要据此主动清理。
  func hasReplacedDetailTarget(entryID: UUID) -> Bool {
    guard let state = detailStates[entryID] else { return false }
    return state.media.id != state.source.id
  }

  private func push(
    _ route: ImageNavigationRoute,
    loadingPosterURL: URL? = nil,
    sourcePosterSources: [MediaDetailEntryPosterSource] = [],
    awaitsTargetResolution: Bool = false
  ) -> ImageNavigationEntry {
    let entry = ImageNavigationEntry(route: route, loadingPosterURL: loadingPosterURL)
    append(
      entry,
      startsMediaLoad: true,
      sourcePosterSources: sourcePosterSources,
      awaitsTargetResolution: awaitsTargetResolution
    )
    return entry
  }

  private func append(
    _ entry: ImageNavigationEntry,
    startsMediaLoad: Bool,
    sourcePosterSources: [MediaDetailEntryPosterSource] = [],
    awaitsTargetResolution: Bool = false
  ) {
    guard !isRetired, permits(entry) else { return }
    let sourceLifecycle = topEntryID.flatMap { lifecycles[$0] } ?? rootLifecycle
    prepareEntry(
      entry,
      startsMediaLoad: startsMediaLoad,
      sourceLifecycle: sourceLifecycle,
      sourcePosterSources: sourcePosterSources,
      awaitsTargetResolution: awaitsTargetResolution
    )
    // tvOS 动画入栈会把焦点留在前一页。详情先完成交接，画面由目标页单独淡入。
    if entry.usesDetailDissolve {
      var transaction = Transaction()
      transaction.disablesAnimations = true
      withTransaction(transaction) { path.append(entry) }
    } else {
      path.append(entry)
    }
  }

  private func prepareEntry(
    _ entry: ImageNavigationEntry,
    startsMediaLoad: Bool,
    sourceLifecycle: PageImageLifecycle? = nil,
    sourcePosterSources: [MediaDetailEntryPosterSource] = [],
    awaitsTargetResolution: Bool = false
  ) {
    switch entry.route {
    case .media, .person:
      apiService.accountData.postponeSuggestionFlush()
    default: break
    }
    entries.append(entry)
    let lifecycle = PageImageLifecycle(id: entry.id)
    lifecycles[entry.id] = lifecycle
    navigationRevision &+= 1

    if case .libraryMovie(let movie) = entry.route {
      // 复用卡片已显示的服务器海报，条目没有背景图时也能加载详情给出的海报。
      var sources: [MediaDetailEntryPosterSource] = []
      if let image = movie.card.image?.nilIfBlank {
        for width in [MediaServerPosterCard.posterPixelWidth, nil] {
          sources.append(.mediaServer(image: image, useCookies: movie.card.use_cookies?.value, cardPosterPixelWidth: width))
        }
      }
      let urls = MediaDetailPlaceholderImage.resolveURLs(from: sources, using: apiService)
      lifecycle.prepareDetailPoster(
        sources: sources, urls: urls, cardPoster: sourceLifecycle?.detailPosterFromCard(for: urls, apiService: apiService),
        apiService: apiService, startsMediaLoad: startsMediaLoad)
    }

    if case .media(let media) = entry.route, media.shouldPreloadDetail {
      let images = media.imageURLs(using: apiService)
      let entryPoster = entry.loadingPosterURL ?? images.poster
      var posterSources = sourcePosterSources
      var posterURLs = MediaDetailPlaceholderImage.resolveURLs(
        from: posterSources, using: apiService)
      for source in MediaDetailPlaceholderImage.posterSources(
        for: media, explicitPosterURL: entryPoster, using: apiService)
      {
        let newURLs = source.resolveURLs(using: apiService).filter { !posterURLs.contains($0) }
        if !newURLs.isEmpty {
          posterSources.append(source)
          posterURLs.append(contentsOf: newURLs)
        }
      }
      lifecycle.prepareDetailPoster(
        sources: posterSources,
        urls: posterURLs,
        cardPoster: sourceLifecycle?.detailPosterFromCard(for: posterURLs, apiService: apiService),
        apiService: apiService, startsMediaLoad: startsMediaLoad)
      // 确认任务归属的是“新条目仍是本栈当前页”这件事，而不是入栈前的来源页 token。
      let pendingToken = awaitsTargetResolution
        ? ImageNavigationSourceToken(
          stackID: id, revision: navigationRevision, topEntryID: entry.id)
        : nil
      let mode: MediaPreloadStartMode = pendingToken == nil ? .full : .baseDetailOnly
      let preloadTask = mediaPreloader.acquireNavigation(
        for: media,
        owner: entry.id,
        startImmediately: startsMediaLoad,
        mode: mode
      )
      detailStates[entry.id] = DetailEntryState(
        source: media,
        media: media,
        resolution: pendingToken.map {
          DetailResolution(
            id: UUID(), token: $0, sessionSnapshot: apiService.sessionSnapshot())
        },
        preloadTask: preloadTask,
        startMode: mode,
        allowsMediaLoad: startsMediaLoad
      )
    }
  }

  private func reconcilePathMutation() {
    guard !isRetired else { return }
    guard path.count <= entries.count else {
      assertionFailure("导航路径只能通过 ImageNavigationCoordinator.push 修改")
      return
    }

    if path.count < entries.count {
      navigationRevision &+= 1
      let removedEntries = entries[path.count...]
      entries.removeLast(entries.count - path.count)

      for entry in removedEntries {
        let lifecycle = lifecycles[entry.id]
        lifecycle?.markRemoved()
        scheduleRemovedLifecycleCleanup(for: entry.id, lifecycle: lifecycle)
        if let state = detailStates[entry.id] {
          // 页面已移除：确认任务和交接兜底立即取消，但状态保留到 Pop 转场结束，避免旧页在动画中闪回来源。
          state.resolution?.task?.cancel()
          state.handoffFallbackTask?.cancel()
          if state.media.shouldPreloadDetail {
            mediaPreloader.releaseNavigation(
              for: state.media,
              owner: entry.id,
              stackID: id,
              size: UIScreen.main.bounds.size
            )
          }
          // 目标交接后 releaseNavigation 抑制的是目标媒体；返回列表后的卡片是来源媒体，
          // 补登来源 key，避免刚退出的卡在焦点落回时立刻重新识别。
          if state.media.id != state.source.id {
            mediaPreloader.suppressFocusPreload(for: state.source, stackID: id)
          }
        }
      }
    }

    reconcileLifecycles()
  }

  private func scheduleRemovedLifecycleCleanup(
    for id: UUID,
    lifecycle: PageImageLifecycle?
  ) {
    removedLifecycleCleanupTasks[id]?.cancel()
    let retention = removedLifecycleRetention
    removedLifecycleCleanupTasks[id] = Task { @MainActor [weak self, weak lifecycle] in
      try? await Task.sleep(for: retention)
      guard !Task.isCancelled, lifecycle?.isRemoved == true else { return }
      lifecycle?.finishRemoval()
      self?.lifecycles.removeValue(forKey: id)
      self?.detailStates[id]?.resolution?.task?.cancel()
      self?.detailStates[id]?.handoffFallbackTask?.cancel()
      self?.detailStates.removeValue(forKey: id)
      self?.removedLifecycleCleanupTasks.removeValue(forKey: id)
      self?.reconcileLifecycles()
    }
  }

  private func finishRemovedLifecyclesImmediately() {
    let removedIDs = lifecycles.compactMap { id, lifecycle in
      lifecycle.isRemoved ? id : nil
    }
    for id in removedIDs {
      removedLifecycleCleanupTasks[id]?.cancel()
      lifecycles[id]?.finishRemoval()
      lifecycles.removeValue(forKey: id)
      detailStates[id]?.resolution?.task?.cancel()
      detailStates[id]?.handoffFallbackTask?.cancel()
      detailStates.removeValue(forKey: id)
      removedLifecycleCleanupTasks.removeValue(forKey: id)
    }
  }

  private func reconcileLifecycles() {
    let topIndex = entries.count
    // Pop 先保留源页面的背景供转场使用；按设置决定目标页是否等它释放后再解码。
    let isDetailBackdropBlocked = DetailBackdropReturnPolicy.waitsForRemovedPageBackdrop
      && lifecycles.values.contains { $0.isRemoved && $0.keepsDetailBackdrop }
    rootLifecycle.update(
      phase: phase(for: 0, topIndex: topIndex),
      isStackForeground: isStackForeground,
      isStackInteractive: isStackInteractive,
      retainsImagesForSceneReturn: retainsImagesForSceneReturn
    )

    for (index, entry) in entries.enumerated() {
      let phase = phase(for: index + 1, topIndex: topIndex)
      lifecycles[entry.id]?.update(
        phase: phase,
        isStackForeground: isStackForeground,
        isStackInteractive: isStackInteractive,
        retainsImagesForSceneReturn: retainsImagesForSceneReturn,
        isDetailBackdropBlocked: phase == .active && isDetailBackdropBlocked
      )
      if case .media = entry.route,
        !(isStackForeground || retainsImagesForSceneReturn) || phase != .active
      {
        let media: MediaInfo?
        if let stateMedia = detailStates[entry.id]?.media {
          media = stateMedia
        } else if case .media(let routeMedia) = entry.route {
          media = routeMedia
        } else {
          media = nil
        }
        if let media {
          mediaPreloader.setHeroPresented(
            false,
            for: media,
            owner: entry.id,
            size: UIScreen.main.bounds.size
          )
        }
      }
    }
  }

  private func phase(for index: Int, topIndex: Int) -> PageImagePhase {
    switch topIndex - index {
    case 0:
      return .active
    case 1:
      return .adjacent
    default:
      return .released
    }
  }

  func isCurrent(_ source: ImageNavigationSourceToken) -> Bool {
    isStackInteractive
      && source.stackID == id
      && source.revision == navigationRevision
      && source.topEntryID == entries.last?.id
  }
}
