import SwiftUI

/// 播放面板「文件」列表里的蓝光原盘。
struct PanelDiscs: Equatable {
  let inventory: DiscInventory
  /// 这部片或这一集能用的盘。
  let entries: [DiscInventory.Entry]
  /// 集号和详情页不同，只能从媒体库里的那一集打开。
  var needsServerItem = false

  var labels: [DiscLabel] { DiscLabel.list(entries) }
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

  func find() async throws -> PanelDiscs {
    if episode != nil, let serverTarget { return try await coordinator.searchDiscs(from: serverTarget, media: media) }
    let found = try await coordinator.searchDiscs(for: media, season: episode?.seasonNumber, group: group)
    let entries = found.candidates(for: episode)
    guard !entries.isEmpty else { throw found.partial ? DiscError.incompleteSearch : DiscError.missing }
    return PanelDiscs(inventory: found, entries: entries)
  }

  fileprivate func play(_ inventory: DiscInventory, needsServerItem: Bool, queued: QueuedEpisode?) {
    if let serverTarget, episode == nil || needsServerItem || !readsOwnDiscs {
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
}

extension PanelDiscs {
  var options: [PickerOption<PlaybackPanelItem>] {
    zip(entries, labels).map { PickerOption(title: $1.fileTitle, value: .disc($0.root), detail: $1.detail) }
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
  private enum Pick: Equatable { case automatic, file, disc(DiscPath) }

  private(set) var found: PanelDiscs?
  private var pick = Pick.automatic
  fileprivate var isSearching = false
  fileprivate var message: String?

  func discs(_ search: DiscSearch?) -> PanelDiscs? {
    guard let search else { return nil }
    return found ?? search.known
  }

  /// nil 表示当前选的是媒体库里的文件。
  @MainActor func current(in search: DiscSearch?, hasFile: Bool) -> Current? {
    guard let search, let discs = discs(search) else { return nil }
    switch pick {
    case .file: return nil
    case .disc(let root):
      if let entry = discs.entries.first(where: { $0.root == root }) { return .disc(entry) }
    case .automatic: break
    }
    guard !hasFile else { return nil }
    return search.coordinator.defaultDisc(in: discs, episode: search.episode).map(Current.disc) ?? .undecided
  }

  /// 没有点选时把几张盘都交给起播，分不清再请用户选。
  @MainActor func playback(in search: DiscSearch?, hasFile: Bool) -> DiscPlayback? {
    guard let search, let discs = discs(search), let current = current(in: search, hasFile: hasFile) else { return nil }
    var inventory = discs.inventory
    if case .disc(let entry) = current { inventory = inventory.choosing(entry) }
    inventory.asksAgain = found != nil
    return DiscPlayback(search: search, inventory: inventory, needsServerItem: discs.needsServerItem)
  }

  mutating func choose(_ root: DiscPath) { pick = .disc(root) }
  mutating func chooseFile() { pick = .file }

  mutating func finish(_ discs: PanelDiscs?) {
    found = discs
    if case .disc(let root) = pick, discs?.entries.contains(where: { $0.root == root }) != true { pick = .automatic }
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
  let hasFile: Bool
  var isDisabled = false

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
    do {
      let discs = try await search.find()
      try Task.checkCancellation()
      selection.finish(discs)
      selection.message = Self.summary(discs, isSelected: selection.current(in: search, hasFile: hasFile)?.item != nil)
    } catch {
      guard !Task.isCancelled else { return }
      if error as? DiscError == .missing { selection.finish(nil) }
      selection.message = Self.message(for: error, isEpisode: search.episode != nil)
    }
  }

  static func summary(_ discs: PanelDiscs, isSelected: Bool) -> String {
    let count = "找到 \(discs.entries.count) 张蓝光原盘"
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
