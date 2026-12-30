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

/// 确认框由页面上的控件持有，不能挂在选择后就会销毁的长按菜单上。
private struct WatchMarkControl<Content: View>: View {
  let marks: ManualWatchMarks
  let target: WatchMarkTarget?
  var menu = false
  var listed: Bool?
  var didSave: () -> Void = {}
  @ViewBuilder var content: (WatchMarkAction?) -> Content

  @State private var loaded: WatchMarkPreview?
  @State private var pending: WatchMarkPreview?
  @State private var problem: String?
  @State private var working = false
  @State private var refresh = 0
  @State private var current: WatchMarkTarget?

  private struct Request: Equatable {
    let target: WatchMarkTarget?
    let refresh: Int
  }

  private var updates: AnyPublisher<WatchStateChange, Never> {
    guard !menu, let coordinator = marks.coordinator else { return Combine.Empty<WatchStateChange, Never>().eraseToAnyPublisher() }
    return coordinator.watchStateUpdates.eraseToAnyPublisher()
  }

  private func action(for item: WatchMarkTarget) -> WatchMarkAction {
    let saved = !menu && loaded?.target == item ? loaded : nil
    let choose = menu ? item.continuing || item.kind == .series || item.kind == .season : saved?.offersReset == true
    let played = choose ? nil : (menu ? listed : saved?.detail.played)
    return WatchMarkAction(kind: item.kind, played: played, busy: working || marks.isSaving(item)) {
      activate(item, displayed: saved, played: played)
    }
  }

  private var control: some View {
    let bound = marks.bound(target)
    let request = Request(target: bound, refresh: refresh)
    return content(bound.map(action))
    .onChange(of: bound, initial: true) { _, value in
      current = value
      loaded = nil
      pending = nil
      problem = nil
      working = false
    }
    .task(id: request) {
      guard !menu, let bound else { return }
      let preview = try? await SessionOperation.$isBackground.withValue(true) { try await marks.read(bound) }
      guard !Task.isCancelled, current == bound else { return }
      loaded = preview
    }
    .onReceive(updates) { change in
      guard !menu, let bound, change.serverName == nil || change.serverName == bound.item.server else { return }
      refresh += 1
    }
  }

  var body: some View {
    control.alert("确认修改观看状态", isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
      presenting: pending
    ) { preview in
      Button(preview.scopeName + (preview.detail.played ? "标为未看" : "标为已看")) {
        save(preview, played: !preview.detail.played)
      }
      if preview.offersReset {
        Button(preview.scopeName + "标为未看") { save(preview, played: false) }
      }
      Button("取消", role: .cancel) {}
    } message: { preview in
      Text(preview.confirmation)
    }
    .alert("观看状态", isPresented: Binding(get: { problem != nil }, set: { if !$0 { problem = nil } })) {
      Button("好", role: .cancel) {}
    } message: { Text(problem ?? "") }
  }

  private func activate(_ item: WatchMarkTarget, displayed: WatchMarkPreview?, played: Bool?) {
    guard current == item, !working, pending == nil, !marks.isSaving(item) else { return }
    if let displayed {
      if displayed.requiresConfirmation { pending = displayed }
      else { save(displayed, played: !displayed.detail.played) }
      return
    }
    // 卡片只在按下时核对，不随焦点移动逐个请求详情。
    working = true
    Task {
      do {
        let preview = try await marks.read(item)
        guard current == item else { return }
        working = false
        loaded = preview
        if !preview.requiresConfirmation, let played, played == preview.detail.played {
          save(preview, played: !played)
        } else {
          pending = preview
        }
      } catch {
        guard current == item else { return }
        working = false
        if case APIError.requestRejected(let reason) = error { problem = reason }
        else { problem = "无法核对观看状态，请检查媒体库条目和账号绑定" }
      }
    }
  }

  private func save(_ preview: WatchMarkPreview, played: Bool) {
    guard !working, current == preview.target else { return }
    working = true
    Task {
      defer { if current == preview.target { working = false } }
      do {
        try await marks.save(preview, played: played)
        guard current == preview.target else { return }
        didSave()
      } catch {
        guard current == preview.target else { return }
        refresh += 1
        if case APIError.confirmedForbidden = error {
          problem = "当前账号没有修改权限，请检查 MoviePilot 中的媒体服务器账号绑定"
        } else {
          problem = APIError.failureText(error, fallback: "未能确认观看状态，请刷新后核对")
        }
      }
    }
  }
}

struct WatchMarkButton: View {
  let marks: ManualWatchMarks
  let target: WatchMarkTarget
  var compact = false
  var disabled = false
  @Environment(\.dismiss) private var dismiss

  var body: some View {
    WatchMarkControl(marks: marks, target: target, didSave: { if !compact { dismiss() } }) { action in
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

  var body: some View {
    WatchMarkControl(marks: marks, target: target, menu: true) { action in
      if let action {
        Button(action: action.perform) {
          Label("本季已看 / 未看", systemImage: AppSymbol.watched)
        }
        .disabled(action.busy)
        .accessibilityLabel(action.title)
      }
    }
  }
}

extension View {
  func watchMarkMenu<MenuItems: View>(
    _ card: LibraryCardFocus, api: APIService, continuing: Bool = false, @ViewBuilder items: @escaping () -> MenuItems
  ) -> some View {
    let target = WatchMarkTarget.card(card, continuing: continuing)
    return WatchMarkControl(marks: api.sessionScope.watchMarks, target: target, menu: true,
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
