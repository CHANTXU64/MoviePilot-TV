import Combine
import Foundation

/// 订阅页顶部的分段。原始值会存进账号偏好，不能改。
nonisolated enum SubscriptionsPageMode: String, Sendable {
  case list, calendar, history
}

/// 「订阅」页：读订阅列表，配上下载进度和更新日期算出每条订阅现在怎么样，以及订阅卡片和状态面板里的操作。
@MainActor
class SubscriptionsViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 电影订阅列表
  @Published var movieSubscriptions: [Subscribe] = []
  /// 电视剧订阅列表
  @Published var tvSubscriptions: [Subscribe] = []

  /// 网格显示的卡片：电影和电视剧混排，新订阅的在前，只含当前筛选的。
  @Published private(set) var cards: [SubscriptionCardItem] = []
  @Published private(set) var summary = SubscriptionListSummary.empty
  /// 上次停在哪个分段，每个账号各记各的。版本太旧没有「日历」时页面显示「订阅」，这里不改。
  @Published private(set) var pageMode: SubscriptionsPageMode
  /// 只看摘要里的哪一格；空表示全部。
  @Published private(set) var group: SubscriptionStatus.Group?
  @Published private(set) var filter = SubscriptionFilter()
  /// 换筛选、从历史切回来时换新的，刷新时不变。
  @Published private(set) var listIdentity = GridListIdentity.make()
  /// 不受筛选影响的全部卡片，状态面板从这里取最新的。
  @Published private var allCards: [SubscriptionCardItem] = []
  /// 列表里出现的订阅者，跟着 `allCards` 变。
  private(set) var subscriberNames: Set<String> = []
  @Published private(set) var calendar = SubscriptionCalendarContent.loading
  /// 空表示没有权限读或还没读到，不能当成「没有任务」。
  @Published private(set) var downloads: [SubscriptionDownloadTask]?
  private var airings: SubscriptionAirings
  private var checkedEpisodes: [SubscriptionEpisodeFilesTarget: Set<Int>] = [:]
  private var trialHolds: Set<EpisodeTrialHold> = []
  /// 订阅加载失败标记（成功空视为有效结果；失败保留旧数组并置位）
  @Published private(set) var subscriptionsLoadError: String?
  var subscriptionsLoadFailed: Bool { subscriptionsLoadError != nil }
  /// 这个页面的首轮加载还没跑完。只在页面第一次加载时为 true：再次进入页面时在后台刷新，
  /// 保留已显示的内容（包括空态和失败提示），不再整页转圈。
  @Published private(set) var isLoading = true

  /// 整页转圈：首轮加载还没跑完，而且还没有可以显示的订阅。
  var showsLoadingPlaceholder: Bool {
    isLoading && movieSubscriptions.isEmpty && tvSubscriptions.isEmpty
  }

  var canViewDetails: Bool { apiService.accessPolicy.canViewDetails }

  let apiService: APIService
  private(set) var subscriptionOrigin: SubscriptionWriteTarget.Origin
  private var cancellables = Set<AnyCancellable>()
  private let now: () -> Date

  init(apiService: APIService, now: @escaping () -> Date = Date.init) {
    self.apiService = apiService
    self.now = now
    pageMode = apiService.accountData.string(for: .subscriptionsPageMode)
      .flatMap(SubscriptionsPageMode.init(rawValue:)) ?? .list
    subscriptionOrigin = apiService.subscriptionOrigin
    airings = Self.supportsCalendar(apiService) ? .loading : .unavailable

    apiService.backendVersionChanges
      .compactMap { [weak apiService] _ in apiService?.accessPolicy.downloads }
      .prepend(apiService.accessPolicy.downloads)
      .removeDuplicates()
      .dropFirst()
      .sink { [weak self] _ in self?.setDownloads(nil) }
      .store(in: &cancellables)

    // 在其他页面订阅、编辑或取消订阅后立即刷新
    NotificationCenter.default.publisher(for: .subscriptionDidUpdate)
      .receive(on: DispatchQueue.main)
      .sink { [weak self] _ in
        Task { [weak self] in
          await self?.refreshSubscriptions(forceRefresh: true)
        }
      }
      .store(in: &cancellables)
  }

  /// 页面每次成为当前 Tab 时调用（见 `SubscriptionsView` 的 `.task(id: isSelected)`）。
  /// 每次进入都刷新，不设「已加载过」门闩。`isLoading` 只从 true 变成 false：首轮被切走打断时留给下一次进入的
  /// 那一轮关；之后再进入是后台刷新，不回到整页转圈。
  func loadData() async {
    await refreshSubscriptions(forceRefresh: true)

    guard !Task.isCancelled else { return }
    isLoading = false
  }

  // MARK: - 卡片状态

  /// 旧版 MoviePilot 没有更新日期，不显示「日历」。
  var supportsCalendar: Bool { Self.supportsCalendar(apiService) }

  private static func supportsCalendar(_ apiService: APIService) -> Bool {
    BackendVersionGate.isAvailableForReading(
      since: APIService.subscriptionCalendarMinimumVersion, version: apiService.backendVersion)
  }

  /// 日历里的电影日期是否为数字发行日（v3.3.6 起）；更低版本为院线首映日，不据此判没有合适资源。
  private var movieCalendarDateIsDigitalRelease: Bool {
    BackendVersionGate.isAvailableForReading(
      since: APIService.subscriptionMovieDigitalDateMinimumVersion, version: apiService.backendVersion)
  }

  /// 更新日期要重读的时机：订阅有增减、换了季或剧集组，或者过了一天。空表示不用读。
  var calendarKey: SubscriptionCalendarQuery? {
    let subscriptions = movieSubscriptions + tvSubscriptions
    guard !subscriptions.isEmpty, Self.supportsCalendar(apiService) else { return nil }
    let today = SubscriptionCalendarClock.key(for: now())
    guard let start = Self.monday(daysFromToday: -Self.calendarDaysBefore, today: today),
      let end = Self.monday(daysFromToday: Self.calendarDaysAfter + 7, today: today)
    else { return nil }
    let targets = Dictionary(subscriptions.compactMap(\.calendarTarget).map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
    return SubscriptionCalendarQuery(
      today: today, start: start, end: end, targets: targets, movieDateIsDigitalRelease: movieCalendarDateIsDigitalRelease)
  }

  /// 往前看一个月、往后看三个月：只订了电影时，上映日往往在一个月以后。
  /// 日历按整周显示，两头都补满那一周，不能把没查过的日子显示成没有更新。
  private static let calendarDaysBefore = 30
  private static let calendarDaysAfter = 90

  private static func monday(daysFromToday days: Int, today: String) -> String? {
    SubscriptionCalendarClock.key(byAdding: days, to: today).flatMap(SubscriptionCalendarClock.monday(of:))
  }

  /// 读各订阅的更新日期。第一次可能要等一两分钟，和列表分开读；没读到时卡片照常显示。
  /// 返回 false 表示这次没读到、显示的还是上一次的，过一会儿要再读。
  @discardableResult
  func loadCalendar() async -> Bool {
    guard let key = calendarKey else {
      if !Self.supportsCalendar(apiService) { setAirings(.unavailable) }
      return true
    }
    let session = apiService.sessionSnapshot()
    let hasUsableDates: Bool
    if case .loaded(let all) = airings {
      hasUsableDates = key.targets.values.contains { all[$0] != nil }
    } else {
      hasUsableDates = false
    }
    if !hasUsableDates { setAirings(.loading) }
    do {
      let events = try await apiService.fetchSubscriptionCalendar(key)
      guard !Task.isCancelled, apiService.isSessionUnchanged(from: session), calendarKey == key else { return true }
      setAirings(SubscriptionAirings(events: events, for: key.targets))
    } catch {
      guard !(error is CancellationError), !Task.isCancelled,
        apiService.isSessionUnchanged(from: session), calendarKey == key
      else {
        return true
      }
      Logger.warning("读取订阅的更新日期失败: \(error)")
      // 已有的日期还能用，只有从没读到过才算失败，由「重试」再读。
      if case .loaded = airings { return false }
      setAirings(.failed)
    }
    return true
  }

  private func setAirings(_ value: SubscriptionAirings) {
    guard airings != value else { return }
    airings = value
    rebuildCards()
  }

  /// 只查日历里有更新、且订阅进度多于集号明细的剧。核对结果不改变任务的键。
  var calendarFileTargets: [SubscriptionEpisodeFilesTarget] {
    guard pageMode == .calendar, case .loaded(let dates) = airings else { return [] }
    return allCards.compactMap { card in
      guard card.trial == nil, let target = SubscriptionEpisodeFilesTarget(card.subscribe),
        dates[target.subscription]?.contains(where: { $0.episodes.contains(where: target.progress.covers) }) == true
      else { return nil }
      return target
    }
  }

  /// 文件详情会扫描媒体库，和 Web 一样最多同时补查两部，每部读完即可显示。
  func loadCalendarFiles(_ targets: [SubscriptionEpisodeFilesTarget]) async {
    guard !targets.isEmpty else { return }
    await withTaskGroup(of: Void.self) { group in
      for (index, target) in targets.enumerated() {
        if index >= SessionScope.subscriptionFileLimit { await group.next() }
        guard !Task.isCancelled, pageMode == .calendar else { return }
        group.addTask { [weak self] in _ = await self?.loadEpisodeFiles(target) }
      }
    }
  }

  /// 面板单独核对时也同步卡片、缺集说明和日历。
  func loadEpisodeFiles(_ target: SubscriptionEpisodeFilesTarget) async -> Set<Int>? {
    let session = apiService.sessionSnapshot()
    guard let files = try? await apiService.fetchSubscriptionObtainedEpisodes(target),
      !Task.isCancelled, apiService.isSessionUnchanged(from: session) else { return nil }
    if let latest = tvSubscriptions.first(where: { $0.id == target.subscription.id }),
      SubscriptionEpisodeFilesTarget(latest) == target, checkedEpisodes[target] != files {
      checkedEpisodes[target] = files
      rebuildCards()
    }
    return files
  }

  /// 读下载进度。没有权限时不请求；读失败时留着上一次的，等下一轮再读：清掉会让「下载中」变成别的状态，
  /// 正在看的那一格还会因此收起。
  func refreshDownloads() async {
    let scope = apiService.accessPolicy.downloads
    guard scope != .unavailable else {
      setDownloads(nil)
      return
    }
    let session = apiService.sessionSnapshot()
    do {
      let tasks = try await apiService.fetchSubscriptionDownloads()
      try apiService.validateSessionSnapshot(session)
      let policy = apiService.accessPolicy
      guard policy.downloads == scope else { return }
      let visible = tasks.filter { policy.canViewDownload(userid: $0.userid, username: $0.username) }
      let matched = apiService.supportsSharedMediaMapping && !visible.isEmpty
        ? await apiService.mediaMappingStore.matchingSubscriptionDownloads(visible, serverKey: apiService.baseURL)
        : visible
      guard !Task.isCancelled, apiService.isSessionUnchanged(from: session),
        apiService.accessPolicy.downloads == scope else { return }
      setDownloads(matched)
    } catch {
      guard !(error is CancellationError), !Task.isCancelled else { return }
      Logger.debug("读取订阅的下载进度失败: \(error)")
    }
  }

  /// 本机试看的认领、取消和了结，由页面转过来。
  func updateTrialHolds(_ holds: Set<EpisodeTrialHold>) {
    guard trialHolds != holds else { return }
    trialHolds = holds
    rebuildCards()
  }

  private func setDownloads(_ value: [SubscriptionDownloadTask]?) {
    guard downloads != value else { return }
    downloads = value
    rebuildCards()
  }

  func select(pageMode mode: SubscriptionsPageMode) {
    guard pageMode != mode else { return }
    pageMode = mode
    apiService.accountData.setString(mode.rawValue, for: .subscriptionsPageMode, policy: .userIntent)
  }

  func select(group newGroup: SubscriptionStatus.Group?) {
    guard group != newGroup else { return }
    group = newGroup
    listIdentity = .make()
    publishCards()
  }

  func select(filter newFilter: SubscriptionFilter) {
    guard filter != newFilter else { return }
    filter = newFilter
    listIdentity = .make()
    publishCards()
  }

  /// 从历史切回来时调用，原因见 `SubscriptionsView.select(mode:)`。
  func renewListIdentity() { listIdentity = listIdentity.advanced() }

  /// 状态面板打开期间跟着刷新；订阅完成或被取消后返回空。
  func card(id: String) -> SubscriptionCardItem? { allCards.first { $0.id == id } }

  /// 播出过却没下载到的集。只看更新日期，和现在是暂停还是搜索中无关。
  func missingEpisodes(of subscribe: Subscribe) -> SubscriptionMissingEpisodes? {
    SubscriptionMissingEpisodes(
      of: subscribe, airings: airings, now: now(),
      obtained: SubscriptionEpisodeFilesTarget(subscribe).flatMap { checkedEpisodes[$0] })
  }

  /// 用手上的订阅、下载和更新日期重算每张卡。
  private func rebuildCards() {
    let date = now()
    let movieDateIsDigitalRelease = self.movieCalendarDateIsDigitalRelease
    let newCards = (movieSubscriptions + tvSubscriptions)
      .sorted { ($0.id ?? 0) > ($1.id ?? 0) }
      .map { subscribe in
        let trial = EpisodeTrialHold.state(of: subscribe, in: trialHolds)
        let obtained = SubscriptionEpisodeFilesTarget(subscribe).flatMap { checkedEpisodes[$0] }
        return SubscriptionCardItem(
          subscribe: subscribe,
          status: trial != nil
            ? .resolve(trial: subscribe, downloads: downloads, now: date)
            : .resolve(
              subscribe, downloads: downloads, airings: airings, now: date,
              movieDateIsDigitalRelease: movieDateIsDigitalRelease, obtained: obtained),
          trial: trial, obtainedEpisodes: obtained)
      }
    if allCards != newCards {
      subscriberNames = Set(newCards.compactMap { SubscriberBadges.name(of: $0.subscribe) })
      allCards = newCards
    }
    let newCalendar: SubscriptionCalendarContent = switch airings {
    case .unavailable, .loading: .loading
    case .failed: .failed
    case .loaded(let all):
      .loaded(
        SubscriptionCalendarSchedule(
          cards: newCards, airings: all, today: SubscriptionCalendarClock.key(for: date),
          movieDateIsDigitalRelease: movieDateIsDigitalRelease))
    }
    if calendar != newCalendar { calendar = newCalendar }
    publishCards()
  }

  private func publishCards() {
    let newSummary = SubscriptionListSummary(cards: allCards, filter: filter)
    if filter != newSummary.filter {
      filter = newSummary.filter
      listIdentity = .make()
    }
    // 正在看的这一格空了，格子会收起，回到全部。
    if let group, !newSummary.tiles.contains(where: { $0.group == group }) {
      self.group = nil
      listIdentity = .make()
    }
    if summary != newSummary { summary = newSummary }
    let visible = allCards.filter { filter.matches($0.subscribe) && (group == nil || $0.group == group) }
    if cards != visible { cards = visible }
  }

  // MARK: - 订阅列表

  /// 加载所有订阅并按电影/电视剧分类，且按 ID 倒序排列，也就是最新的在最前面
  @discardableResult
  func refreshSubscriptions(forceRefresh: Bool = false) async -> Bool {
    guard apiService.accessPolicy.canViewSubscriptions else {
      checkedEpisodes.removeAll()
      if !movieSubscriptions.isEmpty { movieSubscriptions = [] }
      if !tvSubscriptions.isEmpty { tvSubscriptions = [] }
      rebuildCards()
      subscriptionsLoadError = nil
      return true
    }
    // 请求前记下会话：等待期间换了账号或登出，旧账号的结果与订阅名都不能落到新账号上。
    let session = apiService.sessionSnapshot()
    do {
      let origin = apiService.subscriptionOrigin
      let subs = try await apiService.fetchSubscriptions(forceRefresh: forceRefresh)
      guard apiService.isSessionUnchanged(from: session) else { return false }
      if forceRefresh { subscriptionOrigin = origin }
      let access = apiService.accessPolicy
      let newMovies = subs.filter { access.canViewMovieSubscriptions && $0.type == "电影" }
        .sorted { ($0.id ?? 0) > ($1.id ?? 0) }
      if self.movieSubscriptions != newMovies {
        self.movieSubscriptions = newMovies
      }

      let newTVs = subs.filter { access.canViewTVSubscriptions && $0.type == "电视剧" }
        .sorted { ($0.id ?? 0) > ($1.id ?? 0) }
      // 订阅名也进搜索补全，但只记这个账号真正看得到的类型：无权查看的订阅名不能进补全库。
      apiService.accountData.collectSearchNames((newMovies + newTVs).map(\.name), tier: .personal)
      if self.tvSubscriptions != newTVs {
        let targets = Set(newTVs.compactMap(SubscriptionEpisodeFilesTarget.init))
        checkedEpisodes = checkedEpisodes.filter { targets.contains($0.key) }
        self.tvSubscriptions = newTVs
      }
      // 列表没变也重算：过了零点「明天更新」要变成「今天更新」。
      rebuildCards()
      subscriptionsLoadError = nil
      return true
    } catch is CancellationError {
      Logger.debug("加载订阅被取消")
      return false
    } catch {
      Logger.error("加载订阅失败: \(error)")
      subscriptionsLoadError = APIError.readFailureText(error, fallback: "订阅加载失败，请重试")
      return false
    }
  }

  // MARK: - 订阅操作

  /// 补核期间列表可能已刷新，确认框里的编号必须仍指向同一条订阅。
  private func withSubscription<Result>(
    _ subscribe: Subscribe, requiring requirement: MutationRequirement = .fixed, perform: (Int) async throws -> Result
  ) async throws -> Result? {
    guard apiService.accessPolicy.canSubscribe,
      let target = SubscriptionWriteTarget(subscribe, origin: subscriptionOrigin) else { return nil }
    return try await apiService.withVerifiedSubscription(target, requiring: requirement, isCurrent: {
      guard let latest = (movieSubscriptions + tvSubscriptions).first(where: { $0.id == target.id })
      else { return false }
      return try target.matches(latest) && episodeTrials.checkedTrialState(of: latest) == nil
        && episodeTrials.checkedTrialState(of: subscribe) == nil
    }, perform: perform)
  }

  private typealias ActionResult = (success: Bool, message: String?)

  private func updateSubscription(
    _ subscribe: Subscribe, requiring requirement: MutationRequirement = .fixed, perform: (Int) async throws -> ActionResult
  ) async throws -> ActionResult {
    let snapshot = apiService.sessionSnapshot()
    guard let result = try await withSubscription(subscribe, requiring: requirement, perform: perform) else { return (false, nil) }
    try apiService.validateSessionSnapshot(snapshot)
    if result.success {
      await refreshSubscriptions(forceRefresh: true)
      try apiService.validateSessionSnapshot(snapshot)
      NotificationCenter.default.post(name: .subscriptionDidUpdate, object: nil)
    }
    return result
  }

  /// 与 Web 一致，停止状态 `S` 恢复为 `R`，其他状态都转为 `S`。
  /// 按用户看到的状态确定动作，补核期间即使列表刷新也不能把“暂停”反转成“恢复”。
  func toggleSubscribeStatus(subscribe: Subscribe) async throws -> (
    success: Bool, message: String?
  ) {
    let newState = subscribe.state == "S" ? "R" : "S"
    return try await updateSubscription(subscribe) { id in
      try await apiService.updateSubscriptionStatus(id: id, state: newState)
    }
  }

  /// 重置订阅历史
  func resetSubscribe(subscribe: Subscribe) async throws -> (
    success: Bool, message: String?
  ) {
    try await updateSubscription(subscribe, requiring: .subscription, perform: apiService.resetSubscription)
  }

  /// 立即触发订阅搜索
  func searchSubscribe(subscribe: Subscribe) async throws -> Bool {
    let result = try await updateSubscription(subscribe, requiring: .subscription) { id in
      (try await apiService.searchSubscription(id: id), nil)
    }
    return result.success
  }

  /// 本机发起的试看。订阅卡片据此标「试看」；别的设备留下的试看订阅按普通订阅显示。
  var episodeTrials: EpisodeTrialService { apiService.sessionScope.episodeTrial }

  /// 当前账号能否取消试看订阅（管理员）。
  var canCancelEpisodeTrial: Bool { episodeTrials.canCancelTrial }

  /// 取消试看：请求停止搜索，搜索结束后删掉这条试看订阅；删掉了就刷新订阅列表。
  func cancelEpisodeTrial(subscribe: Subscribe) async -> EpisodeTrialCancelOutcome {
    guard let id = subscribe.id else { return .failed }
    let sessionSnapshot = apiService.sessionSnapshot()
    let outcome = await episodeTrials.cancelTrial(subscriptionID: id)
    guard outcome == .done, apiService.isSessionUnchanged(from: sessionSnapshot) else { return outcome }
    await refreshSubscriptions(forceRefresh: true)
    return outcome
  }

  /// 删除订阅
  func deleteSubscribe(subscribe: Subscribe) async throws -> Bool {
    let sessionSnapshot = apiService.sessionSnapshot()
    guard let id = subscribe.id,
      let success = try await withSubscription(subscribe, perform: apiService.deleteSubscription)
    else { return false }
    guard apiService.isSessionUnchanged(from: sessionSnapshot) else { throw CancellationError() }

    let didRefresh = await refreshSubscriptions(forceRefresh: true)
    guard apiService.isSessionUnchanged(from: sessionSnapshot) else { throw CancellationError() }

    let stillExists = movieSubscriptions.contains { $0.id == id }
      || tvSubscriptions.contains { $0.id == id }
    guard success || (didRefresh && !stillExists) else { return false }

    // 通知其他页面（如详情页 preloadTask）订阅已变更
    NotificationCenter.default.post(name: .subscriptionDidUpdate, object: nil)
    return true
  }
}
