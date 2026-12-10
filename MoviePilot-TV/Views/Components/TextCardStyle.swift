import SwiftUI

/// 文字类卡片的统一外观：圆角底板，未聚焦时贴近背景（8% 白），
/// 聚焦时提亮到 20% 白、放大到 1.06 倍并投影，按下时略回缩。
/// 平时不画描边，也不用系统 `.card`：后者在深色 Sheet 上只看得到大小变化。
///
/// `emphasizesFocus` 给一排、一列外观相近的卡片（资源、字幕结果、短评等）用：
/// 「聚焦增强显示」生效时，聚焦底板再提亮到 30% 白并描一圈白边。单独一块的卡片（简介、占位）不传。
struct TextCardFocusAppearance: ViewModifier {
  let isFocused: Bool
  var isPressed = false
  var emphasizesFocus = false

  private var focusEmphasis = FocusEmphasisSetting()

  static let cornerRadius: CGFloat = 24
  static let focusedScale: CGFloat = 1.06
  static let pressedScale: CGFloat = 1.03
  static let fillOpacity = 0.08
  static let focusedFillOpacity = 0.2
  static let emphasizedFocusedFillOpacity = 0.3

  init(isFocused: Bool, isPressed: Bool = false, emphasizesFocus: Bool = false) {
    self.isFocused = isFocused
    self.isPressed = isPressed
    self.emphasizesFocus = emphasizesFocus
  }

  private var isEmphasized: Bool { emphasizesFocus && focusEmphasis.isActive }

  func body(content: Content) -> some View {
    let shape = RoundedRectangle(cornerRadius: Self.cornerRadius, style: .continuous)
    let focusedFill = isEmphasized ? Self.emphasizedFocusedFillOpacity : Self.focusedFillOpacity
    content
      .background(shape.fill(Color.white.opacity(isFocused ? focusedFill : Self.fillOpacity)))
      .focusEmphasisRing(isFocused: isFocused && emphasizesFocus, cornerRadius: Self.cornerRadius, style: .continuous)
      .clipShape(shape)
      .scaleEffect(isFocused ? (isPressed ? Self.pressedScale : Self.focusedScale) : 1)
      .shadow(color: .black.opacity(isFocused ? 0.45 : 0), radius: 24, y: 14)
      .animation(.easeOut(duration: 0.18), value: isFocused)
      .animation(.easeInOut(duration: 0.1), value: isPressed)
  }
}

/// 按钮形式的文字卡片。
struct TextCardButtonStyle: ButtonStyle {
  /// 见 `TextCardFocusAppearance.emphasizesFocus`。
  var emphasizesFocus = false

  func makeBody(configuration: Configuration) -> some View {
    CardBody(configuration: configuration, emphasizesFocus: emphasizesFocus)
  }

  private struct CardBody: View {
    let configuration: Configuration
    let emphasizesFocus: Bool
    @Environment(\.isFocused) private var isFocused

    var body: some View {
      configuration.label
        .modifier(
          TextCardFocusAppearance(
            isFocused: isFocused, isPressed: configuration.isPressed, emphasizesFocus: emphasizesFocus))
    }
  }
}

extension View {
  /// 自己管理焦点（`focusable` + `@FocusState`）的文字卡片使用的同一外观。
  func textCardFocusAppearance(isFocused: Bool, emphasizesFocus: Bool = false) -> some View {
    modifier(TextCardFocusAppearance(isFocused: isFocused, emphasizesFocus: emphasizesFocus))
  }
}
