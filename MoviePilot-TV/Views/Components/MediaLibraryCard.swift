import Kingfisher
import SwiftUI

/// 媒体库页「我的媒体库」里的一张卡：一个库一张，名称、服务器和数量都写在图上。
struct MediaLibraryCard: View {
  static let columnCount = 3
  /// 三张排满时与六列海报墙同宽。
  static let size: CGSize = {
    let posterRow = DetailExpansionGridLayout.width(
      columnWidth: MediaCard.defaultPosterSize.width, columnCount: MediaCard.defaultGridColumns.count)
    let gaps = DetailExpansionGridLayout.columnSpacing * CGFloat(columnCount - 1)
    let width = ((posterRow - gaps) / CGFloat(columnCount)).rounded(.down)
    return CGSize(width: width, height: (width * 9 / 16).rounded())
  }()
  /// 没有封面的库用模糊海报垫底：解码时缩小再模糊，显示时拉伸，聚焦放大时不用重新模糊（同 `MoreCard`）。
  private static let blurredSize = CGSize(width: 64, height: 96)

  @EnvironmentObject private var apiService: APIService
  @Environment(\.accessibilityReduceMotion) private var reduceMotion
  @Environment(\.accessibilityPlayAnimatedImages) private var playsAnimatedImages
  let library: MediaLibrary
  /// 多台服务器时才写服务器名。
  let showsServerName: Bool
  let loadsImage: Bool
  var isPageActive = true
  let action: () -> Void

  @FocusState private var isFocused: Bool
  /// 读不出来的封面，改用第一张海报。
  @State private var unavailableCover: String?

  private var detailText: String {
    [showsServerName && !library.isFavorites ? library.server.name : nil,
     library.indexState?.label ?? library.info.itemCount.map(library.countText)]
      .compactMap { $0 }.joined(separator: " · ")
  }

  private var coverImage: String? {
    library.info.image == unavailableCover ? nil : library.info.image
  }

  private var posterURL: URL? {
    apiService.getMediaServerPosterImageURL(
      image: library.info.posters.first, useCookies: library.info.useCookies,
      cardPosterPixelWidth: MediaCard.posterThumbnailMaxWidth(for: Self.blurredSize))
  }

  var body: some View {
    Button(action: action) {
      cover.posterCardFocusLift(isFocused: isFocused, width: Self.size.width)
    }
    .buttonStyle(PosterCardButtonStyle())
    .focusEffectDisabled()
    .focused($isFocused)
    .posterCardFocusAnimation(isFocused: isFocused)
    .accessibilityLabel(library.name)
    .accessibilityValue(detailText)
  }

  private var cover: some View {
    ZStack(alignment: .bottomLeading) {
      Color(white: 0.12)
      if library.isFavorites { favoritesCover } else { artwork }

      // 名称和数量两行字压在图上，渐变要盖住两行。
      LinearGradient(gradient: ImageBadgeScrim.textGradient, startPoint: .bottom, endPoint: .top)
        .frame(height: Self.size.height * 0.5)

      VStack(alignment: .leading, spacing: 2) {
        Text(library.name)
          .font(.body.weight(.semibold))
          .foregroundStyle(isFocused ? .white : .secondary)
        if !detailText.isEmpty {
          Text(detailText)
            .font(.caption2)
            .foregroundStyle(isFocused ? .white.opacity(0.8) : .secondary)
        }
      }
      .lineLimit(1)
      .padding(.horizontal, 24)
      .padding(.bottom, 20)
    }
    .frame(width: Self.size.width, height: Self.size.height)
  }

  private var artwork: some View {
    let poster = posterURL
    let blur = DownsamplingImageProcessor(size: Self.blurredSize) |> BlurImageProcessor(blurRadius: 5)
    let cover = apiService.getMediaServerPosterImageURL(
      image: coverImage, useCookies: library.info.useCookies, cardPosterPixelWidth: Int(Self.size.width))
    return PageManagedImage(
      url: cover ?? poster,
      processor: cover != nil ? AnimatedImageProcessor(size: Self.size) : blur,
      isEnabled: loadsImage || isFocused,
      participatesInPageLifecycle: true,
      cachedFallbackURL: poster,
      cachedFallbackProcessor: blur,
      // 一屏有好几张卡，只播选中的那张。
      playsAnimation: cover != nil && isFocused && isPageActive && !reduceMotion && playsAnimatedImages,
      onFailure: {
        if cover != nil, let coverImage { unavailableCover = coverImage }
      }
    )
    .frame(width: Self.size.width, height: Self.size.height)
    .clipped()
  }

  /// 「我的收藏」不从收藏里取图，首页不用为它多发请求。
  private var favoritesCover: some View {
    LinearGradient(
      colors: [Color(red: 0.62, green: 0.16, blue: 0.27), Color(red: 0.2, green: 0.07, blue: 0.15)],
      startPoint: .topLeading, endPoint: .bottomTrailing
    )
    .overlay {
      Image(systemName: AppSymbol.favorited)
        .font(.system(size: Self.size.height * 0.32))
        .foregroundStyle(.white.opacity(0.9))
    }
  }
}
