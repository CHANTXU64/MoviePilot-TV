import ImageIO
import Kingfisher
import UIKit

/// 动图（GIF、APNG，以及系统能解的动态 WebP）的逐帧解码。只在播放期间存在，不缓存解好的帧。
nonisolated final class AnimatedImageFrames: @unchecked Sendable {
  /// 每一帧停留多久，个数就是帧数。
  let delays: [TimeInterval]
  private let source: CGImageSource
  private let maxPixelSize: CGFloat
  private let lock = NSLock()

  /// 不是动图时返回 nil。
  init?(data: Data, maxPixelSize: CGFloat) {
    guard let source = Self.animatedSource(data) else { return nil }
    self.source = source
    self.maxPixelSize = maxPixelSize
    delays = (0..<CGImageSourceGetCount(source)).map { Self.delay(in: source, at: $0) ?? 0.1 }
  }

  static func isAnimated(_ data: Data) -> Bool { animatedSource(data) != nil }

  /// 在后台解出一帧，不占用主线程。
  @concurrent
  func frame(at index: Int) async -> UIImage? {
    lock.withLock {
      CGImageSourceCreateThumbnailAtIndex(
        source, index,
        [
          kCGImageSourceCreateThumbnailFromImageAlways: true,
          kCGImageSourceCreateThumbnailWithTransform: true,
          kCGImageSourceShouldCacheImmediately: true,
          kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
        ] as CFDictionary)
    }.map { UIImage(cgImage: $0) }
  }

  private static func animatedSource(_ data: Data) -> CGImageSource? {
    guard
      let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
      CGImageSourceGetCount(source) > 1,
      // 图标等文件也能装多张图，有帧时长的才是动画。
      delay(in: source, at: 0) != nil
    else { return nil }
    return source
  }

  /// 0.01 秒及以下按 0.1 秒算，和浏览器一致，也避免空转。
  private static func delay(in source: CGImageSource, at index: Int) -> TimeInterval? {
    let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
    let formats = [
      (kCGImagePropertyGIFDictionary, kCGImagePropertyGIFUnclampedDelayTime, kCGImagePropertyGIFDelayTime),
      (kCGImagePropertyPNGDictionary, kCGImagePropertyAPNGUnclampedDelayTime, kCGImagePropertyAPNGDelayTime),
      (kCGImagePropertyWebPDictionary, kCGImagePropertyWebPUnclampedDelayTime, kCGImagePropertyWebPDelayTime),
    ]
    for (dictionary, unclamped, clamped) in formats {
      guard let values = properties?[dictionary] as? [CFString: Any] else { continue }
      if let delay = (values[unclamped] ?? values[clamped]) as? TimeInterval { return delay > 0.011 ? delay : 0.1 }
    }
    return nil
  }
}

/// 按尺寸缩小图片，动图取第一帧，显示结果与 `DownsamplingImageProcessor` 相同。
/// 磁盘缓存里动图存的是原始数据，播放时再用 `frames` 读出来：一份动图可能有十几 MB，不能每张卡片都留在内存里。
nonisolated struct AnimatedImageProcessor: ImageProcessor, CacheSerializer {
  let identifier: String
  private let size: CGSize
  private let still: DownsamplingImageProcessor

  init(size: CGSize) {
    self.size = size
    still = DownsamplingImageProcessor(size: size)
    identifier = "MoviePilot-TV.AnimatedImageProcessor(\(size))"
  }

  func process(item: ImageProcessItem, options: KingfisherParsedOptionsInfo) -> UIImage? {
    still.process(item: item, options: options)
  }

  /// 存下的都是标准图片格式。
  var producesDecodableImageData: Bool { true }

  func data(with image: UIImage, original: Data?) -> Data? {
    if let original, AnimatedImageFrames.isAnimated(original) { return original }
    return DefaultCacheSerializer.default.data(with: image, original: original)
  }

  func image(with data: Data, options: KingfisherParsedOptionsInfo) -> UIImage? {
    AnimatedImageFrames.isAnimated(data)
      ? still.process(item: .data(data), options: options)
      : DefaultCacheSerializer.default.image(with: data, options: options)
  }

  /// 从磁盘缓存读出动图。不是动图，或缓存已经清掉时返回 nil，继续显示静态图。
  @concurrent
  func frames(cacheKey: String, scale: CGFloat) async -> AnimatedImageFrames? {
    let path = ImageCache.default.cachePath(forKey: cacheKey, processorIdentifier: identifier)
    guard let data = try? Data(contentsOf: URL(filePath: path), options: .mappedIfSafe) else { return nil }
    return AnimatedImageFrames(data: data, maxPixelSize: max(size.width, size.height) * scale)
  }
}
