import SwiftUI

// MARK: - Action Semantics & Descriptor

/// 定义操作按钮的语义角色，主要用于区分普通操作和可能产生破坏性后果的操作。
enum ActionRole {
  case normal
  case destructive
}

/// `ActionButton` 的蓝图或配方。
/// 它是一个纯数据结构，用于描述一个操作按钮，包括其文本、图标、角色和要执行的闭包。
/// `ActionRow` 使用这些描述来动态生成实际的按钮。
struct ActionDescriptor {
  let id: String
  let title: String
  /// 标题下面的第二行小字，如多选时的「批量 3」。
  var subtitle: String? = nil
  let icon: String
  var isEnabled: Bool = true
  var role: ActionRole = .normal
  let action: () -> Void
}

// MARK: - ActionButton & Style

/// 一个完全透明的按钮样式，旨在移除 tvOS 默认会添加的所有系统级按钮背景和焦点效果。
/// 这允许我们从头开始构建自定义的按钮外观和动画，如 `ActionButton` 中所示。
private struct NakedButtonStyle: ButtonStyle {
  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      // 按下时提供轻微的视觉反馈
      .opacity(configuration.isPressed ? 0.6 : 1.0)
  }
}

/// 一个标准化的、可聚焦的按钮，设计用于 `ActionRow`。
/// 它根据 `ActionDescriptor` 构建，并根据焦点状态（`isFocused`）和角色（`role`）来改变自身外观。
struct ActionButton: View {
  /// 文字区的最小宽度，容得下两位数的「批量 99」：「删除」这样的短按钮多出第二行时不变宽，正文也就不会再缩短。
  private static let minimumTextWidth: CGFloat = 82

  let title: String
  let subtitle: String?
  let icon: String
  let isEnabled: Bool
  let role: ActionRole
  let isFocused: Bool
  let action: () -> Void

  init(descriptor: ActionDescriptor, isFocused: Bool = false) {
    self.title = descriptor.title
    self.subtitle = descriptor.subtitle
    self.icon = descriptor.icon
    self.isEnabled = descriptor.isEnabled
    self.role = descriptor.role
    self.isFocused = isFocused
    self.action = descriptor.action
  }

  var body: some View {
    Button(action: action) {
      VStack(spacing: 6) {
        Image(systemName: icon)
          .font(.system(size: 22))
          .frame(width: 24, height: 24)
        VStack(spacing: 0) {
          Text(title)
            .font(.caption)
          if let subtitle {
            Text(subtitle)
              .font(.caption2)
              .monospacedDigit()
          }
        }
        .lineLimit(1)
        .frame(minWidth: Self.minimumTextWidth)
      }
      .padding(.horizontal, 24)
      .padding(.vertical, 12)
      .foregroundColor(foregroundColor)
      .background(
        RoundedRectangle(cornerRadius: 30)
          .fill(backgroundColor)
      )
      .clipShape(RoundedRectangle(cornerRadius: 30))
      // 焦点动画：放大并添加阴影
      .scaleEffect(isFocused ? 1.1 : 1.0)
      .shadow(color: .black.opacity(isFocused ? 0.3 : 0), radius: 10, x: 0, y: 8)
      .animation(.easeIn(duration: 0.2), value: isFocused)
      .animation(.easeInOut(duration: 0.2), value: title)
      .animation(.easeInOut(duration: 0.2), value: subtitle)
    }
    .buttonStyle(NakedButtonStyle())
    .disabled(!isEnabled)
    .opacity(isEnabled ? 1 : 0.35)
  }

  /// 根据角色和焦点状态计算前景颜色（文本和图标）。
  private var foregroundColor: Color {
    if role == .destructive {
      isFocused ? .white : .red
    } else {
      isFocused ? .black : .white
    }
  }

  /// 根据角色和焦点状态计算背景颜色。
  private var backgroundColor: Color {
    if role == .destructive {
      isFocused ? Color.red : Color.white.opacity(0.1)
    } else {
      isFocused ? Color.white : Color.white.opacity(0.1)
    }
  }
}

private enum ActionRowMetrics {
  /// 行几乎与屏幕同宽，放大一点点就有十来点，左右不伸出太多。
  static let focusedScale: CGFloat = 1.01
  static let pressedScale: CGFloat = 1.004
  /// 主内容卡与操作按钮、按钮与按钮之间的距离。
  static let actionSpacing: CGFloat = 16
}

/// 主内容卡：外观用共用的 `TextCardFocusAppearance`，与资源、字幕结果卡片一致。
private struct ActionRowContentButtonStyle: ButtonStyle {
  let isFocused: Bool
  let allowsPressFeedback: Bool

  func makeBody(configuration: Configuration) -> some View {
    ContentBody(
      configuration: configuration, isFocused: isFocused, allowsPressFeedback: allowsPressFeedback)
  }

  private struct ContentBody: View {
    let configuration: ButtonStyle.Configuration
    let isFocused: Bool
    let allowsPressFeedback: Bool
    /// 长按弹出弹窗或焦点移走时，按钮的 `isPressed` 可能滞留到下次松手才复位，离焦时作废当次按下态。
    @State private var ignoresPress = false

    var body: some View {
      configuration.label
        .modifier(
          TextCardFocusAppearance(
            isFocused: isFocused,
            isPressed: allowsPressFeedback && configuration.isPressed && !ignoresPress,
            emphasizesFocus: true,
            focusedScale: ActionRowMetrics.focusedScale,
            pressedScale: ActionRowMetrics.pressedScale
          )
        )
        .onChange(of: isFocused) { _, focused in
          if !focused, configuration.isPressed { ignoresPress = true }
        }
        .onChange(of: configuration.isPressed) {
          ignoresPress = false
        }
    }
  }
}

// MARK: - ActionRow

/// 一个可重用的 SwiftUI 容器视图，它包装任何内容，并在用户聚焦到该行时，
/// 以动画形式从右侧“揭示”一组操作按钮。
///
/// 这个视图内部管理焦点：
/// 1. 初始焦点落在主内容上。
/// 2. 用户可以向右导航，将焦点逐一移动到操作按钮上。
/// 3. 当焦点离开整行（包括内容和所有按钮）时，操作按钮会平滑地隐藏并退出焦点与无障碍树。
struct ActionRow<Content: View, ProgressBar: View>: View {

  // MARK: - 焦点管理
  private enum FocusField: Hashable {
    case content
    case action(String)
  }
  @FocusState private var focusedField: FocusField?
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  // MARK: - Properties
  let actions: [ActionDescriptor]
  /// 多选时是否已选中，只用于旁白。勾选图标由内容自己画，底板不变，避免看成正在聚焦。
  let isSelected: Bool
  let onTap: (() -> Void)?
  let onLongPress: (() -> Void)?
  @ViewBuilder let content: (Bool) -> Content
  @ViewBuilder let progressBar: () -> ProgressBar

  /// 存储测量到的操作按钮容器（含与主卡片间距）的总宽度。
  @State private var measuredActionsWidth: CGFloat = 0

  /// 整行处于激活态（焦点在主内容或任一操作按钮上）。
  private var isRowActive: Bool {
    focusedField != nil
  }

  /// 仅当主内容区域获得焦点时为 true。
  private var isContentFocused: Bool {
    focusedField == .content
  }

  private var trailingInset: CGFloat {
    Self.resolvedTrailingInset(
      isRowActive: isRowActive,
      hasActions: !actions.isEmpty,
      measuredActionsWidth: measuredActionsWidth
    )
  }

  /// 计算主内容卡在右侧需要让出的宽度：未激活或无操作时恒为 0。
  nonisolated static func resolvedTrailingInset(
    isRowActive: Bool,
    hasActions: Bool,
    measuredActionsWidth: CGFloat
  ) -> CGFloat {
    guard isRowActive, hasActions else { return 0 }
    return max(0, measuredActionsWidth)
  }

  // MARK: - Initializer
  init(
    actions: [ActionDescriptor],
    isSelected: Bool = false,
    onTap: (() -> Void)? = nil,
    onLongPress: (() -> Void)? = nil,
    @ViewBuilder content: @escaping (Bool) -> Content,
    @ViewBuilder progressBar: @escaping () -> ProgressBar
  ) {
    self.actions = actions
    self.isSelected = isSelected
    self.onTap = onTap
    self.onLongPress = onLongPress
    self.content = content
    self.progressBar = progressBar
  }

  // MARK: - Body
  var body: some View {
    Button(action: {}) {
      content(isRowActive)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .overlay(alignment: .bottom) {
          progressBar()
        }
    }
    .buttonStyle(
      ActionRowContentButtonStyle(
        isFocused: isContentFocused,
        allowsPressFeedback: onTap != nil || onLongPress != nil
      )
    )
    .simultaneousGesture(
      TapGesture().onEnded {
        onTap?()
      }
    )
    .simultaneousGesture(
      LongPressGesture(minimumDuration: 0.5).onEnded { _ in
        onLongPress?()
      }
    )
    .focused($focusedField, equals: .content)
    .accessibilityAddTraits(isSelected ? .isSelected : [])
    // 激活时收缩主内容卡的尾部宽度，把右侧空间平稳让给操作按钮；进度条随主卡片一起收缩。
    .padding(.trailing, trailingInset)
    .overlay(alignment: .trailing) {
      if !actions.isEmpty {
        HStack(spacing: ActionRowMetrics.actionSpacing) {
          ForEach(actions, id: \.id) { actionDesc in
            let isActionFocused = focusedField == .action(actionDesc.id)
            ActionButton(
              descriptor: actionDesc,
              isFocused: isActionFocused
            )
            .focused($focusedField, equals: .action(actionDesc.id))
            .zIndex(isActionFocused ? 1 : 0)
          }
        }
        .padding(.leading, ActionRowMetrics.actionSpacing)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
          if abs(measuredActionsWidth - width) > 0.5 {
            measuredActionsWidth = width
          }
        }
        .opacity(isRowActive ? 1 : 0)
        .offset(x: isRowActive || reduceMotion ? 0 : 14)
        .allowsHitTesting(isRowActive)
        .disabled(!isRowActive)  // 未激活时退出焦点树，避免焦点绕过主内容落入隐藏操作按钮
        .accessibilityHidden(!isRowActive)  // 看不见时也不让 VoiceOver 读到
      }
    }
    .zIndex(isRowActive ? 1 : 0)
    // 宽度收缩用临界阻尼弹簧，避免回弹导致单行截断文字来回跳动。
    .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 1.0), value: isRowActive)
    .animation(reduceMotion ? nil : .spring(response: 0.28, dampingFraction: 1.0), value: measuredActionsWidth)
  }
}

// MARK: - Convenience Initializers
// 提供便捷初始化器，允许在不提供 progressBar 时省略它。
extension ActionRow where ProgressBar == EmptyView {
  init(
    actions: [ActionDescriptor],
    isSelected: Bool = false,
    onTap: (() -> Void)? = nil,
    onLongPress: (() -> Void)? = nil,
    @ViewBuilder content: @escaping (Bool) -> Content
  ) {
    self.init(
      actions: actions,
      isSelected: isSelected,
      onTap: onTap,
      onLongPress: onLongPress,
      content: content,
      progressBar: { EmptyView() }
    )
  }
}
