import Foundation

/// 前四级独立保存；本次搜索的候选只在展示时追加。
nonisolated enum SuggestionTier: Int, CaseIterable, Sendable {
  case personal = 1, discovery, popular, related

  var capacity: Int {
    switch self {
    case .personal: 2_000
    case .discovery: 4_000
    case .popular: 3_000
    case .related: 1_000
    }
  }
}

nonisolated struct SuggestionName: Codable, Sendable {
  let name: String
  private(set) var original: String?
  let person: Bool

  /// 主名不限语言。每条只取一个含汉字的不同别名，主名不可用时仍可用这个别名。
  init?(_ raw: String?, aliases: [String?] = [], person: Bool = false) {
    let title = Self.clean(raw)
    let alias = aliases.lazy.compactMap { $0 }.filter(Self.containsHan)
      .compactMap(Self.clean).first { $0 != title }
    guard let name = title ?? alias else { return nil }
    self.name = name
    self.original = title == nil ? nil : alias
    self.person = person
  }

  private static func containsHan(_ value: String) -> Bool {
    value.unicodeScalars.contains(where: \.properties.isUnifiedIdeograph)
  }

  /// 文件名和路径在收集时已过滤。读本地缓存只校验别名，避免对全库重跑正则。
  init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    name = try values.decode(String.self, forKey: .name)
    person = try values.decode(Bool.self, forKey: .person)
    let alias = try values.decodeIfPresent(String.self, forKey: .original)
    original = alias.flatMap { $0 != name && Self.containsHan($0) ? $0 : nil }
  }

  func fillingMissingAlias(from other: Self) -> Self? {
    guard original == nil, let alias = other.original else { return nil }
    var result = self
    result.original = alias
    return result
  }

  /// 各来源都可能带相机编号、路径或文件名。单独的年份、带斜线的片名仍然有效。
  private static let noise = try? NSRegularExpression(
    pattern: #"(?i)^(?:(?:mov|img|vid|dscf?|pxl|mvi|gopr|录制视频)[_ -]?\d{3,}(?:[_ -]\d+)*|\d{12,17})$|^(?:[a-z]:[\\/]|/|\\\\|https?://)|\.(?:mkv|mp4|avi|m4v|mov|wmv|flv|ts|m2ts|strm|iso|srt|ass|ssa|vtt|torrent)$"#
  )

  private static func clean(_ text: String?) -> String? {
    guard let name = text?.trimmingCharacters(in: .whitespacesAndNewlines),
      !name.isEmpty, name.utf8.count <= 512, !name.contains(where: \.isNewline),
      noise?.firstMatch(in: name, range: NSRange(name.startIndex..., in: name)) == nil
    else { return nil }
    return name
  }
}

/// 每档按收集顺序存放，新记录在末尾。更新时留空旧位置，定期压紧，满额后无需对全库排序。
nonisolated struct SearchSuggestionIndex: Sendable {
  struct Entry: Sendable {
    let value: SuggestionName
    let key: String
    let original: String?
    let letters: UInt64

    static func normalized(_ text: String) -> String {
      let lowered = text.lowercased().precomposedStringWithCanonicalMapping
      return text.utf8.elementsEqual(lowered.utf8) ? text : lowered
    }

    /// 为常见的整库未命中预筛字符。位冲突只会多检查一个名字，最终仍用字符串确认。
    static func mask(_ key: String) -> UInt64 {
      // 混入较高位，减少汉字与空格、数字等常见字符共用同一位的情况。
      key.unicodeScalars.reduce(0) { $0 | (1 &<< ($1.value ^ ($1.value >> 6))) }
    }

    init(_ value: SuggestionName) {
      self.value = value
      key = Self.normalized(value.name)
      original = value.original.map(Self.normalized)
      letters = Self.mask(key) | (original.map(Self.mask) ?? 0)
    }

    /// 本地和本轮最佳结果采用相同的主名、别名匹配顺序。
    func match(_ term: String, allowContains: Bool = true) -> (text: String, key: String, prefix: Bool)? {
      guard key != term, original != term else { return nil }
      if key.hasPrefix(term) { return (value.name, key, true) }
      if let original, let display = value.original, original.hasPrefix(term) {
        return (display, original, true)
      }
      guard allowContains else { return nil }
      if key.contains(term) { return (value.name, key, false) }
      if let original, let display = value.original, original.contains(term) {
        return (display, original, false)
      }
      return nil
    }

    var id: String { value.person ? "\u{0}" + key : key }
  }

  private struct Bucket: Sendable {
    var rows: [Entry?] = []
    var positions: [String: Int] = [:]
    var first = 0

    mutating func remove(_ key: String) {
      if let index = positions.removeValue(forKey: key) { rows[index] = nil }
    }

    mutating func append(_ entry: Entry, capacity: Int) {
      positions[entry.id] = rows.count
      rows.append(entry)
      while positions.count > capacity {
        if let old = rows[first] { remove(old.id) }
        first += 1
      }
      if rows.count > capacity + 512 {
        rows = rows.filter { $0 != nil }
        for (i, row) in rows.enumerated() {
          if let row { positions[row.id] = i }
        }
        first = 0
      }
    }
  }

  private var buckets = SuggestionTier.allCases.map { _ in Bucket() }
  var count: Int { buckets.reduce(0) { $0 + $1.positions.count } }

  private func location(of id: String) -> (tier: Int, index: Int, value: SuggestionName)? {
    for tier in buckets.indices {
      if let index = buckets[tier].positions[id], let entry = buckets[tier].rows[index] {
        return (tier, index, entry.value)
      }
    }
    return nil
  }

  /// 轮询返回的名字已按相同顺序排在档首时，跳过整批更新。只检查本批涉及的位置和其间的空位。
  private func alreadyAtFront(_ names: [SuggestionName], target: Int) -> Bool {
    let rows = buckets[target].rows
    var end = rows.endIndex
    for name in names {
      guard let old = location(of: Entry(name).id), old.tier <= target else { return false }
      if old.tier < target {
        if old.value.fillingMissingAlias(from: name) != nil { return false }
        continue
      }
      if let alias = name.original, alias != old.value.original { return false }
      // 同名可能出现在多台服务器，批内第一次出现的位置和拼写优先。
      if old.index >= end { continue }
      guard name.name == old.value.name,
        rows[(old.index + 1)..<end].allSatisfy({ $0 == nil }) else { return false }
      end = old.index
    }
    return true
  }

  /// 批内越靠前优先级越高。弱来源不能改写高等级的访问顺序。
  @discardableResult
  mutating func add(_ names: [SuggestionName], tier: SuggestionTier) -> Bool {
    var changed = false
    let target = tier.rawValue - 1
    guard !alreadyAtFront(names, target: target) else { return false }
    for name in names.reversed() {
      var entry = Entry(name)
      let id = entry.id
      if let old = location(of: id) {
        if old.tier < target {
          // 低等级来源只能原位补缺，不能把高等级的名字挪到队首。
          if let merged = old.value.fillingMissingAlias(from: name) {
            buckets[old.tier].rows[old.index] = Entry(merged)
            changed = true
          }
          continue
        }
        if let merged = name.fillingMissingAlias(from: old.value) { entry = Entry(merged) }
        buckets[old.tier].remove(id)
      }
      buckets[target].append(entry, capacity: tier.capacity)
      changed = true
    }
    return changed
  }

  var snapshot: SearchSuggestionSnapshot {
    SearchSuggestionSnapshot(rows: buckets.map(\.rows))
  }

  mutating func merge(_ newer: SearchSuggestionSnapshot) {
    for (tier, batch) in zip(SuggestionTier.allCases, newer.rows) {
      add(batch.reversed().compactMap { $0?.value }, tier: tier)
    }
  }
}

nonisolated struct SearchSuggestionSnapshot: Sendable {
  static let limit = 10
  let rows: [[SearchSuggestionIndex.Entry?]]

  @concurrent
  func lookup(_ query: String, people: Bool, history: [String]) async -> [String] {
    matches(query, people: people, history: history)
  }

  func matches(_ query: String, people: Bool = true, history: [String] = [], limit: Int = Self.limit) -> [String] {
    let term = SearchSuggestionIndex.Entry.normalized(query.trimmingCharacters(in: .whitespacesAndNewlines))
    let required = SearchSuggestionIndex.Entry.mask(term)
    guard !term.isEmpty, limit > 0 else { return [] }
    let length = term.count
    var prefixes: [String] = []
    var contains: [String] = []
    var prefixKeys = Set<String>()
    var containsKeys = Set<String>()

    func consider(_ item: SearchSuggestionIndex.Entry) {
      guard people || !item.value.person,
        let match = item.match(term, allowContains: contains.count < limit) else { return }
      if match.prefix {
        if prefixKeys.insert(match.key).inserted { prefixes.append(match.text) }
      } else if containsKeys.insert(match.key).inserted {
        contains.append(match.text)
      }
    }

    for text in history {
      guard let name = SuggestionName(text) else { continue }
      consider(.init(name))
      if prefixes.count == limit { return prefixes }
    }
    for (tier, batch) in zip(SuggestionTier.allCases, rows) {
      if tier == .related && length == 1 { break }
      let shortRelated = tier == .related && length == 2
      let priorPrefixes = prefixes.count
      let priorContains = contains.count
      for i in batch.indices.reversed() {
        if i % 256 == 0 && Task.isCancelled { return [] }
        guard let item = batch[i], item.letters & required == required else { continue }
        consider(item)
        if prefixes.count == limit { return prefixes }
        if shortRelated && prefixes.count - priorPrefixes == 2 { break }
      }
      if shortRelated {
        // 两个名额先给前缀，较早遇到的包含命中只填剩余位置。
        let keep = priorContains + 2 - (prefixes.count - priorPrefixes)
        if contains.count > keep { contains.removeLast(contains.count - keep) }
      }
    }
    return Array((prefixes + contains).prefix(limit))
  }
}
