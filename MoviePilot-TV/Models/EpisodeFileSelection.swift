import Foundation

/// 菜单中的一次选择只属于当时的服务器和单集。文件路径仅参与复核，不显示或写入偏好。
nonisolated struct EpisodeFileCandidate: Equatable, Sendable, Identifiable {
  let id: ServerFileRef
  let destination: PlaybackServer.Destination
  let series: Int
  let episode: Int
  let item: ServerMediaItem
  let coverage: Set<Int>
  private(set) var match: UncertainEpisodeMatch?
  let remembered: Bool
  /// 仅用于确认记忆变更，防止面板打开后同名服务器已更换。
  var presentedInstance: String?
  var listedSeriesID: String?
  var recoveryDates = EpisodeGroupRecovery.Dates()
  /// 合并文件的首集。中转详情给出的是首集编号，收藏后续集时按它复核。
  var firstCoveredID: Int?
  var ownerID: String? { item.seriesID ?? listedSeriesID }

  /// 只用于当前单集面板。文件、轨道和播放许可始终按媒体库的原始候选复核。
  enum Sidecar: Equatable, Sendable { case unavailable, canCheck, matched }
  var sidecar: Sidecar = .unavailable
  var confirmed: Bool { match == nil || remembered }
  /// 卡片快捷起播只影响面板提示和启动时复核。
  private(set) var usesCardPermission = false
  /// 只允许本人手选该文件。按实际文件续播和上报，不建立首选或连播关系。
  var isManualOnly: Bool { match?.requiresManualConfirmation == true }

  func forPanel(isDefault: Bool) -> Self {
    var file = self
    file.usesCardPermission = isDefault && !confirmed && match?.acceptsCardPlayback == true
    return file
  }
  /// 预览详情可能比季清单多出日期反证。面板要先展示风险，用户才能决定是否仍播这份文件。
  func reviewing(_ detail: ServerMediaItem) -> Self {
    guard !confirmed, !isManualOnly, var match else { return self }
    if let expected = match.requiredCardDate, detail.tmdbEpisodeID == nil {
      let date = AirDateCheck.compare(server: detail.premiereDate, moviePilot: expected)
      guard date != .matches else { return self }
      // 原生按号匹配只撤销快捷起播，用户仍能像原来一样确认播放、续播和连播。
      match.airDate = date
      match.nativeAirDate = nil
    } else {
      guard match.recovery != nil, let conflict = recoveryDates.conflict(with: detail) else { return self }
      match.airDate = conflict
      match.recovery = conflict == .unknown ? .ambiguous : .conflict
    }
    var copy = self
    copy.match = match
    if copy.sidecar == .matched { copy.sidecar = .canCheck }
    copy.usesCardPermission = false
    return copy
  }

  var canRemember: Bool {
    !isManualOnly && item.seriesID != nil && item.seasonNumber != nil && item.episodeNumber != nil
  }

  var durationLabel: String? {
    guard let seconds = item.runtimeSeconds, seconds.isFinite, seconds >= 60 else { return nil }
    return "\(Int(min(seconds / 60, 99999))) 分钟"
  }

  var sourceLabel: String {
    [id.server, durationLabel].compactMap { $0 }.joined(separator: " · ")
  }

  func fileDetail(position: Int, count: Int) -> String {
    [durationLabel, "文件 \(position)（共 \(count) 份）"].compactMap { $0 }.joined(separator: " · ")
  }

  private var safeTitle: String? {
    guard let title = item.name?.nilIfBlank, !title.contains("/"), !title.contains("\\") else { return nil }
    return title
  }

  private var episodeLabel: String? {
    var parts: [String] = []
    if let season = item.seasonNumber, let number = item.episodeNumber {
      let end = item.episodeNumberEnd.flatMap { $0 > number ? "–\($0)" : nil } ?? ""
      parts.append("第 \(season) 季第 \(number)\(end) 集")
    }
    if let safeTitle { parts.append(safeTitle) }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }

  var label: String {
    [sourceLabel, episodeLabel].compactMap { $0 }.joined(separator: " · ")
  }

  func menuDetail(episodeNumbers: [Int: Int]) -> String? {
    var parts: [String] = []
    if remembered {
      parts.append("本集首选")
    } else if sidecar == .matched {
      parts.append("NFO 单集编号一致")
    } else if let match {
      if match.identityConflict { parts.append("编号属于另一部剧") }
      else if match.pathConflict { parts.append("另一集也指向此文件") }
      else if match.possibleCombined { parts.append("可能包含本集") }
      else if match.numberingConflict { parts.append("整理记录有歧义") }
      else if case .differs = match.airDate { parts.append("播出日期不符") }
      else if !usesCardPermission { parts.append("可能不是这一集") }
    }
    if let combined = EpisodePlaybackLookup.combinedLabel(for: coverage, numbers: episodeNumbers) {
      parts.append(combined)
      if let safeTitle { parts.append(safeTitle) }
    } else if let episodeLabel {
      parts.append(episodeLabel)
    }
    return parts.isEmpty ? nil : parts.joined(separator: " · ")
  }

  func stillMatches(_ other: Self) -> Bool {
    remembered == other.remembered && matchesFile(other)
  }

  /// 版本和轨道草稿只绑定实际文件。重新加载会用最新轨道表核对选择，不沿用旧的播放许可。
  func sharesTrackDraft(with other: Self) -> Bool {
    guard presentedInstance == other.presentedInstance, coverage == other.coverage else { return false }
    if isManualOnly != other.isManualOnly {
      guard match?.recovery != nil || other.match?.recovery != nil else { return false }
      return isManualOnly ? matchesFile(other) : other.matchesFile(self)
    }
    if match == nil, other.match != nil { return other.matchesFile(self) }
    if match != nil, other.match == nil { return matchesFile(other) }
    return matchesFile(other) && other.matchesFile(self)
  }

  func matchesFile(_ other: Self) -> Bool {
    if let presentedInstance, let updated = other.presentedInstance, updated != presentedInstance { return false }
    // 面板选中首集后，中转映射可以补全同一份文件的范围。已有范围变化仍须重选。
    let learnedRange = item.isEpisodeSummary && other.item.isEpisodeSummary
      && item.episodeNumberEnd == nil && other.item.episodeNumberEnd != nil && coverage.isEmpty
      && (other.coverage.isEmpty || other.firstCoveredID == episode)
    guard id == other.id, destination == other.destination, series == other.series, episode == other.episode,
      ownerID == other.ownerID, item.episodeSeasonID == other.item.episodeSeasonID,
      item.seasonNumber == other.item.seasonNumber, item.episodeNumber == other.item.episodeNumber,
      learnedRange || item.episodeNumberEnd == other.item.episodeNumberEnd, item.path == other.item.path,
      item.externalIDs.allSatisfy({ other.item.externalIDs[$0.key] == $0.value })
    else { return false }
    // 按号候选可被详情、整理记录或后台补查核实。首选本身不能替代核实，也不能反向丢失依据。
    if match?.possibleCombined == true, other.confirmed, other.coverage.contains(episode) { return true }
    if match?.recovery != nil, !other.isManualOnly, coverage == other.coverage {
      if other.item.tmdbEpisodeID == episode { return true }
      if match?.recovery == .ambiguous, other.match?.recovery != nil { return true }
    }
    guard learnedRange || coverage == other.coverage, isManualOnly == other.isManualOnly,
      (match?.pathConflict == true) == (other.match?.pathConflict == true),
      (match?.possibleCombined == true) == (other.match?.possibleCombined == true),
      !usesCardPermission || other.confirmed || other.match?.acceptsCardPlayback == true else { return false }
    return match != nil || other.match == nil
  }
}

/// 编号冲突只以带有警告的同号候选展示。被排除的整剧副本不可恢复。
extension ServerEpisodeIndex {
  func candidates(
    for id: Int, series: Int, on server: PlaybackServer, presentedInstance: String? = nil
  ) -> [EpisodeFileCandidate] {
    var files: [EpisodeFileCandidate] = []
    var seen = Set<String>()
    func append(_ item: ServerMediaItem, match: UncertainEpisodeMatch?) {
      guard item.kind == .episode, item.hasFile, !conflictingFileIDs.contains(item.id) || match?.identityConflict == true,
        seen.insert(item.id).inserted else { return }
      files.append(EpisodeFileCandidate(
        id: ServerFileRef(server: server.name, itemID: item.id), destination: server.destination, series: series,
        episode: id, item: item, coverage: coverageByFile[item.id] ?? [], match: match,
        remembered: rememberedOrder[id] != nil && confirmedEpisodes(tmdbEpisodeID: id).first?.id == item.id,
        presentedInstance: presentedInstance, listedSeriesID: item.seriesID == nil ? listedSeriesIDs[item.id] : nil,
        recoveryDates: recoveryEvidence[item.id]?.dates ?? .init(), firstCoveredID: coverage(of: item).firstID))
    }
    for item in confirmedEpisodes(tmdbEpisodeID: id) {
      append(item, match: item.tmdbEpisodeID == id ? nil : numberMatches[item.id]?[id])
    }
    for file in additionalCandidates[id].map(orderedCandidates) ?? uncertainEpisodes(tmdbEpisodeID: id) { append(file.item, match: file.match) }
    return files
  }
}

/// 单集面板要显示的文件：按「播放」会先播的那一份，它的各个版本，以及现在的设置和记忆。
nonisolated struct EpisodeFileDetails: Equatable, Sendable {
  let file: ServerFileRef
  let sources: [ServerMediaSource]
  /// 不改选时会播的版本。
  let defaultChoice: PlaybackVersionPolicy.Choice
  var defaultSourceID: String { sources[defaultChoice.index].id }
  let settings: TrackSettings
  let memory: TrackMemory
  var originalLanguage: String?
  var supportsFileMemory = true
  var candidate: EpisodeFileCandidate? = nil
}

/// 单集面板里的视频、音频、字幕选择。没改选的项显示起播时会自动选中的那条，也不交给起播。
nonisolated struct EpisodeFileSelection: Equatable, Sendable {
  enum Subtitle: Hashable, Sendable {
    case off
    case track(ServerTrack.ID)
    /// 「仅强制」设置下打开完整的图片字幕，只显示其中的强制部分。只会是自动选中的，不能手动选到。
    case forcedCues(ServerTrack.ID)
  }

  let details: EpisodeFileDetails
  private(set) var choice: PlaybackVersionPolicy.Choice
  var sourceID: String { details.sources[choice.index].id }
  var canPickTracks: Bool { PlaybackVersionPolicy.UniqueIDs(details.sources)[sourceID] == choice.index }
  private var isVersionChosen = false
  private var requested = RequestedTracks()

  init(_ details: EpisodeFileDetails) {
    self.details = details
    choice = details.defaultChoice
  }

  init(_ details: EpisodeFileDetails, preserving draft: Self?) {
    self.init(details)
    guard let draft, draft.details.file == details.file, draft.details.sources == details.sources,
      draft.isVersionChosen || sourceID == draft.sourceID else { return }
    if draft.isVersionChosen {
      choice = draft.choice
      isVersionChosen = true
    }
    requested = draft.requested
  }

  /// 交给起播的选择，什么都没改时为 nil。
  var pick: EpisodeFilePick? {
    guard canPickTracks, isVersionChosen || requested != RequestedTracks() else { return nil }
    return EpisodeFilePick(
      file: details.file, sourceID: sourceID, isVersionChosen: isVersionChosen, tracks: requested, candidate: details.candidate)
  }

  var source: ServerMediaSource? { details.sources[choice.index] }

  var discTitlePick: EpisodeFilePick? {
    guard source?.isBluRayFolder == true, choice.role != .extra, canPickTracks,
      details.candidate?.isManualOnly != true else { return nil }
    return EpisodeFilePick(file: details.file, sourceID: sourceID, isVersionChosen: true,
      candidate: details.candidate, manualDiscTitle: true)
  }

  func versionSource(_ id: String) -> ServerMediaSource? {
    if id == details.defaultSourceID { return details.sources[details.defaultChoice.index] }
    return PlaybackVersionPolicy.UniqueIDs(details.sources)[id].map { details.sources[$0] }
  }
  var audioTracks: [ServerTrack] { source?.tracks.filter { $0.kind == .audio } ?? [] }
  /// 播放器固定把外挂字幕排在内嵌的后面。同样合适的几条按顺序取第一条，顺序不同会显示成另一条。
  var subtitleTracks: [ServerTrack] {
    let tracks = source?.tracks.filter { $0.kind == .subtitle } ?? []
    return tracks.filter { !$0.isExternal } + tracks.filter(\.isExternal)
  }

  var audio: ServerTrack? {
    if let picked = requested.audio { return picked }
    let tracks = audioTracks
    let id = automaticPolicy.audioDecision(
      tracks: Self.playerTracks(tracks), map: PlaybackTrackIndexMap(expecting: tracks), selected: nil)
    return id.map { tracks[$0] }
  }

  var subtitle: Subtitle {
    switch requested.subtitle {
    case .off: .off
    case .track(let track): .track(track.id)
    case nil: automaticSubtitle
    }
  }

  var automaticSubtitle: Subtitle {
    let tracks = subtitleTracks
    let decision = automaticPolicy.subtitleDecision(
      tracks: Self.playerTracks(tracks), map: PlaybackTrackIndexMap(expecting: tracks))
    guard let position = decision.id else { return .off }
    return decision.filterImages ? .forcedCues(tracks[position].id) : .track(tracks[position].id)
  }

  /// 各版本的轨道互不相同，换版本后按新版本重新自动选。
  mutating func selectVersion(_ id: String) {
    guard id != sourceID else { return }
    if id == details.defaultSourceID, PlaybackVersionPolicy.UniqueIDs(details.sources)[id] == nil {
      choice = details.defaultChoice
      isVersionChosen = false
    } else {
      guard let index = PlaybackVersionPolicy.UniqueIDs(details.sources)[id],
        let selected = PlaybackVersionPolicy.playable(details.sources).first(where: { $0.index == index })
      else { return }
      choice = .init(index: index, role: selected.role, reason: .manual)
      isVersionChosen = true
    }
    requested = RequestedTracks()
  }

  mutating func selectAudio(_ id: ServerTrack.ID) {
    guard let track = audioTracks.first(where: { $0.id == id }) else { return }
    requested.audio = track
  }

  mutating func selectSubtitle(_ choice: Subtitle) {
    switch choice {
    case .off: requested.subtitle = .off
    case .forcedCues: requested.subtitle = nil
    case .track(let id):
      guard let track = subtitleTracks.first(where: { $0.id == id }) else { return }
      requested.subtitle = .track(track)
    }
  }

  /// 和起播用同一套规则。花絮版本不读记忆，与播放时一致。
  private var automaticPolicy: TrackSelectionPolicy {
    let isExtra = choice.role == .extra
    return TrackSelectionPolicy(
      source: source, settings: details.settings, memory: isExtra ? TrackMemory() : details.memory,
      originalLanguage: details.originalLanguage)
  }

  private static func playerTracks(_ tracks: [ServerTrack]) -> [PlayerTrack] {
    tracks.enumerated().map { PlayerTrack($0.element, id: $0.offset) }
  }
}
