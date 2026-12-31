import Combine
import SwiftUI

extension WatchMarkPreview {
  var scopeName: String {
    switch detail.kind {
    case .series: "整剧"
    case .season: "本季"
    default: ""
    }
  }

  var confirmation: String {
    let title = detail.series_name?.nilIfBlank ?? detail.title
    var scope = "“\(target.item.server)”中的《\(title)》"
    if detail.kind == .movie, let year = detail.year?.value.nilIfBlank { scope += "（\(year)）" }
    if detail.kind == .season, let number = detail.season_number {
      scope += number == 0 ? "特别篇" : "第 \(number) 季"
    }
    if detail.kind == .episode, let episode = detail.episode_number {
      if let season = detail.season_number { scope += "第 \(season) 季" }
      scope += "第 \(episode) 集"
      if title != detail.title { scope += "《\(detail.title)》" }
    }
    if target.grouped { scope += "（按媒体库分季，可能与当前剧集组不同）" }
    if isBatch {
      scope += "，涉及当前账号可见的全部分集"
      if target.item.isLocal, let count = detail.episode_count, count > 0 { scope += "（共 \(count) 集）" }
    }
    return scope + (target.item.isLocal ? "。操作会清除续播进度。" : "。操作可能清除续播进度。")
  }
}

private struct WatchMarkAction {
  let title: String
  let icon: String
  let busy: Bool
  let perform: () -> Void

  init(kind: WatchMarkTarget.Kind, played: Bool?, busy: Bool, perform: @escaping () -> Void) {
    let scope: String = switch kind {
    case .series: "整剧"
    case .season: "本季"
    default: ""
    }
    title = played.map { scope + ($0 ? "标为未看" : "标为已看") } ?? "标记" + scope + "观看状态…"
    icon = played == true ? AppSymbol.watched : AppSymbol.unwatched
    self.busy = busy
    self.perform = perform
  }
}

/// 一次交互只对所在页面的本次选择有效。切走后即使再次选回同一文件，也不能由旧操作更新面板。
@MainActor @Observable
final class WatchMarkInteraction {
  nonisolated deinit {}

  private var current: WatchMarkTarget?
  private(set) var loaded: WatchMarkPreview?
  var pending: WatchMarkPreview?
  var problem: String?
  private(set) var refresh = 0
  private var refreshing = false
  private var operation: UUID?
  @ObservationIgnored private var task: Task<Void, Never>?
  var busy: Bool { operation != nil || refreshing }

  func select(_ item: WatchMarkTarget?) {
    guard current != item else { return }
    task?.cancel()
    task = nil
    operation = nil
    current = item
    loaded = nil
    pending = nil
    problem = nil
    refreshing = false
  }

  func load(_ item: WatchMarkTarget, using marks: ManualWatchMarks, revision: Int) async {
    guard current == item, revision == refresh, !Task.isCancelled else { return }
    let preview = try? await SessionOperation.$isBackground.withValue(true) { try await marks.read(item) }
    guard !Task.isCancelled, current == item, revision == refresh, marks.bound(item) == item else { return }
    loaded = preview
    refreshing = false
  }

  func changed(_ change: WatchStateChange) {
    guard let target = current, change.serverName == nil || change.serverName == target.item.server else { return }
    let ids = [target.item.itemID, target.primaryItem, target.parent].compactMap { $0 }
      .map { target.item.serverType?.playbackItemID($0) ?? $0 }
    guard change == .unknown || !change.itemIDs.isDisjoint(with: ids)
      || loaded.map({ !change.itemIDs.isDisjoint(with: $0.change.itemIDs) }) == true else { return }
    reload()
  }

  private func reload() {
    pending = nil
    loaded = nil
    refreshing = true
    refresh += 1
  }

  func activate(
    _ item: WatchMarkTarget, displayed: WatchMarkPreview?, played: Bool?, using marks: ManualWatchMarks,
    didSave: @escaping () -> Void
  ) {
    guard current == item, marks.bound(item) == item, !busy, !marks.isSaving(item), pending == nil else { return }
    if let displayed {
      guard displayed == loaded else { return }
      if displayed.requiresConfirmation { pending = displayed }
      else { save(displayed, played: !displayed.detail.played, using: marks, didSave: didSave) }
    } else {
      perform(item, preview: nil, desired: played.map { !$0 }, using: marks, didSave: didSave)
    }
  }

  func save(_ preview: WatchMarkPreview, played: Bool, using marks: ManualWatchMarks, didSave: @escaping () -> Void) {
    guard current == preview.target, marks.bound(preview.target) == preview.target, !busy else { return }
    perform(preview.target, preview: preview, desired: played, using: marks, didSave: didSave)
  }

  private func perform(
    _ item: WatchMarkTarget, preview: WatchMarkPreview?, desired: Bool?, using marks: ManualWatchMarks,
    didSave: @escaping () -> Void
  ) {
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
        let checked: WatchMarkPreview
        if let preview { checked = preview }
        else {
          // 卡片只在按下时核对，不随焦点移动逐个请求详情。
          checked = try await marks.read(item)
          guard isCurrent() else { return }
          if checked.requiresConfirmation || desired != !checked.detail.played {
            pending = checked
            return
          }
        }
        guard let desired else { return }
        try await marks.save(checked, played: desired) {
          guard isCurrent() else { throw CancellationError() }
          // 发出 POST 后由会话接收回执。离开页面只撤销 UI 发布权。
          task = nil
          sent = true
        }
        guard isCurrent() else { return }
        didSave()
      } catch {
        guard isCurrent(), sent || !(error is CancellationError) else { return }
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

/// 确认框由页面上的控件持有，不能挂在选择后就会销毁的长按菜单上。
private struct WatchMarkControl<Content: View>: View {
  let marks: ManualWatchMarks
  let target: WatchMarkTarget?
  var active = true
  var menu = false
  var listed: Bool?
  var didSave: () -> Void = {}
  @ViewBuilder var content: (WatchMarkAction?) -> Content

  @Environment(\.scenePhase) private var scenePhase
  @State private var interaction = WatchMarkInteraction()

  private struct Request: Equatable {
    let target: WatchMarkTarget?
    let refresh: Int
  }

  private func action(for item: WatchMarkTarget) -> WatchMarkAction {
    let saved = !menu && interaction.loaded?.target == item ? interaction.loaded : nil
    let choose = menu ? item.continuing || item.kind == .series || item.kind == .season : saved?.offersReset == true
    let played = choose ? nil : (menu ? listed : saved?.detail.played)
    return WatchMarkAction(kind: item.kind, played: played, busy: interaction.busy || marks.isSaving(item)) {
      interaction.activate(item, displayed: saved, played: played, using: marks, didSave: didSave)
    }
  }

  private var control: some View {
    let bound = marks.bound(target)
    let current = active && scenePhase == .active ? bound : nil
    let request = Request(target: current, refresh: interaction.refresh)
    let updates = !menu && current != nil ? marks.coordinator?.watchStateUpdates.eraseToAnyPublisher() : nil
    return content(bound.map(action))
      .onChange(of: current, initial: true) { _, value in interaction.select(value) }
      .onDisappear { interaction.select(nil) }
      .task(id: request) {
        guard !Task.isCancelled else { return }
        // 首次显示或目录晚到时，读取不依赖 onChange 与 task 的执行顺序。
        interaction.select(current)
        guard !menu, let current else { return }
        await interaction.load(current, using: marks, revision: request.refresh)
      }
      .onReceive(updates ?? Combine.Empty<WatchStateChange, Never>().eraseToAnyPublisher()) { change in
        interaction.changed(change)
      }
  }

  var body: some View {
    control.alert("确认修改观看状态",
      isPresented: Binding(get: { interaction.pending != nil }, set: { if !$0 { interaction.pending = nil } }),
      presenting: interaction.pending
    ) { preview in
      Button(preview.scopeName + (preview.detail.played ? "标为未看" : "标为已看")) {
        interaction.save(preview, played: !preview.detail.played, using: marks, didSave: didSave)
      }
      if preview.offersReset {
        Button(preview.scopeName + "标为未看") { interaction.save(preview, played: false, using: marks, didSave: didSave) }
      }
      Button("取消", role: .cancel) {}
    } message: { preview in
      Text(preview.confirmation)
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
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    WatchMarkControl(marks: marks, target: target, active: !disabled, didSave: { if !compact { dismiss() } }) { action in
      if let action {
        if compact {
          Button(action: action.perform) {
            LoadingIcon(systemImage: action.icon, isLoading: action.busy)
              .foregroundStyle(.primary)
          }
          .buttonBorderShape(.circle)
          .disabled(disabled)
          .accessibilityLabel(action.title)
          .accessibilityValue(action.busy ? "正在保存" : target.item.server)
        } else {
          SheetActionButton(title: action.title, systemImage: action.icon, loadingTitle: "正在核对观看状态",
            isLoading: action.busy, isDisabled: disabled, action: action.perform)
        }
      }
    }
  }
}

/// 剧集栏的整季入口独立于订阅权限，只在按下时读取观看状态。
struct SeasonWatchMarkButton: View {
  let marks: ManualWatchMarks
  let target: WatchMarkTarget
  let active: Bool

  var body: some View {
    WatchMarkControl(marks: marks, target: target, active: active, menu: true) { action in
      if let action {
        Button(action: action.perform) {
          Label("本季已看 / 未看", systemImage: AppSymbol.watched)
        }
        .disabled(!active || action.busy)
        .accessibilityLabel(action.title)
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
    return WatchMarkControl(marks: api.sessionScope.watchMarks, target: target, active: active, menu: true,
      listed: card.item.played ?? (continuing ? false : nil)
    ) { action in
      self.contextMenu {
        if let action {
          Button(action: action.perform) { Label(action.title, systemImage: action.icon) }
            .disabled(action.busy)
        }
        items()
      }
    }
  }
}
