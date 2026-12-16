import Foundation

/// 迁移只复制本机状态。日志固定目标和待写入的差异，写完每项并读回后才移除源数据。
@MainActor
enum EpisodeTrialStorage {
  static let suffixes = [
    ".credentials", ".downloads", ".rule", ".endings", ".filterGroupSeen", ".filterGroupDeletedNotified"
  ]

  private struct Journal: Codable {
    let destination: String
    let original: [String: Data]
    let result: [String: Data]
    let flags: [String: Bool]
  }

  static func hasData(for account: AccountIdentity, defaults: UserDefaults) -> Bool {
    suffixes.contains { defaults.object(forKey: account.trialKey + $0) != nil }
      || defaults.object(forKey: account.trialKey + ".outgoing") != nil
  }

  static func clear(_ account: AccountIdentity, defaults: UserDefaults) {
    for suffix in suffixes { defaults.removeObject(forKey: account.trialKey + suffix) }
  }

  static func migrate(from source: String, to account: AccountIdentity, defaults: UserDefaults) -> Bool {
    let target = account.trialKey
    guard source != target else { return true }
    let fallback = AccountIdentity(profileKey: account.profileKey, owner: .unsupported)
    guard source == "episodeTrial.v2." + account.profileKey || source == fallback.trialKey else { return false }
    let key = source + ".outgoing"
    let journal: Journal
    do {
      if let saved = defaults.data(forKey: key) {
        journal = try JSONDecoder().decode(Journal.self, from: saved)
        guard journal.destination == target else { return false }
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
        journal = Journal(destination: target, original: original, result: result, flags: flags)
        let encoded = try JSONEncoder().encode(journal)
        defaults.set(encoded, forKey: key)
        guard defaults.data(forKey: key) == encoded else { return false }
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
      for suffix in suffixes { defaults.removeObject(forKey: source + suffix) }
      defaults.removeObject(forKey: key)
      return true
    } catch {
      Logger.warning("[试看] 暂时无法迁移本机记录，保留原分区")
      return false
    }
  }
}
