import Foundation
import CryptoKit

/// 空文本当作没填。
nonisolated private func specified(_ value: String?) -> String? { value?.isEmpty == false ? value : nil }

/// 单集试看的入口判断，试看服务和设置页共用。
nonisolated enum EpisodeTrialAvailability {
  /// 试看依赖 MoviePilot PR 7505（b8c3465de）在复用季包时追加目标集并记录本次受理。
  /// 2026-11-21 官方将 v3.2.9 标签由 195747fae 前移至 b186df432。早期构建缺少修复，两者都报告 v3.2.9。
  /// 版本号无法区分这两种构建，入口仅向可解析的 v3.2.10 及以上版本开放。
  static let minimumBackendVersion = "v3.2.10"

  static func supports(backendVersion: BackendVersion) -> Bool {
    BackendVersionGate.isAvailableForReading(since: minimumBackendVersion, version: backendVersion)
  }

  static let memberMinimumVersion = InAppPlaybackAvailability.moviePilotMinimumVersion

  /// 设置页只向管理员开放规则编辑。普通账号从单集页使用同服管理员的规则。
  static func isAvailable(canRequestSuperUserEndpoints: Bool, backendVersion: BackendVersion) -> Bool {
    canRequestSuperUserEndpoints && supports(backendVersion: backendVersion)
  }

  static var requirementMessage: String {
    "试看需要 MoviePilot \(minimumBackendVersion) 或更高版本"
  }

  /// 版本只决定是否能用当前协议。普通账号还要单独核实订阅权限、播放开关和本机管理员。
  static func unavailableReason(canRequestSuperUserEndpoints: Bool, backendVersion: BackendVersion) -> String? {
    if canRequestSuperUserEndpoints { return supports(backendVersion: backendVersion) ? nil : requirementMessage }
    guard backendVersion.confirmed != nil else { return "正在核实 MoviePilot 版本" }
    return backendVersion.confirmedSupports(memberMinimumVersion)
      ? nil : "普通账号试看需要 MoviePilot \(memberMinimumVersion) 或更高版本"
  }

  @MainActor
  static func memberRestriction(_ api: APIService) -> String? {
    if let reason = unavailableReason(canRequestSuperUserEndpoints: false, backendVersion: api.backendVersion) {
      return reason
    }
    guard api.accessPolicy.canSubscribe(to: "电视剧") else { return "当前账号没有订阅权限" }
    if api.playbackAvailability.isLibraryPermissionDenied { return "当前账号没有媒体库与播放权限" }
    guard api.playbackAvailability.allowsLibraryAccess else { return "正在核实 MoviePilot 版本" }
    guard api.playbackAvailability.isEnabled() else { return "请先开启应用内播放" }
    return nil
  }

  /// 缺少媒体或单集的 TMDB 编号、集号时，确定不了试看的是哪一集。
  static let missingIdentityMessage = "缺少这一集的 TMDB 编号，不能试看"
}

/// 与服务器和账号绑定的试看订阅配置，具体的季集来自每次请求。没指定的项保留 MoviePilot 默认订阅配置的值。
/// 不含整理类别：试看的这一集按 MoviePilot 自动识别的类别整理，和正式订阅进同一个媒体库。
/// 质量、分辨率、特效不在这里配置：它们会在规则组之前硬过滤候选，
/// 和「按做种人数与文件大小挑最快资源」的默认规则冲突。关键词和自定义识别词也不再提供，
/// 试看直接用媒体标题搜索和识别。
nonisolated struct EpisodeTrialRule: Codable, Equatable, Sendable {
  /// 默认引用的过滤规则组，由 `EpisodeTrialFilterProvisioning` 自动创建。
  static let defaultFilterGroups = [EpisodeTrialFilterProvisioning.groupName]
  /// 规则结构版本：旧版本保存的规则没有这一项，读取时补上默认过滤组。
  static let currentDefaultsVersion = 1

  var sites: [Int]? = nil
  var searchByIMDb = false
  var include: String? = nil
  var exclude: String? = nil
  var filterGroups: [String]? = defaultFilterGroups
  var downloader: String? = nil
  var savePath: String? = nil
  private var defaultsVersion: Int? = currentDefaultsVersion

  init(
    sites: [Int]? = nil, searchByIMDb: Bool = false, include: String? = nil, exclude: String? = nil,
    filterGroups: [String]? = defaultFilterGroups, downloader: String? = nil, savePath: String? = nil
  ) {
    self.sites = sites
    self.searchByIMDb = searchByIMDb
    self.include = include
    self.exclude = exclude
    self.filterGroups = filterGroups
    self.downloader = downloader
    self.savePath = savePath
  }

  private enum CodingKeys: String, CodingKey {
    case sites, searchByIMDb, include, exclude, filterGroups, downloader, savePath, defaultsVersion
  }

  init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    sites = (try? values.decodeIfPresent([Int].self, forKey: .sites)) ?? nil
    searchByIMDb = (try? values.decodeIfPresent(Bool.self, forKey: .searchByIMDb)) ?? false
    include = (try? values.decodeIfPresent(String.self, forKey: .include)) ?? nil
    exclude = (try? values.decodeIfPresent(String.self, forKey: .exclude)) ?? nil
    downloader = (try? values.decodeIfPresent(String.self, forKey: .downloader)) ?? nil
    savePath = (try? values.decodeIfPresent(String.self, forKey: .savePath)) ?? nil
    if let version = (try? values.decodeIfPresent(Int.self, forKey: .defaultsVersion)) ?? nil,
      version >= Self.currentDefaultsVersion
    {
      filterGroups = (try? values.decodeIfPresent([String].self, forKey: .filterGroups)) ?? nil
      defaultsVersion = version
    } else {
      // 旧版本保存的规则：当时没有默认过滤组，没选过的补上当前默认；已经选过的保留，不覆盖用户设置。
      let storedGroups = (try? values.decodeIfPresent([String].self, forKey: .filterGroups)) ?? nil
      filterGroups = storedGroups.flatMap { $0.isEmpty ? nil : $0 } ?? Self.defaultFilterGroups
      defaultsVersion = Self.currentDefaultsVersion
    }
  }

  /// 从规则编辑表单的草稿读回，和 `apply(to:)` 互逆：空文本、空列表都记为未指定。
  init(settingsOf draft: Subscribe) {
    func list<T>(_ value: [T]?) -> [T]? { value?.isEmpty == false ? value : nil }
    self.init(
      sites: list(draft.sites).map { Array(Set($0)).sorted() }, searchByIMDb: draft.search_imdbid == 1,
      include: specified(draft.include), exclude: specified(draft.exclude),
      filterGroups: list(draft.filter_groups), downloader: specified(draft.downloader),
      savePath: specified(draft.save_path))
  }

  var isDefault: Bool { self == EpisodeTrialRule() }

  /// 只写规则里指定了的项，没指定的保留草稿原值：试看订阅上是 MoviePilot 新建时按默认订阅配置填好的值，
  /// 规则编辑表单上是空。包含规则例外：试看订阅创建时写成了拒绝所有资源，没指定就换成 `includeFallback`。
  /// IMDb 搜索是开关，界面上关着就写关，不沿用默认订阅配置里打开的值。
  func apply(to draft: inout Subscribe, includeFallback: String? = nil) {
    if let sites = sites, !sites.isEmpty { draft.sites = sites }
    draft.search_imdbid = searchByIMDb ? 1 : 0
    draft.include = specified(include) ?? includeFallback
    if let exclude = specified(exclude) { draft.exclude = exclude }
    if var groups = filterGroups {
      // MoviePilot 按数组顺序执行规则组，后一组会覆盖候选优先级；试看组必须最后执行：
      // 先让用户自己的组筛选候选，再由试看组给剩下的候选排序。
      if let index = groups.firstIndex(of: EpisodeTrialFilterProvisioning.groupName), index != groups.count - 1 {
        groups.remove(at: index)
        groups.append(EpisodeTrialFilterProvisioning.groupName)
      }
      draft.filter_groups = groups
    }
    if let downloader = specified(downloader) { draft.downloader = downloader }
    if let savePath = specified(savePath) { draft.save_path = savePath }
  }
}

nonisolated struct EpisodeTrialRequest: Sendable {
  let media: MediaInfo
  let episode: MoviePilotEpisode
  let playbackContext: EpisodePlaybackContext
  let identity: MediaIdentity
  let episodeID: Int
  let episodeNumber: Int

  init?(
    media: MediaInfo, episode: MoviePilotEpisode, episodeGroup: String? = nil,
    libraryItem: MediaServerItemRef? = nil
  ) {
    guard let identity = media.identity,
      let episodeID = MediaIdentifier.validNumericIdentifier(episode.tmdbEpisodeID),
      let episodeNumber = MediaIdentifier.validNumericIdentifier(episode.episodeNumber),
      episodeNumber < Int.max,
      episode.seasonNumber >= 0,
      let playbackContext = EpisodePlaybackContext(
        media: media, episodeGroup: episodeGroup, seasons: [episode.seasonNumber], libraryItem: libraryItem)
    else { return nil }
    self.media = media
    self.episode = episode
    self.playbackContext = playbackContext
    self.identity = identity
    self.episodeID = episodeID
    self.episodeNumber = episodeNumber
  }

  var season: Int { episode.seasonNumber }
  var episodeGroup: String? { playbackContext.episodeGroup }
  var seasonKey: String { Self.seasonKey(tmdbID: playbackContext.tmdbID, season: season, episodeGroup: episodeGroup) }
  var key: String { Self.key(seasonKey: seasonKey, episodeID: episodeID, episodeNumber: episodeNumber) }

  static func seasonKey(tmdbID: Int, season: Int, episodeGroup: String?) -> String {
    "\(tmdbID)|\(season)|\(trimmedNonEmpty([episodeGroup]) ?? "")"
  }

  static func key(seasonKey: String, episodeID: Int, episodeNumber: Int) -> String {
    "\(seasonKey)|\(episodeID)|\(episodeNumber)"
  }

  /// 集列表里一集的试看键，与按它建的请求的 `key` 相同；建不出请求（缺 TMDB 单集 ID、集号）时为 nil。
  /// 卡片只用它查进度，不必为每张卡建完整的请求。
  static func key(tmdbID: Int, episode: MoviePilotEpisode, episodeGroup: String?) -> String? {
    guard let episodeID = MediaIdentifier.validNumericIdentifier(episode.tmdbEpisodeID),
      let episodeNumber = MediaIdentifier.validNumericIdentifier(episode.episodeNumber), episodeNumber < Int.max,
      episode.seasonNumber >= 0
    else { return nil }
    return key(
      seasonKey: seasonKey(tmdbID: tmdbID, season: episode.seasonNumber, episodeGroup: episodeGroup),
      episodeID: episodeID, episodeNumber: episodeNumber)
  }

  var target: EpisodeTrialTarget {
    EpisodeTrialTarget(
      identity: identity, tmdbID: playbackContext.tmdbID, season: season, episodeGroup: episodeGroup,
      seasonKey: seasonKey, episodeKey: key, episodeNumber: episodeNumber, title: trimmedNonEmpty([media.title]))
  }

  var knownIdentities: Set<MediaIdentity> {
    var identities: Set<MediaIdentity> = [identity]
    for (source, id) in playbackContext.expected.externalIDs {
      if let source = MediaIdentifier.normalizeSource(source) {
        identities.insert(MediaIdentity(source: source, mediaId: id))
      }
    }
    return identities
  }
}

/// 试看的是哪一季哪一集。随凭据持久化，App 重启后不用重新打开这一集也能收尾。
nonisolated struct EpisodeTrialTarget: Codable, Equatable, Sendable {
  let source: String
  let mediaId: String
  /// 这部剧的 TMDB 编号。发起时的身份是豆瓣、Bangumi 等来源时，MoviePilot 新建订阅会换成 TMDB 身份，
  /// 订阅和下载记录上看到的是它。
  let tmdbID: Int?
  let season: Int
  let episodeGroup: String?
  let seasonKey: String
  /// 页面和进度用的这一集的键，与 `EpisodeTrialRequest.key` 相同。
  let episodeKey: String
  let episodeNumber: Int
  /// 整理历史只能按标题查，用页面上的剧名。
  let title: String?

  init(
    identity: MediaIdentity, tmdbID: Int? = nil, season: Int, episodeGroup: String?, seasonKey: String,
    episodeKey: String, episodeNumber: Int, title: String?
  ) {
    source = identity.source
    mediaId = identity.mediaId
    self.tmdbID = tmdbID
    self.season = season
    self.episodeGroup = episodeGroup
    self.seasonKey = seasonKey
    self.episodeKey = episodeKey
    self.episodeNumber = episodeNumber
    self.title = title
  }

  var identity: MediaIdentity { MediaIdentity(source: source, mediaId: mediaId) }

  /// 订阅和下载记录上可能出现的这部剧的身份：发起时的身份，以及 MoviePilot 换成的 TMDB 身份。
  var identities: Set<MediaIdentity> {
    var identities: Set<MediaIdentity> = [identity]
    if let tmdbID { identities.insert(MediaIdentity(source: "themoviedb", mediaId: String(tmdbID))) }
    return identities
  }
}

nonisolated enum EpisodeTrialProgress: Equatable, Sendable {
  /// 可以试看：媒体库、订阅和下载里都没有这一集。
  case notStarted
  case waitingForSubscription
  case subscriptionPaused
  /// 同一季的另一集正在试看。
  case seasonTrialInProgress
  case searching
  case cancelling
  /// 发出的请求没拿到回执，或有一处没查成，状态说不清。
  case submissionUnconfirmed
  /// `progress` 是下载器报的百分比（0–100）。剩余时间对应本次任务里选中的文件。
  case downloading(progress: Double?, remainingSeconds: Int? = nil, speed: String? = nil)
  /// 已认出这次试看所在的任务，下载器给的是资源包任务的进度。`progress` 为空表示下载器只能按整个种子算百分比，
  /// 拿不到这一集在所选范围里的可靠进度（如 rTorrent 的季包只选了一集），只显示下载状态和已知速率。
  case downloadingResource(progress: Double?, remainingSeconds: Int? = nil, speed: String? = nil)
  /// 有这次的下载记录，但下载列表、整理队列和整理记录里都还没有这一集：通常是已经下完、等 MoviePilot 整理
  /// （v3.2.10 起 MoviePilot 确认下载器选中了这一集才写下载记录）。一直这样时按 `EpisodeTrialService.missingDownloadLimit` 结束。
  case waitingForOrganization
  case organizing
  /// 整理完成，等媒体服务器把这一集入库。
  case waitingForLibrary
  /// 已经入库。`uncertain` 不为 nil 时只是按季号集号在 `server` 上找到了文件，可能不是这一集，播放前要说明。
  case ready(server: String, uncertain: UncertainEpisodeMatch? = nil)
  /// 试看结束了，没能看成（含用户取消）。
  case concluded(EpisodeTrialEnding)
  /// 现在不能试看，或这次没查成（不满足条件、已有相关订阅、请求失败、查询中断等）。不是结局，不保存。
  case unavailable(String)

  var isReady: Bool {
    if case .ready = self { return true }
    return false
  }

  /// 试看在进行中的哪一步。没在进行（可以试看、已结束、不能试看）或说不清是哪一步时为 nil。
  var stage: EpisodeTrialStage? {
    switch self {
    case .searching: .search
    case .downloading, .downloadingResource: .download
    case .waitingForOrganization, .organizing: .organize
    case .waitingForLibrary: .library
    default: nil
    }
  }

  /// 本机的试看还在进行：搜索、下载、整理、入库、取消中，或请求还没确认。
  var isInProgress: Bool {
    switch self {
    case .searching, .cancelling, .submissionUnconfirmed, .downloading, .downloadingResource,
      .waitingForOrganization, .organizing, .waitingForLibrary:
      true
    default: false
    }
  }
}

/// 选中范围稳定时，qBittorrent 按近期进度估算，Transmission 平滑 MoviePilot 根据所选文件计算的剩余时间。
nonisolated struct EpisodeTrialDownloadETA {
  enum Source: String {
    case qbittorrent, transmission
  }

  private struct Sample {
    let time: Date
    let progress: Double
    let reportedSeconds: Int?
  }

  /// 服务观测到的一段停顿（速度为 0、进度没动）。起点取最后一次有效样本的时间：那之后没有新进度，
  /// 和「进度没推进就是不下载」的假设一致；终点是最后一次看到零速的时间，恢复后的样本不整段算成停顿。
  private struct Pause {
    var start: Date
    var end: Date
  }

  let source: Source
  let selectedSize: Double
  private var samples: [Sample] = []
  private var pauses: [Pause] = []
  /// 当前这次停顿还没被恢复采样关掉：暂停期间的零速轮询会一直延长它。
  private var pauseOpen = false
  /// qBittorrent 上一次按样本算出的剩余秒数，两次样本之间沿用。
  private var lastEstimate: Int?
  /// qBittorrent 两个样本之间至少隔这么久（秒）。
  static let sampleInterval: TimeInterval = 10

  /// 最近一次看到的进度和时间。样本至少隔 `sampleInterval` 才记一个，界面上的进度可能已经比最后一个样本新。
  private(set) var lastProgress: Double?
  private var lastSeenAt: Date?

  /// 是否仍有可用于平滑或估算的样本。
  var hasSamples: Bool { !samples.isEmpty }

  init(source: Source, selectedSize: Double) {
    self.source = source
    self.selectedSize = selectedSize
  }

  /// 服务看到速度为 0、进度也没动时调用：记下这段停顿，恢复采样时从下载耗时里扣掉。
  /// 恢复后的进度即使已经前进（不再有同样本可比），也能扣掉暂停期间已经观测到的部分。
  mutating func notePaused(now: Date) {
    if pauseOpen, var last = pauses.last {
      last.end = max(last.end, now)
      pauses[pauses.count - 1] = last
      return
    }
    // 从最后一次看到进度在动的时候算起：样本隔得稀，最后一个样本之后可能还下了一段。
    let start = lastSeenAt ?? samples.last?.time ?? now
    guard now >= start else { return }
    pauses.append(Pause(start: start, end: now))
    pauseOpen = true
  }

  /// Transmission 本轮未报有效剩余时间时核对时间与进度是否连续：
  /// 时间倒退或进度回退（例如重新校验、切换选中文件）时清空历史样本，避免恢复上报后混入回退前的估算；
  /// 否则保留未过期样本并记录最新观测进度与时间，防止后续小幅回退漏判。
  mutating func noteUnavailableReport(progress: Double, now: Date) {
    let latestTime = lastSeenAt ?? samples.last?.time
    let latestProgress = max(samples.last?.progress ?? progress, lastProgress ?? progress)
    if (latestTime.map { now < $0 } == true) || progress < latestProgress {
      samples.removeAll()
      pauses.removeAll()
      lastEstimate = nil
    }
    lastProgress = progress
    lastSeenAt = now
    pauseOpen = false
    samples.removeAll { now.timeIntervalSince($0.time) > 90 }
    if let first = samples.first { pauses.removeAll { $0.end <= first.time } }
  }

  mutating func record(progress: Double, reportedSeconds: Int? = nil, now: Date) -> Int? {
    // 进度回退（重新校验、换了选中的文件）：和最近一次看到的进度比，样本隔得稀，界面上的进度可能已经比最后一个样本新。
    // 同时检查 lastSeenAt，避免在未报剩余时间观测之后时间倒退被漏判。
    let latestTime = lastSeenAt ?? samples.last?.time
    if (latestTime.map { now < $0 } == true)
      || (samples.last.map { progress < max($0.progress, lastProgress ?? $0.progress) } == true)
    {
      samples.removeAll()
      pauses.removeAll()
      lastEstimate = nil
    }
    lastProgress = progress
    lastSeenAt = now
    // 恢复采样说明这次停顿已经结束；后续再看到零速会另记一段。
    pauseOpen = false
    // 页面上每 3 秒刷新一次，百分比的精度跟不上（大资源包、慢速下载时一个刻度要十几秒）：相邻样本百分比相同
    // 会被当成停顿扣掉，剩余时间一直估不出来。样本至少隔 `sampleInterval` 才记一个，中间沿用上次的估计。
    if source == .qbittorrent, let last = samples.last, now >= last.time, progress >= last.progress,
      now.timeIntervalSince(last.time) < Self.sampleInterval
    {
      return progress < 100 ? lastEstimate : nil
    }
    // 保留约一分钟的样本，给后台轮询间隔留一点余量。
    samples.removeAll { now.timeIntervalSince($0.time) > 90 }
    if samples.last?.time == now { samples.removeLast() }
    samples.append(Sample(time: now, progress: progress, reportedSeconds: reportedSeconds))
    // 停顿只在样本窗口内有用：窗口起点已经越过它的，后面不用再扣。
    if let first = samples.first { pauses.removeAll { $0.end <= first.time } }

    switch source {
    case .qbittorrent:
      guard let first = samples.first else { return nil }
      // 进度没推进的相邻样本之间没有下载：暂停、排队或停滞的时长不能算进下载耗时，否则恢复后
      // 剩余时间会按暂停时长越估越长。服务观测到的停顿和同样本间隔可能重叠，按并集扣，避免同一段停两次。
      // 按真实时间淘汰旧样本后一起重算，不会累计到窗口外的停顿。
      var intervals: [(from: Date, to: Date)] = []
      for (previous, current) in zip(samples, samples.dropFirst())
      where current.progress == previous.progress {
        intervals.append((previous.time, current.time))
      }
      for pause in pauses {
        let from = max(pause.start, first.time)
        let to = min(pause.end, now)
        if from < to { intervals.append((from, to)) }
      }
      intervals.sort { $0.from < $1.from }
      var idle: TimeInterval = 0
      var coveredUntil: Date?
      for interval in intervals {
        let from = coveredUntil.map { max($0, interval.from) } ?? interval.from
        if interval.to > from { idle += interval.to.timeIntervalSince(from) }
        coveredUntil = max(coveredUntil ?? interval.to, interval.to)
      }
      let elapsed = now.timeIntervalSince(first.time) - idle
      let done = progress - first.progress
      guard elapsed >= 30, done > 0, progress < 100 else {
        lastEstimate = nil
        return nil
      }
      lastEstimate = Int(exactly: (elapsed * (100 - progress) / done).rounded(.up))
      return lastEstimate
    case .transmission:
      let values = samples.suffix(3).compactMap(\.reportedSeconds).sorted()
      return values.isEmpty ? nil : values[values.count / 2]
    }
  }

  /// MoviePilot 将下载速率格式化为容量文本，例如 `750.0B`、`1.5M`。
  static func positiveSpeed(_ text: String?) -> String? {
    guard let text, let match = text.wholeMatch(of: /([0-9]+(?:\.[0-9]+)?)(?:B|[KMGT])/),
      let size = Double(match.1), size.isFinite, size > 0
    else { return nil }
    return "\(text)/s"
  }

  /// Transmission 的 `left_time` 是 MoviePilot 的时分秒文本，零秒也可能是后端没有剩余字节数据。
  static func reportedSeconds(_ text: String?) -> Int? {
    guard let match = text?.wholeMatch(of: /(?:([0-9]+)时)?(?:([0-9]{1,2})分)?([0-9]{1,2})秒/),
      let seconds = Double(match.3), seconds < 60
    else { return nil }
    let minutes = match.2.flatMap { Double($0) } ?? 0
    let hours = match.1.flatMap { Double($0) } ?? 0
    guard minutes < 60, let total = Int(exactly: hours * 3600 + minutes * 60 + seconds), total > 0 else {
      return nil
    }
    return total
  }

  /// 按分钟向上取整：「不到 1 分钟」「约 13 分钟」「约 1 小时 5 分钟」。
  static func text(seconds: Int) -> String {
    guard seconds >= 60 else { return "不到 1 分钟" }
    let minutes = (seconds - 1) / 60 + 1
    guard minutes >= 60 else { return "约 \(minutes) 分钟" }
    let hours = minutes / 60
    let rest = minutes % 60
    return rest == 0 ? "约 \(hours) 小时" : "约 \(hours) 小时 \(rest) 分钟"
  }
}

/// 试看从发起到能播放要经过的几步，卡片上画成几个进度点。第一次用的人多半以为下载完就能播，后面的整理和入库也要算进去。
nonisolated enum EpisodeTrialStage: Int, CaseIterable, Comparable, Sendable {
  case search, download, organize, library

  static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// 试看没能看成的结局，按原因分类：卡片上显示短字，单集面板里显示完整说明。随账号保存。
nonisolated enum EpisodeTrialEnding: Codable, Equatable, Sendable {
  /// 用户取消了试看，或这次搜索在 MoviePilot 上被停掉了。
  case cancelled
  /// 搜索完成，没有符合条件的资源。
  case noEligibleResource
  /// MoviePilot 跳过或没做完这次搜索，说明写明是哪种。
  case searchIncomplete(String)
  case organizationFailed
  case libraryConflict
  /// 跟不下去了：找不到下载记录、搜索记录，下载任务不见了，或整理完成后一直没入库。说明写明是哪种。
  case lostTrack(String)
  /// 试看订阅在别处被删掉了。
  case removedElsewhere
  /// 试看订阅在别处被改过，TV 不再自动处理。
  case modifiedElsewhere
  /// 试看订阅没按要求生效（不是普通订阅、集数、规则没保存上），已停止。说明写明原因。
  case failed(String)

  init?(_ progress: EpisodeTrialProgress) {
    guard case .concluded(let ending) = progress else { return nil }
    self = ending
  }

  var progress: EpisodeTrialProgress { .concluded(self) }

  /// 单集面板里的完整说明。
  var message: String {
    switch self {
    case .cancelled: "已取消试看，可以重新试看"
    case .noEligibleResource: "没有找到符合试看规则的资源，可以在设置里调整试看订阅规则后重新试看"
    case .libraryConflict: "整理已完成，但媒体库中的文件与这一集的信息不符，请在单集详情中重新核对"
    case .searchIncomplete(let message), .lostTrack(let message), .failed(let message): message
    case .organizationFailed: "下载完成了，但 MoviePilot 整理失败，可以在整理记录里查看原因"
    case .removedElsewhere: "试看订阅在别处被删除了，可以重新试看"
    case .modifiedElsewhere: "试看订阅已在别处修改，不再自动处理"
    }
  }

  /// 卡片正中的短字。用户自己取消是预期的结果，卡片上不提示，为 nil。
  var shortLabel: String? {
    switch self {
    case .cancelled: nil
    case .noEligibleResource: "没找到资源"
    case .searchIncomplete: "搜索失败"
    case .organizationFailed: "整理失败"
    case .libraryConflict: "需要核对"
    case .lostTrack: "无法跟踪"
    case .removedElsewhere: "订阅已删"
    case .modifiedElsewhere: "订阅已改"
    case .failed: "试看失败"
    }
  }

  /// 不是这次试看出了问题，是别处处理了这条订阅：卡片上用提示图标，不用警告。
  var isHandledElsewhere: Bool {
    switch self {
    case .removedElsewhere, .modifiedElsewhere: true
    default: false
    }
  }
}

/// 按账号保存的一集的结局。`key` 与 `EpisodeTrialRequest.key` 相同。
nonisolated struct EpisodeTrialStoredEnding: Codable, Equatable, Sendable {
  let key: String
  let ending: EpisodeTrialEnding
  let endedAt: Date
}

/// 一季里提交过试看下载的集，播放器据此在看过一半时提醒订阅这一季。提醒过一次就不再提醒。随账号保存。
nonisolated struct EpisodeTrialSubscribeReminder: Codable, Equatable, Sendable {
  let seasonKey: String
  /// 与 `EpisodeTrialRequest.key` 相同。
  var episodeKeys: Set<String> = []
  var isDone = false
}

/// 证明服务器上某条订阅是本机为试看建的。只在 TV 核对后删掉了它、读到订阅列表里已经没有它，
/// 或者发现它在别处被改过时消失。订阅结束后的下载跟踪由试看服务接手。
nonisolated struct EpisodeTrialCredential: Codable, Equatable, Sendable {
  /// 创建前生成并保存。同一季重试沿用同一个标记，不论哪次请求落了库，订阅上都是它。
  let marker: String
  var target: EpisodeTrialTarget
  let owner: String
  /// 拿到回执、或在订阅列表里按标记认出后补上。
  var subscriptionID: Int?
  /// 写入试看规则后这条订阅的指纹。为空表示还是拒绝所有资源的占位，按 `include` 核对。
  /// 先记本机写入的样子，写入后没读回来时下次也认得出；读回来与写入的不一致时再记上读回的样子，
  /// 收尾时认得出这是自己写过的订阅，核对后删掉。
  var fingerprints: Set<String> = []
  /// 补搜回执给的批次；回执丢了从订阅行的手动搜索状态补。
  var batchID: String?
  /// 只持久化被拒绝的写入阶段，避免保存地址或请求内容。旧凭据没有这个字段。
  enum Write: String, Codable, Sendable {
    case create, prepare, search, cancel, delete

    var message: String {
      switch self {
      case .create: "创建试看订阅被服务器跳转拦截，请检查服务器地址或反向代理配置后重试。"
      case .prepare: "服务器跳转被拦截，已暂停配置试看订阅。请检查服务器地址或反向代理配置后取消试看。"
      case .search: "试看补搜被服务器跳转拦截，正在核对搜索是否已提交。请检查服务器地址或反向代理配置，也可以取消试看。"
      case .cancel, .delete: "清理试看订阅被服务器跳转拦截，请检查服务器地址或反向代理配置后再次取消试看。"
      }
    }
  }
  var blockedWrite: Write?
  /// 取消被拦截时保留用户意图，界面重新允许手动取消。
  var isCancelling: Bool { cancelRequested && blockedWrite == nil }

  /// 订阅的添加时间（MoviePilot 建订阅时按自己的时钟写入），第一次读到带着本机标记的订阅时记下。
  /// 订阅 ID 删掉后会被复用，交接下载跟踪时据此排除更早的下载记录。旧版本解码时忽略这个字段。
  var subscribedAt: String?
  /// 用户要求取消。发出停止请求之前就保存，App 中途退出后接着收尾。
  var cancelRequested = false
  /// 重试也不会变的失败的说明。记下后不再推进，只停掉搜索、核对后删掉订阅，结局显示这段说明。
  var failure: String?
  /// 补搜已明确被拒绝，只剩清理临时订阅。即使重启也不能重新补搜。
  var searchRejection: String?

  var failureEnding: EpisodeTrialEnding? {
    if let searchRejection { return .searchIncomplete(searchRejection) }
    return failure.map(EpisodeTrialEnding.failed)
  }
}

nonisolated enum EpisodeTrialTemporarySubscription {
  static let markerPrefix = "tv-episode-trial-"
  static let blockedInclude = "(?!)"

  static func makeMarker(at date: Date) -> String {
    "\(markerPrefix)\(Int(date.timeIntervalSince1970))-\(UUID().uuidString.lowercased())"
  }

  static func hasMarker(_ row: Subscribe) -> Bool {
    row.filter?.hasPrefix(markerPrefix) == true
  }

  /// 订阅是否还是凭据对应的那一条，并且没被别处改过：占位阶段仍拒绝所有资源；写过规则后仍暂停，
  /// 且 Web 能编辑的字段和本机记下的样子一致。
  static func isUntouched(_ row: Subscribe, by credential: EpisodeTrialCredential) -> Bool {
    let target = credential.target
    guard row.id == credential.subscriptionID, row.filter == credential.marker, row.username == credential.owner,
      row.type == "电视剧", row.identity.map(target.identities.contains) == true, row.season == target.season,
      trimmedNonEmpty([row.episode_group]) == target.episodeGroup
    else { return false }
    // 占位阶段只凭「仍拒绝所有资源」认定没被改过：创建后 MoviePilot 会补默认值，读回之前不知道占位的样子，
    // 记指纹也挡不住读回前的改动。别处只改了其他字段时 TV 仍会接管并删掉，这种订阅本来下载不了任何资源。
    if row.include == blockedInclude { return true }
    guard row.state == "S", let current = try? fingerprint(row) else { return false }
    return credential.fingerprints.contains(current)
  }

  /// Web 编辑框能改的字段的指纹（媒体身份另外核对）。名称、年份由 MoviePilot 定时按媒体信息刷新，不算在内，
  /// 否则 TV 会把自己的订阅当成被别处改过。后端会整理的几处先统一：空文本当作没填，站点去重排序，空列表当作没填。
  static func fingerprint(_ row: Subscribe) throws -> String {
    struct Settings: Encodable {
      let type: String
      let season, start, total, bestVersion, bestVersionFull, searchIMDb, searchInterval: Int?
      let minBitrate, minBitDepth, minSampleRate: Int?
      let sites: [Int]?
      let filterGroups: [String]?
      let texts: [String?]
    }
    let settings = Settings(
      type: row.type, season: row.season, start: row.start_episode, total: row.total_episode,
      bestVersion: row.best_version, bestVersionFull: row.best_version_full, searchIMDb: row.search_imdbid,
      searchInterval: row.search_interval, minBitrate: row.min_bitrate, minBitDepth: row.min_bit_depth,
      minSampleRate: row.min_sample_rate,
      sites: row.sites.flatMap { $0.isEmpty ? nil : Array(Set($0)).sorted() },
      filterGroups: row.filter_groups.flatMap { $0.isEmpty ? nil : $0 },
      texts: [
        row.keyword, row.quality, row.resolution, row.effect, row.include, row.exclude, row.custom_words,
        row.downloader, row.save_path, row.filter, row.episode_group, row.audio_quality, row.audio_format,
        // 分类路径由 MoviePilot 从稳定 ID 派生。
        specified(row.media_category_id) ?? row.media_category,
      ].map(specified))
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return Data(SHA256.hash(data: try encoder.encode(settings))).base64EncodedString()
  }

  /// 写入后读回的订阅是否保留了这次的季集锁定、普通订阅（不洗版）和试看规则。
  static func preservesSettings(of draft: Subscribe, in row: Subscribe) -> Bool {
    (try? fingerprint(draft)) == (try? fingerprint(row))
  }
}

/// 试看订阅固定是普通订阅，试看规则里不提供改成洗版。洗版订阅在 MoviePilot 上固定完整搜索，要把所有站点的所有页翻完
/// 才挑资源下载；普通订阅按用户设的搜索策略（默认智能，各站第一页到齐就先提交）。普通订阅提交下载后，MoviePilot
/// 会自己把订阅标成完成并删掉（记一条订阅历史、发完成通知），试看服务按下载记录接着跟踪。
nonisolated struct EpisodeTrialCreateSubscription: Encodable {
  let name: String?
  let type = "电视剧"
  let year: String?
  let media_source: String
  let media_id: String
  let season: Int
  let episode_group: String?
  let start_episode: Int
  let total_episode: Int
  let best_version = 0
  let best_version_full = 0
  let include = EpisodeTrialTemporarySubscription.blockedInclude
  // 当前 MoviePilot 保留旧 filter 字段，实际筛选读取 include、exclude 和 filter_groups。
  let filter: String

  init(request: EpisodeTrialRequest, marker: String) {
    name = request.media.title
    year = request.media.year
    media_source = request.identity.source
    media_id = request.identity.mediaId
    season = request.season
    episode_group = request.episodeGroup
    start_episode = request.episodeNumber
    // 创建时包含规则拒绝所有资源，暂停后把总集数改为目标集以启用后端手动集数锁。
    total_episode = request.episodeNumber + 1
    filter = marker
  }
}

nonisolated enum EpisodeTrialCreateReceipt {
  /// 后端受理并给出订阅 ID：可能是新建的，也可能是同季已有的那条。
  case accepted(Int)
  case rejected
  case unconfirmed
}

nonisolated enum EpisodeTrialSearchReceipt {
  case scheduled(String)
  case rejected
  case unconfirmed
}

nonisolated struct EpisodeTrialBatch: Decodable {
  let batch_id: String
  let state: String
  let total_count: Int
  let finished_count: Int
  let download_counts: [String: Int]

  var isFinished: Bool { ["completed", "failed", "cancelled", "skipped"].contains(state) }
  var submittedCount: Int { download_counts["submitted"] ?? 0 }

  static func isValidID(_ id: String) -> Bool {
    id.utf8.count == 32 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }
}

nonisolated struct EpisodeTrialTransferJob: Decodable {
  struct Media: Decodable {
    let media_source: String?
    let media_id: String?
    let episode_group: String?
  }

  struct Transfer: Decodable {
    struct Metadata: Decodable {
      let begin_season: Int?
      let end_season: Int?
      let season_episode: String?
      let episode_list: [Int]?

      var reportedSeason: Int? {
        guard let match = season_episode?.prefixMatch(of: /S([0-9]+)(?: |$)/) else { return nil }
        return Int(match.1)
      }
    }

    let downloader: String?
    let download_hash: String?
    let meta: Metadata?
    /// waiting、running、completed、failed。作业里其他任务结束前，结束的任务仍留在队列里。
    let state: String?
  }

  let media: Media?
  let season: Int?
  let tasks: [Transfer]?

  /// 队列里这一集对应的下载器；`among` 不为 nil 时只认其中的下载器。
  /// 整理失败的任务不算：失败已经写进整理记录，不能当成还在整理，也不该挡住重新试看。
  /// 整理完成的任务仍算：刚整理好、还没入库时，重新试看会再下一遍。
  func downloaders(for target: EpisodeTrialTarget, hash: String, among downloaders: [String]?) -> [String] {
    guard let media, let identity = MediaIdentifier.resolve(source: media.media_source, mediaId: media.media_id),
      target.identities.contains(identity), trimmedNonEmpty([media.episode_group]) == target.episodeGroup
    else { return [] }

    return (tasks ?? []).compactMap { task -> String? in
      guard task.download_hash == hash, task.state != "failed", let downloader = trimmedNonEmpty([task.downloader]),
        downloaders?.contains(downloader) ?? true,
        let meta = task.meta, (meta.begin_season ?? meta.reportedSeason ?? season) == target.season,
        meta.end_season == nil || meta.end_season == target.season,
        meta.episode_list?.contains(target.episodeNumber) == true
      else { return nil }
      return downloader
    }
  }
}

/// 下载和整理历史都能提供媒体身份和季集范围。两个接口都不返回下载器，下载记录只能按确认记录认定。
nonisolated struct EpisodeTrialHistoryRecord: Decodable, Sendable {
  struct Note: Decodable, Sendable {
    struct Subscription: Decodable, Sendable {
      let subscription_id: Int?
    }

    struct Selection: Decodable, Sendable {
      let version: Int
      let downloaders: [String: [[Int]]]

      /// 确认记录按下载器累积，本次提交的下载器一定在其中；格式版本不认识时为 nil。多个名字时无法确定本次是哪台。
      var downloaderNames: [String]? {
        guard version == 3 else { return nil }
        return downloaders.keys.compactMap { trimmedNonEmpty([$0]) }.sorted()
      }
    }

    let subscription_download: Subscription?
    let confirmed_selection: Selection?

    private enum CodingKeys: String, CodingKey { case subscription_download, confirmed_selection }

    init(from decoder: Decoder) throws {
      let values = try decoder.container(keyedBy: CodingKeys.self)
      subscription_download = try? values.decodeIfPresent(Subscription.self, forKey: .subscription_download)
      confirmed_selection = try? values.decodeIfPresent(Selection.self, forKey: .confirmed_selection)
    }
  }

  let id: Int
  let title: String?
  let media_source: String?
  let media_id: String?
  let seasons: String?
  let episodes: String?
  let episode_group: String?
  let download_hash: String?
  let status: Bool?
  let date: String?
  let note: Note?
  /// 整理后的位置（只有整理记录有）：叫媒体服务器入库时按它找媒体库。
  let location: TransferredFileLocation

  private enum CodingKeys: String, CodingKey {
    case id, title, media_source, media_id, seasons, episodes, episode_group, download_hash, status
    case date, note, dest, dest_fileitem, category
  }

  init(from decoder: Decoder) throws {
    let values = try decoder.container(keyedBy: CodingKeys.self)
    id = try values.decode(Int.self, forKey: .id)
    title = try? values.decodeIfPresent(String.self, forKey: .title)
    media_source = try values.decodeIfPresent(String.self, forKey: .media_source)
    media_id = try values.decodeIfPresent(String.self, forKey: .media_id)
    seasons = try values.decodeIfPresent(String.self, forKey: .seasons)
    episodes = try values.decodeIfPresent(String.self, forKey: .episodes)
    episode_group = try values.decodeIfPresent(String.self, forKey: .episode_group)
    download_hash = try values.decodeIfPresent(String.self, forKey: .download_hash)
    status = try? values.decodeIfPresent(Bool.self, forKey: .status)
    date = try? values.decodeIfPresent(String.self, forKey: .date)
    note = try? values.decodeIfPresent(Note.self, forKey: .note)
    let fileItem = (try? values.decodeIfPresent(MoviePilotFileItem.self, forKey: .dest_fileitem)) ?? nil
    let dest = (try? values.decodeIfPresent(String.self, forKey: .dest)) ?? nil
    location = TransferredFileLocation(
      path: trimmedNonEmpty([fileItem?.path, dest]),
      category: trimmedNonEmpty([(try? values.decodeIfPresent(String.self, forKey: .category)) ?? nil]))
  }

  var subscriptionID: Int? { note?.subscription_download?.subscription_id }

  func matches(_ request: EpisodeTrialRequest) -> Bool {
    matches(
      identities: request.knownIdentities, season: request.season, episodeGroup: request.episodeGroup,
      episode: request.episodeNumber)
  }

  func matches(_ target: EpisodeTrialTarget) -> Bool {
    matches(
      identities: target.identities, season: target.season, episodeGroup: target.episodeGroup,
      episode: target.episodeNumber)
  }

  private func matches(identities: Set<MediaIdentity>, season: Int, episodeGroup: String?, episode: Int) -> Bool {
    guard let identity = MediaIdentifier.resolve(source: media_source, mediaId: media_id),
      identities.contains(identity),
      trimmedNonEmpty([episode_group]) == episodeGroup,
      seasons.map({ Self.contains(season, in: $0, prefix: "S", single: true) }) == true,
      episodes.map({ Self.contains(episode, in: $0, prefix: "E", single: false) }) == true
    else { return false }
    return true
  }

  /// 有一段格式不对就整条不认。
  private static func contains(_ number: Int, in value: String, prefix: String, single: Bool) -> Bool {
    EpisodeNumberText.ranges(in: value, prefix: prefix, single: single)?.contains { $0.contains(number) } == true
  }
}

nonisolated extension Subscribe {
  /// 带试看标记：不论是本机还是别的设备建的。订阅面板据此不把它当成自己刚建的订阅回滚。
  /// 是不是本机正在试看的订阅，要问 `EpisodeTrialService.trialState(of:)`。
  var hasEpisodeTrialMarker: Bool { EpisodeTrialTemporarySubscription.hasMarker(self) }

  /// 试看的是哪一季哪一集，例如「第 2 季第 5 集」，订阅卡上代替集数进度显示。
  var episodeTrialTargetText: String? {
    guard hasEpisodeTrialMarker, let episode = start_episode, episode > 0 else { return nil }
    return season.map { "第 \($0) 季第 \(episode) 集" } ?? "第 \(episode) 集"
  }
}

/// 本机正在试看的订阅处在哪一步，订阅卡片和季订阅页据此显示。
nonisolated enum EpisodeTrialState: Equatable, Hashable, Sendable {
  case active
  case cancelling
}

/// 本机试看凭据里决定订阅卡片和季订阅页显示的部分：哪条订阅、带哪个标记、是否在取消。
/// 只随认领、取消和了结变化，写指纹、记批次和刷新进度时不变，页面据此跟随而不必观察整个试看服务。
nonisolated struct EpisodeTrialHold: Hashable, Sendable {
  let subscriptionID: Int
  let marker: String
  let state: EpisodeTrialState

  static func holds(in credentials: [EpisodeTrialCredential]) -> Set<EpisodeTrialHold> {
    Set(credentials.compactMap { credential in
      credential.subscriptionID.map {
        EpisodeTrialHold(
          subscriptionID: $0, marker: credential.marker, state: credential.isCancelling ? .cancelling : .active)
      }
    })
  }

  /// 这条订阅是不是本机正在试看的订阅。别的设备留下的、带标记的订阅不算，按普通订阅处理。
  static func state(of subscribe: Subscribe, in holds: Set<EpisodeTrialHold>) -> EpisodeTrialState? {
    guard let id = subscribe.id, let marker = subscribe.filter else { return nil }
    return holds.first { $0.subscriptionID == id && $0.marker == marker }?.state
  }
}

/// 取消试看的结果。`pending` 表示已经请求停止，等搜索结束后由服务在后台删掉订阅。
nonisolated enum EpisodeTrialCancelOutcome: Equatable, Sendable {
  case done
  case pending
  case blocked
  case failed

  var failureMessage: String? {
    switch self {
    case .blocked: EpisodeTrialCredential.Write.cancel.message
    case .failed: EpisodeTrialHoldNotice.cancelFailure
    case .done, .pending: nil
    }
  }
}

/// 碰到试看订阅时的系统提示框文字，订阅面板、首页订阅卡和季订阅页共用。
nonisolated enum EpisodeTrialHoldNotice {
  static let title = "这一季正在试看"
  static let subscribeMessage = "要订阅这一季，先取消试看。已经下载的文件不会删除。"
  /// 不能取消试看的账号看到的说明。
  static let waitMessage = "试看结束后再订阅这一季。"
  static let manageMessage = "这是试看一集用的临时订阅，试看结束后会自动删除。取消试看后，这一季就能正常订阅；已经下载的文件不会删除。"
  /// 不能取消试看的账号在订阅卡片上看到的说明。
  static let infoMessage = "这是试看一集用的临时订阅，试看结束后会自动删除。"
  static let cancellingTitle = "正在取消试看"
  static let cancellingMessage = "等这次搜索停下来后会自动删除试看订阅，之后这一季就能正常订阅。"
  static let cancelTitle = "取消试看"
  static let cancelAndSubscribeTitle = "取消试看，继续订阅"
  static let backTitle = "返回"
  static let cancelFailure = "暂时无法取消试看，请稍后重试。"
  static let cancelPending = "正在取消试看，搜索停下来后会自动完成。"

  /// 提示框出现在哪里：管理这条试看订阅（首页订阅卡、季订阅页），或想订阅被试看占着的这一季（订阅面板）。
  enum Context {
    case manage
    case subscribe
  }

  static func title(isCancelling: Bool) -> String { isCancelling ? cancellingTitle : title }

  static func cancelButtonTitle(for context: Context) -> String {
    switch context {
    case .manage: cancelTitle
    case .subscribe: cancelAndSubscribeTitle
    }
  }

  /// 已在取消时只说明进度；能取消时说明取消的后果，不能取消时说明要等试看结束。
  static func message(for context: Context, isCancelling: Bool, canCancel: Bool) -> String {
    if isCancelling { return cancellingMessage }
    switch context {
    case .manage: return canCancel ? manageMessage : infoMessage
    case .subscribe: return canCancel ? subscribeMessage : waitMessage
    }
  }
}

/// 试看的这一集入库后的提示。用户多半已经离开详情页，看不到进度，所以用全局提示告诉他可以播放了。
nonisolated enum EpisodeTrialReadyNotice {
  static let messageKey = "message"

  static func message(for target: EpisodeTrialTarget) -> String {
    let title = target.title.map { "《\($0)》" } ?? "试看的剧集"
    return "\(title)第 \(target.season) 季第 \(target.episodeNumber) 集已入库，可以播放了。"
  }
}
