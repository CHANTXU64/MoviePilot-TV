import SwiftUI

/// 透明的焦点跳转条：焦点移进来时立刻交给 `redirect` 指定的真实控件，自己不留焦点。
///
/// 用在 Focus Engine 按几何位置会落错地方的入口，比如从上方下移时要停在当前选中的胶囊、而不是正下方那一个。
/// 高 1pt、参与布局。只在需要时切换 `isEnabled`，不要按条件插入或移除，否则所在行会跟着上下动 1pt。
/// 焦点已经在要跳去的那组控件里时必须关掉，否则往外移动会被它拦回来。
struct FocusRedirector: View {
  var isEnabled = true
  /// 把焦点写到真实控件上。
  let redirect: () -> Void

  @FocusState private var isFocused: Bool

  var body: some View {
    Color.clear
      .frame(height: 1)
      .focusable(isEnabled)
      .focused($isFocused)
      .onChange(of: isFocused) { _, focused in
        guard focused else { return }
        redirect()
        isFocused = false
      }
      .accessibilityHidden(true)
  }
}
