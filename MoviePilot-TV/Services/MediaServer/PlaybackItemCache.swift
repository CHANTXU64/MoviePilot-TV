import Foundation

/// 一次登录中的播放条目缓存。详情包含观看记录，分段列表可能直接由多份详情组成。
@MainActor
final class PlaybackItemCache {
  nonisolated deinit {}

  nonisolated struct Key: Hashable, Sendable {
    let server: UUID
    let destination: PlaybackServer.Destination
    let itemID: String

    init(server: PlaybackServer, itemID: String) {
      self.server = server.identity
      destination = server.destination
      self.itemID = server.playbackItemID(itemID)
    }
  }

  nonisolated struct SeasonKey: Hashable, Sendable {
    let series: Key
    let season: ServerEpisodeRead.Season
  }

  /// 同一次按季读取的映射和经本人详情核实的文件一起过期。强刷替换整份结果。
  @MainActor final class SeasonMap {
    let entries: [Int: String]
    var notifiedSeries: Set<Int> = []
    var verified: [Int: (series: Int, target: MoviePilotEpisode, file: ServerMediaItem)] = [:]

    let numbersByItem: [String: [Int]]

    init(_ entries: [Int: String]) {
      self.entries = entries
      numbersByItem = Dictionary(grouping: entries.keys) { entries[$0] ?? "" }
    }

    enum Comparison { case same, additional, incomplete, conflictingIDs }

    func compare(to season: ServerEpisodeRead.Season) -> Comparison {
      // 映射每集只返回一份，列表则可能含同集多个版本。
      let numbers = Set(season.listed.values)
      for number in numbers {
        if let mapped = entries[number], season.listed[mapped] != number { return .conflictingIDs }
      }
      guard numbers.isSubset(of: entries.keys) else { return .incomplete }
      return entries.count == numbers.count ? .same : .additional
    }

    nonisolated deinit {}
  }

  let episodeMaps: CoalescingCache<SeasonKey, SeasonMap>

  /// 按本人清单中的文件分别更新合并范围。清单和详情共用同一份，起播前复核才对得上。
  /// 它描述文件本身，不随详情缓存过期，否则播放中途换版会把同一份文件当成已变化。
  private var combinedEpisodes: [Key: ClosedRange<Int>] = [:]

  func setCombined(_ ranges: [String: ClosedRange<Int>], of items: some Sequence<String>, on server: PlaybackServer) {
    for id in items { combinedEpisodes[Key(server: server, itemID: id)] = ranges[id] }
  }

  func isCombined(_ id: String, first: Int, on server: PlaybackServer) -> Bool {
    guard let range = combinedEpisodes[Key(server: server, itemID: id)] else { return false }
    return range.lowerBound == first && range.upperBound > first
  }

  func covering(_ item: MoviePilotMediaItem, on server: PlaybackServer) -> MoviePilotMediaItem {
    guard let id = item.item_id else { return item }
    return item.covering(combinedEpisodes[Key(server: server, itemID: id)])
  }

  func cachedDetail(for key: Key) -> ServerMediaItem? {
    moviePilotDetails.cachedValue(for: key)?.covering(combinedEpisodes[key]).item()
  }

  private struct PartList: Sendable {
    let files: [PlaybackPart]
    let policy: AdditionalPartsCachePolicy
  }

  nonisolated struct DisplayKey: Hashable, Sendable {
    let server: UUID
    let target: FavoriteTarget
  }

  typealias DisplayCache = CoalescingCache<DisplayKey, MoviePilotMediaItem>
  private static let displayLifetime: TimeInterval = 12 * 3600
  private static let displayCapacity = 512
  private static let directoryLifetime: TimeInterval = 10 * 60
  private(set) lazy var display = DisplayCache(ttl: Self.displayLifetime, capacity: Self.displayCapacity,
    renewsTTLOnAccess: false, cancelsAbandonedLoads: true,
    ttlForEntry: { [weak self] key, item in self?.displayTTL(key, item) }, now: now)

  /// 后台任务没有可供客户端追踪的完成编号。只记录作品范围，自动识别时不能排除其他作品。
  private struct PendingWork: Hashable {
    let type: String?
    let identity: MediaIdentity?
  }

  /// 只比较能反映换片、重新识别或目录变化的字段。观看进度、签名图片地址等不能证明文件变化。
  private struct DisplaySnapshot: Equatable {
    let title: String
    let ids: [String: String]
    let children: Int?
    let sizes: [Int64?]?
  }

  private let now: () -> Date
  private var pending: [PendingWork: Date] = [:]
  private var provisional: [DisplayKey: DisplaySnapshot] = [:]

  func notePendingTransfer(_ form: ReorganizeForm, previous: TransferHistory?) {
    let submitted = now()
    pending = pending.filter { submitted.timeIntervalSince($0.value) < Self.displayLifetime }
    provisional.removeAll()
    // 重整可能删除旧目标、另存为不同作品，两边的媒体服务器索引都可能滞后。
    if form.logid > 0 {
      let old = previous?.id == form.logid ? previous : nil
      let identity = MediaIdentifier.resolve(source: old?.media_source, mediaId: old?.media_id)
      pending[PendingWork(type: MediaIdentifier.normalizedTMDBType(old?.type), identity: identity)] = submitted
    }
    if !form.from_history || form.logid <= 0 {
      let identity = MediaIdentifier.resolve(source: form.media_source, mediaId: form.media_id,
        tmdbId: form.tmdbid, doubanId: form.doubanid, bangumiId: form.bangumiid, anilistId: form.anilistid)
      pending[PendingWork(type: MediaIdentifier.normalizedTMDBType(form.type_name), identity: identity)] = submitted
    }
    if pending.count >= Self.displayCapacity {
      pending = [PendingWork(type: nil, identity: nil): submitted]
    }
  }

  /// 不把排队期间的播放详情提升为长期展示资料。原有播放预热和合并在途读取仍可用。
  func needsTransferCheck(_ item: MoviePilotMediaItem) -> Bool {
    pendingSince(item) != nil
  }

  private func pendingSince(_ item: MoviePilotMediaItem) -> Date? {
    guard !pending.isEmpty else { return nil }
    let cutoff = now().addingTimeInterval(-Self.displayLifetime)
    let kind: String? = switch item.item_type.lowercased() {
    case "movie": "movie"
    case "series", "show", "season", "episode": "tv"
    default: nil
    }
    let ids = item.libraryWorkIDs
    var latest: Date?
    for (work, date) in pending where date > (latest ?? cutoff) {
      if let type = work.type, let kind, type != kind { continue }
      if work.identity?.matchesLibraryWork(ids) == false { continue }
      latest = date
    }
    return latest
  }

  private func displayTTL(_ key: DisplayKey, _ item: MoviePilotMediaItem) -> TimeInterval? {
    guard item.title.nilIfBlank != nil else { return nil }
    guard let submitted = pendingSince(item) else { return Self.displayLifetime }
    // 没有完成信号时，首个目录周期按需核实，之后至多复用一个目录周期。
    // 限制从提交时算起，反复进页不延长，也不为此启动后台轮询。
    if now().timeIntervalSince(submitted) >= Self.directoryLifetime { return Self.directoryLifetime }
    let snapshot = DisplaySnapshot(title: item.title, ids: item.libraryWorkIDs, children: item.child_count,
      sizes: item.media_sources?.map(\.size))
    if let old = provisional[key], old != snapshot {
      // 文件可能分批入库。已变化的条目可以复用，但仍按目录的周期复核，避免把中间版本固定半天。
      return Self.directoryLifetime
    }
    if provisional.count < Self.displayCapacity { provisional[key] = snapshot }
    return nil
  }

  /// 仅用于再次核对原服务器上的编号，不保存入库结论、用户进度或播放地址。
  let libraryIDs: CoalescingCache<MediaStatusQuery, Key>

  nonisolated struct TrailerKey: Hashable, Sendable {
    let item: Key
    let connection: UUID
    let expected: LibraryItemExpectation
    let strict: Bool
    let remoteOnly: Bool
  }

  /// 只保存客户端已验证的文件标识和视频编号。点播时重新找文件、生成播放路由。
  struct TrailerHint: Sendable {
    let file: ServerTrailerAdapter.File?
    let video: TrailerVideoID?
    let tmdbID: Int?
    let strict: Bool
  }

  nonisolated struct WorkKey: Hashable, Sendable {
    let item: Key
    let connection: UUID
    let batch: Bool
  }

  /// 仅供卡片、搜索和手动跳转。只保留能确认电影、整剧身份的展示字段，不把文件或续播状态交给播放。
  let works: CoalescingCache<WorkKey, ServerMediaItem?>
  let trailers: CoalescingCache<TrailerKey, TrailerHint?>
  let directDirectories: CoalescingCache<Key, ServerEpisodeRead>
  nonisolated struct DirectoryKey: Hashable, Sendable {
    let series: Key
    let browseOnly: Bool
  }

  nonisolated struct DirectorySeason: Hashable, Sendable {
    let directory: DirectoryKey
    let id: String?
    let number: Int?
    let count: Int?
    let title: String
  }

  // 季表没有观看进度的修订号。跨页面只留分集预览，续播和选集用本轮本人清单。
  let seasonLists: CoalescingCache<DirectoryKey, [MoviePilotMediaItem]>
  let directorySeasons: CoalescingCache<DirectorySeason, ServerEpisodeRead>
  let moviePilotDetails: CoalescingCache<Key, MoviePilotMediaItem>
  private let parts: CoalescingCache<PlaybackPartsKey, PartList>

  init(now: @escaping () -> Date) {
    self.now = now
    libraryIDs = CoalescingCache(ttl: 3600, capacity: 1024, renewsTTLOnAccess: false, now: now)
    works = CoalescingCache(ttl: 3600, capacity: 256, renewsTTLOnAccess: false, cancelsAbandonedLoads: true,
      ttlForValue: { item in
        guard let item, LibraryItemLink(item: item)?.tmdbID != nil else { return nil }
        return 3600
      }, now: now)
    trailers = CoalescingCache(ttl: 3600, capacity: 96, renewsTTLOnAccess: false, cancelsAbandonedLoads: true,
      ttlForValue: { $0?.file != nil || $0?.video != nil ? 3600 : nil }, now: now)
    // 直连没有按季修订信息，目录带本人进度，只在同一次打开中共享请求。
    directDirectories = CoalescingCache(ttl: 0, capacity: 1, cancelsAbandonedLoads: true, ttlForValue: { _ in nil }, now: now)
    seasonLists = CoalescingCache(ttl: 0, capacity: 1, cancelsAbandonedLoads: true, ttlForValue: { _ in nil }, now: now)
    directorySeasons = CoalescingCache(ttl: Self.directoryLifetime, capacity: 80, renewsTTLOnAccess: false, cancelsAbandonedLoads: true,
      ttlForValue: { $0.items.isEmpty || !$0.gaps.isEmpty || !$0.unreadSeasons.isEmpty ? nil : Self.directoryLifetime },
      previewOnly: { ServerEpisodeRead(items: $0.items.map { $0.directoryPreview() }) }, now: now)
    moviePilotDetails = CoalescingCache(
      ttl: MoviePilotMediaClient.detailTTL, capacity: 32, renewsTTLOnAccess: false, now: now)
    let ttl = EpisodeResolver.episodeIndexTTL
    episodeMaps = CoalescingCache(
      ttl: ttl, capacity: 32, renewsTTLOnAccess: false, cancelsAbandonedLoads: true, now: now)
    parts = CoalescingCache(
      ttl: ttl, capacity: 128, renewsTTLOnAccess: false, cancelsAbandonedLoads: true,
      ttlForValue: { $0.policy == .independent && !$0.files.isEmpty ? ttl : nil }, now: now)
  }

  /// 已完成的详情仍由连接在使用时复核有效期。等待者只绑定按下时的那次加载。
  func prewarmedItem(for key: Key, deadline: ContinuousClock.Instant) -> PlaybackPrewarmRequest? {
    if moviePilotDetails.cachedValue(for: key) != nil {
      return PlaybackPrewarmRequest(deadline: deadline, state: .hit, serverIdentity: key.server)
    }
    guard let wait = moviePilotDetails.pendingLoad(for: key) else { return nil }
    return PlaybackPrewarmRequest(deadline: deadline, state: .inFlight, serverIdentity: key.server, pendingItem: wait)
  }

  func additionalParts(
    for key: PlaybackPartsKey, forceRefresh: Bool, panel: PlaybackPanelRead? = nil, validate: () throws -> Void,
    load: @escaping @MainActor () async throws -> [PlaybackPart]
  ) async throws -> [PlaybackPart] {
    if forceRefresh { parts.removeCachedValue(forKey: key) }
    return try await parts.value(for: key, forceRefresh: forceRefresh, flightGroup: panel?.flightGroup, validate: validate) {
      PartList(files: try await load(), policy: key.policy)
    }.files
  }

  func didReport(_ item: PlaybackReporter.Item, update: PlaybackReporter.Update?) {
    if let destination = item.identity.destination {
      moviePilotDetails.invalidate { $0.destination == destination && $0.itemID == item.itemID }
    }
    if let update, update.progress.itemID != update.target.primary.itemID {
      parts.invalidate { $0.target == update.target }
    }
  }

  func invalidate(server: UUID) {
    provisional = provisional.filter { $0.key.server != server }
    libraryIDs.invalidate { libraryIDs.cachedValue(for: $0)?.server == server }
    display.invalidate { $0.server == server }
    works.invalidate { $0.item.server == server }
    trailers.invalidate { $0.item.server == server }
    directDirectories.invalidate { $0.server == server }
    seasonLists.invalidate { $0.series.server == server }
    directorySeasons.invalidate { $0.directory.series.server == server }
    combinedEpisodes = combinedEpisodes.filter { $0.key.server != server }
    moviePilotDetails.invalidate { $0.server == server }
    episodeMaps.invalidate { $0.series.server == server }
    parts.invalidate { $0.connection == server }
  }

  func invalidateDetails() {
    // 作品编号由条目详情派生，显式核对后不能再从旧详情拿到变更前的编号。
    works.invalidateAll()
    trailers.invalidateAll()
    moviePilotDetails.invalidateAll()
    episodeMaps.invalidateAll()
    parts.invalidate { $0.policy == .derivedFromItem }
  }

  /// 编号已被替换，旧文件不能再从详情、目录预览或预告片入口读回。
  func invalidateLibraryItem(_ key: Key) {
    moviePilotDetails.invalidate(key)
    works.invalidate { $0.item == key }
    trailers.invalidate { $0.item == key }
    display.invalidate { $0.server == key.server && $0.target.itemID == key.itemID }
    invalidateDirectory(key)
  }

  func invalidateParts() { parts.invalidateAll() }

  func invalidateWatchState(on destinations: Set<PlaybackServer.Destination>) {
    directDirectories.invalidate { destinations.contains($0.destination) }
    seasonLists.invalidate { destinations.contains($0.series.destination) }
    directorySeasons.invalidate { destinations.contains($0.directory.series.destination) }
    // 无法确定具体分卷或版本时，同一目标内全部更新。
    parts.invalidate { key in
      guard let destination = key.target.primary.identity.destination else { return true }
      return destinations.contains(destination)
    }
  }

  /// 已核实分集失效。相同集数下换文件不会改变季表，浏览和仅浏览两套目录一起丢弃。
  func invalidateEpisode(_ id: String, seriesID: String, on server: PlaybackServer) {
    let series = Key(server: server, itemID: seriesID)
    let file = Key(server: server, itemID: id)
    moviePilotDetails.invalidate(file)
    combinedEpisodes[file] = nil
    invalidateDirectory(series)
  }

  private func invalidateDirectory(_ series: Key) {
    episodeMaps.invalidate { $0.series == series }
    directDirectories.invalidate(series)
    seasonLists.invalidate { $0.series == series }
    directorySeasons.invalidate { $0.directory.series == series }
  }

  func invalidateDirectories() {
    directDirectories.invalidateAll()
    seasonLists.invalidateAll()
    directorySeasons.invalidateAll()
  }

  func invalidateAll() {
    libraryIDs.invalidateAll()
    display.invalidateAll()
    works.invalidateAll()
    trailers.invalidateAll()
    invalidateDirectories()
    combinedEpisodes.removeAll()
    moviePilotDetails.invalidateAll()
    episodeMaps.invalidateAll()
    invalidateParts()
  }
}
