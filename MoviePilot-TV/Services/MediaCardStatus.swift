import Foundation

extension MediaIdentity {
  /// nil 表示没有同来源的有效编号可供比较。
  nonisolated func matchesLibraryWork(_ ids: [String: String]) -> Bool? {
    let key = ExternalMediaID.normalizedSource(source)
    guard let id = ids[key], let expected = ExternalMediaID.valid(mediaId, source: key) else { return nil }
    return id == expected
  }
}

/// 整理和删除可能同时改变旧作品和新作品。试看则有明确的来源编号及 TMDB 别名。
nonisolated enum LibraryContentChange: Sendable {
  case files
  case work(type: String, identities: Set<MediaIdentity>)

  func concerns(_ query: MediaStatusQuery) -> Bool {
    switch self {
    case .files: return true
    case .work(let type, let identities):
      return identities.contains { query.matchesMapping($0, type: type) }
    }
  }

  func concerns(_ media: MediaInfo) -> Bool {
    concerns(MediaStatusQuery(media), tmdbID: media.tmdb_id)
  }

  /// 原生库可能尚未读到整剧资料，或者只有其他来源的编号。只有可比较的编号明确不符才跳过。
  func concernsLibraryItem(type: String, detail: MoviePilotMediaItem?) -> Bool {
    guard case .work(let changedType, let identities) = self else { return true }
    guard changedType == type else { return false }
    let ids = detail?.libraryWorkIDs ?? [:]
    var compared = false
    for identity in identities {
      guard let matches = identity.matchesLibraryWork(ids) else { continue }
      if matches { return true }
      compared = true
    }
    return !compared
  }

  func concerns(_ query: MediaStatusQuery?, tmdbID: Int?) -> Bool {
    guard case .work(let type, let identities) = self else { return true }
    guard let query, type == MediaIdentifier.normalizedTMDBType(query.mtype) else { return false }
    if concerns(query) { return true }
    guard let id = tmdbID else { return false }
    return identities.contains(MediaIdentity(source: "themoviedb", mediaId: String(id)))
  }
}

/// 与 Web 的 /media/status 查询和缓存键一致。标题和年份也参与后端的跨来源回查。
nonisolated struct MediaStatusQuery: Hashable, Encodable, Sendable {
  let media_source: String?
  let media_id: String?
  let title: String?
  let year: String?
  let mtype: String
  let season: Int?

  func matchesMapping(_ identity: MediaIdentity, type: String) -> Bool {
    media_source == identity.source && media_id == identity.mediaId && MediaIdentifier.normalizedTMDBType(mtype) == type
  }

  init?(_ media: MediaInfo, sourceSeason: Int? = nil) {
    let season = sourceSeason ?? media.season
    guard !media.isCollection, media.subscribeShare == nil,
      let type = media.type, type == "电影" || type == "电视剧", (season ?? 0) >= 0
    else { return nil }
    let identity = media.identity
    // 半对、零值或非法来源会使整批返回 422。无编号时仍可按标题查询角标。
    if let identity {
      guard MediaIdentifier.truthySourceIdentifier(identity.mediaId) != nil,
        identity.source.wholeMatch(of: /[a-z][a-z0-9._-]{0,63}/) != nil
      else { return nil }
    } else if MediaIdentifier.normalizedString(media.title) == nil {
      return nil
    }
    media_source = identity?.source
    media_id = identity?.mediaId
    title = media.title
    year = media.year
    mtype = type
    self.season = season
  }
}

/// nil 条目是确定的未入库。请求或解码失败不写入缓存，订阅仍由已有的订阅快照维护。
nonisolated struct MediaCardStatus: Decodable, Equatable, Sendable {
  let item: MediaServerItemRef?

  private enum CodingKeys: CodingKey { case item_id, server, subscribed }

  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    guard fields.contains(.item_id) || (try? fields.decode(Bool.self, forKey: .subscribed)) != nil else {
      throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "缺少媒体状态"))
    }
    let id = try fields.decodeIfPresent(String.self, forKey: .item_id)
    let server = try fields.decodeIfPresent(String.self, forKey: .server)
    item = MediaIdentifier.normalizedString(id).map {
      MediaServerItemRef(itemID: $0, server: MediaIdentifier.normalizedString(server))
    }
  }
}

/// 卡片查到的入库结果，连同所查的条目一起保存。卡片换了条目后，旧结果不再显示。
nonisolated struct LibraryCardHit: Equatable, Sendable {
  let query: MediaStatusQuery
  let server: String?

  init?(query: MediaStatusQuery, status: MediaCardStatus?) {
    guard let item = status?.item else { return nil }
    self.query = query
    server = item.server
  }

  /// v3.2.8 之前的后端不返回服务器名，只写「已入库」。
  var title: String { ["已入库", server].compactMap { $0 }.joined(separator: " · ") }
}

/// 合并不同卡片的读取。同一查询的去重、在途交接、有效期和失效由会话缓存管理。
@MainActor
final class MediaStatusBatcher {
  nonisolated deinit {}

  private struct Entry {
    let query: MediaStatusQuery
    let completion = SharedResult<MediaCardStatus>()
    let deadline = ContinuousClock.now.advanced(by: .seconds(8))

    func finish(_ result: Result<MediaCardStatus, Error>) {
      guard completion.result == nil else { return }
      completion.complete(with: result)
    }
  }

  #if TESTING
    var beforeDispatchForTesting: (() async -> Void)?
  #endif
  private var pending: [Entry] = []
  private var scheduled = false
  private var running = 0
  private weak var service: APIService?

  init(service: APIService) { self.service = service }

  func load(_ query: MediaStatusQuery) async throws -> MediaCardStatus {
    try Task.checkCancellation()
    let entry = Entry(query: query)
    pending.append(entry)
    if !scheduled && running < 2 {
      scheduled = true
      Task {
        try? await Task.sleep(for: .milliseconds(12))
        #if TESTING
          await beforeDispatchForTesting?()
        #endif
        scheduled = false
        drain()
      }
    }
    // 超过自身预算只结束这一项，不能取消同批里刚加入的请求。
    let expiry = Task {
      try await Task.sleep(until: entry.deadline, clock: .continuous)
      entry.finish(.failure(URLError(.timedOut)))
    }
    defer { expiry.cancel() }
    return try await entry.completion.wait().get()
  }

  /// 点进详情时让这一项随下一批发出，无需排在快速滚过的整页卡片之后。
  func prioritize(_ query: MediaStatusQuery) {
    if let index = pending.firstIndex(where: { $0.query == query }), index > 0 {
      pending.insert(pending.remove(at: index), at: 0)
    }
  }

  /// 同批共用一次 HTTP 请求，排队最久的卡片不能缩短新卡和详情的等待预算。
  static func requestTimeout(deadlines: [ContinuousClock.Instant], now: ContinuousClock.Instant = .now) -> TimeInterval {
    guard let latest = deadlines.max() else { return 0 }
    return min(5, max(0, now.duration(to: latest) / .seconds(1)))
  }

  private func drain() {
    guard let service, service.canReadCardStatus else {
      discardPending()
      return
    }
    while running < 2 && !pending.isEmpty {
      let entries = pending.prefix(50)
      pending.removeFirst(entries.count)
      let batch = entries.filter { entry in
        guard entry.deadline > .now, entry.completion.waiterCount > 0,
          service.sessionScope.mediaCardStatuses.hasWaiters(for: entry.query) else {
          entry.finish(.failure(CancellationError()))
          return false
        }
        return true
      }
      guard !batch.isEmpty else { continue }
      running += 1
      Task {
        defer {
          running -= 1
          drain()
        }
        do {
          let timeout = Self.requestTimeout(deadlines: batch.map(\.deadline))
          guard timeout > 0 else { throw CancellationError() }
          let statuses = try await service.fetchMediaCardStatuses(batch.map(\.query), timeout: timeout)
          for (entry, status) in zip(batch, statuses) {
            entry.finish(.success(status))
          }
        } catch {
          for entry in batch { entry.finish(.failure(error)) }
        }
      }
    }
  }

  func discardPending() {
    for entry in pending { entry.finish(.failure(CancellationError())) }
    pending.removeAll()
  }
}

extension APIService {
  nonisolated static let mediaStatusMinimumVersion = "v3.2.1"
  // v3.2.6 和 v3.2.7 只有 /mediaserver/exists 提供条目所属服务器。
  nonisolated static let mediaStatusServerMinimumVersion = "v3.2.8"

  /// 早期 v3.3.0 构建不会沿已有 TMDB 映射查库，v3.3.1 起才可依赖这项能力。
  var supportsMediaStatusMapping: Bool {
    backendVersion.supportsReading("v3.3.1")
  }

  var canReadCardStatus: Bool {
    isValid && isLoggedIn && accessPolicy.canCheckLibraryExists
      && backendVersion.supportsReading(Self.mediaStatusMinimumVersion)
  }

  /// 只接手已有的卡片查询，不额外发起请求。页面只短暂等候首帧提示，
  /// 完整详情可在后台继续等同一个结果。单项 /exists 的季与映射匹配规则不同，不能回填卡片。
  func existingCardStatus(for query: MediaStatusQuery) async throws -> MediaCardStatus? {
    guard canReadCardStatus else { return nil }
    let cache = sessionScope.mediaCardStatuses
    if let cached = cache.cachedValue(for: query) { return cached }
    guard let pending = cache.pendingLoad(for: query) else { return nil }
    sessionScope.mediaStatusBatcher.prioritize(query)
    do {
      try await pending()
    } catch {
      try Task.checkCancellation()
      return nil
    }
    guard canReadCardStatus else { throw CancellationError() }
    return cache.cachedValue(for: query)
  }

  /// 只读已经查到的结果，不发请求。
  func cachedCardHit(for query: MediaStatusQuery) -> LibraryCardHit? {
    guard canReadCardStatus else { return nil }
    return LibraryCardHit(query: query, status: sessionScope.mediaCardStatuses.cachedValue(for: query))
  }

  func mediaCardStatus(for query: MediaStatusQuery, refresh: Bool = false) async throws -> MediaCardStatus {
    guard canReadCardStatus else { throw CancellationError() }
    let batcher = sessionScope.mediaStatusBatcher
    return try await sessionCachedValue(
      sessionScope.mediaCardStatuses, key: query, acceptsCachedValue: { _ in !refresh }
    ) {
      try await batcher.load(query)
    }
  }
}
