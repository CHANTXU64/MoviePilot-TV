import SwiftUI

/// 图标位加载指示：槽位尺寸始终由真实图标决定，加载时把系统转圈缩到图标大小叠在图标位上。
/// 转圈只放在 overlay 里（不参与布局），加载出现或消失都不会改变按钮/行的高度与宽度。
/// 系统转圈约 40pt，默认按钮字号的图标约 34pt，与 `SheetActionButton` 原有比例一致。
struct LoadingIcon: View {
  let systemImage: String
  var isLoading: Bool

  static let spinnerScale: CGFloat = 0.85

  var body: some View {
    Image(systemName: systemImage)
      .opacity(isLoading ? 0 : 1)
      .overlay {
        if isLoading {
          ProgressView()
            .scaleEffect(Self.spinnerScale)
        }
      }
  }
}

/// 指定直径的系统转圈：占位正好是 `diameter` 见方，画面按实际尺寸整体缩放到框内，不溢出也不撑大所在的行。
/// 系统转圈的尺寸是固定的，`frame` 改不了它，单写 `scaleEffect` 又只缩画面不缩占位，所以两者一起用。
struct SizedProgressView: View {
  let diameter: CGFloat

  var body: some View {
    let diameter = diameter
    ProgressView()
      .visualEffect { content, geometry in
        content.scaleEffect(diameter / max(geometry.size.width, 1))
      }
      .frame(width: diameter, height: diameter)
  }
}

/// 行尾槽位的共用尺寸：加载指示与重试按钮用同一份，切换时中心线和行高都不变。
enum ShelfTailMetrics {
  /// 海报槽的最小宽度；重试按钮比它宽时槽位跟着变宽，不会压到前一张卡片。
  static let slotWidth: CGFloat = 160
  /// 卡片下方文字槽的高度（含与海报之间的 10pt 间距）；没有文字槽的卡片传 0。
  static let titleFooterHeight: CGFloat = 54
}

/// 货架行尾的「加载更多」指示：转圈占一张海报的高度，带文字槽的卡片下面再预留文字槽，
/// 内容到达时行高不跳。详情页与搜索页的多处行尾共用这一种写法。
struct RowLoadingTail: View {
  let height: CGFloat
  var footerHeight: CGFloat = ShelfTailMetrics.titleFooterHeight

  var body: some View {
    VStack(spacing: 0) {
      ProgressView()
        .frame(width: ShelfTailMetrics.slotWidth, height: height)
      if footerHeight > 0 {
        Color.clear
          .frame(width: ShelfTailMetrics.slotWidth, height: footerHeight)
      }
    }
  }
}

/// 货架行尾的「加载更多失败，可重试」入口：骨架与 `RowLoadingTail` 相同——海报槽里居中、
/// 带文字槽的卡片下面预留同样高度，所以转圈换成按钮时行高不变、中心线重合。
/// 详情页的推荐、类似、演员、豆瓣讨论行与搜索页结果行共用。
struct ShelfRetryTail: View {
  let height: CGFloat
  var footerHeight: CGFloat = ShelfTailMetrics.titleFooterHeight
  let onRetry: () -> Void

  var body: some View {
    VStack(spacing: 0) {
      // 按钮参与宽度计算：大字号下槽位跟着变宽，不会压到前一张卡片；
      // 焦点范围仍是标签本身，不随槽位撑大。
      ZStack {
        Button(action: onRetry) {
          Label("重试", systemImage: AppSymbol.retry)
        }
        .fixedSize()
      }
      // 不要放弹性子视图：HStack 会把剩余宽度都给 `Color.clear`，槽位被撑开、整行错位。
      .frame(minWidth: ShelfTailMetrics.slotWidth, minHeight: height)
      if footerHeight > 0 {
        Color.clear
          .frame(width: ShelfTailMetrics.slotWidth, height: footerHeight)
      }
    }
  }
}

/// 页面/区块首次加载的统一指示：居中裸转圈，不配文字（转圈本身已表示进行中）。
/// minHeight 用于预留区块高度防跳；maxHeight 传 .infinity 时撑满整页。
struct FirstLoadIndicator: View {
  var minHeight: CGFloat? = 200
  var maxHeight: CGFloat? = nil

  var body: some View {
    ProgressView()
      .frame(maxWidth: .infinity, minHeight: minHeight, maxHeight: maxHeight)
  }
}

/// 货架行「还没有内容」时的三态状态卡：加载中 / 加载失败 / 暂无内容。
/// 三态共用同一视图身份，状态切换焦点不丢；尺寸等于正常卡片，内容到达行高不跳。
/// 豆瓣讨论区与剧集货架共用；焦点/无障碍语义由 focusStyle 保留各自原有写法。
struct ShelfStatusCard: View {
  enum Status: Equatable {
    case loading(String)
    case failed(String)
    case empty(String)

    var text: String {
      switch self {
      case .loading(let text), .failed(let text), .empty(let text): return text
      }
    }
  }

  enum FocusStyle {
    /// 豆瓣讨论区：可聚焦 Button，不响应选择键。
    case button
    /// 剧集货架：focusable + 静态文本无障碍语义。
    case focusable(isFocused: Bool)
  }

  let status: Status
  let size: CGSize
  var emptyIcon: String = AppSymbol.noResults
  /// 失败文案加粗且用主色（豆瓣原有样子）；默认常规次色（剧集原有样子）。
  var failedEmphasis = false
  var focusStyle: FocusStyle = .focusable(isFocused: false)

  var body: some View {
    let content = VStack(spacing: 14) {
      switch status {
      case .loading:
        ProgressView()
      case .failed:
        Image(systemName: AppSymbol.warning)
          .font(.title3)
          .foregroundStyle(.secondary)
      case .empty:
        Image(systemName: emptyIcon)
          .font(.title3)
          .foregroundStyle(.secondary)
      }
      Text(status.text)
        .font(isFailed && failedEmphasis ? .caption.bold() : .caption)
        .foregroundStyle(isFailed && failedEmphasis ? .primary : .secondary)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 40)
    }
    .frame(width: size.width, height: size.height)

    switch focusStyle {
    case .button:
      Button {
      } label: {
        content
      }
      .buttonStyle(TextCardButtonStyle())
      .accessibilityLabel(status.text)
    case .focusable(let isFocused):
      content
        .textCardFocusAppearance(isFocused: isFocused)
        .focusable()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(status.text)
        .accessibilityAddTraits(.isStaticText)
    }
  }

  private var isFailed: Bool {
    if case .failed = status { return true }
    return false
  }
}

/// 竖向列表/网格底部的「加载更多」：整行居中的系统转圈。
struct ListLoadingFooter: View {
  var body: some View {
    ProgressView()
      .frame(maxWidth: .infinity)
      .padding()
  }
}

/// 操作进行中、暂时不能做别的时盖在页面上的加载框：压暗背景，材质卡片里是系统尺寸转圈和说明。
/// 卡片定宽、文字可换行，后端推送的较长进度说明也放得下。
struct BlockingProgressOverlay: View {
  let text: String

  var body: some View {
    ZStack {
      Color.black.opacity(0.4)
        .ignoresSafeArea()
      VStack(spacing: 28) {
        ProgressView()
        Text(text)
          .font(.headline)
          .multilineTextAlignment(.center)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(40)
      .frame(width: 560)
      .frame(minHeight: 230)
      .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 36, style: .continuous))
      .accessibilityElement(children: .combine)
    }
  }
}

extension View {
  /// 整页加载（首次进入，或列表为空时换筛选、剧集组、刷新）：挂在页面 ScrollView 外层，转圈居中在当前可视区域，
  /// 和发现页、推荐页的整页转圈同一位置（那两页不在 ScrollView 里，用 `FirstLoadIndicator(maxHeight: .infinity)`）。
  /// 不占布局、不可聚焦，页头照常显示、可操作；区块内的加载仍用 `FirstLoadIndicator` 留在原位。
  func pageLoadingOverlay(_ isLoading: Bool) -> some View {
    overlay {
      if isLoading {
        ProgressView()
      }
    }
  }
}

/// 识别类等待的轻量提示：短时间内结束就完全不出现；超过约 0.8 秒才在屏幕正中显示一块小卡片，
/// 系统尺寸转圈加「正在识别…」，样子同 `BlockingProgressOverlay` 的卡片，但不压暗、不拦截遥控器操作，原页面保持可见。
/// 没有整页压暗垫底，卡片自己在材质上叠一层暗色，压在亮海报上转圈和文字也看得清。
/// 依据 HIG《Loading》尽快显示内容，《Progress indicators》固定位置、说明具体在做什么。
struct DelayedProgressOverlay: View {
  nonisolated static let delay: Duration = .milliseconds(800)

  let isActive: Bool
  @State private var isVisible = false

  var body: some View {
    ZStack {
      if isVisible {
        let shape = RoundedRectangle(cornerRadius: 36, style: .continuous)
        VStack(spacing: 28) {
          ProgressView()
          Text("正在识别…")
            .font(.headline)
        }
        .padding(.horizontal, 56)
        .padding(.vertical, 40)
        .background {
          shape.fill(.black.opacity(0.55)).background(.ultraThinMaterial, in: shape)
        }
        // 底色固定是暗的，文字和转圈也固定按深色外观，浅色外观下才看得清（同 `PlaybackLoadingScreen`）。
        .environment(\.colorScheme, .dark)
        .transition(.opacity)
      }
    }
    .allowsHitTesting(false)
    .accessibilityElement(children: .ignore)
    .accessibilityLabel("正在识别媒体信息")
    .accessibilityHidden(!isVisible)
    .task(id: isActive) {
      guard isActive else {
        withAnimation(.easeOut(duration: 0.15)) { isVisible = false }
        return
      }
      guard (try? await Task.sleep(for: Self.delay)) != nil else { return }
      withAnimation(.easeIn(duration: 0.15)) { isVisible = true }
    }
  }
}
