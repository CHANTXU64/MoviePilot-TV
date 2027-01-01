import SwiftUI

struct ShelfMenuOptionGroup<Value: Hashable>: Identifiable {
  let id: Value
  /// 没有标题的分组直接显示在第一层。
  let title: String?
  let options: [PickerOption<Value>]
}

/// 货架行头的下拉选择：当前值后面跟上下箭头，与 Sheet 里的菜单行（`SheetPicker`）同一个标记，
/// 一眼能和直接生效的胶囊、按钮区分开。选项多到胶囊放不下（如季很多）或本来就是一组设置（剧集组）时用它。
struct ShelfMenuPicker<Value: Hashable>: View {
  /// 菜单标题与无障碍名称
  let title: String
  @Binding var selection: Value
  let options: [PickerOption<Value>]
  /// 按钮上的文字由当前值生成，如「剧集组：默认」；不传时只显示当前值。
  var label: ((String) -> String)? = nil
  var groups: [ShelfMenuOptionGroup<Value>] = []
  /// 不传时用系统按钮的字号。
  var font: Font? = nil

  var body: some View {
    let selected = options.first { $0.value == selection }
    let value = selected?.title ?? SheetPicker<Value>.displayTitle(for: selection, in: options)
    Menu {
      if groups.isEmpty {
        picker(options)
      } else {
        ForEach(groups) { group in
          if let groupTitle = group.title {
            Menu(groupTitle) {
              groupChoices(group.options)
            }
            .menuOrder(.fixed)
          } else {
            groupChoices(group.options)
          }
        }
      }
    } label: {
      let text = MenuButtonLabel(text: label?(value) ?? value, detail: selected?.detail)
      if let font { text.font(font) } else { text }
    }
    .menuStyle(.button)
    .menuOrder(groups.isEmpty ? .automatic : .fixed)
    .buttonBorderShape(.capsule)
    .accessibilityLabel(title)
    .accessibilityValue(selected?.titleWithDetail ?? value)
  }

  private func picker(_ choices: [PickerOption<Value>]) -> some View {
    Picker(title, selection: $selection) {
      ForEach(choices) { option in
        option.menuLabel().tag(option.value)
      }
    }
    .pickerStyle(.inline)
  }

  @ViewBuilder
  private func groupChoices(_ choices: [PickerOption<Value>]) -> some View {
    if choices.contains(where: { $0.value == selection }) {
      picker(choices)
    } else {
      // 当前项在另一个子菜单时，这里没有选中项。
      ForEach(choices) { option in
        Button { selection = option.value } label: { option.menuLabel() }
      }
    }
  }
}

/// 下拉菜单按钮的文字：当前值后面跟上下箭头，表示点开是选项菜单。
/// `ShelfMenuPicker` 和自己拼菜单的页面按钮（如探索页插件多选）共用。
struct MenuButtonLabel: View {
  let text: String
  var detail: String? = nil

  var body: some View {
    HStack(spacing: 12) {
      Text(text)
        .lineLimit(1)
      if let detail {
        Text(detail)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: true, vertical: false)
      }
      MenuDisclosureMark()
    }
  }
}

/// 详情页头部只有图标的菜单按钮：图标后面跟向上的箭头，表示按下是展开，不是立刻执行。
struct HeroMenuLabel: View {
  let systemImage: String

  var body: some View {
    HStack(spacing: 12) {
      Image(systemName: systemImage)
        .foregroundStyle(.primary)
      MenuDisclosureMark(systemImage: AppSymbol.actionMenuDisclosure)
    }
  }
}

/// 按钮后面的箭头，表示点开是菜单：选一个值用上下箭头，展开一组操作用 `AppSymbol.actionMenuDisclosure`。
struct MenuDisclosureMark: View {
  var systemImage = AppSymbol.menuDisclosure

  var body: some View {
    Image(systemName: systemImage)
      .font(.caption.bold())
      .foregroundStyle(.secondary)
      .accessibilityHidden(true)
  }
}
