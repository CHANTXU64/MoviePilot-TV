//
// MoviePilot-TV
//
// 字幕自带样式（libass）的绘制层。系统样式仍由 `TextSubtitleOverlay` 绘制，两者按当前字幕轨二选一。
//

import SwiftUI
import UIKit

/// 把 libass 渲染的字幕画在画面区域上。画布尺寸是看得见的画面（不含黑边和裁掉的部分）的像素尺寸。
struct ASSSubtitleLayer: UIViewRepresentable {
  let renderer: ASSPlaybackRenderer
  let storageSize: CGSize
  let pixelAspect: CGFloat
  /// 画面比例选「裁切填满」时，画面超出画布的四边宽度。
  let croppedInsets: UIEdgeInsets
  /// 当前字幕时间（片源时间减字幕偏移），每帧读一次。
  let time: @MainActor () -> Double
  let isPlaying: Bool
  let isVisible: Bool

  func makeUIView(context: UIViewRepresentableContext<ASSSubtitleLayer>) -> ASSSubtitleHostView {
    ASSSubtitleHostView(
      renderer: renderer, time: time, storageSize: storageSize, pixelAspect: pixelAspect,
      croppedInsets: croppedInsets, isPlaying: isPlaying, isVisible: isVisible)
  }

  func updateUIView(
    _ view: ASSSubtitleHostView, context: UIViewRepresentableContext<ASSSubtitleLayer>
  ) {
    view.apply(
      storageSize: storageSize, pixelAspect: pixelAspect, croppedInsets: croppedInsets, time: time,
      isPlaying: isPlaying, isVisible: isVisible)
  }
}

/// 一块透明 UIView，图层内容是 libass 合成好的整帧字幕。
///
/// 播放时由 CADisplayLink 按屏幕刷新率驱动；暂停和进后台时停掉，暂停期间用低频定时器跟上拖动
/// 和字幕偏移的变化。
final class ASSSubtitleHostView: UIView {
  private let renderer: ASSPlaybackRenderer
  private let imageLayer = CALayer()
  private var displayLink: CADisplayLink?
  private var pausedTimer: Timer?
  private var time: @MainActor () -> Double
  private var storageSize: CGSize
  private var pixelAspect: CGFloat
  private var croppedInsets: UIEdgeInsets
  private var isPlaying: Bool
  private var isVisible: Bool
  private var lastContentGeneration: UInt64 = 0
  private var lastInvalidationGeneration: UInt64 = 0
  private var lastRenderedTime = Double.nan

  private static let pausedRefreshInterval: TimeInterval = 0.2

  init(
    renderer: ASSPlaybackRenderer, time: @MainActor @escaping () -> Double, storageSize: CGSize,
    pixelAspect: CGFloat, croppedInsets: UIEdgeInsets, isPlaying: Bool, isVisible: Bool
  ) {
    self.renderer = renderer
    self.time = time
    self.storageSize = storageSize
    self.pixelAspect = pixelAspect
    self.croppedInsets = croppedInsets
    self.isPlaying = isPlaying
    self.isVisible = isVisible
    super.init(frame: .zero)
    backgroundColor = .clear
    isUserInteractionEnabled = false
    isAccessibilityElement = false
    imageLayer.contentsGravity = .resize
    imageLayer.isHidden = true
    layer.addSublayer(imageLayer)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  override func didMoveToWindow() {
    super.didMoveToWindow()
    updateRunningState()
  }

  override func willMove(toWindow newWindow: UIWindow?) {
    super.willMove(toWindow: newWindow)
    if newWindow == nil { stopRefresh() }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    guard bounds.width > 0, bounds.height > 0 else { return }
    applyGeometry()
    renderFrame(force: true)
  }

  func apply(
    storageSize: CGSize, pixelAspect: CGFloat, croppedInsets: UIEdgeInsets,
    time: @MainActor @escaping () -> Double, isPlaying: Bool, isVisible: Bool
  ) {
    let geometryChanged = self.isPlaying != isPlaying || self.isVisible != isVisible
      || storageSize != self.storageSize || pixelAspect != self.pixelAspect
      || croppedInsets != self.croppedInsets
    self.time = time
    self.storageSize = storageSize
    self.pixelAspect = pixelAspect
    self.croppedInsets = croppedInsets
    if self.isPlaying != isPlaying || self.isVisible != isVisible {
      self.isPlaying = isPlaying
      self.isVisible = isVisible
      updateRunningState()
    }
    if geometryChanged, bounds.width > 0, bounds.height > 0 {
      applyGeometry()
      renderFrame(force: true)
    } else if renderer.contentGeneration != lastContentGeneration
      || renderer.invalidationGeneration != lastInvalidationGeneration
    {
      renderFrame()
    } else if !isPlaying, bounds.width > 0, bounds.height > 0 {
      renderFrame()
    }
  }

  private var displayScale: CGFloat {
    let scale = traitCollection.displayScale
    return scale > 0 ? scale : 2
  }

  private func applyGeometry() {
    let scale = displayScale
    renderer.setGeometry(
      frameSize: bounds.size, storageSize: storageSize, pixelAspect: pixelAspect,
      croppedInsets: croppedInsets, scale: scale)
    imageLayer.contentsScale = scale
  }

  private func updateRunningState() {
    let shouldRefresh = isVisible && window != nil
    if shouldRefresh, isPlaying {
      pausedTimer?.invalidate()
      pausedTimer = nil
      startDisplayLink()
    } else {
      displayLink?.invalidate()
      displayLink = nil
      if shouldRefresh {
        startPausedTimer()
        renderFrame()
      } else {
        pausedTimer?.invalidate()
        pausedTimer = nil
      }
    }
  }

  private func startDisplayLink() {
    guard displayLink == nil, window != nil else { return }
    let link = CADisplayLink(target: self, selector: #selector(displayLinkDidFire))
    link.add(to: .main, forMode: .common)
    displayLink = link
  }

  private func startPausedTimer() {
    guard pausedTimer == nil else { return }
    // target/selector 形式的定时器不在 @Sendable 闭包里捕获 UIView。
    let timer = Timer(
      timeInterval: Self.pausedRefreshInterval, target: self,
      selector: #selector(pausedTimerDidFire), userInfo: nil, repeats: true)
    RunLoop.main.add(timer, forMode: .common)
    pausedTimer = timer
  }

  private func stopRefresh() {
    displayLink?.invalidate()
    displayLink = nil
    pausedTimer?.invalidate()
    pausedTimer = nil
  }

  @objc private func displayLinkDidFire() {
    renderFrame()
  }

  @objc private func pausedTimerDidFire() {
    renderFrame()
  }

  private func renderFrame(force: Bool = false) {
    guard isVisible, window != nil, bounds.width > 0, bounds.height > 0 else { return }
    var forceRender = force
    // 新事件只让 libass 重新检查当前帧：预读的未来字幕不应重复合成同一张位图。
    var needsRender = false
    if renderer.contentGeneration != lastContentGeneration {
      lastContentGeneration = renderer.contentGeneration
      needsRender = true
    }
    // 换轨和字体变化会改变排版，必须整帧重画。
    if renderer.invalidationGeneration != lastInvalidationGeneration {
      lastInvalidationGeneration = renderer.invalidationGeneration
      forceRender = true
    }
    let currentTime = time()
    guard forceRender || needsRender || currentTime != lastRenderedTime else { return }
    lastRenderedTime = currentTime
    switch renderer.render(at: currentTime, force: forceRender) {
    case .unchanged:
      break
    case .cleared:
      clearImage()
    case .image(let frame):
      apply(frame)
    }
    // render 内部可能应用了晚到的字体并 bump 了 invalidationGeneration，
    // 这一帧画的就是那次失效的结果，别让下一帧再白重画一次。
    lastInvalidationGeneration = renderer.invalidationGeneration
  }

  private func apply(_ frame: ASSRenderedFrame) {
    let scale = displayScale
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    imageLayer.frame = CGRect(
      x: frame.frame.minX / scale, y: frame.frame.minY / scale,
      width: frame.frame.width / scale, height: frame.frame.height / scale)
    imageLayer.contents = frame.image
    imageLayer.isHidden = false
    CATransaction.commit()
  }

  private func clearImage() {
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    imageLayer.isHidden = true
    imageLayer.contents = nil
    CATransaction.commit()
  }
}
