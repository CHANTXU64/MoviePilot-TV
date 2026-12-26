import Foundation

/// 后端确认过的「非 TMDB 来源 → TMDB」关系（`GET /media/mapping`、`POST /media/mapping/match`）。
///
/// - 只保存通过合同校验的关系（见 `MediaMapping.acceptsEcho`），写盘时用发请求时冻结的服务器键。
/// - 按规范化后的服务器地址隔离、不按账号：同一台服务器换账号继续用，换服务器不串用。
/// - 只写原查询键：同一个正向键拿到新的有效结果时整条替换；唯一例外是已有分季确认时，
///   晚到的整剧回退不覆盖它。不同查询键之间互不同步。
/// - 确认关系存 30 天；明确查某一季却只拿到整剧回退的，相当于这一季没查到，存 1 小时。
/// - 反向索引只在内存里，加载时从正向记录重建，避免两份数据不一致。
/// - 每台服务器最多 4096 条，超出先淘汰最早保存的。文件在 Caches 目录，系统清掉只是重新查询。
actor MediaMappingStore {
  nonisolated struct Record: Codable, Equatable, Sendable {
    let mapping: MediaMapping
    let savedAt: Date
    /// 这条记录的有效期：确认关系 30 天，分季回退 1 小时。
    let lifetime: TimeInterval
  }

  static let lifetime: TimeInterval = 30 * 24 * 3600
  static let capacityPerServer = 4096
  /// 缓存文件带版本：判断规则变了（例如什么算“确认关系”）就换版本，旧文件里的记录一条都不用。
  /// 第 3 版起记录自带有效期，分季回退只短存。
  static let cacheVersion = 3
  /// 明确要某一季、但回包只给整剧关系时的短存时长。
  static let fallbackLifetime: TimeInterval = 3600

  static var defaultFileURL: URL? {
    guard let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    else { return nil }
    return directory.appendingPathComponent("MediaMapping.v\(cacheVersion).json")
  }

  private let fileURL: URL?
  private let now: @Sendable () -> Date
  private let capacityPerServer: Int
  /// serverKey → forwardKey → 记录。没加载时为 nil，第一次访问才读盘。
  private var servers: [String: [String: Record]]?
  /// serverKey → reverseKey → 候选正向键。只用来筛候选，命中时仍逐条核对当前记录，
  /// 所以记录被替换或过期留下的候选不会给出错误结果。
  private var reverseIndex: [String: [String: Set<String>]] = [:]
  /// 当前订阅页轮询时只读，映射变更或第一条记录过期后再重建。
  private var downloadIndex: (server: String, expires: Date, mappings: SubscriptionDownloadMappings)?
  private var saveTask: Task<Void, Never>?

  init(
    fileURL: URL? = MediaMappingStore.defaultFileURL,
    capacityPerServer: Int = MediaMappingStore.capacityPerServer,
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.fileURL = fileURL
    self.capacityPerServer = max(1, capacityPerServer)
    self.now = now
  }

  // MARK: - 键

  /// 正向键：来源、编号、类型和请求的季号。与接口缓存的键同一套编码。
  nonisolated static func forwardKey(
    source: String, mediaID: String, mediaType: String, season: Int?
  ) -> String {
    [source, mediaID, mediaType, season.map(String.init) ?? "nil"]
      .map { $0.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? $0 }
      .joined(separator: "|")
  }

  /// 反向键：电影用 `movie|编号`；剧集只有确认了 TMDB 季才登记（整剧关系不进反向索引）。
  nonisolated static func reverseKey(tmdbType: String, tmdbID: Int, tmdbSeason: Int?) -> String? {
    switch tmdbType {
    case "movie":
      return "movie|\(tmdbID)"
    case "tv":
      guard let tmdbSeason else { return nil }
      return "tv|\(tmdbID)|\(tmdbSeason)"
    default:
      return nil
    }
  }

  // MARK: - 查询

  /// 这个正向键已经确认过的关系；没有、过期或不合规时为 nil。
  func confirmedMapping(forwardKey: String, serverKey: String) -> MediaMapping? {
    loadIfNeeded()
    guard let record = servers?[serverKey]?[forwardKey], isLive(record) else { return nil }
    return record.mapping
  }

  /// 反查得到的来源条目：编号和来源侧类型（movie / tv）。来源类型可能和 TMDB 类型不同
  /// （例如豆瓣按剧集收录、TMDB 按电影收录），豆瓣接口和跳转要用来源类型。
  nonisolated struct ConfirmedSource: Equatable, Sendable {
    let mediaID: String
    let type: String
  }

  /// 从已确认的 TMDB 条目反查来源条目：同一反向键下有两个以上不同来源条目（编号或类型不同）时不返回（有冲突就不用）。
  func confirmedSource(
    source: String, tmdbType: String, tmdbID: Int, tmdbSeason: Int?, serverKey: String
  ) -> ConfirmedSource? {
    loadIfNeeded()
    guard let reverseKey = Self.reverseKey(tmdbType: tmdbType, tmdbID: tmdbID, tmdbSeason: tmdbSeason),
      let forwardKeys = reverseIndex[serverKey]?[reverseKey], !forwardKeys.isEmpty
    else { return nil }
    var sources: [ConfirmedSource] = []
    for forwardKey in forwardKeys {
      guard let record = servers?[serverKey]?[forwardKey], isLive(record) else { continue }
      let mapping = record.mapping
      // 反查要求回包自带分季证据；整剧回包里的 tmdb_season 可能只是标题推断留下的提示。
      guard tmdbType != "tv" || MediaMapping.hasSeasonEvidence(mapping) else { continue }
      guard mapping.media_source == source,
        mapping.tmdb_type == tmdbType,
        mapping.tmdb_id == tmdbID
      else { continue }
      // 电影只按 TMDB 编号登记；剧集还要求确认季一致，整剧关系不能被某一季的反查命中。
      if tmdbType == "tv", mapping.confirmedTMDBSeason != tmdbSeason { continue }
      let candidate = ConfirmedSource(mediaID: mapping.media_id, type: mapping.type)
      if !sources.contains(candidate) { sources.append(candidate) }
    }
    return sources.count == 1 ? sources.first : nil
  }

  /// 订阅及历史页共用本轮轮询的映射，下载列表无须额外联网。
  func matchingSubscriptionDownloads(
    _ tasks: [SubscriptionDownloadTask], serverKey: String
  ) -> [SubscriptionDownloadTask] {
    loadIfNeeded()
    guard let records = servers?[serverKey], !records.isEmpty else { return tasks }
    let current = now()
    let mappings: SubscriptionDownloadMappings
    if let index = downloadIndex, index.server == serverKey, current < index.expires {
      mappings = index.mappings
    } else {
      var expires = Date.distantFuture
      mappings = SubscriptionDownloadMappings(records.values.compactMap { record in
        guard isLive(record, at: current) else { return nil }
        expires = min(expires, record.savedAt.addingTimeInterval(record.lifetime))
        return record.mapping
      })
      downloadIndex = (serverKey, expires, mappings)
    }
    return tasks.map { original in
      var task = original
      task.mappings = mappings
      return task
    }
  }

  // MARK: - 写入

  /// 记下一条确认关系，返回这个查询键此后对应的关系（通常就是入参）。
  /// 校验不通过（不是这条请求的答案）时不写，原样返回入参。
  ///
  /// - 只写原查询键，不改别的查询键。
  /// - 明确要某一季却只拿到整剧回退时短存 1 小时；这个键上已有仍有效的分季确认时，
  ///   回退不覆盖它，返回已确认的关系（GET 与 POST 同键并发，整剧回退晚到也不会盖掉分季结果）。
  @discardableResult
  func record(
    _ mapping: MediaMapping,
    source: String,
    mediaID: String,
    mediaType: String,
    requestedSeason: Int?,
    serverKey: String
  ) -> MediaMapping {
    guard
      MediaMapping.acceptsEcho(
        mapping, source: source, mediaID: mediaID, mediaType: mediaType,
        requestedSeason: requestedSeason)
    else { return mapping }
    loadIfNeeded()
    let forwardKey = Self.forwardKey(
      source: source, mediaID: mediaID, mediaType: mediaType, season: requestedSeason)
    var allServers = servers ?? [:]
    var records = allServers[serverKey] ?? [:]
    let isFallback = Self.isSeasonFallback(mapping, requestedSeason: requestedSeason)
    if isFallback, let existing = records[forwardKey], isLive(existing),
      !Self.isSeasonFallback(existing.mapping, requestedSeason: requestedSeason)
    {
      return existing.mapping
    }
    records[forwardKey] = Record(
      mapping: mapping, savedAt: now(),
      lifetime: isFallback ? Self.fallbackLifetime : Self.lifetime)
    trimToCapacity(&records)
    allServers[serverKey] = records
    servers = allServers
    rebuildReverseIndex(forServer: serverKey)
    scheduleSave()
    return mapping
  }

  /// 明确查某一季却没拿到这一季的确认关系：这一季相当于没查到，只短存。两种情况：
  /// - 回包没有回显来源季：后端回退到了整剧关系，目标是剧集还是电影都一样；
  /// - 来源季对上了，但目标是剧集却没给 TMDB 季。
  /// 来源季对上、目标是 TMDB 电影的，是这一季明确对应到一部电影，按确认关系保存。
  nonisolated private static func isSeasonFallback(
    _ mapping: MediaMapping, requestedSeason: Int?
  ) -> Bool {
    guard let requestedSeason else { return false }
    if mapping.season != requestedSeason { return true }
    return mapping.tmdb_type == "tv" && mapping.confirmedTMDBSeason == nil
  }

  // MARK: - 磁盘

  /// 立即写盘。正常写入延迟 2 秒合并；测试和退出前可以直接调用。
  func flush() {
    // 手动写盘时撤掉排队中的延迟写盘，免得 2 秒后重复写、或清掉之后新排的那一次。
    saveTask?.cancel()
    saveTask = nil
    guard let fileURL else { return }
    loadIfNeeded()
    let current = now()
    var kept: [String: [String: Record]] = [:]
    for (serverKey, records) in servers ?? [:] {
      var live = records.filter { isLive($0.value, at: current) }
      trimToCapacity(&live)
      if !live.isEmpty { kept[serverKey] = live }
    }
    servers = kept
    for serverKey in kept.keys { rebuildReverseIndex(forServer: serverKey) }
    for serverKey in Array(reverseIndex.keys) where kept[serverKey] == nil {
      reverseIndex[serverKey] = nil
    }
    do {
      try JSONEncoder().encode(kept).write(to: fileURL, options: .atomic)
    } catch {
      Logger.warning("[MediaMapping] 确认关系缓存没能写入：\(error.localizedDescription)")
    }
  }

  private func loadIfNeeded() {
    guard servers == nil else { return }
    var loaded: [String: [String: Record]] = [:]
    if let fileURL, let data = try? Data(contentsOf: fileURL),
      let decoded = try? JSONDecoder().decode([String: [String: Record]].self, from: data)
    {
      loaded = decoded
    }
    let current = now()
    for (serverKey, records) in loaded {
      var live = records.filter { isLive($0.value, at: current) }
      trimToCapacity(&live)
      loaded[serverKey] = live.isEmpty ? nil : live
    }
    servers = loaded
    reverseIndex.removeAll()
    for serverKey in loaded.keys { rebuildReverseIndex(forServer: serverKey) }
  }

  private func scheduleSave() {
    guard saveTask == nil, fileURL != nil else { return }
    saveTask = Task {
      do {
        try await Task.sleep(for: .seconds(2))
      } catch {
        return
      }
      // sleep 已经结束、还没轮到执行时被手动 flush() 撤掉：不再写，也不去动之后新排的那次写盘。
      guard !Task.isCancelled else { return }
      self.flush()
    }
  }

  private func rebuildReverseIndex(forServer serverKey: String) {
    if downloadIndex?.server == serverKey { downloadIndex = nil }
    var index: [String: Set<String>] = [:]
    for (forwardKey, record) in servers?[serverKey] ?? [:] {
      guard isLive(record),
        record.mapping.tmdb_type != "tv"
          || MediaMapping.hasSeasonEvidence(record.mapping),
        let reverseKey = Self.reverseKey(
          tmdbType: record.mapping.tmdb_type,
          tmdbID: record.mapping.tmdb_id,
          tmdbSeason: record.mapping.confirmedTMDBSeason)
      else { continue }
      index[reverseKey, default: []].insert(forwardKey)
    }
    reverseIndex[serverKey] = index.isEmpty ? nil : index
  }

  private func trimToCapacity(_ records: inout [String: Record]) {
    guard records.count > capacityPerServer else { return }
    // 先清过期的：1 小时的分季回退保存得晚，但不能因此挤掉更早保存、仍在 30 天内的确认关系。
    let current = now()
    records = records.filter { isLive($0.value, at: current) }
    let overflow = records.count - capacityPerServer
    guard overflow > 0 else { return }
    let oldest = records.sorted { $0.value.savedAt < $1.value.savedAt }.prefix(overflow)
    for (forwardKey, _) in oldest { records.removeValue(forKey: forwardKey) }
  }

  private func isLive(_ record: Record) -> Bool {
    isLive(record, at: now())
  }

  private func isLive(_ record: Record, at date: Date) -> Bool {
    date.timeIntervalSince(record.savedAt) < record.lifetime
  }
}
