import SwiftUI

/// 详情页第二页的媒体卡片货架：标题 + 横向卡片，聚焦时预载候选，接近行尾加载下一页。
///
/// 「推荐」「豆瓣推荐」「类似」三行只有标题和数据源不同，焦点、图片加载窗口和预载防抖都走这一份，
/// 避免同一套逻辑抄三遍。行标题在第一行让位（`firstVisibleRow`）的规则也在这里统一处理。
struct DetailMediaShelf: View {
  @EnvironmentObject private var apiService: APIService
  @Environment(\.detailRowEntryID) private var entryID
  /// 行标题。
  let title: String
  /// 行标识，与 `MediaDetailView.firstVisibleRow` 比对，决定这一行是否显示自己那行标题。
  let rowID: String
  /// 行数据。
  @ObservedObject var paginator: Paginator<MediaInfo>
  /// 行尾状态由详情页统一给出：离场后是冻结值，不跟着取消分页闪掉。
  let tail: DetailShelfTail
  let onRetry: () -> Void
  let showContentPage: Bool
  let firstVisibleRow: String
  /// 图片地址规则变化时卡片要重载，取值见 `APIService.imageConfigurationIdentity`。
  let imageConfigurationIdentity: String
  let onTap: (MediaInfo) -> Void

  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator
  private var memoryOptimization = MemoryOptimizationSettings()
  /// 聚焦后延迟预载候选，避免快速扫过时浪费请求。
  @State private var preloadDebounce: Task<Void, Never>?
  /// 图片加载窗口的锚点：最近聚焦过的卡片。
  @State private var imageAnchorId: MediaInfo.ID?
  @FocusState private var focusedId: MediaInfo.ID?

  /// 第一行不重复画标题；翻到第二页后所有行都有标题。
  private var showsHeader: Bool {
    showContentPage || firstVisibleRow != rowID
  }

  /// 这一行是否已经有内容、应该渲染。行内部的 `if` 和详情页的插入动画键共用这一份判断，
  /// 避免以后货架加了「有错误也显示重试卡」之类的分支后，键和实际插入漂移。
  static func shows(_ paginator: Paginator<MediaInfo>) -> Bool {
    !paginator.items.isEmpty
  }

  var body: some View {
    if Self.shows(paginator) {
      VStack(alignment: .leading, spacing: 0) {
        if showsHeader {
          Text(title)
            .font(.callout)
            .bold()
            .foregroundStyle(.secondary)
            .focusLiftHeaderPart()
            .padding(.leading, 89)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }

        FocusedCardScrollView(inset: 81) {
          HStack(spacing: 40) {
            let items = paginator.items
            FocusShelfCards(
              items: items, anchorID: focusedId ?? imageAnchorId, width: MediaCard.defaultPosterSize.width
            ) { index, media in
              DetailCardView(
                item: media,
                showBadges: showsHeader,
                loadsImage: loadsImage(at: index, in: items),
                imageConfigurationIdentity: imageConfigurationIdentity,
                onTap: { onTap(media) }
              )
              .equatable()
              .focused($focusedId, equals: media.id)
              .mediaContextMenu(item: media)
            }
            switch tail {
            case .loading:
              RowLoadingTail(height: 384)
            case .retry:
              // 加载更多失败后给手动恢复入口；连续失败到上限、自动加载停止后，它是唯一的恢复入口。
              ShelfRetryTail(height: 384) {
                // 先把焦点交给最后一张卡：按下后按钮换成加载指示，焦点不能跟着掉出本区块。
                if let lastId = paginator.items.last?.id {
                  focusedId = lastId
                }
                onRetry()
              }
            case .none:
              EmptyView()
            }
          }
          .padding(.horizontal, 81)
          .padding(.top, 25)
          .padding(.bottom, 30)
          .onChange(of: focusedId) { _, newId in
            // 聚焦时触发预载（带 300ms 防抖，避免快速滚动时浪费请求）
            preloadDebounce?.cancel()
            if let newId, let item = paginator.items.first(where: { $0.id == newId }) {
              imageAnchorId = newId
              apiService.mediaPreloader.focusDidMove(
                to: newId,
                stackID: navigationCoordinator.id
              )
              preloadDebounce = Task {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled else { return }
                apiService.mediaPreloader.preloadFocusedCandidateIfNeeded(
                  for: item,
                  stackID: navigationCoordinator.id
                )
              }
            }
            guard let newId else { return }
            Task {
              await paginator.loadMore(newId)
            }
          }
        }
        .scrollClipDisabled()
        .focusSection()
      }
      .focusLiftRow(cardImageSize: MediaCard.defaultPosterSize)
      .onChange(of: entryID) { _, request in
        guard request != nil else { return }
        focusedId = DetailContentLayout.entryID(in: paginator.items, anchor: imageAnchorId)
      }
      // 页面被推出或移除时停止还在等待的预载。
      .onDisappear {
        preloadDebounce?.cancel()
      }
      // 条目晚到时这一整行才出现：淡入并让下面的行让位。
      .rowInsertion()
    }
  }

  private func loadsImage(at index: Int, in items: [MediaInfo]) -> Bool {
    let anchorIndex = imageAnchorId.flatMap { id in items.firstIndex(where: { $0.id == id }) }
    return ImageLoadWindow.containsHorizontalItem(
      at: index,
      itemCount: items.count,
      anchorIndex: anchorIndex,
      cardKind: .media,
      usesFocusWindow: memoryOptimization.isEnabled(using: apiService)
    )
  }
}
