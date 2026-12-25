import SwiftUI

/// 「订阅」页顶部的摘要，也是筛选：每颗胶囊写一种状态有几部，按下就只看这些。最右边是类型菜单。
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

  /// 和下面六列海报一样宽，类型菜单与最后一列右边对齐。
  private static let rowWidth = DetailExpansionGridLayout.width(
    columnWidth: MediaCard.defaultPosterSize.width, columnCount: MediaCard.defaultGridColumns.count)

  var body: some View {
    VStack(spacing: 0) {
      FocusRedirector(isEnabled: focused == nil, redirect: focusSelection)
      HStack(spacing: 20) {
        ForEach(summary.tiles) { tile in
          ShelfChip(
            title: tile.title,
            count: tile.count,
            needsAttention: tile.group == .noResource,
            isSelected: tile.group == selection,
            isFocused: focused == .tile(tile.group)
          ) {
            onSelect(tile.group)
          }
          .focused($focused, equals: .tile(tile.group))
        }
        Spacer(minLength: 0)
        if summary.hasBothTypes || type != .all {
          ShelfMenuPicker(
            title: "类型",
            selection: Binding(get: { type }, set: { onSelectType($0) }),
            options: SubscriptionTypeFilter.allCases.map { PickerOption(title: $0.title, value: $0) }
          )
          .focused($focused, equals: .type)
        }
      }
      .frame(width: Self.rowWidth)
      FocusRedirector(isEnabled: focused == nil, redirect: focusSelection)
    }
    .focusSection()
  }

  /// 从标签栏下来、从海报上来，都先停在正在看的那一颗。
  private func focusSelection() {
    focused = .tile(selection)
  }
}
