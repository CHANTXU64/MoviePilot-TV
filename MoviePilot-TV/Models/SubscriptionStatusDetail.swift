import Foundation

// MARK: - 结论

/// 状态面板左栏的结论：一句话说现在怎么样，再用一两行说原因和接下来会怎样。
nonisolated struct SubscriptionStatusExplanation: Equatable, Sendable {
  let headline: String
  let detail: String

  /// 面板开着时订阅从列表里消失。
  static let gone = SubscriptionStatusExplanation(headline: "已不在订阅里", detail: "可能已经完成，或者在别处取消了。")

  init(headline: String, detail: String) {
    self.headline = headline
    self.detail = detail
  }

  /// `latestSearch` 只用来补充「找到过几个、都不合适」。
  init(_ card: SubscriptionCardItem, latestSearch: SubscriptionActivityEvent?) {
    let status = card.status
    headline = switch status {
    case .searching: "正在搜索"
    case .queued: "排队等待搜索"
    case .upcoming(_, let episodes) where !episodes.isEmpty:
      (status.text(isMovie: false) ?? "") + SubscriptionEpisodeText.list(episodes)
    case .checking: "正在读取更新日期"
    case .completed: "订阅已完成"
    default: status.text(isMovie: card.isMovie) ?? ""
    }
    detail = switch status {
    case .noResource(let missing): Self.noResource(missing, latestSearch: latestSearch)
    case .searchFailed(let reason): reason ?? "可以再搜索一次。"
    case .searching: "MoviePilot 正在搜索站点。"
    case .queued(let resumesAt?):
      "站点暂时不能搜索，\(SubscriptionCalendarClock.timeText(resumesAt)) 后会自动继续。"
    case .queued: "前面还有别的订阅在搜索，排到后会自动开始。"
    case .downloading(let progress) where progress.isPaused: "下载器里的任务已暂停，继续下载后才会入库。"
    case .downloading(let progress): (progress.timeLeft.map { "还剩 \($0)。" } ?? "") + "下载完成后会自动整理入库。"
    case .submitted: "资源已经交给下载器，现在看不到下载进度。"
    case .upcoming: Self.upcoming(card)
    case .paused: "已暂停自动搜索。手动搜索仍可下载，已有下载不受影响。"
    case .pending: "剧集信息还不完整，暂时不会算作完成。有资源仍会下载。"
    case .waiting(hasVersion: true):
      (card.subscribe.best_version ?? 0) > 0
        ? "已经下载了一个版本，正在等更好的版本。" : "要的集都已下载，有新的集会自动下载。"
    case .waiting: (Self.unsuitable(latestSearch) ?? "") + "有合适的资源后会自动下载。"
    case .checking: "第一次要逐部查询，可能要等一两分钟。"
    case .completed(knowsDownloads: true): "没有正在下载的任务了，整理入库后就可以看。"
    case .completed: "资源已经交给下载器，现在看不到下载进度。"
    }
  }

  private static func upcoming(_ card: SubscriptionCardItem) -> String {
    let progress = SubscriptionEpisodeProgress(card.subscribe, obtained: card.obtainedEpisodes)
    let ready = !card.isMovie && card.subscribe.state != "N" && progress.isExact && (progress.completed ?? 0) > 0
    return ready ? "已播出的集都已下载。有资源后会自动下载。" : "有资源后会自动下载。"
  }

  private static func noResource(
    _ missing: SubscriptionMissingEpisodes?, latestSearch: SubscriptionActivityEvent?
  ) -> String {
    var sentences: [String] = []
    if let missing {
      let episodes = switch missing {
      case .exact(let numbers): SubscriptionEpisodeText.list(numbers)
      case .atLeast(let count, _): "至少有 \(count) 集"
      }
      sentences.append("\(episodes)已经播出，还没有下载到。")
    }
    if let unsuitable = unsuitable(latestSearch) {
      sentences.append(unsuitable)
    } else if missing == nil {
      sentences.append("还没有找到可以下载的资源。")
    }
    return (sentences + ["MoviePilot 会继续自动检查。"]).joined()
  }

  private static func unsuitable(_ search: SubscriptionActivityEvent?) -> String? {
    search?.unsuitableCount.map { "最近一次搜索找到 \($0) 个资源，都不符合订阅条件。" }
  }
}

nonisolated enum SubscriptionEpisodeText {
  /// 「第 6 集」「第 1–3、5 集」；段数太多时只写前三段和总数。
  static func list(_ episodes: [Int]) -> String {
    let texts = ranges(episodes, separator: "–", shortest: 3)
    guard texts.count > 3 else { return "第 \(texts.joined(separator: "、")) 集" }
    return "第 \(texts.prefix(3).joined(separator: "、")) 集等 \(episodes.count) 集"
  }

  /// 连着 `shortest` 集以上写成一段：「1–3」「5」，不够的分开写。
  static func ranges(_ episodes: [Int], separator: String, shortest: Int) -> [String] {
    segments(episodes, shortest: shortest).map { text($0, separator: separator) }
  }

  static func text(_ segment: ClosedRange<Int>, separator: String) -> String {
    segment.count == 1 ? "\(segment.lowerBound)" : "\(segment.lowerBound)\(separator)\(segment.upperBound)"
  }

  static func segments(_ episodes: [Int], shortest: Int) -> [ClosedRange<Int>] {
    var ranges: [ClosedRange<Int>] = []
    for episode in episodes.sorted() {
      if let last = ranges.last, episode <= last.upperBound + 1 {
        ranges[ranges.count - 1] = last.lowerBound...max(last.upperBound, episode)
      } else {
        ranges.append(episode...episode)
      }
    }
    return ranges.flatMap { range in
      range.count >= shortest ? [range] : range.map { $0...$0 }
    }
  }
}

// MARK: - 剧集格子

/// 状态面板里每集一格：下了没有、播了没有。集数太多时格子只列最近两行，缺的集另外列出来。
nonisolated struct SubscriptionEpisodeGrid: Equatable, Sendable {
  enum State: Equatable, Sendable {
    case obtained
    /// 昨天或更早播出，还没下载到。
    case overdue
    case airingToday
    /// 还没播，或不知道哪天播。
    case upcoming
  }

  struct Cell: Identifiable, Equatable, Sendable {
    let id: Int
    let state: State
  }

  /// 集数太多时单独列出的缺集，连着的合成一段，最多两行。
  struct Missing: Equatable, Sendable {
    let episodes: [Int]
    let rows: [[ClosedRange<Int>]]
    /// 两行放不下的集数。
    let hiddenCount: Int

    /// 最后一行放不下时，留给「还有 N 集」的格数。
    static let moreSpan = 2
    private static let maxRows = 2

    /// 一段占几格：单独一集一格，「700–703」两格。
    static func span(_ segment: ClosedRange<Int>) -> Int { segment.count == 1 ? 1 : 2 }

    init(_ episodes: [Int], columns: Int) {
      var rows: [[ClosedRange<Int>]] = []
      var used = columns
      for segment in SubscriptionEpisodeText.segments(episodes, shortest: 3) {
        let span = Self.span(segment)
        if used + span > columns {
          rows.append([])
          used = 0
        }
        rows[rows.count - 1].append(segment)
        used += span
      }
      if rows.count > Self.maxRows {
        rows.removeSubrange(Self.maxRows...)
        while rows[rows.count - 1].map(Self.span).reduce(0, +) > columns - Self.moreSpan {
          rows[rows.count - 1].removeLast()
        }
      }
      self.episodes = episodes
      self.rows = rows
      hiddenCount = episodes.count - rows.joined().map(\.count).reduce(0, +)
    }
  }

  let cells: [Cell]
  /// 一行几格。集数多的剧集号有四位数，少放两格才不挤。
  let columns: Int
  /// 集数太多，格子只列最近两行。
  let isPartial: Bool
  /// 只在格子列不全、又有缺集时才有。
  let missing: Missing?

  /// 不超过这么多集就全部列出，一屏看得完。
  private static let limit = 60

  /// `obtained` 是后端按文件核对出的集；订阅记录对不上号又没核对出额外的已下载集时返回空，不画猜的格子。
  /// `missing` 按订阅的更新日期算出：查不到播出日期的集按它判断播没播，和左栏说的缺集一致。
  init?(
    _ subscribe: Subscribe, airDates: [Int: String], obtained: Set<Int>?, missing: SubscriptionMissingEpisodes? = nil,
    today: String
  ) {
    let progress = SubscriptionEpisodeProgress(subscribe, obtained: obtained)
    guard subscribe.type == "电视剧", let total = progress.total, progress.start <= total,
      progress.isExact || progress.isComplete
    else { return nil }
    let lastAired = missing?.lastAired ?? 0
    let all = (progress.start...total).map { episode -> Cell in
      if progress.has(episode) {
        return Cell(id: episode, state: .obtained)
      }
      guard let date = airDates[episode], !date.isEmpty else {
        return Cell(id: episode, state: episode <= lastAired ? .overdue : .upcoming)
      }
      return Cell(id: episode, state: date < today ? .overdue : date == today ? .airingToday : .upcoming)
    }
    guard all.count > Self.limit else {
      cells = all
      columns = 12
      isPartial = false
      self.missing = nil
      return
    }
    let columns = 10
    // 从整行开始列：最近播出的一集落在两行中间，它前面至少还有四集；都播完了就是最后两行。
    let latest = all.lastIndex { $0.state != .upcoming } ?? 0
    let lastRow = (all.count - 1) / columns
    let firstRow = min(max(0, latest - 4) / columns, lastRow - 1)
    cells = Array(all[(firstRow * columns)..<min(all.count, (firstRow + 2) * columns)])
    self.columns = columns
    isPartial = true
    let overdue = all.filter { $0.state == .overdue }.map(\.id)
    self.missing = overdue.isEmpty ? nil : Missing(overdue, columns: columns)
  }
}
