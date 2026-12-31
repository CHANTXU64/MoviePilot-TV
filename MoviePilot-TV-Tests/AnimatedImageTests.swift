import ImageIO
import Kingfisher
import UIKit
import UniformTypeIdentifiers
import XCTest

@testable import MoviePilot_TV

/// 媒体库动图封面：缩小、缓存后仍是动图，只在要求播放时逐帧前进。
@MainActor
final class AnimatedImageTests: XCTestCase {
  private lazy var fixtureClient = APIService.isolatedTestingInstance()
  private let processor = AnimatedImageProcessor(size: CGSize(width: 32, height: 18))
  private let options = KingfisherParsedOptionsInfo(nil)

  func testGIFAndAPNGKeepEveryFrameWhenDownsampled() async throws {
    for type in [UTType.gif, .png] {
      let data = try makeImageData(type: type, colors: [.red, .blue, .green], delay: 0.2)
      let image = try XCTUnwrap(
        processor.process(item: .data(data), options: options) as? AnimatedImage, "\(type) 应保留动画")

      XCTAssertEqual(image.delays.count, 3)
      XCTAssertEqual(image.size, CGSize(width: 32, height: 18))
      XCTAssertEqual(image.delays[1], 0.2, accuracy: 0.001)
      XCTAssertEqual(try dominantChannel(of: image), 0, "本身是第一帧")
      let second = await image.frame(at: 1)
      XCTAssertEqual(try dominantChannel(of: XCTUnwrap(second)), 2)
      XCTAssertEqual(second?.size, image.size)
    }
  }

  /// 60、50 帧的封面按原速播，只有 0.01 秒及以下才放慢。
  func testOnlyTooShortDelaysAreSlowedDown() throws {
    for (delay, expected) in [(0.016, 0.016), (0.02, 0.02), (0.01, 0.1), (0.001, 0.1)] {
      let data = try makeImageData(type: .png, colors: [.red, .blue], delay: delay)
      let image = try XCTUnwrap(AnimatedImage(data: data, maxPixelSize: 32))
      XCTAssertEqual(image.delays[0], expected, accuracy: 0.001)
    }
  }

  func testStillAndDamagedImagesFallBackToDownsampling() throws {
    let still = try makeImageData(type: .png, colors: [.red], delay: nil)
    let image = try XCTUnwrap(processor.process(item: .data(still), options: options))
    XCTAssertFalse(image is AnimatedImage)
    XCTAssertEqual(image.size, CGSize(width: 32, height: 18))
    XCTAssertNil(processor.process(item: .data(Data("not an image".utf8)), options: options))
  }

  /// 从真实加载入口走一遍：第一次解码后写盘，第二次从磁盘读回来仍是动图。
  func testCoverLoadedFromDiskCacheStillAnimates() async throws {
    for (colors, isAnimated) in [([UIColor.red, .blue], true), ([UIColor.red], false)] {
      let data = try makeImageData(type: .png, colors: colors, delay: isAnimated ? 0.2 : nil)
      let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).png")
      try data.write(to: url)
      let cacheKey = fixtureClient.imageSource(for: url).cacheKey
      defer {
        try? FileManager.default.removeItem(at: url)
        ImageCache.default.removeImage(forKey: cacheKey, processorIdentifier: processor.identifier)
      }

      let first = try await load(url)
      XCTAssertEqual(first is AnimatedImage, isAnimated)
      try await waitUntil {
        ImageCache.default.imageCachedType(forKey: cacheKey, processorIdentifier: self.processor.identifier) == .disk
      }

      // 源文件没了，只能来自磁盘缓存。
      try FileManager.default.removeItem(at: url)
      let cached = try await load(url)
      XCTAssertEqual((cached as? AnimatedImage)?.delays.count, isAnimated ? 2 : nil)
    }
  }

  func testOnlyPlaysOnRequestAndPausesOnTheCurrentFrame() async throws {
    let data = try makeImageData(type: .gif, colors: [.red, .blue, .green], delay: 0.05)
    let image = try XCTUnwrap(AnimatedImage(data: data, maxPixelSize: 32))
    let (slot, surface, window) = makeSurface()
    defer {
      surface.detach()
      window.isHidden = true
    }

    slot.acceptRetrievedImage(image)
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertTrue(surface.image === image, "没要求播放时停在第一帧")

    surface.playsAnimation = true
    try await waitUntil { surface.image !== image }

    surface.playsAnimation = false
    let paused = surface.image
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertTrue(surface.image === paused, "停下后保持当前这一帧")

    surface.playsAnimation = true
    try await waitUntil { surface.image !== paused }
  }

  func testPlaysAfterFadingIn() async throws {
    let data = try makeImageData(type: .gif, colors: [.red, .blue], delay: 0.05)
    let image = try XCTUnwrap(AnimatedImage(data: data, maxPixelSize: 32))
    let (slot, surface, window) = makeSurface(fadeDuration: 0.1)
    defer {
      surface.detach()
      window.isHidden = true
    }
    surface.playsAnimation = true
    slot.acceptRetrievedImage(image)
    XCTAssertTrue(surface.image === image)
    try await waitUntil { surface.image !== image }
  }

  func testReleasedImageDoesNotComeBackFromPlayback() async throws {
    let data = try makeImageData(type: .gif, colors: [.red, .blue], delay: 0.05)
    let image = try XCTUnwrap(AnimatedImage(data: data, maxPixelSize: 32))
    let (slot, surface, window) = makeSurface()
    defer {
      surface.detach()
      window.isHidden = true
    }
    surface.playsAnimation = true
    slot.acceptRetrievedImage(image)
    try await waitUntil { surface.image !== image }

    slot.setPageImageAllowed(false)
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertNil(surface.image)
  }

  // MARK: - 辅助

  private let lease = PageImageDemandLease()

  private func makeSurface(fadeDuration: TimeInterval = 0) -> (PageImageSlot, PageManagedImageView, UIWindow) {
    let slot = PageImageSlot(
      key: UUID().uuidString, url: URL(string: "https://example.invalid/cover.gif")!, processor: processor,
      role: .content, skipsMemoryCache: true, loadsDiskFileSynchronously: false, fadeDuration: fadeDuration,
      performsImageRetrieval: false, apiService: fixtureClient)
    let surface = PageManagedImageView(apiService: fixtureClient)
    lease.bind(to: slot, isEnabled: true)
    slot.attach(surface, demandID: lease.id)
    let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 32, height: 18))
    window.addSubview(surface)
    window.isHidden = false
    return (slot, surface, window)
  }

  private func load(_ url: URL) async throws -> UIImage {
    let slot = PageImageSlot(
      key: UUID().uuidString, url: url, processor: processor, role: .content,
      skipsMemoryCache: true, loadsDiskFileSynchronously: false, fadeDuration: 0, apiService: fixtureClient)
    let id = UUID()
    slot.setDemand(id: id, isEnabled: true)
    defer { slot.removeDemand(id: id) }
    try await waitUntil { slot.hasLoadedPageImage }
    return try XCTUnwrap(slot.decodedImage)
  }

  private func waitUntil(
    _ condition: () -> Bool, file: StaticString = #filePath, line: UInt = #line
  ) async throws {
    for _ in 0..<300 where !condition() {
      try await Task.sleep(for: .milliseconds(10))
    }
    XCTAssertTrue(condition(), "等待超时", file: file, line: line)
  }

  private func makeImageData(type: UTType, colors: [UIColor], delay: TimeInterval?) throws -> Data {
    let data = NSMutableData()
    let destination = try XCTUnwrap(
      CGImageDestinationCreateWithData(data, type.identifier as CFString, colors.count, nil))
    let format = UIGraphicsImageRendererFormat()
    format.scale = 1
    let renderer = UIGraphicsImageRenderer(size: CGSize(width: 64, height: 36), format: format)
    for color in colors {
      let frame = renderer.image { context in
        color.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 64, height: 36))
      }
      let properties: [CFString: Any]? = delay.map {
        type == .gif
          ? [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFUnclampedDelayTime: $0, kCGImagePropertyGIFDelayTime: $0]]
          : [kCGImagePropertyPNGDictionary: [kCGImagePropertyAPNGUnclampedDelayTime: $0, kCGImagePropertyAPNGDelayTime: $0]]
      }
      CGImageDestinationAddImage(destination, try XCTUnwrap(frame.cgImage), properties as CFDictionary?)
    }
    XCTAssertTrue(CGImageDestinationFinalize(destination))
    return data as Data
  }

  /// 左上角像素里最亮的通道：0 红、1 绿、2 蓝。
  private func dominantChannel(of image: UIImage) throws -> Int {
    let context = try XCTUnwrap(CGContext(
      data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
    context.draw(try XCTUnwrap(image.cgImage), in: CGRect(x: 0, y: 0, width: 1, height: 1))
    let pixel = try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)
    return try XCTUnwrap((0..<3).max { pixel[$0] < pixel[$1] })
  }
}
