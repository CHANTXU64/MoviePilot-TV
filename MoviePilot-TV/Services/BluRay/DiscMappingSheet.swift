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
  static func directServers(in servers: [PlaybackServer]) -> [String] {
    Dictionary(grouping: servers, by: \.name).compactMap { name, entries in
      entries.count == 1 && entries.first?.access == .embyDirect ? name : nil
    }.sorted()
  }

  static func directoryChoices(_ libraries: [DiscLibrary]) -> [DiscPath] {
    Set(libraries.compactMap(\.root)).sorted { $0.value.utf8.lexicographicallyPrecedes($1.value.utf8) }
  }

  static func pathProblem(_ raw: String, field: String) -> String? {
    if raw.isEmpty { return "请填写\(field)" }
    if raw != raw.trimmingCharacters(in: .whitespacesAndNewlines) { return "\(field)首尾不能有空格或换行" }
    if raw.contains("\\") { return "\(field)请使用 / 分隔，不能使用反斜杠" }
    if !raw.hasPrefix("/") { return "\(field)要以 / 开头" }
    if raw.contains("//") { return "\(field)不能有连续的斜杠 //" }
    if raw.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }) { return "\(field)不能包含 . 或 .. 路径段" }
    if raw == "/" { return "\(field)请选择根目录下的文件夹" }
    return DiscPath(raw) == nil ? "\(field)包含无效字符" : nil
  }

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

/// 给目录按钮预留位置，列表返回时不挤动正在输入的路径。
struct DiscDirectoryMenu: View {
  let directories: [DiscPath]
  let choose: (DiscPath) -> Void

  var body: some View {
    Menu {
      ForEach(directories, id: \.self) { path in
        Button(path.value) { choose(path) }
      }
    } label: {
      Image(systemName: AppSymbol.discMappingDirectory)
    }
    .menuStyle(.button)
    .accessibilityLabel("选择 MoviePilot 媒体库目录")
    .disabled(directories.isEmpty)
    .accessibilityHidden(directories.isEmpty)
    .opacity(directories.isEmpty ? 0 : 1)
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
  private enum Check: Equatable { case checking, result(String) }
  @State private var checks: [DiscMapping: Check] = [:]
  @State private var directories: [DiscPath] = []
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
    HStack(alignment: .top, spacing: 32) {
      // 左栏整列滚动，边距在滚动内容里：映射多时在面板边缘截断，聚焦放大的行也不会被裁掉。
      ScrollView(.vertical, showsIndicators: false) {
        overview
          .padding(.leading, 56)
          .padding(.trailing, 24)
          .padding(.vertical, SheetPanelMetrics.verticalPadding)
      }
      .scrollBounceBehavior(.basedOnSize)
      .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
      .focusSection()
      VStack(spacing: 0) { form }
        .frame(width: 600)
        .padding(.vertical, SheetPanelMetrics.verticalPadding)
        .frame(maxHeight: .infinity, alignment: .top)
        .focusSection()
    }
    .padding(.trailing, 56)
    .frame(width: 1400, alignment: .topLeading)
    .sheetPanelHugsHeight()
    .applySheetStyles()
    .defaultFocus($isServerFocused, true)
    .onReceive(api.automaticWriteConditionsChanged) {
      if loadedKey != loadKey { loadedKey = loadKey }
    }
    .task(id: loadedKey ?? loadKey) { await load() }
    .background {
      // 检查只属于刚保存的规则，不随左栏滚动或重新布局重复发起。
      ForEach(settings.mappings.filter { checks[$0] == .checking }, id: \.self) { rule in
        Color.clear.task {
          guard admin, settings.account == api.discAccount else { return }
          let snapshot = api.sessionSnapshot()
          let warning = await rule.warning(using: api)
          guard !Task.isCancelled, api.isSessionUnchanged(from: snapshot), admin,
            settings.mappings.contains(rule) else { return }
          checks[rule] = .result(warning ?? "映射已保存，MoviePilot 目录可读取")
        }
      }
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
        Text("仅适用于 Emby 直连。找不到原盘或对应错了才需要添加。例如同一目录在 Emby 里是 /media/movies，在 MoviePilot 里是 /data/movies。")
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      if settings.mappings.isEmpty {
        Text("还没有添加映射")
          .font(.caption)
          .foregroundStyle(.secondary)
      } else {
        mappings
      }
    }
  }

  private var mappings: some View {
    VStack(spacing: 18) {
      ForEach(settings.mappings, id: \.self) { rule in
        Menu {
          Button("编辑") {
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
              if phase == .loaded && !servers.contains(rule.server) {
                Text("当前未使用 Emby 直连，映射未生效").font(.caption2)
              } else if let status = checks[rule] {
                switch status {
                case .checking: Text("已保存，正在检查 MoviePilot 目录…").font(.caption2)
                case .result(let text): Text(text).font(.caption2).fixedSize(horizontal: false, vertical: true)
                }
              }
            }
            .multilineTextAlignment(.leading)
            .frame(maxWidth: .infinity, alignment: .leading)
            Image(systemName: editing == rule ? AppSymbol.editDiscMapping : AppSymbol.menuDisclosure)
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
      Text(PlaybackPreferences.moviePilotOnly && api.backendVersion.supportsReading(InAppPlaybackAvailability.moviePilotMinimumVersion)
        ? "已开启“只使用 MoviePilot 播放”，目录映射暂不生效。已有设置会保留。"
        : "没有可直连的 Emby，请检查服务器配置和名称是否重复。经 MoviePilot 播放时无法获取服务器端的本地路径。")
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
      if let problem { SheetMessageBlock(message: problem).padding(.top, 20) }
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
        HStack(spacing: 16) {
          SheetInlineTextField(title: "MoviePilot 目录", text: $to)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
          DiscDirectoryMenu(directories: directories) { path in
            to = path.value
            problem = nil
          }
        }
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
    if let issue = DiscSettings.pathProblem(from, field: "媒体服务器目录")
      ?? DiscSettings.pathProblem(to, field: "MoviePilot 目录") {
      problem = issue
      return
    }
    guard let source = DiscPath(from), let target = DiscPath(to) else { return }
    let rule = DiscMapping(server: server, source: source.value, destination: target.value)
    guard let next = settings.saving(rule, replacing: editing) else {
      problem = "这个媒体服务器目录已经添加过，请在左侧选择对应的映射进行编辑"
      return
    }
    if update(next) {
      endEditing()
      checks[rule] = .checking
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
    checks = checks.filter { next.mappings.contains($0.key) }
    problem = nil
    return true
  }

  private func load() async {
    phase = .loading
    servers = []
    checks = [:]
    directories = []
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
      let catalog = try await api.sessionScope.playbackCoordinator.playbackServerCatalog(
        forceRefresh: retry > 0, waitForConnections: false)
      guard api.isSessionUnchanged(from: snapshot), !Task.isCancelled, admin else { return }
      servers = DiscSettings.directServers(in: catalog.servers)
      if !servers.contains(server), editing == nil { server = servers.first ?? "" }
      phase = .loaded
      guard !servers.isEmpty, let libraries = try? await api.discLibraries(),
        api.isSessionUnchanged(from: snapshot), !Task.isCancelled, admin else { return }
      directories = DiscSettings.directoryChoices(libraries)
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
