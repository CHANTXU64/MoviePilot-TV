import Combine
import Foundation

/// 搜索页的「最近搜索」：只存搜索词，不存类型，三种搜索共用一份。
///
/// 资源与字幕在按下搜索时记录；聚合搜索边打边搜，等焦点移进对上的结果才记，避免记下打了一半的词。
/// 按 AccountIdentity.key 分区；不认领仅按地址和用户编号保存的旧记录。
@MainActor
final class SearchHistoryStore: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 只保留最近 5 条。
  static let maximumCount = 5

  static let defaultsKey = "MP_SEARCH_RECENT_TERMS"

  @Published private(set) var termsByAccount: [String: [String]]

  private let defaults: UserDefaults

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    self.termsByAccount = Self.load(defaults: defaults)
  }

  func terms(for accountKey: String?) -> [String] {
    guard let accountKey else { return [] }
    return termsByAccount[accountKey] ?? []
  }

  /// 记录一次提交。重复的词移到最前，不再多存一条；只比较规范化后的值，显示保留最新写法。
  func record(_ term: String, accountKey: String?) {
    let normalized = term.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !normalized.isEmpty, let accountKey else { return }
    var terms = termsByAccount[accountKey] ?? []
    terms.removeAll { $0.compare(normalized, options: .caseInsensitive) == .orderedSame }
    terms.insert(normalized, at: 0)
    if terms.count > Self.maximumCount {
      terms = Array(terms.prefix(Self.maximumCount))
    }
    termsByAccount[accountKey] = terms
    persist()
  }

  func clear(accountKey: String?) {
    guard let accountKey, termsByAccount[accountKey] != nil else { return }
    termsByAccount[accountKey] = nil
    persist()
  }

  private func persist() {
    defaults.set(termsByAccount, forKey: Self.defaultsKey)
  }

  private static func load(defaults: UserDefaults) -> [String: [String]] {
    guard let stored = defaults.dictionary(forKey: defaultsKey) else { return [:] }
    return stored.compactMapValues { value in
      guard let terms = value as? [String], !terms.isEmpty else { return nil }
      return terms
    }
  }
}
