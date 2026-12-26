import Combine
import Foundation

/// 订阅页的「历史」：已完成的订阅，电影和电视剧混排，最近完成的在前，试看单独一栏。
@MainActor
final class SubscriptionHistoryViewModel: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  /// 网格显示的卡片，只含当前筛选的。
  @Published private(set) var cards: [SubscriptionCardItem] = []
  @Published private(set) var summary = SubscriptionHistorySummary.empty
  @Published private(set) var group = SubscriptionHistoryGroup.subscription
  @Published private(set) var filter = SubscriptionFilter()
  /// 换筛选、从订阅或日历切过来时换新的，重读时不变。
  @Published private(set) var listIdentity = GridListIdentity.make()
  /// 一次都还没读完。之后再进来是在后台重读，旧的照常显示。
  @Published private(set) var isLoading = true
  @Published private(set) var loadError: String?
  /// 删掉正停着的卡片后，焦点该去的那张；空表示不用管。
  @Published private(set) var focusTarget: String?
  /// 不受筛选影响的全部卡片，状态面板从这里取最新的。
  @Published private var allCards: [SubscriptionCardItem] = []
  /// 历史里出现的订阅者，跟着 `allCards` 变。
  private(set) var subscriberNames: Set<String> = []

  private let apiService: APIService
  private let now: () -> Date
  private var records: [SubscriptionHistoryRecord] = []
  /// 空表示读不到，不能当成「没有任务」。
  private var downloads: [SubscriptionDownloadTask]?
  /// 只有最后一次读到的才算。
  private var loadID = 0
  /// 这次开始读以后删掉的：读到的可能还是删除前的。
  private var removedDuringLoad: [Int: SubscriptionHistoryRecord]?
  private var lastFocusedID: String?
  private var resubscribingRecords: Set<Int> = []
  private var deletingRecords: Set<Int> = []

  init(apiService: APIService, now: @escaping () -> Date = Date.init) {
    self.apiService = apiService
    self.now = now
  }

  var hasRecords: Bool { !allCards.isEmpty }

  func card(id: String) -> SubscriptionCardItem? { allCards.first { $0.id == id } }

  func cardFocused(_ id: String) {
    lastFocusedID = id
    if focusTarget != nil { focusTarget = nil }
  }

  // MARK: - 读取

  /// 每次进来时把历史全部读一遍：筛选栏要写数量，试看也要分出来。
  /// 返回 false 表示这次没读到，过一会儿再读。
  @discardableResult
  func load() async -> Bool {
    // 过了零点「今天」要变成「昨天」。
    rebuildCards()
    loadID += 1
    let id = loadID
    removedDuringLoad = [:]
    defer { if id == loadID { removedDuringLoad = nil } }
    let session = apiService.sessionSnapshot()
    do {
      async let shows = fetch(.tv)
      async let movies = fetch(.movie)
      let all = try await shows + movies
      guard id == loadID, !Task.isCancelled, apiService.isSessionUnchanged(from: session) else { return true }
      records = all
        .filter { removedDuringLoad?[$0.id] != $0 }
        .sorted { ($0.subscribe.date ?? "", $0.id) > ($1.subscribe.date ?? "", $1.id) }
      loadError = nil
      rebuildCards()
    } catch {
      guard !(error is CancellationError), id == loadID, !Task.isCancelled,
        apiService.isSessionUnchanged(from: session)
      else { return true }
      Logger.warning("读取订阅历史失败: \(error)")
      loadError = APIError.readFailureText(error, fallback: "订阅历史加载失败，请重试")
    }
    isLoading = false
    return loadError == nil
  }

  private func fetch(_ type: SubscriptionHistoryType) async throws -> [SubscriptionHistoryRecord] {
    guard apiService.accessPolicy.canViewSubscriptionList(for: type.rawValue) else { return [] }
    return try await apiService.fetchSubscriptionHistory(type: type)
  }

  func updateDownloads(_ value: [SubscriptionDownloadTask]?) {
    guard downloads != value else { return }
    downloads = value
    rebuildCards()
  }

  // MARK: - 筛选

  func select(group newGroup: SubscriptionHistoryGroup) {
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
    // 选的人只有试看记录时直接显示试看，不停在空的「订阅」上。
    if cards.isEmpty, let tile = summary.tiles.first(where: { $0.count > 0 }) { select(group: tile.group) }
  }

  /// 从订阅或日历切过来时调用，原因见 `SubscriptionsView.select(mode:)`。
  func renewListIdentity() { listIdentity = listIdentity.advanced() }

  private func rebuildCards() {
    let today = SubscriptionCalendarClock.key(for: now())
    let newCards = records.map { SubscriptionCardItem(history: $0, downloads: downloads, today: today) }
    if allCards != newCards {
      subscriberNames = Set(newCards.compactMap { SubscriberBadges.name(of: $0.subscribe) })
      allCards = newCards
    }
    publishCards()
  }

  private func publishCards() {
    let newSummary = SubscriptionHistorySummary(history: allCards, filter: filter)
    if filter != newSummary.filter {
      filter = newSummary.filter
      listIdentity = .make()
    }
    // 试看都删完了，格子会收起，回到订阅。
    if !newSummary.tiles.contains(where: { $0.group == group }) {
      group = .subscription
      listIdentity = .make()
    }
    if summary != newSummary { summary = newSummary }
    let visible = allCards.filter { filter.matches($0.subscribe) && $0.historyGroup == group }
    if cards != visible { cards = visible }
  }

  // MARK: - 操作

  /// 历史编号可以复用。确认框和面板只对打开时那份归档有效。
  func currentCard(for record: SubscriptionHistoryRecord) -> SubscriptionCardItem? {
    guard let card = allCards.first(where: { $0.history?.id == record.id }), card.history == record else { return nil }
    return card
  }

  /// 按记录里的设置重新订阅，历史记录还在。同一条正在提交时返回 false。
  func resubscribe(_ record: SubscriptionHistoryRecord) async throws -> Bool {
    guard resubscribingRecords.insert(record.id).inserted else { return false }
    defer { resubscribingRecords.remove(record.id) }
    let session = apiService.sessionSnapshot()
    _ = try await apiService.resubscribe(record)
    try apiService.validateSessionSnapshot(session)
    NotificationCenter.default.post(name: .subscriptionDidUpdate, object: nil)
    NotificationCenter.default.post(name: .subscriptionSaveDidComplete, object: apiService)
    return true
  }

  /// 只删记录，不影响下载任务和已下载的文件。同一条正在删时什么都不做。
  func delete(_ record: SubscriptionHistoryRecord) async throws -> (success: Bool, message: String?) {
    guard deletingRecords.insert(record.id).inserted else { return (true, nil) }
    defer { deletingRecords.remove(record.id) }
    let session = apiService.sessionSnapshot()
    do {
      let result = try await apiService.withVerifiedMutation {
        guard let type = SubscriptionHistoryType(rawValue: record.subscribe.type),
          apiService.accessPolicy.canViewSubscriptionList(for: type.rawValue),
          currentCard(for: record) != nil
        else { throw APIError.requestRejected("这条历史记录已变化，未执行删除。") }
        let latest: SubscriptionHistoryRecord?
        do {
          latest = try await apiService.fetchSubscriptionHistory(type: type, matchingID: record.id).first
        } catch {
          try apiService.validateSessionSnapshot(session)
          if error is CancellationError { throw error }
          throw APIError.requestRejected(APIError.readFailureText(
            error, fallback: "无法核对历史记录，未执行删除。", prefix: "未执行删除。"))
        }
        try apiService.validateSessionSnapshot(session)
        guard latest == record, currentCard(for: record) != nil else {
          Task { await load() }
          throw APIError.requestRejected("这条历史记录已删除或已变化，未执行删除。")
        }
        return try await apiService.deleteSubscriptionHistory(id: record.id)
      }
      try apiService.validateSessionSnapshot(session)
      if result.success { remove(record) }
      return result
    } catch {
      // 不知道删没删掉，或者在别处已经删了，重新读一遍。
      let isGone = (error as? APIError)?.isNotFound == true
      if isGone || APIError.WriteFailure(error) == .unknown, !(error is CancellationError),
        apiService.isSessionUnchanged(from: session) { Task { await load() } }
      throw error
    }
  }

  private func remove(_ record: SubscriptionHistoryRecord) {
    if let index = cards.firstIndex(where: { $0.history == record }), lastFocusedID == cards[index].id {
      // 焦点落在补上来的那张；删的是最后一张就往前一张。
      focusTarget = (index + 1 < cards.count ? cards[index + 1] : index > 0 ? cards[index - 1] : nil)?.id
    }
    removedDuringLoad?[record.id] = record
    records.removeAll { $0 == record }
    rebuildCards()
  }
}
