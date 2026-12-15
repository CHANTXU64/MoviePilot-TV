import Combine
import Foundation

/// 搜索页的「最近搜索」：只存搜索词，不存类型，三种搜索共用一份。
///
/// 资源与字幕在按下搜索时记录；聚合搜索边打边搜，等焦点移进对上的结果才记，避免记下打了一半的词。
/// 按 `profileKey` 分开存，`profileKey` 为 nil（还没拿到用户信息）时不记录也不显示。
@MainActor
final class SearchHistoryStore: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  static let shared = SearchHistoryStore()

  /// 只保留最近 5 条。
  static let maximumCount = 5

  static let defaultsKey = "MP_SEARCH_RECENT_TERMS"

  @Published private(set) var termsByProfile: [String: [String]]

  private let defaults: UserDefaults

  init(defaults: UserDefaults = .standard) {
    self.defaults = defaults
    self.termsByProfile = Self.load(defaults: defaults)
  }

  func terms(for profileKey: String?) -> [String] {
    guard let profileKey else { return [] }
    return termsByProfile[profileKey] ?? []
  }

  /// 记录一次提交。重复的词移到最前，不再多存一条；只比较规范化后的值，显示保留最新写法。
  func record(_ term: String, profileKey: String?) {
    let normalized = term.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !normalized.isEmpty, let profileKey else { return }
    var terms = termsByProfile[profileKey] ?? []
    terms.removeAll { $0.compare(normalized, options: .caseInsensitive) == .orderedSame }
    terms.insert(normalized, at: 0)
    if terms.count > Self.maximumCount {
      terms = Array(terms.prefix(Self.maximumCount))
    }
    termsByProfile[profileKey] = terms
    persist()
  }

  func clear(profileKey: String?) {
    guard let profileKey, termsByProfile[profileKey] != nil else { return }
    termsByProfile[profileKey] = nil
    persist()
  }

  private func persist() {
    defaults.set(termsByProfile, forKey: Self.defaultsKey)
  }

  private static func load(defaults: UserDefaults) -> [String: [String]] {
    guard let stored = defaults.dictionary(forKey: defaultsKey) else { return [:] }
    return stored.compactMapValues { value in
      guard let terms = value as? [String], !terms.isEmpty else { return nil }
      return terms
    }
  }
}
