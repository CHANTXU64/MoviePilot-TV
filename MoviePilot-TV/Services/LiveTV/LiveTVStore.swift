import Foundation
import Observation

/// 直播源和它的频道、节目单。直播源所有账号共用一份，由 App 根视图持有。
@MainActor
@Observable
final class LiveTVStore {
  nonisolated deinit {}

  private(set) var source: LiveTVSource?
  private(set) var sourceID = UUID()
  private(set) var channels: [LiveTVChannel] = []
  private(set) var channelsByID: [String: LiveTVChannel] = [:]
  /// 按频道列表里第一次出现的先后。
  private(set) var groups: [String] = []
  private(set) var programs: [String: [LiveTVProgram]] = [:]
  private(set) var updatedAt: Date?
  private(set) var isRefreshing = false
  /// 最近一次更新失败的原因。原来的频道和节目单还留着。
  private(set) var playlistError: String?
  private(set) var guideError: String?
  /// 来源不能录制时为 nil。换来源或换账号时换成新的一份，旧请求的结果写不进来。
  private(set) var recordings: LiveTVRecordings?

  var isConfigured: Bool { source != nil }

  private static let sourceKey = "liveTV.source"
  private static let apiKeyAccount = "dispatcharrAPIKey"

  @ObservationIgnored private let defaults: UserDefaults
  @ObservationIgnored private let keychainService: String
  @ObservationIgnored private let cacheURL: URL?
  @ObservationIgnored private let makeProvider: @MainActor (LiveTVSource) -> any LiveTVProvider
  @ObservationIgnored private var provider: (any LiveTVProvider)?
  @ObservationIgnored private var refreshTask: Task<Void, Never>?
  /// 上次下载结束的时间和花的时间，成功失败都算。
  @ObservationIgnored private var lastRefresh: (end: Date, duration: TimeInterval)?
  /// 来源本来就没有节目单时，不用一直去找。
  @ObservationIgnored private var providesGuide = true
  @ObservationIgnored private var restoreTask: Task<Void, Never>?

  init(
    defaults: UserDefaults = .standard, keychainService: String = "MoviePilot-TV.LiveTV",
    cacheURL: URL? = LiveTVStore.defaultCacheURL,
    makeProvider: @escaping @MainActor (LiveTVSource) -> any LiveTVProvider
  ) {
    self.defaults = defaults
    self.keychainService = keychainService
    self.cacheURL = cacheURL
    self.makeProvider = makeProvider
    source = defaults.data(forKey: Self.sourceKey)
      .flatMap { try? JSONDecoder().decode(LiveTVSource.self, from: $0) }
    if case .dispatcharr(var server) = source {
      server.apiKey = KeychainHelper.shared.read(service: keychainService, account: Self.apiKeyAccount) ?? ""
      source = .dispatcharr(server)
    }
    provider = source.map(makeProvider)
    resetRecordings()
  }

  convenience init(manager: SessionManager) {
    self.init { source in
      switch source {
      case .playlist(let address): M3ULiveTVProvider(address: address)
      case .emby(let server): EmbyLiveTVProvider(access: AccountEmbyLiveTVAccess(service: manager.current, serverName: server))
      case .dispatcharr(let server):
        DispatcharrLiveTVProvider(server: server, accountData: { [service = manager.current] in service.accountData })
      }
    }
  }

  // MARK: 直播源

  /// 先把频道读一遍，读得出才保存。返回频道数。
  func connect(_ newSource: LiveTVSource) async throws -> Int {
    let previous = sourceID
    let newProvider = makeProvider(newSource)
    let playlist = try await newProvider.channels()
    try Task.checkCancellation()
    guard previous == sourceID else { throw CancellationError() }
    let data = try JSONEncoder().encode(newSource)
    if case .dispatcharr(let server) = newSource {
      guard KeychainHelper.shared.save(server.apiKey, service: keychainService, account: Self.apiKeyAccount) else {
        throw LiveTVSourceError.server("没有保存成功，请重试")
      }
    } else if !removeAPIKey() {
      throw LiveTVSourceError.server("未能清除原直播源的 API Key，直播源未切换")
    }
    clear()
    defaults.set(data, forKey: Self.sourceKey)
    source = newSource
    provider = newProvider
    resetRecordings()
    apply(playlist)
    startRefresh(with: playlist)
    return playlist.channels.count
  }

  @discardableResult
  func removeSource() -> Bool {
    guard removeAPIKey() else { return false }
    clear()
    defaults.removeObject(forKey: Self.sourceKey)
    source = nil
    provider = nil
    resetRecordings()
    return true
  }

  /// 录像看到哪里，以及有些来源的频道，都跟着账号走。换账号后要重新读，不能把上一个人的留在画面上。
  func accountDidChange() {
    provider = source.map(makeProvider)
    resetRecordings()
    if provider?.isAccountBound == true { clear() }
  }

  private func resetRecordings() {
    sourceID = UUID()
    recordings?.invalidate()
    recordings = provider?.recorder.map(LiveTVRecordings.init)
  }

  private func clear() {
    refreshTask?.cancel()
    refreshTask = nil
    restoreTask?.cancel()
    restoreTask = nil
    isRefreshing = false
    setChannels([])
    programs = [:]
    updatedAt = nil
    lastRefresh = nil
    providesGuide = true
    playlistError = nil
    guideError = nil
    if let cacheURL { try? FileManager.default.removeItem(at: cacheURL) }
  }

  private func removeAPIKey() -> Bool {
    guard case .dispatcharr = source else { return true }
    return KeychainHelper.shared.delete(service: keychainService, account: Self.apiKeyAccount)
  }

  // MARK: 播放

  func open(_ channel: LiveTVChannel, streamAt index: Int) async throws -> LiveTVLease {
    guard let provider else { throw CancellationError() }
    return try await provider.open(channel, streamAt: index)
  }

  func replayPrograms(on channel: LiveTVChannel, now: Date = Date()) async throws -> [LiveTVProgram] {
    guard let provider else { throw CancellationError() }
    return try await provider.replayPrograms(on: channel, now: now)
  }

  func openReplay(of program: LiveTVProgram, on channel: LiveTVChannel, id: String) throws -> LiveTVFile {
    guard let provider else { throw CancellationError() }
    return try provider.openReplay(of: program, on: channel, id: id)
  }

  // MARK: 更新

  /// 进直播页时调用，停在页面上时每分钟也看一次：先显示上次保存的，隔得够久了再下载。
  func refreshIfNeeded(isEntering: Bool = true, now: Date = Date()) async {
    guard source != nil else { return }
    await restoreCache()
    let canWait = !channels.isEmpty && playlistError == nil || !isEntering
    if canWait, let last = lastRefresh?.end ?? updatedAt,
      now.timeIntervalSince(last) < refreshInterval(isEntering: isEntering, now: now) {
      return
    }
    await refresh()
  }

  private func refreshInterval(isEntering: Bool, now: Date) -> TimeInterval {
    guard updatedAt == nil || playlistError != nil || isGuideMissing(at: now) else {
      return isEntering ? 30 * 60 : 4 * 3600
    }
    // 服务器常常过一阵才有新一天的节目，要多试几次。节目单可能有几十 MB，下载得越久隔得越久。
    return min(max(isEntering ? 60 : 300, (lastRefresh?.duration ?? 0) * 30), 30 * 60)
  }

  /// 一半以上的频道现在没有节目。有的频道本来就没有节目单，不能要求每个都有。
  private func isGuideMissing(at now: Date) -> Bool {
    providesGuide && channels.count { program(on: $0.id, at: now) != nil } * 2 < channels.count
  }

  func refresh() async {
    guard source != nil else { return }
    if refreshTask == nil { startRefresh(with: nil) }
    await refreshTask?.value
  }

  /// `playlist` 不为 nil 时刚读过，只需要再取节目单。
  private func startRefresh(with playlist: LiveTVPlaylist?) {
    guard let source, let provider else { return }
    isRefreshing = true
    refreshTask = Task {
      let start = Date()
      await performRefresh(source, from: provider, playlist: playlist)
      if !Task.isCancelled {
        lastRefresh = (Date(), Date().timeIntervalSince(start))
        isRefreshing = false
        refreshTask = nil
      }
    }
  }

  private func performRefresh(
    _ source: LiveTVSource, from provider: any LiveTVProvider, playlist: LiveTVPlaylist?
  ) async {
    let current: LiveTVPlaylist
    if let playlist {
      current = playlist
    } else {
      do {
        current = try await provider.channels()
        guard !Task.isCancelled else { return }
        apply(current)
      } catch {
        guard !Task.isCancelled else { return }
        Logger.warning("[直播] 频道更新失败：\(PlaybackLog.redacted(String(describing: error)))")
        playlistError = LiveTVSourceError.message(for: error)
        return
      }
    }

    let now = Date()
    do {
      let loaded = try await provider.guide(for: current, now: now)
      guard !Task.isCancelled else { return }
      providesGuide = loaded != nil
      // 没变化时不写，节目单页就不用重画。
      if programs != loaded ?? [:] { programs = loaded ?? [:] }
      guideError = loaded?.isEmpty == true ? "节目单里没有这些频道" : nil
    } catch {
      guard !Task.isCancelled else { return }
      Logger.warning("[直播] 节目单更新失败：\(PlaybackLog.redacted(String(describing: error)))")
      guideError = LiveTVSourceError.message(for: error)
    }
    Logger.info("[直播] 已更新：\(channels.count) 个频道，\(programs.count) 个有节目单")
    // 没读全时不算更新过，过一会儿再补读。
    updatedAt = guideError == nil && !current.isIncomplete ? now : nil
    if let cacheURL, !provider.isAccountBound {
      await Self.write(
        Snapshot(source: source, channels: channels, programs: programs, updatedAt: updatedAt ?? .distantPast), to: cacheURL)
    }
  }

  private func apply(_ playlist: LiveTVPlaylist) {
    playlistError = nil
    setChannels(playlist.channels)
  }

  private func setChannels(_ next: [LiveTVChannel]) {
    guard next != channels else { return }
    channels = next
    channelsByID = Dictionary(next.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
    var seen: Set<String> = []
    groups = next.flatMap(\.groups).filter { seen.insert($0).inserted }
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
        guard let snapshot = await Self.read(cacheURL), !Task.isCancelled, snapshot.source == source.withoutSecrets,
          channels.isEmpty
        else { return }
        setChannels(snapshot.channels)
        programs = snapshot.programs
        updatedAt = snapshot.updatedAt == .distantPast ? nil : snapshot.updatedAt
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

/// 收藏的频道和上次看的频道，按账号保存。
@MainActor
@Observable
final class LiveTVFavorites {
  nonisolated deinit {}

  private(set) var ids: Set<String>
  @ObservationIgnored private(set) var lastWatchedID: String?
  @ObservationIgnored private let apiService: APIService

  @ObservationIgnored private let sourceKey: String

  init(apiService: APIService, source: LiveTVSource? = nil) {
    self.apiService = apiService
    // 换列表地址、改服务器端口都还是自己那些频道，不按地址分。
    let key = switch source {
    case .playlist: "m3u"
    case .dispatcharr: "dispatcharr"
    case .emby(let name): "emby:" + name
    case nil: ""
    }
    sourceKey = key
    ids = Set(apiService.accountData.decoded([String: [String]].self, for: .liveTVFavorites)?[key] ?? [])
    lastWatchedID = apiService.accountData.decoded([String: String].self, for: .liveTVLastChannel)?[key]
  }

  func contains(_ channel: LiveTVChannel) -> Bool { ids.contains(channel.id) }

  func toggle(_ channel: LiveTVChannel) {
    let account = apiService.accountData
    do {
      var saved = try account.readDecoded([String: [String]].self, for: .liveTVFavorites) ?? [:]
      var next = !account.hasPreferenceAccount ? ids : Set(saved[sourceKey] ?? [])
      if next.remove(channel.id) == nil { next.insert(channel.id) }
      saved[sourceKey] = next.isEmpty ? nil : next.sorted()
      if !account.hasPreferenceAccount || account.save(saved, for: .liveTVFavorites) { ids = next }
    } catch {
      Logger.warning("[直播] 无法读取频道收藏，已保留原记录")
    }
  }

  /// 出了画面才记，路过和播不了的频道不算。
  func recordWatched(_ channel: LiveTVChannel) {
    guard channel.id != lastWatchedID else { return }
    let account = apiService.accountData
    do {
      var saved = try account.readDecoded([String: String].self, for: .liveTVLastChannel) ?? [:]
      saved[sourceKey] = channel.id
      if !account.hasPreferenceAccount || account.save(saved, for: .liveTVLastChannel) { lastWatchedID = channel.id }
    } catch {
      Logger.warning("[直播] 无法读取上次观看的频道，已保留原记录")
    }
  }
}
