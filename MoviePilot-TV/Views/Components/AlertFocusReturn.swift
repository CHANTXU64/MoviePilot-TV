import SwiftUI

extension View {
  /// 从长按菜单弹出的确认框关掉后，焦点回到这张卡片。
  ///
  /// 菜单收起后，系统要过近一秒才把焦点还给卡片。确认框在这之前就弹出来，系统不知道关掉后该还给谁，
  /// 会放到标签栏。要在关掉的同一刻写回；等确认框收完再写，焦点会先跳到别处，页面也跟着动一下。
  func returnsFocus(afterAlert isPresented: Bool) -> some View {
    modifier(AlertFocusReturn(isPresented: isPresented))
  }
}

/// 只向当前视图的祖先报告。卡片被刷新移除时，覆盖状态随视图一起撤下。
nonisolated struct CardAlertPresentedKey: PreferenceKey {
  static let defaultValue = false
  static func reduce(value: inout Bool, nextValue: () -> Bool) {
    value = value || nextValue()
  }
}

private struct AlertFocusReturn: ViewModifier {
  let isPresented: Bool
  @FocusState private var isFocused: Bool

  func body(content: Content) -> some View {
    content
      .focused($isFocused)
      .preference(key: CardAlertPresentedKey.self, value: isPresented)
      .onChange(of: isPresented) { _, isPresented in
        if !isPresented { isFocused = true }
      }
  }
}
