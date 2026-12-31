import Foundation

/// 同一个特征用于服务器核对、选轨与跨集记忆。轨道编号和默认标记只在本次载入有效。
nonisolated struct TrackFeatures: Codable, Hashable, Sendable {
  let language: String?
  let codec: String
  let channels: Int?
  let title: String?
  let forced: Bool
  let hearingImpaired: Bool
  let commentary: Bool
  let visualImpaired: Bool

  init(_ track: PlayerTrack) {
    language = Self.language(track.language, title: track.title)
    codec = Self.codec(track.codec)
    channels = track.channels.flatMap { $0 > 0 ? $0 : nil }
    title = track.title?.nilIfBlank?.lowercased().split(whereSeparator: \.isWhitespace).joined(separator: " ")
    forced = track.isForced
    hearingImpaired = track.isHearingImpaired
    commentary = track.isCommentary
    visualImpaired = track.isVisualImpaired
  }

  init(_ track: ServerTrack) {
    self.init(PlayerTrack(track, id: 0))
  }

  static func language(_ tag: String?, title: String? = nil) -> String? {
    let parts = (tag ?? "").lowercased().split { $0 == "-" || $0 == "_" }
    let code = parts.first.map(String.init) ?? ""
    let name = title?.lowercased() ?? ""
    switch code {
    case "yue": return "yue"
    case "zh", "zho", "chi", "cmn", "chinese", "und", "":
      if parts.contains("yue") || ["粤语", "粵語", "cantonese"].contains(where: name.contains) { return "yue" }
      if parts.contains("hant") { return "zh-Hant" }
      if parts.contains("hans") { return "zh-Hans" }
      if ["繁体", "繁體"].contains(where: name.contains) { return "zh-Hant" }
      if ["简体", "簡體"].contains(where: name.contains) { return "zh-Hans" }
      if parts.contains(where: { ["tw", "hk", "mo"].contains($0) }) { return "zh-Hant" }
      if parts.contains(where: { ["cn", "sg"].contains($0) }) { return "zh-Hans" }
      if ["国语", "國語", "普通话", "mandarin"].contains(where: name.contains) { return "zh" }
      return code == "und" || code.isEmpty ? nil : "zh"
    case "eng": return "en"
    case "jpn": return "ja"
    case "kor": return "ko"
    case "fra", "fre": return "fr"
    case "deu", "ger": return "de"
    case "spa": return "es"
    case "ita": return "it"
    case "rus": return "ru"
    default: return code
    }
  }

  /// ISO 639-2/B 和 639-2/T 的二十组异名。只在比较时换算，保留已存的选轨特征。
  private static let terminologicalCodes = [
    "alb": "sqi", "arm": "hye", "baq": "eus", "bur": "mya", "chi": "zho",
    "cze": "ces", "dut": "nld", "fre": "fra", "geo": "kat", "ger": "deu",
    "gre": "ell", "ice": "isl", "mac": "mkd", "mao": "mri", "may": "msa",
    "per": "fas", "rum": "ron", "slo": "slk", "tib": "bod", "wel": "cym",
  ]

  static func sameLanguageCode(_ lhs: String?, _ rhs: String?) -> Bool {
    if lhs == rhs { return true }
    guard let lhs, let rhs, lhs.count == 3 || rhs.count == 3 else { return false }
    func code(_ tag: String) -> String {
      if tag.count == 2 { return Locale.Language(identifier: tag).languageCode?.identifier(.alpha3) ?? tag }
      return terminologicalCodes[tag] ?? tag
    }
    return code(lhs) == code(rhs)
  }

  static func codec(_ name: String) -> String {
    switch name.lowercased() {
    case "subrip", "srt": "srt"
    case "pgssub", "hdmv_pgs_subtitle", "sup", "pgs": "pgs"
    case "dvdsub", "dvd_subtitle", "vobsub": "dvd"
    case "vtt", "webvtt": "vtt"
    case "ssa", "ass": "ass"
    case "dvbsub", "dvb_subtitle": "dvb"
    case "dca", "dts": "dts"
    // 引擎给的是解码器名，服务器给的是编码名。
    case "mp3float": "mp3"
    case "mp2float": "mp2"
    default: name.lowercased()
    }
  }

  var isBitmap: Bool { ["pgs", "dvd", "dvb", "xsub"].contains(codec) }
  var supportsForcedCues: Bool { codec == "pgs" || codec == "dvd" }

  /// 服务器可能只给中文，文件里却有脚本或地区。已明确且冲突的脚本不能互配。
  func corresponds(to other: Self) -> Bool {
    guard !codec.isEmpty, codec == other.codec else { return false }
    return Self.sameLanguageCode(language, other.language)
      || (language == "zh" && other.language?.hasPrefix("zh-") == true)
      || (other.language == "zh" && language?.hasPrefix("zh-") == true)
  }

  /// 编号吻合且语言、编码双向唯一时允许字段缺失，双方都提供的元数据必须一致。
  func acceptsCandidate(_ actual: Self, declaredBy track: ServerTrack) -> Bool {
    (channels == nil || actual.channels == nil || channels == actual.channels)
      && (title == nil || actual.title == nil || title == actual.title)
      && (track.isForced == nil || forced == actual.forced)
      && (track.isHearingImpaired == nil || hearingImpaired == actual.hearingImpaired)
  }

  /// 无法依赖候选编号时，标题和标记也要吻合。Emby 不给解说、口述影像标记。
  func matchesServerTrack(_ other: Self) -> Bool {
    let channelsCompatible = channels == nil || other.channels == nil || channels == other.channels
    return corresponds(to: other) && channelsCompatible && title == other.title
      && forced == other.forced && hearingImpaired == other.hearingImpaired
  }
}

nonisolated extension PlayerTrack {
  /// 起播前没有播放器的轨道，用服务器的顶替：同一套选轨规则和显示文字都按 `PlayerTrack` 算。
  init(_ track: ServerTrack, id: Int) {
    self.init(
      id: id, title: track.title, language: track.language, codec: track.codec ?? "", isDefault: track.isDefault,
      isForced: track.isForced ?? false, isExternal: track.isExternal,
      isHearingImpaired: track.isHearingImpaired ?? false, channels: track.channels)
  }
}

nonisolated struct PlaybackTrackIndexMap: Equatable, Sendable {
  private var audio: [Int: Int] = [:]
  private var subtitles: [Int: Int] = [:]
  /// 由 TV 下载的外挂字幕：下载标识 → 菜单编号。Plex 的外挂字幕没有流序号，只能靠它对上。
  private var downloads: [String: Int] = [:]

  /// 只用服务器列表。按 Index 判断先后，不能用过滤后的可播列表，也不能假设响应按编号排序。
  static func candidate(_ index: Int?, in source: ServerMediaSource, kind: ServerTrack.Kind) -> Int? {
    guard let index, index >= 0,
      source.tracks.contains(where: { $0.serverStreamIndex == index && $0.kind == kind && !$0.isExternal })
    else { return nil }
    if let raw = source.streams.first(where: { $0.index == index }) {
      guard !raw.isExternal, raw.type == (kind == .audio ? "audio" : "subtitle") else { return nil }
    }
    let external = source.streams.filter(\.isExternal)
    let indices = source.streams.compactMap(\.index)
    guard !external.contains(where: { $0.index == nil }), Set(indices).count == indices.count else { return nil }
    let id = index - external.compactMap(\.index).filter { $0 < index }.count
    return id >= 0 && Int32(exactly: id) != nil ? id : nil
  }

  init() {}

  /// 起播前预测选轨用：轨道编号就是它在 `tracks` 里的位置，不用核对。
  init(expecting tracks: [ServerTrack]) {
    for (position, track) in tracks.enumerated() {
      guard let index = track.serverStreamIndex else { continue }
      switch track.kind {
      case .audio: audio[index] = audio[index] ?? position
      case .subtitle: subtitles[index] = subtitles[index] ?? position
      }
    }
  }

  /// 选轨策略使用菜单编号。上报和重试只认唯一、非负的服务器流序号。
  @MainActor
  static func externalSubtitleIDs(_ external: [ExternalSubtitle], source: ServerMediaSource?) -> [Int: Int] {
    var ids: [Int: Int] = [:]
    for (offset, track) in external.enumerated() {
      guard let index = track.serverStreamIndex, index >= 0,
        external.filter({ $0.serverStreamIndex == index }).count == 1,
        (source?.streams.filter({ $0.index == index }).count ?? 0) <= 1
      else { continue }
      ids[index] = track.menuID(at: offset)
    }
    return ids
  }

  @MainActor
  init(source: ServerMediaSource, external: [ExternalSubtitle], audio: [PlayerTrack], subtitles: [PlayerTrack]) {
    self.audio = Self.verified(source, kind: .audio, tracks: audio)
    self.subtitles = Self.verified(source, kind: .subtitle, tracks: subtitles.filter { !$0.isExternal })
    for (index, id) in Self.externalSubtitleIDs(external, source: source) {
      guard subtitles.contains(where: { $0.isExternal && $0.id == id }) else { continue }
      self.subtitles[index] = id
    }
    for (offset, track) in external.enumerated() {
      guard let downloadID = track.downloadID else { continue }
      let id = track.menuID(at: offset)
      if subtitles.contains(where: { $0.isExternal && $0.id == id }) { downloads[downloadID] = id }
    }
  }

  /// 先按类型、语言和编码核对候选。编号缺口可能恰好撞上另一条同语言轨，
  /// 此时要求两边的特征都唯一。无法区分的两条轨不按数组顺序猜。
  private static func verified(
    _ source: ServerMediaSource, kind: ServerTrack.Kind, tracks: [PlayerTrack]
  ) -> [Int: Int] {
    let server = source.tracks.filter { $0.kind == kind && !$0.isExternal }.map { ($0, TrackFeatures($0)) }
    let player = tracks.map { ($0, TrackFeatures($0)) }
    var result: [Int: Int] = [:]
    for (track, feature) in server {
      guard let index = track.serverStreamIndex, index >= 0,
        source.streams.filter({ $0.index == index }).count <= 1,
        source.tracks.filter({ $0.serverStreamIndex == index }).count == 1 else { continue }
      let matches = player.filter { feature.corresponds(to: $0.1) }
      let candidate = candidate(index, in: source, kind: kind)
      if matches.count == 1, let (target, actual) = matches.first, target.id == candidate,
        feature.acceptsCandidate(actual, declaredBy: track),
        server.filter({ actual.corresponds(to: $0.1) }).count == 1
      {
        result[index] = target.id
        continue
      }
      let exact = matches.filter { feature.matchesServerTrack($0.1) }
      guard exact.count == 1, let (target, actual) = exact.first,
        server.filter({ actual.matchesServerTrack($0.1) }).count == 1 else { continue }
      result[index] = target.id
    }
    return result
  }

  func playerID(_ index: Int?, kind: ServerTrack.Kind) -> Int? {
    index.flatMap { (kind == .audio ? audio : subtitles)[$0] }
  }

  func playerID(_ track: ServerTrack) -> Int? {
    playerID(track.serverStreamIndex, kind: track.kind) ?? track.subtitleID.flatMap { downloads[$0] }
  }

  func serverIndex(_ id: Int?, kind: ServerTrack.Kind) -> Int? {
    guard let id else { return nil }
    return (kind == .audio ? audio : subtitles).first { $0.value == id }?.key
  }
}
