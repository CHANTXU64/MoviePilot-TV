import SwiftUI

/// 面板每次选文件都有独立的版本和轨道。切走后，即使旧菜单或请求仍在运行，也只能更改旧的选择。
@MainActor @Observable
final class EpisodePanelFile {
  nonisolated deinit {}

  struct Request: Equatable {
    let episode: Int?
    let candidate: EpisodeFileCandidate?
    let availability: EpisodeAvailability?
    var retry = 0

    // 进度或清单时间戳刷新不丢掉已经选好的版本和轨道。身份、依据或用途改变才重新加载。
    static func == (lhs: Self, rhs: Self) -> Bool {
      lhs.retry == rhs.retry && lhs.candidate?.remembered == rhs.candidate?.remembered
        && lhs.candidate?.isManualOnly == rhs.candidate?.isManualOnly
        && lhs.candidate?.recoveryDates == rhs.candidate?.recoveryDates
        && (lhs.candidate?.match == nil) == (rhs.candidate?.match == nil) && lhs.hasSameFile(as: rhs)
    }

    /// 其他服务器后来补齐同一集时，保留已经展示的确定文件及轨道。主动核对后重新按列表选择。
    func retainedCandidate(in candidates: [EpisodeFileCandidate], episode: Int?, retry: Int) -> EpisodeFileCandidate? {
      guard self.episode == episode, self.retry == retry, let candidate, candidate.confirmed,
        candidates.first?.remembered != true else { return nil }
      return candidates.first(where: candidate.stillMatches)
    }

    /// 别服先返回时先保留已展示的请求和草稿，等本服有结论才按新的 retry 重读轨道。
    func retainingDraft(from previous: Self?, pending: PendingEpisodeFiles) -> Self {
      guard let previous, let candidate, pending.contains(candidate), hasSameFile(as: previous)
      else { return self }
      return previous
    }

    func hasSameFile(as other: Self) -> Bool {
      guard episode == other.episode else { return false }
      if let a = candidate, let b = other.candidate {
        return a.sharesTrackDraft(with: b)
      }
      return candidate == other.candidate && availability == other.availability
    }
  }

  let request: Request
  private(set) var selection: EpisodeFileSelection?
  private(set) var failed = false
  private var draft: EpisodeFileSelection?

  /// 刷新同一文件时，保留人工改过的选择直到版本和轨道核对完毕。
  func restoringSelection(for next: Request?) -> EpisodeFileSelection? {
    guard let next, request.hasSameFile(as: next) else { return nil }
    return draft ?? (request != next ? selection : nil)
  }

  func isRestoringPick(for next: Request?) -> Bool {
    restoringSelection(for: next)?.pick != nil
  }

  init(_ request: Request) { self.request = request }

  func load(
    preserving previous: EpisodePanelFile? = nil, using read: (EpisodeFileCandidate?) async -> EpisodeFileDetails?
  ) async {
    // 主动核对需要重新读文件。只在同一文件的版本和轨道也没变时沿用面板里尚未起播的选择。
    draft = previous.flatMap { request.hasSameFile(as: $0.request) ? $0.selection ?? $0.draft : nil }
    defer { draft = nil }
    let details = await read(request.candidate)
    guard !Task.isCancelled else { return }
    guard let details, request.candidate == nil || request.candidate?.id == details.file else {
      failed = true
      return
    }
    selection = EpisodeFileSelection(details, preserving: draft)
  }

  /// 别服补齐或等待轨道时保留当前文件，只有主动换文件才按另选副本重读整剧。
  enum Pin {
    case menu(EpisodeFileCandidate)
    case retained(EpisodeFileCandidate)

    var candidate: EpisodeFileCandidate {
      switch self {
      case .menu(let file), .retained(let file): file
      }
    }

    var selectedFromMenu: Bool {
      if case .menu = self { return true }
      return false
    }
  }

  @discardableResult
  func update(_ value: EpisodeFileSelection, pin: Pin? = nil) -> Pin? {
    guard value.details == selection?.details else { return pin }
    selection = value
    guard pin == nil, value.pick != nil, let file = request.candidate else { return pin }
    return .retained(file)
  }
}

/// 同一份状态决定面板文案、可见控件和实际起播参数。旧文件只能在原服务器未能核实时保留。
@MainActor
struct EpisodePanelSelection {
  let panel: EpisodeEntry.Panel
  let request: EpisodePanelFile.Request?
  let active: EpisodeFileSelection?
  let choice: EpisodePlaybackChoice
  let offersPlayback: Bool

  func watchMarkTarget(rechecking: Bool, saving: Bool) -> WatchMarkTarget? {
    guard !rechecking, !saving, let selected = choice.file, let active,
      active.details.file == selected.id, let id = active.watchMarkItemID else { return nil }
    return .episode(selected, versionItemID: id)
  }

  /// 版本还没读完，或按钮暂时不能用时，先按这份文件占住「标为已看」的位置。确定没有这个按钮时为 nil。
  func pendingWatchMarkTarget(failed: Bool) -> WatchMarkTarget? {
    guard !failed, request != nil, let selected = choice.file else { return nil }
    if active != nil { return watchMarkTarget(rechecking: false, saving: false) }
    return .episode(selected, versionItemID: nil)
  }

  var playTitle: String {
    panel.proceedsDespiteWarning && choice.file?.usesCardPermission != true ? "仍要播放" : "播放"
  }

  init(
    entry: EpisodeEntry, episode: Int?, current: EpisodeFileCandidate?, pin: EpisodePanelFile.Pin?,
    file: EpisodePanelFile?, pending: PendingEpisodeFiles, retry: Int, searching: Bool
  ) {
    let retained = current.map(pending.contains) == true
    offersPlayback = !pending.catalogUnavailable && (entry.offersPlayback || retained)
    let selection = pin?.candidate ?? (retained ? current : nil)
    if offersPlayback, selection == nil || current != nil {
      request = EpisodePanelFile.Request(
        episode: episode, candidate: current, availability: entry.availability, retry: retry
      ).retainingDraft(from: file?.request, pending: pending)
    } else {
      request = nil
    }
    active = file?.request == request ? file?.selection : nil
    let preview = active?.details.candidate
    let dateWarning = current?.match?.requiredCardDate != nil && preview?.match?.acceptsCardPlayback == false
    let displayed = preview?.isManualOnly == true || dateWarning ? preview : current
    let content: EpisodeEntry.Panel
    if pending.catalogUnavailable {
      // 试看入库状态可以跨重读保留，但不能替代本轮服务器目录。
      content = .init(.caution, "未能读取媒体服务器配置", entry.availability?.message, buttons: [.recheck])
    } else {
      content = offersPlayback ? Self.panel(for: entry, chosen: dateWarning ? displayed : selection, current: displayed) : entry.panel
    }
    // 取消针对本机的试看订阅，和文件是否可播、服务器目录是否可读无关。
    panel = entry.cancellableSubscriptionID.map { content.adding(.cancelTrial(subscriptionID: $0)) } ?? content
    // 选轨已经绑定预览的文件。仅因仍在搜索、保留草稿而锁定它，不代表用户另选了副本。
    let lockFile = dateWarning || displayed?.isManualOnly == true || pin?.selectedFromMenu == true
      || (active?.pick == nil && (searching || selection != nil))
    choice = EpisodePlaybackChoice(file: displayed, isFileChosen: lockFile, pick: active?.pick)
  }

  static func panel(
    for entry: EpisodeEntry, chosen: EpisodeFileCandidate?, current: EpisodeFileCandidate?
  ) -> EpisodeEntry.Panel {
    if chosen != nil, current == nil, entry.offersPlayback {
      return .init(.caution, "选中的文件已不可用", "请重新选择文件，或重新核对这一集。", buttons: [.recheck])
    }
    guard let current else { return entry.panel }
    if current.sidecar == .matched {
      return .init(.ready, "可以播放", "同名 NFO 中的单集编号与本集一致", buttons: [.play, .recheck])
    }
    let panel: EpisodeEntry.Panel
    if chosen == nil && !current.isManualOnly {
      panel = entry.panel
    } else if !current.confirmed, let match = current.match {
      panel = EpisodeEntry(
        availability: .uncertain(server: current.id.server, match: match),
        allowsSeasonDateOffset: entry.allowsSeasonDateOffset).panel
    } else {
      panel = EpisodeEntry(availability: .playable(server: current.id.server)).panel
    }
    return current.sidecar == .canCheck ? panel.adding(.recheck) : panel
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
  var load = PlaybackPanelLoad.ready
  private var isRechecking: Bool { load.blocksControls }
  private var isSearching: Bool { load.isReading || isRechecking }
  var pendingFiles = PendingEpisodeFiles()
  var incompleteServers: [String] = []
  var retry = 0
  let candidates: [EpisodeFileCandidate]
  var episodeNumbers: [Int: Int] = [:]
  var onSelectFile: () -> Void = {}
  var canReadDiscTitles = false
  /// 这一集的蓝光原盘；nil 时不提供查找，也没有已知的盘。
  var discSearch: ((EpisodePlaybackChoice) -> DiscSearch?)? = nil
  var onPlayDisc: (DiscPlayback) -> Void = { _ in }
  let loadFile: (EpisodeFileCandidate?) async -> EpisodeFileDetails?
  let onRemember: (EpisodeFileCandidate) async throws -> Void
  let onAction: (EpisodeEntry.PanelButton, EpisodePlaybackChoice) -> Void
  var favorites: MediaFavorites?
  var watchMarks: ManualWatchMarks?
  /// 这一集在对应媒体库里的条目，nil 时没有收藏按钮。
  var favoriteChild: FavoriteChild?

  private enum FocusButton: Hashable { case action(Int), search }
  @FocusState private var focusedButton: FocusButton?
  @State private var file: EpisodePanelFile?
  /// 只延续本面板按下重读后、清单已返回但对应轨道仍未就绪的加载状态。
  @State private var pendingTrackRetry: Int?
  /// 用户在本面板按下重读，到这一轮清单读完为止。自动核对不算，不让按钮转圈。
  @State private var isReloading = false
  @State private var pin: EpisodePanelFile.Pin?
  private var chosen: EpisodeFileCandidate? { pin?.candidate }
  @State private var pending: EpisodeFileCandidate?
  @State private var saving: EpisodeFileCandidate?
  @State private var awaitingUpdate: EpisodeFileCandidate?
  @State private var problem: String?
  @State private var discs = DiscPanelSelection()
  /// 按下用不了的「试看」的次数，每按一次高亮一次原因。
  @State private var reasonHighlights = 0

  private func panelCandidate(_ file: EpisodeFileCandidate) -> EpisodeFileCandidate {
    file.forPanel(isDefault: file.id == candidates.first?.id && entry.uncertainMatch?.match.acceptsCardPlayback == true)
  }

  private var current: EpisodeFileCandidate? {
    guard let chosen else {
      let retained = file?.request.retainedCandidate(in: candidates, episode: episode.tmdbEpisodeID, retry: retry)
      return (retained ?? candidates.first).map(panelCandidate)
    }
    // 首选变化通知可能先于保存回调。此时用重新核实过的同一文件承接草稿，避免中间出现空选择。
    if (saving ?? awaitingUpdate)?.id == chosen.id,
      let updated = candidates.first(where: chosen.matchesFile) {
      return panelCandidate(updated)
    }
    return candidates.first(where: chosen.stillMatches)?.forPanel(isDefault: chosen.usesCardPermission)
  }

  private var presentation: EpisodePanelSelection {
    EpisodePanelSelection(
      entry: entry, episode: episode.tmdbEpisodeID, current: current, pin: displayedChoice,
      file: file, pending: pendingFiles, retry: retry, searching: isSearching)
  }

  private var fileRequest: EpisodePanelFile.Request? { presentation.request }
  private var activeFile: EpisodeFileSelection? { presentation.active }
  private var readingRetry: Bool {
    (isReloading && load.isRetrying) || (pendingTrackRetry == retry && fileRequest?.retry == retry && activeFile == nil && fileProblem == nil)
  }

  private var fileFailed: Bool { file?.request == fileRequest && file?.failed == true }

  private var fileProblem: String? { fileFailed ? "未能读取文件信息，请重新读取" : problem }

  /// 列表首项改变后，起播仍要复核面板正在显示的文件。
  private var displayedChoice: EpisodePanelFile.Pin? {
    if let pin { return pin }
    guard let current, current.id != candidates.first?.id else { return nil }
    return .retained(current)
  }

  private var searchDisc: DiscSearch? {
    let choice = presentation.choice
    return discSearch?(.init(file: choice.file, isFileChosen: choice.file != nil,
      pick: choice.pick ?? file?.restoringSelection(for: fileRequest)?.pick))
  }

  private var titlePick: EpisodeFilePick? {
    guard canReadDiscTitles, entry.canLocateDisc, presentation.choice.file?.isManualOnly != true else { return nil }
    return activeFile?.discTitlePick
  }

  /// 进入面板时已有文件或还在核对媒体库，先保留媒体库的播放入口。
  private var hasFile: Bool { presentation.offersPlayback || isSearching || entry.isCheckingAvailability }

  /// nil 表示选的是媒体库里的文件。
  private var selectedDisc: DiscPanelSelection.Current? { discs.current(in: searchDisc, hasFile: hasFile) }

  private var selectedPanel: EpisodeEntry.Panel {
    selectedDisc.map { Self.panel(for: $0, replacing: presentation.panel) } ?? presentation.panel
  }

  /// 选了蓝光原盘时，结论和「播放」都按盘写，试看等其他操作照旧。
  static func panel(for disc: DiscPanelSelection.Current, replacing panel: EpisodeEntry.Panel) -> EpisodeEntry.Panel {
    let buttons = [EpisodeEntry.PanelButton.play] + panel.buttons.filter { $0 != .play }
    // 不能试看的原因原来可能写在结论里，换掉结论后要写到按钮下面。
    let note = panel.trialNote ?? (buttons.allSatisfy(\.isEnabled) ? nil : panel.detail)
    return switch disc {
    case .disc: .init(.ready, "可以播放", "蓝光原盘", buttons: buttons, trialNote: note)
    case .undecided:
      .init(.caution, "找到蓝光原盘", "按“播放”确认原盘，或在“文件”里选择。", buttons: buttons, trialNote: note)
    }
  }

  var body: some View {
    let panel = selectedPanel
    let searchDisc = searchDisc
    let focus: FocusButton? = panel.defaultButtonIndex.map(FocusButton.action) ?? (searchDisc?.canSearch == true ? .search : nil)
    ReadingSheet(
      title: episode.cardTitle, blocks: Self.blocks(for: episode),
      // 能播时一打开就用大一号的，文件信息读到后面板不再变大。
      focusesBodyByDefault: focus == nil, size: presentation.offersPlayback || searchDisc != nil ? .expanded : .compact,
      minimumReadingHeight: presentation.offersPlayback || searchDisc != nil ? 160 : nil
    ) {
      sidebar(panel)
    } footer: {
      if presentation.offersPlayback || discs.discs(searchDisc) != nil {
        fileControls
      } else if entry.isCheckingAvailability || isSearching {
        PlaybackFileLoading(message: "正在查找播放文件")
      }
    }
    .task(id: fileRequest) {
      guard !Task.isCancelled else { return }
      problem = nil
      guard let request = fileRequest else {
        if pendingFiles.catalogUnavailable { return }
        if let old = file?.request.candidate, pendingFiles.contains(old) { return }
        file = nil
        return
      }
      let previous = file
      let next = EpisodePanelFile(request)
      file = next
      await next.load(preserving: previous, using: loadFile)
      if !Task.isCancelled, pendingTrackRetry == request.retry { pendingTrackRetry = nil }
    }
    .onChange(of: load) { _, state in
      if !state.isReading, !state.blocksControls { isReloading = false }
      if state == .ready, fileRequest?.retry != pendingTrackRetry { pendingTrackRetry = nil }
    }
    .alert(pending?.remembered == true ? "不再优先播放这个文件？" : "以后优先播放这个文件？",
           isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }),
           presenting: pending) { candidate in
      Button(candidate.remembered ? "取消首选" : "设为首选") { saving = candidate }
      Button(candidate.remembered ? "保留首选" : "取消", role: .cancel) {}
    } message: { candidate in
      let message = candidate.remembered
        ? "当前账号播放这一集时，将不再优先选择这个文件。"
        : "请确认这是「\(episode.cardTitle)」。以后用当前账号播放这一集时，会优先选择这个文件。"
      Text("\(message)\n\n\(candidate.label)")
    }
    .task(id: saving) {
      guard let requested = saving else { return }
      defer { saving = nil }
      guard let current, requested.stillMatches(current) else {
        problem = "播放文件已变化，请重新选择"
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
    .onChange(of: searchDisc?.episodeFile) { old, _ in
      if old != nil { discs.changeEpisodeFile() }
    }
    .onChange(of: (activeFile ?? file?.restoringSelection(for: fileRequest))?.sourceID) { old, new in
      if old != nil && new != nil && selectedDisc == nil { discs.manualTitle = false }
    }
    // 挂在整个面板上：只挂在左栏时，打开面板的默认焦点仍会落到右上的正文。
    .defaultFocus($focusedButton, focus)
    .onChange(of: panel.buttons) { old, new in
      guard case .action(let index) = focusedButton, old.indices.contains(index),
        (old + new).contains(where: { if case .stream = $0 { return true }; return false }) else { return }
      if let kept = new.firstIndex(of: old[index]) { focusedButton = .action(kept) }
      else { focusedButton = focus }
    }
  }

  private func reconcileSelection() {
    guard let expected = awaitingUpdate else { return }
    guard let updated = candidates.first(where: { $0.id == expected.id && $0.destination == expected.destination })
    else { awaitingUpdate = nil; return }
    if updated.remembered != expected.remembered {
      pin = nil
      awaitingUpdate = nil
    }
  }

  private var fileControls: some View {
    let usesDisc = selectedDisc != nil
    let manualTitle = titlePick != nil && discs.manualTitle
    let titlePicker = DiscTitlePicker(manual: $discs.manualTitle, isDisabled: saving != nil || isRechecking)
    return VStack(alignment: .leading, spacing: 16) {
      if isSearching { PlaybackFileLoading(message: "正在查找其他文件") }
      if !isSearching && !isRechecking && !incompleteServers.isEmpty {
        Text("未能读取\(incompleteServers.map { "“\($0)”" }.joined(separator: "、"))上的全部文件")
          .font(.caption).foregroundStyle(.secondary)
      }
      if !candidates.isEmpty || discs.discs(searchDisc) != nil { fileMenu }
      if usesDisc {
        titlePicker.applySheetStyles()
      } else if let file, let visible = activeFile {
        EpisodeFileSection(selection: Binding { file.selection ?? visible } set: { value in
          guard file.request == fileRequest else { return }
          pin = file.update(value, pin: pin)
        }, discTitle: titlePick == nil ? nil : titlePicker)
          .transition(.opacity)
      } else if fileRequest != nil, fileProblem == nil, !isRechecking {
        PlaybackFileLoading(message: "正在读取版本和轨道")
      }
      if usesDisc || manualTitle {
        Text("音轨和字幕在播放时选择。").font(.caption).foregroundStyle(.secondary)
      } else if let problem = fileProblem {
        Text(problem).font(.caption).foregroundStyle(.secondary)
      }
    }
    .animation(.default, value: activeFile != nil && !usesDisc)
    .padding(.top, 24)
  }

  private var fileMenu: some View {
    let disc = selectedDisc
    let discOptions = discs.discs(searchDisc)?.options ?? []
    let canChoose = candidates.count + discOptions.count > 1 || disc == .undecided
      || (disc == nil && current == nil && (chosen != nil || !discOptions.isEmpty))
    return HStack(spacing: 20) {
      if canChoose {
        filePicker(disc, discOptions: discOptions)
      } else if disc != nil, let option = discOptions.first {
        EpisodeFileRow(title: "文件", value: option.title, detail: option.detail, options: [], selection: .constant(option.value))
      }
      if disc == nil, let candidate = presentation.choice.file,
        candidate.remembered || activeFile?.details.supportsFileMemory == true
          && candidate.canRemember && (candidates.count > 1 || candidate.match != nil) {
        if !canChoose {
          Text(candidate.remembered ? "本集首选文件" : "确认是这一集后，可设为首选")
            .font(.caption).foregroundStyle(.secondary)
          Spacer()
        }
        Button(candidate.remembered ? "取消首选" : "设为本集首选") { pending = candidate }
      }
    }
    .disabled(saving != nil || isRechecking)
    .applySheetStyles()
  }

  private func filePicker(
    _ disc: DiscPanelSelection.Current?, discOptions: [PickerOption<PlaybackPanelItem>]
  ) -> some View {
    let options = candidates.enumerated().map { offset, item in
      let title = discOptions.isEmpty ? "文件 \(offset + 1)" : "媒体库文件 \(offset + 1)"
      return PickerOption(
        title: "\(title) · \(item.sourceLabel)", value: PlaybackPanelItem.file(item.id),
        detail: panelCandidate(item).menuDetail(episodeNumbers: episodeNumbers))
    } + discOptions
    let count = !candidates.isEmpty && !discOptions.isEmpty
      ? "媒体库 \(candidates.count) 项 · 原盘目录 \(discOptions.count) 项"
      : PlaybackPanelItem.countText(files: candidates.count, discs: discOptions.count)
    return Group {
      if let disc {
        let option = discOptions.first { $0.value == disc.item }
        PlaybackFileMenu(options: options, current: disc.item, value: option?.title ?? "选择蓝光原盘",
          detail: [option?.detail, count].compactMap { $0 }.joined(separator: " · "), choose: choose)
      } else if let current, let index = candidates.firstIndex(where: { $0.id == current.id }) {
        PlaybackFileMenu(options: options, current: .file(current.id), value: current.id.server,
          detail: count.map { [current.durationLabel, $0].compactMap { $0 }.joined(separator: " · ") }
            ?? current.fileDetail(position: index + 1, count: candidates.count), choose: choose)
          .accessibilityLabel("文件 \(index + 1)，\(count ?? "共 \(candidates.count) 份")，\(current.label)")
      } else {
        PlaybackFileMenu(options: options, current: nil, value: chosen == nil ? "选择文件" : "重新选择",
          detail: count, choose: choose)
      }
    }
  }

  private func choose(_ item: PlaybackPanelItem) {
    switch item {
    case .disc(let root): discs.choose(root)
    case .file(let id):
      discs.chooseFile(stopSearch: true)
      guard let next = candidates.first(where: { $0.id == id }), next.id != current?.id else { return }
      pendingTrackRetry = nil
      file = nil
      problem = nil
      awaitingUpdate = nil
      onSelectFile()
      pin = .menu(panelCandidate(next))
    }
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
        let needsCheck = readingRetry || !incompleteServers.isEmpty || (presentation.offersPlayback && (panel.proceedsDespiteWarning || fileProblem != nil))
        let buttons = needsCheck && !panel.buttons.contains(.recheck) ? panel.buttons + [.recheck] : panel.buttons
        if searchDisc?.canSearch == true { DiscSearchNotice(selection: discs) }
        if let first = buttons.first { panelButton(first, index: 0, note: panel.trialNote) }
        // 始终在第一个按钮下面，和电影的播放选项一样。
        if let searchDisc, searchDisc.canSearch {
          DiscSearchButton(
            search: searchDisc, selection: $discs, hasFile: { hasFile }, isDisabled: isRechecking || saving != nil
          ) {
            if focusedButton == .search { focusedButton = .action(0) }
          }
          .focused($focusedButton, equals: .search)
        }
        ForEach(Array(buttons.enumerated().dropFirst()), id: \.offset) { index, button in
          panelButton(button, index: index, note: panel.trialNote)
        }
        if !pendingFiles.catalogUnavailable {
          let selected = presentation.choice.file
          if let favorites, let child = favoriteChild?.selecting(selected) {
            ChildFavoriteButton(favorites: favorites, child: child, expected: favorites.expects(child),
              watchMarks: selected == nil && chosen == nil && !isRechecking && saving == nil ? watchMarks : nil)
          }
          let mark = presentation.watchMarkTarget(rechecking: isRechecking, saving: saving != nil)
          if let watchMarks, selectedDisc == nil, let target = mark ?? presentation.pendingWatchMarkTarget(failed: fileFailed) {
            WatchMarkButton(marks: watchMarks, target: target, waitingForDetail: mark == nil)
          }
        }
      }
    }
  }

  @ViewBuilder
  private func panelButton(_ button: EpisodeEntry.PanelButton, index: Int, note: String?) -> some View {
    actionButton(button, index: index)
    if case .trialUnavailable = button, let note {
      Text(note)
        .font(.caption)
        .modifier(HighlightedReason(trigger: reasonHighlights))
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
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
          // 「试看」下面没有另写原因时，原因就在这里。
          .modifier(HighlightedReason(trigger: panel.trialNote == nil ? reasonHighlights : 0))
          .fixedSize(horizontal: false, vertical: true)
      }
      if selectedDisc == nil, presentation.choice.file?.isManualOnly == true {
        Text("按所选文件的观看记录播放，不自动连播。")
          .font(.caption)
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

  /// 刷新后还在核对用户改过的版本、音轨、字幕或原盘标题，读完才能按原来的选择起播。
  private var isRestoringChoice: Bool {
    guard selectedDisc == nil else { return false }
    return file?.isRestoringPick(for: fileRequest) == true
      || (discs.manualTitle && file?.restoringSelection(for: fileRequest)?.discTitlePick != nil)
  }

  private var canPlay: Bool {
    guard selectedPanel.buttons.contains(.play), !isRechecking, !isRestoringChoice, saving == nil else { return false }
    return selectedDisc != nil || Self.canStartPlayback(
      chosen: chosen, current: current, needsConfirmation: entry.uncertainMatch?.match.requiresManualConfirmation == true,
      file: file, request: fileRequest)
  }

  /// 预览只提供版本和轨道，读取失败时仍可按默认设置启动已选文件。
  static func canStartPlayback(
    chosen: EpisodeFileCandidate?, current: EpisodeFileCandidate?, needsConfirmation: Bool,
    file: EpisodePanelFile? = nil, request: EpisodePanelFile.Request? = nil
  ) -> Bool {
    guard file?.isRestoringPick(for: request) != true else { return false }
    return current != nil || (chosen == nil && !needsConfirmation)
  }

  private func actionButton(_ button: EpisodeEntry.PanelButton, index: Int) -> some View {
    let title: String
    let systemImage: String
    var loadingTitle = ""
    var isLoading = false
    var isWaiting = false
    let cautious = selectedPanel.proceedsDespiteWarning
    switch button {
    case .play:
      title = selectedDisc == nil ? presentation.playTitle : "播放"
      systemImage = AppSymbol.play
      // 刷新和核对选择时灰着但不禁用，焦点能留在「播放」上，读完直接能按。
      isWaiting = isRechecking || isRestoringChoice
    case .stream:
      title = "边下边播"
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
      let reload = readingRetry || !incompleteServers.isEmpty || fileProblem != nil || entry.availabilityFailed
      title = reload ? "重新读取" : "重新核对"
      systemImage = AppSymbol.retry
      loadingTitle = "读取中"
      isLoading = readingRetry
      isWaiting = isRechecking && !readingRetry
    }
    return SheetActionButton(
      title: title, systemImage: systemImage, loadingTitle: loadingTitle, isLoading: isLoading, isWaiting: isWaiting,
      isDisabled: saving != nil || (button == .play && !canPlay && !isWaiting)
    ) {
      guard button.isEnabled else {
        reasonHighlights += 1
        UIAccessibility.post(notification: .announcement, argument: selectedPanel.trialNote ?? selectedPanel.detail)
        return
      }
      guard button != .play || canPlay else { return }
      if button == .play, let disc = discs.playback(in: searchDisc, hasFile: hasFile) { return onPlayDisc(disc) }
      if button == .play, discs.manualTitle, let pick = titlePick {
        return onAction(button, .init(file: presentation.choice.file ?? pick.candidate, isFileChosen: true, pick: pick))
      }
      if button == .recheck {
        pendingTrackRetry = retry + 1
        isReloading = true
      }
      onAction(button, presentation.choice)
    }
    // 用不了的按钮仍能聚焦，没聚焦时调暗。
    .opacity(button.isEnabled || focusedButton == .action(index) ? 1 : 0.5)
    .focused($focusedButton, equals: .action(index))
  }
}

/// 次要颜色的原因说明，`trigger` 变化时亮一下再暗回去。
private struct HighlightedReason: ViewModifier {
  let trigger: Int
  @Environment(\.accessibilityReduceMotion) private var reduceMotion

  func body(content: Content) -> some View {
    content.phaseAnimator([false, true], trigger: trigger) { text, isLit in
      text
        .foregroundStyle(isLit ? Color.primary : Color.secondary)
        .scaleEffect(isLit && !reduceMotion ? 1.05 : 1, anchor: .leading)
    } animation: { isLit in
      isLit ? .easeOut(duration: 0.15) : .easeInOut(duration: 0.5).delay(1.2)
    }
  }
}
