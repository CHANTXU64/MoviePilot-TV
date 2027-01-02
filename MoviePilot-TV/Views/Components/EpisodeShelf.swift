import SwiftUI

/// 剧集行和展开网格里能接住焦点的内容：单集卡片，或还没有单集时的状态卡。
enum EpisodeRowFocus: Hashable {
  case status
  case episode(MoviePilotEpisode.ID)
}

/// 集行行头的焦点入口规则。
enum EpisodeShelfHeader {
  /// 行头左边画不画选季按钮：没有季号或只有一季时只有文字标题。
  static func showsSeasonControls(seasonNumber: Int?, seasonCount: Int) -> Bool {
    seasonNumber != nil && seasonCount > 1
  }

  /// Hero 下移时，预露的单季集行直接进入续播集或上次浏览的集，不按头部按钮的横坐标猜集号。
  /// 其余行只有行头右侧有控件、左侧没有选季按钮时才需要跳过行头。
  static func prefersEpisode(
    showsHeader: Bool, seasonNumber: Int?, seasonCount: Int, hasHeaderControls: Bool
  ) -> Bool {
    if !showsHeader { return seasonCount == 1 }
    return hasHeaderControls && !showsSeasonControls(seasonNumber: seasonNumber, seasonCount: seasonCount)
  }

  /// 进度只决定初始位置。操作行头期间忽略新提示，浏览单集、选季或翻页后保留用户的位置。
  static func adoptsRowHint(
    _ hint: EpisodeRowHint?, applied: EpisodeRowHint?,
    focusesCard: Bool, focusesSeason: Bool, focusesHeaderControl: Bool, hasSelectedSeason: Bool
  ) -> Bool {
    hint != applied && !focusesCard && !focusesSeason && !focusesHeaderControl && !hasSelectedSeason
  }

  struct RowID: Hashable {
    let groupID: String?
    let firstEpisodeID: MoviePilotEpisode.ID?
  }

  struct Anchor: Equatable {
    let rowID: RowID
    let episodeID: MoviePilotEpisode.ID
  }

  /// 先用当前横排的锚点，再用观看提示。目标不在本页就停在第一集。
  static func entryTarget(
    rowID: RowID, anchor: Anchor?, hintedID: MoviePilotEpisode.ID?, page: ArraySlice<MoviePilotEpisode>
  ) -> MoviePilotEpisode.ID? {
    let currentAnchor = anchor?.rowID == rowID ? anchor?.episodeID : nil
    let preferredID = currentAnchor ?? hintedID
    if let preferredID, page.contains(where: { $0.id == preferredID }) { return preferredID }
    return page.first?.id
  }
}

/// 选季按钮的一项。
struct EpisodeSeasonOption: Identifiable {
  let id: Int
  let title: String
  /// 展示和分组用服务器季号。选择用 id，以便区分同号的季。
  let number: Int?
  var choice: PickerOption<Int> { PickerOption(title: title, value: id) }
}

/// 剧集行的内容：当前页的单集，或加载中、失败、为空的状态。
enum EpisodeShelfContent {
  case episodes(ArraySlice<MoviePilotEpisode>)
  case status(ShelfStatusCard.Status, retry: (() -> Void)?)

  var episodes: ArraySlice<MoviePilotEpisode> {
    if case .episodes(let page) = self { page } else { [] }
  }
}

/// 详情页的剧集行：行头选季和其他控件，下面是横排的单集卡片。
///
/// 只负责排布、焦点入口和浏览位置。有哪些季、哪些集，能不能播、按下做什么，都由页面给。
struct EpisodeShelf<Controls: View, Card: View>: View {
  @Environment(\.detailRowEntryID) private var entryID

  let seasons: [EpisodeSeasonOption]
  let season: Int?
  let content: EpisodeShelfContent
  /// 剧集组变了就换一条横排，不沿用上一组的浏览位置。没有剧集组的页面给 nil。
  var groupID: String? = nil
  /// 开始浏览前停在哪一集，例如接着看的那一集。
  var hintedEpisodeID: MoviePilotEpisode.ID? = nil
  /// 行头最多排几颗选季胶囊，见 `SeasonChipLimit`。
  var seasonChipLimit = SeasonChipLimit.standard
  /// 首屏底部只露出卡片，翻到第二页才显示行头。
  let showsHeader: Bool
  /// 行头右侧有没有能接焦点的控件，条件要和 `controls` 实际画出来的一致。
  let hasControls: Bool
  let focus: FocusState<EpisodeRowFocus?>.Binding
  let focusedSeason: FocusState<Int?>.Binding
  let onSelectSeason: (Int) -> Void
  /// 只上报实际获焦的单集，自动定位到续播集不算用户浏览。
  let onBrowse: (MoviePilotEpisode) -> Void
  /// 展开时沿用本行的焦点入口，传递它在整季中的位置。
  @ViewBuilder let controls: (_ episodeOffset: Int?) -> Controls
  @ViewBuilder let card: (MoviePilotEpisode, Bool) -> Card

  /// 横排上报的浏览位置，绑定到对应的剧集组和页首集。
  @State private var rowAnchor: EpisodeShelfHeader.Anchor?

  private var rowID: EpisodeShelfHeader.RowID {
    EpisodeShelfHeader.RowID(groupID: groupID, firstEpisodeID: content.episodes.first?.id)
  }

  /// 从行外进来时停在哪一集；没有单集时为 nil。
  private var entryEpisodeID: MoviePilotEpisode.ID? {
    EpisodeShelfHeader.entryTarget(
      rowID: rowID, anchor: rowAnchor, hintedID: hintedEpisodeID, page: content.episodes)
  }

  private var defaultFocus: EpisodeRowFocus? {
    guard EpisodeShelfHeader.prefersEpisode(
      showsHeader: showsHeader, seasonNumber: season, seasonCount: seasons.count, hasHeaderControls: hasControls)
    else { return nil }
    return entryEpisodeID.map { .episode($0) }
  }

  var body: some View {
    VStack(alignment: .leading, spacing: 0) {
      if showsHeader {
        header
          .transition(.opacity.combined(with: .move(edge: .bottom)))
      }
      row
        // 同演员行：翻页时行头从卡片位置往上滑入，卡片盖在它上面，不被胶囊挡住。
        .zIndex(2)
    }
    .focusLiftRow(cardImageSize: EpisodeCardLayout.stillSize)
    // 让系统在进入本行时直接选择卡片。落地后再改焦点会触发第二次滚动，盖掉整行定位。
    .defaultFocus(focus, defaultFocus, priority: .userInitiated)
    .onChange(of: entryID) { _, request in
      guard request != nil else { return }
      focus.wrappedValue = entryEpisodeID.map { .episode($0) } ?? .status
    }
    // 集列表晚到时，状态卡也交给同一个入口。续播集可能在第二页，第一页的首集并未挂载。
    .onChange(of: content.episodes.first?.id) { _, firstID in
      guard let firstID, focus.wrappedValue == .status else { return }
      focus.wrappedValue = .episode(entryEpisodeID ?? firstID)
    }
    .onChange(of: groupID) { _, id in
      if let rowAnchor, rowAnchor.rowID.groupID != id { self.rowAnchor = nil }
    }
  }

  private var header: some View {
    HStack(spacing: 20) {
      if let season, EpisodeShelfHeader.showsSeasonControls(seasonNumber: season, seasonCount: seasons.count) {
        EpisodeSeasonPicker(
          options: seasons, selection: season, limit: seasonChipLimit, showsMenuTitle: true,
          focused: focusedSeason, onSelect: onSelectSeason)
          // 先排选季，剩下的再给右边：不然右边按钮多时只分到一半宽度，文字会被截短。
          .layoutPriority(1)
      } else {
        // 只有独立标题才上移；菜单变体里「剧集」紧贴选季按钮，一起留在原位才不会错位。
        EpisodeShelfTitle(text: seasons.first?.title ?? "剧集")
          .focusLiftHeaderPart()
      }
      Spacer(minLength: 0)
      let entry = entryEpisodeID
      HStack(spacing: 20) { controls(content.episodes.firstIndex { $0.id == entry }) }
    }
    .font(.callout)
    .padding(.horizontal, 81)
    .focusSection()
  }

  @ViewBuilder
  private var row: some View {
    switch content {
    case .episodes(let page):
      let rowID = rowID
      let focusedID: MoviePilotEpisode.ID? = if case .episode(let id) = focus.wrappedValue { id } else { nil }
      EpisodeShelfRow(
        episodes: page, focusedEpisodeID: focusedID, scrollTargetID: hintedEpisodeID,
        onAnchorChange: { episodeID in
          if let episodeID {
            rowAnchor = EpisodeShelfHeader.Anchor(rowID: rowID, episodeID: episodeID)
          } else if rowAnchor?.rowID == rowID {
            rowAnchor = nil
          }
        },
        card: card
      )
      .id(rowID)
      .onChange(of: focusedID, initial: true) { _, id in
        guard let id, let episode = page.first(where: { $0.id == id }) else { return }
        onBrowse(episode)
      }
    case .status(let status, let retry):
      EpisodeShelfStatusRow(status: status, focus: focus, stillSize: EpisodeCardLayout.stillSize, retry: retry)
        .padding(.horizontal, 81)
        .padding(.top, 25)
        .padding(.bottom, 30)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}

/// 选季最多排几颗胶囊（含特别篇），多了改用下拉菜单。
///
/// 按右边的按钮都出现时也放得下来定，不看当时空多少：集数范围等按钮要等这一季读完才出现，
/// 看空位的话，切季时选季会在胶囊和菜单之间来回变。
enum SeasonChipLimit: Int {
  /// 右边只有集数范围和展开。
  case standard = 7
  /// 展开网格：右边有剧集组和标为已看。
  case grid = 5
  /// 详情页没有分季行时，剧集组、标为已看、集数范围和展开都在右边。
  case crowdedShelf = 4

  /// 季名长的也算多。「第 1 季」是 5 个字。
  func allows(_ titles: [String]) -> Bool {
    titles.count <= rawValue && titles.reduce(0) { $0 + $1.count } <= max(24, rawValue * 5)
  }
}

/// 选季：季少时是一排胶囊，季多或季名放不下时改用下拉菜单。剧集行和展开网格共用。
struct EpisodeSeasonPicker: View {
  let options: [EpisodeSeasonOption]
  let selection: Int
  let limit: SeasonChipLimit
  /// 菜单左边要不要写「剧集」。已有页面标题时不写。
  let showsMenuTitle: Bool
  let focused: FocusState<Int?>.Binding
  let onSelect: (Int) -> Void

  var body: some View {
    if limit.allows(options.map(\.title)) {
      // 同一行的季按钮与剧集组都直接参与横向焦点；季名放不下时改用菜单。
      ViewThatFits(in: .horizontal) {
        HStack(spacing: 20) {
          ForEach(options) { option in
            ShelfChip(
              title: option.title, isSelected: selection == option.id,
              isFocused: focused.wrappedValue == option.id
            ) {
              onSelect(option.id)
            }
            .focused(focused, equals: option.id)
          }
        }
        .fixedSize(horizontal: true, vertical: false)
        menu
      }
    } else {
      menu
    }
  }

  private var menu: some View {
    let choices = options.map(\.choice)
    return HStack(spacing: 20) {
      if showsMenuTitle { EpisodeShelfTitle(text: "剧集") }
      ShelfMenuPicker(
        title: "季",
        selection: Binding(get: { selection }, set: onSelect),
        options: choices,
        groups: MediaDetailEpisodeSeasons.menuGroups(options)
      )
    }
  }
}

private struct EpisodeShelfTitle: View {
  let text: String

  var body: some View {
    Text(text)
      .bold()
      .foregroundStyle(.secondary)
      .lineLimit(1)
      // 与胶囊、菜单按钮里的文字对齐。
      .padding(.leading, 8)
  }
}

/// 一季分成几页时选看哪一段，例如「1–20 集」。
struct EpisodePageRangePicker: View {
  let episodes: [MoviePilotEpisode]
  let pages: [Range<Int>]
  /// 当前页第一集的位置。
  let offset: Int
  let onSelect: (Int) -> Void

  var body: some View {
    ShelfMenuPicker(
      title: "集数范围",
      selection: Binding(get: { offset }, set: onSelect),
      options: pages.map { range in
        PickerOption(
          title: DetailPageRanges.title(for: range, numbers: episodes[range].map(\.episodeNumber), unit: "集"),
          value: range.lowerBound
        )
      }
    )
    .fixedSize(horizontal: true, vertical: false)
  }
}

struct EpisodeShelfRow<Card: View>: View {
  @EnvironmentObject private var apiService: APIService
  let episodes: ArraySlice<MoviePilotEpisode>
  let focusedEpisodeID: MoviePilotEpisode.ID?
  /// 行容器决定的初始续播位置。只滚动，不移动焦点。
  /// 图片按它为中心加载，前面的集先不下载。
  var scrollTargetID: MoviePilotEpisode.ID? = nil
  /// 本行当前看着的那一集变了：用户聚焦的单集，或开始浏览前由续播提示指定的单集。
  /// 它也是卡片窗口的中心，行容器据此决定跳过行头后停在哪一集，不会写一个没渲染的卡。
  var onAnchorChange: ((MoviePilotEpisode.ID?) -> Void)? = nil
  @ViewBuilder let card: (MoviePilotEpisode, Bool) -> Card
  private var memoryOptimization = MemoryOptimizationSettings()
  /// 跟着本横排的身份走：换页、换剧集组时横排重建、滚回开头，锚点随之清空，不沿用上一次浏览的位置。
  @State private var imageAnchorID: MoviePilotEpisode.ID?

  var body: some View {
    let anchorID = focusedEpisodeID ?? imageAnchorID ?? scrollTargetID
    let anchorIndex = episodes.firstIndex { $0.id == anchorID }
      .map { $0 - episodes.startIndex }
    ScrollViewReader { proxy in
    FocusedCardScrollView(inset: 81) {
      HStack(alignment: .top, spacing: EpisodeCardLayout.spacing) {
        FocusShelfCards(
          items: episodes, anchorID: anchorID, width: EpisodeCardLayout.stillSize.width,
          spacing: EpisodeCardLayout.spacing
        ) { offset, episode in
          card(episode, ImageLoadWindow.containsHorizontalItem(
            at: offset, itemCount: episodes.count, anchorIndex: anchorIndex, cardKind: .episode,
            usesFocusWindow: memoryOptimization.isEnabled(using: apiService)
          ))
        }
      }
      .padding(.horizontal, 81)
      .padding(.top, 25)
      .padding(.bottom, 30)
    }
    .environment(\.cardImageRetention, .episodeShelf)
    .scrollClipDisabled()
    .focusSection()
    .onChange(of: focusedEpisodeID, initial: true) { _, id in
      if let id { imageAnchorID = id }
    }
    // 在锚点对应的卡片已经挂载后定位。用户已开始选集时，续播提示不能拉走横排。
    .onChange(of: imageAnchorID, initial: true) { _, id in
      onAnchorChange?(id)
      guard let id, id == scrollTargetID, focusedEpisodeID == nil else { return }
      proxy.scrollTo(id, anchor: EpisodeCardLayout.leadingScrollAnchor(cardWidth: EpisodeCardLayout.stillSize.width))
    }
    .onChange(of: scrollTargetID, initial: true) { _, id in
      guard let id, focusedEpisodeID == nil, episodes.contains(where: { $0.id == id }) else { return }
      imageAnchorID = id
    }
    }
  }
}

/// 行里还没有单集可显示时：剧照大小、可聚焦的状态卡，能重试时按钮在它右侧。
/// 加载中、失败、为空是同一张卡，状态变化时焦点留在原地。下面按卡片文字预留同样高度，内容到了行高不跳。
struct EpisodeShelfStatusRow: View {
  let status: ShelfStatusCard.Status
  let focus: FocusState<EpisodeRowFocus?>.Binding
  let stillSize: CGSize
  let retry: (() -> Void)?

  var body: some View {
    VStack(alignment: .leading, spacing: EpisodeCardLayout.textGap) {
      HStack(spacing: EpisodeCardLayout.spacing) {
        ShelfStatusCard(
          status: status, size: stillSize,
          focusStyle: .focusable(isFocused: focus.wrappedValue == .status)
        )
          .focused(focus, equals: .status)
        if let retry {
          Button("重试", systemImage: AppSymbol.retry) {
            // 先把焦点交给状态卡：按下后重试按钮随即消失，焦点不能跟着掉出本行。
            focus.wrappedValue = .status
            retry()
          }
        }
      }
      EpisodeCardText(episode: nil, stillSize: stillSize)
        .frame(width: stillSize.width)
        .hidden()
        .accessibilityHidden(true)
    }
    .focusSection()
  }
}
