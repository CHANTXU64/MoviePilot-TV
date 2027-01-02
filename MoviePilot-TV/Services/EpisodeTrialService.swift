import Combine
import Foundation

nonisolated struct EpisodeTrialRecordsUnavailable: LocalizedError {
  var errorDescription: String? { "本机试看记录尚未就绪，暂时无法操作这条订阅，请稍后重试。" }
}

/// 单集试看：在 MoviePilot 上建一条只针对这一集的临时订阅，暂停后写入试看规则并补搜，搜索结束就删掉它。
///
/// 服务器上留着的订阅由持久保存的凭据负责收尾，只管本机建的；别的设备留下的带标记订阅按普通订阅处理。
/// 订阅删掉后，本机试看的下载回执和查不到下载的起始时间按账号保存，App 重启后打开这一集接着跟踪；
/// 只有页面打开或后台接着跟踪时才轮询。主动接手全服查重命中的回执也按本人分区保存。
/// 试看结束留下的结局按账号保存，App 重启后仍显示，直到用户再次发起或这一集入库。
@MainActor
final class EpisodeTrialService: ObservableObject {
  nonisolated deinit {}

  /// 查这一集在不在媒体库里；`fresh` 时不沿用媒体服务器的集索引缓存。
  typealias Availability = @MainActor (EpisodeTrialRequest, _ fresh: Bool) async -> EpisodeAvailability?
  /// 叫媒体服务器马上入库整理好的这一集（见 `EpisodeResolver.requestLibraryScan`）。
  typealias LibraryScan = @MainActor (EpisodePlaybackContext, LibraryScanRequest) async -> Void
  typealias Sleep = @Sendable (Duration) async throws -> Void

  static let interrupted = EpisodeTrialProgress.unavailable("本次试看查询已中断")
  static let cancelled = EpisodeTrialProgress.concluded(.cancelled)
  static let unconfirmedQuery = EpisodeTrialProgress.unavailable("暂时无法确认试看进度")
  static let released = EpisodeTrialProgress.concluded(.modifiedElsewhere)
  static let removedElsewhere = EpisodeTrialProgress.concluded(.removedElsewhere)
  static let untrackable = EpisodeTrialProgress.concluded(.lostTrack("没有查到这一集的下载，可以重新试看"))
  static let batchLost = EpisodeTrialProgress.concluded(.lostTrack("MoviePilot 找不到这次试看搜索的记录，可以重新试看"))
  static let downloadGone = EpisodeTrialProgress.concluded(.lostTrack("一直没有等到这一集开始整理，可以重新试看"))
  static let downloadDeleted = EpisodeTrialProgress.concluded(.lostTrack("下载任务已经删除，可以重新试看"))
  static let libraryWaitExpired = EpisodeTrialProgress.concluded(
    .lostTrack("整理完成，但媒体库一直没有这一集，可以刷新媒体库后重新试看"))
  /// 整理成功后等媒体服务器入库；连续这么久确认媒体服务器上没有这一集（读取失败、核对中不算）就结束试看，
  /// 避免整理记录和文件在 MoviePilot 里被删掉后永远停在等待入库。
  nonisolated static let libraryWaitLimit: TimeInterval = 30 * 60
  /// MoviePilot 每 5 分钟整理一次下载器里下完的任务；下载列表、整理队列和整理记录连续这么久都明确查不到，
  /// 就当下载任务已经不在了（比如在下载器里删掉了）。留三轮整理的时间，整理稍有积压时不至于过早放弃。
  /// 在 TV 的「下载任务」页删掉的不用等，见 `downloadTaskDeleted`。
  nonisolated static let missingDownloadLimit: TimeInterval = 15 * 60
  /// 下载记录有了、下载器里还没看到过这个任务时，先按「正在下载」显示这么久：MoviePilot 刚把任务加进下载器时
  /// 下载列表里可能还查不到（qBittorrent 5.x 加完要过一会儿才能按 hash 查到），不能显示成已经下完、在等整理。
  nonisolated static let downloadAppearGrace: TimeInterval = 30
  /// 叫媒体服务器按位置刷新以后，这么久还没入库就叫每台刷新整个库（可能刷错了地方，比如新的一集整理到了另一个目录）。
  /// 刷新一部剧、读完新文件一般用不了这么久。
  nonisolated static let libraryScanFallbackDelay: TimeInterval = 2 * 60
  /// 有本机试看订阅需要推进或收尾时，按这个间隔对账。
  nonisolated static let driveInterval = Duration.seconds(20)
  /// 单集进度和已确认归属的资源包下载每 3 秒刷新。
  nonisolated static let downloadPollInterval = Duration.seconds(3)
  /// 资源包在下载时，整理历史和队列比下载快照查得慢一些。
  nonisolated static let resourceOrganizeCheckInterval: TimeInterval = 10
  /// 详情页上较快跟进搜索、整理和入库；离开页面后较少查询仍在等待的任务。
  nonisolated static let visibleTransitionPollInterval = Duration.seconds(5)
  nonisolated static let backgroundWaitingPollInterval = Duration.seconds(30)
  /// 一般对账间隔，也用于后台的单集下载和整理中。
  nonisolated static let activePollInterval = Duration.seconds(10)
  /// 后台的资源包下载、等待正式订阅或提交未确认时放慢到 60 秒。
  nonisolated static let slowPollInterval = Duration.seconds(60)
  /// 下载历史、每个标题的整理历史按时间倒序查找，限制一次轮询的读取量。
  private static let historyPageLimit = 5
  /// 创建没确认的凭据不按时间淘汰，按条数只留最近这么多条。
  private static let unconfirmedLimit = 20
  /// 保存的结局按条数只留最近这么多条。
  nonisolated static let endingLimit = 50
  /// 订阅提醒按季只留最近这么多条。
  nonisolated static let reminderLimit = 100

  private let streamClient = TrialStreamClient()
  @Published private(set) var streamDetection: TrialStreamClient.Detection = .unknown
  private var detection: (credential: UUID, refreshVersion: Bool, task: Task<Void, Never>)?
  private var detectedCredential: UUID?
  /// 检测暂时失败后，到这个时间再由页面轮询重试。
  private var detectionRetry: Date?
  private var detectedDownloaders: [String] = []
  private var supportsSeasonPacks = false
  private struct StreamCandidate {
    let target: TrialStreamClient.Target
    let source: String?
    let checkedAt: Date
    let percent: Double?
    var estimator: EpisodeTrialDownloadETA?
    var remaining: Int?

    init(_ status: TrialStreamClient.Status, target: TrialStreamClient.Target, at date: Date, prior: Self?) {
      self.target = target
      source = status.source_id
      checkedAt = date
      percent = status.filePercent
      guard let percent, let bytes = status.size_bytes, percent < 100 else { return }
      let reusable = prior.flatMap {
        $0.target == target && $0.source == source && $0.estimator?.selectedSize == Double(bytes) ? $0.estimator : nil
      }
      if status.state == "waiting" && status.reason == "stalled" {
        if var previous = reusable, previous.lastProgress == percent {
          previous.notePaused(now: date)
          estimator = previous
        }
        return
      }
      estimator = reusable ?? EpisodeTrialDownloadETA(source: .qbittorrent, selectedSize: Double(bytes))
      remaining = estimator?.record(progress: percent, now: date)
    }
  }

  @Published private var streamCandidates: [String: StreamCandidate] = [:]
  private var episodeMinutes: [String: Int] = [:]
  // 插件超过 20 秒没有采样会重新观察。给状态请求和打开留出余量，短暂切换卡片和面板时复用入口。
  private final class CheckedStreamOffer {
    nonisolated deinit {}
    let offer: TrialStreamClient.Offer
    var checkedAt: Date

    init(_ offer: TrialStreamClient.Offer, checkedAt: Date) {
      self.offer = offer
      self.checkedAt = checkedAt
    }

    func isFresh(at date: Date) -> Bool { (0..<15).contains(date.timeIntervalSince(checkedAt)) }
  }

  @Published private var streamOffers: [String: CheckedStreamOffer] = [:]
  private var streamingKey: String?
  let timing = EpisodeTrialTiming()
  @Published private(set) var progress: [String: EpisodeTrialProgress] = [:]
  /// 当前账号保存的试看规则；没保存过时是默认规则，引用自动创建的优先级规则组，其余沿用 MoviePilot 的默认设置。
  @Published private(set) var rule = EpisodeTrialRule()
  /// 后台补齐默认过滤规则的任务；补上之后保留，本会话不再重复。失败或被打断就清掉，下次读到设置再补。
  private var filterSetupTask: Task<Void, Never>?
  /// 准备试看订阅时发现试看规则组被删了的集，等发起这一集试看的页面弹窗说明。
  private var filterGroupMissingEpisodes: Set<String> = []
  /// 本机建的、服务器上可能还留着的试看订阅。
  @Published private(set) var credentials: [EpisodeTrialCredential] = []
  private weak var api: APIService?
  private let accountData: AccountDataScope
  private var openedAccount: AccountIdentity?
  /// 当前账号的试看分区是否已打开并加载完原规则。编辑器在未打开前生成的默认草稿不得覆盖后续加载的规则。
  var isPartitionOpen: Bool { !isTornDown && openedAccount != nil }
  private var canMaintain: Bool {
    !isTornDown && openedAccount.map { accountData.canMaintainTrial(for: $0) } == true
  }
  private let availability: Availability
  private let libraryScan: LibraryScan
  private let now: @MainActor () -> Date
  private let sleep: Sleep
  private var observations: [String: Observation] = [:] {
    didSet {
      let keys = Set(observations.keys)
      if keys != followedDownloads { followedDownloads = keys }
    }
  }
  /// 订阅删掉以后还在跟下载的集（试看键）。卡片据此在某次查询没查成时照样显示试看中。
  @Published private(set) var followedDownloads: Set<String> = []
  /// 已经结束的试看留下的结局：没有符合条件的资源、搜索失败或被跳过、在别处改过或删掉、已取消、整理失败等。
  /// 用户再次发起或这一集入库前一直显示，刷新不会把它改回「可以试看」。按账号保存，App 重启后仍在；从旧到新排列。
  /// 卡片不刷新进度，没有进度时显示这里保存的结局。
  @Published private(set) var endings: [EpisodeTrialStoredEnding] = []
  /// 提交过试看下载的季，从旧到新排列。下载跟踪会在入库或等待超时后清掉，播放器靠它认出这一集是试看来的。
  private var reminders: [EpisodeTrialSubscribeReminder] = []
  private var seasonRuns: [String: SeasonRun] = [:]
  private var driveLoop: Task<Void, Never>?
  private var adminProxyUpdates: AnyCancellable?

  var unavailableReason: String? {
    guard let api, !isTornDown else { return "当前登录已失效" }
    if api.canRequestSuperUserEndpoints {
      return EpisodeTrialAvailability.unavailableReason(
        canRequestSuperUserEndpoints: true, backendVersion: api.backendVersion)
    }
    if let reason = EpisodeTrialAvailability.memberRestriction(api) { return reason }
    guard let proxy = api.adminSessionProxy else { return AdminSessionProxy.Status.absent.reason }
    return proxy.availability.reason
  }

  /// 打开单集页或需要恢复已确认的试看时才核实，保持设置和其他页面独立。
  func prepareAvailability(retry: Bool = false) async {
    guard !isTornDown, let api, !api.canRequestSuperUserEndpoints, let proxy = api.adminSessionProxy else { return }
    if EpisodeTrialAvailability.memberRestriction(api) == nil {
      watchAdministrator(proxy)
      await proxy.prepare(retry: retry)
    }
    stopTrackingIfUnavailable(proxy)
  }

  private func watchAdministrator(_ proxy: AdminSessionProxy) {
    guard adminProxyUpdates == nil else { return }
    adminProxyUpdates = proxy.changes.sink { [weak self, weak proxy] status in
      guard let self, !isTornDown, let proxy else { return }
      objectWillChange.send()
      if status == .ready {
        scheduleDrive()
        for pages in visiblePages.values { for page in pages.values { page.yield() } }
      } else if status == .unavailable {
        // 版本变化先发布，同一轮核实随后才安排重试。等本轮结束再判断是否还在自动恢复。
        Task { [weak self, weak proxy] in
          if let proxy { self?.stopTrackingIfUnavailable(proxy) }
        }
      } else {
        stopTrackingIfUnavailable(proxy)
      }
    }
  }

  private func stopTrackingIfUnavailable(_ proxy: AdminSessionProxy) {
    guard !observations.isEmpty, !proxy.canKeepTrackingDownloads else { return }
    stopTracking(observations)
  }

  /// 只结束本机对下载的观察。本人订阅仍按原流程收尾，不操作下载器里的任务。
  private func stopTracking(_ stopped: [String: Observation]) {
    guard !stopped.isEmpty, canMaintain, let api else { return }
    let remaining = observations.filter { stopped[$0.key] == nil }
    if stopped.values.contains(where: { $0.shouldPersist }) {
      do { try persist(credentials, observations: remaining) }
      catch {
        Logger.warning("[试看] 未能清除下载跟踪：\(error.localizedDescription)")
        observations = remaining
      }
    } else {
      observations = remaining
    }
    for key in stopped.keys {
      followers.removeValue(forKey: key)?.task.cancel()
      cancelOrganizeCheck(key)
      progress[key] = nil
    }
    if stopped.values.contains(where: { $0.isOwnTrial }) {
      NotificationCenter.default.post(name: .episodeTrialTrackingStopped, object: api)
    }
  }

  private var isTornDown = false
  /// 正在显示这一集的页面，各自等着这一集被发起后接着刷新。有页面时进度直接显示在页面上，不另发通知。
  private var visiblePages: [String: [UUID: AsyncStream<Void>.Continuation]] = [:]
  /// 没有页面在看时接着跟踪的试看。只在本次运行内、试看还在进行时存在。
  private var followers: [String: Follower] = [:]
  /// 在途的催办请求（见 `nudge`），拆除时取消。
  private var nudges: [UUID: Task<Void, Never>] = [:]
  /// 在途的整理状态核对（见 `startOrganizeCheck`），拆除或下载任务消失时取消。
  private var organizeChecks: [String: OrganizeCheck] = [:]
  /// 类型目录失败时，等正常的下载刷新间隔再试，避免单集的快轮询反复请求。
  private var nextDownloadClientWarmup: Date?

  nonisolated struct DownloadReceipt: Codable {
    /// 仅靠本人下载列表查空不能推断全服查重命中的任务已结束。兼容旧回执。
    var fromSharedLookup: Bool? = nil
    /// 旧回执没有历史主键，仍按原流程跟踪入库。
    let historyID: Int?
    let mediaSource: String?
    let mediaID: String?
    let hash: String
    let title: String?
    let date: String?
    /// 认定的下载器：确认记录只列了一台，或接上已有下载时按实时任务认定。下载和整理历史接口都不返回下载器。
    var downloader: String?
    /// 下载记录里确认记录列出的下载器，本次提交的下载器一定在其中；没有确认记录时为 nil。
    /// 列了多台时说明这个 hash 在多台下载器上受理过，认不出本次是哪台。
    let confirmedDownloaders: [String]?
    /// MP 会把之前已选的集也记在新回执里。此时 qB 任务百分比和剩余时间都不代表这一集。
    let multipleFiles: Bool?
    var matchingDownloaders: [String]? = nil

    init?(_ record: EpisodeTrialHistoryRecord) {
      guard let hash = record.download_hash else { return nil }
      self.hash = hash
      historyID = record.id > 0 ? record.id : nil
      mediaSource = record.media_source
      mediaID = record.media_id
      title = record.title
      date = record.date
      let confirmed = record.note?.confirmed_selection?.downloaderNames
      confirmedDownloaders = confirmed?.isEmpty == false ? confirmed : nil
      downloader = confirmedDownloaders?.count == 1 ? confirmedDownloaders?.first : nil
      if let downloader, let ranges = record.note?.confirmed_selection?.downloaders[downloader] {
        multipleFiles = ranges.count > 1 || ranges.contains { $0.count == 2 && $0[0] != $0[1] }
      } else {
        multipleFiles = nil
      }
    }

    /// 本次的任务可能在哪些下载器上；nil 表示不知道，每台都可能。
    var possibleDownloaders: [String]? { downloader.map { [$0] } ?? confirmedDownloaders ?? matchingDownloaders }

    func mayBeOn(_ name: String) -> Bool { possibleDownloaders?.contains(name) ?? true }
  }

  /// 宽限内已经催过整理。宽限结束仍查不到下载时，留一轮给下载器再确认。
  nonisolated private enum OrganizationGraceRetry {
    case waitingForGraceEnd
    case waitingForConfirmation(notBefore: Date)
  }

  /// 本机试看在删订阅后保留下载回执，打开该集时可以恢复跟踪。
  nonisolated private struct Observation: Codable {
    let target: EpisodeTrialTarget
    /// 本机试看订阅的 ID；为空表示看的是别的入口已经在下的这一集。
    let subscriptionID: Int?
    /// 本机发起的试看（本机的试看订阅提交的下载，或用户按「试看」时接上的已有下载）：可提前催 MoviePilot 整理、
    /// 整理好叫媒体服务器入库。只是打开面板时接上的别处下载只显示进度，不替用户叫这些。
    var isOwnTrial: Bool
    /// 普通账号通过本机管理员查询下载。旧回执没有记录这一点，恢复账号时不能据此清除。
    let requiresAdministrator: Bool?
    /// 找不到下载记录时显示的说明。
    let missingEnding: EpisodeTrialEnding?
    /// 本机试看订阅的添加时间（MoviePilot 的时钟）。订阅 ID 会被复用，只认这之后写的下载记录。
    var notBefore: String? = nil
    var receipt: DownloadReceipt?
    /// 按标题分别续查整理历史，nil 是全服查询。只在本次会话跟踪这份回执时使用。
    var transferCursors: [String?: EpisodeTrialLookup.TransferPages.Prefix] = [:]
    /// 只有本轮各项查询都正常、仅剩历史页面未读时，才在前台快速续查。
    var continuingTransferScan = false
    /// 从什么时候起下载列表、整理队列和整理记录都明确查不到这一集。
    var missingSince: Date?
    /// 这次触发整理的机会是否已用掉。得到补催机会时重置。
    var organizationRequested = false
    /// 当前选中文件范围的近期下载样本，仅供本机估算剩余时间。
    var downloadETA: EpisodeTrialDownloadETA?
    /// 下载仍在继续时，最近一次后台整理核对的开始时间。只在本会话内控制查询频率。
    var resourceOrganizeCheckedAt: Date?
    /// 什么时候叫媒体服务器按位置刷新的，以及叫没叫过刷新整个库：每次观察各叫一次。
    var libraryScanRequestedAt: Date?
    var wholeLibraryScanRequested = false
    /// 后台核对到的整理/入库结果，只对这份下载回执有效：下次推进先按它显示，迟到的下载快照不能把阶段退回去。
    /// 只在本会话有效，不随回执保存。
    var reconciled: EpisodeTrialProgress? = nil
    /// 整理成功时记录的文件位置：等待入库期间每次轮询都据此继续按路径扫描，超过兜底间隔再叫全库刷新。
    var libraryScanLocation: TransferredFileLocation? = nil
    /// 连续确认缺集和连续发现冲突分别计时。只在本会话有效。
    var libraryWait: (since: Date, conflict: Bool)?
    /// 用户在 TV 的「下载任务」页删掉了这份下载：整理队列和整理记录都查不到这一集时直接结束，不等
    /// `missingDownloadLimit`。只在本会话有效，重启后按查不到下载的期限处理。
    var deletedInTV = false
    /// 本次运行里在下载器里看到过这个任务在下。没看到过时查不到任务，多半是刚加进去还没列出来。
    var downloadSeen = false
    /// 每次观察最多补催一次，避免下载列表时有时无时反复叫整个整理任务。
    var organizationRetryGranted = false
    var organizationGraceRetry: OrganizationGraceRetry?

    var shouldPersist: Bool { subscriptionID != nil || (isOwnTrial && receipt?.fromSharedLookup == true) }

    private enum CodingKeys: String, CodingKey {
      case target, subscriptionID, isOwnTrial, requiresAdministrator, missingEnding, notBefore, receipt, missingSince
    }
  }

  /// 试看服务自己判定的失败，说明直接显示在进度上。`isPermanent` 的失败重试也不会变，记下后只做收尾。
  nonisolated private struct Failure: Error {
    let message: String
    let isPermanent: Bool
  }

  /// 认证恢复失败也会发生在普通查询中。只为确定没执行的写入保留这一步的语义。
  private struct UnsentWrite: Error {
    let cause: Error
  }

  private struct Follower {
    let id: UUID
    let task: Task<Void, Never>
  }

  /// 一次后台整理状态核对。只保留最新一次，重复触发时沿用在途的。
  private struct OrganizeCheck {
    let id: UUID
    let task: Task<Void, Never>
  }

  /// 范围大的推进覆盖范围小的。主动刷新会核对整理，定时轮询在资源包仍下载时允许跳过近期核对。
  private enum RunKind: Int, Comparable {
    case drive, poll, refresh, start

    static func < (lhs: RunKind, rhs: RunKind) -> Bool { lhs.rawValue < rhs.rawValue }
  }

  /// 后端按季去重订阅，同一季同时只能有一条试看订阅，所以同季的推进依次执行。
  /// 推进由服务持有：页面离开不会把创建、暂停、写规则和补搜截断在中间，会话拆除时统一取消。
  private struct SeasonRun {
    let key: String
    let kind: RunKind
    let task: Task<EpisodeTrialProgress, Never>
  }

  /// 对账一条凭据的结果。
  private enum Driven {
    /// 创建请求没确认，订阅列表里还没有这个标记。
    case unconfirmed
    case inProgress(EpisodeTrialProgress)
    /// 凭据已经了结（删掉了订阅、订阅已不在、或在别处被改过）。
    case ended(EpisodeTrialProgress)

    var progress: EpisodeTrialProgress {
      switch self {
      case .unconfirmed: .submissionUnconfirmed
      case .inProgress(let progress), .ended(let progress): progress
      }
    }
  }

  convenience init(
    api: APIService, activateImmediately: Bool = true,
    now: @escaping @MainActor () -> Date = { Date() },
    sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
    libraryScan: @escaping LibraryScan = { _, _ in },
    availability: @escaping Availability
  ) {
    self.init(
      api: api, accountData: api.accountData, activateImmediately: activateImmediately,
      now: now, sleep: sleep, libraryScan: libraryScan, availability: availability)
  }

  private init(
    api: APIService, accountData: AccountDataScope, activateImmediately: Bool,
    now: @escaping @MainActor () -> Date,
    sleep: @escaping Sleep,
    libraryScan: @escaping LibraryScan,
    availability: @escaping Availability
  ) {
    self.api = api
    self.accountData = accountData
    self.now = now
    self.sleep = sleep
    self.libraryScan = libraryScan
    self.availability = availability
    if activateImmediately { activate() }
  }

  #if TESTING
    convenience init(
      api: APIService, defaults: UserDefaults, activateImmediately: Bool = true,
      now: @escaping @MainActor () -> Date = { Date() },
      sleep: @escaping Sleep = { try await Task.sleep(for: $0) },
      libraryScan: @escaping LibraryScan = { _, _ in },
      availability: @escaping Availability
    ) {
      let scope = AccountDataScope(apiService: api, store: AccountDataStore(defaults: defaults))
      self.init(
        api: api, accountData: scope, activateImmediately: activateImmediately,
        now: now, sleep: sleep, libraryScan: libraryScan, availability: availability)
    }
  #endif

  func activate() {
    guard !isTornDown else { return }
    if openedAccount == nil {
      guard let opened = accountData.openTrialPartition() else { return }
      openedAccount = opened.account
      credentials = opened.credentials
      loadState(for: opened.account)
    }
    guard canMaintain else { return }
    if !observations.isEmpty, let proxy = api?.adminSessionProxy {
      switch proxy.status {
      case .absent, .signInRequired:
        stopTracking(observations.filter { $0.value.requiresAdministrator == true })
      case .checking, .unavailable, .ready:
        watchAdministrator(proxy)
      }
    }
    scheduleDrive()
  }

  private func loadState(for account: AccountIdentity) {
    // 下载回执单独存，凭据的格式不变：装回旧版本时凭据照样读得出，进行中的试看订阅还有人收尾。
    if let data = accountData.readTrialData(.downloads, for: account) {
      do {
        let saved = try JSONDecoder().decode([Observation].self, from: data)
        observations = Dictionary(saved.map { ($0.target.episodeKey, $0) }, uniquingKeysWith: { _, last in last })
        followedDownloads = Set(observations.keys)
      } catch {
        Logger.warning("[试看] 保存的下载跟踪读不出来，打开这一集时按服务器现状重新推导：\(error.localizedDescription)")
      }
    }
    if let data = accountData.readTrialData(.rule, for: account),
      let saved = try? JSONDecoder().decode(EpisodeTrialRule.self, from: data)
    {
      rule = saved
    }
    // 读不出（旧格式或损坏）按没有结局处理，不影响凭据和规则。
    if let data = accountData.readTrialData(.endings, for: account) {
      do {
        endings = try JSONDecoder().decode([EpisodeTrialStoredEnding].self, from: data)
      } catch {
        Logger.warning("[试看] 保存的试看结局读不出来，按没有结局处理：\(error.localizedDescription)")
      }
    }
    if let data = accountData.readTrialData(.reminders, for: account) {
      do {
        reminders = try JSONDecoder().decode([EpisodeTrialSubscribeReminder].self, from: data)
      } catch {
        Logger.warning("[试看] 保存的订阅提醒读不出来，按没有提醒处理：\(error.localizedDescription)")
      }
    }
  }

  func resumeIfVerified() {
    activate()
    guard canMaintain else { return }
    setUpFilterRulesIfAvailable()
    for pages in visiblePages.values { for page in pages.values { page.yield() } }
  }

  /// 规则只影响之后写入的试看订阅；已经写进服务器的不跟着改。
  /// 属于用户主动修改的本地偏好，试看分区已打开时待核对期间也允许保存；补齐服务器过滤规则仍等核实后执行。
  func saveRule(_ rule: EpisodeTrialRule) throws {
    guard !isTornDown, let openedAccount, api?.canRequestSuperUserEndpoints == true else { throw CancellationError() }
    try accountData.writeTrialData(
      try JSONEncoder().encode(rule), to: .rule, for: openedAccount, policy: .userIntent)
    self.rule = rule
    // 选上试看组、而这台设备还没见过这个组时补上规则；见过后被删的不补，没选的话不动服务器。
    setUpFilterRulesIfAvailable()
  }

  // 只合并正在进行的检测。安装插件后回到前台必须重新请求，包括上次未安装的情况。
  func detectStreaming(refreshVersion: Bool = false) async {
    guard let api, !isTornDown else { return }
    let credential = api.session.credentialID
    // 设置页手动复检还要核实版本、清除不支持记录，不能被普通前台检测吞掉。
    if let detection, detection.credential == credential, !refreshVersion || detection.refreshVersion {
      await detection.task.value
      return
    }
    detection?.task.cancel()
    detectionRetry = nil
    if detectedCredential != credential {
      detectedDownloaders = []
      supportsSeasonPacks = false
      streamCandidates.removeAll()
      streamClient.reset()
    }
    // 设置页可显示检查中。同一账号的集卡片保留上次确认的资格，直到复检返回。
    streamDetection = .checking
    let task = Task { [weak self] in
      // 用户刚升级服务器或更换版本时，旧的已确认版本也要重读。
      if refreshVersion, !api.backendVersion.confirmedSupports("3.4.1") || api.settings?.edition != .standard {
        _ = try? await api.fetchSettings()
      }
      guard !Task.isCancelled else { return }
      let result = await TrialStreamClient.detect(api, credential: credential)
      guard let self, !Task.isCancelled, !isTornDown else { return }
      detection = nil
      guard credential == api.session.credentialID else {
        streamDetection = .unknown
        return
      }
      let restriction = TrialStreamClient.restriction(api)
      if let checked = restriction == .unknown ? nil : restriction ?? result {
        let (names, packs): ([String], Bool) = if case .available(let names, let packs) = checked {
          (names, packs)
        } else { ([], false) }
        let unchanged = detectedCredential == credential && detectedDownloaders == names && supportsSeasonPacks == packs
        streamClient.reset(keepingUnsupported: unchanged && !refreshVersion)
        if !unchanged { streamCandidates.removeAll() }
        detectedCredential = credential
        detectedDownloaders = names
        supportsSeasonPacks = packs
        streamDetection = checked
      } else {
        // 暂时没有结论不代表插件停用，保留这份凭据上次确认的下载器和季包支持。
        detectionRetry = now().addingTimeInterval(15)
        streamDetection = .unknown
      }
      for key in Array(streamOffers.keys) where key != streamingKey && streamOffer(key) == nil {
        streamOffers[key] = nil
      }
      for key in visiblePages.keys { updateStreamOffer(key) }
    }
    detection = (credential, refreshVersion, task)
    await task.value
  }

  /// 页面还在跟踪试看时自动再查一次，不用等用户回到前台或打开设置。
  private func retryDetectionIfNeeded() {
    guard detection == nil, let detectionRetry, detectionRetry <= now() else { return }
    Task { await detectStreaming() }
  }

  private func streamTarget(_ key: String, opening original: TrialStreamClient.Target? = nil) -> TrialStreamClient.Target? {
    guard let api, canMaintain, TrialStreamClient.eligible(api),
      let observation = observations[key], observation.isOwnTrial, observation.requiresAdministrator != true,
      let id = observation.subscriptionID, id > 0, let created = observation.notBefore, !created.isEmpty,
      let receipt = observation.receipt, receipt.fromSharedLookup != true,
      let history = receipt.historyID, let name = receipt.downloader, !name.isEmpty
    else { return nil }
    if original == nil {
      guard detectedCredential == api.session.credentialID, detectedDownloaders.contains(name) else { return nil }
    }
    // 已发出的 /open 沿用当时协商的能力，账号、回执和当前下载状态仍逐项核对。
    let packs = original.map { $0.season_packs == true } ?? supportsSeasonPacks
    switch progress[key] {
    case .downloading, .waitingForOrganization, .organizing, .waitingForLibrary: break
    case .downloadingResource where packs: break
    default: return nil
    }
    let target = observation.target
    // MP 校验的是命中的下载记录。仅老回执缺少来源时沿用原来的 TMDB 回退。
    let source: String
    let mediaID: String
    if let rawSource = receipt.mediaSource, let rawID = receipt.mediaID {
      guard let identity = MediaIdentifier.resolve(source: rawSource, mediaId: rawID),
        target.identities.contains(identity) else { return nil }
      source = rawSource
      mediaID = rawID
    } else {
      guard receipt.mediaSource == nil, receipt.mediaID == nil else { return nil }
      source = target.tmdbID == nil ? target.source : "themoviedb"
      mediaID = target.tmdbID.map(String.init) ?? target.mediaId
    }
    return .init(history_id: history, subscription_id: id, created_at: created,
      media_source: source, media_id: mediaID, season: target.season,
      episode: target.episodeNumber, episode_group: target.episodeGroup, downloader: name,
      season_packs: packs ? true : nil)
  }

  func streamOffer(_ key: String) -> TrialStreamClient.Offer? {
    guard let current = streamOffers[key], current.isFresh(at: now()),
      api?.session.credentialID == current.offer.credential,
      streamTarget(key) == current.offer.target else { return nil }
    return current.offer
  }

  /// 面板收起后只响应原账号刚才选中的入口。已能正式播放时留在卡片上，
  /// 不把旧按键改成正式播放，也不再提示等待入库。
  func confirmStreamOffer(_ id: UUID, key: String?, from snapshot: APIServiceSessionSnapshot,
    entry: EpisodeEntry?, unavailable: () -> Void) -> TrialStreamClient.Offer? {
    guard let api, api.isSessionUnchanged(from: snapshot), let entry,
      !entry.offersPlayback, entry.trial.isInProgress else { return nil }
    guard entry.primaryAction == .stream(id), let key, let offer = streamOffer(key),
      offer.id == id, offer.snapshot == snapshot else {
      unavailable()
      return nil
    }
    return offer
  }

  private func updateStreamOffer(_ key: String) {
    guard streamingKey != key, visiblePages[key]?.isEmpty == false else { return }
    guard let api, let target = streamTarget(key) else {
      if streamOffers[key] != nil { streamOffers[key] = nil }
      if streamCandidates[key] != nil { streamCandidates[key] = nil }
      return
    }
    let checkedAt = now()
    streamClient.poll(api, key: key, target: target, episodeMinutes: episodeMinutes[key], checkedAt: checkedAt) {
      [weak self] offer, status in
      guard let self, self.streamingKey != key, self.visiblePages[key]?.isEmpty == false,
        self.streamTarget(key) == target else { return }
      let prior = self.streamCandidates[key]
      if let status {
        if status.filePercent != nil || prior?.target != target {
          self.streamCandidates[key] = StreamCandidate(status, target: target, at: checkedAt, prior: prior)
        }
      } else if prior != nil {
        self.streamCandidates[key] = nil
      }
      guard let offer else {
        if self.streamOffers[key] != nil { self.streamOffers[key] = nil }
        return
      }
      if let current = self.streamOffers[key], current.isFresh(at: self.now()),
        current.offer.source == offer.source, current.offer.size == offer.size,
        current.offer.target == offer.target, current.offer.credential == offer.credential,
        current.offer.durationLimit == offer.durationLimit {
        // 只在本次状态查询成功后续期，保留面板正引用的 ID，避免每次轮询都刷新界面。
        current.checkedAt = checkedAt
        return
      }
      self.streamOffers[key] = CheckedStreamOffer(offer, checkedAt: checkedAt)
      self.timing.mark(key, .streamOffered)
    }
  }

  func beginStreaming(_ offer: TrialStreamClient.Offer) -> Bool {
    guard streamingKey == nil, streamOffer(offer.key) == offer else { return false }
    timing.mark(offer.key, .streamSelected)
    streamingKey = offer.key
    return true
  }

  /// /open 返回时重新核对归属。后台重新检测不能撤销已经通过授权的这次打开。
  func isOpening(_ offer: TrialStreamClient.Offer) -> Bool {
    streamingKey == offer.key && streamOffers[offer.key]?.offer == offer
      && api?.session.credentialID == offer.credential && streamTarget(offer.key, opening: offer.target) == offer.target
  }

  func endStreaming(_ offer: TrialStreamClient.Offer, failed: Bool) {
    guard streamingKey == offer.key else { return }
    streamingKey = nil
    if failed || streamOffer(offer.key) == nil { streamOffers[offer.key] = nil }
    updateStreamOffer(offer.key)
  }

  // MARK: - 页面入口

  /// 用户按「试看」：先按服务器现状对账，这一集已经在路上就接着显示，都没有才新建。
  func start(_ request: EpisodeTrialRequest) async -> EpisodeTrialProgress {
    await timing.measureStart(request.key) { await startAfterChecks(request) }
  }

  private func startAfterChecks(_ request: EpisodeTrialRequest) async -> EpisodeTrialProgress {
    if api?.canRequestSuperUserEndpoints == false {
      await prepareAvailability(retry: true)
      if let reason = unavailableReason { return .unavailable(reason) }
    }
    guard api?.backendVersion.supportsReading(EpisodeTrialAvailability.minimumBackendVersion) == true else {
      return .unavailable(EpisodeTrialAvailability.requirementMessage)
    }
    do { try await api?.prepareMutation(requiring: .episodeTrial) }
    catch { return .unavailable(error.localizedDescription) }
    timing.mark(request.key, .authorized)
    let result = await update(request, kind: .start)
    if let pages = visiblePages[request.key] {
      for page in pages.values { page.yield() }
    } else {
      follow(request)
    }
    return result
  }

  func refresh(_ request: EpisodeTrialRequest) async -> EpisodeTrialProgress {
    await update(request, kind: .refresh)
  }

  /// 页面显示这一集期间刷新进度，调用方在页面的 `.task` 里等待它，页面离开、任务取消时才返回。
  /// 有要跟的事时按间隔刷新；没有时不请求后端，等这一集被发起再继续。只推进已有的试看，不会发起新的。
  /// 页面离开时试看还在进行，就转给服务在后台接着跟踪。
  func poll(_ request: EpisodeTrialRequest) async {
    let key = request.key
    let id = UUID()
    let (started, continuation) = AsyncStream.makeStream(of: Void.self, bufferingPolicy: .bufferingNewest(1))
    followers.removeValue(forKey: key)?.task.cancel()
    episodeMinutes[key] = request.episode.runtimeMinutes
    visiblePages[key, default: [:]][id] = continuation
    defer { leavePage(request, id: id) }
    var wakeUps = started.makeAsyncIterator()
    while !Task.isCancelled, !isTornDown {
      let before = progress[key]
      let wasTracked = isTracked(key)
      let current = await update(request, kind: .poll)
      if !Task.isCancelled {
        retryDetectionIfNeeded()
        updateStreamOffer(key)
      }
      // 刷新途中页面离开了，这次变成可以播放已经没人看到，照样通知。从没试看过、本来就在库里的不算。
      if Task.isCancelled, wasTracked, visiblePages[key]?.count == 1 {
        announceIfReady(request.target, from: before, to: current)
      }
      guard !Task.isCancelled else { return }
      if let delay = pollDelay(for: key, isVisible: true) {
        do { try await sleep(delay) } catch { return }
      } else if await wakeUps.next() == nil {
        return
      }
    }
  }

  /// 用户在「下载任务」页删掉了一个任务：记下这份下载是用户删的，马上按现有流程对账一次。
  /// 已经在整理队列里、整理成功或整理失败的，照整理结果走（季包还在下时其中一集可能已经排进了整理，
  /// TV 这边的队列查询还没回来）；整理队列和整理记录都查不到这一集时直接结束，可以马上重新试看。
  /// 只有 TV 上的删除能这样认：下载列表只列在下的任务，刚下完、还没进整理队列的任务从服务器上看也是不见了。
  /// 认不出试看的任务在哪台下载器上时不动，按 `missingDownloadLimit` 等。
  func downloadTaskDeleted(hash: String, downloader: String) async {
    #if TESTING
      deletedDownloadsForTesting.append("\(downloader)|\(hash)")
    #endif
    func matches(_ receipt: DownloadReceipt?) -> Bool {
      guard let receipt else { return false }
      return receipt.hash.caseInsensitiveCompare(hash) == .orderedSame && receipt.downloader == downloader
    }
    // 回执还没写上的也排进去：同一季在途的刷新可能正在写，排在它后面再认。
    let candidates = observations.values.filter { $0.receipt == nil || matches($0.receipt) }
    for observation in candidates {
      let key = observation.target.episodeKey
      _ = await enqueue(seasonKey: observation.target.seasonKey, key: "deleted-\(key)", kind: .start) { service in
        guard let current = service.observations[key], matches(current.receipt) else {
          return service.progress[key] ?? .notStarted
        }
        service.observations[key]?.deletedInTV = true
        guard let (_, operation) = service.managingOperation() else { return service.progress[key] ?? .notStarted }
        do {
          let result = try await service.observe(key, request: nil, operation: operation)
          try operation.check()
          service.progress[key] = result == .notStarted ? nil : result
          return result
        } catch {
          // 这次没查成：标记留着，下一轮刷新接着按删除处理。
          return service.progress[key] ?? .notStarted
        }
      }
    }
  }

  /// 集列表里一集的试看状态，卡片和单集面板据此显示。`key`、`seasonKey` 与 `EpisodeTrialRequest` 的相同。
  func snapshot(key: String, seasonKey: String) -> EpisodeTrialSnapshot {
    var snapshot = EpisodeTrialSnapshot(
      key: key, seasonKey: seasonKey, progress: progress, endings: endings, credentials: credentials,
      followedDownloads: followedDownloads)
    if !snapshot.isCancelRequested {
      snapshot.streamID = streamOffer(key)?.id
      if let candidate = streamCandidates[key], streamTarget(key) == candidate.target {
        snapshot.canStreamEarly = true
        if let percent = candidate.percent, (0..<15).contains(now().timeIntervalSince(candidate.checkedAt)) {
          switch snapshot.progress {
          case .downloadingResource:
            snapshot.hasEpisodeProgress = true
            snapshot.progress = .downloadingResource(progress: percent, remainingSeconds: candidate.remaining)
          case .downloading where observations[key]?.receipt?.multipleFiles == true:
            snapshot.progress = .downloading(progress: percent, remainingSeconds: candidate.remaining)
          default: break
          }
        }
      }
    }
    return snapshot
  }

  /// 这些集里本次运行查到已经入库的。详情页重新查播放状态前记下，查完交给 `libraryRechecked`。
  func readyEpisodes(among keys: [String]) -> Set<String> {
    Set(keys.filter { progress[$0]?.isReady == true })
  }

  /// 详情页重新查过播放状态。`results` 是这次查到的每集情况（试看键 → 结果），`readyBeforeCheck` 是开始查之前已经入库的集。
  /// 其中这次读成功的，以这次的结果为准：清掉进度，不再按之前的入库结果当作能播。没找到的（比如文件被删了）页面再打开时
  /// 按服务器现状重新推导；只按季号集号找到的（比如媒体服务器刷新元数据后丢了 TMDB 单集编号）要先在面板里说明可能不是这一集。
  /// 读取失败、还在向 TMDB 核对的不动：不知道还在不在。查的途中才入库的也不动：那次结果可能是入库前读的。只用详情页已经读到的结果，不另发请求。
  func libraryRechecked(_ results: [String: EpisodeAvailability], readyBeforeCheck: Set<String>) {
    for key in readyBeforeCheck where progress[key]?.isReady == true {
      guard let result = results[key], !result.canRetryLibraryRead else { continue }
      if case .checking = result { continue }
      progress[key] = nil
    }
  }

  // MARK: - 播放中提醒订阅

  /// 搜索确认提交或拿到下载回执后才记下这一集。仅为核对下载历史而保留的跟踪不算。
  private func rememberTrial(_ target: EpisodeTrialTarget) {
    updateReminder(seasonKey: target.seasonKey) { $0.episodeKeys.insert(target.episodeKey) }
  }

  /// 正在播的这一集是不是本机试看来的，并且这一季还没提醒过订阅。
  func remindsSubscription(episodeKey: String, seasonKey: String) -> Bool {
    reminders.contains { $0.seasonKey == seasonKey && !$0.isDone && $0.episodeKeys.contains(episodeKey) } && canMaintain
  }

  /// 用户看完倒计时或打开订阅面板后，这一季不再提醒。
  func finishSubscribeReminder(seasonKey: String) {
    updateReminder(seasonKey: seasonKey) { $0.isDone = true }
  }

  private func updateReminder(seasonKey: String, _ change: (inout EpisodeTrialSubscribeReminder) -> Void) {
    let old = reminders.last { $0.seasonKey == seasonKey }
    var reminder = old ?? EpisodeTrialSubscribeReminder(seasonKey: seasonKey)
    change(&reminder)
    guard reminder != old, canMaintain, let openedAccount else { return }
    var updated = reminders.filter { $0.seasonKey != seasonKey }
    updated.append(reminder)
    updated.removeFirst(max(0, updated.count - Self.reminderLimit))
    do {
      try accountData.writeTrialData(
        try JSONEncoder().encode(updated), to: .reminders, for: openedAccount, policy: .maintenance)
      reminders = updated
    } catch {
      Logger.warning("[试看] 订阅提醒没有保存：\(error.localizedDescription)")
    }
  }

  // MARK: - 订阅卡片和季订阅页

  /// 这条订阅是不是本机正在试看的订阅。别的设备留下的、带标记的订阅不算，按普通订阅处理。
  func trialState(of subscribe: Subscribe) -> EpisodeTrialState? {
    EpisodeTrialHold.state(of: subscribe, in: EpisodeTrialHold.holds(in: credentials))
  }

  /// 显示可以先用已加载的凭据。写入时，只有读完本机记录才能把带标记的订阅判为其他设备的。
  func checkedTrialState(of subscribe: Subscribe) throws -> EpisodeTrialState? {
    if subscribe.hasEpisodeTrialMarker && openedAccount == nil {
      throw EpisodeTrialRecordsUnavailable()
    }
    return trialState(of: subscribe)
  }

  /// 取消与收尾只看发起人的本地凭据，不能因管理员退出而遗留临时订阅。
  var canCancelTrial: Bool {
    !isTornDown && (api?.canRequestSuperUserEndpoints == true || !credentials.isEmpty)
      && openedAccount.map { accountData.canRecordTrialIntent(for: $0) } == true
  }

  /// 用户取消试看：先记下取消意图，再请求停止搜索；搜索结束后核对并删掉订阅。搜索还没停下来时返回 `pending`，
  /// 服务在后台接着收尾，App 重启后也会继续。已经提交给下载器的任务不动。
  /// 记下意图和其他推进一样排在这一季的队列里：在途的推进写回凭据时不会把它抹掉，之后的推进都按取消处理。
  func cancelTrial(subscriptionID id: Int) async -> EpisodeTrialCancelOutcome {
    guard canCancelTrial, let credential = credentials.first(where: { $0.subscriptionID == id }) else {
      return .failed
    }
    let marker = credential.marker
    _ = await enqueue(seasonKey: credential.target.seasonKey, key: "cancel-\(marker)", kind: .start) { service in
      await service.requestCancel(marker: marker)
    }
    guard !isTornDown else { return .failed }
    guard let current = credentials.first(where: { $0.marker == marker }) else { return .done }
    if current.blockedWrite != nil { return .blocked }
    return current.cancelRequested ? .pending : .failed
  }

  private func requestCancel(marker: String) async -> EpisodeTrialProgress {
    guard let credential = credentials.first(where: { $0.marker == marker }) else { return Self.cancelled }
    do { _ = try record(.cancel, for: credential) } catch { return Self.interrupted }
    cancelOrganizeCheck(credential.target.episodeKey)
    progress[credential.target.episodeKey] = .cancelling
    if !canMaintain { try? await api?.prepareMutation() }
    guard canMaintain else { return .cancelling }
    return await driveStored(seasonKey: credential.target.seasonKey)
  }

  #if TESTING
    /// 等到新一轮可播状态已生效再推进测试时钟，避免仅凭请求已发出误判。
    func streamOfferCheckedAtForTesting(_ key: String) -> Date? { streamOffers[key]?.checkedAt }

    /// 测试用：这一集的后台整理核对是否还没结束。
    func isCheckingOrganizationForTesting(_ key: String) -> Bool { organizeChecks[key] != nil }

    /// 等到本轮已发起的后台请求收尾，便于核对实际发给后端的请求。
    func waitForNudgesForTesting() async {
      for task in nudges.values { await task.value }
    }

    /// 测试用：收到过的删除下载通知（`下载器|hash`），下载任务页的测试据此确认删除会通知试看。
    private(set) var deletedDownloadsForTesting: [String] = []

    /// 测试用：把一条凭据记成本机的，订阅面板和季订阅页的测试据此构造“本机正在试看”的订阅。
    func recordCredentialForTesting(_ credential: EpisodeTrialCredential) throws { try store(credential) }

    /// 测试用：直接写一集的进度，订阅页等消费者的测试据此模拟“试看的集入库了”。
    func setProgressForTesting(_ value: EpisodeTrialProgress?, key: String) { progress[key] = value }

    /// 测试用：清掉这个账号保存的凭据和规则，测试结束时不在偏好里留下记录。
    func clearStoredStateForTesting() {
      guard let openedAccount else { return }
      accountData.clearTrialDataForTesting(for: openedAccount)
    }
  #endif

  func tearDown() {
    isTornDown = true
    timing.interrupt()
    detection?.task.cancel()
    detection = nil
    streamClient.reset()
    streamOffers.removeAll()
    streamCandidates.removeAll()
    adminProxyUpdates = nil
    for run in seasonRuns.values { run.task.cancel() }
    seasonRuns.removeAll()
    filterSetupTask?.cancel()
    filterSetupTask = nil
    driveLoop?.cancel()
    driveLoop = nil
    for follower in followers.values { follower.task.cancel() }
    followers.removeAll()
    for task in nudges.values { task.cancel() }
    nudges.removeAll()
    for check in organizeChecks.values { check.task.cancel() }
    organizeChecks.removeAll()
    for pages in visiblePages.values { for page in pages.values { page.finish() } }
    visiblePages.removeAll()
    credentials.removeAll()
    observations.removeAll()
    endings.removeAll()
    reminders.removeAll()
    progress.removeAll()
  }

  // MARK: - 跟踪与通知

  private func leavePage(_ request: EpisodeTrialRequest, id: UUID) {
    visiblePages[request.key]?.removeValue(forKey: id)?.finish()
    guard visiblePages[request.key]?.isEmpty != false else { return }
    visiblePages[request.key] = nil
    episodeMinutes[request.key] = nil
    follow(request)
  }

  /// 没有页面在看时接着跟踪进行中的试看，入库后发通知，用户离开详情页也能知道可以播放了。
  /// 只在本次运行内，App 重启后进度等页面再打开时按服务器现状推导。
  private func follow(_ request: EpisodeTrialRequest) {
    let key = request.key
    guard !isTornDown, followers[key] == nil, backgroundDelay(for: key) != nil else { return }
    let id = UUID()
    let sleep = self.sleep
    let task = Task { [weak self] in
      while let delay = self?.backgroundDelay(for: key) {
        do { try await sleep(delay) } catch { break }
        guard let self, !Task.isCancelled else { break }
        let before = self.progress[key]
        let current = await self.update(request, kind: .poll)
        guard !Task.isCancelled else { break }
        self.announceIfReady(request.target, from: before, to: current)
      }
      if self?.followers[key]?.id == id { self?.followers[key] = nil }
    }
    followers[key] = Follower(id: id, task: task)
  }

  /// 本机还有这一集的试看订阅，或者正看着它的下载。创建没确认的不算，不为它轮询。
  private func isTracked(_ key: String) -> Bool {
    observations[key] != nil
      || credentials.contains { $0.target.episodeKey == key && $0.subscriptionID != nil }
  }

  private func backgroundDelay(for key: String) -> Duration? {
    isTracked(key) ? pollDelay(for: key, isVisible: false) : nil
  }

  /// 下一次刷新前等多久；nil 表示没有要跟的事。
  private func pollDelay(for key: String, isVisible: Bool) -> Duration? {
    let current = progress[key]
    if observations[key] != nil, api?.canRequestSuperUserEndpoints == false, unavailableReason != nil {
      return Self.slowPollInterval
    }
    guard isTracked(key) else {
      return current == .waitingForSubscription || current == .subscriptionPaused ? Self.slowPollInterval : nil
    }
    switch current {
    case .downloading(nil, _, _):
      // 包括刚提交、下载器里还没列出来的时候：页面上很快再看一次；不在页面上也要在宽限期内看一次。
      return isVisible ? Self.visibleTransitionPollInterval : Self.backgroundWaitingPollInterval
    case .downloading: return isVisible ? Self.downloadPollInterval : Self.activePollInterval
    case .downloadingResource: return isVisible ? Self.downloadPollInterval : Self.slowPollInterval
    case .searching, .organizing: return isVisible ? Self.visibleTransitionPollInterval : Self.activePollInterval
    case .waitingForOrganization, .waitingForLibrary:
      return isVisible ? Self.visibleTransitionPollInterval : Self.backgroundWaitingPollInterval
    case .submissionUnconfirmed:
      return isVisible && observations[key]?.continuingTransferScan == true
        ? Self.visibleTransitionPollInterval : Self.slowPollInterval
    default: return Self.activePollInterval
    }
  }

  private func announceIfReady(
    _ target: EpisodeTrialTarget, from before: EpisodeTrialProgress?, to current: EpisodeTrialProgress
  ) {
    guard current.isReady, before?.isReady != true, !isTornDown, let api else { return }
    NotificationCenter.default.post(
      name: .episodeTrialDidBecomeReady, object: api,
      userInfo: [EpisodeTrialReadyNotice.messageKey: EpisodeTrialReadyNotice.message(for: target)])
  }

  // MARK: - 执行框架

  private struct Operation {
    let api: APIService
    let session: APIServiceSessionSnapshot
    let accountData: AccountDataScope
    let account: AccountIdentity
    var lookup: EpisodeTrialLookup { EpisodeTrialLookup(api) }

    func check() throws {
      try Task.checkCancellation()
      guard api.isSessionUnchanged(from: session), accountData.canMaintainTrial(for: account) else {
        throw CancellationError()
      }
    }
  }

  /// 同一集正在推进且覆盖本次意图时直接等它的结果；否则排在同季上一次推进之后。
  private func enqueue(
    seasonKey: String, key: String, kind: RunKind,
    _ work: @escaping @MainActor @Sendable (EpisodeTrialService) async -> EpisodeTrialProgress
  ) async -> EpisodeTrialProgress {
    guard !isTornDown else { return Self.interrupted }
    if let current = seasonRuns[seasonKey], current.key == key, current.kind >= kind {
      return await current.task.value
    }
    let previous = seasonRuns[seasonKey]?.task
    let task = Task { [weak self] () -> EpisodeTrialProgress in
      _ = await previous?.value
      guard let self else { return EpisodeTrialService.interrupted }
      return await SessionOperation.$isBackground.withValue(kind != .start || SessionOperation.isBackground) {
        await work(self)
      }
    }
    seasonRuns[seasonKey] = SeasonRun(key: key, kind: kind, task: task)
    let result = await task.value
    if seasonRuns[seasonKey]?.task == task { seasonRuns.removeValue(forKey: seasonKey) }
    return result
  }

  /// 每次读到后端设置后调用：试看可用（管理员、版本够）且试看规则选用了试看组时，在后台补齐默认过滤规则，本会话只做一次。
  /// 这台设备见过试看组（自动添加的，或服务器上原本就有）之后就不再自动添加：之后被删，说明用户不想要，只在设置页手动添加。
  /// 试看本身不等它；没补上时试看不用试看组。写入失败或被打断的话，下次读到设置（回前台、重新登录）再补。
  func setUpFilterRulesIfAvailable() {
    guard canMaintain, filterSetupTask == nil, !hasSeenFilterGroup,
      rule.filterGroups?.contains(EpisodeTrialFilterProvisioning.groupName) == true, let api,
      api.canRequestSuperUserEndpoints,
      api.backendVersion.confirmedSupports(EpisodeTrialAvailability.minimumBackendVersion)
    else { return }
    filterSetupTask = Task { [weak self] in
      let outcome = await SessionOperation.$isBackground.withValue(true) { await self?.addFilterRules() }
      guard let outcome, outcome != .ready else { return }
      self?.filterSetupTask = nil
    }
  }

  /// 在 MoviePilot 上添加试看默认规则（后台自动添加和设置页「手动添加」共用）。
  func addFilterRules() async -> EpisodeTrialFilterProvisioner.Outcome {
    guard canMaintain, let api else { return .skipped }
    let outcome = await EpisodeTrialFilterProvisioner(api: api, session: api.sessionSnapshot()).ensure()
    if outcome == .ready, !isTornDown { noteFilterGroupPresent() }
    return outcome
  }

  /// 设置页「添加试看规则组」：后台正在添加时先等它结束，不重复提交同一批规则。
  func addFilterRulesFromSettings() async -> EpisodeTrialFilterProvisioner.Outcome {
    do {
      try await api?.prepareMutation(requiring: .episodeTrial)
    } catch is CancellationError {
      return .skipped
    } catch {
      return .failed(error.localizedDescription)
    }
    await filterSetupTask?.value
    return await addFilterRules()
  }

  /// 这台设备在这个账号下见过试看规则组。之后服务器上没有这个组，就是被删了。
  var hasSeenFilterGroup: Bool {
    openedAccount.map { accountData.readTrialFlag(.filterGroupSeen, for: $0) } ?? false
  }

  /// 发起试看的页面在试看返回后查一次：这一集准备订阅时发现试看组被删了，要弹窗说明。
  /// 弹窗关掉后调用 `markFilterGroupDeletedNoticed()`；没弹出来就不算提示过，下次试看再说明。
  func needsFilterGroupDeletedNotice(for episodeKey: String) -> Bool {
    filterGroupMissingEpisodes.contains(episodeKey)
  }

  /// 用户看过「试看组已删除」的弹窗：这次删除不再提示。
  func markFilterGroupDeletedNoticed() {
    filterGroupMissingEpisodes.removeAll()
    guard !isTornDown, let openedAccount else { return }
    accountData.setTrialFlag(true, for: .filterGroupDeletedNotified, account: openedAccount, policy: .maintenance)
  }

  /// 在服务器上看到了试看组（试看时读到、设置页读到或刚添加上）：记下见过，重新开始「删除后提示一次」。
  func noteFilterGroupPresent() {
    filterGroupMissingEpisodes.removeAll()
    guard !isTornDown, let openedAccount else { return }
    accountData.setTrialFlag(true, for: .filterGroupSeen, account: openedAccount, policy: .maintenance)
    accountData.setTrialFlag(nil, for: .filterGroupDeletedNotified, account: openedAccount, policy: .maintenance)
  }

  /// 准备试看订阅时没找到试看组：见过的话就是被删了，这次删除还没提示过就等页面弹窗。
  private func noteFilterGroupMissing(episodeKey: String) {
    guard hasSeenFilterGroup, let openedAccount,
      !accountData.readTrialFlag(.filterGroupDeletedNotified, for: openedAccount)
    else { return }
    filterGroupMissingEpisodes.insert(episodeKey)
  }

  /// 试看组生效时订阅实际引用的组：先执行用户的筛选组，再由试看组给剩下的候选排序。
  /// 服务器上没有试看组时返回 nil，这次试看不用它；组被改过不管，照用。
  ///
  /// 订阅一旦带了规则组，MoviePilot 就不再读全局「订阅规则组」，只写试看组会丢掉用户在 MoviePilot 上配的筛选。
  /// 试看规则里另选了组就用那些；只选了试看组时沿用 MoviePilot 原本会用的组：
  /// 占位订阅从默认订阅配置继承的组，没有时读全局「订阅规则组」。
  /// 读取失败也返回 nil：不知道用户原本的筛选，宁可不用试看组，也不能替用户丢掉筛选。
  private func priorityFilterGroups(
    selected: [String], inherited: [String]?, episodeKey: String, operation: Operation
  ) async -> (groups: [String], relaxesQuality: Bool)? {
    let trialGroup = EpisodeTrialFilterProvisioning.groupName
    do {
      guard let group = try await operation.api.fetchFilterRuleGroups().first(where: { $0.name == trialGroup }) else {
        try operation.check()
        if operation.api.canRequestSuperUserEndpoints { noteFilterGroupMissing(episodeKey: episodeKey) }
        return nil
      }
      try operation.check()
      if operation.api.canRequestSuperUserEndpoints { noteFilterGroupPresent() }
      var base = selected.filter { $0 != trialGroup }
      if base.isEmpty { base = (inherited ?? []).filter { $0 != trialGroup } }
      if base.isEmpty {
        base = try await operation.lookup.globalGroups().filter { $0 != trialGroup }
      }
      return (base + [trialGroup], EpisodeTrialFilterProvisioning.appliesToEveryDrama(group))
    } catch {
      if !(error is CancellationError) { Logger.warning("[试看] 读取过滤规则组失败，本次不用试看规则组：\(error)") }
      return nil
    }
  }

  /// 本人的对账、取消和清理不依赖代理。新建、写规则和补搜单独核实本轮资格。
  private func managingOperation() -> (api: APIService, operation: Operation)? {
    guard canMaintain, !Task.isCancelled, let api, let openedAccount else {
      return nil
    }
    return (
      api,
      Operation(api: api, session: api.sessionSnapshot(), accountData: accountData, account: openedAccount)
    )
  }

  private func update(_ request: EpisodeTrialRequest, kind: RunKind) async -> EpisodeTrialProgress {
    await enqueue(seasonKey: request.seasonKey, key: request.key, kind: kind) { service in
      if kind == .start { service.timing.startWork(request.key) }
      return await service.run(request, kind: kind)
    }
  }

  /// 原凭据下的临时版本读取失败只暂停推进，保留已经显示的进度。
  private func unavailableProgress(for key: String, api: APIService) -> EpisodeTrialProgress {
    if api.backendVersion.supportsReadScope(since: EpisodeTrialAvailability.minimumBackendVersion) {
      return progress[key] ?? .unavailable("暂时无法确认 MoviePilot 版本，核实后将继续试看。")
    }
    return .unavailable(EpisodeTrialAvailability.requirementMessage)
  }

  private func run(_ request: EpisodeTrialRequest, kind: RunKind) async -> EpisodeTrialProgress {
    guard canMaintain, !Task.isCancelled else { return Self.interrupted }
    guard let (api, operation) = managingOperation() else {
      return .unavailable(EpisodeTrialAvailability.requirementMessage)
    }
    if !api.canRequestSuperUserEndpoints {
      await prepareAvailability()
      if let reason = unavailableReason {
        if kind == .start { return .unavailable(reason) }
        if credential(forSeason: request.seasonKey) == nil {
          return progress[request.key] ?? .unavailable(reason)
        }
      }
    }
    guard api.backendVersion.confirmedSupports(EpisodeTrialAvailability.minimumBackendVersion)
        || (kind != .start && observations[request.key] != nil)
    else {
      return unavailableProgress(for: request.key, api: api)
    }
    // 页面可见时不弹后台通知，但首次就绪仍需更新同剧卡片和详情。普通查集不触发刷新。
    let tracking = isTracked(request.key) && progress[request.key]?.isReady != true
    var result: EpisodeTrialProgress
    do {
      result = try await advance(request, kind: kind, operation: operation)
      try operation.check()
    } catch {
      guard !(error is CancellationError), (try? operation.check()) != nil else { return Self.interrupted }
      guard let reported = report(error, for: request.key, background: SessionOperation.isBackground) else {
        return progress[request.key] ?? Self.unconfirmedQuery
      }
      result = reported
    }
    timing.observe(request.key, result)
    progress[request.key] = result
    if tracking, result.isReady, !isTornDown {
      api.sessionScope.libraryContentChanged(.work(type: "tv", identities: request.knownIdentities))
    }
    return result
  }

  /// 后台写入未执行时保留进度，留给下一轮按服务器现状推进。配置问题仍需用户处理。
  private func report(_ error: Error, for key: String, background: Bool) -> EpisodeTrialProgress? {
    let cause = (error as? UnsentWrite)?.cause ?? error
    let underlying = (cause as? AuthenticationRecoveryFailure)?.underlying ?? cause
    if let blocked = credentials.first(where: { $0.target.episodeKey == key })?.blockedWrite {
      return .unavailable(blocked.message)
    }
    if let apiError = underlying as? APIError, apiError.configurationFailure != nil {
      return .unavailable(apiError.localizedDescription)
    }
    if let write = error as? UnsentWrite {
      if background { return nil }
      return .unavailable(APIError.failureText(write.cause, fallback: "未能推进试看，这次操作没有执行。"))
    }
    if error is BackendChanged || error is OwnershipUnconfirmed || error is VerificationFailure { return .unavailable(error.localizedDescription) }
    switch error {
    case APIError.backendVersionUnavailable, APIError.writeNotSent: return .unavailable(error.localizedDescription)
    default: break
    }
    if let failure = error as? Failure {
      Logger.warning("[试看] \(failure.message)")
      return .unavailable(failure.message)
    }
    Logger.error("[试看] 查询或推进试看失败：\(error.localizedDescription)")
    return Self.unconfirmedQuery
  }

  /// 失败了只记日志、按没拿到结果处理的请求：回执丢了也能从服务器现状补回来，或者下次对账会再查。
  private func attempt<T>(_ action: String, _ request: () async throws -> T) async -> T? {
    do {
      return try await request()
    } catch {
      if !(error is CancellationError) { Logger.warning("[试看] \(action)失败：\(error.localizedDescription)") }
      return nil
    }
  }

  /// 这一集的试看结束了，记下结局，用户再次发起前一直显示。「可以试看」不算结局。
  private func conclude(_ key: String, _ outcome: EpisodeTrialProgress) -> EpisodeTrialProgress {
    clearObservation(key)
    if let ending = EpisodeTrialEnding(outcome) {
      var updated = endings.filter { $0.key != key }
      updated.append(EpisodeTrialStoredEnding(key: key, ending: ending, endedAt: now()))
      updated.removeFirst(max(0, updated.count - Self.endingLimit))
      saveEndings(updated)
    }
    return outcome
  }

  private func ending(for key: String) -> EpisodeTrialProgress? {
    endings.last { $0.key == key }?.ending.progress
  }

  /// 用户再次发起或这一集入库时清掉这一集的结局。
  private func clearEnding(_ key: String) {
    guard endings.contains(where: { $0.key == key }) else { return }
    saveEndings(endings.filter { $0.key != key })
  }

  /// 结局只用来显示：存不下只记日志，不打断试看；拆除后不再写，内存里的也不改。
  private func saveEndings(_ updated: [EpisodeTrialStoredEnding]) {
    guard canMaintain, let openedAccount else { return }
    endings = updated
    do {
      try accountData.writeTrialData(
        try JSONEncoder().encode(updated), to: .endings, for: openedAccount, policy: .maintenance)
    } catch {
      Logger.warning("[试看] 试看结局没有保存：\(error.localizedDescription)")
    }
  }

  // MARK: - 推导与发起

  private func advance(
    _ request: EpisodeTrialRequest, kind: RunKind, operation: Operation
  ) async throws -> EpisodeTrialProgress {
    let key = request.key
    let mayCreate = kind == .start
    if mayCreate { clearEnding(key) }
    let fresh = mayCreate || Self.libraryMayChange(progress[key])
    let library = await availability(request, fresh)
    try operation.check()

    if mayCreate { timing.mark(key, .libraryLookup) }
    var reusableMarker: String?
    var ended: EpisodeTrialProgress?
    if var credential = credential(forSeason: request.seasonKey) {
      // 同一季另一集的创建没确认、用户改按这一集：凭据先改成这一集再对账。旧集的占位已经落库时，
      // 准备阶段按集数对不上停止并删掉它，接着为这一集新建；不能按旧集推进，替用户下载他已经换掉的那一集。
      if mayCreate, credential.subscriptionID == nil, credential.target.episodeKey != key {
        progress[credential.target.episodeKey] = nil
        credential.target = request.target
        try store(credential)
      }
      // 主动重试只放行本次核对。认领到订阅或再次创建时才持久化，读取失败仍保留原拦截状态。
      if mayCreate, credential.blockedWrite == .create {
        credential.blockedWrite = nil
      }
      switch try await drive(credential, operation: operation) {
      case .unconfirmed:
        // 创建没确认：再按「试看」时沿用同一个标记，不论哪次请求落了库，订阅上都是同一个标记。
        // 同一季改试看别的集也沿用：换新标记会让已落库的旧占位没人认领，MoviePilot 按季去重时还会把新请求合到它上面。
        if mayCreate {
          reusableMarker = credential.marker
        } else if credential.target.episodeKey == key {
          if let blocked = credential.blockedWrite { return .unavailable(blocked.message) }
          return .submissionUnconfirmed
        }
      case .inProgress(let current):
        return credential.target.episodeKey == key ? current : .seasonTrialInProgress
      case .ended(let result):
        if credential.target.episodeKey == key { ended = result }
      }
      // 用户按了「试看」：对账刚结束的旧试看不留结局，下面接着按服务器现状发起，结局会挡住新的进度。
      if mayCreate { clearEnding(key) }
    }

    // 按季集号匹配且外部编号没有指向别剧时也算入库，具体依据在单集面板说明。
    if let ready = Self.ready(library) {
      clearObservation(key)
      clearEnding(key)
      return ready
    }
    // 先给后台编号核对留出按位置扫描的等待时间。仍然冲突时结束跟踪，不能用整库扫描解决编号矛盾。
    if fresh, progress[key] == .waitingForLibrary, observations[key] != nil {
      let conflict: Bool
      if case .uncertain(_, let match) = library { conflict = match.requiresManualConfirmation }
      else { conflict = false }
      if library == .notOnServer || conflict {
        let checkedAt = now()
        let wait = observations[key]?.libraryWait
        let since = wait.flatMap { $0.conflict == conflict ? $0.since : nil } ?? checkedAt
        observations[key]?.libraryWait = (since, conflict)
        if conflict {
          guard checkedAt.timeIntervalSince(since) >= Self.libraryScanFallbackDelay else { return .waitingForLibrary }
          return conclude(key, .concluded(.libraryConflict))
        }
        if checkedAt.timeIntervalSince(since) >= Self.libraryWaitLimit {
          return conclude(key, Self.libraryWaitExpired)
        }
      } else {
        observations[key]?.libraryWait = nil
      }
    }
    if let observation = observations[key] {
      // 用户按了「试看」，接上的别处下载也算本机发起的了。
      if mayCreate, !observation.isOwnTrial {
        var adopted = observation
        adopted.isOwnTrial = true
        try setObservation(adopted, for: key)
      }
      let observed = try await observe(key, request: request, scheduled: kind == .poll, operation: operation)
      if mayCreate, observed == .waitingForOrganization, observations[key]?.missingSince != nil {
        // 用户重新发起：下载器、整理队列和整理记录都查不到的旧下载不再挡着，按服务器现状重新推导。
        try setObservation(nil, for: key)
      } else if observations[key] != nil || !mayCreate {
        return observed
      }
    }
    if let ended, !mayCreate { return ended }
    let examined = try await examine(
      request, library: library, mayCreate: mayCreate, marker: reusableMarker, operation: operation)
    if examined == .notStarted, let ending = ending(for: key) { return ending }
    return examined
  }

  private static func ready(_ library: EpisodeAvailability?) -> EpisodeTrialProgress? {
    switch library {
    case .playable(let server): .ready(server: server)
    case .uncertain(let server, let match) where !match.requiresManualConfirmation: .ready(server: server, uncertain: match)
    default: nil
    }
  }

  /// 按服务器现状推导这一集：已有订阅、已在下载或整理时照实显示；都没有、媒体库也确认没有时才新建。
  private func examine(
    _ request: EpisodeTrialRequest, library: EpisodeAvailability?, mayCreate: Bool, marker: String?,
    operation: Operation
  ) async throws -> EpisodeTrialProgress {
    if let existing = try await existingDownload(of: request, isOwnTrial: mayCreate, operation: operation) {
      return existing
    }
    let conflict = try await operation.lookup.conflict(for: request, excluding: Set(credentials.map(\.marker)))
    try operation.check()
    timing.mark(request.key, .duplicateCheck)
    if let conflict { return conflict }
    guard library?.allowsTrial == true else {
      return .unavailable(library?.message ?? "无法确认媒体库是否已有这一集")
    }
    guard mayCreate else { return .notStarted }
    if let reason = unavailableReason { return .unavailable(reason) }
    return try await create(request, marker: marker, operation: operation)
  }

  /// 这一集是不是已经在下载或整理（不论哪个入口提交的）。尽力而为：只看最近几页下载记录。
  /// 下载器连不上又没在别处找到时抛错，交给调用方按“暂时无法确认”处理，不新建。
  private func existingDownload(
    of request: EpisodeTrialRequest, isOwnTrial: Bool, operation: Operation
  ) async throws -> EpisodeTrialProgress? {
    let records = try await downloadHistory(operation: operation, target: request.target, request: request)
    timing.mark(request.key, .historyLookup)
    let receipts = records.compactMap(DownloadReceipt.init)
    guard !receipts.isEmpty else { return nil }
    let queue = try await operation.lookup.queuedDownloads(target: request.target, receipts: receipts)
    try operation.check()
    for (receipt, downloaders) in zip(receipts, queue) {
      if !downloaders.isEmpty {
        try observe(receipt, downloaders: downloaders, request: request, isOwnTrial: isOwnTrial)
        // 外部接手也要把「整理中」写进下载跟踪：任务退出队列后如果整理历史暂时读不出来，
        // 下一轮仍能按已确认阶段继续 fresh 查库，不能退回待确认。
        confirmOrganizing(key: request.key, receipt: receipt)
        return .organizing
      }
    }
    let downloads = try await lookupDownloads(in: receipts, target: request.target, operation: operation)
    if let failure = downloads.failure { throw failure }
    guard let active = downloads.episode else { return nil }
    try observe(active.receipt, downloaders: downloads.matches, request: request, isOwnTrial: isOwnTrial)
    if downloads.matches.count > 1 { return .downloading(progress: nil) }
    return downloadProgress(request.key, active: active, operation: operation)
  }

  private func observe(
    _ receipt: DownloadReceipt, downloaders: Set<String>, request: EpisodeTrialRequest, isOwnTrial: Bool
  ) throws {
    var receipt = receipt
    timing.mark(request.key, .existingReceipt)
    receipt.fromSharedLookup = true
    if receipt.confirmedDownloaders == nil {
      if downloaders.count == 1 { receipt.downloader = downloaders.first }
      else if !downloaders.isEmpty { receipt.matchingDownloaders = downloaders.sorted() }
    }
    var observation = Observation(
      target: request.target, subscriptionID: nil, isOwnTrial: isOwnTrial,
      requiresAdministrator: api?.canRequestSuperUserEndpoints == false, missingEnding: nil, receipt: receipt)
    observation.downloadSeen = true
    try setObservation(observation, for: request.key)
  }

  /// 各阶段只在写请求被拦截时暂停推进。读回失败仍可按服务器现状继续核对。
  /// 允许丢失回执的操作保留原来的恢复方式，取消和配置错误不走这条路径。
  private func write<T>(
    _ step: EpisodeTrialCredential.Write, for credential: EpisodeTrialCredential,
    operation: Operation, unconfirmed: T? = nil, _ request: @MainActor () async throws -> T
  ) async throws -> T {
    do {
      switch step {
      case .create, .prepare, .search:
        if !operation.api.canRequestSuperUserEndpoints, let reason = unavailableReason {
          throw UnsentWrite(cause: APIError.requestRejected(reason))
        }
        return try await operation.api.withVerifiedMutation(requiring: .episodeTrial, request)
      case .cancel, .delete:
        return try await request()
      }
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as UnsentWrite {
      throw error
    } catch {
      // 确定没有执行的写入不按回执丢失处理。创建没发出时不能等着认领一条不存在的订阅。
      let failure = APIError.WriteFailure(error)
      if step == .create, failure == .notSent || failure == .rejected { throw error }
      if failure == .notSent { throw UnsentWrite(cause: error) }
      if (error as? APIError)?.configurationFailure != nil {
        _ = try record(.blocked(step), for: credential)
        try operation.check()
        throw error
      }
      try operation.check()
      guard let unconfirmed else { throw error }
      Logger.warning("[试看] \(step.rawValue) 回执未确认，稍后核对订阅")
      return unconfirmed
    }
  }

  private func create(
    _ request: EpisodeTrialRequest, marker: String?, operation: Operation
  ) async throws -> EpisodeTrialProgress {
    guard let owner = operation.api.currentUserName, !owner.isEmpty else {
      return .unavailable("无法确认试看订阅的归属")
    }
    var credential = EpisodeTrialCredential(
      marker: marker ?? EpisodeTrialTemporarySubscription.makeMarker(at: now()), target: request.target, owner: owner)
    try store(credential)
    let receipt: EpisodeTrialCreateReceipt
    do {
      receipt = try await write(.create, for: credential, operation: operation, unconfirmed: .unconfirmed) {
        try await operation.api.createEpisodeTrialSubscription(
          EpisodeTrialCreateSubscription(request: request, marker: credential.marker))
      }
    } catch where [.notSent, .rejected].contains(APIError.WriteFailure(error)) {
      // 重试沿用的标记还要用来认领上一次可能已创建的订阅。
      if marker == nil { _ = try record(.creation(.rejected), for: credential) }
      return .unavailable(APIError.failureText(error, fallback: "未能创建试看订阅，这次操作没有执行。"))
    }
    // 后端按季去重，返回的 ID 可能指向已有订阅。先记下回执再读回，离页或读回失败后还能对账。
    // 只有订阅行带本次标记才归本机管理，否则只移除本地记录，不能修改或删除用户原有的订阅。
    credential = try record(.creation(receipt), for: credential)
    try operation.check()
    timing.mark(request.key, .created)
    switch receipt {
    case .rejected:
      return .unavailable("MoviePilot 拒绝创建试看订阅")
    case .unconfirmed:
      return .submissionUnconfirmed
    case .accepted(let id):
      let row = try await operation.api.fetchSubscription(id: id)
      try operation.check()
      guard row.filter == credential.marker else {
        try remove(credential)
        return EpisodeTrialLookup.existingSubscription(row, member: operation.api.currentUserName,
          isAdministrator: operation.api.canRequestSuperUserEndpoints)
      }
      return try await drive(credential, operation: operation).progress
    }
  }

  // MARK: - 推进本机的试看订阅

  /// 后台对账一季的凭据，结果写到那一集的进度上，页面打开时直接能看到。
  private func driveStored(seasonKey: String) async -> EpisodeTrialProgress {
    guard let (_, operation) = managingOperation(), let credential = credential(forSeason: seasonKey) else {
      return Self.interrupted
    }
    let key = credential.target.episodeKey
    do {
      let result = try await drive(credential, operation: operation)
      try operation.check()
      var current = result.progress
      if case .ended = result, observations[key] != nil {
        current = try await observe(key, request: nil, operation: operation)
      }
      timing.observe(key, current)
      progress[key] = current
      return current
    } catch {
      guard !(error is CancellationError), (try? operation.check()) != nil else { return Self.interrupted }
      guard let reported = report(error, for: key, background: true) else {
        return progress[key] ?? Self.unconfirmedQuery
      }
      // 临时查询失败保留已有进度，明确的配置或业务问题要让用户看见。
      if reported != Self.unconfirmedQuery { progress[key] = reported }
      return progress[key] ?? reported
    }
  }

  /// 按服务器上这条订阅的样子推进一步：认领 → 暂停 → 写规则 → 补搜 → 搜索结束后核对并删除；
  /// 要求取消时改为请求停止 → 搜索结束后核对并删除。每次都从服务器现状出发，中途中断后下次接着做。
  private func drive(_ start: EpisodeTrialCredential, operation: Operation) async throws -> Driven {
    var credential = start
    /// 服务器上这条订阅现在的样子；nil 表示已经不在（或当前账号看不到）。
    let current: Subscribe?
    if let id = credential.subscriptionID, credential.batchID != nil {
      // 补搜已经发出，只等批次结束：按 ID 读这一条就够了。订阅详情不带手动搜索状态，认领和补回批次
      // 都发生在这之前，要看整份列表。
      current = try await operation.api.fetchSubscriptionIfPresent(id: id)
      try operation.check()
    } else {
      let subscriptions = try await operation.api.fetchSubscriptions(forceRefresh: true)
      try operation.check()
      if credential.subscriptionID == nil {
        // MoviePilot 由数据库唯一键按账号和季去重，同一个标记最多落一条。
        guard
          let id = subscriptions.first(where: { $0.filter == credential.marker && $0.username == credential.owner })?
            .id, id > 0
        else { return .unconfirmed }
        credential.subscriptionID = id
        // 创建回执被拦截后认领到订阅，保留手动取消入口，不自动开始写规则。
        if credential.blockedWrite == .create { credential.blockedWrite = .prepare }
        // 认领后由后台对账接着推进和收尾，不靠页面一直开着。
        try store(credential)
      }
      guard let id = credential.subscriptionID else { return .unconfirmed }
      current = subscriptions.first { $0.id == id }
    }
    guard let row = current, row.filter == credential.marker, row.username == credential.owner else {
      // 这个 ID 上是别的订阅：创建回执给的是同季已有的订阅（后端按季去重），或标记在别处被改掉了。放手不碰。
      if let existing = current {
        try remove(credential)
        return .ended(EpisodeTrialLookup.existingSubscription(existing, member: operation.api.currentUserName,
          isAdministrator: operation.api.canRequestSuperUserEndpoints))
      }
      // 订阅已不在了：补搜提交了下载，MoviePilot 就会把这条普通订阅标成完成并删掉；否则是在别处被删掉。
      // 写过规则就可能补搜过，按下载记录接着看；补搜批次说提交过下载、却找不到记录时按无法跟踪结束。
      if let ending = credential.failureEnding, credential.batchID == nil {
        try remove(credential)
        return .ended(conclude(credential.target.episodeKey, ending.progress))
      }
      guard !credential.fingerprints.isEmpty || credential.batchID != nil else {
        try remove(credential)
        return .ended(conclude(credential.target.episodeKey, Self.removedElsewhere))
      }
      return try await handOffMissingSubscription(credential, operation: operation)
    }
    if credential.subscribedAt == nil, let date = trimmedNonEmpty([row.date]) {
      credential.subscribedAt = date
      try store(credential)
    }
    guard EpisodeTrialTemporarySubscription.isUntouched(row, by: credential) else {
      try remove(credential)
      return .ended(conclude(credential.target.episodeKey, Self.released))
    }
    // 列表可能晚于补搜回执更新。未见批次时既不重提，也不删除可能仍在排队的订阅。
    if credential.batchID == nil, let batchID = Self.manualBatch(of: row) {
      credential.batchID = batchID
      if credential.blockedWrite == .search { credential.blockedWrite = nil }
      try store(credential)
    }
    if let blocked = credential.blockedWrite {
      return .inProgress(.unavailable(blocked.message))
    }
    if credential.cancelRequested || credential.failureEnding != nil {
      return try await cancel(credential, operation: operation)
    }
    if credential.batchID == nil {
      return try await submitSearch(credential, row: row, operation: operation)
    }
    return try await checkSearch(credential, operation: operation)
  }

  /// 普通账号看不到已经完成并移除的订阅批次。批次读不到时仍查下载历史，不能据此认定有人删除。
  private func handOffMissingSubscription(
    _ credential: EpisodeTrialCredential, batch: EpisodeTrialBatch? = nil, operation: Operation
  ) async throws -> Driven {
    let submitted: Bool?
    if let batch { submitted = batch.submittedCount > 0 }
    else if operation.api.canRequestSuperUserEndpoints {
      if let id = credential.batchID, let result = try? await searchBatch(id, operation: operation) {
        submitted = result.submittedCount > 0
      } else { submitted = false }
    } else {
      submitted = try? await operation.lookup.submittedDownload(for: credential)
    }
    try operation.check()
    try remove(credential, following: submitted == false ? Self.removedElsewhere : Self.untrackable)
    if submitted == true { rememberTrial(credential.target) }
    return .ended(submitted == true ? .downloading(progress: nil) : .submissionUnconfirmed)
  }

  private func submitSearch(
    _ start: EpisodeTrialCredential, row: Subscribe, operation: Operation
  ) async throws -> Driven {
    guard let id = start.subscriptionID else { return .unconfirmed }
    if !operation.api.canRequestSuperUserEndpoints {
      await prepareAvailability()
      try operation.check()
      if let reason = unavailableReason { return .inProgress(.unavailable(reason)) }
    }
    guard operation.api.backendVersion.confirmedSupports(EpisodeTrialAvailability.minimumBackendVersion) else {
      return .inProgress(unavailableProgress(for: start.target.episodeKey, api: operation.api))
    }
    var credential = start
    if row.include == EpisodeTrialTemporarySubscription.blockedInclude {
      do {
        try await prepare(&credential, row: row, operation: operation)
      } catch let failure as Failure where failure.isPermanent {
        // 重试也不会变：记下说明，不再推进，核对后删掉这条订阅。删除没成功时下次对账接着收尾。
        Logger.warning("[试看] \(failure.message)，收尾删除试看订阅 \(id)")
        credential = try record(.failed(failure.message), for: credential)
        try operation.check()
        return try await finish(
          credential, batch: nil, outcome: .concluded(.failed(failure.message)), operation: operation)
      }
    }

    guard operation.api.backendVersion.confirmedSupports(EpisodeTrialAvailability.minimumBackendVersion) else {
      return .inProgress(unavailableProgress(for: credential.target.episodeKey, api: operation.api))
    }
    // 回执丢了时列表上也看不到手动搜索，就再发一次；MoviePilot 对同一条订阅的搜索会排队，不会并行。
    timing.mark(credential.target.episodeKey, .rulesReady)
    let receipt: EpisodeTrialSearchReceipt
    do {
      receipt = try await write(.search, for: credential, operation: operation, unconfirmed: .unconfirmed) {
        try await operation.api.searchEpisodeTrialSubscription(id: id)
      }
    } catch APIError.untrustedRedirect {
      // 从已持久化的状态恢复，中途退出或查询失败也不能再次补搜。
      guard let blocked = self.credential(forSeason: credential.target.seasonKey),
        blocked.marker == credential.marker, blocked.blockedWrite == .search
      else { throw CancellationError() }
      return try await drive(blocked, operation: operation)
    }
    credential = try record(.search(receipt), for: credential)
    try operation.check()
    switch receipt {
    case .scheduled:
      timing.mark(credential.target.episodeKey, .searchSubmitted)
      return try await checkSearch(credential, operation: operation)
    case .rejected:
      return try await cancel(credential, operation: operation)
    case .unconfirmed:
      return .inProgress(.searching)
    }
  }

  private func checkSearch(_ credential: EpisodeTrialCredential, operation: Operation) async throws -> Driven {
    // 搜索期间先读好下载器类型：季包一开始下载就能画进度环，不用先显示一轮速率。
    warmDownloadClients(operation: operation)
    guard let batchID = credential.batchID else { return .inProgress(.searching) }
    guard let batch = try await searchBatch(batchID, operation: operation) else {
      // 批次可能随订阅一起变为不可见，收尾时再按本人订阅和下载记录核实。
      return try await finish(credential, batch: nil, outcome: Self.batchLost, batchLost: true, operation: operation)
    }
    guard batch.isFinished else { return .inProgress(.searching) }
    return try await finish(credential, batch: batch, outcome: nil, operation: operation)
  }

  /// 当前账号看不到批次（404）时返回 nil，网络等其他失败照常抛出。
  private func searchBatch(_ id: String, operation: Operation) async throws -> EpisodeTrialBatch? {
    do {
      let batch = try await operation.api.fetchEpisodeTrialBatch(id: id)
      try operation.check()
      return batch
    } catch let error as APIError where error.isNotFound {
      try operation.check()
      Logger.warning("[试看] MoviePilot 找不到试看搜索批次 \(id)")
      return nil
    }
  }

  /// 暂停占位订阅，再写入这一集的季集锁定和试看规则。写入前先记下写入后的指纹，没读回来时下次也认得出。
  /// 不是普通订阅（MoviePilot 改成了洗版）、集数对不上、MoviePilot 拒绝或没按规则保存，重试也不会变，按永久失败交给调用方收尾。
  private func prepare(
    _ credential: inout EpisodeTrialCredential, row: Subscribe, operation: Operation
  ) async throws {
    guard let id = credential.subscriptionID, (row.best_version ?? 0) == 0, (row.best_version_full ?? 0) == 0 else {
      throw Failure(message: "试看订阅没有按普通订阅创建，已停止试看", isPermanent: true)
    }
    var paused = row
    if row.state != "S" {
      let result = try await write(.prepare, for: credential, operation: operation) {
        try await operation.api.updateSubscriptionStatus(id: id, state: "S")
      }
      guard result.success else {
        throw Failure(
          message: trimmedNonEmpty([result.message]).map { "试看订阅暂停失败：\($0)" } ?? "试看订阅暂停失败",
          isPermanent: true)
      }
      try operation.check()
      paused = try await operation.api.fetchSubscription(id: id)
      try operation.check()
      guard EpisodeTrialTemporarySubscription.isUntouched(paused, by: credential), paused.state == "S",
        paused.include == EpisodeTrialTemporarySubscription.blockedInclude
      else { throw Failure(message: "试看订阅的配置刚刚有变化，稍后再核对", isPermanent: false) }
    }
    let episode = credential.target.episodeNumber
    // 占位订阅从目标集开始、总集数比目标集多一集；总集数改成目标集才会启用后端的手动集数锁。
    // 对不上说明这条订阅是为别的集建的（创建回执丢了以后同一季改试看另一集），重试也锁不住。
    // 建好后没来得及暂停（App 退出、网络断开）又赶上 MoviePilot 刷新订阅时，总集数会改成这一季的集数，
    // 试看的恰好是最后一集时也会走到这里。几种条件要同时满足，按停止试看处理，用户可以重新试看。
    guard paused.start_episode == episode, paused.total_episode != episode else {
      throw Failure(message: "试看订阅的集数和要试看的这一集对不上，已停止试看", isPermanent: true)
    }
    var draft = paused
    draft.start_episode = episode
    draft.total_episode = episode
    var effectiveRule = operation.api.canRequestSuperUserEndpoints ? rule : try await operation.lookup.rule()
    var usesPriorityGroup = false
    var relaxesQuality = false
    if effectiveRule.filterGroups?.contains(EpisodeTrialFilterProvisioning.groupName) == true {
      // 试看组用不上时只去掉它，保留用户自己选的组。
      if let priority = await priorityFilterGroups(
        selected: effectiveRule.filterGroups ?? [], inherited: paused.filter_groups,
        episodeKey: credential.target.episodeKey, operation: operation)
      {
        effectiveRule.filterGroups = priority.groups
        usesPriorityGroup = true
        relaxesQuality = priority.relaxesQuality
      } else if var groups = effectiveRule.filterGroups {
        groups.removeAll { $0 == EpisodeTrialFilterProvisioning.groupName }
        // 只剩自动组时不要写空数组：占位订阅可能已经从 MoviePilot 默认订阅配置继承了别的组。
        effectiveRule.filterGroups = groups.isEmpty ? nil : groups
      }
    }
    let defaultInclude =
      effectiveRule.include == nil ? try await operation.api.fetchDefaultTvSubscribeInclude() : nil
    try operation.check()
    effectiveRule.apply(to: &draft, includeFallback: defaultInclude)
    if !usesPriorityGroup, var groups = draft.filter_groups {
      // 降级时连继承自 MoviePilot 默认订阅配置的同名组一起剔除，否则试看仍会提交补齐失败的组。
      groups.removeAll { $0 == EpisodeTrialFilterProvisioning.groupName }
      draft.filter_groups = groups
    }
    if relaxesQuality {
      // 只有试看组确定对这部剧生效时才放宽后端默认的画质筛选：试看规则不再提供质量、分辨率和特效，
      // 留着它们会在规则组之前把候选硬过滤掉。组用不上或不一定生效时保留原值，不能替用户放宽筛选。
      draft.quality = ""
      draft.resolution = ""
      draft.effect = ""
    }
    credential.fingerprints = [try EpisodeTrialTemporarySubscription.fingerprint(draft)]
    try store(credential)

    let result = try await write(.prepare, for: credential, operation: operation) {
      try await operation.api.saveSubscription(original: paused, draft: draft)
    }
    guard result.success else {
      throw Failure(
        message: trimmedNonEmpty([result.message]).map { "保存试看订阅失败：\($0)" } ?? "保存试看订阅失败",
        isPermanent: true)
    }
    try operation.check()
    let updated = try await operation.api.fetchSubscription(id: id)
    try operation.check()
    guard updated.filter == credential.marker, updated.state == "S",
      EpisodeTrialTemporarySubscription.preservesSettings(of: draft, in: updated)
    else {
      // 写完立刻读回的就是这次写入在服务器上的结果，记下它，收尾核对时认得出这是自己写过的订阅。
      // 不一致多半是 MoviePilot 对写入值另有整理，每次都会出现；不记的话每次都留一条暂停的订阅要用户手动删。
      // 代价是保存和读回之间别处恰好改了这条订阅，改动会随收尾一起删掉，空隙和删除前重读一样只隔一个请求。
      if updated.filter == credential.marker,
        let actual = try? EpisodeTrialTemporarySubscription.fingerprint(updated)
      {
        credential.fingerprints.insert(actual)
        try store(credential)
      }
      throw Failure(message: "MoviePilot 没有按试看规则保存这条订阅，已停止试看", isPermanent: true)
    }
  }

  /// 用户取消或永久失败后的收尾：请求停止这次搜索，查到批次已结束才删订阅；没结束时保持「取消中」，下次对账接着查。
  /// MoviePilot 已经没有这次搜索的记录时不再等，删掉订阅，按下载记录看有没有提交过下载。
  private func cancel(
    _ credential: EpisodeTrialCredential, operation: Operation
  ) async throws -> Driven {
    let outcome = credential.failureEnding?.progress ?? Self.cancelled
    // 用户明确取消或准备阶段已经失败，且回执和订阅行上都没有可停止的批次。
    guard let batchID = credential.batchID else {
      return try await finish(credential, batch: nil, outcome: outcome, operation: operation)
    }
    var batch = try await searchBatch(batchID, operation: operation)
    if let current = batch, !current.isFinished {
      _ = try await write(.cancel, for: credential, operation: operation, unconfirmed: false) {
        try await operation.api.cancelEpisodeTrialBatch(id: batchID)
      }
      try operation.check()
      batch = try await searchBatch(batchID, operation: operation)
    }
    guard let batch else {
      return try await finish(credential, batch: nil, outcome: outcome, batchLost: true, operation: operation)
    }
    guard batch.isFinished else { return .inProgress(.cancelling) }
    return try await finish(credential, batch: batch, outcome: outcome, operation: operation)
  }

  /// 删除前当场按 ID 重读核对：只删本机建的、没被别处改过的那一条。删掉后提交过下载的，接着看下载；
  /// `batchLost` 表示不知道这次搜索提交过什么，按下载记录找，找不到就以 `outcome` 结束。
  private func finish(
    _ credential: EpisodeTrialCredential, batch: EpisodeTrialBatch?, outcome: EpisodeTrialProgress?,
    batchLost: Bool = false, operation: Operation
  ) async throws -> Driven {
    guard let id = credential.subscriptionID else { return .unconfirmed }
    let key = credential.target.episodeKey
    let current = try await operation.api.fetchSubscriptionIfPresent(id: id)
    try operation.check()
    guard let row = current else {
      return try await handOffMissingSubscription(credential, batch: batch, operation: operation)
    }
    guard EpisodeTrialTemporarySubscription.isUntouched(row, by: credential) else {
      try remove(credential)
      return .ended(conclude(key, Self.released))
    }
    let deleted = try await write(.delete, for: credential, operation: operation) {
      try await operation.api.deleteSubscription(id: id)
    }
    guard deleted else {
      throw Failure(message: "试看订阅暂时没删掉，稍后会再试", isPermanent: false)
    }
    try operation.check()
    let submitted = (batch?.submittedCount ?? 0) > 0
    let missingRecord = submitted ? Self.untrackable : (batchLost ? outcome ?? Self.batchLost : nil)
    try remove(credential, following: missingRecord)
    if submitted { rememberTrial(credential.target) }
    NotificationCenter.default.post(name: .subscriptionDidUpdate, object: nil)
    if submitted { return .ended(.downloading(progress: nil)) }
    if batchLost { return .ended(.submissionUnconfirmed) }
    return .ended(conclude(key, outcome ?? Self.outcome(of: batch)))
  }

  private static func outcome(of batch: EpisodeTrialBatch?) -> EpisodeTrialProgress {
    switch batch?.state {
    case "completed": .concluded(.noEligibleResource)
    case "cancelled": EpisodeTrialService.cancelled
    case "skipped": .concluded(.searchIncomplete("MoviePilot 跳过了本次试看搜索，可以重新试看"))
    default: .concluded(.searchIncomplete("MoviePilot 没有完成本次试看搜索，可以重新试看"))
    }
  }

  private static func manualBatch(of row: Subscribe) -> String? {
    guard let execution = row.execution_status, execution.source == "manual",
      let batchID = execution.batch_id, EpisodeTrialBatch.isValidID(batchID)
    else { return nil }
    return batchID
  }

  // MARK: - 凭据

  private func credential(forSeason seasonKey: String) -> EpisodeTrialCredential? {
    credentials.first { $0.target.seasonKey == seasonKey }
  }

  private enum TrialEvent {
    case cancel
    case creation(EpisodeTrialCreateReceipt)
    case search(EpisodeTrialSearchReceipt)
    case blocked(EpisodeTrialCredential.Write)
    case failed(String)
  }

  /// 已发请求的回执和用户取消只合并到原分区仍匹配的那一条。记录回执不授予继续写服务器的资格。
  private func record(_ event: TrialEvent, for original: EpisodeTrialCredential) throws -> EpisodeTrialCredential {
    guard !isTornDown, let openedAccount, accountData.canRecordTrialIntent(for: openedAccount),
      let index = credentials.firstIndex(where: { $0.marker == original.marker && $0.target == original.target })
    else { throw CancellationError() }
    var updated = credentials
    switch event {
    case .cancel:
      updated[index].cancelRequested = true
      updated[index].blockedWrite = nil
    case .creation(.accepted(let id)):
      updated[index].subscriptionID = id
    case .creation(.rejected):
      guard updated[index].subscriptionID == nil else { throw CancellationError() }
      updated.remove(at: index)
    case .search(.scheduled(let batchID)):
      updated[index].batchID = batchID
    case .search(.rejected):
      updated[index].searchRejection = "MoviePilot 拒绝试看补搜"
    case .blocked(let step):
      updated[index].blockedWrite = step
    case .failed(let reason):
      updated[index].failure = reason
    case .creation(.unconfirmed), .search(.unconfirmed):
      return updated[index]
    }
    let policy: AccountTrialWritePolicy
    if case .cancel = event {
      policy = .userIntent
    } else {
      policy = .sentReceipt
    }
    try accountData.writeTrialData(
      try JSONEncoder().encode(updated), to: .credentials, for: openedAccount, policy: policy)
    credentials = updated
    scheduleDrive()
    if case .creation(.rejected) = event { return original }
    return updated[index]
  }

  /// 一季只留一条凭据。没确认的凭据按条数淘汰最早的。
  private func store(_ credential: EpisodeTrialCredential) throws {
    var updated = credentials.filter {
      $0.marker != credential.marker && $0.target.seasonKey != credential.target.seasonKey
    }
    updated.append(credential)
    let unconfirmed = updated.filter { $0.subscriptionID == nil }
    if unconfirmed.count > Self.unconfirmedLimit {
      let dropped = Set(unconfirmed.prefix(unconfirmed.count - Self.unconfirmedLimit).map(\.marker))
      updated.removeAll { dropped.contains($0.marker) }
    }
    try persist(updated)
  }

  private func remove(_ credential: EpisodeTrialCredential, following missingRecord: EpisodeTrialProgress? = nil) throws {
    let remaining = credentials.filter { $0.marker != credential.marker }
    var next = observations
    if let missingRecord {
      next[credential.target.episodeKey] = Observation(
        target: credential.target, subscriptionID: credential.subscriptionID, isOwnTrial: true,
        requiresAdministrator: api?.canRequestSuperUserEndpoints == false,
        missingEnding: EpisodeTrialEnding(missingRecord), notBefore: credential.subscribedAt)
    }
    try persist(remaining, observations: missingRecord == nil ? nil : next)
  }

  /// 保存凭据；给了 `next` 时同时保存本机试看的下载回执（删除本机凭据时据此交接下载跟踪）。
  /// 先写下载回执再写凭据：两次写入之间中断时最多两边都在，凭据下次对账会再交接一次，不会丢掉跟踪。
  private func persist(_ updated: [EpisodeTrialCredential], observations next: [String: Observation]? = nil) throws {
    guard !isTornDown, let openedAccount else { throw CancellationError() }
    let encoder = JSONEncoder()
    let downloads = try next.map { try encoder.encode(Array($0.values.filter(\.shouldPersist))) }
    let saved = try encoder.encode(updated)
    try accountData.writeTrialState(
      credentials: saved, downloads: downloads, for: openedAccount, policy: .maintenance)
    if let next { observations = next }
    if credentials != updated { credentials = updated }
    scheduleDrive()
  }

  /// 有已确认的本机试看订阅时按间隔对账，推进或收尾；只剩没确认的凭据时不轮询，等用户再按「试看」。
  private func scheduleDrive() {
    guard canMaintain, driveLoop == nil, credentials.contains(where: { $0.subscriptionID != nil }) else { return }
    let sleep = self.sleep
    driveLoop = Task { [weak self] in
      while self?.canMaintain == true, self?.credentials.contains(where: { $0.subscriptionID != nil }) == true {
        do { try await sleep(Self.driveInterval) } catch { break }
        guard let self, !Task.isCancelled else { break }
        for seasonKey in Set(self.credentials.map(\.target.seasonKey)) {
          guard let key = self.credential(forSeason: seasonKey)?.target.episodeKey else { continue }
          _ = await self.enqueue(seasonKey: seasonKey, key: key, kind: .drive) { service in
            await service.driveStored(seasonKey: seasonKey)
          }
        }
      }
      self?.driveLoop = nil
    }
  }

  // MARK: - 订阅删掉以后看下载

  private func setObservation(_ observation: Observation?, for key: String) throws {
    if observation == nil { cancelOrganizeCheck(key) }
    if observation?.shouldPersist == true || observations[key]?.shouldPersist == true {
      var next = observations
      next[key] = observation
      try persist(credentials, observations: next)
    } else {
      observations[key] = observation
    }
    if let observation, observation.isOwnTrial, observation.receipt != nil {
      rememberTrial(observation.target)
    }
  }

  private func clearObservation(_ key: String) {
    do { try setObservation(nil, for: key) }
    catch { Logger.warning("[试看] 未能清除下载跟踪：\(error.localizedDescription)") }
  }

  private func setMissingSince(_ since: Date?, for key: String) throws {
    guard var observation = observations[key], observation.missingSince != since else { return }
    observation.missingSince = since
    try setObservation(observation, for: key)
  }

  /// 用本次下载记录关联任务，再按下载列表、整理记录和整理队列推导这一集到了哪一步。
  /// 已确认整理成功的结果按回执保留，下载任务消失或整理历史暂时读不出来时继续等入库、驱动扫描，不退回去。
  /// 下载列表、整理队列和整理记录都查不到时按等待整理显示，本机发起的试看催一次整理；有一处没查成时显示没确认。
  /// 这一集整理成功后按路径催入库，仍未入库时回退到全库刷新。
  private func observe(
    _ key: String, request: EpisodeTrialRequest?, scheduled: Bool = false, operation: Operation
  ) async throws -> EpisodeTrialProgress {
    if let proxy = operation.api.adminSessionProxy {
      watchAdministrator(proxy)
      await proxy.prepare()
      try operation.check()
      if !proxy.isReady {
        stopTrackingIfUnavailable(proxy)
        return observations[key] == nil ? .notStarted : Self.unconfirmedQuery
      }
    }
    guard var observation = observations[key] else { return .notStarted }
    observations[key]?.continuingTransferScan = false
    let receipt: DownloadReceipt
    if let saved = observation.receipt {
      receipt = saved
    } else {
      let notBefore = observation.notBefore
      let records = try await downloadHistory(operation: operation, target: observation.target, firstOnly: true) { record in
        record.download_hash != nil && record.matches(observation.target)
          && (observation.subscriptionID == nil || record.subscriptionID == observation.subscriptionID)
          // 同一时钟、同一格式（年-月-日 时:分:秒），按文字比较即可；同秒写入允许命中。
          && notBefore.map { since in record.date.map { $0 >= since } == true } ?? true
      }
      guard let record = records.first, let accepted = DownloadReceipt(record) else {
        return conclude(key, observation.missingEnding?.progress ?? .notStarted)
      }
      receipt = accepted
      observation.receipt = receipt
      try setObservation(observation, for: key)
    }
    let isLocalReceipt = observation.subscriptionID != nil
    timing.mark(key, isLocalReceipt ? .newReceipt : .existingReceipt)

    // 整理成功和文件位置已经按这份回执确认：下载任务消失、整理历史暂时读不出来，都不该退回「正在确认进度」。
    // 继续驱动入库扫描，直到媒体库确认入库（`advance` 在 observe 之前返回 ready）或这份回执被替换。
    if let waiting = confirmedLibraryProgress(key, request: request) { return waiting }

    let downloadLookupStartedAt = now()
    let downloads: DownloadLookup
    do {
      downloads = try await lookupDownloads(
        in: [receipt], target: observation.target, downloaders: receipt.possibleDownloaders, operation: operation)
    } catch {
      if error is CancellationError { throw error }
      try operation.check()
      downloads = DownloadLookup(failure: error)
    }
    // 下载查询挂起期间后台可能已经确认整理成功：先读回执上的最新结果，再处理这次查到的下载列表。
    if let waiting = confirmedLibraryProgress(key, request: request) { return waiting }
    // 认不出本次是哪台下载器（没有确认记录，或列了多台）时不按在下的任务推断：
    // 其中一台可能已经下完，在下的那台只选中了别的集；下载器断开时还会把空列表当成没有任务。
    let owner = receipt.downloader
    if downloads.task != nil { noteDownloadSeen(key) }
    if let episode = downloads.episode, !isLocalReceipt || owner != nil {
      try setMissingSince(nil, for: key)
      if downloads.matches.count > 1 { return .downloading(progress: nil) }
      return downloadProgress(key, active: episode, operation: operation)
    }

    // 已确认归属的季包还在下载：先把下载器当前的进度发布出去，整理历史和队列只在后台核对。
    // 队列慢时不能挡住下一轮下载刷新；整理结果到了再推进阶段（见 `startOrganizeCheck`）。
    if isLocalReceipt, owner != nil, let task = downloads.task {
      try setMissingSince(nil, for: key)
      if let reconciled = observations[key]?.reconciled {
        // 只可能还是「整理中」（等待入库已在前面返回）：复查放到后台，别挡住同集下一轮媒体库检查。
        startOrganizeCheck(key: key, request: request, operation: operation)
        return reconciled
      }
      let snapshot = downloadProgress(key, active: task, operation: operation)
      startOrganizeCheck(key: key, request: request, operation: operation, throttled: scheduled)
      return snapshot
    }

    // 没有可确认归属的在途任务：下载列表、整理记录和整理队列都按当前状态完整对账。
    cancelOrganizeCheck(key)
    // 后台可能在这期间确认了整理成功：清「整理中」之前再看一次，已确认的等待入库优先。
    if let waiting = confirmedLibraryProgress(key, request: request) { return waiting }
    // 已确认整理中的状态不能先清掉：整理历史暂时读不出来时还要靠它继续 fresh 查库。
    // 只有整理历史读全、队列读成功且下载查询没有失败，才有足够证据退出整理中。
    let wasOrganizing = observations[key]?.reconciled?.stage == .organize
    let cursors = observation.transferCursors
    var transfer = try await transferRecord(receipt: receipt, target: observation.target, cursors: cursors, operation: operation)
    if let record = transfer.record, record.status == true {
      try setMissingSince(nil, for: key)
      confirmLibrary(record.location, key: key, receipt: receipt, request: request)
      return .waitingForLibrary
    }
    // 整理历史查询期间后台也可能确认成功。
    if let waiting = confirmedLibraryProgress(key, request: request) { return waiting }

    let queue = await attempt("读取整理队列") {
      try await operation.lookup.queuedDownloads(target: observation.target, receipts: [receipt])
    }
    try operation.check()
    if let waiting = confirmedLibraryProgress(key, request: request) { return waiting }
    if queue?.first?.isEmpty == false {
      try setMissingSince(nil, for: key)
      // 下载器暂时连不上时前台是从队列确认的整理中，也要记到回执上；下载器恢复后不能被季包进度覆盖。
      confirmOrganizing(key: key, receipt: receipt)
      return .organizing
    }
    // 整理可能在读历史和读队列之间完成并出队。退出整理中或结束跟踪前，用同一轮起点复查历史。
    let checkedAt = now()
    let since = observation.missingSince ?? checkedAt
    let expired = checkedAt.timeIntervalSince(since) >= Self.missingDownloadLimit
    if queue != nil, !transfer.isScanning,
      wasOrganizing || transfer.record?.status == false || observations[key]?.deletedInTV == true || expired
    {
      transfer = try await transferRecord(receipt: receipt, target: observation.target, cursors: cursors, operation: operation)
      try operation.check()
      if let record = transfer.record, record.status == true {
        try setMissingSince(nil, for: key)
        confirmLibrary(record.location, key: key, receipt: receipt, request: request)
        return .waitingForLibrary
      }
      if let waiting = confirmedLibraryProgress(key, request: request) { return waiting }
    }
    if wasOrganizing {
      // 整理失败的回执是明确结论，优先于“保留整理中”。
      if Self.organizationFailed(transfer.record, downloads: downloads, queueRead: queue != nil) {
        return conclude(key, .concluded(.organizationFailed))
      }
      // 历史读取失败、队列没读成或下载查询失败时保留已确认阶段；
      // 下一轮 .organizing 仍会 fresh 查媒体库，入库后直接变 ready。
      guard Self.canLeaveOrganizing(
        transferHistoryComplete: transfer.isComplete,
        queueReadSucceeded: queue != nil,
        downloadLookupFailed: downloads.failure != nil
      ) else {
        return .organizing
      }
      observations[key]?.reconciled = nil
      observations[key]?.libraryScanLocation = nil
      observations[key]?.libraryWait = nil
    }
    if isLocalReceipt, let task = downloads.task {
      try setMissingSince(nil, for: key)
      // 认不出是哪台下载器时，在下的同 hash 任务可能只选中了别的集。
      guard owner != nil else { return .submissionUnconfirmed }
      return downloadProgress(key, active: task, operation: operation)
    }
    if Self.organizationFailed(transfer.record, downloads: downloads, queueRead: queue != nil) {
      return conclude(key, .concluded(.organizationFailed))
    }
    if let failure = downloads.failure {
      try setMissingSince(nil, for: key)
      throw failure
    }

    guard transfer.isComplete, queue != nil else {
      // 正常分批读取不打断上次完整查空的计时，也不能据此结束跟踪。读取失败则重新计时。
      if transfer.isScanning, queue != nil {
        observations[key]?.continuingTransferScan = true
      } else {
        try setMissingSince(nil, for: key)
      }
      return .submissionUnconfirmed
    }
    if observations[key]?.deletedInTV == true {
      // 用户在 TV 上删掉了下载，整理队列和读完队列后补查的整理记录也查不到：不用等查不到下载的期限。
      // 补查没查全时上面已经返回，标记留着，下一轮接着核对。
      // 只是打开面板时接上的别处下载（用户没按过「试看」）不留结局，只是不再跟。
      guard observation.isOwnTrial else {
        clearObservation(key)
        return .notStarted
      }
      return conclude(key, Self.downloadDeleted)
    }
    if transfer.record?.status == false, downloads.task != nil {
      // 这一集整理失败、同一个包还在下（别处提交的季包，其余的集还在下）：包下完 MoviePilot 会重新整理
      // （见 `organizationFailed`），不算查不到下载，不开始计时。没有整理记录时同 hash 的任务不能证明还和这一集有关。
      try setMissingSince(nil, for: key)
      return .waitingForOrganization
    }
    if expired { return conclude(key, Self.downloadGone) }
    try setMissingSince(since, for: key)
    // 还没在下载器里看到过这个任务：多半是刚加进去、下载列表还没列出来，宽限内先按正在下载显示，不跳到整理再退回下载。
    let awaitingAppearance =
      observations[key]?.downloadSeen != true && checkedAt.timeIntervalSince(since) < Self.downloadAppearGrace
    // 这里只处理下载器、整理历史和队列均确认查空的结果。下一次下载查询须在一个前台轮询间隔之后发起，
    // 避免连刷时把慢的整理历史查询误当成等过一轮。
    switch observations[key]?.organizationGraceRetry {
    case .waitingForGraceEnd where !awaitingAppearance:
      let confirmAt = checkedAt.addingTimeInterval(Self.visibleTransitionPollInterval.seconds)
      observations[key]?.organizationGraceRetry = .waitingForConfirmation(notBefore: confirmAt)
    case .waitingForConfirmation(let notBefore) where downloadLookupStartedAt >= notBefore:
      grantOrganizationRetry(key)
    default:
      break
    }
    requestOrganization(key: key, duringGrace: awaitingAppearance)
    return awaitingAppearance ? .downloading(progress: nil) : .waitingForOrganization
  }

  /// 在下载器里看到了这个任务在下。之前叫过的「马上整理」是在它还没下完时叫的，下完以后要再叫一次。
  private func noteDownloadSeen(_ key: String) {
    observations[key]?.downloadSeen = true
    grantOrganizationRetry(key)
  }

  /// 允许再叫一次「马上整理」。整个试看只补这一次：下载器读不出来时 MoviePilot 可能给空列表，
  /// 任务时有时无时不能每次消失都叫一次整个整理任务。
  private func grantOrganizationRetry(_ key: String) {
    guard observations[key]?.organizationRequested == true, observations[key]?.organizationRetryGranted != true else {
      return
    }
    observations[key]?.organizationRequested = false
    observations[key]?.organizationRetryGranted = true
    observations[key]?.organizationGraceRetry = nil
  }

  /// 季包的百分比要看下载器口径：qBittorrent 按选中文件、Transmission 按 `sizeWhenDone`，rTorrent 按整个种子。
  /// rTorrent 季包只选一集时，这一集下完也只有约 10%，不能当这一集的进度；下载器类型还没读到时也不知道
  /// 口径，先只显示状态和速率，确认后再画进度环。单集任务的整种子就是这一集，不受影响。
  private func downloadProgress(
    _ key: String, active: ActiveDownload, operation: Operation
  ) -> EpisodeTrialProgress {
    let task = active.task
    if observations[key]?.receipt?.multipleFiles == true {
      observations[key]?.downloadETA = nil
      return active.isSingleEpisode ? .downloading(progress: nil) : .downloadingResource(progress: nil)
    }
    guard let percent = task.progress, (0...100).contains(percent) else {
      observations[key]?.downloadETA = nil
      let speed = task.state == "downloading" ? EpisodeTrialDownloadETA.positiveSpeed(task.dlspeed) : nil
      return active.isSingleEpisode
        ? .downloading(progress: nil, remainingSeconds: nil, speed: speed)
        : .downloadingResource(progress: nil, remainingSeconds: nil, speed: speed)
    }
    let packType = active.isSingleEpisode ? nil : downloaderType(of: active, operation: operation)
    let reportsSelectedProgress = packType.flatMap(EpisodeTrialDownloadETA.Source.init(rawValue:)) != nil
    if !active.isSingleEpisode, percent < 100, !reportsSelectedProgress {
      observations[key]?.downloadETA = nil
      let speed = task.state == "downloading" ? EpisodeTrialDownloadETA.positiveSpeed(task.dlspeed) : nil
      return .downloadingResource(progress: nil, remainingSeconds: nil, speed: speed)
    }
    var remaining: Int?
    var visibleSpeed: String?
    var estimator: EpisodeTrialDownloadETA?
    // MoviePilot 也会把校验、排队和停滞归成 downloading；有实际下载速率才采样。
    if percent < 100, task.state == "downloading", let speed = EpisodeTrialDownloadETA.positiveSpeed(task.dlspeed) {
      let type = packType ?? downloaderType(of: active, operation: operation)
      if type == "rtorrent" { visibleSpeed = speed }
      if let type, let source = EpisodeTrialDownloadETA.Source(rawValue: type),
        let size = task.selectedSize, size.isFinite, size > 0
      {
        let reported = source == .transmission ? EpisodeTrialDownloadETA.reportedSeconds(task.left_time) : nil
        let previous = progress[key]?.stage == .download ? observations[key]?.downloadETA : nil
        if source == .qbittorrent || reported != nil {
          if let previous, previous.source == source, previous.selectedSize == size {
            estimator = previous
          } else {
            estimator = EpisodeTrialDownloadETA(source: source, selectedSize: size)
          }
          remaining = estimator?.record(progress: percent, reportedSeconds: reported, now: now())
        } else if var previous, previous.source == source, previous.selectedSize == size {
          // Transmission 单次未报有效剩余时间时本次不显示 ETA；进度或时间未回退且样本未过期时保留，恢复后继续平滑。
          previous.noteUnavailableReport(progress: percent, now: now())
          if previous.hasSamples { estimator = previous }
        }
      }
    } else if percent < 100, progress[key]?.stage == .download,
      var previous = observations[key]?.downloadETA, previous.lastProgress == percent
    {
      // 停滞或暂停时进度没动：把观测时间交给估算器，恢复后即使进度已经前进也能扣掉已知停顿。
      // 样本留着，恢复下载后不用再攒 30 秒；太旧的样本下次采样时淘汰。
      // 没有速度却变了进度（比如校验）时照旧清空，不把这段跳变算成下载速度。
      previous.notePaused(now: now())
      estimator = previous
    }
    observations[key]?.downloadETA = estimator
    return active.isSingleEpisode
      ? .downloading(progress: percent, remainingSeconds: remaining, speed: visibleSpeed)
      : .downloadingResource(progress: percent, remainingSeconds: remaining, speed: visibleSpeed)
  }

  private func downloaderType(of active: ActiveDownload, operation: Operation) -> String? {
    func type(allowExpired: Bool) -> String? {
      if let proxy = operation.api.adminSessionProxy {
        return proxy.downloaderType(active.downloader, allowExpired: allowExpired)
      }
      return operation.api.cachedEpisodeTrialDownloadClients(allowExpired: allowExpired)?
        .first { $0.name == active.downloader }?.type
    }
    if let fresh = type(allowExpired: false) { return fresh }
    warmDownloadClients(operation: operation)
    return type(allowExpired: true)
  }

  /// 已确认归属的季包还在下载时，整理历史和队列只在后台核对：队列慢时下载进度照常刷新。
  /// 每个键同时只跑一次；结果按阶段只升不降写回，并记在观察上，下一次推进也按它显示。
  private func startOrganizeCheck(
    key: String, request: EpisodeTrialRequest?, operation: Operation, throttled: Bool = false
  ) {
    guard organizeChecks[key] == nil, !isTornDown,
      let observation = observations[key], observation.reconciled?.stage != .library,
      let receipt = observation.receipt, receipt.downloader != nil,
      progress[key] != .cancelling
    else { return }
    let checkedAt = now()
    // 核对只能搭下载轮询的车：差不到一个轮询间隔就到点时这一轮先做，免得要等到下一轮、比原来的 10 秒更晚。
    let due = Self.resourceOrganizeCheckInterval - Self.downloadPollInterval.seconds
    if throttled, let last = observation.resourceOrganizeCheckedAt, (0..<due).contains(checkedAt.timeIntervalSince(last))
    { return }
    observations[key]?.resourceOrganizeCheckedAt = checkedAt
    let id = UUID()
    let task = Task { [weak self] in
      guard let self else { return }
      await self.checkOrganize(
        key: key, receipt: receipt, target: observation.target, request: request, operation: operation)
      if self.organizeChecks[key]?.id == id { self.organizeChecks[key] = nil }
    }
    organizeChecks[key] = OrganizeCheck(id: id, task: task)
  }

  private func checkOrganize(
    key: String, receipt: DownloadReceipt, target: EpisodeTrialTarget,
    request: EpisodeTrialRequest?, operation: Operation
  ) async {
    do {
      let cursors = observations[key]?.transferCursors ?? [:]
      let transfer = try await transferRecord(receipt: receipt, target: target, cursors: cursors, operation: operation)
      try operation.check()
      guard isCurrentDownload(key: key, receipt: receipt) else { return }
      if let record = transfer.record, record.status == true {
        resetMissingSince(key)
        confirmLibrary(record.location, key: key, receipt: receipt, request: request)
        return
      }
      let queue = await attempt("读取整理队列") {
        try await operation.lookup.queuedDownloads(target: target, receipts: [receipt])
      }
      try operation.check()
      guard isCurrentDownload(key: key, receipt: receipt) else { return }
      if let queue {
        if queue.first?.isEmpty == false {
          resetMissingSince(key)
          confirmOrganizing(key: key, receipt: receipt)
        } else if transfer.isComplete, observations[key]?.reconciled?.stage == .organize {
          // 队列确认这一集已退出，整理历史也读完了：不能再停在整理中。能查到同包任务就立刻回到下载快照；
          // 整理历史没读成时截至目前的证据不足，保留上次确认的「整理中」，下一轮再查。
          // 整理失败也一样回到下载：资源包下完时 MoviePilot 会在失败重试次数内重新整理这一集，
          // 所以包还在下就继续等；下完离开下载列表后由完整对账按整理记录判定成功或失败。
          // 先读的历史、后读的队列，这一集可能在两次读取之间整理完：退出前按读完队列之后的记录再看一次。
          let latest = try await transferRecord(receipt: receipt, target: target, cursors: cursors, operation: operation)
          try operation.check()
          guard isCurrentDownload(key: key, receipt: receipt) else { return }
          if let record = latest.record, record.status == true {
            resetMissingSince(key)
            confirmLibrary(record.location, key: key, receipt: receipt, request: request)
            return
          }
          await leaveOrganizing(
            key: key, receipt: receipt, target: target,
            transferHistoryComplete: latest.isComplete, queueReadSucceeded: true,
            operation: operation)
        }
      }
    } catch is CancellationError {
    } catch {
      Logger.warning("[试看] 后台核对整理状态失败：\(error.localizedDescription)")
    }
  }

  private func isCurrentDownload(key: String, receipt: DownloadReceipt) -> Bool {
    !isTornDown && observations[key]?.receipt?.hash == receipt.hash
  }

  /// 退出「整理中」的证据：整理历史读全、队列读成功，且下载查询没有失败。
  /// 下载任务是否还在由调用方决定发布下载进度还是只清缓存。
  nonisolated static func canLeaveOrganizing(
    transferHistoryComplete: Bool,
    queueReadSucceeded: Bool,
    downloadLookupFailed: Bool
  ) -> Bool {
    transferHistoryComplete && queueReadSucceeded && !downloadLookupFailed
  }

  /// 后台核对不能因为保存失败就不推进界面；保存问题只记日志，下一轮完整对账会再写。
  private func resetMissingSince(_ key: String) {
    do { try setMissingSince(nil, for: key) }
    catch { Logger.warning("[试看] 后台核对时没能更新下载跟踪：\(error.localizedDescription)") }
  }

  /// 已确认整理成功、还在等入库：返回等待入库并继续驱动扫描；没有确认结果时为 nil。
  /// 前台每次等到下载列表或整理历史之后都先看它，避免迟到的空列表/读不成的历史覆盖后台刚确认的结果。
  private func confirmedLibraryProgress(_ key: String, request: EpisodeTrialRequest?) -> EpisodeTrialProgress? {
    guard !isCancelling(key), observations[key]?.reconciled?.stage == .library else { return nil }
    if let request, let location = observations[key]?.libraryScanLocation {
      requestLibraryScan(key: key, context: request.playbackContext, file: location)
    }
    return .waitingForLibrary
  }

  /// 整理成功的统一写入点：前台完整对账和后台核对都走这里，按这份回执记下阶段和文件位置，
  /// 后续轮询据此继续驱动入库扫描。回执已被替换时不写；取消是否还在进行看订阅凭据，
  /// 取消已经收尾时，搜索停止前提交的下载继续按回执等入库。
  @discardableResult
  private func confirmLibrary(
    _ location: TransferredFileLocation, key: String, receipt: DownloadReceipt,
    request: EpisodeTrialRequest?
  ) -> Bool {
    guard !isTornDown, observations[key]?.receipt?.hash == receipt.hash, !isCancelling(key) else { return false }
    observations[key]?.reconciled = .waitingForLibrary
    observations[key]?.libraryScanLocation = location
    observations[key]?.libraryWait = nil
    timing.mark(key, .transferred)
    progress[key] = .waitingForLibrary
    if let request {
      requestLibraryScan(key: key, context: request.playbackContext, file: location)
    }
    return true
  }

  /// 这一集是否还有取消没走完：凭据还在并且记着取消，才算还在进行。`.cancelling` 只是上一帧的显示，
  /// 取消收尾删掉凭据后，搜索停止前提交的下载要能接着等入库。
  private func isCancelling(_ key: String) -> Bool {
    credentials.contains { $0.target.episodeKey == key && $0.cancelRequested }
  }

  /// 整理中的统一写入点：前台完整对账和后台核对都走这里，按这份回执记下「整理中」。
  /// 下载器暂时不可用时前台从队列确认的结果也要留在回执上，下载器恢复后不能被季包下载进度盖掉。
  /// 取消进行中、已经确认等待入库或回执被替换时不写。
  @discardableResult
  private func confirmOrganizing(key: String, receipt: DownloadReceipt) -> Bool {
    guard !isTornDown, observations[key]?.receipt?.hash == receipt.hash, !isCancelling(key),
      observations[key]?.reconciled?.stage != .library
    else { return false }
    observations[key]?.reconciled = .organizing
    observations[key]?.libraryScanLocation = nil
    observations[key]?.libraryWait = nil
    timing.mark(key, .organizing)
    progress[key] = .organizing
    return true
  }

  /// 队列成功返回、这一集已退出整理队列，整理历史也读完了：上次确认的「整理中」作废。
  /// 能查到同包任务就立刻发布下载快照，不让卡片停在整理中；任务也不在时只清缓存，交给下一轮完整对账。
  /// 下载列表没查成时不假定任务已经消失，保留整理中再试。
  private func leaveOrganizing(
    key: String, receipt: DownloadReceipt, target: EpisodeTrialTarget,
    transferHistoryComplete: Bool, queueReadSucceeded: Bool, operation: Operation
  ) async {
    guard !isTornDown, observations[key]?.receipt?.hash == receipt.hash, !isCancelling(key),
      observations[key]?.reconciled?.stage == .organize
    else { return }
    let downloads: DownloadLookup
    do {
      downloads = try await lookupDownloads(
        in: [receipt], target: target, downloaders: receipt.possibleDownloaders, operation: operation)
      try operation.check()
    } catch {
      if !(error is CancellationError) {
        Logger.warning("[试看] 退出整理时没能重查下载任务：\(error.localizedDescription)")
      }
      return
    }
    guard isCurrentDownload(key: key, receipt: receipt), !isCancelling(key),
      observations[key]?.reconciled?.stage == .organize
    else {
      return
    }
    guard Self.canLeaveOrganizing(
      transferHistoryComplete: transferHistoryComplete,
      queueReadSucceeded: queueReadSucceeded,
      downloadLookupFailed: downloads.failure != nil
    ) else { return }
    observations[key]?.reconciled = nil
    observations[key]?.libraryScanLocation = nil
    observations[key]?.libraryWait = nil
    if let task = downloads.task, receipt.downloader != nil {
      progress[key] = downloadProgress(key, active: task, operation: operation)
    }
  }

  private func cancelOrganizeCheck(_ key: String) {
    organizeChecks.removeValue(forKey: key)?.task.cancel()
  }

  /// 目录过期时后台补查，估算和速度继续沿用本会话上次确认的类型。
  private func warmDownloadClients(operation: Operation) {
    if operation.api.canRequestSuperUserEndpoints, operation.api.cachedEpisodeTrialDownloadClients() != nil { return }
    let checkedAt = now()
    if nextDownloadClientWarmup.map({ checkedAt < $0 }) != true {
      nextDownloadClientWarmup = checkedAt.addingTimeInterval(10)
      nudge("读取试看下载器类型") { api in
        try operation.check()
        try await EpisodeTrialLookup(api).warmClientTypes()
      }
    }
  }

  /// 下载不在实时列表时可尝试提前执行定时整理，下载可能已在两次查询之间完成。
  /// 会顺带整理下载器里其他下完还没整理的任务（本来 5 分钟内也会整理）。
  private func requestOrganization(key: String, duringGrace: Bool) {
    guard let observation = observations[key], observation.isOwnTrial, !observation.organizationRequested else { return }
    observations[key]?.organizationRequested = true
    if duringGrace, !observation.organizationRetryGranted {
      observations[key]?.organizationGraceRetry = .waitingForGraceEnd
    }
    nudge("叫 MoviePilot 马上整理") { api in
      if try await !EpisodeTrialLookup(api).requestOrganization() {
        Logger.warning("[试看] MoviePilot 没有受理马上整理")
      }
    }
  }

  /// 整理好了：叫媒体服务器马上入库，不等它自己发现新文件（Emby 的实时监控要等一分半，网络挂载常常收不到通知）。
  /// 先按整理后的位置刷新；叫过 `libraryScanFallbackDelay` 还没入库（这里只在还没入库时才会走到），再叫每台刷新整个库。
  private func requestLibraryScan(key: String, context: EpisodePlaybackContext, file: TransferredFileLocation) {
    guard let observation = observations[key], observation.isOwnTrial else { return }
    let scan = libraryScan
    guard let requestedAt = observation.libraryScanRequestedAt else {
      timing.mark(key, .scanRequested)
      observations[key]?.libraryScanRequestedAt = now()
      nudge("叫媒体服务器入库") { _ in await scan(context, .located(file)) }
      return
    }
    guard !observation.wholeLibraryScanRequested,
      now().timeIntervalSince(requestedAt) >= Self.libraryScanFallbackDelay
    else { return }
    observations[key]?.wholeLibraryScanRequested = true
    nudge("叫媒体服务器刷新整个库") { _ in await scan(context, .everything) }
  }

  /// 只是催一下、不影响试看进度的请求：不排进这一季的推进队列，不等它返回；失败只记日志。拆除时一起取消。
  private func nudge(_ action: String, _ work: @escaping @MainActor (APIService) async throws -> Void) {
    guard let (api, _) = managingOperation() else { return }
    let id = UUID()
    nudges[id] = Task { [weak self] in
      do {
        guard self?.canMaintain == true else { throw CancellationError() }
        try await SessionOperation.$isBackground.withValue(true) { try await work(api) }
      } catch is CancellationError {
      } catch {
        Logger.warning("[试看] \(action)失败：\(error.localizedDescription)")
      }
      self?.nudges[id] = nil
    }
  }

  /// 下载记录按时间倒序。只需要认领最新一条时，在命中页立刻停止。
  private func downloadHistory(
    operation: Operation, target: EpisodeTrialTarget, request: EpisodeTrialRequest? = nil, firstOnly: Bool = false,
    matching matches: (EpisodeTrialHistoryRecord) -> Bool = { _ in true }
  ) async throws -> [EpisodeTrialHistoryRecord] {
    var records: [EpisodeTrialHistoryRecord] = []
    for page in 1...Self.historyPageLimit {
      let batch = try await operation.lookup.downloadHistory(page: page, target: target, request: request)
      try operation.check()
      if firstOnly {
        if let record = batch.records.first(where: matches) { return [record] }
      } else {
        records += batch.records.filter(matches)
      }
      guard batch.hasMore else { break }
    }
    return records
  }

  private struct TransferCheck {
    var record: EpisodeTrialHistoryRecord?
    var hasMore = false
    var failed = false
    var isScanning: Bool { hasMore && !failed }
    var isComplete: Bool { !hasMore && !failed }
  }

  /// 优先按下载标题、页面标题查询，最后不指定标题。队列前后使用同一起点，避免补查又从头翻页。
  private func transferRecord(
    receipt: DownloadReceipt, target: EpisodeTrialTarget, cursors: [String?: EpisodeTrialLookup.TransferPages.Prefix],
    operation: Operation
  ) async throws -> TransferCheck {
    var titles: [String?] = []
    for title in [receipt.title, target.title] {
      if let title = trimmedNonEmpty([title]), !titles.contains(title) { titles.append(title) }
    }
    titles.append(nil)
    var result = TransferCheck()
    var next = cursors
    var needsUnfilteredCheck = false
    for title in titles {
      if needsUnfilteredCheck, title != nil { continue }
      let history = await attempt("读取整理记录") {
        try await operation.lookup.transferHistory(
          title: title, target: target, receipt: receipt, resume: cursors[title],
          pageLimit: Self.historyPageLimit, check: operation.check)
      }
      try operation.check()
      guard isCurrentDownload(key: target.episodeKey, receipt: receipt) else { throw CancellationError() }
      switch history {
      case .found(let record):
        // 同一下载可能换标题、换源路径后成功。按标题查到失败时，以不限定标题的最新回执为准。
        if title != nil, record.status != true {
          needsUnfilteredCheck = true
          continue
        }
        observations[target.episodeKey]?.transferCursors = [:]
        return TransferCheck(record: record)
      case .empty:
        if needsUnfilteredCheck { result.failed = true }
      case .more(let cursor):
        result.hasMore = true
        next[title] = cursor
      case .inconsistent, nil:
        next[title] = nil
        result.failed = true
      }
    }
    observations[target.episodeKey]?.transferCursors = result.isComplete ? [:] : next
    return result
  }

  private struct ActiveDownload {
    let receipt: DownloadReceipt
    let downloader: String
    let task: EpisodeTrialLookup.Progress
    let isSingleEpisode: Bool
  }

  /// 可以按整理失败结束试看：整理记录是失败，这一轮下载器和整理队列都查成了（调用方已确认这一集不在队列里），
  /// 同一个包也没有还在下的任务。有一处没查成、或资源包还在下时，这一集可能还会重新整理
  /// （MoviePilot 会在重试次数内重新整理，见 `checkOrganize`），这一轮不下结论。
  private static func organizationFailed(
    _ record: EpisodeTrialHistoryRecord?, downloads: DownloadLookup, queueRead: Bool
  ) -> Bool {
    record?.status == false && downloads.failure == nil && downloads.task == nil && queueRead
  }

  private struct DownloadLookup {
    /// 同 hash 的在途任务，优先取季集文字匹配的单集任务。
    var task: ActiveDownload?
    var failure: Error?
    var matches: Set<String> = []

    var episode: ActiveDownload? { task?.isSingleEpisode == true ? task : nil }
  }

  /// 只查询可能持有回执的下载器（`downloaders` 为 nil 时查每台启用的下载器）。
  /// 单集下载可直接展示；其他同 hash 任务仍须按回执判断。
  private func lookupDownloads(
    in receipts: [DownloadReceipt], target: EpisodeTrialTarget, downloaders known: [String]? = nil,
    operation: Operation
  ) async throws -> DownloadLookup {
    let downloaders: [String]
    if let known {
      downloaders = known
    } else {
      downloaders = try await operation.lookup.enabledClients()
      try operation.check()
    }

    var result = DownloadLookup()
    for name in downloaders {
      let candidates = receipts.filter { $0.mayBeOn(name) }
      guard !candidates.isEmpty else { continue }
      let tasks: [EpisodeTrialLookup.Progress]
      do {
        tasks = try await operation.lookup.downloads(on: name, matching: Set(candidates.map(\.hash)))
      } catch {
        if error is CancellationError { throw error }
        try operation.check()
        result.failure = known?.count == 1 ? error : Failure(
          message: "有下载器暂时无法连接，无法确认这一集是否正在下载", isPermanent: false)
        continue
      }
      try operation.check()
      for receipt in candidates {
        guard let task = tasks.first(where: { $0.hash == receipt.hash }) else { continue }
        let active = ActiveDownload(
          receipt: receipt, downloader: name, task: task,
          isSingleEpisode: isSingleEpisodeDownload(task, target: target))
        if active.isSingleEpisode {
          // 已确认的回执只查对应下载器。全服查重则还需确认同一 hash 是否在多台下载器上出现。
          if known?.count == 1 || receipt.downloader != nil { return DownloadLookup(task: active, matches: [name]) }
          if result.episode == nil { result.task = active }
          if result.episode?.receipt.hash == receipt.hash { result.matches.insert(name) }
        }
        if result.task == nil { result.task = active }
      }
    }
    if result.episode != nil, result.failure != nil {
      // 目标集确实在下，部分下载器没查到结果时不要把后续跟踪缩到一台。
      result.failure = nil
      result.matches = []
    }
    return result
  }

  /// 实时列表的季集文字来自种子名称。单集资源可结合历史确认，季包标题无法证明实际选中了哪些集。
  private func isSingleEpisodeDownload(_ task: EpisodeTrialLookup.Progress, target: EpisodeTrialTarget) -> Bool {
    guard let match = task.season_episode?.wholeMatch(of: /S([0-9]+) ?E([0-9]+)/) else { return false }
    return Int(match.1) == target.season && Int(match.2) == target.episodeNumber
  }

  /// 媒体库里这一集可能刚有或刚没的时候才重读媒体服务器；搜索、下载中这一集进不了媒体库，按缓存查就够了。
  private static func libraryMayChange(_ progress: EpisodeTrialProgress?) -> Bool {
    switch progress {
    case nil, .notStarted, .waitingForOrganization, .organizing, .concluded(.organizationFailed), .waitingForLibrary, .ready:
      true
    default: false
    }
  }
}

extension EpisodeTrialService {
  /// 同一凭据从不支持 owner 的分区返回时，新发起的试看取代同集旧结局。升级迁移保留目标进度。
  static func mergeForMigration(
    source: [String: Data], target: [String: Data], returningFromUnsupported: Bool
  ) throws -> [String: Data] {
    let decoder = JSONDecoder()
    let encoder = JSONEncoder()
    func rows<T: Decodable>(_ type: T.Type, _ key: String, _ partition: [String: Data]) throws -> [T] {
      guard let data = partition[key] else { return [] }
      return try decoder.decode([T].self, from: data)
    }
    let credentials = try rows(EpisodeTrialCredential.self, ".credentials", target)
    let downloads = try rows(Observation.self, ".downloads", target)
    let endings = try rows(EpisodeTrialStoredEnding.self, ".endings", target)
    let oldTrials = try rows(EpisodeTrialCredential.self, ".credentials", source)
    let oldDownloads = try rows(Observation.self, ".downloads", source)
    // 无编号的标记只供下次手动重试，不占用已有明确回执的整季。
    // 已确认的目标订阅和下载仍优先。只移除确实被迁入记录取代的旧标记。
    let confirmed = credentials.filter { $0.subscriptionID != nil }
    let active = Set(confirmed.map(\.target.episodeKey) + downloads.map(\.target.episodeKey))
    let existing = returningFromUnsupported ? active : active.union(endings.map(\.key))
    let confirmedSeasons = Set(confirmed.map(\.target.seasonKey))
    let reservedSeasons = Set(credentials.map(\.target.seasonKey))
    let incoming = oldTrials.filter {
      let occupied = $0.subscriptionID == nil ? reservedSeasons : confirmedSeasons
      return !existing.contains($0.target.episodeKey) && !occupied.contains($0.target.seasonKey)
    }
    let following = oldDownloads.filter { !existing.contains($0.target.episodeKey) }
    let claimedSeasons = Set(incoming.map(\.target.seasonKey))
    let claimedEpisodes = Set(following.map(\.target.episodeKey))
    let keptTrials = credentials.filter {
      $0.subscriptionID != nil ||
        (!claimedSeasons.contains($0.target.seasonKey) && !claimedEpisodes.contains($0.target.episodeKey))
    }
    var result: [String: Data] = [:]
    if !incoming.isEmpty || keptTrials.count != credentials.count {
      result[".credentials"] = try encoder.encode(keptTrials + incoming)
    }
    if !following.isEmpty { result[".downloads"] = try encoder.encode(downloads + following) }
    let resumed = Set(incoming.map(\.target.episodeKey) + following.map(\.target.episodeKey))
    let kept = endings.filter { !resumed.contains($0.key) }
    if source[".endings"] != nil || kept.count != endings.count {
      let occupied = active.union(resumed).union(kept.map(\.key))
      let old = try rows(EpisodeTrialStoredEnding.self, ".endings", source)
      result[".endings"] = try encoder.encode(old.filter { !occupied.contains($0.key) } + kept)
    }
    if source[".reminders"] != nil {
      var merged = try rows(EpisodeTrialSubscribeReminder.self, ".reminders", source)
      for current in try rows(EpisodeTrialSubscribeReminder.self, ".reminders", target) {
        var kept = current
        if let index = merged.firstIndex(where: { $0.seasonKey == current.seasonKey }) {
          let old = merged.remove(at: index)
          kept.episodeKeys.formUnion(old.episodeKeys)
          kept.isDone = kept.isDone || old.isDone
        }
        merged.append(kept)
      }
      result[".reminders"] = try encoder.encode(merged.suffix(Self.reminderLimit))
    }
    if target[".rule"] == nil { result[".rule"] = source[".rule"] }
    return result
  }
}
