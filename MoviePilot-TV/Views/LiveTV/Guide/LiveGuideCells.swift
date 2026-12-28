// 改自 Sodalite：Sodalite/Features/LiveTV/Guide/GuideCells.swift
// https://github.com/superuser404notfound/Sodalite
// Copyright (C) 2026 Vincent Herbst
// 按 GPL-3.0（附应用商店例外）提供，原文见仓库根目录的 LICENSE。
//
// 修改（CHANTXU64，2026-12）：
// - 格子改用 UIKit 直接画：短节目多的时候一屏有两百多个格子，每个都托管一份 SwiftUI 太重。
// - 聚焦统一为白底黑字；加上分类格子；台标用 Kingfisher 加载。

import Kingfisher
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

/// 圆角底色随焦点变化的格子；子类在 `updateColors` 里改自己的文字颜色。
class LiveGuideFocusCell: UICollectionViewCell {
  nonisolated deinit {}

  let plate = UIView()
  let titleLabel = UILabel()
  var restingFill = UIColor.white.withAlphaComponent(0.08) { didSet { updateColors() } }

  /// 底色块离格子边的距离，相邻格子之间留出缝。
  class var plateInsets: UIEdgeInsets { UIEdgeInsets(top: 4, left: 2, bottom: 4, right: 2) }

  override init(frame: CGRect) {
    super.init(frame: frame)
    plate.layer.cornerRadius = 12
    plate.layer.cornerCurve = .continuous
    contentView.addSubview(plate)
    contentView.clipsToBounds = true
    contentView.addSubview(titleLabel)
    titleLabel.font = .systemFont(ofSize: 28, weight: .medium)
    titleLabel.numberOfLines = 2
    isAccessibilityElement = true
    accessibilityTraits = .button
    updateColors()
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  override func layoutSubviews() {
    super.layoutSubviews()
    plate.frame = contentView.bounds.inset(by: Self.plateInsets)
  }

  override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
    super.didUpdateFocus(in: context, with: coordinator)
    coordinator.addCoordinatedAnimations { self.updateColors() }
  }

  func updateColors() {
    plate.backgroundColor = isFocused ? .white : restingFill
    titleLabel.textColor = isFocused ? .black : .white
  }
}

final class LiveGuideProgramCell: LiveGuideFocusCell {
  nonisolated deinit {}

  static let reuseID = "LiveGuideProgramCell"
  /// 短节目的格子放不下字，留空，看上面的信息条。
  private static let minimumTitleWidth: CGFloat = 56
  private static let markSize: CGFloat = 14
  private var isGap = false
  /// 会录或正在录的节目，名字前有个红点。
  private let recordMark = UIView()
  /// 左边滚出屏幕的宽度。
  var hiddenWidth: CGFloat = 0 { didSet { if hiddenWidth != oldValue { setNeedsLayout() } } }

  override init(frame: CGRect) {
    super.init(frame: frame)
    recordMark.backgroundColor = .systemRed
    recordMark.layer.cornerRadius = Self.markSize / 2
    recordMark.isHidden = true
    contentView.addSubview(recordMark)
  }

  func configure(_ entry: LiveGuideCell, isAiring: Bool, isRecording: Bool) {
    isGap = entry.program == nil
    if recordMark.isHidden == isRecording {
      recordMark.isHidden = !isRecording
      setNeedsLayout()
    }
    titleLabel.text = entry.program?.title ?? "暂无节目信息"
    restingFill = .white.withAlphaComponent(isGap ? 0.04 : isAiring ? 0.2 : 0.08)
    accessibilityLabel = entry.program.map { "\($0.title)，\(LiveTVTimeText.range($0))\(isRecording ? "，录制" : "")" }
      ?? "暂无节目信息"
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    var area = plate.frame
    let hidden = min(area.width, max(0, hiddenWidth - area.minX))
    area.origin.x += hidden
    area.size.width -= hidden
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

  override func updateColors() {
    super.updateColors()
    if isGap, !isFocused { titleLabel.textColor = .white.withAlphaComponent(0.4) }
  }
}

final class LiveGuideChannelCell: LiveGuideFocusCell {
  nonisolated deinit {}

  static let reuseID = "LiveGuideChannelCell"
  private static let logoSize = CGSize(width: 84, height: 56)

  /// 台标多是给深色背景做的，聚焦后底色变白也一直垫着深色。
  private let logoPlate = UIView()
  private let logoView = UIImageView()
  private let fallback = UILabel()
  private let favoriteView = UIImageView(image: UIImage(systemName: AppSymbol.favorited))
  private var logoURL: URL?

  override init(frame: CGRect) {
    super.init(frame: frame)
    logoPlate.backgroundColor = UIColor(red: 0.13, green: 0.17, blue: 0.22, alpha: 1)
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
    logoPlate.addSubview(logoView)
    contentView.addSubview(logoPlate)
    contentView.addSubview(favoriteView)
    updateColors()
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
    let area = plate.frame.insetBy(dx: 14, dy: 0)
    logoPlate.frame = CGRect(
      x: area.minX, y: area.midY - Self.logoSize.height / 2, width: Self.logoSize.width, height: Self.logoSize.height)
    logoView.frame = logoPlate.bounds.insetBy(dx: 6, dy: 6)
    fallback.frame = logoView.frame
    let favoriteWidth: CGFloat = favoriteView.isHidden ? 0 : 24
    favoriteView.frame = CGRect(x: area.maxX - favoriteWidth, y: area.midY - 12, width: favoriteWidth, height: 24)
    let titleX = logoPlate.frame.maxX + 14
    titleLabel.frame = CGRect(
      x: titleX, y: plate.frame.minY + 4, width: max(0, favoriteView.frame.minX - titleX - (favoriteWidth > 0 ? 8 : 0)),
      height: plate.frame.height - 8)
  }

  override func updateColors() {
    super.updateColors()
    favoriteView.tintColor = isFocused ? .black : .systemRed
  }
}

final class LiveGuideCategoryCell: LiveGuideFocusCell {
  nonisolated deinit {}

  static let reuseID = "LiveGuideCategoryCell"
  private let iconView = UIImageView()

  override init(frame: CGRect) {
    super.init(frame: frame)
    titleLabel.numberOfLines = 1
    iconView.contentMode = .scaleAspectFit
    contentView.addSubview(iconView)
  }

  /// `icon` 用来和分类区分：它不筛选频道，按下打开另一页。
  func configure(_ title: String, icon: String? = nil, isCurrent: Bool) {
    titleLabel.text = title
    iconView.image = icon.flatMap(UIImage.init(systemName:))
    setNeedsLayout()
    restingFill = isCurrent ? .white.withAlphaComponent(0.2) : .clear
    accessibilityLabel = title
    accessibilityTraits = isCurrent ? [.button, .selected] : .button
  }

  override func layoutSubviews() {
    super.layoutSubviews()
    var area = plate.frame.insetBy(dx: 18, dy: 0)
    if iconView.image != nil {
      iconView.frame = CGRect(x: area.minX, y: area.midY - 16, width: 36, height: 32)
      area.origin.x += 48
      area.size.width -= 48
    }
    titleLabel.frame = area
  }

  override func updateColors() {
    super.updateColors()
    iconView.tintColor = titleLabel.textColor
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
