import Combine
import Foundation

/// 文件是否可用与清单能否证明缺集分别判断。
nonisolated struct ServerEpisodeRead: Sendable {
  struct Gap: Sendable {
    let season: Int?
    let reason: String
    enum Kind: Sendable { case incomplete, possibleNextPage, conflictingIDs }
    var kind: Kind = .incomplete
  }

  struct Season: Hashable, Sendable {
    let seriesID: String
    let id: String?
    /// 无法安全地按原生编号核对时仍保留季，避免将未能核对当成确认缺集。
    let number: Int?
    let listed: [String: Int]
  }

  /// 只记录未能读取的原生季。冲突的编号不能当作临时读取失败。
  struct UnreadSeason: Hashable, Sendable {
    let id: String?
    let number: Int?

    func contains(_ item: ServerMediaItem) -> Bool {
      if let id, let original = item.episodeSeasonID { return id == original }
      return number != nil && number == item.seasonNumber
    }
  }

  var items: [ServerMediaItem]
  var seasonOrder: [LibraryEpisodeDirectory.Season] = []
  var seasonTitles: [LibraryEpisodeDirectory.Season: String] = [:]
  /// 仅用于目录分组。保留分集自己的原始字段供播放、合并集和观看标记核对。
  var seasonOverrides: [String: LibraryEpisodeDirectory.Season] = [:]
  var unreadSeasons: Set<UnreadSeason> = []
  var gaps: [Gap] = []
  var supplementalSeasons: [Season] = []

  /// 只撤销已无法使用的整剧动作。补查多找到几集并不改变原文件的归属。
  static func blocksKnownFile(_ items: [ServerMediaItem], gaps: [Gap]) -> Bool {
    gaps.contains { $0.kind == .conflictingIDs } || (!gaps.isEmpty && !items.contains { $0.hasFile })
  }

  /// 有 TMDB 集列表的详情页还会按单集身份核对下一集，这里只检查已知文件是否可用。
  static func checkContinuation(_ items: [ServerMediaItem], gaps: [Gap]) throws {
    guard blocksKnownFile(items, gaps: gaps), let gap = gaps.first else { return }
    throw PlaybackError.episodeUnavailable(gap.reason)
  }

  @MainActor func continuationItems(
    using read: PlaybackProgressRead, on connection: any MediaServerConnection, workTMDBID: Int?
  ) async throws -> [ServerMediaItem] {
    let files = try await read.includingParts(items, on: connection, workTMDBID: workTMDBID, checkingContinuation: true)
    try Self.checkContinuation(files, gaps: gaps)
    // 满页只说明可能存在下一页。实际未读到的季才会让按服务器顺序推算的起点不可靠。
    let unread = gaps.filter { $0.kind == .incomplete }
    guard !unread.isEmpty else { return files }
    let next = PlaybackEpisodeProgress.upNext(in: files)
    if next?.resumes == true { return files }
    let last = PlaybackEpisodeProgress.lastWatched(in: files)
    let first = PlaybackEpisodeOrder.firstEpisode(in: files)
    // 有完播记录却没有下一集时，清单不足以证明整剧已看完，不能回到第一集。
    let target = next?.episode ?? (last == nil ? first : nil)
    for gap in unread {
      if gap.season == 0, let regular = first?.seasonNumber, regular > 0 { continue }
      if let season = gap.season, let end = target?.seasonNumber, end > 0 {
        if let start = last?.seasonNumber, season < start { continue }
        if season > end { continue }
      }
      throw PlaybackError.episodeUnavailable(gap.reason)
    }
    return files
  }
}

/// 已返回的副本和后续页的读取状态。只有主动翻页的面板才把未读全作为重试提示。
nonisolated struct ServerItemSearch: Sendable {
  var items: [ServerMediaItem] = []
  /// 已按原编号读过条目，且条目不存在或身份明确冲突。缺少可播文件不等于条目不存在。
  var rejectedOriginalID = false
  /// 本人能看到但没有普通流的电影，仅供显式查找原盘时复核。
  var discOnlyID: String?
  var hasMore = false
  /// 搜索失败或分页未读全时，只能确认本次查过的条目。nil 表示清单完整。
  var checkedIDs: Set<String>?
  var failures: [Error] = []
  var incomplete: Bool { hasMore || !failures.isEmpty }
}

/// 一台媒体服务器上的播放连接。目录选择访问方式，连接负责数据转换、准备策略和上报身份。
/// 能管理媒体库的连接另实现 `MediaLibraryManaging`，播放本身不需要这个能力。
protocol MediaServerConnection: Sendable {
  /// 连接实例的不透明身份。依赖这条连接读到的集索引不能跨重连共用。
  var cacheIdentity: UUID { get }
  var panelRead: PlaybackPanelRead? { get }
  /// 用于同一会话内的写回队列和待写快照，重连到同一目标时保持稳定。
  var reportingIdentity: PlaybackReportingIdentity { get }
  /// 分段列表含观看记录。由条目详情派生时只合并在途请求，不另外延长其有效期。
  var additionalPartsCache: AdditionalPartsCachePolicy { get }
  /// 已指定文件后，起播是否还需提前准备辅助信息。
  var filePreparation: PlaybackFilePreparation { get }
  /// 异步补齐资料时，除播放作用域外还需核对原连接的读取条件。
  func validateForReading() throws
  /// 连接可能只允许已经开始的电影或单集收尾。
  var delegatedAuthorization: DelegatedPlaybackAuthorization? { get }
  /// MoviePilot 里这台服务器的配置名称
  var serverName: String { get }
  /// 已连接实例自己的服务器编号，用于核对 MoviePilot 返回的媒体库跳转目标。
  var serverID: String? { get }
  /// 建立连接时已知的能力，给协调器、详情页和首页判断这条连接能做什么。
  var capabilities: ConnectionCapabilities { get }
  /// 以替代用户访问文件时，远端和本机待写的观看记录都不属于当前用户。
  var usesUserData: Bool { get }

  /// 条目不在这台服务器上时返回 nil。
  func item(id: String, timeout: TimeInterval?) async throws -> ServerMediaItem?
  /// 该版本除第一段外的分段。多个版本共用条目时，须用已选首段的片源编号核对归属。
  func additionalParts(itemID: String, sourceID: String?) async throws -> [PlaybackPart]
  /// 只下载当前文件清单中需由应用交付的外挂字幕。连接负责在发送和认证重发前核对目标。
  func downloadSubtitle(_ track: ExternalSubtitle, limit: Int) async throws -> BoundedFileDownload.File
  /// 一次读多个条目，不在这台服务器上的不返回。
  func items(ids: [String], includingMediaSources: Bool) async throws -> [ServerMediaItem]
  /// 按外部编号搜索的候选条目，调用方须再用 `LibraryItemExpectation.accepts` 核对。没有能搜的编号时返回空。
  /// 服务器报错、连不上等照常抛出，不能当作搜不到：调用方据此区分“这台上没有”和“无法确认”。
  /// `includingMediaSources`：详情页进度分母修正要读每个版本的片长，起播时从播放信息读取版本列表。
  func searchItems(matching expected: LibraryItemExpectation, includingMediaSources: Bool) async throws -> ServerItemSearch
  /// 服务器顺序的单集及本次未读全的范围。
  func episodes(seriesID: String) async throws -> ServerEpisodeRead
  /// 分卷观看记录只需预览选版（isPlayback 为 false），真正起播时重新获取本次播放会话。
  func playbackVersions(for item: ServerMediaItem, isPlayback: Bool) async throws -> PlaybackVersions
  /// 首帧前失败后按自动选版顺序准备下一个可播正片版本；没有剩余版本时返回 nil。
  func selectFallbackVersion(
    for item: ServerMediaItem, excluding: Set<String>
  ) async throws -> PlaybackSelection?
  /// 播放状态上报，让服务器后台显示“正在播放”。
  func report(
    _ event: PlaybackReportEvent, for stream: PreparedStream, position: PlaybackReportPosition,
    isPaused: Bool, tracks: PlaybackTrackIndices
  ) async throws
  /// 结束一次播放的写入：先上报停止，再写回观看进度（续播点、已看完、最后播放时间）。
  /// 顺序和请求由连接决定，各步失败只记日志，不打断上报队列。
  /// 经 MoviePilot 的连接借 MoviePilot 登录凭据，可能分多个请求发送：每步请求前须按自己所属的会话校验，
  /// 换账号后旧会话不能借新账号凭据续发请求。Emby 直连用自己的密钥、不经过 MoviePilot 凭据，不需要逐步校验。
  func finish(_ ending: PlaybackEnd) async
  /// 只写回观看进度，不结束播放（App 退到后台）。
  func saveProgress(_ stream: PreparedStream, progress: WatchProgress, tracks: PlaybackTrackIndices) async
  /// 拖动预览图的图集地址（如 Jellyfin trickplay）；服务器没有时为 nil。
  func trickplayTileURL(itemID: String, width: Int, index: Int, mediaSourceID: String) -> URL?
}

/// 同一地址和用户背后可能有多个独立的编号空间。
nonisolated struct PlaybackReportingIdentity: Hashable, Sendable {
  let server: URL
  let userID: String
  var namespace: String? = nil
  var destination: PlaybackServer.Destination? = nil
}

nonisolated enum AdditionalPartsCachePolicy: Sendable {
  case independent
  case derivedFromItem
}

nonisolated enum PlaybackFilePreparation: Sendable {
  /// 预热作品资料和单集队列。文件及其观看进度始终现读。
  case withContext
  /// 预热选版所需的文件详情。指定单集可在起播后再核对目标、补齐队列。
  case itemOnly
}

/// 离开条目时一次冻结。停止位置属于当前流，写回进度可能仍保护着另一版本的续播点。
struct PlaybackEnd: Sendable {
  let stream: PreparedStream
  let positionSeconds: Double
  /// 首帧前失败的版本只上报停止，没有可写回的观看进度。
  let progress: WatchProgress?
  let tracks: PlaybackTrackIndices
  var canRetry: @MainActor @Sendable () -> Bool = { true }

  @MainActor func checkRetry() throws {
    try Task.checkCancellation()
    guard canRetry() else {
      Logger.info("[Playback] 退出上报已失效，跳过进度补发")
      throw CancellationError()
    }
  }

  /// 仅退出时给未建连的进度请求一次机会。超时、断流和服务端回执都不能证明写入未生效。
  @MainActor static func write<T>(
    ending: Self?, _ send: @MainActor (_ retry: Bool) async throws -> T
  ) async throws -> T {
    do {
      return try await send(false)
    } catch APIError.networkError(let cause) {
      guard let ending, APIError.failedBeforeSending(cause) else { throw APIError.networkError(cause) }
      try ending.checkRetry()
      try await Task.sleep(for: .milliseconds(500))
      try ending.checkRetry()
      return try await send(true)
    }
  }
}

/// 连接级能力：建立连接时已知，给协调器、详情页和首页用。
/// 能用“数据为空”表达的（章节、多版本、轨道等）不加能力位，只有影响既有方法语义的开关才用。
nonisolated struct ConnectionCapabilities: OptionSet, Equatable, Sendable {
  let rawValue: Int

  init(rawValue: Int) { self.rawValue = rawValue }

  /// 服务器给的集条目带可靠的单集身份（TMDB 单集编号），能据此确认一集对应哪份文件。
  static let reliableEpisodeIdentity = ConnectionCapabilities(rawValue: 1 << 0)
  /// 支持按外部编号（TMDB / IMDb / TVDB）搜索条目。
  static let externalIDSearch = ConnectionCapabilities(rawValue: 1 << 1)
  /// 支持一次读多个条目。
  static let batchItemLookup = ConnectionCapabilities(rawValue: 1 << 2)

  /// Emby 直连全开。
  static let all: ConnectionCapabilities = [.reliableEpisodeIdentity, .externalIDSearch, .batchItemLookup]
}

/// 流级能力：放在 `PreparedStream` 上，给 `PlaybackSession` 决定这次播放要不要上报、写回。
nonisolated struct StreamCapabilities: OptionSet, Equatable, Sendable {
  let rawValue: Int

  init(rawValue: Int) { self.rawValue = rawValue }

  /// 上报播放状态（开始、进度、暂停、停止、切轨）。
  static let reportsSession = StreamCapabilities(rawValue: 1 << 0)
  /// 写回观看进度（续播点、已看完）。
  static let writesProgress = StreamCapabilities(rawValue: 1 << 1)

  /// Emby 直连全开。
  static let all: StreamCapabilities = [.reportsSession, .writesProgress]
}

/// 只属于一次起播的版本列表。具体连接保留生成播放载荷所需的响应，不把服务器字段带进选版策略。
struct PlaybackVersions: Sendable {
  let sources: [ServerMediaSource]
  /// 部分连接在列出版本时已读取同一条目的最新详情，供面板在选择默认版本前复核。
  var detail: ServerMediaItem? = nil
  let select: @MainActor @Sendable (PlaybackVersionPolicy.Preference) throws -> PlaybackSelection

  static func selectionError(
    _ reason: PlaybackUnsupported, for preference: PlaybackVersionPolicy.Preference, in sources: [ServerMediaSource]
  ) -> PlaybackError {
    switch preference {
    case .manual(let id), .fallback(let id):
      if PlaybackVersionPolicy.UniqueIDs(sources)[id] == nil {
        return .server("所选版本已不可用，请重新选择版本")
      }
    case .automatic, .remembered: break
    }
    return .unsupported(reason)
  }

  /// 重试、回切和返回第一段都只能重开先前选中的同一文件。
  @MainActor
  func reopen(_ expected: PlaybackVersion.Identity) throws -> PlaybackSelection {
    let selection = try select(.fallback(expected.sourceID))
    guard selection.version.identity == expected else { throw PlaybackError.notFound }
    return selection
  }
}

/// 版本和候选保持同一份响应中的顺序。分段预览只用这部分信息。
struct PlaybackVersion: Sendable {
  /// Emby 直连始终使用主条目。独立首段为经 MoviePilot 按文件取流预留，
  /// 目前仅由测试连接提供，接入时还需核对实际详情与取流响应。
  enum FirstFile: Sendable {
    case primary
    case independent(PlaybackPart)
  }

  let item: ServerMediaItem
  var firstFile: FirstFile
  var sources: [ServerMediaSource]
  let choice: PlaybackVersionPolicy.Choice
  let uniqueSourceID: String?
  /// 条目级章节只可用于原始响应就能确认的单一片源。
  let hasSingleSource: Bool
  var preference: PlaybackVersionPolicy.Preference
  var fallbackDuration: Double?

  init(
    item: ServerMediaItem, sources: [ServerMediaSource], choice: PlaybackVersionPolicy.Choice,
    preference: PlaybackVersionPolicy.Preference, firstFile: FirstFile, hasSingleSource: Bool? = nil
  ) {
    self.item = item
    self.firstFile = firstFile
    self.sources = sources
    self.hasSingleSource = hasSingleSource ?? (sources.count == 1)
    self.choice = choice
    let id = sources[choice.index].id
    uniqueSourceID = PlaybackVersionPolicy.UniqueIDs(sources)[id] == choice.index ? id : nil
    self.preference = preference
    fallbackDuration = Self.fallbackDuration(for: item, source: sources[choice.index], sources: sources)
  }

  /// 条目级找盘没有媒体服务器版本。仅为现有播放器提供展示信息，空 ID 不参加请求、记忆或上报。
  init(discOnly item: ServerMediaItem) {
    self.item = item
    firstFile = .primary
    hasSingleSource = false
    sources = []
    choice = .init(index: 0, role: .regular, reason: .disc)
    uniqueSourceID = nil
    preference = .automatic
    fallbackDuration = nil
  }

  var source: ServerMediaSource {
    sources.isEmpty ? ServerMediaSource(id: "", name: "蓝光原盘", container: "bluray") : sources[choice.index]
  }
  var firstFileID: String {
    switch firstFile {
    case .primary: item.id
    case .independent(let file): file.id
    }
  }
  var isExtra: Bool { choice.role == .extra }

  /// 同一连接内的版本身份。直连时单源响应会补主条目号，多源响应可能省略。
  /// 只有重开文件时两者等价，读取分卷仍须有明确的 source.itemID。
  struct Identity: Equatable, Sendable {
    let itemID: String
    let sourceID: String
    let firstFileID: String
    let ownerID: String
    let isExtra: Bool
  }

  var identity: Identity {
    Identity(itemID: item.id, sourceID: source.id, firstFileID: firstFileID,
      ownerID: source.itemID ?? item.id, isExtra: isExtra)
  }
}

/// 连接捕获这次选择对应的原始数据，确定实际播放的文件后才构造播放载荷。
struct PlaybackSelection: Sendable {
  struct Changed: Error { let selection: PlaybackSelection }
  let version: PlaybackVersion
  let discReporting: PlaybackReporting?
  private let makeStream: @MainActor @Sendable () async throws -> PreparedStream

  init(version: PlaybackVersion, discReporting: PlaybackReporting? = nil,
    makeStream: @escaping @MainActor @Sendable () async throws -> PreparedStream) {
    self.version = version
    self.discReporting = discReporting
    self.makeStream = makeStream
  }

  func prepareStream(reopening expected: PlaybackVersion.Identity? = nil) async throws -> PreparedStream {
    do {
      return try await openFile(reopening: expected)
    } catch let change as Changed {
      guard expected == nil, change.selection.version.item.id == version.item.id else { throw PlaybackError.notFound }
      return try await change.selection.openFile()
    }
  }

  /// 整部影片的首段改选须重新计算分卷和续播点。单个文件的改选只在 prepareStream 内处理。
  func openFile(reopening expected: PlaybackVersion.Identity? = nil) async throws -> PreparedStream {
    let stream = try await makeStream()
    guard stream.item.id == version.firstFileID else { throw PlaybackError.notFound }
    if let expected, stream.version.identity != expected { throw PlaybackError.notFound }
    return stream
  }
}

extension MediaServerConnection {
  func saveProgress(_ stream: PreparedStream, progress: WatchProgress) async {
    await saveProgress(stream, progress: progress, tracks: .init())
  }

  var panelRead: PlaybackPanelRead? { nil }

  /// 中转映射可以在选片后才补上结束集号。直连详情的原生范围始终参与复核。
  func playbackDetail(_ detail: ServerMediaItem, matching selected: ServerMediaItem?) -> ServerMediaItem {
    guard self is MoviePilotServerConnection, let selected else { return detail }
    return detail.keepingEpisodes(of: selected)
  }

  func items(ids: [String]) async throws -> [ServerMediaItem] {
    try await items(ids: ids, includingMediaSources: false)
  }

  var userID: String { reportingIdentity.userID }
  var serverID: String? { nil }
  var usesUserData: Bool { true }
  func validateForReading() throws {}
  var delegatedAuthorization: DelegatedPlaybackAuthorization? { nil }
  func downloadSubtitle(_ track: ExternalSubtitle, limit: Int) async throws -> BoundedFileDownload.File {
    throw PlaybackError.notFound
  }

  func prepareStream(for item: ServerMediaItem, version: PlaybackVersionPolicy.Preference) async throws -> PreparedStream {
    let versions = try await playbackVersions(for: item, isPlayback: true)
    return try await versions.select(version).prepareStream()
  }

  func additionalParts(itemID: String, sourceID: String?) async throws -> [PlaybackPart] { [] }

  /// 不需要版本列表时的简写：起播、查找条目只读编号和展示信息。
  func items(matching expected: LibraryItemExpectation) async throws -> [ServerMediaItem] {
    try await searchItems(matching: expected, includingMediaSources: false).items
  }

  /// 暂不支持自动换版的连接返回 nil，按失败流程处理。
  func selectFallbackVersion(
    for item: ServerMediaItem, excluding: Set<String>
  ) async throws -> PlaybackSelection? { nil }
}

/// 能管理媒体库的服务器连接：列媒体库、读媒体库配置、叫服务器刷新。播放本身不依赖这些能力，
/// 只有能管理媒体库的服务器类型才实现它（目前是 Emby）。
protocol MediaLibraryManaging: Sendable {
  /// 服务器上的媒体库和各自的文件夹：叫服务器入库时按整理后的路径找该刷新哪个媒体库。
  func libraryFolders() async throws -> [MediaLibraryFolder]
  /// 各媒体库的文件夹和单集元数据来源：单集对应据此判断服务器上的单集资料是不是从 TMDB 来的。
  func libraryProfiles() async throws -> [MediaLibraryProfile]
  /// 叫服务器重新扫描，新整理进来的文件不用等它自己发现。只等服务器受理，不等扫描完成。
  func refreshLibrary(_ scope: MediaLibraryRefreshScope) async throws
}

/// 按 MoviePilot 的服务器配置建立连接：探测地址、选用户。
protocol MediaServerConnector: Sendable {
  @MainActor func connect(
    server: MediaServerConf, config: MediaServerConnectionConfig, candidateBaseURLs: [URL],
    preferredUserName: String?, session: URLSession, validate: @escaping @MainActor @Sendable () throws -> Void
  ) async throws -> any MediaServerConnection
}

/// 可按管理员配置直连的服务器类型。
enum MediaServerAdapters {
  nonisolated static func supportsDirectConnection(type: String) -> Bool {
    type.lowercased() == "emby"
  }

  static func connector(
    for type: String, scope: PlaybackScope, previous: EmbyPlaybackAccount?, serverID: String?
  ) -> (any MediaServerConnector)? {
    switch type.lowercased() {
    case "emby": EmbyConnector(scope: scope, previous: previous, previousServerID: serverID)
    default: nil
    }
  }
}

/// 访问一台媒体服务器失败：哪台、哪一步、什么原因。各适配器把自己的错误转成它；协调器按 `reason` 决定接下来怎么做，
/// 给用户的说明写明服务器和那一步。
nonisolated struct MediaServerError: LocalizedError, Equatable, Sendable {
  enum Operation: Equatable, Sendable {
    case connect, listUsers, search, readItem, readEpisodes, readPlaybackInfo, report, saveProgress
    case readLibraries, refreshLibrary
    case readLiveTV, openLiveTV, changeRecording

    var text: String {
      switch self {
      case .connect: "连接"
      case .listUsers: "读取用户"
      case .search: "按外部编号查找"
      case .readItem: "读取条目"
      case .readEpisodes: "读取剧集列表"
      case .readPlaybackInfo: "读取播放信息"
      case .report: "上报播放状态"
      case .saveProgress: "保存观看进度"
      case .readLibraries: "读取媒体库"
      case .refreshLibrary: "刷新媒体库"
      case .readLiveTV: "读取直播"
      case .openLiveTV: "打开直播频道"
      case .changeRecording: "修改录制"
      }
    }
  }

  /// 失败的原因，按接下来怎么处理分类。
  enum Reason: Equatable, Sendable {
    /// 连不上（超时、拒绝连接、域名解析失败）：换地址重新探测一次（离开内网等）。
    case unreachable
    /// 系统不允许连接 http 域名地址：不重试，要改地址。
    case transportSecurity
    /// https 证书不受信任，或加密连接建立失败：不重试，要换证书或地址。
    case certificate
    /// HTTP 401，服务器不接受配置里的密钥：重读一次 MoviePilot 的服务器配置（可能刚改过），没变就停。
    case unauthorized
    /// HTTP 403，密钥或所选用户没有权限：停。
    case forbidden
    /// HTTP 404。读条目、读一份剧的集时适配器按“不在”处理，到这里的是其他接口，照常报错。
    case notFound
    /// HTTP 400，服务器不接受这个请求（参数不支持、ID 格式不对等）：停，不当作不在。
    case badRequest
    /// HTTP 5xx（含反向代理的 502/503/504），临时故障：不当作没有，先试已找到的其他副本，都不行请用户稍后重试。
    case serverError(Int)
    /// 其他 HTTP 状态码
    case status(Int)
    /// 回包不是预期的数据（反向代理的登录页、地址不是媒体服务器、缺字段）：停。
    case invalidResponse
    /// 配置的地址拼不成有效的请求地址：停。
    case invalidURL
    case untrustedRedirect(RedirectFailure)

    /// 影响整台服务器、换一份副本也没用的失败：读一部剧的集时不当作“这一份没读到”接着试别的，直接交给 `withConnection` 处理。
    var isServerWide: Bool {
      switch self {
      case .unreachable, .transportSecurity, .certificate, .unauthorized, .invalidURL: true
      case .forbidden, .notFound, .badRequest, .serverError, .status, .invalidResponse,
        .untrustedRedirect:
        false
      }
    }

    var text: String {
      switch self {
      case .unreachable: "连不上服务器"
      case .transportSecurity: "系统不允许连接 http 域名地址，请为媒体服务器配置 https 地址或内网 IP"
      case .certificate: "https 证书不受信任或加密连接失败，请换受信任的证书或改用内网地址"
      case .unauthorized: "不接受 MoviePilot 中配置的 API Key，请检查媒体服务器设置里的密钥"
      case .forbidden: "没有权限（HTTP 403），请检查 API Key 和所选用户的权限"
      case .notFound: "找不到（HTTP 404）"
      case .badRequest: "服务器不接受这个请求（HTTP 400）"
      case .serverError(let status): "服务器出错（HTTP \(status)），请稍后重试"
      case .status(let status): "服务器返回 HTTP \(status)"
      case .invalidResponse: "返回的不是媒体服务器的数据，请检查地址或反向代理设置"
      case .invalidURL: "地址无效，请检查 MoviePilot 中的媒体服务器地址"
      case .untrustedRedirect(let failure): failure.message
      }
    }
  }

  let server: String
  let operation: Operation
  let reason: Reason
  /// 证书错误时这一轮连接使用的候选地址，仅用于判断新配置能否恢复连接。
  var certificateOrigins: Set<MediaServerBaseURL.Origin> = []

  var errorDescription: String? {
    let action = "媒体服务器“\(server)”\(operation.text)"
    if case .untrustedRedirect(let failure) = reason, failure.writeUnconfirmed {
      return "\(action)结果未确认。\(failure.message)"
    }
    return "\(action)失败：\(reason.text)"
  }
}

/// 路由激活后才开始监听凭据。固定头随载荷交付，凭据来源与续期策略由连接决定。
@MainActor
protocol PlaybackRouteCredentials: AnyObject {
  /// 每次视频请求按目标地址匹配最新 Cookie。仅资源令牌变化参与续期和重试。
  var requestCookieVault: ResourceCookieVault? { get }
  var headers: [String: String] { get }
  var onChange: (@MainActor ([String: String]) -> Void)? { get set }
  var isActive: Bool { get }
  /// 撤销旧头时仍需立即通知引擎，固定请求头的管线等新凭据就绪后再重建。
  var isReady: Bool { get }
  var needsRenewal: Bool { get }
  func beforeResume() async
  /// 旧头的迟到响应只等已经在进行的恢复，不可质询新凭据。
  @discardableResult func refused(_ status: Int, forCurrentHeaders: Bool) -> SharedAttempt<Void>?
  func stop()
}

extension PlaybackRouteCredentials {
  var requestCookieVault: ResourceCookieVault? { nil }
}

enum PlaybackRouteKind: Sendable {
  case strmDirect, mediaServer, moviePilotProxy

  var diagnosticName: String {
    switch self {
    case .strmDirect: "STRM 直链"
    case .mediaServer: "媒体服务器"
    case .moviePilotProxy: "MoviePilot 中转"
    }
  }
}

/// 只记录取流决策，片源地址、签名和请求头均不进入诊断信息。
nonisolated enum STRMOmission: String, Error, Sendable {
  case notIdentified = "无法确认当前版本是 STRM"
  case ambiguousVersion = "直链无法对应所选版本"
  case requiredHeaders = "需要额外请求头或无法确认请求头"
  case directPlayDisabled = "服务器不允许直接播放"
  case invalidTarget = "没有可用的 HTTP 目标地址"
  case playlist = "播放列表由服务器读取"
  case credentials = "无法确认地址不携带服务器凭据"
  case sameOrigin = "需要同源认证"
  case noRoute = "MoviePilot 未提供 STRM 直链"
}

struct PlaybackRoute: Sendable {
  var kind: PlaybackRouteKind = .mediaServer
  typealias CredentialFactory = @MainActor @Sendable () -> (any PlaybackRouteCredentials)?

  var payload: PlaybackPayload
  var makeCredentials: CredentialFactory?
  /// 从哪里取流，只在播放界面的「媒体信息」里显示，不得据此分支。
  var sourceDescription: String?

  /// 引擎更新请求头时替换整个集合，每次都从路由原始头重新合并。
  func headers(adding credentials: [String: String]) -> [String: String] {
    let names = Set(credentials.keys.map { $0.lowercased() })
    return payload.headers.filter { !names.contains($0.key.lowercased()) }.merging(credentials) { _, new in new }
  }
}

/// 独立会话上报播放时钟，带写入的事件只能取已经确认的完整进度。
enum PlaybackReportPosition: Sendable {
  case clock(Double)
  case progress(WatchProgress)

  var seconds: Double {
    switch self {
    case .clock(let seconds): seconds
    case .progress(let progress): progress.positionSeconds
    }
  }
}

/// 独立上报允许先于正片出画，写观看记录的上报必须携带获准的进度。
enum PlaybackReporting: Sendable {
  case independent(sessionID: String?, capabilities: StreamCapabilities)
  case withProgress(any PlaybackProgressReporting)

  var sessionID: String? {
    switch self {
    case .independent(let id, _): id
    case .withProgress(let reports): reports.sessionID
    }
  }

  var capabilities: StreamCapabilities {
    switch self {
    case .independent(_, let capabilities): capabilities
    case .withProgress: .all
    }
  }

  var reportsWithoutProgress: Bool {
    if case .independent(_, let capabilities) = self { return capabilities.contains(.reportsSession) }
    return false
  }

  /// 只允许同一段连续授权期内的事件出队。独立上报仍由原连接控制。
  @MainActor func sendCheck() -> @MainActor () -> Bool {
    guard case .withProgress(let reports) = self else { return { true } }
    let authorization = reports.writeAuthorization
    return { authorization != nil && reports.writeAuthorization == authorization }
  }
}

/// 由连接为实际文件创建。换路由共享，换文件或重试重新建立。
@MainActor
protocol PlaybackProgressReporting: Sendable {
  nonisolated var sessionID: String { get }
  var writeAuthorization: UUID? { get }
  /// 恢复播放的通知先于上报入队，后续进度可能合并掉 Unpause。
  func playbackResumed()
  /// 仅发布明确的进度限制，临时等待账号或版本核实不代表本次停写。
  var progressNotices: AnyPublisher<String?, Never> { get }
  func send(
    _ event: PlaybackReportEvent, progress: WatchProgress, isPaused: Bool, tracks: PlaybackTrackIndices,
    ending: PlaybackEnd?
  ) async
}

/// 选定版本、可以交给播放器的流。
struct PreparedStream: Sendable {
  /// 服务器下发的线路顺序固定。只有适配器明确配对的 STRM 直链与服务器流可按网络情况调整顺序。
  enum RoutePolicy: Sendable { case ordered, directSTRMWithServerFallback }

  var discAttempt: DiscAttempt? = nil
  let version: PlaybackVersion
  var item: ServerMediaItem { version.item }
  var source: ServerMediaSource { version.source }
  var sources: [ServerMediaSource] { version.sources }
  var isExtra: Bool { version.isExtra }

  let reporting: PlaybackReporting
  var playSessionID: String? { reporting.sessionID }
  var capabilities: StreamCapabilities { reporting.capabilities }
  /// 首选路由。
  let primary: PlaybackRoute
  /// 同一个文件、同一次会话的备用路由。
  let fallbacks: [PlaybackRoute]
  var routePolicy: RoutePolicy = .ordered
  var strmOmission: STRMOmission? = nil
  /// 服务端在创建播放会话时返回的断点。明确的 0 表示已清除旧断点。
  var manifestResumeSeconds: Double?
  /// 取流时已经确定的限制。播放途中才发生的变化由同一条流的上报会话发布。
  var progressNotice: String?

  @MainActor var progressNotices: AnyPublisher<String?, Never> {
    switch reporting {
    case .independent: Just(progressNotice).eraseToAnyPublisher()
    case .withProgress(let reports): reports.progressNotices
    }
  }

  var allRoutes: [PlaybackRoute] { [primary] + fallbacks }
}

/// 发出事件时已核实的服务器流序号。nil 不上报，字幕 -1 表示确定关闭。
nonisolated struct PlaybackTrackIndices: Equatable, Sendable {
  var audio: Int?
  var subtitle: Int?
}

/// 播放状态上报。
enum PlaybackReportEvent: Equatable, Sendable {
  case start
  case progress(Progress)
  case stopped

  enum Progress: String, Equatable, Sendable {
    /// 周期进度
    case timeUpdate = "TimeUpdate"
    case pause = "Pause"
    case unpause = "Unpause"
    case audioTrackChange = "AudioTrackChange"
    case subtitleTrackChange = "SubtitleTrackChange"
  }
}

/// 要写回服务器的观看进度。
struct WatchProgress: Sendable {
  let itemID: String
  let completed: Bool
  let positionSeconds: Double
  let durationSeconds: Double?
  let playedAt: Date
}
