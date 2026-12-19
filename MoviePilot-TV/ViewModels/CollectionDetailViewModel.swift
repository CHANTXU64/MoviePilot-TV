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
    preparedItems: [MediaInfo]? = nil
  ) {
    self.apiService = apiService
    var seenKeys = Set<String>()

    let session = apiService.sessionSnapshot()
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
      onPageLoaded: { @MainActor [apiService, session] items in
        // 迟到的页可能属于上一个会话：换了账号就别再写进当前账号的补全库。
        guard apiService.isSessionUnchanged(from: session),
          let profileKey = apiService.profileKey
        else { return }
        SearchSuggestionStore.shared.recordMedia(items, using: apiService, profileKey: profileKey)
      }
    )
    // 预备好的第一页不经过取页回调，单独交给搜索补全。
    if let preparedItems {
      SearchSuggestionStore.shared.recordMedia(preparedItems, using: apiService)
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
    guard !hasLoaded else {
      // 重新进入页面时，若首次成功返回空，则自动重试一次。
      if paginator.items.isEmpty, !paginator.isLoading, !paginator.hasError, !paginator.hasMore {
        await paginator.refresh()
      }
      return
    }
    hasLoaded = true
    await paginator.refresh()
  }
}
