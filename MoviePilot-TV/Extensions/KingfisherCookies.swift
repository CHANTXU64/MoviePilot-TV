import Foundation
import Kingfisher

enum TransientDecodedImage {
  /// 全屏或过渡大图只在当前视图解码，不写入 Kingfisher 内存表。
  static let skipMemoryCache: KingfisherOptionsInfoItem = .memoryCacheExpiration(.expired)
}

@MainActor
extension KFImage {
  /// 与页面图片加载器使用相同的认证和成员图片缓存策略。
  static func sessionImage(_ url: URL?, using service: APIService) -> KFImage {
    guard let url else { return KFImage(source: nil) }
    var image = KFImage(source: service.imageSource(for: url))
    if service.isLocalMediaArtwork(url) {
      image = image.forceRefresh().cacheMemoryOnly().skippingMemoryCache()
    }
    if let downloader = service.imageDownloader(for: url) {
      image = image.downloader(downloader)
    }
    if let handler = service.imageRedirectHandler(for: url) {
      image = image.redirectHandler(handler)
    }
    return image
  }

  func skippingMemoryCache() -> Self {
    memoryCacheExpiration(.expired)
  }

  func skippingMemoryCache(_ enabled: Bool) -> Self {
    enabled ? memoryCacheExpiration(.expired) : self
  }
}
