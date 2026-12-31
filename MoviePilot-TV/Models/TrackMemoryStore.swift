import Foundation

/// 「字幕自带样式」只对支持的字幕生效。其他文字轨沿用上次选的系统样式。
nonisolated enum SubtitleTextStyle: Hashable, Sendable {
  case embedded
  case system(String?)
}

nonisolated struct SubtitleStylePreference: Equatable, Codable, Sendable {
  var prefersEmbedded = false
  var profileID: String?
  /// 用户明确选过**系统样式**，包括选「跟随系统」。选自带样式不算：那时系统样式还没着落，
  /// 迁移仍应补上设备级旧样式，供 SRT 之类的文字轨使用。旧设置没有这一位。
  var hasChosenSystemStyle = false

  var defaultStyle: SubtitleTextStyle {
    prefersEmbedded ? .embedded : .system(profileID)
  }

  mutating func select(_ style: SubtitleTextStyle, supportsEmbedded: Bool) {
    switch style {
    case .embedded:
      // 当前轨不支持自带样式时这个选择不成立，也不算用户表过态。
      guard supportsEmbedded else { return }
      prefersEmbedded = true
    case .system(let id):
      profileID = id
      if supportsEmbedded { prefersEmbedded = false }
      hasChosenSystemStyle = true
    }
  }
}

nonisolated extension SubtitleStylePreference {
  /// 设备级旧样式的迁移发生在读取账号设置时，可能晚于这部片第一次记下样式。
  /// 从没明确选过系统样式（选过「跟随系统」也算选过）时，用账号默认补上系统样式。
  func adoptingSystemStyle(from fallback: SubtitleStylePreference) -> SubtitleStylePreference {
    guard profileID == nil, !hasChosenSystemStyle else { return self }
    var filled = self
    filled.profileID = fallback.profileID
    return filled
  }
}

/// 播放器里的画面比例。
nonisolated enum VideoScale: String, CaseIterable, Codable, Sendable {
  case original, crop, stretch, fourByThree

  var title: String {
    switch self {
    case .original: "原始比例"
    case .crop: "裁切填满"
    case .stretch: "拉伸填满"
    case .fourByThree: "4:3"
    }
  }
}

nonisolated struct TrackSettings: Codable, Equatable, Sendable {
  enum Audio: String, CaseIterable, Codable, Sendable {
    case automatic = "自动", mandarin = "国语", cantonese = "粤语", english = "英语"
    case japanese = "日语", korean = "韩语", french = "法语", german = "德语", spanish = "西班牙语"

    var language: String? {
      switch self {
      case .automatic: nil
      case .mandarin: "zh"
      case .cantonese: "yue"
      case .english: "en"
      case .japanese: "ja"
      case .korean: "ko"
      case .french: "fr"
      case .german: "de"
      case .spanish: "es"
      }
    }
  }

  enum Subtitle: String, CaseIterable, Codable, Sendable {
    case simplified = "简体中文", traditional = "繁体中文", english = "英语", japanese = "日语"
    case korean = "韩语", french = "法语", german = "德语", spanish = "西班牙语"

    var language: String {
      switch self {
      case .simplified: "zh-Hans"
      case .traditional: "zh-Hant"
      case .english: "en"
      case .japanese: "ja"
      case .korean: "ko"
      case .french: "fr"
      case .german: "de"
      case .spanish: "es"
      }
    }
  }

  enum Mode: String, CaseIterable, Codable, Sendable {
    case on = "开", forcedOnly = "仅强制", off = "关"
  }

  var audio: Audio = .automatic
  var subtitle: Subtitle = .simplified
  var mode: Mode = .on
  var subtitleStyle = SubtitleStylePreference()

  var defaultTextStyle: SubtitleTextStyle {
    get { subtitleStyle.defaultStyle }
    set { subtitleStyle.select(newValue, supportsEmbedded: true) }
  }

  enum CodingKeys: String, CodingKey {
    case audio, subtitle, mode, usesEmbeddedSubtitleStyle, captionProfileID, captionProfileChosen
  }
}

nonisolated extension TrackSettings {
  /// 旧版本只存了音轨、字幕和模式；新增字段缺失时用默认值，不能把整份设置读成默认。
  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    audio = try container.decodeIfPresent(Audio.self, forKey: .audio) ?? .automatic
    subtitle = try container.decodeIfPresent(Subtitle.self, forKey: .subtitle) ?? .simplified
    mode = try container.decodeIfPresent(Mode.self, forKey: .mode) ?? .on
    subtitleStyle = SubtitleStylePreference(
      prefersEmbedded: try container.decodeIfPresent(Bool.self, forKey: .usesEmbeddedSubtitleStyle) ?? false,
      profileID: try container.decodeIfPresent(String.self, forKey: .captionProfileID),
      hasChosenSystemStyle: try container.decodeIfPresent(Bool.self, forKey: .captionProfileChosen) ?? false)
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(audio, forKey: .audio)
    try container.encode(subtitle, forKey: .subtitle)
    try container.encode(mode, forKey: .mode)
    try container.encode(subtitleStyle.prefersEmbedded, forKey: .usesEmbeddedSubtitleStyle)
    try container.encodeIfPresent(subtitleStyle.profileID, forKey: .captionProfileID)
    try container.encode(subtitleStyle.hasChosenSystemStyle, forKey: .captionProfileChosen)
  }
}

nonisolated struct TrackMemory: Codable, Equatable, Sendable {
  /// 引擎轨道表中，完整特征与来源（内嵌/外挂）相同的轨道里的相对位置。与文件流编号、服务器上报序号无关。
  struct Ordinal: Codable, Hashable, Sendable {
    let offset: Int
    let count: Int
    let isExternal: Bool

    init?(_ selected: PlayerTrack, in tracks: [PlayerTrack]) {
      let feature = TrackFeatures(selected)
      let exact = tracks.filter { TrackFeatures($0) == feature }
      guard exact.count > 1 else { return nil }
      let sameOrigin = exact.filter { $0.isExternal == selected.isExternal }
      guard let index = sameOrigin.firstIndex(where: { $0.id == selected.id }) else { return nil }
      offset = index
      count = sameOrigin.count
      isExternal = selected.isExternal
    }
  }

  enum Subtitle: Codable, Equatable, Sendable {
    case off
    case track(TrackFeatures)
  }

  var audio: TrackFeatures?
  var subtitle: Subtitle?
  var audioOrdinal: Ordinal?
  var subtitleOrdinal: Ordinal?
  /// 手动选过的文本样式。只在播放器里切换时写，账号默认样式仍是 `TrackSettings.subtitleStyle`。
  var subtitleStyle: SubtitleStylePreference?
  /// 手动选过的画面比例，没选过时按原始比例。
  var videoScale: VideoScale?
}

/// 账号随播放会话冻结。每次写入只更新手动选择的那一项，不把另一项的自动决策一起记下。
@MainActor
struct TrackMemoryStore {
  nonisolated enum Key: Hashable, Codable, Sendable {
    case tmdb(TMDBRef)
    case server(name: String, type: String, id: String)
  }

  /// 一次起播可以同时认出两种身份。服务器编号只在当前账号和该服务器内有效。
  nonisolated struct Identity {
    let key: Key
    let serverKey: Key?

    init?(item: ServerMediaItem, server: String, workTMDBID: Int?) {
      let type: String
      let id: String?
      let tmdb: Int?
      switch item.kind {
      case .movie:
        type = "movie"
        id = item.id
        tmdb = MediaIdentifier.validNumericIdentifier(item.externalIDs["tmdb"].flatMap(Int.init))
          ?? MediaIdentifier.validNumericIdentifier(workTMDBID)
      case .episode:
        type = "tv"
        id = item.seriesID
        // 单集自身的外部编号属于这一集，不能拿来标识整部剧。
        tmdb = MediaIdentifier.validNumericIdentifier(workTMDBID)
      case .video:
        type = "video"
        id = item.id
        tmdb = nil
      case .series, .other: return nil
      }
      let local = server.nilIfBlank.flatMap { name in
        id?.nilIfBlank.map { Key.server(name: name, type: type, id: $0) }
      }
      if let tmdb {
        key = .tmdb(TMDBRef(type: type, id: tmdb))
        serverKey = local
      } else if let local {
        key = local
        serverKey = nil
      } else {
        return nil
      }
    }
  }

  private struct Entry: Codable, Equatable {
    let key: Key
    var memory: TrackMemory
    // 随作品一起淘汰或清除。旧记录没有这个字段，下次同时认出两种身份时补上。
    var serverKeys: Set<Key>?

    func matches(_ key: Key) -> Bool {
      self.key == key || serverKeys?.contains(key) == true
    }
  }

  private enum Storage {
    case account(AccountDataScope)
    case disabled
    #if TESTING
      case standalone(profile: String?, defaults: UserDefaults)
    #endif
  }

  private let storage: Storage
  private let limit: Int

  static var disabled: Self { Self(storage: .disabled, limit: PlaybackMemoryCodec.entryLimit) }

  private init(storage: Storage, limit: Int) {
    self.storage = storage
    self.limit = limit
  }

  init(accountData: AccountDataScope, limit: Int = PlaybackMemoryCodec.entryLimit) {
    storage = .account(accountData)
    self.limit = limit
  }

  #if TESTING
    init(profile: String?, defaults: UserDefaults = .standard, limit: Int = PlaybackMemoryCodec.entryLimit) {
      storage = .standalone(profile: profile?.nilIfBlank, defaults: defaults)
      self.limit = limit
    }
  #endif

  private var hasStorage: Bool {
    switch storage {
    case .account(let scope): scope.hasPreferenceAccount
    case .disabled: false
    #if TESTING
      case .standalone(let profile, _): profile != nil
    #endif
    }
  }

  private func readData(_ id: AccountPreferenceID) throws -> Data? {
    switch storage {
    case .account(let scope):
      return try scope.readData(for: id)
    case .disabled:
      return nil
    #if TESTING
      case .standalone(let profile, let defaults):
        guard let profile else { return nil }
        if id == .trackMemory { return try PlaybackMemoryFiles(defaults: defaults).read(id, profile: profile) }
        return defaults.data(forKey: id.storageKey(profileKey: profile))
    #endif
    }
  }

  /// 只通知、不写盘。迁移在读取路径里写盘时不发通知（会递归），落盘并删掉旧键之后才补发。
  private func notifyPreferenceChange(_ id: AccountPreferenceID) {
    switch storage {
    case .account(let scope): scope.notifyPreferenceChange(id)
    case .disabled: break
    #if TESTING
      case .standalone: break
    #endif
    }
  }

  @discardableResult
  private func writeData(
    _ data: Data?, for id: AccountPreferenceID, policy: AccountPreferenceWritePolicy,
    notifyPreferenceChange: Bool = true, clearLossHistory: Bool = false
  ) -> Bool {
    switch storage {
    case .account(let scope):
      return scope.setData(
        data, for: id, policy: policy, notifyPreferenceChange: notifyPreferenceChange, clearLossHistory: clearLossHistory)
    case .disabled:
      return false
    #if TESTING
      case .standalone(let profile, let defaults):
        guard let profile else { return false }
        if id == .trackMemory {
          return PlaybackMemoryFiles(defaults: defaults).save(data, for: id, profile: profile, clearLossHistory: clearLossHistory)
        }
        let key = id.storageKey(profileKey: profile)
        if let data {
          defaults.set(data, forKey: key)
        } else {
          defaults.removeObject(forKey: key)
        }
        return true
    #endif
    }
  }

  /// 旧版播放器只存一份设备级字幕样式（Swiftfin 的 `@AppStorage`）。首次有明确账号时迁进来，之后不再继承。
  private var legacyTextStyleDefaults: UserDefaults? {
    switch storage {
    case .account(let scope): scope.store.defaults
    case .disabled: nil
    #if TESTING
      case .standalone(_, let defaults): defaults
    #endif
    }
  }

  /// 把设备级样式并进 `settings`。只有迁移结果落盘成功才删旧键并返回合并结果。
  ///
  /// 归属待核对时写不进去，这时也不能在读出的设置里带上旧样式：用户随后保存别的选轨设置会把它
  /// 一并写进这个未核实的账号，旧键却还留着，之后核实的账号会再迁一次。
  private func adoptLegacyTextStyle(_ settings: inout TrackSettings) {
    guard hasStorage else { return }
    let legacyKey = "swiftfin.captionProfileID"
    guard let defaults = legacyTextStyleDefaults,
      let legacy = defaults.string(forKey: legacyKey), !legacy.isEmpty
    else { return }
    var migrated = settings
    // 用户已经明确选过系统样式（包括选「跟随系统」，此时 profileID 就是 nil），不能再被设备级样式覆盖。
    if !migrated.subtitleStyle.hasChosenSystemStyle, migrated.subtitleStyle.profileID == nil {
      migrated.subtitleStyle.profileID = legacy
    }
    // 迁移写入不发布变更：它发生在读取路径里，订阅方收到通知会立刻回读、再触发一次迁移。
    // 回读确认真的落盘了才删旧键：删掉旧键就再也恢复不了，待核对期间更是根本不该动它。
    guard let encoded = try? JSONEncoder().encode(migrated),
      writeData(encoded, for: .trackSettings, policy: .maintenance, notifyPreferenceChange: false),
      (try? readData(.trackSettings)) == encoded
    else { return }
    defaults.removeObject(forKey: legacyKey)
    settings = migrated
    // 迁移已经落盘、旧键也删了：补一次变更通知，已经打开的设置页和播放器才拿得到新值。
    // 此时回读不会再迁移，不会递归。
    notifyPreferenceChange(.trackSettings)
  }

  var settings: TrackSettings {
    get {
      var settings = TrackSettings()
      if let data = try? readData(.trackSettings) {
        guard let decoded = try? JSONDecoder().decode(TrackSettings.self, from: data) else { return .init() }
        settings = decoded
      }
      adoptLegacyTextStyle(&settings)
      return settings
    }
    nonmutating set {
      _ = saveSettings(newValue)
    }
  }

  @discardableResult
  func saveSettings(_ newValue: TrackSettings) -> Bool {
    guard hasStorage, let encoded = try? JSONEncoder().encode(newValue) else { return false }
    return writeData(encoded, for: .trackSettings, policy: .userIntent)
  }

  private func loadEntries() throws -> [Entry] {
    guard let data = try readData(.trackMemory).flatMap(PlaybackMemoryCodec.json) else { return [] }
    return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
  }

  @discardableResult
  private func writeEntries(_ newValue: [Entry], policy: AccountPreferenceWritePolicy) -> Bool {
    let entries = Array(newValue.suffix(limit))
    if entries.isEmpty { return writeData(nil, for: .trackMemory, policy: policy) }
    return PlaybackMemoryCodec.write(entries) {
      writeData($0, for: .trackMemory, policy: policy)
    }
  }

  /// 失败的是磁盘中某个作品的具体音轨。补核时还要复核特征和同类轨道中的位置。
  nonisolated struct SavedAudio: Hashable {
    let key: Key
    let features: TrackFeatures
    let ordinal: TrackMemory.Ordinal?

    init?(_ key: Key, _ memory: TrackMemory) {
      guard let audio = memory.audio else { return nil }
      self.key = key
      features = audio
      ordinal = memory.audioOrdinal
    }
  }

  func memory(for key: Key?, serverKey: Key? = nil) -> TrackMemory {
    let result = access(key, serverKey: serverKey, change: nil)
    var memory = result.memory
    if case .account(let scope) = storage, let saved = result.savedAudio, scope.isAudioSkipped(saved) {
      memory.audio = nil
      memory.audioOrdinal = nil
    }
    return memory
  }

  func remember(_ change: ManualTrackChoice, for key: Key?, serverKey: Key? = nil, tracks: [PlayerTrack] = []) {
    switch change {
    case .audio(let track):
      _ = access(key, serverKey: serverKey, change: .audio(track), tracks: tracks)
    case .subtitle(let track):
      _ = access(key, serverKey: serverKey, change: .subtitle(track), tracks: tracks)
    }
  }

  /// 自动淘汰只删音轨；账号待核对时交给当前账号实例暂存。
  @discardableResult
  func forgetAudio(for key: Key?, serverKey: Key? = nil) -> Bool {
    guard key != nil else { return false }
    let result = access(key, serverKey: serverKey, change: .audio(nil), policy: .maintenance)
    if result.wrote { return true }
    guard case .account(let scope) = storage, let saved = result.savedAudio else { return false }
    return scope.skipAudio(saved)
  }

  func removeIfUnchanged(_ saved: SavedAudio) -> Bool {
    guard var list = try? loadEntries() else { return false }
    guard let index = list.firstIndex(where: { $0.key == saved.key }),
      SavedAudio(saved.key, list[index].memory) == saved else { return true }
    list[index].memory.audio = nil
    list[index].memory.audioOrdinal = nil
    if list[index].memory == TrackMemory() { list.remove(at: index) }
    return writeEntries(list, policy: .maintenance)
  }

  /// 播放器里切换的文本样式。与手动选轨分开，引擎回报的选轨事件里没有这一项。
  func rememberTextStyle(_ style: SubtitleStylePreference, for key: Key?, serverKey: Key? = nil) {
    _ = access(key, serverKey: serverKey, change: .subtitleStyle(style))
  }

  func rememberVideoScale(_ scale: VideoScale, for key: Key?, serverKey: Key? = nil) {
    _ = access(key, serverKey: serverKey, change: .videoScale(scale))
  }

  private enum Change {
    case audio(PlayerTrack?)
    case subtitle(PlayerTrack?)
    case subtitleStyle(SubtitleStylePreference)
    case videoScale(VideoScale)
  }

  /// 读写共用身份解析。只认出服务器编号时沿用已有关联，补齐 TMDB 编号时合并旧记录；
  /// 读取触发的自动合并写回按维护写入处理，待核对期间仍返回合并结果但不改写磁盘。
  private func access(
    _ key: Key?, serverKey: Key?, change: Change?, tracks: [PlayerTrack] = [],
    policy: AccountPreferenceWritePolicy? = nil
  ) -> (memory: TrackMemory, wrote: Bool, savedAudio: SavedAudio?) {
    guard let key, hasStorage else { return (.init(), true, nil) }
    guard let original = try? loadEntries() else { return (.init(), false, nil) }
    var list = original
    var entry = Entry(key: key, memory: .init())
    if let index = list.firstIndex(where: { $0.matches(key) }) {
      entry = list.remove(at: index)
    }
    let existing = SavedAudio(entry.key, entry.memory)
    var mergedAudio: SavedAudio?
    if case .tmdb = key, let serverKey, case .server = serverKey {
      if let index = list.firstIndex(where: { $0.matches(serverKey) }) {
        if list[index].key == serverKey {
          // 旧版可能分开存过两条。保留作品已有的手动选择，逐项补全缺失的音轨、字幕、文本样式和画面比例。
          let local = list.remove(at: index).memory
          mergedAudio = SavedAudio(serverKey, local)
          if entry.memory.audio == nil {
            entry.memory.audio = local.audio
            entry.memory.audioOrdinal = local.audioOrdinal
          }
          if entry.memory.subtitle == nil {
            entry.memory.subtitle = local.subtitle
            entry.memory.subtitleOrdinal = local.subtitleOrdinal
          }
          if entry.memory.subtitleStyle == nil {
            entry.memory.subtitleStyle = local.subtitleStyle
          }
          if entry.memory.videoScale == nil {
            entry.memory.videoScale = local.videoScale
          }
        } else {
          // 服务器条目重新刮削到了另一部作品，只解除旧关联，不把旧作品的选择带过来。
          list[index].serverKeys?.remove(serverKey)
        }
      }
      entry.serverKeys = (entry.serverKeys ?? []).union([serverKey])
    }
    // 写入前按磁盘上实际拥有音轨的记录判断；合并成功后只认新的主键。
    let savedAudio = existing ?? mergedAudio
    switch change {
    case .audio(let track):
      entry.memory.audio = track.map(TrackFeatures.init)
      entry.memory.audioOrdinal = track.flatMap { TrackMemory.Ordinal($0, in: tracks) }
    case .subtitle(let track):
      entry.memory.subtitle = track.map { .track(TrackFeatures($0)) } ?? .off
      entry.memory.subtitleOrdinal = track.flatMap { TrackMemory.Ordinal($0, in: tracks) }
    case .subtitleStyle(let style):
      entry.memory.subtitleStyle = style
    case .videoScale(let scale):
      entry.memory.videoScale = scale
    case nil: break
    }
    if entry.memory != TrackMemory() { list.append(entry) }
    var wrote = true
    if list != original {
      wrote = writeEntries(list, policy: policy ?? (change == nil ? .maintenance : .userIntent))
    }
    guard wrote else { return (entry.memory, false, savedAudio) }
    let stored = SavedAudio(entry.key, entry.memory)
    if case .account(let scope) = storage {
      if case .audio = change {
        // 用户改选（包括重选原轨）或已成功淘汰音轨，合并前后的旧决定均失效。
        scope.clearSkippedAudio(for: Set([entry.key, mergedAudio?.key].compactMap { $0 }))
      } else if let mergedAudio {
        // 只有作品原来没有音轨时才继承服务器记录，字幕和样式的修改不会改变音轨或序号。
        scope.moveSkippedAudio(from: mergedAudio, to: existing == nil ? stored : nil)
      }
    }
    return (entry.memory, true, stored)
  }

  @discardableResult
  func clear() -> Bool {
    guard writeData(nil, for: .trackMemory, policy: .userIntent, clearLossHistory: true) else { return false }
    if case .account(let scope) = storage { scope.clearSkippedAudio() }
    return true
  }
}

nonisolated enum ManualTrackChoice: Equatable, Sendable {
  case audio(PlayerTrack)
  case subtitle(PlayerTrack?)
}
