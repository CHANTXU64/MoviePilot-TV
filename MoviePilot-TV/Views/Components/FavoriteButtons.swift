import SwiftUI

extension MediaFavorites {
  /// 收藏按钮这一刻的样子，详情页首屏和两个面板共用。
  struct Presentation: Equatable {
    let title: String
    let systemImage: String
    var isLoading = false
    /// 按下后写入的状态；nil 表示这次按下只重新读取。
    var target: Bool?

    func menuTitle(saving: Bool, episode: Bool = false) -> String {
      if isLoading { return saving ? "正在保存" : "读取收藏状态中" }
      return episode && target == false ? "取消收藏这一集" : title
    }
  }

  /// 条目已经不在媒体库时为 nil，不显示按钮。`target` 是「这一季」这类补充，首屏按钮不带。
  func presentation(
    of itemID: FavoriteTarget, target: String = "", listed: Bool? = nil, librarySeason: Int? = nil,
    allowsRemovingMissing: Bool = false, allowsAdding: Bool = true
  ) -> Presentation? {
    guard canPresent(itemID) else { return nil }
    let season = librarySeason.map { $0 == 0 ? "特别篇" : "第 \($0) 季" }
    let title = "收藏" + (season ?? target)
    let isLoading = isSaving(itemID)
    let status = status(of: itemID)
    switch status == .unknown ? itemID.cardFlag(listed).map(Status.known) ?? status : status {
    case .missing:
      guard allowsRemovingMissing else { return nil }
      return Presentation(title: "取消收藏", systemImage: AppSymbol.favorited, isLoading: isLoading, target: false)
    case .unknown:
      return Presentation(title: title, systemImage: AppSymbol.favorite, isLoading: true)
    case .failed:
      return Presentation(title: "重新读取收藏状态", systemImage: AppSymbol.retry, isLoading: isLoading)
    case .known(let isFavorite):
      guard isFavorite || allowsAdding else { return nil }
      return Presentation(
        title: isFavorite ? "取消收藏" + (season ?? "") : title,
        systemImage: isFavorite ? AppSymbol.favorited : AppSymbol.favorite,
        isLoading: isLoading, target: !isFavorite)
    }
  }

  /// 执行按钮当时显示的操作，返回要提示的失败原因。`onSaved` 只在服务器确认后收到要提示的结果。
  func perform(
    _ presentation: Presentation, on itemID: FavoriteTarget, card: MediaServerPlayItem? = nil,
    onSaved: (String) -> Void = { _ in }
  ) async -> String? {
    // 连按时第二下不会再提交，也不能提示成功。
    guard !presentation.isLoading, !isSaving(itemID) else { return nil }
    guard let target = presentation.target else {
      await refresh(itemID)
      return nil
    }
    do {
      try await set(target, for: itemID, card: card)
      onSaved(target ? "已收藏" : "已取消收藏")
      return nil
    } catch is CancellationError {
      return nil
    } catch is ChildChanged {
      return "媒体库条目已变化，未收藏，请重新确认"
    } catch {
      return Self.failureText(error, isFavorite: target)
    }
  }

  static func failureText(_ error: Error, isFavorite: Bool) -> String {
    APIError.failureText(error, fallback: isFavorite ? "收藏失败，请稍后重试" : "取消收藏失败，请稍后重试")
  }
}

struct ChildFavoriteButton: View {
  let favorites: MediaFavorites
  let child: FavoriteChild
  var watchMarks: ManualWatchMarks?
  @State private var resolved: (child: FavoriteChild, result: FavoriteChild.Resolved, lookupFailed: Bool)?

  var body: some View {
    let canFavorite = favorites.canPresent(child.series)
    let canMark = watchMarks?.bound(.init(item: child.series, kind: .series)) != nil
    let request = canFavorite || canMark ? child : nil
    VStack(spacing: 20) {
      if let resolved, resolved.child == request, favorites.status(of: child.series) != .missing {
        let item = resolved.result.target
        let replacing = !resolved.lookupFailed && child.episode?.file == nil && favorites.status(of: item) == .missing
        // 同一季或集重新定位时保留按钮、焦点和操作提示。切换到别的文件时上面的 child 判断会撤下旧按钮。
        SheetFavoriteButton(
          favorites: favorites, itemID: item, target: child.episode == nil ? "这一季" : "这一集",
          librarySeason: resolved.result.librarySeason, refreshesOnAppear: false, replacing: replacing)
          .task(id: replacing ? item.requestID : nil) {
            // 本地库读状态、外部库写入前都可能发现旧编号失效。只更新按钮，不替用户重试或切换选中的文件。
            guard replacing else { return }
            guard let replacement = await favorites.resolve(child), replacement.target.requestID != item.requestID else {
              if !Task.isCancelled { self.resolved?.lookupFailed = true }
              return
            }
            guard !Task.isCancelled else { return }
            await favorites.refresh(replacement.target)
            guard !Task.isCancelled else { return }
            self.resolved = (child, replacement, favorites.status(of: replacement.target) == .missing)
          }
        if let watchMarks, !replacing, !resolved.lookupFailed, favorites.status(of: item) != .missing,
          let target = WatchMarkTarget.child(child, resolved: resolved.result) {
          WatchMarkButton(marks: watchMarks, target: target)
        }
      }
    }
    .task(id: request) {
      guard let child = request else { resolved = nil; return }
      let target = canFavorite ? await favorites.resolve(child) : await watchMarks?.resolveWithoutFavorites(child)
      guard !Task.isCancelled else { return }
      guard let item = target else { resolved = nil; return }
      resolved = (child, item, false)
      if canFavorite { await favorites.refresh(item.target) }
    }
  }
}

/// 季面板和单集面板里的收藏按钮。失败原因写在按钮下面，面板会挡住页面上的通知。
struct SheetFavoriteButton: View {
  let favorites: MediaFavorites
  let itemID: FavoriteTarget
  /// 「这一季」或「这一集」。
  let target: String
  var librarySeason: Int?
  var refreshesOnAppear = true
  var replacing = false
  var allowsRemovingMissing = false
  var allowsAdding = true
  /// 需要默认聚焦时传入。
  var focus: FocusState<Bool>.Binding? = nil

  @State private var problem: String?

  var body: some View {
    // 条目不在媒体库时容器仍保留，下次打开面板还会重新读取。
    VStack(alignment: .leading, spacing: 12) {
      if let presentation = replacing
        ? MediaFavorites.Presentation(title: "", systemImage: AppSymbol.favorite, isLoading: true)
        : favorites.presentation(
          of: itemID, target: target, librarySeason: librarySeason, allowsRemovingMissing: allowsRemovingMissing,
          allowsAdding: allowsAdding) {
        SheetActionButton(
          title: presentation.title, systemImage: presentation.systemImage,
          loadingTitle: replacing ? "正在重新查找" : (favorites.isSaving(itemID) ? "正在保存" : "正在读取收藏状态"),
          isLoading: presentation.isLoading,
          focus: focus
        ) {
          problem = nil
          Task { problem = await favorites.perform(presentation, on: itemID) }
        }
      }
      if let problem {
        Text(problem)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .task(id: refreshesOnAppear && favorites.canPresent(itemID) ? itemID.requestID : nil) {
      guard refreshesOnAppear else { return }
      problem = nil
      if favorites.canPresent(itemID) { await favorites.refresh(itemID) }
    }
  }
}

/// 播放预热只关注卡片身份，收藏补查还要响应同一卡片的标记变化。
private struct FocusedFavoriteRequest: Equatable {
  let card: LibraryCardFocus
  let flag: Bool?
}

extension View {
  func prepareFocusedFavorite(_ focus: LibraryCardFocus?, using apiService: APIService) -> some View {
    let request = focus.map { FocusedFavoriteRequest(card: $0, flag: $0.item.favorite) }
    return task(id: request) { await focus?.prepareFavorite(using: apiService) }
  }
}

/// 仅在卡片标记不能确定收藏状态时，为聚焦项核对。
extension LibraryCardFocus {
  func favoriteTarget(using service: APIService) -> FavoriteTarget? {
    guard let origin, service.canUseFavorites,
      let owner = service.sessionScope.playbackCoordinator.favoriteCatalog?.server(named: server),
      owner.destination == origin, let target = item.favoriteTarget(on: server)?.bound(to: owner),
      service.canFavorite(target) else { return nil }
    return target
  }

  func prepareFavorite(using service: APIService) async {
    guard let target = favoriteTarget(using: service), target.cardFlag(item.favorite) == nil else { return }
    await service.sessionScope.favorites.refresh(target)
  }
}

struct MediaFavoriteMenuButton: View {
  @EnvironmentObject private var apiService: APIService
  @EnvironmentObject private var notifications: NotificationManager
  let card: LibraryCardFocus
  var continuing = false

  var body: some View {
    if let target = card.favoriteTarget(using: apiService) {
      let favorites = apiService.sessionScope.favorites
      let snapshot = card.item.favoriteSnapshot(continuing: continuing)
      let episode = snapshot.playbackKind == .episode
      if let action = favorites.presentation(of: target, target: episode ? "这一集" : "", listed: card.item.favorite) {
        Button {
          Task {
            guard card.favoriteTarget(using: apiService)?.requestID == target.requestID else { return }
            if let problem = await favorites.perform(action, on: target, card: snapshot) {
              notifications.show(message: problem, type: .error)
            }
          }
        } label: {
          Label(action.menuTitle(saving: favorites.isSaving(target), episode: episode), systemImage: action.systemImage)
        }
        .disabled(action.isLoading)
      }
    }
  }
}
