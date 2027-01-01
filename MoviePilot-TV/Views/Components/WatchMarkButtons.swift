import Combine
import SwiftUI

struct WatchMarkAction {
  let kind: WatchMarkTarget.Kind
  let title: String
  let icon: String
  let busy: Bool
  /// 自动读取还没有结果。用户按下后的重读和保存不算。
  var isReading = false
  let perform: () -> Void

  var accessibilityLabel: String {
    switch kind {
    case .series: "整剧，" + title
    case .season: "本季，" + title
    default: title
    }
  }
}

/// 一次交互只对所在页面的本次选择有效。切走后即使再次选回同一文件，也不能由旧操作更新面板。
@MainActor @Observable
final class WatchMarkInteraction {
  nonisolated deinit {}

  private var current: WatchMarkTarget?
  private(set) var loaded: WatchMarkPreview?
  // 刷新观看状态时保留同一部剧的分季入口，直到新目录确认范围发生变化。
  private var seasonEntry: (series: WatchMarkTarget, season: WatchMarkTarget)?
  private var retryTarget: WatchMarkTarget?
  var problem: String?
  private(set) var refresh = 0
  private var refreshing = false
  private var operation: UUID?
  @ObservationIgnored private var task: Task<Void, Never>?
  var busy: Bool { operation != nil || refreshing }

  func separateSeason(for item: WatchMarkTarget?) -> WatchMarkTarget? {
    seasonEntry?.series == item ? seasonEntry?.season : nil
  }

  private func accept(_ preview: WatchMarkPreview) {
    loaded = preview
    retryTarget = nil
    seasonEntry = preview.separateSeason.map { (preview.target, $0) }
  }

  func select(_ item: WatchMarkTarget?, active: Bool = true) {
    if let loaded, loaded.target != item { self.loaded = nil }
    if let seasonEntry, seasonEntry.series != item { self.seasonEntry = nil }
    if retryTarget != item { retryTarget = nil }
    let selection = active ? item : nil
    guard current != selection else { return }
    task?.cancel()
    task = nil
    operation = nil
    current = selection
    problem = nil
    // 回到前台或返回本页时先沿用上次的状态，重读完再更新，不闪加载图标。写入前会重新核对，旧状态不会写错。
    refreshing = selection?.fromCard == false && loaded == nil
  }

  func load(_ item: WatchMarkTarget, using marks: ManualWatchMarks, revision: Int) async {
    guard current == item, revision == refresh, !Task.isCancelled else { return }
    let initial = revision == 0 && loaded == nil && retryTarget == nil
    let preview = try? await SessionOperation.$isBackground.withValue(true) {
      try await marks.read(item, for: initial ? .initialPreview : .preview)
    }
    guard !Task.isCancelled, current == item, revision == refresh, marks.bound(item) == item else { return }
    // 单季剧必须同时确认标记范围。目录失效时，重试也要从分季开始。
    if let preview {
      accept(preview)
    } else if loaded == nil || item.seriesScope != .whole {
      loaded = nil
      retryTarget = item
    }
    refreshing = false
  }

  func changed(_ change: WatchStateChange) {
    guard let target = current, change.serverName == nil || change.serverName == target.item.server else { return }
    let ids = [target.item.itemID, target.primaryItem, target.parent].compactMap { $0 }
      .map { target.item.serverType?.playbackItemID($0) ?? $0 }
    guard change == .unknown || !change.itemIDs.isDisjoint(with: ids)
      || loaded.map({ !change.itemIDs.isDisjoint(with: $0.change.itemIDs) }) == true else { return }
    guard change == .unknown else { return reload() }
    // 从后台回来时不知道有没有变，留着原来的状态重读。正在保存的操作自己会核对，完成后也会重读。
    guard operation == nil else { return }
    refreshing = loaded == nil
    refresh += 1
  }

  private func reload() {
    loaded = nil
    refreshing = true
    refresh += 1
  }

  /// 用按钮显示时的状态确定方向。卡片缺少观看记录时，仍可明确选择标为已看。
  func action(
    for item: WatchMarkTarget, listed: Bool? = nil, active: Bool = true, using marks: ManualWatchMarks,
    waitingForDetail: Bool = false, prepareSave: @escaping () -> (String) -> Void = { { _ in } }
  ) -> WatchMarkAction {
    let preview = loaded?.target == item ? loaded : nil
    let kind = item.seriesScope == .whole ? item.kind : (preview?.detail.kind ?? .unspecifiedTV)
    if !active && !item.fromCard && preview == nil {
      if retryTarget == item {
        return WatchMarkAction(kind: kind, title: "重新读取观看状态", icon: AppSymbol.retry, busy: false) {}
      }
      return WatchMarkAction(kind: kind, title: waitingForDetail ? "正在读取观看状态" : "观看状态不可用",
        icon: AppSymbol.unwatched, busy: waitingForDetail, isReading: waitingForDetail) {}
    }
    let saving = marks.isSaving(item)
    // 刚恢复的那一帧还没重新选中条目，已有状态就照常显示，不闪加载图标。
    if active && (busy || saving || (!item.fromCard && current != item && preview == nil)) {
      let reading = !saving && !item.fromCard && (current != item || preview == nil)
      return WatchMarkAction(kind: kind, title: reading ? "正在读取观看状态" : "正在保存观看状态",
        icon: AppSymbol.unwatched, busy: true, isReading: reading && operation == nil) {}
    }
    guard item.fromCard || preview != nil else {
      return WatchMarkAction(kind: kind, title: "重新读取观看状态", icon: AppSymbol.retry, busy: false) {
        self.perform(item, preview: nil, desired: nil, using: marks, didSave: { _ in })
      }
    }
    let desired = item.fromCard ? listed != true : preview?.detail.played != true
    return WatchMarkAction(kind: kind, title: desired ? "标为已看" : "标为未看",
      icon: desired ? AppSymbol.unwatched : AppSymbol.watched, busy: false) {
      guard active else { return }
      self.perform(item, preview: preview, desired: desired, using: marks, didSave: prepareSave())
    }
  }

  /// 图标看不出改的是整部剧还是一季，提示里说清范围。
  static func savedMessage(_ kind: WatchMarkTarget.Kind, played: Bool) -> String {
    let scope = switch kind {
    case .series: "整剧"
    case .season: "本季"
    default: ""
    }
    return scope + (played ? "已标为已看" : "已标为未看")
  }

  private func perform(
    _ item: WatchMarkTarget, preview: WatchMarkPreview?, desired: Bool?, using marks: ManualWatchMarks,
    didSave: @escaping (_ result: String) -> Void
  ) {
    guard current == item, marks.bound(item) == item, preview == loaded, !busy, !marks.isSaving(item) else { return }
    let revision = refresh
    let id = UUID()
    operation = id
    task = Task {
      @MainActor func isCurrent() -> Bool {
        operation == id && !Task.isCancelled && current == item && marks.bound(item) == item
      }
      defer {
        if operation == id {
          task = nil
          operation = nil
        }
      }
      guard isCurrent() else { return }
      var sent = false
      do {
        // 重试只恢复当前按钮的状态，不能替用户决定写入方向。
        guard let desired else {
          let checked = try await marks.read(item, for: .retry)
          guard isCurrent(), revision == refresh else { return }
          accept(checked)
          return
        }
        let checked: WatchMarkPreview
        if let preview { checked = preview }
        else {
          // 卡片只在按下时核对，不随焦点移动逐个请求详情。
          checked = try await marks.read(item)
          guard isCurrent() else { return }
          if checked.detail.played == desired {
            marks.coordinator?.refreshWatchMark(checked.change)
            return
          }
        }
        try await marks.save(checked, played: desired) {
          guard isCurrent(), revision == refresh else { throw CancellationError() }
          // 发出 POST 后由会话接收回执。离开页面只撤销 UI 发布权。
          task = nil
          sent = true
        }
        guard isCurrent() else { return }
        didSave(Self.savedMessage(checked.detail.kind ?? item.kind, played: desired))
      } catch {
        guard isCurrent(), sent || (revision == refresh && !(error is CancellationError)) else { return }
        if !sent && loaded != nil { reload() }
        if case APIError.confirmedForbidden = error {
          problem = "当前账号没有修改权限，请检查 MoviePilot 中的媒体服务器账号绑定"
        } else if case APIError.requestRejected(let reason) = error {
          problem = reason
        } else if sent {
          problem = APIError.failureText(error, fallback: "未能确认观看状态，请刷新后核对")
        } else if let failure = error as? MediaServerError {
          problem = failure.localizedDescription
        } else if let failure = error as? PlaybackError {
          switch failure {
          case .server, .episodeUnavailable, .unsupported:
            problem = "媒体服务器未能提供可核对的版本，请重新选择"
          default:
            problem = failure.localizedDescription
          }
        } else if (error as? APIError)?.isNotFound == true {
          problem = "找不到媒体库条目，请刷新后重新选择"
        } else {
          problem = APIError.readFailureText(error, fallback: "无法核对观看状态，请检查媒体库条目和账号绑定")
        }
      }
    }
  }
}

#if TESTING
nonisolated struct WatchMarkLabelKey: PreferenceKey {
  static let defaultValue: String? = nil
  static func reduce(value: inout String?, nextValue: () -> String?) { value = nextValue() ?? value }
}
#endif

/// 操作与错误提示由页面持有，长按菜单关闭后仍可处理回执。
private struct WatchMarkControl<Content: View>: View {
  let marks: ManualWatchMarks
  let target: WatchMarkTarget?
  var active = true
  var listed: Bool?
  var waitingForDetail = false
  var sharedInteraction: WatchMarkInteraction?
  var prepareSave: () -> (String) -> Void = { { _ in } }
  @ViewBuilder var content: (WatchMarkAction?) -> Content

  @Environment(\.scenePhase) private var scenePhase
  @State private var localInteraction = WatchMarkInteraction()

  private struct Request: Equatable {
    let target: WatchMarkTarget?
    let active: Bool
    let refresh: Int
  }

  var body: some View {
    let interaction = sharedInteraction ?? localInteraction
    let bound = marks.bound(target)
    let enabled = active && scenePhase == .active
    let request = Request(target: bound, active: enabled, refresh: interaction.refresh)
    let updates = enabled && bound?.fromCard == false ? marks.coordinator?.watchStateUpdates.eraseToAnyPublisher() : nil
    let action = bound.map {
      interaction.action(for: $0, listed: listed, active: enabled, using: marks,
        waitingForDetail: waitingForDetail && scenePhase == .active, prepareSave: prepareSave)
    }
    return content(action)
      #if TESTING
      .preference(key: WatchMarkLabelKey.self, value: action?.accessibilityLabel)
      #endif
      .onChange(of: request, initial: true) { interaction.select(bound, active: enabled) }
      .onDisappear { interaction.select(bound, active: false) }
      .task(id: request) {
        guard !Task.isCancelled, enabled, let bound else { return }
        // 首次显示或目录晚到时，读取不依赖 onChange 与 task 的执行顺序。
        interaction.select(bound)
        guard !bound.fromCard else { return }
        await interaction.load(bound, using: marks, revision: request.refresh)
      }
      .onReceive(updates ?? Combine.Empty<WatchStateChange, Never>().eraseToAnyPublisher()) { change in
        interaction.changed(change)
      }
      .alert("观看状态", isPresented: Binding(
        get: { interaction.problem != nil }, set: { if !$0 { interaction.problem = nil } })
      ) {
        Button("好", role: .cancel) {}
      } message: { Text(interaction.problem ?? "") }
  }
}

struct WatchMarkButton: View {
  let marks: ManualWatchMarks
  let target: WatchMarkTarget
  var compact = false
  var disabled = false
  /// 还不能确定要标记哪个条目：先占住位置，不读观看状态。
  var waitingForDetail = false
  /// 详情加载失败，不会再读观看状态：留在原处灰着，不转圈。
  var unavailable = false
  var sharedInteraction: WatchMarkInteraction?
  /// 按下时捕获本次操作的导航来源，保存结束后仍在原页才提示。
  var prepareSave: () -> (String) -> Void = { { _ in } }
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    WatchMarkControl(marks: marks, target: target, active: !disabled && !unavailable && !waitingForDetail,
      waitingForDetail: waitingForDetail && !unavailable, sharedInteraction: sharedInteraction,
      prepareSave: { compact ? prepareSave() : { _ in dismiss() } }
    ) { action in
      if let action {
        if compact {
          Button(action: action.perform) {
            LoadingIcon(systemImage: action.icon, isLoading: action.busy && !unavailable)
              .foregroundStyle(.primary)
              .opacity(unavailable ? 0.35 : 1)
          }
          .buttonBorderShape(.circle)
          .disabled(disabled || unavailable)
          .accessibilityLabel(unavailable ? "观看状态不可用" : action.accessibilityLabel)
          .accessibilityValue(target.item.server)
        } else {
          // 面板里的按钮先占住位置，读到观看状态后再变亮。
          let isWaiting = action.isReading || waitingForDetail
          SheetActionButton(title: action.isReading ? "标为已看" : action.title, systemImage: action.icon,
            loadingTitle: action.title, isLoading: action.busy && !isWaiting, isWaiting: isWaiting,
            isDisabled: disabled, action: action.perform)
            .accessibilityLabel(action.accessibilityLabel)
        }
      }
    }
  }
}

/// 剧集栏的整季入口独立于订阅权限，显示当前季可执行的动作。
struct SeasonWatchMarkButton: View {
  let marks: ManualWatchMarks
  let target: WatchMarkTarget
  let active: Bool

  var body: some View {
    WatchMarkControl(marks: marks, target: target, active: active) { action in
      if let action {
        Button(action: action.perform) {
          Label {
            Text(action.title)
          } icon: {
            LoadingIcon(systemImage: action.icon, isLoading: action.busy)
          }
        }
        .disabled(!active)
        .accessibilityLabel(action.accessibilityLabel)
      }
    }
  }
}

extension View {
  func watchMarkMenu<MenuItems: View>(
    _ card: LibraryCardFocus, api: APIService, active: Bool, continuing: Bool = false,
    @ViewBuilder items: @escaping () -> MenuItems
  ) -> some View {
    let target = WatchMarkTarget.card(card, continuing: continuing)
    return WatchMarkControl(marks: api.sessionScope.watchMarks, target: target, active: active,
      listed: card.item.played
    ) { action in
      self.contextMenu {
        if let action {
          Button(action: action.perform) { Label(action.title, systemImage: action.icon) }
            .disabled(action.busy)
            .accessibilityLabel(action.accessibilityLabel)
        }
        items()
      }
    }
  }
}
