import SwiftUI
import os

/// 同一轮焦点更新只保留最后一个目标。行是否还持有焦点由页面在执行时复核。
@MainActor
final class FocusRowScroll {
  private var pending: (() -> Void)?
  private var deferred: (() -> Void)?
  private var isScrolling = false
  private weak var marker: UIView?

  private let rows = NSHashTable<RowView>.weakObjects()
  private var plannedRow: AnyHashable?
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

  private final class RowView: UIView {
    var row: AnyHashable?
    var centered = false
  }

  private struct Marker: UIViewRepresentable {
    let owner: FocusRowScroll
    var row: AnyHashable?
    var centered = false

    func makeUIView(context: UIViewRepresentableContext<Self>) -> RowView { RowView() }

    func updateUIView(_ view: RowView, context: UIViewRepresentableContext<Self>) {
      if let row {
        view.row = row
        view.centered = centered
        owner.rows.add(view)
      } else {
        owner.marker = view
      }
    }
  }

  /// 只接管同一滚动区内的上下换行。行头和卡片共用行框，离开页面、从 Hero 进入或同一行内移动都交回原流程。
  private func prepareTarget(_ notification: Notification) {
    clearTarget()
    guard let context = notification.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext,
      !context.focusHeading.intersection([.up, .down]).isEmpty,
      let scroll = marker?.enclosingScroll, scroll.window?.isKeyWindow == true,
      let before = context.previouslyFocusedItem, let after = context.nextFocusedItem,
      scroll.contains(before), scroll.contains(after),
      let old = HorizontalFocusVisibility.frame(of: before, in: scroll),
      let new = HorizontalFocusVisibility.frame(of: after, in: scroll)
    else { return }
    let visible = rows.allObjects.filter { $0.window === scroll.window && $0.enclosingScroll === scroll }
    func row(at frame: CGRect) -> RowView? {
      let point = CGPoint(x: frame.midX, y: frame.midY)
      return visible.first { $0.convert($0.bounds, to: scroll).contains(point) }
    }
    guard let source = row(at: old), let destination = row(at: new),
      destination.centered, destination !== source else { return }
    plannedRow = destination.row
    behavior.prepare(center: destination.convert(destination.bounds, to: scroll).midY)
  }

  private func clearTarget() {
    plannedRow = nil
    behavior.prepare(center: nil)
  }

  func phaseChanged(_ phase: ScrollPhase) {
    isScrolling = phase.isScrolling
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

  func move<ID: Hashable>(
    _ proxy: ScrollViewProxy, to id: ID, anchor: UnitPoint, reduceMotion: Bool
  ) {
    // 系统没有提出滚动（例如标题已在屏内）时，仍需把整行带入视口。
    let handled = anchor == .center && plannedRow == AnyHashable(id) && behavior.wasConsumed
    clearTarget()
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

/// tvOS 先公布焦点，再为这次移动计算滚动终点。只修改这一次系统滚动。
nonisolated struct FocusRowTarget: ScrollTargetBehavior {
  private let center = OSAllocatedUnfairLock<CGFloat?>(initialState: nil)

  func prepare(center value: CGFloat?) { center.withLock { $0 = value } }
  var wasConsumed: Bool { center.withLock { $0 == nil } }

  func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
    guard context.axes.contains(.vertical), target.anchor == nil, !context.accessibilityReduceMotion,
      let y = takeOffset(viewportHeight: target.rect.height, contentHeight: context.contentSize.height)
    else { return }
    target.rect.origin.y = y
  }

  func takeOffset(viewportHeight: CGFloat, contentHeight: CGFloat) -> CGFloat? {
    let proposed = center.withLock { value in
      defer { value = nil }
      return value
    }
    guard let y = proposed else { return nil }
    return max(0, min(y - viewportHeight / 2, contentHeight - viewportHeight))
  }
}
