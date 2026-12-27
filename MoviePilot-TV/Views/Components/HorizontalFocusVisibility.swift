import SwiftUI

/// 整张卡已经在横排内时不动，只补超出可视区的那一段。坐标均以滚动内容为准。
nonisolated enum HorizontalFocusVisibility {
  static func offset(
    revealing card: CGRect, in viewport: CGRect, contentWidth: CGFloat, inset: CGFloat = 0
  ) -> CGFloat? {
    guard card.width > 0, card.width <= viewport.width, viewport.width < contentWidth,
      card.minX.isFinite, card.maxX.isFinite, viewport.minX.isFinite, contentWidth.isFinite
    else { return nil }
    // 系统已露出整张卡时，不为补装饰留白再滚一次。
    let margin = min(inset, (viewport.width - card.width) / 2)
    let proposed: CGFloat
    if card.minX < viewport.minX - 0.5 {
      proposed = card.minX - margin
    } else if card.maxX > viewport.maxX + 0.5 {
      proposed = card.maxX - viewport.width + margin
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

/// 连按时，下一张还在屏外，LazyHStack 可能来不及给焦点引擎提供目标。
/// 放在等间距 HStack 内，只挂载锚点两侧各一屏再多一张。省略部分保留原宽，
/// 窗口跟着焦点移动时，其他卡片和行尾的坐标不变。索引相对当前页从 0 开始。
struct FocusShelfCards<Items: RandomAccessCollection, Card: View>: View
where Items.Index == Int, Items.Element: Identifiable {
  let items: Items
  let anchorID: Items.Element.ID?
  let width: CGFloat
  var spacing: CGFloat = 40
  @ViewBuilder let card: (Int, Items.Element) -> Card

  var body: some View {
    let anchor = anchorID.flatMap { id in items.firstIndex { $0.id == id } } ?? items.startIndex
    let radius = Int((UIScreen.main.bounds.width / (width + spacing)).rounded(.up)) + 1
    let start = max(items.startIndex, anchor - radius)
    let end = min(items.endIndex, anchor + radius + 1)
    gap(start - items.startIndex)
    ForEach(Array(items[start..<end].enumerated()), id: \.element.id) { entry in
      card(start - items.startIndex + entry.offset, entry.element)
    }
    gap(items.endIndex - end)
  }

  @ViewBuilder private func gap(_ count: Int) -> some View {
    if count > 0 {
      Color.clear
        .frame(width: CGFloat(count) * (width + spacing) - spacing, height: 1)
        .accessibilityHidden(true)
    }
  }
}

/// 左右移动交给系统。焦点动画和滚动可以先后结束，两个事件都按此刻的焦点复核。
struct FocusedCardScrollView<Content: View>: View {
  var focus: String? = nil
  var position: CGFloat? = nil
  var inset: CGFloat = 0
  @ViewBuilder let content: () -> Content

  @State private var movement = HorizontalFocusReader.Movement()

  var body: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      content().background {
        HorizontalFocusReader(movement: movement, inset: inset, focus: focus, position: position)
          .allowsHitTesting(false)
      }
    }
    .onScrollPhaseChange { _, phase in
      movement.isScrolling = phase.isScrolling
      if phase == .idle { movement.reader?.checkAfterLayout() }
    }
  }
}

private struct HorizontalFocusReader: UIViewRepresentable {
  /// 同一个横排的滚动阶段只供可见性检查读取，不触发卡片重新布局。
  final class Movement {
    nonisolated deinit {}

    weak var reader: Reader?
    var isScrolling = false
  }

  let movement: Movement
  let inset: CGFloat
  let focus: String?
  let position: CGFloat?

  func makeUIView(context: UIViewRepresentableContext<Self>) -> Reader {
    let view = Reader()
    view.movement = movement
    movement.reader = view
    return view
  }

  func updateUIView(_ view: Reader, context: UIViewRepresentableContext<Self>) {
    view.inset = inset
    view.updateLayout(focus: focus, position: position)
  }

  final class Reader: UIView {
    nonisolated deinit { NotificationCenter.default.removeObserver(self) }

    weak var movement: Movement?
    var inset: CGFloat = 0

    private var focus: String?
    private var position: CGFloat?

    // 焦点未变但数据重排时没有焦点事件。等这一轮布局完成后复核一次。
    func updateLayout(focus: String?, position: CGFloat?) {
      defer {
        self.focus = focus
        self.position = position
      }
      guard let focus, focus == self.focus, let position, self.position != position else { return }
      checkAfterLayout()
    }

    func checkAfterLayout() {
      guard let window, let item = UIFocusSystem.focusSystem(for: window)?.focusedItem,
        enclosingScroll?.contains(item) == true else { return }
      DispatchQueue.main.async { [weak self, weak item] in
        guard let self, let item else { return }
        self.revealFocus(expected: item)
      }
    }

    override func didMoveToWindow() {
      super.didMoveToWindow()
      let center = NotificationCenter.default
      center.removeObserver(self, name: UIFocusSystem.didUpdateNotification, object: nil)
      #if DEBUG
        center.removeObserver(self, name: UIFocusSystem.movementDidFailNotification, object: nil)
      #endif
      guard window != nil else {
        if movement?.reader === self { movement?.isScrolling = false }
        return
      }
      #if DEBUG
        center.addObserver(
          self, selector: #selector(logFailedMove(_:)), name: UIFocusSystem.movementDidFailNotification, object: nil)
      #endif
      center.addObserver(
        self, selector: #selector(focusChanged(_:)), name: UIFocusSystem.didUpdateNotification, object: nil)
    }

    #if DEBUG
      @objc private func logFailedMove(_ notification: Notification) {
        guard let context = notification.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext,
          let window, window.isKeyWindow,
          let item = context.previouslyFocusedItem ?? UIFocusSystem.focusSystem(for: window)?.focusedItem,
          let scroll = enclosingScroll, scroll.contains(item) else { return }
        logMove("failed", context: context, item: item, scroll: scroll)
      }

      private func logMove(
        _ event: String, context: UIFocusUpdateContext, item: any UIFocusItem, scroll: UIScrollView
      ) {
        let heading = context.focusHeading
        guard heading.contains(.left) || heading.contains(.right),
          let frame = HorizontalFocusVisibility.frame(of: item, in: scroll) else { return }
        let direction = heading.contains(.left) ? "left" : "right"
        let moving = movement?.isScrolling == true || scroll.isDecelerating || scroll.isScrollAnimating
        Logger.debug(
          "[CardScroll] \(event) \(direction) moving=\(moving) cardX=\(frame.minX) offset=\(scroll.contentOffset.x)")
      }
    #endif

    // SwiftUI 的焦点绑定可晚于 UIKit 通知。直接使用本轮系统目标，包含行末的更多和重试。
    @objc private func focusChanged(_ notification: Notification) {
      guard let info = notification.userInfo,
        let context = info[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext,
        let item = context.nextFocusedItem,
        let scroll = enclosingScroll, scroll.contains(item), window?.isKeyWindow == true,
        let coordinator = info[UIFocusSystem.animationCoordinatorUserInfoKey] as? UIFocusAnimationCoordinator
      else { return }
      #if DEBUG
        logMove("focus", context: context, item: item, scroll: scroll)
      #endif
      // 非方向请求（如从日期跳到远处的海报）可以直接跨几屏，等本轮布局提交后再定位。
      if context.focusHeading.isEmpty {
        DispatchQueue.main.async { [weak self, weak item] in
          guard let self, let item else { return }
          self.revealFocus(expected: item, programmatic: true)
        }
        return
      }
      // 系统可能只移动焦点而不滚动。等焦点动画完成再检查，仍在滚动时由 idle 接手。
      coordinator.addCoordinatedAnimations(nil) { [weak self, weak item] in
        guard let self, let item else { return }
        self.revealFocus(expected: item)
      }
    }

    private func revealFocus(expected: any UIFocusItem, programmatic: Bool = false) {
      guard let window, window.isKeyWindow,
        let item = UIFocusSystem.focusSystem(for: window)?.focusedItem,
        item === expected,
        let scroll = enclosingScroll, scroll.isScrollEnabled, scroll.contains(item),
        let frame = HorizontalFocusVisibility.frame(of: item, in: scroll)
      else { return }
      let insets = scroll.adjustedContentInset
      let viewport = scroll.bounds.inset(by: insets)
      guard let x = HorizontalFocusVisibility.offset(
        revealing: frame, in: viewport, contentWidth: scroll.contentSize.width, inset: inset)
      else { return }
      // 非方向跳焦可以直接把目标换到屏幕外很远的位置；旧行程此时已失效。
      let jump = programmatic && focus != nil && (frame.maxX <= viewport.minX || frame.minX >= viewport.maxX)
      let idle = movement?.isScrolling == false && !scroll.isDragging
        && !scroll.isDecelerating && !scroll.isScrollAnimating
      guard jump || idle else { return }
      #if DEBUG
        Logger.debug("[CardScroll] reveal jump=\(jump) offset=\(scroll.contentOffset.x) to=\(x - insets.left)")
      #endif
      scroll.setContentOffset(CGPoint(x: x - insets.left, y: scroll.contentOffset.y), animated: false)
    }
  }
}
