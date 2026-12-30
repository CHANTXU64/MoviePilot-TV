import Combine
import Foundation

nonisolated enum PaginatorFailureNotice {
  static let reasonKey = "reason"
}

/// 下一次请求的位置：页码，以及此前各批实际返回的条数之和（去重前）。
///
/// 偏移分页（`start` / `count`）的接口用 `offset`：某一批返回不足请求条数时，
/// 按「页码 × 每页条数」推算会跳过条目，按实际返回条数推进才不会漏。
struct PageCursor: Equatable {
  let page: Int
  let offset: Int
}

/// 一页分页结果：条目，以及后端声明的总条数（可选）。
struct PaginatedBatch<Item> {
  let items: [Item]
  let total: Int?
  /// 客户端过滤后可能整批为空，只有能继续按服务端游标读取的列表才提供这个信号。
  let hasMore: Bool?

  init(items: [Item], total: Int? = nil, hasMore: Bool? = nil) {
    self.items = items
    self.total = total
    self.hasMore = hasMore
  }
}

@MainActor
public class Paginator<ItemType: Identifiable>: ObservableObject {
  /// Paginator 实例保持稳定 UUID；reset/refresh 推进内容代际，普通尾部追加保持不变。
  @Published private(set) var listIdentity: GridListIdentity
  public var listID: UUID { listIdentity.id }

  deinit {
    // 保留显式 deinit，维持既有 SIL 生成路径；同时清理未完成的数据加载任务。
    inFlightLoadTask?.cancel()
    pendingAutoRetryTask?.cancel()
  }

  // MARK: - 公开状态

  /// 分页器加载的项目数组。可被 UI 观察。
  @Published public private(set) var items: [ItemType] = []

  /// 一个布尔值，指示加载操作是否正在进行中。
  @Published public private(set) var isLoading: Bool = false

  /// 一个布尔值，指示是否是首次加载。
  @Published public private(set) var isFirstLoading: Bool = false

  /// 一个布尔值，指示是否正在加载更多内容。
  @Published public private(set) var isLoadingMore: Bool = false

  /// 一个布尔值，指示是否还有更多内容要加载。
  @Published public private(set) var hasMore: Bool = true
  @Published private(set) var needsContinuation = false

  /// 一个布尔值，指示当前是否处于加载出错状态。
  @Published public private(set) var hasError: Bool = false

  /// 取数器主动取消时，等待首屏的调用方仍可能有效，需要区分中断和成功的空页。
  private(set) var lastLoadWasCancelled = false

  /// 记录最后一次发生的错误，用于向用户展示或日志排查。
  @Published public private(set) var lastError: Error?
  var loadFailureReason: String? { APIError.readFailureReason(lastError) }

  /// 后端最近一次声明、且不少于累计已返回条数的总条数；接口不提供或尚未加载时为 nil，刷新时清空。
  @Published private(set) var total: Int?

  // MARK: - 私有状态

  private var page: Int = 1
  /// 此前各批实际返回的条数之和（去重前）；与 `total` 一起判断是否到底。
  private var sourceOffset: Int = 0
  /// 有 total 时连续只拿到已知条目的批次数，跨多次加载累计；取到新内容或刷新时清零。
  private var duplicateBatchesInARow: Int = 0
  private let maxDuplicateBatchesTowardTotal: Int = 3
  private var consecutiveErrorCount: Int = 0
  private let maxConsecutiveErrors: Int = 3
  /// 自动重试的最小冷却时间：断网时不会每次触底都重发；网络恢复后最多等这么久就能再试。
  /// 测试可以调小，覆盖「冷却过后恢复」的路径。
  var autoRetryCooldown: TimeInterval = 30
  private var lastAutoRetryAt: Date?
  /// 冷却到期的一次性检查；换列表或取消时停掉。
  private var pendingAutoRetryTask: Task<Void, Never>?
  /// 是否启用冷却到期的定时自动重试：只有触底自动重试的网格显式开启，手动重试的页面保持关闭。
  public var scheduledAutoRetryEnabled = false
  /// 定时重试前的页面活动性检查：Tab 切走或页面被覆盖时由页面侧关掉。
  /// 重新活跃时如果还停在错误终态，会补排一次恢复检查。
  public var isAutoRetryWakeUpAllowed = true {
    didSet {
      guard isAutoRetryWakeUpAllowed, !oldValue else { return }
      scheduleRecoveryOnActivationIfNeeded()
    }
  }
  private var generation: Int = 0
  private var inFlightLoadTask: Task<Void, Never>?
  private var inFlightLoadTaskToken: Int = 0
  private var pendingRestartLoadTaskToken: Int?
  private let maxRestartRoundsPerSequence: Int = 5

  /// 获取一页项目的函数。
  private let fetcher: @MainActor (PageCursor) async throws -> PaginatedBatch<ItemType>

  #if TESTING
    /// 确定性地模拟取数返回后、分页器接收前发生的取消。
    var beforeBatchAcceptanceForTesting: (@MainActor () -> Void)?
  #endif

  /// 提前触发服务端缓存的图片 URL 函数；不会在 Apple TV 下载或解码图片。
  private let imageWarmURLsProvider: (@MainActor (ItemType) -> [URL])?

  /// 图片预热与错误通知都属于创建此列表的客户端。
  private weak var apiService: APIService?

  /// 处理新项目并将其合并到现有项目数组的函数。
  /// 如果添加了新的、唯一的内容，它应该返回 `true`。
  private let processor: @MainActor (inout [ItemType], [ItemType]) -> Bool

  /// 一个可选的闭包，用于在重置分页器时执行自定义逻辑。
  private var onReset: (() -> Void)?

  /// 一批新内容真正并入列表后回调，参数是本批并入的条目。
  /// 只在需要收集内容的实例上设置；空批次、重复批次与被取代的加载都不会触发。
  private let onPageLoaded: (@MainActor ([ItemType]) -> Void)?

  /// 从列表末尾开始触发加载更多的项目数。
  private let threshold: Int

  /// 提前触发服务端图片缓存的项数。如果未设定，默认为 threshold 的一半（向上取整）。
  private let imageWarmThreshold: Int

  /// 已经最高触发过 Warm 的项目索引，用于分批防抖并跳过不可见区。
  private var maxWarmedIndex: Int = -1

  // MARK: - 初始化

  /// 初始化一个新的分页器实例。
  /// - 参数:
  ///   - threshold: 触发加载更多的阈值。
  ///   - fetcher: 一个异步闭包，接收页码并返回一个 `ItemType` 数组。
  ///   - processor: 一个闭包，接收现有项目（`inout`）和新项目，
  ///                处理它们，并在添加了新内容时返回 `true`。
  ///   - onReset: 一个可选的闭包，用于在“重置”期间运行自定义的状态清除逻辑。
  /// 参数含内部类型，本 App 单模块使用，初始化器保持内部访问级别。
  convenience init(
    apiService: APIService,
    listID: UUID = UUID(),
    threshold: Int,
    fetcher: @escaping @MainActor (Int) async throws -> [ItemType],
    processor: @escaping @MainActor (inout [ItemType], [ItemType]) -> Bool,
    imageWarmURLsProvider: (@MainActor (ItemType) -> [URL])? = nil,
    imageWarmThreshold: Int? = nil,
    onReset: (() -> Void)? = nil,
    onPageLoaded: (@MainActor ([ItemType]) -> Void)? = nil
  ) {
    self.init(
      apiService: apiService,
      listID: listID,
      threshold: threshold,
      cursorFetcher: { cursor in PaginatedBatch(items: try await fetcher(cursor.page)) },
      processor: processor,
      imageWarmURLsProvider: imageWarmURLsProvider,
      imageWarmThreshold: imageWarmThreshold,
      onReset: onReset,
      onPageLoaded: onPageLoaded
    )
  }

  /// 偏移分页或接口返回总条数时使用：`fetcher` 拿到页码与偏移，偏移按此前各批实际返回的
  /// 条数推进。批次带 `total` 时，累计返回条数达到 total 即到底，不再多发一次空请求；
  /// `total` 缺失时仍按空批次判终。
  /// 注意：`advancePageCursor` / `rewindPageCursor` 只调整页码，不调整偏移，偏移分页不要使用。
  init(
    apiService: APIService,
    listID: UUID = UUID(),
    threshold: Int,
    cursorFetcher: @escaping @MainActor (PageCursor) async throws -> PaginatedBatch<ItemType>,
    processor: @escaping @MainActor (inout [ItemType], [ItemType]) -> Bool,
    imageWarmURLsProvider: (@MainActor (ItemType) -> [URL])? = nil,
    imageWarmThreshold: Int? = nil,
    onReset: (() -> Void)? = nil,
    onPageLoaded: (@MainActor ([ItemType]) -> Void)? = nil
  ) {
    self.listIdentity = GridListIdentity.make(id: listID)
    self.threshold = threshold
    self.fetcher = cursorFetcher
    self.processor = processor
    self.imageWarmURLsProvider = imageWarmURLsProvider
    self.apiService = apiService
    self.imageWarmThreshold = imageWarmThreshold ?? ((threshold + 1) / 2)
    self.onReset = onReset
    self.onPageLoaded = onPageLoaded
  }

  // MARK: - 公开接口

  /// 将分页器重置到其初始状态并加载第一页内容。
  /// 适用于初始加载或“下拉刷新”操作。
  public func refresh() async {
    guard !isRetired else { return }
    beginRefresh()
    await runLoadSequence()
  }

  /// 同步重置并进入首屏加载中，再在后台加载第一页；返回的任务结束即本轮加载结束。
  ///
  /// 调用返回时 `isFirstLoading` 已经是 true，界面不会在「已发起、任务还没跑起来」的间隙
  /// 看到既不在加载、也没有结果的状态。任务开始前被 `cancel()` 或再次刷新取代时不再加载。
  @discardableResult
  func startRefresh() -> Task<Void, Never> {
    guard !isRetired else { return Task {} }
    beginRefresh()
    let startGeneration = generation
    return Task { @MainActor [weak self] in
      guard let self, self.generation == startGeneration else { return }
      await self.runLoadSequence()
    }
  }

  /// 加载下一页内容。
  /// 适用于“加载更多”按钮或无限滚动功能。
  /// - 参数:
  ///   - currentItemId: 当前显示或聚焦的项目的 ID。如果提供，将根据 threshold 判断是否需要加载。
  public func loadMore(_ currentItemId: ItemType.ID? = nil) async {
    guard !isRetired else { return }
    if let currentItemId = currentItemId {
      guard let itemIndex = items.firstIndex(where: { $0.id == currentItemId }) else { return }

      if let provider = imageWarmURLsProvider {
        // 当滚动到达之前的 Warm 边界前一点时（预留 margin），才分批触发下一次请求。
        let warmMargin = max(1, imageWarmThreshold / 2)
        if itemIndex + warmMargin >= maxWarmedIndex {
          let start = max(itemIndex + 1, maxWarmedIndex + 1)
          let end = min(start + imageWarmThreshold, items.count)

          if start < end {
            let urlsToWarm = items[start..<end].flatMap { provider($0) }
            if !urlsToWarm.isEmpty, let apiService, apiService.isValid {
              let startGeneration = generation
              _ = await apiService.imageWarmer.warm(urlsToWarm)
              guard generation == startGeneration, !Task.isCancelled else { return }
            }
            maxWarmedIndex = end - 1
          }
        }
      }

      guard reachesLoadThreshold(currentItemId) else { return }
    }
    await runLoadSequence()
  }

  /// 触底判定：当前条目是否落在加载更多的触发区间里；不传 id 视为无条件触发。
  private func reachesLoadThreshold(_ currentItemId: ItemType.ID?) -> Bool {
    guard let currentItemId else { return true }
    guard let itemIndex = items.firstIndex(where: { $0.id == currentItemId }) else { return false }
    return itemIndex >= max(0, items.count - threshold)
  }

  /// 加载更多失败后由用户手动重试：清零连续失败计数，重新允许向后加载。
  ///
  /// 连续失败达到上限后 `hasMore` 会变成 false，移动焦点不再触发请求；网络恢复后需要这个入口。
  /// 只在当前处于错误状态时生效，成功到底时不会多发请求。
  public func retryAfterError() async {
    await retryAfterError(autoSettle: false)
  }

  /// 同步创建受代际约束的重试任务：任务真正开始时复核代际，
  /// 分页器已被替换（换搜索词、换分类）或取消后不再发请求。
  @discardableResult
  public func startRetryAfterError() -> Task<Void, Never> {
    guard !isRetired else { return Task {} }
    let startGeneration = generation
    return Task { @MainActor [weak self] in
      guard let self, self.generation == startGeneration else { return }
      await self.retryAfterError()
    }
  }

  private func retryAfterError(autoSettle: Bool) async {
    // 退役的分页器只作展示快照：不能在这里改写 `hasMore` 之类的加载状态。
    guard !isRetired, hasError, !isLoading else { return }
    consecutiveErrorCount = 0
    hasMore = true
    await runLoadSequence(autoSettle: autoSettle)
  }

  /// 触底加载：连续失败到上限、移动焦点不再自动加载后，下一次触底直接重试。
  ///
  /// 网格没有行尾重试入口，用它代替 `loadMore`。错误态同样只在触底时重试，不会因为焦点
  /// 落在更早的位置就多请求一次。
  ///
  /// 自动重试有冷却：同一次断网不会每次触底都重发，也不会反复弹同一条失败提示；冷却过后
  /// 再触底就能继续，网络恢复后不需要退出页面重进。
  public func loadMoreOrRetryAfterError(_ currentItemId: ItemType.ID? = nil) async {
    guard !isRetired else { return }
    if hasError, autoRetryCoolingDown { return }
    guard hasError, !hasMore else {
      await loadMore(currentItemId)
      return
    }
    guard !isLoading, reachesLoadThreshold(currentItemId) else { return }
    // 用户主动触发了一次自动重试：撤销已排的检查，避免同一轮排两次。
    pendingAutoRetryTask?.cancel()
    pendingAutoRetryTask = nil
    let startGeneration = generation
    lastAutoRetryAt = Date()
    await retryAfterError(autoSettle: true)
    guard generation == startGeneration else { return }
    if hasError, !hasMore, !isLoading {
      scheduleCooldownWakeUp()
    }
  }

  /// 同步创建受代际约束的触底加载任务：分页器被替换后，排队中的任务不会再启动。
  @discardableResult
  public func startLoadMoreOrRetryAfterError(_ currentItemId: ItemType.ID? = nil) -> Task<Void, Never> {
    let startGeneration = generation
    return Task { @MainActor [weak self] in
      guard let self, self.generation == startGeneration else { return }
      await self.loadMoreOrRetryAfterError(currentItemId)
    }
  }

  /// 冷却到期的一次性检查：用户停在最后一张卡片、不再产生焦点事件时也能恢复一次。
  /// 只排一次；这次再失败就停在错误终态，不会变成后台轮询。取消或换列表时停掉。
  private func scheduleCooldownWakeUp(immediate: Bool = false) {
    guard scheduledAutoRetryEnabled, pendingAutoRetryTask == nil, autoRetryCooldown > 0 else { return }
    let startGeneration = generation
    let delay: TimeInterval = immediate ? 0 : autoRetryCooldown
    pendingAutoRetryTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(delay))
      guard let self, !Task.isCancelled, self.generation == startGeneration else { return }
      self.pendingAutoRetryTask = nil
      guard self.scheduledAutoRetryEnabled, self.isAutoRetryWakeUpAllowed,
        self.hasError, !self.hasMore, !self.isLoading else { return }
      self.lastAutoRetryAt = Date()
      await SessionOperation.$isBackground.withValue(true) {
        await self.retryAfterError(autoSettle: true)
      }
    }
  }

  /// 页面重新活跃时，若仍停在错误终态且没有排期，补一次恢复检查。
  private func scheduleRecoveryOnActivationIfNeeded() {
    guard scheduledAutoRetryEnabled, pendingAutoRetryTask == nil,
      hasError, !hasMore, !isLoading
    else { return }
    scheduleCooldownWakeUp(immediate: true)
  }

  /// 自动重试的冷却期是否还没过。
  private var autoRetryCoolingDown: Bool {
    guard let lastAutoRetryAt else { return false }
    return Date().timeIntervalSince(lastAutoRetryAt) < autoRetryCooldown
  }

  /// 取消当前数据加载，并让已恢复的旧请求结果失效。
  public func cancel() {
    generation += 1
    pendingAutoRetryTask?.cancel()
    pendingAutoRetryTask = nil
    pendingRestartLoadTaskToken = nil
    inFlightLoadTask?.cancel()
    inFlightLoadTask = nil
    isLoading = false
    isFirstLoading = false
    isLoadingMore = false
  }

  /// 被新一轮搜索取代、只作为展示快照留在页面上的分页器。
  ///
  /// 卡片还能正常聚焦、进详情，但它不再加载下一页、也不再重试：
  /// `cancel()` 只停当前请求，之后触底仍会重新发起旧词的请求。
  @Published public private(set) var isRetired = false

  /// 退役：取消在途请求，并让后续的加载与重试全部失效。
  public func retire() {
    isRetired = true
    cancel()
  }

  /// 从服务端索引跳转到已核实的页。沿用正常的去重与发布，下一批是追加加载。
  func startFromPage(_ entries: [ItemType], hasMore: Bool) {
    guard !isRetired, !entries.isEmpty else { return }
    reset()
    page = 2
    sourceOffset = entries.count
    adoptItems(entries, hasMore: hasMore)
  }

  /// 把外部已经拿到的一批内容直接发布，不发起任何请求。
  ///
  /// 只用于**忽略页游标**的分页器：取数器自己维护上游页号，这里不推进 `page` / `sourceOffset`，
  /// 所以调用方必须保证下一次真正加载仍从正确的位置开始。
  /// 补上内容说明这一行已经恢复，错误态一并清掉，行尾不会同时出现“重试”。
  func adoptItems(_ newItems: [ItemType], hasMore: Bool) {
    guard !isRetired, !newItems.isEmpty else { return }
    lastLoadWasCancelled = false
    consecutiveErrorCount = 0
    clearErrorState()
    let countBefore = items.count
    _ = processor(&items, newItems)
    self.hasMore = hasMore
    if items.count > countBefore {
      onPageLoaded?(Array(items[countBefore...]))
    }
  }

  /// 就地换掉已加载的条目，不改变顺序、页游标和加载状态。
  func reviseItems(_ revise: (ItemType) -> ItemType) {
    guard !isRetired else { return }
    items = items.map(revise)
  }

  /// 自管游标的列表就地删减时保留分页状态。重新读完已展示的各页时，同时替换旧的终页结论。
  func replaceItems(with newItems: [ItemType], hasMore more: Bool? = nil) {
    guard !isRetired else { return }
    if let more {
      cancel()
      needsContinuation = false
      clearErrorState()
      total = nil
      sourceOffset = newItems.count
      // 请求方自己维护页码，这里只区分首屏与追加加载。
      page = max(2, page)
      duplicateBatchesInARow = 0
      consecutiveErrorCount = 0
      lastLoadWasCancelled = false
      lastAutoRetryAt = nil
      hasMore = more
    }
    items = newItems
  }

  /// 将下一次加载的页游标向后推进指定页数。
  /// 适用于外部已通过其它方式消费了最新若干页的场景（如增量轮询）。
  /// 仅调整游标，不触发实际请求。
  /// 注意：调用方若基于本方法改游标并取消/重启加载任务，需自行管理 UI 层的 isLoading 状态。
  public func advancePageCursor(by pages: Int) {
    guard pages > 0 else { return }
    if isLoading {
      requestRestartAfterInFlightCancellation()
    }
    page += pages
  }

  /// 将下一次加载的页游标向前回退指定页数。
  /// 适用于外部删除大量项目后，后续页整体前移的场景。
  /// 同时重置 hasMore，允许继续向后尝试加载。
  /// 注意：调用方若基于本方法改游标并取消/重启加载任务，需自行管理 UI 层的 isLoading 状态。
  public func rewindPageCursor(by pages: Int) {
    guard pages > 0 else { return }
    if isLoading {
      requestRestartAfterInFlightCancellation()
    }
    page = max(1, page - pages)
    hasMore = true
  }

  private func requestRestartAfterInFlightCancellation() {
    guard let runningTask = inFlightLoadTask else { return }
    pendingRestartLoadTaskToken = inFlightLoadTaskToken
    runningTask.cancel()
  }

  private func startLoadTask(autoSettle: Bool = false) -> (task: Task<Void, Never>, token: Int) {
    if let runningTask = inFlightLoadTask {
      return (runningTask, inFlightLoadTaskToken)
    }

    inFlightLoadTaskToken += 1
    let token = inFlightLoadTaskToken
    let task = Task { @MainActor [weak self] in
      guard let self else { return }
      await self.loadNextPage(autoSettle: autoSettle)
      if self.inFlightLoadTaskToken == token {
        self.inFlightLoadTask = nil
      }
    }
    inFlightLoadTask = task
    return (task, token)
  }

  private func runLoadSequence(autoSettle: Bool = false) async {
    // 退役的分页器只作展示快照：所有加载入口（含 refresh / loadMore / 各种重试）都收口在这里。
    guard !isRetired else { return }
    var restartRounds = 0

    while hasMore {
      let (task, token) = startLoadTask(autoSettle: autoSettle)
      await task.value

      let shouldRestart = consumeRestartAfterCancellationIfNeeded(for: token)
      guard shouldRestart else { break }

      restartRounds += 1
      if restartRounds >= maxRestartRoundsPerSequence {
        Logger.warning(
          "[Paginator] 达到单次加载序列最大重启次数 (\(maxRestartRoundsPerSequence))，停止继续重启"
        )
        break
      }
    }
  }

  // MARK: - 私有核心逻辑

  /// 核心加载逻辑。如果可能，获取并处理下一页。
  private func loadNextPage(autoSettle: Bool = false) async {
    guard hasMore, !isLoading, !Task.isCancelled else { return }

    let currentGeneration = generation
    lastLoadWasCancelled = false
    isLoading = true
    // 手动续载在本轮有进展或确认到底后才收起，等待、失败和取消都保留原入口。
    if page == 1 && !needsContinuation {
      isFirstLoading = true
    } else {
      isLoadingMore = true
    }

    // 仅在 generation 未变时清理（generation 变了说明 reset() 已清理）
    defer {
      if currentGeneration == generation {
        isFirstLoading = false
        isLoadingMore = false
        isLoading = false
      }
    }

    // 不是错误重试次数；用于跳过少量只包含已知项目的页面，继续向后寻找新内容。
    // 没有 total 时本轮连续两批都是已知项目就当作到底（无法判断后面还有没有）；
    // 有 total 时偏移每批都在前进，继续向后找，直到取到新内容、累计达到 total，
    // 或连续 `maxDuplicateBatchesTowardTotal` 批都是已知项目（上游异常地重复返回）才判到底，
    // 请求总量有界。
    let maxPagesToScanForNewContent = 2
    var pagesScannedForNewContent = 0
    var hasNewContent = false
    var currentError: Error? = nil

    while (total == nil
      ? pagesScannedForNewContent < maxPagesToScanForNewContent
      : duplicateBatchesInARow < maxDuplicateBatchesTowardTotal),
      hasMore, !hasNewContent
    {
      pagesScannedForNewContent += 1

      do {
        let batch = try await fetcher(PageCursor(page: page, offset: sourceOffset))
        let newItems = batch.items
        #if TESTING
          beforeBatchAcceptanceForTesting?()
        #endif

        // 挂起恢复后检查：generation 变化说明已被 reset，丢弃结果
        guard currentGeneration == generation, !Task.isCancelled else { return }

        consecutiveErrorCount = 0
        clearErrorState()

        if newItems.isEmpty {
          hasMore = batch.hasMore == true
          needsContinuation = hasMore
          return
        }

        let countBefore = items.count
        if processor(&self.items, newItems) {
          hasNewContent = true
          duplicateBatchesInARow = 0
          // 只有真正拿到新内容才算恢复；只收到重复批次不解冻自动重试的冷却。
          lastAutoRetryAt = nil
          if items.count > countBefore {
            onPageLoaded?(Array(items[countBefore...]))
          }
        } else {
          duplicateBatchesInARow += 1
        }

        page += 1
        // 按实际返回条数推进偏移；去重丢掉的条目在服务端仍占位，照样计入。
        sourceOffset += newItems.count
        currentError = nil

        if let more = batch.hasMore {
          hasMore = more
          if !more { break }
          if !hasNewContent && pagesScannedForNewContent >= maxPagesToScanForNewContent {
            needsContinuation = true
            return
          }
        }

        // 声明的总数比累计已返回的条数还少，说明这一批的 total 不可信（例如后端缺 total 时
        // 回填成本批条数），不能据此提前判到底，沿用此前的 total；真到底时由空批次判终。
        if let batchTotal = batch.total, batchTotal >= sourceOffset, total != batchTotal {
          total = batchTotal
        }

        // 累计返回条数达到后端声明的总数：到底了，不再多发一次空请求。
        if let total, sourceOffset >= total {
          hasMore = false
        }
      } catch {
        guard currentGeneration == generation, !Task.isCancelled else { return }
        if error is CancellationError {
          lastLoadWasCancelled = true
          return
        }
        Logger.error("Failed to load page \(page): \(error)")
        currentError = error
        consecutiveErrorCount += 1
        break
      }
    }

    if currentError == nil && needsContinuation { needsContinuation = false }
    if !hasNewContent && currentError == nil {
      // 有 total 时累计条数与空批次已在循环内判终；这里只剩连续重复达到上限一种情况。
      if total == nil {
        hasMore = false
      } else if duplicateBatchesInARow >= maxDuplicateBatchesTowardTotal {
        Logger.warning(
          "[Paginator] 连续 \(duplicateBatchesInARow) 批都是已加载的条目，累计 \(sourceOffset) 条未达 total，按到底处理"
        )
        hasMore = false
      }
    } else if let error = currentError {
      if !hasError {
        hasError = true
      }
      lastError = error
      if autoSettle {
        // 自动重试只给一次机会：失败就在执行请求的这个任务里收敛并重新计时，
        // 不留给外层补写，避免被别的触底请求抢在中间。
        lastAutoRetryAt = Date()
        hasMore = false
      } else if consecutiveErrorCount >= maxConsecutiveErrors {
        Logger.error("连续发生 \(consecutiveErrorCount) 次错误，停止后续加载")
        hasMore = false
        if let apiService {
          NotificationCenter.default.post(
            name: .paginatorDidReachErrorLimit, object: apiService,
            userInfo: loadFailureReason.map { [PaginatorFailureNotice.reasonKey: $0] })
        }
        // 首次进入错误终态就排一次恢复检查：只对显式开启定时重试的网格生效。
        scheduleCooldownWakeUp()
      }
    }
  }

  private func clearErrorState() {
    if hasError {
      hasError = false
    }
    if lastError != nil {
      lastError = nil
    }
  }

  private func consumeRestartAfterCancellationIfNeeded(for completedTaskToken: Int) -> Bool {
    guard pendingRestartLoadTaskToken == completedTaskToken else { return false }
    pendingRestartLoadTaskToken = nil
    return hasMore
  }

  /// 清空已加载内容并回到初始状态，不发请求。
  /// 内容已经不属于当前上下文时用（例如详情页换了季），避免旧条目和新标题、新请求混在一起。
  func clear() {
    reset()
  }

  private func beginRefresh() {
    reset()
    isFirstLoading = true
  }

  /// 重置分页器的状态，清除所有项目并重置标志。
  private func reset() {
    generation += 1
    pendingAutoRetryTask?.cancel()
    pendingAutoRetryTask = nil
    lastLoadWasCancelled = false
    listIdentity = listIdentity.advanced()
    pendingRestartLoadTaskToken = nil
    inFlightLoadTask?.cancel()
    inFlightLoadTask = nil
    items = []
    isLoading = false
    isFirstLoading = false
    isLoadingMore = false
    hasMore = true
    if total != nil {
      total = nil
    }
    clearErrorState()
    lastAutoRetryAt = nil
    page = 1
    sourceOffset = 0
    needsContinuation = false
    duplicateBatchesInARow = 0
    consecutiveErrorCount = 0
    maxWarmedIndex = -1
    onReset?()
  }
}
