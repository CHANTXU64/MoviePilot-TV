import Combine
import Kingfisher
import SwiftUI

// 媒体数据源
enum MediaSource: String {
  case tmdb = "themoviedb"
  case douban = "douban"
  case bangumi = "bangumi"
  case anilist = "anilist"

  var assetName: String {
    switch self {
    case .tmdb: return "tmdb"
    case .douban: return "douban"
    case .bangumi: return "bangumi"
    case .anilist: return "anilist"
    }
  }

  static func from(source: String?) -> MediaSource? {
    source.flatMap(MediaSource.init(rawValue:))
  }

  /// Web MediaCard 严格按 media.source 显示角标，不根据辅助 ID 猜测。
  static func from(mediaInfo: MediaInfo) -> MediaSource? {
    guard mediaInfo.subscribeShare == nil else { return nil }
    return from(source: mediaInfo.source)
  }

}

/// 统一卡片媒体类型图标，未知类型只用于缺图占位，不冒充电影。
enum MediaTypePresentation {
  private static let iconMap: [String: String] = [
    "电影": AppSymbol.movie,
    "电视剧": AppSymbol.tv,
    "合集": AppSymbol.collection,
    "人物": AppSymbol.person,
  ]

  static func iconName(for typeText: String?) -> String? {
    guard let typeText else { return nil }
    return iconMap[typeText]
  }

  /// 左上角徽章维持既有边界：人物仍显示文字，仅三种媒体类型显示图标。
  static func badgeIconName(for typeText: String?) -> String? {
    guard typeText == "电影" || typeText == "电视剧" || typeText == "合集" else {
      return nil
    }
    return iconName(for: typeText)
  }

  static func placeholderIconName(for typeText: String?) -> String {
    iconName(for: typeText) ?? AppSymbol.imagePlaceholder
  }
}

/// 图片上徽标的托底：有徽标的上沿或下沿铺一条由深到透明的浅渐变，不给每个徽标单独垫底座。
/// 只轻轻压一点，白色粗体徽标在亮图上也能分出来，不让图片边缘发黑。海报和单集剧照共用。
enum ImageBadgeScrim {
  /// 徽标离图片边缘的距离；卡片圆角 20pt，内容内收后与圆角协调。
  static let inset: CGFloat = 14
  /// 由边缘向内的渐变，`location` 0 在图片边缘。
  static let gradient = Gradient(stops: [
    .init(color: .black.opacity(0.35), location: 0),
    .init(color: .black.opacity(0.15), location: 0.45),
    .init(color: .black.opacity(0), location: 1),
  ])

  /// 渐变的高度：80pt，最多占图片高度的三成。
  static func height(forImageHeight imageHeight: CGFloat) -> CGFloat {
    min(80, imageHeight * 0.3)
  }

  /// 下沿有状态文字（还差几集、已订阅等）时用的深一档渐变：只压文字后面那一窄条。
  /// 文字是要读清楚的整句，在颜色杂的海报上浅渐变压不住；图标类徽标仍用浅的。
  static let textGradient = Gradient(stops: [
    .init(color: .black.opacity(0.65), location: 0),
    .init(color: .black.opacity(0.5), location: 0.55),
    .init(color: .black.opacity(0), location: 1),
  ])

  /// 深一档渐变的高度：70pt，盖住一行状态文字后很快淡完，最多占图片高度的三成。
  static func textHeight(forImageHeight imageHeight: CGFloat) -> CGFloat {
    min(70, imageHeight * 0.3)
  }

  /// 铺在图片下沿的渐变，作为图片上的一层放进 ZStack。
  static func bottomLayer(imageHeight: CGFloat) -> some View {
    LinearGradient(gradient: gradient, startPoint: .bottom, endPoint: .top)
      .frame(height: height(forImageHeight: imageHeight))
      .frame(maxHeight: .infinity, alignment: .bottom)
      .allowsHitTesting(false)
      .accessibilityHidden(true)
  }
}

/// 海报四角的徽标：图标和文字直接压在图上，有徽标的那一边铺 `ImageBadgeScrim` 托底。
/// 全部画在一个 Canvas 里，不依赖聚焦状态，滚动和聚焦时不重画，也不用模糊、材质或阴影。
private struct BadgeOverlay: View, Equatable {
  let typeText: String?
  let ratingText: String?
  let inLibrary: Bool
  let bottomLeftText: String?
  let bottomLeftSecondaryText: String?
  let source: MediaSource?
  /// 左下角最前面的图标（如按下会跳到媒体服务器 App 的跳转图标）。
  var bottomLeftIcon: String? = nil
  /// 左下角的状态用提醒色：有次要状态时只给次要状态上色。
  var emphasizesStatus = false
  /// 主要状态太长、会把次要状态挤出卡片时依次改用的短写法，都放不下就用最后一个。
  var bottomLeftShorterTexts: [String] = []
  /// 右上角：订阅是谁加的。订阅卡没有评分，两者不会同时出现。
  var subscriber: SubscriberBadge? = nil

  private var hasSecondary: Bool { bottomLeftSecondaryText?.isEmpty == false }
  private var statusColor: Color { emphasizesStatus && !hasSecondary ? .orange : .white }

  private var hasRating: Bool {
    guard let ratingText, !ratingText.isEmpty, let score = Double(ratingText) else { return false }
    return score > 0
  }

  var body: some View {
    Canvas { context, size in
      let inset = ImageBadgeScrim.inset
      let scrimHeight = ImageBadgeScrim.height(forImageHeight: size.height)

      let typeSymbol = context.resolveSymbol(id: "typeIcon")
      let libraryMark = context.resolveSymbol(id: "inLibrary")
      let starSymbol = context.resolveSymbol(id: "ratingStar")
      let ratingLabel = context.resolveSymbol(id: "ratingText")
      var statusLabel = context.resolveSymbol(id: "statusText")
      let secondaryLabel = context.resolveSymbol(id: "secondaryText")
      let sourceIcon = context.resolveSymbol(id: "sourceIcon")
      let leadingIcon = context.resolveSymbol(id: "bottomLeftIcon")
      let subscriberMark = context.resolveSymbol(id: "subscriber")
      let iconSpacing: CGFloat = 10
      let textSpacing: CGFloat = 12
      let statusWidth =
        size.width - inset * 2 - (leadingIcon.map { $0.size.width + iconSpacing } ?? 0)
        - (secondaryLabel.map { $0.size.width + textSpacing } ?? 0)
      for text in bottomLeftShorterTexts where (statusLabel?.size.width ?? 0) > statusWidth {
        statusLabel = context.resolveSymbol(id: text)
      }

      let hasTop = typeSymbol != nil || libraryMark != nil || (starSymbol != nil && ratingLabel != nil) || subscriberMark != nil
      let hasBottom = statusLabel != nil || secondaryLabel != nil || sourceIcon != nil || leadingIcon != nil

      // 渐变托底：只画有徽标的那一边。
      if hasTop {
        context.fill(
          Path(CGRect(x: 0, y: 0, width: size.width, height: scrimHeight)),
          with: .linearGradient(
            ImageBadgeScrim.gradient,
            startPoint: .zero,
            endPoint: CGPoint(x: 0, y: scrimHeight)
          )
        )
      }
      if hasBottom {
        // 有状态文字时压深一档，只有来源图标时用浅的。
        let hasBottomText = statusLabel != nil || secondaryLabel != nil
        let bottomHeight = hasBottomText ? ImageBadgeScrim.textHeight(forImageHeight: size.height) : scrimHeight
        context.fill(
          Path(CGRect(x: 0, y: size.height - bottomHeight, width: size.width, height: bottomHeight)),
          with: .linearGradient(
            hasBottomText ? ImageBadgeScrim.textGradient : ImageBadgeScrim.gradient,
            startPoint: CGPoint(x: 0, y: size.height),
            endPoint: CGPoint(x: 0, y: size.height - bottomHeight)
          )
        )
      }

      // 左上：媒体类型（图标或文字）。
      if let typeSymbol {
        context.draw(typeSymbol, at: CGPoint(x: inset, y: inset), anchor: .topLeading)
      }

      // 评分始终靠右，状态晚到时只在星星左侧补入库标记。
      var libraryRight = size.width - inset
      var libraryMidY = inset + (libraryMark?.size.height ?? 0) / 2
      if let starSymbol, let ratingLabel {
        let spacing: CGFloat = 6
        let rowHeight = max(starSymbol.size.height, ratingLabel.size.height)
        let midY = inset + rowHeight / 2
        let labelMaxX = size.width - inset
        libraryRight = labelMaxX - ratingLabel.size.width - spacing - starSymbol.size.width - iconSpacing
        libraryMidY = midY
        context.draw(ratingLabel, at: CGPoint(x: labelMaxX, y: midY), anchor: .trailing)
        context.draw(
          starSymbol,
          at: CGPoint(x: labelMaxX - ratingLabel.size.width - spacing, y: midY),
          anchor: .trailing
        )
      }

      if let libraryMark {
        context.draw(libraryMark, at: CGPoint(x: libraryRight, y: libraryMidY), anchor: .trailing)
      }

      // 右上：订阅者。比左边的类型图标大，离边近一些，两边中线差不多齐。
      if let subscriberMark {
        context.draw(subscriberMark, at: CGPoint(x: size.width - 10, y: 10), anchor: .topTrailing)
      }

      // 底部一行：左边主要、次要状态，右边来源图标，按同一条中线对齐。
      if hasBottom {
        // 状态图标有高有矮，不算进行高：否则同一排卡片的状态文字高低不齐。
        let rowHeight =
          [statusLabel, secondaryLabel, sourceIcon].compactMap { $0?.size.height }.max() ?? leadingIcon?.size.height ?? 0
        let midY = size.height - inset - rowHeight / 2
        var x = inset

        if let leadingIcon {
          context.draw(leadingIcon, at: CGPoint(x: x, y: midY), anchor: .leading)
          x += leadingIcon.size.width + iconSpacing
        }
        if let statusLabel {
          context.draw(statusLabel, at: CGPoint(x: x, y: midY), anchor: .leading)
          x += statusLabel.size.width + textSpacing
        }
        if let secondaryLabel {
          context.draw(secondaryLabel, at: CGPoint(x: x, y: midY), anchor: .leading)
        }
        if let sourceIcon {
          context.draw(sourceIcon, at: CGPoint(x: size.width - inset, y: midY), anchor: .trailing)
        }
      }
    } symbols: {
      // 徽标内容直接压在渐变上，统一用粗体提高可读性。
      if let type = typeText, !type.isEmpty {
        Group {
          if let typeIcon = MediaTypePresentation.badgeIconName(for: type) {
            Image(systemName: typeIcon)
          } else {
            Text(type)
          }
        }
        .font(.caption2.bold())
        .foregroundStyle(.white)
        .tag("typeIcon")
      }

      if inLibrary {
        LibraryCheckmark().tag("inLibrary")
      }

      if hasRating, let rating = ratingText {
        Image(systemName: AppSymbol.rating)
          .font(.caption2.bold())
          .foregroundStyle(.yellow)
          .tag("ratingStar")

        Text(rating)
          .font(.caption2.bold())
          .foregroundStyle(.white)
          .tag("ratingText")
      }

      if let status = bottomLeftText, !status.isEmpty {
        Text(status)
          .font(.caption2.bold())
          .foregroundStyle(statusColor)
          .lineLimit(1)
          .tag("statusText")
      }

      ForEach(bottomLeftShorterTexts, id: \.self) { text in
        Text(text)
          .font(.caption2.bold())
          .foregroundStyle(statusColor)
          .lineLimit(1)
          .tag(text)
      }

      if let secondary = bottomLeftSecondaryText, !secondary.isEmpty {
        Text(secondary)
          .font(.caption2.weight(.semibold))
          .foregroundStyle(emphasizesStatus ? .orange : .white.opacity(0.8))
          .lineLimit(1)
          .tag("secondaryText")
      }

      if let bottomLeftIcon {
        Image(systemName: bottomLeftIcon)
          .font(.caption.bold())
          .foregroundStyle(statusColor)
          .tag("bottomLeftIcon")
      }

      if let source {
        Image(source.assetName)
          .resizable()
          .aspectRatio(contentMode: .fit)
          .frame(width: 36, height: 36)
          .tag("sourceIcon")
      }

      if let subscriber {
        Image(uiImage: subscriber.mark)
          .tag("subscriber")
      }
    }
    .allowsHitTesting(false)
    .accessibilityHidden(true)
  }

  static func == (lhs: BadgeOverlay, rhs: BadgeOverlay) -> Bool {
    lhs.typeText == rhs.typeText && lhs.ratingText == rhs.ratingText
      && lhs.bottomLeftText == rhs.bottomLeftText
      && lhs.bottomLeftSecondaryText == rhs.bottomLeftSecondaryText
      && lhs.source == rhs.source && lhs.bottomLeftIcon == rhs.bottomLeftIcon
      && lhs.emphasizesStatus == rhs.emphasizesStatus
      && lhs.bottomLeftShorterTexts == rhs.bottomLeftShorterTexts
      && lhs.subscriber == rhs.subscriber && lhs.inLibrary == rhs.inLibrary
  }
}

struct LibraryCheckmark: View {
  var body: some View {
    Image(systemName: AppSymbol.success)
      .symbolRenderingMode(.palette)
      .foregroundStyle(.white, .green)
      .font(.caption2.bold())
      .accessibilityLabel("已入库")
  }
}

/// 仅普通影视结果卡片传入查询。滚动容器外仍挂载的预留卡片不派发请求。
struct CardLibraryLookup: View {
  @EnvironmentObject private var api: APIService
  @Environment(\.scenePhase) private var scenePhase
  @State private var visible = false
  let query: MediaStatusQuery
  let active: Bool
  /// 每次换入新一轮搜索结果都变，重搜同一个词也算。留在原位的同一张卡片靠它按新结果更新。
  var searchID: UUID?
  @Binding var hit: LibraryCardHit?

  private struct Request: Equatable {
    let query: MediaStatusQuery
    let version: BackendVersion
    let supportsLocalMediaServer: Bool
    let credential: UUID
    let visible: Bool
    let searchID: UUID?
  }

  var body: some View {
    let request = Request(
      query: query, version: api.backendVersion, supportsLocalMediaServer: api.supportsLocalMediaServer,
      credential: api.session.credentialID,
      visible: visible && active && scenePhase == .active, searchID: searchID)
    Color.clear
      .onGeometryChange(for: Bool.self) { geometry in
        let bounds = CGRect(origin: .zero, size: geometry.size)
        for axis in [Axis.horizontal, .vertical] {
          if let viewport = geometry.bounds(of: .scrollView(axis: axis)), !bounds.intersects(viewport) {
            return false
          }
        }
        return !bounds.isEmpty
      } action: { visible = $0 }
      .task(id: request) {
        guard api.canReadCardStatus else { hit = nil; return }
        guard request.visible else { return }
        let refresh = api.sessionScope.cardStatusInvalidations
          .filter { mapping in
            guard let mapping else { return true }
            return query.matchesMapping(mapping.identity, type: mapping.type)
          }
          .map { _ in () }
          .merge(with: api.sessionScope.libraryContentChanges.filter { $0.concerns(query) }.map { _ in () })
          .prepend(())
          .buffer(size: 1, prefetch: .byRequest, whenFull: .dropOldest)
        for await _ in refresh.values {
          guard !Task.isCancelled else { return }
          do {
            let status = try await api.mediaCardStatus(for: query)
            guard !Task.isCancelled else { return }
            hit = LibraryCardHit(query: query, status: status)
          } catch {
            if !Task.isCancelled { hit = nil }
          }
        }
      }
  }
}

struct MediaCard: View {
  static let defaultPosterSize = CGSize(width: 256, height: 384)

  static func posterProcessor(for downsamplingSize: CGSize) -> any ImageProcessor {
    DownsamplingImageProcessor(size: downsamplingSize)
      |> ResizingImageProcessor(referenceSize: defaultPosterSize, mode: .aspectFill)
  }

  /// 服务端缩略该请求的 `maxWidth`：降采样取卡片点数的长边，`posterContent` 没传 `.scaleFactor`，
  /// Kingfisher 默认 1.0。请求比这更大的像素会被客户端降采样扔掉，只多花下载和解码。
  static func posterThumbnailMaxWidth(for downsamplingSize: CGSize) -> Int {
    Int(ceil(max(downsamplingSize.width, downsamplingSize.height)))
  }

  static let defaultGridColumns = DetailExpansionGridLayout.columns(width: defaultPosterSize.width, count: 6)

  let title: String
  let libraryQuery: MediaStatusQuery?
  @State private var libraryHit: LibraryCardHit?
  private var inLibrary: Bool { libraryHit != nil && libraryHit?.query == libraryQuery }

  let posterUrl: URL?
  /// 降尺寸海报加载失败时回退的原始海报 URL。
  let posterFallbackUrl: URL?

  // 角落文本
  let typeText: String?  // 左上角 (例如 "电影", "电视剧")
  let ratingText: String?  // 右上角 (例如 "8.5")
  let bottomLeftText: String?  // 左下角：主要状态 (例如 "已订阅")
  /// 主要状态和次要状态一起放不下时，主要状态依次改用的短写法。
  let bottomLeftShorterTexts: [String]
  let bottomLeftSecondaryText: String?  // 左下角：次要状态 (例如 "更新至 10 集")
  let source: MediaSource?  // 右下角：数据源图标
  /// 左下角最前面的图标：按下会离开本 App（跳到媒体服务器 App）时显示跳转图标，订阅卡显示状态图标。
  var bottomLeftIcon: String? = nil
  /// 左下角的状态需要留意（如「没有合适资源」），用橙色。
  var emphasizesStatus = false
  /// 右上角：订阅是谁加的。
  var subscriber: SubscriberBadge? = nil
  /// 海报压暗一点，角标和下面的字不变（日历里没选中的日子）。
  var dimsPoster = false

  var showBadges: Bool = true
  var loadsImage: Bool = true

  @FocusState private var isFocused: Bool
  /// 降尺寸海报加载失败后切换到原始 URL 重试。
  @State private var posterLoadFailed = false

  var width: CGFloat = defaultPosterSize.width
  var height: CGFloat = defaultPosterSize.height

  /// 在主标题下方显示的可选副标题。
  var subTitleBelow: String? = nil

  /// 是否对背景图片应用模糊效果。主要用于类似“查看全部”等特殊展示。
  var isBackgroundBlurred: Bool = false

  // 卡片被点击时的操作
  var action: (() -> Void)? = nil
  var onFocus: ((Bool) -> Void)? = nil
  /// 海报读不出来（没有地址或加载失败）时调用一次，调用方可以找一张替代的海报，从 `posterFallbackUrl` 传进来。
  var onPosterUnavailable: (() -> Void)? = nil

  init(
    title: String = "",
    posterUrl: URL? = nil,
    posterFallbackUrl: URL? = nil,
    typeText: String? = nil,
    ratingText: String? = nil,
    libraryQuery: MediaStatusQuery? = nil,
    bottomLeftText: String? = nil,
    bottomLeftShorterTexts: [String] = [],
    bottomLeftSecondaryText: String? = nil,
    source: MediaSource? = nil,
    bottomLeftIcon: String? = nil,
    emphasizesStatus: Bool = false,
    subscriber: SubscriberBadge? = nil,
    dimsPoster: Bool = false,
    showBadges: Bool = true,
    loadsImage: Bool = true,
    width: CGFloat = defaultPosterSize.width,
    height: CGFloat = defaultPosterSize.height,
    subTitleBelow: String? = nil,
    isBackgroundBlurred: Bool = false,
    action: (() -> Void)? = nil,
    onFocus: ((Bool) -> Void)? = nil,
    onPosterUnavailable: (() -> Void)? = nil
  ) {
    self.title = title
    self.posterUrl = posterUrl
    self.posterFallbackUrl = posterFallbackUrl
    self.typeText = typeText
    self.ratingText = ratingText
    self.libraryQuery = libraryQuery
    self.bottomLeftText = bottomLeftText
    self.bottomLeftShorterTexts = bottomLeftShorterTexts
    self.bottomLeftSecondaryText = bottomLeftSecondaryText
    self.source = source
    self.bottomLeftIcon = bottomLeftIcon
    self.emphasizesStatus = emphasizesStatus
    self.subscriber = subscriber
    self.dimsPoster = dimsPoster
    self.showBadges = showBadges
    self.loadsImage = loadsImage
    self.width = width
    self.height = height
    self.subTitleBelow = subTitleBelow
    self.isBackgroundBlurred = isBackgroundBlurred
    self.action = action
    self.onFocus = onFocus
    self.onPosterUnavailable = onPosterUnavailable
  }

  var body: some View {
    VStack(spacing: 10) {
      Button {
        action?()
      } label: {
        posterContent
          .frame(width: width, height: height)
          .posterCardFocusLift(isFocused: isFocused, width: width)
      }
      .buttonStyle(PosterCardButtonStyle())
      .focusEffectDisabled()
      .focused($isFocused)
      .background {
        if let libraryQuery {
          CardLibraryLookup(query: libraryQuery, active: loadsImage && showBadges, hit: $libraryHit)
        }
      }
      .accessibilityLabel(title)
      .accessibilityValue(
        [inLibrary && showBadges ? "已入库" : nil, bottomLeftText, bottomLeftSecondaryText, subscriber?.accessibilityText].compactMap { $0 }
          .joined(separator: "，"))

      // 标题和副标题 - 在按钮外部，清晰分离
      textInfoView
    }
    .posterCardFocusAnimation(isFocused: isFocused)
    // 放进页头上移的横排时自动参与，见 `FocusLiftRowHeader`。
    .focusLiftCard(isFocused: isFocused)
    .onChange(of: isFocused) { _, newValue in
      onFocus?(newValue)
    }
  }

  // 提取文本内容以实现统一动画
  private var textInfoView: some View {
    VStack {
      Text(title)
        .font(.caption)
        .foregroundStyle(isFocused ? .primary : .secondary)

      // 仅在明确提供 subTitleBelow 时显示
      if let subTitleBelow = subTitleBelow, !subTitleBelow.isEmpty {
        Text(subTitleBelow)
          .font(.caption2)
          .foregroundStyle(isFocused ? .secondary : .tertiary)
      }
    }
    .lineLimit(1)
    .compositingGroup()
    .posterCardTitleLayout(
      isFocused: isFocused, width: width, imageSize: CGSize(width: width, height: height))
  }

  // 提取的海报内容 - Apple TV 风格设计
  @ViewBuilder
  private var posterContent: some View {
    let resolvedTypeIcon = MediaTypePresentation.placeholderIconName(for: typeText)
    ZStack {
      Rectangle()
        .fill(Color(white: 0.12))
        .overlay(
          Image(systemName: resolvedTypeIcon)
            .font(.title2)
            .foregroundStyle(.gray)
        )

      PageManagedImage(
        url: posterLoadFailed || posterUrl == nil ? posterFallbackUrl : posterUrl,
        processor: Self.posterProcessor(for: CGSize(width: width, height: height)),
        isEnabled: loadsImage,
        participatesInPageLifecycle: true,
        cachedFallbackURL: posterFallbackUrl,
        onFailure: {
          // 降尺寸海报加载失败（如第三方 URL 被改写）时，回退到原始 URL 重试一次。
          guard !posterLoadFailed, posterUrl != nil else { return }
          posterLoadFailed = true
          onPosterUnavailable?()
        }
      )
    }
    .frame(width: width, height: height)
    .onChange(of: posterUrl) { _, _ in
      posterLoadFailed = false
    }
    .onAppear {
      if posterUrl == nil, loadsImage { onPosterUnavailable?() }
    }
    .onChange(of: loadsImage) { _, loads in
      if posterUrl == nil, loads { onPosterUnavailable?() }
    }
    .overlay {
      if dimsPoster { Color.black.opacity(0.25).transition(.opacity) }
    }
    .animation(.easeOut(duration: 0.25), value: dimsPoster)
    .overlay {
      if showBadges {
        // 四角徽标：渐变托底，不垫底座
        BadgeOverlay(
          typeText: typeText,
          ratingText: ratingText,
          inLibrary: inLibrary,
          bottomLeftText: bottomLeftText,
          bottomLeftSecondaryText: bottomLeftSecondaryText,
          source: source,
          bottomLeftIcon: bottomLeftIcon,
          emphasizesStatus: emphasizesStatus,
          bottomLeftShorterTexts: bottomLeftShorterTexts,
          subscriber: subscriber
        )
        .equatable()
      }
    }
  }

}

// MARK: - EquatableView 包装器（用于详情页推荐/类似横向列表）

/// 将 MediaCard 包装在 Equatable 视图中，用于详情页的推荐/类似区域。
/// 配合 `.equatable()` 修饰符，仅当 item.id、showBadges、图片窗口或图片配置变化时才重新求值 body。
struct DetailCardView: View, Equatable {
  @EnvironmentObject private var apiService: APIService
  let item: MediaInfo
  let showBadges: Bool
  let loadsImage: Bool
  let imageConfigurationIdentity: String
  let onTap: () -> Void

  static func == (lhs: DetailCardView, rhs: DetailCardView) -> Bool {
    lhs.item.id == rhs.item.id && lhs.showBadges == rhs.showBadges
      && lhs.item.title == rhs.item.title && lhs.item.year == rhs.item.year
      && lhs.item.isCollection == rhs.item.isCollection && lhs.item.vote_average == rhs.item.vote_average
      && lhs.loadsImage == rhs.loadsImage
      && lhs.imageConfigurationIdentity == rhs.imageConfigurationIdentity
  }

  var body: some View {
    MediaCard(
      title: item.cleanedTitle ?? "",
      posterUrl: item.imageURLs(using: apiService).poster,
      posterFallbackUrl: item.imageURLs(using: apiService).posterFallback,
      typeText: item.displayTypeText,
      ratingText: item.vote_average.map { String(format: "%.1f", $0) },
      libraryQuery: MediaStatusQuery(item),
      bottomLeftText: nil,
      bottomLeftSecondaryText: nil,
      source: MediaSource.from(mediaInfo: item),
      showBadges: showBadges,
      loadsImage: loadsImage,
      action: onTap
    )
  }
}
