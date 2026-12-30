import Combine
import SwiftUI

/// 管理员可为特别的挂载方式覆盖自动匹配。
struct BluRaySettingsView: View {
  @ObservedObject var api: APIService
  @Environment(\.dismiss) private var dismiss
  @State private var settings = DiscSettings()
  @State private var servers: [String] = []
  @State private var server = ""
  @State private var from = ""
  @State private var to = ""
  @State private var message: String?
  @State private var loaded = false
  @State private var retry = 0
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
  @State private var hasMemory = false
  @Environment(\.accountBook) private var accountBook
  @AppStorage(PlaybackPreferences.discSearchModeKey) private var mode = PlaybackPreferences.DiscSearchMode.automatic

  private var sharesSettings: Bool { (accountBook?.accounts.count ?? 0) > 1 }

  static func searchDescription(shared: Bool) -> String {
    let text = "选择“自动”后，只要有媒体库通过 MoviePilot 中转，就会显示查找按钮。选择“隐藏”后，只显示媒体服务器已收录的原盘。"
    return shared ? text + "所有账号共用这项设置。" : text
  }

  private var admin: Bool { api.canRequestSuperUserEndpoints && api.canReadLocalDisc }

  var body: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 24) {
        Text("蓝光原盘").font(.title2.bold())
        Section {
          if api.canOfferDiscSearch {
            Picker(selection: $mode) {
              ForEach(PlaybackPreferences.DiscSearchMode.allCases, id: \.self) { Text($0.title).tag($0) }
            } label: {
              SettingTitle("查找蓝光原盘", isShared: sharesSettings)
            }
            .onChange(of: mode) {
              api.sessionScope.playbackCoordinator.discSearch.changes.send()
            }
            Text(Self.searchDescription(shared: sharesSettings))
              .fixedSize(horizontal: false, vertical: true)
          }
          Button("清除我的选盘记忆") {
            if api.accountData.save([DiscMemory](), for: .bluRayMemory),
              api.accountData.save([String: String](), for: .bluRayPlaylists),
              api.sessionScope.playbackCoordinator.discSearch.clearChoices(api) {
              hasMemory = false
              message = "已清除选盘记忆"
            } else {
              message = "无法清除，请核实当前账号"
            }
          }
          .disabled(!hasMemory)
        }
        if admin {
          mappings
        }
        if let message {
          Section {
            Text(message)
            if admin && !loaded { Button("重试") { retry += 1 } }
          }
        }
        SheetActionButton(title: "完成", loadingTitle: "完成", isLoading: false) { dismiss() }
      }
      .frame(width: 800, alignment: .leading)
      .padding(56)
      .applySheetStyles()
      .onReceive(api.automaticWriteConditionsChanged) {
        if loadedKey != loadKey { loadedKey = loadKey }
      }
      .task(id: loadedKey ?? loadKey) { await load() }
      .onChange(of: loadKey) { _, key in loadedKey = key }
    }
  }

  private var mappings: some View {
    VStack(alignment: .leading, spacing: 24) {
      Text("蓝光路径前缀映射").font(.headline)
      Text("播放时自动匹配挂载目录。仅在自动匹配有误时添加映射，优先使用最长的匹配路径。")
        .fixedSize(horizontal: false, vertical: true)
      ForEach(settings.mappings, id: \.self) { rule in
        Button(role: .destructive) {
          update { $0.mappings.removeAll { $0 == rule } }
        } label: {
          Label("移除 \(rule.server)  \(rule.source) → \(rule.destination)", systemImage: "minus.circle")
            .lineLimit(nil)
        }
      }
      if !servers.isEmpty {
        Picker("媒体服务器", selection: $server) {
          ForEach(servers, id: \.self) { name in Text(name).tag(name) }
        }
        SheetTextField(title: "媒体服务器目录", placeholder: "如 /media/movies", text: $from)
          .textInputAutocapitalization(.never).autocorrectionDisabled()
        SheetTextField(title: "MoviePilot 目录", placeholder: "如 /data/movies", text: $to)
          .textInputAutocapitalization(.never).autocorrectionDisabled()
        Button("添加映射") {
          guard let source = DiscPath(from), let target = DiscPath(to), servers.contains(server),
            !settings.mappings.contains(where: { $0.server == server && $0.source == source.value })
          else { message = "请检查绝对目录及重复的源目录"; return }
          if update({ $0.mappings.append(.init(server: server, source: source.value, destination: target.value)) }) {
            from = ""
            to = ""
          }
        }
      }
    }
  }

  @discardableResult
  private func update(_ apply: (inout DiscSettings) -> Void) -> Bool {
    var next = settings
    apply(&next)
    guard admin, api.isValid, let identity = api.discAccount, next.account == identity,
      api.accountData.save(next, for: .bluRaySettings) else {
      message = "设置保存失败，请核实当前账号"
      return false
    }
    settings = next
    message = "设置已保存"
    return true
  }

  private func load() async {
    loaded = false
    servers = []
    server = ""
    message = nil
    settings = api.verifiedDiscSettings
    hasMemory = api.sessionScope.playbackCoordinator.discSearch.hasChoices(api)
      || api.accountData.decoded([DiscMemory].self, for: .bluRayMemory)?.isEmpty == false
      || api.accountData.decoded([String: String].self, for: .bluRayPlaylists)?.isEmpty == false
    guard admin else { return }
    let snapshot = api.sessionSnapshot()
    do {
      let clients = try await api.fetchMediaServerClients()
      guard api.isSessionUnchanged(from: snapshot), !Task.isCancelled, admin else { return }
      let names = clients.filter { ["emby", "jellyfin"].contains($0.type.lowercased()) }.map(\.name)
      servers = names.filter { name in clients.filter { $0.name == name }.count == 1 }.sorted()
      server = servers.first ?? ""
      loaded = true
    } catch {
      guard api.isSessionUnchanged(from: snapshot), !Task.isCancelled else { return }
      message = "无法读取 MoviePilot 的服务器配置"
    }
  }
}

/// 详情页只把盘作为另一种播放选择，不替换媒体服务器的默认文件。
struct DiscSearch {
  let coordinator: PlaybackCoordinator
  let media: MediaInfo
  let episode: MoviePilotEpisode?
  let group: String?
  let available: DiscInventory?
  let viaServer: Bool
  /// 本人可直接使用查找结果。代读只提交当前服务器条目，目录核对留在播放准备中。
  let play: (DiscInventory?) -> Void

  init?(_ api: APIService, media: MediaInfo, episode: MoviePilotEpisode? = nil, group: String? = nil,
    available: DiscInventory?, hasServerItem: Bool = false, play: @escaping (DiscInventory?) -> Void) {
    coordinator = api.sessionScope.playbackCoordinator
    let local = api.canReadLocalDisc
    viaServer = !local || (episode != nil && hasServerItem)
    if !local {
      guard hasServerItem, coordinator.offersDiscSearch else { return nil }
    } else {
      guard available != nil || coordinator.offersDiscSearch,
        viaServer || DiscWork(media, season: episode?.seasonNumber, group: group) != nil else { return nil }
    }
    self.media = media
    self.episode = episode
    self.group = group
    self.available = local ? available : nil
    self.play = play
  }

  /// 首次查找和重新查找都沿用单集面板选中的服务器文件与编号。
  func startSearch() -> Bool {
    if viaServer { play(nil) }
    return !viaServer
  }
}

struct DiscSearchButton: View {
  let search: DiscSearch
  var compact = false
  @State private var running = false
  @State private var result: String?

  var body: some View {
    let available = compact ? nil : search.available
    Button {
      if running { running = false }
      else if let available { search.play(available) }
      else { running = search.startSearch() }
    } label: {
      Label {
        Text(running ? "取消查找" : available == nil ? searchTitle : "播放蓝光原盘")
      } icon: {
        if running { ProgressView().controlSize(.small) } else { Image(systemName: "opticaldisc") }
      }
    }
    .task(id: running) {
      guard running else { return }
      defer { if !Task.isCancelled { running = false } }
      await find()
    }
    .alert(result ?? "", isPresented: Binding(get: { result != nil }, set: { if !$0 { result = nil } })) {
      Button("好") { result = nil }
    }
    if available != nil, search.coordinator.offersDiscSearch {
      Button(searchTitle, systemImage: "arrow.clockwise") {
        running = search.startSearch()
      }
        .disabled(running)
    }
  }

  private var searchTitle: String { search.available == nil ? "查找蓝光原盘" : "重新查找蓝光原盘" }

  private func find() async {
    do {
      let coordinator = search.coordinator
      let found = try await coordinator.searchDiscs(for: search.media,
        season: search.episode?.seasonNumber, group: search.group)
      try Task.checkCancellation()
      let count = found.candidates(for: search.episode).count
      if count == 0 {
        result = found.partial ? "部分目录无法核实，暂未找到可用原盘" : missing
      } else if count == 1 {
        if !compact { result = "已找到这部作品的原盘，选择“播放蓝光原盘”即可播放" }
        else if search.available != nil { result = "已更新原盘，选择“播放”即可播放" }
      } else if let current = coordinator.cachedDiscs(for: search.media,
        season: search.episode?.seasonNumber, group: search.group), current.candidates(for: search.episode).count > 1 {
        search.play(current)
      }
    } catch {
      guard !Task.isCancelled else { return }
      let error = error as? DiscError
      result = error == .missing ? missing : error?.errorDescription ?? "查找失败，请检查媒体库权限和网络"
    }
  }

  private var missing: String { search.episode == nil ? "没有找到这部片的蓝光原盘" : "没有找到这一集的蓝光原盘" }
}
