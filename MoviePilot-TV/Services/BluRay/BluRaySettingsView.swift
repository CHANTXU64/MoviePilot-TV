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
  /// 保存或读取失败的原因，写在映射的操作旁边。成功时列表已经变了，不另外提示。
  @State private var problem: String?
  @State private var loadFailed = false
  @State private var deleting: DiscMapping?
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
  @Environment(\.accountBook) private var accountBook
  @AppStorage(PlaybackPreferences.discSearchModeKey) private var mode = PlaybackPreferences.DiscSearchMode.automatic

  private var sharesSettings: Bool { (accountBook?.accounts.count ?? 0) > 1 }

  static func searchDescription(shared: Bool) -> String {
    let text = "查找 NAS 上的蓝光文件夹，入口在电影和单集的播放选项里。选“自动”时，有媒体库经 MoviePilot 播放才显示。选“隐藏”只收起查找入口，已经找到的原盘照常显示和播放。"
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
        }
        // 映射只用于 Emby 和 Jellyfin。都没有时不显示，留着以前添加的可以删除。
        if admin, !servers.isEmpty || !settings.mappings.isEmpty || loadFailed {
          mappings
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
    .alert("删除这条目录映射？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
      presenting: deleting) { rule in
      Button("删除", role: .destructive) { update { $0.mappings.removeAll { $0 == rule } } }
      Button("取消", role: .cancel) {}
    } message: { rule in
      Text("\(rule.server)\n\(rule.source) → \(rule.destination)")
    }
  }

  private var mappings: some View {
    VStack(alignment: .leading, spacing: 24) {
      Text("目录映射").font(.headline)
      Text("媒体服务器和 MoviePilot 的目录会自动对应。对应错了才需要添加映射，有几条符合时用路径最长的那条。")
        .fixedSize(horizontal: false, vertical: true)
      ForEach(settings.mappings, id: \.self) { rule in
        Button(role: .destructive) {
          deleting = rule
        } label: {
          Label("删除 \(rule.server)  \(rule.source) → \(rule.destination)", systemImage: AppSymbol.removeDiscMapping)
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
          else { problem = "请填写以 / 开头的完整目录，同一个目录不能重复添加"; return }
          if update({ $0.mappings.append(.init(server: server, source: source.value, destination: target.value)) }) {
            from = ""
            to = ""
          }
        }
      }
      if let problem { Text(problem).fixedSize(horizontal: false, vertical: true) }
      if loadFailed { Button("重试") { retry += 1 } }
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
    loadFailed = false
    servers = []
    server = ""
    problem = nil
    settings = api.verifiedDiscSettings
    guard admin else { return }
    let snapshot = api.sessionSnapshot()
    do {
      let clients = try await api.fetchMediaServerClients()
      guard api.isSessionUnchanged(from: snapshot), !Task.isCancelled, admin else { return }
      let names = clients.filter { ["emby", "jellyfin"].contains($0.type.lowercased()) }.map(\.name)
      servers = names.filter { name in clients.filter { $0.name == name }.count == 1 }.sorted()
      server = servers.first ?? ""
    } catch {
      guard api.isSessionUnchanged(from: snapshot), !Task.isCancelled else { return }
      problem = "没能读取媒体服务器列表"
      loadFailed = true
    }
  }
}
