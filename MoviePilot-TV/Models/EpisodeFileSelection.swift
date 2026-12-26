import Foundation

/// 菜单中的一次选择只属于当时的服务器和单集。文件路径仅参与复核，不显示或写入偏好。
nonisolated struct EpisodeFileCandidate: Equatable, Sendable, Identifiable {
  let id: ServerFileRef
  let destination: PlaybackServer.Destination
  let series: Int
  let episode: Int
  let item: ServerMediaItem
  let coverage: Set<Int>
  let match: UncertainEpisodeMatch?
  let remembered: Bool
  /// 仅用于确认记忆变更，防止面板打开后同名服务器已更换。
  var presentedInstance: String?

  var confirmed: Bool { match == nil || remembered }
  /// 卡片本来可播的默认文件，打开详情或只改轨道不改变用途。手选其他未核实文件始终只播一次。
  private(set) var usesCardPermission = false
  var isTemporary: Bool { !confirmed && !usesCardPermission }

  func forPanel(isDefault: Bool) -> Self {
    var file = self
    file.usesCardPermission = isDefault && !confirmed && match?.acceptsCardPlayback == true
    return file
  }
  var canRemember: Bool {
    (match?.hasNoContraryEvidence ?? true) && item.seriesID != nil && item.seasonNumber != nil && item.episodeNumber != nil
  }

  var label: String {
    var parts = [id.server]
    if let season = item.seasonNumber, let number = item.episodeNumber {
      let end = item.episodeNumberEnd.flatMap { $0 > number ? "–\($0)" : nil } ?? ""
      parts.append("第 \(season) 季第 \(number)\(end) 集")
    }
    if let title = item.name?.nilIfBlank, !title.contains("/"), !title.contains("\\") {
      parts.append(title)
    }
    if let seconds = item.runtimeSeconds, seconds.isFinite, seconds >= 60 {
      parts.append("\(Int(min(seconds / 60, 99999))) 分钟")
    }
    return parts.joined(separator: " · ")
  }

  var evidence: String {
    if remembered { return "已记住" }
    if let match {
      if match.numberingConflict { return "编号有冲突" }
      if case .differs = match.airDate { return "播出日期不符" }
      return "按季集号匹配"
    }
    if coverage.count > 1 { return "合并文件" }
    return item.tmdbEpisodeID == episode ? "单集编号一致" : "已核实"
  }

  func stillMatches(_ other: Self) -> Bool {
    if let presentedInstance, let updated = other.presentedInstance, updated != presentedInstance { return false }
    guard id == other.id, destination == other.destination, series == other.series, episode == other.episode,
      item.seriesID == other.item.seriesID, item.episodeSeasonID == other.item.episodeSeasonID,
      item.seasonNumber == other.item.seasonNumber, item.episodeNumber == other.item.episodeNumber,
      item.episodeNumberEnd == other.item.episodeNumberEnd, item.path == other.item.path,
      coverage == other.coverage, item.externalIDs.allSatisfy({ other.item.externalIDs[$0.key] == $0.value }),
      item.premiereDate == nil || item.premiereDate == other.item.premiereDate
    else { return false }
    // MP 可能只在单集详情中带回 TMDB ID。允许同一文件从按号匹配升级为已核实，
    // 不让新增的记忆或消失的依据改变原选择的用途。
    guard remembered == other.remembered,
      !usesCardPermission || other.confirmed || other.match?.acceptsCardPlayback == true else { return false }
    if item.tmdbEpisodeID == nil, other.item.tmdbEpisodeID == episode, other.confirmed { return true }
    return confirmed == other.confirmed
      && match?.hasNoContraryEvidence == other.match?.hasNoContraryEvidence
  }
}

/// 列表中已明确对应其他剧的文件不能作为手选候选。保留被另一份已确认文件遮住的同号候选。
extension ServerEpisodeIndex {
  func candidates(
    for id: Int, series: Int, on server: PlaybackServer, presentedInstance: String? = nil
  ) -> [EpisodeFileCandidate] {
    var files: [EpisodeFileCandidate] = []
    var seen = Set<String>()
    func append(_ item: ServerMediaItem, match: UncertainEpisodeMatch?) {
      guard item.kind == .episode, item.hasFile, match?.identityConflict != true, !conflictingFileIDs.contains(item.id),
        seen.insert(item.id).inserted else { return }
      files.append(EpisodeFileCandidate(
        id: ServerFileRef(server: server.name, itemID: item.id), destination: server.destination, series: series,
        episode: id, item: item, coverage: coverageByFile[item.id] ?? [], match: match,
        remembered: rememberedOrder[id] != nil && confirmedEpisodes(tmdbEpisodeID: id).first?.id == item.id,
        presentedInstance: presentedInstance))
    }
    for item in confirmedEpisodes(tmdbEpisodeID: id) { append(item, match: numberMatches[item.id]?[id]) }
    for file in additionalCandidates[id] ?? uncertainEpisodes(tmdbEpisodeID: id) { append(file.item, match: file.match) }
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
  var supportsFileMemory = true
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

  /// 交给起播的选择，什么都没改时为 nil。
  var pick: EpisodeFilePick? {
    guard canPickTracks, isVersionChosen || requested != RequestedTracks() else { return nil }
    return EpisodeFilePick(
      file: details.file, sourceID: sourceID, isVersionChosen: isVersionChosen, tracks: requested)
  }

  var source: ServerMediaSource? { details.sources[choice.index] }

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
      source: source, settings: details.settings, memory: isExtra ? TrackMemory() : details.memory)
  }

  private static func playerTracks(_ tracks: [ServerTrack]) -> [PlayerTrack] {
    tracks.enumerated().map { PlayerTrack($0.element, id: $0.offset) }
  }
}
