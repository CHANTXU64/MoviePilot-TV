import Foundation

extension MediaInfo {
  nonisolated var suggestionName: SuggestionName? {
    if let share = subscribeShare { return SuggestionName(share.name) }
    return SuggestionName(cleanedTitle, aliases: [cleanedOriginalTitle, cleanedOriginalName] + (cleanedNames ?? []))
  }
}

extension Person {
  nonisolated var suggestionName: SuggestionName? {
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

  func postponeSuggestionFlush() {
    store.searchSuggestions.postponeFlush(accountKey: searchAccount?.key)
  }

  func beginDetailSuggestionBatch() -> (@MainActor () -> Void)? {
    store.searchSuggestions.beginDetailLoad(accountKey: searchAccount?.key)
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
  nonisolated deinit {}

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

  func collectPersons(_ persons: [Person], actors: [Person] = [], source: String? = nil) {
    collect(persons, additional: actors) { ($0.suggestionName, $0.source ?? source, $0.popularity) }
  }

  func collect<Item: Sendable>(
    _ items: [Item], additional: [Item] = [],
    values: @escaping @Sendable (Item) -> (SuggestionName?, String?, Double?)
  ) {
    guard !items.isEmpty || !additional.isEmpty, popular + ordinary > 0,
      let account = scope.suggestionCollectionAccount else { return }
    scope.store.searchSuggestions.collectRelated(accountKey: account.key) { [self] in
      guard popular + ordinary > 0, scope.suggestionCollectionAccount == account else { return }
      let result = await Self.select(
        items, additional: additional, values: values, people: people,
        popular: popular, ordinary: ordinary, seen: seen)
      guard !Task.isCancelled, scope.suggestionCollectionAccount == account else { return }
      popular -= result.hot.count
      ordinary -= result.rest.count
      seen.formUnion((result.hot + result.rest).map { $0.name.lowercased() })
      scope.collectSuggestions(result.hot, tier: .popular)
      scope.collectSuggestions(result.rest, tier: .related)
    }
  }

  @concurrent
  private static func select<Item: Sendable>(
    _ items: [Item], additional: [Item],
    values: @Sendable (Item) -> (SuggestionName?, String?, Double?),
    people: Bool, popular: Int, ordinary: Int, seen: Set<String>
  ) async -> (hot: [SuggestionName], rest: [SuggestionName]) {
    var seen = seen
    var ranked: [(name: SuggestionName, points: Int?)] = []
    for item in [items, additional].joined() {
      if Task.isCancelled { return ([], []) }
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
    return (first, rest)
  }
}
