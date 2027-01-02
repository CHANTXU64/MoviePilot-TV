// 改自 Sodalite：Sodalite/Features/LiveTV/Guide/GuideCells.swift
// https://github.com/superuser404notfound/Sodalite
// Copyright (C) 2026 Vincent Herbst
// 按 GPL-3.0（附应用商店例外）提供，原文见仓库根目录的 LICENSE。
//
// 修改（CHANTXU64，2026-12）：
// - 格子改用 UIKit 直接画：短节目多的时候一屏有两百多个格子，每个都托管一份 SwiftUI 太重。
// - 聚焦效果和 App 里的文字卡片一致；加上分类格子；台标用 Kingfisher 加载。

import Kingfisher
import SwiftUI
import UIKit

/// 节目单页面显示的时间。
enum LiveTVTimeText {
  private static func formatter(_ format: String) -> DateFormatter {
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "zh_CN")
    formatter.dateFormat = format
    return formatter
  }

  private static let clockFormatter = formatter("HH:mm")
  private static let dayAndClockFormatter = formatter("EEE HH:mm")
  private static let dateFormatter = formatter("M月d日 EEE")

  static func clock(_ date: Date) -> String { clockFormatter.string(from: date) }
  static func dayAndClock(_ date: Date) -> String { dayAndClockFormatter.string(from: date) }

  /// 录像可能是很久以前的，写出日期。
  static func date(_ start: Date, to end: Date?) -> String {
    "\(day(start)) \(clock(start))" + (end.map { "–\(clock($0))" } ?? "")
  }

  static func day(_ date: Date) -> String {
    let calendar = Calendar.current
    return if calendar.isDateInToday(date) { "今天" }
      else if calendar.isDateInYesterday(date) { "昨天" }
      else if calendar.isDateInTomorrow(date) { "明天" }
      else { dateFormatter.string(from: date) }
  }

  /// 不是今天的节目带上星期。
  static func range(_ program: LiveTVProgram, now: Date = Date()) -> String {
    let isToday = Calendar.current.isDate(program.start, inSameDayAs: now)
    return "\(isToday ? clock(program.start) : dayAndClock(program.start))–\(clock(program.end))"
  }
}

/// 圆角底色随焦点变化的格子，聚焦时和 App 里的文字卡片（`TextCardFocusAppearance`）一样提亮、描白边、略微变大。
class LiveGuideFocusCell: UICollectionViewCell {
  nonisolated deinit {}

  /// 文字卡片聚焦时 30% 白叠在页面底色上的颜色。用不透明的，当前时间线不会从字后面透出来。
  private static let focusedFill = UIColor(red: 0.37, green: 0.38, blue: 0.41, alpha: 1)
  /// 底色块离格子边的距离，相邻格子之间留出缝。聚焦时撑满整格。
  private static let plateInsets = UIEdgeInsets(top: 4, left: 2, bottom: 4, right: 2)

  let titleLabel = UILabel()
  var restingFill = UIColor.white.withAlphaComponent(TextCardFocusAppearance.fillOpacity) {
    didSet { updateFill() }
  }
  /// 「聚焦增强显示」，关掉后聚焦时不描边。
  var emphasizesFocus = true { didSet { if emphasizesFocus != oldValue { updateRing() } } }
  /// 左边滚出屏幕的宽度。
  var hiddenWidth: CGFloat = 0 { didSet { if hiddenWidth != oldValue { setNeedsLayout() } } }

  private let plate = UIView()
  /// 一屏有两百多个格子，第一次聚焦时才加。
  private var ring: LiveGuideFocusRing?

  /// 没聚焦时底色块露在屏幕里的部分。文字按它排，聚焦时不跟着动。
  var plateArea: CGRect { visiblePart(of: contentView.bounds.inset(by: Self.plateInsets)) }

  override init(frame: CGRect) {
    super.init(frame: frame)
    plate.layer.cornerCurve = .continuous
    contentView.addSubview(plate)
    contentView.clipsToBounds = true
    contentView.addSubview(titleLabel)
    titleLabel.font = .systemFont(ofSize: 28, weight: .medium)
    titleLabel.numberOfLines = 2
    isAccessibilityElement = true
    accessibilityTraits = .button
    titleLabel.textColor = .white
    updateFill()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layoutSubviews() {
    super.layoutSubviews()
    layoutPlate()
  }

  override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
    super.didUpdateFocus(in: context, with: coordinator)
    if isFocused, ring == nil {
      let ring = LiveGuideFocusRing(frame: plate.bounds)
      ring.alpha = 0
      ring.radius = plate.layer.cornerRadius
      plate.addSubview(ring)
      ring.layoutIfNeeded()
      self.ring = ring
    }
    coordinator.addCoordinatedAnimations {
      self.updateFill()
      self.updateRing()
      self.layoutPlate()
      self.ring?.layoutIfNeeded()
    }
  }

  private func layoutPlate() {
    plate.frame = isFocused ? visiblePart(of: contentView.bounds) : plateArea
    let radius = min(TextCardFocusAppearance.cornerRadius, plate.bounds.width / 2, plate.bounds.height / 2)
    plate.layer.cornerRadius = radius
    ring?.radius = radius
    ring?.frame = plate.bounds
  }

  private func visiblePart(of rect: CGRect) -> CGRect {
    let hidden = min(rect.width, max(0, hiddenWidth - rect.minX))
    return CGRect(x: rect.minX + hidden, y: rect.minY, width: rect.width - hidden, height: rect.height)
  }

  private func updateFill() { plate.backgroundColor = isFocused ? Self.focusedFill : restingFill }

  private func updateRing() { ring?.alpha = isFocused && emphasizesFocus ? 1 : 0 }
}

/// 和 `focusEmphasisRing` 一样的描边：外圈白，内侧一条黑色细线。
private final class LiveGuideFocusRing: UIView {
  nonisolated deinit {}

  private let innerLine = UIView()
  var radius: CGFloat = 0 {
    didSet {
      layer.cornerRadius = radius
      innerLine.layer.cornerRadius = max(0, radius - FocusEmphasis.lineWidth)
    }
  }

  override init(frame: CGRect) {
    super.init(frame: frame)
    isUserInteractionEnabled = false
    layer.cornerCurve = .continuous
    layer.borderWidth = FocusEmphasis.lineWidth
    layer.borderColor = UIColor.white.cgColor
    innerLine.layer.cornerCurve = .continuous
    innerLine.layer.borderWidth = FocusEmphasis.innerLineWidth
    innerLine.layer.borderColor = UIColor.black.withAlphaComponent(FocusEmphasis.innerLineOpacity).cgColor
    addSubview(innerLine)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layoutSubviews() {
    super.layoutSubviews()
    innerLine.frame = bounds.insetBy(dx: FocusEmphasis.lineWidth, dy: FocusEmphasis.lineWidth)
  }
}

final class LiveGuideProgramCell: LiveGuideFocusCell {
  nonisolated deinit {}

  static let reuseID = "LiveGuideProgramCell"
  /// 短节目的格子放不下字，留空，看上面的信息条。
  private static let minimumTitleWidth: CGFloat = 56
  private static let markSize: CGFloat = 14
  /// 会录或正在录的节目，名字前有个红点。
  private let recordMark = UIView()

  override init(frame: CGRect) {
    super.init(frame: frame)
    recordMark.backgroundColor = .systemRed
    recordMark.layer.cornerRadius = Self.markSize / 2
    recordMark.isHidden = true
    contentView.addSubview(recordMark)
  }

  func configure(_ entry: LiveGuideCell, isAiring: Bool, isRecording: Bool) {
    let isGap = entry.program == nil
    if recordMark.isHidden == isRecording {
      recordMark.isHidden = !isRecording
      setNeedsLayout()
    }
    titleLabel.text = entry.program?.title ?? "暂无节目信息"
    titleLabel.textColor = .white.withAlphaComponent(isGap ? 0.4 : 1)
    restingFill = .white.withAlphaComponent(isGap ? 0.04 : isAiring ? 0.16 : TextCardFocusAppearance.fillOpacity)
    accessibilityLabel = entry.program.map { "\($0.title)，\(LiveTVTimeText.range($0))\(isRecording ? "，录制" : "")" }
      ?? "暂无节目信息"
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let area = plateArea
    let markWidth = recordMark.isHidden ? 0 : Self.markSize + 10
    let inset: CGFloat = area.width < 115 ? 7 : 14
    let isWideEnough = area.width >= Self.minimumTitleWidth + inset * 2 + markWidth
    recordMark.frame = CGRect(
      x: isWideEnough ? area.minX + inset : area.midX - Self.markSize / 2, y: area.midY - Self.markSize / 2,
      width: Self.markSize, height: Self.markSize)
    var title = area.insetBy(dx: inset, dy: 6)
    title.origin.x += markWidth
    title.size.width -= markWidth
    titleLabel.frame = isWideEnough ? title : .zero
    titleLabel.isHidden = !isWideEnough
  }
}

final class LiveGuideChannelCell: LiveGuideFocusCell {
  nonisolated deinit {}

  static let reuseID = "LiveGuideChannelCell"
  private static let logoSize = CGSize(width: 84, height: 56)

  private let logoPlate = UIView()
  private let logoView = UIImageView()
  private let fallback = UILabel()
  private let favoriteView = UIImageView(image: UIImage(systemName: AppSymbol.favorited))
  private var logoURL: URL?

  override init(frame: CGRect) {
    super.init(frame: frame)
    restingFill = .clear
    logoPlate.backgroundColor = LiveTVLogo.plateColor
    fallback.textAlignment = .center
    fallback.font = .systemFont(ofSize: 25, weight: .semibold)
    fallback.textColor = .white.withAlphaComponent(0.86)
    fallback.adjustsFontSizeToFitWidth = true
    logoPlate.addSubview(fallback)
    logoPlate.layer.cornerRadius = 8
    logoPlate.layer.cornerCurve = .continuous
    logoView.contentMode = .scaleAspectFit
    logoView.tintColor = .white.withAlphaComponent(0.4)
    favoriteView.contentMode = .scaleAspectFit
    favoriteView.tintColor = .systemRed
    logoPlate.addSubview(logoView)
    contentView.addSubview(logoPlate)
    contentView.addSubview(favoriteView)
  }

  override func prepareForReuse() {
    super.prepareForReuse()
    logoURL = nil
    logoView.kf.cancelDownloadTask()
    logoView.image = nil
    fallback.isHidden = false
    fallback.text = nil
  }

  func configure(_ channel: LiveTVChannel, isFavorite: Bool) {
    titleLabel.text = channel.name
    favoriteView.isHidden = !isFavorite
    accessibilityLabel = isFavorite ? "\(channel.name)，已收藏" : channel.name
    setNeedsLayout()
    fallback.text = LiveTVLogo.initials(channel.name)
    guard logoURL != channel.logo else { return }
    logoView.kf.cancelDownloadTask()
    logoView.image = nil
    fallback.isHidden = false
    logoURL = channel.logo
    let url = channel.logo
    let pixels = CGSize(width: Self.logoSize.width * 2, height: Self.logoSize.height * 2)
    logoView.kf.setImage(
      with: url, options: [.processor(DownsamplingImageProcessor(size: pixels)), .cacheOriginalImage]
    ) { [weak self] result in
      guard let self, logoURL == url else { return }
      if case .success = result { fallback.isHidden = true }
    }
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    let plate = plateArea
    let area = plate.insetBy(dx: 14, dy: 0)
    logoPlate.frame = CGRect(
      x: area.minX, y: area.midY - Self.logoSize.height / 2, width: Self.logoSize.width, height: Self.logoSize.height)
    logoView.frame = logoPlate.bounds.insetBy(dx: 6, dy: 6)
    fallback.frame = logoView.frame
    let favoriteWidth: CGFloat = favoriteView.isHidden ? 0 : 24
    favoriteView.frame = CGRect(x: area.maxX - favoriteWidth, y: area.midY - 12, width: favoriteWidth, height: 24)
    let titleX = logoPlate.frame.maxX + 14
    titleLabel.frame = CGRect(
      x: titleX, y: plate.minY + 4, width: max(0, favoriteView.frame.minX - titleX - (favoriteWidth > 0 ? 8 : 0)),
      height: plate.height - 8)
  }
}

final class LiveGuideCategoryCell: LiveGuideFocusCell {
  nonisolated deinit {}

  static let reuseID = "LiveGuideCategoryCell"

  override init(frame: CGRect) {
    super.init(frame: frame)
    titleLabel.numberOfLines = 1
  }

  func configure(_ title: String, isCurrent: Bool) {
    titleLabel.text = title
    restingFill = isCurrent ? .white.withAlphaComponent(0.16) : .clear
    accessibilityLabel = title
    accessibilityTraits = isCurrent ? [.button, .selected] : .button
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    titleLabel.frame = plateArea.insetBy(dx: 18, dy: 0)
  }
}

final class LiveGuideRulerCell: UICollectionViewCell {
  nonisolated deinit {}

  static let reuseID = "LiveGuideRulerCell"
  private let label = UILabel()

  override init(frame: CGRect) {
    super.init(frame: frame)
    label.font = .monospacedDigitSystemFont(ofSize: 25, weight: .medium)
    label.textColor = .white.withAlphaComponent(0.6)
    contentView.addSubview(label)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  func configure(_ text: String) { label.text = text }

  override func layoutSubviews() {
    super.layoutSubviews()
    label.frame = contentView.bounds.insetBy(dx: 8, dy: 0)
  }
}

final class LiveGuideNowLine: UICollectionReusableView {
  nonisolated deinit {}

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .systemRed
    isUserInteractionEnabled = false
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

final class LiveGuideSlotLine: UICollectionReusableView {
  nonisolated deinit {}

  override init(frame: CGRect) {
    super.init(frame: frame)
    backgroundColor = .white.withAlphaComponent(0.06)
    isUserInteractionEnabled = false
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
