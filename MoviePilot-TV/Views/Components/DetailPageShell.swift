import SwiftUI

extension EnvironmentValues {
  /// 「其他信息」每次按下只交给当时的首行，由该行选择已挂载的卡片。
  @Entry var detailRowEntryID: UUID? = nil
}

/// 头部的主要按钮：首焦点、播放后的焦点恢复只会落到它们上面。
enum DetailHeaderButton {
  case play, subscribe, search, otherInfo
}

/// 头部的辅助按钮。
///
/// 它们不进 `DetailHeaderButton`：TMDB 识别期与播放返回都不该把焦点写到这些按钮上。
/// 但判断「焦点是否还在头部按钮上」时必须算上它们，否则焦点停在这些按钮上时第二页会被误锁。
enum DetailHeaderAccessory {
  case playbackOptions, favorite, watchMark, trailer, discSearch, tmdb, douban, source, library, libraryDetail, retry
}

/// 请第二页的某一行接住焦点。每次按下都是新的请求。
struct DetailRowEntry {
  let row: String
  let id = UUID()
}

nonisolated struct MediaDetailEntryScrollTarget: ScrollTargetBehavior {
  let holdsHeroAtTop: Bool
  let rows: FocusRowTarget

  func updateTarget(_ target: inout ScrollTarget, context: TargetContext) {
    if holdsHeroAtTop, context.axes.contains(.vertical) {
      target.rect.origin.y = 0
    }
    // 焦点引擎比 SwiftUI 的页面状态更早知道本次换页方向。
    rows.updateTarget(&target, context: context)
  }
}

/// 纵向滚动只有一个目的地。行名保留到执行时，再根据最新布局决定对齐方式。
nonisolated enum DetailScrollDestination: Hashable {
  case hero
  case content
  case row(String)

  static let pageAnimation = Animation.easeInOut(duration: 0.5)

  /// 翻页和换行共用同一次滚动。首行连标题一起置顶，其余行按行框居中。
  @MainActor func move(
    _ scroll: FocusRowScroll, proxy: ScrollViewProxy, firstRow: String, reduceMotion: Bool
  ) {
    switch self {
    case .hero, .content:
      scroll.move(proxy, to: self, anchor: .top,
        reduceMotion: reduceMotion, animation: Self.pageAnimation)
    case .row(let name):
      let first = name == firstRow
      scroll.move(proxy, to: first ? Self.content : self,
        anchor: first ? .top : .center, reduceMotion: reduceMotion)
    }
  }
}

/// 第二页有哪些行，按显示顺序。
///
/// 分季行在加载、空态和海报之间切换时一直存在，但高度和首个可聚焦行可能变化；没有分季行的页面只给 `rows`。
nonisolated struct DetailContentLayout: Equatable {
  let rows: [String]
  var seasonHeight: CGFloat?
  var seasonUnavailable = false

  var firstVisibleRow: String {
    rows.first { $0 != "season" || !seasonUnavailable } ?? ""
  }

  /// 横排只挂载锚点附近的卡片。上次停留的卡片仍在时回到它，否则从第一张进入。
  static func entryID<Item: Identifiable>(in items: [Item], anchor: Item.ID?) -> Item.ID? {
    if let anchor, items.contains(where: { $0.id == anchor }) { return anchor }
    return items.first?.id
  }

  func realignment(from old: Self, focusedRow: String?) -> DetailScrollDestination? {
    guard let row = focusedRow, let before = old.rows.firstIndex(of: row), let after = rows.firstIndex(of: row)
    else { return nil }
    let above = rows[..<after]
    if old.rows[..<before] != above || (old.firstVisibleRow == row) != (firstVisibleRow == row) {
      return .row(row)
    }
    // 首行始终对齐页顶，分季占位本身的高度变化不会移动这个锚点。
    guard row != firstVisibleRow, above.contains("season"), let previous = old.seasonHeight, let seasonHeight,
      previous != seasonHeight else { return nil }
    return .row(row)
  }
}

/// 页面拼第二页各行时用的工具，由外壳给出。
struct DetailPageRows {
  let firstRow: String
  let showsContentPage: Bool
  fileprivate let entry: DetailRowEntry?
  fileprivate let focusedRow: FocusState<String?>.Binding
  fileprivate let scroll: FocusRowScroll

  /// 登记第二页的一行，`name` 与 `DetailContentLayout.rows` 里的一致。
  /// 交给 `content` 的是这一行要不要显示标题：首屏底部只露出首行的卡片，翻到第二页才显示它的标题；其余行一直有标题。
  /// 首行沿用第二页的页顶，其余行登记各自的居中位置。
  /// 定位点放在背景里，不占用行自身的 `id`（剧集行用 `id` 在换剧时重建）。
  func row<Row: View>(_ name: String, @ViewBuilder _ content: (_ showsHeader: Bool) -> Row) -> some View {
    content(showsContentPage || firstRow != name)
      .environment(\.detailRowEntryID, entry?.row == name ? entry?.id : nil)
      .focused(focusedRow, equals: name)
      .background {
        if name != firstRow {
          scroll.pageRowMarker(DetailScrollDestination.row(name))
        }
      }
  }
}

/// 详情页的公共外壳：整页背景、首屏与第二页之间的翻页、按行滚动、首焦点，以及播放结束后焦点回到「播放」。
///
/// 外壳不读影视资料，也不发请求。显示什么、哪些按钮能接焦点都由页面给，
/// 所以数据来源不同的详情页可以共用同一套焦点和滚动。
/// 焦点和「是否翻到第二页」由页面持有（页面的按钮和行也要读），外壳通过绑定读写。
///
/// 判断和取值的闭包在焦点回调、下一轮主线程或等转场结束后才执行，要按执行时的状态重新计算，不能提前算好传进来。
struct DetailPageShell<Hero: View, Rows: View>: View {
  @EnvironmentObject private var navigationCoordinator: ImageNavigationCoordinator
  @Environment(\.scenePhase) private var scenePhase
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  let routeID: UUID
  @ObservedObject var imageLifecycle: PageImageLifecycle
  let background: MediaDetailBackgroundRequest
  var presentationStyle = MediaDetailPresentationStyle.standard
  /// 会话可用。普通推入的页面在这之前整页不可操作。
  let allowsRequests: Bool
  /// 头部还在加载，播放结束时先不写焦点。
  let isHeaderLoading: Bool
  /// 页面尚未允许操作内容。媒体库剧集目录和演员独立到达，不必等头部播放目标。
  let isContentLoading: Bool
  /// 第二页顶部居中的片名。
  let title: String

  @Binding var showsContentPage: Bool
  let focusedButton: FocusState<DetailHeaderButton?>.Binding
  let focusedAccessory: FocusState<DetailHeaderAccessory?>.Binding
  let focusedRow: FocusState<String?>.Binding
  var rowEntry: DetailRowEntry?

  /// 首焦点落到哪个按钮。播放占位和播放选项能否接焦点由页面单独给出。
  let preferredButton: () -> DetailHeaderButton
  let showsPlayButton: Bool
  let hasPlaybackOptions: Bool
  /// 播放结束时「播放」是否还在，不在就把焦点交给系统。
  let canReturnToPlay: () -> Bool
  /// 第二页有哪些行。完整资料到达前给 nil，不挂载任何行。
  let contentLayout: () -> DetailContentLayout?
  /// 焦点回到首屏，包括本来就在首屏、关掉弹窗后重新拿到焦点。
  var onHeroFocus: () -> Void = {}
  /// 本页已接住焦点。目标交接期间由它撤掉跨子树存活的焦点宿主。
  var onFocusReady: () -> Void = {}

  /// 首屏内容，一般是 `DetailHero`。
  @ViewBuilder let hero: Hero
  /// 第二页的行，每行用 `DetailPageRows.row` 登记。可能后到的行自己加 `rowInsertion()`。
  @ViewBuilder let rows: (DetailPageRows) -> Rows

  @State private var rowScroll = FocusRowScroll()
  // 跟随当前导航条目的身份。返回同一条目时保留当前翻页行为。
  @State private var didReceiveInitialFocus = false
  @State private var hasAppeared = false
  /// 当前内容页已经没有落点，等页面重新可交互时交回头部。
  @State private var needsHeroReturn = false
  /// 播放结束后等着把焦点补写回「播放」（见 `playbackFocusReturn`）。
  @State private var playButtonRestore = PlaybackFocusRestore<DetailHeaderButton>()
  @FocusState private var isHeroFocused: Bool
  @FocusState private var isContentFocused: Bool

  private var isHeaderFocused: Bool {
    // 播放占位或选项撤销时，旧焦点值可能还在。先让首屏剩余按钮接住焦点。
    if focusedButton.wrappedValue == .play { return showsPlayButton }
    if focusedAccessory.wrappedValue == .playbackOptions { return hasPlaybackOptions }
    return focusedButton.wrappedValue != nil || focusedAccessory.wrappedValue != nil
  }

  /// 请求头部按钮获焦时绑定已有值，等首屏实际接住焦点后才开放第二页。
  /// 第一页显示、焦点又不在头部按钮上（例如停在顶部 Tab 栏）时，第二页的行要退出焦点树。
  ///
  /// 从 Tab 栏下移时，落点是按几何在正下方找最近的可聚焦项：第二页的行横贯整宽，任何 x 都有东西接；
  /// Hero 的按钮只占左侧一串。不挡住的话，Tab 停在这串按钮之外时下移会越过 Hero 直接落到第二页首行，
  /// 再被 `isContentFocused` 当成「要翻页」把整页翻走。挡住后下移只剩头部按钮可落。
  /// 不用 `isHeroFocused` 判：它挂在不可聚焦的容器上，焦点离开后是否回落没有源码保证。
  private var locksContentPage: Bool {
    isContentLoading || (!showsContentPage && (!didReceiveInitialFocus || !isHeaderFocused))
  }

  private var pageAnimation: Animation? { reduceMotion ? nil : DetailScrollDestination.pageAnimation }

  private var shouldClaimFocus: Bool {
    guard scenePhase == .active, !imageLifecycle.isRemoved, navigationCoordinator.isStackInteractive,
      navigationCoordinator.topEntryID == routeID else { return false }
    if needsHeroReturn { return allowsRequests }
    return presentationStyle == .direct ? !hasAppeared : allowsRequests && !didReceiveInitialFocus
  }

  // 行消失时系统可能先选中正上方的辅助按钮。只在这次交接中核对首选按钮，
  // 正常进入页面后，用户手动移到任何头部操作都算接住焦点。
  private var hasClaimedFocus: Bool {
    if needsHeroReturn {
      return isHeroFocused && focusedButton.wrappedValue == preferredButton()
    }
    return isHeroFocused || isContentFocused
  }

  var body: some View {
    ZStack {
      DetailPageBackground(
        imageLifecycle: imageLifecycle, request: background, showsContentPage: showsContentPage)

      ScrollViewReader { proxy in
        ScrollView {
          VStack(alignment: .leading, spacing: 0) {
            heroPage
              .background { rowScroll.pageMarker(DetailScrollDestination.hero) }
            contentPage(proxy: proxy)
          }
          .trackingFocusPages(rowScroll)
        }
        // 头部按钮之间横移时仍停在页顶，换页和换行由本轮焦点的目标决定。
        .scrollTargetBehavior(MediaDetailEntryScrollTarget(
          holdsHeroAtTop: needsHeroReturn || (presentationStyle == .standard && !didReceiveInitialFocus)
            || (!showsContentPage && !isContentFocused),
          rows: rowScroll.behavior
        ))
        .onScrollPhaseChange { _, phase in rowScroll.phaseChanged(phase) }
      }
    }
    .disabled(!allowsRequests && presentationStyle == .standard)
    .environment(\.pageImageLifecycle, imageLifecycle)
    .ignoresSafeArea()
    .onDisappear { rowScroll.reset() }
    .onChange(of: isHeaderLoading) { _, loading in
      guard !loading else { return }
      // 揭示后通知 VoiceOver 内容已更新；standard 模式初始焦点兜底补到首个可用按钮。
      // direct 模式的首个焦点由下方 `InitialFocusAction` 等转场结束再写，这里不写，避免写入被丢弃或触发滚动。
      UIAccessibility.post(notification: .announcement, argument: "详情已加载")
      if presentationStyle == .standard, !didReceiveInitialFocus, !isHeaderFocused, !isContentFocused {
        focusedButton.wrappedValue = preferredButton()
      }
    }
    .task(id: allowsRequests) {
      guard allowsRequests, !imageLifecycle.isRemoved, presentationStyle == .standard, !hasAppeared,
        !didReceiveInitialFocus, navigationCoordinator.topEntryID == routeID
      else { return }
      hasAppeared = true
      focusedButton.wrappedValue = preferredButton()
    }
    .onChange(of: focusedButton.wrappedValue) { _, value in
      if value != nil { onFocusReady() }
    }
    .onChange(of: focusedAccessory.wrappedValue) { _, value in
      if value != nil { onFocusReady() }
    }
    .onChange(of: isContentFocused) { _, focused in
      if focused { onFocusReady() }
    }
    // 播放结束或取消后回到头部「播放」，详情页已不在栈顶就不写焦点。
    .playbackFocusReturn(
      $playButtonRestore, focused: focusedButton.wrappedValue, focus: focusedButton, isEnabled: allowsRequests,
      canRestore: { _ in
        navigationCoordinator.topEntryID == routeID && !isHeaderLoading && canReturnToPlay()
      },
      match: { $0 == .detailHeader(routeID: routeID) ? .play : nil }
    )
    // 首选按钮接住焦点就结束交接，不能等下一帧再确认，否则会覆盖用户紧接着的横移。
    .onChange(of: needsHeroReturn && hasClaimedFocus) { _, returned in
      if returned { needsHeroReturn = false }
    }
    // 普通推入时先请求一次，转场中没接住才补写。直达时只在转场完成后交接。
    .background(InitialFocusAction(
      isEnabled: shouldClaimFocus,
      contentFocusMatches: hasClaimedFocus,
      onContentFocus: {
        hasAppeared = true
        didReceiveInitialFocus = true
        needsHeroReturn = false
      },
      onAttemptsExhausted: { needsHeroReturn = false },
      action: {
        guard !isContentFocused, needsHeroReturn || focusedAccessory.wrappedValue == nil else { return }
        focusedButton.wrappedValue = preferredButton()
      }
    ))
  }

  private var heroPage: some View {
    ZStack(alignment: .bottom) {
      hero
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .focused($isHeroFocused)
    }
    .focusSection()
    .padding(.horizontal, 81)
    // 第一页底部露出第二页首行。
    .frame(height: UIScreen.main.bounds.height * 0.94)
  }

  private func contentPage(proxy: ScrollViewProxy) -> some View {
    let layout = contentLayout() ?? DetailContentLayout(rows: [])
    return VStack(alignment: .leading, spacing: 30) {
      if showsContentPage {
        Text(title)
          .font(.title2.bold())
          .frame(maxWidth: .infinity, alignment: .center)
          .padding(.bottom, 10)
          .transition(.opacity)
      }

      // 至少已有一行时再挂载行容器：第一行到达（例如冷加载电影的演员行）直接显示，
      // 避免第一页底部露出的那一截先空等前 40%；已有行后再晚到新行才触发让位和延迟淡入。
      if !layout.rows.isEmpty {
        VStack(alignment: .leading, spacing: 30) {
          rows(DetailPageRows(
            firstRow: layout.firstVisibleRow, showsContentPage: showsContentPage,
            entry: rowEntry, focusedRow: focusedRow, scroll: rowScroll))
        }
        .disabled(locksContentPage)
        .accessibilityHidden(locksContentPage)
        // 后到的行（豆瓣评论、演员、推荐等）插进来时让下面的行平滑让位。
        // 挂在行容器上：插入和让位在同一个子树里，也和外层 0.5s 翻页动画分层。
        .rowInsertionAnimation(RowInsertionKey(rows: Set(layout.rows)))
      }
    }
    // tvOS 会把聚焦控件保持在离滚动区顶部约 180pt 以外。60pt 时首行可聚焦标题（胶囊、
    // 分季的剧集组按钮）离顶部不到 180pt，焦点从卡片移上去会再滚几 pt；实测 72pt 起不再滚。
    .padding(.top, showsContentPage ? 72 : 0)
    .padding(.bottom, 80)
    // 第二页至少一屏高，保证能滚到第二页顶部；内容更长时末尾就是滚动区末尾，不再多留空白。
    .frame(minHeight: UIScreen.main.bounds.height, alignment: .top)
    .background { rowScroll.pageMarker(DetailScrollDestination.content) }
    .focused($isContentFocused)
    .animation(pageAnimation, value: showsContentPage)
    .onChange(of: layout) { old, new in
      guard showsContentPage, isContentFocused,
        let target = new.realignment(from: old, focusedRow: focusedRow.wrappedValue)
      else { return }
      // 上方插入新行时，翻页的系统滚动可能还在减速，等停稳后按最新行框定位。
      scheduleScroll(target, proxy: proxy, waitForIdle: true)
    }
    // 监听挂在常驻的页容器上。最后一行撤掉时，行容器和它的焦点可能都已经消失。
    .onChange(of: showsContentPage && layout.firstVisibleRow.isEmpty) { _, empty in
      // 回到首屏后仍需确认首选按钮。仍在第二页且有行补回时才取消这次返顶。
      if empty {
        rowScroll.cancel()
        needsHeroReturn = true
      } else if showsContentPage {
        needsHeroReturn = false
      }
    }
    .onChange(of: isHeroFocused) { _, focused in
      guard focused else { return }
      didReceiveInitialFocus = true
      onHeroFocus()
      imageLifecycle.setDetailBackdropVisible(true)
      withAnimation(pageAnimation) {
        showsContentPage = false
      }
      scheduleScroll(.hero, proxy: proxy, waitForIdle: needsHeroReturn)
    }
    .onChange(of: isContentFocused) { _, focused in
      if focused, !layout.firstVisibleRow.isEmpty { needsHeroReturn = false }
      guard focused, !showsContentPage else { return }
      didReceiveInitialFocus = true
      withAnimation(pageAnimation) {
        showsContentPage = true
      }
      scheduleScroll(.content, proxy: proxy)
    }
    // 只处理焦点在第二页内换行。焦点从页外进来（Hero 下移、返回、关掉弹窗、回到 App）时不滚：
    // 翻页有自己的滚动；其余几种焦点回到原来的位置，页面也该留在原处，不在转场中途另起滚动。
    .onChange(of: focusedRow.wrappedValue) { oldRow, row in
      guard showsContentPage, oldRow != nil, let row else { return }
      scheduleScroll(.row(row), proxy: proxy)
    }
  }

  /// 标题插入和分类条的焦点转交会触发系统滚动。等本轮提交后只执行最后一次定位。
  private func scheduleScroll(
    _ destination: DetailScrollDestination, proxy: ScrollViewProxy, waitForIdle: Bool = false
  ) {
    rowScroll.schedulePageMove(waitForIdle: waitForIdle) {
      guard !imageLifecycle.isRemoved, scenePhase == .active else { return }
      let firstRow = contentLayout()?.firstVisibleRow ?? ""
      var target = destination
      switch destination {
      case .hero:
        guard !showsContentPage, isHeroFocused else { return }
      case .content:
        guard showsContentPage, isContentFocused else { return }
        if let row = focusedRow.wrappedValue, row != firstRow {
          target = .row(row)
        }
      case .row(let row):
        guard showsContentPage, isContentFocused, focusedRow.wrappedValue == row else { return }
      }
      target.move(rowScroll, proxy: proxy, firstRow: firstRow, reduceMotion: reduceMotion)
    }
  }
}
