#if DEBUG
import SwiftUI
import UIKit

struct UIPreviewSceneExitActionKey: EnvironmentKey {
  static let defaultValue: (() -> Void)? = nil
}

/// 给没有任何可聚焦内容的预览页（纯加载页等）用的焦点落点。
/// 用 UIKit 视图而不是 SwiftUI `Button`：Button 的白色焦点光斑会盖住页面标题，
/// 而这里只需要接收 Menu，不需要任何视觉焦点。
struct UIPreviewExitFocusView: UIViewRepresentable {
  typealias UIViewType = ExitFocusView

  let action: () -> Void

  func makeUIView(context: UIViewRepresentableContext<UIPreviewExitFocusView>) -> ExitFocusView {
    let view = ExitFocusView()
    view.onExit = action
    return view
  }

  func updateUIView(
    _ uiView: ExitFocusView,
    context: UIViewRepresentableContext<UIPreviewExitFocusView>
  ) {
    uiView.onExit = action
  }

  final class ExitFocusView: UIView {
    var onExit: (() -> Void)?

    override var canBecomeFocused: Bool { true }

    override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
      guard presses.contains(where: { $0.type == .menu }) else {
        super.pressesBegan(presses, with: event)
        return
      }
      onExit?()
    }
  }
}

extension EnvironmentValues {
  /// 由预览目录注入：让 Sheet、播放器等子视图能把 Menu 交回目录，而不是依赖当前焦点。
  var uiPreviewSceneExit: (() -> Void)? {
    get { self[UIPreviewSceneExitActionKey.self] }
    set { self[UIPreviewSceneExitActionKey.self] = newValue }
  }
}
#endif
