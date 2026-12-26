import SwiftUI

/// 整张卡已经在横排内时不动，只补超出可视区的那一段。坐标均以滚动内容为准。
nonisolated enum HorizontalFocusVisibility {
  static func offset(
    revealing card: CGRect, in viewport: CGRect, contentWidth: CGFloat
  ) -> CGFloat? {
    guard card.width > 0, card.width <= viewport.width, viewport.width < contentWidth,
      card.minX.isFinite, card.maxX.isFinite, viewport.minX.isFinite, contentWidth.isFinite
    else { return nil }
    let proposed: CGFloat
    if card.minX < viewport.minX {
      proposed = card.minX
    } else if card.maxX > viewport.maxX {
      proposed = card.maxX - viewport.width
    } else {
      return nil
    }
    let x = min(max(0, proposed), contentWidth - viewport.width)
    return abs(x - viewport.minX) > 0.5 ? x : nil
  }

  @MainActor static func frame(of item: any UIFocusItem, in scroll: UIScrollView) -> CGRect? {
    if let view = item as? UIView { return view.convert(view.bounds, to: scroll) }
    var environment = item.parentFocusEnvironment
    while let current = environment, current.focusItemContainer == nil {
      environment = current.parentFocusEnvironment
    }
    return environment?.focusItemContainer?.coordinateSpace.convert(item.frame, to: scroll)
  }
}

extension View {
  /// 在横排内容上注册一次。只有刷新能改变同一项的位置时才需要提供身份和坐标。
  func keepingFocusedCardVisible(inset: CGFloat = 0, focus: String? = nil, position: CGFloat? = nil) -> some View {
    background(HorizontalFocusReader(inset: inset, focus: focus, position: position).allowsHitTesting(false))
  }
}

private struct HorizontalFocusReader: UIViewRepresentable {
  let inset: CGFloat
  let focus: String?
  let position: CGFloat?

  func makeUIView(context: UIViewRepresentableContext<Self>) -> Reader { Reader() }
  func updateUIView(_ view: Reader, context: UIViewRepresentableContext<Self>) {
    view.inset = inset
    view.updateLayout(focus: focus, position: position)
  }

  final class Reader: UIView {
    nonisolated deinit { NotificationCenter.default.removeObserver(self) }

    var inset: CGFloat = 0

    private var focus: String?
    private var position: CGFloat?

    // 焦点未变但数据重排时没有焦点事件。等这一轮布局完成后复核一次。
    func updateLayout(focus: String?, position: CGFloat?) {
      defer {
        self.focus = focus
        self.position = position
      }
      guard let focus, focus == self.focus, let position, self.position != position,
        let window, let item = UIFocusSystem.focusSystem(for: window)?.focusedItem,
        enclosingScroll?.contains(item) == true else { return }
      DispatchQueue.main.async { [weak self, weak item] in
        guard let self, let item, self.focus == focus, self.position == position else { return }
        self.revealFocus(expected: item)
      }
    }

    override func didMoveToWindow() {
      super.didMoveToWindow()
      let center = NotificationCenter.default
      center.removeObserver(self, name: UIFocusSystem.didUpdateNotification, object: nil)
      guard window != nil else { return }
      center.addObserver(
        self, selector: #selector(focusChanged(_:)), name: UIFocusSystem.didUpdateNotification, object: nil)
    }

    private var enclosingScroll: UIScrollView? {
      var ancestor = superview
      while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
      return ancestor as? UIScrollView
    }

    // SwiftUI 的焦点绑定可晚于 UIKit 通知。直接使用本轮系统目标，包含行末的更多和重试。
    @objc private func focusChanged(_ notification: Notification) {
      guard let info = notification.userInfo,
        let context = info[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext,
        let item = context.nextFocusedItem,
        let scroll = enclosingScroll, scroll.contains(item), window?.isKeyWindow == true,
        let coordinator = info[UIFocusSystem.animationCoordinatorUserInfoKey] as? UIFocusAnimationCoordinator
      else { return }
      // 非方向请求（如从日期跳到远处的海报）可以直接跨几屏，等本轮布局提交后再定位。
      if context.focusHeading.isEmpty {
        DispatchQueue.main.async { [weak self, weak item] in
          guard let self, let item else { return }
          self.revealFocus(expected: item)
        }
        return
      }
      coordinator.addCoordinatedAnimations({ [weak self, weak item] in
        guard let self, let item else { return }
        self.revealFocus(expected: item)
      }, completion: nil)
    }

    private func revealFocus(expected: any UIFocusItem) {
      guard let window, window.isKeyWindow,
        let item = UIFocusSystem.focusSystem(for: window)?.focusedItem,
        item === expected,
        let scroll = enclosingScroll, scroll.isScrollEnabled, scroll.contains(item),
        let frame = HorizontalFocusVisibility.frame(of: item, in: scroll)
      else { return }
      let insets = scroll.adjustedContentInset
      guard let x = HorizontalFocusVisibility.offset(
        revealing: frame.insetBy(dx: -inset, dy: 0), in: scroll.bounds.inset(by: insets),
        contentWidth: scroll.contentSize.width)
      else { return }
      scroll.setContentOffset(CGPoint(x: x - insets.left, y: scroll.contentOffset.y), animated: false)
    }
  }
}
