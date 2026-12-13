import Foundation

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
}

nonisolated struct TrackMemory: Codable, Equatable, Sendable {
  enum Subtitle: Codable, Equatable, Sendable {
    case off
    case track(TrackFeatures)
  }

  var audio: TrackFeatures?
  var subtitle: Subtitle?
}

/// 账号随播放会话冻结。每次写入只更新手动选择的那一项，不把另一项的自动决策一起记下。
@MainActor
struct TrackMemoryStore {
  nonisolated enum Key: Hashable, Codable, Sendable {
    case tmdb(TMDBRef)
    case server(name: String, type: String, id: String)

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
      case .series, .other: return nil
      }
      if let tmdb {
        self = .tmdb(TMDBRef(type: type, id: tmdb))
      } else if let name = server.nilIfBlank, let id = id?.nilIfBlank {
        self = .server(name: name, type: type, id: id)
      } else {
        return nil
      }
    }
  }

  private struct Entry: Codable {
    let key: Key
    var memory: TrackMemory
  }

  private let defaults: UserDefaults
  private let profile: String?
  private let limit: Int
  private var settingsKey: String? { profile.map { "playback.trackSettings.\($0)" } }
  private var memoryKey: String? { profile.map { "playback.trackMemory.\($0)" } }

  init(profile: String?, defaults: UserDefaults = .standard, limit: Int = 200) {
    self.profile = profile?.nilIfBlank
    self.defaults = defaults
    self.limit = limit
  }

  var settings: TrackSettings {
    get {
      guard let settingsKey, let data = defaults.data(forKey: settingsKey),
        let settings = try? JSONDecoder().decode(TrackSettings.self, from: data) else { return .init() }
      return settings
    }
    nonmutating set {
      guard let settingsKey else { return }
      defaults.set(try? JSONEncoder().encode(newValue), forKey: settingsKey)
    }
  }

  private var entries: [Entry] {
    get {
      guard let memoryKey, let data = defaults.data(forKey: memoryKey) else { return [] }
      return (try? JSONDecoder().decode([Entry].self, from: data)) ?? []
    }
    nonmutating set {
      guard let memoryKey else { return }
      defaults.set(try? JSONEncoder().encode(newValue.suffix(limit)), forKey: memoryKey)
    }
  }

  func memory(for key: Key?) -> TrackMemory {
    guard let key, profile != nil else { return .init() }
    var list = entries
    guard let index = list.firstIndex(where: { $0.key == key }) else { return .init() }
    let entry = list.remove(at: index)
    if index < list.count { entries = list + [entry] }
    return entry.memory
  }

  func remember(_ change: ManualTrackChoice, for key: Key?) {
    guard let key, profile != nil else { return }
    var list = entries
    var memory = TrackMemory()
    if let index = list.firstIndex(where: { $0.key == key }) {
      memory = list.remove(at: index).memory
    }
    switch change {
    case .audio(let track): memory.audio = TrackFeatures(track)
    case .subtitle(let track): memory.subtitle = track.map { .track(TrackFeatures($0)) } ?? .off
    }
    entries = list + [Entry(key: key, memory: memory)]
  }

  func clear() {
    if let memoryKey { defaults.removeObject(forKey: memoryKey) }
  }
}

nonisolated enum ManualTrackChoice: Equatable, Sendable {
  case audio(PlayerTrack)
  case subtitle(PlayerTrack?)
}
