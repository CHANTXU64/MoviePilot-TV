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

  let moviePilotDetails: CoalescingCache<Key, MoviePilotMediaItem>
  private let parts: CoalescingCache<PlaybackPartsKey, PartList>

  init(now: @escaping () -> Date) {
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
    combinedEpisodes = combinedEpisodes.filter { $0.key.server != server }
    moviePilotDetails.invalidate { $0.server == server }
    episodeMaps.invalidate { $0.series.server == server }
    parts.invalidate { $0.connection == server }
  }

  func invalidateDetails() {
    moviePilotDetails.invalidateAll()
    episodeMaps.invalidateAll()
    parts.invalidate { $0.policy == .derivedFromItem }
  }

  func invalidateParts() { parts.invalidateAll() }

  func invalidateAll() {
    combinedEpisodes.removeAll()
    moviePilotDetails.invalidateAll()
    episodeMaps.invalidateAll()
    invalidateParts()
  }
}
