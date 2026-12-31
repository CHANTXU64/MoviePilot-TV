import Combine
import Foundation
import SwiftUI

enum SearchType: String, CaseIterable, Identifiable {
  case unified = "聚合搜索"
  case resource = "资源搜索"
  case subtitle = "字幕搜索"
  var id: String { self.rawValue }

  /// 搜索范围栏里的短标题；范围栏一行放不下完整名称。
  var scopeTitle: String {
    switch self {
    case .unified: "聚合搜索"
    case .resource: "资源"
    case .subtitle: "字幕"
    }
  }

  /// 系统搜索框的提示文字，随当前范围变化。
  var searchPrompt: String {
    switch self {
    case .unified: "电影、节目、演职人员"
    case .resource: "片名或关键词"
    case .subtitle: "片名或文件名"
    }
  }

  var submitTitle: String {
    switch self {
    case .unified: "搜索"
    case .resource: "搜索资源"
    case .subtitle: "搜索字幕"
    }
  }
}

nonisolated enum MetadataSearchKind: Sendable {
  case media
  case collection
  case person
}

/// 媒体数据源的规范标识。内置来源提供常量，插件来源由后端 `/media/source` 动态注册。
nonisolated struct MediaSearchSource: RawRepresentable, Identifiable, Hashable, Sendable {
  let rawValue: String

  /// 与后端来源标识规则一致：去空白后转小写，只接受字母开头的短标识。
  init?(rawValue: String) {
    let normalized = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    guard normalized.range(of: #"^[a-z][a-z0-9._-]{0,63}$"#, options: .regularExpression) != nil
    else { return nil }
    self.rawValue = normalized
  }

  private init(builtin rawValue: String) {
    self.rawValue = rawValue
  }

  static let themoviedb = Self(builtin: "themoviedb")
  static let douban = Self(builtin: "douban")
  static let bangumi = Self(builtin: "bangumi")
  static let anilist = Self(builtin: "anilist")
  static let imdb = Self(builtin: "imdb")
  static let tvdb = Self(builtin: "tvdb")

  /// 保留插件来源，排除仅用于音乐的内置来源。
  init?(videoSource value: String?) {
    guard let value else { return nil }
    self.init(rawValue: value)
    guard !["musicbrainz", "theaudiodb", "doubanmusic"].contains(rawValue) else { return nil }
  }

  /// 来源目录不可用时沿用的影视来源。
  static let builtinMediaSources: [MediaSearchSource] = [.themoviedb, .douban, .bangumi, .anilist]

  var id: String { rawValue }

  var title: String {
    switch rawValue {
    case "themoviedb": "TMDB"
    case "douban": "豆瓣"
    case "bangumi": "Bangumi"
    case "anilist": "AniList"
    case "imdb": "IMDb"
    case "tvdb": "TVDB"
    default: rawValue
    }
  }

  /// 手动填写的媒体 ID 不符合 `isValidManualId` 时，各 Sheet 统一显示的提示。
  static let invalidManualIdMessage = "媒体 ID 格式无效。"

  /// 与 Web `isValidMediaSourceId` 一致：空值表示未填写；IMDb 有固定格式，其余来源只排除 "0"。
  func isValidManualId(_ value: String?) -> Bool {
    let normalized = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    guard !normalized.isEmpty else { return true }
    guard normalized != "0" else { return false }
    if self == .imdb {
      return normalized.range(of: #"^tt\d+$"#, options: [.regularExpression, .caseInsensitive]) != nil
    }
    return true
  }

  static func allowed(for kind: MetadataSearchKind) -> [MediaSearchSource] {
    switch kind {
    case .media: builtinMediaSources
    case .collection: [.themoviedb]
    case .person: [.themoviedb, .douban]
    }
  }
}

/// `/media/source` 返回的来源目录项。
nonisolated struct MediaSourceInfo: Decodable, Hashable, Sendable {
  let name: String?
  let media_source: String?
  let media_types: [String]?

  /// 声明了电影或电视剧能力的来源才进入影视来源选择。
  var supportsVideo: Bool {
    (media_types ?? []).contains {
      ["电影", "电视剧", "movie", "tv"].contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
    }
  }

  /// 按后端顺序保留合法、去重的影视来源；目录为空或不可用时由调用方回退内置来源。
  static func videoSources(from catalog: [MediaSourceInfo]) -> [MediaSourceOption] {
    var seen = Set<MediaSearchSource>()
    return catalog.compactMap { info in
      guard info.supportsVideo, let source = MediaSearchSource(videoSource: info.media_source),
        seen.insert(source).inserted else { return nil }
      return MediaSourceOption(source: source, title: MediaIdentifier.normalizedString(info.name) ?? source.title)
    }
  }
}

nonisolated struct MediaSourceOption: Identifiable, Hashable, Sendable {
  let source: MediaSearchSource
  let title: String
  var id: MediaSearchSource { source }

  static let builtinMedia = MediaSearchSource.builtinMediaSources.map {
    MediaSourceOption(source: $0, title: $0.title)
  }
}

enum BestResultItem: Identifiable, Hashable {
  case media(MediaInfo)
  case person(Person)

  var id: String {
    switch self {
    case .media(let m): return "media-\(m.id)"
    case .person(let p): return "person-\(p.id)"
    }
  }
}

/// 模糊匹配分值计算：用于给搜索结果进行初级排序
/// 原理：全匹配最高，前缀匹配次之，包含匹配再次，最后是按顺序出现的字符匹配。
/// 类别带宽互不重叠且长度罚分有上限，避免长标题的真实匹配被弱匹配挤出。
func fuzzyMatchScore(text: String?, query: String) -> Int {
  guard let t = text?.lowercased(), !query.isEmpty else { return -1 }
  let q = query.lowercased()

  if t == q { return 1000 }  // 完全相等
  if t.hasPrefix(q) { return 700 - min(t.count, 100) }  // 前缀匹配（标题越短权重越高，罚分封顶）
  if t.contains(q) { return 400 - min(t.count, 100) }  // 包含匹配

  // 字符顺序匹配（如搜索 "hml" 匹配 "Hamilton"），采用 fzf 风格加分
  return subsequenceMatchScore(text: t, query: q)
}

/// 顺序匹配打分：匹配字符越靠词首、越连续得分越高，间隔与长度惩罚有界。
/// 结果区间 [100, 299]，始终高于“不匹配(-1)”、低于“包含匹配”档。
private func subsequenceMatchScore(text: String, query: String) -> Int {
  var queryIndex = query.startIndex
  var previousMatchOffset: Int?
  var bonus = 0
  var gapPenalty = 0
  var offset = 0
  let chars = Array(text)

  for char in chars {
    if char == query[queryIndex] {
      // 词首加分：标题开头或前一个字符是分隔符/标点
      if offset == 0 || !chars[offset - 1].isLetterOrNumber {
        bonus += 24
      }
      if let previous = previousMatchOffset {
        let gap = offset - previous - 1
        if gap == 0 {
          bonus += 12  // 连续匹配
        } else {
          gapPenalty += min(gap * 3, 60)
        }
      }
      previousMatchOffset = offset
      queryIndex = query.index(after: queryIndex)
      if queryIndex == query.endIndex { break }
    }
    offset += 1
  }
  guard queryIndex == query.endIndex else { return -1 }
  return min(max(100 + bonus - gapPenalty - min(text.count, 99), 100), 299)
}

/// 最佳结果的名字匹配分。标点和空格不影响分档：「流浪地球」对「《流浪地球》」算完全一样，
/// 「哈利波特」对「哈利·波特与魔法石」算开头一样。
/// 搜索词连着出现的都在 300 分以上，中间隔了别的字的都在 300 分以下。
/// 跨标点拼接只从词首开始比。英文还不能拿前一个词加后一个词的开头凑出搜索词，
/// 例如 it 对 I, Tonya、them 对 The Matrix，除非搜索词自己也在那里断开（spider m 对 Spider-Man）。
func titleMatchScore(_ title: String, query: String) -> Int {
  let score = fuzzyMatchScore(text: title, query: query)
  guard score < 1000 else { return score }
  var key = "", queryBreaks = Set<Int>()
  for word in query.lowercased().split(whereSeparator: { !$0.isLetterOrNumber }) {
    key += word
    queryBreaks.insert(key.count)
  }
  guard !key.isEmpty else { return score }
  let words = title.lowercased().split { !$0.isLetterOrNumber }
  func matches(from start: Int) -> Bool {
    guard words[start...].joined().hasPrefix(key) else { return false }
    var length = 0, isStitched = false
    for word in words[start...] {
      if length > 0, word.first?.isASCII == true, !queryBreaks.contains(length) { isStitched = true }
      length += word.count
      if length >= key.count { break }
    }
    return !isStitched || length == key.count
  }
  guard let start = words.indices.first(where: matches) else { return score }
  if start > 0 { return max(score, 400 - min(title.count, 100)) }
  return words.joined() == key ? 1000 : 700 - min(title.count, 100)
}

private extension Character {
  var isLetterOrNumber: Bool {
    isLetter || isNumber
  }
}

@MainActor
class SearchViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 搜索框文字。聚合搜索在文字变化后自动发起检索，资源与字幕只在提交时检索。
  @Published var query: String = "" {
    didSet {
      guard query != oldValue else { return }
      handleQueryChange()
    }
  }

  /// 当前选中的搜索类型。只切换显示，不发起搜索，也不取消其他类型正在进行的检索。
  @Published var searchType: SearchType = .unified {
    didSet {
      guard searchType != oldValue else { return }
      handleSearchTypeChange()
    }
  }

  /// 聚合搜索使用的媒体来源。页面不提供选择，始终跟随设置里的默认来源。
  @Published var mediaSearchSource: MediaSearchSource? {
    didSet {
      if oldValue != mediaSearchSource { resetSuggestions() }
    }
  }

  // MARK: - 聚合搜索状态

  /// 最近一次跑完（有结果或确认无结果）的聚合检索词，用来判断「结果是否还对得上搜索框」。
  /// 屏幕上显示的是哪一轮，另由 `displayedTarget` 决定。
  @Published private(set) var unifiedQuery: String = ""
  /// 一次聚合搜索的身份：搜索词 + 媒体来源。两者任一变化都算另一次搜索。
  struct UnifiedSearchTarget: Equatable {
    let query: String
    let source: MediaSearchSource?
  }

  /// 正在跑（或刚发起）的那一次检索。
  private var requestedTarget: UnifiedSearchTarget?
  /// 屏幕上可交互结果的检索身份。只保留旧卡片时为空。
  private var displayedTarget: UnifiedSearchTarget?
  /// 最近一次跑完（有结果，或确认没有结果）的检索，用来挡住同一个目标的重复请求。
  private var completedTarget: UnifiedSearchTarget?

  /// 搜索框此刻对应的检索身份。
  private var currentTarget: UnifiedSearchTarget {
    UnifiedSearchTarget(query: normalizedQuery, source: mediaSearchSource)
  }
  /// 还没换入显示的那一轮分页器：换词时要把它们的在途请求一起停掉。
  private var inFlightPaginators: UnifiedPaginators?
  private enum ShareOutcome {
    case finished, timedOut, cancelled, failed

    var message: String? {
      switch self {
      case .finished: nil
      case .timedOut: "订阅分享没有在时限内返回"
      case .cancelled: "订阅分享加载中断"
      case .failed: "订阅分享加载失败"
      }
    }
  }

  /// 失败时继续展示先前的卡片，另保留失败轮次的游标供按分类重试。
  private struct FailedSearch {
    let target: UnifiedSearchTarget
    let paginators: UnifiedPaginators
    let coreFailure: String?
    let shareOutcome: ShareOutcome
  }

  @Published private var failedSearch: FailedSearch?
  @Published private var interruptedTarget: UnifiedSearchTarget?

  /// 聚合搜索是否正在请求。
  @Published private(set) var isUnifiedSearching = false
  /// 聚合搜索是否已经拿到一次完整结果。
  @Published private(set) var unifiedHasSearched = false
  /// 聚合搜索的可见失败说明；网络失败时不再伪装成「没有结果」。
  var unifiedErrorMessage: String? {
    guard !isUnifiedSearching, failedSearch?.target == currentTarget else { return nil }
    return failedSearch?.coreFailure
  }

  /// API 中断时页面可能仍属于当前会话。保留重试入口，不把取消显示成网络错误。
  var unifiedRetryMessage: String? {
    if let error = unifiedErrorMessage { return error }
    guard interruptedTarget == currentTarget, !isUnifiedPending else { return nil }
    return "“\(currentTarget.query)”的搜索已中断"
  }

  /// 已安装的分享行还可能晚于核心分类完成。只为没有卡片的首屏提供独立重试，
  /// 下一页出错仍由该行自己的行尾按钮处理。
  var installedShareRetryMessage: String? {
    guard unifiedResultsMatchQuery, let share = subscriptionSharePaginator, !share.isRetired,
      share.items.isEmpty, !share.isLoading, !share.isFirstLoading, apiService.accessPolicy.canViewShares
    else { return nil }
    if share.hasError { return ShareOutcome.failed.message }
    if share.lastLoadWasCancelled { return ShareOutcome.cancelled.message }
    return share.hasMore ? "订阅分享尚未加载完成" : nil
  }

  var canRetryShare: Bool {
    if installedShareRetryMessage != nil { return true }
    guard let failedSearch, !isUnifiedSearching, failedSearch.target == currentTarget,
      apiService.accessPolicy.canViewShares else { return false }
    return failedSearch.coreFailure == nil && failedSearch.shareOutcome != .finished
  }

  // MARK: - Paginator 实例

  @Published private var installedPaginators: UnifiedPaginators?
  private var paginatorChanges: AnyCancellable?

  var moviePaginator: Paginator<MediaInfo>? { installedPaginators?.movie }
  var tvPaginator: Paginator<MediaInfo>? { installedPaginators?.tv }
  var collectionPaginator: Paginator<MediaInfo>? { installedPaginators?.collection }
  var personPaginator: Paginator<Person>? { installedPaginators?.person }
  var subscriptionSharePaginator: Paginator<MediaInfo>? { installedPaginators?.share }

  @Published private(set) var bestResults: [BestResultItem] = []

  /// 一次聚合检索用的分页器集合。构造时不改动正在显示的实例，
  /// 等结果可以发布了再整体换入，这样加载中不会先把上一轮清空。
  @MainActor
  private struct UnifiedPaginators {
    let fetcher: SharedMediaFetcher
    let movie: Paginator<MediaInfo>
    let tv: Paginator<MediaInfo>
    let collection: Paginator<MediaInfo>
    let person: Paginator<Person>
    let share: Paginator<MediaInfo>?

    var coreWasCancelled: Bool {
      movie.lastLoadWasCancelled || tv.lastLoadWasCancelled
        || collection.lastLoadWasCancelled || person.lastLoadWasCancelled
    }

    enum StopMode { case pause, retire }

    /// 暂离页面时保留游标。整组被撤下或替换后，已排队的焦点和重试回调也必须失效。
    func stop(_ mode: StopMode) {
      func stopRow<Item>(_ row: Paginator<Item>?) {
        switch mode {
        case .pause: row?.cancel()
        case .retire: row?.retire()
        }
      }
      fetcher.cancelInFlight()
      stopRow(movie)
      stopRow(tv)
      stopRow(collection)
      stopRow(person)
      stopRow(share)
    }

    var changes: Publishers.MergeMany<ObservableObjectPublisher> {
      Publishers.MergeMany([
        movie.objectWillChange, tv.objectWillChange, collection.objectWillChange,
        person.objectWillChange, share?.objectWillChange,
      ].compactMap { $0 })
    }
  }

  /// 搜索框下方最多显示 10 条补全候选；搜索框为空时不显示。
  @Published private(set) var suggestions: [String] = []

  /// 核心逻辑：从所有搜索结果中筛选出"最佳匹配"项
  /// 规则：结合标题模糊匹配分值和媒体流行度 (Popularity)
  private func calculateBestResults(
    media: [MediaInfo],
    collections: [MediaInfo],
    persons: [Person],
    shares: [MediaInfo]
  ) -> [BestResultItem] {
    guard !unifiedQuery.isEmpty else { return [] }

    // 尝试从搜索词中提取年份 (4位数字)，用于辅助匹配（如搜索 "流浪地球 2019"）。
    //
    // F-141：年份必须**跟前一个分隔符一起匹配**（空白或左括号），与后端
    // `StringUtils.get_keyword` 的 `[\s(]+(\d{4})[\s)]*` 同构。原先用裸 `(19|20)\d{2}`
    // 扫第一个四位串，`1917`、`2001: A Space Odyssey` 这类「数字片名」会被当成搜索年份：
    // 一是把 `1917 (2019)` 的年份认成 1917，使真正的 2019 版《1917》被判为年份不符而
    // 关掉回退、拿不到分；二是剥年份时只删数字、留下 `(2019)` 空壳当查询词。
    // 现在整段（含前导分隔符与尾随右括号）一起删，`1917 (2019)` 干净地还原成 `1917`。
    // 保留 `(19|20)` 前缀约束而不照搬后端的裸 `\d{4}`：年份只用于给候选补 `标题 + 年份`
    // 变体与放宽回退，把 `1234` 之类当成年份只会引入新的误判。
    let yearRegex = try? NSRegularExpression(pattern: "[\\s(]+((?:19|20)\\d{2})[\\s)]*")
    let nsQuery = unifiedQuery as NSString
    let yearMatch = yearRegex?.firstMatch(
      in: unifiedQuery, range: NSRange(location: 0, length: nsQuery.length))
    // 上式只有一个捕获组，匹配成功时 `range(at: 1)` 必然有效。
    let queryYear: String? = yearMatch.map { nsQuery.substring(with: $0.range(at: 1)) }

    // 当搜索词包含年份时，生成去掉年份的纯标题查询词
    // 用于双重匹配：既匹配完整搜索词，也匹配纯标题，取最高分
    // 这确保了即使结果缺少 year 字段（如合集），标题仍能获得合理匹配分
    //
    // F-141：剥完只剩空串时返回 nil（如查询词本就是 `(2019)`）。
    // 这一条**不改变可观测行为** —— 空串在 `fuzzyMatchScore` 里恒为 -1，
    // 进 `max` 会被原串分值盖掉。收在这里是为了让 `queryWithoutYear` 的含义
    // 是「可用的回退查询词」而不是「可能为空串」。
    let queryWithoutYear: String? = yearMatch.flatMap { match -> String? in
      let remainder = nsQuery.replacingCharacters(in: match.range, with: "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return remainder.isEmpty ? nil : remainder
    }

    // 计算候选标题集合的最佳匹配分值
    // allowYearFallback: 仅在年份匹配或无年份时，才允许使用无年份搜索词进行回退匹配
    // 避免年份不匹配的媒体项通过回退获得虚假高分
    let query = unifiedQuery
    let bestScore: (Set<String>, Bool) -> Int = { candidates, allowYearFallback in
      candidates.map { candidate in
        let s1 = titleMatchScore(candidate, query: query)
        guard allowYearFallback, let qNoYear = queryWithoutYear else { return s1 }
        return max(s1, titleMatchScore(candidate, query: qNoYear))
      }.max() ?? -1
    }

    // 库里已有的片在同一匹配档内提前，分量约等于 TMDB 热度 100 的热门片。
    // 片名里隔了字才对上的不加，免得不相干的入库影片挤到前面。
    func libraryBoost(_ media: MediaInfo, score: Int) -> Int {
      guard score >= 300, let status = MediaStatusQuery(media),
        apiService.cachedCardHit(for: status) != nil else { return 0 }
      return 100
    }

    var scoredItems: [(item: BestResultItem, score: Int, boost: Int, library: Int)] = []
    var sources = Set<String>()
    func popularityBoost(_ value: Double, source: String?, person: Bool = false) -> Int {
      guard let source = MediaIdentifier.normalizedString(source)?.lowercased() else { return 0 }
      sources.insert(source)
      return MediaPopularity.points(value, scale: MediaPopularity.scale(source: source, person: person)) ?? 0
    }

    // 1. 处理媒体搜索结果 (电影/电视剧)
    for mediaItem in media {
      let titles =
        ([mediaItem.title, mediaItem.original_title, mediaItem.original_name]
        + (mediaItem.names ?? []))
        .compactMap { $0 }
        .filter { !$0.isEmpty }

      var candidates = titles
      let yearMatches: Bool = {
        guard let qYear = queryYear else { return true }
        guard let mYear = mediaItem.year else { return true }
        return mYear.contains(qYear)
      }()
      if let qYear = queryYear, let mYear = mediaItem.year, mYear.contains(qYear) {
        let withYear = titles.map { "\($0) \(qYear)" }
        candidates.append(contentsOf: withYear)
      }

      let maxS = bestScore(Set(candidates), yearMatches)
      let pop = mediaItem.popularity ?? 0
      let hasNoPoster = mediaItem.poster_path == nil || mediaItem.poster_path?.isEmpty == true

      // 过滤匹配度极低且无海报的结果，减少噪音
      if !(hasNoPoster && maxS < 50 && pop < 1) {
        let boost = popularityBoost(pop, source: mediaItem.source)
        let library = libraryBoost(mediaItem, score: maxS)
        scoredItems.append((item: .media(mediaItem), score: maxS, boost: boost, library: library))
      }
    }

    // 2. 处理合集/系列结果
    for mediaItem in collections {
      let titles =
        ([mediaItem.cleanedTitle, mediaItem.cleanedOriginalTitle, mediaItem.cleanedOriginalName]
        + (mediaItem.cleanedNames ?? []))
        .compactMap { $0 }
        .filter { !$0.isEmpty }

      var candidates = titles
      let yearMatches: Bool = {
        guard let qYear = queryYear else { return true }
        guard let mYear = mediaItem.year else { return true }
        return mYear.contains(qYear)
      }()
      if let qYear = queryYear, let mYear = mediaItem.year, mYear.contains(qYear) {
        let withYear = titles.map { "\($0) \(qYear)" }
        candidates.append(contentsOf: withYear)
      }

      let maxS = bestScore(Set(candidates), yearMatches)
      let pop = mediaItem.popularity ?? 0
      let hasNoPoster = mediaItem.poster_path == nil || mediaItem.poster_path?.isEmpty == true

      if !(hasNoPoster && maxS < 50 && pop < 1) {
        let boost = popularityBoost(pop, source: mediaItem.source)
        scoredItems.append((item: .media(mediaItem), score: maxS, boost: boost, library: 0))
      }
    }

    // 3. 处理人物/演职员结果（人物无年份概念，始终允许回退）
    for personItem in persons {
      let candidates =
        ([personItem.name, personItem.latin_name, personItem.original_name]
        + (personItem.also_known_as ?? []))
        .compactMap { $0 }
        .filter { !$0.isEmpty }

      let maxS = bestScore(Set(candidates), true)
      let pop = personItem.popularity ?? 0
      // F-055：准入与实际渲染同源。原先读 TMDB 专属 `profile_path`，
      // 会把「有可渲染 avatar 但无 profile_path」的豆瓣等来源人物当成无图低质结果排除，
      // 而同一人仍会出现在下方人物行（卡片用 source-aware 判定能渲染出图）。
      let hasNoProfileImage = !personItem.hasUsableProfileImage(using: apiService)

      if !(hasNoProfileImage && maxS < 50 && pop < 1) {
        let boost = popularityBoost(pop, source: personItem.source, person: true)
        scoredItems.append((item: .person(personItem), score: maxS, boost: boost, library: 0))
      }
    }

    // 4. 处理订阅分享结果（分享无年份概念，始终允许回退）
    for shareItem in shares {
      // share_title 已经映射到 title, count 映射到 popularity
      // comment 和 user 已经组合在 overview 中，这里暂不参与评分
      let titles = [shareItem.title, shareItem.original_title].compactMap { $0 }.filter {
        !$0.isEmpty
      }
      let maxS = bestScore(Set(titles), true)
      let hasNoPoster = shareItem.poster_path == nil || shareItem.poster_path?.isEmpty == true

      // 分享结果通常比较优质，放宽准入
      if !(hasNoPoster && maxS < 0) {
        scoredItems.append((item: .media(shareItem), score: maxS, boost: 0, library: 0))
      }
    }

    // 热度仅在同一文本匹配档内加分。混合口径和同分保留上游顺序，分享复用数不参与比较。
    func band(_ score: Int) -> Int {
      switch score {
      case 1000...: 4
      case 600...: 3
      case 300...: 2
      case 0...: 1
      default: 0
      }
    }
    // 是否入库与来源无关，混合来源时照样参与比较。
    let comparable = sources.count <= 1
    scoredItems.sort {
      let lhs = band($0.score), rhs = band($1.score)
      if lhs != rhs { return lhs > rhs }
      let left = $0.score + $0.library, right = $1.score + $1.library
      if !comparable { return left > right }
      return left + $0.boost > right + $1.boost
    }

    // 根据 ID 去重后取前 12 个。影片超过 8 个时，从末尾让出位置给排在后面、但名字连着对得上的系列、人物和分享。
    var seenIds = Set<String>()
    let ranked = scoredItems.filter { seenIds.insert($0.item.id).inserted }
    func isFilm(_ item: BestResultItem) -> Bool {
      guard case .media(let media) = item else { return false }
      return !media.isCollection && media.subscribeShare == nil
    }
    var picked = ranked.prefix(12).map(\.item)
    let spare = max(0, picked.filter(isFilm).count - 8)
    for entry in ranked.dropFirst(12).filter({ $0.score >= 300 && !isFilm($0.item) }).prefix(spare) {
      if let last = picked.lastIndex(where: isFilm) { picked.remove(at: last) }
      picked.append(entry.item)
    }
    return picked
  }

  /// F-044：把搜索人物的 `job` 投影成**当前语言的显示文本**。
  ///
  /// 详情页的职员走 `StaffManager.processCrew` 才翻译职位，而搜索结果这条链路
  /// 完全绕过它 —— `PersonCard` 与最佳结果卡片直接把 `person.job` 当副标题渲染，
  /// 于是中文界面下同一个人在人物行显示 "Director"、在详情页显示「导演」。
  /// 服务端返回的 job 即使是 canonical key 也会触发，与 F-041 的变体失配无关。
  ///
  /// `TranslationHelper.translateJobs` 对未登记的 key 原样返回且翻译后去重，
  /// 因此对已翻译值（如「导演」）重复投影是幂等的；这里仍显式跳过无变化的情况，
  /// 避免每次刷新都重建 Person 实例。
  private static func translatingJobForDisplay(_ person: Person) -> Person {
    guard let job = person.job, !job.isEmpty else { return person }
    let translated = TranslationHelper.translateJobs(jobString: job)
    guard !translated.isEmpty, translated != job else { return person }
    var projected = person
    projected.job = translated
    return projected
  }

  /// 等待“订阅分享”可选行首屏的最长时长（纳秒）。超过即先行收口核心结果；
  /// 不取消分享请求——它晚到返回只会补“订阅分享”行，不再回填已算好的最佳行。
  /// 默认 3 秒；测试可注入更短值以稳定覆盖超时路径。
  var subscriptionShareTimeoutNanoseconds: UInt64 = 3_000_000_000

  /// 核心四类全空时留给“订阅分享”的上限。这时页面上没有别的内容，可以多等一会儿；
  /// 到点还没回来就停掉它并说明超时，不能一直转圈等到网络层超时。
  var subscriptionShareEmptyResultTimeoutNanoseconds: UInt64 = 8_000_000_000

  /// 「最佳结果」排序前等入库状态的上限。
  var libraryStatusTimeoutNanoseconds: UInt64 = 1_000_000_000

  /// 聚合搜索的自动检索防抖；打字过程中只有最后一次会真正发出请求。
  /// 拼音组词期间由 `isComposingQuery` 挡住，这里只需要等字上屏后的短暂停顿。
  var unifiedSearchDebounceNanoseconds: UInt64 = 1_000_000_000

  /// 选字上屏后的防抖。上屏说明一个词已经打完，比逐字母输入可信，等得短一些；
  /// 不直接搜，是给连续选词（「流浪」→「流浪地球」）留一点时间，免得中间那个词先换上屏幕。
  var unifiedSearchCommitDebounceNanoseconds: UInt64 = 400_000_000

  /// 系统搜索框里还有没选字的拼音（标记文字）。这时搜索框的值混着拼音，不能拿去搜。
  @Published private(set) var isComposingQuery = false

  /// 最近一次选字上屏后搜索框里的完整内容。搜索词等于它时按上屏防抖排；
  /// 按内容比而不是记“刚上屏”标记：组词结束的通知和绑定值更新谁先到不固定。
  private var committedQuery: String?

  /// 上一次记进最近搜索的聚合搜索词；焦点在结果里来回移动时不重复写。
  private var recordedUnifiedQuery: String?

  /// 搜索页不在前台时暂停自动检索：离开页面后搜索框仍可能收到上屏词。
  private var isAutoSearchSuspended = false

  var availableSearchTypes: [SearchType] {
    SearchType.allCases.filter(canAccess)
  }

  // MARK: - 资源搜索状态

  @Published private(set) var pagedSearch: ResourceSearchSession?
  /// 仅指不支持分页的旧版流式资源搜索；分页搜索的进度由 `pagedSearch` 自己发布。
  @Published private(set) var resourceIsLoading = false
  @Published private(set) var resourceHasSearched = false
  @Published private(set) var resourceResults: [Context] = []
  @Published var appliedFilterRuleName: String?
  @Published var siteFilter: SiteFilterViewModel

  // MARK: - 字幕搜索状态

  @Published private(set) var subtitleSearch: SubtitleSearchSession?
  @Published private(set) var subtitleHasSearched = false

  private let apiService: APIService
  private let unifiedRuns: SearchRunGate
  private let resourceRuns: SearchRunGate
  @Published private var unifiedDebounceTask: Task<Void, Never>?
  private var cancellables = Set<AnyCancellable>()
  private var streamQuery: ResourceSearchQuery?
  private var searchStreamTask: Task<Void, Never>?
  private let searchStreamDoneCloseDelay: UInt64 = 1_500_000_000

  @Published var searchProgressText: String = ""
  @Published var searchProgress: Double = 0.0
  @Published var resourceErrorMessage: String?

  /// 当前标签的加载态。三种搜索各自加载，切标签不会把别的标签的进行中请求当成自己的。
  var isLoading: Bool {
    switch searchType {
    case .unified: isUnifiedSearching
    case .resource: resourceIsLoading
    case .subtitle: subtitleSearch?.showsLoading ?? false
    }
  }

  /// 当前标签是否已经拿到过一次完整结果。
  var hasSearched: Bool {
    switch searchType {
    case .unified: unifiedHasSearched
    case .resource: resourceHasSearched
    case .subtitle: subtitleHasSearched
    }
  }

  /// 去掉首尾空白后的搜索词；空白串不发起任何检索。
  var normalizedQuery: String {
    query.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  /// 范围切换或编辑只改草稿，结果区的继续和重搜仍使用已提交的条件。
  var submittedSearchSummary: String? {
    let keyword: String
    let sites: String?
    let preference: SiteFilterViewModel.Preference
    switch searchType {
    case .unified: return nil
    case .resource:
      guard resourceIsLoading || resourceHasSearched, let request = pagedSearch?.query ?? streamQuery
      else { return nil }
      keyword = request.keyword
      sites = request.sites
      preference = .resource
    case .subtitle:
      guard let request = subtitleSearch?.request, let title = request.titleKeyword else { return nil }
      keyword = title
      sites = request.sites
      preference = .subtitle
    }
    guard keyword != normalizedQuery || siteFilter.siteQuery(for: preference) != .sites(sites) else { return nil }
    let available = siteFilter.availableSites
    let names = sites?.split(separator: ",").map { id in
      available.first { $0.id == Int(id) }?.name ?? "站点 #\(id)"
    }.joined(separator: "、")
    return "已提交「\(keyword)」 · \(names ?? "服务器默认站点")"
  }

  var isWaitingForSearchSites: Bool {
    switch searchType {
    case .unified: false
    case .resource: siteFilter.isWaitingForSites(for: .resource)
    case .subtitle: siteFilter.isWaitingForSites(for: .subtitle)
    }
  }

  private var hasSearchableQuery: Bool {
    !normalizedQuery.isEmpty && canAccess(searchType)
  }

  var canSubmitSearch: Bool { hasSearchableQuery && !isWaitingForSearchSites }

  /// 当前聚合结果是否已经对应搜索框里的词和媒体来源。
  var unifiedResultsMatchQuery: Bool {
    unifiedHasSearched && displayedTarget == currentTarget
  }

  /// 上一次检索没有结果时保留原列表，并说明本次搜索的结果。
  /// 只在搜索框里的词**和媒体来源**都还是那一次检索时显示：改词或改来源都撤下，
  /// 改回来不用重搜也能再显示。
  var unifiedEmptyResultHint: String? {
    // 用完整身份比：换了来源就是另一次搜索，上一轮“没有找到”的话不能再挂在屏幕上。
    if canRetryShare, let failedSearch, let message = failedSearch.shareOutcome.message {
      return "\(message)，没有找到“\(failedSearch.target.query)”的其他结果"
    }
    return completedTarget == currentTarget ? emptyResultHint : nil
  }
  @Published private var emptyResultHint: String?

  /// 搜索框有词但还没拿到对应的聚合结果：防抖等待和请求在途都算，界面据此显示进度。
  /// 失败后不再显示进度，否则会和失败提示一起挂在屏幕上。
  var isUnifiedPending: Bool {
    guard !isAutoSearchSuspended, !isComposingQuery, !normalizedQuery.isEmpty,
      canAccess(.unified) else { return false }
    return isUnifiedSearching || unifiedDebounceTask != nil
  }

  /// 屏幕上还留着上一轮的结果、新一轮检索正在进行：标题上要给一个加载指示。
  /// 否则新词还没回来时，用户会把旧词的卡片当成新词的结果。
  var isUnifiedRefreshing: Bool {
    isUnifiedPending && unifiedHasAnyResults
  }

  /// 只有部分分类失败时给一行说明：失败的那一行不会出现在结果里。
  /// 直接读当前分页器的实时状态，晚到失败或恢复后会自动收敛。
  var unifiedPartialFailureMessage: String? {
    guard unifiedErrorMessage == nil, unifiedHasAnyResults else { return nil }
    let failed =
      moviePaginator?.hasError == true || tvPaginator?.hasError == true
      || collectionPaginator?.hasError == true || personPaginator?.hasError == true
      || (subscriptionSharePaginator?.hasError == true && subscriptionSharePaginator?.items.isEmpty == false)
    return failed ? "部分结果加载失败，可以重新搜索。" : nil
  }

  var unifiedHasAnyResults: Bool {
    !(moviePaginator?.items.isEmpty ?? true)
      || !(tvPaginator?.items.isEmpty ?? true)
      || !(collectionPaginator?.items.isEmpty ?? true)
      || !(personPaginator?.items.isEmpty ?? true)
      || !(subscriptionSharePaginator?.items.isEmpty ?? true)
  }

  init(apiService: APIService) {
    self.apiService = apiService
    self.unifiedRuns = SearchRunGate(apiService: apiService, permission: .discovery)
    self.resourceRuns = SearchRunGate(apiService: apiService, permission: .search)
    self.siteFilter = SiteFilterViewModel(apiService: apiService)
    self.mediaSearchSource = SystemViewModel.currentDefaultMediaSearchSource(
      apiService: apiService
    )
    self.searchType = availableSearchTypes.first ?? .unified
    self.siteFilter.objectWillChange
      .sink { [weak self] _ in self?.objectWillChange.send() }
      .store(in: &cancellables)

    NotificationCenter.default.publisher(for: .searchDefaultsDidChange)
      .compactMap { $0.object as? SearchDefaultsChange }
      .receive(on: DispatchQueue.main)
      .sink { [weak self] change in
        // 通知里的 profileKey 非空；当前会话读不到账号（nil）时不算同一账号，不能套用别人的默认来源。
        guard let self, change.profileKey == self.apiService.profileKey else { return }
        guard self.mediaSearchSource != change.defaultMediaSearchSource else { return }
        self.mediaSearchSource = change.defaultMediaSearchSource
        // 上一来源的失败提示不再对得上，先撤下；要重搜时下面会按新身份再排一次。
        self.failedSearch = nil
        self.interruptedTarget = nil
        // 来源是聚合搜索身份的一部分：同一个词在不同来源下是另一批结果，得重搜一次。
        // 只在聚合标签下排：资源/字幕标签不该因为改默认来源而清掉聚合结果。
        guard self.searchType == .unified else { return }
        self.scheduleUnifiedAutoSearch(afterDebounce: true)
      }
      .store(in: &cancellables)
  }

  // MARK: - 搜索入口

  /// 按当前标签立即发起一次检索。空白搜索词不发起任何请求。
  ///
  /// 三种检索各自保留状态：发起一种不会取消或清空另外两种的请求与结果。
  func autoSearch(resourceKeyword: String? = nil) async {
    let searchQuery = (resourceKeyword ?? query).trimmingCharacters(in: .whitespacesAndNewlines)
    guard !searchQuery.isEmpty else { return }
    guard canAccess(searchType) else { return }
    // 这里是外部发起的检索，可以安全地撤掉还在等的防抖任务；
    // 防抖任务自己调 `performUnifiedSearch`，不能在那里取消自己。
    cancelUnifiedDebounce()
    switch searchType {
    case .unified:
      await performUnifiedSearch(query: searchQuery)
    case .resource:
      await performResourceSearch(query: searchQuery)
    case .subtitle:
      await performSubtitleSearch(query: searchQuery)
    }
  }

  /// 用户按下「搜索」按钮或回车时走这里：空白词直接忽略，聚合标签跳过防抖。
  func submitCurrentSearch() async {
    guard hasSearchableQuery else { return }
    guard !isWaitingForSearchSites else {
      NotificationCenter.default.post(name: .searchSitesLoading, object: apiService)
      return
    }
    cancelUnifiedDebounce()
    recordRecentSearch(normalizedQuery)
    await autoSearch()
  }

  /// 点最近搜索里的一条：把词填进搜索框，并按当前标签立即检索。
  func applyRecentSearch(_ term: String) async {
    guard !isWaitingForSearchSites else { return }
    // 代码改搜索框不会收到输入框通知；整串换掉后也不可能还在组词。
    isComposingQuery = false
    query = term
    await submitCurrentSearch()
  }

  /// 资源与字幕在按下搜索时记录；聚合搜索边打边搜，等焦点移进结果再记（见 `noteUnifiedResultFocused`）。
  private func recordRecentSearch(_ term: String) {
    guard searchType == .resource || searchType == .subtitle else { return }
    apiService.accountData.recordSearch(term)
  }

  private func handleQueryChange() {
    cancelUnifiedDebounce()
    resetSuggestions(keepingLocal: !normalizedQuery.isEmpty)
    guard searchType == .unified else { return }
    // 换了词，上一轮的失败提示不再对应搜索框里的内容。
    failedSearch = nil
    interruptedTarget = nil
    // 拼音还没选字：等字上屏后由 `updateQueryComposition` 再排。
    guard !isComposingQuery else { return }
    scheduleUnifiedAutoSearch(afterDebounce: true)
  }

  /// 系统搜索框每次改动后报告是否还在组词。
  ///
  /// 选字时搜索框的值可能先于组词结束变化，那一次会被挡下；组词结束时按当前内容补排一次。
  /// `text` 是输入框此刻的完整内容，组词结束时用来认出上屏的词。
  func updateQueryComposition(isComposing: Bool, text: String? = nil) {
    guard isComposingQuery != isComposing else { return }
    isComposingQuery = isComposing
    if isComposing {
      resetSuggestions()
      cancelUnifiedDebounce()
      return
    }
    let committed = text?.trimmingCharacters(in: .whitespacesAndNewlines)
    if let committed { committedQuery = committed }
    // 上屏通知可能早于绑定值到达。三个标签都等 handleQueryChange 收到新文字再查。
    if let committed, committed != normalizedQuery { return }
    refreshSuggestions()
    guard searchType == .unified else { return }
    scheduleUnifiedAutoSearch(afterDebounce: true)
  }

  /// 离开搜索页：组词状态和自动检索一起停。
  ///
  /// 组词中切走 Tab 时，系统把拼音提交成中文发出的那次改动会被页面判成“不可见”而不处理，
  /// 状态就永远停在“组词中”；离开以后搜索框也仍可能收到上屏词，
  /// 只清组词标记的话，防抖照样会在后台发请求。
  func pauseAutoSearch() {
    isAutoSearchSuspended = true
    resetSuggestions()
    isComposingQuery = false
    cancelUnifiedDebounce()
    // 防抖结束后，分页器和共享取数器各自持有任务。离页时一并停止，保留已发布的卡片。
    installedPaginators?.stop(.pause)
    guard let inFlightPaginators else { return }
    unifiedRuns.end()
    inFlightPaginators.stop(.retire)
    self.inFlightPaginators = nil
    requestedTarget = nil
    isUnifiedSearching = false
    unifiedHasSearched = false
  }

  /// 回到搜索页：恢复自动检索，并按当前内容补排一次。没暂停过就什么都不做，
  /// 页面每次出现都会调它，不能借此把失败的检索自动重发一遍。
  func resumeAutoSearch() {
    guard isAutoSearchSuspended else { return }
    isAutoSearchSuspended = false
    isComposingQuery = false
    refreshSuggestions()
    guard searchType == .unified else { return }
    scheduleUnifiedAutoSearch(afterDebounce: true)
  }

  /// 焦点移进聚合结果：这时才算用户认定了这个词，记进最近搜索。
  /// 只记已经对上结果的词，打到一半、还在组词的词不会进来。
  func noteUnifiedResultFocused() {
    // `unifiedResultsMatchQuery` 现在比的是「屏幕上这批内容的检索身份」和「搜索框此刻的身份」：
    // 没命中的词不会更新显示身份，所以聚焦上一轮的旧卡片不会被记成新词。
    guard searchType == .unified, !isComposingQuery, unifiedResultsMatchQuery else { return }
    let term = normalizedQuery
    guard recordedUnifiedQuery != term else { return }
    recordedUnifiedQuery = term
    apiService.accountData.recordSearch(term)
  }

  /// 压入详情时保留搜索结果和分页状态，返回根页只重新查本地补全。
  var isSearchRootVisible = true {
    didSet { if oldValue != isSearchRootVisible { resetSuggestions() } }
  }

  private var suggestionTask: Task<Void, Never>?
  /// 只有在本次输入和搜索范围内发起的聚合请求才可以补全；卡片可以比这次输入保留更久。
  private var suggestionRun: SearchRunGate.Run?

  /// 等待后台查表时只保留仍匹配的本地候选，临时补入的名字随本轮检索一起失效。
  private var localSuggestions: [String] = []

  private func resetSuggestions(keepingLocal: Bool = false) {
    suggestionRun = nil
    if keepingLocal && !localSuggestions.isEmpty {
      let term = SearchSuggestionIndex.Entry.normalized(normalizedQuery)
      localSuggestions.removeAll { suggestion in
        let key = SearchSuggestionIndex.Entry.normalized(suggestion)
        return key == term || !key.contains(term)
      }
    } else {
      localSuggestions = []
    }
    if suggestions != localSuggestions { suggestions = localSuggestions }
    refreshSuggestions()
  }

  func refreshSuggestions() {
    suggestionTask?.cancel()
    let query = normalizedQuery
    let scope = apiService.accountData
    guard isSearchRootVisible, !query.isEmpty, !isComposingQuery, !isAutoSearchSuspended,
      let account = scope.searchAccount, canAccess(searchType)
    else {
      localSuggestions = []
      if !suggestions.isEmpty { suggestions = [] }
      return
    }
    let snapshot = scope.suggestionSnapshot
    let people = searchType == .unified
    let history = scope.recentSearches
    let temporary = people && suggestionRun != nil && unifiedResultsMatchQuery ? bestResults : []
    let revision = scope.store.searchSuggestions.revision
    suggestionTask = Task { [weak self] in
      var next = await snapshot.lookup(query, people: people, history: history)
      guard !Task.isCancelled, let self, scope.searchAccount == account,
        scope.store.searchSuggestions.revision == revision else { return }
      localSuggestions = next
      if next.count < 3, !temporary.isEmpty {
        let term = SearchSuggestionIndex.Entry.normalized(query)
        var seen = Set(next.map(SearchSuggestionIndex.Entry.normalized))
        for item in temporary {
          let candidate: SuggestionName? = switch item {
          case .media(let media): media.subscribeShare == nil ? media.suggestionName : nil
          case .person(let person): person.suggestionName
          }
          guard let name = candidate, let match = SearchSuggestionIndex.Entry(name).match(term),
            seen.insert(match.key).inserted else { continue }
          next.append(match.text)
          if next.count == 3 { break }
        }
      }
      if next != suggestions { suggestions = next }
    }
  }

  #if TESTING
    func waitForSuggestions() async { await suggestionTask?.value }
  #endif

  private func handleSearchTypeChange() {
    resetSuggestions()
    // 切进聚合标签时，聚合结果必须马上对得上搜索框里的文字，不等防抖。
    guard searchType == .unified else { return }
    cancelUnifiedDebounce()
    // 组词中切回来时搜索框里还混着拼音，不能立刻拿它去搜。
    guard !isComposingQuery else { return }
    scheduleUnifiedAutoSearch(afterDebounce: false)
  }

  private func cancelUnifiedDebounce() {
    unifiedDebounceTask?.cancel()
    unifiedDebounceTask = nil
  }

  /// 聚合标签下按搜索框内容安排一次检索。空白词撤下聚合结果，交给热门行。
  private func scheduleUnifiedAutoSearch(afterDebounce: Bool) {
    // 页面不在前台：不排、也不发。回来时由 `resumeAutoSearch` 补排。
    guard !isAutoSearchSuspended else { return }
    let searchQuery = normalizedQuery
    guard !searchQuery.isEmpty else {
      discardUnifiedResults()
      return
    }
    guard canAccess(.unified) else { return }
    let target = UnifiedSearchTarget(query: searchQuery, source: mediaSearchSource)
    // 这个目标已经搜过：结果就在手边，或者请求还在路上，都不用再发一次。
    // 比的是「词 + 来源」，所以只改默认来源也会重新搜一次。
    if requestedTarget == target, isUnifiedSearching { return }
    if failedSearch?.target == target { return }
    if completedTarget == target, unifiedHasSearched {
      if displayedTarget == target { refillExhaustedMediaRows() }
      // 已显示的核心卡片继续使用原游标。仅补取离页时尚未返回的分享首屏。
      if displayedTarget == target, let share = subscriptionSharePaginator,
        share.items.isEmpty, share.hasMore, !share.isRetired, !share.hasError,
        !share.isLoading, !share.isFirstLoading, apiService.accessPolicy.canViewShares
      {
        share.startRefresh()
      }
      return
    }

    let delay =
      searchQuery == committedQuery
      ? unifiedSearchCommitDebounceNanoseconds : unifiedSearchDebounceNanoseconds
    // 排新的之前先撤掉旧的：连续改来源时不能留下几个都按“词没变”通过的防抖任务。
    cancelUnifiedDebounce()
    unifiedDebounceTask = Task { @MainActor [weak self] in
      if afterDebounce { try? await Task.sleep(nanoseconds: delay) }
      guard !Task.isCancelled, let self else { return }
      self.unifiedDebounceTask = nil
      guard self.searchType == .unified, target == self.currentTarget,
        !self.isAutoSearchSuspended
      else { return }
      await self.performUnifiedSearch(query: searchQuery)
    }
  }

  /// 搜索框变空后，当前聚合结果不再对应任何搜索词：立即撤下，避免旧结果冒充空输入的内容。
  private func discardUnifiedResults() {
    unifiedRuns.end()
    installPaginators(nil)
    // 还在旁边拉、还没换到页面上的那一轮：清空搜索框走不到发布，不在这里取消就没人管了。
    inFlightPaginators?.stop(.retire)
    inFlightPaginators = nil
    bestResults = []
    unifiedQuery = ""
    requestedTarget = nil
    interruptedTarget = nil
    failedSearch = nil
    displayedTarget = nil
    completedTarget = nil
    unifiedHasSearched = false
    isUnifiedSearching = false
    emptyResultHint = nil
  }

  /// 核心分类失败只重试失败的分类。仅剩分享未完成时，可单独重试分享。
  func retryUnifiedSearch() async {
    guard !isAutoSearchSuspended, !isUnifiedPending, !isComposingQuery, apiService.isValid,
      canAccess(.unified) else { return }
    if installedShareRetryMessage != nil, let share = subscriptionSharePaginator {
      await share.startRefresh().value
    } else if interruptedTarget == currentTarget {
      await performUnifiedSearch(query: currentTarget.query)
    } else if let failedSearch, failedSearch.target == currentTarget,
      failedSearch.coreFailure != nil || canRetryShare
    {
      await performUnifiedSearch(query: failedSearch.target.query, retrying: failedSearch)
    }
  }

  /// 焦点回调会排队到主线程执行，切走后不再开新请求。
  func loadMore<Item>(_ row: Paginator<Item>?, focusedID: Item.ID?) async {
    guard !isAutoSearchSuspended, let row, !row.isRetired else { return }
    await row.loadMore(focusedID)
    if row === moviePaginator || row === tvPaginator { refillExhaustedMediaRows() }
  }

  func retryRow<Item>(_ row: Paginator<Item>?) async {
    guard !isAutoSearchSuspended, let row, !row.isRetired else { return }
    await row.startRetryAfterError().value
    if row === moviePaginator || row === tvPaginator { refillExhaustedMediaRows() }
  }

  /// 另一行翻页可能为已判终页或首屏失败的分类带回结果。仅消费共享缓冲，不另发请求。
  func refillExhaustedMediaRows() {
    guard !isAutoSearchSuspended, let rows = installedPaginators else { return }
    rows.fetcher.refill(rows.movie, for: .movie)
    rows.fetcher.refill(rows.tv, for: .tv)
  }

  // MARK: - 聚合搜索

  func performUnifiedSearch(query searchQuery: String) async {
    await performUnifiedSearch(query: searchQuery, retrying: nil)
  }

  private func performUnifiedSearch(query searchQuery: String, retrying retry: FailedSearch?) async {
    let searchQuery = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !isAutoSearchSuspended, !searchQuery.isEmpty, apiService.isValid, canAccess(.unified), !Task.isCancelled else { return }
    // 组词中的搜索框混着拼音：防抖、提交、切回标签、重试都要在这里被挡下，
    // 只挡输入变化那一条路的话，另外几个入口照样会把拼音发出去。
    guard !isComposingQuery else { return }

    // 这一轮的身份（词 + 来源）在这里冻结：之后设置里改了默认来源，
    // 也不会把这一轮的旧来源结果标成新来源。
    let target = UnifiedSearchTarget(query: searchQuery, source: mediaSearchSource)

    let run = unifiedRuns.begin()
    var keepPaginators = false
    var didComplete = false
    defer { endUnifiedRun(run, didComplete: didComplete) }

    isUnifiedSearching = true
    if suggestionRun != nil { resetSuggestions(keepingLocal: true) }
    suggestionRun = isSearchRootVisible && searchType == .unified ? run : nil
    // 加载中保留上一轮结果，只把「已搜过」放下来，避免旧结果被当成新查询的结果。
    unifiedHasSearched = false
    requestedTarget = target
    interruptedTarget = nil
    // 一次检索就是一次记录边界：同一个词重新搜过之后，焦点再进来还能再记一次
    // （设置页清空记录后重新搜索也靠它）。
    recordedUnifiedQuery = nil
    // 上一轮卡片只供展示。即使重搜相同的词，临时补全和焦点记录也要等本轮换入结果。
    displayedTarget = nil
    installedPaginators?.stop(.retire)
    inFlightPaginators?.stop(.retire)
    inFlightPaginators = nil
    emptyResultHint = nil

    failedSearch = nil
    let paginators = retry?.paginators ?? makePaginators(query: searchQuery)
    inFlightPaginators = paginators
    defer {
      if !keepPaginators { paginators.stop(.retire) }
      if unifiedRuns.owns(run) { inFlightPaginators = nil }
    }
    let moviePag = paginators.movie
    let tvPag = paginators.tv
    let collectionPag = paginators.collection
    let personPag = paginators.person
    let sharePag = paginators.share

    func start<Item>(_ paginator: Paginator<Item>) -> Task<Void, Never>? {
      if retry != nil { return paginator.hasError ? paginator.startRetryAfterError() : nil }
      return paginator.startRefresh()
    }
    let core = [start(moviePag), start(tvPag), start(collectionPag), start(personPag)]
    // 用户明确重试分享时再重新发起；重试核心分类保留原分享的完成状态。
    let fetchShare = retry?.coreFailure == nil
    if fetchShare { sharePag?.startRefresh() }
    // 父任务被取消（离开页面、换词、防抖被撤）时立刻停掉这一轮的取数：
    // `startRefresh()` 建的是非结构化任务，不主动取消会一直跑完多页扫描。
    await withTaskCancellationHandler {
      for task in core { await task?.value }
    } onCancel: {
      Task { @MainActor in paginators.stop(.retire) }
    }
    guard unifiedRuns.isCurrent(run) else { return }
    if paginators.coreWasCancelled {
      // 手动重试被认证流程打断时，保留原失败和游标，让用户仍能重试。
      guard target == currentTarget else { return }
      if let retry {
        failedSearch = retry
        keepPaginators = true
      } else {
        interruptedTarget = target
      }
      return
    }
    // 入库状态与下面的分享同时等，各有上限。排序要用到它，卡片随后也直接用这份结果。
    // 搜索框已经换了词时这一轮不会显示，不去占批量查询的名额。
    let statusQueries = target == currentTarget
      ? (moviePag.items + tvPag.items).compactMap { MediaStatusQuery($0) } : []
    async let libraryStatuses: Void = loadLibraryStatuses(statusQueries)
    // 分享与核心分类并发，等待时间按核心结果区分。
    // 核心四类全空时放宽到 8 秒：这时分享若才是唯一命中，按 3 秒收口会得到一个错的结论；
    // 但也不能一直转圈，到点就停掉这一行并说明超时。
    let coreIsEmpty =
      moviePag.items.isEmpty && tvPag.items.isEmpty && collectionPag.items.isEmpty
      && personPag.items.isEmpty
    let shareOutcome: ShareOutcome
    if let retry, !fetchShare {
      shareOutcome = retry.shareOutcome
    } else {
      let timedOut = await waitForOptionalShareIfPresent(
        sharePag,
        timeoutNanoseconds: coreIsEmpty
          ? subscriptionShareEmptyResultTimeoutNanoseconds
          : subscriptionShareTimeoutNanoseconds
      )
      if timedOut && coreIsEmpty {
        sharePag?.cancel()
        shareOutcome = .timedOut
      } else if sharePag?.hasError == true {
        shareOutcome = .failed
      } else {
        // 核心已有卡片时允许分享晚到，后续状态直接由已安装的分页器提供。
        shareOutcome = sharePag?.lastLoadWasCancelled == true ? .cancelled : .finished
      }
    }
    await libraryStatuses
    guard unifiedRuns.isCurrent(run) else { return }
    // 这一轮的身份必须仍然是搜索框此刻的身份：词或来源任一变了，结果和提示都不该再发布。
    guard target == currentTarget else { return }

    let failure = unifiedFailureMessage(
      movie: moviePag,
      tv: tvPag,
      collection: collectionPag,
      person: personPag,
      share: sharePag,
      source: target.source
    )
    let hasNoResult = coreIsEmpty && (sharePag?.items.isEmpty ?? true)
    if hasNoResult && (failure != nil || shareOutcome != .finished) {
      failedSearch = FailedSearch(
        target: target, paginators: paginators, coreFailure: failure, shareOutcome: shareOutcome)
      keepPaginators = true
      return
    }
    guard !hasNoResult else {
      // 空结果也结束本轮检索，屏幕保留旧卡片，但没有可用的显示目标。
      completedTarget = target
      unifiedQuery = searchQuery
      emptyResultHint = "没有找到“\(searchQuery)”相关结果"
      didComplete = true
      return
    }

    // 结果就绪后才整体换入，这一屏从此对应新的搜索词。
    installPaginators(paginators)
    unifiedQuery = searchQuery
    displayedTarget = target
    completedTarget = target
    // 基于第一页的结果计算"最佳结果"
    // 由于 media 是电影+电视剧的混合，我们需要把它们组合起来传递
    bestResults = calculateBestResults(
      media: moviePag.items + tvPag.items,
      collections: collectionPag.items,
      persons: personPag.items,
      shares: sharePag?.items ?? []
    )
    keepPaginators = true
    didComplete = true
  }

  /// 收尾只清 loading；`hasSearched` 只在本次运行成功且仍成立时置位，
  /// 这样切会话、撤权、取消或失败后不会留下一个「已搜过」的空页面。
  private func endUnifiedRun(_ run: SearchRunGate.Run, didComplete: Bool) {
    guard unifiedRuns.owns(run) else { return }
    requestedTarget = nil
    isUnifiedSearching = false
    unifiedHasSearched = didComplete && unifiedRuns.isCurrent(run)
    if suggestionRun === run, unifiedResultsMatchQuery {
      refreshSuggestions()
    } else {
      suggestionRun = nil
    }
    unifiedRuns.end(run)
  }

  /// 一组结果全空且上游确有失败时给出可见说明，不把网络失败伪装成「没有结果」。
  private func unifiedFailureMessage(
    movie: Paginator<MediaInfo>,
    tv: Paginator<MediaInfo>,
    collection: Paginator<MediaInfo>,
    person: Paginator<Person>,
    share: Paginator<MediaInfo>?,
    source: MediaSearchSource?
  ) -> String? {
    let allEmpty =
      movie.items.isEmpty && tv.items.isEmpty && collection.items.isEmpty
      && person.items.isEmpty && (share?.items.isEmpty ?? true)
    guard allEmpty else { return nil }
    // 订阅分享只是补充结果：它单独失败不改变核心搜索的结论，也不该改写成「搜索失败」。
    // 来源不支持的分类根本没发起请求，不能算进「部分分类失败」。
    func supports(_ kind: MetadataSearchKind) -> Bool {
      source.map { MediaSearchSource.allowed(for: kind).contains($0) } ?? true
    }
    var outcomes = [movie.lastError, tv.lastError]
    if supports(.collection) { outcomes.append(collection.lastError) }
    if supports(.person) { outcomes.append(person.lastError) }
    let errors = outcomes.compactMap { $0 }
    guard !errors.isEmpty else { return nil }
    let reason = errors.lazy.compactMap { APIError.listFailureReason($0, content: "搜索结果") }.first
    if errors.count < outcomes.count {
      return "部分分类搜索失败。" + (reason ?? "请稍后重试。")
    }
    return reason ?? "搜索失败，请稍后重试。"
  }

  /// 等待可选的“订阅分享”首屏完成，最多等 timeoutNanoseconds。分页器 isLoading 期间
  /// 表示其首屏请求仍在途；完成（成功或失败）即返回，其 items 已落位。超时放弃等待并
  /// 返回，分享刷新保持后台运行——晚到结果只驱动“订阅分享”行，不回填已算好的最佳行。
  /// 用轮询而非 task group：对 Task.value 的等待不可因组取消而中断，会让组作用域隐式等待挂起。
  /// 等“订阅分享”这一行，返回是否到了上限还没等到（调用方据此停掉它）。
  private func waitForOptionalShareIfPresent(
    _ sharePaginator: Paginator<MediaInfo>?,
    timeoutNanoseconds: UInt64?
  ) async -> Bool {
    guard let sharePaginator else { return false }
    // 分享由 `startRefresh` 发起，发起时已同步进入加载中，这里看到的不会是“还没开始”。
    let deadline = timeoutNanoseconds.map { DispatchTime.now().uptimeNanoseconds + $0 }
    while sharePaginator.isLoading || sharePaginator.isFirstLoading {
      // 取消后 `Task.sleep` 会立刻返回，不在这里退出会变成空转。
      if Task.isCancelled { return false }
      if let deadline, DispatchTime.now().uptimeNanoseconds >= deadline { return true }
      try? await Task.sleep(nanoseconds: 1_000_000)
    }
    return false
  }

  /// 查完或到上限就返回。没赶上的查询照常完成，那些卡片随后只补提示，不再换位置，以免焦点跟着跳。
  private func loadLibraryStatuses(_ queries: [MediaStatusQuery]) async {
    let apiService = apiService
    guard !queries.isEmpty, apiService.canReadCardStatus else { return }
    let limit = libraryStatusTimeoutNanoseconds
    await withTaskGroup(of: Void.self) { group in
      group.addTask {
        await withTaskGroup(of: Void.self) { lookups in
          for query in queries { lookups.addTask { _ = try? await apiService.mediaCardStatus(for: query) } }
        }
      }
      group.addTask { try? await Task.sleep(nanoseconds: limit) }
      await group.next()
      group.cancelAll()
    }
  }

  // MARK: - 资源搜索

  func performResourceSearch(query searchQuery: String) async {
    guard !searchQuery.isEmpty, canAccess(.resource) else { return }
    guard case .sites(let sitesStr) = siteFilter.submission(for: .resource) else { return }
    // 新的资源检索取代上一轮资源检索；聚合与字幕的请求和结果不受影响。
    searchStreamTask?.cancel()
    searchStreamTask = nil
    pagedSearch?.cancel()
    pagedSearch = nil

    let run = resourceRuns.begin()
    resourceIsLoading = true
    resourceHasSearched = false
    resourceErrorMessage = nil
    searchProgressText = "正在搜索…"
    searchProgress = 0
    // 新搜索开始即清空旧结果，避免新搜索失败或响应在途时旧结果冒充新结果并可被操作。
    resourceResults = []

    let request = ResourceSearchQuery(keyword: searchQuery, sites: sitesStr)
    if ResourceSearchQuery.supportsPaging(backendVersion: apiService.backendVersion) {
      streamQuery = nil
      let search = ResourceSearchSession(query: request, apiService: apiService)
      pagedSearch = search
      resourceIsLoading = false
      resourceHasSearched = true
      resourceRuns.end(run)
      search.start()
      return
    }

    streamQuery = request
    searchStreamTask = Task { @MainActor [weak self] in
      guard let self else { return }
      var collectedResults = ResourceSearchResultCollector()
      // 只有收到端点认可的 done 才把结果按成功收尾发布；业务 error 与无终止 EOF 均不发布。
      var receivedDone = false
      // API 主动抛出的取消不是任务取消，但同样没有拿到结果，收尾时不能算「已搜索」。
      var cancelledByAPI = false
      defer { self.endResourceStreamRun(run, cancelled: cancelledByAPI) }

      do {
        guard self.resourceRuns.isCurrent(run) else { return }

        let stream = self.apiService.searchTitleStream(keyword: searchQuery, sites: sitesStr)

        for try await event in stream {
          guard self.resourceRuns.isCurrent(run) else { return }

          if let text = event.text_i18n ?? event.text {
            self.searchProgressText = text
          }
          if let value = event.value {
            self.searchProgress = value
          }

          try collectedResults.receive(event)

          if event.type == "error" {
            self.resourceErrorMessage = event.localizedMessage ?? "未找到相关资源"
            // 整次搜索失败：不发布已积累的部分结果。
            return
          }

          if event.type == "done" {
            receivedDone = true
            // 与 Web v2.13.2 保持一致：给后端搜索结果缓存写入留出收尾时间。
            try? await Task.sleep(nanoseconds: self.searchStreamDoneCloseDelay)
            guard self.resourceRuns.isCurrent(run) else { return }
            break
          }
        }

        guard self.resourceRuns.isCurrent(run) else { return }
        // EOF 未收到 done 视为连接异常，不把部分结果按成功收尾发布。
        guard receivedDone else { throw URLError(.networkConnectionLost) }
        let accumulatedResults = collectedResults.items

        // 应用自定义过滤规则（规则内容非法时显式提示；拉取规则网络失败时放行不过滤）
        let filteredResults: [Context]
        do {
          filteredResults = try await self.applyCustomFilter(to: accumulatedResults)
        } catch let error as CustomFilterService.FilterError {
          guard self.resourceRuns.isCurrent(run) else { return }
          self.resourceErrorMessage = error.localizedDescription
          return
        } catch {
          Logger.error("[SearchVM] 加载过滤规则失败，放行不过滤: \(error)")
          filteredResults = accumulatedResults
        }
        guard self.resourceRuns.isCurrent(run) else { return }

        self.resourceResults = filteredResults
      } catch is CancellationError {
        // 候选登录在途或会话切换引起的取消不是搜索失败：不降级重搜，交给 defer 收尾。
        cancelledByAPI = true
        return
      } catch let failure as AuthenticationRecoveryFailure {
        // 认证恢复没完成：这一轮搜索到此结束，不再降级重搜，否则会立刻再探测、再登录一次。
        guard self.resourceRuns.isCurrent(run) else { return }
        self.resourceErrorMessage = APIError.readFailureText(failure)
      } catch {
        Logger.error("Stream Search error: \(error)")
        guard self.resourceRuns.isCurrent(run) else { return }

        guard SearchRunGate.allowsFallback(after: error) else {
          self.resourceErrorMessage = APIError.readFailureText(error)
          return
        }
        do {
          var fallbackResults = try await self.apiService.searchResources(request)
          guard self.resourceRuns.isCurrent(run) else { return }

          do {
            fallbackResults = try await self.applyCustomFilter(to: fallbackResults)
          } catch let error as CustomFilterService.FilterError {
            guard self.resourceRuns.isCurrent(run) else { return }
            self.resourceErrorMessage = error.localizedDescription
            return
          } catch {
            Logger.error("[SearchVM] 加载过滤规则失败，放行不过滤: \(error)")
          }
          guard self.resourceRuns.isCurrent(run) else { return }

          self.resourceResults = fallbackResults
        } catch is CancellationError {
          // 降级请求期间候选登录接管：取消不是搜索失败，不写系统文案。
          cancelledByAPI = true
        } catch {
          Logger.error("Fallback Search error: \(error)")
          guard self.resourceRuns.isCurrent(run) else { return }
          self.resourceErrorMessage = APIError.readFailureText(error)
        }
      }
    }
  }

  private func endResourceStreamRun(_ run: SearchRunGate.Run, cancelled: Bool = false) {
    guard resourceRuns.owns(run) else { return }
    resourceIsLoading = false
    searchStreamTask = nil
    // 取消（任务取消或 API 抛出的取消）没拿到结果，不能把这一轮算成「已搜索」。
    resourceHasSearched = !cancelled && resourceRuns.isCurrent(run)
    resourceRuns.end(run)
  }

  // MARK: - 字幕搜索

  func performSubtitleSearch(query searchQuery: String) async {
    guard !searchQuery.isEmpty, canAccess(.subtitle),
      case .sites(let sites) = siteFilter.submission(for: .subtitle) else { return }
    subtitleSearch?.cancel()
    let search = SubtitleSearchSession(
      request: SubtitleSearchRequest(
        kind: .title(keyword: searchQuery),
        sites: sites,
        displayTitle: searchQuery,
        mediaInfo: nil
      ),
      apiService: apiService
    )
    subtitleSearch = search
    subtitleHasSearched = true
    search.start()
  }

  // MARK: - 权限与取消

  func normalizeSearchTypeForPermissions() {
    guard !canAccess(searchType), let firstAvailable = availableSearchTypes.first else { return }
    searchType = firstAvailable
  }

  private func canAccess(_ searchType: SearchType) -> Bool {
    switch searchType {
    case .unified:
      apiService.accessPolicy.canSearchMedia
    case .resource, .subtitle:
      apiService.accessPolicy.canSearchResources
    }
  }

  func cancelPagedSearch() {
    pagedSearch?.cancel()
    pagedSearch = nil
    resourceHasSearched = false
    resourceIsLoading = false
  }

  /// 离开搜索页时停掉在跑的旧版流式资源搜索：结束本次运行让在途结果不再发布，
  /// 但保留已经显示的结果，回来重新按按钮即可再搜。
  func deactivateResourceStream() {
    guard searchStreamTask != nil else { return }
    resourceRuns.end()
    searchStreamTask?.cancel()
    searchStreamTask = nil
    resourceIsLoading = false
  }

  /// 取消不支持分页的旧版资源搜索（流式）：结束本次运行让在途结果不再发布。
  func cancelResourceSearch() {
    resourceRuns.end()
    searchStreamTask?.cancel()
    searchStreamTask = nil
    resourceHasSearched = false
    resourceIsLoading = false
  }

  func cancelSubtitleSearch() {
    subtitleSearch?.cancel()
    subtitleSearch = nil
    subtitleHasSearched = false
  }

  // MARK: - Paginator 创建

  /// 为当前搜索词创建代理和各个 Paginator
  /// 只构造这一轮的分页器，不改动正在显示的实例。
  private func makePaginators(query: String) -> UnifiedPaginators {
    let selectedSource = mediaSearchSource
    let fetcher = SharedMediaFetcher(
      query: query,
      source: selectedSource,
      apiService: apiService
    )

    let newMoviePaginator = fetcher.makePaginator(for: .movie)
    let newTvPaginator = fetcher.makePaginator(for: .tv)

    // --- Collection Paginator ---
    var collectionSeenKeys = Set<String>()
    let newCollectionPaginator = Paginator<MediaInfo>(
      apiService: apiService,
      threshold: 10,
      fetcher: { @MainActor [apiService] page in
        if let selectedSource,
          !MediaSearchSource.allowed(for: .collection).contains(selectedSource)
        {
          return []
        }
        return try await apiService.searchCollection(
          query: query,
          page: page,
          source: selectedSource
        )
      },
      processor: { @MainActor currentItems, newItems in
        let uniqueNewItems = MediaInfo.deduplicate(newItems, existingKeys: &collectionSeenKeys)
        if uniqueNewItems.isEmpty { return false }
        currentItems.append(contentsOf: uniqueNewItems)
        return true
      },
      imageWarmURLsProvider: { @MainActor [apiService] item in
        [item.imageURLs(using: apiService).poster].compactMap { $0 }
      },
      onReset: { @MainActor in
        collectionSeenKeys.removeAll()
      }
    )

    // --- Person Paginator ---
    var personSeenIDs = Set<String>()
    let newPersonPaginator = Paginator<Person>(
      apiService: apiService,
      threshold: 10,
      fetcher: { @MainActor [apiService] page in
        if let selectedSource,
          !MediaSearchSource.allowed(for: .person).contains(selectedSource)
        {
          return []
        }
        return try await apiService.searchPerson(
          query: query,
          page: page,
          source: selectedSource
        )
      },
      processor: { @MainActor currentItems, newItems in
        // F-044：人物行与最佳结果卡片都直接读 `job` 当副标题，搜索链路此前没有任何
        // 翻译边界（详情页的职员才经 `StaffManager` 翻译）。在这里统一投影，
        // 避免在 `PersonCard` / 最佳结果卡片两处各打一次补丁。
        let uniqueNewItems = Person.deduplicate(
          newItems.map(Self.translatingJobForDisplay), existingIDs: &personSeenIDs)
        if uniqueNewItems.isEmpty { return false }
        currentItems.append(contentsOf: uniqueNewItems)
        return true
      },
      imageWarmURLsProvider: { [apiService] item in
        [item.imageURLs(using: apiService).profile].compactMap(\.self)
      },
      onReset: { @MainActor in personSeenIDs.removeAll() }
    )

    var newSubscriptionSharePaginator: Paginator<MediaInfo>?
    if apiService.accessPolicy.canViewShares {
      var shareSeenKeys = Set<String>()
      newSubscriptionSharePaginator = Paginator<MediaInfo>(
        apiService: apiService,
        threshold: 10,
        fetcher: { @MainActor [apiService] page in
          let shareItems = try await apiService.searchSubscriptionShares(query: query, page: page)
          return shareItems.map { $0.toMediaInfo() }
        },
        processor: { @MainActor currentItems, newItems in
          let uniqueNewItems = MediaInfo.deduplicateSubscriptionShareMedia(
            newItems,
            existingKeys: &shareSeenKeys
          )
          if uniqueNewItems.isEmpty { return false }
          currentItems.append(contentsOf: uniqueNewItems)
          return true
        },
        imageWarmURLsProvider: { [apiService] item in
          [item.imageURLs(using: apiService).poster].compactMap(\.self)
        },
        onReset: { @MainActor in
          shareSeenKeys.removeAll()
        }
      )
    }

    return UnifiedPaginators(
      fetcher: fetcher,
      movie: newMoviePaginator,
      tv: newTvPaginator,
      collection: newCollectionPaginator,
      person: newPersonPaginator,
      share: newSubscriptionSharePaginator
    )
  }

  /// 切换整组分页器及其观察者。清空输入和换入新结果共用同一个移除入口。
  private func installPaginators(_ paginators: UnifiedPaginators?) {
    paginatorChanges?.cancel()
    installedPaginators?.stop(.retire)
    installedPaginators = paginators
    paginatorChanges = paginators?.changes.sink { [weak self] _ in self?.objectWillChange.send() }
  }

  func mapMediaToSubscribe(_ media: MediaInfo) -> Subscribe {
    return Subscribe(
      id: nil,
      name: media.title ?? "",
      year: media.year,
      type: media.subscriptionRequestType,
      season: media.season,
      poster: media.poster_path,
      state: "N",
      last_update: nil,
      tmdbid: media.tmdb_id,
      doubanid: media.douban_id,
      bangumiid: media.bangumi_id,
      anilistid: media.anilist_id,
      media_source: media.identity?.source,
      media_id: media.identity?.mediaId,
      best_version: nil,
      keyword: nil,
      total_episode: nil,
      start_episode: nil,
      lack_episode: nil,
      quality: nil,
      resolution: nil,
      effect: nil,
      include: nil,
      exclude: nil,
      sites: nil,
      downloader: nil,
      save_path: nil,
      filter_groups: nil,
      custom_words: nil,
      mediaid: media.apiMediaId
    )
  }

  // MARK: - 自定义过滤规则

  /// 应用自定义过滤规则
  private func applyCustomFilter(to contexts: [Context]) async throws -> [Context] {
    try await CustomFilterService.applyHardAndSoftFilter(
      to: contexts, using: apiService, caller: "SearchVM")
  }
}

// MARK: - 共享分页抓取代理

/// 两行共用上游页码。缓冲交接与分页器合并都在主 actor 上同步完成，网络请求仍异步合流。
@MainActor
final class SharedMediaFetcher {
  nonisolated deinit {}

  enum Category { case movie, tv }

  /// 已交给分页器但尚未接收的批次与后来取到的条目分开保存。
  /// 取消只会跳过 processor，下一次翻页会先收到原批次。
  @MainActor
  private final class RowBuffer {
    nonisolated deinit {}

    var queued: [MediaInfo] = []
    private(set) var pending: [MediaInfo] = []
    var servedFirstPage = false
    var seenKeys = Set<String>()

    func offer() -> [MediaInfo] {
      if pending.isEmpty {
        pending = queued
        queued = []
      }
      return pending
    }

    func merge(into items: inout [MediaInfo], batch: [MediaInfo]) -> Bool {
      // 正常翻页与跨行补回都在分页器确认接收后进入这里。整批重复也算已消费。
      let added = MediaInfo.deduplicate(batch, existingKeys: &seenKeys)
      items.append(contentsOf: added)
      pending = []
      return !added.isEmpty
    }
  }

  private let query: String
  private let source: MediaSearchSource?
  private let apiService: APIService
  private let movies = RowBuffer()
  private let tvShows = RowBuffer()
  private var apiPage = 0
  private var hasMore = true
  private var currentFetchTask: Task<Void, Error>?
  private var currentFetchTaskIdentity = 0

  init(query: String, source: MediaSearchSource?, apiService: APIService) {
    self.query = query
    self.source = source
    self.apiService = apiService
  }

  func makePaginator(for category: Category) -> Paginator<MediaInfo> {
    let buffer = category == .movie ? movies : tvShows
    return Paginator(
      apiService: apiService,
      threshold: 7,
      fetcher: { [self] _ in try await fetchPage(for: buffer) },
      processor: { items, batch in buffer.merge(into: &items, batch: batch) },
      imageWarmURLsProvider: { [apiService] item in
        [item.imageURLs(using: apiService).poster].compactMap { $0 }
      },
      onReset: { buffer.seenKeys.removeAll() }
    )
  }

  /// 只补已判终页或未正常完成的行，不能抢走另一行正在等待接收的批次。
  func refill(_ row: Paginator<MediaInfo>, for category: Category) {
    guard !row.isRetired, !row.isLoading, !row.isFirstLoading,
      !row.hasMore || row.hasError || row.lastLoadWasCancelled else { return }
    let buffer = category == .movie ? movies : tvShows
    let batch = buffer.offer()
    guard !batch.isEmpty else { return }
    row.adoptItems(batch, hasMore: hasMore || !buffer.queued.isEmpty)
  }

  func cancelInFlight() {
    currentFetchTask?.cancel()
    currentFetchTask = nil
  }

  private static let initialLookaheadPageLimit = 3
  /// 「最佳结果」只从首批结果里挑。后端默认每页 8 条，库里的片排在后面时根本进不了候选。
  private static let pageSize = 20

  private func fetchPage(for buffer: RowBuffer) async throws -> [MediaInfo] {
    try Task.checkCancellation()
    if !buffer.pending.isEmpty { return buffer.pending }

    // 各分类第一次只要有内容就交付。没有命中时，从共享首页再往后看至多三页。
    let firstPage = !buffer.servedFirstPage
    if firstPage, apiPage == 0, hasMore {
      try await fetchNextApiPage()
      try Task.checkCancellation()
    }
    buffer.servedFirstPage = true
    let minimumCount = firstPage ? 1 : 8
    let pageLimit = firstPage ? Self.initialLookaheadPageLimit : 5
    var fetched = 0
    while buffer.queued.count < minimumCount, hasMore, fetched < pageLimit {
      let previous = apiPage
      try await fetchNextApiPage()
      try Task.checkCancellation()
      guard apiPage > previous else { break }
      fetched += 1
    }
    return buffer.offer()
  }

  private func fetchNextApiPage() async throws {
    try Task.checkCancellation()
    if let task = currentFetchTask {
      try await task.value
      return
    }

    let localPage = apiPage + 1
    currentFetchTaskIdentity += 1
    let identity = currentFetchTaskIdentity

    let task = Task {
      // 无论成功或失败，都在完成时按 identity 退休自己的句柄；
      // 保证唤醒任何等待者之前 currentFetchTask 已清空，避免合流方
      // 重复 await 已完成任务导致游标不推进。
      defer {
        if self.currentFetchTaskIdentity == identity {
          self.currentFetchTask = nil
        }
      }
      try Task.checkCancellation()
      let newItems = try await apiService.searchMedia(
        query: query, page: localPage, count: Self.pageSize, source: source)
      try Task.checkCancellation()
      if newItems.isEmpty {
        self.hasMore = false
      } else {
        self.appendAllItems(newItems)
        self.apiPage = localPage
      }
    }

    self.currentFetchTask = task
    try await task.value
  }

  private func appendAllItems(_ items: [MediaInfo]) {
    for item in items {
      if item.type == "电影" {
        movies.queued.append(item)
      } else if item.type == "电视剧" {
        tvShows.queued.append(item)
      }
    }
  }
}
