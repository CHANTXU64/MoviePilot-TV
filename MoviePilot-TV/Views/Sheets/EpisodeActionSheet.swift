import SwiftUI

/// 面板每次选文件都有独立的版本和轨道。切走后，即使旧菜单或请求仍在运行，也只能更改旧的选择。
@MainActor @Observable
final class EpisodePanelFile {
  struct Request: Equatable {
    let episode: Int?
    let candidate: EpisodeFileCandidate?
    let availability: EpisodeAvailability?
    var retry = 0

    // 进度或清单时间戳刷新不丢掉已经选好的版本和轨道。身份、依据或用途改变才重新加载。
    static func == (lhs: Self, rhs: Self) -> Bool {
      guard lhs.episode == rhs.episode, lhs.retry == rhs.retry else { return false }
      if let a = lhs.candidate, let b = rhs.candidate {
        return a.presentedInstance == b.presentedInstance && a.isTemporary == b.isTemporary
          && a.stillMatches(b) && b.stillMatches(a)
      }
      return lhs.candidate == rhs.candidate && lhs.availability == rhs.availability
    }
  }

  let request: Request
  private(set) var selection: EpisodeFileSelection?
  private(set) var failed = false

  init(_ request: Request) { self.request = request }

  func load(using read: (EpisodeFileCandidate?) async -> EpisodeFileDetails?) async {
    let details = await read(request.candidate)
    guard !Task.isCancelled else { return }
    if let selected = request.candidate, details?.file != selected.id {
      failed = true
      return
    }
    selection = details.map(EpisodeFileSelection.init)
  }

  func update(_ value: EpisodeFileSelection) {
    if value.details == selection?.details { selection = value }
  }
}

/// 单集面板：统一阅读 Sheet 的两栏形式。左栏是剧名、时长和播出日期，下面先用一句醒目的结论说这一集能不能播、
/// 试看到了哪一步，再用一两行小字说原因或下一步，最下面是能做的操作；右栏是简介，能播时下面是这份文件的
/// 视频、音频和字幕，可以改选（见 `EpisodeFileSection`）。没有应用内播放时左栏只有信息，和原来的单集详情一样。
///
/// 内容随集列表的状态实时变化（打开期间刷新试看进度），操作交给集列表执行：播放要先关掉面板再起播，
/// 按「试看」后面板也关掉，进度看卡片正中。
struct EpisodeActionSheet: View {
  let episode: MoviePilotEpisode
  let seriesTitle: String?
  let entry: EpisodeEntry
  /// 按下「取消试看」到服务给出结果之间。
  let isCancellingTrial: Bool
  /// 正在重新检查能不能播。
  let isRechecking: Bool
  var retry = 0
  let candidates: [EpisodeFileCandidate]
  let loadFile: (EpisodeFileCandidate?) async -> EpisodeFileDetails?
  let onRemember: (EpisodeFileCandidate) async throws -> Void
  let onAction: (EpisodeEntry.PanelButton, EpisodeFilePick?, EpisodeFileCandidate?) -> Void

  @FocusState private var focusedButton: Int?
  @State private var file: EpisodePanelFile?
  @State private var chosen: EpisodeFileCandidate?
  @State private var pending: EpisodeFileCandidate?
  @State private var saving: EpisodeFileCandidate?
  @State private var awaitingUpdate: EpisodeFileCandidate?
  @State private var problem: String?

  private var current: EpisodeFileCandidate? {
    guard let chosen else {
      return candidates.first?.forPanel(isDefault: entry.uncertainMatch?.match.acceptsCardPlayback == true)
    }
    return candidates.first(where: chosen.stillMatches)?.forPanel(isDefault: chosen.usesCardPermission)
  }

  private var fileRequest: EpisodePanelFile.Request? {
    guard entry.offersPlayback, chosen == nil || current != nil else { return nil }
    return .init(episode: episode.tmdbEpisodeID, candidate: current, availability: entry.availability, retry: retry)
  }

  private var activeFile: EpisodeFileSelection? {
    file?.request == fileRequest ? file?.selection : nil
  }

  private var fileProblem: String? {
    if chosen != nil && current == nil { return "选中的文件已不可用，请重新选择" }
    if file?.request == fileRequest && file?.failed == true { return "未能读取文件，请重新核对或选择其他文件" }
    return problem
  }

  private var selectedPanel: EpisodeEntry.Panel {
    guard chosen != nil, let current else { return entry.panel }
    if !current.confirmed, let match = current.match {
      return EpisodeEntry(
        availability: .uncertain(server: current.id.server, match: match),
        allowsSeasonDateOffset: entry.allowsSeasonDateOffset).panel
    }
    return EpisodeEntry(availability: .playable(server: current.id.server)).panel
  }

  var body: some View {
    let panel = selectedPanel
    ReadingSheet(
      title: episode.cardTitle, blocks: Self.blocks(for: episode),
      // 能播时一打开就用大一号的，文件信息读到后面板不再变大。
      focusesBodyByDefault: panel.defaultButtonIndex == nil, size: entry.offersPlayback ? .standard : .compact,
      minimumReadingHeight: entry.offersPlayback ? 160 : nil
    ) {
      sidebar(panel)
    } footer: {
      if entry.offersPlayback { fileControls }
    }
    .task(id: fileRequest) {
      guard !Task.isCancelled else { return }
      problem = nil
      guard let request = fileRequest else { file = nil; return }
      let next = EpisodePanelFile(request)
      file = next
      await next.load(using: loadFile)
    }
    .alert(pending?.remembered == true ? "忘记对应关系？" : "记住对应关系？",
           isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
           presenting: pending) { candidate in
      Button(candidate.remembered ? "忘记" : "记住") { saving = candidate }
      Button("取消", role: .cancel) {}
    } message: { candidate in
      Text(candidate.remembered ? "下次按媒体库信息自动匹配。" : "确认这份文件对应当前集，以后在本账号下优先使用。")
    }
    .task(id: saving) {
      guard let requested = saving else { return }
      defer { saving = nil }
      guard let current, requested.stillMatches(current) else {
        problem = "文件或对应关系已变化，请重新选择"
        return
      }
      do {
        try await onRemember(requested)
        // 变更通知可能在保存返回前或返回后到达。等新列表认领这次选择再切回默认项。
        if !Task.isCancelled { awaitingUpdate = requested }
      } catch {
        if !Task.isCancelled { problem = PlaybackError.message(for: error) }
      }
    }
    .onChange(of: awaitingUpdate) { _, _ in reconcileSelection() }
    .onChange(of: candidates) { _, _ in reconcileSelection() }
    // 挂在整个面板上：只挂在左栏时，打开面板的默认焦点仍会落到右上的正文。
    .defaultFocus($focusedButton, panel.defaultButtonIndex)
  }

  private func reconcileSelection() {
    guard let expected = awaitingUpdate else { return }
    guard let updated = candidates.first(where: { $0.id == expected.id && $0.destination == expected.destination })
    else { awaitingUpdate = nil; return }
    if updated.remembered != expected.remembered {
      chosen = nil
      awaitingUpdate = nil
    }
  }

  private var fileControls: some View {
    VStack(alignment: .leading, spacing: 16) {
      if !candidates.isEmpty { fileMenu }
      if let problem = fileProblem {
        Text(problem).font(.caption).foregroundStyle(.secondary)
      }
      if let file, let visible = activeFile {
        EpisodeFileSection(selection: Binding { file.selection ?? visible } set: { file.update($0) })
      }
    }
    .padding(.top, 24)
  }

  private var fileMenu: some View {
    let options = candidates.enumerated().map { offset, item in
      PickerOption(title: item.label, value: item.id, detail: "文件 \(offset + 1) · \(item.evidence)")
    }
    return VStack(alignment: .leading, spacing: 12) {
      if candidates.count > 1 || chosen != nil && current == nil {
        Menu {
          ForEach(options) { option in
            Button {
              guard let next = candidates.first(where: { $0.id == option.value }), next.id != current?.id else { return }
              file = nil
              problem = nil
              awaitingUpdate = nil
              chosen = next.forPanel(isDefault: next.id == candidates.first?.id
                && entry.uncertainMatch?.match.acceptsCardPlayback == true)
            } label: { option.menuLabel(truncatesTitle: false) }
          }
        } label: {
          HStack {
            Text("选择对应文件")
            Spacer()
            Text(current?.label ?? "重新选择").lineLimit(1)
            Image(systemName: AppSymbol.menuDisclosure)
          }
        }
        .menuStyle(.button)
        .disabled(saving != nil || isRechecking)
      }
      if let candidate = current {
        HStack {
          Text(candidate.evidence).font(.caption).foregroundStyle(.secondary)
          Spacer()
          if candidate.remembered || activeFile?.details.supportsFileMemory == true
            && candidate.canRemember && (candidates.count > 1 || !candidate.confirmed) {
            Button(candidate.remembered ? "忘记对应关系" : "记住对应关系") { pending = candidate }
              .disabled(isRechecking || saving != nil)
          }
        }
        if candidate.isTemporary {
          Text("本次从头播放，不保存进度，不自动播放下一集。").font(.caption)
        }
      }
    }
    .applySheetStyles()
  }

  static func blocks(for episode: MoviePilotEpisode) -> [ReadingBlock] {
    let overview = episode.displayOverview.map(ReadingSheetLayout.paragraphs) ?? []
    return overview.isEmpty ? [ReadingBlock("暂无简介", style: .secondary)] : overview.map { ReadingBlock($0) }
  }

  private func sidebar(_ panel: EpisodeEntry.Panel) -> some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 0) {
        if let seriesTitle = trimmedNonEmpty([seriesTitle]) {
          Text(seriesTitle)
            .font(.headline)
            .lineLimit(2)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.bottom, 24)
        }
        info
        if let headline = panel.headline {
          status(panel, headline: headline)
            .padding(.top, 32)
        }
      }
      .accessibilityElement(children: .combine)

      Spacer(minLength: 24)

      VStack(spacing: 20) {
        // 按位置标识按钮：状态变化时（试看 → 取消试看）第一个按钮还是同一个位置，焦点不跳走。
        let buttons = entry.offersPlayback && !panel.buttons.contains(.recheck) ? panel.buttons + [.recheck] : panel.buttons
        ForEach(Array(buttons.enumerated()), id: \.offset) { index, button in
          actionButton(button, index: index)
          if case .trialUnavailable = button, let note = panel.trialNote {
            Text(note)
              .font(.caption)
              .foregroundStyle(.secondary)
              .frame(maxWidth: .infinity, alignment: .leading)
              .fixedSize(horizontal: false, vertical: true)
          }
        }
      }
    }
  }

  /// 结论（图标加粗体）和下面的原因（次要颜色的小字）。
  private func status(_ panel: EpisodeEntry.Panel, headline: String) -> some View {
    VStack(alignment: .leading, spacing: 12) {
      Label {
        Text(headline)
      } icon: {
        Self.icon(for: panel.tone)
      }
      .font(.body.bold())
      .fixedSize(horizontal: false, vertical: true)
      if let detail = panel.detail {
        Text(detail)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
  }

  @ViewBuilder
  private static func icon(for tone: EpisodeEntry.Panel.Tone) -> some View {
    switch tone {
    case .ready: Image(systemName: AppSymbol.success).foregroundStyle(.green)
    case .caution: Image(systemName: AppSymbol.warning).foregroundStyle(.yellow)
    case .working: Image(systemName: AppSymbol.checking).foregroundStyle(.secondary)
    case .info: Image(systemName: AppSymbol.info).foregroundStyle(.secondary)
    }
  }

  @ViewBuilder
  private var info: some View {
    let runtime = episode.runtimeText
    let airDate = trimmedNonEmpty([episode.airDate])
    if runtime != nil || airDate != nil {
      VStack(alignment: .leading, spacing: 14) {
        if let airDate { SheetInfoTag(systemImage: AppSymbol.time, text: airDate) }
        if let runtime { SheetInfoTag(systemImage: AppSymbol.duration, text: runtime) }
      }
      .font(.caption)
      .foregroundStyle(.secondary)
      .monospacedDigit()
    }
  }

  private func actionButton(_ button: EpisodeEntry.PanelButton, index: Int) -> some View {
    let title: String
    let systemImage: String
    var loadingTitle = ""
    var isLoading = false
    let cautious = selectedPanel.proceedsDespiteWarning
    switch button {
    case .play:
      title = current?.isTemporary == true ? "仅本次播放" : cautious && current == nil ? "仍要播放" : "播放"
      systemImage = AppSymbol.play
    case .startTrial(let isRetry):
      title = cautious ? "仍要试看" : isRetry ? "重新试看" : "试看"
      systemImage = AppSymbol.subscriptionTrial
      loadingTitle = "试看中"
      isLoading = entry.trial.isStarting
    case .trialUnavailable(let isRetry):
      title = isRetry ? "重新试看" : "试看"
      systemImage = AppSymbol.subscriptionTrial
    case .cancelTrial:
      title = EpisodeTrialHoldNotice.cancelTitle
      systemImage = AppSymbol.unsubscribe
      loadingTitle = "取消试看中"
      isLoading = isCancellingTrial
    case .recheck:
      title = "重新核对"
      systemImage = AppSymbol.retry
      loadingTitle = "检查中"
      isLoading = isRechecking
    }
    return SheetActionButton(
      title: title, systemImage: systemImage, loadingTitle: loadingTitle, isLoading: isLoading,
      isDisabled: !button.isEnabled || saving != nil || (button == .play && (
        isRechecking || (chosen != nil || current?.isTemporary == true) && activeFile == nil))
    ) {
      let pick = activeFile?.pick
      let explicit = chosen != nil || pick != nil || current?.isTemporary == true
      onAction(button, pick, explicit ? current : nil)
    }
    .focused($focusedButton, equals: index)
  }
}
