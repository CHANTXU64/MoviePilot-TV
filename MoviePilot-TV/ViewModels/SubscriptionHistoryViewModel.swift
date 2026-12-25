import Combine
import Foundation

/// 订阅页的「历史」：已完成的订阅，电视剧和电影各一份，按完成时间从新到旧往下翻。
@MainActor
final class SubscriptionHistoryViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  private struct List {
    let reader: SubscriptionHistoryReader
    let paginator: Paginator<SubscriptionHistoryRecord>

    init(type: SubscriptionHistoryType, apiService: APIService) {
      reader = SubscriptionHistoryReader(type: type, apiService: apiService)
      paginator = reader.makePaginator()
    }
  }

  /// 当前类型的卡片。
  @Published private(set) var cards: [SubscriptionCardItem] = []
  /// 删掉正停着的卡片后，焦点该去的那张；空表示不用管。
  @Published private(set) var focusTarget: String?
  @Published private var selectedType = SubscriptionHistoryType.tv
  private var lastFocusedID: String?

  private let apiService: APIService
  private let now: () -> Date
  private let tvList: List
  private let movieList: List
  /// 空表示读不到，不能当成「没有任务」。
  private var downloads: [SubscriptionDownloadTask]?
  private var resubscribingRecords: Set<Int> = []
  private var deletingRecords: Set<Int> = []
  private var cancellables = Set<AnyCancellable>()

  init(apiService: APIService, now: @escaping () -> Date = Date.init) {
    self.apiService = apiService
    self.now = now
    tvList = List(type: .tv, apiService: apiService)
    movieList = List(type: .movie, apiService: apiService)
    for type in SubscriptionHistoryType.allCases {
      let paginator = list(for: type).paginator
      paginator.objectWillChange
        .sink { [weak self] in self?.objectWillChange.send() }
        .store(in: &cancellables)
      paginator.$items.dropFirst()
        .sink { [weak self] items in
          guard let self, type == self.type else { return }
          publishCards(items)
        }
        .store(in: &cancellables)
    }
  }

  /// 当前账号能看的类型。
  var types: [SubscriptionHistoryType] {
    SubscriptionHistoryType.allCases.filter { apiService.accessPolicy.canViewSubscriptionList(for: $0.rawValue) }
  }

  var type: SubscriptionHistoryType {
    let types = types
    return types.contains(selectedType) ? selectedType : types.first ?? selectedType
  }

  private var list: List { list(for: type) }
  private func list(for type: SubscriptionHistoryType) -> List {
    switch type {
    case .tv: tvList
    case .movie: movieList
    }
  }

  var listIdentity: GridListIdentity { list.paginator.listIdentity }
  /// 还没开始读时也算在读，不闪一下空态。
  var isLoading: Bool { list.paginator.isFirstLoading || !list.reader.hasStarted }
  var isLoadingMore: Bool { list.paginator.isLoadingMore }
  var hasError: Bool { list.paginator.hasError }
  var failureReason: String? { list.paginator.loadFailureReason }

  func card(id: String) -> SubscriptionCardItem? { cards.first { $0.id == id } }

  func cardFocused(_ id: String) {
    lastFocusedID = id
    if focusTarget != nil { focusTarget = nil }
  }

  // MARK: - 读取

  func select(_ type: SubscriptionHistoryType) {
    guard type != self.type else { return }
    selectedType = type
    renewListIdentity()
    publishCards(list.paginator.items)
  }

  /// 从订阅或日历切过来时调用，原因见 `Paginator.renewListIdentity()`。
  func renewListIdentity() { list.paginator.renewListIdentity() }

  func updateDownloads(_ value: [SubscriptionDownloadTask]?) {
    guard downloads != value else { return }
    downloads = value
    publishCards(list.paginator.items)
  }

  /// 每次进来时调用。第一次从头读；之后第一页以服务器为准，再往后翻出来的和位置都留着。
  func load() async {
    guard apiService.accessPolicy.canViewSubscriptionList(for: type.rawValue) else { return }
    let list = list
    if !list.reader.hasStarted {
      list.reader.hasStarted = true
      await list.paginator.startRefresh().value
      return
    }
    // 过了零点「今天」要变成「昨天」。
    publishCards(list.paginator.items)
    guard !list.paginator.isLoading else { return }
    let session = apiService.sessionSnapshot()
    do {
      guard let page = try await list.reader.firstPage(),
        apiService.isSessionUnchanged(from: session), !list.paginator.isLoading
      else { return }
      // 第一页没读到过，现在读得到了才重新读：还读不到时「重试」一直留在原处，焦点不丢。
      if list.paginator.hasError, list.paginator.items.isEmpty {
        list.paginator.startRefresh()
        return
      }
      guard let records = list.reader.merge(page, into: list.paginator.items) else {
        list.paginator.startRefresh()
        return
      }
      // 不满一页即服务端全部记录，同步收口 `hasMore` 与此前翻页遗留的错误态。
      let isEnd = page.receivedCount < SubscriptionHistoryReader.pageSize
      let itemsChanged = records.map(\.id) != list.paginator.items.map(\.id)
      if itemsChanged || (isEnd && (list.paginator.hasMore || list.paginator.hasError)) {
        list.paginator.editItems(hasMore: isEnd ? false : nil, clearsError: isEnd) {
          if itemsChanged { $0 = records }
        }
      }
    } catch {
      guard !(error is CancellationError) else { return }
      Logger.debug("更新订阅历史失败: \(error)")
    }
  }

  func loadMore(_ id: String?) {
    list.paginator.startLoadMoreOrRetryAfterError(id.flatMap { id in cards.first { $0.id == id }?.history?.id })
  }

  func retry() { list.paginator.startRefresh() }

  /// 没在看这一类时停掉它出错后的定时重试。
  func setActive(_ active: Bool, for type: SubscriptionHistoryType) {
    list(for: type).paginator.isAutoRetryWakeUpAllowed = active
  }

  private func publishCards(_ records: [SubscriptionHistoryRecord]) {
    let today = SubscriptionCalendarClock.key(for: now())
    let newCards = records.map { SubscriptionCardItem(history: $0, downloads: downloads, today: today) }
    if cards != newCards { cards = newCards }
  }

  // MARK: - 操作

  /// 按记录里的设置重新订阅，历史记录还在。同一条正在提交时返回 false。
  func resubscribe(_ record: SubscriptionHistoryRecord) async throws -> Bool {
    guard resubscribingRecords.insert(record.id).inserted else { return false }
    defer { resubscribingRecords.remove(record.id) }
    let session = apiService.sessionSnapshot()
    _ = try await apiService.resubscribe(record)
    try apiService.validateSessionSnapshot(session)
    NotificationCenter.default.post(name: .subscriptionDidUpdate, object: nil)
    NotificationCenter.default.post(name: .subscriptionSaveDidComplete, object: apiService)
    return true
  }

  /// 只删记录，不影响下载任务和已下载的文件。同一条正在删时什么都不做。
  func delete(_ record: SubscriptionHistoryRecord) async throws -> (success: Bool, message: String?) {
    let targetList =
      [tvList, movieList].first { $0.paginator.items.contains { $0.id == record.id } }
      ?? SubscriptionHistoryType(rawValue: record.subscribe.type).map(list(for:))
    guard let list = targetList else { return (false, nil) }
    guard deletingRecords.insert(record.id).inserted else { return (true, nil) }
    defer { deletingRecords.remove(record.id) }
    let session = apiService.sessionSnapshot()
    do {
      let result = try await apiService.deleteSubscriptionHistory(id: record.id)
      try apiService.validateSessionSnapshot(session)
      if result.success { remove(record, from: list) }
      return result
    } catch {
      // 不知道删没删掉，或者在别处已经删了，重新读一遍。
      let isGone = (error as? APIError)?.isNotFound == true
      if isGone || APIError.WriteFailure(error) == .unknown, !(error is CancellationError),
        apiService.isSessionUnchanged(from: session) { list.paginator.startRefresh() }
      throw error
    }
  }

  private func remove(_ record: SubscriptionHistoryRecord, from list: List) {
    if let index = cards.firstIndex(where: { $0.history?.id == record.id }), lastFocusedID == cards[index].id {
      // 焦点落在补上来的那张；删的是最后一张就往前一张。
      focusTarget = (index + 1 < cards.count ? cards[index + 1] : index > 0 ? cards[index - 1] : nil)?.id
    }
    list.reader.recordRemoved()
    list.paginator.editItems { $0.removeAll { $0.id == record.id } }
    // 读到的都删完了，后面还有记录或此前翻页出错未确认到底时重新读一遍。
    if list.paginator.items.isEmpty, list.paginator.hasMore || list.paginator.hasError {
      list.paginator.startRefresh()
    }
  }
}

/// 读一种类型的历史。接口按页给，删掉记录后后面的整体前移，所以自己记着读到第几条，不用分页器的页码。
@MainActor
private final class SubscriptionHistoryReader {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  static let pageSize = 30
  /// 异常反代或损坏分页持续返回已知页时的兜底上限，同时留足空间跳过服务端批量新增的几十页。
  private static let maxDuplicatePages = 20

  var hasStarted = false
  private let type: SubscriptionHistoryType
  private let apiService: APIService
  /// 服务器上已经读过的条数。
  private var readCount = 0
  private var removedCount = 0
  private var resetCount = 0
  /// 删掉的也留着：删除前就发出的请求还可能把它带回来。
  private var knownIDs = Set<Int>()

  init(type: SubscriptionHistoryType, apiService: APIService) {
    self.type = type
    self.apiService = apiService
  }

  func makePaginator() -> Paginator<SubscriptionHistoryRecord> {
    let paginator = Paginator<SubscriptionHistoryRecord>(
      apiService: apiService,
      threshold: 24,
      cursorFetcher: { @MainActor cursor in try await self.nextBatch(after: cursor.offset) },
      processor: { @MainActor items, newItems in
        let fresh = newItems.filter { self.knownIDs.insert($0.id).inserted }
        items.append(contentsOf: fresh)
        return !fresh.isEmpty
      },
      onReset: { @MainActor in
        self.readCount = 0
        self.resetCount += 1
        self.knownIDs.removeAll()
      }
    )
    // 网格在错误终态后由分页器按冷却补一次恢复检查。
    paginator.scheduledAutoRetryEnabled = true
    return paginator
  }

  func recordRemoved() {
    readCount = max(0, readCount - 1)
    removedCount += 1
  }

  /// `loadedCount` 是此前各批返回的条数，用来告诉分页器这一批之后已经到底。
  private func nextBatch(after loadedCount: Int) async throws -> PaginatedBatch<SubscriptionHistoryRecord> {
    var duplicatePages = 0
    while true {
      let page = readCount / Self.pageSize + 1
      let removedBefore = removedCount
      let result = try await apiService.fetchSubscriptionHistory(type: type, page: page, count: Self.pageSize)
      try Task.checkCancellation()
      // 等待期间删掉的可能还算在这一页里，按没算往回退：多读几条重复的，不漏。
      readCount = max(0, (page - 1) * Self.pageSize + result.receivedCount - (removedCount - removedBefore))
      let fresh = result.records.filter { !knownIDs.contains($0.id) }
      let isLast = result.receivedCount < Self.pageSize
      if isLast || !fresh.isEmpty {
        return PaginatedBatch(items: fresh, total: isLast ? loadedCount + fresh.count : nil)
      }
      duplicatePages += 1
      if duplicatePages >= Self.maxDuplicatePages {
        Logger.warning("[SubscriptionHistory] 连续 \(duplicatePages) 页都是已加载的记录，停止继续翻页")
        return PaginatedBatch(items: [], total: loadedCount)
      }
    }
  }

  /// 重读第一页。等待期间删过记录或重新刷新过时返回空：这一页可能已过期，下次进来再读。
  func firstPage() async throws -> SubscriptionHistoryPage? {
    let removedBefore = removedCount
    let resetBefore = resetCount
    let page = try await apiService.fetchSubscriptionHistory(type: type, page: 1, count: Self.pageSize)
    try Task.checkCancellation()
    return removedCount == removedBefore && resetCount == resetBefore ? page : nil
  }

  /// 第一页换成服务器上的：新完成的排到最前，在别处删掉的去掉；再往后的接着用。
  /// 返回空表示和已读的接不上，要从头读。
  func merge(_ page: SubscriptionHistoryPage, into items: [SubscriptionHistoryRecord]) -> [SubscriptionHistoryRecord]? {
    let ids = Set(page.records.map(\.id))
    var older: ArraySlice<SubscriptionHistoryRecord> = []
    // 不满一页就是全部，后面不会再有。
    if page.receivedCount == Self.pageSize {
      guard let last = items.lastIndex(where: { ids.contains($0.id) }) else { return nil }
      older = items[(last + 1)...]
      guard older.isEmpty || page.records.last?.id == items[last].id else { return nil }
    }
    readCount = page.receivedCount + older.count
    knownIDs.formUnion(ids)
    return page.records + older
  }
}
