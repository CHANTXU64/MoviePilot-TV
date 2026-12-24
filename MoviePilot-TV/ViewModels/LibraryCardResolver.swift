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

    /// 详情可以沿用已匹配的编号，手动识别还会重查上次的标题匹配。
    var isExplicit: Bool {
      switch self {
      case .detail, .manual: true
      case .focus, .press: false
      }
    }
  }

  struct Result: Equatable {
    let link: LibraryItemLink
    /// 条目自己的编号可以确认跳转，标题匹配的结果仍需详情页核对。
    let isConfirmedByItem: Bool
    var input: MediaRecognitionOrigin?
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
  private var readers: [Key: UUID] = [:]
  @Published private var links: [Key: Result] = [:]
  /// 先发布链接，随后通知报过缺图的卡片按新编号取图。
  let linksChanged = PassthroughSubject<String, Never>()

  init(apiService: APIService) { api = apiService }

  var canAutoRecognize: Bool {
    api.isValid && api.playbackAvailability.canReadMediaRows && api.accessPolicy.canViewDetails
      && api.accountData.bool(for: .autoRecognizeLibraryItems)
  }

  func clear(servers: Set<String>? = nil) {
    func keep(_ key: Key) -> Bool { servers?.contains(key.server) == false }
    links = links.filter { keep($0.key) }
    readers = readers.filter { keep($0.key) }
    batchItems = batchItems.filter { keep($0.key) }
  }

  func discardUnconfirmed(where rejected: (LibraryItemLink?) -> Bool) {
    let kept = links.filter { $0.value.isConfirmedByItem || !rejected($0.value.link) }
    if kept.count != links.count { links = kept }
  }

  func link(for item: MediaServerPlayItem, server: String, playableID: String?, resume: Bool = false) -> Result? {
    let input = LibraryRecognitionInput(item, resume: resume)
    guard let result = links[Key(server: server, id: playableID ?? input.id)],
      result.isConfirmedByItem || result.input == input.origin else { return nil }
    return result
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
    guard !item.isCollection, isCurrent(server, session: session),
      let namespace = api.sessionScope.playbackCoordinator.recognitionNamespace(for: library),
      let id = api.sessionScope.libraryRecognition.match(input.key(namespace), account: api.accountData),
      !(await isRejected(id, for: input)), isCurrent(server, session: session) else { return nil }
    return .detail(tmdbID: id, mediaType: input.type ?? "")
  }

  /// 各入口可能同时预读部分相同的卡片，按条目接受最新一批结果。
  func preload(_ cards: [(id: String, item: MediaServerPlayItem)], on server: PlaybackServer) async {
    let session = api.sessionSnapshot()
    guard !cards.isEmpty, isCurrent(server, session: session) else { return }
    let batch = UUID()
    let keys = cards.map { Key(server: server.name, id: $0.id) }
    for key in keys { readers[key] = batch }
    defer {
      for key in keys where readers[key] == batch { readers[key] = nil }
    }
    let coordinator = api.sessionScope.playbackCoordinator
    guard let raw = await coordinator.libraryCardItems(server: server, itemIDs: cards.map(\.id)),
      isCurrent(server, session: session) else { return }
    var updated = links
    for (key, card) in zip(keys, cards) where readers[key] == batch {
      let input = LibraryRecognitionInput(card.item)
      let link = raw[key.id].flatMap { LibraryItemLink(item: $0) }
      batchItems[key] = link.map { BatchItem(link: $0, addedAt: raw[key.id]?.addedAt) }
      if link == .libraryOnly {
        if updated[key]?.isConfirmedByItem == true || updated[key]?.input != input.origin { updated[key] = nil }
      } else {
        updated[key] = link.map { Result(link: $0, isConfirmedByItem: true) }
      }
    }
    if updated != links {
      links = updated
      linksChanged.send(server.name)
    }
  }

  func resolve(
    _ item: MediaServerPlayItem, on server: PlaybackServer, playableID: String?,
    resume: Bool, trigger: Trigger
  ) async throws -> Result {
    let session = api.sessionSnapshot()
    func validate() throws {
      guard isCurrent(server, session: session) else { throw CancellationError() }
      let allowed = switch trigger {
      case .focus: canAutoRecognize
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
    let input = LibraryRecognitionInput(item, resume: resume)
    let key = Key(server: server.name, id: playableID ?? input.id)
    func confirmed() -> Result? {
      guard !resume, let link = batchItems[key]?.link, link.tmdbID != nil else { return nil }
      return Result(link: link, isConfirmedByItem: true)
    }
    func publish(_ result: Result) -> Result {
      if !resume, links[key] != result {
        links[key] = result
        linksChanged.send(server.name)
      }
      return result
    }

    if resume, case .focus(let media?) = trigger {
      let id = await coordinator.focusedWorkTMDBID(media, serverName: server.name, destination: server.destination)
      try validate()
      if let id {
        return Result(link: .detail(tmdbID: id, mediaType: input.type ?? ""), isConfirmedByItem: true)
      }
    }
    if let result = confirmed() { return result }
    var addedAt = batchItems[key]?.addedAt
    if !resume, let playableID, batchItems[key] == nil {
      let raw = await coordinator.libraryCardItem(server: server, itemID: playableID)
      try validate()
      if let result = confirmed() { return result }
      if let raw, let link = LibraryItemLink(item: raw), link.tmdbID != nil {
        return publish(Result(link: link, isConfirmedByItem: true))
      }
      addedAt = raw?.addedAt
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
    case .detail: shouldSearch = match == nil
    case .focus, .press: shouldSearch = canAutoRecognize && history.shouldCheck(historyKey, addedAt: addedAt)
    }
    if shouldSearch {
      do {
        match = try await api.cachedRecognizedTmdbId(
          title: input.title, year: input.year, type: input.type, origin: input.origin,
          refreshRecognition: trigger.isExplicit || history.needsFreshResult(historyKey, addedAt: addedAt))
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
      guard trigger.isExplicit || canAutoRecognize else { throw CancellationError() }
      history.record(match, key: historyKey, addedAt: addedAt, account: api.accountData)
    }
    return publish(Result(
      link: match.map { .detail(tmdbID: $0, mediaType: input.type ?? "") } ?? .libraryOnly,
      isConfirmedByItem: false, input: input.origin))
  }
}
