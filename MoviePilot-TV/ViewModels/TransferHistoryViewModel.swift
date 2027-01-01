import Combine
import Foundation

private enum TransferHistoryMutationValidation: Equatable {
  case valid
  case changed
  case unavailable(String)
  case cancelled
}

private enum TransferHistoryMutationValidationError: Error {
  case incompletePagination
}

@MainActor
class TransferHistoryViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  // MARK: - Published Properties

  @Published var items: [TransferHistory] = []
  @Published var isFirstLoading: Bool = false
  @Published var isLoadingMore: Bool = false
  @Published private(set) var isDeleting = false
  @Published private(set) var isValidatingMutation = false
  @Published var errorMessage: String?
  @Published private(set) var listLoadError: String?
  @Published var mutationRetryMessage: String?
  @Published var isSelectionMode: Bool = false
  @Published var selectedIds: Set<Int> = []
  @Published var searchText: String = ""
  @Published private(set) var statusFilter: Bool?
  @Published var storageDict: [String: String] = [:]

  // AI 重新整理相关状态
  @Published var aiRedoingIds: Set<Int> = []
  @Published var aiRedoProgressText: String = ""
  @Published var isAiRedoing: Bool = false
  private var aiRedoTask: Task<Void, Never>?

  var isAiRedoEnabled: Bool {
    apiService.settings?.isAiRedoEnabled == true
  }

  var isMutatingHistory: Bool {
    isDeleting || isAiRedoing || isValidatingMutation
  }

  /// 删除、AI 整理进行中时加载框里的说明。
  var mutationProgressText: String {
    if isValidatingMutation { return "正在确认整理记录…" }
    return isDeleting ? "正在删除整理记录…" : aiRedoProgressText
  }

  // MARK: - Private State

  private var paginator: Paginator<TransferHistory>!
  private var fetcher: (Int) async throws -> TransferHistoryResponse
  private var queryGeneration = 0
  private var cancellables = Set<AnyCancellable>()
  private var batchDeleteTask: Task<Void, Never>?
  private let apiService: APIService
  // 后端固定每页条数，供轮询游标推进/回退统一计算。
  private let pageSize = 20
  // mutation 前取全表快照时使用的正数分页；v3.2.12 起后端拒绝 count<=0。
  private let mutationValidationPageSize = 100
  // 与 Paginator threshold 保持一致，基于可见列表位置触发 loadMore。
  private let loadMoreThreshold = 8
  // Paginator 当前维护的分页数据层（按页追加）。
  private var paginatorItems: [TransferHistory] = []
  // 轮询拉到的最新数据层（插在列表头部）。
  private var prependedItems: [TransferHistory] = []
  // 已删除项目的屏蔽集，避免旧页回流到 UI。
  private var deletedIds: Set<Int> = []
  // 新增累计计数器：每累计满一页，推进一次分页游标。
  private var pendingInsertionShiftCount: Int = 0
  // 删除累计计数器：每累计满一页，回退一次分页游标。
  private var pendingDeletionShiftCount: Int = 0

  init(apiService: APIService) {
    self.apiService = apiService
    // 使用局部变量 api 避免在初始化 dataManager 时捕获 self
    let pageSize = self.pageSize
    let api = apiService
    self.fetcher = { page in
      try await api.fetchTransferHistory(
        page: page,
        count: pageSize,
        title: nil)
    }
    configurePaginator()
  }

  private func configurePaginator() {
    paginator?.cancel()

    // 初始化 Paginator
    self.paginator = Paginator<TransferHistory>(
      apiService: apiService,
      threshold: loadMoreThreshold,
      fetcher: { [weak self] page in
        guard let self else { return [] }
        let response = try await self.fetcher(page)
        return response.list
      },
      processor: { items, newItems in
        var existingIds = Set(items.map(\.id))
        let uniqueNewItems = newItems.filter { existingIds.insert($0.id).inserted }
        if !uniqueNewItems.isEmpty {
          items.append(contentsOf: uniqueNewItems)
          return true
        }
        return false
      },
      onReset: { [weak self] in
        guard let self else { return }
        self.paginatorItems = []
        self.rebuildItems()
      }
    )
    syncWithPaginator()
  }

  private func syncWithPaginator() {
    cancellables.forEach { $0.cancel() }
    cancellables.removeAll()
    paginator.$lastError
      .map { failure in
        failure.map { APIError.listFailureReason($0, content: "整理历史") ?? "整理历史暂时不可用，请稍后重试。" }
      }
      .sink { [weak self] in self?.listLoadError = $0 }
      .store(in: &cancellables)
    paginator.$items
      .sink { [weak self] newItems in
        guard let self else { return }
        self.paginatorItems = newItems
        self.rebuildItems()
      }
      .store(in: &cancellables)
  }

  enum FilterChange {
    case search
    case status(Bool?)
  }

  func search(with text: String, change: FilterChange = .search) {
    guard !isMutatingHistory else { return }
    let keyword = text.trimmingCharacters(in: .whitespacesAndNewlines)
    let shortcut = apiService.backendEndpoints.transferHistoryStatusKeyword(keyword)
    // 提交旧版状态指令时选中对应菜单项，直接操作菜单时以新选择为准。
    let status = switch change {
    case .search: shortcut ?? statusFilter
    case .status(let selected): selected
    }
    let title = keyword.isEmpty || shortcut != nil ? nil : keyword
    queryGeneration += 1
    searchText = shortcut == nil ? text : ""
    statusFilter = status
    guard apiService.accessPolicy.canViewHistory else {
      clearForRestrictedUser()
      return
    }
    let api = apiService
    let pageSize = self.pageSize
    self.fetcher = { page in
      try await api.fetchTransferHistory(
        page: page,
        count: pageSize,
        title: title, status: status)
    }
    resetDynamicState(clearDeletedIds: true)
    configurePaginator()

    let generation = queryGeneration
    Task { [weak self] in
      guard let self, generation == queryGeneration else { return }
      await refresh()
    }
  }

  private func handle(error: Error) {
    let errorDescription = "操作失败: " + APIError.failureText(error, fallback: error.localizedDescription)
    Logger.error(errorDescription)
    errorMessage = errorDescription
  }

  @discardableResult
  func refresh() async -> Bool {
    guard !isMutatingHistory else { return false }
    await performAuthoritativeRefresh()
    return true
  }

  private func performAuthoritativeRefresh() async {
    // 与搜索切换相同：权威刷新开始后，之前已在途的增量结果一律失效。
    queryGeneration += 1
    let generation = queryGeneration
    errorMessage = nil
    isLoadingMore = false
    guard apiService.accessPolicy.canViewHistory else {
      clearForRestrictedUser()
      return
    }
    isFirstLoading = true
    defer {
      if generation == queryGeneration { isFirstLoading = false }
    }

    let sessionSnapshot = apiService.sessionSnapshot()
    resetDynamicState(clearDeletedIds: true)
    await loadStorages(generation: generation)
    guard !Task.isCancelled, generation == queryGeneration,
      apiService.isSessionUnchanged(from: sessionSnapshot) else { return }
    await paginator.refresh()
  }

  func cancelRefresh() {
    queryGeneration += 1
    paginator.cancel()
    isFirstLoading = false
    isLoadingMore = false
  }

  /// 历史记录里的 `src_storage`/`dest_storage` 可能是实例 ID，也可能仍是旧类型别名。
  /// 两种键都建映射，与 Web 转移历史同一规则；同名实例优先按 ID 命中。
  nonisolated static func storageNames(_ storages: [StorageConf]) -> [String: String] {
    var dict = [String: String]()
    for storage in storages {
      if let id = storage.id, !id.isEmpty { dict[id] = storage.name }
      if dict[storage.type] == nil { dict[storage.type] = storage.name }
    }
    return dict
  }

  private func loadStorages(generation: Int) async {
    guard apiService.accessPolicy.canViewHistory else {
      storageDict = [:]
      return
    }
    do {
      let storages = try await apiService.fetchStoragesOptions()
      guard !Task.isCancelled, generation == queryGeneration, apiService.accessPolicy.canViewHistory else { return }
      storageDict = Self.storageNames(storages)
    } catch is CancellationError {
      return
    } catch {
      Logger.error("[TransferHistoryViewModel] Failed to load storages: \(error.localizedDescription)")
    }
  }

  private func clearForRestrictedUser() {
    paginator.cancel()
    isFirstLoading = false
    isLoadingMore = false
    listLoadError = nil
    storageDict = [:]
    paginatorItems = []
    resetDynamicState(clearDeletedIds: true)
  }

  func loadMore(currentItemId: TransferHistory.ID) async {
    guard !isMutatingHistory else { return }
    errorMessage = nil
    guard apiService.accessPolicy.canViewHistory else { return }
    guard !isLoadingMore else { return }

    // 以“展示层”位置判断是否触底，避免 focus 落在 prependedItems 时被 Paginator 忽略。
    guard let focusedIndex = items.firstIndex(where: { $0.id == currentItemId }) else { return }
    let thresholdIndex = max(0, items.count - loadMoreThreshold)
    guard focusedIndex >= thresholdIndex else { return }

    isLoadingMore = true
    let generation = queryGeneration
    defer {
      if generation == queryGeneration { isLoadingMore = false }
    }

    applyPendingDeletionCursorShiftBeforeLoadMore()
    await paginator.loadMore(nil)
  }

  func captureMutationSession() -> APIServiceSessionSnapshot {
    apiService.sessionSnapshot()
  }

  func deleteHistory(
    item: TransferHistory,
    deleteSource: Bool,
    deleteDest: Bool,
    sourceSession: APIServiceSessionSnapshot
  ) async {
    errorMessage = nil
    mutationRetryMessage = nil
    guard apiService.isSessionUnchanged(from: sourceSession),
      apiService.accessPolicy.canViewHistory, !isMutatingHistory
    else { return }
    isDeleting = true
    defer { isDeleting = false }

    await withValidatedTargets([item], from: sourceSession) {
      do {
        guard apiService.isSessionUnchanged(from: sourceSession) else {
          throw CancellationError()
        }
        let result = try await apiService.deleteTransferHistory(
          item: item,
          deleteSource: deleteSource,
          deleteDest: deleteDest)
        guard apiService.isSessionUnchanged(from: sourceSession) else {
          throw CancellationError()
        }

        if result.success {
          markDeleted(id: item.id)
          pendingDeletionShiftCount += 1
        } else {
          errorMessage = result.message ?? "删除失败 (id: \(item.id))"
        }
      } catch is CancellationError {
        return
      } catch {
        handle(error: error)
      }
    }
  }

  func toggleSelection(id: Int) {
    guard !isMutatingHistory else { return }
    if selectedIds.contains(id) {
      selectedIds.remove(id)
    } else {
      selectedIds.insert(id)
    }
  }

  func selectAll() {
    guard !isMutatingHistory else { return }
    selectedIds = Set(items.map { $0.id })
  }

  func deselectAll() {
    guard !isMutatingHistory else { return }
    selectedIds.removeAll()
  }

  /// 只移除指定记录的选择，保留其他已选项（整理等动作收尾时不清用户新选）。
  func deselect(ids: [Int]) {
    guard !isMutatingHistory else { return }
    selectedIds.subtract(Set(ids))
    if selectedIds.isEmpty {
      isSelectionMode = false
    }
  }

  /// 在展示确认时冻结完整记录，确保确认数量和最终删除始终消费同一批次。
  func selectedItemsSnapshot() -> [TransferHistory] {
    items.filter { selectedIds.contains($0.id) }
  }

  func deleteSelected(
    items itemsToDelete: [TransferHistory],
    deleteSource: Bool,
    deleteDest: Bool,
    sourceSession: APIServiceSessionSnapshot
  ) {
    errorMessage = nil
    mutationRetryMessage = nil
    guard apiService.isSessionUnchanged(from: sourceSession),
      apiService.accessPolicy.canViewHistory, !isMutatingHistory,
      batchDeleteTask == nil, !itemsToDelete.isEmpty
    else { return }

    isDeleting = true
    // 批删任务由 ViewModel 持有；页面退出后仍按确认快照完成，不回读实时列表。
    batchDeleteTask = Task { [self] in
      await performDeleteSelected(
        items: itemsToDelete,
        deleteSource: deleteSource,
        deleteDest: deleteDest,
        sourceSession: sourceSession
      )
    }
  }

  private func performDeleteSelected(
    items itemsToDelete: [TransferHistory],
    deleteSource: Bool,
    deleteDest: Bool,
    sourceSession: APIServiceSessionSnapshot
  ) async {
    defer {
      isDeleting = false
      batchDeleteTask = nil
    }
    guard apiService.isSessionUnchanged(from: sourceSession) else { return }
    await withValidatedTargets(itemsToDelete, from: sourceSession) {
      var deletedCount = 0
      var failures: [String] = []
      var stopReason: String?
      for item in itemsToDelete {
        let id = item.id
        do {
          guard apiService.isSessionUnchanged(from: sourceSession) else { return }
          let result = try await apiService.deleteTransferHistory(
            item: item,
            deleteSource: deleteSource,
            deleteDest: deleteDest)
          guard apiService.isSessionUnchanged(from: sourceSession) else { return }

          if result.success {
            markDeleted(id: id)
            deletedCount += 1
          } else {
            failures.append(result.message ?? "id: \(id)")
          }
        } catch is CancellationError {
          break
        } catch let error as OwnershipUnconfirmed {
          switch error {
          case .pending: stopReason = "账号归属待核对，已停止删除剩余记录"
          case .credentialChanged: stopReason = "登录凭据已刷新，已停止删除剩余记录"
          case .firstVerified: stopReason = "账号已核实，已停止删除剩余记录，请重新操作"
          }
          break
        } catch APIError.writeNotSent {
          // 这一条没有执行。凭据已换，剩余记录按原核对结果继续删会越过新凭据的核对。
          stopReason = "登录已自动恢复，id: \(id) 及剩余记录没有删除，请再操作一次"
          break
        } catch {
          failures.append("id: \(id)，" + APIError.failureText(error, fallback: error.localizedDescription))
        }
      }

      if let message = Self.batchDeleteFailureMessage(failures, stopReason: stopReason) { errorMessage = message }

      pendingDeletionShiftCount += deletedCount

      if selectedIds.isEmpty {
        isSelectionMode = false
      }
    }
  }

  /// 只带第一条的原因：原因里常有完整路径，全部列出会超出屏幕。没删掉的记录仍在列表里选中。
  private static func batchDeleteFailureMessage(_ failures: [String], stopReason: String?) -> String? {
    guard let first = failures.first else { return stopReason.map { "部分记录删除失败：" + $0 } }
    let summary = "\(failures.count) 条记录删除失败" + (failures.count > 1 ? "，第一条：" : "：") + first
    return [summary, stopReason].compactMap(\.self).joined(separator: "。")
  }

  /// 手动/批量整理在真正提交前复用同一校验；失败提示由当前 Sheet 呈现。
  func validateBeforeReorganize(
    items expectedItems: [TransferHistory],
    sourceSession: APIServiceSessionSnapshot
  ) async throws -> String? {
    guard apiService.isSessionUnchanged(from: sourceSession),
      apiService.accessPolicy.canViewHistory, !isMutatingHistory, !expectedItems.isEmpty
    else {
      throw CancellationError()
    }

    isValidatingMutation = true
    defer { isValidatingMutation = false }
    let validation = await validateMutationTargets(
      expectedItems,
      sourceSession: sourceSession
    )
    if validation == .cancelled {
      throw CancellationError()
    }
    return await validationFailureMessage(for: validation)
  }

  /// 在同一次补核之后获取目标指纹。校验完成到整批提交结束之间不再等下一轮补核。
  @discardableResult
  private func withValidatedTargets(
    _ items: [TransferHistory], from session: APIServiceSessionSnapshot, perform: () async -> Void
  ) async -> Bool {
    do {
      return try await apiService.withVerifiedMutation {
        let validation = await validateMutationTargets(items, sourceSession: session)
        guard validation == .valid else {
          mutationRetryMessage = await validationFailureMessage(for: validation)
          return false
        }
        await perform()
        return true
      }
    } catch is CancellationError {
      return false
    } catch {
      mutationRetryMessage = APIError.failureText(error, fallback: error.localizedDescription)
      return false
    }
  }

  private func validateMutationTargets(
    _ expectedItems: [TransferHistory],
    sourceSession: APIServiceSessionSnapshot
  ) async -> TransferHistoryMutationValidation {
    guard !expectedItems.isEmpty,
      apiService.isSessionUnchanged(from: sourceSession)
    else { return .cancelled }
    do {
      let currentItemsByID = try await fetchTransferHistoryForMutationValidation(
        expectedItems: expectedItems,
        sourceSession: sourceSession
      )
      guard apiService.isSessionUnchanged(from: sourceSession) else { return .cancelled }

      let allTargetsAreCurrent = expectedItems.allSatisfy { expectedItem in
        guard let currentItem = currentItemsByID[expectedItem.id] else { return false }
        return expectedItem.hasSameMutationFingerprint(as: currentItem)
      }
      return allTargetsAreCurrent ? .valid : .changed
    } catch is CancellationError {
      return .cancelled
    } catch {
      Logger.error("Failed to validate transfer history before mutation: \(error)")
      return .unavailable("服务器记录有未知变化，请重试。")
    }
  }

  /// 只为待操作记录取当前指纹；找到全部目标即停，避免无意义扫描整张表。
  /// 分页只用于定位目标，不把多页结果拼成“完整快照”。
  private func fetchTransferHistoryForMutationValidation(
    expectedItems: [TransferHistory],
    sourceSession: APIServiceSessionSnapshot
  ) async throws -> [Int: TransferHistory] {
    let targetIDs = Set(expectedItems.map(\.id))
    var remainingIDs = targetIDs
    var itemsByID: [Int: TransferHistory] = [:]
    var seenIDs = Set<Int>()
    var expectedTotal: Int?
    var page = 1
    var maxPages = 1

    while page <= maxPages {
      let response = try await apiService.fetchTransferHistory(
        page: page,
        count: mutationValidationPageSize,
        title: nil
      )
      guard apiService.isSessionUnchanged(from: sourceSession), !Task.isCancelled else {
        throw CancellationError()
      }

      if let expectedTotal, response.total != expectedTotal {
        throw TransferHistoryMutationValidationError.incompletePagination
      }
      if expectedTotal == nil {
        expectedTotal = response.total
        maxPages = max(
          1,
          (response.total + mutationValidationPageSize - 1) / mutationValidationPageSize + 1
        )
      }

      for item in response.list {
        guard seenIDs.insert(item.id).inserted else {
          throw TransferHistoryMutationValidationError.incompletePagination
        }
        if remainingIDs.remove(item.id) != nil {
          itemsByID[item.id] = item
        }
      }

      if remainingIDs.isEmpty {
        return itemsByID
      }
      if response.list.isEmpty {
        if seenIDs.count >= (expectedTotal ?? 0) {
          return itemsByID
        }
        throw TransferHistoryMutationValidationError.incompletePagination
      }

      // 已按 total 看完全部记录，目标仍不在其中：交给上层按“记录已变化”处理。
      if let expectedTotal, seenIDs.count >= expectedTotal {
        return itemsByID
      }
      page += 1
    }

    throw TransferHistoryMutationValidationError.incompletePagination
  }

  private func validationFailureMessage(
    for validation: TransferHistoryMutationValidation
  ) async -> String? {
    switch validation {
    case .valid, .cancelled:
      return nil
    case .changed:
      await performAuthoritativeRefresh()
      return "服务器记录有未知变化，请重试。"
    case .unavailable(let message):
      return message
    }
  }

  // MARK: - Polling Helpers

  func fetchLatest() async {
    guard apiService.accessPolicy.canViewHistory, !isMutatingHistory else { return }
    let sessionSnapshot = apiService.sessionSnapshot()
    let pollGeneration = queryGeneration
    let pollFetcher = fetcher
    do {
      var allNewItems: [TransferHistory] = []
      var currentPage = 1
      let maxPagesToFetch = 5  // Safeguard to prevent infinite loops

      let firstPageResponse = try await pollFetcher(1)
      guard pollGeneration == queryGeneration,
        apiService.isSessionUnchanged(from: sessionSnapshot)
      else { return }
      var fetchedItems = firstPageResponse.list

      let existingIds = Set(items.map { $0.id }).union(deletedIds)

      // 只有遇到已知项、空页或不满页才视为找到已知边界；
      // 扫满上限仍无边界时不得提交不完整前缀或推进游标。
      var reachedKnownBoundary = false

      while true {
        if fetchedItems.isEmpty {
          reachedKnownBoundary = true
          break
        }

        var foundExistingItem = false
        var newItemsOnThisPage: [TransferHistory] = []
        for item in fetchedItems {
          if existingIds.contains(item.id) {
            foundExistingItem = true
            break
          }
          newItemsOnThisPage.append(item)
        }

        allNewItems.append(contentsOf: newItemsOnThisPage)

        if foundExistingItem || fetchedItems.count < pageSize {
          reachedKnownBoundary = true
          break
        }

        currentPage += 1
        if currentPage > maxPagesToFetch {
          break
        }
        let nextPageResponse = try await pollFetcher(currentPage)
        guard pollGeneration == queryGeneration,
          apiService.isSessionUnchanged(from: sessionSnapshot)
        else { return }
        fetchedItems = nextPageResponse.list
      }

      guard reachedKnownBoundary else {
        // 超过扫描上限仍未遇到已知项：回退权威顺序刷新，避免漏掉第 101 条及以后。
        await performAuthoritativeRefresh()
        return
      }

      // 首屏失败后，轮询也能确认列表确实为空。
      guard !Task.isCancelled else { return }
      if items.isEmpty, listLoadError != nil { listLoadError = nil }
      if !allNewItems.isEmpty {
        guard pollGeneration == queryGeneration,
          apiService.isSessionUnchanged(from: sessionSnapshot)
        else { return }
        let knownIds = Set(prependedItems.map(\.id))
          .union(paginatorItems.map(\.id))
          .union(deletedIds)
        let acceptedItems = allNewItems.filter { !knownIds.contains($0.id) }
        if !acceptedItems.isEmpty {
          prependedItems.insert(contentsOf: acceptedItems, at: 0)
          rebuildItems()
          applyInsertionCursorShift(forInsertedCount: acceptedItems.count)
        }
      }
    } catch {
      Logger.error("[TransferHistoryDataManager] Polling failed: \(error.localizedDescription)")
    }
  }

  func removeItem(where predicate: (TransferHistory) -> Bool) {
    let ids = Set(items.filter(predicate).map(\.id))
    guard !ids.isEmpty else { return }
    deletedIds.formUnion(ids)
    prependedItems.removeAll(where: { ids.contains($0.id) })
    selectedIds.subtract(ids)
    rebuildItems()
    pendingDeletionShiftCount += ids.count
  }

  private func markDeleted(id: Int) {
    deletedIds.insert(id)
    prependedItems.removeAll(where: { $0.id == id })
    selectedIds.remove(id)
    rebuildItems()
  }

  private func resetDynamicState(clearDeletedIds: Bool) {
    prependedItems.removeAll()
    selectedIds.removeAll()
    isSelectionMode = false
    pendingInsertionShiftCount = 0
    pendingDeletionShiftCount = 0
    if clearDeletedIds {
      deletedIds.removeAll()
    }
    rebuildItems()
  }

  private func applyPendingDeletionCursorShiftBeforeLoadMore() {
    guard pendingDeletionShiftCount > 0 else { return }
    // 删除后列表前移：即使不足一页，也至少需要回退 1 页来补齐可能被跨页移动的条目。
    let rewindPages = Int(ceil(Double(pendingDeletionShiftCount) / Double(pageSize)))
    guard rewindPages > 0 else { return }
    paginator.rewindPageCursor(by: rewindPages)
    pendingDeletionShiftCount = 0
  }

  private func applyInsertionCursorShift(forInsertedCount count: Int) {
    guard count > 0 else { return }
    pendingInsertionShiftCount += count
    // 仅按整页推进，避免 1...pageSize-1 的新增导致跳页丢数据。
    let shiftPages = pendingInsertionShiftCount / pageSize
    guard shiftPages > 0 else { return }
    paginator.advancePageCursor(by: shiftPages)
    pendingInsertionShiftCount %= pageSize
  }

  private func rebuildItems() {
    // 常态快路径：无动态增量、无删除屏蔽时直接复用分页层。
    if prependedItems.isEmpty, deletedIds.isEmpty {
      items = paginatorItems
      syncSelectionToVisibleItems(items)
      return
    }

    // 仅有删除屏蔽时，走一次过滤即可。
    if prependedItems.isEmpty {
      let merged = paginatorItems.filter { !deletedIds.contains($0.id) }
      items = merged
      syncSelectionToVisibleItems(merged)
      return
    }

    var merged: [TransferHistory] = []
    merged.reserveCapacity(prependedItems.count + paginatorItems.count)

    if deletedIds.isEmpty {
      var seenIds = Set<Int>()
      seenIds.reserveCapacity(prependedItems.count)

      for item in prependedItems where seenIds.insert(item.id).inserted {
        merged.append(item)
      }

      for item in paginatorItems where seenIds.insert(item.id).inserted {
        merged.append(item)
      }
    } else {
      var seenIds = Set<Int>()
      seenIds.reserveCapacity(prependedItems.count + paginatorItems.count)

      for item in prependedItems {
        guard !deletedIds.contains(item.id), seenIds.insert(item.id).inserted else { continue }
        merged.append(item)
      }

      for item in paginatorItems {
        guard !deletedIds.contains(item.id), seenIds.insert(item.id).inserted else { continue }
        merged.append(item)
      }
    }

    items = merged
    syncSelectionToVisibleItems(merged)
  }

  private func syncSelectionToVisibleItems(_ visibleItems: [TransferHistory]) {
    // 无选择时直接返回，避免不必要的 Set 构建。
    guard !selectedIds.isEmpty else {
      if isSelectionMode {
        isSelectionMode = false
      }
      return
    }

    let visibleIds = Set(visibleItems.map(\.id))
    selectedIds.formIntersection(visibleIds)
    if selectedIds.isEmpty {
      isSelectionMode = false
    }
  }

  // MARK: - AI Reorganize

  func triggerAiRedo(
    for item: TransferHistory,
    sourceSession: APIServiceSessionSnapshot
  ) async {
    await triggerAiRedo(
      for: [item],
      useBatchEndpoint: false,
      sourceSession: sourceSession
    )
  }

  func triggerBatchAiRedo(
    for items: [TransferHistory],
    sourceSession: APIServiceSessionSnapshot
  ) async {
    await triggerAiRedo(
      for: items,
      useBatchEndpoint: true,
      sourceSession: sourceSession
    )
  }

  private func triggerAiRedo(
    for items: [TransferHistory],
    useBatchEndpoint: Bool,
    sourceSession: APIServiceSessionSnapshot
  ) async {
    errorMessage = nil
    mutationRetryMessage = nil
    guard apiService.isSessionUnchanged(from: sourceSession),
      apiService.accessPolicy.canViewHistory
    else { return }
    guard !isMutatingHistory else { return }
    var seenIds = Set<Int>()
    let pendingItems = items.filter {
      seenIds.insert($0.id).inserted && !aiRedoingIds.contains($0.id)
    }
    let pendingIds = pendingItems.map(\.id)
    guard !pendingIds.isEmpty else { return }
    guard isAiRedoEnabled else {
      errorMessage = "AI 助手未启用"
      return
    }

    isAiRedoing = true
    aiRedoProgressText = "正在确认整理记录…"
    let started = await withValidatedTargets(pendingItems, from: sourceSession) {
      startAiRedo(pendingIds: pendingIds, useBatchEndpoint: useBatchEndpoint, sourceSession: sourceSession)
    }
    if !started { isAiRedoing = false }
  }

  private func startAiRedo(pendingIds: [Int], useBatchEndpoint: Bool, sourceSession: APIServiceSessionSnapshot) {
    for id in pendingIds {
      aiRedoingIds.insert(id)
    }
    aiRedoProgressText = "正在启动 AI 整理…"

    aiRedoTask?.cancel()
    aiRedoTask = Task { @MainActor in
      let result: (progressKey: String, acceptedIds: [Int])
      do {
        try apiService.validateSessionSnapshot(sourceSession)
        if useBatchEndpoint {
          result = try await apiService.aiRedoTransferHistories(ids: pendingIds)
        } else {
          result = try await apiService.aiRedoTransferHistory(id: pendingIds[0])
        }
        try apiService.validateSessionSnapshot(sourceSession)
      } catch {
        aiRedoingIds.subtract(pendingIds)
        isAiRedoing = !aiRedoingIds.isEmpty
        guard !(error is CancellationError), !Task.isCancelled,
          apiService.isSessionUnchanged(from: sourceSession) else { return }
        if APIError.WriteFailure(error) == .unknown { apiService.sessionScope.libraryContentChanged(.files) }
        errorMessage = Self.aiRedoSubmissionFailure(error)
        return
      }

      aiRedoingIds.subtract(Set(pendingIds).subtracting(result.acceptedIds))
      if useBatchEndpoint {
        selectedIds.subtract(result.acceptedIds)
        if selectedIds.isEmpty { isSelectionMode = false }
      }

      // 取得受理回执后，只跟踪进度和刷新列表。进度连接中断不能推断提交失败。
      let message = await followAiRedo(progressKey: result.progressKey, sourceSession: sourceSession)
      aiRedoingIds.subtract(result.acceptedIds)
      isAiRedoing = !aiRedoingIds.isEmpty
      if apiService.isSessionUnchanged(from: sourceSession) { apiService.sessionScope.libraryContentChanged(.files) }
      guard !Task.isCancelled, apiService.isSessionUnchanged(from: sourceSession) else { return }
      await refresh()
      guard !Task.isCancelled, apiService.isSessionUnchanged(from: sourceSession) else { return }
      errorMessage = message
    }
  }

  private static func aiRedoSubmissionFailure(_ error: Error) -> String {
    let fallback: String
    switch error {
    case APIError.serverMessage, APIError.httpStatus, APIError.confirmedForbidden, APIError.authenticationChallenge:
      fallback = error.localizedDescription
    case is AuthenticationRecoveryFailure:
      fallback = "登录验证失败，这次操作没有执行。"
    default:
      fallback = "AI 整理失败"
    }
    let feedback = APIError.failureText(error, fallback: fallback)
    if case APIError.httpStatus = error, feedback != fallback {
      return APIError.serverReasonPrefix(error) + feedback
    }
    return feedback
  }

  private func followAiRedo(progressKey: String, sourceSession: APIServiceSessionSnapshot) async -> String? {
    let interrupted = "AI 整理已提交，进度连接中断，请刷新整理历史查看结果。"
    do {
      for try await event in apiService.progressStream(progressKey: progressKey) {
        try Task.checkCancellation()
        try apiService.validateSessionSnapshot(sourceSession)
        if let text = event.text_i18n ?? event.text { aiRedoProgressText = text }
        if event.enable == false {
          return event.data?.success == false ? (event.data?.localizedError ?? "AI 整理失败") : nil
        }
        if event.type == "error" { return event.localizedMessage ?? "AI 整理失败" }
        if event.type == "done" { return nil }
      }
    } catch is CancellationError {
      return nil
    } catch {
      let cause = (error as? AuthenticationRecoveryFailure)?.underlying ?? error
      if case APIError.confirmedForbidden = cause {
        return "AI 整理已提交，无法读取进度（\(cause.localizedDescription)），请刷新整理历史查看结果。"
      }
      if let apiError = cause as? APIError, apiError.configurationFailure != nil {
        return "AI 整理已提交，无法读取进度。" + apiError.localizedDescription
      }
    }
    return interrupted
  }
}
