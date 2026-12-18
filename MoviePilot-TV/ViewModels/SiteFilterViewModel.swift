import Combine
import Foundation

@MainActor
class SiteFilterViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  enum Preference {
    case resource
    case subtitle
  }

  /// nil 跟随各自的默认设置；空集合显式选择全部站点；非空集合由两种搜索共用。
  @Published var selectedSites: Set<Int>? = nil
  // 同一作用域内刷新时继续使用上次的列表。换账号、撤权或版本改变来源后不再沿用。
  @Published private var loaded: (scope: SearchSiteScope, source: AccessPolicy.SearchSiteSource, namespace: String)?
  var siteScope: SearchSiteScope {
    get {
      guard let loaded, loaded.namespace == apiService.session.imageNamespace,
        loaded.source == apiService.accessPolicy.searchSiteSource else { return .unavailable }
      return loaded.scope.limited(to: apiService.session)
    }
    set { loaded = (newValue, apiService.accessPolicy.searchSiteSource, apiService.session.imageNamespace) }
  }
  var availableSites: [Site] { siteScope.sites }
  var hasLoadedSites: Bool { siteScope.range != .unavailable }
  // 只统计等待者来显示加载状态，重入者也必须能接收结果。请求的合并与取消由会话缓存处理。
  private var siteWaiters = 0
  @Published private(set) var isLoadingSites = false
  @Published private(set) var siteLoadError: String?

  private let apiService: APIService
  private var versionObservation: AnyCancellable?

  init(apiService: APIService) {
    self.apiService = apiService
    versionObservation = apiService.backendVersionChanges.sink { [weak self] _ in
      guard let self, let loaded, loaded.source != self.apiService.accessPolicy.searchSiteSource else { return }
      // 由可见页面观察来源变化并发起刷新，后台页面只撤下旧范围。
      self.loaded = nil
    }
  }

  func loadSites(onSuccess: ((SearchSiteScope) -> Void)? = nil) async {
    guard apiService.accessPolicy.canSearchResources else {
      clearLoadedSites()
      return
    }
    guard !Task.isCancelled else { return }
    let snapshot = apiService.sessionSnapshot()
    siteWaiters += 1
    if siteWaiters == 1 { isLoadingSites = true }
    siteLoadError = nil
    defer {
      siteWaiters -= 1
      if siteWaiters == 0 { isLoadingSites = false }
    }
    do {
      let scope = try await apiService.fetchSearchableSites()
      try apiService.validateSessionSnapshot(snapshot)
      siteLoadError = nil
      siteScope = scope
      normalizeSelectedSites()
      onSuccess?(siteScope)
    } catch is CancellationError {
      if !apiService.accessPolicy.canSearchResources {
        clearLoadedSites()
      }
    } catch {
      guard apiService.isSessionUnchanged(from: snapshot), !Task.isCancelled else { return }
      siteLoadError = APIError.readFailureText(error, fallback: "站点加载失败，请重试。")
      Logger.error("Failed to load sites: \(error)")
    }
  }

  var siteButtonLabel: String {
    guard let selectedSites else { return "默认" }
    if selectedSites.isEmpty {
      return "全部站点"
    } else if selectedSites.count == 1 {
      return availableSites.first { selectedSites.contains($0.id) }?.name ?? "1 个站点"
    } else {
      return "\(selectedSites.count) 个站点"
    }
  }

  var sitesString: String? { sitesString(for: .resource) }

  /// 只在请求时解析默认值，不让焦点或搜索类型改变页面上的共享选择。
  func sitesString(for preference: Preference) -> String? {
    let sites: Set<Int>
    if let selectedSites {
      sites = selectedSites
    } else {
      let defaults = switch preference {
      case .resource: SystemViewModel.currentDefaultSearchSites(apiService: apiService)
      case .subtitle: SystemViewModel.currentDefaultSubtitleSearchSites(apiService: apiService)
      }
      sites = siteScope.normalized(defaults)
    }
    return siteScope.query(for: sites)
  }

  func normalizeSelectedSites() {
    guard let selectedSites else { return }
    let normalized = siteScope.normalized(selectedSites)
    if normalized != selectedSites {
      self.selectedSites = normalized
    }
  }

  private func clearLoadedSites() {
    loaded = nil
    selectedSites = nil
    siteLoadError = nil
  }
}
