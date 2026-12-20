import Combine
import Foundation

@MainActor
class CollectionDetailViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  let paginator: Paginator<MediaInfo>
  private let apiService: APIService
  private var cancellables = Set<AnyCancellable>()

  init(
    collectionId: Int, title: String, apiService: APIService,
    suggestionName: SuggestionName? = nil, preparedItems: [MediaInfo]? = nil
  ) {
    self.apiService = apiService
    var seenKeys = Set<String>()

    let collect = apiService.accountData.relatedMediaCollector()
    if let suggestionName {
      apiService.accountData.collectSuggestions([suggestionName], tier: .personal)
    }
    self.paginator = Paginator<MediaInfo>(
      apiService: apiService,
      threshold: 12,
      fetcher: { @MainActor [apiService] page in
        return try await apiService.fetchCollection(
          collectionId: collectionId, page: page, title: title)
      },
      processor: { @MainActor items, newItems in
        // 使用现有的去重逻辑
        let unique = MediaInfo.deduplicate(newItems, existingKeys: &seenKeys)
        if !unique.isEmpty {
          items.append(contentsOf: unique)
          return true
        }
        return false
      },
      imageWarmURLsProvider: { [apiService] item in
        [item.imageURLs(using: apiService).poster].compactMap(\.self)
      },
      preparedFirstPage: preparedItems,
      onReset: { @MainActor in
        seenKeys.removeAll()  // 重置时清空 seenKeys
      },
      onPageLoaded: collect
    )
    // 预备好的第一页不经过取页回调，单独交给搜索补全。
    if let preparedItems {
      collect(preparedItems)
    }
    // 网格在错误终态后由分页器按冷却补一次恢复检查。
    self.paginator.scheduledAutoRetryEnabled = true
    hasLoaded = preparedItems != nil

    self.paginator.objectWillChange
      .sink { [weak self] _ in
        self?.objectWillChange.send()
      }
      .store(in: &cancellables)
  }

  /// 页面可见性：被详情页覆盖或出栈时关掉定时恢复检查。
  func setPageActive(_ active: Bool) {
    paginator.isAutoRetryWakeUpAllowed = active
  }

  private var hasLoaded = false

  func loadInitialData() async {
    // 重新进入页面时，只有上次成功返回空才需要重试。
    if hasLoaded {
      guard paginator.items.isEmpty, !paginator.isLoading, !paginator.hasError, !paginator.hasMore else { return }
    }
    hasLoaded = true
    let finishBatch = apiService.accountData.beginDetailSuggestionBatch()
    defer { finishBatch?() }
    await paginator.refresh()
  }
}
