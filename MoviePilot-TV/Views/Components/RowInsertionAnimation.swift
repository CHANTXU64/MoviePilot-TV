import SwiftUI

/// 纵向行列表里「后到的行」插入时的动画。
///
/// 只在「哪些行存在」变化时做动画：键只由行 id 组成，行内条目增加（横向分页、追加卡片）
/// 不改变键，不会跟着动。打开「减少动态效果」时直接换位。
///
/// 行容器（详情页第二页、媒体库页的行放在这个容器里）：
/// ```swift
/// VStack(spacing: 30) { ... }
///   .rowInsertionAnimation(rowKey)
/// ```
/// 必须挂在真正的布局容器上：`Group` 是透明的，挂在它上面只有各子视图各自拿到修饰符，
/// 插入的行和让位的行拿不到同一个 transaction。
///
/// 可能后到的行（必须加在 `if` 里面那一层，加在 `if` 外面不生效——被插入的是里面的视图）：
/// ```swift
/// if showsRow {
///   Row(...)
///     .rowInsertion()
/// }
/// ```
enum RowInsertionAnimation {
  /// 与详情页头部按钮出现同一个时长和曲线（见 `MediaDetailView.heroButtonsAnimationKey`）。
  static let animation = Animation.easeInOut(duration: 0.3)

  /// 出现时淡入；移除不带过渡。
  ///
  /// 不加 `.move`：整行插到已有行上方时，新行从下方移入的轨迹会和正在下移的下一行完全重合、穿过去，
  /// 行里还有 `scrollClipDisabled` 的内容，越界一多就穿帮。行头的胶囊位移动画靠 zIndex 遮住卡片，
  /// 整行没有这层遮盖，不能套用同一写法。
  ///
  /// 移除动画会把「焦点还停在正在消失的行上」的窗口从 0 拉到 0.3s，而详情页和媒体库页都没有
  /// 行级焦点交接代码（焦点由系统重挑），所以移除保持瞬时，与 `SwiftfinPlayerAdapter` 揭开播放器同理。
  static let transition = AnyTransition.asymmetric(
    insertion: .opacity,
    removal: .identity
  )
}

/// 行是否存在的等值键：只收行 id，不收条目数量或内容。
/// 纯值类型，不进主线程隔离（与 `FocusLiftSpan` 等同一写法），测试和视图都能直接用。
nonisolated struct RowInsertionKey: Equatable, Sendable {
  private(set) var rows: Set<String> = []

  mutating func insert(_ row: String, if isPresent: Bool) {
    if isPresent { rows.insert(row) }
  }
}

private struct RowInsertionContainer: ViewModifier {
  let key: RowInsertionKey
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    content.animation(reduceMotion ? nil : RowInsertionAnimation.animation, value: key)
  }
}

private struct RowInsertionTransition: ViewModifier {
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    content.transition(reduceMotion ? .identity : RowInsertionAnimation.transition)
  }
}

extension View {
  /// 行容器：只在行出现 / 消失时做动画。键只应包含「哪些行存在」。
  func rowInsertionAnimation(_ key: RowInsertionKey) -> some View {
    modifier(RowInsertionContainer(key: key))
  }

  /// 可能后到的行：出现时淡入并让下面的行让位。
  func rowInsertion() -> some View {
    modifier(RowInsertionTransition())
  }
}
