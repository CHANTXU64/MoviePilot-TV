import SwiftUI

/// 「聚焦增强显示」：给一排、一墙外观相近、容易认错焦点的卡片（海报墙、剧照行、资源和字幕结果、
/// 豆瓣短评、下载和整理记录）在聚焦时加一圈描边。单独一块的卡片（人物简介、加载占位）、
/// 一眼能看清是哪一行的整理预览列表，以及聚焦时本来就变白底的按钮（Sheet 按钮、货架胶囊、播放界面玻璃按钮）不加。
///
/// 默认打开，可在设置里关闭。系统打开「增强对比度」时一直生效。
/// 只管聚焦：播放界面选集、章节里正在播的那一项另有标记（见 `StillCard`），不受这个开关影响。
enum FocusEmphasis {
  static let defaultEnabled = true

  /// 白色描边的宽度，画在卡片边缘以内，不占布局。
  static let lineWidth: CGFloat = 3.5
  /// 白色描边内侧的黑色细线：亮海报上也能把白边和画面分开。
  static let innerLineWidth: CGFloat = 1.5
  static let innerLineOpacity = 0.6

  static func isActive(userEnabled: Bool, contrast: ColorSchemeContrast) -> Bool {
    userEnabled || contrast == .increased
  }
}

extension EnvironmentValues {
  @Entry var focusEmphasisEnabled = FocusEmphasis.defaultEnabled
}

/// 读取「聚焦增强显示」是否生效：设置开关或系统「增强对比度」。
struct FocusEmphasisSetting: DynamicProperty {
  @Environment(\.focusEmphasisEnabled) private var userEnabled
  @Environment(\.colorSchemeContrast) private var contrast

  var isActive: Bool {
    FocusEmphasis.isActive(userEnabled: userEnabled, contrast: contrast)
  }
}

/// 自己读设置的描边：海报卡、列表行用。
private struct FocusEmphasisRing: ViewModifier {
  let isFocused: Bool
  let shape: RoundedRectangle
  private var setting = FocusEmphasisSetting()

  init(isFocused: Bool, shape: RoundedRectangle) {
    self.isFocused = isFocused
    self.shape = shape
  }

  func body(content: Content) -> some View {
    content.focusEmphasisRing(isActive: setting.isActive, isFocused: isFocused, shape: shape)
  }
}

extension View {
  /// 「聚焦增强显示」生效时，聚焦的卡片描一圈白边（内侧带黑色细线）。
  /// 挂在已定尺寸的卡片底板或图片上，`cornerRadius`、`style` 与卡片自己的裁切一致。
  func focusEmphasisRing(
    isFocused: Bool,
    cornerRadius: CGFloat,
    style: RoundedCornerStyle = .circular
  ) -> some View {
    modifier(
      FocusEmphasisRing(isFocused: isFocused, shape: RoundedRectangle(cornerRadius: cornerRadius, style: style)))
  }

  /// 已经读过设置的调用方（如文字卡要同时调底色）直接传 `isActive`，不再订阅一次。
  /// 不生效时不挂描边视图；生效时每张卡都挂着、只改透明度，焦点移动时不插入或删除视图（同卡片的高光）。
  /// 开关切换只增删 overlay 里的描边，卡片本身的视图身份不变。
  func focusEmphasisRing(isActive: Bool, isFocused: Bool, shape: RoundedRectangle) -> some View {
    overlay {
      if isActive {
        ZStack {
          shape.strokeBorder(Color.white, lineWidth: FocusEmphasis.lineWidth)
          shape
            .inset(by: FocusEmphasis.lineWidth)
            .strokeBorder(
              Color.black.opacity(FocusEmphasis.innerLineOpacity), lineWidth: FocusEmphasis.innerLineWidth)
        }
        .opacity(isFocused ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      }
    }
  }
}
