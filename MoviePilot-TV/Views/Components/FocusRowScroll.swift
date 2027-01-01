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
  private var pageRowCenters: [AnyHashable: CGFloat] = [:]
  private enum Alignment: Equatable {
    case planned(AnyHashable)
    case moving(AnyHashable)
  }
  private var alignment: Alignment?
  let behavior = FocusRowTarget()
  #if TESTING
    var onScrollToForTesting: ((AnyHashable) -> Void)?
  #endif

  var isWaitingForIdle: Bool { deferred != nil }

  var contentMarker: some View {
    Marker(owner: self).allowsHitTesting(false)
  }

  var trackedContentMarker: some View {
    contentMarker
      .onReceive(NotificationCenter.default.publisher(for: UIFocusSystem.didUpdateNotification)) { note in
        self.prepareTarget(note)
      }
  }

  func rowMarker<ID: Hashable>(_ id: ID, centered: Bool = true) -> some View {
    Marker(owner: self, row: id, placement: centered ? .center : .system).allowsHitTesting(false).id(id)
  }

  /// 页内没有独立居中目标的控件（包括首行）统一对齐页顶。
  func pageMarker<ID: Hashable>(_ id: ID) -> some View {
    Marker(owner: self, row: id, placement: .page).allowsHitTesting(false).id(id)
  }

  /// 翻页期间 UIKit 的行框仍在动画中，SwiftUI 已能给出布局结束时的中点。
  /// 坐标相对滚动内容，滚动本身不会改变它。
  func pageRowMarker<ID: Hashable>(_ id: ID) -> some View {
    rowMarker(id)
      .onGeometryChange(for: CGFloat.self) { [space = ObjectIdentifier(self)] geometry in
        geometry.frame(in: .named(space)).midY
      } action: { y in
        self.pageRowCenters[id] = y
      }
      .onDisappear { self.pageRowCenters[id] = nil }
  }

  /// 搜索页的键盘占据上方空间。命中测试仍用实际行框，滚动对齐用独立的底边标记。
  func bottomAlignedRowMarker<ID: Hashable>(_ id: ID, centered: Bool, height: CGFloat) -> some View {
    Marker(owner: self, row: id, placement: centered ? .bottom(height) : .system)
      .overlay {
        Color.clear.frame(width: 1, height: height).accessibilityHidden(true).id(id)
      }
      .allowsHitTesting(false)
  }

  private enum Placement {
    case system, page, center, bottom(CGFloat)

    func position(in rect: CGRect) -> FocusRowTarget.Position? {
      switch self {
      case .system: nil
      case .page: .top(rect.minY)
      case .center: .center(rect.midY)
      case .bottom(let height): .bottom(rect.midY + height / 2)
      }
    }
  }

  private final class RowView: UIView {
    nonisolated deinit {}

    var row: AnyHashable?
    var placement = Placement.system
  }

  private struct Marker: UIViewRepresentable {
    let owner: FocusRowScroll
    var row: AnyHashable?
    var placement = Placement.system

    func makeUIView(context: UIViewRepresentableContext<Self>) -> RowView { RowView() }

    func updateUIView(_ view: RowView, context: UIViewRepresentableContext<Self>) {
      if let row {
        view.row = row
        view.placement = placement
        owner.rows.add(view)
      } else {
        owner.marker = view
      }
    }
  }

  /// 只为同一滚动区内的换页和换行定位。行头和卡片共用行框，横移可接续尚未完成的滚动。
  private func prepareTarget(_ notification: Notification) {
    guard let context = notification.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext,
      let scroll = marker?.enclosingScroll, scroll.window?.isKeyWindow == true,
      let before = context.previouslyFocusedItem, scroll.contains(before)
    else { return }
    // FocusState 指定的跳转没有方向；同一滚动区内仍由新旧行框判断是否换行。
    let vertical = context.focusHeading.isEmpty || !context.focusHeading.intersection([.up, .down]).isEmpty
    guard vertical || alignment != nil else { return }
    guard let after = context.nextFocusedItem, scroll.contains(after),
      let old = HorizontalFocusVisibility.frame(of: before, in: scroll),
      let new = HorizontalFocusVisibility.frame(of: after, in: scroll)
    else { return clearTarget() }
    prepareTarget(from: old, to: new, vertical: vertical)
  }

  /// 横排预先挂载的卡片可在视口左右两侧，同一滚动区内只按纵向行框归属。
  func prepareTarget(from old: CGRect, to new: CGRect, vertical: Bool) {
    guard let scroll = marker?.enclosingScroll else { return clearTarget() }
    let visible = rows.allObjects.filter { $0.window === scroll.window && $0.enclosingScroll === scroll }
    func row(at frame: CGRect) -> RowView? {
      var page: RowView?
      for view in visible {
        let rect = view.convert(view.bounds, to: scroll)
        guard rect.minY <= frame.midY && frame.midY < rect.maxY else { continue }
        if case .page = view.placement { page = view } else { return view }
      }
      return page
    }
    guard let source = row(at: old)?.row, let destination = row(at: new), let target = destination.row
    else { return clearTarget() }
    guard vertical || source == target else { return clearTarget() }
    let rect = destination.convert(destination.bounds, to: scroll)
    let position = pageRowCenters[target].map(FocusRowTarget.Position.center)
      ?? destination.placement.position(in: rect)
    prepareMove(from: source, to: target, position: position)
  }

  func prepareMove(from source: AnyHashable, to target: AnyHashable, position: FocusRowTarget.Position?) {
    if source == target, alignment == .planned(target), behavior.renewIfConsumed(position) { return }
    guard let position else { return clearTarget() }
    if source == target {
      // 横移也会重算纵向终点。只在仍向目标滚动时续用，停稳后不再干预。
      guard alignment == .moving(target), isScrolling else { return clearTarget() }
    } else {
      alignment = .planned(target)
    }
    behavior.prepare(position)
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

  /// 详情页的布局调整可以等停稳。主动翻页或换行立即取代它，保留焦点引擎为本次移动选好的终点。
  func schedulePageMove(waitForIdle: Bool, _ action: @escaping () -> Void) {
    if !waitForIdle { deferred = nil }
    schedule(waitForIdle: waitForIdle, action)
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
    _ proxy: ScrollViewProxy, to id: ID, anchor: UnitPoint, reduceMotion: Bool,
    animation: Animation = .easeOut(duration: 0.35)
  ) {
    // 系统没有提出滚动（例如标题已在屏内）时，仍需把整行带入视口。
    let target = AnyHashable(id)
    let planned = alignment == .planned(target)
    alignment = reduceMotion ? nil : .moving(target)
    if let consumed = behavior.finish(keepingPage: planned && isScrolling && !reduceMotion), planned {
      // 直接从 Hero 落到非首行时，标题和留白可能在系统选好终点后才出现。
      guard case .center(let y) = consumed, let center = pageRowCenters[target],
        abs(center - y) > 1 else { return }
    }
    // 旧的程序动画还在执行时，scrollTo 可能不接受新落点。保留手势、焦点引擎的减速滚动。
    if let scroll = marker?.enclosingScroll, scroll.isScrollAnimating,
      !scroll.isDragging, !scroll.isDecelerating {
      scroll.stopScrollingAndZooming()
    }
    withAnimation(reduceMotion ? nil : animation) {
      #if TESTING
        onScrollToForTesting?(target)
      #endif
      proxy.scrollTo(id, anchor: anchor)
    }
  }
}

extension View {
  func trackingFocusPages(_ scroll: FocusRowScroll) -> some View {
    coordinateSpace(name: ObjectIdentifier(scroll))
      .background(scroll.trackedContentMarker)
  }
}

extension UIView {
  var enclosingScroll: UIScrollView? {
    var ancestor = superview
    while let view = ancestor, !(view is UIScrollView) { ancestor = view.superview }
    return ancestor as? UIScrollView
  }
}

/// tvOS 先公布焦点，再为这次移动计算滚动终点。翻页中插入片名和行头时，系统会重新计算终点。
nonisolated struct FocusRowTarget: ScrollTargetBehavior {
  enum Position {
    case top(CGFloat)
    case center(CGFloat)
    case bottom(CGFloat)
  }

  private struct State {
    var next: Position?
    var consumed: Position?
  }

  private let state = OSAllocatedUnfairLock(initialState: State())

  func prepare(_ position: Position) {
    state.withLock { $0 = State(next: position) }
  }

  /// 同行横移可能触发新一轮终点计算。即使系统不再询问，首次对齐也已生效。
  func renewIfConsumed(_ position: Position?) -> Bool {
    state.withLock { state in
      guard state.consumed != nil else { return false }
      state.next = position
      return true
    }
  }

  var wasConsumed: Bool { state.withLock { $0.consumed != nil } }

  @discardableResult
  func finish(keepingPage: Bool = false) -> Position? {
    state.withLock { state in
      let consumed = state.consumed
      if keepingPage, case .top = consumed { return consumed }
      state = State()
      return consumed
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
      guard let position = state.next else { return nil }
      // 页顶不随行头展开而移动，沿用到这次滚动结束或焦点换行。行对齐仍只消费一次。
      state.next = if case .top = position { position } else { nil }
      state.consumed = position
      let offset: CGFloat = switch position {
      case .top(let y): y
      case .center(let y): y - viewportHeight / 2
      case .bottom(let y): y - viewportHeight
      }
      return max(0, min(offset, contentHeight - viewportHeight))
    }
  }
}
