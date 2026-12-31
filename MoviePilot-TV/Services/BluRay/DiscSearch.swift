import SwiftUI

/// 单集找盘只依赖当前编排、媒体库副本和指定的视频版本。音轨、字幕和其他集不参与匹配。
struct DiscEpisodeFile: Equatable {
  let series: Int
  let group: String?
  let episode: Int?
  let season: Int
  let number: Int?
  let file: ServerFileRef?
  let destination: PlaybackServer.Destination?
  let library: MediaServerItemRef?
  let sourceID: String?

  init(_ queued: QueuedEpisode) {
    series = queued.context.tmdbID
    group = queued.context.episodeGroup
    episode = queued.episode.tmdbEpisodeID
    season = queued.episode.seasonNumber
    number = queued.episode.episodeNumber
    let candidate = queued.intent.candidate
    file = candidate?.id ?? queued.preferredFile
    destination = candidate?.destination ?? queued.availableDestination
    library = candidate == nil ? queued.context.libraryItem : nil
    sourceID = queued.pick?.isVersionChosen == true ? queued.pick?.sourceID : nil
  }
}

/// 播放面板「文件」列表里的蓝光原盘。
struct PanelDiscs: Equatable {
  let inventory: DiscInventory
  /// 这部片或这一集能用的盘。
  let entries: [DiscInventory.Entry]
  /// 跨编排或直接路径只能沿用查找时的文件和版本。
  var requiredTarget: DiscEpisodeFile?
  var directRoots = Set<DiscPath>()
  var needsServerItem: Bool { requiredTarget != nil }
  var unchecked: Set<DiscPath> { inventory.uncheckedRoots?.intersection(entries.map(\.root)) ?? [] }

  /// 查找没读完时，保留同一作品上次可选的盘。跨编排的结果只适用于当次服务器文件。
  func retaining(_ previous: Self?) -> Self {
    guard inventory.partial, let previous, requiredTarget == previous.requiredTarget,
      inventory.work == previous.inventory.work else { return self }
    let old = inventory.uncheckedEntries(from: previous.entries)
    guard !old.isEmpty else { return self }
    let merged = DiscInventory(work: inventory.work, entries: inventory.entries + old, partial: true,
      uncheckedRoots: Set(old.map(\.root)))
    return Self(inventory: merged, entries: entries + old, requiredTarget: requiredTarget, directRoots: directRoots)
  }
}

/// 两个播放面板共用的查找和播放。查找只把盘列进「文件」，按「播放」才打开。
struct DiscSearch {
  let coordinator: PlaybackCoordinator
  let media: MediaInfo
  let episode: MoviePilotEpisode?
  let group: String?
  /// 整理记录或上次查找已经知道的盘。
  let known: PanelDiscs?
  /// 没上映、没播出时不提供查找，已经知道的盘照常列出。
  let canSearch: Bool
  /// 本人媒体库里的条目。借用管理员登录时只能从它查找和播放。
  let serverTarget: PlaybackTarget?
  var episodeFile: DiscEpisodeFile? {
    guard case .episode(let queued, _) = serverTarget else { return nil }
    return DiscEpisodeFile(queued)
  }
  private let readsOwnDiscs: Bool

  init?(_ api: APIService, media: MediaInfo, episode: MoviePilotEpisode? = nil, group: String? = nil,
    known: DiscInventory?, serverTarget: PlaybackTarget?) {
    coordinator = api.sessionScope.playbackCoordinator
    readsOwnDiscs = api.canReadLocalDisc
    guard readsOwnDiscs || serverTarget != nil else { return nil }
    let entries = known?.candidates(for: episode) ?? []
    self.known = known.flatMap { entries.isEmpty ? nil : PanelDiscs(inventory: $0, entries: entries) }
    let release = episode == nil ? media.release_date : episode?.airDate
    canSearch = coordinator.offersDiscSearch && EpisodeEntry.notAiredDate(release) == nil
      && (episode != nil && serverTarget != nil || DiscWork(media, season: episode?.seasonNumber, group: group) != nil)
    guard canSearch || self.known != nil else { return nil }
    self.media = media
    self.episode = episode
    self.group = group
    self.serverTarget = serverTarget
  }

  func find(retaining previous: PanelDiscs? = nil) async throws -> PanelDiscs {
    let previous = previous ?? known
    let result: PanelDiscs
    do {
      if episode != nil, let serverTarget {
        result = try await coordinator.searchDiscs(from: serverTarget, media: media)
      } else {
        let found = try await coordinator.searchDiscs(for: media, season: episode?.seasonNumber, group: group,
          movieTarget: serverTarget)
        let entries = found.candidates(for: episode)
        guard !entries.isEmpty else { throw found.partial ? DiscError.incompleteSearch : DiscError.missing }
        result = PanelDiscs(inventory: found, entries: entries)
      }
    } catch DiscError.incompleteSearch {
      guard let previous, !previous.needsServerItem else { throw DiscError.incompleteSearch }
      result = PanelDiscs(inventory: .init(work: previous.inventory.work, entries: [], partial: true), entries: [])
    }
    return result.retaining(previous)
  }

  fileprivate func play(_ inventory: DiscInventory, needsServerItem: Bool, queued: QueuedEpisode?) {
    if let serverTarget, needsServerItem || !readsOwnDiscs {
      coordinator.findDisc(for: serverTarget, media: media, inventory: inventory)
    } else if let target = inventory.target(queued) {
      coordinator.play(target, media: media)
    }
  }
}

/// 面板里按「播放」时选定的盘。关掉面板后才打开。
struct DiscPlayback {
  let search: DiscSearch
  let inventory: DiscInventory
  let needsServerItem: Bool

  func start(_ queued: QueuedEpisode? = nil) {
    search.play(inventory, needsServerItem: needsServerItem, queued: queued)
  }
}

/// 「文件」列表里的一项。
enum PlaybackPanelItem: Hashable {
  case file(ServerFileRef)
  case disc(DiscPath)

  static func countText(files: Int, discs: Int) -> String? {
    guard discs > 0 else { return nil }
    return files > 0 ? "\(files) 个文件 · \(discs) 张原盘" : "\(discs) 张原盘"
  }
}

/// 已选文件和原盘都用系统单选菜单。没有默认项时保留选择提示，不替用户勾选第一项。
struct PlaybackFileMenu: View {
  let options: [PickerOption<PlaybackPanelItem>]
  let current: PlaybackPanelItem?
  let value: String
  let detail: String?
  let choose: (PlaybackPanelItem) -> Void

  var body: some View {
    if let current {
      EpisodeFileRow(title: "文件", value: value, detail: detail, options: options,
        selection: Binding(get: { current }, set: { choose($0) }))
        .menuOrder(.fixed)
    } else {
      Menu {
        ForEach(options) { option in
          Button { choose(option.value) } label: { option.menuLabel(truncatesTitle: false) }
        }
      } label: {
        EpisodeFileRowLabel(title: "文件", value: value, detail: detail, isMenu: true)
          .accessibilityElement(children: .combine)
      }
      .menuStyle(.button)
      .menuOrder(.fixed)
    }
  }
}

extension PanelDiscs {
  var options: [PickerOption<PlaybackPanelItem>] { Self.options(for: entries, unchecked: unchecked, direct: directRoots) }

  static func options(for entries: [DiscInventory.Entry], unchecked: Set<DiscPath> = [],
    direct: Set<DiscPath> = []) -> [PickerOption<PlaybackPanelItem>] {
    let labels = DiscLabel.list(entries, note: { root in
      if direct.contains(root) { return "通过 MoviePilot 读取媒体库原盘" }
      return unchecked.contains(root) ? "上次找到，本次未核实" : nil
    })
    return zip(entries, labels).map { PickerOption(title: $1.fileTitle, value: .disc($0.root), detail: $1.detail) }
  }
}

/// 面板里对原盘的选择。有媒体库文件时默认还用文件，没有时才默认选盘。
struct DiscPanelSelection {
  enum Current: Equatable {
    case disc(DiscInventory.Entry)
    /// 有盘，但还不能确定是哪张。直接按「播放」会再请用户选。
    case undecided

    var item: PlaybackPanelItem? {
      if case .disc(let entry) = self { return .disc(entry.root) }
      return nil
    }
  }
  private enum Pick: Equatable { case automatic, file, disc(DiscPath), suggested(DiscPath) }

  private(set) var found: PanelDiscs?
  private var pick = Pick.automatic
  var manualTitle = false
  private(set) var allowsFolderEntry = false
  fileprivate var isSearching = false
  fileprivate var message: String?

  func discs(_ search: DiscSearch?) -> PanelDiscs? {
    guard let search else { return nil }
    if let target = found?.requiredTarget, target != search.episodeFile { return search.known }
    return found ?? search.known
  }

  mutating func changeEpisodeFile() {
    isSearching = false
    message = nil
    manualTitle = false
    if found?.needsServerItem == true { finish(nil) }
  }

  /// nil 表示当前选的是媒体库里的文件。
  @MainActor func current(in search: DiscSearch?, hasFile: Bool) -> Current? {
    guard let search, let discs = discs(search) else { return nil }
    switch pick {
    case .file: return nil
    case .disc(let root), .suggested(let root):
      if let entry = discs.entries.first(where: { $0.root == root }) { return .disc(entry) }
    case .automatic: break
    }
    guard !hasFile else { return nil }
    return search.coordinator.defaultDisc(in: discs, episode: search.episode).map(Current.disc) ?? .undecided
  }

  /// 没有点选时把几张盘都交给起播，分不清再请用户选。
  @MainActor func playback(in search: DiscSearch?, hasFile: Bool, movieFilesUnavailable: Bool = false) -> DiscPlayback? {
    guard let search, let discs = discs(search), let current = current(in: search, hasFile: hasFile) else { return nil }
    var inventory = discs.inventory
    if case .disc(let entry) = current {
      inventory = inventory.selecting(entry, explicitly: pick == .disc(entry.root))
    }
    inventory.asksAgain = search.episode != nil && manualTitle
    // 电影默认保留关联进度。文件列表尚未返回或读取失败时，本人可读的盘无需再等服务器。
    return DiscPlayback(search: search, inventory: inventory,
      needsServerItem: discs.needsServerItem || (search.episode == nil && !movieFilesUnavailable))
  }

  mutating func choose(_ root: DiscPath) {
    pick = .disc(root)
    message = nil
  }
  mutating func chooseFile() {
    pick = .file
    manualTitle = false
    message = nil
  }

  mutating func finish(_ discs: PanelDiscs?) {
    found = discs
    if case .suggested = pick { pick = .automatic }
    if case .disc(let root) = pick, discs?.entries.contains(where: { $0.root == root }) != true { pick = .automatic }
  }

  mutating func searchFailed(_ error: Error, isEpisode: Bool) {
    let reason = error as? DiscError
    if reason == .missing { finish(nil) }
    switch reason {
    case .missing, .incompleteSearch, .interrupted, .http(404), .http(500...599):
      allowsFolderEntry = !isEpisode
    default:
      allowsFolderEntry = !isEpisode && MoviePilotDiscLocator.temporaryCheckFailure(error)
    }
    message = DiscSearchButton.message(for: error, isEpisode: isEpisode)
  }

  func canEnterFolder(in search: DiscSearch) -> Bool {
    search.episode == nil && search.canSearch && allowsFolderEntry && !isSearching
  }

  mutating func includeFolder(_ result: DiscInventory, in search: DiscSearch) {
    guard result.work == DiscWork(search.media), search.episode == nil else { return }
    let inventory = result.addingMovieFolder(to: discs(search)?.inventory)
    finish(PanelDiscs(inventory: inventory, entries: inventory.entries))
  }

  /// 没有可播文件时查到唯一已核实的盘，保留这次结果，晚到的文件不能改变「播放」的目标。
  @MainActor mutating func finish(_ result: PanelDiscs, in search: DiscSearch, hasFile: Bool) -> Bool {
    finish(result)
    allowsFolderEntry = search.episode == nil && result.inventory.partial
    let selected = current(in: search, hasFile: hasFile)?.item
    message = DiscSearchButton.summary(result, isSelected: selected != nil)
    guard !hasFile, result.entries.count == 1, result.unchecked.isEmpty, case .disc(let root) = selected else { return false }
    if pick == .automatic { pick = .suggested(root) }
    return true
  }
}

/// 查找的进展和结果。放在按钮组最上面，只占左栏的空白，出现和消失时按钮不移动。
struct DiscSearchNotice: View {
  let selection: DiscPanelSelection

  var body: some View {
    if let text = selection.isSearching ? "再按一次停止查找。" : selection.message {
      Text(text)
        .font(.caption)
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
  }
}

/// 「查找蓝光原盘」按钮，进展和结果由 `DiscSearchNotice` 显示。查找留在面板里进行，关掉面板就停止。
struct DiscSearchButton: View {
  let search: DiscSearch
  @Binding var selection: DiscPanelSelection
  /// 找到盘以后，媒体库里没有能播的文件，默认会选中它。
  let hasFile: () -> Bool
  var isDisabled = false
  let focusPlay: () -> Void

  var body: some View {
    Button {
      selection.isSearching.toggle()
      selection.message = nil
    } label: {
      HStack(spacing: 8) {
        LoadingIcon(systemImage: AppSymbol.bluRayDisc, isLoading: selection.isSearching)
        Text(selection.isSearching ? "正在查找…" : selection.discs(search) == nil ? "查找蓝光原盘" : "重新查找蓝光原盘")
          .lineLimit(1)
          .minimumScaleFactor(0.8)
      }
      .frame(maxWidth: .infinity)
    }
    .disabled(isDisabled)
    .task(id: selection.isSearching) {
      guard selection.isSearching else { return }
      await find()
      if !Task.isCancelled { selection.isSearching = false }
    }
    .onChange(of: selection.message) { _, text in
      if let text { UIAccessibility.post(notification: .announcement, argument: text) }
    }
  }

  private func find() async {
    let hadSource = hasFile() || selection.current(in: search, hasFile: false) != nil
    do {
      let discs = try await search.find(retaining: selection.discs(search))
      try Task.checkCancellation()
      if selection.finish(discs, in: search, hasFile: hasFile()), !hadSource { focusPlay() }
    } catch {
      guard !Task.isCancelled else { return }
      selection.searchFailed(error, isEpisode: search.episode != nil)
    }
  }

  static func summary(_ discs: PanelDiscs, isSelected: Bool) -> String {
    let matches = discs.entries.count - discs.unchecked.count
    guard matches > 0 else { return "有些目录没读到，仍显示上次找到的原盘。" }
    let count = "找到 \(matches) 张蓝光原盘"
    let next = isSelected && discs.entries.count == 1 ? "\(count)，按“播放”观看。" : "\(count)，可在“文件”里选择。"
    return discs.inventory.partial ? next + "有些目录没读到，可能还有别的盘。" : next
  }

  static func message(for error: Error, isEpisode: Bool) -> String {
    switch error as? DiscError {
    case .missing: isEpisode ? "没有找到这一集的蓝光原盘。" : "没有找到这部片的蓝光原盘。"
    case .incompleteSearch: "有些目录没读到，暂时没有找到蓝光原盘，请稍后再试。"
    case let reason?: reason.localizedDescription
    case nil: error is PlaybackError ? PlaybackError.message(for: error) : "查找失败，请检查网络后重试。"
    }
  }
}
