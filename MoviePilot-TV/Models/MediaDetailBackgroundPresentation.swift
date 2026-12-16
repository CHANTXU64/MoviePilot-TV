import ImageIO
import Kingfisher
import UIKit

/// 详情页入口海报的可重算来源：图片配置（代理开关、Bangumi 代理、媒体服务器缩略图能力）
/// 变化后按当前 `APIService` 重新解析候选地址，而不是无差别丢弃仍有效的远程入口海报。
nonisolated enum MediaDetailEntryPosterSource: Equatable {
  /// 普通媒体海报路径：按当前配置展开为降尺寸海报与原图回退。
  case mediaPoster(String)
  /// 背景/剧照路径（如「继续观看」补图）：按当前配置解析。
  case backdrop(String)
  /// 订阅卡片海报路径：按订阅海报配置解析。
  case subscribePoster(String)
  /// 媒体服务器卡片图片：按当前缩略图支持情况解析。
  case mediaServer(image: String, useCookies: Bool?, cardPosterPixelWidth: Int?)
  /// 本地文件或无原始路径可重算的固定地址。
  case fixed(URL)

  @MainActor
  func resolveURLs(using apiService: APIService) -> [URL] {
    switch self {
    case .mediaPoster(let path):
      return MediaDetailPlaceholderImage.urls(
        primary: apiService.getPosterImageUrl(posterPath: path),
        fallback: apiService.getPosterImageUrlOriginal(posterPath: path)
      )
    case .backdrop(let path):
      return apiService.getBackdropImageUrl(backdropPath: path).map { [$0] } ?? []
    case .subscribePoster(let path):
      return apiService.getSubscribePosterImageUrl(poster: path).map { [$0] } ?? []
    case .mediaServer(let image, let useCookies, let width):
      return apiService.getMediaServerPosterImageURL(
        image: image, useCookies: useCookies, cardPosterPixelWidth: width
      ).map { [$0] } ?? []
    case .fixed(let url):
      return [url]
    }
  }
}

/// 焦点预载和导航条目用同一份 320 像素海报缓存。
nonisolated enum MediaDetailPlaceholderImage {
  static let longEdge: CGFloat = 320
  static let blurRadius: CGFloat = 10

  static var processor: any ImageProcessor {
    DownsamplingImageProcessor(size: CGSize(width: longEdge, height: longEdge))
      |> BlurImageProcessor(blurRadius: blurRadius)
  }

  /// 已解码的卡片或大图直接缩成预览，省去重新读取图片数据。
  @MainActor
  static func thumbnail(from image: UIImage) -> UIImage? {
    let imageLongEdge = max(image.size.width, image.size.height)
    guard imageLongEdge > 0 else { return nil }
    let ratio = min(1, longEdge / imageLongEdge)
    let size = CGSize(width: image.size.width * ratio, height: image.size.height * ratio)
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    format.preferredRange = .standard
    let thumbnail = UIGraphicsImageRenderer(size: size, format: format).image { _ in
      image.draw(in: CGRect(origin: .zero, size: size))
    }
    return thumbnail.kf.blurred(withRadius: blurRadius)
  }

  /// 本地文件（Top Shelf 直达带的海报）在主线程同步缩图，首帧就有占位。
  /// 只让 ImageIO 读出长边 320 的缩略图，不解码原图。
  @MainActor
  static func localThumbnail(for urls: [URL]) -> UIImage? {
    for url in urls where url.isFileURL {
      guard
        let source = CGImageSourceCreateWithURL(
          url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
        let thumbnail = CGImageSourceCreateThumbnailAtIndex(
          source, 0,
          [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: longEdge,
          ] as CFDictionary)
      else { continue }
      return UIImage(cgImage: thumbnail).kf.blurred(withRadius: blurRadius)
    }
    return nil
  }

  static func urls(primary: URL?, fallback: URL?) -> [URL] {
    [primary, fallback == primary ? nil : fallback].compactMap { $0 }
  }

  @MainActor
  static func posterSources(
    for media: MediaInfo,
    explicitPosterURL: URL? = nil,
    using apiService: APIService
  ) -> [MediaDetailEntryPosterSource] {
    if let posterPath = media.poster_path, !posterPath.isEmpty {
      let mediaPoster = apiService.getPosterImageUrl(posterPath: posterPath)
      if explicitPosterURL == nil || explicitPosterURL == mediaPoster
        || explicitPosterURL == media.imageURLs(using: apiService).poster
      {
        return [.mediaPoster(posterPath)]
      }
    }
    return explicitPosterURL.map { [.fixed($0)] } ?? []
  }

  static func subscribePosterSources(for subscribe: Subscribe) -> [MediaDetailEntryPosterSource] {
    guard let poster = subscribe.poster, !poster.isEmpty else { return [] }
    return [.subscribePoster(poster)]
  }

  @MainActor
  static func resolveURLs(
    from sources: [MediaDetailEntryPosterSource],
    using apiService: APIService
  ) -> [URL] {
    var resolved: [URL] = []
    for source in sources {
      for url in source.resolveURLs(using: apiService) where !resolved.contains(url) {
        resolved.append(url)
      }
    }
    return resolved
  }

  @MainActor
  static func cachedImage(for urls: [URL], apiService: APIService) -> UIImage? {
    let manager = KingfisherManager.shared
    for url in urls {
      let source = apiService.imageSource(for: url)
      if let image = manager.cache.retrieveImageInMemoryCache(
        forKey: source.cacheKey, options: imageOptions(for: url, apiService: apiService)
      ) {
        return image
      }
    }
    return nil
  }

  @MainActor
  static func load(
    urls: [URL], apiService: APIService, session: APIServiceSessionSnapshot
  ) async -> UIImage? {
    for url in urls {
      guard !Task.isCancelled, apiService.isSessionUnchanged(from: session) else { return nil }
      let result = try? await KingfisherManager.shared.retrieveImage(
        with: apiService.imageSource(for: url), options: imageOptions(for: url, apiService: apiService))
      guard !Task.isCancelled, apiService.isSessionUnchanged(from: session) else { return nil }
      if let result { return result.image }
    }
    return nil
  }

  @MainActor
  private static func imageOptions(for url: URL, apiService: APIService) -> KingfisherOptionsInfo {
    apiService.imageOptions(for: url) + [.processor(processor), .scaleFactor(1)]
  }
}

nonisolated enum MediaDetailBackdropPresentation: Equatable {
  case initial
  case displayed
  /// 从第二页返回，等被内存优化释放的大图重新解码。
  case restoring
}

nonisolated struct MediaDetailBackgroundRequest: Equatable {
  struct BackdropIdentity: Equatable {
    let configuration: String
    let url: URL?
  }

  let backdrop: BackdropIdentity
  let posterURLs: [URL]
  let allowsRequests: Bool
  let revealsPosterWithoutBackdrop: Bool

  init(
    configuration: String, backdropURL: URL?, posterURLs: [URL],
    allowsRequests: Bool, hasResolvedDetail: Bool, detailFailed: Bool, hasLocalBackground: Bool
  ) {
    backdrop = BackdropIdentity(configuration: configuration, url: backdropURL)
    self.posterURLs = posterURLs
    self.allowsRequests = allowsRequests
    revealsPosterWithoutBackdrop = allowsRequests && !hasLocalBackground && backdropURL == nil
      && (hasResolvedDetail || detailFailed)
  }
}

nonisolated enum MediaDetailBackgroundPresentation {
  static func usesBlurredBackdrop(showingContentPage: Bool, providesBlurredBackdrop: Bool) -> Bool {
    showingContentPage && providesBlurredBackdrop
  }

  enum ClearBackdropTransition: Equatable {
    /// 没有模糊图可垫：清晰层跟着翻页一起淡出淡入。
    case followsPage
    /// 翻到第二页：清晰层等模糊层淡入完再藏起，过渡中途不露占位或底色。
    case hidesAfterBlurredFadeIn
    /// 翻回首屏：清晰层立即垫回去，模糊层在它上面淡出。
    case showsImmediately
  }

  static func clearBackdropTransition(
    showsBlurredBackdrop: Bool, hasBlurredBackdrop: Bool
  ) -> ClearBackdropTransition {
    guard hasBlurredBackdrop else { return .followsPage }
    return showsBlurredBackdrop ? .hidesAfterBlurredFadeIn : .showsImmediately
  }

  static func dimOpacity(
    hasPlaceholder: Bool,
    backdrop: MediaDetailBackdropPresentation,
    showingContentPage: Bool
  ) -> Double {
    hasPlaceholder && backdrop == .initial && !showingContentPage ? 0.22 : 0
  }

  /// 详情大图装到视图上的淡入时长。从第二页恢复（`.restoring`）时整层背景原本藏着，
  /// 切回 `.displayed` 会由外层整体淡入；大图必须立即铺满，不能再做 0.5s 渐显把底层占位透出来。
  static func backdropInstallFadeDuration(
    defaultFadeDuration: TimeInterval,
    presentation: MediaDetailBackdropPresentation
  ) -> TimeInterval {
    presentation == .restoring ? 0 : defaultFadeDuration
  }
}
