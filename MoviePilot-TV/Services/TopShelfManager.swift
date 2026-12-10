import Combine
import Foundation
import TVServices
import UIKit

enum TopShelfSyncStatus: Equatable {
  case unavailable
  case disabled
  case waitingForSession
  case waitingForConfiguration
  case syncing
  case ready
  case failed(String)
}

private enum TopShelfPreparationError: Error {
  case emptyDetail
}

@MainActor
final class TopShelfManager: ObservableObject {
  typealias RecommendationFetcher = @MainActor (String) async throws -> [MediaInfo]
  typealias ImageFetcher = @MainActor (URL) async throws -> TopShelfImageResource
  typealias SourceFetcher = @MainActor () async throws -> [RecommendSourceDescriptor]
  typealias DetailFetcher = @MainActor (MediaInfo) async throws -> MediaInfo
  typealias CollectionFetcher = @MainActor (MediaInfo) async throws -> [MediaInfo]

  static let selectionDefaultsKey = "MP_TOP_SHELF_SELECTION"
  static let selectionDisabledDefaultsKey = "MP_TOP_SHELF_DISABLED"
  private static let explorationDefaultsKey = "MP_TOP_SHELF_EXPLORATION"
  static let maximumItems = TopShelfSnapshot.maximumItems

  @Published private(set) var selection: TopShelfSelection?
  @Published private(set) var status: TopShelfSyncStatus
  @Published private(set) var shelves = RecommendViewModel.allShelves
  /// v2 后端没有成对媒体身份，货架详情取不到，不开放主屏货架；设置页据此隐藏入口。
  @Published private(set) var isAvailableForCurrentBackend = true
  /// 最近一次为货架取到的媒体列表。搜索页的热门行只读这份数据，不自己发请求。
  @Published private(set) var publishedShelfMedia: [MediaInfo] = []
  @Published private(set) var publishedShelfTitle: String?

  var savedExploration: ExploreConfiguration? {
    if let exploration = selection?.exploration { return exploration }
    guard let data = defaults.data(forKey: Self.explorationDefaultsKey) else { return nil }
    return try? JSONDecoder().decode(ExploreConfiguration.self, from: data)
  }

  private let manager: SessionManager
  private var apiService: APIService { manager.current }
  private var settingsObservation: AnyCancellable?
  private var backendVersionObservation: AnyCancellable?
  private weak var observedService: APIService?
  private let store: TopShelfSharedStore?
  private let defaults: UserDefaults
  private let fetchRecommendations: RecommendationFetcher?
  private let fetchSubscriptionShares: RecommendationFetcher?
  private let fetchImage: ImageFetcher?
  private let fetchSources: SourceFetcher?
  private let fetchDetail: DetailFetcher?
  private let fetchCollection: CollectionFetcher?
  private let fetchBackgroundImage: ImageFetcher?
  private let storeToken: @MainActor (String, String) -> Bool
  private let notifyChange: @MainActor () -> Void
  private let now: @MainActor () -> Date
  private var selectionRevision: UInt64 = 0
  private var isExplicitlyDisabled: Bool
  private var refreshTask: Task<Void, Never>?
  private var cancellables = Set<AnyCancellable>()
  private var started = false
  private var isSynchronizationDeferred = false
  private var refreshPending = false
  private var sourceSessionID: String?
  /// 直接调用 `refreshNow()` 时也要读所属客户端的设置。换账号后旧客户端仍可能存活，
  /// 不能用它的后端版本或图片配置为新账号生成货架。
  private var currentSessionSettings: GlobalSettings? { apiService.loadedSettings }

  init(
    manager: SessionManager,
    store: TopShelfSharedStore? = TopShelfSharedStore.appGroupStore(),
    defaults: UserDefaults = .standard,
    fetchSources: SourceFetcher? = nil,
    fetchRecommendations: RecommendationFetcher? = nil,
    fetchSubscriptionShares: RecommendationFetcher? = nil,
    fetchDetail: DetailFetcher? = nil,
    fetchCollection: CollectionFetcher? = nil,
    fetchImage: ImageFetcher? = nil,
    fetchBackgroundImage: ImageFetcher? = nil,
    storeToken: @escaping @MainActor (String, String) -> Bool = { token, sessionID in
      TopShelfCredentials.save(token, sessionID: sessionID)
    },
    notifyChange: @escaping @MainActor () -> Void = {
      TVTopShelfContentProvider.topShelfContentDidChange()
    },
    now: @escaping @MainActor () -> Date = Date.init
  ) {
    self.manager = manager
    self.store = store
    self.defaults = defaults
    self.fetchSources = fetchSources
    self.fetchRecommendations = fetchRecommendations
    self.fetchSubscriptionShares = fetchSubscriptionShares
    self.fetchDetail = fetchDetail
    self.fetchCollection = fetchCollection
    self.fetchImage = fetchImage
    self.fetchBackgroundImage = fetchBackgroundImage
    self.storeToken = storeToken
    self.notifyChange = notifyChange
    self.now = now

    let saved = Self.loadSelection(defaults: defaults)
    let isExplicitlyDisabled = defaults.bool(forKey: Self.selectionDisabledDefaultsKey)
    let initialSelection =
      isExplicitlyDisabled
      ? nil
      : TopShelfSelectionPolicy.resolve(
        saved: saved,
        shelves: RecommendViewModel.allShelves
      )
    self.isExplicitlyDisabled = isExplicitlyDisabled
    selection = initialSelection
    status =
      store == nil
      ? .unavailable : (initialSelection == nil ? .disabled : .waitingForSession)
  }

  deinit {
    refreshTask?.cancel()
  }

  func start(refreshImmediately: Bool = true) {
    guard !started else { return }
    started = true
    manager.sessions.sink { [weak self] state in
      guard let self else { return }
      let initial = self.observedService == nil
      if self.observedService !== self.apiService {
        self.observedService = self.apiService
        // 切换客户端时一并换掉订阅。当前值由下方 `handleSessionChange` 处理。
        self.settingsObservation = self.apiService.$settings.dropFirst().sink { [weak self] settings in
          self?.handleSettingsChange(settings)
        }
        self.backendVersionObservation = self.apiService.backendVersionChanges.sink { [weak self] _ in
          self?.updateBackendAvailability()
        }
      }
      if !initial, state.canMaintainAccount, self.isAvailableForCurrentBackend,
        let settings = self.currentSessionSettings, let published = try? self.store?.loadState(),
        published.selection == self.selection, self.isSelectionPermitted(in: state),
        published.refreshConfiguration == self.refreshConfiguration(for: state, settings: settings)
      {
        // 只更新扩展下次请求用的凭据。配置、账号和选择没变，保留本次同步及其发布资格。
        self.updateRefreshConfiguration(for: state)
        return
      }
      self.handleSessionChange(state, scheduleRefresh: !initial || refreshImmediately)
    }.store(in: &cancellables)
  }

  func select(_ newSelection: TopShelfSelection?) {
    applySelection(newSelection, explicitlyDisabled: newSelection == nil)
  }

  func setSynchronizationDeferred(_ deferred: Bool) {
    guard isSynchronizationDeferred != deferred else { return }
    isSynchronizationDeferred = deferred
    if deferred {
      if refreshTask != nil {
        refreshPending = true
        Logger.debug("[TopShelf] 更新暂停，条件恢复后继续")
      }
      refreshTask?.cancel()
      refreshTask = nil
    } else if refreshPending {
      scheduleRefresh()
    }
  }

  @discardableResult
  private func applySelection(
    _ newSelection: TopShelfSelection?,
    explicitlyDisabled: Bool,
    restartRefresh: Bool = true
  ) -> Bool {
    guard selection != newSelection || isExplicitlyDisabled != explicitlyDisabled else {
      return true
    }
    selection = newSelection
    isExplicitlyDisabled = explicitlyDisabled
    selectionRevision &+= 1
    persistSelection(newSelection, explicitlyDisabled: explicitlyDisabled)
    if restartRefresh {
      refreshTask?.cancel()
      refreshTask = nil
    }
    if newSelection != nil && !apiService.session.canMaintainAccount { return true }
    if let newSelection, let store, isSelectionPermitted(in: apiService.session),
      (try? store.loadState())?.activeSessionID == apiService.session.imageNamespace
    {
      do {
        try store.setSelection(newSelection, sessionID: apiService.session.imageNamespace)
      } catch {
        status = .failed("无法保存顶层推荐来源")
        Logger.error("[TopShelf] Failed to change selection: \(error)")
        return false
      }
    } else {
      guard stronglyInvalidate(for: apiService.session) else { return false }
    }
    updateRefreshConfiguration(for: apiService.session)
    if restartRefresh { scheduleRefresh() }
    return true
  }

  func reconcileSelection(
    shelves: [RecommendShelf]
  ) {
    guard !isExplicitlyDisabled else { return }
    let resolved = TopShelfSelectionPolicy.resolve(
      saved: selection,
      shelves: shelves
    )
    applySelection(resolved, explicitlyDisabled: false)
  }

  func refreshNow() async {
    await SessionOperation.$isBackground.withValue(true) { await refresh(using: apiService) }
  }

  private func refresh(using apiService: APIService) async {
    guard !Task.isCancelled, !isSynchronizationDeferred, apiService.session.canMaintainAccount else { return }
    guard updateBackendAvailability() else { return }
    let fetchRecommendations = self.fetchRecommendations ?? { [apiService] path in
        try await apiService.fetchRecommend(path: path, page: 1)
      }
    let fetchSubscriptionShares = self.fetchSubscriptionShares ?? { [apiService] path in
      try await apiService.fetchSubscriptionShares(path: path, page: 1).map { share in
        share.toMediaInfo(includeShareMetadata: false)
      }
    }
    let fetchDetail = self.fetchDetail ?? { [apiService] media in
        try await apiService.fetchMediaDetail(media: media)
      }
    let fetchCollection = self.fetchCollection ?? { [apiService] media in
        guard let id = media.collection_id else { return [] }
        return try await apiService.fetchCollection(
          collectionId: id, page: 1, title: media.title ?? ""
        )
      }
    let fetchImage = self.fetchImage ?? { [apiService] url in
        try await apiService.fetchTopShelfImageResource(at: url)
      }
    let fetchBackgroundImage = self.fetchBackgroundImage ?? { [apiService] url in
        try await apiService.fetchTopShelfImageResource(at: url)
      }
    guard apiService.token != nil, isSelectionPermitted(in: apiService.session) else {
      status = selection == nil ? .disabled : .waitingForSession
      if selection != nil { Logger.debug("[TopShelf] 暂不更新：未登录或当前账号无权显示主屏推荐") }
      return
    }
    // 启动和回前台由 ContentViewModel 加载配置。等它发布后再同步，避免重复请求，
    // 也避免用默认图片域名和缓存开关生成一批随后就要替换的卡片。
    guard let settings = currentSessionSettings else {
      status = selection == nil ? .disabled : .waitingForConfiguration
      if selection != nil { Logger.debug("[TopShelf] 暂不更新：等服务器设置读到后再更新") }
      return
    }

    // 共享文件在 Caches 里，被系统清理或上次没写成时只剩偏好里的恢复记录（不含卡片）。记一笔，主屏推荐突然变空时好查。
    // 要在下面任何写盘之前看：更新刷新配置、换来源都会把 state.json 重新写出来。
    if selection != nil, let store, (try? store.loadState()) != nil,
      !FileManager.default.fileExists(atPath: store.stateFileURL.path)
    {
      Logger.info("[TopShelf] 主屏推荐缓存文件缺失，重新生成")
    }
    let preparationConfiguration = refreshConfiguration(for: apiService.session, settings: settings)
    updateRefreshConfiguration(for: apiService.session)
    guard await refreshSources(using: apiService), apiService.isValid, apiService.session.canMaintainAccount else { return }
    guard let store else {
      status = .unavailable
      return
    }
    guard updateBackendAvailability() else { return }
    guard let selection else {
      status = .disabled
      return
    }

    let sessionSnapshot = apiService.sessionSnapshot()
    let sessionID = apiService.session.imageNamespace
    let revision = selectionRevision
    let previousState = try? store.loadState()
    do {
      try preparePublishedScope(
        store: store,
        previousState: previousState,
        sessionID: sessionID,
        selection: selection
      )
      updateRefreshConfiguration(for: apiService.session)
    } catch {
      status = .failed("无法更新顶层推荐共享状态")
      Logger.error("[TopShelf] Failed to prepare shared state: \(error)")
      return
    }

    let expectedPublication = try? store.loadState()
    status = .syncing
    do {
      let resources = try store.beginResourcePreparation()
      defer {
        do { try resources.finish(now: now()) } catch {
          Logger.warning("[TopShelf] Failed to reclaim prepared resources: \(error)")
        }
      }
      let mediaItems = try await (selection.isSubscriptionShare
        ? fetchSubscriptionShares(selection.requestPath)
        : fetchRecommendations(selection.requestPath))
      try validateRefresh(
        sessionSnapshot, sessionID: sessionID, selection: selection, revision: revision)
      // 搜索页的热门行复用同一份数据，不再重复请求推荐接口。
      publishedShelfMedia = mediaItems
      publishedShelfTitle = selection.title

      var snapshotItems: [TopShelfSnapshotItem] = []
      var seenIdentifiers = Set<String>()
      for media in mediaItems {
        if snapshotItems.count >= Self.maximumItems { break }
        let payload = Self.routePayload(
          for: media, sessionID: sessionID, entryOrigin: selection.entryOrigin,
          accountKey: apiService.session.account?.shelfKey)
        guard let identifier = payload.cardIdentifier, seenIdentifiers.insert(identifier).inserted,
          media.identity != nil || media.collection_id != nil,
          let title = media.title?.trimmingCharacters(in: .whitespacesAndNewlines),
          !title.isEmpty
        else { continue }

        do {
          let detail: MediaInfo
          var collectionItems: [MediaInfo]?
          if media.collection_id != nil {
            detail = media
            collectionItems = try await fetchCollection(media)
          } else {
            detail = try await fetchDetail(media)
            guard detail.hasDisplayableDetail else {
              throw TopShelfPreparationError.emptyDetail
            }
          }
          try validateRefresh(
            sessionSnapshot, sessionID: sessionID, selection: selection, revision: revision)

          let posterURL = apiService.getPosterImageUrlOriginal(
            posterPath: detail.poster_path ?? media.poster_path)
          let backdropURL =
            apiService.getBackdropImageUrl(detail) ?? apiService.getBackdropImageUrl(media)
          let images: (card: TopShelfImageResource, background: TopShelfImageResource)
          let backgroundURL: URL
          let backgroundIsPoster: Bool
          if let backdropURL {
            do {
              let original = try await fetchBackgroundImage(backdropURL)
              images = try await TopShelfImageLoader.prepareImages(from: original.data)
              backgroundURL = backdropURL
              backgroundIsPoster = false
            } catch is CancellationError { throw CancellationError() } catch {
              if Self.authenticationFailed(error) { throw error }
              guard let posterURL else { throw error }
              let original = try await fetchImage(posterURL)
              images = try await TopShelfImageLoader.prepareImages(from: original.data)
              backgroundURL = posterURL
              backgroundIsPoster = true
            }
          } else {
            guard let posterURL else { continue }
            let original = try await fetchImage(posterURL)
            images = try await TopShelfImageLoader.prepareImages(from: original.data)
            backgroundURL = posterURL
            backgroundIsPoster = true
          }
          try validateRefresh(
            sessionSnapshot, sessionID: sessionID, selection: selection, revision: revision)
          let relativePath = try resources.writeImage(
            images.card, cacheKey: "\(sessionID)|hdtv-card|\(backgroundURL.absoluteString)")
          let backgroundPath = try resources.writeImage(
            images.background,
            cacheKey:
              "\(sessionID)|detail-\(Int(MediaDetailImageSizing.longEdgePixels))|\(backgroundURL.absoluteString)"
          )
          let detailPath = try resources.writeDetailData(
            JSONEncoder().encode(
              TopShelfPreparedContent(detail: detail, collectionItems: collectionItems)),
            cacheKey: "\(sessionID)|\(media.id)"
          )
          let displayURL = try TopShelfDeepLink.url(for: payload)
          snapshotItems.append(
            TopShelfSnapshotItem(
              identifier: identifier,
              title: title,
              imageRelativePath: relativePath,
              displayURL: displayURL,
              detailRelativePath: detailPath,
              backgroundRelativePath: backgroundPath,
              backgroundIsPoster: backgroundIsPoster
            ))
        } catch is CancellationError {
          throw CancellationError()
        } catch {
          if Self.authenticationFailed(error) { throw error }
          Logger.warning("[TopShelf] Skipped unprepared item \(media.id): \(error)")
        }
      }

      try validateRefresh(
        sessionSnapshot, sessionID: sessionID, selection: selection, revision: revision)
      guard !snapshotItems.isEmpty else {
        status = .failed("没有可用于顶层推荐的海报")
        Logger.warning(
          "[TopShelf] 没有可用于顶层推荐的海报：来源「\(selection.title)」"
            + "（\(redactedEndpointForLogging(selection.shelfID))）返回 \(mediaItems.count) 条，都没能准备好")
        return
      }

      let snapshot = TopShelfSnapshot(
        sessionID: sessionID,
        selection: selection,
        generatedAt: now(),
        items: snapshotItems,
        refreshConfiguration: preparationConfiguration
      )
      guard let expectedPublication else { throw CancellationError() }
      try resources.publish(snapshot, replacing: expectedPublication)
      if expectedPublication.schemaVersion == 1 { updateRefreshConfiguration(for: apiService.session) }
      notifyChange()
      status = .ready
      Logger.info(
        "[TopShelf] 主屏推荐已更新：来源「\(selection.title)」"
          + "（\(redactedEndpointForLogging(selection.shelfID))），\(snapshotItems.count) 张")
    } catch {
      // 解码等下游步骤可能在会话或设置已变化后才以普通 Error 返回；失败回退同样
      // 必须受冻结作用域约束，不能把捕获的旧快照重新发布到已撤销的 canonical state。
      guard
        (try? validateRefresh(
          sessionSnapshot, sessionID: sessionID, selection: selection, revision: revision
        )) != nil
      else { return }
      status = .failed("顶层推荐更新失败")
      Logger.error("[TopShelf] Sync failed: \(error)")
    }
  }

  /// 深链被判为过期或跨账号时调用：让系统重新取一次货架，必要时作废已发布快照。
  /// 主屏卡片的生命周期比会话长，用户点到旧卡片时至少要换掉这排旧卡片，
  /// 否则他会反复点到一个只打开 App、不跳详情的入口。
  /// 返回是否会重新获取主屏内容；主屏设为不显示或当前账号无权显示时只撤下旧卡片，返回 false。
  @discardableResult
  func reloadShelfAfterStaleLink() -> Bool {
    Logger.warning("[TopShelf] 外部入口已过期，重建货架")
    let state = apiService.session
    let willResync = isAvailableForCurrentBackend && state.token != nil
      && selection != nil && isSelectionPermitted(in: state)
    // 已发布批次必须同时属于当前会话和当前来源、并且仍可显示，才能让系统重读一次。
    // 主屏设为不显示、撤权或 v2 后端时这里为 false：旧卡片必须真正撤下，
    // 否则系统会继续读到一份已经不该发布的快照，用户看到的还是旧卡片。
    // 也不能为此清空一版有效货架——清空后刷新若被延后或失败，首页会直接没有卡片。
    if publishedScopeMatches(state, requiresSnapshot: true) {
      notifyChange()
      scheduleRefresh()
      return willResync
    }
    guard stronglyInvalidate(for: state) else { return false }
    scheduleRefresh()
    return willResync
  }

  /// 凭据不可用或业务 403 时保留上次发布的整批内容。单条 403 不能证明账号已撤权，
  /// 撤下旧货架交给权限刷新后的展示判断。普通图片损坏或缺失才尝试备用封面、跳过单张。
  private static func authenticationFailed(_ error: Error) -> Bool {
    switch error {
    case TopShelfImageError.authenticationRejected, is AuthenticationRecoveryFailure, APIError.authenticationChallenge,
      APIError.confirmedForbidden:
      return true
    default: return false
    }
  }

  private func validateRefresh(
    _ snapshot: APIServiceSessionSnapshot,
    sessionID: String, selection: TopShelfSelection, revision: UInt64
  ) throws {
    try Task.checkCancellation()
    guard !isSynchronizationDeferred, isAvailableForCurrentBackend,
      apiService.isSessionUnchanged(from: snapshot), apiService.session.canMaintainAccount,
      apiService.session.imageNamespace == sessionID,
      isSelectionPermitted(in: apiService.session), self.selection == selection,
      selectionRevision == revision
    else { throw CancellationError() }
  }

  private func handleSessionChange(
    _ state: APIServiceSessionState,
    scheduleRefresh shouldRefresh: Bool
  ) {
    refreshTask?.cancel()
    refreshTask = nil
    if sourceSessionID != state.imageNamespace {
      shelves = RecommendViewModel.allShelves
      sourceSessionID = state.imageNamespace
      // 换账号后旧货架的卡片不能继续显示在搜索页里。
      publishedShelfMedia = []
      publishedShelfTitle = nil
    }
    guard updateBackendAvailability() else { return }
    if state.ownership.pending || state.account == nil {
      suspendRefresh(for: state)
      if state.token != nil, isSelectionPermitted(in: state),
        let stored = try? store?.loadState(), stored.activeSessionID == state.imageNamespace,
        stored.selection == selection, selection != nil,
        (stored.schemaVersion == 1 || (state.account != nil &&
          stored.snapshot?.refreshConfiguration?.accountKey == state.account?.shelfKey))
      {
        status = .waitingForSession
        return
      }
    }
    if !publishedScopeMatches(state), !stronglyInvalidate(for: state) {
      return
    }
    guard state.canMaintainAccount else { return }
    if currentSessionSettings != nil { updateRefreshConfiguration(for: state) }
    if shouldRefresh { scheduleRefresh() }
  }

  private func suspendRefresh(for state: APIServiceSessionState) {
    guard let store else { return }
    if let previous = (try? store.loadState())?.refreshConfiguration {
      TopShelfCredentials.delete(previous.sessionID)
    }
    do { try store.setRefreshConfiguration(nil) }
    catch { Logger.warning("[TopShelf] 暂停扩展同步失败") }
  }

  private func publishedScopeMatches(
    _ state: APIServiceSessionState, requiresSnapshot: Bool = false
  ) -> Bool {
    guard isAvailableForCurrentBackend, let store, let selection,
      state.token != nil,
      isSelectionPermitted(in: state),
      let published = try? store.loadState()
    else { return false }
    guard !requiresSnapshot || published.snapshot != nil else { return false }
    guard state.account != nil else { return false }
    if published.schemaVersion == 1 { return isUpgrading(published, for: state) }
    if let snapshot = published.snapshot,
      snapshot.refreshConfiguration?.accountKey != state.account?.shelfKey { return false }
    return published.activeSessionID == state.imageNamespace
      && published.selection == selection
  }

  /// 只有直接恢复的原会话可以等新批次准备好再替换。旧深链和扩展刷新始终禁用。
  private func isUpgrading(_ published: TopShelfSharedState?, for state: APIServiceSessionState) -> Bool {
    guard let published, published.schemaVersion == 1, let original = state.upgradingShelfFrom else { return false }
    return published.activeSessionID == original && published.selection == selection
      && state.canMaintainAccount && isSelectionPermitted(in: state) && isAvailableForCurrentBackend
  }

  private func isSelectionPermitted(in state: APIServiceSessionState) -> Bool {
    AccessPolicy(user: state.currentUser, version: state.backendVersion).canPublish(selection)
  }

  @discardableResult
  private func stronglyInvalidate(for state: APIServiceSessionState) -> Bool {
    publishedShelfMedia = []
    publishedShelfTitle = nil
    guard let store else {
      status = .unavailable
      return false
    }
    if let previous = (try? store.loadState())?.refreshConfiguration,
      previous.sessionID != state.imageNamespace || state.token == nil
        || !isSelectionPermitted(in: state) || selection == nil
        || !isAvailableForCurrentBackend
    {
      TopShelfCredentials.delete(previous.sessionID)
    }
    let canDisplay =
      state.account != nil && isAvailableForCurrentBackend
      && state.token != nil
      && isSelectionPermitted(in: state)
      && selection != nil
    let emptyState = TopShelfSharedState(
      schemaVersion: TopShelfSharedState.currentSchemaVersion,
      activeSessionID: canDisplay ? state.imageNamespace : nil,
      selection: selection,
      snapshot: nil
    )
    do {
      try store.invalidatePublishedState(emptyState)
      notifyChange()
      status =
        if selection == nil {
          .disabled
        } else {
          .waitingForSession
        }
      return true
    } catch {
      // invalidatePublishedState 可能已经成功移走 canonical state，只在写空状态时失败；
      // 无论失败发生在哪一步都请求系统重载，避免其继续缓存旧账号海报。
      notifyChange()
      status = .failed("无法清除旧的顶层推荐")
      Logger.error("[TopShelf] Failed to invalidate shared state: \(error)")
      return false
    }
  }

  private func scheduleRefresh() {
    guard started, apiService.session.canMaintainAccount else { return }
    guard !isSynchronizationDeferred else {
      // 冷启动时先进入暂停、后 start，`setSynchronizationDeferred` 那时没有任务可记；同一次暂停只记一笔。
      if !refreshPending, selection != nil { Logger.debug("[TopShelf] 更新暂停，条件恢复后继续") }
      refreshPending = true
      return
    }
    refreshTask?.cancel()
    refreshPending = false
    refreshTask = Task { @MainActor [weak self] in
      await self?.refreshNow()
      if !Task.isCancelled { self?.refreshTask = nil }
    }
  }

  private func handleSettingsChange(_ settings: GlobalSettings?) {
    guard let settings else { return }
    guard isAvailableForCurrentBackend else {
      // 同一次刷新还会发布基础设置和用户设置。仅在上次撤下失败时重试。
      if case .failed = status { updateBackendAvailability() }
      return
    }
    guard apiService.session.canMaintainAccount else { return }
    guard let selection else {
      if case .failed = status { _ = stronglyInvalidate(for: apiService.session) }
      return
    }
    let configuration = refreshConfiguration(for: apiService.session, settings: settings)
    let state = try? store?.loadState()
    let preparedMatches =
      state?.snapshot?.selection == selection
      && state?.snapshot?.refreshConfiguration == configuration
      && state?.snapshot.map { store?.hasPreparedResources(for: $0) == true } == true
    if state?.refreshConfiguration != configuration || (refreshTask == nil && !preparedMatches) {
      scheduleRefresh()
    }
  }

  /// v2 没有成对媒体身份。版本和会话通知可能来自同一次提交，已撤下的货架无需重复写盘和通知系统。
  @discardableResult
  private func updateBackendAvailability() -> Bool {
    let available = !MoviePilotV2Support.isLegacy(backendVersion: apiService.backendVersion)
    if available != isAvailableForCurrentBackend { isAvailableForCurrentBackend = available }
    if available { return true }

    refreshTask?.cancel()
    refreshTask = nil
    if status != .unavailable || (try? store?.loadState()) != .disabled(selection: selection) {
      guard stronglyInvalidate(for: apiService.session) else { return false }
      status = .unavailable
    }
    return false
  }

  private func refreshConfiguration(
    for state: APIServiceSessionState, settings: GlobalSettings
  ) -> TopShelfRefreshConfiguration {
    TopShelfRefreshConfiguration(
      sessionID: state.imageNamespace,
      accountKey: state.account?.shelfKey,
      baseURL: state.baseURL,
      useImageCache: settings.GLOBAL_IMAGE_CACHE?.value == true,
      bangumiProxyEnabled: settings.BANGUMI_PROXY_ENABLE?.value == true,
      bangumiImageDomain: settings.BANGUMI_IMAGE_DOMAIN)
  }

  private func refreshSources(using apiService: APIService) async -> Bool {
    let fetchSources = self.fetchSources ?? { [apiService] in
        try await apiService.fetchRecommendSources()
      }
    if selection?.exploration != nil { return !Task.isCancelled }
    let snapshot = apiService.sessionSnapshot()
    let credential = apiService.session.credentialID
    let revision = selectionRevision
    do {
      let sources = try await fetchSources()
      guard !Task.isCancelled, !isSynchronizationDeferred,
        apiService.isSessionUnchanged(from: snapshot), apiService.session.canMaintainAccount, revision == selectionRevision
      else { return false }
      shelves = RecommendViewModel.mergedShelves(extras: sources)
      sourceSessionID = apiService.session.imageNamespace
      if !isExplicitlyDisabled {
        let resolved = TopShelfSelectionPolicy.resolve(
          saved: selection,
          shelves: shelves
        )
        guard applySelection(resolved, explicitlyDisabled: false, restartRefresh: false) else {
          return false
        }
      }
      return true
    } catch {
      // 换票使目录读取中止时仍可使用当前选择，后续卡片请求会取得新凭据。
      guard !(error is CancellationError) || credential != apiService.session.credentialID,
        !Task.isCancelled, !isSynchronizationDeferred,
        apiService.isSessionUnchanged(from: snapshot), apiService.session.canMaintainAccount, revision == selectionRevision
      else { return false }
      Logger.warning("[TopShelf] Recommendation sources unavailable: \(error)")
      return true
    }
  }

  private func preparePublishedScope(
    store: TopShelfSharedStore,
    previousState: TopShelfSharedState?,
    sessionID: String,
    selection: TopShelfSelection
  ) throws {
    if isUpgrading(previousState, for: apiService.session) { return }
    if previousState?.activeSessionID == sessionID {
      if previousState?.selection != selection {
        try store.setSelection(selection, sessionID: sessionID)
      }
      return
    }
    let emptyState = TopShelfSharedState(
      schemaVersion: TopShelfSharedState.currentSchemaVersion,
      activeSessionID: sessionID,
      selection: selection,
      snapshot: nil
    )
    if previousState == nil {
      try store.saveState(emptyState)
    } else {
      try store.invalidatePublishedState(emptyState)
      notifyChange()
    }
  }

  private func updateRefreshConfiguration(for state: APIServiceSessionState) {
    guard let store else { return }
    let published = try? store.loadState()
    guard state.canMaintainAccount, !isUpgrading(published, for: state) else {
      suspendRefresh(for: state)
      return
    }
    let previous = published?.refreshConfiguration
    guard isAvailableForCurrentBackend, let token = state.token,
      isSelectionPermitted(in: state), selection != nil, let settings = currentSessionSettings
    else {
      if let previous { TopShelfCredentials.delete(previous.sessionID) }
      try? store.setRefreshConfiguration(nil)
      return
    }
    if let previous, previous.sessionID != state.imageNamespace {
      TopShelfCredentials.delete(previous.sessionID)
    }
    guard storeToken(token, state.imageNamespace) else {
      try? store.setRefreshConfiguration(nil)
      Logger.warning("[TopShelf] Shared credential unavailable; retaining prepared content")
      return
    }
    do {
      try store.setRefreshConfiguration(
        refreshConfiguration(for: state, settings: settings))
    } catch { Logger.warning("[TopShelf] Unable to configure extension refresh: \(error)") }
  }

  private func persistSelection(
    _ selection: TopShelfSelection?,
    explicitlyDisabled: Bool
  ) {
    if explicitlyDisabled {
      defaults.set(true, forKey: Self.selectionDisabledDefaultsKey)
    } else {
      defaults.removeObject(forKey: Self.selectionDisabledDefaultsKey)
    }
    if let selection, let data = try? JSONEncoder().encode(selection) {
      defaults.set(data, forKey: Self.selectionDefaultsKey)
      if let exploration = selection.exploration,
        let data = try? JSONEncoder().encode(exploration)
      {
        defaults.set(data, forKey: Self.explorationDefaultsKey)
      }
    } else {
      defaults.removeObject(forKey: Self.selectionDefaultsKey)
    }
  }

  private static func loadSelection(defaults: UserDefaults) -> TopShelfSelection? {
    guard let data = defaults.data(forKey: selectionDefaultsKey) else { return nil }
    return try? JSONDecoder().decode(TopShelfSelection.self, from: data)
  }

  private static func routePayload(
    for media: MediaInfo,
    sessionID: String,
    entryOrigin: TopShelfEntryOrigin,
    accountKey: String?
  ) -> TopShelfRoutePayload {
    TopShelfRoutePayload(
      sessionID: sessionID,
      entryOrigin: entryOrigin,
      accountKey: accountKey,
      source: media.source,
      mediaID: media.media_id,
      mediaIDPrefix: media.mediaid_prefix,
      tmdbID: media.tmdb_id,
      doubanID: media.douban_id,
      bangumiID: media.bangumi_id,
      anilistID: media.anilist_id,
      imdbID: media.imdb_id,
      tvdbID: media.tvdb_id,
      title: media.title,
      type: media.type,
      year: media.year,
      season: media.season,
      posterPath: media.poster_path,
      collectionID: media.collection_id,
      overview: media.overview,
      voteAverage: media.vote_average
    )
  }
}
