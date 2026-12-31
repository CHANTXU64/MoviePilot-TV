import Kingfisher
import SwiftUI

/// 详情页的整页背景：底色、首屏大图、第二页的模糊图，以及首屏的渐变阴影。
///
/// 图片的占位、解码、释放和恢复都由 `PageImageLifecycle` 管；这里只按页面给的 `request` 更新它，
/// 并在第二页开着内存优化时释放大图。
struct DetailPageBackground: View {
  nonisolated static let pageFadeDuration: TimeInterval = 0.4
  nonisolated static let heroBackdropFadeDuration: TimeInterval = 0.5
  private static let baseColor = Color(white: 0.1)

  @EnvironmentObject private var apiService: APIService
  @ObservedObject var imageLifecycle: PageImageLifecycle
  let request: MediaDetailBackgroundRequest
  let showsContentPage: Bool
  private var memoryOptimization = MemoryOptimizationSettings()

  private var pageFade: Animation { .easeInOut(duration: Self.pageFadeDuration) }
  /// 第二页开着内存优化：淡掉背景并释放大图。
  private var releasesBackdrop: Bool { showsContentPage && memoryOptimization.isEnabled(using: apiService) }
  /// 从第二页翻回首屏，正在等被释放的大图重新解码。
  private var isRestoringBackdrop: Bool { imageLifecycle.detailBackdropPresentation == .restoring }
  /// 整个背景图层（占位和大图）是否藏起来、只露底色。上面两种情况都藏：
  /// 第二页释放了大图；翻回首屏等大图时也不露占位，免得先闪一下海报再换成大图。
  private var hidesImage: Bool { releasesBackdrop || isRestoringBackdrop }
  private var showsContentPageBase: Bool { showsContentPage || isRestoringBackdrop }

  var body: some View {
    ZStack {
      Self.baseColor
        .ignoresSafeArea()

      // 第二页露出底色时（内存优化淡掉背景图，或模糊图未就绪）用全 App 统一的背景。
      // 首屏仍是纯色底，和底部渐隐衔接。
      AppBackground()
        .opacity(showsContentPageBase ? 1 : 0)
        .animation(pageFade, value: showsContentPageBase)

      // 首屏只有两层：入口海报的固定 320 模糊占位，和完整详情应用后解码好的 backdrop 大图。
      // 占位存在条目生命周期上，目标交接重建详情子树也不换；大图只在这里升级一次。
      MediaDetailStableBackgroundLayer(
        placeholderImage: imageLifecycle.detailPlaceholder,
        backdropURL: request.backdrop.url,
        showingContentPage: showsContentPage,
        hidesBackgroundImage: hidesImage,
        providesBlurredContentPage: !memoryOptimization.isEnabled(using: apiService),
        backdropPreview: imageLifecycle.currentBackdropPreview,
        backdropPresentation: imageLifecycle.detailBackdropPresentation,
        onBackdropDisplayed: { imageLifecycle.detailBackdropDidDisplay(for: request.backdrop) },
        onBackdropFailure: { imageLifecycle.detailBackdropDidFail(for: request.backdrop) }
      )
      .transition(.opacity)

      Self.baseColor
        .opacity(showsContentPage && !hidesImage ? 0.5 : 0)
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .animation(pageFade, value: showsContentPage)
        .animation(pageFade, value: hidesImage)

      heroShades
        .ignoresSafeArea()
        .opacity(showsContentPage ? 0 : 1)
        .animation(pageFade, value: showsContentPage)
    }
    .onChange(of: request, initial: true) { _, request in
      imageLifecycle.updateDetailBackground(request)
    }
    .task(id: releasesBackdrop) {
      if releasesBackdrop {
        try? await Task.sleep(for: .seconds(Self.pageFadeDuration))
      }
      guard !Task.isCancelled else { return }
      imageLifecycle.setDetailBackdropVisible(!releasesBackdrop)
    }
  }

  /// 首屏动态阴影
  private var heroShades: some View {
    ZStack {
      // 1. 顶部很淡的阴影（左边长一点，右边短一点）
      LinearGradient(
        gradient: Gradient(colors: [.black.opacity(0.2), .black.opacity(0.05), .clear]),
        startPoint: .top,
        endPoint: UnitPoint(x: 0.5, y: 0.1)
      )
      LinearGradient(
        gradient: Gradient(colors: [.black.opacity(0.2), .black.opacity(0.15), .clear]),
        startPoint: .topLeading,
        endPoint: UnitPoint(x: 0.4, y: 0.4)
      )

      // 2. 左下角 1/4 圆形的阴影
      RadialGradient(
        gradient: Gradient(colors: [.black.opacity(0.5), .black.opacity(0.35), .clear]),
        center: .bottomLeading,
        startRadius: 0,
        endRadius: UIScreen.main.bounds.width * 0.5
      )

      // 3. 底部渐变：很黑 -> 到演员变浅 -> 延伸到中心
      LinearGradient(
        gradient: Gradient(stops: [
          .init(color: Self.baseColor.opacity(1.0), location: 0.0),
          .init(color: Self.baseColor.opacity(0.8), location: 0.1),
          .init(color: Self.baseColor.opacity(0.5), location: 0.2),
          .init(color: Self.baseColor.opacity(0.25), location: 0.3),
          .init(color: Self.baseColor.opacity(0.15), location: 0.4),
          .init(color: Self.baseColor.opacity(0.07), location: 0.5),
          .init(color: Self.baseColor.opacity(0.02), location: 0.6),
          .init(color: Self.baseColor.opacity(0), location: 0.7),
        ]),
        startPoint: .bottom,
        endPoint: .top
      )
    }
  }
}

/// 第二页静止时只露模糊层（没有就露占位或底色），清晰层藏起；从子页面返回第二页时也不会先闪一下清晰图。
/// 翻页过渡中清晰层垫在模糊层下面，模糊层跟着外层翻页动画淡入淡出，中途不露占位或底色。
struct MediaDetailBackdropLayers<ClearBackdrop: View, BlurredBackdrop: View>: View {
  let showsBlurredBackdrop: Bool
  let hasBlurredBackdrop: Bool
  @ViewBuilder let clearBackdrop: () -> ClearBackdrop
  @ViewBuilder let blurredBackdrop: () -> BlurredBackdrop

  var body: some View {
    ZStack {
      clearBackdrop()
        .opacity(showsBlurredBackdrop ? 0 : 1)
        .transaction(value: showsBlurredBackdrop) { transaction in
          switch MediaDetailBackgroundPresentation.clearBackdropTransition(
            showsBlurredBackdrop: showsBlurredBackdrop, hasBlurredBackdrop: hasBlurredBackdrop)
          {
          case .followsPage:
            break
          case .hidesAfterBlurredFadeIn:
            guard transaction.animation != nil else { return }
            transaction.animation = .linear(duration: 0.01)
              .delay(DetailPageBackground.pageFadeDuration)
          case .showsImmediately:
            transaction.animation = nil
          }
        }
      blurredBackdrop().opacity(showsBlurredBackdrop ? 1 : 0)
    }
  }
}

private struct MediaDetailBlurredBackdrop: View {
  let image: UIImage?

  var body: some View {
    if let image {
      let size = UIScreen.main.bounds.size
      Image(uiImage: image)
        .resizable()
        .aspectRatio(contentMode: .fill)
        .frame(width: size.width, height: size.height)
        .clipped()
    }
  }
}

/// 详情首屏的背景：入口海报的固定占位 + 完整详情应用后解码好的 backdrop 大图。
///
/// 占位图来自条目生命周期（跨 `.id(media.id)` 重建不变），首帧同步读；
/// 大图只在完整详情已应用、不在等 TMDB 目标时挂载，解码后从占位淡入一次，并同时撤掉入口压暗。
/// 只有海报（没有 backdrop）或大图失败时，占位就是最终画面；第二页的 320 模糊图仍走
/// `PageImageLifecycle` 的预览，不复用这里的占位。
private struct MediaDetailStableBackgroundLayer: View {
  @EnvironmentObject private var apiService: APIService
  let placeholderImage: UIImage?
  let backdropURL: URL?
  let showingContentPage: Bool
  let hidesBackgroundImage: Bool
  let providesBlurredContentPage: Bool
  let backdropPreview: PageImageLifecycle.BackdropPreview?
  let backdropPresentation: MediaDetailBackdropPresentation
  /// 首屏大图真正显示出来时调用。换图后的旧图不算。
  var onBackdropDisplayed: (() -> Void)? = nil
  var onBackdropFailure: (() -> Void)? = nil

  private var backdropProcessor: any ImageProcessor {
    MediaDetailBackgroundImage.heroDownsamplingProcessor(
      for: UIScreen.main.bounds.size,
      screenScale: UIScreen.main.scale
    )
  }

  private var backdropScaleFactor: CGFloat {
    MediaDetailBackgroundImage.downsampleScale(
      for: UIScreen.main.bounds.size, screenScale: UIScreen.main.scale)
  }

  /// 大图图片 slot 的 key，和第二页的 320 模糊预览对应。
  private var backdropSlotKey: String? {
    guard let backdropURL else { return nil }
    return PageManagedImageView.slotKey(
      url: backdropURL,
      processor: backdropProcessor,
      role: .detailBackdrop,
      skipsMemoryCache: true,
      fadeDuration: DetailPageBackground.heroBackdropFadeDuration,
      scaleFactor: backdropScaleFactor, apiService: apiService
    )
  }

  private var currentBlurredBackdrop: UIImage? {
    guard let backdropPreview, backdropPreview.key == backdropSlotKey else { return nil }
    return backdropPreview.image
  }

  private var usesBlurredLayer: Bool {
    providesBlurredContentPage && backdropURL != nil
  }

  private var showsBlurredLayer: Bool {
    MediaDetailBackgroundPresentation.usesBlurredBackdrop(
      showingContentPage: showingContentPage, providesBlurredBackdrop: usesBlurredLayer)
  }

  var body: some View {
    let size = UIScreen.main.bounds.size
    let blurredBackdrop = usesBlurredLayer ? currentBlurredBackdrop : nil
    ZStack {
      if let placeholderImage {
        // 占位一直垫在大图下面：大图失败时不用再补一张，也不会露出黑底。
        Image(uiImage: placeholderImage)
          .resizable()
          .aspectRatio(contentMode: .fill)
          .frame(width: size.width, height: size.height, alignment: .top)
          .clipped()
      }
      MediaDetailBackdropLayers(
        showsBlurredBackdrop: showsBlurredLayer, hasBlurredBackdrop: blurredBackdrop != nil
      ) {
        if let backdropURL {
          PageManagedImage(
            url: backdropURL,
            processor: backdropProcessor,
            isEnabled: true,
            role: .detailBackdrop,
            participatesInPageLifecycle: true,
            skipsMemoryCache: true,
            scaleFactor: backdropScaleFactor,
            fadeDuration: DetailPageBackground.heroBackdropFadeDuration,
            onSuccess: { onBackdropDisplayed?() },
            onFailure: { onBackdropFailure?() }
          )
          .frame(width: size.width, height: size.height)
        }
      } blurredBackdrop: {
        MediaDetailBlurredBackdrop(image: blurredBackdrop)
      }
      // 入口压暗跟占位一起出现，大图解码显示时一起撤掉；只有海报时压暗保持为最终画面。
      Color.black
        .opacity(
          MediaDetailBackgroundPresentation.dimOpacity(
            hasPlaceholder: placeholderImage != nil,
            backdrop: backdropPresentation,
            showingContentPage: showingContentPage)
        )
        .animation(.easeInOut(duration: 0.3), value: backdropPresentation)
    }
    .opacity(hidesBackgroundImage ? 0 : 1)
    .animation(.easeInOut(duration: DetailPageBackground.pageFadeDuration), value: showingContentPage)
    .animation(.easeInOut(duration: DetailPageBackground.pageFadeDuration), value: hidesBackgroundImage)
    .ignoresSafeArea()
    .accessibilityHidden(true)
  }
}
