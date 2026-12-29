import Observation

/// 按媒体加载可选编排。一次短暂故障自动重试，成功空列表也视为加载完成；
/// 仍失败时保留失败状态，由界面提供手动重试。
@MainActor
@Observable
final class EpisodeGroupCatalog {
  // 与分季模型一起释放时，避开 tvOS 18 的隔离析构回部署问题。
  nonisolated deinit {}

  let owner: APIServiceSessionSnapshot
  private var loadedGroups: [EpisodeGroup]?
  var groups: [EpisodeGroup] { loadedGroups ?? [] }
  /// 零集的组仍可在分季行选择。只有成功读到空列表才能省略整行。
  var hasNoGroups: Bool { loadedGroups?.isEmpty == true }
  var hasOnlyDefaultOrder: Bool { loadedGroups?.allSatisfy { $0.episode_count == 0 } == true }
  private(set) var hasLoadFailed = false
  /// 手动重试时递增，界面把它放进加载任务的 id 以重新发起读取。
  private(set) var loadRequest = 0
  private(set) var seasonsByGroup: [String: [TmdbSeason]] = [:]

  init(apiService: APIService) {
    owner = apiService.sessionSnapshot()
  }

  func loadSeasons(groupID: String, apiService: APIService, forceRefresh: Bool = false) async throws {
    guard apiService.isSessionUnchanged(from: owner) else { throw CancellationError() }
    let snapshot = apiService.sessionSnapshot()
    let seasons = try await apiService.getGroupSeasons(groupId: groupID, forceRefresh: forceRefresh)
    try Task.checkCancellation()
    guard apiService.isSessionUnchanged(from: snapshot) else { throw CancellationError() }
    seasonsByGroup[groupID] = SeasonDisplayOrder.sorted(seasons)
  }

  /// 会话变化或手动重试时变化，用作界面加载任务的 id。
  struct LoadKey: Equatable {
    let session: APIServiceSessionSnapshot
    let request: Int
  }

  func loadKey(session: APIServiceSessionSnapshot) -> LoadKey {
    LoadKey(session: session, request: loadRequest)
  }

  func retryLoad() {
    hasLoadFailed = false
    loadRequest &+= 1
  }

  func load(tmdbID: Int, apiService: APIService) async throws {
    guard apiService.isSessionUnchanged(from: owner) else { throw CancellationError() }
    let session = apiService.sessionSnapshot()

    func validate() throws {
      try Task.checkCancellation()
      guard apiService.isSessionUnchanged(from: session) else { throw CancellationError() }
    }

    for attempt in 0...1 {
      try validate()
      guard loadedGroups == nil else { return }
      do {
        let groups = try await SessionOperation.$isBackground.withValue(attempt > 0 || SessionOperation.isBackground) {
          try await apiService.fetchEpisodeGroups(tmdbId: tmdbID)
        }
        try validate()
        loadedGroups = groups
        hasLoadFailed = false
        return
      } catch is CancellationError {
        throw CancellationError()
      } catch {
        try validate()
        guard loadedGroups == nil else { return }
        guard attempt == 0, (error as? APIError)?.canRetryRead == true else {
          Logger.error("加载剧集组失败: \(type(of: error))")
          hasLoadFailed = true
          return
        }
        try await Task.sleep(for: .milliseconds(500))
      }
    }
  }
}
