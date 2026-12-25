import Foundation

// MARK: - 已下载的集

/// 一条剧集订阅里哪些集已经下载。
///
/// 后端按集记下的只有这条订阅自己下载的集（`note`、洗版的 `episode_priority`）；订阅之前媒体库里就有的、手动下载的
/// 只体现在缺失集数上。两边对不上时 `isExact` 为 false，不能再按集号下结论。
nonisolated struct SubscriptionEpisodeProgress: Equatable, Sendable {
  let start: Int
  let total: Int?
  /// 已完成集数，起始集之前的也算在内，和 Web 的进度相同。
  let completed: Int?
  let recorded: Set<Int>
  let isExact: Bool

  init(_ subscribe: Subscribe) {
    let start = max(1, subscribe.start_episode ?? 1)
    let total = subscribe.total_episode.flatMap { $0 > 0 ? $0 : nil }
    var recorded = Set<Int>()
    if case .array(let values)? = subscribe.note {
      for value in values {
        switch value {
        case .int(let number): recorded.insert(number)
        case .string(let text): Int(text).map { _ = recorded.insert($0) }
        default: break
        }
      }
    }
    for (episode, priority) in subscribe.episode_priority ?? [:] where priority > 0 {
      if let number = Int(episode) { recorded.insert(number) }
    }
    recorded = recorded.filter { $0 >= start && $0 <= total ?? .max }
    let completed = total.flatMap { total in
      subscribe.lack_episode.map { min(max(total - $0, 0), total) }
    }
    self.start = start
    self.total = total
    self.recorded = recorded
    self.completed = completed
    isExact = completed.map { $0 <= recorded.count + min(start - 1, total ?? 0) } ?? true
  }

  /// 对不上号时，已完成集数以内的也按有了算：宁可少报一次，也不把库里有的集说成没下到。
  func has(_ episode: Int) -> Bool {
    if recorded.contains(episode) { return true }
    guard !isExact, let completed else { return false }
    return episode <= completed
  }

  func covers(_ episode: Int) -> Bool { episode >= start && episode <= total ?? .max }

  /// 「7/12 集」；总集数未知时为空。
  var text: String? {
    guard let total, let completed else { return nil }
    return "\(completed)/\(total) 集"
  }

  /// 要的集都已有任意版本。总集数未知时不下结论。
  var isComplete: Bool {
    guard let total, let completed else { return false }
    return completed >= total
  }
}

nonisolated extension Subscribe {
  /// 洗版的电影已经下载过一个版本。普通电影下载后订阅就完成了，不会还在列表里。
  var hasMovieVersion: Bool { (current_priority ?? 0) > 0 && (best_version ?? 0) > 0 }
}

// MARK: - 下载任务

/// 下载器里的一个任务，只解码用来对订阅的字段。
nonisolated struct SubscriptionDownloadTask: Decodable, Equatable, Sendable {
  let title: String?
  let mediaType: String?
  let identity: MediaIdentity?
  /// 任务里的季；认不出时为空。
  let seasons: Set<Int>
  /// 任务里的集；整季或认不出时为空。
  let episodes: [ClosedRange<Int>]
  let progress: Double?
  let size: Double?
  let isPaused: Bool
  let timeLeft: String?

  private enum CodingKeys: String, CodingKey {
    case media, progress, size, state, selected_size, left_time
  }
  private enum MediaKeys: String, CodingKey { case type, title, season, episode, media_source, media_id, tmdbid }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    // 没有媒体信息的任务对不上任何订阅。
    let media = try container.nestedContainer(keyedBy: MediaKeys.self, forKey: .media)
    title = try? media.decodeIfPresent(String.self, forKey: .title)
    mediaType = try? media.decodeIfPresent(String.self, forKey: .type)
    identity = MediaIdentifier.resolve(
      source: try? media.decodeIfPresent(String.self, forKey: .media_source),
      mediaId: try? media.decodeIfPresent(String.self, forKey: .media_id),
      tmdbId: try? media.decodeIfPresent(Int.self, forKey: .tmdbid))
    seasons = Self.seasons(in: try? media.decodeIfPresent(JSONValue.self, forKey: .season))
    episodes = (try? media.decodeIfPresent(String.self, forKey: .episode))
      .flatMap { EpisodeNumberText.ranges(in: $0, prefix: "E", single: false) } ?? []
    progress = try? container.decodeIfPresent(Double.self, forKey: .progress)
    size = (try? container.decodeIfPresent(Double.self, forKey: .selected_size))
      ?? (try? container.decodeIfPresent(Double.self, forKey: .size))
    isPaused = (try? container.decodeIfPresent(String.self, forKey: .state))?.lowercased().contains("paused") == true
    timeLeft = trimmedNonEmpty([try? container.decodeIfPresent(String.self, forKey: .left_time)])
  }

  /// 下载列表里的一条：无媒体信息的手动种子合法跳过，非对象或损坏的媒体字段才算解码失败。
  nonisolated struct Entry: Decodable, Sendable {
    let task: SubscriptionDownloadTask?

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      if try !container.contains(.media) || container.decodeNil(forKey: .media) {
        task = nil
      } else {
        task = try SubscriptionDownloadTask(from: decoder)
      }
    }
  }

  /// `"S01"`、`"S01-S03"`、`1`、`[1, 2]` 都出现过。
  static func seasons(in value: JSONValue?) -> Set<Int> {
    switch value {
    case .int(let season): return [season]
    case .array(let values): return values.reduce(into: []) { $0.formUnion(seasons(in: $1)) }
    case .string(let text):
      let numbers = text.split(whereSeparator: { !$0.isNumber }).compactMap { Int($0) }
      guard text.contains("-"), let first = numbers.first, let last = numbers.last, first < last, last - first < 100
      else { return Set(numbers) }
      return Set(first...last)
    default: return []
    }
  }

  /// 不看是谁下的：媒体库是共用的，家里别人手动补下的集同样算这条订阅在下载。
  /// 试看只要一集，同一季别的集在下载不算它的。
  func belongs(to subscribe: Subscribe) -> Bool {
    if let mediaType, mediaType != subscribe.type { return false }
    if let identity, let target = subscribe.identity, identity.source == target.source {
      guard identity.mediaId == target.mediaId else { return false }
    } else {
      guard let title, title == subscribe.name else { return false }
    }
    guard subscribe.type == "电视剧" else { return true }
    if let season = subscribe.season, !seasons.isEmpty, !seasons.contains(season) { return false }
    guard subscribe.hasEpisodeTrialMarker, let episode = subscribe.start_episode, !episodes.isEmpty else { return true }
    return episodes.contains { $0.contains(episode) }
  }
}

nonisolated struct SubscriptionDownloadProgress: Equatable, Sendable {
  /// 0–100 的整数；下载器没给进度时为空。
  let percent: Int?
  let isPaused: Bool
  /// 只有一个任务时才有，几个任务的剩余时间没法合成一个。
  let timeLeft: String?

  init?(_ tasks: [SubscriptionDownloadTask]) {
    guard !tasks.isEmpty else { return nil }
    let known = tasks.filter { $0.progress != nil }
    let weighted = known.allSatisfy { ($0.size ?? 0) > 0 }
    let totalWeight = known.reduce(0) { $0 + (weighted ? $1.size ?? 0 : 1) }
    percent = known.isEmpty
      ? nil
      : Int(known.reduce(0) { $0 + ($1.progress ?? 0) * (weighted ? $1.size ?? 0 : 1) } / totalWeight)
        .clamped(to: 0...100)
    isPaused = tasks.allSatisfy(\.isPaused)
    timeLeft = tasks.count == 1 && !isPaused ? tasks[0].timeLeft.map(Self.readable) : nil
  }

  /// 后端写成「2时10分5秒」，长时间的不需要秒。
  static func readable(_ text: String) -> String {
    let withoutSeconds = text.contains("分") || text.contains("时")
      ? text.replacing(#/\d+秒$/#, with: "") : text
    return withoutSeconds
      .replacing(#/(\d+)(时|分|秒)/#) { "\($0.output.1) \($0.output.2 == "时" ? "小时" : String($0.output.2)) " }
      .trimmingCharacters(in: .whitespaces)
  }
}

// MARK: - 状态

/// 播出过却没下载到的集。集号对不上时只有数量，不列集号。
nonisolated struct SubscriptionMissingEpisodes: Equatable, Sendable {
  let numbers: [Int]
  let isExact: Bool
}

nonisolated extension SubscriptionMissingEpisodes {
  /// 电影、没有缺集和读不到更新日期时为空。
  init?(of subscribe: Subscribe, airings: SubscriptionAirings, now: Date) {
    guard subscribe.type == "电视剧", case .loaded(let all) = airings, let own = subscribe.id.flatMap({ all[$0] }),
      let missing = SubscriptionSchedule(
        airings: own, progress: SubscriptionEpisodeProgress(subscribe), today: SubscriptionCalendarClock.key(for: now)
      ).missing
    else { return nil }
    self = missing
  }
}

/// 一条订阅现在怎么样，卡片左下角、摘要和状态面板共用。
nonisolated enum SubscriptionStatus: Equatable, Sendable {
  /// 播出过的集没下到（`missing`），或最近一次搜索没有下载到东西。
  case noResource(missing: SubscriptionMissingEpisodes?)
  case searchFailed(reason: String?)
  case searching
  /// `resumesAt`：站点暂时不能搜，要等到这个时间。
  case queued(resumesAt: Date?)
  case downloading(SubscriptionDownloadProgress)
  /// 已交给下载器，但读不到下载进度。
  case submitted
  /// 播出过的都下好了，在等下一次更新或上映。`day` 是「今天」「周二」这种叫法。
  case upcoming(day: String, episodes: [Int])
  case paused
  /// 剧集信息还不完整，MoviePilot 暂不把它算作完成。
  case pending
  /// 判断不了缺什么；`hasVersion` 是洗版订阅已有一个版本、在等更好的。
  case waiting(hasVersion: Bool)
  /// 更新日期还没读到，先不下结论。
  case checking
  /// 已移到历史，下载器里也没有它的任务。`knowsDownloads` 为 false 是读不到下载列表，可能还没下完。
  case completed(knowsDownloads: Bool)

  /// 摘要里除「全部」外的四格，每个状态只归一格。
  enum Group: CaseIterable, Hashable, Sendable {
    case noResource, active, waiting, paused

    var title: String {
      switch self {
      case .noResource: "没有合适资源"
      case .active: "搜索和下载"
      case .waiting: "等待中"
      case .paused: "暂停和待定"
      }
    }
  }

  var group: Group {
    switch self {
    case .noResource, .searchFailed: .noResource
    case .searching, .queued, .downloading, .submitted: .active
    case .upcoming, .waiting, .checking, .completed: .waiting
    case .paused, .pending: .paused
    }
  }

  /// 需要用户留意，用橙色。
  var needsAttention: Bool { group == .noResource }

  /// 左下角的文字；还不能下结论时不写。
  func text(isMovie: Bool) -> String? {
    switch self {
    case .noResource: return "没有合适资源"
    case .searchFailed: return "搜索失败"
    case .searching: return "搜索中"
    case .queued: return "排队中"
    case .downloading(let progress):
      return (progress.isPaused ? "下载暂停" : "下载中") + (progress.percent.map { " \($0)%" } ?? "")
    case .submitted: return "已添加下载"
    case .upcoming(let day, _): return day + (isMovie ? "上映" : "更新")
    case .paused: return "已暂停"
    case .pending: return "待定"
    case .waiting: return "等待资源"
    case .completed(knowsDownloads: true): return "已完成"
    case .checking, .completed: return nil
    }
  }

  // MARK: 判定

  /// 历史里的订阅只看下载器里还有没有它的任务：交给下载器就算订阅完成，可能还没下完。
  static func resolve(history subscribe: Subscribe, downloads: [SubscriptionDownloadTask]?) -> SubscriptionStatus {
    guard let downloads else { return .completed(knowsDownloads: false) }
    return SubscriptionDownloadProgress(downloads.filter { $0.belongs(to: subscribe) }).map { .downloading($0) }
      ?? .completed(knowsDownloads: true)
  }

  /// 本机正在试看的订阅由 TV 一直暂停着，只搜索一次，搜完就结束：不能写成「已暂停」，也不看更新日期。
  static func resolve(trial subscribe: Subscribe, downloads: [SubscriptionDownloadTask]?, now: Date) -> SubscriptionStatus {
    if let progress = SubscriptionDownloadProgress(downloads?.filter { $0.belongs(to: subscribe) } ?? []) {
      return .downloading(progress)
    }
    let search = subscribe.execution_status?.outcome
    if let running = running(search, now: now) { return running }
    switch search {
    case .failed(let reason): return .searchFailed(reason: reason)
    case .finished(let submitted?): return submitted > 0 ? .submitted : .noResource(missing: nil)
    // 刚建好，马上就会开始搜索；旧版没有添加数，也不下结论。
    default: return .searching
    }
  }

  private static func running(_ search: SubscribeExecutionStatus.Outcome?, now: Date) -> SubscriptionStatus? {
    guard case .running(let resumesAt, let isQueued)? = search else { return nil }
    let waitsForSite = resumesAt.map { $0.timeIntervalSince(now) > 120 } ?? false
    return isQueued || waitsForSite ? .queued(resumesAt: waitsForSite ? resumesAt : nil) : .searching
  }

  /// 从上到下，先符合的先用。`downloads` 为空表示读不到下载列表。
  /// `movieDateIsDigitalRelease` 仅在后端 `>= v3.3.6` 时为 true；更低版本的电影日历是院线首映日，不据此判没有合适资源。
  static func resolve(
    _ subscribe: Subscribe, downloads: [SubscriptionDownloadTask]?, airings: SubscriptionAirings, now: Date,
    movieDateIsDigitalRelease: Bool = true
  ) -> SubscriptionStatus {
    if subscribe.state == "S" { return .paused }
    if let progress = SubscriptionDownloadProgress(downloads?.filter { $0.belongs(to: subscribe) } ?? []) {
      return .downloading(progress)
    }
    if subscribe.state == "P" { return .pending }

    let search = subscribe.execution_status?.outcome
    if let running = running(search, now: now) { return running }

    let isMovie = subscribe.type != "电视剧"
    let progress = SubscriptionEpisodeProgress(subscribe)
    let hasVersion = isMovie ? subscribe.hasMovieVersion : progress.isComplete
    // 刚建好、还没轮到第一次搜索。
    let isUntouched = subscribe.state == "N" && search == nil

    var mayLackAired = false
    switch airings {
    case .loading: return .checking
    case .unavailable, .failed: break
    case .loaded(let all):
      // 列表比更新日期新：这条还没查过。
      guard let own = subscribe.id.flatMap({ all[$0] }) else { return .checking }
      let schedule = SubscriptionSchedule(
        airings: own, progress: isMovie ? nil : progress, today: SubscriptionCalendarClock.key(for: now),
        movieDateIsDigitalRelease: movieDateIsDigitalRelease)
      if schedule.hasOverdue, !hasVersion, !isUntouched {
        // 站点都连不上时不能说成没有资源。
        if case .failed(let reason)? = search { return .searchFailed(reason: reason) }
        return .noResource(missing: schedule.missing)
      }
      if downloads == nil, case .finished(let submitted?)? = search, submitted > 0 { return .submitted }
      if let next = schedule.next { return .upcoming(day: next.day, episodes: next.episodes) }
      mayLackAired = !schedule.hasAllAired
    }

    switch search {
    case .failed(let reason): return .searchFailed(reason: reason)
    case .finished(let submitted?) where submitted > 0: return downloads == nil ? .submitted : .waiting(hasVersion: hasVersion)
    // 读不到更新日期时，「没搜到」也可能只是还没播，不报成问题。
    case .finished(0?) where mayLackAired && !hasVersion: return .noResource(missing: nil)
    default: return .waiting(hasVersion: hasVersion)
    }
  }
}

/// 把一条订阅的更新日期和已下载的集对到一起。
private nonisolated struct SubscriptionSchedule {
  /// 昨天或更早就该有、现在还没有。
  let hasOverdue: Bool
  /// 查到了播出日期，播出过的也都有了，剩下的还没定档。一个日期都没查到时为 false：可能早就播完了。
  let hasAllAired: Bool
  let missing: SubscriptionMissingEpisodes?
  let next: (day: String, episodes: [Int])?

  /// `progress` 为空表示电影：订阅还在就是没下到。
  init(
    airings: [SubscriptionAiring], progress: SubscriptionEpisodeProgress?, today: String,
    movieDateIsDigitalRelease: Bool = true
  ) {
    guard let progress else {
      let upcoming = airings.first { $0.date >= today }
      next = upcoming.map { (SubscriptionCalendarClock.upcomingText($0.date, today: today), []) }
      // 低于 v3.3.6 的电影日期是院线首映日：刚上映还没有数字片源，不按逾期也不因搜到 0 个误报没有合适资源。
      hasOverdue = movieDateIsDigitalRelease && upcoming == nil && !airings.isEmpty
      hasAllAired = !movieDateIsDigitalRelease && upcoming == nil && !airings.isEmpty
      missing = nil
      return
    }

    let covered = airings.map { SubscriptionAiring(date: $0.date, episodes: $0.episodes.filter(progress.covers)) }
    let upcoming = covered.filter { $0.date >= today && !$0.episodes.isEmpty }
    let aired = covered.filter { $0.date < today }.flatMap(\.episodes)
    // 接口只给一段日期内的集。下一次更新之前的都播过了，所以更早的缺集也算得出来。
    let lastAired = upcoming.flatMap(\.episodes).min().map { $0 - 1 } ?? aired.max() ?? 0
    let missingNumbers = progress.start <= lastAired
      ? (progress.start...lastAired).filter { !progress.has($0) } : []
    hasOverdue = !missingNumbers.isEmpty
    hasAllAired = missingNumbers.isEmpty && covered.contains { !$0.episodes.isEmpty }
    missing = missingNumbers.isEmpty
      ? nil : SubscriptionMissingEpisodes(numbers: missingNumbers, isExact: progress.isExact)
    next = upcoming.lazy.compactMap { airing -> (String, [Int])? in
      let wanted = airing.episodes.filter { !progress.has($0) }
      guard !wanted.isEmpty else { return nil }
      return (SubscriptionCalendarClock.upcomingText(airing.date, today: today), wanted.sorted())
    }.first
  }
}

// MARK: - 最近一次搜索

extension SubscribeExecutionStatus {
  /// 最近一次搜索到了哪一步。
  nonisolated enum Outcome: Equatable, Sendable {
    case running(resumesAt: Date?, isQueued: Bool)
    /// 搜完了。`submitted` 是添加的下载数，旧版 MoviePilot 不提供时为空，不能当成 0。
    case finished(submitted: Int?)
    case failed(reason: String?)
  }

  /// 与 Web 的 `subscriptionExecutionStage` 相同：结束了以 `state` 为准，进行中以 `phase` 为准，
  /// 免得残留的阶段把结束的搜索说成进行中。取消和跳过不说明任何事，返回空。
  nonisolated var outcome: Outcome? {
    switch state {
    case nil, "cancelled", "skipped": return nil
    case "completed": return .finished(submitted: submitted_count)
    case "failed": return .failed(reason: trimmedNonEmpty([error]))
    default: break
    }
    let resumesAt = next_run_at.flatMap(SubscriptionActivityEvent.date(from:))
    switch phase ?? state {
    case "queued", "scheduled", "waiting_subscription": return .running(resumesAt: resumesAt, isQueued: true)
    case "waiting_site_budget": return .running(resumesAt: resumesAt, isQueued: false)
    default: return .running(resumesAt: nil, isQueued: false)
    }
  }
}

// MARK: - 摘要和筛选

nonisolated enum SubscriptionTypeFilter: CaseIterable, Hashable, Sendable {
  case all, tv, movie

  var title: String {
    switch self {
    case .all: "全部类型"
    case .tv: "电视剧"
    case .movie: "电影"
    }
  }

  func matches(_ subscribe: Subscribe) -> Bool {
    switch self {
    case .all: true
    case .tv: subscribe.type == "电视剧"
    case .movie: subscribe.type == "电影"
    }
  }
}

/// 筛选栏右边两个菜单选了什么，「订阅」和「历史」各有一份。
nonisolated struct SubscriptionFilter: Equatable, Sendable {
  var type = SubscriptionTypeFilter.all
  /// 只看这个人加的；空表示所有人。
  var subscriber: String?

  func matches(_ subscribe: Subscribe) -> Bool { type.matches(subscribe) && isBySubscriber(subscribe) }

  private func isBySubscriber(_ subscribe: Subscribe) -> Bool {
    subscriber == nil || SubscriberBadges.name(of: subscribe) == subscriber
  }

  /// 选的人或类型没有内容了就回到全部：菜单会跟着收起，不能停在空列表上。
  func resolved(in cards: [SubscriptionCardItem], hasBothTypes: Bool) -> Self {
    var filter = self
    let names = Set(cards.compactMap { SubscriberBadges.name(of: $0.subscribe) })
    if let subscriber, names.count < 2 || !names.contains(subscriber) { filter.subscriber = nil }
    if !hasBothTypes || !cards.contains(where: { filter.matches($0.subscribe) }) { filter.type = .all }
    return filter
  }

  /// 选中的人有的类型，类型菜单只列这些。
  func types(in cards: [SubscriptionCardItem]) -> [SubscriptionTypeFilter] {
    SubscriptionTypeFilter.allCases.filter { type in
      type == .all || cards.contains { type.matches($0.subscribe) && isBySubscriber($0.subscribe) }
    }
  }
}

/// 网格里的一张订阅卡，历史里的也用它。
nonisolated struct SubscriptionCardItem: Identifiable, Equatable, Sendable {
  let subscribe: Subscribe
  let status: SubscriptionStatus
  /// 本机正在试看的订阅。
  let trial: EpisodeTrialState?
  /// 历史里的才有。
  var history: SubscriptionHistoryRecord? = nil
  /// 历史里的是哪天完成的：「昨天」「3 天前」。
  var completedText: String? = nil

  var id: String {
    if let history { return "history-\(history.id)" }
    return SubscribeFocusID.value(for: subscribe.id) ?? "\(subscribe.type)-\(subscribe.name)-\(subscribe.season ?? 0)"
  }

  /// 试看用的临时订阅一直在找资源，不参与「没有合适资源」的提醒。
  var group: SubscriptionStatus.Group { trial == nil ? status.group : .active }

  var isMovie: Bool { subscribe.type != "电视剧" }

  /// 历史里的只看标记，不管是哪台设备试看的；还在订阅里的只有本机的算，别的设备留下的按普通订阅显示。
  var isTrial: Bool { history == nil ? trial != nil : subscribe.hasEpisodeTrialMarker }

  /// 海报左上角：试看写字，其余用图标标电影还是电视剧。
  var typeText: String { isTrial ? "试看" : subscribe.type }

  /// 「第 1 季」；试看写到哪一集：「第 2 季第 5 集」。
  var seasonText: String? {
    (isTrial ? subscribe.episodeTrialTargetText : nil) ?? subscribe.season.map { "第 \($0) 季" }
  }

  /// 标题下的一行：剧集写季和进度，试看只写哪一集，电影写年份；历史里的再写哪天完成的。
  var subtitle: String? {
    let parts = (isMovie
      ? [trimmedNonEmpty([subscribe.year]), completedText]
      : [seasonText, isTrial ? nil : SubscriptionEpisodeProgress(subscribe).text, completedText])
      .compactMap { $0 }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }
}

nonisolated extension SubscriptionCardItem {
  init(history record: SubscriptionHistoryRecord, downloads: [SubscriptionDownloadTask]?, today: String) {
    self.init(
      subscribe: record.subscribe, status: .resolve(history: record.subscribe, downloads: downloads), trial: nil,
      history: record, completedText: record.completedDay.map { SubscriptionCalendarClock.agoText($0, today: today) })
  }

  var historyGroup: SubscriptionHistoryGroup { isTrial ? .trial : .subscription }
}

/// 历史的两栏。试看下完就算完成，每试看一集都会留下一条，混在一起会把真正的订阅淹没。
nonisolated enum SubscriptionHistoryGroup: CaseIterable, Hashable, Sendable {
  case subscription, trial

  var title: String {
    switch self {
    case .subscription: "订阅"
    case .trial: "试看"
    }
  }
}

/// 页面顶部的一行摘要，也是筛选：每一格写一类有几部。
nonisolated struct SubscriptionSummary<Group: Hashable & Sendable>: Equatable, Sendable {
  struct Tile: Identifiable, Equatable, Sendable {
    let group: Group
    let title: String
    let count: Int
    var needsAttention = false

    var id: Group { group }
  }

  /// 第一格一直在，其余的有内容才有。
  let tiles: [Tile]
  /// 右边两个菜单选中的，已经去掉没有内容的。
  let filter: SubscriptionFilter
  /// 类型菜单的选项；两种类型都有才需要这个菜单，否则为空。
  let types: [SubscriptionTypeFilter]

  /// `tiles` 按筛选后的卡片数出每一格。
  fileprivate init(
    cards: [SubscriptionCardItem], filter: SubscriptionFilter, tiles: ([SubscriptionCardItem]) -> [Tile]
  ) {
    let movieCount = cards.count(where: \.isMovie)
    let hasBothTypes = movieCount > 0 && movieCount < cards.count
    let filter = filter.resolved(in: cards, hasBothTypes: hasBothTypes)
    self.filter = filter
    types = hasBothTypes ? filter.types(in: cards) : []
    let tiles = tiles(cards.filter { filter.matches($0.subscribe) })
    self.tiles = tiles.prefix(1) + tiles.dropFirst().filter { $0.count > 0 }
  }
}

/// 空表示「全部」。
typealias SubscriptionListSummary = SubscriptionSummary<SubscriptionStatus.Group?>
typealias SubscriptionHistorySummary = SubscriptionSummary<SubscriptionHistoryGroup>

nonisolated extension SubscriptionListSummary {
  static var empty: Self { Self(cards: [], filter: .init()) }

  init(cards: [SubscriptionCardItem], filter: SubscriptionFilter) {
    self.init(cards: cards, filter: filter) { cards in
      [Tile(group: nil, title: "全部", count: cards.count)]
        + SubscriptionStatus.Group.allCases.map { group in
          Tile(
            group: group, title: group.title, count: cards.count { $0.group == group },
            needsAttention: group == .noResource)
        }
    }
  }
}

nonisolated extension SubscriptionHistorySummary {
  static var empty: Self { Self(history: [], filter: .init()) }

  init(history: [SubscriptionCardItem], filter: SubscriptionFilter) {
    self.init(cards: history, filter: filter) { cards in
      SubscriptionHistoryGroup.allCases.map { group in
        Tile(group: group, title: group.title, count: cards.count { $0.historyGroup == group })
      }
    }
  }
}
