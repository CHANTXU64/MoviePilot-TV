// 改自 Sodalite：Sodalite/Features/LiveTV/Guide/GuideGridViewController.swift
// https://github.com/superuser404notfound/Sodalite
// Copyright (C) 2026 Vincent Herbst
// 按 GPL-3.0（附应用商店例外）提供，原文见仓库根目录的 LICENSE。
//
// 修改（CHANTXU64，2026-12）：
// - 左侧加了一列分类；节目和频道长按弹出系统菜单，不再直接收藏。
// - 去掉类型筛选、触屏的处理和诊断日志；录制标记改为从 `LiveTVRecordings` 读取。
// - 搜索单独一页，从页面上方进入，不在节目单上筛选。

import Observation
import SwiftUI
import UIKit

/// 节目单：上面是时间尺，左边是分类和频道，右边是节目格子。
/// 网格决定滚动位置，频道列的上下和时间尺的左右跟着它走，不经过 SwiftUI。几个视图并排、互不重叠，
/// 节目不会滚到频道列下面，焦点也不会落到被盖住的格子上。
final class LiveGuideViewController: UIViewController, UICollectionViewDataSource, UICollectionViewDelegate,
  LiveGuideLayoutDataSource
{
  nonisolated deinit {}

  struct Row: Equatable {
    let channel: LiveTVChannel
    let cells: [LiveGuideCell]
    let spans: [LiveGuideSpan]
  }

  struct Actions {
    var play: (LiveTVChannel) -> Void
    var showDetails: (LiveTVChannel, LiveTVProgram?) -> Void
    var showReplay: (LiveTVChannel) -> Void
    /// 停止正在录的、取消整部剧要先确认。
    var confirmStop: (LiveTVRecordingStop) -> Void
  }

  let model: LiveGuideModel
  let actions: Actions

  /// 页面没显示时停掉每分钟的刷新；重新显示时补一次。
  var runsClock = false {
    didSet { if runsClock != oldValue { syncClock() } }
  }

  /// 设置里的「聚焦增强显示」。
  var emphasizesFocus = true {
    didSet { if emphasizesFocus != oldValue { reconfigureVisibleCells() } }
  }

  /// 不把安全区告诉格子：节目单有意铺到屏幕底部，否则最下面一行的内容会被安全区挤扁。
  private final class EdgeToEdgeCollectionView: UICollectionView {
    nonisolated deinit {}
    override var safeAreaInsets: UIEdgeInsets { .zero }
  }

  private let gridLayout = LiveGuideLayout()
  private(set) lazy var gridView: UICollectionView = EdgeToEdgeCollectionView(
    frame: .zero, collectionViewLayout: gridLayout)
  private(set) lazy var channelView = Self.makeList(
    size: CGSize(width: LiveGuideMetrics.channelColumnWidth, height: LiveGuideMetrics.rowHeight), .vertical)
  private(set) lazy var categoryView = Self.makeList(
    size: CGSize(width: LiveGuideMetrics.categoryColumnWidth, height: LiveGuideMetrics.categoryRowHeight), .vertical)
  private lazy var rulerView = Self.makeList(
    size: CGSize(width: LiveGuideMetrics.slotWidth, height: LiveGuideMetrics.rulerHeight), .horizontal)

  /// 频道列和节目一起滚动，共用一层渐隐；分类列自己滚动，单独一层。
  private let rowsContainer = LiveGuideEdgeFadeView()
  private let categoryContainer = LiveGuideEdgeFadeView()

  private(set) var rows: [Row] = []
  private(set) var categories: [LiveTVCategory] = []
  private var slots: [Date] = []
  private var shownCategory: LiveTVCategory?

  private var isSyncingScroll = false
  /// 网格横向滚动要停的位置，滚动动画没做完时和当前位置不同。
  var gridTargetX: CGFloat = 0
  /// 正在翻回开头的节目，焦点一动就清掉。
  var revealingStart: IndexPath?
  /// 下一次焦点更新要落的格子（见 LiveGuideViewController+Focus）。
  var pendingFocusRedirect: IndexPath?
  /// 正在进行的移动是上下方向，它带来的滚动不能让网格左右动。
  var focusMoveIsVertical = false
  /// 上一次拦下的移动。同一个移动再来一次说明改落点没成功，继续拦会让焦点哪个方向都动不了。
  var lastVetoedMove: (previous: IndexPath, next: IndexPath)?
  /// 焦点所在的行刚刷新，等系统把焦点放回来时再校正。
  var awaitedReloadLanding: (section: Int, deadline: Date)?
  /// 播放器关闭后系统按位置还原焦点，常差几个频道；在这个时间之前的第一次落点要校正。
  var restoreDeadline: Date?
  /// 焦点停在某个分类上一会儿才换，滑过时不逐个刷新整张节目单。
  private var categoryTask: Task<Void, Never>?

  private var isAppeared = false
  private var clockTimer: Timer?
  /// 焦点在节目单里时不移动时间轴，等焦点下次变化。
  private var isAxisRefreshPending = false
  private var hasScrolledInitially = false

  init(model: LiveGuideModel, actions: Actions) {
    self.model = model
    self.actions = actions
    super.init(nibName: nil, bundle: nil)
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  // MARK: 建立视图

  private static func makeList(
    size: CGSize, _ direction: UICollectionView.ScrollDirection
  ) -> UICollectionView {
    let layout = UICollectionViewFlowLayout()
    layout.scrollDirection = direction
    layout.minimumLineSpacing = 0
    layout.minimumInteritemSpacing = 0
    layout.itemSize = size
    return EdgeToEdgeCollectionView(frame: .zero, collectionViewLayout: layout)
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    gridLayout.dataSource = self
    gridLayout.register(LiveGuideNowLine.self, forDecorationViewOfKind: LiveGuideLayout.nowLineKind)
    gridLayout.register(LiveGuideSlotLine.self, forDecorationViewOfKind: LiveGuideLayout.slotLineKind)
    gridView.register(LiveGuideProgramCell.self, forCellWithReuseIdentifier: LiveGuideProgramCell.reuseID)
    channelView.register(LiveGuideChannelCell.self, forCellWithReuseIdentifier: LiveGuideChannelCell.reuseID)
    categoryView.register(LiveGuideCategoryCell.self, forCellWithReuseIdentifier: LiveGuideCategoryCell.reuseID)
    rulerView.register(LiveGuideRulerCell.self, forCellWithReuseIdentifier: LiveGuideRulerCell.reuseID)
    for collectionView in [gridView, channelView, categoryView, rulerView] {
      collectionView.backgroundColor = .clear
      collectionView.clipsToBounds = true
      collectionView.contentInsetAdjustmentBehavior = .never
      collectionView.showsVerticalScrollIndicator = false
      collectionView.showsHorizontalScrollIndicator = false
      collectionView.dataSource = self
      collectionView.delegate = self
    }
    view.addSubview(categoryContainer)
    view.addSubview(rowsContainer)
    view.addSubview(rulerView)
    categoryContainer.addSubview(categoryView)
    rowsContainer.addSubview(channelView)
    rowsContainer.addSubview(gridView)
    // 频道列可以自己滚动：焦点只能去滚得到的格子，不让它滚就会困在看得见的几行里。
    gridView.remembersLastFocusedIndexPath = true
    categoryView.remembersLastFocusedIndexPath = true
    // 时间尺只跟着网格走，不参与焦点。
    rulerView.isUserInteractionEnabled = false
    NotificationCenter.default.addObserver(
      self, selector: #selector(focusMovementDidFail), name: UIFocusSystem.movementDidFailNotification, object: nil)

    model.refreshAxis()
    model.anchorToLastWatched()
    applyAxis()
    categories = model.categories
    shownCategory = model.category
    rebuildRows()
    showAnchorChannelIfNeeded()

    observeContent()
    observeFavorites()
    observeRecordings()

    // 挂起期间计时器不走，回到前台时时间轴可能停在几小时前。
    NotificationCenter.default.addObserver(
      self, selector: #selector(appDidBecomeActive), name: UIApplication.didBecomeActiveNotification, object: nil)
  }

  @objc private func appDidBecomeActive() {
    guard runsClock else { return }
    refreshAxisIfNeeded(defersWhileFocused: false)
    refreshNow()
  }

  override var preferredFocusEnvironments: [UIFocusEnvironment] {
    if let pendingFocusRedirect, let cell = gridView.cellForItem(at: pendingFocusRedirect) { return [cell] }
    return [gridView]
  }

  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    isAppeared = true
    syncClock()
  }

  override func viewDidDisappear(_ animated: Bool) {
    super.viewDidDisappear(animated)
    isAppeared = false
    syncClock()
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()
    let ruler = LiveGuideMetrics.rulerHeight
    let height = view.bounds.height - ruler
    let channelX = LiveGuideMetrics.categoryColumnWidth + LiveGuideMetrics.columnGap
    let gridX = channelX + LiveGuideMetrics.channelColumnWidth
    let gridWidth = view.bounds.width - gridX
    rulerView.frame = CGRect(x: gridX, y: 0, width: gridWidth, height: ruler)
    categoryContainer.frame = CGRect(x: 0, y: ruler, width: LiveGuideMetrics.categoryColumnWidth, height: height)
    categoryView.frame = categoryContainer.bounds
    rowsContainer.frame = CGRect(x: channelX, y: ruler, width: view.bounds.width - channelX, height: height)
    channelView.frame = CGRect(x: 0, y: 0, width: LiveGuideMetrics.channelColumnWidth, height: height)
    gridView.frame = CGRect(x: LiveGuideMetrics.channelColumnWidth, y: 0, width: gridWidth, height: height)
    for collectionView in [gridView, channelView, categoryView] {
      collectionView.contentInset.bottom = LiveGuideRowMath.bottomInset(
        rowHeight: rowHeight(of: collectionView), peek: LiveGuideMetrics.rowPeek, viewport: height)
      // 排好以后才知道内容有多高，底部要不要渐隐。
      collectionView.layoutIfNeeded()
    }
    updateEdgeFades()
    if !hasScrolledInitially, gridView.bounds.width > 0 {
      hasScrolledInitially = true
      scrollGrid(to: model.anchorTime)
      scrollToAnchorChannel()
    }
  }

  // MARK: 滚动

  func scrollViewDidScroll(_ scrollView: UIScrollView) {
    guard !isSyncingScroll else { return }
    isSyncingScroll = true
    defer { isSyncingScroll = false }
    if scrollView === gridView {
      gridView.visibleCells.forEach(pinTitle)
      channelView.contentOffset.y = gridView.contentOffset.y
      rulerView.contentOffset.x = gridView.contentOffset.x
    } else if scrollView === channelView {
      gridView.contentOffset.y = channelView.contentOffset.y
    }
    updateEdgeFades()
  }

  private func rowHeight(of scrollView: UIScrollView) -> CGFloat {
    scrollView === categoryView ? LiveGuideMetrics.categoryRowHeight : LiveGuideMetrics.rowHeight
  }

  func restingOffset(_ y: CGFloat, in scrollView: UIScrollView) -> CGFloat {
    LiveGuideRowMath.restingOffset(
      y, rowHeight: rowHeight(of: scrollView), peek: LiveGuideMetrics.rowPeek,
      contentHeight: scrollView.contentSize.height, viewport: scrollView.bounds.height)
  }

  private var maxOffsetX: CGFloat { max(0, model.axis.totalWidth - gridView.bounds.width) }

  /// 左边缘停在整点或半点上。
  func scrollGrid(to date: Date, animated: Bool = false) {
    let slot = LiveGuideAxis.floorToSlot(date)
    setGridOffset(x: min(max(0, model.axis.x(for: slot)), maxOffsetX), animated: animated)
  }

  private func setGridOffset(x: CGFloat, animated: Bool) {
    gridTargetX = x
    gridView.setContentOffset(CGPoint(x: x, y: gridView.contentOffset.y), animated: animated)
  }

  /// 开头已经滚出屏幕的节目，名字贴着屏幕左边显示。
  func pinTitle(of cell: UICollectionViewCell) {
    (cell as? LiveGuideProgramCell)?.hiddenWidth = max(0, gridView.contentOffset.x - cell.frame.minX)
  }

  /// 上面或下面还有内容的那一边渐隐，到头了就不遮。
  private func updateEdgeFades() {
    rowsContainer.update(for: gridView)
    categoryContainer.update(for: categoryView)
  }

  /// 聚焦的节目只露出一点边时滚动到看得清。
  func ensureCellVisible(_ indexPath: IndexPath) {
    guard let target = LiveGuideRowMath.offsetToReveal(
      span(at: indexPath), offset: gridView.contentOffset.x, viewport: gridView.bounds.width,
      minimumVisible: LiveGuideMetrics.slotWidth * 0.5, maxOffset: maxOffsetX)
    else { return }
    setGridOffset(x: target, animated: true)
  }

  // MARK: 时间

  private func syncClock() {
    clockTimer?.invalidate()
    clockTimer = nil
    guard runsClock, isAppeared else {
      cancelCategoryChange()
      pendingFocusRedirect = nil
      lastVetoedMove = nil
      awaitedReloadLanding = nil
      return
    }
    refreshNow()
    let timer = Timer(timeInterval: 60, repeats: true) { [weak self] _ in
      MainActor.assumeIsolated { self?.refreshNow() }
    }
    RunLoop.main.add(timer, forMode: .common)
    clockTimer = timer
  }

  private func refreshNow() {
    refreshAxisIfNeeded()
    gridLayout.nowX = max(0, model.axis.x(for: Date()))
    let context = UICollectionViewLayoutInvalidationContext()
    context.invalidateDecorationElements(
      ofKind: LiveGuideLayout.nowLineKind, at: [IndexPath(item: 0, section: 0)])
    gridLayout.invalidateLayout(with: context)
    reconfigureVisibleCells()
    if let row = anchorRow, !gridView.visibleCells.contains(where: \.isFocused) {
      showHero(row: row, item: nil)
    }
  }

  private func refreshAxisIfNeeded(defersWhileFocused: Bool = true) {
    guard !(defersWhileFocused && holdsFocus) else {
      isAxisRefreshPending = true
      return
    }
    isAxisRefreshPending = false
    // 移动之后左边缘仍是原来的时间，看上去节目没有动，只是时间轴往前走了一格。
    let leading = model.axis.date(atX: gridView.contentOffset.x)
    guard model.refreshAxis() else { return }
    let restoreGrid = gridView.visibleCells.contains(where: \.isFocused)
    applyAxis()
    rebuildRows()
    UIView.performWithoutAnimation {
      gridView.reloadData()
      rulerView.reloadData()
      gridView.layoutIfNeeded()
    }
    setGridOffset(x: min(max(0, model.axis.x(for: leading)), maxOffsetX), animated: false)
    if restoreGrid { restoreGridFocus() }
  }

  private func applyAxis() {
    slots = model.axis.slots
    gridLayout.totalWidth = model.axis.totalWidth
    gridLayout.nowX = max(0, model.axis.x(for: Date()))
    gridLayout.invalidateLayout()
  }

  var holdsFocus: Bool {
    guard let focused = UIFocusSystem.focusSystem(for: view)?.focusedItem as? UIView else { return false }
    return focused.isDescendant(of: view)
  }

  override func didUpdateFocus(in context: UIFocusUpdateContext, with coordinator: UIFocusAnimationCoordinator) {
    super.didUpdateFocus(in: context, with: coordinator)
    guard isAxisRefreshPending else { return }
    // 焦点只要动了就补上，不等它离开节目单。更新过程中系统报告的还是旧焦点，放到下一轮。
    Task { [weak self] in self?.refreshAxisIfNeeded(defersWhileFocused: false) }
  }

  // MARK: 数据

  private func observeContent() {
    withObservationTracking {
      _ = model.categories
      _ = model.channels
      _ = model.store.programs
    } onChange: { [weak self] in
      Task { @MainActor in
        guard let self else { return }
        self.applyContentChange()
        self.observeContent()
      }
    }
  }

  private func observeFavorites() {
    withObservationTracking {
      _ = model.favorites.ids
    } onChange: { [weak self] in
      Task { @MainActor in
        self?.reconfigureVisibleCells()
        self?.observeFavorites()
      }
    }
  }

  /// 预约变了只改格子上的红点。
  private func observeRecordings() {
    withObservationTracking {
      model.store.recordings?.trackMarks()
    } onChange: { [weak self] in
      Task { @MainActor in
        guard let self else { return }
        self.reconfigureVisibleCells(in: self.gridView)
        self.observeRecordings()
      }
    }
  }

  private func applyContentChange() {
    // 频道或分类的数量变了，下面还有没有内容也会变。
    defer { updateEdgeFades() }
    if categories != model.categories {
      categories = model.categories
      categoryView.reloadData()
      categoryView.layoutIfNeeded()
    }
    let isNewCategory = shownCategory != model.category
    shownCategory = model.category
    let previous = rows
    // 焦点在节目单里时，时间轴的开头先不动，等焦点动了再补，和每分钟的刷新一样。
    let leading = model.axis.date(atX: gridView.contentOffset.x)
    let axisChanged = model.refreshAxis(now: holdsFocus ? model.axis.start : Date())
    if axisChanged { applyAxis() }
    rebuildRows()
    reconfigureVisibleCells(in: categoryView)
    showAnchorChannelIfNeeded()

    let isSameLineup = !isNewCategory && previous.map(\.channel.id) == rows.map(\.channel.id)
    if isSameLineup {
      // 还是这些频道时不重建频道列，焦点停在频道上也不会丢。
      let renamed = rows.indices.filter { previous[$0].channel != rows[$0].channel }
      channelView.reconfigureItems(at: renamed.map { IndexPath(item: $0, section: 0) })
    }
    guard isSameLineup, !axisChanged else {
      awaitedReloadLanding = nil
      let restoreGrid = gridView.visibleCells.contains(where: \.isFocused)
      UIView.performWithoutAnimation {
        gridView.reloadData()
        if !isSameLineup { channelView.reloadData() }
        rulerView.reloadData()
        gridView.layoutIfNeeded()
        if isNewCategory { gridView.setContentOffset(CGPoint(x: gridView.contentOffset.x, y: 0), animated: false) }
      }
      // 左边缘仍是原来的时间，画面不会横着跳。
      if axisChanged { setGridOffset(x: min(max(0, model.axis.x(for: leading)), maxOffsetX), animated: false) }
      if restoreGrid {
        restoreGridFocus()
      } else if restoreDeadline != nil {
        scrollToAnchorChannel()
      } else if let row = anchorRow {
        showHero(row: row, item: nil)
      }
      return
    }
    let changed = IndexSet(rows.indices.filter { previous[$0].cells != rows[$0].cells })
    guard !changed.isEmpty else { return }
    noteFocusedRowReloading(changed)
    let category = shownCategory
    let channels = changed.map { rows[$0].channel.id }
    UIView.performWithoutAnimation {
      gridView.performBatchUpdates { gridView.reloadSections(changed) } completion: { [weak self] _ in
        guard let self, runsClock, category == shownCategory,
          zip(changed, channels).allSatisfy({ rows.indices.contains($0) && rows[$0].channel.id == $1 })
        else { return }
        refocusAfterReload(of: changed)
      }
    }
  }

  private func rebuildRows() {
    let axis = model.axis
    let programs = model.store.programs
    // 没有节目单的频道每一行都一样，算一次。
    let emptyCells = LiveGuideRowMath.cells(for: [], axis: axis)
    let emptySpans = LiveGuideRowMath.spans(emptyCells, axis: axis)
    rows = model.channels.map { channel in
      guard let programs = programs[channel.id], !programs.isEmpty else {
        return Row(channel: channel, cells: emptyCells, spans: emptySpans)
      }
      let cells = LiveGuideRowMath.cells(for: programs, axis: axis)
      return Row(channel: channel, cells: cells, spans: LiveGuideRowMath.spans(cells, axis: axis))
    }
  }

  /// 焦点还没进来，或者换了分类时，信息条先显示上次看的频道或第一个频道，进节目单也落在它上面。
  private func showAnchorChannelIfNeeded() {
    guard !model.hasEnteredGuide || anchorRow == nil, !rows.isEmpty else { return }
    let row = anchorRow ?? 0
    model.anchorChannelID = rows[row].channel.id
    showHero(row: row, item: nil)
  }

  /// `item` 为 nil 时显示频道正在播的节目。
  func showHero(row: Int, item: Int?) {
    guard row < rows.count else { return }
    let row = rows[row]
    let program = item.map { $0 < row.cells.count ? row.cells[$0].program : nil }
      ?? model.store.program(on: row.channel.id)
    model.setHero(channel: row.channel, program: program)
  }

  func cancelCategoryChange() {
    categoryTask?.cancel()
    categoryTask = nil
  }

  func select(category: LiveTVCategory, afterHover: Bool = false) {
    cancelCategoryChange()
    guard category != model.category else { return }
    if afterHover {
      categoryTask = Task { [weak self] in
        try? await Task.sleep(for: .milliseconds(200))
        guard !Task.isCancelled else { return }
        self?.select(category: category)
      }
    } else {
      model.anchorChannelID = nil
      model.category = category
    }
  }

  // MARK: 播放器关闭后

  /// 播放时可能换了分类、频道，或跨过了原来的时间段。先把当前节目滚进屏幕，再让焦点落下。
  func prepareForReturnFromPlayer() {
    cancelCategoryChange()
    pendingFocusRedirect = nil
    awaitedReloadLanding = nil
    lastVetoedMove = nil
    restoreDeadline = Date().addingTimeInterval(3)
    gridView.remembersLastFocusedIndexPath = false
    if shownCategory != model.category { applyContentChange() }
    scrollGrid(to: model.anchorTime)
    scrollToAnchorChannel()
    gridView.layoutIfNeeded()
    guard let row = anchorRow else { return }
    showHero(row: row, item: nil)
    // 从搜索打开播放器时，仍把焦点留给搜索页。
    if runsClock, holdsFocus { restoreGridFocus() }
  }

  /// 重排后同一个序号可能已是别的节目，按频道和时间重新定位。
  private func restoreGridFocus() {
    guard runsClock, let row = anchorRow, let item = anchoredItem(in: row) else { return }
    let target = IndexPath(item: item, section: row)
    scrollToAnchorChannel()
    ensureCellVisible(target)
    gridView.layoutIfNeeded()
    showHero(row: row, item: item)
    if gridView.cellForItem(at: target)?.isFocused == true {
      restoreDeadline = nil
      gridView.remembersLastFocusedIndexPath = true
    } else {
      redirectFocus(to: target)
    }
  }

  private func scrollToAnchorChannel() {
    guard let row = anchorRow else { return }
    let height = LiveGuideMetrics.rowHeight
    let top = CGFloat(row) * height
    let viewport = gridView.bounds.height
    let offset = gridView.contentOffset.y
    guard top < offset || top + height > offset + viewport else { return }
    let target = LiveGuideRowMath.restingOffset(
      top - (viewport - height) / 2, rowHeight: height, peek: LiveGuideMetrics.rowPeek,
      contentHeight: CGFloat(rows.count) * height, viewport: viewport)
    gridView.setContentOffset(CGPoint(x: gridView.contentOffset.x, y: target), animated: false)
    gridView.layoutIfNeeded()
    channelView.layoutIfNeeded()
  }

  var anchorRow: Int? {
    model.anchorChannelID.flatMap { id in rows.firstIndex { $0.channel.id == id } }
  }

  // MARK: 排版

  var guideRowCount: Int { rows.count }

  func guideSpans(in row: Int) -> [LiveGuideSpan] { row < rows.count ? rows[row].spans : [] }

  func span(at indexPath: IndexPath) -> LiveGuideSpan {
    let spans = guideSpans(in: indexPath.section)
    return indexPath.item < spans.count ? spans[indexPath.item] : LiveGuideSpan(x: 0, width: 0)
  }

  // MARK: 格子

  func numberOfSections(in collectionView: UICollectionView) -> Int {
    collectionView === gridView ? rows.count : 1
  }

  func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
    if collectionView === gridView { return rows[section].cells.count }
    if collectionView === channelView { return rows.count }
    return collectionView === categoryView ? categories.count : slots.count
  }

  func collectionView(
    _ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath
  ) -> UICollectionViewCell {
    let reuseID =
      if collectionView === gridView { LiveGuideProgramCell.reuseID }
      else if collectionView === channelView { LiveGuideChannelCell.reuseID }
      else if collectionView === categoryView { LiveGuideCategoryCell.reuseID }
      else { LiveGuideRulerCell.reuseID }
    let cell = collectionView.dequeueReusableCell(withReuseIdentifier: reuseID, for: indexPath)
    configure(cell, at: indexPath)
    return cell
  }

  func collectionView(
    _ collectionView: UICollectionView, willDisplay cell: UICollectionViewCell, forItemAt indexPath: IndexPath
  ) {
    // 重用的格子还带着上一次的文字位置。
    if collectionView === gridView { pinTitle(of: cell) }
  }

  private func reconfigureVisibleCells() {
    for collectionView in [gridView, channelView, categoryView] { reconfigureVisibleCells(in: collectionView) }
  }

  private func reconfigureVisibleCells(in collectionView: UICollectionView) {
    for indexPath in collectionView.indexPathsForVisibleItems {
      if let cell = collectionView.cellForItem(at: indexPath) { configure(cell, at: indexPath) }
    }
  }

  private func configure(_ cell: UICollectionViewCell, at indexPath: IndexPath) {
    (cell as? LiveGuideFocusCell)?.emphasizesFocus = emphasizesFocus
    switch cell {
    case let cell as LiveGuideProgramCell:
      guard indexPath.section < rows.count, indexPath.item < rows[indexPath.section].cells.count else { return }
      let row = rows[indexPath.section]
      let entry = row.cells[indexPath.item]
      let isRecording = entry.program.flatMap { model.store.recordings?.isRecording($0, on: row.channel) } == true
      cell.configure(entry, isAiring: entry.program?.isAiring(at: Date()) == true, isRecording: isRecording)
    case let cell as LiveGuideChannelCell:
      guard indexPath.item < rows.count else { return }
      let channel = rows[indexPath.item].channel
      cell.configure(channel, isFavorite: model.favorites.contains(channel))
    case let cell as LiveGuideCategoryCell:
      guard indexPath.item < categories.count else { return }
      let category = categories[indexPath.item]
      cell.configure(category.title, isCurrent: category == model.category)
    case let cell as LiveGuideRulerCell:
      guard indexPath.item < slots.count else { return }
      let slot = slots[indexPath.item]
      // 时间轴跨过零点，每天的第一格带上星期，不然两个「00:00」分不清。
      let isFirstOfDay = indexPath.item == 0
        || !Calendar.current.isDate(slot, inSameDayAs: slots[indexPath.item - 1])
      cell.configure(isFirstOfDay ? LiveTVTimeText.dayAndClock(slot) : LiveTVTimeText.clock(slot))
    default:
      break
    }
  }

  // MARK: 遥控器

  /// 播放键直接播焦点所在的频道。
  override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
    guard presses.contains(where: { $0.type == .playPause }), let row = focusedChannelRow else {
      super.pressesBegan(presses, with: event)
      return
    }
    actions.play(rows[row].channel)
  }
}

/// 上下边缘渐隐。遮罩不能直接加在滚动的列表上，会跟着内容一起滚走。
private final class LiveGuideEdgeFadeView: UIView {
  nonisolated deinit {}

  private let fade = CAGradientLayer()

  override init(frame: CGRect) {
    super.init(frame: frame)
    layer.mask = fade
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

  /// 刚开始滚动时逐渐出现，不突然变淡。
  func update(for scrollView: UIScrollView) {
    guard bounds.height > 0 else { return }
    let height = LiveGuideMetrics.edgeFade
    let above = scrollView.contentOffset.y
    let below = scrollView.contentSize.height - above - scrollView.bounds.height
    func edge(_ hidden: CGFloat) -> CGColor {
      UIColor.black.withAlphaComponent(1 - min(1, max(0, hidden / height))).cgColor
    }
    CATransaction.begin()
    CATransaction.setDisableActions(true)
    fade.frame = bounds
    fade.colors = [edge(above), UIColor.black.cgColor, UIColor.black.cgColor, edge(below)]
    let fraction = min(0.5, height / bounds.height)
    fade.locations = [0, fraction, 1 - fraction, 1].map { NSNumber(value: Double($0)) }
    CATransaction.commit()
  }
}

struct LiveGuideContainer: UIViewControllerRepresentable {
  let model: LiveGuideModel
  let isActive: Bool
  /// 播放器每关闭一次加一。
  let returnCount: Int
  let onPlay: (LiveTVChannel) -> Void
  let onShowDetails: (LiveTVChannel, LiveTVProgram?) -> Void
  let onShowReplay: (LiveTVChannel) -> Void
  let onConfirmStop: (LiveTVRecordingStop) -> Void
  var focusEmphasis = FocusEmphasisSetting()

  final class Coordinator {
    nonisolated deinit {}
    var onPlay: (LiveTVChannel) -> Void = { _ in }
    var onShowDetails: (LiveTVChannel, LiveTVProgram?) -> Void = { _, _ in }
    var onShowReplay: (LiveTVChannel) -> Void = { _ in }
    var onConfirmStop: (LiveTVRecordingStop) -> Void = { _ in }
    var returnCount = 0
  }

  func makeCoordinator() -> Coordinator { Coordinator() }

  static func dismantleUIViewController(_ controller: LiveGuideViewController, coordinator: Coordinator) {
    controller.runsClock = false
    controller.cancelCategoryChange()
  }

  func makeUIViewController(context: UIViewControllerRepresentableContext<Self>) -> LiveGuideViewController {
    let coordinator = context.coordinator
    coordinator.returnCount = returnCount
    return LiveGuideViewController(
      model: model,
      actions: .init(
        play: { coordinator.onPlay($0) }, showDetails: { coordinator.onShowDetails($0, $1) },
        showReplay: { coordinator.onShowReplay($0) }, confirmStop: { coordinator.onConfirmStop($0) }))
  }

  func updateUIViewController(
    _ controller: LiveGuideViewController, context: UIViewControllerRepresentableContext<Self>
  ) {
    let coordinator = context.coordinator
    coordinator.onPlay = onPlay
    coordinator.onShowDetails = onShowDetails
    coordinator.onShowReplay = onShowReplay
    coordinator.onConfirmStop = onConfirmStop
    controller.runsClock = isActive
    controller.emphasizesFocus = focusEmphasis.isActive
    if coordinator.returnCount != returnCount {
      coordinator.returnCount = returnCount
      controller.prepareForReturnFromPlayer()
    }
  }
}
