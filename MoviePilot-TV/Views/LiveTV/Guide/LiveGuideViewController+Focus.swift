// 改自 Sodalite：Sodalite/Features/LiveTV/Guide/GuideGridFocus.swift
// https://github.com/superuser404notfound/Sodalite
// Copyright (C) 2026 Vincent Herbst
// 按 GPL-3.0（附应用商店例外）提供，原文见仓库根目录的 LICENSE。
//
// 修改（CHANTXU64，2026-12）：
// - 时间尺不参与焦点，去掉相关处理；加上分类列；去掉诊断日志。
// - 节目和频道长按改为系统菜单。

import UIKit

/// 焦点和点击。
///
/// 系统上下移动时挑离当前格子中心最近的一格，遇到三小时的长节目，焦点会一下跳到几小时外，网格也跟着滚走。
/// 遥控器滑动不产生按键事件，不能靠拦方向键解决，只能在焦点更新时改落点：
/// 上下移动始终落在 `model.anchorTime` 这个时间上，左右移动才改变这个时间。
extension LiveGuideViewController {

  // MARK: 上下移动保持时间

  func collectionView(
    _ collectionView: UICollectionView, shouldUpdateFocusIn context: UICollectionViewFocusUpdateContext
  ) -> Bool {
    guard collectionView === gridView else { return true }
    if context.focusHeading.contains(.left), let previous = context.previouslyFocusedIndexPath, revealStart(of: previous) {
      return false
    }
    guard let next = context.nextFocusedIndexPath else { return true }
    let isVertical = context.focusHeading.contains(.up) || context.focusHeading.contains(.down)
    focusMoveIsVertical = next == pendingFocusRedirect || isVertical
    if next == pendingFocusRedirect { return true }
    guard isVertical, let previous = context.previouslyFocusedIndexPath, next.section != previous.section,
      let wanted = anchoredItem(in: next.section)
    else { return true }
    guard wanted != next.item else {
      // 系统正好挑对了，之前排着的改落点作废，免得把焦点拉回旧的一行。
      pendingFocusRedirect = nil
      return true
    }
    if let last = lastVetoedMove, last.previous == previous, last.next == next {
      // 改落点还没执行时系统会把同一个移动再问一遍，这不算失败。
      if pendingFocusRedirect != nil { return false }
      lastVetoedMove = nil
      pendingFocusRedirect = nil
      return true
    }
    lastVetoedMove = (previous, next)
    redirectFocus(to: IndexPath(item: wanted, section: next.section))
    return false
  }

  // MARK: 往左先看到节目开头

  /// 节目的开头滚出了屏幕时，往左先翻回开头，再按才离开这个节目。返回 true 表示这次不移动焦点。
  ///
  /// 系统按整个格子的位置找左边的目标，格子伸到频道列底下时会跳过频道列，伸出屏幕时一个也找不到。
  func revealStart(of indexPath: IndexPath) -> Bool {
    guard indexPath.section < rows.count, indexPath.item < rows[indexPath.section].cells.count else { return false }
    let x = span(at: indexPath).x
    guard gridView.contentOffset.x - x >= LiveGuideMetrics.pointsPerMinute else { return false }
    // 已经在往开头翻。拦下一个目标后，系统会在同一次按键里换下一个目标再问，翻完之前都不放行。
    guard gridTargetX - x >= LiveGuideMetrics.pointsPerMinute else { return revealingStart == indexPath }
    revealingStart = indexPath
    let start = model.axis.date(atX: x)
    scrollGrid(to: start, animated: true)
    model.anchor = .focused(start: start, visibleStart: start, now: Date())
    return true
  }

  /// 左边找不到目标时系统不会来问 `shouldUpdateFocusIn`，只发这个通知。
  @objc func focusMovementDidFail(_ notification: Notification) {
    guard runsClock,
      let context = notification.userInfo?[UIFocusSystem.focusUpdateContextUserInfoKey] as? UIFocusUpdateContext,
      context.focusHeading.contains(.left), let focused = focusedIndexPath(in: gridView)
    else { return }
    _ = revealStart(of: focused)
  }

  /// 这一行里在选中时间上的那一格。
  func anchoredItem(in section: Int) -> Int? {
    guard section < rows.count else { return nil }
    return LiveGuideRowMath.index(coveringOrNearest: model.anchorTime, in: rows[section].cells)
  }

  /// 下一轮把焦点放到 `target`。
  func redirectFocus(to target: IndexPath) {
    guard rows.indices.contains(target.section) else { return }
    let channelID = rows[target.section].channel.id
    pendingFocusRedirect = target
    DispatchQueue.main.async { [weak self] in
      guard let self, pendingFocusRedirect == target else { return }
      defer { if pendingFocusRedirect == target { pendingFocusRedirect = nil } }
      guard runsClock, holdsFocus, rows.indices.contains(target.section),
        rows[target.section].channel.id == channelID, anchoredItem(in: target.section) == target.item,
        let system = UIFocusSystem.focusSystem(for: gridView)
      else { return }
      gridView.layoutIfNeeded()
      gridView.remembersLastFocusedIndexPath = false
      // 更新须从包含当前焦点的环境发起，目标格由 preferredFocusEnvironments 指定。
      system.requestFocusUpdate(to: self)
      system.updateFocusIfNeeded()
      gridView.remembersLastFocusedIndexPath = true
    }
  }

  func indexPathForPreferredFocusedView(in collectionView: UICollectionView) -> IndexPath? {
    if collectionView === categoryView {
      return categories.firstIndex(of: model.category).map { IndexPath(item: $0, section: 0) }
    }
    if collectionView === gridView, let pendingFocusRedirect { return pendingFocusRedirect }
    guard let row = anchorRow else { return nil }
    if collectionView === channelView { return IndexPath(item: row, section: 0) }
    guard collectionView === gridView, let item = anchoredItem(in: row) else { return nil }
    return IndexPath(item: item, section: row)
  }

  /// 上下移动时系统会把落到的格子整个滚进屏幕，长节目会让网格横着跳一小时以上，这里保持横向不动；
  /// 竖向每次都停在上面露出一点边的位置。
  func scrollViewWillEndDragging(
    _ scrollView: UIScrollView, withVelocity velocity: CGPoint,
    targetContentOffset: UnsafeMutablePointer<CGPoint>
  ) {
    targetContentOffset.pointee.y = restingOffset(targetContentOffset.pointee.y, in: scrollView)
    guard scrollView === gridView else { return }
    if focusMoveIsVertical { targetContentOffset.pointee.x = scrollView.contentOffset.x }
    gridTargetX = targetContentOffset.pointee.x
  }

  // MARK: 焦点落下之后

  func collectionView(
    _ collectionView: UICollectionView, didUpdateFocusIn context: UICollectionViewFocusUpdateContext,
    with coordinator: UIFocusAnimationCoordinator
  ) {
    revealingStart = nil
    if collectionView === categoryView { cancelCategoryChange() }
    guard let indexPath = context.nextFocusedIndexPath else { return }
    if collectionView !== gridView {
      pendingFocusRedirect = nil
      lastVetoedMove = nil
    }
    if collectionView === categoryView {
      restoreDeadline = nil
      if indexPath.item < categories.count { select(category: categories[indexPath.item], afterHover: true) }
      return
    }
    let isFirstEntry = !model.hasEnteredGuide
    model.hasEnteredGuide = true
    if correctsLanding(in: collectionView, landed: indexPath, heading: context.focusHeading, isFirstEntry: isFirstEntry) {
      return
    }

    if collectionView === channelView {
      // 频道列滚动时网格记住的格子已经不在这一行；关掉记忆，往右才会落在旁边这个频道上。
      gridView.remembersLastFocusedIndexPath = false
      guard indexPath.item < rows.count else { return }
      model.anchorChannelID = rows[indexPath.item].channel.id
      showHero(row: indexPath.item, item: nil)
      return
    }

    gridView.remembersLastFocusedIndexPath = true
    let isRedirect = indexPath == pendingFocusRedirect
    let cameFromGrid = context.previouslyFocusedIndexPath != nil
    pendingFocusRedirect = nil
    lastVetoedMove = nil
    guard indexPath.section < rows.count else { return }
    if reaimsAfterReload(indexPath, heading: context.focusHeading, isRedirect: isRedirect, cameFromGrid: cameFromGrid) {
      return
    }
    model.anchorChannelID = rows[indexPath.section].channel.id
    showHero(row: indexPath.section, item: indexPath.item)

    if Self.moveSetsAnchor(heading: context.focusHeading, isRedirect: isRedirect, cameFromGrid: cameFromGrid) {
      model.anchor = .focused(
        start: model.axis.date(atX: span(at: indexPath).x),
        visibleStart: model.axis.date(atX: gridView.contentOffset.x), now: Date())
    } else {
      ensureCellVisible(indexPath)
    }
  }

  /// 只有左右移动才改变选中的时间。改落点带来的更新没有方向，也不能算。
  static func moveSetsAnchor(heading: UIFocusHeading, isRedirect: Bool, cameFromGrid: Bool) -> Bool {
    guard cameFromGrid, !isRedirect, heading.isDisjoint(with: [.up, .down]) else { return false }
    return !heading.isDisjoint(with: [.left, .right])
  }

  // MARK: 刷新之后

  /// 焦点所在的一行刷新后，系统按格子序号还原焦点，而同一个序号已经是另一个节目。重新瞄准选中的时间。
  func refocusAfterReload(of sections: IndexSet) {
    guard let focused = focusedIndexPath(in: gridView), sections.contains(focused.section) else {
      // 焦点不在节目上时，信息条跟着换成新读到的节目；正等焦点落回来的，落下时再换。
      if let row = anchorRow, sections.contains(row), awaitedReloadLanding == nil {
        showHero(row: row, item: nil)
      }
      return
    }
    awaitedReloadLanding = nil
    guard let wanted = anchoredItem(in: focused.section), wanted != focused.item else {
      showHero(row: focused.section, item: focused.item)
      return
    }
    redirectFocus(to: IndexPath(item: wanted, section: focused.section))
  }

  /// 刷新完成的回调可能早于系统把焦点放回来，先记下这一行，落下时再校正。
  func noteFocusedRowReloading(_ sections: IndexSet) {
    guard let focused = focusedIndexPath(in: gridView), sections.contains(focused.section) else { return }
    awaitedReloadLanding = (focused.section, Date().addingTimeInterval(1))
  }

  private func reaimsAfterReload(
    _ indexPath: IndexPath, heading: UIFocusHeading, isRedirect: Bool, cameFromGrid: Bool
  ) -> Bool {
    let isAwaited = awaitedReloadLanding.map { $0.section == indexPath.section && Date() < $0.deadline } ?? false
    if isAwaited { awaitedReloadLanding = nil }
    guard !isRedirect, heading.isDisjoint(with: [.up, .down, .left, .right]), cameFromGrid || isAwaited,
      let wanted = anchoredItem(in: indexPath.section), wanted != indexPath.item
    else { return false }
    redirectFocus(to: IndexPath(item: wanted, section: indexPath.section))
    return true
  }

  private func focusedIndexPath(in collectionView: UICollectionView) -> IndexPath? {
    guard let cell = UIFocusSystem.focusSystem(for: collectionView)?.focusedItem as? UICollectionViewCell else { return nil }
    return collectionView.indexPath(for: cell)
  }

  /// 播放键只作用于实际聚焦的节目或频道，不能从侧栏或详情背后启动上次选过的台。
  var focusedChannelRow: Int? {
    guard runsClock, presentedViewController == nil,
      let row = focusedIndexPath(in: gridView)?.section ?? focusedIndexPath(in: channelView)?.item,
      rows.indices.contains(row)
    else { return nil }
    return row
  }

  // MARK: 第一次进来和从播放器回来

  /// 首次从标签栏向下进入也要找回上次观看的台。播放返回只校正系统落点，用户的方向键优先。
  static func shouldRestoreAnchor(heading: UIFocusHeading, isFirstEntry: Bool, isReturning: Bool) -> Bool {
    if isFirstEntry, heading.contains(.down) { return true }
    return (isFirstEntry || isReturning) && heading.isDisjoint(with: [.up, .down, .left, .right])
  }

  private func correctsLanding(
    in collectionView: UICollectionView, landed: IndexPath, heading: UIFocusHeading, isFirstEntry: Bool
  ) -> Bool {
    let isReturning = restoreDeadline.map { Date() < $0 } ?? false
    restoreDeadline = nil
    guard Self.shouldRestoreAnchor(heading: heading, isFirstEntry: isFirstEntry, isReturning: isReturning),
      let wanted = indexPathForPreferredFocusedView(in: collectionView), wanted != landed,
      let target = indexPathForPreferredFocusedView(in: gridView)
    else { return false }
    redirectFocus(to: target)
    return true
  }

  // MARK: 点击

  func collectionView(_ collectionView: UICollectionView, didSelectItemAt indexPath: IndexPath) {
    guard runsClock else { return }
    if collectionView === categoryView {
      if indexPath.item < categories.count { select(category: categories[indexPath.item]) }
    } else if collectionView === channelView {
      if indexPath.item < rows.count { actions.play(rows[indexPath.item].channel) }
    } else if collectionView === gridView, indexPath.section < rows.count {
      let row = rows[indexPath.section]
      let program = indexPath.item < row.cells.count ? row.cells[indexPath.item].program : nil
      // 还没开始的节目没法现在看，打开详情；其余都是看这个频道。
      if let program, program.start > Date() {
        actions.showDetails(row.channel, program)
      } else {
        actions.play(row.channel)
      }
    }
  }

  func collectionView(
    _ collectionView: UICollectionView, contextMenuConfigurationForItemsAt indexPaths: [IndexPath], point: CGPoint
  ) -> UIContextMenuConfiguration? {
    guard runsClock, let indexPath = indexPaths.first else { return nil }
    let channel: LiveTVChannel
    let program: LiveTVProgram?
    if collectionView === gridView, indexPath.section < rows.count {
      let row = rows[indexPath.section]
      channel = row.channel
      program = indexPath.item < row.cells.count ? row.cells[indexPath.item].program : nil
    } else if collectionView === channelView, indexPath.item < rows.count {
      channel = rows[indexPath.item].channel
      program = model.store.program(on: channel.id)
    } else {
      return nil
    }
    return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
      self.map { UIMenu(children: $0.menuActions(channel: channel, program: program)) }
    }
  }

  private func menuActions(channel: LiveTVChannel, program: LiveTVProgram?) -> [UIAction] {
    let actions = actions, favorites = model.favorites
    let isFavorite = favorites.contains(channel)
    func item(_ title: String, _ symbol: String, _ handler: @escaping () -> Void) -> UIAction {
      UIAction(title: title, image: UIImage(systemName: symbol)) { _ in handler() }
    }
    var items = [item("观看此频道", AppSymbol.play) { actions.play(channel) }]
    if channel.replay != nil { items.append(item("回看", AppSymbol.replay) { actions.showReplay(channel) }) }
    items += LiveTVRecordAction.actions(for: program, on: channel, recordings: model.store.recordings).map { record in
      let action = item(record.isLoading ? record.loadingTitle : record.title, record.systemImage) {
        record.perform(onStop: actions.confirmStop)
      }
      if record.isLoading { action.attributes = .disabled }
      return action
    }
    items.append(
      item(isFavorite ? "取消收藏" : "收藏频道", isFavorite ? AppSymbol.unfavorite : AppSymbol.favorite) {
        favorites.toggle(channel)
      })
    if let program { items.append(item("详情", AppSymbol.details) { actions.showDetails(channel, program) }) }
    return items
  }
}
