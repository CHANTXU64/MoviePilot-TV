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
/// 没有任何行时不要提前挂载行容器（`!rowKey.isEmpty` 再挂），否则首行到达会从空键变成非空键，
/// 下面没有需要让位的行也会白等前 40% 的透明窗口。
///
/// 可能后到的行（必须加在 `if` 里面那一层，加在 `if` 外面不生效——被插入的是里面的视图）：
/// ```swift
/// if showsRow {
///   Row(...)
///     .rowInsertion()
/// }
/// ```
enum RowInsertionAnimation {
  /// 行让位的位移比头部按钮大（一整行高度），时长取 0.45s；曲线沿用
  /// `MediaDetailView.heroButtonsAnimationKey` 那套 `easeInOut`，不引入第二种运动语言。
  static let animation = Animation.easeInOut(duration: 0.45)

  /// 插入动画的前 40% 保持透明，等下面的行让开再淡入。
  nonisolated static let fadeStartFraction: CGFloat = 0.4

  /// 移除动画的前 40% 快速淡出到透明，等它淡完再让下面的行完全补位。
  nonisolated static let removalFadeFraction: CGFloat = 0.4

  /// 把插入动画进度映射到透明度：前 40% 完全不显示，之后线性淡入到 1。
  nonisolated static func insertionOpacity(for fraction: CGFloat) -> CGFloat {
    guard fraction > fadeStartFraction else { return 0 }
    return min(1, (fraction - fadeStartFraction) / (1 - fadeStartFraction))
  }

  /// 插入动画前 40% 完全透明时退出焦点与无障碍，避免遥控器或 VoiceOver 落到看不见的卡片上；
  /// 跨过 40% 开始显影时同步解锁。
  nonisolated static func isHiddenFromInteraction(for fraction: CGFloat) -> Bool {
    insertionOpacity(for: fraction) == 0
  }

  /// 把移除动画剩余进度（1 → 0）映射到透明度：前 40%（1 → 0.6）线性淡出到 0，之后保持透明。
  nonisolated static func removalOpacity(for remainingFraction: CGFloat) -> CGFloat {
    let invisibleThreshold = 1 - removalFadeFraction
    guard remainingFraction > invisibleThreshold else { return 0 }
    return min(1, (remainingFraction - invisibleThreshold) / removalFadeFraction)
  }

  /// 进入移除动画（`remainingFraction < 1`）后立即退出焦点与无障碍，避免焦点被拖在正在淡出的行上。
  nonisolated static func isRemovalHiddenFromInteraction(for remainingFraction: CGFloat) -> Bool {
    remainingFraction < 1
  }

  /// 出现时延迟淡入；移除时快速先淡出并立即退出焦点与无障碍。
  ///
  /// 插入前 40% 保持透明，等下面的行让开再淡入；移除镜像相反，前 40% 快速淡出到透明，
  /// 下面的行起步阶段位移还小，基本不会与正在退场的行互相穿插。
  ///
  /// 不用 `.move`：整行移入移出会和正在补位的下一行同轨迹穿过去，行里还有 `scrollClipDisabled` 的内容。
  /// 也不用 mask：mask 会把行永久裁到自己的边界，页头上移和卡片光晕本来要画出边界。
  static let transition = AnyTransition.asymmetric(
    insertion: .modifier(
      active: RowInsertionFade(fraction: 0),
      identity: RowInsertionFade(fraction: 1)
    ),
    removal: .modifier(
      active: RowRemovalFade(remainingFraction: 0),
      identity: RowRemovalFade(remainingFraction: 1)
    )
  )
}

/// 把插入进度映射成透明度：先让下方行让开，再淡入。
private struct RowInsertionFade: ViewModifier, Animatable {
  nonisolated var fraction: CGFloat

  nonisolated var animatableData: CGFloat {
    get { fraction }
    set { fraction = newValue }
  }

  func body(content: Content) -> some View {
    let opacity = RowInsertionAnimation.insertionOpacity(for: fraction)
    let isHidden = RowInsertionAnimation.isHiddenFromInteraction(for: fraction)
    content
      .opacity(opacity)
      .disabled(isHidden)
      .accessibilityHidden(isHidden)
  }
}

/// 把移除剩余进度（1 → 0）映射成快速淡出，并立刻退出焦点与无障碍。
private struct RowRemovalFade: ViewModifier, Animatable {
  nonisolated var remainingFraction: CGFloat

  nonisolated var animatableData: CGFloat {
    get { remainingFraction }
    set { remainingFraction = newValue }
  }

  func body(content: Content) -> some View {
    let opacity = RowInsertionAnimation.removalOpacity(for: remainingFraction)
    let isHidden = RowInsertionAnimation.isRemovalHiddenFromInteraction(for: remainingFraction)
    content
      .opacity(opacity)
      .disabled(isHidden)
      .accessibilityHidden(isHidden)
  }
}

/// 行是否存在的等值键：只收行 id，不收条目数量或内容。
/// 纯值类型，不进主线程隔离（与 `FocusLiftSpan` 等同一写法），测试和视图都能直接用。
nonisolated struct RowInsertionKey: Equatable, Sendable {
  private(set) var rows: Set<String> = []

  /// 当前是否还没有任何行。空时暂不挂载行容器，首行到达直接显示、不走延迟淡入。
  var isEmpty: Bool { rows.isEmpty }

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

  /// 可能后到或移除的行：出现时延迟淡入并让下面的行让位，移除时快速淡出并让下面的行补位。
  func rowInsertion() -> some View {
    modifier(RowInsertionTransition())
  }
}
