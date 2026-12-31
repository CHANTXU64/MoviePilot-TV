import CryptoKit
import Foundation

/// 各账号的播放记忆分开存储。缓存被系统回收后按没有记忆处理。
@MainActor
struct PlaybackMemoryFiles {
  private static let legacyKinds: [AccountPreferenceID] = [.trackMemory, .playbackVersionMemory]
  /// 用户逐集、逐部电影手动设定的首选文件。
  private static let preferredFileKinds: [AccountPreferenceID] = [.episodeFileMemory, .movieFileMemory]
  /// 被系统清理后无法自动补回的手动选择，在播放设置显示丢失日期。
  static let kinds = legacyKinds + [.seriesSkipMemory] + preferredFileKinds
  /// 自动积累的历史也按账号存文件、随账号清理，不在播放设置显示丢失日期。
  private static let discKinds: [AccountPreferenceID] = [.localWatchPositions, .bluRayMemory, .bluRayPlaylists]
  static let fileKinds = kinds + discKinds + [.libraryRecognitionHistory, .lastPlayedMovieFiles, .lastPlayedSeriesServers, .discSearchResults]
  private let defaults: UserDefaults
  let directory: URL

  #if TESTING
    // 测试可同时使用多个独立偏好库，同一个库的播放器和重启后的管理器共用目录。
    private static let testDirectories = NSMapTable<UserDefaults, NSURL>(
      keyOptions: [.weakMemory, .objectPointerPersonality], valueOptions: .strongMemory)
  #endif

  init(defaults: UserDefaults) {
    self.defaults = defaults
    #if TESTING
      if defaults !== UserDefaults.standard {
        if let url = Self.testDirectories.object(forKey: defaults) {
          directory = url as URL
        } else {
          directory = URL.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
          Self.testDirectories.setObject(directory as NSURL, forKey: defaults)
        }
        return
      }
    #endif
    directory = URL.cachesDirectory.appendingPathComponent("PlaybackMemory", isDirectory: true)
  }

  private func folder(for profile: String) -> URL {
    let digest = SHA256.hash(data: Data(profile.utf8)).map { String(format: "%02x", $0) }.joined()
    return directory.appendingPathComponent(digest, isDirectory: true)
  }

  func file(_ kind: AccountPreferenceID, profile: String) -> URL {
    folder(for: profile).appendingPathComponent(kind.rawValue + ".mpm")
  }

  #if TESTING
    // 各测试的临时登录常用同一个服务器和用户 ID，各自的管理器不共享标准偏好下的测试数据。
    private let fixture = UUID().uuidString
  #endif

  private func cacheFolder(profile: String) -> URL {
    var root = folder(for: profile)
    #if TESTING
      if defaults === UserDefaults.standard { root.appendPathComponent(fixture, isDirectory: true) }
    #endif
    return root
  }

  func favoriteMappings(profile: String, key: String) -> URL {
    cacheFolder(profile: profile).appendingPathComponent("FavoriteMappings.v1.\(key).json")
  }

  func transferRecords(profile: String, key: String) -> TransferRecordFiles {
    let folder = cacheFolder(profile: profile).appendingPathComponent("TransferRecords", isDirectory: true)
    return TransferRecordFiles(url: folder.appendingPathComponent(key + ".json"))
  }

  private func remove(_ url: URL) throws {
    do { try FileManager.default.removeItem(at: url) }
    catch CocoaError.fileNoSuchFile {}
  }

  func clear(profile: String) throws {
    for kind in Self.fileKinds {
      try clearFile(file(kind, profile: profile), key: kind.storageKey(profileKey: profile), clearHistory: true)
    }
    TransferRecordFiles.finishWrites()
    FavoriteMappingStore.finishWrites()
    try remove(folder(for: profile))
  }

  /// 只在确认文件不存在时记下发现日期。读取受限或旧值还在时，不能断定记忆丢失。
  private func checkForLoss(at url: URL, key: String) {
    guard defaults.bool(forKey: "saved." + key), defaults.object(forKey: key) == nil else { return }
    do {
      _ = try FileManager.default.attributesOfItem(atPath: url.path)
    } catch CocoaError.fileReadNoSuchFile {
      let detected = Date()
      defaults.set(detected, forKey: "missing." + key)
      guard defaults.object(forKey: "missing." + key) as? Date == detected else { return }
      defaults.removeObject(forKey: "saved." + key)
    } catch {}
  }

  func lossDates(profile: String) -> [AccountPreferenceID: Date] {
    var dates: [AccountPreferenceID: Date] = [:]
    for kind in Self.kinds {
      let key = kind.storageKey(profileKey: profile)
      checkForLoss(at: file(kind, profile: profile), key: key)
      dates[kind] = defaults.object(forKey: "missing." + key) as? Date
    }
    return dates
  }

  private func clearFile(_ url: URL, key: String, clearHistory: Bool) throws {
    try removeDefault(key)
    // 删除前先撤销文件存在标记，失败时恢复它。删除单条记忆不清除之前的丢失日期。
    let marker = "saved." + key
    let expected = defaults.bool(forKey: marker)
    if expected { try removeDefault(marker) }
    do {
      try remove(url)
    } catch {
      if expected { defaults.set(true, forKey: marker) }
      throw error
    }
    if clearHistory { try removeDefault("missing." + key) }
  }

  /// 旧版淘汰最后一条记录后可能留下空数组，或两类选版记录都为空的对象。
  private func isEmptyLegacyMemory(_ json: Data) -> Bool {
    guard let value = try? JSONSerialization.jsonObject(with: json) else { return false }
    if let entries = value as? [Any] { return entries.isEmpty }
    guard let versions = value as? [String: [Any]], versions.count == 2 else { return false }
    return versions["items"]?.isEmpty == true && versions["series"]?.isEmpty == true
  }

  /// 旧版可能留有不再登录的账号。只搬运字节，不合并作品或改变淘汰顺序。
  func migrateLegacy() {
    let keys = defaults.dictionaryRepresentation().keys
    for kind in Self.legacyKinds + Self.discKinds + Self.preferredFileKinds {
      let prefix = kind.storageKey(profileKey: "")
      for key in keys where key.hasPrefix(prefix) && key != prefix {
        guard let legacy = defaults.data(forKey: key) else { continue }
        let profile = String(key.dropFirst(prefix.count))
        do {
          let url = file(kind, profile: profile)
          if Self.discKinds.contains(kind) {
            try write(legacy, to: url, legacyKey: key, trackLoss: false)
            continue
          }
          if let json = PlaybackMemoryCodec.json(from: legacy), isEmptyLegacyMemory(json) {
            try clearFile(url, key: key, clearHistory: false)
            continue
          }
          // 首选文件和上面的续播位置、选盘一直使用未压缩的 JSON，保留原编码及账号分区。
          if Self.preferredFileKinds.contains(kind) {
            try write(legacy, to: url, legacyKey: key, trackLoss: true)
            continue
          }
          let packed = legacy.starts(with: PlaybackMemoryCodec.header)
          let data = packed ? legacy : try PlaybackMemoryCodec.packed(legacy)
          guard packed || PlaybackMemoryCodec.json(from: data) == legacy else { throw CocoaError(.fileReadCorruptFile) }
          try write(data, to: url, legacyKey: key, trackLoss: true)
        } catch {
          Logger.warning("[Playback] 播放记忆迁移未完成，保留旧值供下次启动重试")
        }
      }
    }
  }

  /// 只有文件缺失才允许从空记录开始写。暂时不可读时保留原文件，等下次操作再读。
  func read(_ kind: AccountPreferenceID, profile: String) throws -> Data? {
    if let legacy = defaults.data(forKey: kind.storageKey(profileKey: profile)) { return legacy }
    do {
      return try Data(contentsOf: file(kind, profile: profile))
    } catch CocoaError.fileReadNoSuchFile {
      return nil
    } catch {
      Logger.warning("账号偏好文件暂时无法读取，保留原文件")
      throw error
    }
  }

  private func write(_ data: Data, to url: URL, legacyKey: String, trackLoss: Bool) throws {
    // 用户可能在打开播放设置之前就重新选过音轨或版本。
    if trackLoss { checkForLoss(at: url, key: legacyKey) }
    try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try data.write(to: url, options: .atomic)
    if defaults.object(forKey: legacyKey) != nil {
      // 删除旧值前先读回验证。中途退出时，偏好库里的原件仍然优先。
      guard try Data(contentsOf: url) == data else { throw CocoaError(.fileWriteUnknown) }
      try removeDefault(legacyKey)
    }
    if trackLoss && !defaults.bool(forKey: "saved." + legacyKey) { defaults.set(true, forKey: "saved." + legacyKey) }
  }

  private func removeDefault(_ key: String) throws {
    defaults.removeObject(forKey: key)
    guard defaults.object(forKey: key) == nil else { throw CocoaError(.fileWriteUnknown) }
  }

  func save(
    _ data: Data?, for kind: AccountPreferenceID, profile: String, clearLossHistory: Bool = false
  ) -> Bool {
    let url = file(kind, profile: profile)
    let key = kind.storageKey(profileKey: profile)
    do {
      if let data {
        try write(data, to: url, legacyKey: key, trackLoss: Self.kinds.contains(kind))
      } else {
        try clearFile(url, key: key, clearHistory: clearLossHistory)
      }
      return true
    } catch {
      Logger.warning("无法更新账号偏好文件")
      return false
    }
  }
}
