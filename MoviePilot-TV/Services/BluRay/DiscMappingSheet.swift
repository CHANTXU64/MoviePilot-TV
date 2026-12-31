import Combine
import SwiftUI

/// 设置页「蓝光原盘查找按钮」一行。「自动」后面写现在的结果，媒体库的接入方式变了跟着更新。
struct DiscSearchModeMenu<Label: View>: View {
  let title: String
  private let coordinator: PlaybackCoordinator
  @ViewBuilder private let label: (String) -> Label
  @AppStorage(PlaybackPreferences.discSearchModeKey) private var mode = PlaybackPreferences.DiscSearchMode.automatic
  @State private var automaticIsOn: Bool

  init(title: String, coordinator: PlaybackCoordinator, @ViewBuilder label: @escaping (String) -> Label) {
    self.title = title
    self.coordinator = coordinator
    self.label = label
    _automaticIsOn = State(initialValue: coordinator.discSearch.hasMoviePilotLibrary)
  }

  var body: some View {
    Menu {
      Picker(title, selection: $mode) {
        ForEach(PlaybackPreferences.DiscSearchMode.allCases, id: \.self) { mode in
          Text(mode.title(automaticIsOn: automaticIsOn)).tag(mode)
        }
      }
      .pickerStyle(.inline)
    } label: {
      label(mode.title(automaticIsOn: automaticIsOn))
    }
    .menuOrder(.fixed)
    .onChange(of: mode) { coordinator.discSearch.changes.send() }
    .onReceive(coordinator.discSearch.changes) { automaticIsOn = coordinator.discSearch.hasMoviePilotLibrary }
    // 还没打开过首页或详情页时，先读一次服务器列表才知道「自动」现在是开还是关。
    .task { _ = try? await coordinator.playbackServerCatalog(waitForConnections: false) }
  }
}

/// 设置页「蓝光目录映射」：自动对应不对时，由管理员手动指定。左边是已添加的，右边添加，改动立即保存。
struct DiscMappingSheet: View {
  @ObservedObject var api: APIService
  @State private var settings = DiscSettings()
  @State private var servers: [String] = []
  @State private var server = ""
  @State private var from = ""
  @State private var to = ""
  /// 保存或读取失败的原因。成功时列表已经变了，不另外提示。
  @State private var problem: String?
  @State private var phase = Phase.loading
  @State private var deleting: DiscMapping?
  @State private var retry = 0
  @FocusState private var isServerFocused: Bool

  private enum Phase { case loading, loaded, failed }

  private struct LoadKey: Equatable {
    let account: String?
    let admin: Bool
    let canRead: Bool
    let retry: Int
  }
  @State private var loadedKey: LoadKey?
  private var loadKey: LoadKey {
    LoadKey(account: api.discAccount, admin: admin, canRead: api.canReadLocalDisc, retry: retry)
  }

  private var admin: Bool { api.canRequestSuperUserEndpoints && api.canReadLocalDisc }

  var body: some View {
    // 尺寸和 `SheetQuickPanel` 一样。左栏也能聚焦，两栏都撑满高度，长短不一时仍能左右移动。
    HStack(alignment: .top, spacing: 56) {
      overview
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .focusSection()
      VStack(spacing: 0) { form }
        .frame(width: 600)
        .frame(maxHeight: .infinity, alignment: .top)
        .focusSection()
    }
    .fixedSize(horizontal: false, vertical: true)
    .padding(.horizontal, 56)
    .padding(.vertical, 52)
    .frame(width: 1400, alignment: .topLeading)
    .applySheetStyles()
    .defaultFocus($isServerFocused, true)
    .onReceive(api.automaticWriteConditionsChanged) {
      if loadedKey != loadKey { loadedKey = loadKey }
    }
    .task(id: loadedKey ?? loadKey) { await load() }
    .onChange(of: loadKey) { _, key in loadedKey = key }
    .alert("删除这条目录映射？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
      presenting: deleting) { rule in
      Button("删除", role: .destructive) { update { $0.mappings.removeAll { $0 == rule } } }
      Button("取消", role: .cancel) {}
    } message: { rule in
      Text("\(rule.server)\n\(rule.source) → \(rule.destination)")
    }
  }

  private var overview: some View {
    VStack(alignment: .leading, spacing: 32) {
      VStack(alignment: .leading, spacing: 12) {
        Text("蓝光目录映射")
          .font(.headline.bold())
        Text("媒体服务器和 MoviePilot 的目录会自动对应，找不到原盘或对应错了才需要添加。例如同一个文件夹，在媒体服务器里是 /media/movies，在 MoviePilot 里是 /data/movies。")
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      if settings.mappings.isEmpty {
        Text("还没有添加映射")
          .font(.caption)
          .foregroundStyle(.secondary)
      } else {
        // 放得下时不套滚动视图，聚焦放大的行不会被裁掉。
        ViewThatFits(in: .vertical) {
          mappings
          ScrollView {
            mappings.padding(24)
          }
          .padding(.horizontal, -24)
        }
        .frame(maxHeight: 560, alignment: .top)
      }
    }
  }

  private var mappings: some View {
    VStack(spacing: 18) {
      ForEach(settings.mappings, id: \.self) { rule in
        Button {
          deleting = rule
        } label: {
          HStack(spacing: 24) {
            VStack(alignment: .leading, spacing: 4) {
              Text(rule.server)
                .lineLimit(1)
              Text("\(rule.source) → \(rule.destination)")
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(2)
                .truncationMode(.middle)
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: AppSymbol.removeDiscMapping)
              .foregroundStyle(.secondary)
              .accessibilityHidden(true)
          }
        }
        .accessibilityHint("删除")
      }
    }
  }

  @ViewBuilder
  private var form: some View {
    if phase == .loaded, servers.isEmpty {
      Text("MoviePilot 里没有 Emby 或 Jellyfin，不需要添加目录映射。")
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
      SheetActionButton(title: "关闭", loadingTitle: "关闭", isLoading: false, closesSheet: true) {}
        .padding(.top, 28)
    } else {
      VStack(spacing: 18) {
        SheetPicker(
          title: "媒体服务器", selection: $server,
          options: servers.map { PickerOption(title: $0, value: $0) },
          unavailableMessage: phase == .loading ? "正在加载…" : phase == .failed ? "没能读取列表" : nil)
          .focused($isServerFocused)
        SheetInlineTextField(title: "媒体服务器目录", text: $from)
          .textInputAutocapitalization(.never).autocorrectionDisabled()
        SheetInlineTextField(title: "MoviePilot 目录", text: $to)
          .textInputAutocapitalization(.never).autocorrectionDisabled()
      }
      SheetRetryingMessage(
        message: problem, isBusy: phase == .loading, retry: phase == .failed ? { retry += 1 } : nil,
        spacingEdges: .top, spacing: 28
      ) {
        isServerFocused = true
      }
      SheetActionButton(
        title: "添加", systemImage: AppSymbol.addDiscMapping, loadingTitle: "加载中",
        isLoading: phase == .loading, isDisabled: phase == .failed, action: add)
        .padding(.top, 28)
    }
  }

  private func add() {
    guard let source = DiscPath(from), let target = DiscPath(to), servers.contains(server) else {
      problem = "两个目录都要填完整，以 / 开头"
      return
    }
    guard !settings.mappings.contains(where: { $0.server == server && $0.source == source.value }) else {
      problem = "这个媒体服务器目录已经添加过，要改请先删除原来的"
      return
    }
    if update({ $0.mappings.append(.init(server: server, source: source.value, destination: target.value)) }) {
      from = ""
      to = ""
    }
  }

  @discardableResult
  private func update(_ apply: (inout DiscSettings) -> Void) -> Bool {
    var next = settings
    apply(&next)
    guard admin, api.isValid, let identity = api.discAccount, next.account == identity,
      api.accountData.save(next, for: .bluRaySettings) else {
      problem = "没能保存，请确认当前账号仍在登录状态后重试"
      return false
    }
    settings = next
    problem = nil
    return true
  }

  private func load() async {
    phase = .loading
    servers = []
    server = ""
    problem = nil
    settings = api.verifiedDiscSettings
    guard admin else { return fail() }
    let snapshot = api.sessionSnapshot()
    do {
      let clients = try await api.fetchMediaServerClients()
      guard api.isSessionUnchanged(from: snapshot), !Task.isCancelled, admin else { return }
      let names = clients.filter { ["emby", "jellyfin"].contains($0.type.lowercased()) }.map(\.name)
      servers = names.filter { name in clients.filter { $0.name == name }.count == 1 }.sorted()
      server = servers.first ?? ""
      phase = .loaded
    } catch {
      guard api.isSessionUnchanged(from: snapshot), !Task.isCancelled else { return }
      fail()
    }
  }

  private func fail() {
    problem = "没能读取媒体服务器列表"
    phase = .failed
  }
}
