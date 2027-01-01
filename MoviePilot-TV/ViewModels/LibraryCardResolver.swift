import Combine
import Foundation

/// 首页和浏览页共用的卡片识别。列表只取服务器已有的编号，停留、按下或手动重查才允许按标题识别。
@MainActor
final class LibraryCardResolver: ObservableObject {
  nonisolated deinit {}

  enum Trigger {
    case focus(FocusedMedia?)
    case press(MediaActionAttempt)
    case detail(MediaActionAttempt)
    case manual(MediaActionAttempt?)

    /// 详情可以沿用已匹配的编号，手动识别还会重查服务器条目与上次的标题匹配。
    var isExplicit: Bool {
      switch self {
      case .detail, .manual: true
      case .focus, .press: false
      }
    }

    var refreshesServerItem: Bool {
      if case .manual = self { return true }
      return false
    }
  }

  struct Result: Equatable {
    let link: LibraryItemLink
    /// 条目自己的编号可以确认跳转，标题匹配的结果仍需详情页核对。
    let isConfirmedByItem: Bool
    var input: MediaRecognitionOrigin?
    var seriesItemID: String?
    var seriesTitle: String?
  }

  private struct Key: Hashable {
    let server: String
    let id: String
  }

  enum BatchSource { case library, refresh, poll }

  /// 最近添加没有刮削修订号。只比较作品线索，收藏、观看进度和临时图片地址不影响编号。
  private struct CardIdentity: Equatable {
    let server: UUID
    let instance: String?
    let rawID: String?
    let title: String
    let subtitle: String?
    let year: String?
    let type: String?
    let kind: String?

    init(_ item: MediaServerPlayItem, on server: PlaybackServer) {
      self.server = server.identity
      instance = item.server_id?.value
      rawID = item.raw_id?.value
      title = item.title
      subtitle = item.subtitle
      year = item.year
      type = item.type
      kind = item.item_type
    }
  }

  private struct LatestCheck {
    let identity: CardIdentity
    let checkedAt: Date

    // 普通库行也可能补齐或撤销编号。按当前结论选择有效期，不改变最近添加的核验时间。
    func isFresh(at now: Date, link: LibraryItemLink?) -> Bool {
      now.timeIntervalSince(checkedAt) < (link?.tmdbID == nil ? 60 : 3600)
    }
  }
  // 每台服务器只跟踪上一次成功返回的最近添加行。链接仍以 batchItems 的最新结果为准。
  private var latestChecks: [String: [String: LatestCheck]] = [:]

  private let api: APIService
  /// 批量读取的原始结论与卡片的展示结果分开。单条详情的有效期由连接自己控制。
  private struct BatchItem {
    let link: LibraryItemLink
    let addedAt: Date?
  }
  private var batchItems: [Key: BatchItem] = [:]
  @Published private var links: [Key: Result] = [:]
  /// 先发布链接，随后通知报过缺图的卡片按新编号取图。
  let linksChanged = PassthroughSubject<String, Never>()

  init(apiService: APIService) { api = apiService }

  func canAutoRecognize(in library: MediaLibrary?) -> Bool {
    api.isValid && api.playbackAvailability.canReadMediaRows && api.accessPolicy.canViewDetails
      && (library.map { LibraryMoviePreferences.shared.recognizes($0, baseURL: api.baseURL) }
        ?? api.accountData.bool(for: .autoRecognizeLibraryItems))
  }

  func clear(servers: Set<String>? = nil) {
    func keep(_ key: Key) -> Bool { servers?.contains(key.server) == false }
    links = links.filter { keep($0.key) }
    batchItems = batchItems.filter { keep($0.key) }
    latestChecks = latestChecks.filter { servers?.contains($0.key) == false }
  }

  func discardUnconfirmed(where rejected: (LibraryItemLink?) -> Bool) {
    let kept = links.filter { $0.value.isConfirmedByItem || !rejected($0.value.link) }
    if kept.count != links.count { links = kept }
  }

  func link(for item: MediaServerPlayItem, server: String, playableID: String?, resume: Bool = false) -> Result? {
    let id = playableID ?? LibraryRecognitionInput(item, resume: resume).id
    guard let result = links[Key(server: server, id: id)] else { return nil }
    if result.isConfirmedByItem { return result }
    let input = LibraryRecognitionInput(item, resume: resume, seriesTitle: result.seriesTitle)
    return result.input == input.origin ? result : nil
  }

  private func isCurrent(_ server: PlaybackServer, session: APIServiceSessionSnapshot) -> Bool {
    !Task.isCancelled && api.isSessionUnchanged(from: session) && api.playbackAvailability.canReadMediaRows
      && api.accessPolicy.canViewDetails && api.sessionScope.playbackCoordinator.isCurrentDestination(server.destination)
  }

  private func isRejected(_ id: Int, for input: LibraryRecognitionInput) async -> Bool {
    let excluded = await api.rejectedRecognitionTargets(for: input.origin)
    let kind = MediaTitleMatching.mediaKind(input.type)
    return excluded.contains { $0.id == id && (kind == nil || $0.type == kind) }
  }

  /// 缺图时仅从当前账号的历史读取。即使未命中也不查服务器条目、不搜片名、不修改重试进度。
  func savedArtworkLink(
    for item: MediaServerPlayItem, on server: PlaybackServer, resume: Bool
  ) async -> LibraryItemLink? {
    let session = api.sessionSnapshot()
    let library = MediaLibraryServer(name: server.name, destination: server.destination)
    let input = LibraryRecognitionInput(item, resume: resume)
    guard !item.isCollection, !item.needsSeriesTitle, isCurrent(server, session: session),
      let namespace = api.sessionScope.playbackCoordinator.recognitionNamespace(for: library),
      let id = api.sessionScope.libraryRecognition.match(input.key(namespace), account: api.accountData),
      !(await isRejected(id, for: input)), isCurrent(server, session: session) else { return nil }
    return .detail(tmdbID: id, mediaType: input.type ?? "")
  }

  /// 列表照常读，只有轮询允许跳过刚核实过的条目。失败和批查漏项不标记为已核实。
  func preload(
    _ cards: [(id: String, item: MediaServerPlayItem)], on server: PlaybackServer, source: BatchSource
  ) async -> Bool {
    let session = api.sessionSnapshot()
    guard isCurrent(server, session: session) else { return false }
    let now = api.mediaServerCacheTime
    var pending = cards
    if source != .library {
      let previous = latestChecks[server.name] ?? [:]
      var kept: [String: LatestCheck] = [:]
      var seen = Set<String>()
      pending = cards.filter { card in
        guard seen.insert(card.id).inserted else { return false }
        guard let check = previous[card.id] else { return true }
        let key = Key(server: server.name, id: card.id)
        guard check.identity == CardIdentity(card.item, on: server) else {
          // 条目号可能被复用。新查失败也不能再凭旧编号跳转。
          batchItems[key] = nil
          if links[key] != nil { links[key] = nil }
          return true
        }
        guard source == .poll, check.isFresh(at: now, link: batchItems[key]?.link) else { return true }
        kept[card.id] = check
        return false
      }
      latestChecks[server.name] = kept
    }
    guard !pending.isEmpty else { return true }
    let coordinator = api.sessionScope.playbackCoordinator
    guard let raw = await coordinator.libraryCardItems(server: server, itemIDs: pending.map(\.id)),
      isCurrent(server, session: session) else { return false }
    var updated = links
    for card in pending {
      let key = Key(server: server.name, id: card.id)
      let item = raw[key.id]
      // 普通库行的批查漏项不能抹掉最近添加已经核实的编号，否则下轮只剩核验时间却没有链接。
      if source == .library, item == nil, let check = latestChecks[server.name]?[card.id],
        check.identity.server == server.identity, check.isFresh(at: now, link: batchItems[key]?.link) { continue }
      let link = item.flatMap { LibraryItemLink(item: $0) }
      batchItems[key] = link.map { BatchItem(link: $0, addedAt: item?.addedAt) }
      if source != .library, item != nil {
        // 确认的作品编号按小时重验。暂未刮到编号或实际是单集时，一分钟后再查（约六轮）。
        latestChecks[server.name, default: [:]][card.id] = LatestCheck(
          identity: CardIdentity(card.item, on: server), checkedAt: now)
      }
      // 列表可能省略条目类型。单集的编号不能判断所属剧是否已匹配。
      if item?.kind == .episode { continue }
      if link == .libraryOnly {
        let input = LibraryRecognitionInput(card.item)
        if updated[key]?.isConfirmedByItem == true || updated[key]?.input != input.origin { updated[key] = nil }
      } else {
        updated[key] = link.map { Result(link: $0, isConfirmedByItem: true) }
      }
    }
    if updated != links {
      links = updated
      linksChanged.send(server.name)
    }
    return true
  }

  /// 单集卡片和续播卡片都需要作品编号。已做过预热的只补查尚未读取的所属剧。
  private func workLink(
    itemID: String?, on server: PlaybackServer, type: String?, resume: Bool, trigger: Trigger
  ) async -> Result? {
    guard let itemID else { return nil }
    let file: ServerMediaItem?
    if resume, case .focus(let media) = trigger {
      if let id = media?.knownWorkID {
        return Result(link: .detail(tmdbID: id, mediaType: type ?? ""), isConfirmedByItem: true)
      }
      guard case .item(let raw) = media else { return nil }
      file = raw
    } else {
      file = nil
    }
    guard let work = await api.sessionScope.playbackCoordinator.lookupServerWork(
      serverName: server.name, itemID: itemID, destination: server.destination, focusedItem: file,
      refresh: trigger.refreshesServerItem) else { return nil }
    let seriesTitle = work.type == "电视剧" ? work.title : nil
    guard let info = work.identity, let id = MediaIdentifier.validNumericIdentifier(info.tmdb_id) else {
      return Result(link: .libraryOnly, isConfirmedByItem: false, seriesTitle: seriesTitle)
    }
    return Result(link: .detail(tmdbID: id, mediaType: info.type ?? type ?? ""), isConfirmedByItem: true,
      seriesItemID: work.type == "电视剧" ? work.itemID : nil, seriesTitle: seriesTitle)
  }

  func resolve(
    _ item: MediaServerPlayItem, on server: PlaybackServer, itemID: String?,
    resume: Bool, library: MediaLibrary? = nil, trigger: Trigger
  ) async throws -> Result {
    let session = api.sessionSnapshot()
    func validate() throws {
      guard isCurrent(server, session: session) else { throw CancellationError() }
      let allowed = switch trigger {
      case .focus: canAutoRecognize(in: library)
      case .press(let attempt), .detail(let attempt): attempt.canPublish
      case .manual(let attempt): attempt?.canPublish != false
      }
      guard allowed else { throw CancellationError() }
    }
    try validate()
    let coordinator = api.sessionScope.playbackCoordinator
    let libraryServer = MediaLibraryServer(name: server.name, destination: server.destination)
    guard !item.isCollection, let namespace = coordinator.recognitionNamespace(for: libraryServer)
    else { throw CancellationError() }
    var input = LibraryRecognitionInput(item, resume: resume)
    let key = Key(server: server.name, id: itemID ?? input.id)
    func confirmed() -> Result? {
      guard itemID != nil, let link = batchItems[key]?.link, link.tmdbID != nil else { return nil }
      return Result(link: link, isConfirmedByItem: true)
    }
    func publish(_ result: Result) -> Result {
      if (!resume || result.isConfirmedByItem), links[key] != result {
        links[key] = result
        linksChanged.send(server.name)
      }
      return result
    }

    if let result = confirmed() { return result }
    // 手动识别可能只得到片名匹配。下一轮要让服务器刚刮到的编号及时纠正它。
    if trigger.refreshesServerItem { latestChecks[server.name]?[key.id] = nil }
    var addedAt = batchItems[key]?.addedAt
    if resume || item.needsSeriesTitle || item.playbackKind == .episode ||
      (item.isMovieOrSeries && !api.playbackAvailability.isEnabled()) {
      let work = await workLink(itemID: itemID, on: server, type: input.type, resume: resume, trigger: trigger)
      try validate()
      if let result = confirmed() { return result }
      if let work, work.isConfirmedByItem { return publish(work) }
      if item.needsSeriesTitle {
        guard let title = work?.seriesTitle else { return Result(link: .libraryOnly, isConfirmedByItem: false) }
        input = LibraryRecognitionInput(item, seriesTitle: title)
      }
    } else if let itemID, batchItems[key] == nil || trigger.refreshesServerItem {
      let raw = await coordinator.libraryCardItem(server: server, itemID: itemID,
        identityOnly: true, refresh: trigger.refreshesServerItem)
      try validate()
      if let result = confirmed() { return result }
      if let raw, let link = LibraryItemLink(item: raw) {
        if batchItems[key] != nil {
          batchItems[key] = BatchItem(link: link, addedAt: raw.addedAt)
        }
        if link.tmdbID != nil {
          return publish(Result(link: link, isConfirmedByItem: true))
        }
      }
      addedAt = raw?.addedAt ?? addedAt
    }
    let history = api.sessionScope.libraryRecognition
    let historyKey = input.key(namespace)
    var match = history.match(historyKey, account: api.accountData)
    if let id = match {
      let rejected = await isRejected(id, for: input)
      try validate()
      if let result = confirmed() { return result }
      if rejected {
        history.forgetMatch(historyKey, account: api.accountData)
        match = nil
      }
    }

    let shouldSearch: Bool
    switch trigger {
    case .manual: shouldSearch = true
    case .detail: shouldSearch = match == nil || history.shouldCheck(historyKey, addedAt: addedAt)
    case .focus, .press: shouldSearch = canAutoRecognize(in: library) && history.shouldCheck(historyKey, addedAt: addedAt)
    }
    if shouldSearch {
      do {
        match = try await api.cachedRecognizedTmdbId(
          title: input.title, year: input.year, type: input.type, origin: input.origin,
          refreshRecognition: trigger.refreshesServerItem || history.needsFreshResult(historyKey, addedAt: addedAt),
          retryMiss: trigger.isExplicit)
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        try validate()
        if let result = confirmed() { return result }
        history.failed(historyKey)
        throw error
      }
      try validate()
      if let result = confirmed() { return result }
      guard trigger.isExplicit || canAutoRecognize(in: library) else { throw CancellationError() }
      history.record(match, key: historyKey, addedAt: addedAt, account: api.accountData)
    }
    let result = Result(
      link: match.map { .detail(tmdbID: $0, mediaType: input.type ?? "") } ?? .libraryOnly,
      isConfirmedByItem: false, input: input.origin, seriesTitle: item.needsSeriesTitle ? input.title : nil)
    // 本次可直接播放不代表已经确认无匹配。跳过查询时保留原来的卡片状态。
    guard shouldSearch || match != nil || history.hasConfirmedMiss(historyKey) else { return result }
    return publish(result)
  }
}
