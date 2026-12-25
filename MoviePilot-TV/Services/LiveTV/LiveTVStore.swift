import Foundation
import Observation

/// 直播源和它的频道、节目单。所有账号共用一份，由 App 根视图持有。
@MainActor
@Observable
final class LiveTVStore {
  nonisolated deinit {}

  private(set) var source: LiveTVSource?
  private(set) var channels: [LiveTVChannel] = []
  /// 按播放列表里第一次出现的先后。
  private(set) var groups: [String] = []
  private(set) var programs: [String: [LiveTVProgram]] = [:]
  private(set) var updatedAt: Date?
  private(set) var isRefreshing = false
  /// 最近一次更新失败的原因。原来的频道和节目单还留着。
  private(set) var playlistError: String?
  private(set) var guideError: String?

  var isConfigured: Bool { source != nil }

  /// 播放列表里的地址常带会过期的令牌，节目单也只有几天，进直播页时超过这个时间就重新下载。
  private static let refreshInterval: TimeInterval = 4 * 3600
  private static let sourceKey = "liveTV.source"

  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let loader: LiveTVLoader
  @ObservationIgnored private let cacheURL: URL?
  @ObservationIgnored private var refreshTask: Task<Void, Never>?
  @ObservationIgnored private var restoreTask: Task<Void, Never>?

  init(
    defaults: UserDefaults = .standard, loader: LiveTVLoader = .live, cacheURL: URL? = LiveTVStore.defaultCacheURL
  ) {
    self.defaults = defaults
    self.loader = loader
    self.cacheURL = cacheURL
    source = defaults.data(forKey: Self.sourceKey)
      .flatMap { try? JSONDecoder().decode(LiveTVSource.self, from: $0) }
  }

  // MARK: 直播源

  /// 先把播放列表读一遍，读得出频道才保存。返回频道数。
  func connect(_ newSource: LiveTVSource) async throws -> Int {
    guard let url = newSource.playlistURL else { throw LiveTVSourceError.invalidAddress }
    if !newSource.guide.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, newSource.guideURL == nil {
      throw LiveTVSourceError.invalidAddress
    }
    let playlist = try await loader.playlist(url)
    try Task.checkCancellation()
    cancelWork()
    defaults.set(try JSONEncoder().encode(newSource), forKey: Self.sourceKey)
    source = newSource
    programs = [:]
    apply(playlist)
    startRefresh(with: playlist)
    return playlist.channels.count
  }

  func removeSource() {
    cancelWork()
    defaults.removeObject(forKey: Self.sourceKey)
    source = nil
    channels = []
    groups = []
    programs = [:]
    updatedAt = nil
    playlistError = nil
    guideError = nil
    if let cacheURL { try? FileManager.default.removeItem(at: cacheURL) }
  }

  // MARK: 更新

  /// 进直播页时调用：先显示上次保存的，过期了再下载。
  func refreshIfNeeded(now: Date = Date()) async {
    guard source != nil else { return }
    await restoreCache()
    if let updatedAt, now.timeIntervalSince(updatedAt) < Self.refreshInterval, !channels.isEmpty { return }
    await refresh()
  }

  func refresh() async {
    guard source != nil else { return }
    if refreshTask == nil { startRefresh(with: nil) }
    await refreshTask?.value
  }

  /// `playlist` 不为 nil 时刚下载过，只需要再取节目单。
  private func startRefresh(with playlist: LiveTVPlaylist?) {
    guard let source, let url = source.playlistURL else { return }
    isRefreshing = true
    refreshTask = Task {
      await performRefresh(source, url: url, playlist: playlist)
      if !Task.isCancelled {
        isRefreshing = false
        refreshTask = nil
      }
    }
  }

  private func performRefresh(_ source: LiveTVSource, url: URL, playlist: LiveTVPlaylist?) async {
    let current: LiveTVPlaylist
    if let playlist {
      current = playlist
    } else {
      do {
        current = try await loader.playlist(url)
        guard !Task.isCancelled else { return }
        apply(current)
      } catch {
        guard !Task.isCancelled else { return }
        Logger.warning("[直播] 播放列表更新失败：\(url.host() ?? "未知主机") \(error)")
        playlistError = Self.message(for: error)
        return
      }
    }

    let guideURLs = source.guideURL.map { [$0] } ?? current.guideURLs
    if guideURLs.isEmpty {
      programs = [:]
      guideError = nil
    } else {
      do {
        let loaded = try await loader.guide(guideURLs, current.channels, Date())
        guard !Task.isCancelled else { return }
        programs = loaded
        guideError = loaded.isEmpty ? "节目单里没有这些频道" : nil
      } catch {
        guard !Task.isCancelled else { return }
        guideError = Self.message(for: error)
      }
    }
    Logger.info("[直播] 已更新：\(channels.count) 个频道，\(programs.count) 个有节目单")
    let now = Date()
    updatedAt = now
    if let cacheURL {
      await Self.write(
        Snapshot(source: source, channels: channels, programs: programs, updatedAt: now), to: cacheURL)
    }
  }

  private func apply(_ playlist: LiveTVPlaylist) {
    playlistError = nil
    setChannels(playlist.channels)
  }

  private func setChannels(_ next: [LiveTVChannel]) {
    guard next != channels else { return }
    channels = next
    var seen: Set<String> = []
    groups = next.flatMap(\.groups).filter { seen.insert($0).inserted }
  }

  private func cancelWork() {
    refreshTask?.cancel()
    refreshTask = nil
    restoreTask?.cancel()
    isRefreshing = false
  }

  private static func message(for error: Error) -> String {
    (error as? LiveTVSourceError)?.message ?? "载入失败，请稍后再试"
  }

  // MARK: 节目

  func program(on channelID: String, at now: Date = Date()) -> LiveTVProgram? {
    programs[channelID]?.first { $0.isAiring(at: now) }
  }

  func nextProgram(on channelID: String, after now: Date = Date()) -> LiveTVProgram? {
    programs[channelID]?.first { $0.start > now }
  }

  // MARK: 本地保存

  private nonisolated struct Snapshot: Codable, Sendable {
    let source: LiveTVSource
    let channels: [LiveTVChannel]
    let programs: [String: [LiveTVProgram]]
    let updatedAt: Date
  }

  /// tvOS 真机不能写 Application Support，只能放 Caches；被系统清掉就重新下载。
  nonisolated static var defaultCacheURL: URL? {
    FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
      .appending(path: "LiveTV/snapshot.plist")
  }

  private func restoreCache() async {
    guard channels.isEmpty, updatedAt == nil, let cacheURL, let source else { return }
    if restoreTask == nil {
      restoreTask = Task {
        guard let snapshot = await Self.read(cacheURL), !Task.isCancelled, snapshot.source == source,
          channels.isEmpty
        else { return }
        setChannels(snapshot.channels)
        programs = snapshot.programs
        updatedAt = snapshot.updatedAt
      }
    }
    await restoreTask?.value
  }

  @concurrent
  private nonisolated static func read(_ url: URL) async -> Snapshot? {
    guard let data = try? Data(contentsOf: url) else { return nil }
    return try? PropertyListDecoder().decode(Snapshot.self, from: data)
  }

  @concurrent
  private nonisolated static func write(_ snapshot: Snapshot, to url: URL) async {
    do {
      let encoder = PropertyListEncoder()
      encoder.outputFormat = .binary
      let data = try encoder.encode(snapshot)
      guard !Task.isCancelled else { return }
      try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
      try data.write(to: url, options: .atomic)
    } catch {
      Logger.warning("[直播] 本地保存失败：\(error)")
    }
  }
}

/// 收藏的频道，按账号保存。
@MainActor
@Observable
final class LiveTVFavorites {
  nonisolated deinit {}

  private(set) var ids: Set<String>
  @ObservationIgnored private let apiService: APIService

  init(apiService: APIService) {
    self.apiService = apiService
    ids = Set(apiService.accountData.decoded([String].self, for: .liveTVFavorites) ?? [])
  }

  func contains(_ channel: LiveTVChannel) -> Bool { ids.contains(channel.id) }

  func toggle(_ channel: LiveTVChannel) {
    if ids.remove(channel.id) == nil { ids.insert(channel.id) }
    apiService.accountData.save(ids.sorted(), for: .liveTVFavorites)
  }
}
