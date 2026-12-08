import SwiftUI

/// 订阅页的「日历」：上面一排日期，下面是选中那天要播出的订阅。
///
/// 焦点停在哪一天就显示哪一天，不用按确认；按下日期把焦点直接送进当天的海报。
/// 进来时日期排停在今天，左边留两天；「今天」按钮回到这个位置。
/// 从上方或下方移回日期排时落在选中的那一天，不按几何位置落到正上方/正下方的日期。
/// 现在用的是临时数据（`SubscribeCalendarPreviewData`），海报按下还没有动作。
struct SubscribeCalendarView: View {
  @State private var schedule: SubscribeCalendarSchedule
  @State private var selectedDay: SubscribeCalendarDay
  @FocusState private var focusedDay: SubscribeCalendarDay?
  @FocusState private var focusedEventID: String?
  /// 日期排滚到的位置：贴在左边的那一天。
  @State private var stripLeadingDay: SubscribeCalendarDay?

  /// 今天左边留几天，看得到刚播过的。
  private static let daysBeforeTodayInView = 2

  init(today: SubscribeCalendarDay = .today()) {
    let schedule = SubscribeCalendarSchedule(
      events: SubscribeCalendarPreviewData.events(today: today), today: today)
    _schedule = State(initialValue: schedule)
    _selectedDay = State(initialValue: today)
    _stripLeadingDay = State(initialValue: today.adding(days: -Self.daysBeforeTodayInView))
  }

  var body: some View {
    let selectedEvents = schedule.events(on: selectedDay)
    VStack(alignment: .leading, spacing: 0) {
      header

      FocusRedirector(isEnabled: focusedDay == nil, redirect: focusSelectedDay)

      dayStrip

      FocusRedirector(isEnabled: focusedDay == nil, redirect: focusSelectedDay)

      daySection(events: selectedEvents)
    }
    .onChange(of: focusedDay) { _, day in
      // 焦点离开日期排时保留原来选中的那天。
      guard let day else { return }
      selectedDay = day
    }
  }

  // MARK: - 月份与回到今天

  private var header: some View {
    HStack(alignment: .firstTextBaseline, spacing: 30) {
      Text(selectedDay.monthText)
        .font(.title3)
        .bold()
        .contentTransition(.numericText())
        .animation(.default, value: selectedDay.month)

      Spacer()

      // 只选中今天并滚回去，焦点留在按钮上；日期是懒加载的，滚动还没到位时今天那格可能还没建出来。
      // 之后按下键，经焦点跳转条落到今天。
      Button("今天") {
        selectedDay = schedule.today
        withAnimation {
          stripLeadingDay = schedule.today.adding(days: -Self.daysBeforeTodayInView)
        }
      }
    }
    .padding(.horizontal, 8)
    // 从日期排任一位置上移都能进到这一行，不会因为按钮在最右边而直接跳去页顶的分段控件。
    .focusSection()
  }

  // MARK: - 日期排

  private var dayStrip: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      // 用 LazyHStack：普通 HStack 不认 `scrollPosition` 的初始位置，进来时会停在最早那天。
      LazyHStack(spacing: 16) {
        ForEach(schedule.days, id: \.self) { day in
          SubscribeCalendarDayChip(
            day: day,
            today: schedule.today,
            eventCount: schedule.events(on: day).count,
            isSelected: selectedDay == day,
            isFocused: focusedDay == day
          ) {
            focusedEventID = schedule.events(on: day).first?.id
          }
          .focused($focusedDay, equals: day)
        }
      }
      .scrollTargetLayout()
      .padding(.vertical, 24)
      .padding(.horizontal, 8)
    }
    .scrollPosition(id: $stripLeadingDay, anchor: .leading)
    .scrollClipDisabled()
    // 聚焦放大的胶囊盖在下方标题上面。
    .zIndex(1)
  }

  private func focusSelectedDay() {
    focusedDay = selectedDay
  }

  // MARK: - 选中那天的订阅

  private func daySection(events: [SubscribeCalendarEvent]) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      Text(sectionTitle(eventCount: events.count))
        .font(.callout)
        .bold()
        .foregroundStyle(.secondary)
        .focusLiftHeaderPart()
        .padding(.leading, 8)

      if events.isEmpty {
        Text(selectedDay < schedule.today ? "这一天没有订阅更新" : "这一天暂时没有要播出的订阅")
          .font(.callout)
          .foregroundStyle(.tertiary)
          .padding(.leading, 8)
          .frame(height: MediaCard.defaultPosterSize.height + 55, alignment: .center)
      } else {
        ScrollView(.horizontal, showsIndicators: false) {
          // 有集名的卡片多一行字，顶部对齐，海报才排在同一条线上。
          LazyHStack(alignment: .top, spacing: 40) {
            ForEach(events) { event in
              eventCard(event)
                .focused($focusedEventID, equals: event.id)
            }
          }
          .padding(.top, 25)
          .padding(.bottom, 30)
        }
        .scrollClipDisabled()
        .focusSection()
        // 换一天从头显示，不沿用上一天横向滚到的位置。
        .id(selectedDay)
      }
    }
    .focusLiftRow(cardImageSize: MediaCard.defaultPosterSize)
  }

  private func sectionTitle(eventCount: Int) -> String {
    let date = "\(selectedDay.dateText(relativeTo: schedule.today)) \(selectedDay.weekdayText)"
    let parts = [selectedDay.relativeText(to: schedule.today), date, eventCount > 0 ? "\(eventCount) 项更新" : nil]
    return parts.compactMap { $0 }.joined(separator: " · ")
  }

  private func eventCard(_ event: SubscribeCalendarEvent) -> some View {
    MediaCard(
      title: event.title,
      posterUrl: APIService.shared.getPosterImageUrl(posterPath: event.posterPath),
      posterFallbackUrl: APIService.shared.getPosterImageUrlOriginal(posterPath: event.posterPath),
      typeText: event.mediaType,
      bottomLeftText: event.episodeText,
      bottomLeftSecondaryText: event.libraryText(today: schedule.today),
      subTitleBelow: event.episodeTitle
    )
  }
}

/// 日期排里的一天：星期（今天写「今天」）、日期，下面用最多三个小圆点表示当天有几项更新。
private struct SubscribeCalendarDayChip: View {
  let day: SubscribeCalendarDay
  let today: SubscribeCalendarDay
  let eventCount: Int
  let isSelected: Bool
  let isFocused: Bool
  let action: () -> Void

  private static let maximumDots = 3

  var body: some View {
    let appearance = ShelfChipAppearance.resolve(isSelected: isSelected, isFocused: isFocused)
    // 没有更新的日子再淡一档，一眼看出哪几天有剧。
    let dimsEmptyDay = eventCount == 0 && !isSelected && !isFocused
    Button(action: action) {
      VStack(spacing: 6) {
        Text(day == today ? "今天" : day.weekdayText)
          .font(.caption2)
          .fontWeight(day == today ? .bold : .regular)
        Text("\(day.day)")
          .font(.title3)
          .fontWeight(.semibold)
          .monospacedDigit()
        HStack(spacing: 5) {
          ForEach(0..<min(eventCount, Self.maximumDots), id: \.self) { _ in
            Circle().frame(width: 7, height: 7)
          }
        }
        .frame(height: 7)
      }
      .foregroundStyle(appearance.foreground.opacity(dimsEmptyDay ? 0.6 : 1))
      .frame(width: 76, height: 104)
    }
    .buttonStyle(.borderedProminent)
    .buttonBorderShape(.roundedRectangle(radius: 22))
    .tint(appearance.tint)
    .accessibilityLabel(accessibilityLabel)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
  }

  private var accessibilityLabel: String {
    let date = "\(day.dateText(relativeTo: today)) \(day.weekdayText)"
    let count = eventCount > 0 ? "\(eventCount) 项更新" : "没有更新"
    return [day.relativeText(to: today), date, count].compactMap { $0 }.joined(separator: "，")
  }
}
