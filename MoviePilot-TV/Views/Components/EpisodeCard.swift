import Kingfisher
import SwiftUI

/// 单集卡片的尺寸。四张卡正好铺满左右 81pt 安全边距之间，第五张只露出一条边，提示还能往右翻。
enum EpisodeCardLayout {
  static let spacing: CGFloat = 40
  static let stillSize = CGSize(width: 410, height: 231)
  private static let gridColumnCount = 4
  static let gridStillSize: CGSize = {
    let posterGridWidth = DetailExpansionGridLayout.width(
      columnWidth: MediaCard.defaultPosterSize.width, columnCount: MediaCard.defaultGridColumns.count
    )
    let gaps = CGFloat(gridColumnCount - 1) * DetailExpansionGridLayout.columnSpacing
    let width = (posterGridWidth - gaps) / CGFloat(gridColumnCount)
    return CGSize(width: width, height: width * stillSize.height / stillSize.width)
  }()
  static let gridColumns = DetailExpansionGridLayout.columns(width: gridStillSize.width, count: gridColumnCount)
  static let stillCornerRadius: CGFloat = PosterCardFocus.cornerRadius
  /// 剧照和文字之间的距离（未聚焦）。
  static let textGap: CGFloat = 18
  /// 聚焦底板比文字多出的上下留白。
  static let platterVerticalInset: CGFloat = 16
  /// 聚焦底板与放大后剧照之间的缝。
  static let platterGap: CGFloat = 10

  /// 底板左右各伸出多少：正好与放大后的剧照左右两边对齐（剧照聚焦时左右各多出 `focusedGrowth`）。
  static let platterHorizontalInset = PosterCardFocus.focusedGrowth

  /// 把一张卡滚到行的最左边、留出与第一张卡相同的 81pt 安全边距：`scrollTo` 让卡片上 x 比例为 `anchor.x` 的点
  /// 对齐行上同一比例的点，卡片左边 = anchor.x ×（行宽 − 卡宽）。
  static func leadingScrollAnchor(cardWidth: CGFloat, rowWidth: CGFloat = UIScreen.main.bounds.width) -> UnitPoint {
    let travel = rowWidth - cardWidth
    guard travel > 0 else { return .leading }
    return UnitPoint(x: min(1, 81 / travel), y: 0.5)
  }

  /// 聚焦时文字下移多少：让底板顶边落在放大后剧照下方 `platterGap` 处。
  static func focusedTextOffset(stillSize: CGSize) -> CGFloat {
    PosterCardFocus.focusedVerticalGrowth(forImageSize: stillSize) + platterGap + platterVerticalInset - textGap
  }
}

/// 单集卡片：按下、播放键和长按菜单做什么都由页面给，卡片不读播放状态的来源。
struct EpisodeCard: View {
  let episode: MoviePilotEpisode
  let stillURL: URL?
  let stillSize: CGSize
  let loadsImage: Bool
  let status: EpisodeEntry.CardStatus?
  /// 看过一部分时的已播放进度（0…1）。
  let watchProgress: Double?
  let accessibilityStatus: String?
  /// 长按菜单，至少有「详情」。
  let menuActions: [EpisodeEntry.MenuAction]
  let onSelect: () -> Void
  let onPlayPause: () -> Void
  let onMenuAction: (EpisodeEntry.MenuAction) -> Void
  let onFocus: ((Bool) -> Void)?

  @FocusState private var isFocused: Bool

  var body: some View {
    Button(action: onSelect) {
      EpisodeCardContent(
        episode: episode, stillURL: stillURL, isFocused: isFocused,
        stillSize: stillSize, loadsImage: loadsImage, status: status, watchProgress: watchProgress
      )
      .contentShape(.rect)
    }
    .buttonStyle(PosterCardButtonStyle())
    .focusEffectDisabled()
    .focused($isFocused)
    // 放进页头上移的横排时自动参与，见 `FocusLiftRowHeader`。
    .focusLiftCard(isFocused: isFocused)
    .onChange(of: isFocused) { _, focused in onFocus?(focused) }
    .onPlayPauseCommand(perform: onPlayPause)
    // 菜单一直挂着，只换里面的项：状态到了时卡片不重建，焦点不丢。
    .contextMenu {
      ForEach(menuActions, id: \.menuID) { action in
        Button { onMenuAction(action) } label: {
          Label(action.title, systemImage: action.systemImage)
        }
      }
    }
    .accessibilityLabel(episode.cardTitle)
    .accessibilityValue(
      (episode.metadata + [accessibilityStatus, watchProgress.map { "已播放 \(Int(($0 * 100).rounded()))%" }]
        .compactMap { $0 }).joined(separator: "，"))
    .accessibilityActions {
      ForEach(menuActions, id: \.menuID) { action in
        Button(action.title) { onMenuAction(action) }
      }
    }
  }
}

extension EpisodeEntry.MenuAction {
  fileprivate var title: String {
    switch self {
    case .play: "播放"
    case .startTrial: "试看这一集"
    case .cancelTrial: EpisodeTrialHoldNotice.cancelTitle
    case .details: "详情"
    }
  }

  fileprivate var systemImage: String {
    switch self {
    case .play: AppSymbol.play
    case .startTrial: AppSymbol.subscriptionTrial
    case .cancelTrial: AppSymbol.unsubscribe
    case .details: AppSymbol.details
    }
  }

  fileprivate var menuID: String {
    switch self {
    case .play: "play"
    case .startTrial: "startTrial"
    case .cancelTrial(let id): "cancelTrial-\(id)"
    case .details: "details"
    }
  }
}

/// 卡片内容：剧照在上（能播放时角上是播放图标和时长），「第几集 · 日期」、标题、两行简介在下。
/// 聚焦时剧照放大、投影并淡入高光，文字下面出现一块与放大后剧照同宽的底板。
/// 聚焦与按下外观与其他图片卡片共用 `PosterCardFocus`。
struct EpisodeCardContent: View {
  let episode: MoviePilotEpisode?
  var stillURL: URL?
  var isFocused = false
  var stillSize = EpisodeCardLayout.stillSize
  var loadsImage = true
  /// 能不能播、试看到哪一步，画在剧照上（见 `EpisodeCardStatusOverlay`）。
  var status: EpisodeEntry.CardStatus?
  /// 能播放、看过一部分时的已播放进度（0…1）。
  var watchProgress: Double? = nil

  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  var body: some View {
    VStack(alignment: .leading, spacing: EpisodeCardLayout.textGap) {
      still
        .posterCardFocusLift(
          isFocused: isFocused, width: stillSize.width, cornerRadius: EpisodeCardLayout.stillCornerRadius)
      EpisodeCardText(
        episode: episode, focusProgress: isFocused ? 1 : 0, stillSize: stillSize,
        // 剧照角上没有显示时长时（不能播、试看中、状态还没读到），时长写在第一行，每张卡正好出现一次。
        showsRuntime: status != .playable
      )
    }
    .frame(width: stillSize.width, alignment: .leading)
    .posterCardFocusAnimation(isFocused: isFocused)
  }

  private var still: some View {
    ZStack {
      Rectangle()
        .fill(Color(white: 0.12))
      Image(systemName: AppSymbol.imagePlaceholder)
        .font(.title3)
        .foregroundStyle(.secondary)
      if episode != nil {
        PageManagedImage(
          url: stillURL,
          processor: DownsamplingImageProcessor(size: stillSize),
          isEnabled: loadsImage,
          participatesInPageLifecycle: true,
          skipsMemoryCache: true
        )
        // 下沿浅渐变每张剧照都铺，不论能不能播：一行里画面相近的剧照不会有的压暗、有的不压暗。
        ImageBadgeScrim.bottomLayer(imageHeight: stillSize.height)
      }
      if let status {
        EpisodeCardStatusOverlay(
          status: status, stillSize: stillSize, runtimeText: episode?.runtimeText, watchProgress: watchProgress,
          isFocused: isFocused)
          .transition(.opacity)
      }
    }
    .animation(reduceMotion ? nil : .easeInOut(duration: 0.3), value: status)
    .frame(width: stillSize.width, height: stillSize.height)
    .accessibilityHidden(true)
  }
}

/// 卡片的文字部分。三行都预留行高，所有卡片、状态行一样高。
struct EpisodeCardText: View, Animatable {
  let episode: MoviePilotEpisode?
  nonisolated var focusProgress: CGFloat = 0
  var stillSize = EpisodeCardLayout.stillSize
  /// 第一行是否带时长；能播放的卡片时长在剧照角上，这里不重复。
  var showsRuntime = true

  nonisolated var animatableData: CGFloat {
    get { focusProgress }
    set { focusProgress = newValue }
  }

  /// 弹簧动画会略冲过 0…1，颜色混合和底板透明度只取这个范围。
  private var clampedProgress: Double { Double(min(max(focusProgress, 0), 1)) }

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      Text(episode?.eyebrow(includesRuntime: showsRuntime) ?? "第 1 集 · 45 分钟 · 2024-01-01")
        .font(.caption2)
        .foregroundStyle(.secondary)
        .monospacedDigit()
        .lineLimit(1, reservesSpace: true)
      Text(episode?.displayTitle ?? "剧集标题")
        .font(.caption.bold())
        .foregroundStyle(Color.secondary.mix(with: .primary, by: clampedProgress))
        .lineLimit(1, reservesSpace: true)
      Text(episode.map { $0.displayOverview ?? "暂无简介" } ?? "单集简介\n单集简介")
        .font(.caption)
        .foregroundStyle(.secondary)
        .lineLimit(2, reservesSpace: true)
        .padding(.top, 2)
    }
    .multilineTextAlignment(.leading)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background {
      // 底板只画在背景里往外伸，不改变卡片的布局尺寸。
      RoundedRectangle(cornerRadius: EpisodeCardLayout.stillCornerRadius, style: .continuous)
        .fill(Color.white.opacity(0.18 * clampedProgress))
        .padding(.horizontal, -EpisodeCardLayout.platterHorizontalInset)
        .padding(.vertical, -EpisodeCardLayout.platterVerticalInset)
    }
    .compositingGroup()
    .offset(y: EpisodeCardLayout.focusedTextOffset(stillSize: stillSize) * focusProgress)
  }
}

extension MoviePilotEpisode {
  var episodeLabel: String? {
    combinedLabel ?? episodeNumber.flatMap { $0 >= 0 ? "第 \($0) 集" : nil }
  }

  /// 详情 Sheet 标题：「第 N 集 · 标题」。
  var cardTitle: String {
    let parts = [episodeLabel, trimmedNonEmpty([name])].compactMap { $0 }
    return parts.isEmpty ? "单集详情" : parts.joined(separator: " · ")
  }

  /// 卡片标题：单集名；没有名字时用「第 N 集」。
  var displayTitle: String {
    trimmedNonEmpty([name]) ?? episodeLabel ?? "单集"
  }

  /// 卡片顶行小字：「第 N 集 · 45 分钟 · 2024-01-01」。
  /// 能播放的卡片时长跟着剧照角上的播放图标显示，这一行就不带时长（`includesRuntime` 为 false）。
  func eyebrow(includesRuntime: Bool) -> String {
    [episodeLabel, includesRuntime ? runtimeText : nil, trimmedNonEmpty([airDate])]
      .compactMap { $0 }.joined(separator: " · ")
  }

  /// 时长：「45 分钟」；没有或为 0 时不显示。
  var runtimeText: String? {
    runtimeMinutes.flatMap { $0 > 0 ? "\($0) 分钟" : nil }
  }

  /// 时长与播出日期（读屏用，不分能不能播都读出来）
  var metadata: [String] {
    [runtimeText, trimmedNonEmpty([airDate])].compactMap { $0 }
  }

  var displayOverview: String? {
    trimmedNonEmpty([overview])
  }
}
