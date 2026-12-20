import Foundation

/// 写回目标在同一账号作用域内跨重连有效。版本条目决定分段归属，实际写入的文件编号决定更新哪一段。
nonisolated struct PlaybackProgressKey: Hashable, Sendable {
  let primary: PlaybackReporter.Item
  let versionItemID: String?

  @MainActor
  init(_ item: ServerMediaItem, on connection: any MediaServerConnection, versionItemID: String?) {
    primary = .init(server: connection.reportingServer, userID: connection.userID, itemID: item.id)
    self.versionItemID = versionItemID
  }
}

/// 缓存只存本次连接读到的后续段，不缓存本地待写进度。
nonisolated struct PlaybackPartsKey: Hashable, Sendable {
  let connection: UUID
  let target: PlaybackProgressKey
  let count: Int
}

/// 在读取服务器前冻结队列里的最新写入。即使读到一半写回已结束，本轮选集、选段和起播也使用同一份记录。
@MainActor
struct PlaybackProgressRead {
  let scope: PlaybackScope
  private var primary: [PlaybackReporter.Item: PlaybackReporter.Update] = [:]
  private var partsByVersion: [PlaybackProgressKey: [String: WatchProgress]] = [:]

  init(scope: PlaybackScope) { self.scope = scope }

  /// 按写回顺序覆盖。所有版本的首段共用主条目的 UserData，后续段才属于各自的版本。
  mutating func include(_ update: PlaybackReporter.Update) {
    let progress = update.progress
    if progress.itemID == update.target.primary.itemID {
      primary[update.target.primary] = update
    } else {
      partsByVersion[update.target, default: [:]][progress.itemID] = progress
    }
  }

  func needsWatchStateRead(_ item: ServerMediaItem) -> Bool {
    item.hasMultipleParts || primary.keys.contains { $0.itemID == item.id }
  }

  func applying(to item: ServerMediaItem, on connection: any MediaServerConnection, versionItemID: String? = nil)
    -> ServerMediaItem
  {
    mergingProgress(into: item, on: connection, versionItemID: versionItemID).item
  }

  /// 列表还没加载时，主条目只保存观看位置。把同版本的首段片长一起交给起播流程。
  fileprivate func mergingProgress(
    into item: ServerMediaItem, on connection: any MediaServerConnection, versionItemID: String?
  ) -> (item: ServerMediaItem, firstDuration: Double?) {
    guard !primary.isEmpty || !partsByVersion.isEmpty else { return (item, nil) }
    let key = PlaybackProgressKey(item, on: connection, versionItemID: versionItemID ?? item.partList.versionItemID)
    var result = item
    var firstDuration: Double?
    if let update = primary[key.primary] {
      let progress = update.progress
      // 不同版本只共享 Emby 的观看记录，片长仍属于实际播放的文件。
      if key.versionItemID != nil, update.target == key { firstDuration = progress.durationSeconds }
      result.record(WatchProgress(
        itemID: progress.itemID, completed: progress.completed, positionSeconds: progress.positionSeconds,
        durationSeconds: firstDuration, playedAt: progress.playedAt))
    }
    if let parts = partsByVersion[key] {
      for progress in parts.values { result.record(progress) }
    }
    return (result, firstDuration)
  }

  /// 只有分卷需要在起播前确定版本。预览与分段列表共用预算，选版失败时保留未知状态，起播可重查。
  func includingParts(
    _ item: ServerMediaItem, on connection: any MediaServerConnection,
    workTMDBID: Int? = nil, forceRefresh: Bool = false, deadline: ContinuousClock.Instant? = nil
  ) async throws -> ServerMediaItem {
    try scope.check()
    guard item.hasMultipleParts else { return applying(to: item, on: connection) }
    var item = item
    item.partList = .unresolved
    let deadline = deadline ?? ContinuousClock.now.advanced(by: .seconds(MediaServerHTTP.quickTimeout))
    let first: PlaybackPart? = await PlaybackMetadataLookup.withinTimeout(ContinuousClock.now.duration(to: deadline)) { [scope] in
      do {
        let versions = try await connection.playbackVersions(for: item, isPlayback: false)
        let stream = try await PlaybackPreparation.selectStream(
          from: versions, item: item, server: connection.serverName, scope: scope, workTMDBID: workTMDBID)
        return PreparedPlayback(connection: connection, stream: stream).firstPart
      } catch {
        if !Task.isCancelled { Logger.warning("[Playback] 不能确认分卷版本，暂不汇总进度") }
        return nil
      }
    }
    try scope.check()
    guard let first, ContinuousClock.now < deadline else { return applying(to: item, on: connection) }
    return try await includingParts(
      item, on: connection, first: first, forceRefresh: forceRefresh, previewDeadline: deadline)
  }

  func includingParts(
    _ item: ServerMediaItem, on connection: any MediaServerConnection,
    first: PlaybackPart, forceRefresh: Bool = false, previewDeadline: ContinuousClock.Instant? = nil
  ) async throws -> ServerMediaItem {
    try scope.check()
    guard let count = item.partCount else { return item }
    let target = PlaybackProgressKey(item, on: connection, versionItemID: first.id)
    let key = PlaybackPartsKey(connection: connection.cacheIdentity, target: target, count: count)
    if forceRefresh { scope.partCache.removeCachedValue(forKey: key) }
    let id = first.id
    let budget = previewDeadline.map { ContinuousClock.now.duration(to: $0) } ?? .seconds(MediaServerHTTP.quickTimeout)
    let additional: [PlaybackPart]? = await PlaybackMetadataLookup.withinTimeout(budget) { [self] in
      do {
        return try await scope.partCache.value(for: key, forceRefresh: forceRefresh, validate: scope.check) {
          let result = try await connection.additionalParts(itemID: id)
          var ids: Set<String> = [id, item.id]
          guard result.count == key.count - 1,
            result.allSatisfy({ $0.id.nilIfBlank == $0.id && ids.insert($0.id).inserted })
          else {
            Logger.warning("[Playback] 分段数量或编号无效，按单段播放")
            return []
          }
          return result
        }
      } catch {
        if !Task.isCancelled { Logger.warning("[Playback] 分段列表读取失败，按单段播放") }
        return []
      }
    }
    try scope.check()
    var resolved = item
    if let additional, !additional.isEmpty {
      resolved.parts = [first] + additional
    } else if additional == nil, previewDeadline != nil {
      // 排队和选版都会占用预览时间。仅在真正起播时给分段查询一次独立预算。
      resolved.partList = .unresolved
    } else {
      if additional == nil { Logger.warning("[Playback] 分段列表读取超时，按单段播放") }
      resolved.partList = .unavailable(versionItemID: id)
    }
    return applying(to: resolved, on: connection, versionItemID: id)
  }

  /// 仅在判断观看记录时补齐分段。建索引、播放中查上下集不应触发整季的额外请求。
  func includingParts(
    _ items: [ServerMediaItem], on connection: any MediaServerConnection, workTMDBID: Int? = nil, forceRefresh: Bool = false,
    budget: Duration = .seconds(MediaServerHTTP.quickTimeout)
  ) async throws -> [ServerMediaItem] {
    // 同一文件可能覆盖多集。强刷时也只读一次，按原来的位置还给每一集。
    let items = primary.isEmpty ? items : items.map { applying(to: $0, on: connection) }
    let groups = Dictionary(grouping: items.indices.filter { items[$0].hasMultipleParts }) { items[$0].id }
    guard !groups.isEmpty else { return items }
    // 整批共用一次查询的时间。优先核对靠后且有记录的集，剩余条目仍保留单条起播时的分段读取资格。
    let deadline = ContinuousClock.now.advanced(by: budget)
    let order = groups.values.compactMap(\.first).sorted { lhs, rhs in
      func priority(_ i: Int) -> (Int, Int, Int, Int) {
        let item = items[i]
        return (item.played || item.resumePositionSeconds > 0 ? 1 : 0, item.seasonNumber ?? 0, item.episodeNumber ?? 0, i)
      }
      return priority(lhs) > priority(rhs)
    }
    var result = items
    try await withThrowingTaskGroup(of: ServerMediaItem.self) { group in
      func publish(_ resolved: ServerMediaItem) {
        for index in groups[resolved.id] ?? [] { result[index] = resolved }
      }
      let concurrency = 4
      for (offset, index) in order.enumerated() {
        if offset >= concurrency, let resolved = try await group.next() { publish(resolved) }
        try scope.check()
        guard ContinuousClock.now < deadline else { break }
        group.addTask {
          try await self.includingParts(
            items[index], on: connection, workTMDBID: workTMDBID, forceRefresh: forceRefresh, deadline: deadline)
        }
      }
      for try await resolved in group { publish(resolved) }
    }
    try scope.check()
    return result
  }
}

extension PreparedPlayback {
  /// 第一段才代表选定的版本。后续段有各自的取流条目，不能触发整部片的换版或遗忘。
  var isAdditionalPart: Bool { stream.item.id != item.id }
  var isExtraVersion: Bool { !isAdditionalPart && stream.isExtra }

  var needsParts: Bool {
    item.hasMultipleParts && !isExtraVersion && item.partList == .unresolved
  }

  /// 首段与主条目共用观看记录，但片长和后续段都归所选版本。
  var firstPart: PlaybackPart? {
    guard let versionItemID = versionSource.itemID else { return nil }
    if let first = item.parts.first { return first }
    var first = PlaybackPart(item, id: versionItemID)
    first.runtimeSeconds = durationSeconds(playerSeconds: nil)
    return first
  }

  /// 起点仍在第一段时，列表只影响菜单和播完后的去向，可以等到起播之后读。
  func resumingParts(using read: PlaybackProgressRead) async throws -> Self {
    guard !isExtraVersion else { return self }
    var resolved = self
    let merged = read.mergingProgress(into: item, on: connection, versionItemID: versionSource.itemID)
    resolved.item = merged.item
    guard item.hasMultipleParts, !isAdditionalPart else { return resolved }
    resolved.pendingFirstPartDuration = merged.firstDuration
    guard let first = resolved.firstPart, first.completed else { return resolved }
    // 整剧入口在决定续播哪一集时已经读过分段，仍要用这份列表确定播放哪一段。
    if resolved.needsParts {
      let start = ContinuousClock.now
      resolved.item = try await read.includingParts(resolved.item, on: connection, first: first)
      Logger.info("[Playback] 确认续播分段耗时 \(start.duration(to: .now))")
    }
    guard let target = resolved.item.parts.first(where: { !$0.completed }) else { return resolved }
    return try await resolved.switchingPart(to: target.id, in: read.scope, versionPreference: stream.versionPreference)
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
