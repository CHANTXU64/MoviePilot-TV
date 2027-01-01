import Foundation

// 按集播放：集列表来自 MoviePilot（TMDB 数据），到媒体服务器上找这一集的文件。
// 集以 TMDB 单集 ID 为身份（MoviePilot 的集列表从 v3.2.6 起带这个 ID）；服务器文件怎么对应到它见 `EpisodeMatching.swift`。

// MARK: - MoviePilot 集列表

/// MoviePilot `GET /api/v1/tmdb/{tmdbid}/{season}` 返回的一集（后端 `TmdbEpisode`）。单个字段坏掉不影响整集。
nonisolated struct TmdbEpisode: Decodable, Equatable, Sendable {
  /// TMDB 单集 ID（v3.2.6 起返回）。选了剧集组时 `episodeNumber` 被重排为组内序号，这个 ID 仍指向原来那一集。
  let id: Int?
  let episodeNumber: Int?
  /// TMDB 原季号。选了剧集组时不是详情页显示的季号，显示和定位都不能用它。
  let seasonNumber: Int?
  let name: String?
  let overview: String?
  let stillPath: String?
  let airDate: String?
  /// 单集时长（分钟）
  let runtime: Int?
  /// TMDB 评分（0–10），没人打分时是 0。
  let voteAverage: Double?

  init(
    id: Int?, episodeNumber: Int?, seasonNumber: Int? = nil, name: String? = nil, overview: String? = nil,
    stillPath: String? = nil, airDate: String? = nil, runtime: Int? = nil, voteAverage: Double? = nil
  ) {
    self.id = id
    self.episodeNumber = episodeNumber
    self.seasonNumber = seasonNumber
    self.name = name
    self.overview = overview
    self.stillPath = stillPath
    self.airDate = airDate
    self.runtime = runtime
    self.voteAverage = voteAverage
  }

  private enum CodingKeys: String, CodingKey {
    case id
    case episodeNumber = "episode_number"
    case seasonNumber = "season_number"
    case name, overview
    case stillPath = "still_path"
    case airDate = "air_date"
    case runtime
    case voteAverage = "vote_average"
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    // 0、负数不是有效的 TMDB ID，按没有处理。
    id = MediaIdentifier.validNumericIdentifier(try? container.decodeIfPresent(Int.self, forKey: .id))
    episodeNumber = try? container.decodeIfPresent(Int.self, forKey: .episodeNumber)
    seasonNumber = try? container.decodeIfPresent(Int.self, forKey: .seasonNumber)
    name = try? container.decodeIfPresent(String.self, forKey: .name)
    overview = try? container.decodeIfPresent(String.self, forKey: .overview)
    stillPath = try? container.decodeIfPresent(String.self, forKey: .stillPath)
    airDate = try? container.decodeIfPresent(String.self, forKey: .airDate)
    runtime = try? container.decodeIfPresent(Int.self, forKey: .runtime)
    voteAverage = try? container.decodeIfPresent(Double.self, forKey: .voteAverage)
  }
}

/// 详情页集列表里的一集，编号按详情页显示的来。
nonisolated struct MoviePilotEpisode: Equatable, Sendable, Identifiable {
  /// 显示用的季号：默认顺序是 TMDB 季号；剧集组是请求时用的组内季号，不是返回里的 `season_number`。
  let seasonNumber: Int
  /// 显示用的集号；剧集组下是组内序号。
  let episodeNumber: Int?
  /// 普通详情凭 TMDB 单集 ID 匹配文件。服务器目录只用条目编号定位。
  let tmdbEpisodeID: Int?
  let name: String?
  let overview: String?
  let stillPath: String?
  let airDate: String?
  /// 时长（分钟）：TMDB 给的；详情页显示时 TMDB 没有，会用服务器上文件的时长补上（见 `fillingRuntime`）。
  private(set) var runtimeMinutes: Int?
  var combinedLabel: String?
  let voteAverage: Double?
  /// 在本季列表里的位置
  let index: Int

  private var libraryID: String?
  var id: String { libraryID ?? "\(seasonNumber)-\(index)" }

  /// 仅用于共享卡片展示，不参与 TMDB 匹配。
  init(library row: LibraryEpisodeDirectory.Row, index: Int, selectedFile: ServerMediaItem? = nil) {
    let file = selectedFile ?? row.item
    libraryID = row.id
    seasonNumber = file.seasonNumber ?? 0
    episodeNumber = file.episodeNumber
    tmdbEpisodeID = nil
    name = file.name?.nilIfBlank ?? (file.episodeNumber == nil ? file.id : nil)
    overview = file.overview
    stillPath = nil
    airDate = file.premiereDate
    runtimeMinutes = file.runtimeSeconds.flatMap { (30...1e9).contains($0) ? Int(($0 / 60).rounded()) : nil }
    voteAverage = file.communityRating
    self.index = index
    if let first = file.episodeNumber, let end = file.episodeNumberEnd, end > first {
      combinedLabel = "第 \(first)–\(end) 集"
    }
  }

  /// `season` 是请求集列表时用的季号（剧集组下是组内季号）。
  init(_ episode: TmdbEpisode, season: Int, index: Int) {
    seasonNumber = season
    episodeNumber = episode.episodeNumber
    tmdbEpisodeID = episode.id
    name = episode.name
    overview = episode.overview
    stillPath = episode.stillPath
    airDate = episode.airDate
    runtimeMinutes = episode.runtime
    voteAverage = episode.voteAverage
    self.index = index
  }

  /// 详情页显示用：TMDB 没给时长（新番、长篇动画后面的集常这样）时，用服务器上这一集文件的时长补上。
  /// TMDB 有时长时以 TMDB 为准。
  func fillingRuntime(serverSeconds: Double?) -> MoviePilotEpisode {
    guard (runtimeMinutes ?? 0) <= 0, let serverSeconds, serverSeconds >= 30 else { return self }
    var episode = self
    episode.runtimeMinutes = max(1, Int((serverSeconds / 60).rounded()))
    return episode
  }

  static func list(_ episodes: [TmdbEpisode], season: Int) -> [MoviePilotEpisode] {
    episodes.enumerated().map { MoviePilotEpisode($1, season: season, index: $0) }
  }

  /// 播放界面显示的这一集：编号与详情页一致。剧照地址依赖当前图片设置，由调用方换算好传入。
  func playbackMetadata(seriesName: String?, stillURL: URL?) -> PlaybackMetadata {
    PlaybackMetadata(
      title: name, seriesName: seriesName, seasonNumber: seasonNumber, episodeNumber: episodeNumber,
      overview: overview, premiereDate: airDate, communityRating: voteAverage, thumbnailURL: stillURL)
  }
}

// MARK: - 按集播放的上下文

/// MoviePilot 入库查询给的整剧条目。条目 ID 只在所属服务器内唯一；旧缓存可能没有服务器名。
nonisolated struct MediaServerItemRef: Hashable, Codable, Sendable {
  let itemID: String
  let server: String?
  // 归属和编号一起传递。服务器目标只在当前会话内有效。
  var origin: LibraryItemOrigin = .unconfirmed
  private enum CodingKeys: String, CodingKey { case itemID, server }

  init(itemID: String, server: String?, origin: LibraryItemOrigin = .current) {
    self.itemID = itemID
    self.server = server
    self.origin = origin
  }

  func bound(in catalog: PlaybackServerCatalog) -> Self {
    guard origin == .current else { return self }
    let owner = server.flatMap { catalog.server(named: $0) }
    return Self(itemID: owner?.playbackItemID(itemID) ?? itemID, server: server, origin: catalog.origin(forOwner: server))
  }
}

/// 详情页集列表的按集播放和试看：电视剧在应用内播放可用（管理员、后端版本支持、设置里没关、有能播放的服务器）时才有。
/// `libraryItem` 是 MoviePilot 入库查询给的整剧条目，这部剧不在媒体库里时为 nil（每集都不在，可以试看）。
nonisolated struct EpisodePlaybackSource: Hashable, Codable, Sendable {
  let libraryItem: MediaServerItemRef?

  /// `episodeGroup` 是详情页当前的剧集组（nil 为默认顺序），`seasons` 是详情页的季顺序（剧集组下是组内季号）。
  func context(media: MediaInfo, episodeGroup: String?, seasons: [Int]) -> EpisodePlaybackContext? {
    EpisodePlaybackContext(media: media, episodeGroup: episodeGroup, seasons: seasons, libraryItem: libraryItem)
  }
}

/// 按集播放的冻结上下文：开播时确定，之后详情页切换剧集组、刷新季列表都不影响正在播的队列。
nonisolated struct EpisodePlaybackContext: Equatable, Sendable {
  let tmdbID: Int
  /// 剧集组 ID；nil 是 TMDB 默认顺序。
  let episodeGroup: String?
  /// 详情页的季顺序（剧集组下是组内季号），上一集、下一集跨季时按它走。
  let seasons: [Int]
  /// 整剧在服务器上应有的样子：剧集类型和详情里的外部编号。
  let expected: LibraryItemExpectation
  /// MoviePilot 入库查询给的整剧条目；按外部编号搜不到时，在它所属的服务器上按这个 ID 再找。
  let libraryItem: MediaServerItemRef?
  var origin: LibraryItemOrigin { libraryItem?.origin ?? .unconfirmed }

  /// 面板或卡片实际展示的整剧副本，连播重建索引时也要能找到。它只用于查找，不能替代编号核对。
  struct Copy: Equatable, Sendable {
    let destination: PlaybackServer.Destination
    let id: String
  }
  var copy: Copy?

  func including(_ file: EpisodeFileCandidate?) -> Self {
    guard let file, file.series == tmdbID, let id = file.ownerID else { return self }
    var result = self
    result.copy = Copy(destination: file.destination, id: id)
    return result
  }
  let seriesName: String?
  /// 播放中订阅时和剧名一起交给 MoviePilot，避免把同名的另一部剧当成已经订阅。
  let seriesYear: String?
  let transferNames: [String]

  static func transferNames(for media: MediaInfo) -> [String] {
    var names: [String] = []
    for name in [media.title, media.original_name, media.original_title] {
      if let value = trimmedNonEmpty([name]), !names.contains(value) { names.append(value) }
      if names.count == 2 { break }
    }
    return names
  }

  /// 单集归属以当前 TMDB 整剧为准。媒体库缺该编号时，须有其他同来源编号能核实。
  func verifiesCopy(_ item: ServerMediaItem) -> Bool? {
    guard item.kind == .series else { return nil }
    if let id = item.externalID(for: "tmdb") { return id == String(tmdbID) }
    guard expected.externalIDs.keys.contains(where: { item.externalID(for: $0) != nil }) else { return nil }
    return expected.accepts(item, strict: true)
  }

  var transferKey: String {
    String(tmdbID) + transferNames.map { "|\($0.utf8.count):\($0)" }.joined()
  }
  /// MoviePilot 详情里剧的海报（原样的路径或地址），播放界面的信息面板用。
  let seriesPosterPath: String?
  /// MoviePilot 详情里剧的原始语言，见 `PlaybackMetadata.originalLanguage`。
  let originalLanguage: String?

  /// 用户可以单独播放编号指向其他剧的文件，这时本剧的语言不能用来选轨。
  func originalLanguage(for candidate: EpisodeFileCandidate?) -> String? {
    candidate?.match?.identityConflict == true ? nil : originalLanguage
  }

  /// 没有有效 TMDB 编号或不是电视剧时为 nil：集列表接口只认 TMDB。
  init?(media: MediaInfo, episodeGroup: String?, seasons: [Int], libraryItem: MediaServerItemRef?) {
    guard media.type == "电视剧", let tmdbID = MediaIdentifier.validNumericIdentifier(media.tmdb_id) else {
      return nil
    }
    self.tmdbID = tmdbID
    self.episodeGroup = trimmedNonEmpty([episodeGroup])
    self.seasons = seasons
    expected = LibraryItemExpectation(media: media)
    self.libraryItem = libraryItem
    seriesName = trimmedNonEmpty([media.title])
    seriesYear = trimmedNonEmpty([media.year])
    transferNames = Self.transferNames(for: media)
    seriesPosterPath = trimmedNonEmpty([media.poster_path])
    originalLanguage = trimmedNonEmpty([media.original_language])
  }

  /// 服务器上这部剧的集索引的缓存键：同样的外部编号和入库条目找到的是同一批整剧条目。
  var seriesLookupKey: String {
    let ids = expected.externalIDs.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }.joined(separator: ",")
    return "\(ids)|\(libraryItem?.server ?? "")|\(libraryItem?.itemID ?? "")"
  }
}

/// 按集播放时正在播（或要播）的一集：开播时冻结的上下文，加上这一集所在那一季的集列表（选中或找到这一集时的那份）。
/// 播完一集重新读到的集列表可能不可信（MoviePilot 读 TMDB 失败时返回空列表），这时按这份找上一集、下一集。
nonisolated struct QueuedEpisode: Equatable, Sendable {
  var context: EpisodePlaybackContext
  let episode: MoviePilotEpisode
  /// `episode` 所在季的 MoviePilot 集列表
  let seasonEpisodes: [MoviePilotEpisode]
  /// 先试的文件：「继续播放」接着看到一半的那一份（同一集在几个媒体库各有一份时，续播点只在那一份上）。
  /// 它不在这一集确定的文件里时照常按顺序试别的。
  var preferredFile: ServerFileRef? = nil
  /// 先试已确认有这一集的服务器。目录已变时丢弃提示，仍按当前目录和编号重新匹配。
  var availableDestination: PlaybackServer.Destination? = nil
  /// 详情页头部按这台服务器的观看记录选集，包括看完后播下一集和从头播放。手选集不依赖这份记录。
  var continuationDestination: PlaybackServer.Destination? = nil
  /// 续播选用的记忆文件可以来自另一台服务器。该文件的归属和决定集号的观看记录分别核对。
  var rememberedDestination: PlaybackServer.Destination? = nil
  /// 开流前按实际选中文件核实，换到另一份文件时重新计算。
  var coverage = EpisodeCoverage()
  var discProgram: DiscEpisodeProgram?
  /// 前面播过的离散合并集，只有沿下一集前进时传递，手选一集时清空。
  var previouslyCovered: Set<Int> = []
  /// 仅相邻集导航补入的文件允许跨缺集回退。手选具体集数没有回退目标。
  enum GapFallback: Equatable, Sendable {
    case adjacent(EpisodeNavigator.Direction, EpisodeFileJudgement)
    case autoplay
  }
  var gapFallback: GapFallback?
  /// 冻结按下播放时的目标。优先副本、轨道选择和确认风险各有独立的含义。
  enum Intent: Equatable, Sendable {
    case episode
    case originalFile(EpisodeFileJudgement)
    case options(EpisodeFilePick)
    case file(EpisodeFileCandidate, pick: EpisodeFilePick? = nil)

    var candidate: EpisodeFileCandidate? {
      switch self {
      case .file(let file, _): file
      case .options(let pick): pick.candidate
      case .episode, .originalFile: nil
      }
    }
  }

  var intent: Intent = .episode
  var pick: EpisodeFilePick? {
    switch intent {
    case .file(_, let pick): pick
    case .options(let pick): pick
    case .episode, .originalFile: nil
    }
  }

  var chosenFile: EpisodeFileCandidate? {
    guard case .file(let file, _) = intent else { return nil }
    return file
  }

  /// 只认面板按下时已展示的冲突。起播中才出现的冲突必须重新询问。
  var isManualOnly: Bool { chosenFile?.isManualOnly == true }
}

/// 单集面板或电影播放选项里的选择，只对那一份文件的那个版本有效：起播时换了别的文件或版本，就照常自动选。
nonisolated struct EpisodeFilePick: Equatable, Sendable {
  let file: ServerFileRef
  let sourceID: String
  /// 用户改选过版本。只改了音轨或字幕时为 false，版本仍自动选。
  var isVersionChosen = false
  var tracks = RequestedTracks()
  /// 预览时实际读到的文件。试看刚入库时，集列表可能还没有这份候选。
  var candidate: EpisodeFileCandidate? = nil
  /// 仅面板本次起播的指定蓝光版本需要手选标题。
  var manualDiscTitle = false

  func versionID(for file: ServerFileRef) -> String? {
    isVersionChosen && file == self.file ? sourceID : nil
  }

  func tracks(for file: ServerFileRef, sourceID: String) -> RequestedTracks {
    file == self.file && sourceID == self.sourceID ? tracks : .init()
  }
}

/// 某台服务器上的一个文件（条目）。
nonisolated struct ServerFileRef: Hashable, Codable, Sendable {
  let server: String
  let itemID: String
}

// MARK: - 每集的情况（对应规则见 EpisodeMatching.swift）

/// 一台服务器上读取这部剧的集的结果。
nonisolated enum ServerEpisodeLookup: Equatable, Sendable {
  case loaded(ServerEpisodeIndex)
  /// `message` 是给用户看的说明，已写明是哪台服务器。
  case failed(server: String, message: String)

  var serverName: String {
    switch self {
    case .loaded(let index): index.serverName
    case .failed(let server, _): server
    }
  }

  /// 这一集在这台服务器上的情况。
  func availability(of episode: MoviePilotEpisode) -> EpisodeAvailability {
    guard let tmdbEpisodeID = episode.tmdbEpisodeID else { return .unidentifiable(.missingEpisodeID) }
    switch self {
    case .loaded(let index):
      let result = index.availability(of: tmdbEpisodeID)
      if result.allowsTrial, let status = index.recoveryStatus(for: episode) { return status }
      return result
    case .failed(_, let message): return .failed(message)
    }
  }
}

/// 给用户的说明分两层：一句结论（先说结果），和原因或下一步。单集面板分两层显示，只能显示一句话的地方拼成一句。
nonisolated struct StatusText: Equatable, Sendable {
  let headline: String
  let detail: String?

  init(headline: String, detail: String? = nil) {
    self.headline = headline
    self.detail = detail
  }

  var joined: String { detail.map { "\(headline)。\($0)" } ?? headline }
}

/// 详情页每一集能不能播。
nonisolated enum EpisodeAvailability: Equatable, Sendable {
  /// 确定能播（文件带 TMDB 单集编号，或对上了整理记录）；`server` 是第一台有这一集的服务器。
  case playable(server: String)
  /// 只有详情页可见，本机留有上次的单集匹配，但当前查询尚未确认。
  case cached(server: String, checking: Bool)
  /// 只按季号集号找到了文件，可能不是这一集：可以播，但播放前要说明。没有服务器确定有这一集时才是这个结果。
  case uncertain(server: String, match: UncertainEpisodeMatch)
  /// 确认服务器上没有这一集：整部剧不在任何可播放的服务器上，或这部剧认得出的文件里没有这一集
  /// （有季号集号、只是集列表里没有那一集的文件，按它自己的编号不会是这一集）。
  case notOnServer
  /// 本地库暂时无法核实缺集，暂停试看，仍允许播放已独立核实的原盘。
  case localIndexUnavailable(MediaServerLibrary.IndexState)
  /// 没找到这一集，但 `server` 上有文件认不出是哪一集（季号集号缺失或认不出，也对不上整理记录），这一集可能就是其中之一，
  /// 刷新元数据后可能就认得出。队列照常往后找；详情页照样可以试看，但要先在面板里说明。
  case unmatched(server: String)
  /// 没找到这一集，但 `server` 上有带外部编号的文件没能在 TMDB 核对是哪一集，这一集可能就是其中之一。
  /// 和 `unmatched` 一样可以试看（先在面板里说明），原因和后续操作不同：不是刷新元数据能解决的。
  case unverified(server: String, reason: UnverifiedReason)
  /// 这部剧第一次去 TMDB 核对，`server` 上还有 `files` 个带编号的文件没查完：先不下结论，不能试看，核对完自动更新。
  case checking(server: String, files: Int)
  /// 无法确认是哪一集，不提供单集播放。
  case unidentifiable(UnidentifiableReason)
  /// 有服务器读取失败或没读全，无法确认。说明里写明是哪台服务器、哪一步。
  case failed(String)

  /// 带编号的文件为什么没核对成。
  enum UnverifiedReason: Equatable, Sendable {
    /// 连不上 TMDB、被限流、到时间没查完。稍后会再查。
    case lookupIncomplete
    /// 编号在 TMDB 查到了，但对应这部剧的不止一集，或属于另一部剧：再查也一样，不承诺重试。
    case idsDisagree
    /// 没能读取媒体服务器的媒体库配置，不知道单集资料从哪来，没法核对。
    case librarySettingsUnreadable
  }

  enum UnidentifiableReason: Equatable, Sendable {
    /// MoviePilot 没有给出这一集的 TMDB 单集 ID。
    case missingEpisodeID

    var message: String {
      switch self {
      case .missingEpisodeID:
        return "MoviePilot 没有提供这一集的 TMDB 编号，无法确认媒体服务器上对应哪一集"
      }
    }

    /// 单集面板里结论下面的原因。
    var detail: String {
      switch self {
      case .missingEpisodeID: "MoviePilot 没有提供这一集的 TMDB 编号"
      }
    }
  }

  static let notOnServerMessage = "服务器上没有这一集"

  /// 没找到 `noun`（“这一集”“下一集”）、服务器上又有认不出是哪一集的文件时的说明。
  static func unmatchedText(server: String, noun: String = "这一集") -> StatusText {
    StatusText(headline: "\(noun)可能已经入库", detail: "有文件认不出是哪一集，刷新元数据后再检查")
  }

  static func unmatchedMessage(server: String, noun: String = "这一集") -> String {
    unmatchedText(server: server, noun: noun).joined
  }

  /// 没找到 `noun`、服务器上又有带编号的文件没核对成时的说明。
  static func unverifiedText(server: String, reason: UnverifiedReason, noun: String = "这一集") -> StatusText {
    let detail =
      switch reason {
      case .lookupIncomplete: "有文件还没和 TMDB 核对上，稍后自动重试"
      case .idsDisagree: "有文件的编号和 TMDB 对不上，无法确定是哪一集"
      case .librarySettingsUnreadable: "读不到服务器的媒体库设置，无法核对"
      }
    return StatusText(headline: "\(noun)可能已经入库", detail: detail)
  }

  static func unverifiedMessage(server: String, reason: UnverifiedReason, noun: String = "这一集") -> String {
    unverifiedText(server: server, reason: reason, noun: noun).joined
  }

  static func checkingText(server: String, files: Int) -> StatusText {
    StatusText(headline: files == 0 ? "正在查找其他服务器上的文件" : "正在和 TMDB 核对", detail: "完成后自动更新")
  }

  /// 播放器里找上一集、下一集时：不会自动更新，请用户稍后再试。
  static func checkingQueueMessage(server: String) -> String {
    "还有文件在和 TMDB 核对，稍后再试"
  }

  /// 最新清单的编号冲突优先于先前的试看入库状态。
  var requiresManualConfirmation: Bool {
    if case .uncertain(_, let match) = self { return match.requiresManualConfirmation }
    return false
  }

  /// 编号指向别的剧时，播放器里停下来的说明（写明是哪台服务器）。
  static func identityConflictMessage(server: String) -> String {
    "很可能不是这一集：“\(server)”上这一集的文件编号在 TMDB 属于另一部剧"
  }

  /// 确定能播。
  var isPlayable: Bool {
    if case .playable = self { return true }
    return false
  }

  /// 行头与单集面板都可重查。读不到目录时，不能据此撤销先前的试看入库记录。
  var canRetryLibraryRead: Bool {
    switch self {
    case .failed, .localIndexUnavailable: true
    default: false
    }
  }

  /// 可以为这一集发起试看：服务器上确认没有，或没找到、只是有认不出是哪一集的文件（要先在面板里说明）。
  var allowsTrial: Bool {
    switch self {
    case .notOnServer, .unmatched, .unverified: true
    default: false
    }
  }

  /// 不能确定能播时给用户的说明：一句结论和原因或下一步（单集面板分两层显示）；确定能播时为 nil。
  var statusText: StatusText? {
    switch self {
    case .playable: return nil
    case .cached(let server, let checking):
      return StatusText(
        headline: checking ? "正在核对这一集" : "暂时无法确认这一集",
        detail: checking ? "上次在“\(server)”上找到这一集，正在核对整理记录。" : "上次在“\(server)”上找到这一集，请重新核对整理记录。")
    case .uncertain(let server, let match): return match.statusText(server: server)
    case .notOnServer: return StatusText(headline: Self.notOnServerMessage)
    case .localIndexUnavailable(let state): return StatusText(headline: "暂时无法确认是否入库", detail: state.episodeMessage)
    case .unmatched(let server): return Self.unmatchedText(server: server)
    case .unverified(let server, let reason): return Self.unverifiedText(server: server, reason: reason)
    case .checking(let server, let files): return Self.checkingText(server: server, files: files)
    case .unidentifiable(let reason): return StatusText(headline: "无法确认是哪一集", detail: reason.detail)
    case .failed(let message): return StatusText(headline: "检查失败", detail: message)
    }
  }

  /// 只能显示一句话的地方（播放键提示、读屏、播放器、试看）用的说明，由 `statusText` 两层拼成；
  /// 读取失败和缺编号本来就是一句完整的话，原样用。
  var message: String? {
    switch self {
    case .unidentifiable(let reason): reason.message
    case .localIndexUnavailable(let state): state.episodeMessage
    case .failed(let message): message
    default: statusText?.joined
    }
  }

  static func rememberedFile(_ id: Int, lookups: [ServerEpisodeLookup]) -> (server: String, item: ServerMediaItem)? {
    var preferred: (server: String, item: ServerMediaItem)?
    var order = -1
    for case .loaded(let index) in lookups {
      guard let rank = index.rememberedOrder[id], rank > order,
        let file = index.confirmedEpisodes(tmdbEpisodeID: id).first else { continue }
      order = rank
      preferred = (index.serverName, file)
    }
    return preferred
  }

  /// 已复核的选择优先。其余按服务器顺序看：第一台确定有这一集的服务器为准，排在前面的服务器上只按季号集号对上也让给它（以编号为准）。
  /// 没有确定的，第一台按季号集号对上的为准；都没有时，读取失败（没读全）在前，其次正在核对、这一集缺编号、
  /// 服务器上有认不出或没核对成的文件，都不是才算确认没有。
  static func resolve(_ episode: MoviePilotEpisode, lookups: [ServerEpisodeLookup]) -> EpisodeAvailability {
    guard let id = episode.tmdbEpisodeID else { return .unidentifiable(.missingEpisodeID) }
    if let preferred = rememberedFile(id, lookups: lookups) { return .playable(server: preferred.server) }
    var uncertain: EpisodeAvailability?
    var failure: EpisodeAvailability?
    var unidentifiable: EpisodeAvailability?
    var unmatched: EpisodeAvailability?
    var checking: EpisodeAvailability?
    for lookup in lookups {
      let result = lookup.availability(of: episode)
      switch result {
      case .playable: return result
      case .uncertain(_, let match):
        // 编号指向别的剧的副本排最后，有迹象是别的集（播出日期对不上）的其次：别的副本（这台或别的服务器上）更可信时
        // 以它为准，和起播时实际先试的一致。
        if case .uncertain(_, let current)? = uncertain {
          if match.credibilityRank < current.credibilityRank { uncertain = result }
        } else {
          uncertain = result
        }
      case .failed, .localIndexUnavailable: if failure == nil { failure = result }
      case .checking, .cached: if checking == nil { checking = result }
      case .unidentifiable: if unidentifiable == nil { unidentifiable = result }
      case .unmatched, .unverified: if unmatched == nil { unmatched = result }
      case .notOnServer: break
      }
    }
    return uncertain ?? failure ?? checking ?? unidentifiable ?? unmatched ?? .notOnServer
  }

  /// 能播的这一集在服务器上的文件，和 `resolve` 的选择一致：先找确定有这一集的服务器，
  /// 都没有时用按季号集号对上的文件（编号指向别的剧的不用）。没有文件时为 nil。
  static func serverFile(_ episode: MoviePilotEpisode, lookups: [ServerEpisodeLookup]) -> (server: String, item: ServerMediaItem)? {
    guard let tmdbEpisodeID = episode.tmdbEpisodeID else { return nil }
    let indexes = lookups.compactMap { lookup -> ServerEpisodeIndex? in
      if case .loaded(let index) = lookup { return index }
      return nil
    }
    if let preferred = rememberedFile(tmdbEpisodeID, lookups: lookups) { return preferred }
    for index in indexes {
      if let item = index.confirmedEpisodes(tmdbEpisodeID: tmdbEpisodeID).first { return (index.serverName, item) }
    }
    // 没有确定的文件时，按季集号和日期可信度择优（同档按服务器顺序），
    // 和 `resolve` 选面板代表、起播时先试的一致。
    let candidates = indexes.enumerated().flatMap { server, index in
      index.uncertainEpisodes(tmdbEpisodeID: tmdbEpisodeID).filter { !$0.match.requiresManualConfirmation }.map { (server, $0) }
    }
    return candidates.min { lhs, rhs in
      (lhs.1.match.credibilityRank, lhs.0) < (rhs.1.match.credibilityRank, rhs.0)
    }.map { (indexes[$0.0].serverName, $0.1.item) }
  }
}

/// 清单截断时只确认已检查的整剧副本。单份集列表请求失败不影响同服其他已核实的副本。
nonisolated struct EpisodeCopyCoverage: Equatable, Sendable {
  var searched: Set<String>?
  var failed: Set<String> = []
  var unreadSeasons: [String: Set<ServerEpisodeRead.UnreadSeason>] = [:]

  /// 页外补查只影响指定的这一集。映射已返回时，不能把旧选择带到新条目上。
  struct UnreadSupplement: Equatable, Sendable {
    let season: ServerEpisodeRead.Season
    let episodeID: Int
    let number: Int
    let itemID: String?

    func contains(_ file: EpisodeFileCandidate) -> Bool {
      file.ownerID == season.seriesID && file.episode == episodeID
        && file.item.seasonNumber == season.number && file.item.episodeNumber == number
        && (file.item.episodeSeasonID == nil || season.id == nil || file.item.episodeSeasonID == season.id)
        && season.listed[file.id.itemID] == nil && (itemID == nil || itemID == file.id.itemID)
    }
  }
  var unreadSupplements: [UnreadSupplement] = []

  func missing(_ id: String) -> Bool {
    failed.contains(id) || searched?.contains(id) == false
  }

  func covers(_ item: ServerMediaItem, in copy: String) -> Bool {
    !missing(copy) && unreadSeasons[copy]?.contains { $0.contains(item) } != true
  }
}

nonisolated struct PendingEpisodeFiles: Equatable, Sendable {
  /// 目录尚未核实，沿用的文件只能保存面板草稿。
  var catalogUnavailable = false
  var servers: Set<PlaybackServer.Destination> = []
  var copies: [PlaybackServer.Destination: EpisodeCopyCoverage] = [:]

  func contains(_ file: EpisodeFileCandidate) -> Bool {
    if servers.contains(file.destination) { return true }
    guard let copy = file.ownerID, let coverage = copies[file.destination] else { return false }
    return !coverage.covers(file.item, in: copy)
      || coverage.unreadSupplements.contains { $0.contains(file) }
  }
}

/// 详情页一季的查询结果，都与查询的集一一对应：每集能不能播、能播的集在服务器上的文件时长（秒），
/// 和看到了哪里（0…1，没看或看完了为 nil）。
nonisolated struct EpisodePlaybackLookup: Equatable, Sendable {
  let availability: [EpisodeAvailability]
  let serverRuntimeSeconds: [Double?]
  var watchProgress: [Double?] = []
  var combinedLabels: [String: String] = [:]
  var candidates: [Int: [EpisodeFileCandidate]] = [:]
  var pendingFiles = PendingEpisodeFiles()

  var missingParts: [Int: String] = [:]

  /// 本轮同一服务器尚无结果或读取失败时保留上次的文件，确认缺失或服务器被替换后就不再沿用。
  func keepingPending(from previous: [Int: [EpisodeFileCandidate]]) -> [Int: [EpisodeFileCandidate]] {
    if pendingFiles.catalogUnavailable { return previous }
    guard !pendingFiles.servers.isEmpty || !pendingFiles.copies.isEmpty else { return candidates }
    var result = candidates
    for (id, old) in previous {
      for file in old where pendingFiles.contains(file) {
        if result[id]?.contains(where: { $0.id == file.id }) != true {
          result[id, default: []].append(file)
        }
      }
    }
    return result
  }

  /// 即使已有可播副本，也要让单集面板能重读其他未查全的服务器。
  var incompleteServers: [String] = []
  var canSupplementEpisodes = false

  /// 只在本季的显示编号中说明已核实的覆盖范围。不能把离散集号连成区间。
  static func combinedLabels(
    episodes: [MoviePilotEpisode], files: [(server: String, item: ServerMediaItem)?], lookups: [ServerEpisodeLookup]
  ) -> [String: String] {
    let byServer = lookups.reduce(into: [String: [String: Set<Int>]]()) { result, lookup in
      if case .loaded(let index) = lookup { result[index.serverName] = index.coverageByFile }
    }
    guard byServer.values.contains(where: { !$0.isEmpty }) else { return [:] }
    let numbers = episodeNumbers(in: episodes)
    var result: [String: String] = [:]
    for (episode, file) in zip(episodes, files) {
      guard let file, let ids = byServer[file.server]?[file.item.id] else { continue }
      result[episode.id] = combinedLabel(for: ids, numbers: numbers)
    }
    return result
  }

  static func episodeNumbers(in episodes: [MoviePilotEpisode]) -> [Int: Int] {
    Dictionary(episodes.compactMap { episode -> (Int, Int)? in
      guard let id = episode.tmdbEpisodeID, let number = episode.episodeNumber else { return nil }
      return (id, number)
    }, uniquingKeysWith: { first, _ in first })
  }

  static func combinedLabel(for ids: Set<Int>, numbers: [Int: Int]) -> String? {
    guard ids.count > 1 else { return nil }
    let covered = ids.compactMap { numbers[$0] }.sorted()
    guard let first = covered.first, let last = covered.last, first >= 0,
      covered.count == ids.count, Set(covered).count == ids.count else { return "多集合并" }
    let label = last - first == covered.count - 1
      ? "\(first)–\(last)" : covered.map(String.init).joined(separator: "、")
    return "第 \(label) 集合并"
  }
}

/// 播放队列里一集相对当前服务器的状态。上一集、下一集只在当前服务器上找。
nonisolated enum EpisodeQueueStatus: Equatable, Sendable {
  /// 当前服务器上能播（含只按季号集号对上的，接着播时不打断）
  case playable(ServerMediaItem)
  case supplemental(ServerMediaItem, EpisodeFileJudgement)
  /// 当前服务器上确认没有，第一台有的是 `server`
  case elsewhere(server: String)
  /// 确认哪台服务器上都没有，可以跳过
  case absent
  /// 没找到，`server` 上有认不出（`unverified` 为 nil）或没核对成的文件。继续找，找不到能播的集时再说明。
  case unmatched(server: String, unverified: EpisodeAvailability.UnverifiedReason? = nil)
  /// 无法确认（读取失败、没读全、缺少编号等），不能当作没有而跳过。说明里写明是哪台服务器。
  case unknown(String)

  /// 只看当前服务器就能定下的结果：能播，或当前服务器就无法确认（读取失败时这一集可能就在它上面，别的服务器有也不能说“只在别处”）。
  /// 当前服务器上没有（含有认不出是哪一集的文件）时返回 nil，要再看其他服务器才分得清“在别处”和“哪里都没有”。
  static func onCurrentServer(_ episode: MoviePilotEpisode, lookup: ServerEpisodeLookup) -> EpisodeQueueStatus? {
    if case .loaded(let index) = lookup, let tmdbEpisodeID = episode.tmdbEpisodeID,
      let item = index.playableEpisode(tmdbEpisodeID: tmdbEpisodeID)
    {
      return .playable(item)
    }
    switch lookup.availability(of: episode) {
    case .playable, .uncertain, .notOnServer, .unmatched, .unverified: return nil
    case .localIndexUnavailable(let state): return .unknown(state.episodeMessage)
    case .checking(let server, _), .cached(let server, _): return .unknown(EpisodeAvailability.checkingQueueMessage(server: server))
    case .unidentifiable(let reason): return .unknown(reason.message)
    case .failed(let message): return .unknown(message)
    }
  }

  /// `others` 是其他可播放的服务器，按服务器顺序。
  static func resolve(
    _ episode: MoviePilotEpisode, current: ServerEpisodeLookup, others: [ServerEpisodeLookup]
  ) -> EpisodeQueueStatus {
    if let status = onCurrentServer(episode, lookup: current) { return status }
    switch EpisodeAvailability.resolve(episode, lookups: [current] + others) {
    case .uncertain(let server, let match) where match.requiresManualConfirmation:
      return .unknown(match.queueConflictMessage(server: server))
    case .playable(let server), .uncertain(let server, _): return .elsewhere(server: server)
    case .notOnServer: return .absent
    case .localIndexUnavailable(let state): return .unknown(state.episodeMessage)
    case .unmatched(let server): return .unmatched(server: server)
    case .unverified(let server, let reason): return .unmatched(server: server, unverified: reason)
    case .checking(let server, _), .cached(let server, _): return .unknown(EpisodeAvailability.checkingQueueMessage(server: server))
    case .unidentifiable(let reason): return .unknown(reason.message)
    case .failed(let message): return .unknown(message)
    }
  }
}

/// 队列里一集和它在当前服务器上的条目，以及找到它的那一季的集列表（换到这一集后，再往前后找以它为准）。
nonisolated struct EpisodeQueueEntry: Equatable, Sendable {
  let episode: MoviePilotEpisode
  let item: ServerMediaItem
  let seasonEpisodes: [MoviePilotEpisode]
  var previouslyCovered: Set<Int> = []
  var discProgram: DiscEpisodeProgram?
  var gapFallback: QueuedEpisode.GapFallback?

  func queued(in context: EpisodePlaybackContext) -> QueuedEpisode {
    QueuedEpisode(context: context, episode: episode, seasonEpisodes: seasonEpisodes,
      discProgram: discProgram, previouslyCovered: previouslyCovered, gapFallback: gapFallback)
  }
}

// MARK: - 上一集、下一集

/// 按 MoviePilot 集列表的顺序找上一集、下一集，不用服务器自己的相邻集顺序。
nonisolated enum EpisodeNavigator {
  enum Direction: Sendable {
    case next, previous

    var step: Int { self == .next ? 1 : -1 }
    var noun: String { self == .next ? "下一集" : "上一集" }
  }

  enum Outcome: Equatable, Sendable {
    /// `skippedMissing`：中间跳过了还不在服务器上的集。播完时要重新确认，那几集可能已经入库，该按顺序先播它们。
    case play(EpisodeQueueEntry, skippedMissing: Bool)
    /// 无法确认这一方向的集能不能播（在别的服务器上、读取失败、缺少编号），停下并说明原因。
    case stop(String)
    /// 集列表里还有集，但都还不在媒体服务器上（比如订阅还在下载）。
    case missing
    /// 这一方向已经没有集了。
    case end
  }

  /// 一次最多跨几季：后面几季在服务器上都没有时，不为了找一集把所有季的集列表都读一遍。
  static let maximumSeasonsToScan = 3

  /// 跨季顺序：特别篇（第 0 季）只在季内前后走；正片季按详情页顺序，跳过特别篇。
  static func seasonOrder(_ seasons: [Int], current: Int) -> [Int] {
    guard current != 0 else { return [0] }
    var seen = Set<Int>()
    let order = seasons.filter { $0 != 0 && seen.insert($0).inserted }
    return order.contains(current) ? order : [current]
  }

  /// 一集在列表里的位置：按 TMDB 单集 ID 找，列表在开播后可能变过（前面插入了集）。没有 ID 时只认原来的位置。
  static func position(of episode: MoviePilotEpisode, in list: [MoviePilotEpisode]) -> Int? {
    guard let id = episode.tmdbEpisodeID else {
      return list.indices.contains(episode.index) && list[episode.index] == episode ? episode.index : nil
    }
    return list.firstIndex { $0.tmdbEpisodeID == id }
  }

  /// 正在播的那一季用哪份集列表：重新读到的 `loaded` 里有这一集就用它；没读到（nil），或读到的列表里没有这一集
  /// （MoviePilot 读 TMDB 失败时返回空列表），就用这一集所在的那份——这一集是从那份里选的，前后是哪几集已经知道。
  /// 两份里都没有这一集时返回 nil。
  static func currentSeasonList(_ queued: QueuedEpisode, loaded: [MoviePilotEpisode]?) -> [MoviePilotEpisode]? {
    if let loaded, position(of: queued.episode, in: loaded) != nil { return loaded }
    if position(of: queued.episode, in: queued.seasonEpisodes) != nil { return queued.seasonEpisodes }
    return nil
  }

  /// 从正在播的这一集往前或往后找第一集能在当前服务器上播的（只按季号集号对上的也算）。
  /// - 没有的集跳过，没找到但服务器上有认不出是哪一集的文件的也跳过；和正在播的是同一个文件的（一个文件包含多集）也跳过。
  ///   往后找不到能播的集、又跳过了后一种时，提示在哪台服务器上刷新元数据。
  /// - 只在别的服务器上有、无法确认、集列表读不到或是空的时停下，返回原因，不当作没有而跳过。
  /// - 正在播的那一季重新读不到、或读到的列表里没有这一集时，按这一集所在的那份找（见 `currentSeasonList`）；
  ///   其他季读到空列表时，`loadSeason` 有可信的旧列表就给旧列表，没有就停下。
  /// - `episodeIDsOnServer` 是当前服务器上有文件的集的 TMDB 单集 ID（见 `ServerEpisodeIndex.episodeIDs`）。往前找时，没读过的季里已经不可能有当前服务器上的集，
  ///   就不再读：上一集只决定能不能往回播，停下的原因不显示。往后找不用它，停下时要告诉用户下一集在哪、为什么没接着播。
  static func adjacent(
    _ direction: Direction,
    from queued: QueuedEpisode,
    currentItemID: String,
    episodeIDsOnServer: Set<Int>? = nil,
    currentSeasonOnly: Bool = false,
    loadSeason: (Int) async throws -> [MoviePilotEpisode],
    status: (MoviePilotEpisode) async throws -> EpisodeQueueStatus
  ) async throws -> Outcome {
    let current = queued.episode
    let order = currentSeasonOnly ? [current.seasonNumber] : seasonOrder(queued.context.seasons, current: current.seasonNumber)
    guard var seasonPosition = order.firstIndex(of: current.seasonNumber) else { return .end }
    let loaded: Result<[MoviePilotEpisode], Error>
    do {
      loaded = .success(try await loadSeason(current.seasonNumber))
    } catch let error as CancellationError {
      throw error
    } catch {
      loaded = .failure(error)
    }
    guard var list = currentSeasonList(queued, loaded: try? loaded.get()),
      let currentIndex = position(of: current, in: list)
    else {
      switch loaded {
      case .failure(let error): return .stop(seasonLoadFailure(current.seasonNumber, error))
      case .success(let list) where list.isEmpty: return .stop(seasonUnavailable(current.seasonNumber))
      case .success:
        return .stop(
          "MoviePilot 返回的第 \(current.seasonNumber) 季集列表里没有正在播的这一集，无法确认\(direction.noun)，请重试")
      }
    }
    var seenEpisodeIDs = Set(list.compactMap(\.tmdbEpisodeID))
    let covered = queued.discProgram == nil ? queued.coverage.ids : []
    var remaining = direction == .next ? covered.union(queued.previouslyCovered) : []
    remaining.subtract(list.prefix(through: currentIndex).compactMap(\.tmdbEpisodeID))
    var index = currentIndex + direction.step
    var scannedSeasons = 0
    var skippedMissing = false
    var unmatchedServer: (server: String, unverified: EpisodeAvailability.UnverifiedReason?)?
    while true {
      while list.indices.contains(index) {
        let episode = list[index]
        if let id = episode.tmdbEpisodeID, remaining.remove(id) != nil {
          index += direction.step
          continue
        }
        let decision = try await status(episode)
        switch decision {
        case .playable(let item), .supplemental(let item, _):
          let program = queued.discProgram.flatMap { $0.includes(episode, item: item) ? $0 : nil }
          if item.id == currentItemID && program == nil { break }
          var entry = EpisodeQueueEntry(
            episode: episode, item: item, seasonEpisodes: list, previouslyCovered: remaining, discProgram: program)
          if case .supplemental(_, let judgement) = decision { entry.gapFallback = .adjacent(direction, judgement) }
          return .play(entry, skippedMissing: skippedMissing)
        case .absent:
          skippedMissing = true
        case .unmatched(let server, let unverified):
          skippedMissing = true
          if unmatchedServer == nil { unmatchedServer = (server, unverified) }
        case .elsewhere(let server):
          return .stop("\(direction.noun)在另一台媒体服务器“\(server)”上，请回到详情页选择")
        case .unknown(let message):
          return .stop("无法确认\(direction.noun)：\(message)")
        }
        index += direction.step
      }
      seasonPosition += direction.step
      scannedSeasons += 1
      guard order.indices.contains(seasonPosition), scannedSeasons <= maximumSeasonsToScan else {
        if direction == .next, let unmatchedServer {
          let message =
            unmatchedServer.unverified.map {
              EpisodeAvailability.unverifiedMessage(server: unmatchedServer.server, reason: $0, noun: direction.noun)
            } ?? EpisodeAvailability.unmatchedMessage(server: unmatchedServer.server, noun: direction.noun)
          return .stop(message)
        }
        return skippedMissing ? .missing : .end
      }
      if direction == .previous, let episodeIDsOnServer, episodeIDsOnServer.isSubset(of: seenEpisodeIDs) {
        return skippedMissing ? .missing : .end
      }
      let season = order[seasonPosition]
      do {
        list = try await loadSeason(season)
      } catch let error where !(error is CancellationError) {
        return .stop(seasonLoadFailure(season, error))
      }
      // MoviePilot 在这一季确实没有集和读 TMDB 失败时都返回空列表，分不清；当作没有这一季接着往后找，可能把整季跳过。
      // 有可信的旧列表时 `loadSeason` 已经换成了它，到这里就是没有，停下请用户重试。
      guard !list.isEmpty else { return .stop(seasonUnavailable(season)) }
      seenEpisodeIDs.formUnion(list.compactMap(\.tmdbEpisodeID))
      index = direction == .next ? 0 : list.count - 1
    }
  }

  /// 一季里能在当前服务器上播的集（播放界面的队列面板）。一个文件包含多集时只列第一集。
  static func playableEntries(
    in list: [MoviePilotEpisode], discProgram: DiscEpisodeProgram? = nil,
    status: (MoviePilotEpisode) async throws -> EpisodeQueueStatus
  ) async throws -> [EpisodeQueueEntry] {
    var entries: [EpisodeQueueEntry] = []
    var seenItems = Set<String>()
    for episode in list {
      guard case .playable(let item) = try await status(episode) else { continue }
      let program = discProgram.flatMap { $0.includes(episode, item: item) ? $0 : nil }
      guard seenItems.insert(program?.queueID(episode) ?? item.id).inserted else { continue }
      entries.append(EpisodeQueueEntry(episode: episode, item: item, seasonEpisodes: list, discProgram: program))
    }
    return entries
  }

  /// 下一集还不在服务器上时告诉用户的话。
  static let nextMissingMessage = "下一集还不在媒体服务器上"

  /// 读 MoviePilot 的集列表失败（连不上、会话过期等），附上原因。
  private static func seasonLoadFailure(_ season: Int, _ error: Error) -> String {
    let reason = (error as? LocalizedError)?.errorDescription ?? "请稍后重试"
    return "没能从 MoviePilot 读取第 \(season) 季的集列表：\(reason)"
  }

  /// MoviePilot 返回了空的集列表，又没有可信的旧列表。
  static func seasonUnavailable(_ season: Int) -> String {
    "第 \(season) 季集列表暂不可用，请重试"
  }
}

// MARK: - 剧的「继续播放」

/// 详情页剧的「继续播放」按下做什么：服务器上的观看记录（`PlaybackEpisodeProgress`）按集索引对到 MoviePilot 集列表
/// （默认顺序）里的哪一集。「这份文件是哪一集」只认集索引（`ServerEpisodeIndex`，整理记录、剧集组编号、外部编号反查都在里面），
/// 和集卡片、起播是同一套对应，不另写规则。规则：
/// - 播哪一集以 MoviePilot 集列表为准：能播就直接播（含只按季号集号对上、没有反证的），有反证或还不能播时打开那一集的面板。
/// - 看完的那一集对得上时，下一集按集列表走，不跳集：只有确定不在服务器上的集可以略过（没看过时从最早能播的一集开始），
///   读不到、正在核对、认不出、有反证的集停在那一集；有季的集列表没读到时不跨过那一季。
/// - 对不上集列表（认不出、读不到）但没有反证时继续播：接着看到一半的那份照常接着播；看完的那一集对不上时播服务器上的下一份。
///   对不到集列表的文件，按钮不写集号，不以集列表里某一集的名义播。确定前一集不在服务器上时停在那一集，不跳过去。
/// - 有反证（播出日期对不上、单集编号指向同号以外的集、外部编号指向别的剧）的文件绝不原样播。
/// - 集列表一集都没读到时同样：没有反证就按服务器上接着看的那份播。
nonisolated enum SeriesContinuation {
  /// MoviePilot 一季的集列表（默认顺序）。
  struct Season: Equatable, Sendable {
    let number: Int
    let episodes: [MoviePilotEpisode]
  }

  /// 选服和选集按同一份目录中的位置比较进度，TMDB 单集 ID 本身不代表顺序。
  struct EpisodeOrder {
    let entries: [(episode: MoviePilotEpisode, season: [MoviePilotEpisode])]
    private(set) var positions: [Int: Int] = [:]

    init(_ seasons: [Season]) {
      let ordered = seasons.filter { $0.number > 0 }.sorted { $0.number < $1.number } + seasons.filter { $0.number == 0 }
      entries = ordered.flatMap { season in season.episodes.map { (episode: $0, season: season.episodes) } }
      for (position, entry) in entries.enumerated() {
        if let id = entry.episode.tmdbEpisodeID, positions[id] == nil { positions[id] = position }
      }
    }

    /// 从实际看到的位置只跨过连续的已看集。空缺后面的已看集交给队列，不能直接跳过空缺。
    func completion(from start: Int, covered: Set<Int>) -> (last: Int, laterIDs: Set<Int>) {
      var last = start
      while covered.contains(last + 1) { last += 1 }
      let later = covered.compactMap { $0 > last ? entries[$0].episode.tmdbEpisodeID : nil }
      return (last, Set(later))
    }
  }

  /// 本服同一轮核实过的观看文件。先确定实际看到的起始位置，再合并各份已看文件的覆盖范围。
  struct WatchHistory {
    let original: ServerMediaItem
    let files: [String: ServerEpisodeIndex.WatchedFile]

    init?(original: ServerMediaItem, index: ServerEpisodeIndex?) {
      guard let index, !index.recoveryEvidence.isEmpty else { return nil }
      let history = index.mixedWatchHistory()
      guard history[original.id] != nil else { return nil }
      self.original = original
      self.files = history
    }

    func resolve(in order: EpisodeOrder, missing: () -> Void) -> PlaybackEpisodeProgress.Reached? {
      var copies: [Int: [ServerMediaItem]] = [:]
      var completed: [Int: [ServerEpisodeIndex.WatchedFile]] = [:]
      for record in files.values {
        let file = record.file
        let mapped = record.ids.compactMap { order.positions[$0] }
        if mapped.count < record.ids.count { missing() }
        guard let first = mapped.min(), order.entries[first].episode.seasonNumber > 0 else {
          if file.id == original.id { return nil }
          continue
        }
        copies[first, default: []].append(file)
        if file.watchState.completed {
          for position in mapped where order.entries[position].episode.seasonNumber > 0 {
            completed[position, default: []].append(record)
          }
        }
      }
      func preferred(_ lhs: ServerMediaItem, _ rhs: ServerMediaItem) -> Bool {
        (lhs.id != original.id ? 1 : 0, lhs.id) < (rhs.id != original.id ? 1 : 0, rhs.id)
      }
      func completedFile(at position: Int) -> ServerMediaItem? {
        guard let records = completed[position] else { return nil }
        // 只比较覆盖末尾这一集的完播记录。先排除时间明确更早的副本，缺时间的再按身份打平，
        // 避免三份以上副本混有未知时间时，两两比较的结果取决于遍历顺序。
        let latest = records.compactMap(\.file.watchState.lastPlayedAt).max()
        let candidates = records.filter { $0.file.watchState.lastPlayedAt == nil || $0.file.watchState.lastPlayedAt == latest }
        return candidates.min { lhs, rhs in
          if lhs.confirmed != rhs.confirmed { return lhs.confirmed }
          let lhsDated = lhs.file.watchState.lastPlayedAt != nil
          let rhsDated = rhs.file.watchState.lastPlayedAt != nil
          if lhsDated != rhsDated { return lhsDated }
          return preferred(lhs.file, rhs.file)
        }?.file
      }
      for position in copies.keys.sorted(by: >) {
        guard let files = copies[position] else { continue }
        let dates = completed[position]?.map(\.file.watchState.lastPlayedAt) ?? []
        guard let watched = PlaybackEpisodeProgress.reachedCopy(in: files.sorted(by: preferred), coveringDates: dates)
        else { continue }
        if watched.resumes { return watched }

        // 选服要比较看完最后一集的时间。看完 E01–E05 后再看一份 E03，仍以 E05 的观看记录为准。
        let extent = order.completion(from: position, covered: Set(completed.keys))
        guard let file = completedFile(at: extent.last),
          let id = order.entries[extent.last].episode.tmdbEpisodeID else { return watched }
        return .init(file: file, resumes: false, completion: .init(throughID: id, laterIDs: extent.laterIDs))
      }
      return nil
    }
  }

  enum Choice: Equatable, Sendable {
    /// 按集起播 `episode`（`season` 是它那一季的列表，播放器里能接着播）。`resumeFile`：接着看到一半的那份，起播先试它。
    case play(MoviePilotEpisode, season: [MoviePilotEpisode], resumeFile: ServerMediaItem?, previouslyCovered: Set<Int> = [])
    /// 没看过或全看完：从集列表里最早能播的一集开始。
    case start(MoviePilotEpisode, season: [MoviePilotEpisode])
    /// 打开那一集的面板：还不能播，或有迹象服务器上那份不是这一集。
    case openPanel(MoviePilotEpisode)
    /// 播服务器上的这份（没有反证）。`episode` 是它对上的集列表里的那一集，按钮写那一集的集号；对不到集列表时为 nil，按钮不写集号。
    case playServerFile(ServerMediaItem, resumes: Bool, episode: MoviePilotEpisode?)
    /// 没法确定播哪一集，说明原因。
    case explain(Reason)

    /// 已定位的下一集。已有续播文件或从头重播时不补查其他文件。
    var continuationEpisode: MoviePilotEpisode? {
      switch self {
      case .openPanel(let episode), .play(let episode, _, nil, _): episode
      default: nil
      }
    }

    var targetEpisodeID: Int? {
      switch self {
      case .play(let episode, _, _, _), .start(let episode, _), .openPanel(let episode): episode.tmdbEpisodeID
      case .playServerFile(_, _, let episode): episode?.tmdbEpisodeID
      case .explain: nil
      }
    }
  }

  enum Reason: Equatable, Sendable {
    /// 这份文件有反证（单集编号指向别处、外部编号指向别的剧），又对不到集列表里能播的一集。
    case fileContradicted(ServerMediaItem)
    /// 接下来那一季的集列表没读到，服务器上也没有接着看的那份：不跨过它。
    case seasonListUnreadable
    /// 看完的那一集对不上集列表，服务器上也没有接着看的那份：没法确定下一集。
    case nextUnknown
    /// 读不到读到观看记录的那台服务器上这部剧的集（集索引），服务器上也没有接着看的那份：没法确定下一集。
    case episodesUnreadable
  }

  /// 按需读集列表时一次判断的结果：定下了，或还要先读这几季（都在 `unread` 里）。
  enum Outcome: Equatable, Sendable {
    case decided(Choice?)
    case needs(Set<Int>)
  }

  /// 所有季都读过（读到或读失败）时的结论，见 `decide`。
  static func choose(
    upNext: PlaybackEpisodeProgress.UpNext?, lastWatched: ServerMediaItem?, serverName: String,
    lookups: [ServerEpisodeLookup], seasons: [Season], knownSeasons: [Int], catalogComplete: Bool
  ) -> Choice? {
    let outcome = decide(
      upNext: upNext, lastWatched: lastWatched, serverName: serverName, lookups: lookups, seasons: seasons,
      unread: [], knownSeasons: knownSeasons, catalogComplete: catalogComplete)
    guard case .decided(let choice) = outcome else {
      assertionFailure("没有还没读的季时不会要求再读")
      return nil
    }
    return choice
  }

  /// 按需读集列表时先读的几季（`known` 里的）：接着看的那份那一季（不是接着看到一半的，还有它前面一季，看是不是跳过了
  /// 前一集）；看完的那一集那一季和下一季；没看到一半时还有第一季正片（从头播）。判断还要别的季时再按 `decide` 补读。
  static func seasonsToReadFirst(upNext: PlaybackEpisodeProgress.UpNext?, lastWatched: ServerMediaItem?, known: [Int])
    -> [Int]
  {
    let regular = known.filter { $0 > 0 }.sorted()
    var first: [Int] = []
    func add(_ number: Int?) {
      if let number, known.contains(number), !first.contains(number) { first.append(number) }
    }
    add(upNext?.episode.seasonNumber)
    guard upNext?.resumes != true else { return first }
    if let season = upNext?.episode.seasonNumber { add(regular.last { $0 < season }) }
    if let season = lastWatched?.seasonNumber {
      add(season)
      add(regular.first { $0 > season })
    }
    add(regular.first)
    return first
  }

  /// 补读时离哪一季近的先读：接着看的那份、看完的那一集的季，都没有时第一季正片。
  static func anchorSeason(upNext: PlaybackEpisodeProgress.UpNext?, lastWatched: ServerMediaItem?, known: [Int]) -> Int? {
    upNext?.episode.seasonNumber ?? lastWatched?.seasonNumber ?? known.filter { $0 > 0 }.min()
  }

  /// 补读的顺序：离 `anchor` 近的正片季先读，特别篇最后。
  static func readingOrder(_ numbers: Set<Int>, near anchor: Int?) -> [Int] {
    func key(_ number: Int) -> (Int, Int, Int) { (number == 0 ? 1 : 0, anchor.map { abs(number - $0) } ?? number, number) }
    return numbers.sorted { key($0) < key($1) }
  }

  /// `lookups` 是各台服务器的集索引，`serverName` 是读到观看记录的那台。`seasons` 是读到的集列表；
  /// `knownSeasons` 是应有的、有集的季号（MoviePilot 给的季列表并上详情里的），没读到的季不在 `seasons` 里；
  /// `catalogComplete` 为 false 时 MoviePilot 的季列表没读到，最后一个已知季后面可能还有季。
  /// 集列表一集都没有、服务器上也没有接着看的那份时结论为 nil。
  ///
  /// `unread` 是还没去读的季（不在 `seasons` 里，和读失败的季分开）：判断照常把它们当没读到，但凡结论可能因为它们读到
  /// 而不同（要在里面找一集、要知道集列表读全没有、要跨过它们），就返回 `.needs`，读完再判断一次。所以返回 `.decided`
  /// 时，结论和这些季读到还是读失败都无关，和全部读完再判断的一样。
  static func decide(
    upNext: PlaybackEpisodeProgress.UpNext?, lastWatched: ServerMediaItem?, serverName: String,
    lookups: [ServerEpisodeLookup], seasons: [Season], unread: Set<Int>, knownSeasons: [Int], catalogComplete: Bool,
    orderedWatch: PlaybackEpisodeProgress.Reached? = nil
  ) -> Outcome {
    var needed: Set<Int> = []
    /// 结论要看这几季：还没读的记下来。
    func need<S: Sequence<Int>>(_ numbers: S) { needed.formUnion(numbers.filter(unread.contains)) }
    /// 要找的东西可能在任何一季（单集编号、剧集组编号对到的集）。
    func needAny() { needed.formUnion(unread) }

    func evaluate() -> Choice? {
      let order = EpisodeOrder(seasons)
      let entries = order.entries
      let positions = order.positions
      // 集列表一集都没读到：服务器上有接着看的那份时照常按它走（没有反证就继续播，有反证的说明原因），否则没法决定。
      guard !entries.isEmpty || upNext != nil else {
        needAny()
        return nil
      }
      let loadedSeasons = Set(seasons.map(\.number))
      let missingRegular = Set(knownSeasons.filter { $0 > 0 && !loadedSeasons.contains($0) })
      let listsComplete = catalogComplete && knownSeasons.allSatisfy(loadedSeasons.contains)
      let index = lookups.lazy.compactMap { lookup -> ServerEpisodeIndex? in
        if case .loaded(let index) = lookup, index.serverName == serverName { return index }
        return nil
      }.first

      func availability(_ position: Int) -> EpisodeAvailability {
        EpisodeAvailability.resolve(entries[position].episode, lookups: lookups)
      }
      /// 续播允许按季集号选择，只有明确的身份冲突才要求手选。
      func plays(_ position: Int) -> Bool {
        switch availability(position) {
        case .playable: true
        case .uncertain(_, let match): !match.requiresManualConfirmation
        default: false
        }
      }
      // 当合并文件覆盖 E01、E03，后来又看了 E02 时，仍以同一份进度快照中的已完播文件为准。
      func completedBeyondGap(at anchor: Int) -> Set<Int> {
        guard let index else { return [] }
        var result = Set<Int>()
        for (file, ids) in index.coverageByFile {
          let covered = ids.compactMap { positions[$0] }
          guard !covered.contains(anchor), let first = covered.min(), first < anchor,
            let id = entries[first].episode.tmdbEpisodeID,
            index.confirmed[id]?.contains(where: { $0.id == file && $0.watchState.completed }) == true
          else { continue }
          result.formUnion(covered.filter { $0 > anchor })
        }
        return result
      }
      var remainingCoverage: Set<Int> = []
      func playOrPanel(_ position: Int, resumeFile: ServerMediaItem? = nil) -> Choice {
        let entry = entries[position]
        guard plays(position) else { return .openPanel(entry.episode) }
        return .play(entry.episode, season: entry.season, resumeFile: resumeFile, previouslyCovered: remainingCoverage)
      }
      /// 正片季 `from` 之后、`to` 之前（`from` 为 nil 表示从头，`to` 为 nil 表示到最后）有没有没读到的季。
      func skipsUnreadSeason(after from: Int?, before to: Int?) -> Bool {
        // 季列表没读到：最后一个已知季后面可能还有季。
        if to == nil, !catalogComplete { return true }
        let skipped = missingRegular.filter { season in (from.map { season > $0 } ?? true) && (to.map { season < $0 } ?? true) }
        need(skipped)
        return !skipped.isEmpty
      }

      /// 一份文件在集索引里对到集列表的哪一集。
      enum Placement {
        /// 对上了这些集（确定的，或按季号集号对上、没有反证的；多集文件几集），`candidate`：起播会试这份。
        case placed([Int], candidate: Bool)
        /// 有反证；`position` 是按季号集号或同号对到的那一集（能从别的文件播就播它），对不到时为 nil。
        case contradicted(Int?)
        /// 对不到集列表，也没有反证（认不出、集列表还没有那一集或没读到、集索引读不到）。
        case unplaced
      }
      func place(_ file: ServerMediaItem) -> Placement {
        guard let index else { return unindexed(file) }
        /// 它标着的那一集，按集索引认定的那套编号找（和起播、集卡片一样）：按剧集组整理的用组内编号对到的那一集，
        /// 否则在默认顺序的集列表里按季号集号找。
        func sameNumber(_ file: ServerMediaItem) -> Int? {
          if index.numberingGroups[file.id] != nil {
            guard let id = index.numberedEpisodeIDs[file.id] else { return nil }
            if positions[id] == nil { needAny() }
            return positions[id]
          }
          guard let season = file.seasonNumber, let number = file.episodeNumber else { return nil }
          need([season])
          return entries.firstIndex { $0.episode.seasonNumber == season && $0.episode.episodeNumber == number }
        }
        var confirmedIDs = Set(index.confirmed.compactMap { id, files in files.contains { $0.id == file.id } ? id : nil })
        // 记住其中一集只会提升那一集的优先级，文件仍覆盖本轮清单核实的全部集。
        if !confirmedIDs.isEmpty, let covered = index.coverageByFile[file.id] { confirmedIDs.formUnion(covered) }
        let confirmed = confirmedIDs.compactMap { positions[$0] }
        // 编号对到的集可能在还没读的季里（服务器按别的顺序分季）；集列表读全没有也要读完才知道。
        if confirmed.count < confirmedIDs.count { needAny() }
        if !confirmed.isEmpty { return .placed(confirmed.sorted(), candidate: true) }
        if index.conflictingFileIDs.contains(file.id) { return .contradicted(sameNumber(file)) }
        if !confirmedIDs.isEmpty {
          // 单集编号指向集列表里没有的集。集列表读全了、又有同号的集：编号和那一集的对不上，是反证（播同号那一集，见用户决定
          // 「直接就播 B 上那份第 2 集」）。没有同号的集、或集列表没读全（编号可能在没读到的那一季）：没有反证。
          if listsComplete, let same = sameNumber(file) { return .contradicted(same) }
          return .unplaced
        }
        let matches = index.numberMatches[file.id] ?? [:]
        if matches.keys.contains(where: { positions[$0] == nil }) { needAny() }
        if matches.values.contains(where: \.requiresManualConfirmation) {
          return .contradicted(matches.keys.compactMap { positions[$0] }.min())
        }
        let matched = matches.keys.compactMap { positions[$0] }.sorted()
        guard let first = matched.first, let id = entries[first].episode.tmdbEpisodeID else { return .unplaced }
        return .placed(matched, candidate: index.uncertain[id]?.contains { $0.item.id == file.id } == true)
      }
      /// 读不到集索引时只看文件自己的单集编号找反证：编号不在读全了的集列表里，同季号集号却有别的集，就是对不上
      /// （和有集索引时一样，播同号那一集或打开它的面板）。其他情况照旧当成对不到、没有反证（按服务器上的那份走）。
      func unindexed(_ file: ServerMediaItem) -> Placement {
        guard let id = file.tmdbEpisodeID, positions[id] == nil else { return .unplaced }
        // 编号可能在还没读的季里；集列表读全没有也要读完才知道。
        needAny()
        guard listsComplete, let season = file.seasonNumber, let number = file.episodeNumber,
          let same = entries.firstIndex(where: { $0.episode.seasonNumber == season && $0.episode.episodeNumber == number })
        else { return .unplaced }
        return .contradicted(same)
      }
      /// 有反证的文件：对到的那一集能从别的文件播就播它，否则打开面板；对不到集列表时说明原因。
      func contradicted(_ file: ServerMediaItem, _ position: Int?) -> Choice {
        position.map { playOrPanel($0) } ?? .explain(.fileContradicted(file))
      }
      /// 接着看服务器上对到集列表第 `position` 集的那份：确定前一集不在服务器上时停在那一集，不跳过去。
      func follow(_ position: Int) -> Choice {
        let current = entries[position].episode.seasonNumber
        // 前一集在前面那一季：中间还没读的季读完才知道前一集是哪一集。
        if current > 0 {
          let previous = position > 0 ? max(entries[position - 1].episode.seasonNumber, 0) : 0
          need(unread.filter { $0 > previous && $0 < current })
        }
        if position > 0, (entries[position - 1].episode.seasonNumber > 0) == (current > 0),
          availability(position - 1) == .notOnServer
        {
          return .openPanel(entries[position - 1].episode)
        }
        return playOrPanel(position)
      }
      /// 没看过或全看完时寻找最早能播的文件。媒体库只列出部分文件时仍可开始，不跨过未读取的 TMDB 季。
      func start() -> Choice {
        let regular = entries.indices.filter { entries[$0].episode.seasonNumber > 0 }
        // 正片季一季都没读到（只读到特别篇）：不当成只有特别篇的剧。
        if regular.isEmpty, !missingRegular.isEmpty || !catalogComplete {
          need(missingRegular)
          return .explain(.seasonListUnreadable)
        }
        let pool = regular.isEmpty ? Array(entries.indices) : regular
        var previousSeason: Int?
        for position in pool {
          let season = entries[position].episode.seasonNumber
          if season > 0, season != previousSeason, skipsUnreadSeason(after: previousSeason, before: season) {
            return .explain(.seasonListUnreadable)
          }
          previousSeason = season
          if plays(position) { return .start(entries[position].episode, season: entries[position].season) }
          let entry = entries[position].episode
          switch availability(position) {
          case .notOnServer: continue
          case .failed:
            if let id = entry.tmdbEpisodeID, index?.canStartPastGap(id) == true { continue }
            return .openPanel(entry)
          default: return .openPanel(entry)
          }
        }
        if !regular.isEmpty, skipsUnreadSeason(after: previousSeason, before: nil) { return .explain(.seasonListUnreadable) }
        return .openPanel(entries[pool[0]].episode)
      }

      let reached: PlaybackEpisodeProgress.Reached?
      if let orderedWatch {
        reached = orderedWatch
      } else if let original = upNext?.resumes == true ? upNext?.episode : lastWatched {
        reached = WatchHistory(original: original, index: index)?.resolve(in: order, missing: needAny)
          ?? .init(file: original, resumes: upNext?.resumes == true)
      } else {
        reached = nil
      }
      // 接着看到一半的那份。
      if let reached, reached.resumes {
        let file = reached.file
        switch place(file) {
        case .placed(let covered, let candidate):
          let entry = entries[covered[0]]
          // 显式记住的副本以自己的续播点为准，另一份的旧进度只能用于定位是哪一集。
          if let id = entry.episode.tmdbEpisodeID,
            let selected = EpisodeAvailability.rememberedFile(id, lookups: lookups) {
            return .play(
              entry.episode, season: entry.season, resumeFile: selected.item.watchState.resumes ? selected.item : nil,
              previouslyCovered: Set(completedBeyondGap(at: covered[0]).compactMap { entries[$0].episode.tmdbEpisodeID }))
          }
          // 本人已在这份文件上看到一半。日期只参与首次选片，不用另一份文件替代它的续播点。
          return candidate
            ? .play(entry.episode, season: entry.season, resumeFile: file,
                    previouslyCovered: Set(completedBeyondGap(at: covered[0]).compactMap { entries[$0].episode.tmdbEpisodeID }))
            : .playServerFile(file, resumes: true, episode: entry.episode)
        case .contradicted(let position): return contradicted(file, position)
        case .unplaced: return .playServerFile(file, resumes: true, episode: nil)
        }
      }

      // 接下来播什么由两件独立的事决定，按决策表（下面的 switch，每一格都写明）合起来：
      // 集列表说下一集是哪一集（`ListNext`），服务器上接着看的那份对到集列表的哪一集（`ServerNext`，用到时才算）。
      enum ListNext {
        /// 看完的那一集（正片）对上了，集列表里的下一集是这个位置。
        case episode(Int)
        /// 看完的是特别篇（不是最后一集），集列表里的下一集特别篇是这个位置。
        case special(Int)
        /// 看完了集列表里正片的最后一集，后面没有没读到的季。
        case finished
        /// 看完了特别篇的最后一集。
        case finishedSpecials
        /// 看完的那一集是第 `season` 季的，接下来那一季的集列表没读到。
        case blockedByUnreadSeason(after: Int)
        /// 看完的那一集对不上集列表（`reason` 是没有接着看的那份时的说明）。
        case unknown(Reason)
        /// 没有看完的记录。
        case notWatched
      }
      enum ServerNext {
        case none
        /// 对上了集列表的这个位置（多集文件取第一集）。
        case placed(Int)
        /// 对不到集列表，也没有反证。
        case unplaced(ServerMediaItem)
        /// 有反证；`position` 是按季号集号或同号对到的那一集。
        case contradicted(ServerMediaItem, Int?)
      }

      let listNext: ListNext
      if let watched = reached?.file {
        switch place(watched) {
        case .placed(let covered, _):
          // 离散合并文件中间仍有未看的集。先接上它，后面的已看内容交给播放队列跳过。
          let last: Int
          if let completion = reached?.completion, let position = positions[completion.throughID] {
            last = position
            remainingCoverage = completion.laterIDs
          } else {
            let extent = order.completion(from: covered[0], covered: completedBeyondGap(at: covered[0]).union(covered.dropFirst()))
            last = extent.last
            remainingCoverage = extent.laterIDs
          }
          let current = entries[last].episode.seasonNumber
          let following = last + 1
          if entries.indices.contains(following), (current > 0) == (entries[following].episode.seasonNumber > 0) {
            let season = entries[following].episode.seasonNumber
            if current == 0 {
              listNext = .special(following)
            } else {
              listNext =
                season == current || !skipsUnreadSeason(after: current, before: season)
                ? .episode(following) : .blockedByUnreadSeason(after: current)
            }
          } else if current == 0 {
            listNext = .finishedSpecials
          } else {
            listNext = skipsUnreadSeason(after: current, before: nil) ? .blockedByUnreadSeason(after: current) : .finished
          }
        case .contradicted: listNext = .unknown(.fileContradicted(watched))
        case .unplaced: listNext = .unknown(index == nil ? .episodesUnreadable : .nextUnknown)
        }
      } else {
        listNext = .notWatched
      }

      /// 服务器上接着看的那份对到集列表的哪一集。只在这一行的结论要看它时才算：算它可能要补读别的季（单集编号指向还没读的季）。
      func serverNext() -> ServerNext {
        guard let next = upNext?.episode else { return .none }
        switch place(next) {
        case .placed(let covered, _): return .placed(covered[0])
        case .contradicted(let position): return .contradicted(next, position)
        case .unplaced: return .unplaced(next)
        }
      }

      /// 服务器上接着看的那份对到的是正片。
      func isRegular(_ position: Int) -> Bool { entries[position].episode.seasonNumber > 0 }
      /// 下一季没读到时，第 `season` 季在没读到的那一季后面（跨过了它）。
      func crossesUnreadSeason(after current: Int, toSeason season: Int?) -> Bool {
        guard let season else { return false }
        return season > 0 && season != current && skipsUnreadSeason(after: current, before: season)
      }
      func crossesUnreadSeason(after current: Int, to position: Int?) -> Bool {
        crossesUnreadSeason(after: current, toSeason: position.map { entries[$0].episode.seasonNumber })
      }

      // 决策表：按集列表的结论分行，要看服务器上那份的行再逐格写（不用通配，加了情况编译器会要求补上）。
      switch listNext {
      // 集列表说了下一集：以集列表为准，不看服务器上的那份（也就不为它补读别的季）。
      case .episode(let position):
        return playOrPanel(position)
      // 正片看完：服务器上已有集列表还没更新到的下一集（对不到、没有反证）就播它；否则从头。
      case .finished:
        switch serverNext() {
        case .none: return start()
        case .placed: return start()
        case .unplaced(let file): return .playServerFile(file, resumes: false, episode: nil)
        case .contradicted: return start()
        }
      // 看完特别篇：服务器上接着看的那份对上了正片就按它走（按 TVDB 编号的动漫，正片里的一集可能对到特别篇）；
      // 否则按集列表播下一集特别篇，最后一集特别篇看完从头。
      case .special(let position):
        switch serverNext() {
        case .none: return playOrPanel(position)
        case .placed(let next): return isRegular(next) ? follow(next) : playOrPanel(position)
        case .unplaced: return playOrPanel(position)
        case .contradicted: return playOrPanel(position)
        }
      case .finishedSpecials:
        switch serverNext() {
        case .none: return start()
        case .placed(let next): return isRegular(next) ? follow(next) : start()
        case .unplaced: return start()
        case .contradicted: return start()
        }
      // 下一季没读到：服务器上的那份对不到集列表（可能就在没读到的那一季）就播它；对到的集跨过了没读到的季就说明原因。
      case .blockedByUnreadSeason(let current):
        switch serverNext() {
        case .none: return .explain(.seasonListUnreadable)
        case .placed(let position):
          return crossesUnreadSeason(after: current, to: position) ? .explain(.seasonListUnreadable) : follow(position)
        case .unplaced(let file):
          // 对不到集列表时按服务器上的季号看：标着更后面的季就是跨过了没读到的那一季。
          return crossesUnreadSeason(after: current, toSeason: file.seasonNumber)
            ? .explain(.seasonListUnreadable) : .playServerFile(file, resumes: false, episode: nil)
        case .contradicted(let file, let position):
          return crossesUnreadSeason(after: current, to: position)
            ? .explain(.seasonListUnreadable) : contradicted(file, position)
        }
      // 看完的那一集对不上：没有反证就按服务器上接着看的那份走。
      case .unknown(let reason):
        switch serverNext() {
        case .none: return .explain(reason)
        case .placed(let position): return follow(position)
        case .unplaced(let file): return .playServerFile(file, resumes: false, episode: nil)
        case .contradicted(let file, let position): return contradicted(file, position)
        }
      // 没有看完的记录：服务器上有接着看的那份就按它走，否则从头。
      case .notWatched:
        switch serverNext() {
        case .none: return start()
        case .placed(let position): return follow(position)
        case .unplaced(let file): return .playServerFile(file, resumes: false, episode: nil)
        case .contradicted(let file, let position): return contradicted(file, position)
        }
      }
    }
    let choice = evaluate()
    return needed.isEmpty ? .decided(choice) : .needs(needed)
  }
}
