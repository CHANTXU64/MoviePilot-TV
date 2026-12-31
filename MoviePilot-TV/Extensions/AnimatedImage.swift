import ImageIO
import Kingfisher
import UIKit

/// 多帧动图（GIF、APNG，以及系统能解的动态 WebP）。本身就是第一帧，可以直接当静态图用；
/// 播放时逐帧解码，内存里只留压缩数据和正在显示的那一帧。
nonisolated final class AnimatedImage: UIImage, @unchecked Sendable {
  // 都给默认值，才能继承 UIImage 的全部初始化方法；只在下面的初始化里赋值一次。
  private(set) var data = Data()
  /// 每一帧停留多久，个数就是帧数。
  private(set) var delays: [TimeInterval] = []
  private var source: CGImageSource?
  private var maxPixelSize: CGFloat = 0
  private let lock = NSLock()

  /// 不是动图时返回 nil，由调用方按静态图处理。
  convenience init?(data: Data, maxPixelSize: CGFloat) {
    guard
      let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
      CGImageSourceGetCount(source) > 1,
      // 图标等文件也能装多张图，有帧时长的才是动画。
      Self.delay(in: source, at: 0) != nil,
      let firstFrame = Self.decode(source, at: 0, maxPixelSize: maxPixelSize)
    else { return nil }
    self.init(cgImage: firstFrame, scale: 1, orientation: .up)
    self.data = data
    self.source = source
    self.maxPixelSize = maxPixelSize
    delays = (0..<CGImageSourceGetCount(source)).map { Self.delay(in: source, at: $0) ?? 0.1 }
  }

  /// 在后台解出一帧，不占用主线程。
  @concurrent
  func frame(at index: Int) async -> UIImage? {
    guard let source else { return nil }
    return lock.withLock { Self.decode(source, at: index, maxPixelSize: maxPixelSize) }
      .map { UIImage(cgImage: $0) }
  }

  private static func decode(_ source: CGImageSource, at index: Int, maxPixelSize: CGFloat) -> CGImage? {
    CGImageSourceCreateThumbnailAtIndex(
      source, index,
      [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceShouldCacheImmediately: true,
        kCGImageSourceThumbnailMaxPixelSize: maxPixelSize,
      ] as CFDictionary)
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

/// 按尺寸缩小图片并保留动画，静态图与 `DownsamplingImageProcessor` 的结果相同。
/// 它同时负责磁盘缓存的读写：动图存原始数据，交给 Kingfisher 默认的写法会丢掉动画。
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
    if case .data(let data) = item, let animated = animatedImage(data, options: options) { return animated }
    return still.process(item: item, options: options)
  }

  /// 存下的都是标准图片格式。
  var producesDecodableImageData: Bool { true }

  func data(with image: UIImage, original: Data?) -> Data? {
    (image as? AnimatedImage)?.data ?? DefaultCacheSerializer.default.data(with: image, original: original)
  }

  func image(with data: Data, options: KingfisherParsedOptionsInfo) -> UIImage? {
    animatedImage(data, options: options) ?? DefaultCacheSerializer.default.image(with: data, options: options)
  }

  private func animatedImage(_ data: Data, options: KingfisherParsedOptionsInfo) -> AnimatedImage? {
    AnimatedImage(data: data, maxPixelSize: max(size.width, size.height) * options.scaleFactor)
  }
}
