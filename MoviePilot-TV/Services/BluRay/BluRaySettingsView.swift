import SwiftUI

/// 普通账号只能管理自己的选盘记忆。共享目录只接受当前 MP 返回的本地媒体库。
struct BluRaySettingsView: View {
  @ObservedObject var api: APIService
  @Environment(\.dismiss) private var dismiss
  @State private var settings = DiscSettings()
  @State private var roots: [String] = []
  @State private var servers: [String] = []
  @State private var server = ""
  @State private var from = ""
  @State private var to = ""
  @State private var message: String?
  @State private var confirming: String?
  @State private var loaded = false
  @State private var retry = 0
  @State private var hasMemory = false

  private var admin: Bool { api.canRequestSuperUserEndpoints && api.canReadLocalDisc }

  var body: some View {
    NavigationStack {
      List {
        Section {
          Text("支持 MoviePilot 本地存储中的完整、未加密蓝光文件夹。若没有自动识别，可从电影详情查找原盘。")
            .fixedSize(horizontal: false, vertical: true)
          Text("没有整理记录时，可在本地电影目录放置 movie.nfo、与目录同名的 NFO 或 BDMV/index.nfo。建议保留 TMDB 或 IMDb 编号。主动查找会额外检查一级分类目录。")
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
          sharing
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
      .alert("允许本机其他账号读取这个库中的原盘？", isPresented: Binding(
        get: { confirming != nil }, set: { if !$0 { confirming = nil } }
      ), presenting: confirming) { root in
        Button("允许共享") {
          guard roots.contains(root) else { return }
          update { $0.trustedRoots.insert(root) }
        }
        Button("取消", role: .cancel) {}
      } message: { root in
        Text("\(root)\n允许本机其他账号为本人可见的电影查找 NFO 并读取对应的原盘。请确认挂载和链接均指向共享范围，其他用户无法替换这些文件。")
      }
    }
  }

  @ViewBuilder private var sharing: some View {
    Section("允许本机其他账号代读的媒体库") {
      if !loaded && message == nil { ProgressView() }
      if loaded && roots.isEmpty { Text("MoviePilot 没有可共享的本地媒体库") }
      ForEach(roots, id: \.self) { root in
        let selected = settings.trustedRoots.contains(root)
        Button {
          if selected { update { $0.trustedRoots.remove(root) } } else { confirming = root }
        } label: {
          Label(root, systemImage: selected ? "checkmark.circle.fill" : "circle")
            .lineLimit(nil)
        }
        .accessibilityValue(selected ? "已共享" : "未共享")
      }
      if loaded || message != nil {
        ForEach(settings.trustedRoots.subtracting(roots).sorted(), id: \.self) { root in
          Button(role: .destructive) {
            update { $0.trustedRoots.remove(root) }
          } label: {
            Label("取消共享（当前无法核实）  \(root)", systemImage: "minus.circle")
              .lineLimit(nil)
          }
        }
      }
      if !settings.trustedRoots.isEmpty {
        Button("停止全部共享", role: .destructive) { update { $0.trustedRoots.removeAll() } }
      }
    }
  }

  private var mappings: some View {
    Section("蓝光路径前缀映射") {
      Text("仅当 Emby 和 MoviePilot 的挂载目录不同时需要设置。优先匹配最长目录，映射不会扩大共享范围。")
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
      let libraries = try await api.discLibraries()
      let clients = try await api.fetchMediaServerClients()
      guard api.isSessionUnchanged(from: snapshot), !Task.isCancelled, admin else { return }
      roots = Set(libraries.compactMap { $0.root?.value }).sorted()
      let names = clients.filter { $0.type.lowercased() == "emby" }.map(\.name)
      servers = names.filter { name in clients.filter { $0.name == name }.count == 1 }.sorted()
      server = servers.first ?? ""
      loaded = true
    } catch {
      guard api.isSessionUnchanged(from: snapshot), !Task.isCancelled else { return }
      message = "无法读取 MoviePilot 的共享目录和服务器配置"
    }
  }
}
