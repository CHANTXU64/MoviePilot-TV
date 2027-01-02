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
    case .account: "你登录的是普通账号"
    case .servers:
      if guide.isLoadingServers { "正在获取媒体服务器" }
      else if !guide.canChooseServers {
        guide.api.playbackAvailability.isLibraryPermissionDenied ? "无法使用媒体库" : "还不能选择媒体服务器"
      }
      else if guide.serverState.failureMessage != nil { "没能获取媒体服务器" }
      else if guide.servers.isEmpty { "还没有媒体服务器" }
      else if let only = guide.onlyEnabledServer { "已启用 \(only.displayName)" }
      else if guide.servers.count == 1 { "要启用这台媒体服务器吗？" }
      else { "平时看哪几台媒体服务器？" }
    case .disc: "会看蓝光原盘（BDMV）吗？"
    case .detail: "默认打开哪种详情页？"
    case .done: "设置好了"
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
      guard !loading else { return false }
      guard guide.canChooseServers else {
        return guide.isVersionUnread && !guide.api.playbackAvailability.isLibraryPermissionDenied
      }
      if guide.serverState.failureMessage != nil { return true }
      return !guide.servers.isEmpty && guide.onlyEnabledServer == nil
    }
  }

  private var allowsReadingFocus: Bool {
    voiceOver || (overflows && !hasInteractiveControls)
  }

  /// 版本后来才读到时，普通账号从不能选变成能选，这时要接着读名单，不能停在加载中。
  private struct LoadKey: Equatable {
    let retry: Int
    let canChooseServers: Bool
  }

  private var requirement: String {
    guide.api.playbackAvailability.versionRequirementText(rawVersion: guide.api.settings?.BACKEND_VERSION).detail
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
      .task(id: LoadKey(retry: retry, canChooseServers: guide.canChooseServers)) {
        await guide.loadServers(retry: retry > 0)
      }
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
      if guide.step != .done {
        Button(guide.automatic ? "跳过" : "取消", action: leave)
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
    } else {
      leave()
    }
  }

  /// 第一页按返回键和点「跳过」一样，不保存选择，之后可以从设置重新打开。
  private func leave() {
    root.acknowledgeGuideNotices(guide)
    guide.skip()
    dismiss()
  }

  private var retryButton: some View {
    Button("重试") {
      nextFocused = true
      retry += 1
    }
  }

  private func progressLine(_ text: String) -> some View {
    HStack(spacing: 16) {
      ProgressView()
      Text(text)
        .font(.callout)
        .foregroundStyle(.secondary)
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
      progressLine("正在确认这个账号能用哪些功能，可以先点「下一步」。")
    } else if playback.isLibraryPermissionDenied {
      feature(AppSymbol.account, "当前账号没有媒体库与播放权限", requirement)
    } else if !playback.isSupported {
      feature(AppSymbol.account,
        guide.isVersionUnread ? "暂时无法确认能不能播放" : "当前 MoviePilot 版本不支持普通账号播放", requirement)
    } else if !playback.isEnabled() {
      feature(AppSymbol.account, "应用内播放已关闭", "可以在「设置 → 播放」里打开。")
    } else {
      let admin = guide.api.adminSessionProxy?.availability ?? .absent
      let canTry = guide.api.accessPolicy.canSubscribe(to: "电视剧")
      switch admin {
      case .ready:
        lead("可以正常播放媒体库的影片。")
        feature(AppSymbol.success, canTry ? "单集试看和查找蓝光原盘也能用" : "查找蓝光原盘也能用",
          "会使用这台 Apple TV 上保存的管理员账号，不用切换。", tint: .green)
      case .checking:
        lead("可以正常播放媒体库的影片。")
        progressLine("正在确认本机保存的管理员账号，可以先点「下一步」。")
      case .absent, .unavailable, .signInRequired:
        lead(admin == .absent
          ? "可以正常播放媒体库的影片。再添加这个 MoviePilot 的管理员账号，还可以："
          : "可以正常播放媒体库的影片。本机保存的管理员账号暂时用不了，影响以下功能：")
        feature(AppSymbol.subscriptionTrial, "单集试看",
          canTry ? "追剧前先下载一集看看。" : "追剧前先下载一集看看，还需要电视剧订阅权限。")
        if !guide.api.canReadLocalDisc {
          feature(AppSymbol.bluRayDisc, "查找蓝光原盘", "播放媒体库没收录的蓝光文件夹。")
        }
        note(admin == .absent
          ? "在「设置」顶部的账号页点「添加账号」，登录后再切回来。注意：添加后，家人也能切换到管理员账号。"
          : "可以在「设置」顶部的账号页检查或重新登录。")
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
        "想和家人分开记录观看进度，请在 MoviePilot 网页的「个人信息」里绑定媒体服务器账号。", tint: .secondary)
    }
  }

  @ViewBuilder private var servers: some View {
    if loading {
      ProgressView().frame(maxWidth: .infinity, minHeight: 340, alignment: .center)
    } else if !guide.canChooseServers {
      lead(requirement)
      if guide.isVersionUnread && !guide.api.playbackAvailability.isLibraryPermissionDenied { retryButton }
    } else if guide.serverState.failureMessage != nil {
      lead("可以重试，也可以直接继续，原来的选择不变。")
      retryButton
    } else if guide.servers.isEmpty {
      lead(guide.api.canRequestSuperUserEndpoints
        ? "在 MoviePilot 里添加后，就能在电视上看片。"
        : "请管理员在 MoviePilot 里添加媒体服务器，之后就能在电视上看片。")
    } else if let only = guide.onlyEnabledServer {
      lead("目前只有这一台，继续即可。")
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
    } else {
      // 说明都放在列表上面。列表长了以后，最后一台下面的文字没有焦点，滚不到。
      if guide.servers.count == 1 {
        lead("打开后才能浏览和播放里面的影片。")
      } else {
        lead("只留常看的，媒体库加载更快。关闭后看不到里面的影片，以后可以再打开。")
        note("只影响这台 Apple TV，同一 MoviePilot 的账号共用。")
        HStack(spacing: 16) {
          // 全部关闭时原位换成提醒，列表不会上下跳。
          Text(guide.selected.isEmpty
            ? "已全部关闭，将不能浏览和播放" : "已选 \(guide.selected.count) / \(guide.servers.count) 台")
            .font(.callout)
            .foregroundStyle(guide.selected.isEmpty ? Color.orange : .secondary)
            .monospacedDigit()
          Spacer()
          Button("全部启用") { guide.selectAllServers() }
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
    }
  }

  @ViewBuilder private var disc: some View {
    lead("有些蓝光原盘不会出现在媒体库里，要手动查找才能播放。")
    choice("会看，显示查找按钮", "在播放选项里显示「查找蓝光原盘」。",
      selected: guide.discMode == .automatic) { guide.chooseDisc(.automatic) }
    choice("不看，隐藏按钮", "播放选项更简洁，不影响媒体库已收录的原盘。",
      selected: guide.discMode == .hide) { guide.chooseDisc(.hide) }
    if guide.discMode == .show {
      note("现在设为始终显示，不选就保持不变。")
    }
  }

  @ViewBuilder private var detail: some View {
    lead("点开豆瓣、Bangumi、AniList 或媒体库里的影片时，打开哪种页面。")
    choice("统一用 TMDB 详情页（推荐）", "选集、播放和订阅都在同一页，也显示豆瓣短评和推荐。",
      selected: guide.detail == .unified) { guide.chooseDetail(.unified) }
    choice("保留各自的详情页", "从哪里点开，就看哪里的详情页。",
      selected: guide.detail == .original) { guide.chooseDetail(.original) }
    switch guide.detail {
    case .unified: EmptyView()
    case .original:
      if guide.explainsLibraryDiscSearch { note("查找蓝光原盘需要打开 TMDB 详情页。") }
    case nil:
      note("你之前在设置里分别选过，不选就保持原样。")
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
    feature(AppSymbol.info, "长按影片卡片有更多操作",
      guide.canUseResourceOrSubscribeShortcuts ? "比如订阅、搜索资源和切换详情页。" : "比如切换详情页。", tint: .secondary)
    note("以后可以在「设置」里修改，或从「设置 → 关于」重新打开引导。")
  }
}
