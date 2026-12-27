import Kingfisher
import SwiftUI

/// 媒体库页「继续观看」的剧照卡：16:9 剧照，左下角图标、已播放进度条和季集（电影没有季集），
/// 剧照下面只有一行居中标题，不垫聚焦底板。标题的居中、聚焦加宽和下移与海报卡共用 `posterCardTitleLayout`。
/// 剧照尺寸、间距和聚焦外观与详情页单集卡共用。
struct ContinueWatchingCard: View {
  static let stillSize = EpisodeCardLayout.stillSize
  /// 剧照与标题的间距，同 `MediaCard` 的 10pt；取大了聚焦时标题就不跟着下移，见 `posterCardTitleLayout`。
  static let titleSpacing: CGFloat = 10

  let title: String
  let stillURL: URL?
  /// 剧照缺失或读不到时改用的图（TMDB 背景图，详情页顶部同一张），没有时保持占位。
  var fallbackURL: URL? = nil
  /// 左下角图标：按下接着播是播放图标，跳媒体服务器 App 是跳转图标，打开详情页时不显示（同 `MediaCard`）。
  var icon: String? = nil
  /// 角标上的季集，如「第 2 季第 5 集」；电影或服务器没给编号时为 nil。
  var episodeText: String? = nil
  /// 已播放进度（0…1）；没有进度时为 nil。
  var progress: Double? = nil
  var loadsImage = true
  let action: () -> Void
  /// 剧照读不出来（没有地址或加载失败）时回调，可能被多次调用（出现、加载窗口变化、剧照变 nil），
  /// 调用方按身份去重；替代图从 `fallbackURL` 传进来。
  var onImageUnavailable: (() -> Void)? = nil

  @FocusState private var isFocused: Bool
  /// 剧照加载失败后切换到 `fallbackURL` 重试。
  @State private var imageLoadFailed = false

  /// 是否需要请调用方补图。除了没有剧照地址，也包括剧照地址存在但加载失败、
  /// 且补图还没拿到的状态：卡片重新进入图片加载窗口时要再试一次。
  nonisolated static func needsFallbackRequest(
    stillURL: URL?, imageLoadFailed: Bool, fallbackURL: URL?, loadsImage: Bool
  ) -> Bool {
    loadsImage && fallbackURL == nil && (stillURL == nil || imageLoadFailed)
  }

  private var needsFallbackRequest: Bool {
    Self.needsFallbackRequest(
      stillURL: stillURL, imageLoadFailed: imageLoadFailed,
      fallbackURL: fallbackURL, loadsImage: loadsImage)
  }

  var body: some View {
    Button(action: action) {
      // 间距同 `MediaCard`：剧照聚焦向下长出的部分由标题下移让开，聚焦后留 5pt。
      VStack(spacing: Self.titleSpacing) {
        still
          .posterCardFocusLift(
            isFocused: isFocused, width: Self.stillSize.width,
            cornerRadius: EpisodeCardLayout.stillCornerRadius)
        titleView
      }
      .frame(width: Self.stillSize.width)
      .contentShape(.rect)
    }
    .buttonStyle(PosterCardButtonStyle())
    .focusEffectDisabled()
    .focused($isFocused)
    .posterCardFocusAnimation(isFocused: isFocused)
    // 放进页头上移的横排时自动参与，见 `FocusLiftRowHeader`。
    .focusLiftCard(isFocused: isFocused)
    .accessibilityLabel(title)
    .accessibilityValue(
      [episodeText, progress.map { "已播放 \(Int(($0 * 100).rounded()))%" }]
        .compactMap { $0 }.joined(separator: "，"))
  }

  private var titleView: some View {
    Text(title)
      .font(.caption)
      .foregroundStyle(isFocused ? .primary : .secondary)
      .lineLimit(1)
      .compositingGroup()
      .posterCardTitleLayout(
        isFocused: isFocused, width: Self.stillSize.width, imageSize: Self.stillSize,
        stackSpacing: Self.titleSpacing)
  }

  private var still: some View {
    ZStack {
      Rectangle()
        .fill(Color(white: 0.12))
      Image(systemName: AppSymbol.imagePlaceholder)
        .font(.title3)
        .foregroundStyle(.secondary)
      PageManagedImage(
        url: imageLoadFailed || stillURL == nil ? fallbackURL : stillURL,
        processor: DownsamplingImageProcessor(size: Self.stillSize),
        isEnabled: loadsImage,
        participatesInPageLifecycle: true,
        skipsMemoryCache: true,
        onFailure: {
          #if DEBUG
            let fallback = imageLoadFailed || stillURL == nil
            Logger.debug("[HomeScroll] imageFailed row=continue fallback=\(fallback) focused=\(isFocused)")
          #endif
          // 剧照加载失败时改用替代图；已经在用替代图时不再重复回调。
          guard !imageLoadFailed, stillURL != nil else { return }
          imageLoadFailed = true
          onImageUnavailable?()
        }
      )
      // 下沿浅渐变每张都铺，亮剧照上的角标也看得清。
      ImageBadgeScrim.bottomLayer(imageHeight: Self.stillSize.height)
      StillCornerBadge(
        symbol: icon, progress: progress, text: episodeText, isFocused: isFocused)
    }
    .frame(width: Self.stillSize.width, height: Self.stillSize.height)
    // 同 `MediaCard`：没有剧照地址时请调用方找替代图，等图片窗口加载到这张卡时再报一次。
    .onChange(of: stillURL) { _, _ in
      imageLoadFailed = false
      // 同一条目刷新后剧照从有值变为 nil 时视图不会重建，`onAppear` 不会再跑，这里也要补一次。
      if stillURL == nil, loadsImage { onImageUnavailable?() }
    }
    .onAppear {
      if needsFallbackRequest { onImageUnavailable?() }
    }
    .onChange(of: loadsImage) { _, _ in
      if needsFallbackRequest { onImageUnavailable?() }
    }
    .accessibilityHidden(true)
  }
}