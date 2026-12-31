import SwiftUI

/// 详情页「演员 / 职员」合并行当前展示的分类。
enum MediaDetailCreditKind: String, CaseIterable, Identifiable {
  case cast
  case crew

  var id: String { rawValue }

  var title: String {
    switch self {
    case .cast: return "演员"
    case .crew: return "职员"
    }
  }

  /// 有内容的分类，按「演员、职员」的顺序。
  static func available(hasCast: Bool, hasCrew: Bool) -> [MediaDetailCreditKind] {
    allCases.filter { $0 == .cast ? hasCast : hasCrew }
  }

  /// 实际展示的分类；返回 nil 时整行不渲染。
  ///
  /// 所选分类有内容就展示它。默认的演员没有内容时，要等演员首轮加载结束（确认为空或失败）
  /// 才退到职员：职员随详情同步到达、演员要等网络，不等的话几乎每次进页都会先渲染职员行、
  /// 白白请求一批职员头像，演员一到又换回来。
  static func resolved(
    selected: MediaDetailCreditKind,
    hasCast: Bool,
    hasCrew: Bool,
    isCastSettled: Bool
  ) -> MediaDetailCreditKind? {
    switch selected {
    case .cast:
      if hasCast { return .cast }
      return isCastSettled && hasCrew ? .crew : nil
    case .crew:
      if hasCrew { return .crew }
      return hasCast ? .cast : nil
    }
  }
}

/// 「演员 / 职员」合并成一行，顶部胶囊切换；只有一类有内容时直接显示标题。
///
/// 只渲染选中的那一类：另一类的卡片不在视图树里，不会加载头像，切走时已加载的图片随卡片一起释放。
/// 切换后行回到开头，图片窗口的锚点同步清空，否则窗口仍停在上次浏览的位置，开头几张卡片拿不到图。
struct DetailCreditsRow: View {
  @EnvironmentObject private var apiService: APIService
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator
  @Environment(\.detailRowEntryID) private var entryID

  let cast: [Person]
  let crew: [Person]
  /// 实际展示的分类（见 `MediaDetailCreditKind.resolved`）；nil 时整行不渲染。
  let kind: MediaDetailCreditKind?
  /// 选中的分类。由页面持有：页面要用它判断这一行显不显示。
  @Binding var selection: MediaDetailCreditKind
  let castTail: DetailShelfTail
  let showsHeader: Bool
  /// 焦点到了某位演员，接近末尾时加载下一页。
  let loadMoreCast: (Person.ID) async -> Void
  let onRetryCast: () -> Void
  let onOpen: (Person) -> Void
  var serverPortrait: ((Person) -> URL?)? = nil

  private var memoryOptimization = MemoryOptimizationSettings()
  @State private var crewAnchorID: Person.ID?
  @State private var castAnchorID: Person.ID?
  @FocusState private var focusedCrewID: Person.ID?
  @FocusState private var focusedCastID: Person.ID?

  private static let rowStartID = "credits-row-start"

  var body: some View {
    if let kind {
      VStack(alignment: .leading, spacing: 0) {
        if showsHeader {
          header(kind)
            .transition(.opacity.combined(with: .move(edge: .bottom)))
        }

        ScrollViewReader { proxy in
          FocusedCardScrollView(inset: 81) {
            HStack(spacing: 40) {
              switch kind {
              case .cast:
                castCards
              case .crew:
                crewCards
              }
            }
            .padding(.horizontal, 81)
            // 锚点包含左右内边距：滚回开头时保留 81pt 左边距，不让第一张卡贴着屏幕左边。
            .id(Self.rowStartID)
            .padding(.top, 25)
            .padding(.bottom, 30)
            .onChange(of: focusedCastID) { _, newId in
              guard let newId else { return }
              castAnchorID = newId
              apiService.mediaPreloader.focusDidMove(to: "person:\(newId)", stackID: navigationCoordinator.id)
              Task {
                await loadMoreCast(newId)
              }
            }
            .onChange(of: focusedCrewID) { _, newId in
              guard let newId else { return }
              crewAnchorID = newId
              apiService.mediaPreloader.focusDidMove(to: "person:\(newId)", stackID: navigationCoordinator.id)
            }
          }
          .scrollClipDisabled()
          .focusSection()
          .onChange(of: kind) { _, _ in
            resetAnchors()
            proxy.scrollTo(Self.rowStartID, anchor: .leading)
          }
          // 退到职员后记住这个选择（含首次出现就是职员的情况）。
          .onChange(of: kind, initial: true) { _, newKind in
            if newKind == .crew, selection != .crew { selection = .crew }
          }
        }
        // 胶囊自带 zIndex(1)。翻到第二页时它从卡片位置往上滑入，卡片行必须盖在它上面，
        // 否则实心胶囊会在滑动途中挡住头像；纯文字标题本来就画在卡片下面，效果与之一致。
        .zIndex(2)
      }
      .focusLiftRow(cardImageSize: PersonCard.imageSize)
      .onChange(of: entryID) { _, request in
        guard request != nil else { return }
        switch kind {
        case .cast: focusedCastID = DetailContentLayout.entryID(in: cast, anchor: castAnchorID)
        case .crew: focusedCrewID = DetailContentLayout.entryID(in: crew, anchor: crewAnchorID)
        }
      }
      // 出现/移除走统一的行过渡（插入延迟淡入、移除快速淡出并立即退出焦点）；
      // 切换演员/职员或分页补位不改变行的顺序，不会重播动画。
      .rowInsertion()
    }
  }

  @ViewBuilder
  private func header(_ kind: MediaDetailCreditKind) -> some View {
    let kinds = MediaDetailCreditKind.available(hasCast: !cast.isEmpty, hasCrew: !crew.isEmpty)
    if kinds.count > 1 {
      ShelfPicker(
        items: kinds,
        selection: Binding(
          get: { kind },
          set: { if let option = $0 { select(option) } }
        ),
        title: \.title
      )
      .font(.callout)
      .padding(.leading, 81)
      // 切换胶囊不上移，聚焦的人物卡长高后靠这段留白隔开。
      .padding(
        .bottom,
        PosterCardFocus.extraTopClearance(forImageSize: PersonCard.imageSize, existingInset: 25)
      )
    } else {
      Text(kind.title)
        .font(.callout)
        .bold()
        .foregroundStyle(.secondary)
        .focusLiftHeaderPart()
        .padding(.leading, 89)
    }
  }

  @ViewBuilder
  private var castCards: some View {
    FocusShelfCards(
      items: cast, anchorID: focusedCastID ?? castAnchorID, width: PersonCard.imageSize.width
    ) { index, person in
      card(person, loadsImage: loadsImage(at: index, in: cast, anchorID: castAnchorID))
        .focused($focusedCastID, equals: person.id)
        .modifier(PersonCardMenu(onOpen: { onOpen(person) }))
    }
    switch castTail {
    case .loading:
      RowLoadingTail(height: 315)
    case .retry:
      // 加载更多失败后给手动恢复入口；连续失败到上限、自动加载停止后，它是唯一的恢复入口。
      ShelfRetryTail(height: 315) {
        // 先把焦点交给最后一张卡：按下后按钮换成加载指示，焦点不能跟着掉出本区块。
        if let lastId = cast.last?.id {
          focusedCastID = lastId
        }
        onRetryCast()
      }
    case .none:
      EmptyView()
    }
  }

  private var crewCards: some View {
    FocusShelfCards(
      items: crew, anchorID: focusedCrewID ?? crewAnchorID, width: PersonCard.imageSize.width
    ) { index, person in
      card(
        person, staffImageURL: person.imageURLs(using: apiService).profile,
        loadsImage: loadsImage(at: index, in: crew, anchorID: crewAnchorID)
      )
      .focused($focusedCrewID, equals: person.id)
      .modifier(PersonCardMenu(onOpen: { onOpen(person) }))
    }
  }

  private func card(_ person: Person, staffImageURL: URL? = nil, loadsImage: Bool) -> some View {
    PersonCard(person: person, staffImageUrl: serverPortrait?(person) ?? staffImageURL, loadsImage: loadsImage) {
      onOpen(person)
    }
  }

  private func loadsImage(at index: Int, in people: [Person], anchorID: Person.ID?) -> Bool {
    let anchorIndex = anchorID.flatMap { id in people.firstIndex(where: { $0.id == id }) }
    return ImageLoadWindow.containsHorizontalItem(
      at: index, itemCount: people.count, anchorIndex: anchorIndex, cardKind: .person,
      usesFocusWindow: memoryOptimization.isEnabled(using: apiService))
  }

  private func select(_ option: MediaDetailCreditKind) {
    guard option != kind else { return }
    // 同一次更新里先清锚点：新一行首次求值时就按开头计算图片窗口。
    resetAnchors()
    selection = option
  }

  private func resetAnchors() {
    castAnchorID = nil
    crewAnchorID = nil
  }
}

private struct PersonCardMenu: ViewModifier {
  let onOpen: () -> Void

  func body(content: Content) -> some View {
    content
      .compositingGroup()
      .contextMenu {
        Button(action: onOpen) {
          Label("详情", systemImage: AppSymbol.details)
        }
      }
  }
}
