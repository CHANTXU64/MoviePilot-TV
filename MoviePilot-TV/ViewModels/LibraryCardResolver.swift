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

  /// 一次读一批卡片在服务器上的编号，没读到时返回 false。
  func preload(_ cards: [(id: String, item: MediaServerPlayItem)], on server: PlaybackServer) async -> Bool {
    let session = api.sessionSnapshot()
    guard !cards.isEmpty, isCurrent(server, session: session) else { return false }
    let coordinator = api.sessionScope.playbackCoordinator
    guard let raw = await coordinator.libraryCardItems(server: server, itemIDs: cards.map(\.id)),
      isCurrent(server, session: session) else { return false }
    var updated = links
    for card in cards {
      let key = Key(server: server.name, id: card.id)
      let item = raw[key.id]
      let link = item.flatMap { LibraryItemLink(item: $0) }
      batchItems[key] = link.map { BatchItem(link: $0, addedAt: item?.addedAt) }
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
