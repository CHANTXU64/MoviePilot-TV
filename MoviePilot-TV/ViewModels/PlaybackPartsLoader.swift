import Foundation

/// 缓存只包含后续段。第一段用本次读到的条目，避免用详情页旧记录覆盖刚核对的起播点。
nonisolated struct PlaybackPartsKey: Hashable, Sendable {
  let connection: UUID
  let userID: String
  let primaryID: String
  let itemID: String
  let count: Int

  @MainActor
  init?(_ item: ServerMediaItem, on server: any MediaServerConnection, versionItemID: String?) {
    guard item.hasMultipleParts, let count = item.partCount else { return nil }
    connection = server.cacheIdentity
    userID = server.userID
    primaryID = item.id
    itemID = versionItemID ?? item.id
    self.count = count
  }
}

extension PlaybackScope {
  /// 播放器内换集不会关闭会话。写回后再选回这一集时，重新读对应版本的观看记录。
  func invalidateParts(afterWriting key: PlaybackPartsKey?) {
    guard let key else { return }
    partCache.removeCachedValue(forKey: key)
    if partCache.pendingLoad(for: key) != nil { partCache.invalidateInFlight() }
  }

  func includingParts(
    _ item: ServerMediaItem, on connection: any MediaServerConnection,
    versionItemID: String? = nil, forceRefresh: Bool = false
  ) async throws -> ServerMediaItem {
    try check()
    guard let key = PlaybackPartsKey(item, on: connection, versionItemID: versionItemID) else { return item }
    if forceRefresh { partCache.removeCachedValue(forKey: key) }
    let id = key.itemID
    let additional = await PlaybackMetadataLookup.withinTimeout(.seconds(MediaServerHTTP.quickTimeout)) { [self] in
      try? await partCache.value(for: key, forceRefresh: forceRefresh, validate: check) {
        let result = try await connection.additionalParts(itemID: id)
        guard result.count == key.count - 1 else { return [] }
        var ids: Set<String> = [id, item.id]
        for part in result {
          guard part.id.nilIfBlank == part.id, ids.insert(part.id).inserted else { return [] }
        }
        return result
      }
    }
    try check()
    var resolved = item
    if let additional, !additional.isEmpty {
      resolved.parts = [PlaybackPart(item, id: id)] + additional
    } else {
      resolved.parts = []
      resolved.partCount = nil
    }
    return resolved
  }

  /// 仅在判断观看记录时补齐分段。建索引、播放中查上下集不应触发整季的额外请求。
  func includingParts(
    _ items: [ServerMediaItem], on connection: any MediaServerConnection, forceRefresh: Bool = false
  ) async throws -> [ServerMediaItem] {
    // 同一文件可能覆盖多集。强刷时也只读一次，按原来的位置还给每一集。
    let groups = Dictionary(grouping: items.indices.filter { items[$0].hasMultipleParts }) { items[$0].id }
    guard !groups.isEmpty else { return items }
    var result = items
    try await withThrowingTaskGroup(of: ServerMediaItem.self) { group in
      func publish(_ resolved: ServerMediaItem) {
        for index in groups[resolved.id] ?? [] { result[index] = resolved }
      }
      for (offset, indices) in groups.values.enumerated() {
        if offset >= 4, let resolved = try await group.next() { publish(resolved) }
        try check()
        guard let index = indices.first else { continue }
        group.addTask {
          try await self.includingParts(items[index], on: connection, forceRefresh: forceRefresh)
        }
      }
      for try await resolved in group { publish(resolved) }
    }
    try check()
    return result
  }
}

extension PreparedPlayback {
  /// 第一段才代表选定的版本。后续段有各自的取流条目，不能触发整部片的换版或遗忘。
  var isAdditionalPart: Bool { stream.item.id != item.id }
  var isExtraVersion: Bool { !isAdditionalPart && stream.isExtra }

  var additionalPartKey: PlaybackPartsKey? {
    guard isAdditionalPart else { return nil }
    return PlaybackPartsKey(item, on: connection, versionItemID: versionSource.itemID)
  }

  var needsParts: Bool {
    item.hasMultipleParts && !isExtraVersion && item.parts.first?.id != (versionSource.itemID ?? item.id)
  }

  /// 起点仍在第一段时，列表只影响菜单和播完后的去向，可以等到起播之后读。
  func resumingParts(in scope: PlaybackScope) async throws -> Self {
    guard item.hasMultipleParts, !isExtraVersion, PlaybackPart(item).completed else { return self }
    var resolved = self
    // 整剧入口在决定续播哪一集时已经读过分段，仍要用这份列表确定播放哪一段。
    if needsParts {
      let start = ContinuousClock.now
      resolved.item = try await scope.includingParts(item, on: connection, versionItemID: versionSource.itemID)
      Logger.info("[Playback] 确认续播分段耗时 \(start.duration(to: .now))")
    }
    guard let target = resolved.item.parts.first(where: { !$0.completed }) else { return resolved }
    return try await resolved.switchingPart(to: target.id, in: scope, versionPreference: stream.versionPreference)
  }

  var currentPartIndex: Int? {
    guard !item.parts.isEmpty else { return nil }
    if !isAdditionalPart { return 0 }
    return item.parts.firstIndex { $0.id == stream.item.id }
  }

  func switchingPart(
    to id: String, in scope: PlaybackScope, versionPreference: PlaybackVersionPolicy.Preference = .automatic
  ) async throws -> Self {
    guard let index = item.parts.firstIndex(where: { $0.id == id }), index != currentPartIndex else {
      throw PlaybackError.notFound
    }
    var next = try await scope.run {
      if index == 0 {
        return try await connection.prepareStream(for: item, version: .manual(versionSource.id))
      }
      return try await connection.prepareStream(for: item.parts[index].streamItem, version: .automatic)
    }
    // 手选新版本后直接续播到后续段，出画时仍要记住主版本。单纯切段不算选版。
    next.versionPreference = versionPreference
    return PreparedPlayback(connection: connection, stream: next, continuing: self)
  }
}
