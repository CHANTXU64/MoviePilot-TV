import Kingfisher
import SwiftUI

/// 媒体结果卡片（搜索页「最佳结果」、查询媒体 ID 共用）：片名下面是「类型 · 年份 · 来源」。
/// 传了入库查询的，已入库时再加一行「已入库 · 服务器名」。
struct BestResultCard: View {
  /// 第二行信息的统一写法，两处结果列表都用它。
  static func mediaSubtitle(for media: MediaInfo) -> String {
    let type = media.subscribeShare != nil ? "订阅分享" : media.type
    return [type, media.year, MediaMetadataText.sourceTitle(for: media.source)]
      .compactMap { MediaIdentifier.normalizedString($0) }
      .joined(separator: " · ")
  }

  let title: String
  let type: String?
  let posterUrl: URL?
  /// 降尺寸海报加载失败时回退的原始海报 URL。
  let posterFallbackUrl: URL?
  let subtitle: String?
  let libraryQuery: MediaStatusQuery?
  let searchID: UUID?
  let knownLibraryHit: LibraryCardHit?
  @State private var libraryHit: LibraryCardHit?
  let loadsImage: Bool
  let action: () -> Void

  @FocusState private var isFocused: Bool
  @State private var isImageFailed: Bool = false
  @State private var isUsingFallback: Bool = false

  init(
    title: String,
    type: String? = nil,
    posterUrl: URL? = nil,
    posterFallbackUrl: URL? = nil,
    subtitle: String? = nil,
    libraryQuery: MediaStatusQuery? = nil,
    knownLibraryHit: LibraryCardHit? = nil,
    searchID: UUID? = nil,
    loadsImage: Bool = true,
    action: @escaping () -> Void
  ) {
    self.title = title
    self.type = type
    self.posterUrl = posterUrl
    self.posterFallbackUrl = posterFallbackUrl
    self.subtitle = subtitle
    self.libraryQuery = libraryQuery
    // 排序时已经查过的，卡片一出现就带着提示，片名不会再被挤动。
    self.knownLibraryHit = knownLibraryHit
    _libraryHit = State(initialValue: knownLibraryHit)
    self.searchID = searchID
    self.loadsImage = loadsImage
    self.action = action
  }

  var body: some View {
    Button(action: action) {
      HStack(alignment: .center, spacing: 20) {
        // 海报
        posterContent
          .frame(width: 100, height: 150)
          .clipShape(RoundedRectangle(cornerRadius: 16))

        // 详情
        VStack(alignment: .leading, spacing: 8) {
          Text(title)
            .font(.caption)
            .bold()
            .lineLimit(libraryTitle == nil ? 3 : 2)
            .foregroundStyle(isFocused ? .primary : .secondary)
          if let subtitle = subtitle, !subtitle.isEmpty {
            Text(subtitle)
              .font(.caption2)
              .foregroundStyle(.secondary)
              .lineLimit(libraryTitle == nil ? nil : 1)
          }
          if let libraryTitle {
            HStack(spacing: 8) {
              Image(systemName: AppSymbol.success)
                .accessibilityHidden(true)
              Text(libraryTitle)
                .lineLimit(1)
            }
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.green)
          }
        }
      }
      .padding(20)
      .frame(width: 500, alignment: .leading)
      .background {
        if let libraryQuery {
          CardLibraryLookup(query: libraryQuery, active: loadsImage, searchID: searchID, hit: $libraryHit)
        }
      }
    }
    .buttonStyle(TextCardButtonStyle(emphasizesFocus: true))
    .focused($isFocused)
    .frame(width: 500, height: 190)
    .animation(.easeInOut(duration: 0.2), value: isFocused)
    // 留在原位的卡片不会重新初始化。先换成新一轮排序用的结果，屏幕外的旧提示也一起撤下，没查到的再由上面补查。
    .onChange(of: searchID) { libraryHit = knownLibraryHit }
  }

  private var libraryTitle: String? {
    guard let libraryHit, libraryHit.query == libraryQuery else { return nil }
    return libraryHit.title
  }

  private var posterContent: some View {
    ZStack {
      Rectangle()
        .fill(Color(white: 0.12))
        .overlay(
          // 缺图占位只是提示类型，图标不宜比海报里的内容还显眼。
          Image(systemName: MediaTypePresentation.placeholderIconName(for: type))
            .font(.body)
            .foregroundColor(.gray)
        )

      PageManagedImage(
        url: isUsingFallback || posterUrl == nil ? posterFallbackUrl : posterUrl,
        processor: ResizingImageProcessor(
          referenceSize: CGSize(width: 100, height: 150),
          mode: .aspectFill
        ),
        isEnabled: loadsImage && !isImageFailed,
        participatesInPageLifecycle: true,
        cachedFallbackURL: posterFallbackUrl,
        onFailure: {
          // 降尺寸海报加载失败时回退到原始 URL 重试一次，仍失败才隐藏。
          if !isUsingFallback, posterUrl != nil, posterFallbackUrl != nil {
            isUsingFallback = true
          } else {
            isImageFailed = true
          }
        }
      )
    }
    .onChange(of: posterUrl) { _, _ in
      isImageFailed = false
      isUsingFallback = false
    }
  }
}
