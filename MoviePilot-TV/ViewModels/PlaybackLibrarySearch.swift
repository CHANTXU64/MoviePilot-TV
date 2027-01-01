import Foundation

/// 仅在本次详情查库和随后的进度读取间传递一次直连搜索页。保留全部副本，
/// 不以缓存编号指定续播文件，也不让后续面板、起播或其他页面继承观看进度。
@MainActor
final class DetailLibrarySearch {
  @TaskLocal static var current: DetailLibrarySearch?
  nonisolated deinit {}

  private var result: (connection: UUID, expected: LibraryItemExpectation, page: ServerItemSearch)?

  func verify(_ id: String, on connection: any MediaServerConnection, expected: LibraryItemExpectation) async throws -> ServerMediaItem? {
    let page = try await connection.searchItems(matching: expected, includingMediaSources: expected.kind == .movie)
    result = (connection.cacheIdentity, expected, page)
    return page.items.first { $0.id == id }
  }

  func take(on connection: any MediaServerConnection, matching expected: LibraryItemExpectation,
    includingMediaSources: Bool) -> ServerItemSearch? {
    guard let result, connection.panelRead == nil, result.connection == connection.cacheIdentity,
      expected == result.expected, includingMediaSources == (expected.kind == .movie) else { return nil }
    self.result = nil
    return result.page
  }
}

extension PlaybackServerPool {
  /// 按编号补读搜索页以外的副本，也要像搜索结果一样核对作品，不能接受服务器多返回的条目。
  func additionalCopies(
    _ ids: Set<String>, matching expected: LibraryItemExpectation, on connection: any MediaServerConnection,
    includingMediaSources: Bool, verifyCopy: ((ServerMediaItem) -> Bool)? = nil
  ) async throws -> [ServerMediaItem] {
    var remaining = ids
    let items = try await connection.items(ids: ids.sorted(), includingMediaSources: includingMediaSources)
    return items.filter {
      expected.accepts($0, strict: true) && (expected.kind != .movie || ($0.hasFile && $0.id.nilIfBlank != nil))
        && verifyCopy?($0) != false && remaining.remove($0.id) != nil
    }
  }

  /// 首屏、面板和起播都按同一作品身份查找。面板翻完所有匹配页，普通请求只补核已有线索的副本。
  /// 整剧还要核对入库条目，电影只有搜索没有命中时才用入库条目兜底。
  func libraryCopies(
    matching expected: LibraryItemExpectation, on connection: any MediaServerConnection,
    originalID: String?, strictness: Bool?, includeOriginal: Bool = false,
    includingMediaSources: Bool = false, findDisc: Bool = false, knownIDs: () -> Set<String> = { [] },
    verifyCopy: ((ServerMediaItem) -> Bool)? = nil
  ) async throws -> ServerItemSearch {
    var result = ServerItemSearch()
    func accepts(_ item: ServerMediaItem, strict: Bool) -> Bool {
      guard expected.accepts(item, strict: strict) else { return false }
      guard expected.kind == .movie else { return true }
      guard item.id.nilIfBlank != nil else { return false }
      if item.hasFile || findDisc { return true }
      if !item.discMetadata.denied, result.discOnlyID == nil { result.discOnlyID = item.id }
      return false
    }
    if connection.capabilities.contains(.externalIDSearch) {
      switch try await recovering({
        if let page = DetailLibrarySearch.current?.take(
          on: connection, matching: expected, includingMediaSources: includingMediaSources) { return page }
        return try await connection.searchItems(matching: expected, includingMediaSources: includingMediaSources)
      }) {
      case .success(let page):
        result.hasMore = page.hasMore
        if page.hasMore { result.checkedIDs = Set(page.items.map(\.id)) }
        result.items = page.items.filter { accepts($0, strict: true) }
      case .failure(let error):
        result.checkedIDs = []
        result.failures.append(error)
      }
      if result.hasMore {
        let missing = knownIDs().subtracting(result.items.map(\.id))
        if !missing.isEmpty {
          switch try await recovering({
            try await self.additionalCopies(
              missing, matching: expected, on: connection, includingMediaSources: includingMediaSources, verifyCopy: verifyCopy)
          }) {
          case .success(let items):
            result.checkedIDs?.formUnion(missing)
            result.items += items
          case .failure(let error): result.failures.append(error)
          }
        }
      }
    }
    if let originalID, let strictness, result.items.isEmpty || includeOriginal,
      !result.items.contains(where: { $0.id == originalID }) {
      switch try await recovering({ try await connection.item(id: originalID, timeout: MediaServerHTTP.quickTimeout) }) {
      case .success(let item):
        result.checkedIDs?.insert(originalID)
        result.rejectedOriginalID = item.map { !expected.accepts($0, strict: false) } ?? true
        if let item, accepts(item, strict: strictness) { result.items.append(item) }
      case .failure(let error): result.failures.append(error)
      }
    }
    if result.items.isEmpty, let error = result.failures.first { throw error }
    return result
  }
}
