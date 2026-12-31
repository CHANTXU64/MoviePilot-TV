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

extension DiscSettings {
  /// 编辑时原位替换，不能占用同一服务器上另一条映射的源目录。
  func saving(_ rule: DiscMapping, replacing original: DiscMapping?) -> Self? {
    guard !mappings.contains(where: {
      $0 != original && $0.server == rule.server && DiscPath($0.source) == DiscPath(rule.source)
    }) else { return nil }
    var next = self
    if let original {
      guard let index = mappings.firstIndex(of: original) else { return nil }
      next.mappings[index] = rule
    } else {
      next.mappings.append(rule)
    }
    return next
  }
}

extension DiscMapping {
  /// MP 对空目录和不存在的目录都可能返回空列表。只能判断目标能否列出内容。
  @MainActor func warning(using api: APIService) async -> String? {
    guard let path = DiscPath(destination) else { return DiscError.mapping.localizedDescription }
    let unreadable = "映射已保存，但暂时读不到 MoviePilot 目录，请检查路径或 NAS 连接。"
    guard let files = try? await api.localStorageItems(.directory(path), verified: false) else { return unreadable }
    if files.isEmpty { return "映射已保存。MoviePilot 目录为空或不存在，请核对路径。" }
    return files.contains { $0.storage == "local" && DiscPath($0.path)?.inside(path) == true } ? nil : unreadable
  }
}

/// 设置页「蓝光目录映射」：左边管理已有映射，右边添加或编辑。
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
  @State private var editing: DiscMapping?
  @State private var checking: DiscMapping?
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
    .task(id: checking) {
      guard let rule = checking, admin else { return }
      let snapshot = api.sessionSnapshot()
      let warning = await rule.warning(using: api)
      guard !Task.isCancelled, checking == rule, api.isSessionUnchanged(from: snapshot), admin else { return }
      checking = nil
      if problem == nil { problem = warning }
    }
    .onChange(of: loadKey) { _, key in loadedKey = key }
    .alert("删除这条目录映射？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
      presenting: deleting) { rule in
      Button("删除", role: .destructive) {
        var next = settings
        next.mappings.removeAll { $0 == rule }
        if update(next), editing == rule { endEditing() }
      }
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
        Menu {
          Button("编辑") {
            checking = nil
            problem = nil
            editing = rule
            server = rule.server
            from = rule.source
            to = rule.destination
            isServerFocused = true
          }
          .disabled(phase != .loaded || servers.isEmpty)
          Button(role: .destructive) { deleting = rule } label: {
            Label("删除", systemImage: AppSymbol.removeDiscMapping)
          }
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
            Image(systemName: editing == rule ? AppSymbol.save : AppSymbol.menuDisclosure)
              .foregroundStyle(.secondary)
              .accessibilityHidden(true)
          }
        }
        .menuStyle(.button)
        .accessibilityHint("编辑或删除")
      }
    }
  }

  @ViewBuilder
  private var form: some View {
    if phase == .loaded, servers.isEmpty {
      Text("没有可选的 Emby 或 Jellyfin，请检查 MoviePilot 中的媒体服务器配置和名称是否重复。")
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
        title: editing == nil ? "添加" : "保存", systemImage: editing == nil ? AppSymbol.addDiscMapping : AppSymbol.save,
        loadingTitle: "加载中", isLoading: phase == .loading, isDisabled: phase == .failed, action: save)
        .padding(.top, 28)
      if editing != nil {
        Button("取消编辑") { endEditing() }.padding(.top, 18)
      }
    }
  }

  private func endEditing() {
    editing = nil
    if !servers.contains(server) { server = servers.first ?? "" }
    from = ""
    to = ""
    problem = nil
  }

  private func save() {
    guard servers.contains(server) else {
      problem = "请重新选择媒体服务器"
      return
    }
    guard let source = DiscPath(from), let target = DiscPath(to) else {
      problem = "两个目录都要填完整，以 / 开头"
      return
    }
    let rule = DiscMapping(server: server, source: source.value, destination: target.value)
    guard let next = settings.saving(rule, replacing: editing) else {
      problem = "这个媒体服务器目录已经添加过，请在左侧选择对应的映射进行编辑"
      return
    }
    if update(next) {
      endEditing()
      checking = rule
    }
  }

  private func update(_ next: DiscSettings) -> Bool {
    guard admin, api.isValid, let identity = api.discAccount, next.account == identity,
      settings == api.verifiedDiscSettings,
      api.accountData.save(next, for: .bluRaySettings) else {
      problem = "没能保存，请确认当前账号仍在登录状态后重试"
      return false
    }
    settings = next
    checking = nil
    problem = nil
    return true
  }

  private func load() async {
    phase = .loading
    servers = []
    checking = nil
    deleting = nil
    if settings.account != api.discAccount || !admin {
      endEditing()
      server = ""
    }
    problem = nil
    settings = api.verifiedDiscSettings
    guard admin else { return fail() }
    let snapshot = api.sessionSnapshot()
    do {
      let clients = try await api.fetchMediaServerClients()
      guard api.isSessionUnchanged(from: snapshot), !Task.isCancelled, admin else { return }
      let names = clients.filter { ["emby", "jellyfin"].contains($0.type.lowercased()) }.map(\.name)
      servers = names.filter { name in clients.filter { $0.name == name }.count == 1 }.sorted()
      if !servers.contains(server), editing == nil { server = servers.first ?? "" }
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
