import SwiftUI

/// 订阅状态面板：左栏说这部现在怎么样、能做什么，右栏是依据（每集情况和最近活动）。
/// 版式和单集面板一致。开着时跟着订阅列表的刷新变化。历史里的订阅也用它，左栏换成重新订阅和删除记录。
struct SubscriptionStatusSheet: View {
  enum Action: Hashable {
    case search, detail, edit, toggle, resubscribe, deleteRecord
  }

  @ObservedObject var viewModel: SubscriptionsViewModel
  @ObservedObject var history: SubscriptionHistoryViewModel
  /// 打开时的卡片；之后以列表里最新的为准。
  let card: SubscriptionCardItem
  let onDetail: () -> Void
  let onEdit: () -> Void
  let onDeleteRecord: () -> Void

  @Environment(\.dismiss) private var dismiss
  @StateObject private var model: SubscriptionStatusSheetViewModel
  /// 打开时定下的按钮顺序：状态变化时按钮不换位置，焦点不会跳走。
  @State private var actions: [Action]
  @State private var runningAction: Action?
  @State private var failure: String?
  @State private var deletingCard: SubscriptionCardItem?
  @State private var activityRetryCount = 0
  @FocusState private var focusedAction: Action?
  /// 右栏一屏放不下。
  @State private var evidenceOverflows = false
  @Environment(\.accessibilityVoiceOverEnabled) private var isVoiceOverOn

  static let sidebarWidth: CGFloat = 380
  static let detailLineLimit = 5

  private let subscriber: String?

  init(
    apiService: APIService, viewModel: SubscriptionsViewModel, history: SubscriptionHistoryViewModel,
    card: SubscriptionCardItem,
    onDetail: @escaping () -> Void, onEdit: @escaping () -> Void, onDeleteRecord: @escaping () -> Void
  ) {
    self.viewModel = viewModel
    self.history = history
    self.card = card
    self.onDetail = onDetail
    self.onEdit = onEdit
    self.onDeleteRecord = onDeleteRecord
    let username = trimmedNonEmpty([card.subscribe.username])
    let subscriber = username == apiService.currentUserName ? nil : username
    self.subscriber = subscriber
    _model = StateObject(
      wrappedValue: SubscriptionStatusSheetViewModel(
        apiService: apiService, subscriber: subscriber, isHistory: card.history != nil))
    let policy = apiService.accessPolicy
    _actions = State(initialValue: Self.actions(
      for: card.status, isHistory: card.history != nil, isTrial: card.isTrial,
      canViewDetails: policy.canViewDetails, canSubscribe: policy.canSubscribe))
  }

  /// 有问题时先给「搜索订阅」，没问题时先给「详情」。
  /// 历史里的试看不给「重新订阅」：记录里只有一集，照它订阅只会订到这一集。
  static func actions(
    for status: SubscriptionStatus, isHistory: Bool = false, isTrial: Bool = false,
    canViewDetails: Bool, canSubscribe: Bool
  ) -> [Action] {
    let order: [Action] = if isHistory {
      isTrial ? [.detail, .deleteRecord] : [.detail, .resubscribe, .deleteRecord]
    } else if status.needsAttention {
      [.search, .detail, .edit, .toggle]
    } else {
      [.detail, .search, .edit, .toggle]
    }
    return order.filter { $0 == .detail ? canViewDetails : canSubscribe }
  }

  /// 空表示已经不在订阅里。历史记录不会自己消失，列表重读时用打开时的。
  private var current: SubscriptionCardItem? {
    card.history == nil ? viewModel.card(id: card.id) : history.card(id: card.id) ?? card
  }
  private var shown: SubscriptionCardItem { current ?? card }
  private var subscribe: Subscribe { shown.subscribe }

  var body: some View {
    HStack(alignment: .top, spacing: ReadingSheetLayout.columnSpacing) {
      sidebar
        .frame(width: Self.sidebarWidth, alignment: .topLeading)
        .frame(maxHeight: .infinity, alignment: .topLeading)
        .focusSection()
      evidence
        .focusSection()
    }
    .padding(.horizontal, ReadingSheetLayout.horizontalPadding)
    .padding(.vertical, ReadingSheetLayout.verticalPadding)
    .frame(
      width: ReadingSheetLayout.sheetWidth, height: ReadingSheetLayout.sheetHeight, alignment: .topLeading)
    .defaultFocus($focusedAction, actions.first)
    .task(id: refreshKey) { await model.load(subscribe) }
    .subscriptionHistoryDeletionAlert($deletingCard) { _ in onDeleteRecord() }
  }

  /// 订阅或最近一次搜索有变化时重读右栏。
  private var refreshKey: [String] {
    let search = subscribe.execution_status
    return [
      subscribe.type,
      subscribe.media_source,
      subscribe.media_id,
      subscribe.season.map(String.init),
      subscribe.episode_group,
      subscribe.total_episode.map(String.init),
      subscribe.start_episode.map(String.init),
      subscribe.state,
      subscribe.last_update,
      subscribe.lack_episode.map(String.init),
      search?.updated_at,
      search?.state,
      String(activityRetryCount),
    ].map { $0 ?? "" }
  }

  // MARK: - 左栏

  private var sidebar: some View {
    let explanation = current.map { SubscriptionStatusExplanation($0, latestSearch: model.latestSearch) } ?? .gone
    return VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 0) {
        Text(subscribe.name)
          .font(.headline)
          .lineLimit(2)
          .fixedSize(horizontal: false, vertical: true)
          .padding(.bottom, 16)
        VStack(alignment: .leading, spacing: 8) {
          Text(mediaText)
          if let ownerText { Text(ownerText) }
        }
        .font(.caption)
        .foregroundStyle(.secondary)

        VStack(alignment: .leading, spacing: 12) {
          Label {
            Text(explanation.headline)
          } icon: {
            Image(systemName: current.map { $0.status.symbol ?? AppSymbol.checking } ?? AppSymbol.info)
              .foregroundStyle(current?.status.needsAttention == true ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
          }
          .font(.body.bold())
          // 操作失败时先说失败：两段都写会把下面的按钮挤出面板。
          // 几个站点都失败时原因会很长，也不能挤掉按钮。
          Text(failure ?? explanation.detail)
            .font(.caption)
            .lineLimit(Self.detailLineLimit)
            .foregroundStyle(failure == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.orange))
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.top, 32)
      }
      .accessibilityElement(children: .combine)

      Spacer(minLength: 24)

      VStack(spacing: 20) {
        ForEach(actions, id: \.self) { action in
          actionButton(action)
        }
      }
      .applySheetStyles()
    }
  }

  /// 「第 1 季 · 2024 · 共 12 集」「电影 · 2025」或「试看 · 第 2 季第 5 集 · 2024」。
  private var mediaText: String {
    let year = trimmedNonEmpty([subscribe.year])
    let parts = shown.isMovie
      ? ["电影", year]
      : [
        shown.isTrial ? "试看" : nil, shown.seasonText, year,
        SubscriptionEpisodeProgress(subscribe).total.map { "共 \($0) 集" },
      ]
    return parts.compactMap { $0 }.joined(separator: " · ")
  }

  /// 「妈妈订阅于 12月21日」；自己订的写「我」。历史里只有完成时间：「妈妈的订阅 · 12月21日完成」，还在下载时不写。
  private var ownerText: String? {
    let owned = subscriber.map { "\($0)的订阅" }
    if card.history != nil, case .downloading = shown.status { return owned }
    guard let date = trimmedNonEmpty([subscribe.date]), date.count >= 10 else { return owned }
    let day = SubscriptionCalendarClock.pastDayText(
      String(date.prefix(10)), today: SubscriptionCalendarClock.key(for: Date()))
    if card.history != nil { return [owned, "\(day)完成"].compactMap { $0 }.joined(separator: " · ") }
    let owner = subscriber ?? (trimmedNonEmpty([subscribe.username]) == nil ? "" : "我")
    return "\(owner)订阅于 \(day)"
  }

  private func actionButton(_ action: Action) -> some View {
    let isPaused = subscribe.state == "S"
    let title: String
    let symbol: String
    switch action {
    case .search:
      title = "搜索订阅"
      symbol = AppSymbol.search
    case .detail:
      title = "详情"
      symbol = AppSymbol.details
    case .edit:
      title = "编辑订阅"
      symbol = AppSymbol.editSubscription
    case .toggle:
      title = isPaused ? "启用订阅" : "暂停订阅"
      symbol = isPaused ? AppSymbol.resume : AppSymbol.pause
    case .resubscribe:
      title = "重新订阅"
      symbol = AppSymbol.subscribe
    case .deleteRecord:
      title = SubscriptionHistoryDeletion.title
      symbol = AppSymbol.delete
    }
    return SheetActionButton(
      title: title, systemImage: symbol, loadingTitle: title, isLoading: runningAction == action,
      isDisabled: (current == nil && action != .detail) || (runningAction != nil && runningAction != action)
    ) {
      perform(action)
    }
    .focused($focusedAction, equals: action)
  }

  private func perform(_ action: Action) {
    switch action {
    case .detail: onDetail()
    case .edit: onEdit()
    case .search:
      submit(action, failureText: "搜索订阅失败，请稍后重试。") { subscribe in
        (try await viewModel.searchSubscribe(subscribe: subscribe), nil)
      }
    case .toggle:
      submit(action, failureText: subscribe.state == "S" ? "启用订阅失败。" : "暂停订阅失败。") { subscribe in
        try await viewModel.toggleSubscribeStatus(subscribe: subscribe)
      }
    case .resubscribe:
      guard let record = card.history else { return }
      submit(action, failureText: "重新订阅失败，请稍后重试。") { _ in
        // 成功后收起面板，「订阅成功」的提示才看得到。
        if try await history.resubscribe(record) { dismiss() }
        return (true, nil)
      }
    case .deleteRecord:
      deletingCard = card
    }
  }

  /// 按下时的订阅记录决定做什么，失败写在结论下面。
  private func submit(
    _ action: Action, failureText: String,
    operation: @escaping (Subscribe) async throws -> (success: Bool, message: String?)
  ) {
    guard runningAction == nil else { return }
    let target = subscribe
    runningAction = action
    failure = nil
    Task {
      defer { runningAction = nil }
      do {
        let result = try await operation(target)
        guard !result.success else { return }
        failure = MediaIdentifier.normalizedString(result.message) ?? failureText
      } catch is CancellationError {
        return
      } catch {
        failure = APIError.failureText(error, fallback: failureText)
      }
    }
  }

  // MARK: - 右栏

  private var evidence: some View {
    ScrollView(.vertical, showsIndicators: false) {
      LazyVStack(alignment: .leading, spacing: 0) {
        episodes
        activity
      }
      .padding(.trailing, ReadingSheetLayout.scrollTrailingPadding)
    }
    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    .onScrollGeometryChange(for: Bool.self) {
      $0.contentSize.height > $0.containerSize.height
    } action: { _, overflows in
      evidenceOverflows = overflows
    }
  }

  @ViewBuilder
  private var episodes: some View {
    if !shown.isMovie {
      let progress = SubscriptionEpisodeProgress(subscribe)
      let grid = SubscriptionEpisodeGrid(
        subscribe, airDates: model.airDates, obtained: model.obtainedEpisodes,
        missing: card.history == nil ? viewModel.missingEpisodes(of: subscribe) : nil,
        today: SubscriptionCalendarClock.key(for: Date()))
      if let completed = progress.completed, let total = progress.total {
        VStack(alignment: .leading, spacing: 20) {
          HStack(alignment: .firstTextBaseline) {
            Text("剧集").font(.headline)
            Spacer()
            // 按原样显示，不然上千集会写成「1,177」。
            Text(verbatim: "已下载 \(completed) / \(total) 集")
              .font(.caption)
              .foregroundStyle(.secondary)
              .monospacedDigit()
          }
          if let grid {
            if let missing = grid.missing {
              episodesCaption("缺 \(missing.episodes.count) 集")
              SubscriptionMissingEpisodeCells(missing: missing, columns: grid.columns)
                .padding(.bottom, 12)
            }
            if grid.isPartial { episodesCaption("最近的集") }
            SubscriptionEpisodeCells(grid: grid)
          }
        }
        .readingStop(stopsReading)
        .padding(.bottom, 44)
      }
    }
  }

  /// 右栏的每一段要不要接焦点：一屏放得下时没有可滚的，接了只会让按钮上的高亮消失。旁白要靠焦点才读得到。
  private var stopsReading: Bool { evidenceOverflows || isVoiceOverOn }

  private func episodesCaption(_ text: String) -> some View {
    Text(text)
      .font(.caption)
      .foregroundStyle(.secondary)
  }

  @ViewBuilder
  private var activity: some View {
    switch model.activityState {
    case .unsupported:
      // 旧版 MoviePilot 没有活动记录，电影这一栏就只剩简介可看。
      overview
    case .loading:
      section("最近活动") { ProgressView() }
    case .failed(let message):
      VStack(alignment: .leading, spacing: 20) {
        Text("最近活动").font(.headline)
        Text(message)
          .font(.callout)
          .foregroundStyle(.secondary)
        Button("重试") { activityRetryCount += 1 }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    case .loaded:
      if model.days.isEmpty, !model.hasMore, card.history != nil, trimmedNonEmpty([subscribe.description]) != nil {
        overview
      } else if model.days.isEmpty, !model.hasMore {
        section("最近活动") {
          Text("还没有活动记录")
            .font(.callout)
            .foregroundStyle(.secondary)
        }
      } else {
        Text("最近活动")
          .font(.headline)
          .padding(.bottom, 8)
        ForEach(model.days) { day in
          SubscriptionActivityDayView(day: day)
            .readingStop(stopsReading)
        }
        if model.hasMore {
          ProgressView()
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
            // 读完一页页脚还在屏幕上就接着读。
            .task(id: model.cursor) { await model.loadMore(subscribe) }
        }
      }
    }
  }

  @ViewBuilder
  private var overview: some View {
    if let description = trimmedNonEmpty([subscribe.description]) {
      section("简介") {
        Text(description).font(.body)
      }
    }
  }

  private func section(_ title: String, @ViewBuilder content: () -> some View) -> some View {
    VStack(alignment: .leading, spacing: 20) {
      Text(title).font(.headline)
      content()
    }
    .readingStop(stopsReading)
  }
}

/// 一格：白色已下载，橙色播了还没下到，灰色还没播，描边是今天播。
private struct SubscriptionEpisodeCell: View {
  let text: String
  let state: SubscriptionEpisodeGrid.State

  static let height: CGFloat = 54
  static let spacing: CGFloat = 10

  var body: some View {
    let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
    Text(text)
      .font(.caption2.bold())
      .monospacedDigit()
      .lineLimit(1)
      .minimumScaleFactor(0.6)
      .foregroundStyle(foreground)
      .frame(maxWidth: .infinity, minHeight: Self.height)
      .background(shape.fill(background))
      .overlay {
        if state == .airingToday { shape.strokeBorder(.white.opacity(0.7), lineWidth: 3) }
      }
  }

  private var foreground: Color {
    switch state {
    case .obtained: .black
    case .overdue: .orange
    case .airingToday: .white
    case .upcoming: .white.opacity(0.5)
    }
  }

  private var background: Color {
    switch state {
    case .obtained: .white.opacity(0.86)
    case .overdue: .orange.opacity(0.18)
    case .airingToday, .upcoming: .white.opacity(0.08)
    }
  }
}

private struct SubscriptionEpisodeCells: View {
  let grid: SubscriptionEpisodeGrid

  var body: some View {
    let spacing = SubscriptionEpisodeCell.spacing
    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: spacing), count: grid.columns), spacing: spacing) {
      ForEach(grid.cells) { cell in
        SubscriptionEpisodeCell(text: String(cell.id), state: cell.state)
      }
    }
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(accessibilityText)
  }

  private var accessibilityText: String {
    let overdue = grid.cells.filter { $0.state == .overdue }.map(\.id)
    if !overdue.isEmpty { return SubscriptionEpisodeText.list(overdue) + "还没有下载到" }
    // 不知道播出日期时，没有橙色的格子不等于播出过的都有了，只说已下载的。
    let obtained = grid.cells.filter { $0.state == .obtained }.map(\.id)
    return obtained.isEmpty ? "都还没有下载" : SubscriptionEpisodeText.list(obtained) + "已下载"
  }
}

/// 长剧缺的集，和下面「最近的集」用同样大小的格子，一段连着的集占两格。
private struct SubscriptionMissingEpisodeCells: View {
  let missing: SubscriptionEpisodeGrid.Missing
  let columns: Int

  var body: some View {
    let spacing = SubscriptionEpisodeCell.spacing
    let rowHeight = SubscriptionEpisodeCell.height + spacing
    GeometryReader { proxy in
      let column = (proxy.size.width + spacing) / CGFloat(columns)
      VStack(alignment: .leading, spacing: spacing) {
        ForEach(Array(missing.rows.enumerated()), id: \.offset) { index, row in
          HStack(spacing: spacing) {
            ForEach(row, id: \.lowerBound) { segment in
              SubscriptionEpisodeCell(text: SubscriptionEpisodeText.text(segment, separator: "–"), state: .overdue)
                .frame(width: column * CGFloat(SubscriptionEpisodeGrid.Missing.span(segment)) - spacing)
            }
            if index == missing.rows.count - 1, missing.hiddenCount > 0 {
              Text(verbatim: "还有 \(missing.hiddenCount) 集")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .padding(.leading, 8)
                .frame(
                  width: column * CGFloat(SubscriptionEpisodeGrid.Missing.moreSpan) - spacing, alignment: .leading)
            }
          }
        }
      }
    }
    .frame(height: rowHeight * CGFloat(missing.rows.count) - spacing)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel(SubscriptionEpisodeText.list(missing.episodes) + "还没有下载到")
  }
}

private struct SubscriptionActivityDayView: View {
  let day: SubscriptionActivityDay

  var body: some View {
    VStack(alignment: .leading, spacing: 14) {
      Text(day.title)
        .font(.caption)
        .foregroundStyle(.secondary)
      ForEach(day.rows) { row in
        HStack(alignment: .firstTextBaseline, spacing: 24) {
          Text(row.time)
            .font(.caption)
            .foregroundStyle(.secondary)
            .monospacedDigit()
            .frame(width: 80, alignment: .leading)
          VStack(alignment: .leading, spacing: 6) {
            Text(row.text)
              .font(.callout)
            ForEach(row.notes, id: \.self) { note in
              Text(note)
                .font(.caption)
                .foregroundStyle(.secondary)
            }
          }
        }
        .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(.top, 20)
  }
}

private extension View {
  /// 右栏没有按钮，每一段接一次焦点才能往下滚；不画焦点样式，和阅读型 Sheet 的正文一样。
  func readingStop(_ isEnabled: Bool) -> some View {
    frame(maxWidth: .infinity, alignment: .leading)
      .contentShape(Rectangle())
      .focusable(isEnabled)
      .focusEffectDisabled()
      .accessibilityElement(children: .combine)
  }
}
