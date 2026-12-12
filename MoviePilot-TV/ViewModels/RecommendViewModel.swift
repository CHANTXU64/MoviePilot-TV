import Combine
import Foundation
import SwiftUI

// MARK: - 分类枚举
nonisolated enum RecommendCategory: String, CaseIterable, Identifiable, Sendable {
  case all = "全部"
  case movie = "电影"
  case tv = "电视剧"
  case anime = "动画"
  case chart = "榜单"
  case other = "其他"

  var id: String { rawValue }

  var icon: String {
    switch self {
    case .all: return AppSymbol.allCategories
    case .movie: return AppSymbol.movie
    case .tv: return AppSymbol.tv
    case .anime: return AppSymbol.anime
    case .chart: return AppSymbol.chart
    case .other: return AppSymbol.otherCategory
    }
  }
}

// MARK: - 货架定义
nonisolated struct RecommendShelf: Identifiable, Hashable, Sendable {
  let id: String  // API 路径
  let title: String
  let category: RecommendCategory

  func hash(into hasher: inout Hasher) {
    hasher.combine(id)
  }

  static func == (lhs: RecommendShelf, rhs: RecommendShelf) -> Bool {
    lhs.id == rhs.id
  }
}

// MARK: - ViewModel
@MainActor
class RecommendViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  @Published var selectedCategory: RecommendCategory = .all
  @Published var selectedShelf: RecommendShelf?
  @Published private(set) var paginator: Paginator<MediaInfo>?
  @Published private(set) var shelves: [RecommendShelf] = []
  @Published private(set) var enableConfig: [String: Bool] = [:]
  @Published private(set) var shelfOrder: [String] = []
  /// 推荐货架目录的加载状态；设置页据此提示失败并原地重试。
  @Published private(set) var sourceCatalogState: SourceCatalogState = .idle
  /// 设置页每次进入换一个会话编号，驱动 `.task(id:)` 重新拉目录。
  @Published private(set) var editingSessionID = 0

  private let apiService: APIService

  private var cancellables = Set<AnyCancellable>()
  private var paginatorCancellable: AnyCancellable?
  private var extraSourceSnapshot: [RecommendSourceDescriptor] = []

  nonisolated static let localConfigKey = "MP_RECOMMEND"
  nonisolated static let orderConfigKey = "MP_RECOMMEND_ORDER"

  // 所有货架配置
  nonisolated static let allShelves: [RecommendShelf] = [
    // 全部分类（流行趋势作为默认）
    RecommendShelf(id: "recommend/tmdb_trending", title: "流行趋势", category: .chart),

    // 电影分类
    RecommendShelf(id: "recommend/douban_showing", title: "正在热映", category: .movie),
    RecommendShelf(id: "recommend/tmdb_movies", title: "TMDB热门电影", category: .movie),
    RecommendShelf(id: "recommend/douban_movie_hot", title: "豆瓣热门电影", category: .movie),
    RecommendShelf(id: "recommend/douban_movies", title: "豆瓣最新电影", category: .movie),

    // 电视剧分类
    RecommendShelf(
      id: "recommend/tmdb_tvs?with_original_language=zh|en|ja|ko", title: "TMDB热门剧集",
      category: .tv),
    RecommendShelf(id: "recommend/douban_tv_hot", title: "豆瓣热门剧集", category: .tv),
    RecommendShelf(id: "recommend/douban_tvs", title: "豆瓣最新剧集", category: .tv),

    // 动画分类
    RecommendShelf(id: "recommend/bangumi_calendar", title: "每日番剧", category: .anime),
    RecommendShelf(id: "anilist/trending", title: "AniList 当前趋势", category: .anime),
    RecommendShelf(
      id: "anilist/popular-this-season", title: "AniList 本季热门", category: .anime),
    RecommendShelf(id: "recommend/douban_tv_animation", title: "豆瓣热门动画", category: .anime),

    // 榜单分类
    RecommendShelf(id: "recommend/douban_movie_top250", title: "豆瓣Top250", category: .chart),
    RecommendShelf(
      id: "recommend/douban_tv_weekly_chinese", title: "豆瓣华语口碑周榜", category: .chart),
    RecommendShelf(
      id: "recommend/douban_tv_weekly_global", title: "豆瓣全球口碑周榜", category: .chart),
  ]

  /// 按用户保存顺序排列的全量货架（设置页与推荐页共用）。
  var orderedShelves: [RecommendShelf] {
    let byID = Dictionary(uniqueKeysWithValues: shelves.map { ($0.id, $0) })
    return ContentOrdering.orderedVisibleIDs(stored: shelfOrder, current: shelves.map(\.id))
      .compactMap { byID[$0] }
  }

  /// 货架是否已是默认顺序；保存里还有已消失货架的位置时不算（见 `ContentOrdering.isDefault`）。
  var isDefaultShelfOrder: Bool {
    ContentOrdering.isDefault(stored: shelfOrder, current: shelves.map(\.id))
  }

  // 根据当前分类过滤的货架列表
  var filteredShelves: [RecommendShelf] {
    let enabledShelves = Self.enabledShelves(orderedShelves, enableConfig: enableConfig)
    if selectedCategory == .all {
      return enabledShelves
    }
    return enabledShelves.filter { $0.category == selectedCategory }
  }

  /// 按稳定 `shelf.id`（API 路径）过滤已启用的货架。
  /// 渲染/ForEach/焦点/取数都以 `id` 区分货架，开关配置也以 `id` 为键，否则两条
  /// 同名不同路径的货架会渲染成两行却共享一个开关值，无法表达“启用 A、停用 B”。
  nonisolated static func enabledShelves(
    _ shelves: [RecommendShelf],
    enableConfig: [String: Bool]
  ) -> [RecommendShelf] {
    shelves.filter { enableConfig[$0.id] == true }
  }

  var visibleCategories: [RecommendCategory] {
    Self.visibleCategories(shelves: shelves, enableConfig: enableConfig)
  }

  nonisolated static func visibleCategories(
    shelves: [RecommendShelf],
    enableConfig: [String: Bool]
  ) -> [RecommendCategory] {
    let categories = Set(
      shelves.lazy.filter { enableConfig[$0.id] == true }.map(\.category)
    )
    guard !categories.isEmpty else { return [] }
    return RecommendCategory.allCases.filter { $0 == .all || categories.contains($0) }
  }

  init(selectShelf: Bool = true, apiService: APIService) {
    self.apiService = apiService
    shelves = Self.allShelves
    enableConfig = Dictionary(uniqueKeysWithValues: Self.allShelves.map { ($0.id, true) })
    loadConfig()
    // 默认选中流行趋势
    // 当 selectedShelf 改变时，自动创建一个新的 Paginator 实例。
    // 保留 nil（不 compactMap）：全隐藏→重开同一货架的 X→nil→X 不会被去重吞掉，
    // 分页器生命周期由这条管道单一负责，nil 取消、非 nil 建立。
    $selectedShelf
      .removeDuplicates()
      .debounce(for: .milliseconds(100), scheduler: DispatchQueue.main)
      .sink { [weak self] shelf in
        guard let self else { return }
        guard let shelf else {
          self.paginator?.cancel()
          self.paginatorCancellable?.cancel()
          self.paginator = nil
          return
        }
        // debounce 陈旧触发时货架可能已被隐藏或随分类切换失效，就地重验。
        guard self.filteredShelves.contains(where: { $0.id == shelf.id }) else { return }
        self.setupPaginator(for: shelf)
      }
      .store(in: &cancellables)

    // 设置初始货架，这将触发上面的 sink
    guard selectShelf else { return }
    onCategoryChanged()
  }

  /// 页面是否在前台：切走 Tab 后不再执行已排的定时重试。
  private var isPageActive = true

  func setPageActive(_ active: Bool) {
    isPageActive = active
    paginator?.isAutoRetryWakeUpAllowed = active
  }

  private func setupPaginator(for shelf: RecommendShelf) {
    paginator?.cancel()
    paginatorCancellable?.cancel()
    guard apiService.accessPolicy.canRecommend else {
      paginator = nil
      return
    }

    var seenKeys = Set<String>()

    let newPaginator = Paginator<MediaInfo>(
      apiService: apiService,
      threshold: 24,
      fetcher: { @MainActor [apiService] page in
        try await apiService.fetchRecommend(path: shelf.id, page: page)
      },
      processor: { @MainActor currentItems, newItems in
        let uniqueNewItems = MediaInfo.deduplicate(newItems, existingKeys: &seenKeys)
        if uniqueNewItems.isEmpty {
          return false
        }
        currentItems.append(contentsOf: uniqueNewItems)
        return true
      },
      imageWarmURLsProvider: { [apiService] item in
        [item.imageURLs(using: apiService).poster].compactMap(\.self)
      },
      onReset: { @MainActor in
        seenKeys.removeAll()
      },
      onPageLoaded: { @MainActor [apiService] items in
        SearchSuggestionStore.shared.recordMedia(items, profileKey: apiService.profileKey)
      }
    )
    newPaginator.scheduledAutoRetryEnabled = true
    newPaginator.isAutoRetryWakeUpAllowed = isPageActive
    self.paginator = newPaginator

    // 桥接：paginator 内部变化 → ViewModel.objectWillChange
    paginatorCancellable = newPaginator.objectWillChange
      .sink { [weak self] _ in
        self?.objectWillChange.send()
      }

    newPaginator.startRefresh()
  }

  // 分类变更时自动选中第一个货架
  func onCategoryChanged() {
    // 这将触发 sink pipeline 来设置一个新的 Paginator
    selectFirstVisibleShelf()
  }

  private func selectFirstVisibleShelf() {
    selectedShelf = filteredShelves.first
    if selectedShelf == nil {
      paginator?.cancel()
      paginatorCancellable?.cancel()
      paginator = nil
    }
  }

  func saveEnableConfig(_ config: [String: Bool]) {
    enableConfig = config
    if let data = try? JSONEncoder().encode(enableConfig) {
      UserDefaults.standard.set(data, forKey: Self.localConfigKey)
    }
  }

  func saveShelfOrder(_ reorderedVisible: [String]) {
    let merged = ContentOrdering.persistOrder(stored: shelfOrder, reorderedVisible: reorderedVisible)
    shelfOrder = merged
    if let data = try? JSONEncoder().encode(merged) {
      UserDefaults.standard.set(data, forKey: Self.orderConfigKey)
    }
  }

  func resetShelfOrder() {
    shelfOrder = []
    UserDefaults.standard.removeObject(forKey: Self.orderConfigKey)
  }

  nonisolated static func storedShelfOrder(defaults: UserDefaults = .standard) -> [String] {
    guard let data = defaults.data(forKey: orderConfigKey) else { return [] }
    return (try? JSONDecoder().decode([String].self, from: data)) ?? []
  }

  func refreshSources(selectShelf: Bool = true) async {
    loadConfig()
    guard apiService.accessPolicy.canRecommend else { return }
    sourceCatalogState = .loading
    var loadedExtraSourcesSuccessfully = false
    do {
      let sources = try await apiService.fetchRecommendSources()
      // 页面已离开（.task 取消）时旧回包不得应用。
      guard !Task.isCancelled else { return }
      extraSourceSnapshot = sources
      loadedExtraSourcesSuccessfully = true
      sourceCatalogState = .loaded
    } catch {
      guard !Task.isCancelled else { return }
      // 保留最近成功快照，设置页据此提示失败并提供原地重试。
      Logger.error("动态推荐来源加载失败: \(error)")
      sourceCatalogState = .failed(APIError.readFailureText(error, fallback: "请检查网络或 MoviePilot 服务。"))
    }
    shelves = Self.mergedShelves(extras: extraSourceSnapshot)
    loadConfig()
    if loadedExtraSourcesSuccessfully {
      // 只有完整来源请求成功后才消费旧 title 键：把旧“共享开关”值平铺到本轮全部
      // 同名货架，再切换为稳定 id 持久化。失败时保留 title，供下次刷新继续迁移。
      let migrated = Self.migrateTitleKeys(in: enableConfig, shelves: shelves)
      if migrated != enableConfig {
        saveEnableConfig(migrated)
      }
    }
    guard selectShelf else { return }
    reconcileSelection()
    // 重新激活（非首次）时，若当前 shelf 处于成功空终态则自动重试一次，
    // 避免页面一直空白直到手动切换 shelf。
    if hasHandledFirstActivation {
      await refreshIfSuccessEmpty()
    }
    hasHandledFirstActivation = true
  }

  private var hasHandledFirstActivation = false

  /// 当前 shelf 处于“成功空终态”（空、无加载、无错误、无更多页）时重试一次。
  private func refreshIfSuccessEmpty() async {
    guard let paginator,
      paginator.items.isEmpty,
      !paginator.isLoading,
      !paginator.hasError,
      !paginator.hasMore
    else { return }
    await paginator.refresh()
  }

  func reloadLocalConfig() {
    loadConfig()
    reconcileSelection()
  }

  /// 换一次进入会话：设置页的 `.task(id:)` 取消旧请求并重新拉目录（进入页面与失败重试共用）。
  func restartEditingSession() {
    editingSessionID += 1
    sourceCatalogState = .idle
  }

  private func reconcileSelection() {
    if !visibleCategories.contains(selectedCategory) {
      selectedCategory = visibleCategories.first ?? .all
    }
    if selectedShelf == nil || !filteredShelves.contains(where: { $0.id == selectedShelf?.id }) {
      selectFirstVisibleShelf()
    }
  }

  nonisolated static func mergedShelves(
    extras: [RecommendSourceDescriptor]
  ) -> [RecommendShelf] {
    var result = allShelves
    var paths = Set(result.map(\.id))
    for source in extras where paths.insert(source.api_path).inserted {
      result.append(
        RecommendShelf(
          id: source.api_path,
          title: source.name,
          category: category(for: source.type)
        ))
    }
    return result
  }

  nonisolated static func category(for type: String) -> RecommendCategory {
    switch type.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "电影", "電影", "movies": .movie
    case "电视剧", "電視劇", "tv shows": .tv
    case "动画", "動漫", "动漫", "動畫", "anime": .anime
    case "榜单", "榜單", "rankings": .chart
    default: .other
    }
  }

  /// 把旧版本以可重复 `shelf.title` 为键的本地配置迁移到稳定 `shelf.id`：
  /// - 键已是当前货架的 id → 原样保留；
  /// - 键是某货架的 title 且唯一 → 改写为该货架的 id（保留原开关值）；
  /// - 键是多个同名货架共用的 title → 把旧共享值平铺到每个同名 id 后删除 title 键
  ///   （还原旧“一键控全部”行为，用户之后可独立拆分）；
  /// - 其余未知键（暂无法解析的旧 title / 已消失货架的 id）→ 原样保留，不做破坏性删除。
  /// - `consumeMatchedTitles == false` → 只复制到当前已知 id，保留 title 供稍后加载的动态来源继承。
  nonisolated static func migrateTitleKeys(
    in raw: [String: Bool],
    shelves: [RecommendShelf],
    consumeMatchedTitles: Bool = true
  ) -> [String: Bool] {
    var idsByTitle: [String: [String]] = [:]
    let presentIDs = Set(shelves.map(\.id))
    for shelf in shelves {
      idsByTitle[shelf.title, default: []].append(shelf.id)
    }
    var out = raw
    for (key, value) in raw {
      guard !presentIDs.contains(key), let ids = idsByTitle[key], !ids.isEmpty else { continue }
      for id in ids where out[id] == nil {
        out[id] = value
      }
      if consumeMatchedTitles {
        out.removeValue(forKey: key)
      }
    }
    return out
  }

  nonisolated static func storedEnableConfig(
    defaults: UserDefaults = .standard
  ) -> [String: Bool]? {
    guard let data = defaults.data(forKey: localConfigKey) else { return nil }
    return try? JSONDecoder().decode([String: Bool].self, from: data)
  }

  private func loadConfig() {
    var config: [String: Bool]
    if let stored = Self.storedEnableConfig() {
      // 来源尚未完整加载时暂留旧 title 键，让随后出现的同名来源继承开关。
      config = Self.migrateTitleKeys(in: stored, shelves: shelves, consumeMatchedTitles: false)
    } else {
      UserDefaults.standard.removeObject(forKey: Self.localConfigKey)
      config = Dictionary(uniqueKeysWithValues: Self.allShelves.map { ($0.id, true) })
    }

    // 插件来源默认显示；已保存的关闭选择优先，旧版内置货架的缺省语义保持不变。
    let builtInIDs = Set(Self.allShelves.map(\.id))
    let addedBuiltInIDs: Set<String> = ["anilist/trending", "anilist/popular-this-season"]
    for shelf in shelves
    where !builtInIDs.contains(shelf.id) || addedBuiltInIDs.contains(shelf.id) {
      if config[shelf.id] == nil { config[shelf.id] = true }
    }
    enableConfig = config
    shelfOrder = Self.storedShelfOrder()
  }
}
