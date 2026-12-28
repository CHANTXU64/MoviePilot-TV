import SwiftUI

/// 电影详情页的「播放选项」：版式和单集面板相同，右栏底部可以改选文件、版本、音频和字幕（见 `EpisodeFileSection`）。
/// 没改的项显示起播时会自动选的那个；改了的只交给面板里的「播放」，直接关掉不生效。
struct MoviePlaybackSheet: View {
  /// 按下「播放」时面板上显示的那一份。
  struct Choice {
    let file: MovieFile
    /// 用户换过文件。没换过时，那份播不了可以照常找别的。
    let isFileChosen: Bool
    let pick: EpisodeFilePick?
  }

  let movie: MediaInfo
  /// 首屏「播放」现在会接着播。文件读出来之前按钮按它写。
  let resumes: Bool
  let loadFiles: () async -> MovieFileList?
  /// nil 表示取消首选。返回 false 表示没存上。
  let setPreferred: (ServerFileRef?) -> Bool
  /// 文件没读出来时为 nil，按首屏「播放」播。
  let onPlay: (Choice?) -> Void

  @FocusState private var focusesPlay: Bool
  @State private var options: [MovieFileOption] = []
  @State private var unreadServers: [String] = []
  @State private var isLoading = true
  @State private var retry = 0
  @State private var chosen: ServerFileRef?
  /// 每份文件各自的版本和轨道。切走后旧菜单晚到的选择也只改它自己那份。
  @State private var selections: [ServerFileRef: EpisodeFileSelection] = [:]
  @State private var pending: MovieFileOption?
  @State private var problem: String?

  private var current: MovieFileOption? {
    options.first { $0.id == chosen } ?? MovieFile.defaultIndex(in: options.map(\.file)).map { options[$0] }
  }

  /// 有文件或服务器没读到时写在文件下面，并给「重新读取」。
  private var unreadMessage: String? {
    guard !isLoading else { return nil }
    if current?.details == nil { return "未能读取文件信息，仍可直接播放" }
    guard !unreadServers.isEmpty else { return nil }
    return "没有读到\(unreadServers.map { "“\($0)”" }.joined(separator: "、"))上的文件"
  }

  var body: some View {
    ReadingSheet(
      title: movie.cleanedTitle ?? movie.title, blocks: Self.blocks(for: movie),
      focusesBodyByDefault: false, size: .expanded, minimumReadingHeight: 160
    ) {
      sidebar
    } footer: {
      fileControls
    }
    .task(id: retry) {
      isLoading = true
      let loaded = await loadFiles()
      guard !Task.isCancelled else { return }
      if let loaded {
        options = loaded.keepingUnread(from: options).options
        unreadServers = loaded.unreadServers
      }
      for option in options {
        guard let details = option.details else { continue }
        selections[option.id] = EpisodeFileSelection(details, preserving: selections[option.id])
      }
      isLoading = false
    }
    .alert(
      pending?.file.isPreferred == true ? "不再优先播放这个文件？" : "以后优先播放这个文件？",
      isPresented: Binding(get: { pending != nil }, set: { if !$0 { pending = nil } }), presenting: pending
    ) { option in
      Button(option.file.isPreferred ? "取消首选" : "设为首选") { togglePreferred(option.file) }
      Button(option.file.isPreferred ? "保留首选" : "取消", role: .cancel) {}
    } message: { option in
      let message = option.file.isPreferred
        ? "当前账号播放这部电影时，将不再优先选择这个文件。"
        : "以后用当前账号播放这部电影时，会优先选择这个文件。"
      Text("\(message)\n\n\([option.title, option.detail].compactMap { $0 }.joined(separator: "\n"))")
    }
    // 挂在整个面板上：只挂在左栏时，打开面板的默认焦点仍会落到右栏。
    .defaultFocus($focusesPlay, true)
  }

  private func togglePreferred(_ file: MovieFile) {
    let isPreferred = !file.isPreferred
    guard setPreferred(isPreferred ? file.id : nil) else {
      problem = "未能保存首选文件，请重试"
      return
    }
    problem = nil
    // 设好首选以后，面板仍停在这一份上。
    chosen = isPreferred ? nil : file.id
    for index in options.indices { options[index].file.isPreferred = isPreferred && options[index].id == file.id }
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
        SheetActionButton(
          title: current?.file.watchState.resumes ?? resumes ? "继续播放" : "播放", systemImage: AppSymbol.play,
          loadingTitle: "", isLoading: false, focus: $focusesPlay
        ) {
          onPlay(current.map {
            Choice(file: $0.file, isFileChosen: chosen != nil, pick: selections[$0.id]?.pick)
          })
        }
        // 重读期间按钮不能消失，否则焦点会跳走。
        if unreadMessage != nil || isLoading && retry > 0 {
          SheetActionButton(
            title: "重新读取", systemImage: AppSymbol.retry, loadingTitle: "读取中", isLoading: isLoading
          ) { retry += 1 }
        }
      }
    }
  }

  private var fileControls: some View {
    VStack(alignment: .leading, spacing: 16) {
      if let current, options.count > 1 || current.file.isPreferred { fileRow(current) }
      if let problem = problem ?? unreadMessage {
        Text(problem).font(.caption).foregroundStyle(.secondary)
      }
      if let id = current?.id, let visible = selections[id] {
        EpisodeFileSection(selection: Binding { selections[id] ?? visible } set: { selections[id] = $0 })
          .transition(.opacity)
      }
    }
    .animation(.default, value: isLoading)
    .padding(.top, 24)
  }

  private func fileRow(_ current: MovieFileOption) -> some View {
    HStack(spacing: 20) {
      if options.count > 1 {
        EpisodeFileRow(
          title: "文件", value: current.file.id.server, detail: current.rowDetail(in: options),
          options: options.enumerated().map { index, option in
            PickerOption(title: "文件 \(index + 1) · \(option.title)", value: option.id, detail: option.detail)
          },
          selection: Binding { current.id } set: { chosen = $0; problem = nil })
      } else {
        Text("首选文件").font(.caption).foregroundStyle(.secondary)
        Spacer()
      }
      Button(current.file.isPreferred ? "取消首选" : "设为首选") { pending = current }
    }
    .applySheetStyles()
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
    let version = details.flatMap { PlaybackMediaInfo.versionDetail($0.sources[$0.defaultChoice.index], isBrief: true) }
    return [file.isPreferred ? "首选" : nil, watched, version].compactMap { $0 }.joined(separator: " · ").nilIfBlank
  }

  func rowDetail(in options: [MovieFileOption]) -> String? {
    guard let index = options.firstIndex(where: { $0.id == id }) else { return nil }
    return [duration, "文件 \(index + 1)（共 \(options.count) 份）"].compactMap { $0 }.joined(separator: " · ")
  }
}
