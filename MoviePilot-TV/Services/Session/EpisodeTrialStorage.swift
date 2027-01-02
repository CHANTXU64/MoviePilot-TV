import Foundation

/// 迁移只复制本机状态。日志固定目标和待写入的差异，写完每项并读回后才移除源数据。
@MainActor
enum EpisodeTrialStorage {
  enum Slot: String, CaseIterable {
    case credentials = ".credentials"
    case downloads = ".downloads"
    case rule = ".rule"
    case endings = ".endings"
    case reminders = ".reminders"
    // 仅用于识别旧分区和完成未结束的迁移，检测结果不落盘。
    case legacyStreaming = ".streaming"
    // 迁移按「最后两个是标记」读取，新增的数据项要放在它们前面。
    case filterGroupSeen = ".filterGroupSeen"
    case filterGroupDeletedNotified = ".filterGroupDeletedNotified"
  }

  static let suffixes = Slot.allCases.map(\.rawValue)
  static let legacyPrefix = "episodeTrial.v2."

  static func key(for account: AccountIdentity, slot: Slot) -> String {
    account.trialKey + slot.rawValue
  }

  static func hasOutgoingJournal(for account: AccountIdentity, defaults: UserDefaults) -> Bool {
    defaults.object(forKey: account.trialKey + ".outgoing") != nil
  }

  /// 返回所有明确固定指向目标分区的未完成迁入日志来源，按先旧版、后不支持分区的顺序排列。
  static func incomingJournalSources(for account: AccountIdentity, defaults: UserDefaults) -> [String] {
    let target = account.trialKey
    return sources(for: account).filter { source in
      guard let data = defaults.data(forKey: source + ".outgoing"),
        let journal = try? JSONDecoder().decode(Journal.self, from: data)
      else { return false }
      return journal.destination == target
    }
  }

  /// 检查是否存在明确固定指向目标分区的未完成迁入日志，避免在迁移中断后打开半迁移分区。
  static func incomingJournalSource(for account: AccountIdentity, defaults: UserDefaults) -> String? {
    incomingJournalSources(for: account, defaults: defaults).first
  }

  private struct Journal: Codable {
    let destination: String
    let original: [String: Data]
    let result: [String: Data]
    let flags: [String: Bool]
    /// 旧日志没有记录哪些标记是本次新增的，清理时保留这些不确定的标记。
    let newFlags: Set<String>?
    /// 清来源前先记录方向，重启后只能继续回滚。旧日志仍按正常迁移处理。
    var rollingBack: Bool?

    func save(to key: String, defaults: UserDefaults) throws {
      let data = try JSONEncoder().encode(self)
      defaults.set(data, forKey: key)
      guard defaults.data(forKey: key) == data else { throw EpisodeTrialRecordsUnavailable() }
    }
  }

  static func hasData(for account: AccountIdentity, defaults: UserDefaults) -> Bool {
    hasData(in: account.trialKey, defaults: defaults)
  }

  static func hasData(in partition: String, defaults: UserDefaults) -> Bool {
    suffixes.contains { defaults.object(forKey: partition + $0) != nil }
      || defaults.object(forKey: partition + ".outgoing") != nil
  }

  private static func sources(for account: AccountIdentity) -> [String] {
    let fallback = AccountIdentity(profileKey: account.profileKey, owner: .unsupported)
    return ["episodeTrial.v2." + account.profileKey, fallback.trialKey].filter { $0 != account.trialKey }
  }

  private static func remove(_ key: String, defaults: UserDefaults) throws {
    defaults.removeObject(forKey: key)
    guard defaults.object(forKey: key) == nil else { throw EpisodeTrialRecordsUnavailable() }
  }

  private static func removePartition(_ key: String, defaults: UserDefaults) throws {
    for suffix in suffixes { try remove(key + suffix, defaults: defaults) }
    try remove(key + ".outgoing", defaults: defaults)
  }

  /// 从“不支持”分区迁出时可能只写完一部分。目标已有新进度时不再回滚该项。
  private static func undoOutgoingCopy(from account: AccountIdentity, defaults: UserDefaults) throws -> String? {
    let key = account.trialKey + ".outgoing"
    guard account.owner == .unsupported, let saved = defaults.object(forKey: key) else { return nil }
    guard let data = saved as? Data else { throw EpisodeTrialRecordsUnavailable() }
    var journal = try JSONDecoder().decode(Journal.self, from: data)
    guard let owner = journal.destination.split(separator: ":").last.map(String.init),
      AccountOwner.isValid(owner),
      AccountIdentity(profileKey: account.profileKey, owner: .verified(owner)).trialKey == journal.destination
    else { throw EpisodeTrialRecordsUnavailable() }
    if journal.rollingBack != true {
      journal.rollingBack = true
      try journal.save(to: key, defaults: defaults)
    }
    try restoreOriginals(journal, defaults: defaults)
    return journal.destination
  }

  private static func restoreOriginals(_ journal: Journal, defaults: UserDefaults) throws {
    for suffix in suffixes {
      let key = journal.destination + suffix
      if let copied = journal.result[suffix], defaults.data(forKey: key) == copied {
        if let original = journal.original[suffix] {
          defaults.set(original, forKey: key)
          guard defaults.data(forKey: key) == original else { throw EpisodeTrialRecordsUnavailable() }
        } else {
          try remove(key, defaults: defaults)
        }
      } else if journal.newFlags?.contains(suffix) == true, let value = journal.flags[suffix],
        defaults.object(forKey: key) as? Bool == value {
        try remove(key, defaults: defaults)
      }
    }
  }

  /// 回滚本分区未完成的迁出，删除本分区和有日志或登录记录证明迁往它的来源。
  /// 未绑定的旧版数据无法确认归属，保留原值。同步撤销相关迁移绑定，返回需要重载试看的分区键。
  /// 回滚读回失败时保留日志和绑定，调用方不能开启尚未恢复的目标分区。
  static func clear(
    _ account: AccountIdentity, ownership: inout AccountOwnership, defaults: UserDefaults
  ) throws -> Set<String> {
    let target = account.trialKey
    var affected: Set<String> = [target]
    if let destination = try undoOutgoingCopy(from: account, defaults: defaults) {
      affected.insert(destination)
    }
    for source in sources(for: account) {
      if let stored = defaults.object(forKey: source + ".outgoing") {
        // 即使已经切换会话，也只认日志固定的目标。无法确认时保留来源。
        guard let data = stored as? Data,
          let journal = try? JSONDecoder().decode(Journal.self, from: data),
          journal.destination == target else { continue }
      } else {
        // 首次写日志就中断时，从登录记录核对来源和目标。
        guard ownership.trialMigration == .init(source: source, destination: target) else { continue }
      }
      try removePartition(source, defaults: defaults)
      affected.insert(source)
      if ownership.migrationSource == source { ownership.migrationSource = nil }
    }
    try removePartition(target, defaults: defaults)
    if ownership.migrationSource == target { ownership.migrationSource = nil }
    if let migration = ownership.trialMigration, migration.source == target || migration.destination == target {
      affected.insert(migration.destination)
      ownership.trialMigration = nil
    }
    return affected
  }

  static func migrate(from source: String, to account: AccountIdentity, defaults: UserDefaults) -> Bool {
    let target = account.trialKey
    guard source != target else { return true }
    let fallback = AccountIdentity(profileKey: account.profileKey, owner: .unsupported)
    guard sources(for: account).contains(source) else { return false }
    let key = source + ".outgoing"
    let journal: Journal
    do {
      if let saved = defaults.data(forKey: key) {
        journal = try JSONDecoder().decode(Journal.self, from: saved)
        guard journal.destination == target else { return false }
        if journal.rollingBack == true {
          guard source == fallback.trialKey else { return false }
          try restoreOriginals(journal, defaults: defaults)
          try removePartition(source, defaults: defaults)
          return true
        }
      } else {
        guard suffixes.contains(where: { defaults.object(forKey: source + $0) != nil }) else { return true }
        func data(at prefix: String) -> [String: Data] {
          Dictionary(uniqueKeysWithValues: suffixes.compactMap { suffix in
            defaults.data(forKey: prefix + suffix).map { (suffix, $0) }
          })
        }
        let original = data(at: target)
        let result = try EpisodeTrialService.mergeForMigration(
          source: data(at: source), target: original, returningFromUnsupported: source == fallback.trialKey)
        let flags = Dictionary(uniqueKeysWithValues: suffixes.suffix(2).compactMap { suffix in
          (defaults.object(forKey: source + suffix) as? Bool).map { (suffix, $0) }
        })
        let newFlags = Set(flags.keys.filter { defaults.object(forKey: target + $0) == nil })
        journal = Journal(destination: target, original: original, result: result, flags: flags, newFlags: newFlags)
        try journal.save(to: key, defaults: defaults)
      }
      for (suffix, data) in journal.result {
        let current = defaults.data(forKey: target + suffix)
        guard current == journal.original[suffix] else { continue }
        defaults.set(data, forKey: target + suffix)
        guard defaults.data(forKey: target + suffix) == data else { return false }
      }
      for (suffix, flag) in journal.flags where defaults.object(forKey: target + suffix) == nil {
        defaults.set(flag, forKey: target + suffix)
        guard defaults.object(forKey: target + suffix) as? Bool == flag else { return false }
      }
      try removePartition(source, defaults: defaults)
      return true
    } catch {
      Logger.warning("[试看] 暂时无法迁移本机记录，保留原分区")
      return false
    }
  }
}
