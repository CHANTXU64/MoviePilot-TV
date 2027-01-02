// 改自 Sodalite：Sodalite/Features/LiveTV/Guide/GuideViewModel.swift
// https://github.com/superuser404notfound/Sodalite
// Copyright (C) 2026 Vincent Herbst
// 按 GPL-3.0（附应用商店例外）提供，原文见仓库根目录的 LICENSE。
//
// 修改（CHANTXU64，2026-12）：
// - 频道和节目来自用户填的播放列表和节目单，不再向 Jellyfin 分页读取。
// - 筛选换成左侧的分类（收藏、全部、各分组）；去掉类型筛选；搜索移到 `LiveTVSearchView`，录制移到 `LiveTVRecordings`。

import Foundation
import Observation

/// 节目单页面的状态：选中的分类、时间轴，以及上下移动时保持的时间和频道。
@MainActor
@Observable
final class LiveGuideModel {
  nonisolated deinit {}

  let store: LiveTVStore
  let favorites: LiveTVFavorites

  /// 用户选过的分类；没选过时有收藏就先看收藏。
  private var chosenCategory: LiveTVCategory?
  private(set) var axis: LiveGuideAxis

  /// 顶部信息条显示的频道和节目。
  private(set) var heroChannel: LiveTVChannel?
  private(set) var heroProgram: LiveTVProgram?

  /// 选中的时间。用时间而不是横向位置，换分类、刷新节目单之后仍然有效。
  @ObservationIgnored var anchor: LiveGuideAnchor = .live
  /// 焦点离开网格后再回来时落在哪个频道。
  @ObservationIgnored var anchorChannelID: String?
  /// 焦点进过节目单没有。进之前信息条先显示第一个频道。
  @ObservationIgnored var hasEnteredGuide = false

  init(store: LiveTVStore, favorites: LiveTVFavorites, now: Date = Date()) {
    self.store = store
    self.favorites = favorites
    axis = LiveGuideAxis(now: now, guideEnd: nil)
  }

  // MARK: 分类和频道

  var categories: [LiveTVCategory] {
    (hasFavorites ? [.favorites] : []) + [.all] + store.groups.map(LiveTVCategory.group)
  }

  /// 选过的分类在播放列表更新后可能没有了，回到「全部」。
  var category: LiveTVCategory {
    get {
      let categories = categories
      return chosenCategory.flatMap { categories.contains($0) ? $0 : nil } ?? categories[0]
    }
    set { chosenCategory = newValue }
  }

  var channels: [LiveTVChannel] { channels(in: category) }

  func channels(in category: LiveTVCategory) -> [LiveTVChannel] {
    switch category {
    case .favorites: store.channels.filter(favorites.contains)
    case .all: store.channels
    case .group(let name): store.channels.filter { $0.groups.contains(name) }
    }
  }

  /// 停在这个频道上。它不在 `category` 里（比如刚取消收藏）时改看「全部」。
  func anchor(to channelID: String, in category: LiveTVCategory) {
    let isListed = channels(in: category).contains { $0.id == channelID }
    if !isListed || category != self.category { self.category = isListed ? category : .all }
    anchorChannelID = channelID
  }

  /// 打开直播时停在上次看的频道。频道已经没有了就照旧从第一个开始。
  func anchorToLastWatched() {
    guard anchorChannelID == nil, let id = favorites.lastWatchedID, store.channels.contains(where: { $0.id == id })
    else { return }
    anchor(to: id, in: category)
  }

  /// 收藏过的频道可能已经不在播放列表里。
  private var hasFavorites: Bool {
    !favorites.ids.isEmpty && store.channels.contains(where: favorites.contains)
  }

  // MARK: 时间

  var anchorTime: Date { min(max(anchor.resolved(now: Date()), axis.start), axis.end) }

  /// 时间轴是打开那一刻算出来的。过了半小时，或者节目单更新了，都要重算。返回有没有变。
  @discardableResult
  func refreshAxis(now: Date = Date()) -> Bool {
    let guideEnd = store.programs.values.lazy.compactMap { $0.last?.end }.max()
    let next = LiveGuideAxis(now: now, guideEnd: guideEnd)
    guard next != axis else { return false }
    axis = next
    return true
  }

  func setHero(channel: LiveTVChannel, program: LiveTVProgram?) {
    if heroChannel != channel { heroChannel = channel }
    if heroProgram != program { heroProgram = program }
  }
}
