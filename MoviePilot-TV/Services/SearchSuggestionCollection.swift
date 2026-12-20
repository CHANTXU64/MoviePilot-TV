import Foundation

extension MediaInfo {
  var suggestionName: SuggestionName? {
    if let share = subscribeShare { return SuggestionName(share.name) }
    return SuggestionName(cleanedTitle, aliases: [cleanedOriginalTitle, cleanedOriginalName] + (cleanedNames ?? []))
  }
}

extension Person {
  var suggestionName: SuggestionName? {
    SuggestionName(name, aliases: [original_name, latin_name] + (also_known_as ?? []), person: true)
  }
}

extension AccountDataScope {
  func collectSearchNames(_ names: [String], tier: SuggestionTier = .discovery) {
    collectSuggestions(names.compactMap { SuggestionName($0) }, tier: tier)
  }

  func collectSearchMedia(_ media: [MediaInfo], tier: SuggestionTier = .discovery) {
    collectSuggestions(media.compactMap(\.suggestionName), tier: tier)
  }

  func relatedMediaCollector() -> @MainActor ([MediaInfo]) -> Void {
    let line = RelatedSuggestions(scope: self, people: false)
    return { items in
      line.collect(items) { ($0.suggestionName, $0.source, $0.popularity) }
    }
  }
}

/// 一行共用一份额度，分页不重置。职员与演员也可共享同一份额度。
@MainActor
final class RelatedSuggestions {
  private let scope: AccountDataScope
  private let people: Bool
  private var popular: Int
  private var ordinary: Int
  private var seen = Set<String>()

  init(scope: AccountDataScope, people: Bool) {
    self.scope = scope
    self.people = people
    popular = people ? 6 : 5
    ordinary = people ? 2 : 3
  }

  func collectPersons(_ persons: [Person], source: String? = nil) {
    collect(persons) { ($0.suggestionName, $0.source ?? source, $0.popularity) }
  }

  func collect<Item>(_ items: [Item], values: (Item) -> (SuggestionName?, String?, Double?)) {
    guard popular + ordinary > 0 else { return }
    var ranked: [(name: SuggestionName, points: Int?)] = []
    for item in items {
      let (name, source, value) = values(item)
      guard let name, !seen.contains(name.name.lowercased()) else { continue }
      let scale = MediaPopularity.scale(source: source, person: people)
      ranked.append((name, MediaPopularity.points(value, scale: scale)))
    }
    // 可比较时从整批选择热门演员，客串不受演职员表位置影响。
    let hot = ranked.filter { row in
      row.points.map { MediaPopularity.isPopular($0, person: people) } ?? !people
    }.sorted { ($0.points ?? 0) > ($1.points ?? 0) }
    func take(_ candidates: [(name: SuggestionName, points: Int?)], limit: Int) -> [SuggestionName] {
      var names: [SuggestionName] = []
      for candidate in candidates {
        if names.count == limit { break }
        if seen.insert(candidate.name.name.lowercased()).inserted { names.append(candidate.name) }
      }
      return names
    }
    let first = take(hot, limit: popular)
    let rest = take(ranked, limit: ordinary)
    popular -= first.count
    ordinary -= rest.count
    scope.collectSuggestions(first, tier: .popular)
    scope.collectSuggestions(rest, tier: .related)
  }
}
