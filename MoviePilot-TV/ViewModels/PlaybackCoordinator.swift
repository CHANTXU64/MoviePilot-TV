import Combine
import Foundation

/// 刚播完的是哪部片：详情页据此判断要不要重读观看进度（见 `PlaybackCoordinator.watchStateUpdates`）。
nonisolated struct WatchStateChange: Equatable, Sendable {
  /// 不知道是哪部：从后台回来，期间可能在媒体服务器 App 里看过任何片，每个详情页都重读。
  static let unknown = WatchStateChange(tmdbID: nil, itemIDs: [])

  /// 电影或剧的 TMDB 编号（按集播放时是剧的）；不知道时为 nil。
  let tmdbID: Int?
  /// 播的条目和它所属的剧在服务器上的 ID。
  let itemIDs: Set<String>
  /// 条目编号只在所属服务器上有效。回到前台时没有确定的服务器。
  let serverName: String?
  var isManualMark = false

  init(tmdbID: Int?, itemIDs: Set<String>, serverName: String? = nil) {
    self.tmdbID = tmdbID
    self.itemIDs = itemIDs
    self.serverName = serverName
  }

  init(_ item: ServerMediaItem, episode: QueuedEpisode?, serverName: String? = nil) {
    self.serverName = serverName
    let movieTMDB = item.kind == .movie ? item.externalID(for: "tmdb").flatMap { Int($0) } : nil
    tmdbID = episode?.context.tmdbID ?? MediaIdentifier.validNumericIdentifier(movieTMDB)
    itemIDs = Set([item.id, item.seriesID].compactMap { $0 })
  }

  /// 是不是 `tmdbID`（详情页的 TMDB 编号）或 `itemID`（详情页在服务器上找到的条目）这部片。刚播的不知道是哪部
  /// （没有 TMDB 编号的媒体库条目）、详情页没有 TMDB 编号（豆瓣、Bangumi 来源）时都算，宁可多读一次。
  func concerns(tmdbID detailTMDB: Int?, itemID: String?) -> Bool {
    guard let tmdbID, let detailTMDB else { return true }
    if tmdbID == detailTMDB { return true }
    return itemID.map(itemIDs.contains) ?? false
  }
}

/// 应用内播放的入口目标。
indirect enum PlaybackTarget: Equatable {
  /// 本人有 MP 存储读取权且已发现实际 BDMV 结构。即使服务器没有单流条目也可播放。
  case localDisc(DiscInventory, QueuedEpisode?)
  /// 详情页：MoviePilot 媒体库同步表里的条目 ID，可能是别的服务器上的 ID；已在某台服务器上找到时是那台自己的 ID，
  /// `owner` 记为那台（见 `PlaybackCoordinator.locateLibraryItem`）。
  /// 读进度、起播时在各台可播放的服务器上按 `expected`（类型、外部编号）重新找、核对，见 `PlaybackCoordinator.libraryItems`。
  /// `owner` 是条目所属的服务器（不知道时为 nil）：先找它，只在它上面按 ID 兜底。
  case libraryItem(
    itemID: String, expected: LibraryItemExpectation, owner: String? = nil, origin: LibraryItemOrigin = .current)
  /// 已知服务器名称和这台服务器自己的条目 ID，没有身份条件可核对（首页「最近添加」里没有 TMDB 编号、直接播放的条目）。
  /// 已指定文件时设 fileOnly，防止同一个 ID 变成整剧后改播另一集。
  case serverItem(
    serverName: String, itemID: String, destination: PlaybackServer.Destination? = nil, fileOnly: Bool = false)
  /// 详情页这部电影有好几份时指定的那一份。`fallback` 是首屏「播放」自动选定时的原入口，这一份起不来就按它照常找；
  /// 用户在面板里指定的文件或轨道没有它，起不来时说明原因，不换成别的文件。
  case movieFile(MovieFileTarget, fallback: PlaybackTarget?)
  /// 媒体服务器上的一个单集（首页「继续观看」）：严格按用户点的这份文件播，续播点就在它上面。按它所属的整剧
  /// 查 MoviePilot，认出这一集就把队列上下文附加上去（选集、上一集/下一集可用）；认不出时先播原文件，后台查服务器目录。
  /// 不转成按集播放：那道身份门是给「指定了哪一集、没指定文件」的详情页入口用的。
  case serverEpisode(serverName: String, itemID: String, destination: PlaybackServer.Destination? = nil)
  /// 已核对单集，但 MP 没有返回所属剧编号。只播放原文件，不查整剧或建立队列。
  case standaloneEpisode(MediaLibraryServer, ServerMediaItem)
  case libraryVideo(LibraryVideo, pick: EpisodeFilePick? = nil)
  case libraryEpisode(LibraryQueuedEpisode, pick: EpisodeFilePick? = nil)
  /// 详情页（TMDB 来源）的「继续播放」判断按服务器上的这份播（没有反证）。`judgement` 是判断时读到的这份和当成哪一集：
  /// 起播时现读的条目过不了和按集起播同一处复核（`ServerEpisodeIndex.admit`：编号、季号集号、路径变了，或播出日期
  /// 和那一集对不上），之前的判断不算数，不原样播，通知详情页按新数据重新判断（见 `prepare`）。
  case seriesFile(
    serverName: String, judgement: EpisodeFileJudgement, tmdbID: Int,
    destination: PlaybackServer.Destination, episode: MoviePilotEpisode?)
  /// 详情页集列表里的一集，带着它所在那一季的集列表：在各台可播放的服务器上找这一集的文件，见 `EpisodeMatching.swift`。
  /// `accepting`：用户在单集面板看过的说明允许试哪些文件，见 `EpisodeMatchAcceptance`。
  case episode(QueuedEpisode, accepting: EpisodeMatchAcceptance)

  /// 直接指定服务器文件的入口。条目 ID 只在这台服务器上有意义。
  var serverFile: ServerFileRef? {
    switch self {
    case .serverEpisode(let server, let id, _), .serverItem(let server, let id, _, _):
      return ServerFileRef(server: server, itemID: id)
    case .libraryItem, .movieFile, .seriesFile, .episode, .localDisc, .libraryEpisode, .standaloneEpisode, .libraryVideo:
      return nil
    }
  }

  var allowsMovieCopyFallback: Bool {
    switch self {
    case .libraryItem: true
    case .movieFile(let movie, .some): movie.localDisc == nil && movie.pick == nil
    default: false
    }
  }

  var movieFile: MovieFileTarget? {
    if case .movieFile(let movie, _) = self { return movie }
    return nil
  }

  func discExpectation(media: MediaInfo?) -> LibraryItemExpectation? {
    if let movieFile { return movieFile.expected }
    if case .libraryItem(_, let expected, _, _) = self { return expected }
    if let media, media.type == "电影" { return LibraryItemExpectation(media: media) }
    return nil
  }

  /// 连接决定何时补资料。是否给指定文件附加选集队列由播放入口决定。
  func prewarmsItemOnly(on connection: any MediaServerConnection) -> Bool {
    serverFile != nil && connection.filePreparation == .itemOnly
  }

  /// 已定位的条目保留展示时的目标。不能在按下或重新聚焦时用同名新服务器替换。
  var destination: PlaybackServer.Destination? {
    switch self {
    case .serverEpisode(_, _, let destination), .serverItem(_, _, let destination, _): destination
    case .standaloneEpisode(let server, _): server.destination
    case .libraryVideo(let video, _): video.server.destination
    case .libraryEpisode(let entry, _): entry.series.server.destination
    case .seriesFile(_, _, _, let destination, _): destination
    case .episode(let queued, _): queued.intent.candidate?.destination ?? queued.continuationDestination
    // 自动选定的那份所在服务器换了时，仍可按原入口找别的，不能拦下。
    case .movieFile(let movie, let fallback): fallback == nil ? movie.destination : nil
    case .libraryItem, .localDisc: nil
    }
  }

  var libraryOrigin: LibraryItemOrigin {
    switch self {
    case .libraryItem(_, _, _, let origin): origin
    case .movieFile(let movie, _): .server(movie.destination)
    case .standaloneEpisode(let server, _): .server(server.destination)
    case .libraryVideo(let video, _): .server(video.server.destination)
    case .libraryEpisode(let entry, _): .server(entry.series.server.destination)
    case .serverItem, .serverEpisode, .seriesFile, .episode, .localDisc: .current
    }
  }

  var libraryItemRef: MediaServerItemRef? {
    guard case .libraryItem(let id, _, let owner, let origin) = self else { return nil }
    return MediaServerItemRef(itemID: id, server: owner, origin: origin)
  }

  var requiresFile: Bool {
    switch self {
    case .serverItem(_, _, _, let fileOnly): fileOnly
    case .serverEpisode, .seriesFile, .libraryEpisode, .standaloneEpisode, .libraryVideo: true
    case .libraryItem, .movieFile, .episode, .localDisc: false
    }
  }

  var isServerEpisode: Bool {
    if case .serverEpisode = self { return true }
    return false
  }

  /// 服务器上的条目 ID（`libraryItem` 是入库表里的，`serverItem` 是这台服务器的）；单集为 nil。
  var itemID: String? {
    switch self {
    case .libraryItem(let id, _, _, _), .serverItem(_, let id, _, _), .serverEpisode(_, let id, _): id
    case .seriesFile(_, let judgement, _, _, _): judgement.file?.id
    case .movieFile(let movie, _): movie.file.itemID
    case .standaloneEpisode(_, let file): file.id
    case .libraryVideo(let video, _): video.id
    case .libraryEpisode(let entry, _): entry.id
    case .episode, .localDisc: nil
    }
  }
}

/// 按集起播时可以试哪些文件，按用户按下时面板显示的说明给：说明之后情况变了（比如没冲突的那台服务器离线），
/// 播放器报错，用户看到新的说明再决定，不替用户放宽。
nonisolated enum EpisodeMatchAcceptance: Comparable, Sendable {
  /// 卡片和播放键。默认只播确定的文件，缺少可靠单集编号时逐份核对能否按季集号起播。
  case confirmedOnly
  /// 详情页「继续播放」也允许按季集号匹配，日期有偏差的副本排在后面。
  case consistentNumberMatches
  /// 面板说明了“可能不是这一集”：也试只按季号集号对上、编号没有冲突的文件。
  case numberMatches
}

enum PlaybackError: LocalizedError, Equatable {
  case backendTooOld(minimum: String)
  case libraryAccessDenied
  case libraryAccessUnconfirmed
  case disabledInSettings
  case noPlayableServer
  case serverNotSupported(String)
  case moviePilotTooOld(String)
  case unreachable(server: String, transportSecurity: Bool)
  case noServerUser(server: String)
  case notFound
  case episodeUnavailable(String)
  case unsupportedItemType
  case noEpisodes
  case unsupported(PlaybackUnsupported)
  case server(String)

  /// 把播放错误变成给用户看的一句话（引擎自己失败的文案见 `PlaybackFailureMessage`）。
  static func message(for error: Error) -> String {
    (error as? LocalizedError)?.errorDescription ?? PlaybackFailureMessage.preparationFailedGeneric
  }

  var errorDescription: String? {
    switch self {
    case .backendTooOld(let minimum):
      return "应用内播放需要 MoviePilot \(minimum) 及以上版本"
    case .libraryAccessDenied:
      return "当前账号没有媒体库与播放权限，请联系 MoviePilot 管理员开启"
    case .libraryAccessUnconfirmed:
      return "正在确认 MoviePilot 版本和媒体库权限，请稍后再试"
    case .disabledInSettings:
      return "应用内播放已在设置中关闭"
    case .noPlayableServer:
      return "MoviePilot 中没有能在应用内播放的媒体服务器"
    case .moviePilotTooOld(let name):
      return "播放“\(name)”的内容需要 MoviePilot \(InAppPlaybackAvailability.moviePilotMinimumVersion) 及以上版本"
    case .serverNotSupported(let name):
      return "媒体服务器“\(name)”暂不支持应用内播放"
    case .unreachable(let server, true):
      return "无法连接“\(server)”：系统不允许连接 http 域名地址，请为媒体服务器配置 https 地址或内网 IP"
    case .unreachable(let server, false):
      return "无法连接“\(server)”，已尝试 MoviePilot 中配置的内网和外网地址"
    case .noServerUser(let server):
      return "在“\(server)”上没有找到可用的用户"
    case .notFound:
      return "未在媒体服务器中找到该条目，可能 MoviePilot 媒体库同步尚未更新"
    case .episodeUnavailable(let message):
      return message
    case .unsupportedItemType:
      return "应用内播放暂只支持电影和剧集"
    case .noEpisodes:
      return "这部剧在媒体服务器中还没有可播放的剧集"
    case .unsupported(let reason):
      return reason.message
    case .server(let message):
      return message
    }
  }
}

/// 解析完成、可以交给播放器的结果。
struct PreparedPlayback {
  private(set) var connection: any MediaServerConnection
  var isTrailer: Bool { connection is TrailerConnection }

  /// 仅交给播放器的这一份保留当前条目的读取和写回能力。目录、预热和待确认的条目仍须使用有效连接。
  func forPlayback() -> Self {
    stream.primary.payload.disc?.beginPlayback()
    guard let emby = connection as? EmbyServerConnection else { return self }
    var copy = self
    copy.connection = emby.forPlayback()
    return copy
  }
  let stream: PreparedStream
  let transition: PlaybackTransition
  /// 换到普通版本前播的原盘，由会话在换版时带过来。
  var linkedDisc: LinkedDisc?
  /// 在所选版本中的段序号，从 0 开始。单文件、尚未加载列表和按独立条目取流的首段均为 0。
  let partIndex: Int
  /// 原电影或集始终负责队列、记忆和版本菜单。stream 只代表正在播放的文件。
  var item: ServerMediaItem
  let version: PlaybackVersion
  var versionSource: ServerMediaSource { version.source }
  var versionSources: [ServerMediaSource] { version.sources }
  /// 单文件和分段列表尚未返回时，实测记录暂存在当前文件上。
  var unlistedMeasurement: PlaybackPart.Measurement?
  /// 读取服务器之前冻结的待写记录。位置和看完标记必须一起交给播放会话。
  private(set) var pendingUpdate: PlaybackReporter.Update?
  /// 按集播放时有：上一集、下一集从它往前后找。
  var queueContext: PlaybackEpisodeContext?
  var episode: QueuedEpisode? {
    get { if case .moviePilot(let episode) = queueContext { return episode }; return nil }
    set { queueContext = newValue.map(PlaybackEpisodeContext.moviePilot) }
  }
  var libraryEpisode: LibraryQueuedEpisode? {
    if case .library(let entry) = queueContext { return entry }
    return nil
  }
  /// 电影或所属剧的 TMDB 编号。直接播放服务器文件时可能没有队列。
  var workTMDBID: Int?
  /// 取流实际使用的文件所属目标，自动回退时可能与入口不同。
  var playbackDestination: PlaybackServer.Destination?
  /// 起播前在面板里改选的版本和轨道，见 `PlaybackPlan.pick`。
  var pick: EpisodeFilePick?
  /// 详情页带入的电影身份仅用于排除冲突，不授予存储读取权限。
  var discExpectation: LibraryItemExpectation?
  /// MoviePilot 的条目信息（见 `PlaybackMetadataLookup`）；MoviePilot 认不出、查询失败或超时为 nil。
  var moviePilot: PlaybackMetadata?

  init(
    connection: any MediaServerConnection, stream: PreparedStream, episode: QueuedEpisode? = nil,
    moviePilot: PlaybackMetadata? = nil, continuing original: PreparedPlayback? = nil,
    mainVersion: PlaybackVersion? = nil, partIndex: Int = 0, transition: PlaybackTransition = .resume,
    read: PlaybackProgressRead? = nil
  ) {
    self.connection = connection
    self.moviePilot = original?.moviePilot ?? moviePilot
    // 首次播放、原通道重开、故障回切在这里汇合，始终按本次实际播放的版本重建本地时钟。
    var stream = stream
    if stream.discAttempt == nil, stream.version.source.isBluRayFolder, stream.version.isSeparateDisc,
      !stream.item.hasMultipleParts, !stream.isExtra, partIndex == 0 {
      stream.discAttempt = DiscAttempt(independent: true, triedDirectory: false)
    }
    if stream.discAttempt != nil, let read {
      let local = DiscWatchProgress.make(for: stream, on: connection, scope: read.scope,
        episode: original?.episode ?? episode, originalLanguage: self.moviePilot?.originalLanguage)
      stream.discAttempt?.local = local
      if let language = local?.bookmarkLanguage {
        var metadata = self.moviePilot ?? PlaybackMetadata()
        metadata.originalLanguage = language
        self.moviePilot = metadata
      }
    }
    let discOnly = stream.discAttempt?.independent == true
    self.stream = discOnly ? PreparedStream(
      discAttempt: stream.discAttempt, version: stream.version, reporting: .independent(sessionID: nil, capabilities: []),
      primary: stream.primary, fallbacks: stream.fallbacks,
      progressNotice: stream.discAttempt?.local == nil ? "本次不保存观看进度" : "蓝光进度保存在本机") : stream
    if discOnly, case .restore = transition.operation {
      self.transition = transition
    } else if discOnly, case .restart(.sameFile) = transition.operation {
      self.transition = transition
    } else if discOnly, case .item = transition.operation, case .fixed(.carryOver(0)) = transition.start {
      self.transition = transition
    } else if discOnly {
      self.transition = .init(operation: transition.operation, start: .resume(.item))
    } else {
      self.transition = transition
    }
    self.partIndex = partIndex
    version = mainVersion ?? original?.version ?? stream.version
    // 后续段只重取本段的流。首段重新选源后，分卷列表必须按这次响应核对归属。
    if partIndex > 0, let original {
      item = original.item
    } else {
      item = version.resolvedItem
    }
    if stream.primary.payload.disc != nil {
      item.partCount = nil
      item.partList = .unresolved
      item.independentFirstPart = nil
    }
    workTMDBID = original?.workTMDBID
    pick = original?.pick
    discExpectation = original?.discExpectation
    if let entry = original?.libraryEpisode {
      queueContext = .library(entry)
      playbackDestination = original?.playbackDestination
    } else { setEpisodeContext(original?.episode ?? episode) }
    pendingUpdate = read?.pendingUpdate(for: self)
  }

  /// Local 取流时已换到新的服务端会话。普通续播采用清单断点（包括零），
  /// 旧会话尚未确认的写入不能再参与起点计算或首帧前的进度保护。
  mutating func applyManifestResume() {
    guard case .resume = transition.start, resumePolicy == .moviePilotLocal,
      stream.discAttempt == nil, !item.hasMultipleParts, let seconds = stream.manifestResumeSeconds else { return }
    pendingUpdate = nil
    item.applyManifestResume(seconds)
  }

  /// 当前文件的片源在取流后固定。界面和定时上报共用解析结果，实测片长变化时重新判定。
  private final class SegmentCache {
    nonisolated deinit {}
    var result: (duration: Double, segments: [MediaSegment])?
  }
  private let segmentCache = SegmentCache()

  func segments(for duration: Double) -> [MediaSegment] {
    if let cached = segmentCache.result, cached.duration == duration { return cached.segments }
    let segments = MediaSegment.resolve(source: stream.source, duration: duration)
    segmentCache.result = (duration, segments)
    return segments
  }

  /// 起播前在面板里为现在这个文件指定的音轨和字幕。
  var requestedTracks: RequestedTracks {
    guard let id = stream.version.uniqueSourceID else { return .init() }
    return pick?.tracks(
      for: ServerFileRef(server: connection.serverName, itemID: item.id), sourceID: id) ?? .init()
  }

  /// 首选路由的地址；按非地址方式读取时为 nil。播放流程读载荷，测试用它核对起播地址。
  var streamURL: URL? { stream.primary.payload.url }

  /// 播放界面显示的信息：MoviePilot 的为准，缺的项用媒体服务器的。
  var metadata: PlaybackMetadata {
    let value = (moviePilot ?? PlaybackMetadata()).filling(item.metadata)
    guard let listed = libraryEpisode?.file else { return value }
    return value.filling(listed.metadata)
  }

  var titles: (primary: String, secondary: String?) {
    metadata.playerTitles(isEpisode: item.kind == .episode)
  }

  var title: String { PlaybackTitles.singleLine(titles) }

  mutating func setEpisodeContext(_ queued: QueuedEpisode?) {
    episode = queued
    guard let queued, !(connection is DiscLibraryConnection),
      let program = stream.primary.payload.disc?.program(for: stream.version),
      program.includes(queued.episode, item: item) else {
      episode?.discProgram = nil
      return
    }
    episode?.discProgram = program
  }

  var queueItemID: String { episode.flatMap { $0.discProgram?.queueID($0.episode) } ?? item.id }
  var isManualOnly: Bool { episode?.isManualOnly == true }
  var isIndependentDisc: Bool { stream.discAttempt?.independent == true }
  var isTemporary: Bool { isManualOnly || isIndependentDisc }

  var resumePolicy: PlaybackResumePolicy { isIndependentDisc ? .standard : item.resumePolicy }

  var savedPosition: Double {
    if isIndependentDisc { return stream.discAttempt?.local?.resume ?? 0 }
    let remote = currentPartIndex.map { item.parts[$0].position } ?? firstPart?.position
      ?? item.independentFirstPart?.position ?? item.resumePositionSeconds
    if remote == 0, !item.played, let local = stream.discAttempt?.local,
      let resume = local.resume, (item.lastPlayedAt ?? .distantPast) < (local.updatedAt ?? .distantPast) { return resume }
    return remote
  }

  var resumePosition: Double? {
    return PlaybackResumePolicy.resumePosition(
      positionSeconds: savedPosition, durationSeconds: durationSeconds(playerSeconds: nil), policy: resumePolicy)
  }

  /// 片长优先采用本次实测，其次是同一片源上次的实测，最后才看服务器声明。
  /// 首段取流缺片长时查所选版本，后续段查本段列表。条目估值只用于允许回退的文件。
  /// 原文件重试保留原落点，自动换版时舍弃主条目估值，按目标文件重算。
  func measurement(playerSeconds: Double?) -> PlaybackPart.Measurement? {
    let sourceID = stream.version.uniqueSourceID
    if let measured = PlaybackPart.Measurement(playerSeconds, sourceID: sourceID) { return measured }
    if let index = currentPartIndex { return item.parts[index].selectedMeasurement }
    return unlistedMeasurement?.matching(sourceID)
  }

  var pendingFileDuration: Double? { measurement(playerSeconds: nil)?.seconds }

  /// 首段取流可能只返回文件信息。起点只按实测或明确的片源片长裁剪，不能用主条目的估算片长。
  var sourceDuration: Double? {
    pendingFileDuration ?? declaredSourceDuration
  }

  private var declaredSourceDuration: Double? {
    if let disc = stream.primary.payload.disc { return disc.durationSeconds }
    return PlaybackDuration.seconds(player: nil, source: stream.source.runtimeSeconds, item: isAdditionalPart ? nil : version.fileDuration)
  }

  private var declaredFileDuration: Double? {
    if isAdditionalPart { return stream.version.declaredDuration }
    let fallback: Double? = switch version.firstFile {
    case .primary: version.fallbackDuration
    case .independent: versionSource.isOpticalDisc ? version.fallbackDuration : stream.version.fallbackDuration
    }
    return PlaybackDuration.seconds(player: nil, source: declaredSourceDuration, item: fallback)
  }

  var selectedFileSource: PlaybackPart.Source {
    .selected(id: stream.version.uniqueSourceID, duration: declaredFileDuration)
  }

  func durationSeconds(playerSeconds: Double?) -> Double? {
    PlaybackDuration.seconds(player: playerSeconds, source: pendingFileDuration, item: declaredFileDuration)
  }
}

/// 播放界面的队列（上一集、下一集、同季列表）从这里取数据。
@MainActor
protocol EpisodeQueueProviding: AnyObject {
  /// `refresh` 时先重新读当前服务器上这部剧的集和当前季的集列表（播完一集要接着播时），不沿用缓存。
  func adjacentEpisode(
    _ direction: EpisodeNavigator.Direction, from playback: PreparedPlayback, refresh: Bool
  ) async throws -> EpisodeNavigator.Outcome
  func playableEpisodes(inSeason season: Int, from playback: PreparedPlayback) async throws -> [EpisodeQueueEntry]
  func queueDirectory(_ series: LibrarySeries, refresh: Bool) async throws -> LibraryEpisodeDirectory
}

/// `SessionScope` 统一管理应用内播放。换账号、有效权限变化或登出时，拆除作用域会取消解析并停止播放。
/// 这里协调起播、切集、切版本和详情页读取。连接和单集匹配分别交给 `PlaybackServerPool`、`EpisodeResolver`。
@MainActor
final class PlaybackCoordinator: ObservableObject, EpisodeQueueProviding {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  struct Failure: Identifiable, Equatable {
    let id = UUID()
    let message: String
    /// 有值时失败弹窗提供「跳转媒体库」。
    var libraryAppURL: URL? = nil
    fileprivate var retry: DiscRetry?
    var canRetry: Bool { retry != nil }
  }

  /// 只重做已确定目标的读盘准备，不能再次调用页面上的选片逻辑。
  fileprivate struct DiscRetry: Equatable {
    let target: PlaybackTarget
    let media: MediaInfo?
    let request: DiscRequest?
    let localDisc: LocalWatchPositions.Context?

    func retryableError(_ error: Error) -> Error? {
      let local: Bool
      if case .localDisc = target { local = true } else { local = false }
      guard local || request != nil || localDisc != nil || target.movieFile?.localDisc != nil || error is DiscError
      else { return nil }
      // MP 的目录接口会直接抛出 APIError。限流只提供手动重试，不进入读盘的自动重连循环。
      if DiscError.sanitized(error) == .http(429) { return DiscError.http(429) }
      switch error {
      case DiscError.probeTimeout, DiscError.seriesUnavailable, DiscError.incompleteSearch,
        DiscError.http(500), DiscError.http(408), PlaybackError.unreachable(_, false): return error
      default: return DiscError.canRetryRead(error) || MoviePilotDiscLocator.temporaryCheckFailure(error) ? error : nil
      }
    }
  }

  enum Phase {
    case idle
    case resolving(Task<Void, Never>)
    case playing(PlaybackSession)
    /// 查链接时先显示已知的失败原因，仍可返回或换片。弹窗出现后独占到退场。
    case resolvingFailureLink(message: String, task: Task<Void, Never>)
    case failed(Failure)
  }

  /// 换集或换版本的结果，交给播放界面提示。
  enum SwitchResult {
    case switched
    case failed(String)
    /// 期间播放已结束或账号已切换。
    case discarded
  }

  /// 起播前最多等这么久，让上一次播放的停止上报和进度写回先发完，续播才读得到刚保存的位置。
  /// 服务器连不上时不会一直停在起播前的黑屏上。
  static let pendingReportWait: Duration = .seconds(5)
  /// 「继续播放」判断之后这份文件的信息变了（编号、季号集号或播出日期），起播前复核不过时提示用户按新数据重新判断。
  static let seriesFileChangedMessage = "媒体服务器上这份文件的信息刚变过（编号、季号集号或播出日期），已重新核对接着看哪一集，请再按一次播放"

  /// 一次被接受的播放请求只呈现一次。解析、确认绑定、自动换版和最终报错共享这个身份。
  struct Presentation: Identifiable {
    let id = UUID()
    var trial: (offer: TrialStreamClient.Offer, metadata: PlaybackMetadata)? = nil

    func log(_ event: String) {
      Logger.info("[Playback] 起播界面 \(id.uuidString.prefix(8)) \(event)")
    }
  }

  private(set) var presentation: Presentation?
  @Published private(set) var phase: Phase = .idle {
    didSet {
      if case .idle = phase { presentation = nil }
    }
  }

  var resolvingFailureMessage: String? {
    guard case .resolvingFailureLink(let message, _) = phase else { return nil }
    return message
  }

  var failure: Failure? {
    guard case .failed(let failure) = phase else { return nil }
    return failure
  }

  /// 等全屏界面退场再读取弹窗选择，允许按钮回调晚于弹窗关闭。
  private var pendingLibraryURL: (() -> URL?)?

  /// 播放结束时的说明（比如下一集在另一台服务器上），不是错误。
  @Published var notice: Failure?

  private var scope: PlaybackScope { serverPool.scope }
  var discPicker: DiscPicker { scope.discPicker }
  var discSearch: DiscSearchStore { scope.discSearch }

  var offersDiscSearch: Bool {
    guard allowsPlayback, let api = scope.apiService else { return false }
    return discSearch.offersSearch(api)
  }

  /// 设置只决定有没有查找按钮，已经知道的盘照常显示和播放。
  private var discReader: APIService? {
    guard allowsPlayback, let api = scope.apiService, api.canOfferDiscSearch else { return nil }
    return api
  }

  /// 浏览时只查询本片的整理记录。整剧各季复用同一批记录，目录访问留到用户查找或播放时。
  func loadDiscHints(for media: MediaInfo, season: Int? = nil, group: String? = nil) async {
    guard let api = discReader, discSearch.hasMoviePilotLibrary,
      let work = DiscWork(media, season: season, group: group), !work.ids.isEmpty else { return }
    for title in work.titles.prefix(2) {
      guard !Task.isCancelled, discReader != nil, discSearch.hasMoviePilotLibrary else { return }
      _ = try? await scope.discHints.value(for: title, validate: { try self.scope.check() }) {
        let requestedAt = self.scope.now()
        let page = try await api.readingTransferHistory {
          try await $0.transferHistoryPage(DiscHistory.Page.self, page: 1, count: 100, title: title, status: true)
        }
        if page.list.isEmpty, let total = page.total, total != 0 { throw DiscError.incompleteSearch }
        let partial = page.total.map { $0 != page.list.count } ?? (page.list.count >= 100)
        return (requestedAt, page.list.compactMap(DiscSearchStore.Record.init), partial)
      }
    }
  }

  func cachedDiscs(for media: MediaInfo, season: Int? = nil, group: String? = nil) -> DiscInventory? {
    guard let api = discReader, let work = DiscWork(media, season: season, group: group) else { return nil }
    // 只用比最近一次完整查找更新的线索。早发晚到的记录不能恢复已排除的盘，也不影响其他季。
    let checkedAt = scope.discInventories.cachedValue(for: work, allowExpired: true)?.checkedAt
    let hints = work.titles.compactMap { scope.discHints.cachedValue(for: $0, allowExpired: true) }
      .filter { $0.requestedAt > (checkedAt ?? .distantPast) }
    let incomplete = hints.contains(where: \.partial) || hints.count < work.titles.count
    return discSearch.candidates(work, api: api, hints: hints.flatMap(\.records), incomplete: incomplete)
  }

  private var apiService: APIService? { scope.apiService }
  /// 所有播放会话共用的上报队列：上一次播放的写回不会晚于下一次播放的上报和写回。
  private let reporter: PlaybackReporter
  private let serverPool: PlaybackServerPool
  private let episodeResolver: EpisodeResolver
  /// 起播缓存由播放流程持有，卡片停留时间由同一会话的焦点任务管理。
  private let prewarm: PlaybackPrewarmStore
  private let cardFocus: LibraryCardFocusScheduler
  /// 播放写回、集索引刷新后作废预热；换账号随协调器一起拆除。
  private var prewarmCancellables: [AnyCancellable] = []

  /// 一轮补查结束时发出这部剧的 TMDB 编号（集索引已作废，结果在本机缓存里），详情页据此重读播放状态：
  /// 查到的集变成能播，“正在核对”的集按查完的结果显示。
  var evidenceUpdates: PassthroughSubject<Int, Never> { episodeResolver.evidenceUpdates }
  /// 这部剧（TMDB 编号）的集索引刚强制重读完（集列表行按了重试、试看提交前复查）：详情页的「继续播放」按新的集索引重算。
  /// 和 `evidenceUpdates`（补查一轮结束）分开：等补查结束的地方不会被它提前叫醒。
  var episodeIndexRefreshes: PassthroughSubject<Int, Never> { episodeResolver.episodeIndexRefreshes }
  var continuationInvalidations: PassthroughSubject<EpisodeResolver.ContinuationInvalidation, Never> {
    episodeResolver.continuationInvalidations
  }
  /// 一次播放结束、观看进度写回发完（最多等 `pendingReportWait`）后发出刚播的是哪部（见 `WatchStateChange`）：
  /// 集索引已作废，这部片的详情页据此重读每集的已播放进度和「继续播放」，别的详情页不动。
  /// 从后台回到前台时也发一次 `WatchStateChange.unknown`，每个详情页都重读。
  let watchStateUpdates = PassthroughSubject<WatchStateChange, Never>()
  /// 观看进度马上要变（播放器刚关、刚回到前台），`watchStateUpdates` 稍后才发：详情页据此先作废旧的「继续播放」结论，
  /// 这段时间按「播放」时等新结论，不按旧的播。
  let watchStateChanging = PassthroughSubject<WatchStateChange, Never>()
  private var watchStateRefreshTask: Task<Void, Never>?
  /// 当前这轮进度写回尚未发完 `watchStateUpdates` 时，供浏览分页等调用方等待。
  private var watchStateSettle: SharedResult<Void>?
  /// 手动写入可能与播放器退出后的刷新重叠。两个等待条件独立，不能提前放行起播或分页。
  private var manualWatchMarks: [UUID: WatchStateChange] = [:]
  private var manualWatchSettle: SharedResult<Void>?
  /// 结束了、还没发出 `watchStateUpdates` 的播放（见 `refreshWatchStateAfterReports`）。
  private var pendingWatchStateChanges: [WatchStateChange] = []
  /// App 进过后台、还没重读观看进度（见 `refreshWatchStateAfterReturningToForeground`）。
  private var returnsFromBackground = false
  /// App 在后台。
  private var isInBackground = false
  /// 设置页「播放」里的应用内播放开关。
  private let isEnabledInSettings: () -> Bool
  private let movieFilesWait: Duration
  /// 面板可以边读边选，补全文件和轨道的时限不影响首屏和实际起播。
  private let panelReadTimeout: Duration

  init(
    apiService: APIService, mediaServerSession: URLSession = MediaServerHTTP.sharedSession,
    isEnabledInSettings: @escaping () -> Bool = { PlaybackPreferences.isInAppPlaybackEnabled },
    tmdbDirectory: any TmdbEpisodeDirectory = TmdbLookupStore.shared,
    lookupRoundBudget: Duration = TmdbEpisodeEvidence.roundBudget,
    // 多等几秒：重查间隔按 `now()` 从一轮开始算，到点时不能刚好被它挡住。
    lookupRetryDelay: Duration = .seconds(EpisodeResolver.lookupRoundRetryInterval + 5),
    prewarmTiming: PlaybackPrewarmTiming = PlaybackPrewarmTiming(), movieFilesWait: Duration = .seconds(10),
    panelReadTimeout: Duration = .seconds(30), serverReadTimeout: Duration = .seconds(10),
    now: @escaping () -> Date = Date.init
  ) {
    self.movieFilesWait = movieFilesWait
    self.panelReadTimeout = panelReadTimeout
    self.isEnabledInSettings = isEnabledInSettings
    let pool = PlaybackServerPool(apiService: apiService, mediaServerSession: mediaServerSession, now: now)
    serverPool = pool
    reporter = PlaybackReporter(scope: pool.scope)
    episodeResolver = EpisodeResolver(
      serverPool: pool, reporter: reporter, tmdbDirectory: tmdbDirectory,
      lookupRoundBudget: lookupRoundBudget, serverReadTimeout: serverReadTimeout, lookupRetryDelay: lookupRetryDelay, now: now)
    let prewarmStore = PlaybackPrewarmStore(
      scope: pool.scope, serverPool: pool, timing: prewarmTiming, now: now)
    prewarm = prewarmStore
    cardFocus = LibraryCardFocusScheduler(timing: prewarmTiming)
    pool.activeConnection = { [weak self] in self?.session?.playback.connection }
    pool.reporter = reporter
    pool.onAccessChange = { [weak self] in self?.invalidateLibraryReads() }
    prewarmCancellables = [
      watchStateUpdates.sink { [weak prewarmStore] in prewarmStore?.invalidate(for: $0) },
      episodeResolver.episodeIndexRefreshes.merge(with: episodeResolver.continuationInvalidations.map(\.series))
        .sink { [weak prewarmStore] _ in prewarmStore?.invalidate() },
    ]
  }

  var resolvingTask: Task<Void, Never>? {
    guard case .resolving(let task) = phase else { return nil }
    return task
  }

  var session: PlaybackSession? {
    guard case .playing(let session) = phase else { return nil }
    return session
  }

  // 试看复用同一个全屏呈现和焦点交接，不创建媒体库会话。
  func playTrial(_ offer: TrialStreamClient.Offer, metadata: PlaybackMetadata) {
    guard !isBusy, scope.canContinue, let apiService,
      apiService.isSessionUnchanged(from: offer.snapshot),
      apiService.sessionScope.episodeTrial.streamOffer(offer.key) == offer else { return }
    cardFocus.cancel()
    dismissPlayback()
    objectWillChange.send()
    presentation = Presentation(trial: (offer, metadata))
  }

  var trialAPI: APIService? { scope.apiService }

  var isBusy: Bool {
    if presentation?.trial != nil { return true }
    return switch phase {
    case .idle, .resolvingFailureLink: false
    case .failed: presentation != nil
    case .resolving, .playing: true
    }
  }

  func dismissFailure(_ id: UUID, wantsLibrary: @escaping () -> Bool = { false }) {
    guard let failure, failure.id == id else { return }
    if let url = failure.libraryAppURL {
      pendingLibraryURL = { wantsLibrary() ? url : nil }
    }
    phase = .idle
  }

  func retryDiscPreparation(_ id: UUID) {
    guard let failure, failure.id == id, let retry = failure.retry, presentation != nil else { return }
    guard scope.canContinue else { phase = .idle; return }
    resolve(media: retry.media, prewarmRequest: nil, requested: .now, discRequest: retry.request,
      localDisc: retry.localDisc) { retry.target }
  }

  func takeLibraryURLAfterDismissal() -> URL? {
    defer { pendingLibraryURL = nil }
    guard scope.canContinue, canOpenMediaLibrary else { return nil }
    return pendingLibraryURL?()
  }

  #if TESTING
    var onFailurePromptForTesting: ((PlaybackFailurePrompt, @escaping () -> Void) -> Void)?
    var isResolving: Bool { resolvingTask != nil }
    var resolveTaskForTesting: Task<Void, Never>? { resolvingTask }
    var switchTaskForTesting: Task<Void, Never>? { session?.switchTask }
    var versionFailureTaskForTesting: Task<Void, Never>? {
      guard case .resolvingFailureLink(_, let task) = phase else { return nil }
      return task
    }
    var reporterForTesting: PlaybackReporter { reporter }
    var episodeResolverForTesting: EpisodeResolver { episodeResolver }
    var serverPoolForTesting: PlaybackServerPool { serverPool }
    /// 这张卡现在的预热状态（只读）：测试用来等预热完成、确认在途或失败后没有缓存。
    func prewarmStateForTesting(_ target: PlaybackTarget) -> PlaybackPrewarmState? {
      prewarm.request(for: target, requested: .now).state
    }
    /// 聚焦任务尚未结束（包括计时和等待加载）。
    var hasPendingPrewarmFocusForTesting: Bool { cardFocus.hasPendingFocus }
    /// 按下播放后是否已经在等预热的共享加载：测试用来确认起播进入了等待，而不是靠固定等待。
    var isWaitingForPrewarmForTesting: Bool { prewarm.resolvingWaitersForTesting > 0 }
  #endif

  var canOpenMediaLibrary: Bool { apiService?.playbackAvailability.canReadMediaRows == true }

  private var allowsPlayback: Bool {
    apiService?.playbackAvailability.isEnabled(userEnabled: isEnabledInSettings()) == true
  }

  /// 只采纳本人连接上核对过的电影原盘路径。中转没有提供本地路径时，仍按作品查找。
  private func mappedMovieRoots(_ target: PlaybackTarget?, work: DiscWork, settings: DiscSettings) async throws -> [DiscPath] {
    guard work.season == nil, let target, let id = target.itemID, !settings.mappings.isEmpty else { return [] }
    let owner = target.movieFile?.file.server ?? target.libraryItemRef?.server ?? target.serverFile?.server
    let destination: PlaybackServer.Destination?
    if case .server(let owner) = target.libraryOrigin { destination = owner }
    else { destination = target.destination }
    return try await serverPool.withCatalog { catalog in
      let name: String
      if let owner { name = owner }
      else {
        guard target.libraryItemRef != nil, catalog.playable.count == 1, let only = catalog.playable.first,
          catalog.itemIDPolicy(on: only.name, owner: nil, origin: target.libraryOrigin) == .single else { return [] }
        name = only.name
      }
      guard settings.mappings.contains(where: { $0.server == name }) else { return [] }
      let server = try catalog.serverForDirectItem(named: name, destination: destination)
      guard server.access == .embyDirect else { return [] }
      return try await self.serverPool.withConnection(to: server) { connection in
        guard let emby = connection as? EmbyServerConnection,
          let item = try await self.serverPool.currentItem(id, on: emby), item.id == id, item.kind == .movie,
          !item.discMetadata.denied, let ids = item.discMetadata.identities(item.externalIDs), work.matchesMovie(ids)
        else { return [] }
        let paths = try await emby.movieDiscRoots(for: item)
        return try paths.filter { settings.hasMapping(for: $0, server: name) }
          .map { try settings.mapped($0, server: name) }.sorted { $0.value < $1.value }
      }
    }
  }

  func searchDiscs(for media: MediaInfo, season: Int? = nil, group: String? = nil,
    forceRefresh: Bool = true, movieTarget: PlaybackTarget? = nil) async throws -> DiscInventory {
    guard allowsPlayback, let api = scope.apiService, api.canOfferDiscSearch,
      let work = DiscWork(media, season: season, group: group) else { throw DiscError.unavailable }
    let result = try await scope.discInventories.value(for: work, forceRefresh: forceRefresh,
      validate: { try self.scope.check() }) {
      let inventory = try await MoviePilotDiscLocator.inventory(work, scope: self.scope) { settings in
        try await self.mappedMovieRoots(movieTarget, work: work, settings: settings)
      }
      return (self.scope.now(), inventory)
    }.result
    try scope.check()
    guard allowsPlayback, api.canReadDiscs else { throw DiscError.unavailable }
    scope.discSearch.remember(result, api: api)
    guard !result.entries.isEmpty else { throw result.partial ? DiscError.incompleteSearch : DiscError.missing }
    return result
  }

  /// 目录快捷填入只列出本人能浏览的库，不通过管理员代读。
  func movieDiscDirectories() async throws -> [DiscPath] {
    try await withPlaybackAccess {
      guard let api = self.apiService, api.canReadLocalDisc else { return [] }
      let libraries = try await api.discLibraries()
      return api.canReadLocalDisc ? DiscSettings.directoryChoices(libraries) : []
    }
  }

  /// 手输目录只检查这一张盘，不能把它当作整部电影的完整查找结果。
  func checkMovieDisc(_ root: DiscPath, for media: MediaInfo) async throws -> DiscInventory {
    guard let api = scope.apiService, api.canOfferDiscSearch, let work = DiscWork(media) else { throw DiscError.unavailable }
    let found = try await withPlaybackAccess {
      try await MoviePilotDiscLocator.inventory(work, scope: self.scope, enteredRoot: root)
    }
    try Task.checkCancellation()
    guard api.canReadDiscs else { throw DiscError.unavailable }
    discSearch.remember(found, api: api, addingFolder: true)
    return found
  }

  /// 单集面板里从本人媒体库的这一集查找。只列出找到的盘，不起播。集号和详情页一致时按这一季记住，下次打开面板直接列出。
  func searchDiscs(from target: PlaybackTarget, media: MediaInfo) async throws -> PanelDiscs {
    guard let api = scope.apiService, api.canOfferDiscSearch, case .episode(let queued, let acceptance) = target
    else { throw DiscError.unavailable }
    let found = try await withPlaybackAccess {
      var failures: [String: MediaServerError] = [:]
      let plan = try await self.serverPool.withCatalog(policy: .preparation) { catalog in
        try await self.episodeResolver.prepareEpisode(
          queued, accepting: acceptance, catalog: catalog, findDisc: true, certificateFailures: &failures)
      }
      return try await VerifiedPlaybackTarget.searchEpisode(
        plan.selection.version, connection: plan.connection, scope: self.scope, queued: plan.episode ?? queued)
    }
    guard let work = DiscWork(media, season: queued.episode.seasonNumber, group: queued.context.episodeGroup) ?? found.work
    else { throw DiscError.unavailable }
    var result = PanelDiscs(
      inventory: DiscInventory(work: found.work ?? work, entries: found.entries, partial: found.partial),
      entries: found.entries, requiredTarget: DiscEpisodeFile(queued), directRoots: found.directRoots)
    if let season = found.season {
      // 和按详情页查找的结果一起记，之前读到的整理记录不能再补回这次已排除的盘。
      let inventory = DiscInventory(work: work, entries: season.entries, partial: season.partial)
      _ = try await scope.discInventories.value(for: work, forceRefresh: true, validate: { try self.scope.check() }) {
        (self.scope.now(), inventory)
      }
      discSearch.remember(inventory, api: api)
      if found.directRoots.isEmpty { result = PanelDiscs(inventory: inventory, entries: found.entries) }
    }
    guard !found.entries.isEmpty else { throw found.partial ? DiscError.incompleteSearch : DiscError.missing }
    return result
  }

  /// 面板打开时默认选中的盘：上次选的，或唯一一张已核对是同一部的。
  func defaultDisc(in discs: PanelDiscs, episode: MoviePilotEpisode?) -> DiscInventory.Entry? {
    if let api = scope.apiService, let saved = discSearch.preferred(in: discs.inventory, episode: episode, api: api)?.entry,
      discs.entries.contains(saved) { return saved }
    return discs.inventory.soleCandidate(in: discs.entries)
  }

  private func prepareLocal(_ inventory: DiscInventory, episode: QueuedEpisode?, media: MediaInfo?,
    read: PlaybackProgressRead) async throws -> PreparedPlayback {
    let connection = try DiscLibraryConnection(scope: scope, inventory: inventory)
    let plan = try await connection.plan(for: episode, media: media)
    let playback = try await plan.prepareStream(using: read)
    if let resume = inventory.resume {
      guard let local = playback.stream.discAttempt?.local, local.server == resume.partition,
        local.key == resume.key, local.resume != nil else { throw DiscError.changed }
    }
    return playback
  }

  private func checkPlaybackAccess() throws {
    guard let availability = apiService?.playbackAvailability else { throw CancellationError() }
    if availability.isLibraryPermissionDenied { throw PlaybackError.libraryAccessDenied }
    guard availability.isVersionSupported else { throw PlaybackError.backendTooOld(minimum: availability.minimumVersion) }
    guard availability.allowsLibraryAccess else { throw PlaybackError.libraryAccessUnconfirmed }
    guard isEnabledInSettings() else { throw PlaybackError.disabledInSettings }
  }

  /// 准备文件、选集期间后端可能降级，返回的目标也要符合当前账号的播放条件。
  private func withPlaybackAccess<T>(_ body: () async throws -> T) async throws -> T {
    try await scope.run {
      try checkPlaybackAccess()
      let result = try await body()
      try checkPlaybackAccess()
      return result
    }
  }

  func backendChanged(from old: BackendVersion, to new: BackendVersion) {
    let minimum = InAppPlaybackAvailability.moviePilotMinimumVersion
    if type(of: old.endpoints) != type(of: new.endpoints) || old.supportsReading(minimum) != new.supportsReading(minimum) {
      invalidateItemDetails()
    }
  }

  /// 设置页撤下服务器之前，先让已经排队的停止上报按原账号和绑定完成。
  var isFinishingPlayback: Bool { reporter.hasPendingFinish }

  func waitForPlaybackFinish() async {
    if reporter.hasPendingFinish { await reporter.waitForQueued() }
  }

  /// 刚退出播放器时，迟到的 Stop 和自动完播不能覆盖用户手动选择的状态。
  func waitForReports(beforeMarking destination: PlaybackServer.Destination) async {
    if reporter.hasReports(for: destination) { await reporter.waitForQueued() }
  }

  /// 在发出 POST 的同一轮主线程操作里登记。MP 本地库写入时会清除已有的续播会话。
  func beginWatchMark(_ original: WatchStateChange, on destination: PlaybackServer.Destination) throws -> UUID {
    guard case .idle = phase, !reporter.hasReports(for: destination) else {
      throw APIError.requestRejected("正在播放或保存播放进度，请稍后再操作")
    }
    let id = UUID()
    var change = original
    change.isManualMark = true
    manualWatchMarks[id] = change
    if manualWatchSettle == nil { manualWatchSettle = SharedResult<Void>() }
    watchStateChanging.send(change)
    return id
  }

  func finishWatchMark(_ id: UUID) {
    guard let change = manualWatchMarks.removeValue(forKey: id) else { return }
    // 即使回执丢失，服务器也可能已成功。先通知筛选列表核对成员，再放行等待中的请求。
    refreshWatchMark(change)
    if manualWatchMarks.isEmpty { finishManualWatchSettle() }
  }

  /// 列表落后于服务器时，已达到目标的条目只需刷新，不重复写入或反向切换。
  func refreshWatchMark(_ original: WatchStateChange) {
    var change = original
    change.isManualMark = true
    invalidateItemDetails()
    publishWatchStateChanges([change])
  }

  private func finishManualWatchSettle() {
    let settle = manualWatchSettle
    manualWatchSettle = nil
    settle?.complete(with: .success(()))
  }

  func invalidateItemDetails() {
    scope.items.invalidateDetails()
  }

  func updateBindingInvalid(
    _ invalid: Bool, for server: PlaybackServer, observedAt: ContinuousClock.Instant = .now
  ) {
    scope.updateBindingInvalid(invalid, for: server, observedAt: observedAt)
  }

  /// 播放用的服务器目录（首页、详情页判断应用内播放入口用）：列表从哪来由连接池统一决定，
  /// 页面不自己读 MoviePilot 的服务器配置。
  func playbackServerCatalog(
    forceRefresh: Bool = false, waitForConnections: Bool = true
  ) async throws -> PlaybackServerCatalog {
    try await serverPool.catalog(forceRefresh: forceRefresh, waitForConnections: waitForConnections)
  }

  /// 直播只能直接连 Emby：经 MoviePilot 转发的连接没有直播接口。`body` 只能是读取。
  func withLiveTVConnection<T>(
    named name: String, _ body: (EmbyServerConnection) async throws -> T
  ) async throws -> T {
    try await serverPool.withCatalog { catalog in
      try await self.serverPool.withConnection(to: catalog.serverForDirectItem(named: name)) { connection in
        guard let emby = connection as? EmbyServerConnection else {
          throw LiveTVSourceError.server("当前账号不能直接连接媒体服务器“\(name)”，看不了它的直播")
        }
        return try await body(emby)
      }
    }
  }

  func recognitionNamespace(for server: MediaLibraryServer) -> String? {
    serverPool.recognitionNamespace(for: server)
  }

  func mediaServerSelectionChanged(_ selection: MediaServerSelection) {
    discardLibraryIDs()
    cardFocus.cancel()
    prewarm.invalidate()
    episodeResolver.invalidateEpisodeIndexes()
    serverPool.applyMediaServerSelection(selection)
  }

  func retireLocalMediaServer() -> PlaybackServer.Destination? {
    serverPool.retireLocalMediaServer()
  }

  func isCurrentDestination(_ destination: PlaybackServer.Destination) -> Bool {
    serverPool.isCurrent(destination)
  }

  /// 已有条目按原目标校验。新查库需等目录覆盖当前选择。
  var favoriteCatalog: PlaybackServerCatalog? { scope.catalog }
  var selectedServerCatalog: PlaybackServerCatalog? { serverPool.selectedCatalog }

  func queueDirectory(_ series: LibrarySeries, refresh: Bool) async throws -> LibraryEpisodeDirectory {
    try await withPlaybackAccess { try await libraryDirectory(series, refresh: refresh, forDisplay: false) }
  }

  func libraryVideoProgress(_ video: LibraryVideo) async throws -> PlaybackWatchState {
    try await withPlaybackAccess {
      await reporter.waitForQueued(atMost: Self.pendingReportWait)
      guard let server = libraryServer(video.server) else { throw PlaybackError.notFound }
      let read = reporter.progressRead
      return try await serverPool.withNamedConnection(to: server) { connection in
        let item = try await video.verified(on: connection)
        return try await read.includingParts(item, on: connection).watchState
      }
    }
  }

  func libraryVideoOptions(_ video: LibraryVideo) async throws -> EpisodeFileDetails {
    try await withPlaybackAccess {
      guard let server = libraryServer(video.server) else { throw PlaybackError.notFound }
      return try await serverPool.withNamedConnection(to: server) { connection in
        let item = try await video.verified(on: connection)
        return try await PlaybackPreparation.fileDetails(of: item, on: connection, scope: self.scope,
          workTMDBID: nil, originalLanguage: nil)
      }
    }
  }

  func libraryEpisodeOptions(_ entry: LibraryQueuedEpisode) async throws -> EpisodeFileDetails {
    try await withPlaybackAccess {
      guard let server = libraryServer(entry.series.server) else { throw PlaybackError.notFound }
      return try await serverPool.withNamedConnection(to: server) { connection in
        let item = try await entry.verified(on: connection, scope: self.scope)
        return try await PlaybackPreparation.fileDetails(of: item, on: connection, scope: self.scope,
          workTMDBID: nil, originalLanguage: nil)
      }
    }
  }

  func libraryServer(_ source: MediaLibraryServer) -> PlaybackServer? {
    guard let server = scope.catalog?.server(named: source.name), server.destination == source.destination,
      isCurrentDestination(server.destination) else { return nil }
    return server
  }

  /// 整剧目录只沿用这个目标。播放关闭时也允许读取本人可浏览的季集。
  func libraryDirectory(
    _ series: LibrarySeries, preferredSeason: Int? = nil, anchor: LibraryEpisodeDirectory.Season? = nil,
    refresh: Bool = false, forDisplay: Bool = true,
    preview: (@MainActor (LibraryEpisodeDirectory) -> Void)? = nil
  ) async throws -> LibraryEpisodeDirectory {
    guard let server = libraryServer(series.server), let api = apiService, api.playbackAvailability.canReadMediaRows,
      series.id.nilIfBlank != nil else { throw CancellationError() }
    let publish: @MainActor (ServerEpisodeRead) -> Void = { [weak self] read in
      guard !Task.isCancelled, self?.libraryServer(series.server)?.identity == server.identity else { return }
      preview?(LibraryEpisodeDirectory(series: series, read: read, partial: true))
    }
    let listing: ServerEpisodeRead
    if allowsPlayback && server.isPlayable {
      await reporter.waitForQueued(atMost: Self.pendingReportWait)
      let progress = reporter.progressRead
      listing = try await serverPool.withNamedConnection(to: server) { connection in
        var result: ServerEpisodeRead
        if let proxy = connection as? MoviePilotServerConnection {
          result = try await proxy.client.episodes(seriesID: series.id, refresh: refresh, directory: forDisplay, preferredSeason: preferredSeason,
            preview: preview == nil ? nil : publish)
          result.items = try await proxy.client.combining(result.items, forceRefresh: refresh) { _, followers in
            !followers.isEmpty
          }
        } else if !forDisplay {
          result = try await connection.episodes(seriesID: series.id)
        } else {
          result = try await self.scope.items.directDirectories.value(
            for: .init(server: server, itemID: series.id), forceRefresh: refresh,
            validate: { try connection.validateForReading() }
          ) {
            try await connection.episodes(seriesID: series.id)
          }
        }
        result.items = try await progress.includingParts(result.items, on: connection,
          forceRefresh: refresh, checkingContinuation: true) { files in
          var read = result
          read.items = files
          return LibraryEpisodeDirectory(series: series, read: read).lastWatchedCopies(in: files, anchor: anchor)
        }
        return result
      }
    } else {
      guard api.canBrowseLibrary(on: series.server) else { throw PlaybackError.notFound }
      let client = MoviePilotMediaClient(server: server, scope: scope) { [weak self] in
        guard self?.libraryServer(series.server)?.identity == server.identity else { throw CancellationError() }
      }
      listing = try await client.episodes(seriesID: series.id, refresh: refresh, browseOnly: true, directory: forDisplay,
        preferredSeason: preferredSeason, preview: preview == nil ? nil : publish)
    }
    try scope.check()
    guard libraryServer(series.server) != nil else { throw CancellationError() }
    return LibraryEpisodeDirectory(series: series, read: listing)
  }

  func libraryMovieServer(_ movie: LibraryMovie) -> PlaybackServer? {
    libraryServer(movie.server)
  }

  var displayDetails: PlaybackItemCache.DisplayCache { scope.items.display }

  func discardLibraryIDs(matching change: LibraryContentChange = .files) {
    switch change {
    case .files: scope.items.libraryIDs.invalidateAll()
    case .work(let type, let identities):
      let ids = scope.items.libraryIDs
      ids.invalidate { query in
        guard change.concerns(query) else { return false }
        if let key = ids.cachedValue(for: query) { scope.items.invalidateLibraryItem(key) }
        return true
      }
      for identity in identities where identity.source == "themoviedb" {
        let work = WatchStateChange(tmdbID: Int(identity.mediaId), itemIDs: [])
        prewarm.invalidate(for: work)
        if type == "tv" { episodeResolver.invalidateEpisodeIndexes(for: [work]) }
      }
    }
  }

  func discardLibraryID(_ ref: MediaServerItemRef, for query: MediaStatusQuery) {
    let ids = scope.items.libraryIDs
    guard let key = ids.cachedValue(for: query), let owner = ref.server,
      let server = serverPool.currentServer(named: owner), PlaybackItemCache.Key(server: server, itemID: ref.itemID) == key
    else { return }
    scope.items.invalidateLibraryItem(key)
    ids.invalidate(query)
  }

  /// 多服仍由全局入库记录决定归属，季查询还须确认这一季已入库。
  private func singleLibraryServer(in catalog: PlaybackServerCatalog) -> PlaybackServer? {
    guard apiService?.accountData.mediaServerSelection == .all, catalog.servers.count == 1,
      let server = catalog.playable.first else { return nil }
    return server
  }

  func rememberLibraryID(_ ref: MediaServerItemRef?, for query: MediaStatusQuery, in catalog: PlaybackServerCatalog) {
    let ids = scope.items.libraryIDs
    guard let ref else { ids.invalidate(query); return }
    guard query.season == nil, ref.origin == .current else { return }
    guard let server = singleLibraryServer(in: catalog),
      server.name == ref.server, serverPool.isCurrent(server) else { ids.invalidate(query); return }
    let key = PlaybackItemCache.Key(server: server, itemID: ref.itemID)
    if ids.cachedValue(for: query) != key { ids.replace(key, for: query) }
  }

  /// 同名服务器、复用的条目号和按标题猜中的候选都不能代替查库。只有主来源编号对得上才采用。
  func verifyLibraryID(for query: MediaStatusQuery, expected: LibraryItemExpectation) async throws -> MediaServerItemRef? {
    let ids = scope.items.libraryIDs
    guard query.season == nil, let key = ids.cachedValue(for: query),
      let source = expected.primarySource, expected.externalIDs[source] != nil else { return nil }
    do {
      let catalog = try await playbackServerCatalog()
      guard let server = singleLibraryServer(in: catalog), key.server == server.identity,
        ids.cachedValue(for: query) == key else { return nil }
      let current = try await serverPool.withNamedConnection(to: server) { connection in
        if connection.capabilities.contains(.externalIDSearch), let search = DetailLibrarySearch.current {
          return try await search.verify(key.itemID, on: connection, expected: expected)
        }
        return try await self.serverPool.currentItem(key.itemID, on: connection)
      }
      try scope.check()
      guard ids.cachedValue(for: query) == key, serverPool.isCurrent(server) else { return nil }
      guard let current, current.id == key.itemID, expected.accepts(current, strict: false) else {
        scope.items.invalidateLibraryItem(key)
        ids.invalidate(query)
        return nil
      }
      guard current.externalID(for: source) != nil, current.kind != .movie || current.hasFile else { return nil }
      return MediaServerItemRef(itemID: key.itemID, server: server.name, origin: .server(server.destination))
    } catch {
      try PlaybackServerPool.rethrowIfInterrupted(error)
      return nil
    }
  }

  func notePendingTransfer(_ form: ReorganizeForm, previous: TransferHistory?) {
    scope.items.notePendingTransfer(form, previous: previous)
  }

  func needsTransferCheck(_ detail: MoviePilotMediaItem) -> Bool {
    scope.items.needsTransferCheck(detail)
  }

  func invalidateLibraryReads(preservingPlaybackDetails: Bool = false) {
    discardLibraryIDs()
    displayDetails.invalidateAll()
    scope.items.invalidateDirectories()
    // 文件变更时同时清掉能回填展示层的播放详情。同账号换票保留已核实的短期播放详情。
    if preservingPlaybackDetails {
      scope.items.works.invalidateAll()
      scope.items.trailers.invalidateAll()
      return
    }
    scope.items.invalidateDetails()
    scope.invalidateDiscReads()
    prewarm.invalidate()
    episodeResolver.invalidateEpisodeIndexes()
  }

  /// 电影和整剧与收藏共享纯展示信息。季、集和未知类型仍需用当前详情核对所属剧和文件。
  func libraryMovieDetail(_ movie: LibraryMovie, itemID: String? = nil, refresh: Bool = false) async throws -> MoviePilotMediaItem {
    guard let api = scope.apiService, let server = libraryMovieServer(movie),
      api.canBrowseLibrary(on: movie.server), let id = itemID ?? movie.itemID else { throw PlaybackError.notFound }
    @MainActor func validate() throws {
      try scope.check()
      guard libraryMovieServer(movie)?.identity == server.identity, api.canBrowseLibrary(on: movie.server)
      else { throw CancellationError() }
    }
    @MainActor func matches(_ item: MoviePilotMediaItem) -> Bool {
      guard item.belongs(to: server), item.item_id == id else { return false }
      return movie.isSeries ? ["episode", "series", "season"].contains(item.item_type.lowercased())
        : item.item()?.kind == (movie.isVideo ? .video : .movie)
    }
    let load: @MainActor @Sendable () async throws -> MoviePilotMediaItem = { [self] in
      try validate()
      let detail: MoviePilotMediaItem?
      if api.backendVersion.supportsReading(InAppPlaybackAvailability.moviePilotMinimumVersion) {
        let client = MoviePilotMediaClient(server: server, scope: scope) { [weak self] in
          guard let self, self.libraryMovieServer(movie)?.identity == server.identity,
            self.scope.apiService?.canBrowseLibrary(on: movie.server) == true else { throw CancellationError() }
        }
        detail = try await client.detail(id, forceRefresh: refresh, forDisplay: true)
      } else {
        detail = try await api.fetchLibraryMovie(on: movie.server, itemID: id, refresh: true).normalized(for: server)
      }
      try validate()
      guard let detail, matches(detail) else { throw PlaybackError.notFound }
      return detail
    }
    guard !movie.isSeries || itemID != nil || movie.card.playbackKind == .series,
      let target = FavoriteTarget(server: server.name, itemID: id)?.bound(to: server)
    else { return try await load() }
    let key = PlaybackItemCache.DisplayKey(server: server.identity, target: target)
    if refresh { displayDetails.removeCachedValue(forKey: key) }
    let result = try await displayDetails.value(for: key, forceRefresh: refresh,
      acceptsCachedValue: matches, validate: validate
    ) {
      try await load().presentationOnly()
    }
    guard matches(result) else { throw PlaybackError.notFound }
    return result
  }

  /// 收藏自己读详情，合并文件的范围和播放共用一份。
  func coveringCombined(_ detail: MoviePilotMediaItem, on server: PlaybackServer) -> MoviePilotMediaItem {
    scope.items.covering(detail, on: server)
  }

  /// MP 只返回共用的主条目。直连 Emby 可以给版本分配独立编号，沿用播放面板的默认选择和记忆。
  func movieWatchMarkID(
    _ id: String, on server: PlaybackServer, expected: LibraryItemExpectation, tmdbID: Int?
  ) async throws -> String {
    guard allowsPlayback, server.access == .embyDirect else { return id }
    return try await withPlaybackAccess {
      try await serverPool.withNamedConnection(to: server) { connection in
        guard let emby = connection as? EmbyServerConnection else { throw PlaybackError.notFound }
        switch try await emby.movieMarkSource(id: id, expected: expected) {
        case .solePrimary(let sourceID):
          let file = ServerFileRef(server: server.name, itemID: id)
          if case .remembered(let preferred) = scope.versionStore.preference(for: file), preferred != sourceID {
            throw APIError.requestRejected("记忆的电影版本与当前条目不符，请重新选择")
          }
          return id
        case .selectable(let item, let versions):
          let selection = try await PlaybackPreparation.selectForPlayback(
            from: versions, item: item, on: connection, scope: scope, workTMDBID: tmdbID)
          guard let selected = selection.version.source.watchMarkItemID(primary: id, sources: versions.sources) else {
            throw APIError.requestRejected("无法核对当前电影版本，请重新选择")
          }
          return selected
        }
      }
    }
  }

  func directEpisode(_ id: String, on server: PlaybackServer) async throws -> ServerMediaItem? {
    guard let items = await libraryCardItems(server: server, itemIDs: [id])
    else { throw APIError.requestRejected("暂时无法核对文件的集号范围，请稍后重试") }
    guard let file = items[id], file.kind == .episode, file.hasFile else { return nil }
    return file
  }

  /// 只核对本人详情中的条目。MP 的季映射用服务器配置账号读取，不能用它替换选中的文件。
  func verifySingleEpisode(
    _ id: String, on server: PlaybackServer, series: String, season: Int, number: Int,
    allowed: () -> Bool
  ) async throws {
    let combined = APIError.requestRejected("该文件包含多集，无法单独标记这一集")
    let unknown = APIError.requestRejected("暂时无法核实该文件的单集范围，无法单独标记")
    if allowsPlayback, server.access == .embyDirect {
      guard let file = try await directEpisode(id, on: server) else {
        throw APIError.requestRejected("该单集已移除或当前账号不可见，请刷新媒体库")
      }
      guard file.seriesID == series, file.seasonNumber == season, file.episodeNumber == number else {
        throw APIError.requestRejected("媒体库中的剧集或季集编号已变化，请重新选择")
      }
      if let end = file.episodeNumberEnd, end != number { throw end > number ? combined : unknown }
      return
    }
    guard let api = scope.apiService else { throw CancellationError() }
    if scope.items.isCombined(id, first: number, on: server) { throw combined }
    let map = try await api.libraryEpisodeMap(series: series, season: season, on: server,
      timeout: MediaServerHTTP.quickTimeout) {
        guard allowed() else { throw CancellationError() }
      }
    if scope.items.isCombined(id, first: number, on: server) { throw combined }
    guard let numbers = map.numbersByItem[id], numbers.contains(number) else { throw unknown }
    guard numbers.count == 1 else { throw combined }
  }

  var favoriteServers: [MediaLibraryServer] {
    scope.catalog?.browsableServers ?? []
  }

  var changedLibraryEpisodes: AnyPublisher<LibraryQueuedEpisode, Never> {
    scope.changedLibraryEpisodes.eraseToAnyPublisher()
  }

  var libraryCatalogChanges: AnyPublisher<Void, Never> { scope.catalogChanges.eraseToAnyPublisher() }

  var libraryDestinationsRemoved: AnyPublisher<[MediaLibraryServer], Never> {
    scope.removedDestinations.eraseToAnyPublisher()
  }

  var hasKnownUnavailableCatalog: Bool { selectedServerCatalog?.hasPlayableServer == false }

  func destinationRemoved(_ destination: PlaybackServer.Destination) -> AnyPublisher<Void, Never> {
    scope.removedDestinations.first { $0.contains { $0.destination == destination } }.map { _ in () }.eraseToAnyPublisher()
  }

  func checkLibraryTarget(_ target: PlaybackTarget) throws {
    if case .server(let destination) = target.libraryOrigin { try serverPool.checkDestination(destination) }
  }

  /// `media` 是详情页的 MoviePilot 详情（从详情页起播时）：播放界面的信息直接用它，不再按服务器条目查。
  /// `prewarm`：「继续观看」卡片按下时为 true，起播复用聚焦预热的结果；其他入口不预热，也不等预热。
  func play(_ target: PlaybackTarget, media: MediaInfo? = nil, prewarm: Bool = false,
    localDisc: LocalWatchPositions.Context? = nil) {
    let requested = ContinuousClock.now
    play(
      media: media, prewarmRequest: self.prewarm.request(for: target, requested: requested, enabled: prewarm),
      requested: requested, localDisc: localDisc
    ) { target }
  }

  /// 成员手动查找沿用本人条目的播放准备，不能仅凭详情页的片名或编号发起代读。
  func findDisc(for target: PlaybackTarget, media: MediaInfo? = nil, inventory: DiscInventory? = nil) {
    play(media: media, prewarmRequest: nil, requested: .now, discRequest: .init(inventory: inventory)) { target }
  }

  fileprivate struct DiscRequest: Equatable {
    /// 播放面板或详情页已经查到的盘，只在这批里打开，不重新扫库。
    let inventory: DiscInventory?
  }

  /// 详情页按下正在核对的集时，共用卡片的在途读取。仍只有按号候选时，交回面板让用户决定。
  func playEpisodeFromDetail(
    _ queued: QueuedEpisode, accepting acceptance: EpisodeMatchAcceptance, availability: EpisodeAvailability?,
    confirm: @escaping @MainActor (EpisodeAvailability, [EpisodeFileCandidate]) -> Void
  ) {
    let target = PlaybackTarget.episode(queued, accepting: acceptance)
    guard case .cached(_, true) = availability, acceptance == .confirmedOnly,
      case .episode = queued.intent, let id = queued.episode.tmdbEpisodeID
    else { play(target); return }
    play { [weak self] in
      guard let self else { return nil }
      let lookup = await self.episodeResolver.episodePlaybackLookup(
        for: [queued.episode], context: queued.context, allowsHistoryPreview: false)
      try self.scope.check()
      guard let lookup, let result = lookup.availability.first else { return target }
      switch result {
      case .uncertain(_, let match) where !match.acceptsCardPlayback:
        confirm(result, lookup.candidates[id] ?? [])
        return nil
      case .notOnServer:
        throw PlaybackError.episodeUnavailable(EpisodeAvailability.notOnServerMessage)
      default:
        return target
      }
    }
  }

  /// 先等调用方定下播什么再起播（详情页剧的「播放」在观看进度读完前按下时），期间同样显示「正在准备播放」、可以取消。
  /// `decide` 返回 nil 时不起播：调用方改做了别的（比如打开那一集的面板）；抛错时照常提示失败原因。
  func play(media: MediaInfo? = nil, deciding decide: @escaping @MainActor () async throws -> PlaybackTarget?) {
    play(media: media, prewarmRequest: nil, requested: ContinuousClock.now, deciding: decide)
  }

  /// 播录好的或回看的电视节目。文件由直播来源给出，不经过 MoviePilot 的媒体库：不受应用内播放的开关和版本限制，不查详情，
  /// 也没有上一集、下一集。
  func play(liveTVFile id: String, open: @escaping @MainActor () async throws -> LiveTVFile) {
    let target = PlaybackTarget.serverItem(serverName: "", itemID: id, fileOnly: true)
    play(
      media: nil, prewarmRequest: nil, requested: ContinuousClock.now,
      preparing: { [reporter] in
        await reporter.waitForQueued(atMost: Self.pendingReportWait)
        let read = reporter.progressRead
        do {
          let file = try await open()
          // 节目单没写明是电影还是剧集的录像，在服务器里是没有分类的独立视频。
          let plan = file.item.kind == .video
            ? try await LibraryVideo.plan(for: file.item, on: file.connection, scope: read.scope, preferredSourceID: nil)
            : try await PlaybackPreparation.prepare(file.item, on: file.connection, read: read)
          return try await plan.prepareStream(using: read)
        } catch let error as LiveTVSourceError {
          throw PlaybackError.server(error.message)
        }
      }
    ) { target }
  }

  private func play(
    media: MediaInfo?, prewarmRequest: PlaybackPrewarmRequest?, requested: ContinuousClock.Instant,
    discRequest: DiscRequest? = nil, localDisc: LocalWatchPositions.Context? = nil,
    preparing prepareFile: (@MainActor () async throws -> PreparedPlayback)? = nil,
    deciding decide: @escaping @MainActor () async throws -> PlaybackTarget?
  ) {
    // 按下播放后取消聚焦任务。已在途的加载由缓存持有，起播可以独立等待它。
    // 放在可用性检查之前：播放被拒绝时也不该留着一个到点就会发请求的计时。
    cardFocus.cancel()
    guard scope.canContinue, !isBusy else { return }
    // 新请求取代仍在查询媒体库链接、尚未呈现的旧提示。同步拒绝时留在原页面。
    dismissPlayback()
    if prepareFile == nil {
      do {
        try checkPlaybackAccess()
      } catch {
        fail(error)
        return
      }
    }
    presentation = Presentation()
    presentation?.log("接受播放请求")
    resolve(media: media, prewarmRequest: prewarmRequest, requested: requested, discRequest: discRequest,
      localDisc: localDisc, preparing: prepareFile, deciding: decide)
  }

  private func resolve(
    media: MediaInfo?, prewarmRequest: PlaybackPrewarmRequest?, requested: ContinuousClock.Instant,
    discRequest: DiscRequest?, localDisc: LocalWatchPositions.Context?,
    preparing prepareFile: (@MainActor () async throws -> PreparedPlayback)? = nil,
    deciding decide: @escaping @MainActor () async throws -> PlaybackTarget?
  ) {
    // 等待媒体服务器时，同账号换票仍能沿用准备结果。换账号或权限变化后作用域失效，旧结果不能接管播放器。
    let pendingMark = manualWatchSettle
    let task = Task { [weak self] in
      let decided: Result<PlaybackTarget?, Error>
      do {
        if let pendingMark {
          _ = try await pendingMark.wait()
          guard self?.scope.canContinue == true else { throw CancellationError() }
        }
        decided = .success(try await decide())
      } catch { decided = .failure(error) }
      guard case .success(let target?) = decided else {
        guard let self, !Task.isCancelled else { return }
        if case .failure(let error) = decided, !(error is CancellationError), self.scope.isActive {
          self.fail(error)
        } else {
          self.phase = .idle
        }
        return
      }
      let outcome: Result<(playback: PreparedPlayback, prewarm: PlaybackPrewarmState?), Error>
      do {
        guard let self else { return }
        if let prepareFile {
          outcome = .success((try await self.scope.run { try await prepareFile() }, nil))
        } else {
          outcome = .success(try await self.withPlaybackAccess {
            let request = (pendingMark == nil ? prewarmRequest : nil)
              ?? self.prewarm.request(for: target, requested: requested, enabled: false)
            return try await self.prepare(
              target, media: media, prewarm: request, discRequest: discRequest, localDisc: localDisc)
          })
        }
      } catch {
        outcome = .failure(error)
      }
      // 取消来自取消按钮或作用域拆除，阶段已由取消方复位。
      guard let self, !Task.isCancelled else { return }
      guard self.scope.isActive else {
        self.phase = .idle
        return
      }
      switch outcome {
      case .success(let result):
        self.start(result.playback, target: target, requested: requested, prewarm: result.prewarm)
      case .failure(let error):
        self.failPreparation(error, for: target,
          retry: DiscRetry(target: target, media: media, request: discRequest, localDisc: localDisc))
      }
    }
    phase = .resolving(task)
  }

  private func failPreparation(_ error: Error, for target: PlaybackTarget, retry: DiscRetry? = nil) {
    if error is CancellationError {
      phase = .idle
      return
    }
    if case .seriesFile(_, _, let tmdbID, _, _) = target, case PlaybackError.notFound = error {
      episodeIndexRefreshes.send(tmdbID)
      fail(PlaybackError.episodeUnavailable(Self.seriesFileChangedMessage))
      return
    }
    if let retry, let reason = retry.retryableError(error) {
      phase = failurePhase(reason, retry: retry)
    } else {
      phase = failurePhase(error)
    }
    if error is PlaybackServerPool.CatalogChange {
      switch target {
      case .seriesFile(_, _, let tmdbID, _, _):
        episodeIndexRefreshes.send(tmdbID)
      case .episode(let queued, _) where queued.continuationDestination != nil:
        episodeIndexRefreshes.send(queued.context.tmdbID)
      default:
        break
      }
    }
  }

  /// 告诉用户一件事（不是播放失败），比如「继续播放」为什么没法直接播。
  func inform(_ message: String) {
    guard scope.canContinue else { return }
    notice = Failure(message: message)
  }

  func cancelResolving() {
    guard case .resolving(let task) = phase else { return }
    task.cancel()
    phase = .idle
  }

  /// 只有直接起播的「继续观看」卡片需要预热。其他卡片可单独登记停留后的操作。
  @discardableResult
  func focusCard(
    _ target: PlaybackTarget?, onDwell: LibraryCardFocusScheduler.OnDwell? = nil
  ) -> Task<Void, Never>? {
    guard scope.isActive else {
      cardFocus.cancel()
      return nil
    }
    var warm: LibraryCardFocusScheduler.Prewarm?
    if allowsPlayback, let target, let key = target.serverFile {
      warm = { [weak self] in
        guard let self, case .idle = self.phase, self.allowsPlayback, self.scope.canContinue
        else { throw CancellationError() }
        do {
          return try await self.prewarm.load(key, destination: target.destination)
        } catch is CancellationError {
          throw CancellationError()
        } catch {
          // 媒体服务器不可达时仍可按标题补图，不重复读取同一文件。
          try self.scope.check()
          try self.serverPool.checkDestination(target.destination)
          return .work(nil)
        }
      }
    }
    return cardFocus.start(prewarm: warm, onDwell: onDwell)
  }

  /// 播放界面关闭后收尾。只结束给定的会话：界面的关闭回调可能晚于下一次播放开始。
  /// `notice` 是播放结束时要告诉用户的说明（比如下一集在另一台服务器上）。
  func endSession(_ session: PlaybackSession, notice: String? = nil) {
    finishSession(session, next: .idle, notice: notice)
  }

  private func finishSession(_ session: PlaybackSession, next: Phase, notice: String? = nil) {
    guard isPlaying(session) else { return }
    let request = presentation
    phase = next
    session.stop()
    request?.log("已停止播放器")
    if let notice { self.notice = Failure(message: notice) }
    refreshWatchStateAfterReports(WatchStateChange(
      session.item, episode: session.episode, serverName: session.connection.serverName))
    // 播放期间进过后台、已经回到前台：期间可能在媒体服务器 App 里看过别的片，每个详情页都重读。还在后台时等回到前台再读。
    if returnsFromBackground, !isInBackground {
      returnsFromBackground = false
      refreshWatchStateAfterReports(.unknown)
    }
  }

  /// 等当前正在排队的进度写回发出 `watchStateUpdates`；调用方被取消时立刻返回，不影响写回任务本身。
  func waitForPendingWatchState() async {
    while let settle = manualWatchSettle ?? watchStateSettle, !Task.isCancelled {
      _ = try? await settle.wait()
    }
  }

  private func finishWatchStateSettle(_ settle: SharedResult<Void>) {
    if watchStateSettle === settle { watchStateSettle = nil }
    settle.complete(with: .success(()))
  }

  /// 用户从主屏另点了一部片：结束手上的播放和播放提示，把画面让给要打开的详情页。观看进度照常保存。
  func stopForExternalNavigation() {
    dismissPlayback()
    notice = nil
  }

  /// 系统关闭、用户返回和失败确认可能晚于下一次起播，只收起本次请求。
  func dismissPresentation(_ presented: Presentation) {
    guard presentation?.id == presented.id else { return }
    dismissPlayback()
  }

  private func dismissPlayback() {
    pendingLibraryURL = nil
    if presentation?.trial != nil { phase = .idle; return }
    switch phase {
    case .idle: break
    case .resolving: cancelResolving()
    case .resolvingFailureLink(_, let task):
      task.cancel()
      phase = .idle
    case .failed: phase = .idle
    case .playing(let session): endSession(session)
    }
  }

  /// 停止上报和进度写回由 `session.stop()` 排进上报队列；发完后作废集索引（里面记的续播点、已看完是旧的），再通知详情页重读。
  /// 上一次的还没发出时新的一次又结束了：两次都要发（播的可能是不同的片），等后一次的写回发完一起发。
  private func refreshWatchStateAfterReports(_ change: WatchStateChange) {
    watchStateChanging.send(change)
    watchStateRefreshTask?.cancel()
    if !pendingWatchStateChanges.contains(change) { pendingWatchStateChanges.append(change) }
    let settle = watchStateSettle ?? SharedResult<Void>()
    watchStateSettle = settle
    watchStateRefreshTask = Task { [weak self] in
      guard let self else {
        settle.complete(with: .success(()))
        return
      }
      await self.reporter.waitForQueued(atMost: Self.pendingReportWait)
      guard !Task.isCancelled else { return }
      guard self.scope.canContinue else {
        self.finishWatchStateSettle(settle)
        return
      }
      // 等待超时先发布队列里的本地进度，写入真正结束后再以服务器结果为准。
      if self.reporter.hasPendingProgress {
        self.publishWatchStateChanges(self.pendingWatchStateChanges)
        self.finishWatchStateSettle(settle)
        await self.reporter.waitForQueued()
        guard !Task.isCancelled, self.scope.canContinue else { return }
      }
      let changes = self.pendingWatchStateChanges
      self.pendingWatchStateChanges = []
      self.publishWatchStateChanges(changes)
      self.finishWatchStateSettle(settle)
    }
  }

  private func publishWatchStateChanges(_ changes: [WatchStateChange]) {
    let destinations = changes.compactMap { change in
      change.serverName.flatMap { serverPool.currentServer(named: $0)?.destination }
    }
    if !destinations.isEmpty, destinations.count == changes.count {
      scope.items.invalidateWatchState(on: Set(destinations))
    } else {
      scope.items.invalidateDirectories()
      scope.items.invalidateParts()
    }
    episodeResolver.invalidateEpisodeIndexes(for: changes)
    changes.forEach(watchStateUpdates.send)
  }

  /// App 进了后台：可能去了媒体服务器 App 看片，回来时重读观看进度。
  func noteEnteredBackground() {
    returnsFromBackground = true
    isInBackground = true
  }

  /// 从后台回到前台：期间可能在媒体服务器 App 里看过（本应用收不到），作废集索引、通知每个详情页重读每集的已播放进度
  /// 和「继续播放」。只是短暂不活跃（没进后台）时不读；正在应用内播放时等播完一起通知（见 `endSession`）。
  func refreshWatchStateAfterReturningToForeground() {
    if isInBackground { serverPool.returnedToForeground() }
    isInBackground = false
    if returnsFromBackground {
      scope.items.invalidateDirectories()
      invalidateItemDetails()
    }
    guard returnsFromBackground, session == nil else { return }
    returnsFromBackground = false
    guard scope.canContinue else { return }
    refreshWatchStateAfterReports(.unknown)
  }

  /// App 离开前台（回主屏、打开 App 切换器）时保存正在播放条目的观看进度，播放不结束。
  /// 之后 App 可能被系统回收或被用户关掉，停止上报和写回就再也发不出去；申请一段后台执行时间等写回发完。
  func saveProgressForBackground() {
    guard let session else { return }
    session.saveProgress()
    let reporter = reporter
    BackgroundExecution.run(named: "保存播放进度") { await reporter.waitForQueued() }
  }

  /// 会话拆除时由 `SessionScope.tearDown()` 调用，调用前所属 `APIService` 已失效：作用域随之作废，
  /// 下面停播补的结束上报在上报队列入队时就被拦下。实例仍有效时单独调用不会作废作用域。
  func tearDown() {
    // 预热先拆：停掉还没到点的计时、作废缓存，之后不再为旧账号发请求。
    cardFocus.cancel()
    prewarm.invalidate()
    prewarmCancellables.forEach { $0.cancel() }
    prewarmCancellables = []
    serverPool.tearDown()
    reporter.tearDown()
    pendingLibraryURL = nil
    watchStateRefreshTask?.cancel()
    watchStateRefreshTask = nil
    if let settle = watchStateSettle { finishWatchStateSettle(settle) }
    manualWatchMarks.removeAll()
    finishManualWatchSettle()
    pendingWatchStateChanges = []
    switch phase {
    case .resolving(let task), .resolvingFailureLink(_, let task): task.cancel()
    case .playing(let session): session.stop()
    case .idle, .failed: break
    }
    phase = .idle
    episodeResolver.tearDown()
  }

  /// 详情页的条目 ID 不带服务器名，可能来自任何一台媒体服务器，不同服务器的数字 ID 还会撞号（同类服务器之间也会）。
  /// 只启用了一台服务器（且可在应用内播放）、入库查询也没说条目属于别的服务器时，ID 只可能来自它，不必确认，起播时再找；
  /// 否则在每台可播放的服务器上找这个条目（见 `libraryItems`），第一台找到的为准：返回的仍是媒体库条目，带着身份条件
  /// （类型、外部编号），ID 换成那台服务器自己的、所属服务器记为那台。读进度、起播时按它重新找、重新核对，
  /// 期间在服务器上改认成别的片也不会播错；只按服务器和 ID 读就核对不了了。
  /// `preferredServer` 是 MoviePilot 入库查询给的所属服务器，先查它。
  /// 确认不在任何一台上时返回 nil（不显示播放）；无法确认（连不上、服务器报错等）时仍返回媒体库条目，起播时再逐台找。
  func locateLibraryItem(
    _ itemID: String, expected: LibraryItemExpectation, preferredServer: String? = nil
  ) async -> PlaybackTarget? {
    guard scope.canContinue, allowsPlayback else { return nil }
    guard let catalog = try? await serverPool.catalog() else { return nil }
    return try? await locateLibraryItem(
      MediaServerItemRef(itemID: itemID, server: preferredServer), expected: expected, catalog: catalog)
  }

  /// 同 `locateLibraryItem(_:expected:preferredServer:)`，目录由调用方传入（同一次判断里已经读过，不重复读配置）。
  func locateLibraryItem(
    _ ref: MediaServerItemRef, expected: LibraryItemExpectation, catalog: PlaybackServerCatalog,
    onRejected: () -> Void = {}
  ) async throws -> PlaybackTarget? {
    guard scope.canContinue, allowsPlayback else { throw CancellationError() }
    // 首次定位沿用传入线索的规则。换目录重算或保留待确认的入口时，编号仍属于首次定位时的目标。
    let original = ref.bound(in: catalog)
    let result = try await serverPool.withCatalog(startingAt: catalog) { current in
      try await self.locateLibraryItem(
        original, expected: expected, in: current, lookupOrigin: current == catalog ? ref.origin : original.origin)
    }
    if result.rejected { onRejected() }
    return result.target
  }

  private func locateLibraryItem(
    _ ref: MediaServerItemRef, expected: LibraryItemExpectation, in catalog: PlaybackServerCatalog,
    lookupOrigin: LibraryItemOrigin
  ) async throws -> (target: PlaybackTarget?, rejected: Bool) {
    let playable = catalog.playable(preferring: ref.server)
    guard !playable.isEmpty else { return (nil, false) }
    let libraryItem = PlaybackTarget.libraryItem(
      itemID: ref.itemID, expected: expected, owner: ref.server, origin: ref.origin)
    // 单台服务器只保留入口，不在这里读取旧编号。读进度和起播时仍按原目标核对。
    if playable.count == 1, let only = playable.first, ref.server == nil || ref.server == only.name,
      catalog.itemIDPolicy(on: only.name, owner: ref.server) == .single
    {
      return (libraryItem, false)
    }
    var isUncertain = false
    var rejectedBy = Set<PlaybackServer.Destination>()
    for server in playable {
      do {
        let found = try await serverPool.withConnection(to: server) {
          try await self.libraryItems(
            ref.itemID, expected: expected, owner: ref.server, catalog: catalog, origin: lookupOrigin, on: $0)
        }
        if let item = found.items.first {
          return (.libraryItem(itemID: item.id, expected: expected, owner: server.name, origin: .server(server.destination)), false)
        }
        if found.rejectedOriginalID, !found.incomplete, found.discOnlyID == nil {
          rejectedBy.insert(server.destination)
        }
      } catch {
        try PlaybackServerPool.rethrowIfInterrupted(error)
        isUncertain = true
      }
    }
    if isUncertain { return (libraryItem, false) }
    return (nil, catalog.rejectsLibraryItem(owner: ref.server, origin: ref.origin, rejectedBy: rejectedBy))
  }

  /// 首次查到本地预告就显示按钮。起播失败后，只补查当时还没读过的副本和服务器的远端链接。
  func trailerInfo(for target: PlaybackTarget, after local: LibraryTrailer? = nil) async -> LibraryTrailer? {
    guard case .libraryItem = target, scope.canContinue, allowsPlayback else { return nil }
    return try? await serverPool.withCatalog { catalog in
      guard let lookup = try LibraryLookup(target, in: catalog) else { return nil }
      var online: LibraryTrailer?
      var extra: LibraryTrailer?
      let servers = lookup.servers.filter { server in
        if let local {
          return server.destination == local.server.destination
            ? !local.remainingCopies.isEmpty : local.remainingServers.contains(server.destination)
        }
        let type = MediaServerType(rawValue: server.type.lowercased())
        return server.access == .embyDirect || type == .jellyfin || type == .plex
      }
      for (index, server) in servers.enumerated() {
        do {
          guard var match = try await self.trailerInfo(on: server, lookup: lookup, catalog: catalog, after: local)
          else { continue }
          if local != nil, match.video != nil { return match }
          if match.file?.isExtra == true {
            if extra == nil { extra = match }
          } else if match.hasLocal {
            match.video = match.video ?? online?.video
            match.tmdbID = match.tmdbID ?? online?.tmdbID ?? extra?.tmdbID
            if match.video == nil { match.remainingServers = servers.dropFirst(index + 1).map(\.destination) }
            return match
          } else if online == nil || (online?.video == nil && match.video != nil) {
            online = match
          }
        } catch {
          try PlaybackServerPool.rethrowIfInterrupted(error)
          Logger.warning("[Trailer] 未能读取媒体库预告片信息")
        }
      }
      if var extra, online?.video == nil {
        extra.tmdbID = extra.tmdbID ?? online?.tmdbID
        return extra
      }
      return online
    }
  }

  private func trailerInfo(
    on server: PlaybackServer, lookup: LibraryLookup, catalog: PlaybackServerCatalog, after local: LibraryTrailer?
  ) async throws -> LibraryTrailer? {
    guard let expected = lookup.expected else { return nil }
    return try await serverPool.withConnection(to: server) { connection in
      if let mp = connection as? MoviePilotServerConnection {
        guard self.apiService?.canRequestSuperUserEndpoints == true,
          let item = try await self.libraryItems(lookup, catalog: catalog, on: mp).items.first else { return nil }
        let copy = LibraryTrailer.Copy(item, expected: expected)
        var match: PlaybackItemCache.TrailerHint?
        if let adapter = try self.serverPool.trailerAdapter(for: mp.client) {
          let key = PlaybackItemCache.TrailerKey(item: .init(server: server, itemID: copy.id),
            connection: mp.cacheIdentity, expected: expected, strict: copy.strict, remoteOnly: local != nil)
          let result = try await self.serverPool.recovering {
            try await self.scope.items.trailers.value(for: key, validate: { try mp.validateForReading() }) {
              guard let found = try await adapter.lookup(item: item, expected: expected, remoteOnly: local != nil)
              else { return nil }
              return .init(file: found.file, video: found.video, tmdbID: copy.tmdbID, strict: copy.strict)
            }
          }
          match = try? result.get()
        }
        guard match?.file != nil || match?.video != nil || copy.tmdbID != nil else { return nil }
        return LibraryTrailer(
          server: server, itemID: copy.id, expected: expected, strict: copy.strict,
          file: match?.file, video: match?.video, tmdbID: copy.tmdbID)
      }
      guard let emby = connection as? EmbyServerConnection else { return nil }
      let copies: [LibraryTrailer.Copy]
      if let local, server.destination == local.server.destination {
        copies = local.remainingCopies
      } else {
        let found = try await self.libraryItems(lookup, catalog: catalog, on: emby)
        copies = found.items.map { LibraryTrailer.Copy($0, expected: expected) }
      }
      var remote: LibraryTrailer?
      for (offset, item) in copies.enumerated() {
        let key = PlaybackItemCache.TrailerKey(item: .init(server: server, itemID: item.id),
          connection: emby.cacheIdentity, expected: expected, strict: item.strict, remoteOnly: false)
        let result = try await self.serverPool.recovering {
          try await self.scope.items.trailers.value(for: key, validate: { try emby.validateForReading() }) {
            guard let detail = try await emby.trailerInfo(for: item.id, expected: expected, strict: item.strict)
            else { return nil }
            let verified = LibraryTrailer.Copy(detail.serverItem(), expected: expected)
            return .init(file: (detail.localTrailerCount ?? 0) > 0 ? .emby : nil,
              video: detail.remoteTrailer, tmdbID: verified.tmdbID, strict: verified.strict)
          }
        }
        guard case .success(let hint?) = result else { continue }
        var entry = LibraryTrailer(
          server: server, itemID: item.id, expected: expected, strict: hint.strict,
          file: local == nil ? hint.file : nil, video: hint.video, tmdbID: hint.tmdbID ?? item.tmdbID)
        if entry.hasLocal {
          entry.video = entry.video ?? remote?.video
          entry.tmdbID = entry.tmdbID ?? remote?.tmdbID
          if entry.video == nil { entry.remainingCopies = Array(copies.dropFirst(offset + 1)) }
          return entry
        }
        if local != nil, entry.video != nil { return entry }
        if remote?.video == nil, entry.video != nil || (remote == nil && entry.tmdbID != nil) { remote = entry }
      }
      return remote
    }
  }

  /// 按下播放时按原服务器和条目编号复核，不能改用同一作品的另一份副本。
  func localTrailer(_ source: LibraryTrailer) async -> [PlaybackRoute]? {
    guard let file = source.file, scope.canContinue, allowsPlayback else { return nil }
    do {
      return try await serverPool.withNamedConnection(to: source.server) { connection in
        if let mp = connection as? MoviePilotServerConnection {
          guard let adapter = try self.serverPool.trailerAdapter(for: mp.client) else { return nil }
          guard let item = try await mp.client.detail(
            source.itemID, timeout: MediaServerHTTP.quickTimeout, forceRefresh: true)?.item(),
            source.expected.accepts(item, strict: source.strict) else { throw PlaybackError.notFound }
          guard let route = try await adapter.lookup(item: item, expected: source.expected, verifying: file)?.route,
            self.allowsPlayback else { return nil }
          return [route]
        }
        guard file == .emby, let emby = connection as? EmbyServerConnection else { return nil }
        guard let item = try await emby.trailerInfo(for: source.itemID, expected: source.expected, strict: source.strict),
          item.localTrailerCount != 0 else { throw PlaybackError.notFound }
        try self.scope.check()
        let routes = try await emby.localTrailer(for: item.id)
        try self.scope.check()
        try emby.validateForReading()
        guard self.isCurrentDestination(source.server.destination), self.allowsPlayback else { return nil }
        return routes
      }
    } catch PlaybackError.notFound {
      // 所选文件已消失或作品身份不匹配。
    } catch let error as MediaServerError where error.reason == .notFound {
      // Emby 的 LocalTrailers 接口返回 404。
    } catch {
      return nil
    }
    guard !Task.isCancelled, scope.canContinue, serverPool.isCurrent(source.server) else { return nil }
    let item = PlaybackItemCache.Key(server: source.server, itemID: source.itemID)
    scope.items.trailers.invalidate { $0.item == item }
    return nil
  }

  /// 读详情页这部剧（`target` 是入库查询找到的整剧条目）在可播放服务器上的集和观看记录，第一台找到这部剧的为准。
  /// 刚播完回到详情页时，先等进度写回发完（最多 `pendingReportWait`），读到的才是刚看到的位置。
  /// 应用内播放不可用、哪台都没找到或都读不到时为 nil：详情页照常显示「播放」，集列表按默认的季。
  /// 有 `context`（详情页有 TMDB 编号）时读这台服务器上这部剧的每一份副本（几个媒体库各有一份时，在哪份上看的都算，
  /// 和集列表找的是同一批，见 `EpisodeResolver.readSeries`）；没有时只读 `target` 那一份。
  func seriesProgress(
    for target: PlaybackTarget, context: EpisodePlaybackContext? = nil, onMissing: () -> Void = {}
  ) async -> EpisodeResolver.SeriesProgress? {
    if let context { return await seriesProgress(context) }
    return await withLocatedLibraryItem(target, onMissing: onMissing) { server, connection, found, read -> EpisodeResolver.SeriesProgress? in
      guard found.kind == .series else { return nil }
      let episodes = try await connection.episodes(seriesID: found.id)
        .continuationItems(using: read, on: connection, workTMDBID: found.externalIDs["tmdb"].flatMap(Int.init))
      return EpisodeResolver.seriesProgress(server: server, episodes: episodes, connection: connection)
    }
  }

  /// 读到这部剧在服务器上的观看进度（有 TMDB 编号时读各份副本）。调用方在进入前复核门禁并等过进度写回。
  private func seriesProgress(_ context: EpisodePlaybackContext) async -> EpisodeResolver.SeriesProgress? {
    guard scope.canContinue, allowsPlayback else { return nil }
    await reporter.waitForQueued(atMost: Self.pendingReportWait)
    return await episodeResolver.seriesProgress(context)
  }

  // MARK: - 按集播放（转发给 EpisodeResolver）

  /// 详情页每一集能不能播，与 `episodes` 一一对应：在各台可播放的服务器上找，确定有的优先，其次第一台有的（见 `EpisodeAvailability.resolve`）。
  /// 不提供应用内播放（后端版本过低、设置关闭、没有可播放的服务器）时返回 nil，详情页不显示播放状态。
  /// `forceRefresh` 时重新读各服务器上这部剧的集（比如重新进入详情页），不沿用缓存。
  func episodeAvailability(
    for episodes: [MoviePilotEpisode], context: EpisodePlaybackContext, forceRefresh: Bool = false
  ) async -> [EpisodeAvailability]? {
    guard scope.canContinue, allowsPlayback else { return nil }
    return await episodeResolver.episodeAvailability(
      for: episodes, context: context, forceRefresh: forceRefresh)
  }

  func beginPanelRead() -> PlaybackPanelRead { PlaybackPanelRead(timeout: panelReadTimeout) }

  /// 同 `episodeAvailability`，另外带回能播的集在服务器上的文件时长和观看进度。
  func episodePlaybackLookup(
    for episodes: [MoviePilotEpisode], context: EpisodePlaybackContext, forceRefresh: Bool = false,
    checking target: MoviePilotEpisode? = nil, checkingFile: ServerFileRef? = nil, panel: PlaybackPanelRead? = nil,
    onUpdate: (@MainActor (EpisodePlaybackLookup) -> Void)? = nil
  ) async -> EpisodePlaybackLookup? {
    guard scope.canContinue, allowsPlayback else { return nil }
    return await episodeResolver.episodePlaybackLookup(
      for: episodes, context: context, forceRefresh: forceRefresh, checking: target, checkingFile: checkingFile,
      panel: panel, onUpdate: onUpdate)
  }

  /// 单集面板显示的文件信息，见 `EpisodeResolver.episodeFileDetails`。
  func episodeFileDetails(
    for episode: MoviePilotEpisode, context: EpisodePlaybackContext, candidate: EpisodeFileCandidate? = nil,
    panel: PlaybackPanelRead? = nil
  ) async -> EpisodeFileDetails? {
    guard scope.canContinue, allowsPlayback else { return nil }
    let panel = panel ?? beginPanelRead()
    guard panel.remaining > .zero else { return nil }
    return await PlaybackMetadataLookup.withinTimeout(panel.remaining) {
      await self.episodeResolver.episodeFileDetails(for: episode, context: context, candidate: candidate, panel: panel)
    }
  }

  func setRemembered(
    _ candidate: EpisodeFileCandidate, context: EpisodePlaybackContext, episode: MoviePilotEpisode, remember: Bool
  ) async throws {
    guard scope.canContinue, allowsPlayback else { throw CancellationError() }
    try await episodeResolver.setRemembered(candidate, context: context, episode: episode, remember: remember)
  }

  func episodeFilePreferencesCleared(for series: Set<Int>) {
    for id in series { episodeResolver.fileChoiceChanged(id) }
  }

  /// 详情页「继续播放」一次判断：读这部剧的观看记录，观看记录那台的集索引按这一次读到的集建。
  /// 先等上一次播放的进度写回发完（最多 `pendingReportWait`），读到的才是刚看到的位置。
  func seriesContinuation(
    _ context: EpisodePlaybackContext, forceRefresh: Bool = false, visibleSource: PlaybackServer.Destination? = nil,
    onAvailability: (HeaderAvailability) -> Void = { _ in },
    onDecision: ((EpisodeResolver.SeriesContinuationRead) -> Bool)? = nil,
    orderHistory: EpisodeResolver.OrderHistory = { _ in nil }, choose: EpisodeResolver.ChooseEpisode = { _, _, _ in nil },
    prefetch: (EpisodeResolver.SeriesProgress, MoviePilotReads) async -> Void = { _, _ in }
  ) async -> EpisodeResolver.SeriesContinuationRead? {
    guard scope.canContinue, allowsPlayback else { return nil }
    await reporter.waitForQueued(atMost: Self.pendingReportWait)
    return await episodeResolver.seriesContinuation(
      context, forceRefresh: forceRefresh, visibleSource: visibleSource,
      onAvailability: onAvailability, onDecision: onDecision, orderHistory: orderHistory, choose: choose, prefetch: prefetch)
  }

  /// 试看的这一集整理好了：叫媒体服务器马上入库，不等它自己发现新文件（规则见 `EpisodeResolver.requestLibraryScan`）。
  func requestLibraryScan(context: EpisodePlaybackContext, scope: LibraryScanRequest) async {
    guard self.scope.canContinue, allowsPlayback else { return }
    await episodeResolver.requestLibraryScan(context: context, scope: scope)
  }

  /// 这部剧的补查结果可能变了：它的集索引按新结果重建，通知详情页重读。
  func evidenceChanged(_ tmdbID: Int) {
    episodeResolver.evidenceChanged(tmdbID)
  }

  func adjacentEpisode(
    _ direction: EpisodeNavigator.Direction, from playback: PreparedPlayback, refresh: Bool = false
  ) async throws -> EpisodeNavigator.Outcome {
    guard !playback.isManualOnly else { return .end }
    if let local = playback.connection as? DiscLibraryConnection, let queued = playback.episode {
      return try await withPlaybackAccess {
        try local.validateForReading()
        guard let inventory = local.queue?.inventory else { return .end }
        return try await inventory.adjacent(direction, from: queued, currentItemID: playback.item.id)
      }
    }
    return try await withPlaybackAccess { try await episodeResolver.adjacentEpisode(direction, from: playback, refresh: refresh) }
  }

  func playableEpisodes(inSeason season: Int, from playback: PreparedPlayback) async throws -> [EpisodeQueueEntry] {
    guard !playback.isManualOnly else { return [] }
    if let local = playback.connection as? DiscLibraryConnection, let queued = playback.episode {
      guard let inventory = local.queue?.inventory, season == inventory.work.season else { return [] }
      return try await withPlaybackAccess {
        try local.validateForReading()
        return try await EpisodeNavigator.playableEntries(in: queued.seasonEpisodes, status: { inventory.queueStatus($0) })
      }
    }
    return try await withPlaybackAccess { try await episodeResolver.playableEpisodes(inSeason: season, from: playback) }
  }

  func hideLocalDiscCard(_ card: DiscHomeCard) -> Bool {
    guard allowsPlayback, scope.canContinue, let connection = try? DiscLibraryConnection(scope: scope),
      let store = DiscWatchProgress.positions(on: connection, scope: scope) else { return false }
    return DiscHomeBookmark.hide(card, in: store)
  }

  func localDiscCards(limit: Int) -> [MediaServerPlayItem] {
    guard allowsPlayback, scope.canContinue, let connection = try? DiscLibraryConnection(scope: scope),
      let store = DiscWatchProgress.positions(on: connection, scope: scope) else { return [] }
    return DiscHomeBookmark.cards(in: store, limit: limit)
  }

  func hasLocalDiscHistory(on server: String) -> Bool {
    allowsPlayback && DiscWatchProgress.hasHistory(server: server, scope: scope)
  }

  /// 本机进度只提供查找线索。标题和观看资格来自当前用户可见的电影，失效记录不能挤走服务器的继续观看。
  func includingLocalDiscs(_ remote: [MediaServerPlayItem], on server: PlaybackServer,
    previous: [MediaServerPlayItem] = []) async -> [MediaServerPlayItem] {
    guard scope.canContinue, hasLocalDiscHistory(on: server.name) else { return remote }
    do {
      return try await serverPool.withNamedConnection(to: server) { connection in
        await DiscWatchProgress.checkBinding(on: connection, scope: self.scope)
        try self.scope.check()
        guard let store = DiscWatchProgress.positions(on: connection, scope: self.scope) else { return remote }
        let canFindDiscs = self.scope.apiService?.canOfferDiscSearch == true
        let records = store.all.values.filter { canFindDiscs || $0.context?.discBookmark == nil }
          .sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
        var seen = Set<String>()
        let ids = records.compactMap { $0.context?.itemID }.filter { seen.insert($0).inserted }
          .prefix(HomeViewModel.continueWatchingCount)
        guard !ids.isEmpty else { return remote }
        let verified: [ServerMediaItem]
        var pending = Set<String>()
        if connection.capabilities.contains(.batchItemLookup) {
          do { verified = try await connection.items(ids: Array(ids)) }
          catch where MoviePilotDiscLocator.temporaryCheckFailure(error) {
            verified = []
            pending = Set(ids)
          }
        } else if let mp = connection as? MoviePilotServerConnection {
          (verified, pending) = await mp.client.localResumeItems(Array(ids))
        } else { return remote }
        try self.scope.check()
        try connection.validateForReading()
        guard DiscWatchProgress.positions(on: connection, scope: self.scope)?.server == store.server else { return remote }
        let type = MediaServerType(rawValue: server.type.lowercased())
        var cards = DiscWatchProgress.cards(remote: remote, verified: verified, positions: records,
          server: store.server, type: type)
        // 仅在同一账号、同一绑定仍有效且单项核对暂时失败时保留旧卡。404、撤权和已清除的位置不保留。
        guard !pending.isEmpty, !previous.isEmpty else { return cards }
        let positions = store.all
        for card in previous {
          guard let context = card.localDisc, context.partition == store.server, pending.contains(context.itemID) else { continue }
          let position: LocalWatchPositions.Position?
          if context.discBookmark != nil {
            guard self.scope.apiService?.canOfferDiscSearch == true else { continue }
            position = DiscHomeBookmark.movie(for: context, in: store, positions: positions)?.position
          } else {
            position = positions.values.first { $0.context == context }
          }
          if let position { DiscWatchProgress.merge(position, into: &cards, type: type, fallback: card) }
        }
        return cards
      }
    } catch { return remote }
  }

  // MARK: - 电影的几份文件

  enum HeaderAvailability {
    case available(MediaServerItemRef?)
    case retryable, rechecking, unavailable
  }

  /// 首屏有了第一份可播文件即可使用。返回 false 时不再继续查其他服务器的续播点。
  typealias MovieDecisionHandler = @MainActor (MoviePlayDecision) -> Bool

  func movieSelection(
    for target: PlaybackTarget, resuming: MovieFileTarget? = nil,
    onDiscOnly: ((MediaServerItemRef?) -> Void)? = nil,
    onRejected: () -> Void = {},
    onAvailability: (@MainActor (HeaderAvailability) -> Void)? = nil,
    onReplacement: (@MainActor (MediaServerItemRef) -> Void)? = nil,
    onDecision: MovieDecisionHandler? = nil
  ) async -> MoviePlayDecision? {
    guard let (list, resumed, rejected) = await readMovieFiles(
      target, resuming: resuming, onAvailability: onAvailability, onDecision: onDecision) else { return nil }
    onDiscOnly?(list.discOnly)
    guard let file = resumed ?? list.automatic(in: list.options)?.file else {
      if rejected, list.unreadServers.isEmpty, list.discOnly == nil { onRejected() }
      // 确认所有服务器都没有才收起入口。未读到时仍可按入库线索重试。
      onAvailability?(list.unreadServers.isEmpty ? .unavailable : .available(nil))
      return nil
    }
    if case .libraryItem(let id, _, let owner, _) = target,
      let source = list.servers.first(where: { $0.name == owner }),
      !source.incomplete || source.checkedIDs.contains(id),
      !source.options.contains(where: { $0.id.itemID == id }) {
      let actual = source.options.first?.file ?? file
      onReplacement?(MediaServerItemRef(itemID: actual.id.itemID, server: actual.id.server, origin: .server(actual.destination)))
    }
    Logger.info(
      "[Playback] 电影观看进度：服务器 \(file.id.server)，条目 \(file.id.itemID)，"
        + "续播点 \(Int(file.item.resumePositionSeconds)) 秒，"
        + "时长 \(file.item.runtimeSeconds.map { "\(Int($0)) 秒" } ?? "未知")，已看完 \(file.watchState.completed)")
    return movieDecision(for: target, file: file)
  }

  // 搜索顺序会变。首屏选中的文件先按原身份核对，确实不可用时才按入库记录另找。
  private func movieDecision(for target: PlaybackTarget, file: MovieFile) -> MoviePlayDecision {
    guard case .libraryItem(_, let expected, _, _) = target else {
      return MoviePlayDecision(target: target, watchState: file.watchState)
    }
    return MoviePlayDecision(target: .movieFile(file.target(expected: expected), fallback: target), watchState: file.watchState)
  }

  func movieFileOptions(
    for target: PlaybackTarget, workTMDBID: Int?, originalLanguage: String? = nil, header: MovieFileTarget? = nil,
    onUpdate: (@MainActor (MovieFileList) -> Void)? = nil
  ) async -> MovieFileList? {
    let panel = MoviePanelRead(
      read: beginPanelRead(), workTMDBID: workTMDBID, originalLanguage: originalLanguage, header: header, onUpdate: onUpdate)
    return await readMovieFiles(target, panel: panel)?.list
  }

  private struct MoviePanelRead {
    let read: PlaybackPanelRead
    let workTMDBID: Int?
    let originalLanguage: String?
    let header: MovieFileTarget?
    let onUpdate: (@MainActor (MovieFileList) -> Void)?
  }

  private enum MovieSupplement: Sendable {
    case owner(FileMemoryOwner?)
    case parts([ServerMediaItem])
    case copies([ServerMediaItem], checked: Set<String>)
    case details(String, EpisodeFileDetails?)
  }

  /// 各台并行查找。只有在连接和作品都核实后才发布文件，归属、分卷与各份轨道可以独立完成。
  private func readMovieFiles(
    _ target: PlaybackTarget, panel: MoviePanelRead? = nil, resuming: MovieFileTarget? = nil,
    onAvailability: (@MainActor (HeaderAvailability) -> Void)? = nil,
    onDecision: MovieDecisionHandler? = nil
  ) async -> (list: MovieFileList, resumed: MovieFile?, rejected: Bool)? {
    guard scope.canContinue, allowsPlayback else { return nil }
    await reporter.waitForQueued(atMost: min(Self.pendingReportWait, panel?.read.remaining ?? Self.pendingReportWait))
    let read = reporter.progressRead
    // 首份命中只在这一轮目录内开放入口。换目录重算或整轮失败时撤销临时结果。
    var opened = false
    @MainActor func retract() {
      guard opened, self.scope.canContinue else { return }
      opened = false
      onAvailability?(.rechecking)
    }
    let result = try? await serverPool.withCatalog(panel: panel?.read) { catalog -> (MovieFileList, MovieFile?, Bool)? in
      retract()
      guard let lookup = try LibraryLookup(target, in: catalog), !lookup.servers.isEmpty,
        let api = self.apiService else { return nil }
      let memory = MovieFileMemory(data: api.accountData)
      let preferred = lookup.expected.flatMap(memory.preferredFile)
      let last = lookup.expected.flatMap(memory.lastPlayed)
      let saved = [preferred, last].compactMap { $0 }.filter { $0.owner != nil }
      var list = MovieFileList(
        servers: lookup.servers.map { .init(name: $0.name, destination: $0.destination, options: [], incomplete: true) },
        preferred: preferred, lastPlayed: last, searching: Set(lookup.servers.map(\.destination)))
      let firstFiles = SharedResult<Void>()
      var rejectedBy = Set<PlaybackServer.Destination>()
      @MainActor func checkRead() throws {
        try self.scope.check()
        guard lookup.servers.allSatisfy({ self.serverPool.isCurrent($0) }) else {
          throw PlaybackServerPool.CatalogChange.superseded
        }
      }
      @MainActor func publish() throws {
        try checkRead()
        panel?.onUpdate?(list)
      }
      // 沿用首轮请求。每台核对完分卷就参与比较，第三台离线不会拖住已读到的续播点。
      let compareProgress = onDecision != nil && lookup.servers.count > 1
      var finishedFiles: [MovieFile] = []
      var resumed: MovieFile?
      @MainActor func improveResume() {
        guard let better = resumed?.improvedResume(in: finishedFiles), let onDecision,
          (try? checkRead()) != nil, onDecision(self.movieDecision(for: target, file: better)) else { return }
        resumed = better
      }
      let reads = lookup.servers.enumerated().map { position, server in
        SharedAttempt<Void> { _ in
          defer {
            let searching = list.searching.remove(server.destination) != nil
            let verifying = list.verifying.remove(server.name) != nil
            if searching || verifying { try? publish() }
            if list.searching.isEmpty, firstFiles.result == nil { firstFiles.complete(with: .success(())) }
          }
          let records = saved.filter { $0.file.server == server.name }
          let (found, connection) = try await self.serverPool.withConnection(to: server, panel: panel?.read) { connection in
            let found = try await self.libraryItems(lookup, catalog: catalog, includingMediaSources: true, on: connection)
            return (found, connection)
          }
          if found.rejectedOriginalID { rejectedBy.insert(server.destination) }
          if let id = found.discOnlyID, list.discOnly == nil || lookup.owner == server.name {
            list.discOnly = MediaServerItemRef(itemID: id, server: server.name, origin: .server(server.destination))
          }
          // 直连在建连时已确认身份。中转只按入库 ID 读一项，核对归属不挡住文件展示。
          var owner: FileMemoryOwner?
          if (!found.items.isEmpty || found.hasMore) && (panel != nil || !records.isEmpty) {
            if connection is MoviePilotServerConnection {
              list.verifying.insert(server.name)
            } else {
              owner = try await self.serverPool.memoryOwner(for: server, on: connection)
            }
          }
          let visible = resuming ?? panel?.header
          var hints = records.filter { $0.owner?.matches(owner) == true }.map(\.file.itemID)
          if let visible, visible.destination == server.destination { hints.append(visible.file.itemID) }
          let listed = Set(found.items.map(\.id))
          // 首屏只等比已命中记录更优先的副本。面板后页失败时仍尽量补齐，但先发布已有文件。
          let needed = panel == nil ? Array(hints.prefix { !listed.contains($0) }) : hints
          let missing: Set<String> = found.hasMore ? Set(needed).subtracting(listed) : []
          @MainActor func options(for items: [ServerMediaItem]) async -> [MovieFileOption] {
            let preferredID = hints.first { id in items.contains { $0.id == id } }
            let existing = list.servers[position].options
            var result = [MovieFileOption]()
            for item in MovieFile.copies(in: items, preferredID: preferredID) {
              if let option = existing.first(where: { $0.id.itemID == item.id }) { result.append(option); continue }
              let id = ServerFileRef(server: server.name, itemID: item.id)
              let verified = lookup.expected.map { !$0.externalIDs.isEmpty && $0.accepts(item, strict: true) } ?? false
              let current = read.applying(to: item, on: connection)
              let history = await DiscWatchProgress.history(current, on: connection, scope: read.scope, includeBookmarks: panel != nil)
              let file = MovieFile(
                id: id, destination: server.destination, item: current,
                memoryOwner: owner, requiresExternalMatch: verified,
                localWatchState: history.latest.map(PlaybackWatchState.init(local:)))
              result.append(MovieFileOption(file: file, details: nil, isReadingDetails: panel != nil, bookmarks: history.bookmarks))
            }
            return result
          }
          @MainActor func show(_ options: [MovieFileOption], searching: Bool) throws {
            list.servers[position].options = options
            if !searching { list.searching.remove(server.destination) }
            let first = !options.isEmpty && list.firstServer == nil
            if first { list.firstServer = server.name }
            try publish()
            if first {
              opened = true
              onAvailability?(.available(nil))
              firstFiles.complete(with: .success(()))
            }
          }
          let initial = await options(for: found.items)
          list.servers[position] = .init(
            name: server.name, destination: server.destination, options: [], incomplete: found.incomplete,
            checkedIDs: found.checkedIDs ?? [])
          try show(initial, searching: !missing.isEmpty)
          guard !initial.isEmpty || !missing.isEmpty else { return }
          @MainActor func supplement(
            _ batch: [MovieFileOption], in group: inout ThrowingTaskGroup<MovieSupplement, Error>
          ) {
            let copies = batch.map(\.file.item)
            if copies.contains(where: { $0.hasMultipleParts || $0.partList == .unverified }) {
              group.addTask {
                .parts(try await read.includingParts(
                  copies, on: connection, budget: panel?.read.remaining ?? .seconds(MediaServerHTTP.quickTimeout)))
              }
            }
            guard let panel else { return }
            let current = list.automatic(in: list.options, header: panel.header)?.id
            for option in batch.sorted(by: { $0.id == current && $1.id != current }) {
              let file = option.file
              group.addTask(priority: file.id == current ? .userInitiated : .utility) { [scope = self.scope] in
                do {
                  return .details(file.id.itemID, try await PlaybackPreparation.fileDetails(
                    of: file.item, on: connection, scope: scope, workTMDBID: panel.workTMDBID,
                    originalLanguage: panel.originalLanguage, localDisc: file.watchState.localDisc))
                } catch {
                  try await PlaybackServerPool.rethrowIfInterrupted(error)
                  Logger.warning("[Playback] 播放选项没能读取文件信息（\(server.name)）：\(PlaybackError.message(for: error))")
                  return .details(file.id.itemID, nil)
                }
              }
            }
          }
          try await withThrowingTaskGroup(of: MovieSupplement.self) { group in
            if list.verifying.contains(server.name) {
              group.addTask {
                .owner(try await self.serverPool.memoryOwner(
                  for: server, on: connection, restoring: records.compactMap(\.owner)))
              }
            }
            if !missing.isEmpty, let expected = lookup.expected {
              group.addTask {
                do {
                  let items = try await self.serverPool.additionalCopies(
                    missing, matching: expected, on: connection, includingMediaSources: true)
                  return .copies(items, checked: missing)
                } catch {
                  try await PlaybackServerPool.rethrowIfInterrupted(error)
                  Logger.warning("[Playback] 补读电影副本失败（\(server.name)）：\(PlaybackError.message(for: error))")
                  return .copies([], checked: [])
                }
              }
            }
            supplement(initial, in: &group)
            // 补查可能替换合并版本的代表条目。分卷和轨道始终按实际条目 ID 回填。
            while let update = try await group.next() {
              switch update {
              case .copies(let extra, let checked):
                list.servers[position].checkedIDs.formUnion(checked)
                let merged = await options(for: found.items + extra)
                try show(merged, searching: false)
                let started = Set(initial.map(\.id))
                supplement(merged.filter { !started.contains($0.id) }, in: &group)
                continue
              case .owner(let owner):
                list.verifying.remove(server.name)
                // 上次播放的实例不影响用户另设首选。原首选缺少实例证明时只允许主动取消。
                let missingInstance = preferred?.file.server == server.name && preferred?.owner?.key == owner?.key
                  && preferred?.owner?.instance != nil && owner?.instance == nil
                for index in list.servers[position].options.indices {
                  list.servers[position].options[index].file.memoryOwner = missingInstance ? nil : owner
                }
              case .parts(let items):
                for item in items {
                  guard let index = list.servers[position].options.firstIndex(where: { $0.id.itemID == item.id }) else { continue }
                  list.servers[position].options[index].file.item = item
                  if item.needsPartRetry { list.servers[position].incompleteDetails = true }
                }
              case .details(let id, let details):
                guard let index = list.servers[position].options.firstIndex(where: { $0.id.itemID == id }) else { continue }
                list.servers[position].options[index].details = details
                list.servers[position].options[index].isReadingDetails = false
              }
              try publish()
            }
          }
          if compareProgress {
            finishedFiles += list.servers[position].options.map(\.file)
            improveResume()
          }
        }
      }
      defer { reads.forEach { $0.task.cancel() } }
      let limit = panel?.read.remaining ?? self.movieFilesWait
      let finished = await PlaybackMetadataLookup.withinTimeout(limit) { () -> Bool? in
        if panel != nil {
          for attempt in reads { _ = try? await attempt.completion.wait() }
          return true
        }
        guard (try? await firstFiles.wait()) != nil else { return nil }
        for record in saved {
          guard let index = lookup.servers.firstIndex(where: { $0.name == record.file.server }) else { continue }
          _ = try? await reads[index].completion.wait()
          if list.servers[index].options.contains(where: { record.matches($0.file) }) { return true }
        }
        guard let firstIndex = lookup.servers.firstIndex(where: { $0.name == list.firstServer }) else { return true }
        // 回前台时先复核按钮上正在续播的文件。它已不可用时才按首份命中重新选择。
        var current: MovieFile?
        if let resuming, let index = lookup.servers.firstIndex(where: { $0.destination == resuming.destination }) {
          _ = try? await reads[index].completion.wait()
          current = list.resumeFile(for: resuming)
        }
        if current == nil { _ = try? await reads[firstIndex].completion.wait() }
        if let current, !compareProgress {
          let copies = list.options.map(\.file).filter { $0.destination == current.destination }
          resumed = current.improvedResume(in: copies) ?? current
        }
        if compareProgress, let onDecision, (try? checkRead()) != nil,
          let first = current ?? list.automatic(in: list.options)?.file {
          // 等待记忆核对或分卷时，其他服务器的续播点可能已经读完。首屏只发布合并后的结果。
          let initial = first.improvedResume(in: finishedFiles) ?? first
          resumed = initial
          if onDecision(self.movieDecision(for: target, file: initial)) {
            for attempt in reads { _ = try? await attempt.completion.wait() }
          }
        }
        return true
      }
      try self.scope.check()
      for (index, attempt) in reads.enumerated() {
        switch attempt.completion.result {
        case .failure(let error):
          try PlaybackServerPool.rethrowIfInterrupted(error)
          Logger.warning("[Playback] 读电影文件失败（\(lookup.servers[index].name)）：\(PlaybackError.message(for: error))")
          fallthrough
        case nil:
          if panel != nil { list.servers[index].incompleteDetails = true }
        case .success: break
        }
        for row in list.servers[index].options.indices { list.servers[index].options[row].isReadingDetails = false }
      }
      list.searching.removeAll()
      list.verifying.removeAll()
      // 一台的其他分卷迟到，不影响它已确认的完播记录。包括按钮已经显示旧续播点的情况。
      if finished == nil, compareProgress, let first = resumed ?? list.automatic(in: list.options)?.file,
        !first.isPreferred, last?.matches(first) != true {
        let completed = list.options.map(\.file).filter { $0.watchState.completed && !$0.watchState.resumes }
        let known = Set(finishedFiles.map(\.id))
        resumed = first.improvedResume(in: finishedFiles + completed.filter { !known.contains($0.id) }) ?? first
      }
      let rejected = catalog.rejectsLibraryItem(owner: lookup.owner, origin: lookup.origin, rejectedBy: rejectedBy)
      return (list, resumed, rejected)
    }
    if result == nil { retract() }
    return result
  }

  /// 详情页的条目要去哪几台服务器上找、怎么核对。
  private struct LibraryLookup {
    let itemID: String
    let expected: LibraryItemExpectation?
    let owner: String?
    let origin: LibraryItemOrigin
    let servers: [PlaybackServer]

    init?(_ target: PlaybackTarget, in catalog: PlaybackServerCatalog) throws {
      switch target {
      case .libraryItem(let id, let expectation, let libraryOwner, _):
        (itemID, expected, owner) = (id, expectation, libraryOwner)
        servers = catalog.playable(preferring: libraryOwner)
      case .serverItem(let serverName, let id, _, _), .serverEpisode(let serverName, let id, _):
        (itemID, expected, owner) = (id, nil, nil)
        servers = [try catalog.serverForDirectItem(named: serverName, destination: target.destination)]
      case .seriesFile(let serverName, let judgement, _, _, _):
        guard let file = judgement.file else { return nil }
        (itemID, expected, owner) = (file.id, nil, nil)
        servers = [try catalog.serverForDirectItem(named: serverName, destination: target.destination)]
      case .movieFile, .episode, .localDisc, .libraryEpisode, .standaloneEpisode, .libraryVideo:
        return nil
      }
      origin = target.libraryOrigin
    }
  }

  /// 在可播放的服务器上找到详情页的整部剧，交给 `body` 读它的观看记录；第一台 `body` 给出结果的为准。
  /// 找法与起播相同（见 `prepare`）：入库条目按外部编号找、只在所属服务器上按 ID 兜底。
  /// 起播前先等上一次播放的进度写回发完（最多 `pendingReportWait`）。
  private func withLocatedLibraryItem<T>(
    _ target: PlaybackTarget, onMissing: () -> Void,
    _ body: @escaping (PlaybackServer, any MediaServerConnection, ServerMediaItem, PlaybackProgressRead) async throws -> T?
  ) async -> T? {
    guard scope.canContinue, allowsPlayback else { return nil }
    await reporter.waitForQueued(atMost: Self.pendingReportWait)
    let read = reporter.progressRead
    return try? await serverPool.withCatalog { catalog in
      guard let lookup = try LibraryLookup(target, in: catalog), self.scope.canContinue else { return nil }
      var missing = !lookup.servers.isEmpty
      for server in lookup.servers {
        do {
          let result = try await self.serverPool.withConnection(to: server) { connection -> T? in
            let found = try await self.libraryItems(lookup, catalog: catalog, on: connection).items.first
            try self.scope.check()
            guard let found else { return nil }
            missing = false
            return try await body(server, connection, found, read)
          }
          if let result { return result }
        } catch {
          try PlaybackServerPool.rethrowIfInterrupted(error)
          missing = false
          Logger.warning("[Playback] 读观看进度失败（\(server.name)）：\(PlaybackError.message(for: error))")
        }
      }
      if missing { onMissing() }
      return nil
    }
  }

  /// 一次读这台服务器上的这些条目，看各自有没有 TMDB 编号（剧是整部剧的编号）。
  /// 条目上的编号就是 MoviePilot 同步媒体库时读的那个，按它打开的详情页与这份文件一一对应。
  /// 不在服务器上的不在结果里；应用内播放不可用、服务器读不到或不能一次读多个时为 nil。
  func libraryCardItems(server: PlaybackServer, itemIDs: [String]) async -> [String: ServerMediaItem]? {
    guard scope.canContinue, allowsPlayback, !itemIDs.isEmpty else { return nil }
    let items = try? await serverPool.withNamedConnection(to: server) {
      connection -> [ServerMediaItem]? in
      // 这条连接不支持一次读多个条目时不猜，交给调用方按标题识别。
      guard connection.capabilities.contains(.batchItemLookup) else { return nil }
      return try await connection.items(ids: itemIDs)
    }
    guard let items = items ?? nil, scope.canContinue else { return nil }
    return Dictionary(items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
  }

  /// 只供识别用。按文件号查到单集时不缓存文件关系，下次仍核对所属剧，再复用整剧身份。
  private func displayWork(
    _ id: String, server: PlaybackServer, connection: any MediaServerConnection,
    batch: Bool = false, refresh: Bool
  ) async throws -> ServerMediaItem? {
    // 卡片持有的是加载列表时的连接。个人直连就绪后，仍属同一目标才按当前连接读写缓存。
    guard let server = serverPool.currentServer(named: server.name, destination: server.destination)
    else { throw CancellationError() }
    let key = PlaybackItemCache.WorkKey(item: .init(server: server, itemID: id),
      connection: connection.cacheIdentity, batch: batch)
    let works = scope.items.works
    if refresh { works.invalidate { $0.item == key.item } }
    return try await works.value(for: key, validate: {
      try scope.check()
      try connection.validateForReading()
      guard serverPool.currentServer(named: server.name, destination: server.destination)?.identity == server.identity
      else { throw CancellationError() }
    }) {
      let item: ServerMediaItem?
      if refresh, let mp = connection as? MoviePilotServerConnection {
        item = try await mp.client.detail(id, timeout: MediaServerHTTP.quickTimeout, forceRefresh: true)?.item()
      } else if batch {
        item = try await connection.items(ids: [id]).first { $0.id == id }
      } else {
        item = try await connection.item(id: id, timeout: MediaServerHTTP.quickTimeout)
      }
      guard let item, item.id == key.item.itemID else { return nil }
      var summary = ServerMediaItem(id: item.id, kind: item.kind, name: item.name,
        hasFile: false, externalIDs: item.externalIDs, seriesID: item.seriesID)
      summary.addedAt = item.addedAt
      return summary
    }
  }

  /// 仅聚焦停留和用户操作允许单条读取，列表里即使只有一张卡也不逐条请求详情。
  func libraryCardItem(
    server: PlaybackServer, itemID: String, identityOnly: Bool = false, refresh: Bool = false
  ) async -> ServerMediaItem? {
    try? await withPlaybackAccess {
      try await serverPool.withNamedConnection(to: server) { connection in
        if identityOnly {
          return try await self.displayWork(itemID, server: server, connection: connection,
            batch: connection.capabilities.contains(.batchItemLookup), refresh: refresh)
        }
        let item: ServerMediaItem?
        if connection.capabilities.contains(.batchItemLookup) {
          item = try await connection.items(ids: [itemID]).first { $0.id == itemID }
        } else {
          item = try await connection.item(id: itemID, timeout: MediaServerHTTP.quickTimeout)
        }
        guard let item, item.id == itemID else { return nil }
        return item
      }
    }
  }

  /// 详情和预热只使用按外部编号确认的身份。
  func resumeItemIdentity(
    serverName: String, itemID: String, destination: PlaybackServer.Destination? = nil,
    focusedItem: ServerMediaItem? = nil
  ) async -> MediaInfo? {
    let work = await lookupServerWork(
      serverName: serverName, itemID: itemID, destination: destination, focusedItem: focusedItem)
    return work?.identity
  }

  /// 搜索还可以使用核对过归属的作品名。单集只取所属整剧的编号和标题。
  /// 详情和搜索在关闭应用内播放时仍可用，不能依赖播放预载。
  func lookupServerWork(
    serverName: String, itemID: String, destination: PlaybackServer.Destination?,
    focusedItem: ServerMediaItem? = nil, refresh: Bool = false
  ) async -> (identity: MediaInfo?, title: String?, type: String, itemID: String)? {
    guard scope.canContinue,
      let catalog = try? await serverPool.catalog(),
      let server = try? catalog.serverForDirectItem(named: serverName, destination: destination)
    else { return nil }
    guard scope.canContinue else { return nil }
    var verified: (title: String?, type: String, itemID: String)?
    let identity = await PlaybackMetadataLookup.withinTimeout { () -> MediaInfo? in
      let work = try? await self.serverPool.withNamedConnection(to: server) { connection -> ServerMediaItem? in
        let item: ServerMediaItem?
        if let focusedItem { item = focusedItem }
        else { item = try await self.displayWork(itemID, server: server, connection: connection, refresh: refresh) }
        guard let item, item.id == server.playbackItemID(itemID) else { return nil }
        switch item.kind {
        case .episode:
          guard let parent = item.seriesID,
            let series = try await self.displayWork(parent, server: server, connection: connection, refresh: refresh),
            series.kind == .series, series.id == parent else { return nil }
          return series
        case .movie, .series: return item
        case .video, .other: return nil
        }
      }
      guard let work, self.scope.canContinue else { return nil }
      // 连接池核对条目归属后即可保留片名，后续豆瓣详情只使用本次反查的剩余时间。
      let type = work.kind == .movie ? "电影" : "电视剧"
      verified = (MediaIdentifier.normalizedString(work.name), type, work.id)
      guard let query = PlaybackMetadataLookup.lookupMedia(externalIDs: work.externalIDs, type: type)
      else { return nil }
      if let tmdbID = query.tmdb_id {
        return MediaInfo(tmdb_id: tmdbID, source: "themoviedb", title: work.name, type: type)
      }
      return await PlaybackMetadataLookup.mediaDetail(of: work, type: type, scope: self.scope)
    }
    guard scope.canContinue, let verified,
      serverPool.currentServer(named: serverName, destination: server.destination) != nil
    else { return nil }
    return (identity, verified.title, verified.type, verified.itemID)
  }

  private func libraryItems(
    _ lookup: LibraryLookup, catalog: PlaybackServerCatalog, includingMediaSources: Bool = false,
    on connection: any MediaServerConnection
  ) async throws -> ServerItemSearch {
    try await libraryItems(
      lookup.itemID, expected: lookup.expected, owner: lookup.owner, catalog: catalog, origin: lookup.origin,
      includingMediaSources: includingMediaSources, on: connection)
  }

  /// 在一台服务器上找详情页的条目（电影或整部剧），返回这台服务器自己的条目（ID 可能与 MoviePilot 给的不同）。
  /// 先按外部编号找（同一部片在各台服务器上 ID 不同也能找到），几个媒体库各有一份时都返回；
  /// 找不到再按 MoviePilot 给的 ID 兜底（见 `PlaybackServerPool.idFallbackStrictness`），最多一份。
  /// 都没找到、但其中一步出错时抛出那个错误（先报按外部编号查找的）：无法确认这台上没有。
  private func libraryItems(
    _ itemID: String, expected: LibraryItemExpectation?, owner: String?, catalog: PlaybackServerCatalog,
    origin: LibraryItemOrigin, includingMediaSources: Bool = false, findDisc: Bool = false,
    on connection: any MediaServerConnection
  ) async throws -> ServerItemSearch {
    guard let expected else {
      let found = try await connection.item(id: itemID, timeout: MediaServerHTTP.quickTimeout)
      return ServerItemSearch(items: [found].compactMap { $0 })
    }
    let policy = catalog.itemIDPolicy(on: connection.serverName, owner: owner, origin: origin)
    return try await serverPool.libraryCopies(
      matching: expected, on: connection, originalID: itemID,
      strictness: policy.strictness(on: connection.serverName, owner: owner, expected: expected),
      includingMediaSources: includingMediaSources, findDisc: findDisc)
  }

  // MARK: - 解析

  private func isPlaying(_ session: PlaybackSession) -> Bool {
    guard case .playing(let current) = phase else { return false }
    return current === session
  }

  /// 媒体服务器配置很少变化，平时用会话缓存；解析失败时重新读一次，
  /// 配置确实变了才用新配置重试。遇到证书错误的服务器只尝试用户新配置的连接地址。
  private func prepare(
    _ target: PlaybackTarget, media: MediaInfo?, prewarm: PlaybackPrewarmRequest, discRequest: DiscRequest? = nil,
    localDisc: LocalWatchPositions.Context? = nil
  ) async throws -> (playback: PreparedPlayback, prewarm: PlaybackPrewarmState?) {
    await reporter.waitForQueued(atMost: Self.pendingReportWait)
    let read = reporter.progressRead
    if case .localDisc(let inventory, let episode) = target {
      return (try await prepareLocal(inventory, episode: episode, media: media, read: read), nil)
    }
    var certificateFailures: [String: MediaServerError] = [:]
    do {
      return try await serverPool.withCatalog(policy: .preparation) { catalog in
        try await self.prepare(
          target, catalog: catalog, media: media, prewarm: prewarm, read: read, certificateFailures: &certificateFailures,
          discRequest: discRequest, localDisc: localDisc)
      }
    } catch {
      // 已有本人可读的 MP 候选时，服务器没有对应条目仍可按原入口独立播放。借用管理员登录时只播本人看得到的条目。
      guard let inventory = discRequest?.inventory, inventory.work.season == nil, scope.apiService?.canReadLocalDisc == true,
        (error as? PlaybackError) == .notFound || (error as? PlaybackError) == .noPlayableServer
          || MoviePilotDiscLocator.temporaryCheckFailure(error) else { throw error }
      try scope.check()
      return (try await prepareLocal(inventory, episode: nil, media: media, read: read), nil)
    }
  }

  private func prepare(
    _ target: PlaybackTarget, catalog: PlaybackServerCatalog, media: MediaInfo?,
    prewarm request: PlaybackPrewarmRequest, read: PlaybackProgressRead, certificateFailures: inout [String: MediaServerError],
    discRequest: DiscRequest? = nil, localDisc: LocalWatchPositions.Context? = nil,
    excluding failed: MovieFileTarget? = nil, initialError: Error? = nil
  ) async throws -> (playback: PreparedPlayback, prewarm: PlaybackPrewarmState?) {
    let findDisc = discRequest != nil
    // 找回的集号只补队列。原文件的进度、版本和归属仍走按文件续播的复核。
    var target = target
    var recoveredQueue: QueuedEpisode?
    if case .episode(let queued, _) = target, case .originalFile(let resume) = queued.intent,
      let file = queued.preferredFile, file.itemID == resume.file?.id,
      let destination = queued.continuationDestination {
      recoveredQueue = queued
      target = .seriesFile(serverName: file.server, judgement: resume.originalFile, tmdbID: queued.context.tmdbID,
        destination: destination, episode: nil)
    }
    let itemID: String
    let expected: LibraryItemExpectation?
    var owner: String?
    let candidates: [PlaybackServer]
    /// 「继续播放」判断时读到的这份（见 `PlaybackTarget.seriesFile`）和那部剧的 TMDB 编号。
    var judged: (judgement: EpisodeFileJudgement, tmdbID: Int)?
    switch target {
    case .libraryItem(let id, let expectation, let libraryOwner, _):
      itemID = id
      expected = expectation
      owner = libraryOwner
      candidates = catalog.playable(preferring: libraryOwner).filter {
        !findDisc || libraryOwner == nil || $0.name == libraryOwner
      }
      guard !candidates.isEmpty else { throw PlaybackError.noPlayableServer }
    case .movieFile(let movie, let fallback):
      itemID = movie.file.itemID
      expected = movie.expected
      owner = movie.file.server
      do {
        candidates = [try catalog.serverForDirectItem(named: movie.file.server, destination: movie.destination)]
      } catch where fallback != nil {
        candidates = []
      }
    case .serverItem, .seriesFile, .serverEpisode:
      let serverName: String
      if case .seriesFile(let name, let judgement, let tmdbID, _, _) = target, let file = judgement.file {
        (serverName, itemID) = (name, file.id)
        judged = (judgement, tmdbID)
      } else if let key = target.serverFile {
        // 豆瓣等详情页的指定文件不会自动重算，换服后提示重新进入页面。
        if media != nil { try serverPool.checkDestination(target.destination) }
        (serverName, itemID) = (key.server, key.itemID)
      } else {
        throw PlaybackError.notFound
      }
      expected = nil
      candidates = [try catalog.serverForDirectItem(named: serverName, destination: target.destination)]
    case .localDisc(let inventory, let episode):
      return (try await prepareLocal(inventory, episode: episode, media: media, read: read), nil)
    case .libraryVideo(let video, let pick):
      let server = try catalog.serverForDirectItem(named: video.server.name, destination: video.server.destination)
      let playback = try await serverPool.withConnection(to: server) { connection in
        try await video.prepare(on: connection, read: read, pick: pick)
      }
      return (playback, nil)
    case .standaloneEpisode(let source, let listed):
      let server = try catalog.serverForDirectItem(named: source.name, destination: source.destination)
      let playback = try await serverPool.withConnection(to: server) { connection in
        guard let current = try await connection.item(id: listed.id, timeout: nil),
          ServerEpisodeIndex.matchesDirectFile(listed, current, matchedEpisode: false) else { throw PlaybackError.notFound }
        let plan = try await PlaybackPreparation.prepare(current, on: connection, read: read)
        var result = try await plan.prepareStream(using: read)
        result.playbackDestination = source.destination
        return result
      }
      return (playback, nil)
    case .libraryEpisode(let entry, let pick):
      let server = try catalog.serverForDirectItem(named: entry.series.server.name, destination: entry.series.server.destination)
      let playback = try await serverPool.withConnection(to: server) { connection in
        try await entry.prepare(on: connection, read: read, pick: pick)
      }
      return (playback, nil)
    case .episode(let queued, let acceptance):
      var plan = try await episodeResolver.prepareEpisode(
        queued, accepting: acceptance, catalog: catalog, findDisc: findDisc, certificateFailures: &certificateFailures)
      plan.discInventory = discRequest?.inventory
      var playback = try await plan.prepareStream(using: read)
      playback.playbackDestination = catalog.playableServer(named: playback.connection.serverName)?.destination
      return (playback, nil)
    }

    // 详情页电影要确认取流成功才停止找副本。其他入口选定条目后就结束查找，取流失败不重选。
    enum Candidate {
      case movie(PreparedPlayback)
      case plan(PlaybackPlan)
    }
    var firstError = initialError
    var deferredDisc: (PlaybackPlan, PlaybackServer.Destination)?
    for server in candidates {
      let prepared: (candidate: Candidate, prewarm: PlaybackPrewarmState?)?
      do {
        prepared = try await serverPool.withPreparationConnection(
          to: server, certificateFailures: &certificateFailures
        ) { connection in
          try await request.waitForRequiredItem(on: server, scope: self.scope)
          let items: [ServerMediaItem]
          if let movie = target.movieFile {
            // 作品搜索可能只列出别的副本。指定文件只在原目标上按其 ID 复核。
            let fresh = try await self.serverPool.currentItem(movie.file.itemID, on: connection)
            items = [fresh].compactMap { $0 }
          } else {
            items = try await self.libraryItems(
              itemID, expected: expected, owner: owner, catalog: catalog, origin: target.libraryOrigin, findDisc: findDisc, on: connection).items
          }
          try self.scope.check()
          if expected?.kind == .movie, !findDisc {
            let result = try await self.prepareMovie(
              items, on: connection, server: server, target: target, excluding: failed,
              media: media, read: read, prewarm: request, deferredDisc: &deferredDisc)
            return result.map { (.movie($0.playback), $0.prewarm) }
          }
          let found = items.first.map { connection.playbackDetail($0, matching: judged?.judgement.file) }
          if let judged {
            guard let item = found, item.id == itemID, item.kind == .episode,
              ServerEpisodeIndex.admit(item, as: judged.judgement) == .same
            else {
              Logger.info("[Playback] “\(connection.serverName)”上的续播文件已消失或发生变化，重新判断")
              self.episodeIndexRefreshes.send(judged.tmdbID)
              throw PlaybackError.episodeUnavailable(Self.seriesFileChangedMessage)
            }
          }
          guard let item = found else { return nil }
          if findDisc {
            guard item.kind == .movie else { throw PlaybackError.unsupportedItemType }
            if let file = target.serverFile,
              file.server != connection.serverName || server.playbackItemID(file.itemID) != item.id {
              throw PlaybackError.notFound
            }
            if let movie = target.movieFile, !movie.expected.accepts(item, strict: movie.requiresExternalMatch) {
              throw PlaybackError.notFound
            }
            if let inventory = discRequest?.inventory {
              guard let media, inventory.work == DiscWork(media), !item.discMetadata.denied else { throw DiscError.changed }
              guard let ids = item.discMetadata.identities(item.externalIDs), inventory.work.matchesMovie(ids)
              else { throw PlaybackError.notFound }
            }
            var plan = PlaybackPlan.discOnly(item, on: connection)
            plan.discInventory = discRequest?.inventory
            plan.searchLibrary = plan.discInventory == nil
            plan.discExpectation = target.discExpectation(media: media)
            if let media, media.type == "电影" {
              let details = await PlaybackMetadataLookup.metadata(for: item, media: media, on: connection, scope: self.scope)
              plan.moviePilot = details?.metadata
              plan.workTMDBID = details?.workTMDBID
            }
            return (.plan(plan), nil)
          }
          let result = try await PlaybackPreparation.prepare(
            item.admitted(as: judged?.judgement), on: connection, media: media, read: read, target: target,
            server: server, prewarm: request, localDisc: localDisc)
          return (.plan(result.playback), result.prewarm)
        }
      } catch {
        try PlaybackServerPool.rethrowIfInterrupted(error)
        if let disc = error as? DiscError {
          guard !findDisc, target.allowsMovieCopyFallback, DiscError.allowsServerFallback(disc) else { throw error }
        }
        if firstError == nil { firstError = error }
        continue
      }
      guard let prepared else { continue }
      var playback: PreparedPlayback = switch prepared.candidate {
      case .movie(let ready): ready
      case .plan(let plan): try await plan.prepareStream(using: read)
      }
      if var queued = recoveredQueue, case .originalFile(let resume) = queued.intent, resume.recovery?.verified == true,
        let id = queued.episode.tmdbEpisodeID, id == resume.tmdbEpisodeID, let api = scope.apiService,
        ServerEpisodeIndex.admit(playback.item, as: resume) == .same {
        queued.intent = .episode
        playback.item = playback.item.admitted(as: resume)
        playback.episode = queued
        playback.moviePilot = PlaybackMetadataLookup.metadata(for: queued, api: api)
      }
      playback.playbackDestination = server.destination
      return (playback, prepared.prewarm)
    }
    if case .movieFile(let movie, let fallback) = target {
      // 手选文件失效时让用户重选。自动选择只保留实际读取或取流失败的原因，未命中继续查其他副本。
      guard !findDisc, let fallback else { throw firstError ?? PlaybackError.episodeUnavailable("播放文件已变化，请重新选择") }
      return try await prepare(
        fallback, catalog: catalog, media: media, prewarm: request, read: read,
        certificateFailures: &certificateFailures, excluding: movie, initialError: firstError)
    }
    if firstError == nil || firstError as? PlaybackError == .unsupported(.noSource) {
      try checkLibraryTarget(target)
      if let (plan, destination) = deferredDisc {
        try serverPool.checkDestination(destination)
        var playback = try await plan.prepareStream(using: read)
        playback.playbackDestination = destination
        return (playback, nil)
      }
    }
    throw firstError ?? PlaybackError.notFound
  }

  private func prepareMovie(
    _ items: [ServerMediaItem], on connection: any MediaServerConnection, server: PlaybackServer,
    target: PlaybackTarget, excluding failed: MovieFileTarget?, media: MediaInfo?, read: PlaybackProgressRead,
    prewarm: PlaybackPrewarmRequest, deferredDisc: inout (PlaybackPlan, PlaybackServer.Destination)?
  ) async throws -> (playback: PreparedPlayback, prewarm: PlaybackPrewarmState?)? {
    var seen = Set<String>()
    if let failed, failed.destination == server.destination { seen.insert(failed.file.itemID) }
    var firstError: Error?
    for item in items where seen.insert(item.id).inserted {
      if let movie = target.movieFile {
        guard item.id == movie.file.itemID, item.kind == .movie, item.hasFile,
          movie.expected.accepts(item, strict: movie.requiresExternalMatch) else { continue }
      }
      do {
        let result = try await PlaybackPreparation.prepare(
          item, on: connection, media: media, read: read, target: target, server: server, prewarm: prewarm,
          localDisc: target.movieFile?.localDisc)
        // 自动选副本时先试完普通流。无兼容流的副本不能抢先弹出选盘，或挡住另一个可续播的文件。
        if result.playback.findDisc, target.movieFile?.localDisc == nil {
          switch target {
          case .libraryItem, .movieFile(_, .some):
            if case .libraryItem = target, deferredDisc == nil, !item.discMetadata.movieRoots.isEmpty {
              deferredDisc = (result.playback, server.destination)
            }
            // 已找到条目但没有可播放的流。后续副本仍可成功，查找失败不能覆盖本次取流的原因。
            if firstError == nil { firstError = PlaybackError.unsupported(.noSource) }
            continue
          default: break
          }
        }
        return (try await result.playback.prepareStream(using: read), result.prewarm)
      } catch {
        try PlaybackServerPool.rethrowIfInterrupted(error)
        try scope.check()
        if target.movieFile != nil || (error as? MediaServerError)?.reason.isServerWide == true { throw error }
        if let disc = error as? DiscError, !DiscError.allowsServerFallback(disc) { throw disc }
        if firstError == nil { firstError = error }
      }
    }
    if let firstError { throw firstError }
    return nil
  }

  // MARK: - 播放

  private var accountTrackStore: TrackMemoryStore {
    apiService.map { TrackMemoryStore(accountData: $0.accountData) } ?? .disabled
  }

  /// 复用播放作用域与播放器界面，生命周期和备用线路由预告片页面管理。
  func trailerSession(for plan: TrailerPlan, route: PlaybackRoute, origin: TrailerPlan.Origin) -> PlaybackSession {
    PlaybackSession(prepared: plan.prepare(route, origin: origin), startPosition: 0, reporter: reporter,
      trackStore: accountTrackStore, startup: PlaybackStartup(requested: .now))
  }

  private func start(
    _ prepared: PreparedPlayback, target: PlaybackTarget, requested: ContinuousClock.Instant,
    prewarm: PlaybackPrewarmState?
  ) {
    do { try prepared.connection.validateForReading() }
    catch {
      failPreparation(error, for: target)
      return
    }
    let session = PlaybackSession(
      prepared: prepared, startPosition: prepared.resumePosition ?? 0, reporter: reporter,
      trackStore: accountTrackStore,
      versionStore: scope.versionStore,
      startup: PlaybackStartup(requested: requested, prewarm: prewarm))
    session.bindingNotice = { [weak self] connection in
      guard let server = self?.serverPool.takeBindingWarning(for: connection) else { return nil }
      return EmbyServerConnection.bindingNotice(server: server.name, savesProgress: true)
    }
    if !prepared.isManualOnly { session.episodeQueue = self }
    if !prepared.isManualOnly, let destination = prepared.playbackDestination, let account = apiService?.accountData,
      let partition = account.preferencePartitionID,
      let owner = serverPool.playbackMemoryOwner(on: prepared.connection, destination: destination, since: requested) {
      let movie: LibraryItemExpectation = switch target {
      case .movieFile(let choice, _): choice.expected
      case .libraryItem(_, let expected, _, _): expected
      default: .init(mediaType: "电影", externalIDs: prepared.item.externalIDs, primarySource: "tmdb")
      }
      let id = ServerFileRef(server: prepared.connection.serverName, itemID: prepared.item.id)
      let isMovie = prepared.item.kind == .movie
      session.onFirstMainPosition = { [weak self] series in
        guard let self, self.scope.canContinue, self.serverPool.isCurrent(destination),
          account.preferencePartitionID == partition else { return }
        if let series {
          EpisodeFileMemory(data: account).recordPlayback(series: series, server: id.server, owner: owner)
        } else if isMovie {
          MovieFileMemory(data: account).recordPlayback(.init(file: id, owner: owner), for: movie)
        }
      }
    }
    session.onFailure = { [weak self, weak session] failure in
      // 已有切换时由它的结果决定去向，旧文件不能再取消切换，也不能在新请求失败后继续播放。
      guard let self, let session, self.isPlaying(session), session.switchTask == nil else { return }
      if let interruption = session.interruption {
        session.onInterruption?(.interrupted(interruption.message))
        return
      }
      guard let action = failure.recovery else {
        self.finishSession(session, next: .failed(Failure(message: failure.message)))
        return
      }
      let previous = session.playback.version
      let previousName = session.playback.displayedVersionName
      self.switchItem(.recovery(action, reason: failure.message), in: session) { [weak session] result in
        guard case .switched = result, let session else { return }
        session.onAutomaticItemReplaced?()
        let actual = session.playback
        switch actual.transition.operation {
        case .retry where actual.version.identity != previous.identity:
          session.onNotice?(PlaybackFailureMessage.versionSwitched(to: actual.versionSource.name))
        case .restore(let target):
          session.onNotice?(PlaybackFailureMessage.versionSwitchedBack(from: previousName, to: target.name))
        default: break
        }
      }
    }
    phase = .playing(session)
    if prepared.item.kind == .episode {
      let deferred = target.prewarmsItemOnly(on: prepared.connection)
      if prepared.libraryEpisode?.directory.partial == true {
        session.loadEpisodeContext(includingQueue: true, lookupMetadata: false)
      } else if deferred || (target.isServerEpisode && prepared.queueContext == nil) {
        session.loadEpisodeContext(includingQueue: target.isServerEpisode, lookupMetadata: deferred)
      }
    }
  }

  /// 全部版本失败时保留全屏界面，复用详情页的深链判断决定是否提供「跳转媒体库」。
  private func presentVersionFailure(
    _ failure: PlaybackSwitch.Exhausted, in session: PlaybackSession
  ) {
    let connection = session.connection
    let itemID = session.item.id
    let message = PlaybackFailureMessage.versionFailureMessage(reason: failure.reason, attemptedCount: failure.count)
    let task = Task { [weak self, weak apiService] in
      let result = await apiService?.resolveMediaServerAppURL(
        serverName: connection.serverName, itemID: itemID, serverID: connection.serverID)
      guard let self, !Task.isCancelled else { return }
      guard self.scope.canContinue else {
        self.phase = .idle
        return
      }
      self.phase = .failed(Failure(message: message, libraryAppURL: result?.url))
    }
    finishSession(session, next: .resolvingFailureLink(message: message, task: task))
  }

  // MARK: - 换集、换版本、切段与首帧前恢复

  /// 共用切换任务，后一次操作取代未完成的前一次操作。
  func switchItem(
    _ request: PlaybackSwitch, in session: PlaybackSession, completion: @escaping (SwitchResult) -> Void
  ) {
    guard scope.isActive, isPlaying(session),
      request.isRestart == (session.interruption != nil), !request.isRestart || session.switchTask == nil
    else {
      completion(.discarded)
      return
    }
    let requested = ContinuousClock.now
    let origin = session.switchOrigin
    let read = reporter.progressRead
    session.beginSwitch()
    session.switchTask = Task { [weak self, weak session] in
      let outcome: Result<PreparedPlayback, Error>
      do {
        guard let coordinator = self else { throw CancellationError() }
        let next = try await coordinator.withPlaybackAccess {
          try await request.prepare(
            from: origin, read: read, resolver: coordinator.episodeResolver)
        }
        try next.connection.validateForReading()
        outcome = .success(next)
      } catch {
        outcome = .failure(error)
      }
      // 切换任务被取代时由新任务接管。用户关闭选盘只取消本次选择，仍需通知界面。
      guard let self, let session, !Task.isCancelled else { return }
      session.switchTask = nil
      let result: SwitchResult
      if !self.isPlaying(session) || !self.scope.isActive {
        result = .discarded
      } else {
        switch outcome {
        case .success(let prepared):
          session.replaceItem(with: prepared, startup: PlaybackStartup(requested: requested),
            skippingCredits: request.skipsCredits)
          result = .switched
        case .failure(is CancellationError) where request.isDiscRecovery:
          self.finishSession(session, next: .idle)
          result = .discarded
        case .failure(is CancellationError) where request.isRestart:
          result = .discarded
        case .failure(let error) where session.interruption != nil:
          // 旧文件在准备换集时中断，换集又失败，仍然可以重试旧文件。
          let message = self.scope.failureMessage(for: error)
          result = .failed(request.isRestart ? message : session.interruption?.message ?? message)
        case .failure(let failure as PlaybackSwitch.Exhausted):
          self.presentVersionFailure(failure, in: session)
          result = .discarded
        case .failure(let error) where !session.canKeepPlaying:
          // 原文件已失败，无论当前在准备手选版本还是自动恢复，都不能留在原文件。
          self.finishSession(session, next: self.failurePhase(error))
          result = .discarded
        case .failure(let error) where error is CancellationError:
          result = .discarded
        case .failure(let error):
          let message = self.scope.failureMessage(for: error)
          Logger.warning("[Playback] 切换条目失败: \(message)")
          result = .failed(message)
        }
      }
      if case .failure = outcome { session.resumeProgressNoticesAfterFailedSwitch() }
      completion(result)
    }
  }

  private func fail(_ error: Error) {
    phase = failurePhase(error)
  }

  private func failurePhase(_ error: Error, retry: DiscRetry? = nil) -> Phase {
    let message = scope.failureMessage(for: error)
    Logger.error("[Playback] 应用内播放失败: \(message)")
    return .failed(Failure(message: message, retry: retry))
  }
}
