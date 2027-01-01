import Combine
import Foundation

/// 当前账号对媒体库条目的收藏状态。详情页、季和单集面板、收藏页共用一份，一处改了其余立即跟上。
/// 由 `SessionScope` 持有，换账号时随作用域重建。
@MainActor @Observable
final class MediaFavorites {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  enum Status: Equatable {
    /// 还没读到。
    case unknown
    case known(Bool)
    /// 读取失败，不能当成未收藏。
    case failed
    /// 条目已经不在媒体库里。
    case missing
  }

  struct Change {
    let target: FavoriteTarget
    let isFavorite: Bool
  }

  /// 已读条目分别通知收藏状态变化。轮询仍需更新读取时间，防止旧回包覆盖新结果。
  @Observable fileprivate final class Reading {
    nonisolated deinit {}
    @ObservationIgnored var target: FavoriteTarget
    var status: Status
    @ObservationIgnored var time: ContinuousClock.Instant

    init(target: FavoriteTarget, status: Status, time: ContinuousClock.Instant) {
      self.target = target
      self.status = status
      self.time = time
    }
  }
  private var statuses: [FavoriteTarget.Key: Reading] = [:]
  private var saving: [FavoriteTarget: UUID] = [:]
  /// 收藏页据此移除或补上条目，写入或重新核对确认后发出。
  @ObservationIgnored let changes = PassthroughSubject<Change, Never>()

  @ObservationIgnored private weak var apiService: APIService?
  /// 只合并在途的读取，不保留结果：每次进入页面都重新读。
  private typealias StatusRead = (started: ContinuousClock.Instant, result: Result<Bool, Error>)
  @ObservationIgnored private let statusReads = CoalescingCache<FavoriteTarget, StatusRead>(
    ttl: 0, capacity: 1, cancelsAbandonedLoads: true, ttlForValue: { _ in nil })
  private nonisolated struct SeasonKey: Hashable, Sendable {
    let series: FavoriteTarget
    let season: Int
  }

  @ObservationIgnored private var mappings: FavoriteMappingStore?
  @ObservationIgnored private let now: () -> Date
  @ObservationIgnored private let seasons = CoalescingCache<FavoriteTarget, [Int: String]>(
    ttl: 0, capacity: 1, cancelsAbandonedLoads: true, ttlForValue: { _ in nil })
  @ObservationIgnored private let episodes: CoalescingCache<SeasonKey, [ServerMediaItem]>
  @ObservationIgnored private let detailReads = SessionReadQueue<FavoriteTarget.RequestID>(limit: 4)
  #if TESTING
    var queuedDetailReads: Int { detailReads.queuedCount }
  #endif
  @ObservationIgnored private let details: PlaybackItemCache.DisplayCache
  @ObservationIgnored private let checks = CoalescingCache<FavoriteTarget, MoviePilotMediaItem>(
    ttl: 0, capacity: 1, cancelsAbandonedLoads: true, ttlForValue: { _ in nil })

  init(apiService: APIService, display: PlaybackItemCache.DisplayCache? = nil, now: @escaping () -> Date = Date.init) {
    self.apiService = apiService
    self.now = now
    episodes = CoalescingCache(ttl: 600, capacity: 256, renewsTTLOnAccess: false, cancelsAbandonedLoads: true, now: now)
    details = display ?? CoalescingCache(ttl: 12 * 3600, capacity: 512, renewsTTLOnAccess: false, cancelsAbandonedLoads: true, now: now)
  }

  /// 按钮同时观察 MP 版本、本地库权限和服务器目录。失效时即使还没有状态读数也能撤下。
  private var availableService: APIService? {
    access(keyPath: \.availableService)
    return apiService
  }

  func availabilityChanged() {
    withMutation(keyPath: \.availableService) {}
  }

  func canPresent(_ target: FavoriteTarget) -> Bool {
    availableService?.canFavorite(target) == true
  }

  private func record(_ status: Status, for target: FavoriteTarget, at time: ContinuousClock.Instant) {
    // 列表只带配置名时保留同一条目已核实的实例。
    let reading = statuses[target.key]
    var owner = target.destination == nil ? reading?.target ?? target : target
    owner.childCheck = nil
    if let reading {
      reading.target = owner
      reading.time = time
      if reading.status != status { reading.status = status }
    } else {
      statuses[target.key] = Reading(target: owner, status: status, time: time)
    }
  }

  func status(of target: FavoriteTarget) -> Status { statuses[target.key]?.status ?? .unknown }
  func isSaving(_ target: FavoriteTarget) -> Bool { saving[target] != nil }

  func refresh(_ target: FavoriteTarget) async {
    guard let apiService, apiService.canFavorite(target), !isSaving(target) else { return }
    // 合并到同一请求的面板共用发出时间，包括 404 和失败回包。
    let read = try? await apiService.sessionCachedValue(statusReads, key: target) { [weak apiService] in
      guard let apiService, apiService.canFavorite(target) else { throw CancellationError() }
      let started = ContinuousClock.now
      do { return (started, .success(try await apiService.fetchFavoriteStatus(target))) }
      catch is CancellationError { throw CancellationError() }
      catch { return (started, .failure(error)) }
    }
    guard let read, !Task.isCancelled, apiService.canFavorite(target), !isSaving(target),
      statuses[target.key].map({ $0.time < read.started }) ?? true else { return }
    switch read.result {
    case .success(let isFavorite):
      publish(.known(isFavorite), for: target, requestedAt: read.started)
    case .failure(let error):
      if target.isLocal, (error as? APIError)?.isNotFound == true {
        publish(.missing, for: target, requestedAt: read.started)
        await forgetMissing(target, api: apiService)
        return
      }
      Logger.warning("读取收藏状态失败: \(APIError.diagnosticCategory(error))")
      // 之前读到过的状态仍可操作：写入提交的是目标状态，不依赖当前值。
      if case .known = status(of: target), (error as? APIError)?.isEndpointRejection != true { return }
      publish(.failed, for: target, requestedAt: read.started)
    }
  }

  /// 写入期间开始的读取可能带回旧状态，等写入结束再读。
  private func publish(_ status: Status, for target: FavoriteTarget, requestedAt: ContinuousClock.Instant) {
    guard apiService?.canFavorite(target) == true, !isSaving(target) else { return }
    let reading = statuses[target.key]
    if let reading, reading.time >= requestedAt { return }
    let previous = reading?.status
    record(status, for: target, at: requestedAt)
    if status == .known(false), previous == .known(true) {
      changes.send(Change(target: target, isFavorite: false))
    }
  }

  /// 列表回包只更新已经读取过的条目。请求发出后确认的详情或写入优先，旧卡片不能倒灌。
  func reconcileCard(_ favorite: Bool?, for target: FavoriteTarget?, requestedAt: ContinuousClock.Instant) {
    guard var target else { return }
    if let server = apiService?.sessionScope.playbackCoordinator.favoriteCatalog?.server(named: target.server) {
      guard let bound = target.bound(to: server) else { return }
      target = bound
    }
    guard let favorite = target.cardFlag(favorite), statuses[target.key] != nil || statusReads.hasWaiters(for: target) else { return }
    publish(.known(favorite), for: target, requestedAt: requestedAt)
  }

  /// 同一条目写入期间再次按下不重复提交。失败时保留原状态并抛出，同时重新核对服务器上的状态。
  func set(_ isFavorite: Bool, for target: FavoriteTarget, card: MediaServerPlayItem? = nil) async throws {
    guard let apiService, apiService.canFavorite(target) else { throw CancellationError() }
    guard !isSaving(target) else { return }
    let operation = UUID()
    saving[target] = operation
    let session = apiService.sessionSnapshot()
    do {
      try await apiService.setFavorite(isFavorite, for: target, card: card) {
        if isFavorite { try await self.validateChild(target, api: apiService) }
        guard self.saving[target] == operation else { throw CancellationError() }
      }
    } catch {
      guard saving[target] == operation else { throw CancellationError() }
      saving[target] = nil
      guard apiService.isSessionUnchanged(from: session), apiService.canFavorite(target) else { throw CancellationError() }
      if error is ChildChanged {
        statusReads.invalidate(target)
        record(.missing, for: target, at: .now)
        await forgetMissing(target, api: apiService)
        throw error
      }
      if !(error is CancellationError) {
        Logger.warning("修改收藏失败: \(APIError.diagnosticCategory(error))")
        statusReads.invalidate(target)
        Task { await self.refresh(target) }
      }
      throw error
    }
    guard saving[target] == operation else { throw CancellationError() }
    saving[target] = nil
    guard apiService.isSessionUnchanged(from: session), apiService.canFavorite(target) else { throw CancellationError() }
    statusReads.invalidate(target)
    record(.known(isFavorite), for: target, at: .now)
    changes.send(Change(target: target, isFavorite: isFavorite))
  }

  /// 旧页和较新的明确状态冲突时，重读该页才能同时校正卡片和分页位置。
  func conflictsWithList(_ target: FavoriteTarget, listed: Bool, requestedAt: ContinuousClock.Instant) -> Bool {
    guard let reading = statuses[target.key], reading.time > requestedAt,
      case .known(let current) = reading.status else { return false }
    return current != listed
  }

  func markListed(_ target: FavoriteTarget, requestedAt: ContinuousClock.Instant) {
    publish(.known(true), for: target, requestedAt: requestedAt)
  }

  /// 只有完整读到末页，才能区分已取消收藏和被新收藏挤到下一页。
  func reconcileRemoved(_ targets: Set<FavoriteTarget>, requestedAt: ContinuousClock.Instant) {
    for id in targets where !isSaving(id) {
      guard let reading = statuses[id.key], reading.status == .known(true), reading.time < requestedAt,
        apiService?.canFavorite(id) == true else { continue }
      record(.known(false), for: id, at: requestedAt)
    }
  }

  // MARK: - 单季和单集

  struct ChildChanged: Error {}

  private func checkedEpisode(
    _ target: FavoriteTarget, seriesID: String, judgement: EpisodeFileJudgement,
    api: APIService, beforeSaving: Bool
  ) async throws -> ServerMediaItem? {
    guard let recorded = judgement.file else { return nil }
    let fresh: ServerMediaItem?
    if recorded.episodeNumberEnd != nil {
      // MP 详情不提供结束集号。中转文件用已读到的按季映射，直连文件回原服务器核对范围。
      let coordinator = api.sessionScope.playbackCoordinator
      guard let server = coordinator.favoriteCatalog?.server(named: target.server),
        server.destination == target.destination, api.canFavorite(target) else { throw CancellationError() }
      if server.access == .moviePilot {
        let detail = beforeSaving ? try await api.fetchFavoriteDetail(target) : try await checkDetail(target, api: api)
        fresh = coordinator.coveringCombined(detail, on: server).item()
      } else {
        fresh = try await coordinator.directEpisode(target.itemID, on: server)
      }
    } else if beforeSaving {
      fresh = try await api.fetchFavoriteDetail(target).item()
    } else {
      fresh = try await checkDetail(target, api: api).item()
    }
    guard let fresh, fresh.kind == .episode, fresh.seriesID == nil || fresh.seriesID == seriesID,
      ServerEpisodeIndex.admit(fresh.usingListing(recorded), as: judgement) == .same
    else { return nil }
    return fresh
  }

  /// 外部库的收藏状态只说明 MP 里有没有记录。写入前核对面板上的原目标，不能静默改投其他文件。
  private func validateChild(_ target: FavoriteTarget, api: APIService) async throws {
    guard !target.isLocal, let check = target.childCheck else { return }
    do {
      switch check {
      case .season(let seriesID, let number):
        guard let series = target.child(seriesID) else { throw ChildChanged() }
        let ids = try await api.fetchFavoriteSeasons(series)
        guard ids[number] == target.itemID else { throw ChildChanged() }
      case .episode(let seriesID, let judgement):
        guard try await checkedEpisode(
          target, seriesID: seriesID, judgement: judgement, api: api, beforeSaving: true
        ) != nil else { throw ChildChanged() }
      }
    } catch let error as APIError where error.isNotFound {
      throw ChildChanged()
    }
  }

  /// 收藏页的卡片和面板只复用展示信息，播放与收藏状态另行核对。
  func detail(of target: FavoriteTarget, forNavigation: Bool = false) async throws -> MoviePilotMediaItem {
    guard let api = apiService, api.canFavorite(target),
      let server = api.sessionScope.playbackCoordinator.favoriteCatalog?.server(named: target.server),
      api.sessionScope.playbackCoordinator.favoriteServers.contains(where: { $0.destination == server.destination }),
      let bound = target.bound(to: server) else { throw CancellationError() }
    let source = MediaLibraryServer(name: server.name, destination: server.destination)
    guard api.canBrowseLibrary(on: source) else { throw CancellationError() }
    // 打开单季复用卡片补标题时读到的详情。所属剧集编号缺失或已失效时再查。
    if forNavigation { detailReads.prioritize(bound.requestID) }
    let key = PlaybackItemCache.DisplayKey(server: server.identity, target: bound)
    let detail = try await api.sessionCachedValue(details, key: key, acceptsCachedValue: { item in
      guard forNavigation else { return true }
      guard let series = bound.child(item.series_id) else { return false }
      return status(of: series) != .missing
    }) {
      [detailReads, details] in
      try await detailReads.run(key: bound.requestID, background: !forNavigation) {
        guard api.canBrowseLibrary(on: source), api.canFavorite(bound) else { throw CancellationError() }
        do { return try await api.fetchFavoriteDetail(bound).presentationOnly() }
        catch let error as APIError where error.isNotFound {
          if api.canFavorite(bound) { details.removeCachedValue(forKey: key) }
          throw error
        }
      }
    }
    guard api.canBrowseLibrary(on: source), api.canFavorite(bound),
      api.sessionScope.playbackCoordinator.favoriteCatalog?.server(named: target.server)?.identity == server.identity
    else { throw CancellationError() }
    return detail
  }

  private func mappingStore(_ api: APIService) async -> FavoriteMappingStore {
    let account = api.accountData
    let store: FavoriteMappingStore
    if let mappings, mappings.file == account.favoriteMappingFile {
      store = mappings
    } else {
      store = FavoriteMappingStore(account: account, now: now)
      mappings = store
    }
    await store.prepare()
    return store
  }

  private func seriesKey(_ series: FavoriteTarget, api: APIService) -> FavoriteMappingStore.Series? {
    guard let destination = series.destination,
      let namespace = api.sessionScope.playbackCoordinator.recognitionNamespace(
        for: MediaLibraryServer(name: series.server, destination: destination)) else { return nil }
    return .init(namespace: namespace, itemID: series.itemID)
  }

  private func forgetMissing(_ target: FavoriteTarget, api: APIService) async {
    checks.invalidate(target)
    details.invalidate { $0.target == target }
    seasons.invalidate(target)
    episodes.invalidate { key in
      guard key.series.server == target.server else { return false }
      return key.series == target || episodes.cachedValue(for: key)?.contains {
        $0.id == target.itemID || $0.episodeSeasonID == target.itemID
      } == true
    }
    guard let server = api.sessionScope.playbackCoordinator.favoriteCatalog?.server(named: target.server),
      let bound = target.bound(to: server), let key = seriesKey(bound, api: api) else { return }
    let store = await mappingStore(api)
    guard api.canListFavorite(bound), status(of: target) == .missing else { return }
    // 季目录的在途读取按整剧编号合并，删除季条目时也要让这些读取重新取值。
    let parents = store.remove(itemID: bound.itemID, namespace: key.namespace)
    for parent in parents {
      if let series = bound.child(parent.itemID) { seasons.invalidate(series) }
    }
  }

  private func seasonIDs(
    for child: FavoriteChild, series: FavoriteTarget, api: APIService
  ) async throws -> [Int: String] {
    let key = seriesKey(series, api: api)
    let store = await mappingStore(api)
    guard api.canListFavorite(series), !Task.isCancelled else { throw CancellationError() }
    func containsMissingSeason(_ ids: [Int: String]) -> Bool {
      ids.values.contains { id in
        guard let target = series.child(id) else { return true }
        return self.status(of: target) == .missing
      }
    }
    // 普通季只需确认该季编号。剧集组还要判断有没有其他分季，沿用短期的完整目录。
    if let key, let ids = store.seasons(for: key, needsFullCatalog: child.groupSeason != nil) {
      if child.groupSeason != nil {
        if !containsMissingSeason(ids) { return ids }
      } else if let target = series.child(ids[child.season]), status(of: target) != .missing {
        return ids
      }
    }
    return try await api.sessionCachedValue(seasons, key: series) {
      let ids = try await api.fetchFavoriteSeasons(series)
      guard !Task.isCancelled, api.canListFavorite(series) else { throw CancellationError() }
      if let key, !containsMissingSeason(ids) { store.record(ids, for: key) }
      return ids
    }
  }

  func resolve(_ child: FavoriteChild) async -> FavoriteChild.Resolved? {
    guard let apiService, apiService.canFavorite(child.series), child.season >= 0,
      status(of: child.series) != .missing else { return nil }
    let coordinator = apiService.sessionScope.playbackCoordinator
    do {
      let catalog: PlaybackServerCatalog
      if let current = coordinator.selectedServerCatalog { catalog = current }
      else { catalog = try await coordinator.playbackServerCatalog(waitForConnections: false) }
      guard let server = catalog.server(named: child.series.server), server.isEnabled,
        let series = child.series.bound(to: server), apiService.canListFavorite(series) else { return nil }
      var target: FavoriteTarget?
      var librarySeason: Int?
      if let episode = child.episode {
        target = try await resolveEpisode(episode, season: child.season, series: series, server: server, api: apiService)
      } else {
        let ids = try await seasonIDs(for: child, series: series, api: apiService)
        if let group = child.groupSeason {
          guard let number = try await groupedSeason(group, displayed: child.season, ids: ids,
            series: series, server: server, api: apiService) else { return nil }
          librarySeason = number
        }
        let number = librarySeason ?? child.season
        target = series.child(ids[number])
        if !series.isLocal { target?.childCheck = .season(series: series.itemID, number: number) }
      }
      guard let target, !Task.isCancelled, apiService.canListFavorite(series), status(of: series) != .missing else { return nil }
      return FavoriteChild.Resolved(target: target, librarySeason: librarySeason)
    } catch {
      if !(error is CancellationError) {
        Logger.warning("读取媒体库季集编号失败: \(APIError.diagnosticCategory(error))")
      }
      return nil
    }
  }

  /// 组内集号被重新编排，season_number 仍是 TMDB 原季号。
  private func groupedSeason(
    _ group: FavoriteChild.GroupSeason, displayed: Int, ids: [Int: String],
    series: FavoriteTarget, server: PlaybackServer, api: APIService
  ) async throws -> Int? {
    guard !ids.isEmpty, let groupID = group.context.episodeGroup else { return nil }
    let rows = try await api.fetchTmdbEpisodes(tmdbID: group.context.tmdbID, season: displayed, episodeGroup: groupID)
    guard !rows.isEmpty, group.count == nil || group.count == rows.count,
      rows.allSatisfy({ ($0.seasonNumber ?? -1) >= 0 }) else { return nil }
    let originals = Set(rows.compactMap(\.seasonNumber))
    let original = originals.count == 1 ? originals.first : nil
    let fallback = original.flatMap { ids[$0] == nil ? nil : $0 }
    if ids.count == 1, let fallback { return fallback }
    guard api.canListFavorite(series), !Task.isCancelled else { return nil }

    // 服务器可以采用第三种分季。没有确认结果时仍可共用默认季，已确认跨季时不能回退。
    if let lookup = await api.sessionScope.playbackCoordinator.episodePlaybackLookup(
      for: MoviePilotEpisode.list(rows, season: displayed), context: group.context) {
      return Self.matchedSeason(lookup, ids: ids, series: series, seriesID: group.context.tmdbID,
        server: server, fallback: fallback)
    }

    // 关闭应用内播放时只核对本组涉及的两个季，不扫描整部剧。
    guard let original, displayed != original, ids[displayed] != nil else { return fallback }
    let episodeIDs = Set(rows.compactMap(\.id))
    var matched: Int?
    for number in [displayed, original] where ids[number] != nil {
      let match = try await supplementaryRead {
        let order = number == displayed ? rows
          : try await api.fetchTmdbEpisodes(tmdbID: group.context.tmdbID, season: original, episodeGroup: nil)
        return try await browseMatch(in: number, order: order, episodeIDs: episodeIDs, forSeason: true,
          seriesID: group.context.tmdbID, series: series, server: server, api: api)
      }
      guard let match, match.confirmed else { continue }
      guard matched == nil, match.seasonID == nil || match.seasonID == ids[number].map(server.playbackItemID)
      else { return nil }
      matched = number
    }
    return matched ?? fallback
  }

  static func matchedSeason(
    _ lookup: EpisodePlaybackLookup, ids: [Int: String], series: FavoriteTarget, seriesID: Int, server: PlaybackServer,
    fallback: Int? = nil
  ) -> Int? {
    var matched: Int?
    for (episode, candidates) in lookup.candidates {
      for file in candidates where file.confirmed && file.episode == episode && file.series == seriesID
        && file.belongsToFavoriteSeries(series, on: server) {
        guard let number = file.item.seasonNumber, let seasonID = ids[number],
          matched == nil || matched == number else { return nil }
        if let parent = file.item.episodeSeasonID, server.playbackItemID(parent) != server.playbackItemID(seasonID) {
          return nil
        }
        matched = number
      }
    }
    return matched ?? fallback
  }

  private func resolveEpisode(
    _ episode: FavoriteChild.Episode, season: Int, series: FavoriteTarget, server: PlaybackServer, api: APIService
  ) async throws -> FavoriteTarget? {
    if let selected = episode.file {
      guard selected.series == episode.seriesID, selected.episode == episode.id else { return nil }
      return try await verify(selected, fromGroupPanel: episode.groupID != nil,
        series: series, server: server, api: api)?.target
    }
    guard let order = episode.order else { return nil }
    func match(_ number: Int, _ order: [TmdbEpisode]) async throws -> FileMatch? {
      try await browseMatch(in: number, order: order, episodeIDs: [episode.id], forSeason: false,
        seriesID: episode.seriesID, series: series, server: server, api: api)
    }
    guard let groupID = episode.groupID else {
      return try await match(season, order)?.target
    }

    let grouped = try await api.fetchTmdbEpisodes(tmdbID: episode.seriesID, season: season, episodeGroup: groupID)
    let rows = grouped.filter { $0.id == episode.id }
    guard rows.count == 1, let original = rows.first?.seasonNumber, original >= 0 else { return nil }
    let native = try await supplementaryRead { () async throws -> FileMatch? in
      let order = try await api.fetchTmdbEpisodes(tmdbID: episode.seriesID, season: original, episodeGroup: nil)
      guard order.filter({ $0.id == episode.id }).count == 1 else { return nil }
      return try await match(original, order)
    }
    if let native, native.confirmed { return native.target }
    // 同一季内也可能重排了集号。组内编号只用于找候选，确认单集身份后才覆盖默认匹配。
    let displayed = try await supplementaryRead { try await match(season, grouped) }
    if let displayed, displayed.confirmed { return displayed.target }
    return native?.target
  }

  private struct FileMatch {
    let target: FavoriteTarget
    let seasonID: String?
    let confirmed: Bool
  }

  /// 收藏页展示的简介可以长期复用。用于确定收藏目标的文件身份必须以这次读取为准。
  private func checkDetail(_ target: FavoriteTarget, api: APIService) async throws -> MoviePilotMediaItem {
    try await api.sessionCachedValue(checks, key: target) {
      try await api.fetchFavoriteDetail(target)
    }
  }

  private func cachedMatch(
    _ key: FavoriteMappingStore.Episode, series: FavoriteTarget, store: FavoriteMappingStore, api: APIService
  ) async throws -> FileMatch? {
    guard let id = store.episode(for: key), var target = series.child(id) else { return nil }
    do {
      if status(of: target) != .missing, let item = try await checkDetail(target, api: api).item(),
        store.episode(for: key) == id, item.kind == .episode, item.seriesID == series.itemID, item.seasonNumber == key.season,
        ServerEpisodeIndex.recheck(item, recorded: nil, tmdbEpisodeID: key.tmdbEpisode) == .same {
        target.childCheck = .episode(series: series.itemID, judgement: .init(file: item, tmdbEpisodeID: key.tmdbEpisode))
        return FileMatch(target: target, seasonID: item.episodeSeasonID, confirmed: true)
      }
    } catch let error as APIError where error.isNotFound {}
    guard api.canListFavorite(series), !Task.isCancelled else { throw CancellationError() }
    details.invalidate { $0.target == target }
    if store.episode(for: key) == id { store.forget(key) }
    return nil
  }

  private func browseMatch(
    in season: Int, order: [TmdbEpisode], episodeIDs: Set<Int>, forSeason: Bool,
    seriesID: Int, series: FavoriteTarget, server: PlaybackServer, api: APIService
  ) async throws -> FileMatch? {
    guard !episodeIDs.isEmpty, api.canListFavorite(series) else { return nil }
    let key = SeasonKey(series: series, season: season)
    let store = await mappingStore(api)
    guard api.canListFavorite(series), !Task.isCancelled else { throw CancellationError() }
    let owner = seriesKey(series, api: api)
    var mapping: FavoriteMappingStore.Episode?
    if !forSeason, let episode = episodeIDs.first, episode > 0, seriesID > 0, let owner {
      let entry = FavoriteMappingStore.Episode(series: owner, season: season, tmdbSeries: seriesID, tmdbEpisode: episode)
      mapping = entry
      // 已经拿到完整清单时，按清单判断多版本和文件归属。冷启动时可直接按已确认的编号查一集。
      if episodes.cachedValue(for: key) == nil,
        let match = try await cachedMatch(entry, series: series, store: store, api: api) { return match }
    }
    func candidates(in files: [ServerMediaItem]) -> [EpisodeFileCandidate]? {
      let all = FavoriteChild.Episode.candidates(in: files, season: season, order: order,
        episodeIDs: episodeIDs, seriesID: seriesID, server: server)
      let confirmed = all.filter(\.confirmed)
      let choices = confirmed.isEmpty ? all : confirmed
      guard forSeason || choices.count <= 1 else {
        if let mapping { store.forget(mapping) }
        return nil
      }
      return choices
    }
    func checked(
      _ file: EpisodeFileCandidate, in files: [ServerMediaItem]
    ) async throws -> (match: FileMatch?, stale: Bool) {
      let listing = episodes.observe(files, for: key)
      let previous = mapping.flatMap { store.episode(for: $0) }
      let result: FileMatch?
      var missing = false
      do {
        result = try await verify(file, fromGroupPanel: false, series: series, server: server, api: api)
      } catch let error as APIError where error.isNotFound {
        missing = true
        result = nil
      }
      guard !listing.isSuperseded, api.canListFavorite(series), !Task.isCancelled else { throw CancellationError() }
      if missing, let target = series.child(file.id.itemID) { details.invalidate { $0.target == target } }
      if let mapping {
        if let result, result.confirmed, !file.confirmed || file.item.tmdbEpisodeID == mapping.tmdbEpisode {
          if store.episode(for: mapping) != result.target.itemID { store.record(result.target.itemID, for: mapping) }
        } else if store.episode(for: mapping) == file.id.itemID {
          store.forget(mapping)
        }
      }
      return (result, missing || (result == nil && previous == file.id.itemID))
    }

    // 摘要通常没有外部编号。季面板依次核对候选，找到第一份明确证据就停止。
    var checkedIDs = Set<ServerFileRef>()
    func checkChoices(
      _ files: [ServerMediaItem], choices: [EpisodeFileCandidate], cached: Bool
    ) async throws -> (match: FileMatch?, stale: Bool) {
      for file in choices where checkedIDs.insert(file.id).inserted {
        try Task.checkCancellation()
        let result = try await checked(file, in: files)
        if (cached && result.stale) || !forSeason || result.match?.confirmed == true { return result }
      }
      return (nil, false)
    }

    // 清单中的文件已删除时，即使从未单独打开过这一集，也要重读一次清单。
    if let files = episodes.cachedValue(for: key) {
      guard let choices = candidates(in: files) else { return nil }
      if !choices.isEmpty {
        let result = try await checkChoices(files, choices: choices, cached: true)
        if !result.stale { return result.match }
      }
      episodes.invalidate(key)
    }
    let files = try await api.sessionCachedValue(episodes, key: key) {
      let rows = try await api.fetchFavoriteEpisodes(series, season: season, on: server)
      guard !Task.isCancelled, api.canListFavorite(series) else { throw CancellationError() }
      if let owner { store.reconcile(rows, for: owner, season: season) }
      return rows
    }
    guard let choices = candidates(in: files) else { return nil }
    return try await checkChoices(files, choices: choices, cached: false).match
  }

  /// 补查某一套分季失败不抹掉另一套的结果。取消、撤权和会话变化仍终止整个查找。
  private func supplementaryRead(_ read: () async throws -> FileMatch?) async throws -> FileMatch? {
    try Task.checkCancellation()
    do { return try await read() }
    catch is DecodingError { return nil }
    catch let error as APIError {
      switch error {
      case .invalidResponse, .decodingError, .serverMessage: return nil
      default:
        if error.canRetryRead || error.isNotFound { return nil }
        throw error
      }
    }
  }

  /// 不联网就能判断面板选中的文件会有收藏按钮，面板先按它占位。最终以 `resolve` 为准。
  func expects(_ child: FavoriteChild) -> Bool {
    guard let episode = child.episode, let file = episode.file, file.series == episode.seriesID, file.episode == episode.id,
      let server = apiService?.sessionScope.playbackCoordinator.favoriteCatalog?.server(named: child.series.server),
      let series = child.series.bound(to: server) else { return false }
    return Self.accepts(file, fromGroupPanel: episode.groupID != nil, series: series, server: server)
  }

  private static func accepts(
    _ file: EpisodeFileCandidate, fromGroupPanel: Bool, series: FavoriteTarget, server: PlaybackServer
  ) -> Bool {
    guard file.belongsToFavoriteSeries(series, on: server), !file.isManualOnly else { return false }
    if file.confirmed { return true }
    // 合并文件不一定允许快捷起播。只接受索引明确覆盖的集，随后再比对当前文件的实际范围。
    let covered = file.item.episodeNumberEnd != nil && file.coverage.contains(file.episode)
    guard let match = file.match, match.hasNoContraryEvidence, !match.numberingConflict else { return false }
    return match.acceptsCardPlayback || fromGroupPanel || covered
  }

  private func verify(
    _ file: EpisodeFileCandidate, fromGroupPanel: Bool, series: FavoriteTarget, server: PlaybackServer, api: APIService
  ) async throws -> FileMatch? {
    guard Self.accepts(file, fromGroupPanel: fromGroupPanel, series: series, server: server),
      var target = series.child(file.id.itemID) else { return nil }
    // 中转详情不带路径，合并文件按覆盖的集复核。直连清单仍按文件自己的编号和集号范围复核。
    let coverage = file.item.isEpisodeSummary
      ? EpisodeCoverage(ids: file.coverage, firstID: file.firstCoveredID) : EpisodeCoverage()
    let judgement = EpisodeFileJudgement(file: file.item, tmdbEpisodeID: file.episode, coverage: coverage)
    target.childCheck = .episode(series: series.itemID, judgement: judgement)
    let seasonID = file.item.episodeSeasonID.map(server.playbackItemID)
    if file.confirmed { return FileMatch(target: target, seasonID: seasonID, confirmed: true) }
    guard let fresh = try await checkedEpisode(
      target, seriesID: series.itemID, judgement: judgement, api: api, beforeSaving: false
    ) else { return nil }
    return FileMatch(target: target, seasonID: seasonID ?? fresh.episodeSeasonID.map(server.playbackItemID),
      confirmed: fresh.tmdbEpisodeID == file.episode)
  }

  func favoriteSeries(
    for media: MediaInfo, source: SubscribeSeasonRequest.FavoriteSeries = .lookup()
  ) async -> FavoriteTarget? {
    guard case .lookup(let season, let child) = source else { return source.target }
    guard let apiService, apiService.canUseFavorites, media.identity != nil else { return nil }
    let session = apiService.sessionSnapshot()
    let coordinator = apiService.sessionScope.playbackCoordinator
    if let child {
      // 从单季或单集进来的详情只能沿原服务器反查整剧，不能使用全局入库查询找到的另一份副本。
      let expected = LibraryItemExpectation(media: media)
      guard expected.kind == .series, !expected.externalIDs.isEmpty, apiService.canFavorite(child),
        let row = try? await checkDetail(child, api: apiService),
        ["season", "episode"].contains(row.item_type.lowercased()),
        let parent = child.child(row.series_id), parent != child,
        let series = try? await checkDetail(parent, api: apiService).item(), expected.accepts(series, strict: true),
        apiService.isSessionUnchanged(from: session), !Task.isCancelled, apiService.canFavorite(parent)
      else { return nil }
      return parent
    }
    var catalog = coordinator.selectedServerCatalog
    let item = try? await apiService.fetchMediaServerItemRef(media: media, sourceSeason: season)
    if catalog == nil, item != nil {
      catalog = try? await coordinator.playbackServerCatalog(waitForConnections: false)
    }
    guard apiService.isSessionUnchanged(from: session), !Task.isCancelled,
      let target = FavoriteTarget(item, in: catalog), apiService.canFavorite(target)
    else { return nil }
    return target
  }

  /// 服务器撤下时只移除对应的状态，其他服务器上同号的收藏和进行中的操作不受影响。
  func discard(where matches: (FavoriteTarget) -> Bool) {
    availabilityChanged()
    statusReads.invalidate(where: matches)
    checks.invalidate(where: matches)
    details.invalidate { matches($0.target) }
    seasons.invalidate(where: matches)
    episodes.invalidate { matches($0.series) }
    saving = saving.filter { !matches($0.key) }
    statuses = statuses.filter { !matches($0.value.target) }
  }

  func removeAll() {
    availabilityChanged()
    statusReads.invalidateAll()
    checks.invalidateAll()
    details.invalidateAll()
    mappings = nil
    seasons.invalidateAll()
    episodes.invalidateAll()
    saving.removeAll()
    statuses.removeAll()
  }
}

private extension EpisodeFileCandidate {
  nonisolated func belongsToFavoriteSeries(_ series: FavoriteTarget, on server: PlaybackServer) -> Bool {
    destination == server.destination && id.server == series.server && ownerID.map(server.playbackItemID) == series.itemID
  }
}
