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

  private var admin: Bool { api.canRequestSuperUserEndpoints && api.canReadLocalDisc }

  var body: some View {
    NavigationStack {
      List {
        Section {
          Text("自动识别 MoviePilot 本地媒体库中的完整、未加密蓝光文件夹。电影和剧集的播放选项会列出已发现的原盘。")
            .fixedSize(horizontal: false, vertical: true)
          Text("可根据整理记录、目录名和作品编号识别。NFO 文件可帮助核对，未保存 NFO 也能使用。分集范围不明确时可在播放时选择节目。")
            .fixedSize(horizontal: false, vertical: true)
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
