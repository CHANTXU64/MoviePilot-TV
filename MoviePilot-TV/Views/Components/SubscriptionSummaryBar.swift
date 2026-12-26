import SwiftUI

/// 「订阅」和「历史」顶部的摘要，也是筛选：每颗胶囊写一类有几部，按下就只看这些。
/// 最右边是订阅者菜单和类型菜单。
struct SubscriptionSummaryBar<Group: Hashable & Sendable>: View {
  let summary: SubscriptionSummary<Group>
  let selection: Group
  /// 列表里出现的订阅者；不标订阅者时为空。
  let subscribers: [SubscriberBadge]
  let onSelect: (Group) -> Void
  let onSelectFilter: (SubscriptionFilter) -> Void

  private enum Target: Hashable {
    case tile(Group)
    case subscriber
    case type
  }

  @FocusState private var focused: Target?

  /// 和下面六列海报一样宽，类型菜单与最后一列右边对齐。
  private var rowWidth: CGFloat {
    DetailExpansionGridLayout.width(
      columnWidth: MediaCard.defaultPosterSize.width, columnCount: MediaCard.defaultGridColumns.count)
  }

  var body: some View {
    VStack(spacing: 0) {
      FocusRedirector(isEnabled: focused == nil, redirect: focusSelection)
      HStack(spacing: 20) {
        ForEach(summary.tiles) { tile in
          ShelfChip(
            title: tile.title,
            count: tile.count,
            needsAttention: tile.needsAttention,
            isSelected: tile.group == selection,
            isFocused: focused == .tile(tile.group)
          ) {
            onSelect(tile.group)
          }
          .focused($focused, equals: .tile(tile.group))
        }
        Spacer(minLength: 0)
        if subscribers.count > 1 {
          SubscriberMenu(subscribers: subscribers, selection: filterBinding(\.subscriber))
            .focused($focused, equals: .subscriber)
        }
        if !summary.types.isEmpty {
          ShelfMenuPicker(
            title: "类型",
            selection: filterBinding(\.type),
            options: summary.types.map { PickerOption(title: $0.title, value: $0) },
            // 和左边带数量的胶囊一样大。
            font: .body
          )
          .focused($focused, equals: .type)
        }
      }
      .frame(width: rowWidth)
      FocusRedirector(isEnabled: focused == nil, redirect: focusSelection)
    }
    .focusSection()
  }

  private func filterBinding<Value>(_ keyPath: WritableKeyPath<SubscriptionFilter, Value>) -> Binding<Value> {
    Binding(
      get: { summary.filter[keyPath: keyPath] },
      set: {
        var filter = summary.filter
        filter[keyPath: keyPath] = $0
        onSelectFilter(filter)
      })
  }

  /// 从标签栏下来、从海报上来，都先停在正在看的那一颗。
  private func focusSelection() {
    focused = .tile(selection)
  }
}

/// 只看谁加的。按钮只放头像不写名字：分类多的时候这一行没有地方。
private struct SubscriberMenu: View {
  let subscribers: [SubscriberBadge]
  @Binding var selection: String?

  var body: some View {
    let selected = subscribers.first { $0.name == selection }
    Menu {
      Picker("订阅者", selection: $selection) {
        Label("所有人", systemImage: AppSymbol.everyone)
          .tag(String?.none)
        ForEach(subscribers, id: \.name) { subscriber in
          Label {
            Text(PickerOption(title: subscriber.name, value: subscriber.name).singleLineMenuTitle)
          } icon: {
            Image(uiImage: subscriber.mark)
          }
          .tag(String?.some(subscriber.name))
        }
      }
      .pickerStyle(.inline)
    } label: {
      HStack(spacing: 12) {
        // 头像叠在图标的位置上，选了人按钮大小不变。
        Image(systemName: AppSymbol.everyone)
          .opacity(selected == nil ? 1 : 0)
          .overlay {
            if let selected { Image(uiImage: selected.mark) }
          }
        MenuDisclosureMark()
      }
      .font(.body)
    }
    .menuStyle(.button)
    .buttonBorderShape(.capsule)
    .accessibilityLabel("订阅者")
    .accessibilityValue(selected?.name ?? "所有人")
  }
}
