import SwiftUI

/// 刷新只改变失效的选择。先在同一天找仍存在的邻居，整天消失才回到今天。
struct SubscriptionCalendarSelection: Equatable {
  var date: String
  var card: String?

  func updated(from old: SubscriptionCalendarSchedule, to new: SubscriptionCalendarSchedule) -> Self {
    let day = new.days.first { $0.date == date } ?? new.days.first { $0.date == new.today }
    guard let day, let card else { return Self(date: day?.date ?? new.today, card: nil) }
    let ids = day.focusIDs
    if ids.contains(card) { return self }
    let previous = old.days.first { $0.date == date }?.focusIDs ?? []
    let next = HomeRowFocus.neighbor(of: card, from: previous, in: ids)
    return Self(date: day.date, card: next ?? ids.first)
  }
}

/// 订阅页的「日历」：上面一条日期，下面是按天排开的海报，两边互相跟随。
///
/// - 在日期条上换天：海报跟着日期条一起滑到那天的第一部。
/// - 在海报里左右移动：正常滚动，走到头接着进前一天或后一天，日期条跟着变。
/// - 上下移动总是落在选中的那一天，不按几何位置落到别的日期。
struct SubscriptionCalendarView<Card: View>: View {
  let schedule: SubscriptionCalendarSchedule
  /// 参数：条目、要不要加载海报、是不是选中的那天。
  @ViewBuilder let card: (SubscriptionCalendarItem, Bool, Bool) -> Card

  private enum Region { case strip, shelf }
  private enum Target: Hashable { case date(String), card(String) }
  private struct Display: Equatable {
    let schedule: SubscriptionCalendarSchedule
    let covered: Bool
  }
  let isActive: Bool
  let isCovered: Bool
  @State private var pending: Target?
  @State private var lastMove: ContinuousClock.Instant?
  @State private var animateStrip = false
  @State private var viewportWidth = SubscriptionCalendarLayout.visibleWidth

  /// 选中的日期，日期条和海报都跟着它。
  @State private var selection: String
  /// 焦点最后停在哪一块；焦点不在日历里时不变。
  @State private var region = Region.strip
  /// 海报里最后停过的位置（`SubscriptionCalendarDay.focusIDs`）；在日期条上换了天就清掉。
  @State private var lastCard: String?
  /// 上次换天之前停在第几张海报；滑过去的路上它们还看得见，滑完或进海报后清空。
  @State private var slideOrigin: Int?
  @State private var slideCleanup: Task<Void, Never>?
  @State private var stripPosition: ScrollPosition
  @State private var shelfPosition: ScrollPosition
  @FocusState private var focused: Target?
  @Environment(\.scenePhase) private var scenePhase
  @EnvironmentObject private var apiService: APIService
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private var memoryOptimization = MemoryOptimizationSettings()

  init(
    schedule: SubscriptionCalendarSchedule, isActive: Bool = true, isCovered: Bool = false,
    @ViewBuilder card: @escaping (SubscriptionCalendarItem, Bool, Bool) -> Card
  ) {
    self.schedule = schedule
    self.isActive = isActive
    self.isCovered = isCovered
    self.card = card
    let today = schedule.today
    _selection = State(initialValue: today)
    _stripPosition = State(initialValue: ScrollPosition(x: SubscriptionCalendarLayout.stripOffset(of: today, in: schedule)))
    _shelfPosition = State(initialValue: ScrollPosition(x: SubscriptionCalendarLayout.shelfOffset(of: today, in: schedule)))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      FocusRedirector(isEnabled: canRedirect && focusedDate == nil, redirect: focusStrip)
      strip
      FocusRedirector(isEnabled: canRedirect, redirect: { region == .strip ? focusShelf() : focusStrip() })
      shelf
        .padding(.top, 16)
    }
    .onPlayPauseDoublePress(isEnabled: canInteract && selection != schedule.today, perform: returnToToday)
    .preference(
      key: SubscriptionCalendarTitleKey.self,
      value: SubscriptionCalendarTitle(month: selection, showsHint: selection != schedule.today))
    .onChange(of: Display(schedule: schedule, covered: isCovered)) { old, new in
      // tvOS 18 可能在面板退场时才把排期变化送到底层，保留刷新前的遮挡状态。
      guard old.schedule != new.schedule else { return }
      scheduleChanged(from: old.schedule, to: new.schedule, wasCovered: old.covered)
    }
    // 等日期条的 ScrollTargetBehavior 也拿到新日期，避免按上一天的位置限位。
    .onChange(of: selection) { _, date in
      withAnimation(animateStrip ? .easeOut(duration: 0.3) : nil) {
        stripPosition.scrollTo(x: stripX(date))
      }
    }
    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
      guard width > 0, width != viewportWidth else { return }
      viewportWidth = width
      alignSelection()
    }
    .onChange(of: focused) { _, target in synchronizeFocus(target) }
    // 每个目标只计算页面真正可交互时的尝试。换目标或退出页面时撤下旧请求。
    .background {
      if let request = activeRequest {
        PresentationReadyAction(
          isEnabled: true,
          requiresNavigationTop: true,
          preflight: { activeRequest == request },
          maximumAttempts: 30,
          onAttemptsExhausted: {
            pending = nil
            synchronizeFocus(focused)
          },
          action: { focused = request }
        )
        .id(request)
      }
    }
    .onChange(of: isActive) { _, active in if !active { pending = nil } }
    .onDisappear {
      if !isCovered && scenePhase == .active { pending = nil }
      clearSlideOrigin()
    }
  }

  private var canInteract: Bool { isActive && scenePhase == .active && !isCovered }
  /// 无法继续转交时，引导条自己也不能成为系统的候选落点。
  private var canRedirect: Bool { canInteract && pending == nil }
  private var activeRequest: Target? { canInteract ? pending : nil }

  private var focusedDate: String? {
    if case .date(let date) = focused { return date }
    return nil
  }

  private var focusedCard: String? {
    if case .card(let id) = focused { return id }
    return nil
  }

  private func synchronizeFocus(_ target: Target?) {
    guard let target, pending == nil || pending == target else { return }
    pending = nil
    switch target {
    case .date(let date):
      guard schedule.index(of: date) != nil else { return }
      region = .strip
      move(to: date)
    case .card(let id):
      guard let day = schedule.day(containing: id) else { return }
      clearSlideOrigin()
      region = .shelf
      lastCard = id
      move(to: day.date)
    }
  }

  // MARK: - 焦点和滚动

  private func focusStrip() {
    guard canRedirect else { return }
    focused = .date(selection)
  }

  /// 只有相邻的一小步保留动画。连续输入和跨周时直接跟上最新落点。
  private func move(to date: String) {
    guard date != selection else { return }
    let now = ContinuousClock.now
    let animate = !reduceMotion && SubscriptionCalendarLayout.animatesMove(
      distance: abs(
        SubscriptionCalendarLayout.stripLocation(of: date, in: schedule).start
          - SubscriptionCalendarLayout.stripLocation(of: selection, in: schedule).start),
      elapsed: lastMove?.duration(to: now))
    lastMove = now
    animateStrip = animate
    if region == .strip {
      select(date, keepsSlideOrigin: animate)
      withAnimation(animate ? .easeOut(duration: 0.3) : nil) { scrollShelfToSelection() }
    } else {
      selection = date
    }
  }

  private func stripX(_ date: String) -> CGFloat {
    SubscriptionCalendarLayout.stripOffset(of: date, in: schedule, visibleWidth: viewportWidth)
  }

  private func clearSlideOrigin() {
    slideCleanup?.cancel()
    slideCleanup = nil
    slideOrigin = nil
  }

  private func select(_ date: String, keepsSlideOrigin: Bool) {
    slideCleanup?.cancel()
    slideCleanup = nil
    if keepsSlideOrigin {
      slideOrigin = anchorIndex
      slideCleanup = Task {
        try? await Task.sleep(for: .milliseconds(350))
        guard !Task.isCancelled else { return }
        slideOrigin = nil
        slideCleanup = nil
      }
    } else {
      slideOrigin = nil
    }
    selection = date
    lastCard = nil
  }

  /// 海报现在以第几张为准（所有日期连着数）：选中那天停过的那张，没停过就是第一张。
  private var anchorIndex: Int {
    guard let day = schedule.index(of: selection) else { return 0 }
    return schedule.days[..<day].reduce(0) { $0 + $1.items.count }
      + (schedule.days[day].items.firstIndex { $0.id == lastCard } ?? 0)
  }

  /// 没换过天就回到刚才那张，否则是选中那天的第一张。只进选中的那天：别的日子可能在屏幕外，跳过去看不到焦点。
  private func focusShelf() {
    guard canRedirect,
      let ids = schedule.index(of: selection).map({ schedule.days[$0].focusIDs }),
      let target = ids.first(where: { $0 == lastCard }) ?? ids.first
    else { return }
    // 还在滑的话直接停到位，不等它滑完。
    if lastCard == nil { scrollShelfToSelection() }
    pending = .card(target)
  }

  private func scrollShelfToSelection() {
    shelfPosition.scrollTo(x: SubscriptionCalendarLayout.shelfOffset(
      of: selection, showing: lastCard, in: schedule, visibleWidth: viewportWidth))
  }

  private func alignSelection() {
    stripPosition.scrollTo(x: stripX(selection))
    scrollShelfToSelection()
  }

  /// 回今天时同时更新两个滚动区；目标卡要等新的挂载窗口生效。
  private func returnToToday() {
    guard canInteract else { return }
    animateStrip = false
    pending = nil
    select(schedule.today, keepsSlideOrigin: false)
    if region == .shelf {
      focusShelf()
    } else {
      scrollShelfToSelection()
      focused = .date(schedule.today)
    }
  }

  private func scheduleChanged(
    from old: SubscriptionCalendarSchedule, to new: SubscriptionCalendarSchedule, wasCovered: Bool
  ) {
    clearSlideOrigin()
    animateStrip = false
    // 上下换行和回今天时，目标可能还没接到焦点就遇到刷新。
    let before: SubscriptionCalendarSelection
    let destination: Region
    switch pending {
    case .card(let id):
      before = SubscriptionCalendarSelection(date: selection, card: id)
      destination = .shelf
    case .date(let date):
      before = SubscriptionCalendarSelection(date: date, card: nil)
      destination = .strip
    case nil:
      before = SubscriptionCalendarSelection(date: selection, card: lastCard)
      destination = region
    }
    let after = before.updated(from: old, to: new)
    selection = after.date
    lastCard = after.card
    let previousX = SubscriptionCalendarLayout.stripOffset(of: before.date, in: old, visibleWidth: viewportWidth)
    if before.date == after.date, previousX != stripX(selection) { stripPosition.scrollTo(x: stripX(selection)) }
    let previousShelf = SubscriptionCalendarLayout.shelfOffset(
      of: before.date, showing: before.card, in: old, visibleWidth: viewportWidth)
    if previousShelf != SubscriptionCalendarLayout.shelfOffset(
      of: selection, showing: lastCard, in: new, visibleWidth: viewportWidth)
    {
      scrollShelfToSelection()
    }
    // 历史选择只供重新进入时定位。焦点已移到分段栏或 Tab 时，刷新不能把它拉回来。
    guard isActive, before != after, focused != nil || pending != nil || isCovered || wasCovered else { return }
    if destination == .shelf, let id = after.card {
      pending = focusedCard == id ? nil : .card(id)
    } else if before.date != after.date {
      pending = focusedDate == after.date ? nil : .date(after.date)
    }
  }

  // MARK: - 日期条

  private var strip: some View {
    CalendarScrollRow(
      focus: focusedDate, position: focusedDate.map { SubscriptionCalendarLayout.stripLocation(of: $0, in: schedule).start },
      inset: SubscriptionCalendarLayout.weekPadding
    ) {
      // 不用 LazyHStack：焦点要能走到屏幕外隔着十几天的日期，那一格得先在。
      HStack(spacing: SubscriptionCalendarLayout.weekSpacing) {
        ForEach(schedule.strip) { element in
          switch element {
          case .week(let days):
            week(days)
          case .gap(let weeks, _):
            SubscriptionCalendarGapLabel(weeks: weeks)
          }
        }
      }
    }
    .scrollPosition($stripPosition)
    // 停在哪里由选中的日期决定，不跟焦点系统自己的滚动抢。
    .scrollTargetBehavior(
      SubscriptionCalendarScrollLimit(x: stripX(selection)))
    .scrollClipDisabled()
    // 放大的日期盖在下面的标题上。
    .zIndex(1)
  }

  private func week(_ days: [SubscriptionCalendarSchedule.StripDay]) -> some View {
    let isCurrent = days.contains { $0.date == schedule.today }
    return VStack(alignment: .leading, spacing: 0) {
      SubscriptionCalendarWeekTitle(
        text: SubscriptionCalendarClock.weekText(days.first?.date ?? "", today: schedule.today), isCurrent: isCurrent)
      HStack(spacing: SubscriptionCalendarLayout.chipSpacing) {
        ForEach(days) { dayCell($0) }
      }
    }
    .padding(.horizontal, SubscriptionCalendarLayout.weekPadding)
    .padding(.top, 8)
    .padding(.bottom, 10)
    .background(.white.opacity(isCurrent ? 0.07 : 0.04), in: .rect(cornerRadius: 32, style: .continuous))
  }

  @ViewBuilder
  private func dayCell(_ day: SubscriptionCalendarSchedule.StripDay) -> some View {
    if day.hasUpdates {
      SubscriptionCalendarDayButton(
        day: day, today: schedule.today, items: schedule.index(of: day.date).map { schedule.days[$0].items } ?? [],
        isSelected: selection == day.date, action: focusShelf
      )
      .focused($focused, equals: .date(day.date))
    } else {
      SubscriptionCalendarDayLabel(day: day, today: schedule.today, items: [])
        .foregroundStyle(.white.opacity(0.4))
        .accessibilityHidden(true)
    }
  }

  // MARK: - 海报

  private var shelf: some View {
    let usesFocusWindow = memoryOptimization.isEnabled(using: apiService)
    let itemCount = schedule.days.reduce(0) { $0 + $1.items.count }
    let anchors = [anchorIndex, slideOrigin].compactMap(\.self)
    var firstIndex = 0
    let days = schedule.days.map { day in
      defer { firstIndex += day.items.count }
      return (day: day, firstIndex: firstIndex)
    }
    let position = focusedCard.flatMap { id in
      schedule.day(containing: id).map { day in
        SubscriptionCalendarLayout.shelfLocation(on: day.date, showing: id, in: schedule).cardX
      }
    }
    return CalendarScrollRow(focus: focusedCard, position: position) {
      // 每天一组、宽度固定，滚到哪天都能直接算出位置。
      HStack(alignment: .top, spacing: SubscriptionCalendarLayout.daySpacing) {
        ForEach(days, id: \.day.id) { entry in
          daySection(entry.day) { offset, item in
            let index = entry.firstIndex + offset
            // 不用 LazyHStack：tvOS 27 上它会在滑动途中自己改滚动位置，要接焦点的海报跟着被卸掉。
            if anchors.contains(where: { abs(index - $0) <= SubscriptionCalendarLayout.mountedCards }) {
              card(
                item,
                anchors.contains {
                  ImageLoadWindow.containsHorizontalItem(
                    at: index, itemCount: itemCount, anchorIndex: $0, cardKind: .media, usesFocusWindow: usesFocusWindow)
                },
                selection == entry.day.date)
                .focused($focused, equals: .card(item.id))
            } else {
              Color.clear.frame(width: SubscriptionCalendarLayout.cardWidth, height: 1)
            }
          }
        }
      }
      .padding(.bottom, 12)
    }
    .scrollPosition($shelfPosition)
    .scrollTargetBehavior(SubscriptionCalendarScrollLimit())
    .scrollClipDisabled()
    .focusSection()
  }

  private func daySection(
    _ day: SubscriptionCalendarDay, @ViewBuilder slot: @escaping (Int, SubscriptionCalendarItem) -> some View
  ) -> some View {
    let width = SubscriptionCalendarLayout.dayWidth(itemCount: day.items.count)
    let isSelected = selection == day.date
    return VStack(alignment: .leading, spacing: 0) {
      // 一天一条线，盖住当天的所有海报。
      Capsule()
        .fill(.white.opacity(isSelected ? 1 : 0.2))
        .frame(width: width, height: 4)
        .padding(.bottom, 12)
        .accessibilityHidden(true)
      SubscriptionCalendarDayTitle(
        date: day.date, today: schedule.today, count: day.items.count, dayWidth: width, isSelected: isSelected)
        .frame(width: width, alignment: .topLeading)
        // 标题不动，留够海报聚焦后往上长高的距离。
        .padding(.bottom, PosterCardFocus.topClearance(forImageSize: MediaCard.defaultPosterSize))
      if day.items.isEmpty {
        SubscriptionCalendarEmptyCard(isFocused: focusedCard == day.id)
          .focused($focused, equals: .card(day.id))
      } else {
        HStack(alignment: .top, spacing: SubscriptionCalendarLayout.cardSpacing) {
          ForEach(Array(day.items.enumerated()), id: \.element.id) { offset, item in slot(offset, item) }
        }
      }
    }
    .frame(width: width, alignment: .topLeading)
  }
}

private extension SubscriptionCalendarSchedule {
  func day(containing focusID: String) -> SubscriptionCalendarDay? {
    days.first { day in
      day.items.isEmpty ? day.id == focusID : day.items.contains { $0.id == focusID }
    }
  }
}

/// 日期或海报刷新后可能保留原焦点，只改变其在横排中的位置。
private struct CalendarScrollRow<Content: View>: View {
  let focus: String?
  let position: CGFloat?
  var inset: CGFloat = 0
  @ViewBuilder let content: () -> Content

  var body: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      content().keepingFocusedCardVisible(inset: inset, focus: focus, position: position)
    }
  }
}

// MARK: - 尺寸

/// 日期条和海报的尺寸，以及某一天要滚到的位置。每一块宽度都固定，位置直接算出来，不用等视图挂上。
nonisolated enum SubscriptionCalendarLayout {
  static let chipSize = CGSize(width: 140, height: 124)
  static let chipSpacing: CGFloat = 8
  static let weekPadding: CGFloat = 10
  static let weekTitleHeight: CGFloat = 46
  static let weekSpacing: CGFloat = 14
  static let weekWidth = chipSize.width * 7 + chipSpacing * 6 + weekPadding * 2
  static let gapWidth: CGFloat = 190
  static let cardSpacing: CGFloat = 40
  static let daySpacing: CGFloat = 76
  static let cardWidth: CGFloat = 256
  /// 一屏放得下几张海报。
  static let visibleCards = 6
  /// 前后各建出多少张海报，约两屏；更远的只留空位。
  static let mountedCards = 13
  /// 选中的日期左边留两天。
  static let stripLeadingDays: CGFloat = 2
  /// 日期条和海报那一排露出来的宽度：tvOS 画面固定宽 1920，两边各留 80。
  static let visibleWidth: CGFloat = 1760

  static func animatesMove(distance: CGFloat, elapsed: Duration?) -> Bool {
    distance <= chipSize.width + chipSpacing + 2 * weekPadding + weekSpacing
      && (elapsed.map { $0 >= .milliseconds(300) } ?? true)
  }

  static func stripOffset(
    of date: String, in schedule: SubscriptionCalendarSchedule, visibleWidth: CGFloat = SubscriptionCalendarLayout.visibleWidth
  ) -> CGFloat {
    let position = stripLocation(of: date, in: schedule)
    return limited(
      position.start - stripLeadingDays * (chipSize.width + chipSpacing),
      contentWidth: position.width, visibleWidth: visibleWidth)
  }

  static func stripLocation(
    of date: String, in schedule: SubscriptionCalendarSchedule
  ) -> (start: CGFloat, width: CGFloat) {
    var start: CGFloat = 0
    var content = -weekSpacing
    for element in schedule.strip {
      if case .week(let days) = element, let index = days.firstIndex(where: { $0.date == date }) {
        start = content + weekSpacing + weekPadding + CGFloat(index) * (chipSize.width + chipSpacing)
      }
      content += weekSpacing + stripWidth(element)
    }
    return (start, content)
  }

  private static func stripWidth(_ element: SubscriptionCalendarSchedule.StripElement) -> CGFloat {
    switch element {
    case .week: weekWidth
    case .gap: gapWidth
    }
  }

  /// 两头都不滚过头。`ScrollPosition` 在 tvOS 18 上不管内容有多长，给多少滚多少。
  private static func limited(_ x: CGFloat, contentWidth: CGFloat, visibleWidth: CGFloat) -> CGFloat {
    max(0, min(x, contentWidth - visibleWidth))
  }

  /// 卡片在内容里的横坐标。即使前六张卡的滚动目标一样，它们的坐标也不同。
  static func shelfLocation(
    on date: String, showing card: String?, in schedule: SubscriptionCalendarSchedule
  ) -> (dayX: CGFloat, cardX: CGFloat) {
    let start = schedule.days.prefix { $0.date != date }
      .reduce(0) { $0 + dayWidth(itemCount: $1.items.count) + daySpacing }
    guard let card, let day = schedule.index(of: date),
      let index = schedule.days[day].items.firstIndex(where: { $0.id == card })
    else { return (start, start) }
    return (start, start + CGFloat(index) * (cardWidth + cardSpacing))
  }

  /// 那天贴在左边；给了 `card` 而它排在一屏以外时，再往右到刚好看得见它。
  static func shelfOffset(
    of date: String, showing card: String? = nil, in schedule: SubscriptionCalendarSchedule,
    visibleWidth: CGFloat = SubscriptionCalendarLayout.visibleWidth
  ) -> CGFloat {
    let visibleCards = max(1, Int((visibleWidth + cardSpacing) / (cardWidth + cardSpacing)))
    let (start, x) = shelfLocation(on: date, showing: card, in: schedule)
    let content = schedule.days.reduce(-daySpacing) { $0 + dayWidth(itemCount: $1.items.count) + daySpacing }
    return limited(
      max(start, x - CGFloat(visibleCards - 1) * (cardWidth + cardSpacing)), contentWidth: content, visibleWidth: visibleWidth)
  }

  static func dayWidth(itemCount: Int) -> CGFloat {
    let count = CGFloat(max(1, itemCount))
    return count * cardWidth + (count - 1) * cardSpacing
  }
}

/// 不让内容滚过头。直接给位置时系统不检查内容有多长，不满一屏也会照滚，之后焦点移动不会把它滚回来。
private nonisolated struct SubscriptionCalendarScrollLimit: ScrollTargetBehavior {
  /// 固定停在这里；空表示停在原本要停的地方。
  var x: CGFloat?

  func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
    target.rect.origin.x = min(
      x ?? target.rect.origin.x, max(0, context.contentSize.width - context.containerSize.width))
  }
}

// MARK: - 页头

/// 显示在分段那一行两侧的月份和提示。
nonisolated struct SubscriptionCalendarTitle: Equatable, Sendable {
  /// 选中的日期。
  let month: String
  let showsHint: Bool

  var monthText: String {
    let parts = month.split(separator: "-")
    guard parts.count == 3, let number = Int(parts[1]) else { return "" }
    return "\(parts[0])年\(number)月"
  }
}

nonisolated struct SubscriptionCalendarTitleKey: PreferenceKey {
  static let defaultValue: SubscriptionCalendarTitle? = nil
  static func reduce(value: inout SubscriptionCalendarTitle?, nextValue: () -> SubscriptionCalendarTitle?) {
    value = value ?? nextValue()
  }
}

// MARK: - 日期条的几种格子

/// 有更新的一天。只有选中的那天有底色，亮白留给焦点。
private struct SubscriptionCalendarDayButton: View {
  let day: SubscriptionCalendarSchedule.StripDay
  let today: String
  let items: [SubscriptionCalendarItem]
  let isSelected: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      SubscriptionCalendarDayLabel(day: day, today: today, items: items)
    }
    .buttonStyle(DayButtonStyle(isSelected: isSelected))
    .accessibilityLabel(accessibilityText)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
  }

  private var accessibilityText: String {
    let title = SubscriptionCalendarClock.dayTitle(day.date, today: today)
    return "\(title.main)，\(title.detail)，\(items.isEmpty ? "没有更新" : "\(items.count) 部更新")"
  }

  private struct DayButtonStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
      DayBody(configuration: configuration, isSelected: isSelected)
    }

    private struct DayBody: View {
      let configuration: Configuration
      let isSelected: Bool
      @Environment(\.isFocused) private var isFocused

      var body: some View {
        configuration.label
          .environment(\.subscriptionCalendarDayIsFocused, isFocused)
          .foregroundStyle(isFocused ? .black : .white)
          .background(
            .white.opacity(isFocused ? 1 : isSelected ? 0.18 : 0),
            in: .rect(cornerRadius: 22, style: .continuous))
          // 合成一层再投影，不然文字也各投一份，白底会发灰。
          .compositingGroup()
          .scaleEffect(isFocused && !configuration.isPressed ? 1.08 : 1)
          .shadow(color: .black.opacity(isFocused ? 0.35 : 0), radius: 16, y: 8)
          .animation(.easeOut(duration: 0.18), value: isFocused)
          .animation(.easeInOut(duration: 0.1), value: configuration.isPressed)
      }
    }
  }
}

private extension EnvironmentValues {
  @Entry var subscriptionCalendarDayIsFocused = false
}

private struct SubscriptionCalendarDayLabel: View {
  let day: SubscriptionCalendarSchedule.StripDay
  let today: String
  let items: [SubscriptionCalendarItem]
  @Environment(\.subscriptionCalendarDayIsFocused) private var isFocused

  var body: some View {
    let isToday = day.date == today
    VStack(spacing: 0) {
      Text(SubscriptionCalendarClock.dayText(day.date, today: today, showsMonth: day.startsMonth))
        .font(.caption2.weight(isToday ? .bold : .medium))
        .opacity(isToday || !day.hasUpdates ? 1 : 0.7)
        .fixedSize()
      Text(day.date.suffix(2).drop { $0 == "0" })
        .font(.headline.weight(isToday ? .bold : .medium))
        .monospacedDigit()
      progress
        // 一行两行占一样高，日期数字不会上下跳；只有一行时放在中间，下面不多空一截。
        .frame(height: Self.dotSize * 2 + Self.rowSpacing)
        .padding(.top, 2)
    }
    .frame(width: SubscriptionCalendarLayout.chipSize.width, height: SubscriptionCalendarLayout.chipSize.height)
  }

  private static let dotSize: CGFloat = 11
  private static let dotSpacing: CGFloat = 7
  private static let rowSpacing: CGFloat = 5
  private static let dotsPerRow = 3
  private static let barSize = CGSize(width: 72, height: 8)

  /// 当天的进度：绿色已下载，橙色播了还没下到，灰色还没播。
  /// 一部一个点，每行三个、最多两行；再多就数不过来了，改成一条，按数量分段。
  @ViewBuilder
  private var progress: some View {
    let states = SubscriptionCalendarItem.State.allCases
      .flatMap { state in items.filter { $0.state == state }.map(\.state) }
    if states.count <= Self.dotsPerRow * 2 {
      VStack(spacing: Self.rowSpacing) {
        ForEach(Array(stride(from: 0, to: states.count, by: Self.dotsPerRow)), id: \.self) { start in
          HStack(spacing: Self.dotSpacing) {
            ForEach(start..<min(start + Self.dotsPerRow, states.count), id: \.self) { index in
              Circle()
                .fill(color(states[index]))
                .frame(width: Self.dotSize, height: Self.dotSize)
            }
          }
        }
      }
    } else {
      bar
    }
  }

  private var bar: some View {
    let segments = SubscriptionCalendarItem.State.allCases
      .map { state in (state: state, count: items.count { $0.state == state }) }.filter { $0.count > 0 }
    let spacing: CGFloat = 3
    // 每段至少有一个点那么宽，只缺一部时也看得见。
    let shared = Self.barSize.width - spacing * CGFloat(segments.count - 1) - Self.dotSize * CGFloat(segments.count)
    return HStack(spacing: spacing) {
      ForEach(segments, id: \.state) { segment in
        Capsule()
          .fill(color(segment.state))
          .frame(width: Self.dotSize + shared * CGFloat(segment.count) / CGFloat(items.count), height: Self.barSize.height)
      }
    }
  }

  /// 聚焦时底色是白的，颜色都要加深才看得清。
  private func color(_ state: SubscriptionCalendarItem.State) -> Color {
    switch state {
    case .obtained: isFocused ? Color(red: 0.06, green: 0.54, blue: 0.29) : .green
    case .missing: isFocused ? Color(red: 0.8, green: 0.39, blue: 0) : .orange
    case .upcoming: isFocused ? .black.opacity(0.45) : .white.opacity(0.4)
    }
  }
}

/// 「上周」「本周」。横向滚动时贴在左边，选到周日也看得到是哪一周。
private struct SubscriptionCalendarWeekTitle: View {
  let text: String
  let isCurrent: Bool

  private nonisolated static let inset: CGFloat = 14

  var body: some View {
    Text(text)
      .font(.body.bold())
      .foregroundStyle(.white.opacity(isCurrent ? 1 : 0.6))
      .fixedSize()
      .frame(height: SubscriptionCalendarLayout.weekTitleHeight, alignment: .top)
      .visualEffect { content, proxy in
        let hidden = -proxy.frame(in: .scrollView(axis: .horizontal)).minX
        let inset = SubscriptionCalendarLayout.weekPadding + Self.inset
        let limit = SubscriptionCalendarLayout.weekWidth - inset * 2 - proxy.size.width
        return content.offset(x: min(max(0, hidden), max(0, limit)))
      }
      // 留白在外面：贴左时文字和上面的月份、下面的日期对齐。
      .padding(.horizontal, Self.inset)
  }
}

private struct SubscriptionCalendarGapLabel: View {
  let weeks: Int

  var body: some View {
    HStack(spacing: 12) {
      line
      VStack(spacing: 2) {
        Text("\(weeks) 周")
        Text("没有更新")
      }
      .font(.caption2)
      .foregroundStyle(.secondary)
      .fixedSize()
      line
    }
    .frame(width: SubscriptionCalendarLayout.gapWidth)
    // 和日期按钮对齐，不和周标题一起居中。
    .padding(.top, SubscriptionCalendarLayout.weekTitleHeight)
    .accessibilityHidden(true)
  }

  private var line: some View {
    Rectangle().fill(.white.opacity(0.2)).frame(height: 2)
  }
}

/// 今天没有更新时占一张海报的位置，也能聚焦：从日期条往下总有地方停，左右照样能走到前后几天。按下没有动作。
private struct SubscriptionCalendarEmptyCard: View {
  let isFocused: Bool

  var body: some View {
    let size = MediaCard.defaultPosterSize
    // 和海报卡一样用按钮，聚焦、按下的外观和朗读都相同，只是没有动作。
    Button {} label: {
      Text("今天没有更新")
        .font(.callout)
        .foregroundStyle(isFocused ? .primary : .secondary)
        .frame(width: size.width, height: size.height)
        .playerGlass(in: .rect(cornerRadius: PosterCardFocus.cornerRadius, style: .continuous))
        .posterCardFocusLift(isFocused: isFocused, width: size.width)
    }
    .buttonStyle(PosterCardButtonStyle())
    .focusEffectDisabled()
    .accessibilityRemoveTraits(.isButton)
    .posterCardFocusAnimation(isFocused: isFocused)
  }
}

/// 海报上方的日期。横向滚动时贴在左边，滚到当天的第十部也看得到是哪天。
private struct SubscriptionCalendarDayTitle: View {
  let date: String
  let today: String
  let count: Int
  let dayWidth: CGFloat
  let isSelected: Bool

  var body: some View {
    let title = SubscriptionCalendarClock.dayTitle(date, today: today)
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      Text(title.main)
        .font(.callout.bold())
        .foregroundStyle(.white.opacity(isSelected ? 1 : 0.7))
      // 一屏放不下时才写部数。
      Text(title.detail + (count > SubscriptionCalendarLayout.visibleCards ? " · \(count) 部" : ""))
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
    }
    .fixedSize()
    .accessibilityElement(children: .combine)
    .visualEffect { [dayWidth] content, proxy in
      let hidden = -proxy.frame(in: .scrollView(axis: .horizontal)).minX
      return content.offset(x: min(max(0, hidden), max(0, dayWidth - proxy.size.width)))
    }
  }
}
