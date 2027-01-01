import SwiftUI

/// 图片类卡片（媒体海报、人物、查看全部、单集剧照）共用的聚焦与按下外观。
///
/// - 聚焦：图片放大、阴影浮起、左上高光淡入，弹簧动画；「聚焦增强显示」生效时再描一圈白边（`focusEmphasisRing`）。
/// - 按下：缩回接近原尺寸、阴影变淡、压暗一点，和聚焦区分开。
/// - 卡片容器挂 `posterCardFocusAnimation`，图片、高光、阴影在同一次弹簧动画里变化。
/// - 标题聚焦时加宽并下移，用 `posterCardTitleLayout` 统一排版，加宽单独走不回弹的 easeOut
///   （和图片同时起步、慢慢停）：宽度每变一点，单行标题就重新截断、居中位置跳半个字宽，
///   弹簧冲过头再回来会让标题来回抖。
///
/// 放大按「左右各多出固定点数」换算倍数，宽窄不同的卡片浮起的距离一致，
/// 也不会挤到 40–44pt 间距外的相邻卡片。
///
/// 只动 transform 和 opacity，不用 blur、material 或会变化的阴影半径。
/// 不用系统 `.card`：真机上它每帧的 GPU 时间约是这套的两倍，整页重建也更慢。
enum PosterCardFocus {
  /// 聚焦时卡片左右各多出的点数。
  static let focusedGrowth: CGFloat = 16
  /// 按下时左右各多出的点数：接近原尺寸。
  static let pressedGrowth: CGFloat = 4

  static let shadowOpacity = 0.62
  static let pressedShadowOpacity = 0.3
  static let shadowRadius: CGFloat = 20
  static let shadowY: CGFloat = 10
  static let pressedBrightness = -0.1
  static let cornerRadius: CGFloat = 20

  /// 聚焦时标题可用宽度比卡片多出的部分，与图片左右多出的宽度一致。
  static let focusedTextExtraWidth: CGFloat = focusedGrowth * 2
  /// 聚焦时标题与放大后图片底边之间保留的距离（卡片 VStack 间距为 10）。
  private static let focusedTextSpacing: CGFloat = 5

  static let animation = Animation.spring(response: 0.3, dampingFraction: 0.82)
  static let pressAnimation = Animation.easeInOut(duration: 0.1)
  static let titleAnimation = Animation.easeOut(duration: 0.2)

  static func focusedScale(forWidth width: CGFloat) -> CGFloat {
    scale(forWidth: width, growth: focusedGrowth)
  }

  static func pressedScale(forWidth width: CGFloat) -> CGFloat {
    scale(forWidth: width, growth: pressedGrowth)
  }

  /// 聚焦时图片上、下各长出的高度。
  static func focusedVerticalGrowth(forImageSize size: CGSize) -> CGFloat {
    size.height * (focusedScale(forWidth: size.width) - 1) / 2
  }

  /// 图片上方至少要留的距离：聚焦长高后仍和上方的页头、按钮隔开 8pt。
  static func topClearance(forImageSize size: CGSize) -> CGFloat {
    focusedVerticalGrowth(forImageSize: size).rounded(.up) + 8
  }

  /// 页头控件不上移时，在已有间距之外还要补多少。只有文字标题的行靠标题自己上移，不需要补。
  static func extraTopClearance(forImageSize size: CGSize, existingInset: CGFloat) -> CGFloat {
    max(0, topClearance(forImageSize: size) - existingInset)
  }

  /// 竖排卡片聚焦时标题下移多少：跟着放大后的图片底边，保留 `focusedTextSpacing`。
  static func focusedTextOffset(forImageSize size: CGSize, stackSpacing: CGFloat = 10) -> CGFloat {
    max(0, focusedVerticalGrowth(forImageSize: size) - (stackSpacing - focusedTextSpacing))
  }

  private static func scale(forWidth width: CGFloat, growth: CGFloat) -> CGFloat {
    guard width > 0 else { return 1 }
    return 1 + growth * 2 / width
  }
}

/// 图片类卡片的按钮样式：只把按下状态交给卡片内的 `posterCardFocusLift`。
struct PosterCardButtonStyle: ButtonStyle {
  /// 每次开始按下时调用。
  var onPress: () -> Void = {}

  func makeBody(configuration: Configuration) -> some View {
    PressBody(configuration: configuration, onPress: onPress)
  }

  private struct PressBody: View {
    let configuration: Configuration
    let onPress: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
      configuration.label
        .environment(\.posterCardIsPressed, configuration.isPressed)
        .animation(reduceMotion ? nil : PosterCardFocus.pressAnimation, value: configuration.isPressed)
        .onChange(of: configuration.isPressed) { _, isPressed in
          if isPressed { onPress() }
        }
    }
  }
}

extension View {
  /// 长按卡片直接打开面板，不弹菜单；按够时间就打开，不等松手。
  /// 松手时卡片还会收到一次点击：点击和长按做的事不同时，卡片要忽略这一次（见 `EpisodeCard`）。
  /// 不用高优先级手势：它会拦住按钮的按下状态，卡片按下时不再缩回、变暗。
  func cardLongPress(perform action: @escaping () -> Void) -> some View {
    simultaneousGesture(LongPressGesture(minimumDuration: 0.5).onEnded { _ in action() })
  }
}

private struct PosterCardIsPressedKey: EnvironmentKey {
  static let defaultValue = false
}

extension EnvironmentValues {
  fileprivate var posterCardIsPressed: Bool {
    get { self[PosterCardIsPressedKey.self] }
    set { self[PosterCardIsPressedKey.self] = newValue }
  }
}

private struct PosterCardFocusLift: ViewModifier {
  let isFocused: Bool
  let width: CGFloat
  let cornerRadius: CGFloat
  @Environment(\.posterCardIsPressed) private var environmentPressed
  /// 按着的时候焦点离开了（长按弹出菜单），这次按下作废。
  @State private var ignoresPress = false

  func body(content: Content) -> some View {
    // 菜单关掉、焦点回来后，系统按钮仍报告按着，要到下次松手才复位。
    let isPressed = isFocused && environmentPressed && !ignoresPress
    content
      .overlay {
        // 高光每张卡都挂着、只改透明度，焦点移动时不插入或删除视图。
        LinearGradient(
          colors: [.white.opacity(0.24), .white.opacity(0.05), .clear],
          startPoint: .topLeading,
          endPoint: .bottomTrailing
        )
        .opacity(isFocused ? 1 : 0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
      }
      .focusEmphasisRing(isFocused: isFocused, cornerRadius: cornerRadius)
      .clipShape(RoundedRectangle(cornerRadius: cornerRadius))
      .brightness(isPressed ? PosterCardFocus.pressedBrightness : 0)
      .shadow(
        color: .black.opacity(
          isFocused ? (isPressed ? PosterCardFocus.pressedShadowOpacity : PosterCardFocus.shadowOpacity) : 0
        ),
        radius: PosterCardFocus.shadowRadius,
        y: PosterCardFocus.shadowY
      )
      .scaleEffect(
        isFocused
          ? (isPressed ? PosterCardFocus.pressedScale(forWidth: width) : PosterCardFocus.focusedScale(forWidth: width))
          : 1
      )
      .onChange(of: isFocused) { _, isFocused in
        if !isFocused, environmentPressed { ignoresPress = true }
      }
      .onChange(of: environmentPressed) {
        ignoresPress = false
      }
  }
}

private struct PosterCardFocusAnimation: ViewModifier {
  let isFocused: Bool
  let animation: Animation
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    content.animation(reduceMotion ? nil : animation, value: isFocused)
  }
}

/// 竖排图片卡下面那行标题的聚焦几何，海报卡、人物卡和剧照卡共用。
private struct PosterCardTitleLayout: ViewModifier {
  let isFocused: Bool
  let width: CGFloat
  let imageSize: CGSize
  let stackSpacing: CGFloat

  func body(content: Content) -> some View {
    content
      .frame(
        maxWidth: isFocused ? width + PosterCardFocus.focusedTextExtraWidth : width,
        alignment: .center)
      .frame(width: width + PosterCardFocus.focusedTextExtraWidth)
      .padding(.horizontal, -PosterCardFocus.focusedTextExtraWidth / 2)
      .offset(
        y: isFocused
          ? PosterCardFocus.focusedTextOffset(forImageSize: imageSize, stackSpacing: stackSpacing)
          : 0)
      .posterCardTitleAnimation(isFocused: isFocused)
  }
}

extension View {
  /// 卡片图片的聚焦与按下外观：高光、圆角裁切、压暗、阴影、放大。
  /// 挂在未裁切、已定尺寸的图片上（裁切由这里完成），并放在 `PosterCardButtonStyle` 按钮的 label 里，才能拿到按下状态。
  func posterCardFocusLift(
    isFocused: Bool,
    width: CGFloat,
    cornerRadius: CGFloat = PosterCardFocus.cornerRadius
  ) -> some View {
    modifier(PosterCardFocusLift(isFocused: isFocused, width: width, cornerRadius: cornerRadius))
  }

  /// 卡片容器统一的聚焦动画；开启「减弱动态效果」时直接切换。
  func posterCardFocusAnimation(isFocused: Bool) -> some View {
    modifier(PosterCardFocusAnimation(isFocused: isFocused, animation: PosterCardFocus.animation))
  }

  /// 卡片标题的聚焦动画：覆盖容器的弹簧动画，加宽过程单调不回弹。
  fileprivate func posterCardTitleAnimation(isFocused: Bool) -> some View {
    modifier(PosterCardFocusAnimation(isFocused: isFocused, animation: PosterCardFocus.titleAnimation))
  }

  /// 卡片标题的聚焦布局：可用宽度跟图片一起向左右各多出 `focusedTextExtraWidth` 并居中，外框固定成
  /// 加宽后的宽度、再用负 padding 把布局占位缩回卡片宽度（不挤到相邻卡片）；聚焦时整体下移让开放大后的图片底边。
  /// 挂在已定好行数、已 `compositingGroup()` 的标题上。`stackSpacing` 是卡片里图片与标题的间距，
  /// 必须小于「图片聚焦向下长出的高度 + 5」，否则下移量算成 0，标题就钉在原地不动。
  func posterCardTitleLayout(
    isFocused: Bool, width: CGFloat, imageSize: CGSize, stackSpacing: CGFloat = 10
  ) -> some View {
    modifier(
      PosterCardTitleLayout(
        isFocused: isFocused, width: width, imageSize: imageSize, stackSpacing: stackSpacing))
  }
}
