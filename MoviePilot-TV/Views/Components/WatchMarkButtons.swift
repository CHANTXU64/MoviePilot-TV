import Combine
import SwiftUI

struct WatchMarkAction {
  let desired: Bool
  let busy: Bool
  let perform: () -> Void

  var title: String { desired ? "标为已看" : "标为未看" }
  var icon: String { desired ? AppSymbol.unwatched : AppSymbol.watched }
}

/// 一次交互只对所在页面的本次选择有效。切走后即使再次选回同一文件，也不能由旧操作更新面板。
@MainActor @Observable
final class WatchMarkInteraction {
  nonisolated deinit {}

  private var current: WatchMarkTarget?
  private(set) var loaded: WatchMarkPreview?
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
    loaded = nil
    refreshing = true
    refresh += 1
  }

  /// 用按钮显示时的状态确定方向。卡片缺少观看记录时，仍可明确选择标为已看。
  func action(
    for item: WatchMarkTarget, listed: Bool? = nil, using marks: ManualWatchMarks,
    didSave: @escaping () -> Void = {}
  ) -> WatchMarkAction {
    let preview = loaded?.target == item ? loaded : nil
    let desired = (preview?.detail.played ?? listed) != true
    return WatchMarkAction(desired: desired, busy: busy || marks.isSaving(item)) {
      self.perform(item, preview: preview, desired: desired, using: marks, didSave: didSave)
    }
  }

  private func perform(
    _ item: WatchMarkTarget, preview: WatchMarkPreview?, desired: Bool, using marks: ManualWatchMarks,
    didSave: @escaping () -> Void
  ) {
    guard current == item, marks.bound(item) == item, !busy, !marks.isSaving(item) else { return }
    if let preview, preview != loaded { return }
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
          if checked.detail.played == desired {
            marks.coordinator?.refreshWatchMark(checked.change)
            return
          }
        }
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

/// 操作与错误提示由页面持有，长按菜单关闭后仍可处理回执。
private struct WatchMarkControl<Content: View>: View {
  let marks: ManualWatchMarks
  let target: WatchMarkTarget?
  var active = true
  var listed: Bool?
  var didSave: () -> Void = {}
  @ViewBuilder var content: (WatchMarkAction?) -> Content

  @Environment(\.scenePhase) private var scenePhase
  @State private var interaction = WatchMarkInteraction()

  private struct Request: Equatable {
    let target: WatchMarkTarget?
    let refresh: Int
  }

  var body: some View {
    let bound = marks.bound(target)
    let current = active && scenePhase == .active ? bound : nil
    let request = Request(target: current, refresh: interaction.refresh)
    let updates = current?.fromCard == false ? marks.coordinator?.watchStateUpdates.eraseToAnyPublisher() : nil
    let action = bound.map { interaction.action(for: $0, listed: listed, using: marks, didSave: didSave) }
    return content(action)
      .onChange(of: current, initial: true) { _, value in interaction.select(value) }
      .onDisappear { interaction.select(nil) }
      .task(id: request) {
        guard !Task.isCancelled else { return }
        // 首次显示或目录晚到时，读取不依赖 onChange 与 task 的执行顺序。
        interaction.select(current)
        guard let current, !current.fromCard else { return }
        await interaction.load(current, using: marks, revision: request.refresh)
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
            Text(action.busy ? "正在更新" : action.title)
          } icon: {
            LoadingIcon(systemImage: action.icon, isLoading: action.busy)
          }
        }
        .disabled(!active)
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
        }
        items()
      }
    }
  }
}
