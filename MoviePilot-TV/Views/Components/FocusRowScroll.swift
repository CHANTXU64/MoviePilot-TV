import SwiftUI
import os

/// 同一轮焦点更新只保留最后一个目标。行是否还持有焦点由页面在执行时复核。
@MainActor
final class FocusRowScroll {
  nonisolated deinit {}

  private var pending: (() -> Void)?
  private var deferred: (() -> Void)?
  private var isScrolling = false
  private weak var marker: UIView?

  private let rows = NSHashTable<RowView>.weakObjects()
  private enum Alignment: Equatable {
    case planned(AnyHashable)
    case moving(AnyHashable)
  }
  private var alignment: Alignment?
  let behavior = FocusRowTarget()

  var isWaitingForIdle: Bool { deferred != nil }

  var contentMarker: some View {
    Marker(owner: self).allowsHitTesting(false)
  }

  var trackedContentMarker: some View {
    contentMarker
      .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.didUpdateNotification)) { note in
        self.prepareTarget(note)
      }
      #if DEBUG
      .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.movementDidFailNotification)) { note in
        guard let context = note.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext,
          !context.focusHeading.intersection([.up, .down]).isEmpty,
          let scroll = self.marker?.enclosingScroll, let window = scroll.window, window.isKeyWindow,
          let item = context.previouslyFocusedItem ?? UIFocusSystem.focusSystem(for: window)?.focusedItem,
          scroll.contains(item) else { return }
        let direction = context.focusHeading.contains(.down) ? "down" : "up"
        Logger.debug("[RowScroll] failed \(direction) offset=\(scroll.contentOffset.y)")
      }
      #endif
  }

  func rowMarker<ID: Hashable>(_ id: ID, centered: Bool = true) -> some View {
    Marker(owner: self, row: id, centered: centered).allowsHitTesting(false).id(id)
  }

  /// 搜索页的键盘占据上方空间。命中测试仍用实际行框，滚动对齐用独立的底边标记。
  func bottomAlignedRowMarker<ID: Hashable>(_ id: ID, centered: Bool, height: CGFloat) -> some View {
    Marker(owner: self, row: id, centered: centered, bottomMarkerHeight: height)
      .overlay {
        Color.clear.frame(width: 1, height: height).accessibilityHidden(true).id(id)
      }
      .allowsHitTesting(false)
  }

  private final class RowView: UIView {
    nonisolated deinit {}

    var row: AnyHashable?
    var centered = false
    var bottomMarkerHeight: CGFloat?
  }

  private struct Marker: UIViewRepresentable {
    let owner: FocusRowScroll
    var row: AnyHashable?
    var centered = false
    var bottomMarkerHeight: CGFloat?

    func makeUIView(context: UIViewRepresentableContext<Self>) -> RowView { RowView() }

    func updateUIView(_ view: RowView, context: UIViewRepresentableContext<Self>) {
      if let row {
        view.row = row
        view.centered = centered
        view.bottomMarkerHeight = bottomMarkerHeight
        owner.rows.add(view)
      } else {
        owner.marker = view
      }
    }
  }

  /// 只为同一滚动区内的上下换行发起居中。行头和卡片共用行框，横移可以接续尚未完成的居中。
  private func prepareTarget(_ notification: Notification) {
    guard let context = notification.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext,
      let scroll = marker?.enclosingScroll, scroll.window?.isKeyWindow == true,
      let before = context.previouslyFocusedItem, scroll.contains(before)
    else { return }
    let vertical = !context.focusHeading.intersection([.up, .down]).isEmpty
    guard vertical || alignment != nil else { return }
    guard let after = context.nextFocusedItem, scroll.contains(after),
      let old = HorizontalFocusVisibility.frame(of: before, in: scroll),
      let new = HorizontalFocusVisibility.frame(of: after, in: scroll)
    else { return clearTarget() }
    let visible = rows.allObjects.filter { $0.window === scroll.window && $0.enclosingScroll === scroll }
    func row(at frame: CGRect) -> RowView? {
      let point = CGPoint(x: frame.midX, y: frame.midY)
      return visible.first { $0.convert($0.bounds, to: scroll).contains(point) }
    }
    guard let source = row(at: old)?.row, let destination = row(at: new), let target = destination.row
    else { return clearTarget() }
    let center = destination.centered && (vertical || source == target)
      ? destination.convert(destination.bounds, to: scroll).midY : nil
    prepareMove(from: source, to: target, center: center, bottomMarkerHeight: destination.bottomMarkerHeight)
  }

  func prepareMove(
    from source: AnyHashable, to target: AnyHashable, center: CGFloat?, bottomMarkerHeight: CGFloat? = nil
  ) {
    if source == target, alignment == .planned(target),
      behavior.renewIfConsumed(center: center, bottomMarkerHeight: bottomMarkerHeight)
    { return }
    guard let center else { return clearTarget() }
    if source == target {
      // 横移也会重算纵向终点。只在这行仍向中间滚动时续用目标，停稳后不再干预。
      guard alignment == .moving(target), isScrolling else { return clearTarget() }
    } else {
      alignment = .planned(target)
    }
    behavior.prepare(center: center, bottomMarkerHeight: bottomMarkerHeight)
  }

  private func clearTarget() {
    alignment = nil
    behavior.finish()
  }

  func phaseChanged(_ phase: ScrollPhase) {
    isScrolling = phase.isScrolling
    if case .moving = alignment, phase != .animating && phase != .decelerating { clearTarget() }
    if !isScrolling, let action = deferred {
      deferred = nil
      schedule(action)
    }
  }

  func schedule(waitForIdle: Bool = false, _ action: @escaping () -> Void) {
    // 焦点在滚动中从页外重入时，先让系统选定落点，期间经过的行只替换待执行目标。
    if isScrolling && (waitForIdle || deferred != nil) {
      pending = nil
      deferred = action
      return
    }
    let scheduled = pending != nil
    pending = action
    guard !scheduled else { return }
    DispatchQueue.main.async { [weak self] in
      let action = self?.pending
      self?.pending = nil
      action?()
    }
  }

  func cancel() {
    clearTarget()
    pending = nil
    deferred = nil
  }

  /// 暂时失焦只取消请求；离开页面后可能再也收不到原滚动的 idle。
  func reset() {
    cancel()
    isScrolling = false
  }

  func move<ID: Hashable>(
    _ proxy: ScrollViewProxy, to id: ID, anchor: UnitPoint, reduceMotion: Bool
  ) {
    // 系统没有提出滚动（例如标题已在屏内）时，仍需把整行带入视口。
    let centersRow = anchor == .center || anchor == .bottom
    let wasConsumed = behavior.finish()
    let handled = centersRow && alignment == .planned(AnyHashable(id)) && wasConsumed
    alignment = centersRow && !reduceMotion ? .moving(AnyHashable(id)) : nil
    if handled {
      #if DEBUG
        Logger.debug("[RowScroll] native")
      #endif
      return
    }
    #if DEBUG
      Logger.debug("[RowScroll] programmatic animated=\(!reduceMotion)")
    #endif
    // 旧的程序动画还在执行时，scrollTo 可能不接受新落点。保留手势、焦点引擎的减速滚动。
    if let scroll = marker?.enclosingScroll, scroll.isScrollAnimating,
      !scroll.isDragging, !scroll.isDecelerating {
      scroll.stopScrollingAndZooming()
    }
    withAnimation(reduceMotion ? nil : .easeOut(duration: 0.35)) {
      proxy.scrollTo(id, anchor: anchor)
    }
  }
}

extension UIView {
  var enclosingScroll: UIScrollView? {
    var ancestor = superview
    while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
    return ancestor as? UIScrollView
  }
}

/// tvOS 先公布焦点，再为这次移动计算滚动终点。每次请求只修改一次系统滚动。
nonisolated struct FocusRowTarget: ScrollTargetBehavior {
  private struct State {
    var next: (center: CGFloat, bottomMarkerHeight: CGFloat?)?
    var wasConsumed = false
  }

  private let state = OSAllocatedUnfairLock(initialState: State())

  func prepare(center: CGFloat, bottomMarkerHeight: CGFloat? = nil) {
    state.withLock { $0 = State(next: (center, bottomMarkerHeight)) }
  }

  /// 同行横移可能触发新一轮终点计算。即使系统不再询问，首次对齐也已生效。
  func renewIfConsumed(center: CGFloat?, bottomMarkerHeight: CGFloat?) -> Bool {
    state.withLock { state in
      guard state.wasConsumed else { return false }
      state.next = center.map { ($0, bottomMarkerHeight) }
      return true
    }
  }

  var wasConsumed: Bool { state.withLock { $0.wasConsumed } }

  @discardableResult
  func finish() -> Bool {
    state.withLock { state in
      defer { state = State() }
      return state.wasConsumed
    }
  }

  func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
    guard context.axes.contains(.vertical), target.anchor == nil, !context.accessibilityReduceMotion,
      let y = takeOffset(viewportHeight: target.rect.height, contentHeight: context.contentSize.height)
    else { return }
    target.rect.origin.y = y
  }

  func takeOffset(viewportHeight: CGFloat, contentHeight: CGFloat) -> CGFloat? {
    state.withLock { state in
      guard let (y, bottomMarkerHeight) = state.next else { return nil }
      state.next = nil
      state.wasConsumed = true
      let offset = bottomMarkerHeight.map { y + $0 / 2 - viewportHeight } ?? (y - viewportHeight / 2)
      return max(0, min(offset, contentHeight - viewportHeight))
    }
  }
}
