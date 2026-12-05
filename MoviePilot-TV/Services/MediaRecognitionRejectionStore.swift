import Foundation

/// 名称识别的反向缓存：某个来源已经证实不是哪些 TMDB 条目（跳过去后年份明显对不上）。
///
/// - 名称识别时排除这里记下的条目，在剩下的候选里继续挑；挑不到就按「未识别」处理。
/// - 按规范化后的服务器地址隔离、不按账号，和确认关系（`MediaMappingStore`）一致。
/// - 每条存 30 天；每台服务器最多 2048 个来源，超出先淘汰最早记下的。
///   认错很少发生，记下时立即写盘，App 随后被系统回收也不会丢。
///   文件在 Caches 目录，系统清掉只是可能再跳错一次。
actor MediaRecognitionRejectionStore {
  nonisolated struct Entry: Codable, Equatable, Sendable {
    let target: TMDBRef
    let savedAt: Date
  }

  static let lifetime: TimeInterval = 30 * 24 * 3600
  static let capacityPerServer = 2048
  static let cacheVersion = 1

  static var defaultFileURL: URL? {
    guard let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
    else { return nil }
    return directory.appendingPathComponent("MediaRecognitionRejections.v\(cacheVersion).json")
  }

  private let fileURL: URL?
  private let now: @Sendable () -> Date
  private let capacityPerServer: Int
  /// serverKey → 来源键 → 已排除的条目。没加载时为 nil，第一次访问才读盘。
  private var servers: [String: [String: [Entry]]]?

  init(
    fileURL: URL? = MediaRecognitionRejectionStore.defaultFileURL,
    capacityPerServer: Int = MediaRecognitionRejectionStore.capacityPerServer,
    now: @escaping @Sendable () -> Date = Date.init
  ) {
    self.fileURL = fileURL
    self.capacityPerServer = max(1, capacityPerServer)
    self.now = now
  }

  /// 这个来源已经排除的 TMDB 条目。
  func rejectedTargets(for origin: MediaRecognitionOrigin, serverKey: String) -> Set<TMDBRef> {
    loadIfNeeded()
    let current = now()
    return Set(
      (servers?[serverKey]?[origin.key] ?? [])
        .filter { isLive($0, at: current) }
        .map(\.target))
  }

  /// 记下「这个来源不是这个 TMDB 条目」。已经记过的刷新保存时间。
  func reject(_ target: TMDBRef, for origin: MediaRecognitionOrigin, serverKey: String) {
    loadIfNeeded()
    var allServers = servers ?? [:]
    var origins = allServers[serverKey] ?? [:]
    let current = now()
    var entries = (origins[origin.key] ?? []).filter { isLive($0, at: current) && $0.target != target }
    entries.append(Entry(target: target, savedAt: current))
    origins[origin.key] = entries
    trimToCapacity(&origins)
    allServers[serverKey] = origins
    servers = allServers
    flush()
  }

  // MARK: - 磁盘

  /// 写盘。
  func flush() {
    guard let fileURL else { return }
    loadIfNeeded()
    servers = pruned(servers ?? [:])
    do {
      try JSONEncoder().encode(servers ?? [:]).write(to: fileURL, options: .atomic)
    } catch {
      Logger.warning("[MediaRecognitionRejection] 反向缓存没能写入：\(error.localizedDescription)")
    }
  }

  private func loadIfNeeded() {
    guard servers == nil else { return }
    var loaded: [String: [String: [Entry]]] = [:]
    if let fileURL, let data = try? Data(contentsOf: fileURL),
      let decoded = try? JSONDecoder().decode([String: [String: [Entry]]].self, from: data)
    {
      loaded = decoded
    }
    servers = pruned(loaded)
  }

  private func pruned(_ all: [String: [String: [Entry]]]) -> [String: [String: [Entry]]] {
    let current = now()
    var kept: [String: [String: [Entry]]] = [:]
    for (serverKey, origins) in all {
      var live = origins.compactMapValues { entries -> [Entry]? in
        let alive = entries.filter { isLive($0, at: current) }
        return alive.isEmpty ? nil : alive
      }
      trimToCapacity(&live)
      if !live.isEmpty { kept[serverKey] = live }
    }
    return kept
  }

  private func trimToCapacity(_ origins: inout [String: [Entry]]) {
    let overflow = origins.count - capacityPerServer
    guard overflow > 0 else { return }
    let newest: ([Entry]) -> Date = { $0.map(\.savedAt).max() ?? .distantPast }
    let oldest = origins.sorted { newest($0.value) < newest($1.value) }.prefix(overflow)
    for (key, _) in oldest { origins.removeValue(forKey: key) }
  }

  private func isLive(_ entry: Entry, at date: Date) -> Bool {
    date.timeIntervalSince(entry.savedAt) < Self.lifetime
  }
}
