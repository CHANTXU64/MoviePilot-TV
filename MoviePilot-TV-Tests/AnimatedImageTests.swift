import ImageIO
import Kingfisher
import UIKit
import UniformTypeIdentifiers
import XCTest

@testable import MoviePilot_TV

/// 媒体库动图封面：平时只留静态的第一帧，要求播放时从磁盘缓存读出动图逐帧前进。
@MainActor
final class AnimatedImageTests: XCTestCase {
  private lazy var fixtureClient = APIService.isolatedTestingInstance()
  private let processor = AnimatedImageProcessor(size: CGSize(width: 32, height: 18))
  private let options = KingfisherParsedOptionsInfo(nil)

  func testGIFAndAPNGKeepEveryFrameWhenDownsampled() async throws {
    for type in [UTType.gif, .png] {
      let data = try makeImageData(type: type, colors: [.red, .blue, .green], delay: 0.2)
      let animation = try XCTUnwrap(AnimatedImageFrames(data: data, maxPixelSize: 32), "\(type) 应识别为动图")
      XCTAssertEqual(animation.delays.count, 3)
      XCTAssertEqual(animation.delays[1], 0.2, accuracy: 0.001)
      for (index, channel) in [0, 2, 1].enumerated() {
        let decoded = await animation.frame(at: index)
        let frame = try XCTUnwrap(decoded)
        XCTAssertEqual(frame.size, CGSize(width: 32, height: 18))
        XCTAssertEqual(try dominantChannel(of: frame), channel)
      }
    }
  }

  /// 60、50 帧的封面按原速播，只有 0.01 秒及以下才放慢。
  func testOnlyTooShortDelaysAreSlowedDown() throws {
    for (delay, expected) in [(0.016, 0.016), (0.02, 0.02), (0.01, 0.1), (0.001, 0.1)] {
      let data = try makeImageData(type: .png, colors: [.red, .blue], delay: delay)
      let animation = try XCTUnwrap(AnimatedImageFrames(data: data, maxPixelSize: 32))
      XCTAssertEqual(animation.delays[0], expected, accuracy: 0.001)
    }
  }

  /// 显示和缓存读回的都是缩小后的静态第一帧，只有动图才在磁盘上存原始数据。
  func testCoverStaysStillAndOnlyAnimationsKeepOriginalData() throws {
    for (colors, isAnimated) in [([UIColor.red, .blue], true), ([UIColor.red], false)] {
      let original = try makeImageData(type: .png, colors: colors, delay: isAnimated ? 0.2 : nil)
      let image = try XCTUnwrap(processor.process(item: .data(original), options: options))
      XCTAssertEqual(image.size, CGSize(width: 32, height: 18))

      let cached = try XCTUnwrap(processor.data(with: image, original: original))
      XCTAssertEqual(cached == original, isAnimated)
      let restored = try XCTUnwrap(processor.image(with: cached, options: options))
      XCTAssertEqual(restored.size, CGSize(width: 32, height: 18))
      XCTAssertEqual(try dominantChannel(of: restored), 0)
    }
    XCTAssertNil(processor.process(item: .data(Data("not an image".utf8)), options: options))
  }

  func testOnlyPlaysOnRequestAndResumesFromTheNextFrame() async throws {
    let cover = try makeCover(colors: [.red, .blue, .green])
    try await waitUntil { cover.view.image != nil }
    let first = cover.view.image
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertTrue(cover.view.image === first, "没要求播放时停在第一帧")

    cover.view.playsAnimation = true
    try await waitUntil { cover.shown.count >= 4 }
    cover.view.playsAnimation = false
    // 红、蓝、绿：从第二帧开始按顺序换。
    XCTAssertEqual(try cover.shown.prefix(4).map(dominantChannel), [2, 1, 0, 2])

    let paused = try dominantChannel(of: XCTUnwrap(cover.view.image))
    cover.shown.removeAll()
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertTrue(cover.shown.isEmpty, "停下后保持当前这一帧")

    cover.view.playsAnimation = true
    try await waitUntil { !cover.shown.isEmpty }
    XCTAssertEqual(try dominantChannel(of: cover.shown[0]), [0: 2, 2: 1, 1: 0][paused], "接着放下一帧，不从头开始")
  }

  /// 淡入远比 0.4 秒长：这期间一直是第一帧，说明没有边淡入边换帧。
  func testDoesNotAdvanceWhileFadingIn() async throws {
    let cover = try makeCover(colors: [.red, .blue], fadeDuration: 30)
    cover.view.playsAnimation = true
    try await waitUntil { cover.view.image != nil }
    let first = cover.view.image
    try await Task.sleep(for: .milliseconds(400))
    XCTAssertTrue(cover.view.image === first)
  }

  func testPlaysAfterFadingIn() async throws {
    let cover = try makeCover(colors: [.red, .blue], fadeDuration: 0.1)
    cover.view.playsAnimation = true
    try await waitUntil { cover.shown.count >= 3 }
  }

  func testReleasedImageDoesNotComeBackFromPlayback() async throws {
    let cover = try makeCover(colors: [.red, .blue])
    cover.view.playsAnimation = true
    try await waitUntil { cover.shown.count >= 3 }

    cover.configure(isEnabled: false)
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertNil(cover.view.image)
  }

  func testStillCoverIsUnaffectedByPlayback() async throws {
    let cover = try makeCover(colors: [.red])
    try await waitUntil { cover.view.image != nil }
    let still = cover.view.image
    cover.view.playsAnimation = true
    try await Task.sleep(for: .milliseconds(300))
    XCTAssertTrue(cover.view.image === still)
  }

  // MARK: - 辅助

  /// 一张走真实加载入口的封面：读文件、写磁盘缓存、显示在窗口里，并按顺序记下显示过的图。
  @MainActor
  private final class Cover {
    let view: PageManagedImageView
    /// 换上的帧，不含刚装上的第一张。
    var shown: [UIImage] = []
    private var isInstalled = false
    private let url: URL
    private let processor: AnimatedImageProcessor
    private let fadeDuration: TimeInterval
    private let lease = PageImageDemandLease()
    private let window: UIWindow
    private var observation: NSKeyValueObservation?

    init(url: URL, processor: AnimatedImageProcessor, fadeDuration: TimeInterval, apiService: APIService) throws {
      // 窗口要挂在场景上才会真正渲染，否则淡入一开始就算结束。
      let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
      window = UIWindow(windowScene: scene)
      self.url = url
      self.processor = processor
      self.fadeDuration = fadeDuration
      view = PageManagedImageView(apiService: apiService)
      view.frame = CGRect(x: 0, y: 0, width: 32, height: 18)
      window.addSubview(view)
      window.isHidden = false
      observation = view.observe(\.image) { [weak self] _, _ in
        MainActor.assumeIsolated { self?.recordImage() }
      }
    }

    private func recordImage() {
      guard let image = view.image else { return }
      if isInstalled { shown.append(image) }
      isInstalled = true
    }

    func configure(isEnabled: Bool) {
      view.configure(
        url: url, processor: processor, isEnabled: isEnabled, role: .content, participatesInPageLifecycle: false,
        skipsMemoryCache: true, loadsDiskFileSynchronously: false, fadeDuration: fadeDuration,
        onSuccess: nil, onFailure: nil, lifecycle: nil, gridImageDemandContext: nil, demandLease: lease)
    }

    func tearDown() {
      observation = nil
      view.detach()
      lease.cancel()
      window.isHidden = true
    }
  }

  private func makeCover(colors: [UIColor], fadeDuration: TimeInterval = 0) throws -> Cover {
    let url = FileManager.default.temporaryDirectory.appending(path: "\(UUID().uuidString).png")
    try makeImageData(type: .png, colors: colors, delay: colors.count > 1 ? 0.05 : nil).write(to: url)
    let cover = try Cover(url: url, processor: processor, fadeDuration: fadeDuration, apiService: fixtureClient)
    let cacheKey = fixtureClient.imageSource(for: url).cacheKey
    let identifier = processor.identifier
    addTeardownBlock { @MainActor in
      cover.tearDown()
      try? FileManager.default.removeItem(at: url)
      ImageCache.default.removeImage(forKey: cacheKey, processorIdentifier: identifier)
    }
    cover.configure(isEnabled: true)
    return cover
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
