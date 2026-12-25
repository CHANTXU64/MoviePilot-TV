import SwiftUI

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
  @FocusState private var focusedDate: String?
  @FocusState private var focusedCard: String?
  @EnvironmentObject private var apiService: APIService
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  private var memoryOptimization = MemoryOptimizationSettings()

  init(
    schedule: SubscriptionCalendarSchedule,
    @ViewBuilder card: @escaping (SubscriptionCalendarItem, Bool, Bool) -> Card
  ) {
    self.schedule = schedule
    self.card = card
    let today = schedule.today
    _selection = State(initialValue: today)
    _stripPosition = State(initialValue: ScrollPosition(x: SubscriptionCalendarLayout.stripOffset(of: today, in: schedule)))
    _shelfPosition = State(initialValue: ScrollPosition(x: SubscriptionCalendarLayout.shelfOffset(of: today, in: schedule)))
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      FocusRedirector(isEnabled: focusedDate == nil, redirect: focusStrip)
      strip
      FocusRedirector(redirect: { region == .strip ? focusShelf() : focusStrip() })
      shelf
    }
    .onPlayPauseDoublePress(isEnabled: selection != schedule.today, perform: returnToToday)
    .preference(
      key: SubscriptionCalendarTitleKey.self,
      value: SubscriptionCalendarTitle(month: selection, showsHint: selection != schedule.today))
    .onChange(of: focusedDate) { _, date in
      // 焦点离开日期条时保留选中的那天。
      guard let date else { return }
      region = .strip
      guard date != selection else { return }
      select(date, keepsSlideOrigin: true)
      withAnimation(scrollAnimation) { scrollShelfToSelection() }
    }
    .onChange(of: focusedCard) { _, id in
      guard let id, let day = schedule.days.first(where: { $0.focusIDs.contains(id) }) else { return }
      clearSlideOrigin()
      region = .shelf
      lastCard = id
      selection = day.date
    }
    .onChange(of: selection) { _, date in
      withAnimation(scrollAnimation) {
        stripPosition.scrollTo(x: SubscriptionCalendarLayout.stripOffset(of: date, in: schedule))
      }
    }
    .onChange(of: schedule) { old, new in scheduleChanged(from: old, to: new) }
    .onDisappear { clearSlideOrigin() }
  }

  /// 日期条和海报用同一个，两边一起动。
  private var scrollAnimation: Animation? { reduceMotion ? nil : .easeOut(duration: 0.3) }

  // MARK: - 焦点和滚动

  private func focusStrip() { focusedDate = selection }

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
    guard let ids = schedule.index(of: selection).map({ schedule.days[$0].focusIDs }),
      let target = ids.first(where: { $0 == lastCard }) ?? ids.first
    else { return }
    // 还在滑的话直接停到位，不等它滑完。
    if lastCard == nil { scrollShelfToSelection() }
    Task { @MainActor in focusedCard = target }
  }

  private func scrollShelfToSelection() {
    shelfPosition.scrollTo(x: SubscriptionCalendarLayout.shelfOffset(of: selection, in: schedule))
  }

  /// 可能隔着好几周，海报直接换到今天，不一路滑过去。
  /// 焦点先到日期条上的今天，那一格一直都在；原来在海报里的，再进到海报里。
  private func returnToToday() {
    let wasInShelf = region == .shelf
    select(schedule.today, keepsSlideOrigin: false)
    focusedDate = schedule.today
    scrollShelfToSelection()
    guard wasInShelf else { return }
    Task { @MainActor in focusShelf() }
  }

  /// 订阅有增减时前面几天会变宽变窄，两边都重新对齐；选中那天的位置没变就不动。
  private func scheduleChanged(from old: SubscriptionCalendarSchedule, to new: SubscriptionCalendarSchedule) {
    clearSlideOrigin()
    let (oldSelection, oldCard) = (selection, lastCard)
    // 过了零点，或选中的那天已经没有更新：回到今天。
    if old.today != new.today || new.index(of: selection) == nil { selection = new.today }
    if !new.days.contains(where: { day in day.date == selection && day.focusIDs.contains { $0 == lastCard } }) { lastCard = nil }

    let stripX = SubscriptionCalendarLayout.stripOffset(of: selection, in: new)
    if stripX != SubscriptionCalendarLayout.stripOffset(of: oldSelection, in: old) { stripPosition.scrollTo(x: stripX) }
    let shelfX = SubscriptionCalendarLayout.shelfOffset(of: selection, showing: lastCard, in: new)
    if shelfX != SubscriptionCalendarLayout.shelfOffset(of: oldSelection, showing: oldCard, in: old) {
      shelfPosition.scrollTo(x: shelfX)
    }
  }

  // MARK: - 日期条

  private var strip: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      // 不用 LazyHStack：焦点要能走到屏幕外隔着一段空档的日期，那一格得先在。
      HStack(spacing: SubscriptionCalendarLayout.stripSpacing) {
        ForEach(schedule.strip) { element in
          switch element {
          case .day(let date, let hasUpdates):
            dayCell(date, hasUpdates: hasUpdates)
          case .month(let month, _):
            SubscriptionCalendarMonthLabel(month: month)
          case .gap(let days, _):
            SubscriptionCalendarGapLabel(days: days)
          }
        }
      }
      .padding(.vertical, 20)
    }
    .scrollPosition($stripPosition)
    // 停在哪里由选中的日期决定，不跟焦点系统自己的滚动抢。
    .scrollTargetBehavior(
      SubscriptionCalendarScrollLimit(x: SubscriptionCalendarLayout.stripOffset(of: selection, in: schedule)))
    .scrollClipDisabled()
    // 放大的日期盖在下面的标题上。
    .zIndex(1)
  }

  @ViewBuilder
  private func dayCell(_ date: String, hasUpdates: Bool) -> some View {
    if hasUpdates {
      SubscriptionCalendarDayButton(
        date: date, today: schedule.today, items: schedule.index(of: date).map { schedule.days[$0].items } ?? [],
        isSelected: selection == date, action: focusShelf
      )
      .focused($focusedDate, equals: date)
    } else {
      SubscriptionCalendarDayLabel(date: date, today: schedule.today, items: [])
        .foregroundStyle(.white.opacity(0.24))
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
    return ScrollView(.horizontal, showsIndicators: false) {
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
                .focused($focusedCard, equals: item.id)
            } else {
              Color.clear.frame(width: SubscriptionCalendarLayout.cardWidth, height: 1)
            }
          }
        }
      }
      .padding(.bottom, 30)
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
    return VStack(alignment: .leading, spacing: 0) {
      SubscriptionCalendarDayTitle(date: day.date, today: schedule.today, count: day.items.count, dayWidth: width)
        .frame(width: width, alignment: .topLeading)
        // 标题不动，留够海报聚焦后往上长高的距离。
        .padding(.bottom, PosterCardFocus.topClearance(forImageSize: MediaCard.defaultPosterSize))
      if day.items.isEmpty {
        SubscriptionCalendarEmptyCard(isFocused: focusedCard == day.id)
          .focused($focusedCard, equals: day.id)
      } else {
        HStack(alignment: .top, spacing: SubscriptionCalendarLayout.cardSpacing) {
          ForEach(Array(day.items.enumerated()), id: \.element.id) { offset, item in slot(offset, item) }
        }
      }
    }
    .frame(width: width, alignment: .topLeading)
    .overlay(alignment: .topLeading) {
      if day.id != schedule.days.first?.id {
        Rectangle()
          .fill(.white.opacity(0.2))
          .frame(width: 2, height: 460)
          .offset(x: -SubscriptionCalendarLayout.daySpacing / 2 - 1)
          .accessibilityHidden(true)
      }
    }
  }
}

// MARK: - 尺寸

/// 日期条和海报的尺寸，以及某一天要滚到的位置。每一块宽度都固定，位置直接算出来，不用等视图挂上。
nonisolated enum SubscriptionCalendarLayout {
  static let stripSpacing: CGFloat = 8
  static let chipSize = CGSize(width: 118, height: 150)
  static let monthWidth: CGFloat = 74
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

  static func stripOffset(of date: String, in schedule: SubscriptionCalendarSchedule) -> CGFloat {
    let before = schedule.strip.prefix { $0.id != date }.reduce(0) { $0 + stripWidth($1) + stripSpacing }
    let content = schedule.strip.reduce(-stripSpacing) { $0 + stripWidth($1) + stripSpacing }
    return limited(before - stripLeadingDays * (chipSize.width + stripSpacing), contentWidth: content)
  }

  private static func stripWidth(_ element: SubscriptionCalendarSchedule.StripElement) -> CGFloat {
    switch element {
    case .day: chipSize.width
    case .month: monthWidth
    case .gap: gapWidth
    }
  }

  /// 两头都不滚过头。`ScrollPosition` 在 tvOS 18 上不管内容有多长，给多少滚多少。
  private static func limited(_ x: CGFloat, contentWidth: CGFloat) -> CGFloat {
    max(0, min(x, contentWidth - visibleWidth))
  }

  /// 那天贴在左边；给了 `card` 而它排在一屏以外时，再往右到刚好看得见它。
  static func shelfOffset(of date: String, showing card: String? = nil, in schedule: SubscriptionCalendarSchedule) -> CGFloat {
    let start = schedule.days.prefix { $0.date != date }
      .reduce(0) { $0 + dayWidth(itemCount: $1.items.count) + daySpacing }
    let index = schedule.index(of: date).flatMap { day in schedule.days[day].items.firstIndex { $0.id == card } } ?? 0
    let content = schedule.days.reduce(-daySpacing) { $0 + dayWidth(itemCount: $1.items.count) + daySpacing }
    return limited(
      start + CGFloat(max(0, index - (visibleCards - 1))) * (cardWidth + cardSpacing), contentWidth: content)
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
  let date: String
  let today: String
  let items: [SubscriptionCalendarItem]
  let isSelected: Bool
  let action: () -> Void

  var body: some View {
    Button(action: action) {
      SubscriptionCalendarDayLabel(date: date, today: today, items: items)
    }
    .buttonStyle(DayButtonStyle(isSelected: isSelected))
    .accessibilityLabel(accessibilityText)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
  }

  private var accessibilityText: String {
    let title = SubscriptionCalendarClock.dayTitle(date, today: today)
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
            .white.opacity(isFocused ? 1 : isSelected ? 0.15 : 0),
            in: .rect(cornerRadius: 24, style: .continuous))
          .scaleEffect(isFocused && !configuration.isPressed ? 1.1 : 1)
          .shadow(color: .black.opacity(isFocused ? 0.45 : 0), radius: 24, y: 14)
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
  let date: String
  let today: String
  let items: [SubscriptionCalendarItem]
  @Environment(\.subscriptionCalendarDayIsFocused) private var isFocused

  var body: some View {
    let isToday = date == today
    VStack(spacing: 2) {
      Text(SubscriptionCalendarClock.stripText(date, today: today))
        .font(.caption2.weight(isToday ? .bold : .medium))
        .opacity(isToday ? 1 : 0.6)
      Text(date.suffix(2).drop { $0 == "0" })
        .font(.title3.weight(isToday ? .heavy : .semibold))
        .monospacedDigit()
      progress
        // 一行两行占一样高，日期数字不会上下跳。
        .frame(height: Self.dotSize * 2 + Self.dotSpacing, alignment: .top)
        .padding(.top, 8)
    }
    .frame(width: SubscriptionCalendarLayout.chipSize.width, height: SubscriptionCalendarLayout.chipSize.height)
  }

  private static let dotSize: CGFloat = 8
  private static let dotSpacing: CGFloat = 5
  private static let dotsPerRow = 5
  private static let progressWidth = CGFloat(dotsPerRow) * (dotSize + dotSpacing) - dotSpacing

  /// 当天的进度：白色已下载，橙色播了还没下到，灰色还没播。
  /// 一部一个点，每行五个、最多两行；再多就数不过来了，改成一条，按数量分段。
  @ViewBuilder
  private var progress: some View {
    let states = [SubscriptionCalendarItem.State.obtained, .missing, .upcoming]
      .flatMap { state in items.filter { $0.state == state }.map(\.state) }
    if states.count <= Self.dotsPerRow * 2 {
      VStack(spacing: Self.dotSpacing) {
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
    let states: [SubscriptionCalendarItem.State] = [.obtained, .missing, .upcoming]
    let segments = states.map { state in (state: state, count: items.count { $0.state == state }) }.filter { $0.count > 0 }
    let spacing: CGFloat = 3
    let unit = (Self.progressWidth - spacing * CGFloat(max(0, segments.count - 1))) / CGFloat(max(1, items.count))
    return HStack(spacing: spacing) {
      ForEach(segments, id: \.state) { segment in
        Capsule()
          .fill(color(segment.state))
          .frame(width: unit * CGFloat(segment.count), height: Self.dotSize)
      }
    }
  }

  private func color(_ state: SubscriptionCalendarItem.State) -> Color {
    let base: Color = isFocused ? .black : .white
    return switch state {
    case .obtained: base.opacity(0.9)
    case .missing: .orange
    case .upcoming: base.opacity(0.35)
    }
  }
}

private struct SubscriptionCalendarMonthLabel: View {
  let month: Int

  var body: some View {
    Text("\(month)月")
      .font(.caption.bold())
      .foregroundStyle(.secondary)
      .frame(width: SubscriptionCalendarLayout.monthWidth, height: SubscriptionCalendarLayout.chipSize.height)
      .overlay(alignment: .leading) {
        Rectangle().fill(.white.opacity(0.2)).frame(width: 2, height: 82)
      }
      .accessibilityHidden(true)
  }
}

private struct SubscriptionCalendarGapLabel: View {
  let days: Int

  var body: some View {
    HStack(spacing: 12) {
      line
      VStack(spacing: 2) {
        Text("\(days) 天")
        Text("没有更新")
      }
      .font(.caption2)
      .foregroundStyle(.secondary)
      .fixedSize()
      line
    }
    .frame(width: SubscriptionCalendarLayout.gapWidth, height: SubscriptionCalendarLayout.chipSize.height)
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

  var body: some View {
    let title = SubscriptionCalendarClock.dayTitle(date, today: today)
    HStack(alignment: .firstTextBaseline, spacing: 12) {
      Text(title.main)
        .font(.callout.bold())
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
