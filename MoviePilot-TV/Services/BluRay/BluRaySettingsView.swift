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
  @State private var hasMemory = false
  @State private var mode = DiscIndex.Mode.automatic

  private var admin: Bool { api.canRequestSuperUserEndpoints && api.canReadLocalDisc }

  var body: some View {
    NavigationStack {
      List {
        Section {
          Text("已有片源照常播放。仅使用 Emby 时默认隐藏手动查找，接入其他媒体库时自动显示。")
            .fixedSize(horizontal: false, vertical: true)
          if api.canReadLocalDisc {
            Picker("手动查找蓝光原盘", selection: Binding(get: { mode }, set: { next in
              if api.accountData.save(next, for: .discSearchMode) {
                mode = next
                api.sessionScope.playbackCoordinator.discIndex.changes.send()
              } else { message = "无法保存，请核实当前账号" }
            })) {
              ForEach(DiscIndex.Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            if api.accessPolicy.canViewHistory {
              DiscIndexSettings(api: api, index: api.sessionScope.playbackCoordinator.discIndex)
            }
          }
          Button("清除我的选盘记忆") {
            if api.accountData.save([DiscMemory](), for: .bluRayMemory) {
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
        Button("完成") { dismiss() }
      }
      .navigationTitle("蓝光原盘")
      .task(id: retry) { await load() }
    }
  }

  private var mappings: some View {
    Section("蓝光路径前缀映射") {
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
        TextField("Emby 目录，如 /media/movies", text: $from)
          .textInputAutocapitalization(.never).autocorrectionDisabled()
        TextField("MoviePilot 目录，如 /data/movies", text: $to)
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
    mode = api.accountData.decoded(DiscIndex.Mode.self, for: .discSearchMode) ?? .automatic
    hasMemory = api.accountData.decoded([DiscMemory].self, for: .bluRayMemory)?.isEmpty == false
    guard admin else { return }
    settings = api.verifiedDiscSettings
    let snapshot = api.sessionSnapshot()
    message = nil
    do {
      let clients = try await api.fetchMediaServerClients()
      guard api.isSessionUnchanged(from: snapshot), !Task.isCancelled, admin else { return }
      let names = clients.filter { $0.type.lowercased() == "emby" }.map(\.name)
      servers = names.filter { name in clients.filter { $0.name == name }.count == 1 }.sorted()
      server = servers.first ?? ""
      loaded = true
    } catch {
      guard api.isSessionUnchanged(from: snapshot), !Task.isCancelled else { return }
      message = "无法读取 MoviePilot 的服务器配置"
    }
  }
}

private struct DiscIndexSettings: View {
  let api: APIService
  @ObservedObject var index: DiscIndex

  var body: some View {
    Button(index.updating ? "正在更新蓝光索引…" : "更新蓝光索引") {
      api.sessionScope.playbackCoordinator.updateDiscIndex()
    }
    .disabled(index.updating)
    if let message = index.message {
      Text(message)
    } else if let date = index.lastUpdate(api) {
      Text("上次更新 \(date.formatted())")
    } else {
      Text("只读取 MoviePilot 的成功整理记录。手动查找会访问媒体库目录，可能唤醒存储设备。")
    }
  }
}

/// 在当前页面内查找，选盘仍通过现有的播放入口进行。
struct DiscSearch {
  let coordinator: PlaybackCoordinator
  let media: MediaInfo
  let episode: MoviePilotEpisode?
  let group: String?

  init?(_ api: APIService, media: MediaInfo, episode: MoviePilotEpisode? = nil, group: String? = nil) {
    coordinator = api.sessionScope.playbackCoordinator
    guard coordinator.offersDiscSearch, DiscWork(media, season: episode?.seasonNumber, group: group) != nil else { return nil }
    self.media = media
    self.episode = episode
    self.group = group
  }
}

struct DiscSearchButton: View {
  let search: DiscSearch
  var compact = false
  @State private var running = false
  @State private var result: String?

  var body: some View {
    Button(running ? "取消查找" : "查找蓝光原盘", systemImage: "opticaldisc") {
      running.toggle()
    }
    .task(id: running) {
      guard running else { return }
      do {
        let inventory = try await search.coordinator.searchDiscs(for: search.media,
          season: search.episode?.seasonNumber, group: search.group)
        try Task.checkCancellation()
        let count = inventory.candidates(for: search.episode).count
        if count == 0 { result = inventory.partial ? "部分目录无法核实，暂未找到可用原盘" : "没有找到对应的蓝光原盘" }
        else if compact { result = "已找到 \(count) 个候选，请在播放选项中选择" }
        else { result = "已找到 \(count) 个候选，请选择「播放蓝光原盘」" }
      } catch {
        guard !Task.isCancelled else { return }
        result = (error as? DiscError)?.errorDescription ?? "查找失败，请检查媒体库权限和网络"
      }
      running = false
    }
    .alert(result ?? "", isPresented: Binding(get: { result != nil }, set: { if !$0 { result = nil } })) {
      Button("好") { result = nil }
    }
  }
}
