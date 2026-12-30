import Foundation

/// 写回目标在同一账号作用域内跨重连有效。版本条目决定分段归属，实际写入的文件编号决定更新哪一段。
nonisolated struct PlaybackProgressKey: Hashable, Sendable {
  let primary: PlaybackReporter.Item
  let versionItemID: String?

  @MainActor
  init(_ item: ServerMediaItem, on connection: any MediaServerConnection, versionItemID: String?) {
    primary = .file(item.id, on: connection)
    self.versionItemID = versionItemID
  }

  func sharesProgress(with other: Self, fileID: String) -> Bool {
    primary == other.primary && (fileID == primary.itemID || versionItemID == other.versionItemID)
  }
}

/// 缓存只存本次连接读到的后续段，不缓存本地待写进度。
nonisolated struct PlaybackPartsKey: Hashable, Sendable {
  let connection: UUID
  let target: PlaybackProgressKey
  let count: Int
  let policy: AdditionalPartsCachePolicy
  let sourceID: String?
}

/// 在读取服务器前冻结队列里的最新写入。即使读到一半写回已结束，本轮选集、选段和起播也使用同一份记录。
@MainActor
struct PlaybackProgressRead {
  let scope: PlaybackScope
  private var primary: [PlaybackReporter.Item: PlaybackReporter.Update] = [:]
  private var partsByVersion: [PlaybackProgressKey: [String: PlaybackReporter.Update]] = [:]

  init(scope: PlaybackScope) { self.scope = scope }

  /// 写到主条目的 UserData 在版本间共享。以独立文件写入的首段和后续段只属于各自版本。
  mutating func include(_ update: PlaybackReporter.Update) {
    let progress = update.progress
    if progress.itemID == update.target.primary.itemID {
      primary[update.target.primary] = update
    } else {
      partsByVersion[update.target, default: [:]][progress.itemID] = update
    }
  }

  func needsWatchStateRead(_ item: ServerMediaItem) -> Bool {
    item.hasMultipleParts || primary.keys.contains { $0.itemID == item.id }
  }

  /// 起播位置由这次操作决定。首个确认位置之前的写回保护始终按实际文件查，包括指定从头播放。
  func pendingUpdate(for playback: PreparedPlayback) -> PlaybackReporter.Update? {
    guard playback.stream.capabilities.contains(.writesProgress) else { return nil }
    let target = playback.progressKey
    let fileID = playback.stream.item.id
    if fileID == target.primary.itemID { return primary[target.primary] }
    return partsByVersion[target]?[fileID]
  }

  func applying(to item: ServerMediaItem, on connection: any MediaServerConnection, versionItemID: String? = nil)
    -> ServerMediaItem
  {
    mergingProgress(into: item, on: connection, versionItemID: versionItemID).item
  }

  /// 列表尚未加载时也要保留实测记录，等实际取流片源确定后再核对。
  fileprivate func mergingProgress(
    into item: ServerMediaItem, on connection: any MediaServerConnection, versionItemID: String?
  ) -> (item: ServerMediaItem, firstMeasurement: PlaybackPart.Measurement?) {
    guard connection.usesUserData, !primary.isEmpty || !partsByVersion.isEmpty else { return (item, nil) }
    let key = PlaybackProgressKey(item, on: connection, versionItemID: versionItemID ?? item.partList.versionItemID)
    var result = item
    let parts = partsByVersion[key]
    let update = item.independentFirstPart == nil ? primary[key.primary] : parts?[item.firstFileID]
    let measurement = update?.apply(to: &result, for: key)
    if let parts {
      for update in parts.values where update.progress.itemID != item.firstFileID {
        update.apply(to: &result, for: key)
      }
    }
    return (result, measurement)
  }

  /// 只有分卷需要在起播前确定版本。预览与分段列表共用预算，选版失败时保留未知状态，起播可重查。
  func includingParts(
    _ item: ServerMediaItem, on connection: any MediaServerConnection,
    workTMDBID: Int? = nil, forceRefresh: Bool = false, deadline: ContinuousClock.Instant? = nil
  ) async throws -> ServerMediaItem {
    try scope.check()
    let deadline = deadline ?? ContinuousClock.now.advanced(by: .seconds(MediaServerHTTP.quickTimeout))
    var item = item
    if item.partList == .unverified {
      let id = item.id
      let detail: ServerMediaItem? = await PlaybackMetadataLookup.withinTimeout(ContinuousClock.now.duration(to: deadline)) {
        try? await connection.item(id: id, timeout: MediaServerHTTP.quickTimeout)
      }
      try scope.check()
      if let detail { item.supplementEpisode(from: detail) }
      guard item.partList != .unverified else { return item }
    }
    guard item.hasMultipleParts else { return applying(to: item, on: connection) }
    item.partList = .unresolved
    guard ContinuousClock.now < deadline else { return applying(to: item, on: connection) }
    let version: PlaybackVersion? = await PlaybackMetadataLookup.withinTimeout(ContinuousClock.now.duration(to: deadline)) { [scope] in
      do {
        let versions = try await connection.playbackVersions(for: item, isPlayback: false)
        let selection = try PlaybackPreparation.selectVersion(
          from: versions, item: item, server: connection.serverName, scope: scope, workTMDBID: workTMDBID)
        return selection.version
      } catch {
        if !Task.isCancelled { Logger.warning("[Playback] 不能确认分卷版本，暂不汇总进度") }
        return nil
      }
    }
    try scope.check()
    guard let version else { return applying(to: item, on: connection) }
    let selected = version.resolvedItem
    guard let first = version.firstPart(in: selected), ContinuousClock.now < deadline else {
      return applying(to: selected, on: connection, versionItemID: version.source.itemID)
    }
    return try await includingParts(
      selected, on: connection, first: first, forceRefresh: forceRefresh, previewDeadline: deadline)
  }

  func includingParts(
    _ item: ServerMediaItem, on connection: any MediaServerConnection,
    first: PlaybackPart, forceRefresh: Bool = false, previewDeadline: ContinuousClock.Instant? = nil
  ) async throws -> ServerMediaItem {
    try scope.check()
    guard let count = item.partCount else { return item }
    let target = PlaybackProgressKey(item, on: connection, versionItemID: first.id)
    let policy = connection.additionalPartsCache
    let key = PlaybackPartsKey(
      connection: connection.cacheIdentity, target: target, count: count, policy: policy,
      sourceID: policy == .derivedFromItem ? first.selectedSourceID : nil)
    let id = first.id
    let budget = previewDeadline.map { ContinuousClock.now.duration(to: $0) } ?? .seconds(MediaServerHTTP.quickTimeout)
    let additional: [PlaybackPart]? = await PlaybackMetadataLookup.withinTimeout(budget) { [self] in
      do {
        return try await scope.items.additionalParts(
          for: key, forceRefresh: forceRefresh, panel: connection.panelRead, validate: scope.check
        ) {
          let result = try await connection.additionalParts(itemID: id, sourceID: key.sourceID)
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
    checkingContinuation: Bool = false, budget: Duration = .seconds(MediaServerHTTP.quickTimeout)
  ) async throws -> [ServerMediaItem] {
    let deadline = ContinuousClock.now.advanced(by: budget)
    var files = primary.isEmpty ? items : items.map { applying(to: $0, on: connection) }
    // 缺少分段数的集摘要不能证明整集完成，排队超时的副本也不能促使跳集。
    if checkingContinuation {
      for i in PlaybackEpisodeProgress.lastWatchedCopies(in: files) where files[i].isEpisodeSummary && files[i].partCount == nil {
        files[i].partList = .unverified
      }
    }
    // 同一文件可能覆盖多集。强刷时也只读一次，按原来的位置还给每一集。
    let items = files
    let pending = items.indices.filter { items[$0].hasMultipleParts || items[$0].partList == .unverified }
    let groups = Dictionary(grouping: pending) { items[$0].id }
    guard !groups.isEmpty else { return items }
    // 整批共用一次查询的时间。优先核对靠后且有记录的集，剩余条目仍保留单条起播时的分段读取资格。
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

extension PlaybackVersion {
  /// 未探测的光盘和其他版本的首段不能借用主条目的片长。花絮片长的判断与详情页一致。
  static func fallbackDuration(
    for item: ServerMediaItem, source: ServerMediaSource, sources: [ServerMediaSource]
  ) -> Double? {
    guard let duration = item.runtimeSeconds,
      !source.isOpticalDisc || (source.runtimeSeconds ?? 0) > 0,
      !item.hasMultipleParts || source.itemID == item.id,
      PlaybackVersionPolicy.itemRuntimeUse(
        duration, selected: source.runtimeSeconds,
        in: sources.map { ($0.runtimeSeconds, $0.versionHint, $0.unsupportedReason) }) == .item
    else { return nil }
    return duration
  }

  /// 独立文件的条目时长只归该文件。未探测原盘的条目时长可能来自另一剪辑。
  var fileDuration: Double? {
    guard case .independent(let file) = firstFile, !source.isOpticalDisc else { return source.runtimeSeconds }
    return PlaybackDuration.seconds(player: nil, source: source.runtimeSeconds, item: file.runtimeSeconds)
  }

  var declaredDuration: Double? {
    PlaybackDuration.seconds(player: nil, source: fileDuration, item: fallbackDuration)
  }

  /// 共用主条目时选版已经确定片源。独立首段要等文件自己的取流响应，菜单编号不能代替片源编号。
  private var firstSource: PlaybackPart.Source {
    switch firstFile {
    case .primary: .selected(id: uniqueSourceID, duration: declaredDuration)
    case .independent: .preview(duration: declaredDuration)
    }
  }

  /// 选集时取得的分段列表只能给同一版本用。首段时长以本次选择为准，切段时保留此前实测值。
  var resolvedItem: ServerMediaItem {
    var result = item
    switch firstFile {
    case .primary: result.independentFirstPart = nil
    case .independent(let file): result.independentFirstPart = file
    }
    if item.hasMultipleParts, source.itemID == nil {
      result.partList = .unavailable(versionItemID: nil)
    } else if item.partList.versionItemID != source.itemID || item.firstFileID != firstFileID {
      result.partList = .unresolved
    } else if !item.parts.isEmpty {
      selectFirstSource(in: &result.parts[0])
    }
    return result
  }

  private func selectFirstSource(in part: inout PlaybackPart, pending: PlaybackPart.Measurement? = nil) {
    part.select(firstSource, measurement: pending)
    if case .primary = firstFile { part.updateChapters(from: self) }
  }

  func firstPart(in item: ServerMediaItem, pending: PlaybackPart.Measurement? = nil) -> PlaybackPart? {
    guard let id = source.itemID else { return nil }
    if let first = item.parts.first, first.id == id, item.firstFileID == firstFileID { return first }
    var first: PlaybackPart
    switch firstFile {
    case .primary: first = PlaybackPart(item, id: id)
    case .independent(let file):
      guard file.id == id else { return nil }
      first = item.independentFirstPart.flatMap { $0.id == id ? $0 : nil } ?? file
    }
    selectFirstSource(in: &first, pending: pending)
    return first
  }
}

extension PlaybackPlan {
  /// 起点仍在第一段时，列表只影响菜单和播完后的去向，可以等到起播之后读。
  func prepareStream(
    using read: PlaybackProgressRead, for transition: PlaybackTransition = .resume
  ) async throws -> PreparedPlayback {
    var plan = self
    var refreshed = false
    while true {
      do {
        var prepared = try await plan.openSelectedFile(using: read, for: transition)
        prepared.discExpectation = discExpectation
        return prepared
      } catch let failure as MoviePilotServerConnection.FolderStreamUnavailable {
        let fallback: PlaybackSwitch.Recovery
        switch transition.operation {
        case .item: fallback = .next(attempted: [])
        case .retry(let tried): fallback = .next(attempted: tried)
        case .version, .restart(.version): fallback = .stop
        case .restore, .part, .restart(.sameFile): throw DiscError.missing
        }
        return try await plan.recoverDisc(using: read, for: transition, triedDirectory: failure.triedDirectory,
          fallback: fallback, start: .resume(.item))
      } catch let changed as PlaybackSelection.Changed where !refreshed {
        try read.scope.check()
        refreshed = true
        plan.selection = changed.selection
        plan.recentAlternative = nil
      }
    }
  }

  private func openSelectedFile(
    using read: PlaybackProgressRead, for transition: PlaybackTransition
  ) async throws -> PreparedPlayback {
    // 本机续播指向特定的原盘时间轴，优先于服务器的分段进度。找不到时仍按服务器进度选段。
    var disc: DiscPreparation = .server(nil)
    if resumesLocalDisc {
      disc = try await prepareDiscIfNeeded(using: read, for: transition)
      if case .ready(let playback) = disc { return playback }
    }
    var version = selection.version
    // 自动换版时主条目的估算片长可能属于失败版本，选段和计算起点都只用目标文件自己的片长。
    if case .retry = transition.operation { version.fallbackDuration = nil }
    var item = version.resolvedItem
    var pending: PlaybackPart.Measurement?
    var partIndex = 0
    let target: PlaybackSwitch.ReturnTarget? = if case .restore(let target) = transition.operation { target } else { nil }
    if let target, target.partIndex > 0 {
      // 回到之前实际播放的段时，先核对归属和顺序，再按原来的片源取流。
      guard let first = version.firstPart(in: item), first.id == target.item.parts.first?.id else {
        throw PlaybackError.notFound
      }
      item = try await read.includingParts(item, on: connection, first: first, forceRefresh: true)
      partIndex = target.partIndex
      guard item.parts.indices.contains(partIndex), item.parts[partIndex].id == target.file.itemID else {
        throw PlaybackError.notFound
      }
    }
    if case .resume(let scope) = transition.start, !version.isExtra, !findDisc {
      let merged = read.mergingProgress(into: item, on: connection, versionItemID: version.source.itemID)
      item = merged.item
      if item.hasMultipleParts {
        pending = merged.firstMeasurement
        // 手动选回首段后若首帧前自动换版，重试仍只续播首段，不能跳去后续段。
        if scope == .item, let first = version.firstPart(in: item, pending: pending), first.completed {
          if item.partList == .unresolved {
            let start = ContinuousClock.now
            item = try await read.includingParts(item, on: connection, first: first)
            Logger.info("[Playback] 确认续播分段耗时 \(start.duration(to: .now))")
          }
          partIndex = item.parts.indices.dropFirst().first { !item.parts[$0].completed } ?? 0
        }
      }
    }
    // 自动读盘偏好和备用版本只属于首段，不应抢走后续段的续播。
    if partIndex == 0, case .item = transition.operation, !findDisc, !fromDiscQueue, let recentAlternative {
      var alternate = self
      alternate.selection = recentAlternative
      alternate.recentAlternative = nil
      do {
        return try await alternate.openSelectedFile(using: read, for: transition)
      } catch is CancellationError { throw CancellationError() }
      catch {
        try read.scope.check()
        try connection.validateForReading()
        // 临时首选已经不可用，保留这次按正常顺序打开原版本的机会。
        if case APIError.httpStatus(let code, _, _) = error, code == 401 || code == 403 { throw error }
        if error is DiscError, !DiscError.allowsServerFallback(error) { throw error }
      }
    }
    if partIndex == 0, !resumesLocalDisc {
      disc = try await prepareDiscIfNeeded(using: read, for: transition)
    }
    let attempt: DiscAttempt?
    switch disc {
    case .ready(let playback): return playback
    case .server(let fallback): attempt = fallback
    }
    let stream = try await read.scope.run {
      try groupEvidence?.check()
      if partIndex > 0 {
        let file = item.parts[partIndex].streamItem
        do {
          if let target {
            let versions = try await connection.playbackVersions(for: file, isPlayback: true)
            try read.scope.check()
            return try await versions.reopen(target.file).prepareStream(reopening: target.file)
          }
          return try await connection.prepareStream(for: file, version: .automatic)
        } catch is MoviePilotServerConnection.FolderStreamUnavailable {
          // 该文件不是主版本，不能用主版本的目录和候选列表恢复。
          throw PlaybackError.server("当前分段的媒体流不可用")
        }
      }
      if let attempt {
        var stream: PreparedStream
        do { stream = try await selection.openFile(reopening: target?.file ?? version.identity) }
        catch is MoviePilotServerConnection.FolderStreamUnavailable {
          throw MoviePilotServerConnection.FolderStreamUnavailable(triedDirectory: attempt.triedDirectory)
        }
        stream.applyDiscFallback(attempt, on: connection)
        return stream
      }
      if let target { return try await selection.prepareStream(reopening: target.file) }
      return try await selection.openFile()
    }
    try groupEvidence?.check()
    var result = PreparedPlayback(
      connection: connection, stream: stream, episode: episode, moviePilot: moviePilot,
      mainVersion: version, partIndex: partIndex, transition: transition, read: read)
    if case .resume = transition.start, result.pendingUpdate == nil, stream.discAttempt == nil,
      !item.hasMultipleParts, let seconds = stream.manifestResumeSeconds {
      item.applyManifestResume(seconds)
    }
    result.item = item
    result.workTMDBID = workTMDBID
    result.pick = pick
    result.selectCurrentPartSource(measurement: target?.measurement ?? (partIndex == 0 ? pending : nil))
    return result
  }
}

extension PlaybackPart {
  /// 条目级章节只归未合并版本的文件。列表没带片源时，不能靠过滤后的版本数量判断。
  func acceptsChapters(of file: PlaybackVersion) -> Bool {
    if let expected = chapterPreview?.sourceID { return file.uniqueSourceID == expected }
    return file.hasSingleSource && file.source.itemID == id
  }

  fileprivate mutating func updateChapters(from file: PlaybackVersion, embedded: [ServerChapter]? = nil) {
    let preview = acceptsChapters(of: file) ? chapterPreview : nil
    let server = PlaybackChapters.preferredServerList(file.source.chapters, duration: runtimeSeconds) {
      preview?.server ?? []
    }
    chapterPreview = file.uniqueSourceID.map {
      .init(sourceID: $0, server: server, embedded: embedded ?? preview?.embedded)
    }
  }
}

extension PreparedPlayback {
  /// 第一段才代表选定的版本。后续段有各自的取流条目，不能触发整部片的换版或遗忘。
  var isAdditionalPart: Bool { partIndex > 0 }
  var isExtraVersion: Bool { !isAdditionalPart && version.isExtra }

  var needsParts: Bool {
    item.hasMultipleParts && !isExtraVersion && item.partList == .unresolved
  }

  /// 只有单文件或已核对的末段才能用片尾结束整集。
  var isFinalFile: Bool {
    guard item.partList != .unverified else { return false }
    guard item.hasMultipleParts else { return true }
    guard let index = currentPartIndex else { return false }
    return index + 1 == item.parts.count
  }

  /// 首段可能有独立观看记录。片长和后续段都归所选版本。
  var firstPart: PlaybackPart? {
    guard var first = version.firstPart(in: item) else { return nil }
    if !isAdditionalPart && item.parts.isEmpty {
      first.select(selectedFileSource, measurement: unlistedMeasurement)
    }
    return first
  }

  var currentPartIndex: Int? {
    item.parts.indices.contains(partIndex) ? partIndex : nil
  }

  /// 同一版本内的时间轴和续播判断共用实测片长，即使离开该段时还不能写进度。
  mutating func retainPartMetadata(from previous: Self, measured: Double?, embedded: [ServerChapter]?) {
    let measurement = previous.measurement(playerSeconds: measured)
    let sameFile = previous.stream.item.id == stream.item.id
    if let index = previous.currentPartIndex, item.parts.indices.contains(index),
      item.parts[index].id == previous.item.parts[index].id {
      item.parts[index].select(previous.selectedFileSource, measurement: measurement)
      item.parts[index].updateChapters(from: previous.stream.version, embedded: embedded)
    }
    selectCurrentPartSource(measurement: sameFile ? measurement : nil)
  }

  fileprivate mutating func selectCurrentPartSource(measurement: PlaybackPart.Measurement?) {
    if let index = currentPartIndex {
      item.parts[index].select(selectedFileSource, measurement: measurement)
    } else {
      unlistedMeasurement = measurement
    }
  }

  func switchingPart(
    to id: String, start: PlaybackSwitch.PartStart = .manual, using read: PlaybackProgressRead
  ) async throws -> Self {
    guard let index = item.parts.firstIndex(where: { $0.id == id }), index != currentPartIndex else {
      throw PlaybackError.notFound
    }
    let (next, selected) = try await read.scope.run {
      if index == 0 {
        let versions = try await connection.playbackVersions(for: item, isPlayback: true)
        let first = try versions.reopen(version.identity)
        guard first.version.source.itemID == id else { throw PlaybackError.notFound }
        return (try await first.prepareStream(), first.version)
      }
      let stream = try await connection.prepareStream(for: item.parts[index].streamItem, version: .automatic)
      return (stream, version)
    }
    if case .chapter = start, !item.parts[index].acceptsChapters(of: next.version) {
      throw PlaybackError.server("无法确认章节版本，请在「分段」中切到第 \(index + 1) 段再选章")
    }
    // 单纯切段不算手选版本。
    var main = selected
    main.preference = .automatic
    return PreparedPlayback(
      connection: connection, stream: next, continuing: self, mainVersion: main, partIndex: index,
      transition: .part(start), read: read)
  }
}
