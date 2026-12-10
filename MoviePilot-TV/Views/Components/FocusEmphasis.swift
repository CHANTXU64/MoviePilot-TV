import SwiftUI

/// 「聚焦增强显示」：给一排、一墙外观相近、容易认错焦点的卡片（海报墙、剧照行、资源和字幕结果、
/// 豆瓣短评、下载和整理记录）在聚焦时加一圈描边。单独一块的卡片（人物简介、加载占位）和
/// 聚焦时本来就变白底的按钮（Sheet 按钮、货架胶囊、播放界面玻璃按钮）不加。
///
/// 设置里打开，或系统打开「增强对比度」时生效。
/// 只管聚焦：播放界面选集、章节里正在播的那一项另有标记（见 `StillCard`），不受这个开关影响。
enum FocusEmphasis {
  static let storageKey = "focusEmphasisEnabled"
  static let defaultEnabled = false

  /// 白色描边的宽度，画在卡片边缘以内，不占布局。
  static let lineWidth: CGFloat = 3.5
  /// 白色描边内侧的黑色细线：亮海报上也能把白边和画面分开。
  static let innerLineWidth: CGFloat = 1.5
  static let innerLineOpacity = 0.6

  static func isActive(userEnabled: Bool, contrast: ColorSchemeContrast) -> Bool {
    userEnabled || contrast == .increased
  }
}

/// 读取「聚焦增强显示」是否生效：设置开关或系统「增强对比度」。
struct FocusEmphasisSetting: DynamicProperty {
  @AppStorage(FocusEmphasis.storageKey) private var userEnabled = FocusEmphasis.defaultEnabled
  @Environment(\.colorSchemeContrast) private var contrast

  var isActive: Bool {
    FocusEmphasis.isActive(userEnabled: userEnabled, contrast: contrast)
  }
}

private struct FocusEmphasisRing: ViewModifier {
  let isFocused: Bool
  let shape: RoundedRectangle
  private var setting = FocusEmphasisSetting()

  func body(content: Content) -> some View {
    content.overlay {
      if setting.isActive {
        // 生效时每张卡都挂着、只改透明度，焦点移动时不插入或删除视图（同卡片的高光）。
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
}
