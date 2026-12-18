import Foundation
import Kingfisher

enum TransientDecodedImage {
  /// 全屏或过渡大图只在当前视图解码，不写入 Kingfisher 内存表。
  static let skipMemoryCache: KingfisherOptionsInfoItem = .memoryCacheExpiration(.expired)
}

@MainActor
extension KFImage {
  /// 已下载图片按完整地址共享 Kingfisher 默认缓存；后端受保护图片的 downloader、Cookie 与跳转仍绑定当前会话。
  static func sessionImage(_ url: URL?, using service: APIService) -> KFImage {
    guard let url else { return KFImage(source: nil) }
    var image = KFImage(source: service.imageSource(for: url))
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
