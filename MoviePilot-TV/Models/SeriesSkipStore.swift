import Foundation

/// 只记用户在播放器里明确选择的整剧策略。没有记录时，片头和片尾分别跟随账号预设。
@MainActor
struct SeriesSkipStore {
  private typealias Key = TrackMemoryStore.Key

  private struct Entry: Codable, Equatable {
    let key: Key
    var aliases: Set<Key> = []
    let mode: PlaybackSkipMode

    func matches(_ key: Key) -> Bool { self.key == key || aliases.contains(key) }
  }

  let accountData: AccountDataScope

  private func entries() throws -> [Entry] {
    guard let data = try accountData.readData(for: .seriesSkipMemory) else { return [] }
    guard let json = PlaybackMemoryCodec.json(from: data) else { throw CocoaError(.fileReadCorruptFile) }
    return try JSONDecoder().decode([Entry].self, from: json)
  }

  /// 从媒体库直接打开时可能先拿到服务器编号，随后才补齐剧集身份。只合并本地记录，
  /// 服务器编号改绑时不能把另一部剧的选择带过来。
  private func link(_ series: TrackMemoryStore.Identity, in list: inout [Entry]) {
    guard let local = series.serverKey else { return }
    if let index = list.firstIndex(where: { $0.matches(local) }) {
      if list[index].key == series.key { return }
      if list[index].key == local {
        // 两个入口都曾设置过时，按最近一次手动选择合并。
        let other = list.firstIndex { $0.key == series.key }
        let newest = min(index, other ?? index)
        var aliases = other.map { list[$0].aliases } ?? []
        aliases.insert(local)
        list[newest] = Entry(key: series.key, aliases: aliases, mode: list[newest].mode)
        if let other { list.remove(at: max(index, other)) }
        return
      }
      list[index].aliases.remove(local)
    }
    if let index = list.firstIndex(where: { $0.key == series.key }) {
      list[index].aliases.insert(local)
    }
  }

  struct Selection: Equatable {
    var mode: PlaybackSkipMode?
    var mayResolveAutomaticIntro = false
  }

  func selection(for series: TrackMemoryStore.Identity?) throws -> Selection {
    let original = try entries()
    var list = original
    if let series { link(series, in: &list) }
    if list != original {
      _ = PlaybackMemoryCodec.write(list) {
        accountData.setData($0, for: .seriesSkipMemory, policy: .maintenance, notifyPreferenceChange: false)
      }
    }
    let mode = series.flatMap { identity in list.first { $0.matches(identity.key) }?.mode }
    // 从文件进入时，整剧编号可能晚于首帧。只在已有自动设置可能生效时等待补齐。
    let pending = list.contains { entry in
      if case .tmdb = entry.key { return entry.mode == .afterFirst }
      return false
    }
    return Selection(mode: mode, mayResolveAutomaticIntro: pending)
  }

  func setMode(_ mode: PlaybackSkipMode?, for series: TrackMemoryStore.Identity) -> Bool {
    guard accountData.hasPreferenceAccount, let original = try? entries() else { return false }
    var list = original
    link(series, in: &list)
    let old = list.firstIndex { $0.matches(series.key) }.map { list.remove(at: $0) }
    if mode == nil, old == nil, list == original { return true }
    if let mode {
      var entry = Entry(key: old?.key ?? series.key, aliases: old?.aliases ?? [], mode: mode)
      if let local = series.serverKey { entry.aliases.insert(local) }
      list.insert(entry, at: 0)
    }
    if list.isEmpty { return accountData.setData(nil, for: .seriesSkipMemory) }
    return PlaybackMemoryCodec.write(Array(list.prefix(PlaybackMemoryCodec.entryLimit))) {
      accountData.setData($0, for: .seriesSkipMemory)
    }
  }

  @discardableResult
  func clear() -> Bool {
    accountData.setData(nil, for: .seriesSkipMemory, clearLossHistory: true)
  }
}
