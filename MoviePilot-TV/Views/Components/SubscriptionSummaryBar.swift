import SwiftUI

/// 「订阅」页顶部的摘要，也是筛选：按下哪格，下面就只看哪些。最后是类型菜单。
struct SubscriptionSummaryBar: View {
  let summary: SubscriptionSummary
  let selection: SubscriptionStatus.Group?
  let type: SubscriptionTypeFilter
  let onSelect: (SubscriptionStatus.Group?) -> Void
  let onSelectType: (SubscriptionTypeFilter) -> Void

  private enum Target: Hashable {
    case tile(SubscriptionStatus.Group?)
    case type
  }

  @FocusState private var focused: Target?

  private static let rowWidth = DetailExpansionGridLayout.width(
    columnWidth: MediaCard.defaultPosterSize.width, columnCount: MediaCard.defaultGridColumns.count)
  /// 五格加上最后的菜单正好和下面六列海报一样宽。
  private static let tileWidth: CGFloat = 268

  var body: some View {
    VStack(spacing: 0) {
      FocusRedirector(isEnabled: focused == nil, redirect: focusSelection)
      HStack(spacing: 20) {
        ForEach(summary.tiles) { tile in
          let isFocused = focused == .tile(tile.group)
          Button {
            onSelect(tile.group)
          } label: {
            SubscriptionSummaryTile(tile: tile, isFocused: isFocused)
          }
          .buttonStyle(TileButtonStyle(isSelected: tile.group == selection))
          .frame(width: Self.tileWidth)
          .focused($focused, equals: .tile(tile.group))
          .accessibilityAddTraits(tile.group == selection ? .isSelected : [])
        }
        if summary.hasBothTypes || type != .all {
          ShelfMenuPicker(
            title: "类型",
            selection: Binding(get: { type }, set: { onSelectType($0) }),
            options: SubscriptionTypeFilter.allCases.map { PickerOption(title: $0.title, value: $0) }
          )
          .focused($focused, equals: .type)
        }
        Spacer(minLength: 0)
      }
      .frame(width: Self.rowWidth)
      FocusRedirector(isEnabled: focused == nil, redirect: focusSelection)
    }
    .focusSection()
  }

  /// 从标签栏下来、从海报上来，都先停在正在看的那一格。
  private func focusSelection() {
    focused = .tile(selection)
  }

  /// 底色和胶囊选择器一样：选中的深灰，亮白只留给焦点。
  private struct TileButtonStyle: ButtonStyle {
    let isSelected: Bool

    func makeBody(configuration: Configuration) -> some View {
      TileBody(configuration: configuration, isSelected: isSelected)
    }

    private struct TileBody: View {
      let configuration: Configuration
      let isSelected: Bool
      @Environment(\.isFocused) private var isFocused

      var body: some View {
        let appearance = ShelfChipAppearance.resolve(isSelected: isSelected, isFocused: isFocused)
        let shape = RoundedRectangle(cornerRadius: TextCardFocusAppearance.cornerRadius, style: .continuous)
        configuration.label
          .foregroundStyle(appearance.foreground)
          .background(shape.fill(appearance.tint ?? .white))
          .scaleEffect(isFocused && !configuration.isPressed ? TextCardFocusAppearance.focusedScale : 1)
          .shadow(color: .black.opacity(isFocused ? 0.45 : 0), radius: 24, y: 14)
          .animation(.easeOut(duration: 0.18), value: isFocused)
          .animation(.easeInOut(duration: 0.1), value: configuration.isPressed)
      }
    }
  }
}

private struct SubscriptionSummaryTile: View {
  let tile: SubscriptionSummary.Tile
  let isFocused: Bool

  var body: some View {
    HStack(spacing: 14) {
      Text(tile.count, format: .number.grouping(.never))
        .font(.title3.bold())
        .monospacedDigit()
        .foregroundStyle(tile.group == .noResource && !isFocused ? AnyShapeStyle(.orange) : AnyShapeStyle(.foreground))
      VStack(alignment: .leading, spacing: 2) {
        Text(tile.title)
          .font(.caption.bold())
          .minimumScaleFactor(0.8)
        Text(tile.detail)
          .font(.caption2)
          .opacity(0.75)
      }
      .lineLimit(1)
      Spacer(minLength: 0)
    }
    .padding(.horizontal, 18)
    .frame(maxWidth: .infinity, minHeight: 92, alignment: .leading)
    .accessibilityElement(children: .combine)
  }
}
