import Combine
import SwiftUI

@MainActor
class SubscriptionHandler: ObservableObject {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  @Published var sheetSubscribe: Subscribe?
  @Published var sheetIsNewSubscription = false
  @Published var tvSubscribeRequest: SubscribeSeasonRequest?
  /// 打开另一个分享时清掉上一个分享的复用失败提示，免得新面板一打开就显示别人的错误。
  @Published var forkSheetRequest: SubscribeShare? {
    didSet {
      if forkSheetRequest?.id != oldValue?.id { forkErrorMessage = nil }
    }
  }
  @Published private(set) var isUnsubscribing = false

  @Published var notificationMessage = ""
  @Published var notificationType: NotificationType = .info
  @Published var notificationSerial = 0
  @Published private(set) var forkErrorMessage: String?
  @Published private(set) var unsubscribeConfirmationMessage: String?

  private let apiService: APIService
  private var cancellables = Set<AnyCancellable>()

  var forkCapability: BackendCapability {
    BackendCapabilities.capability(
      for: .forkSubscription,
      backendVersion: apiService.settings?.BACKEND_VERSION)
  }
  private let injectedMediaPreloader: MediaPreloader?
  /// 调用时解析当前会话的预载器，避免持有已拆除作用域里的旧实例。
  private var mediaPreloader: MediaPreloader {
    injectedMediaPreloader ?? apiService.mediaPreloader
  }
  private var isCheckingSubscription = false
  /// 最近一次 Fork 的成功收据：POST 已创建订阅、但编辑器（GET）尚未完成。GET 成功后才清除。
  private var pendingForkReceipt: PendingForkReceipt?
  /// 最近一次 fork(share:) 调用的 operation 代际，用于丢弃旧操作的迟到错误与呈现。
  private var activeForkOperation: UUID?
  private enum UnsubscribeTarget {
    case media(String)
    case subscription(Int)
  }

  private var pendingUnsubscribe: (
    item: MediaInfo, target: UnsubscribeTarget, snapshot: APIServiceSessionSnapshot
  )?

  init(
    apiService: APIService = .shared,
    mediaPreloader: MediaPreloader? = nil
  ) {
    self.apiService = apiService
    self.injectedMediaPreloader = mediaPreloader
    apiService.sessionScope.$confirmedMenuSubscriptions
      .dropFirst()
      .sink { [weak self] _ in self?.objectWillChange.send() }
      .store(in: &cancellables)
    apiService.$settings.sink { [weak self] _ in
      self?.objectWillChange.send()
    }.store(in: &cancellables)
  }

  func isSubscribedForMenu(_ item: MediaInfo) -> Bool {
    if let status = mediaPreloader.peekTask(for: item)?.isSubscribed { return status }
    guard let key = SessionScope.MenuSubscription(item) else { return false }
    return apiService.sessionScope.confirmedMenuSubscriptions.contains(key)
  }

  private func recordMenuSubscription(_ subscribed: Bool, for item: MediaInfo) {
    guard let key = SessionScope.MenuSubscription(item) else { return }
    let scope = apiService.sessionScope
    guard scope.confirmedMenuSubscriptions.contains(key) != subscribed else { return }
    if subscribed {
      scope.confirmedMenuSubscriptions.insert(key)
    } else {
      scope.confirmedMenuSubscriptions.remove(key)
    }
  }

  /// `movieMappingSource` 仅在快捷菜单把豆瓣/Bangumi/AniList 电影映射到 TMDB 目标时传入：
  /// 取消订阅时必须用这一对来源冻结精确电影记录，不能发媒体级 DELETE。
  func handleSubscribe(
    _ item: MediaInfo,
    expectedSubscribed: Bool,
    movieMappingSource: MediaInfo? = nil
  ) {
    guard apiService.accessPolicy.canSubscribe else { return }
    guard !item.isCollection, item.type != "音乐" else { return }

    if item.canDirectlySubscribe {
      guard !isCheckingSubscription, !isUnsubscribing else { return }
      isCheckingSubscription = true
      let snapshot = apiService.sessionSnapshot()
      Task {
        defer { isCheckingSubscription = false }
        do {
          try apiService.validateSessionSnapshot(snapshot)
          let status = try await subscriptionRecord(for: item, snapshot: snapshot)
          let latestSubscribed = status.exists
          guard apiService.isSessionUnchanged(from: snapshot) else { return }
          recordMenuSubscription(latestSubscribed, for: item)

          // 菜单显示意图与最新状态不一致时只刷新，不把“订阅”反转成取消操作。
          guard latestSubscribed == expectedSubscribed else {
            mediaPreloader.peekTask(for: item)?.isSubscribed = latestSubscribed
            showNotification(message: "订阅状态已变化，请重新操作。", type: .info)
            return
          }

          if latestSubscribed {
            guard
              let target = try await deletionTargetLookup(
                for: item,
                movieMappingSource: movieMappingSource,
                expectedSubscriptionID: status.subscriptionID
              )
            else {
              guard apiService.isSessionUnchanged(from: snapshot) else { return }
              // 元数据状态查询能跨来源确认“已订阅”，但 DELETE 仍要求精确来源身份。
              // 严格定位失败只代表无法安全删除，不能据此把已订阅状态改成 false。
              mediaPreloader.peekTask(for: item)?.isSubscribed = true
              let canFindInList = apiService.normalizeMediaType(item.type ?? "") == "movie"
                && apiService.accessPolicy.canViewMovieSubscriptions
              showUnsubscribeFailure(
                for: item, message: canFindInList
                  ? "无法确认是哪条订阅，请到订阅列表里取消。"
                  : "无法确认是哪条订阅，请联系管理员核对。"
              )
              return
            }
            guard apiService.isSessionUnchanged(from: snapshot) else { return }
            pendingUnsubscribe = (item, target, snapshot)
            unsubscribeConfirmationMessage = SubscriptionCancelConfirmation.headerMessage(
              for: item
            )
          } else {
            guard apiService.isSessionUnchanged(from: snapshot) else { return }
            // For directly subscribable non-TV media, show edit sheet
            self.sheetIsNewSubscription = true
            self.sheetSubscribe = mediaInfoToSubscribeRequest(item)
          }
        } catch is CancellationError {
          return
        } catch {
          Logger.error("Failed to check subscription before opening editor: \(error)")
          self.showNotification(message: "暂时无法确认订阅状态，请稍后重试。", type: .error)
        }
      }
    } else {
      // 多季电视剧：导航到 SubscribeSeasonView
      self.tvSubscribeRequest = SubscribeSeasonRequest(
        mediaInfo: item,
        initialSeason: nil,
        initialEpisodeGroup: nil
      )
    }
  }

  @discardableResult
  func updatePreloadedSubscription(afterSaving saved: Subscribe, requested: Subscribe? = nil) -> Bool {
    recordMenuSubscription(true, for: saved.navigationMediaInfo())
    // 后端可能将本次新增的豆瓣等电影转换为 TMDB。原卡片也要更新，删除仍须重新核对记录。
    if let requested, requested.id == nil, requested.type == "电影", saved.type == requested.type,
      requested.season == saved.season, requested.identity != saved.identity {
      recordMenuSubscription(true, for: requested.navigationMediaInfo())
    }
    guard let mediaId = saved.apiMediaId,
      let task = mediaPreloader.findTask(byMediaId: mediaId)
    else { return false }
    task.isSubscribed = true
    return true
  }

  func confirmUnsubscribe() {
    guard let pendingUnsubscribe else { return }
    dismissUnsubscribeConfirmation()
    Task {
      await unsubscribe(
        pendingUnsubscribe.item,
        target: pendingUnsubscribe.target,
        snapshot: pendingUnsubscribe.snapshot
      )
    }
  }

  func dismissUnsubscribeConfirmation() {
    pendingUnsubscribe = nil
    unsubscribeConfirmationMessage = nil
  }

  func cancelPresentation() {
    dismissUnsubscribeConfirmation()
    sheetSubscribe = nil
    tvSubscribeRequest = nil
    forkSheetRequest = nil
    activeForkOperation = nil
    pendingForkReceipt = nil
    forkErrorMessage = nil
  }

  private func unsubscribe(
    _ item: MediaInfo,
    target: UnsubscribeTarget,
    snapshot: APIServiceSessionSnapshot
  ) async {
    guard !isUnsubscribing else { return }
    isUnsubscribing = true
    defer { isUnsubscribing = false }

    do {
      guard apiService.accessPolicy.canSubscribe else { return }
      try apiService.validateSessionSnapshot(snapshot)
      let result: (success: Bool, message: String?)
      let mediaId: String?
      switch target {
      case .media(let id):
        result = try await apiService.deleteSubscriptionResult(mediaId: id, season: item.season)
        mediaId = id
      case .subscription(let id):
        result = (try await apiService.deleteSubscription(id: id), nil)
        mediaId = nil
      }
      try apiService.validateSessionSnapshot(snapshot)
      guard result.success else {
        showUnsubscribeFailure(for: item, message: result.message)
        return
      }
      recordMenuSubscription(false, for: item)
      (mediaPreloader.peekTask(for: item) ?? mediaId.flatMap(mediaPreloader.findTask(byMediaId:)))?
        .isSubscribed = false
      NotificationCenter.default.post(name: .subscriptionDidUpdate, object: nil)
    } catch is CancellationError {
      return
    } catch {
      Logger.error("Failed to remove subscription: \(error)")
      showUnsubscribeFailure(for: item, message: error.localizedDescription)
    }
  }

  func fork(share: SubscribeShare) async -> Int? {
    guard apiService.accessPolicy.canViewShares else { return nil }
    guard let profileKey = apiService.profileKey else { return nil }

    // POST 已成功但编辑器尚未完成（GET 失败或未执行）时，同一分享再次点击只重试 GET，
    // 不重复创建订阅；仅当收据与当前会话、当前分享匹配时复用。
    if let receipt = pendingForkReceipt,
      receipt.profileKey == profileKey,
      receipt.shareID == share.id
    {
      return receipt.subscriptionId
    }

    if let reason = forkCapability.unavailableReason {
      forkErrorMessage = reason
      return nil
    }

    let operationID = UUID()
    activeForkOperation = operationID
    forkErrorMessage = nil
    let snapshot = apiService.sessionSnapshot()
    defer {
      if activeForkOperation == operationID {
        activeForkOperation = nil
      }
    }

    do {
      let subscriptionId = try await apiService.forkSubscription(share: share)
      guard apiService.isSessionUnchanged(from: snapshot),
        apiService.profileKey == profileKey,
        activeForkOperation == operationID
      else { return nil }
      pendingForkReceipt = PendingForkReceipt(
        operationID: operationID,
        subscriptionId: subscriptionId,
        profileKey: profileKey,
        shareID: share.id
      )
      NotificationCenter.default.post(name: .subscriptionDidUpdate, object: nil)
      return subscriptionId
    } catch is CancellationError {
      return nil
    } catch {
      guard activeForkOperation == operationID else { return nil }
      Logger.error("Failed to fork subscription: \(error)")
      let title = share.displayTitle ?? "该订阅"
      forkErrorMessage = APIError.failureText(
        error, fallback: "暂时无法复用订阅《\(title)》，请稍后重试。", prefix: "复用订阅《\(title)》时")
      return nil
    }
  }

  func fetchSubscriptionAndShowEditor(subId: Int) async {
    guard apiService.accessPolicy.canSubscribe else { return }

    do {
      // 本请求是否属于一次已产生收据的 Fork 操作；无收据的调用保持既有直接打开语义。
      let receiptForThisRequest = pendingForkReceipt.flatMap {
        $0.subscriptionId == subId ? $0 : nil
      }
      if let receiptForThisRequest {
        guard receiptForThisRequest.profileKey == apiService.profileKey,
          activeForkOperation == nil
        else {
          throw CancellationError()
        }
      }
      let subscription = try await apiService.fetchSubscription(id: subId)
      // GET 完成后，有收据的请求必须是仍未退休的当前操作，否则视为迟到的旧请求丢弃结果。
      if let receiptForThisRequest {
        guard let currentReceipt = pendingForkReceipt,
          currentReceipt.operationID == receiptForThisRequest.operationID,
          currentReceipt.profileKey == apiService.profileKey,
          activeForkOperation == nil
        else {
          throw CancellationError()
        }
        // 编辑器成功打开后操作完成；再次点击同一分享是新的合法 Fork。
        pendingForkReceipt = nil
      }
      sheetIsNewSubscription = false
      self.sheetSubscribe = subscription
    } catch is CancellationError {
      // 迟到、退休或取消的请求直接终止，不影响当前收据。
      return
    } catch {
      // GET 失败保留收据：同一分享再次点击时只重试 GET，不重复 POST。
      showNotification(message: "加载订阅失败: \(error.localizedDescription)", type: .error)
    }
  }

  /// 转换为订阅请求对象
  /// 根据当前的媒体基础信息，预填一份后端所需的订阅请求结构体
  private func mediaInfoToSubscribeRequest(_ item: MediaInfo) -> Subscribe {
    return Subscribe(
      id: nil,
      name: item.title ?? "",
      year: item.year,
      type: item.type ?? "电影",
      season: item.season,
      poster: item.poster_path,
      state: "N",  // 默认状态为 'N' (New)
      last_update: nil,
      tmdbid: MediaIdentifier.validNumericIdentifier(item.tmdb_id)
        ?? mediaPreloader.peekTask(for: item)?.mappedMovieTarget(for: item)?.tmdb_id,
      doubanid: item.douban_id,
      bangumiid: item.bangumi_id,
      anilistid: item.anilist_id,
      media_source: item.identity?.source,
      media_id: item.identity?.mediaId,
      mediaid: item.apiMediaId
    )
  }

  /// 回答当前媒体是否存在订阅。状态查询按配套 Web 附带标题、年份和类型，由后端做跨来源回退。
  private func subscriptionRecord(
    for item: MediaInfo,
    snapshot: APIServiceSessionSnapshot
  ) async throws -> (exists: Bool, subscriptionID: Int?) {
    let statusMedia = subscriptionStatusMedia(for: item)
    if let result = try await apiService.fetchSubscriptionLookup(
      media: statusMedia,
      season: item.season
    ) {
      return (true, result.id)
    }
    try apiService.validateSessionSnapshot(snapshot)
    guard let target = mediaPreloader.peekTask(for: item)?.mappedMovieTarget(for: statusMedia)
    else { return (false, nil) }
    if let result = try await apiService.fetchSubscriptionLookup(
      media: target, requireExactMovieIdentity: true
    ) {
      return (true, result.id)
    }
    return (false, nil)
  }

  /// 状态复查沿用原始来源身份和季号，只补入同一预加载任务已取得的详情查询元数据。
  /// 不能直接使用 fullDetail：详情补出的其他来源 ID 可能改变业务身份和缓存键。
  private func subscriptionStatusMedia(for item: MediaInfo) -> MediaInfo {
    guard let detail = mediaPreloader.peekTask(for: item)?.fullDetail else { return item }
    return MediaInfo(
      tmdb_id: item.tmdb_id,
      douban_id: item.douban_id,
      bangumi_id: item.bangumi_id,
      anilist_id: item.anilist_id,
      imdb_id: item.imdb_id,
      tvdb_id: item.tvdb_id,
      source: item.source,
      mediaid_prefix: item.mediaid_prefix,
      media_id: item.media_id,
      title: detail.title ?? item.title,
      type: detail.type ?? item.type,
      year: detail.year ?? item.year,
      season: item.season
    )
  }

  /// 只回答能否取得可安全执行 DELETE 的精确来源目标，不承担订阅状态判断。
  /// 名称识别猜出的编号不参与：按它做媒体级 DELETE 可能删掉同名的另一部或同号的剧集。
  private func deletionTargetLookup(
    for item: MediaInfo,
    movieMappingSource: MediaInfo?,
    expectedSubscriptionID: Int?
  ) async throws -> UnsubscribeTarget? {
    // 缺少类型时不能判断同号电影和剧集，不能用媒体级删除代替。
    guard let type = MediaIdentifier.normalizedString(item.type) else { return nil }
    let normalizedType = apiService.normalizeMediaType(type)
    guard normalizedType != "tv" else { return nil }
    if normalizedType == "movie" {
      // 电影与剧集共用数字 ID，媒体级 DELETE 会连带删除同号剧集。
      // 映射目标必须用（来源, 目标）冻结精确电影记录；冻结不到就不删。
      let exactID: Int?
      if let movieMappingSource {
        // 菜单按 TMDB 目标显示状态；确认时必须先冻结同一目标的记录，
        // 避免原来源与目标各有一条订阅时删到原来源那条。
        exactID = try await apiService.fetchExactMovieSubscriptionID(
          for: item, mappedTo: movieMappingSource)
      } else {
        let mapped = mediaPreloader.peekTask(for: item)?
          .mappedMovieTarget(for: subscriptionStatusMedia(for: item))
        exactID = try await apiService.fetchExactMovieSubscriptionID(
          for: item, mappedTo: mapped ?? item)
      }
      // 状态复查命中 701 后，严格定位若只能找到 702，不能把删除目标换掉。
      guard let exactID, exactID == expectedSubscriptionID else { return nil }
      return .subscription(exactID)
    }
    guard let record = try await apiService.fetchSubscriptionLookup(
      media: item,
      season: item.season,
      includeVideoMetadataFallback: false
    ), record.id == expectedSubscriptionID else { return nil }
    return .media(record.mediaId)
  }

  private func showUnsubscribeFailure(for item: MediaInfo, message: String?) {
    let title = item.cleanedTitle ?? item.title ?? ""
    let reason = MediaIdentifier.normalizedString(message)
    showNotification(
      message: reason.map { "《\(title)》取消订阅失败：\($0)" } ?? "《\(title)》取消订阅失败。",
      type: .error
    )
  }

  /// 通用消息提示
  func showNotification(message: String, type: NotificationType) {
    notificationMessage = message
    notificationType = type
    notificationSerial += 1
  }
}

/// Fork 的 POST 成功收据：一次操作创建订阅后，在编辑器（GET）成功打开前持续有效。
private struct PendingForkReceipt {
  let operationID: UUID
  let subscriptionId: Int
  let profileKey: String
  /// 来源分享的稳定标识；同一分享再次点击时用于判定“只重试 GET，不重复 POST”。
  let shareID: String?
}
