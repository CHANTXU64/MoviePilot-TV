import SwiftUI

/// 全 App 共用的页面底色：仿 Apple TV App，接近黑的深灰底略带蓝，
/// 中部有一团不规则的柔和光晕（主光偏左上、次光偏右下），四角渐暗。
/// 播放器仍保持纯黑，不使用这里的颜色。
///
/// 网格渐变只在第一次用到时画成一张 960×540 的小图，之后各处共用这张图、拉伸铺满。
/// 直接放 `MeshGradient` 时，每个显示中的底色都要单独占一块全屏画布（4K 下约 32 MiB），
/// 图层移除后还会留在绘制缓存里；渐变本身很柔和，放大看不出差别。
struct AppBackground: View {
  /// 主光晕最亮处。
  static let highlight = Color(red: 0.153, green: 0.173, blue: 0.208)  // #272C35
  /// 次光晕。
  static let glow = Color(red: 0.125, green: 0.141, blue: 0.169)  // #20242B
  /// 光晕向外过渡的中间色。
  static let mid = Color(red: 0.094, green: 0.102, blue: 0.122)  // #181A1F
  /// 靠边的暗色。
  static let dark = Color(red: 0.067, green: 0.075, blue: 0.086)  // #111316
  /// 四角最暗处。
  static let edge = Color(red: 0.043, green: 0.047, blue: 0.055)  // #0B0C0E

  /// 预渲染尺寸：和屏幕同为 16:9，铺满时不变形。
  private static let renderedSize = CGSize(width: 960, height: 540)

  @MainActor private static let renderedImage: UIImage? = {
    // 类型擦除后再交给 ImageRenderer：`gradient.frame(...)` 的 opaque `some View` 在默认
    // MainActor 隔离下会推导出隔离的 View conformance，不能直接传给 main actor 隔离的
    // ImageRenderer 初始化器（Xcode 的 #IsolatedConformances 告警）。AnyView 的 conformance
    // 来自 SwiftUI，本身不随调用方隔离；这里只在首次用时执行一次，没有额外开销。
    let renderer = ImageRenderer(
      content: AnyView(gradient.frame(width: renderedSize.width, height: renderedSize.height)))
    renderer.scale = 1
    renderer.isOpaque = true
    return renderer.uiImage
  }()

  var body: some View {
    Group {
      if let image = Self.renderedImage {
        Image(uiImage: image)
          .resizable()
          .interpolation(.high)
      } else {
        Self.gradient
      }
    }
    .ignoresSafeArea()
    .accessibilityHidden(true)
  }

  // 4×4 网格：边上的点只沿边移动以铺满画面，内部点错开摆放，让光晕成不规则的形状。
  private static var gradient: MeshGradient {
    MeshGradient(
      width: 4,
      height: 4,
      points: [
        [0, 0], [0.30, 0], [0.70, 0], [1, 0],
        [0, 0.38], [0.36, 0.30], [0.68, 0.40], [1, 0.30],
        [0, 0.72], [0.28, 0.68], [0.74, 0.64], [1, 0.70],
        [0, 1], [0.40, 1], [0.66, 1], [1, 1],
      ],
      colors: [
        edge, dark, dark, edge,
        mid, highlight, glow, dark,
        dark, mid, glow, mid,
        edge, edge, dark, edge,
      ]
    )
  }
}
