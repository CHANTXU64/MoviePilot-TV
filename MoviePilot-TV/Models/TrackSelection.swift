import Foundation

nonisolated struct LoadPreferences: Equatable, Sendable {
  var audioLanguages: [String] = []
  var subtitleLanguages: [String] = []
  var audioSourceStreamIndex: Int32?
}

/// 一个条目一次载入的输入。起播前只用服务器数据，载入后只在引擎实际能选的轨道中决策。
nonisolated struct TrackSelectionPolicy: Sendable {
  var source: ServerMediaSource?
  var settings = TrackSettings()
  var memory = TrackMemory()
  /// 本次载入强制使用的音轨：文件里的流编号，和引擎给播放器的轨道编号是同一个数
  /// （`PlaybackTrackIndexMap.candidate` 换算出的就是它）。音频桥没有输出时引擎在出错状态下拒绝换轨，
  /// 只能整条重载并在载入时指定音轨。只对这一次载入有效，不是用户的选择，不写选轨记忆。
  var forcedAudioStreamIndex: Int32?

  struct SubtitleDecision: Equatable {
    let id: Int?
    let mode: TrackSettings.Mode
    var filterImages = false

    static let off = SubtitleDecision(id: nil, mode: .off)
  }

  func loadPreferences() -> LoadPreferences {
    let languages = [memory.audio?.language, settings.audio.language].compactMap { $0 }
    var options = LoadPreferences(audioLanguages: languages)
    // 强制音轨压过记忆、语言和服务器默认：这次载入就是为换到它而重建的。
    // 光盘副标题没有片源轨道表（`source` 为空），这道判断必须在它之前。
    if let forcedAudioStreamIndex {
      options.audioSourceStreamIndex = forcedAudioStreamIndex
      return options
    }
    guard let source else { return options }
    let tracks = source.tracks.filter { $0.kind == .audio && !$0.isExternal }
    let remembered = memory.audio.flatMap { feature -> ServerTrack? in
      let matches = tracks.filter { TrackFeatures($0).matchesServerTrack(feature) }
      return matches.count == 1 ? matches.first : nil
    }
    let serverLanguages = tracks.map { TrackFeatures($0).language }
    let canFallBackToServerDefault = languages.isEmpty
      || (!tracks.isEmpty && serverLanguages.allSatisfy { $0 != nil }
        && !languages.contains { wanted in
          serverLanguages.contains { Self.languageMatchRank($0, for: wanted) != nil }
        })
    // 显式编号压过语言。只在记忆明确、没有语言要求，或服务器音轨都标了语言且均不命中首选时传给引擎。
    let index = remembered?.serverStreamIndex ?? (canFallBackToServerDefault ? source.defaultAudioStreamIndex : nil)
    options.audioSourceStreamIndex = PlaybackTrackIndexMap.candidate(index, in: source, kind: .audio)
      .flatMap(Int32.init(exactly:))
    return options
  }

  func audioDecision(tracks: [PlayerTrack], map: PlaybackTrackIndexMap, selected: Int?) -> Int? {
    // 强制音轨记的就是文件里的流编号，和引擎给播放器的轨道编号是同一个数。
    if let forcedAudioStreamIndex { return Int(forcedAudioStreamIndex) }
    let choices = tracks.map(Choice.init)
    if let id = Self.remembered(memory.audio, ordinal: memory.audioOrdinal, in: choices, selected: selected) { return id }
    if let language = settings.audio.language, let id = Self.preferred(language, in: choices, selected: selected) { return id }
    if let id = map.playerID(source?.defaultAudioStreamIndex, kind: .audio) { return id }
    if let id = acceptedServerDefaultAudio(in: choices, selected: selected) { return id }
    if let track = tracks.first(where: \.isDefault) { return track.id }
    // 错误的显式编号也可能指向有效音轨。未能核实时不能把该候选当成引擎的自主选择。
    if loadPreferences().audioSourceStreamIndex != nil { return tracks.first?.id }
    return selected ?? tracks.first?.id
  }

  /// 多条音轨元数据完全相同而无法建立唯一上报映射时，只要本次起播确实预选了服务器默认轨的候选编号、
  /// 该轨特征与服务器默认轨兼容且不是误撞到的解说 / 口述影像轨，就保留当前音轨，不撤回文件默认并触发多余重建。
  private func acceptedServerDefaultAudio(in choices: [Choice], selected: Int?) -> Int? {
    guard let source, let index = source.defaultAudioStreamIndex, let selected,
      let candidate = PlaybackTrackIndexMap.candidate(index, in: source, kind: .audio),
      selected == candidate,
      loadPreferences().audioSourceStreamIndex == Int32(exactly: selected)
    else { return nil }
    let serverTracks = source.tracks.filter { $0.serverStreamIndex == index && $0.kind == .audio && !$0.isExternal }
    guard serverTracks.count == 1, let serverTrack = serverTracks.first,
      let selectedChoice = choices.first(where: { $0.track.id == selected }),
      TrackFeatures(serverTrack).matchesServerTrack(selectedChoice.feature)
    else { return nil }
    let isAuxiliary = selectedChoice.feature.commentary || selectedChoice.feature.visualImpaired
    let hasMainTrack = choices.contains { !$0.feature.commentary && !$0.feature.visualImpaired }
    guard !isAuxiliary || !hasMainTrack else { return nil }
    return selected
  }

  func subtitleDecision(
    tracks: [PlayerTrack], map: PlaybackTrackIndexMap, excluding: Set<Int> = []
  ) -> SubtitleDecision {
    let all = tracks.map(Choice.init)
    switch memory.subtitle {
    case .off: return .off
    case .track(let feature):
      if let id = Self.remembered(
        feature, ordinal: memory.subtitleOrdinal, in: all, excluding: excluding, includesCantoneseInChinese: true)
      {
        return SubtitleDecision(id: id, mode: .on)
      }
    case nil: break
    }

    let choices = all.filter { !excluding.contains($0.track.id) }
    let language = settings.subtitle.language
    switch settings.mode {
    case .off: return .off
    case .forcedOnly:
      let forced = choices.filter { $0.feature.forced }
      if let id = Self.preferred(language, in: forced, includesCantoneseInChinese: true) {
        return SubtitleDecision(id: id, mode: .forcedOnly)
      }
      let untaggedForced = forced.filter { $0.feature.language == nil }
      if untaggedForced.count == 1 {
        return SubtitleDecision(id: untaggedForced[0].track.id, mode: .forcedOnly)
      }
      let pictures = choices.filter { $0.feature.supportsForcedCues }
      guard let id = Self.preferred(language, in: pictures, includesCantoneseInChinese: true) else { return .off }
      return SubtitleDecision(id: id, mode: .forcedOnly, filterImages: true)
    case .on:
      if let id = Self.preferred(language, in: choices, includesCantoneseInChinese: true) {
        return SubtitleDecision(id: id, mode: .on)
      }
      let index = source?.defaultSubtitleStreamIndex
      if index == -1 { return .off }
      if let id = map.playerID(index, kind: .subtitle), choices.contains(where: { $0.track.id == id }) {
        return SubtitleDecision(id: id, mode: .on)
      }
      guard let fallback = choices.first(where: { $0.track.isDefault }) else { return .off }
      return SubtitleDecision(id: fallback.track.id, mode: .on)
    }
  }

  private struct Choice {
    let track: PlayerTrack
    let feature: TrackFeatures

    init(_ track: PlayerTrack) {
      self.track = track
      feature = TrackFeatures(track)
    }
  }

  private static func remembered(
    _ feature: TrackFeatures?, ordinal: TrackMemory.Ordinal?, in choices: [Choice],
    selected: Int? = nil, excluding: Set<Int> = [], includesCantoneseInChinese: Bool = false
  ) -> Int? {
    guard let feature else { return nil }
    // 先在完整轨道表按内嵌/外挂子组核对位置：外挂加载失败后先删掉一条会让序号前移，
    // 增删外挂字幕也不应影响内嵌轨的组内顺序记忆。
    let exact = choices.filter { $0.feature == feature }
    if exact.count == 1, !excluding.contains(exact[0].track.id) { return exact[0].track.id }
    if let ordinal {
      let sameOrigin = exact.filter { $0.track.isExternal == ordinal.isExternal }
      if sameOrigin.count == ordinal.count, sameOrigin.indices.contains(ordinal.offset) {
        let track = sameOrigin[ordinal.offset].track
        if !excluding.contains(track.id) { return track.id }
      }
    }
    let available = choices.filter { !excluding.contains($0.track.id) }
    return feature.language.flatMap {
      preferred($0, in: available, selected: selected, includesCantoneseInChinese: includesCantoneseInChinese)
    }
  }

  static func sameAudioLanguage(_ language: String?, as preferred: String) -> Bool {
    languageMatchRank(language, for: preferred) != nil
  }

  private static func languageMatchRank(
    _ tag: String?, for preferred: String, includesCantoneseInChinese: Bool = false
  ) -> Int? {
    guard let tag else { return nil }
    if tag == preferred { return 0 }
    if tag.hasPrefix("zh"), preferred.hasPrefix("zh") {
      return tag == "zh" || preferred == "zh" ? 1 : 2
    }
    // 字幕设置没有单独的粤语项，只有简/繁中文；粤语字幕作为中文首选的兜底，音轨仍严格区分国粤语。
    if includesCantoneseInChinese, tag == "yue", preferred.hasPrefix("zh") {
      return 3
    }
    return nil
  }

  /// 正常轨优先于强制/解说轨；同档位下简繁明确标注优先，其次只标中文，再考虑另一种字形；
  /// 字幕无其他中文轨时才回落到粤语字幕，音轨继续严格区分国语与粤语。
  private static func preferred(
    _ language: String, in choices: [Choice], selected: Int? = nil, includesCantoneseInChinese: Bool = false
  ) -> Int? {
    var best: (id: Int, rank: (Int, Int, Int, Int, Int))?
    for choice in choices {
      let f = choice.feature
      guard let match = languageMatchRank(
        f.language, for: language, includesCantoneseInChinese: includesCantoneseInChinese)
      else { continue }
      let tier = f.commentary || f.visualImpaired ? 2 : f.forced ? 1 : 0
      // 同等合适的音轨沿用引擎实际选中的一条，避免只为排序差异重建播放管线。
      let tie = choice.track.id == selected ? 0 : choice.track.isDefault ? 1 : 2
      let rank = (tier, match, f.hearingImpaired ? 1 : 0, f.isBitmap ? 1 : 0, tie)
      if let best, best.rank <= rank { continue }
      best = (choice.track.id, rank)
    }
    return best?.id
  }
}
