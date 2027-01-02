import Combine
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
    case .account: "当前为普通账号"
    case .servers:
      if guide.isLoadingServers { "正在获取媒体服务器" }
      else if !guide.canChooseServers { "暂无法筛选媒体服务器" }
      else if guide.serverState.failureMessage != nil { "暂时无法获取媒体服务器" }
      else if guide.servers.isEmpty { "尚未配置媒体服务器" }
      else if let only = guide.onlyEnabledServer { "已为你启用 \(only.displayName)" }
      else if guide.servers.count == 1 { "要启用这台媒体服务器吗？" }
      else { "选择这台电视常看的媒体服务器" }
    case .disc: "平时会看蓝光原盘（BDMV）吗？"
    case .detail: "选择影片详情页的打开方式"
    case .done: "设置已保存，准备就绪"
    }
  }

  private var loading: Bool {
    guide.step == .servers && guide.isLoadingServers
  }

  private var nextTitle: String {
    if guide.step == .done { return "开始使用" }
    if guide.isLast { return "保存设置" }
    return "下一步"
  }

  /// 当前页是否有可聚焦的交互控件。纯阅读页溢出时允许文本块聚焦滚动；带选项或长列表的页面由控件带动滚动。
  private var hasInteractiveControls: Bool {
    switch guide.step {
    case .account, .done:
      return false
    case .disc, .detail:
      return true
    case .servers:
      guard !loading, guide.canChooseServers else { return false }
      if guide.serverState.failureMessage != nil { return true }
      return !guide.servers.isEmpty && guide.onlyEnabledServer == nil
    }
  }

  private var allowsReadingFocus: Bool {
    voiceOver || (overflows && !hasInteractiveControls)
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
      .onReceive(guide.api.objectWillChange) { _ in guide.refreshEnvironment() }
      .onReceive(guide.api.sessionScope.playbackCoordinator.libraryCatalogChanges) { _ in guide.updateAccess() }
  }

  private var header: some View {
    HStack {
      Text("首次使用引导")
      Spacer()
      if guide.step == .done {
        HStack(spacing: 8) {
          Image(systemName: AppSymbol.success)
            .foregroundStyle(.green)
          Text("已完成")
        }
      } else if let index = guide.steps.firstIndex(of: guide.step) {
        if guide.hasStableStepCount {
          Text("\(guide.step.rawValue) · 第 \(index + 1) / \(guide.steps.count) 步")
            .monospacedDigit()
        } else {
          Text("\(guide.step.rawValue) · 第 \(index + 1) 步")
            .monospacedDigit()
        }
      }
    }
    .font(.caption)
    .foregroundStyle(.secondary)
  }

  private var pageContent: some View {
    ScrollView {
      VStack(alignment: .leading, spacing: 20) {
        Text(title)
          .font(.title2.bold())
          .fixedSize(horizontal: false, vertical: true)
          .focusable(allowsReadingFocus)
          .focusEffectDisabled(!voiceOver)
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
      header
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

  private func lead(_ text: String) -> some View {
    Text(text)
      .font(.callout)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      .focusable(allowsReadingFocus)
      .focusEffectDisabled(!voiceOver)
  }

  private func note(_ text: String) -> some View {
    Text(text)
      .font(.caption)
      .foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      .focusable(allowsReadingFocus)
      .focusEffectDisabled(!voiceOver)
  }

  private func feature(
    _ symbol: String, _ title: String, _ description: String, tint: Color = .primary
  ) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 20) {
      Image(systemName: symbol)
        .foregroundStyle(tint)
        .frame(width: 36)
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 6) {
        Text(title).font(.headline.bold())
        Text(description).font(.callout).foregroundStyle(.secondary)
      }
    }
    .fixedSize(horizontal: false, vertical: true)
    .accessibilityElement(children: .combine)
    .focusable(allowsReadingFocus)
    .focusEffectDisabled(!voiceOver)
  }

  private func noticeLine(_ symbol: String, _ text: String, tint: Color = .orange) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 14) {
      Image(systemName: symbol)
        .foregroundStyle(tint)
        .frame(width: 28)
        .accessibilityHidden(true)
      Text(text)
        .font(.callout)
        .foregroundStyle(.secondary)
    }
    .fixedSize(horizontal: false, vertical: true)
    .accessibilityElement(children: .combine)
    .focusable(allowsReadingFocus)
    .focusEffectDisabled(!voiceOver)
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

  private func summaryRow(_ label: String, value: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 24) {
      Text(label)
        .font(.callout)
        .foregroundStyle(.secondary)
      Spacer()
      Text(value)
        .font(.callout.weight(.semibold))
        .foregroundStyle(.primary)
        .multilineTextAlignment(.trailing)
    }
    .accessibilityElement(children: .combine)
    .focusable(allowsReadingFocus)
    .focusEffectDisabled(!voiceOver)
  }

  @ViewBuilder private var account: some View {
    let playback = guide.api.playbackAvailability
    if guide.isCheckingEnvironment {
      lead("你已可以正常浏览片单。正在确认当前账号在这台电视上的可用功能…")
      HStack(spacing: 16) {
        ProgressView()
        Text("你可以直接点「下一步」继续配置，稍后会自动完成检查。")
          .font(.callout)
          .foregroundStyle(.secondary)
      }
      .padding(.top, 4)
    } else if !playback.isSupported {
      feature(AppSymbol.account, "当前 MoviePilot 版本暂不支持普通账号播放",
        playback.versionRequirementText(rawVersion: nil).detail + " 你仍可正常浏览推荐和订阅影片。")
    } else if !playback.isEnabled() {
      feature(AppSymbol.account, "应用内播放已关闭",
        "如需直接在电视上播放影片或使用单集试看，可随时到「设置 → 播放」中重新开启。")
    } else {
      let admin = guide.api.adminSessionProxy?.availability ?? .absent
      switch admin {
      case .ready:
        lead("你已可以正常浏览片单与播放媒体库影片。")
        feature(AppSymbol.success, "进阶功能已就绪",
          "这台 Apple TV 已保存同一台 MoviePilot 的管理员账号，单集试看与手动查找蓝光原盘会自动协作完成，无需切换账号。",
          tint: .green)
      case .checking:
        lead("你已可以正常浏览片单与播放媒体库影片。")
        HStack(spacing: 16) {
          ProgressView()
          Text("正在确认这台 Apple TV 上已保存的管理员账号状态，你可以直接点「下一步」继续。")
            .font(.callout)
            .foregroundStyle(.secondary)
        }
      case .absent, .unavailable, .signInRequired:
        lead(admin == .absent
          ? "你已可以正常浏览片单与播放媒体库影片。以下进阶功能需要在这台 Apple TV 上额外保存同一台 MoviePilot 的管理员账号后才能使用："
          : "你已可以正常浏览片单与播放媒体库影片。这台 Apple TV 上已保存的管理员账号目前无法连接，以下进阶功能暂不可用：")
        let trialDetail = guide.api.accessPolicy.canSubscribe(to: "电视剧")
          ? "追剧前先下载一集看看，满意再决定是否订阅整季。"
          : "追剧前先下载一集看看，满意再决定是否订阅整季。（此功能同时需要管理员为你开通“电视剧订阅”权限。）"
        feature(AppSymbol.subscriptionTrial, "单集试看", trialDetail)
        if !guide.api.canReadLocalDisc {
          feature(AppSymbol.bluRayDisc, "手动查找蓝光原盘（BDMV）",
            "当媒体库未收录硬盘里的蓝光文件夹时，可手动定位播放。媒体库已收录的原盘不受影响。")
        }
        if admin == .absent {
          note("如果你本人就是管理员，或由管理员协助配置这台电视，完成引导后可在「设置」顶部进入当前账号，点「添加账号」登录管理员账号，再切回自己的账号即可。注意：共用这台电视的成员也能切换到已保存的账号，请仅在可信设备上添加。")
        } else {
          note("完成引导后，可在「设置」顶部进入当前账号，检查连接或重新登录管理员账号。")
        }
      }
    }
    if root.accountPermissionWarning != nil || root.remindsServerBinding {
      Divider()
      accountNotices
    }
  }

  @ViewBuilder private var accountNotices: some View {
    if let warning = root.accountPermissionWarning {
      noticeLine(AppSymbol.warning, warning.guideMessage)
    }
    if root.remindsServerBinding {
      noticeLine(AppSymbol.info,
        "想和家人分开记录观看进度？可在 MoviePilot 网页端的「个人信息 → 账号绑定」里关联自己的媒体服务器账号。",
        tint: .secondary)
    }
  }

  @ViewBuilder private var servers: some View {
    if loading {
      VStack(spacing: 20) {
        ProgressView()
        Text("正在读取当前 MoviePilot 配置的媒体服务器…")
          .font(.callout)
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, minHeight: 340, alignment: .center)
    } else if !guide.canChooseServers {
      lead(guide.api.playbackAvailability.versionRequirementText(rawVersion: nil).detail
        + " 升级 MoviePilot 后，即可在这里筛选常用服务器。")
    } else if guide.serverState.failureMessage != nil {
      lead("你可以点击下方重试，也可以直接点「下一步」继续，原有的服务器设置会保持不变。")
      Button("重试") {
        nextFocused = true
        retry += 1
      }
    } else if guide.servers.isEmpty {
      lead("当前账号下还没有可用的媒体服务器。你仍可正常使用推荐、探索和订阅功能；如需看片，请先在 MoviePilot 中添加媒体服务器（或请管理员分配权限）。")
      feature(AppSymbol.playbackServer, "添加后可随时在这里筛选", "设置 → 媒体库 → 媒体服务器")
    } else if let only = guide.onlyEnabledServer {
      lead("当前只有这一台媒体服务器，直接继续即可。")
      HStack(alignment: .firstTextBaseline, spacing: 20) {
        Image(systemName: AppSymbol.playbackServer)
          .frame(width: 36)
          .accessibilityHidden(true)
        Text(only.displayName)
          .font(.headline.bold())
        Spacer()
        HStack(spacing: 8) {
          Image(systemName: AppSymbol.success)
            .foregroundStyle(.green)
          Text("已启用")
            .foregroundStyle(.secondary)
        }
        .font(.callout)
      }
      .accessibilityElement(children: .combine)
      .focusable(allowsReadingFocus)
      .focusEffectDisabled(!voiceOver)
      Divider()
      note("日后在 MoviePilot 添加更多服务器时，可随时到「设置 → 媒体库 → 媒体服务器」中筛选这台电视常看的。")
    } else {
      if guide.servers.count == 1 {
        lead("这台服务器目前处于关闭状态，打开后才能在首页「媒体库」中看到里面的影片。")
      } else {
        lead("首页每次打开都会向已选服务器加载片单。只保留平时常看的几台，加载更快，片单也更清爽。")
        HStack(spacing: 16) {
          Text("已选 \(guide.selected.count) / \(guide.servers.count) 台")
            .font(.callout)
            .foregroundStyle(.secondary)
            .monospacedDigit()
          Spacer()
          Button("全部开启") { guide.selectAllServers() }
          Button("全部关闭") { guide.clearAllServers() }
        }
      }
      ForEach(guide.servers) { server in
        Toggle(isOn: Binding(
          get: { guide.selection.contains(server.name) },
          set: { guide.setServer(server.name, enabled: $0) }
        )) {
          Text(server.displayName).font(.body.bold()).fixedSize(horizontal: false, vertical: true)
        }
      }
      if guide.selected.isEmpty {
        noticeLine(AppSymbol.warning, "当前已全部关闭，首页「媒体库」将不会显示影片。如需看片，请至少保留一台。")
      }
      note("关闭仅在当前 Apple TV 上隐藏，不会改动 MoviePilot 或服务器内容。同一 MoviePilot 下的本机账号共用此设置。")
    }
  }

  @ViewBuilder private var disc: some View {
    lead(guide.discIntro)
    choice("显示「查找蓝光原盘」入口",
      "在影片的「播放选项」中显示手动查找按钮，帮你从硬盘里定位 BDMV 文件夹。",
      selected: guide.discMode == .automatic) { guide.chooseDisc(.automatic) }
    choice("隐藏查找入口（只看普通视频推荐）",
      "让播放菜单更简洁。媒体库里已收录的蓝光原盘仍可直接播放，不受影响。",
      selected: guide.discMode == .hide) { guide.chooseDisc(.hide) }
    if guide.discMode == .show {
      note("当前设置为「始终显示」。如不更改，将继续保留原设置。")
    }
    note("只有在你主动点击查找时才会扫描目录，可能唤醒休眠中的硬盘或 NAS。随时可在「设置 → 播放」中修改，本机所有账号共用。")
  }

  @ViewBuilder private var detail: some View {
    lead("决定点击豆瓣、Bangumi、AniList 和媒体库卡片时，默认进入哪种详情页：")
    choice("统一使用 TMDB 详情页（推荐）",
      "无论从哪里点开，都在同一套页面里选集、播放、订阅，并附带豆瓣短评与相关推荐。",
      selected: guide.detail == .unified) { guide.chooseDetail(.unified) }
    choice("保留各来源和媒体库自己的详情页",
      "从豆瓣、Bangumi 等点开就看原站详情，从媒体库点开就看库里的介绍与分集，同时关闭额外匹配与扩展信息，加载更轻量。",
      selected: guide.detail == .original) { guide.chooseDetail(.original) }
    switch guide.detail {
    case .unified:
      note("想看原站信息时，长按豆瓣、Bangumi 或 AniList 卡片即可打开对应详情页。随时可在「设置 → 详情页」与「设置 → 媒体库」中单独微调。")
    case .original:
      let discNote = guide.explainsLibraryDiscSearch ? "手动查找蓝光原盘需在 TMDB 详情页中操作。" : ""
      note("想看更完整的 TMDB 信息时，长按豆瓣、Bangumi 或 AniList 卡片选择「TMDB详情页」，或在媒体库详情页点「TMDB」按钮。\(discNote)随时可在「设置 → 详情页」与「设置 → 媒体库」中单独微调。")
    case nil:
      note("你当前使用的是自定义详情页组合，不选择将保留原有设置。随时可在「设置 → 详情页」与「设置 → 媒体库」中单独微调。")
    }
  }

  @ViewBuilder private var done: some View {
    let summaryRows: [(String, String)] = {
      var rows: [(String, String)] = []
      if let servers = guide.serverSummary { rows.append(("媒体服务器", servers)) }
      if guide.offersDisc { rows.append(("蓝光原盘查找", guide.discSummary)) }
      if guide.canChooseDetails { rows.append(("默认详情页", guide.detail?.rawValue ?? "保留原有设置")) }
      return rows
    }()
    if !summaryRows.isEmpty {
      VStack(alignment: .leading, spacing: 16) {
        ForEach(summaryRows, id: \.0) { row in
          summaryRow(row.0, value: row.1)
        }
      }
      Divider()
    }
    if root.accountPermissionWarning != nil || root.remindsServerBinding {
      accountNotices
      Divider()
    }
    let favoriteSuffix = guide.api.canUseFavorites ? "在媒体库卡片上还可以快速收藏。" : ""
    let shortcutDescription = guide.canUseResourceOrSubscribeShortcuts
      ? "选中影片卡片后，长按遥控器确认键，可快捷打开或切换详情页、订阅、搜索资源和字幕。\(favoriteSuffix)"
      : "选中影片卡片后，长按遥控器确认键，可快捷打开或切换详情页或跳转媒体库。\(favoriteSuffix)"
    feature(AppSymbol.info, "小贴士：长按影片卡片看更多操作", shortcutDescription, tint: .secondary)
    note("以上偏好随时可在「设置」中修改，或从「设置 → 关于 → 首次使用引导」重新打开。")
  }
}
