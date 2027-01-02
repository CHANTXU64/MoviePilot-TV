import SwiftUI

/// 直播页和设置页的「直播源」：选直播从哪里来，填地址或选服务器。
struct LiveTVSourceSheet: View {
  let store: LiveTVStore
  let apiService: APIService

  @Environment(\.dismiss) private var dismiss
  @State private var kind: LiveTVSource.Kind
  // 每种来源各留一份，来回切换不会丢掉填好的。
  @State private var playlist = LiveTVPlaylistAddress()
  @State private var embyServer = ""
  @State private var dispatcharr = DispatcharrServer()
  /// MoviePilot 里的 Emby。nil 表示还没读到。
  @State private var embyServers: [String]?
  @State private var embyError: String?
  @State private var saveError: String?
  @State private var saving: Task<Void, Never>?
  @State private var confirmsRemoval = false
  @FocusState private var isPrimaryFocused: Bool

  init(store: LiveTVStore, apiService: APIService) {
    self.store = store
    self.apiService = apiService
    _kind = State(initialValue: store.source?.kind ?? .playlist)
    switch store.source {
    case .playlist(let address): _playlist = State(initialValue: address)
    case .emby(let server): _embyServer = State(initialValue: server)
    case .dispatcharr(let server): _dispatcharr = State(initialValue: DispatcharrServer(address: server.address))
    case nil: break
    }
  }

  private var draft: LiveTVSource {
    switch kind {
    case .playlist: .playlist(playlist)
    case .emby: .emby(server: embyServer)
    case .dispatcharr: .dispatcharr(dispatcharr.resolved(using: store.source))
    }
  }

  private var isFilled: Bool {
    switch kind {
    case .playlist: playlist.playlist.nilIfBlank != nil
    case .emby: !embyServer.isEmpty
    case .dispatcharr: dispatcharr.baseURL != nil && !dispatcharr.resolved(using: store.source).apiKey.isEmpty
    }
  }

  private var explanation: String {
    switch kind {
    case .playlist: "填写包含频道列表的 M3U 地址。播放列表自带节目单时，节目单地址可以不填。"
    case .emby: "观看 Emby 里的直播频道，服务器需要开通 Emby Premiere。"
    case .dispatcharr: "填写 Dispatcharr 的地址，比如 192.168.1.2:9191。API Key 在 Dispatcharr 网页的用户设置里生成。"
    }
  }

  private var isChanged: Bool { draft != store.source }
  private var shouldConnect: Bool { isChanged || kind == .emby }
  private var isBusy: Bool { saving != nil || (!isChanged && store.isRefreshing) }

  var body: some View {
    SheetCompactPanel {
      VStack(alignment: .leading, spacing: 8) {
        Text("直播源").font(.headline.bold())
        Text(explanation)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
      .padding(.bottom, 32)

      VStack(spacing: 20) {
        SheetPicker(
          title: "来源", selection: $kind,
          options: LiveTVSource.Kind.allCases.map { PickerOption(title: $0.title, value: $0) })
        switch kind {
        case .playlist:
          SheetInlineTextField(title: "播放列表地址", text: $playlist.playlist, keyboardType: .URL)
          SheetInlineTextField(title: "节目单地址（可不填）", text: $playlist.guide, keyboardType: .URL)
        case .emby:
          SheetPicker(
            title: "服务器", selection: $embyServer,
            options: (embyServers ?? []).map { PickerOption(title: $0, value: $0) },
            unavailableMessage: embyServersMessage)
        case .dispatcharr:
          SheetInlineTextField(title: "地址", text: $dispatcharr.address, keyboardType: .URL)
          SecureField(
            dispatcharr.apiKey.isEmpty && !dispatcharr.resolved(using: store.source).apiKey.isEmpty
              ? "API Key（已保存，留空保留）" : "API Key",
            text: $dispatcharr.apiKey)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
        }
      }
      .disabled(saving != nil)
      .padding(.bottom, 32)

      if let status {
        Text(status)
          .font(.caption)
          .foregroundStyle(.secondary)
          .frame(maxWidth: .infinity)
          .padding(.bottom, 20)
      }
      SheetRetryingMessage(message: saveError ?? refreshError, isBusy: isBusy, retry: nil)

      VStack(spacing: 20) {
        SheetActionButton(
          title: isChanged ? "保存" : "立即更新", systemImage: isChanged ? AppSymbol.save : AppSymbol.retry,
          loadingTitle: "载入中", isLoading: isBusy,
          isDisabled: !isFilled,
          focus: $isPrimaryFocused
        ) {
          if shouldConnect { save() } else { Task { await store.refresh() } }
        }
        if store.isConfigured {
          SheetActionButton(
            title: "移除直播源", systemImage: AppSymbol.delete, loadingTitle: "", isLoading: false
          ) { confirmsRemoval = true }
          .disabled(saving != nil)
        }
      }
    }
    .task { await store.refreshIfNeeded() }
    .task(id: kind) { if kind == .emby { await loadEmbyServers() } }
    .onChange(of: draft) { saveError = nil }
    .onDisappear { saving?.cancel() }
    .alert("移除直播源？", isPresented: $confirmsRemoval) {
      Button("移除", role: .destructive) {
        if store.removeSource() { dismiss() }
        else { saveError = "未能清除 API Key，直播源未移除" }
      }
      Button("取消", role: .cancel) {}
    } message: {
      Text("收藏的频道会保留。")
    }
  }

  private var status: String? {
    guard !isChanged, !store.channels.isEmpty else { return nil }
    let now = Date()
    let withPrograms = store.channels.count { store.programs[$0.id]?.last.map { $0.end > now } == true }
    let coverage = switch withPrograms {
    case 0: "暂无节目信息"
    case store.channels.count: "都有节目信息"
    default: "其中 \(withPrograms) 个频道有节目信息"
    }
    let counts = "\(store.channels.count) 个频道，\(coverage)"
    return store.updatedAt.map { "\(counts) · \(LiveTVTimeText.dayAndClock($0)) 更新" } ?? counts
  }

  private var refreshError: String? {
    guard !isChanged else { return nil }
    return store.playlistError ?? store.guideError.map { "节目单没有载入：\($0)" }
  }

  private var embyServersMessage: String? {
    if let embyError { return embyError }
    guard let embyServers else { return "正在载入…" }
    return embyServers.isEmpty ? "MoviePilot 中没有启用的 Emby" : nil
  }

  private func loadEmbyServers() async {
    embyError = nil
    do {
      let catalog = try await apiService.sessionScope.playbackCoordinator.playbackServerCatalog(
        waitForConnections: false)
      let names = catalog.servers.filter { $0.isEnabled && $0.type.lowercased() == "emby" }.map(\.name)
      embyServers = names
      if embyServer.isEmpty, let first = names.first { embyServer = first }
    } catch {
      if !Task.isCancelled { embyError = LiveTVSourceError.message(for: error) }
    }
  }

  private func save() {
    guard saving == nil, isFilled else { return }
    saveError = nil
    let draft = draft
    saving = Task {
      do {
        _ = try await store.connect(draft)
        dismiss()
      } catch {
        if !Task.isCancelled {
          saveError = LiveTVSourceError.message(for: error)
        }
      }
      saving = nil
    }
  }
}
