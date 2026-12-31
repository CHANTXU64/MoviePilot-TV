import SwiftUI

/// 文件和轨道一起选择。重读时按服务器目标和条目核对，用户指定的文件失效后要等用户重新选。
struct MoviePlaybackPanel {
  private var phase = PlaybackPanelLoad.initial
  private(set) var options: [MovieFileOption] = []
  private var unreadServers: [String] = []
  private var partialServers: [String] = []
  private(set) var preferred: MovieFilePreference?
  private var automatic: ServerFileRef?
  private var editedPreference = false
  private(set) var searching = true
  private(set) var verifying: Set<String> = []
  private var chosen: MovieFile?
  private var chosenBookmark: MovieFileOption.Bookmark?
  private var selections: [ServerFileRef: EpisodeFileSelection] = [:]

  var current: MovieFileOption? {
    if let chosen {
      guard var option = options.first(where: { chosen.matches($0.file) }) else { return nil }
      guard let chosenBookmark else { return option.serverOption }
      guard let updated = option.bookmarks.first(where: {
        $0.root == chosenBookmark.root && $0.key == chosenBookmark.key
          && $0.state.localDisc?.partition == chosenBookmark.state.localDisc?.partition
      }) else { return nil }
      option.file.localWatchState = updated.state
      return option
    }
    return options.first { $0.id == automatic }
  }

  var isLoading: Bool { phase.blocksControls }
  /// 重读期间旧文件上的书签还不能选。没有文件时，手动读盘无需等待媒体库。
  var canChooseDisc: Bool { !isLoading || options.isEmpty }
  var isRefreshing: Bool { phase.isRetrying }
  var needsReselection: Bool { !searching && !options.isEmpty && chosen != nil && current == nil }
  /// 已经读完，媒体库里没有能播的文件。
  var noFiles: Bool { phase == .ready && options.isEmpty && unreadServers.isEmpty }
  var filesUnavailable: Bool { options.isEmpty && !noFiles }
  /// 已有文件时保留原选择。查找期间只要用户还没主动找盘，就等待媒体库给出默认文件。
  func prefersFile(afterSearch: Bool) -> Bool {
    !options.isEmpty || chosen != nil || (searching && !afterSearch)
  }

  /// 书签按账号和节目核实过，独立于查找缓存。只补到菜单，不恢复为整部电影的查找结果。
  func discEntries(_ discs: PanelDiscs?) -> [DiscInventory.Entry] {
    var entries = discs?.entries ?? []
    var seen = Set(entries.map(\.root))
    for bookmark in options.flatMap(\.bookmarks) where seen.insert(bookmark.root).inserted {
      entries.append(.init(root: bookmark.root, range: nil, verified: false))
    }
    return entries
  }
  var canPlay: Bool {
    guard phase != .refreshing else { return false }
    if let current {
      return !current.isReadingDetails || selections[current.id]?.pick == nil
    }
    return chosen == nil && !noFiles
  }
  var unverifiedPreferred: ServerFileRef? {
    guard let preferred, preferred.owner != nil, !verifying.contains(preferred.file.server),
      options.contains(where: { $0.id == preferred.file && $0.file.memoryOwner == nil }) else { return nil }
    return preferred.file
  }
  var missingPreferred: ServerFileRef? {
    guard !searching, let preferred, !verifying.contains(preferred.file.server),
      unverifiedPreferred == nil, !options.contains(where: \.file.isPreferred) else { return nil }
    return preferred.file
  }
  var showsFileRow: Bool {
    guard let current else { return false }
    return options.count > 1 || (!searching && (current.file.isPreferred || missingPreferred != nil))
  }
  var readingOtherFiles: Bool {
    phase.isReading && options.contains { $0.isReadingDetails && $0.id != current?.id }
  }
  var offersRetry: Bool {
    isRefreshing || (!isLoading && !phase.isReading && (unreadMessage != nil || needsReselection || missingPreferred != nil))
  }
  var selection: EpisodeFileSelection? {
    guard let current, !current.isReadingDetails else { return nil }
    return selections[current.id]
  }
  var choice: MoviePlaybackSheet.Choice? {
    guard canPlay, let current else { return nil }
    return .init(file: current.file, isFileChosen: chosen != nil, pick: current.resumeRoot == nil ? selection?.pick : nil)
  }

  /// 默认或记忆版本可以有独立的条目编号。选择未就绪时不能先写主条目。
  func watchMarkTarget(for movie: MediaInfo) -> WatchMarkTarget? {
    guard !isLoading, phase != .failed, !needsReselection, current?.isReadingDetails == false,
      let file = choice?.file, file.localWatchState?.localDisc == nil, let selection,
      selection.details.file == file.id, let id = selection.watchMarkItemID else { return nil }
    return .file(file.id, destination: file.destination, versionItemID: id, media: movie)
  }

  var unreadMessage: String? {
    if phase == .initial { return "正在读取播放文件…" }
    if isRefreshing || phase.isReading { return nil }
    if phase == .failed {
      return options.isEmpty ? "未能读取播放文件，请重新读取" : "重新读取失败，仍显示上次的文件"
    }
    if noFiles { return "未找到这部电影的可播放文件" }
    var messages: [String] = []
    if let unverifiedPreferred {
      messages.append("未能核实“\(unverifiedPreferred.server)”上的首选文件归属，已保留首选，请重新读取")
    }
    if !unreadServers.isEmpty {
      messages.append("没有读到\(unreadServers.map { "“\($0)”" }.joined(separator: "、"))上的文件")
    }
    if !partialServers.isEmpty {
      messages.append("未能读取\(partialServers.map { "“\($0)”" }.joined(separator: "、"))上的全部文件信息")
    }
    if let current, current.details == nil {
      messages.append("未能读取当前文件信息，仍可直接播放")
    } else if options.contains(where: { $0.details == nil }) {
      messages.append("部分文件的版本和轨道未读全，请重新读取")
    }
    return messages.joined(separator: "。").nilIfBlank
  }

  mutating func beginRefresh() {
    editedPreference = false
    phase = .refreshing
    searching = true
  }

  mutating func load(_ list: MovieFileList?, header: MovieFileTarget? = nil, partial: Bool = false) {
    // 重读时保留旧草稿直到有文件读完版本和轨道，不因其他服务器仍在查找而锁住已核实的文件。
    if phase == .refreshing && partial && list?.options.contains(where: { $0.details != nil }) != true { return }
    guard var list else {
      searching = false
      verifying = []
      editedPreference = false
      for index in options.indices where options[index].isReadingDetails {
        options[index].isReadingDetails = false
        selections[options[index].id] = nil
      }
      phase = .failed
      return
    }
    if editedPreference { list.preferred = preferred }
    if !partial { editedPreference = false }
    phase = phase.publishing(partial: partial)
    searching = !list.searching.isEmpty
    verifying = list.verifying
    let previous = options
    let previousFile = current?.file
    options = list.keepingUnread(from: previous)
    automatic = list.automatic(in: options, header: header, retaining: partial ? nil : previousFile)?.id
    unreadServers = list.unreadServers
    partialServers = list.partialServers
    preferred = list.preferred
    if chosen != nil, let current { chosen = current.file }
    var updated: [ServerFileRef: EpisodeFileSelection] = [:]
    for option in options {
      let draft = previous.contains { $0.file.matches(option.file) } ? selections[option.id] : nil
      if option.isReadingDetails || draft?.details == option.details {
        updated[option.id] = draft
      } else {
        updated[option.id] = option.details.map { EpisodeFileSelection($0, preserving: draft) }
      }
    }
    selections = updated
  }

  mutating func choose(_ file: MovieFile) {
    guard !isLoading else { return }
    chosenBookmark = nil
    chosen = file
  }

  /// 查找结果只提供目录。选回一张看过的盘时，沿用保存进度的文件和节目。
  mutating func choose(_ item: PlaybackPanelItem, available: PanelDiscs?, discs: inout DiscPanelSelection) -> Bool {
    switch item {
    case .file(let id):
      guard !isLoading, let option = options.first(where: { $0.id == id }) else { return false }
      choose(option.file)
      discs.chooseFile()
    case .disc(let root):
      guard canChooseDisc else { return false }
      let matches = options.flatMap { option in
        option.bookmarks.filter { $0.root == root }.map { (option.file, $0) }
      }
      if let (file, bookmark) = matches.max(by: {
        ($0.1.state.lastPlayedAt ?? .distantPast) < ($1.1.state.lastPlayedAt ?? .distantPast)
      }) {
        chosen = file
        chosenBookmark = bookmark
        discs.chooseFile()
      } else if available?.entries.contains(where: { $0.root == root }) == true {
        discs.choose(root)
      } else { return false }
    }
    return true
  }

  mutating func update(_ value: EpisodeFileSelection, for file: MovieFile) {
    guard !isLoading, let current, file.matches(current.file), value.details == selection?.details else { return }
    selections[file.id] = value
    if value.pick != nil { choose(current.file) }
  }

  /// 确认框打开时，轨道和分卷仍可能返回。只核对本次操作绑定的文件、归属和动作。
  func canConfirmPreference(_ option: MovieFileOption?, previous: MovieFilePreference?) -> Bool {
    guard !isLoading, previous == preferred else { return false }
    guard let option else { return !searching && (missingPreferred != nil || unverifiedPreferred != nil) }
    guard let current, option.file.matches(current.file), option.file.memoryOwner != nil,
      option.file.memoryOwner == current.file.memoryOwner, option.file.isPreferred == current.file.isPreferred else { return false }
    return current.canChangePreference
  }

  mutating func setPreferred(_ file: MovieFile?, enabled: Bool) {
    if let file { choose(file) }
    editedPreference = phase.isReading
    preferred = enabled ? file?.preference : nil
    for index in options.indices {
      options[index].file.isPreferred = preferred?.matches(options[index].file) == true
    }
  }
}

/// 电影详情页的「播放选项」：版式和单集面板相同，右栏底部可以改选文件、版本、音频和字幕（见 `EpisodeFileSection`）。
/// 没改的项显示起播时会自动选的那个；改了的只交给面板里的「播放」，直接关掉不生效。
struct MoviePlaybackSheet: View {
  typealias Choice = PlaybackFileChoice<MovieFile>

  let movie: MediaInfo
  /// 媒体库里没有这部电影时只列蓝光原盘，不读取文件。
  var inLibrary = true
  /// 首屏「播放」现在会接着播。文件读出来之前按钮按它写。
  let resumes: Bool
  let header: MovieFileTarget?
  let loadFiles: (@escaping @MainActor (MovieFileList) -> Void) async -> MovieFileList?
  /// 传入新文件和确认时的首选。新文件为 nil 时取消首选。
  let setPreferred: ((MovieFile?, MovieFilePreference?) -> Bool)?
  var watchMarks: ManualWatchMarks?
  var searchDisc: (MovieFile?) -> DiscSearch? = { _ in nil }
  /// 文件没读出来时为 nil，按首屏「播放」播。
  let onPlay: (Choice?) -> Void
  var onPlayDisc: (DiscPlayback) -> Void = { _ in }
  var onOpenDiscDetail: (() -> Void)? = nil

  private enum FocusedButton { case play, search }
  @FocusState private var focusedButton: FocusedButton?
  @State private var panel = MoviePlaybackPanel()
  @State private var discs = DiscPanelSelection()
  @State private var showsFolderEntry = false
  @State private var checkedFolder: DiscInventory?
  private struct LoadRequest: Equatable {
    let inLibrary: Bool
    let retry: Int
  }
  @State private var retry = 0
  private struct PreferenceChange {
    let option: MovieFileOption?
    let previous: MovieFilePreference?
    var isRemoval: Bool { option?.file.isPreferred ?? true }
    var description: String {
      guard let option else { return previous.map { "“\($0.file.server)”上的首选文件记录" } ?? "" }
      return [option.title, option.detail].compactMap { $0 }.joined(separator: "\n")
    }
  }
  @State private var pending: PreferenceChange?
  @State private var problem: String?

  private var current: MovieFileOption? { panel.current }
  private var options: [MovieFileOption] { panel.options }
  private var search: DiscSearch? { searchDisc(current?.file) }
  private var hasFile: Bool { inLibrary && panel.prefersFile(afterSearch: discs.found != nil) }
  /// nil 表示选的是媒体库里的文件。
  private var selectedDisc: DiscPanelSelection.Current? { discs.current(in: search, hasFile: hasFile) }
  private var canPlay: Bool { selectedDisc != nil || inLibrary && panel.canPlay }

  var body: some View {
    ReadingSheet(
      title: movie.cleanedTitle ?? movie.title, blocks: Self.blocks(for: movie),
      focusesBodyByDefault: false, size: .expanded, minimumReadingHeight: 160
    ) {
      sidebar
    } footer: {
      fileControls
    }
    .task(id: LoadRequest(inLibrary: inLibrary, retry: retry)) {
      guard inLibrary else { return }
      let loaded = await loadFiles { list in
        panel.load(list, header: header, partial: true)
      }
      guard !Task.isCancelled else { return }
      panel.load(loaded, header: header)
    }
    .sheet(isPresented: $showsFolderEntry, onDismiss: selectCheckedFolder) {
      if let search {
        MovieDiscFolderSheet(search: search) { result in
          checkedFolder = result
          showsFolderEntry = false
        }
      }
    }
    .alert(
      pending?.isRemoval == true ? "不再优先播放这个文件？" : "以后优先播放这个文件？",
      isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending
    ) { change in
      Button(change.isRemoval ? "取消首选" : "设为首选") { apply(change) }
      Button(change.isRemoval ? "保留首选" : "取消", role: .cancel) {}
    } message: { change in
      let message = change.isRemoval
        ? "当前账号播放这部电影时，将不再优先选择这个文件。"
        : "以后用当前账号播放这部电影时，会优先选择这个文件。"
      Text("\(message)\n\n\(change.description)")
    }
    // 挂在整个面板上：只挂在左栏时，打开面板的默认焦点仍会落到右栏。
    .defaultFocus($focusedButton, canPlay ? .play : .search)
  }

  private func selectCheckedFolder() {
    defer { checkedFolder = nil }
    guard let result = checkedFolder, let search, result.work == DiscWork(search.media),
      let root = result.entries.first?.root else { return }
    discs.includeFolder(result, in: search)
    choose(.disc(root))
    if problem == nil && canPlay { focusedButton = .play }
  }

  private func apply(_ change: PreferenceChange) {
    guard let setPreferred, panel.canConfirmPreference(change.option, previous: change.previous) else {
      problem = "播放文件已变化，请重新选择"
      return
    }
    guard setPreferred(change.isRemoval ? nil : change.option?.file, change.previous) else {
      problem = "未能保存首选文件，请重新读取后重试"
      return
    }
    problem = nil
    panel.setPreferred(change.option?.file, enabled: !change.isRemoval)
  }

  static func blocks(for movie: MediaInfo) -> [ReadingBlock] {
    let overview = movie.overview.map(ReadingSheetLayout.paragraphs) ?? []
    return overview.isEmpty ? [ReadingBlock("暂无简介", style: .secondary)] : overview.map { ReadingBlock($0) }
  }

  private var sidebar: some View {
    VStack(alignment: .leading, spacing: 0) {
      VStack(alignment: .leading, spacing: 14) {
        if let date = trimmedNonEmpty([movie.release_date, movie.year]) {
          SheetInfoTag(systemImage: AppSymbol.time, text: date)
        }
        if let runtime = movie.runtime, runtime > 0 {
          SheetInfoTag(systemImage: AppSymbol.duration, text: "\(runtime) 分钟")
        }
      }
      .font(.caption)
      .foregroundStyle(.secondary)
      .monospacedDigit()
      .accessibilityElement(children: .combine)

      Spacer(minLength: 24)

      VStack(spacing: 20) {
        if search?.canSearch == true { DiscSearchNotice(selection: discs) }
        SheetActionButton(
          title: selectedDisc == nil && (current?.file.watchState.resumes ?? resumes) ? "继续播放" : "播放",
          systemImage: AppSymbol.play, loadingTitle: "", isLoading: false, isDisabled: !canPlay
        ) {
          if let disc = discs.playback(in: search, hasFile: hasFile, movieFilesUnavailable: inLibrary && panel.filesUnavailable) {
            return onPlayDisc(disc)
          }
          guard canPlay else { return }
          onPlay(panel.choice)
        }
        .focused($focusedButton, equals: .play)
        if let search, search.canSearch {
          DiscSearchButton(search: search, selection: $discs, hasFile: { inLibrary && panel.prefersFile(afterSearch: true) }) {
            if focusedButton == .search { focusedButton = .play }
          }
          .focused($focusedButton, equals: .search)
          if discs.canEnterFolder(in: search) {
            SheetActionButton(title: "手动指定目录", systemImage: AppSymbol.discMappingDirectory,
              loadingTitle: "", isLoading: false, isDisabled: inLibrary && !panel.canChooseDisc) { showsFolderEntry = true }
          }
        } else if let onOpenDiscDetail {
          LibraryDiscSearchButton(isEpisode: false, openTMDB: onOpenDiscDetail)
            .focused($focusedButton, equals: .search)
        }
        if let watchMarks, selectedDisc == nil, let target = panel.watchMarkTarget(for: movie) {
          WatchMarkButton(marks: watchMarks, target: target)
        }
        // 重读期间按钮不能消失，否则焦点会跳走。
        if inLibrary, panel.offersRetry || problem != nil {
          SheetActionButton(
            title: "重新读取", systemImage: AppSymbol.retry, loadingTitle: "读取中", isLoading: panel.isRefreshing
          ) {
            problem = nil
            panel.beginRefresh()
            retry += 1
          }
        }
      }
    }
  }

  private var fileControls: some View {
    let available = discs.discs(search)
    let entries = panel.discEntries(available)
    // 书签续播只改变勾选和展示。按「继续播放」仍需核对保存的节目和进度。
    let resume = entries.first { $0.root == current?.resumeRoot }
    let disc = selectedDisc ?? resume.map(DiscPanelSelection.Current.disc)
    let discOptions = PanelDiscs.options(for: entries, unchecked: available?.unchecked ?? [])
    return VStack(alignment: .leading, spacing: 16) {
      if let disc {
        discRow(disc, options: fileOptions + discOptions)
        // 音轨和字幕要打开盘才知道。
        Text("音轨和字幕在播放时选择。").font(.caption).foregroundStyle(.secondary)
      } else if panel.needsReselection || (current == nil && (!discOptions.isEmpty || !options.isEmpty)) {
        if panel.needsReselection {
          Text("选中的文件已不可用，请重新选择文件或重新读取。").font(.caption)
        }
        PlaybackFileMenu(options: fileOptions + discOptions, current: nil,
          value: panel.needsReselection ? "重新选择文件" : "选择文件",
          detail: PlaybackPanelItem.countText(files: options.count, discs: discOptions.count), choose: choose)
          .applySheetStyles()
      } else if let current, panel.showsFileRow || !discOptions.isEmpty {
        fileRow(current, options: fileOptions + discOptions)
      }
      if inLibrary {
        fileMessages(usesDisc: disc != nil)
      } else if disc == nil {
        Text("未找到这部电影的可播放文件").font(.caption).foregroundStyle(.secondary)
      }
      if disc != nil {
        EmptyView()
      } else if current?.isReadingDetails == true {
        PlaybackFileLoading(message: "正在读取版本和轨道")
      } else if let file = current?.file, let visible = panel.selection {
        EpisodeFileSection(selection: Binding {
          if let current, file.matches(current.file), let selection = panel.selection { return selection }
          return visible
        } set: { panel.update($0, for: file) })
        .transition(.opacity)
      }
    }
    .disabled(inLibrary && (discOptions.isEmpty ? panel.isLoading : !panel.canChooseDisc))
    .animation(.default, value: panel.isLoading)
    .padding(.top, 24)
  }

  @ViewBuilder
  private func fileMessages(usesDisc: Bool) -> some View {
    if !panel.searching, let saved = panel.missingPreferred ?? panel.unverifiedPreferred, setPreferred != nil {
      Button(panel.unverifiedPreferred == nil
        ? "取消“\(saved.server)”上不可用的首选文件" : "取消“\(saved.server)”上未核实归属的首选文件") {
        pending = PreferenceChange(option: nil, previous: panel.preferred)
      }
      .applySheetStyles()
    }
    if let problem {
      Text(problem).font(.caption).foregroundStyle(.secondary)
    }
    if panel.searching {
      PlaybackFileLoading(message: options.isEmpty ? "正在查找播放文件" : "正在查找其他文件")
    } else if current == nil, !panel.verifying.isEmpty {
      PlaybackFileLoading(message: "正在核对播放文件")
    } else if let current, panel.verifying.contains(current.id.server), options.count > 1 || panel.preferred != nil {
      PlaybackFileLoading(message: "正在核对首选文件")
    } else if panel.readingOtherFiles && current?.isReadingDetails != true {
      PlaybackFileLoading(message: "正在读取其他文件的版本和轨道")
    } else if let message = panel.unreadMessage, !(usesDisc && panel.noFiles) {
      Text(message).font(.caption).foregroundStyle(.secondary)
    }
  }

  private var fileOptions: [PickerOption<PlaybackPanelItem>] {
    options.enumerated().map { index, original in
      let option = original.file.localWatchState?.localDisc?.discBookmark == nil ? original : original.serverOption
      return PickerOption(title: "文件 \(index + 1) · \(option.title)", value: .file(option.id), detail: option.detail)
    }
  }

  private func choose(_ item: PlaybackPanelItem) {
    let available = discs.discs(search)
    problem = panel.choose(item, available: available, discs: &discs) ? nil : "播放文件已变化，请在“文件”里重新选择"
  }

  @ViewBuilder
  private func discRow(_ disc: DiscPanelSelection.Current, options: [PickerOption<PlaybackPanelItem>]) -> some View {
    let option = options.first { $0.value == disc.item }
    if option == nil || options.count > 1 {
      let count = PlaybackPanelItem.countText(files: panel.options.count, discs: options.count - panel.options.count)
      PlaybackFileMenu(options: options, current: disc.item, value: option?.title ?? "选择蓝光原盘",
        detail: [option?.detail, count].compactMap { $0 }.joined(separator: " · "), choose: choose)
        .applySheetStyles()
    } else if let option {
      EpisodeFileRow(title: "文件", value: option.title, detail: option.detail, options: [], selection: .constant(option.value))
    }
  }

  private func fileRow(_ current: MovieFileOption, options items: [PickerOption<PlaybackPanelItem>]) -> some View {
    HStack(spacing: 20) {
      if items.count > 1 {
        PlaybackFileMenu(options: items, current: .file(current.id), value: current.file.id.server,
          detail: current.rowDetail(in: options, discs: items.count - options.count), choose: choose)
      } else {
        Text(current.file.isPreferred ? "首选文件" : current.title).font(.caption).foregroundStyle(.secondary)
        Spacer()
      }
      if setPreferred != nil, current.file.memoryOwner != nil {
        Button(current.file.isPreferred ? "取消首选" : "设为首选") {
          pending = PreferenceChange(option: current, previous: panel.preferred)
        }
        .disabled(!current.canChangePreference)
      }
    }
    .applySheetStyles()
  }
}

struct MovieDiscFolderSheet: View {
  let search: DiscSearch
  let onFound: (DiscInventory) -> Void
  @State private var path = ""
  @State private var checking: DiscPath?
  @State private var problem: String?
  @State private var directories: [DiscPath] = []
  @FocusState private var pathFocused: Bool

  var body: some View {
    SheetCompactPanel {
      VStack(alignment: .leading, spacing: 24) {
        Text("手动指定目录").font(.headline)
        Text("请输入 MoviePilot 本地媒体库中包含 BDMV 的电影目录。核对后回到播放选项，按“播放”观看。")
          .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        HStack(spacing: 16) {
          SheetInlineTextField(title: "MoviePilot 原盘目录", text: $path)
            .textInputAutocapitalization(.never).autocorrectionDisabled()
            .focused($pathFocused)
          if search.readsOwnDiscs {
            DiscDirectoryMenu(directories: directories) { root in
              path = root.value + "/"
              problem = nil
              pathFocused = true
            }
            .task {
              guard let roots = try? await search.coordinator.movieDiscDirectories(), !Task.isCancelled else { return }
              directories = roots
            }
          }
        }
        .disabled(checking != nil)
        if let problem { SheetMessageBlock(message: problem) }
        SheetActionButton(title: "核对并选择", loadingTitle: "正在核对目录…", isLoading: checking != nil) {
          problem = DiscSettings.pathProblem(path, field: "原盘目录")
          guard problem == nil else { return }
          checking = DiscPath.root(path, directory: true)
          if checking == nil { problem = "请填写包含 BDMV 的电影目录" }
        }
        SheetActionButton(title: "取消", loadingTitle: "", isLoading: false, closesSheet: true) {}
      }
    }
    .defaultFocus($pathFocused, true)
    .task(id: checking) {
      guard let checking else { return }
      do {
        let result = try await search.coordinator.checkMovieDisc(checking, for: search.media)
        try Task.checkCancellation()
        onFound(result)
      } catch {
        guard !Task.isCancelled else { return }
        self.checking = nil
        switch error as? DiscError {
        case .mapping: problem = "请填写 MoviePilot 本地媒体库内的电影目录"
        case .missing, .http(404): problem = "没有找到与这部电影相符的蓝光原盘，请核对目录"
        default: problem = DiscSearchButton.message(for: error, isEpisode: false)
        }
      }
    }
  }
}

extension MovieFileOption {
  private var duration: String? {
    guard let seconds = file.watchState.duration, seconds >= 60 else { return nil }
    return "\(Int(min(seconds / 60, 99999))) 分钟"
  }

  var title: String { [file.id.server, duration].compactMap { $0 }.joined(separator: " · ") }

  /// 首选和观看进度决定首屏「播放」用哪一份，和画质一起写出来。
  var detail: String? {
    let state = file.watchState
    let watched = state.resumes ? state.fraction.map { "已看 \(Int($0 * 100))%" } ?? "看过一部分"
      : state.completed ? "已看完" : nil
    let source = details.map { $0.sources[$0.defaultChoice.index] }
    let resolution = PlaybackVersionPolicy.Resolution(width: source?.videoWidth)
      ?? ((details?.sources.count ?? 0) <= 1 ? file.item.movieResolution : nil)
    let version = source.flatMap { PlaybackMediaInfo.versionDetail($0, isBrief: true) }
    return [file.isPreferred ? "首选" : nil, watched, resolution?.menuLabel, version]
      .compactMap { $0 }.joined(separator: " · ").nilIfBlank
  }

  func rowDetail(in options: [MovieFileOption], discs: Int = 0) -> String? {
    guard let index = options.firstIndex(where: { $0.id == id }) else { return nil }
    let count = PlaybackPanelItem.countText(files: options.count, discs: discs) ?? "文件 \(index + 1)（共 \(options.count) 份）"
    return [duration, count].compactMap { $0 }.joined(separator: " · ")
  }
}
