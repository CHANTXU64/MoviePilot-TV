import SwiftUI

struct FirstUseGuideSheet: View {
  let guide: FirstUseGuide
  @ObservedObject var root: ContentViewModel
  @Environment(\.dismiss) private var dismiss
  @Environment(\.isPresented) private var isPresented
  @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
  @State private var token = CostlyModalToken()
  @State private var retry = 0
  @State private var overflows = false
  @FocusState private var nextFocused: Bool
  private let pageHeight: CGFloat = 610

  private var title: String {
    switch guide.step {
    case .account: "你登录的是 MoviePilot 普通账号"
    case .servers:
      if !guide.canChooseServers { "媒体服务器" }
      else if guide.serverState.failureMessage != nil { "暂时无法获取媒体服务器列表" }
      else if guide.serverState != .loaded { "正在获取媒体服务器" }
      else if guide.servers.isEmpty { "暂时没有可用的媒体服务器" }
      else if let only = guide.onlyEnabledServer {
        "已为你启用 \(only.displayName)"
      } else { "你常用哪些媒体服务器？" }
    case .disc: "你需要播放蓝光原盘吗？"
    case .detail: "你喜欢哪种影片详情页？"
    case .done: "设置完成"
    }
  }

  private var loading: Bool {
    guide.step == .servers && guide.canChooseServers && (guide.serverState == .loading || guide.serverState == .idle)
  }

  private var nextTitle: String {
    if guide.step == .done { return "开始使用" }
    if guide.isLast { return "完成设置" }
    return "下一步"
  }

  var body: some View {
    panel
      .defaultFocus($nextFocused, true)
      .onChange(of: guide.step) { _, _ in nextFocused = true }
      .interactiveDismissDisabled()
      .onExitCommand(perform: goBack)
      .onChange(of: isPresented, initial: true) { _, presented in
        if presented { CostlyModalPresentation.register(token) }
        else { CostlyModalPresentation.unregister(token) }
      }
      .task(id: retry) { await guide.loadServers(retry: retry > 0) }
      .onReceive(guide.api.sessionScope.playbackCoordinator.libraryCatalogChanges) { _ in guide.updateAccess() }
  }

  private var pageContent: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 18) {
        Text(title).font(.title2.bold()).fixedSize(horizontal: false, vertical: true)
          .focusable(overflows || voiceOver)
        switch guide.step {
        case .account: account
        case .servers: servers
        case .disc: disc
        case .detail: detail
        case .done: done
        }
      }
      .frame(maxWidth: .infinity, alignment: .topLeading)
      .padding(.horizontal, 38)
      .padding(.vertical, 24)
      .onGeometryChange(for: Bool.self) { $0.size.height > pageHeight } action: { overflows = $0 }
    }
    .frame(height: pageHeight)
    .padding(.horizontal, -38)
    .id(guide.step)
    .focusSection()
  }

  private var actions: some View {
    HStack(spacing: 34) {
      if !guide.automatic && guide.step != .done {
        Button("取消") { dismiss() }
      }
      Spacer()
      if guide.canGoBack {
        Button("上一步") { guide.back() }
      }
      SheetActionButton(title: nextTitle, loadingTitle: "正在读取", isLoading: loading, focus: $nextFocused) {
        root.acknowledgeGuideNotices(guide)
        if guide.step == .done { dismiss() }
        else { guide.advance() }
      }
      .frame(width: 360)
    }
    .padding(.top, 24)
    .focusSection()
  }

  private var panel: some View {
    SheetCompactPanel(width: 1400) {
      HStack {
        Text("MoviePilot-TV")
        Spacer()
        if let index = guide.steps.firstIndex(of: guide.step) {
          Text("\(guide.step.rawValue)　\(index + 1) / \(guide.steps.count)").monospacedDigit()
        }
      }
      .font(.caption)
      .foregroundStyle(.secondary)
      pageContent
      if let problem = guide.problem {
        SheetMessageBlock(message: problem).padding(.bottom, 18)
      }
      actions
    }
  }

  private func goBack() {
    if guide.step == .done {
      root.acknowledgeGuideNotices(guide)
      dismiss()
    } else if guide.canGoBack {
      guide.back()
    } else if !guide.automatic {
      dismiss()
    }
  }

  private func note(_ text: String) -> some View {
    Text(text).font(.caption).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      .focusable(overflows || voiceOver)
  }

  private func feature(_ symbol: String, _ title: String, _ description: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 22) {
      Image(systemName: symbol).frame(width: 44).accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 6) {
        Text(title).font(.headline.bold())
        Text(description).font(.caption).foregroundStyle(.secondary)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .accessibilityElement(children: .combine)
    .focusable(overflows || voiceOver)
  }

  private func choice(_ title: String, _ description: String, selected: Bool, action: @escaping () -> Void) -> some View {
    Button(action: action) {
      HStack(spacing: 24) {
        VStack(alignment: .leading, spacing: 6) {
          Text(title).font(.headline.bold())
          Text(description).font(.caption).foregroundStyle(.secondary)
        }
        .multilineTextAlignment(.leading)
        .fixedSize(horizontal: false, vertical: true)
        Spacer()
        Image(systemName: selected ? AppSymbol.selected : AppSymbol.unselected).accessibilityHidden(true)
      }
      .padding(.vertical, 4)
    }
    .accessibilityAddTraits(selected ? .isSelected : [])
  }

  @ViewBuilder private var account: some View {
    let playback = guide.api.playbackAvailability
    if !playback.isSupported {
      feature(AppSymbol.account, "当前 MoviePilot 版本暂不支持普通账号播放",
        playback.versionRequirementText(rawVersion: nil).detail)
    } else if !playback.isEnabled() {
      feature(AppSymbol.account, "应用内播放已关闭", "想在电视上试看或播放蓝光原盘，可到「设置 → 播放」开启应用内播放。")
    } else {
      let admin = guide.api.adminSessionProxy?.availability ?? .absent
      switch admin {
      case .ready:
        feature(AppSymbol.account, "这台电视已登录 MoviePilot 管理员账号",
          "继续用自己的账号即可。App 会按需借用管理员权限，帮你试看或为你能看到的影片查找原盘。你的账号权限不变。")
      case .checking:
        note("正在确认这台电视上的 MoviePilot 管理员账号。你可以继续设置。")
      case .absent, .unavailable, .signInRequired:
        Text(admin == .absent
          ? "部分高级功能暂不可用。请在这台电视上登录 MoviePilot 管理员账号。"
          : "部分高级功能暂不可用。请检查连接，或重新登录 MoviePilot 管理员账号。")
          .fixedSize(horizontal: false, vertical: true)
          .focusable(overflows || voiceOver)
        feature(AppSymbol.subscriptionTrial, "单集试看", "先下载一集看看，再决定要不要追剧。")
        if !guide.api.canReadLocalDisc {
          feature(AppSymbol.bluRayDisc, "查找蓝光原盘（BDMV）", "手动查找硬盘上的原盘。媒体库已收录的原盘仍可播放。")
        }
        if admin == .absent {
          note("完成引导后，在「设置」里选中你的账号，点「添加账号」，登录同一台 MoviePilot 的管理员账号。")
        }
        note("登录后切回自己的账号即可。App 只在需要时借用管理员权限，你的账号权限不变。")
      }
      if !guide.api.accessPolicy.canSubscribe(to: "电视剧") {
        note("单集试看还需要 MoviePilot 的电视剧订阅权限。")
      }
      note("共用这台电视的人也可以切换到已保存的管理员账号。")
    }
    accountNotices
  }

  @ViewBuilder private var accountNotices: some View {
    if let warning = root.accountPermissionWarning { note(warning.guideMessage) }
    if root.remindsServerBinding {
      note("想和家人分开记录观看进度？请到 MoviePilot 网页的「个人信息 → 账号绑定」绑定自己的媒体服务器账号。")
    }
  }

  @ViewBuilder private var servers: some View {
    if !guide.canChooseServers {
      note(guide.api.playbackAvailability.versionRequirementText(rawVersion: nil).detail)
    } else if loading {
      ProgressView().frame(maxWidth: .infinity)
    } else if guide.serverState.failureMessage != nil {
      note("可以重试，也可以直接继续。你的服务器和蓝光设置会保持不变。")
      Button("重试") { retry += 1 }
    } else if guide.servers.isEmpty {
      note("你可以先在 MoviePilot 添加媒体服务器，或请 MoviePilot 管理员确认你能访问哪些服务器。")
      feature(AppSymbol.playbackServer, "添加后，在这里选择常用的服务器", "设置 → 媒体库 → 媒体服务器")
    } else {
      if guide.onlyEnabledServer != nil {
        note("目前只有一台媒体服务器，无需调整。以后添加更多服务器时，在「设置 → 媒体库 → 媒体服务器」里关掉不用的，有助于大幅提升 App 性能。")
      } else {
        note("共 \(guide.servers.count) 台。只保留常用的媒体服务器，有助于大幅提升 App 性能。")
        ForEach(guide.servers) { server in
          Toggle(isOn: Binding(
            get: { guide.selection.contains(server.name) },
            set: { guide.setServer(server.name, enabled: $0) }
          )) {
            Text(server.displayName).font(.body.bold()).fixedSize(horizontal: false, vertical: true)
          }
        }
        note("关闭后，该服务器的影片会从这台电视的媒体库中隐藏。连接同一台 MoviePilot 的账号共用这项设置。")
      }
      if guide.selected.isEmpty {
        note("已全部关闭。想看媒体库里的影片，请至少选一台服务器。")
      } else if guide.onlyDirectEmby && guide.api.playbackAvailability.isEnabled() {
        feature(AppSymbol.bluRayDisc, "Emby 已支持蓝光原盘播放",
          "这台电视直接连接 Emby。你可以像看普通影片一样播放已收录的蓝光原盘（BDMV），无需额外设置。")
      } else if guide.onlyEmby && !guide.offersDisc && guide.api.playbackAvailability.isEnabled() {
        note("Emby 里已有的蓝光原盘仍可播放。如果想查找 Emby 没有收录的原盘，可以在这台电视上添加 MoviePilot 管理员账号。")
      }
    }
  }

  @ViewBuilder private var disc: some View {
    note(guide.discIntro)
    choice("我要播放蓝光原盘（BDMV）", guide.onlyEmby
      ? "在「播放选项」里加上「查找蓝光原盘」按钮。"
      : "在「播放选项」里自动显示「查找蓝光原盘」按钮，帮你找硬盘里的 BDMV 文件夹。",
      selected: guide.discMode == .automatic) { guide.chooseDisc(.automatic) }
    choice("我不需要播放蓝光原盘（BDMV）", guide.onlyEmby
      ? "隐藏查找按钮。Emby 里已有的原盘仍然可以播放。"
      : "隐藏查找按钮。媒体库里已有的原盘仍然可以播放。",
      selected: guide.discMode == .hide) { guide.chooseDisc(.hide) }
    if guide.discMode == .show { note("当前已设置为始终显示查找按钮。不选则保持原样。") }
    note("点「查找蓝光原盘」时才会扫描目录，可能唤醒 NAS。你可以随时在「设置 → 播放」里更改，本机所有账号共用。")
  }

  @ViewBuilder private var detail: some View {
    note("这个选择适用于豆瓣、Bangumi、AniList 和你的媒体库。")
    choice("统一用 TMDB 详情页（推荐）", "从哪里点开都能在同一页选集、播放、订阅，还能看豆瓣短评和推荐。",
      selected: guide.detail == .unified) { guide.chooseDetail(.unified) }
    let libraryTip = guide.explainsLibraryDiscSearch
      ? "媒体库已收录的蓝光原盘可以直接播放。手动查找原盘需要打开 TMDB 详情，首页续播不受影响。"
      : "这样也能减少额外的网络请求。"
    choice("保留各自的详情页", "从豆瓣点开就看豆瓣详情，从媒体库点开就看库里的介绍和分集。" + libraryTip,
      selected: guide.detail == .original) { guide.chooseDetail(.original) }
    switch guide.detail {
    case .unified: note("想看豆瓣原文？长按豆瓣影片卡片，选择「豆瓣详情页」。")
    case .original: note("想看另一版介绍？长按豆瓣影片卡片，选择「TMDB 详情页」。")
    case nil: note("不选则保持原样。")
    }
  }

  @ViewBuilder private var done: some View {
    note("以后想重新选择，可以到「设置 → 关于 → 首次使用引导」。")
    if guide.serverState == .loaded {
      let selected = guide.selected
      if guide.servers.isEmpty { note("媒体服务器　暂无可用服务器") }
      else if selected.isEmpty { note("媒体服务器　全部关闭") }
      else if selected.count > 3 { note("媒体服务器　已启用 \(selected.count) 台") }
      else { note("媒体服务器　" + selected.map(\.displayName).joined(separator: "、")) }
    } else if guide.canChooseServers {
      note("媒体服务器　保留原有设置")
    }
    if guide.offersDisc {
      note("蓝光原盘查找按钮　" + (guide.discMode == .automatic ? "自动" : guide.discMode.title(automaticIsOn: true)))
    } else if guide.onlyDirectEmby && guide.api.playbackAvailability.isEnabled() {
      note("蓝光原盘播放　Emby 已支持")
    }
    if guide.canChooseDetails { note("默认详情页　" + (guide.detail?.rawValue ?? "保留原有设置")) }
    accountNotices
    feature(AppSymbol.info, "长按影片卡片，发现更多功能",
      "选中一张影片卡片，长按遥控器的确认键，就能看到搜索资源、订阅或收藏等操作。")
  }
}
