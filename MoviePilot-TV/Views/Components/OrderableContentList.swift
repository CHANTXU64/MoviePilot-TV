import SwiftUI

/// 设置页「推荐页内容与顺序 / 探索页来源与顺序 / 媒体库与顺序」列表。
///
/// 普通模式：每行一个开关，控制显示还是隐藏。
/// 排序模式：每行是系统按钮。按一下拿起这一行，上下滑动移动，再按一下放下；返回键由页面处理成放下。
///
/// 拿起后焦点一直停在拿起的那一行：其他行（以及页面上的「完成」「恢复默认顺序」）暂时不可选，
/// 列表上下边缘各放一个透明的接收区（`MoveSink`）。上下滑动时系统想把焦点移到接收区，
/// 接收区拒绝这次移动、把方向交给列表，焦点留在原行，也不会被带到上方的 Tab 栏。
/// 行按条目标识排列，换位置时整行连同系统焦点胶囊一起滑过去，被换下的那一行反向滑走。
struct OrderableContentList<Item: Identifiable, Focus: Hashable>: View where Item.ID == String {
  let items: [Item]
  let title: (Item) -> String
  let isEnabled: (Item) -> Bool
  let isOrdering: Bool
  /// 当前拿起的行；页面持有，以便返回键先放下、并在拿起时禁用页面上的其他按钮。
  @Binding var movingID: String?
  let onToggle: (Item, Bool) -> Void
  /// 移动后的完整顺序（本列表的全部 id）。
  let onReorder: ([String]) -> Void
  let focus: (Item) -> Focus
  @FocusState.Binding var focusedItem: Focus?

  /// 与设置页系统按钮的行距一致（tvOS 测试宿主实测 24），切换排序模式时行不跳动。
  private static var rowSpacing: CGFloat { 24 }
  /// 拿起的行比普通聚焦再大一点、亮一点。行很宽（约 780pt），放大比例要小。
  private static var liftedScale: CGFloat { 1.04 }
  private static var liftedBrightness: Double { 0.12 }

  var body: some View {
    if isOrdering {
      orderingRows
    } else {
      ForEach(items) { item in
        Toggle(
          title(item),
          isOn: Binding(
            get: { isEnabled(item) },
            set: { onToggle(item, $0) }
          )
        )
        .font(.body.bold())
        .focused($focusedItem, equals: focus(item))
      }
    }
  }

  private var orderingRows: some View {
    ScrollViewReader { proxy in
      VStack(spacing: Self.rowSpacing) {
        ForEach(items) { item in
          orderRow(item, proxy: proxy)
        }
      }
      .overlay(alignment: .top) {
        moveSink(proxy: proxy).offset(y: -Self.rowSpacing / 2)
      }
      .overlay(alignment: .bottom) {
        moveSink(proxy: proxy).offset(y: Self.rowSpacing / 2)
      }
      // 拿起后焦点不该离开这一行；万一离开（如被系统移走），就当作放下。
      .onChange(of: focusedItem) { _, newFocus in
        guard let movingID else { return }
        guard let moving = items.first(where: { $0.id == movingID }) else {
          self.movingID = nil
          return
        }
        if newFocus != focus(moving) { self.movingID = nil }
      }
      // 拿起的条目被目录刷新移除（如插件下线）：放下，其他行和页面按钮恢复可选。
      .onChange(of: items.map(\.id)) { _, ids in
        if let movingID, !ids.contains(movingID) { self.movingID = nil }
      }
    }
  }

  private func orderRow(_ item: Item, proxy: ScrollViewProxy) -> some View {
    let isLifted = item.id == movingID
    return Button {
      movingID = isLifted ? nil : item.id
    } label: {
      HStack(spacing: 16) {
        Text(title(item))
          .font(.body.bold())
          .lineLimit(1)
          .foregroundStyle(isEnabled(item) || isLifted ? .primary : .secondary)
        if !isEnabled(item) {
          Text("已隐藏")
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        Spacer()
        if isLifted {
          Text("上下滑动移动")
            .font(.callout)
            .foregroundStyle(.secondary)
        }
        Image(systemName: isLifted ? AppSymbol.reorderMoving : AppSymbol.reorderHandle)
          .foregroundStyle(.secondary)
          // 两个图标高度不同，固定高度，拿起时行高不变。
          .frame(height: 24)
          .accessibilityHidden(true)
      }
    }
    .disabled(movingID != nil && !isLifted)
    .focused($focusedItem, equals: focus(item))
    .scaleEffect(isLifted ? Self.liftedScale : 1)
    .brightness(isLifted ? Self.liftedBrightness : 0)
    .zIndex(isLifted ? 1 : 0)
    .animation(.spring(duration: 0.25), value: isLifted)
    .id(item.id)
    .accessibilityHint(isLifted ? "上下滑动移动，按下放下" : "按下拿起这一行，再上下滑动调整位置")
  }

  private func moveSink(proxy: ScrollViewProxy) -> some View {
    MoveSink(isActive: movingID != nil) { direction in
      moveLifted(direction, proxy: proxy)
    }
    .frame(height: 2)
    .accessibilityHidden(true)
  }

  private func moveLifted(_ direction: MoveSink.Direction, proxy: ScrollViewProxy) {
    let ids = items.map(\.id)
    guard let movingID, let from = ids.firstIndex(of: movingID) else { return }
    let to = direction == .up ? from - 1 : from + 1
    guard ids.indices.contains(to) else { return }
    withAnimation(.spring(duration: 0.3)) {
      onReorder(ContentOrdering.moving(ids, from: from, to: to))
      // 焦点没换，系统不会自动滚动；移出屏幕时手动跟上。
      proxy.scrollTo(movingID)
    }
  }
}

/// 拿起排序行时接住上下滑动的透明视图。
///
/// 只在拿起时可聚焦。其他行此时不可选，它就是上下方向最近的焦点目标；焦点引擎要把焦点移给它时，
/// 它在 `shouldUpdateFocus` 里拒绝（焦点留在拿起的行上），并把滑动方向交出去。
/// 拒绝的是这一次移动本身，焦点引擎不会改找更远的 Tab 栏。
private struct MoveSink: UIViewRepresentable {
  enum Direction {
    case up
    case down
  }

  let isActive: Bool
  let onMove: (Direction) -> Void

  func makeUIView(context _: UIViewRepresentableContext<MoveSink>) -> SinkView {
    SinkView()
  }

  func updateUIView(_ view: SinkView, context _: UIViewRepresentableContext<MoveSink>) {
    view.isActive = isActive
    view.onMove = onMove
  }

  final class SinkView: UIView {
    // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
    nonisolated deinit {}

    var isActive = false
    var onMove: ((Direction) -> Void)?

    override var canBecomeFocused: Bool { isActive }

    override func shouldUpdateFocus(in context: UIFocusUpdateContext) -> Bool {
      guard context.nextFocusedView === self else {
        return super.shouldUpdateFocus(in: context)
      }
      let direction: Direction? =
        context.focusHeading.contains(.up) ? .up : (context.focusHeading.contains(.down) ? .down : nil)
      if let direction, let onMove {
        DispatchQueue.main.async { onMove(direction) }
      }
      return false
    }
  }
}
