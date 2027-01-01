import Foundation

/// 可跨页面使用的展示数据。分页列表只留第一页，固定从取得结果时计时。
@MainActor
final class SessionReadCaches {
  nonisolated deinit {}

  private static func list<T: Sendable>(_ type: T.Type, ttl: TimeInterval, limit: Int) -> CoalescingCache<String, [T]> {
    return CoalescingCache(ttl: ttl, capacity: limit, renewsTTLOnAccess: false,
                           ttlForValue: { $0.isEmpty ? nil : ttl })
  }

  let actors = list(Person.self, ttl: 12 * 3600, limit: 48)
  let works = list(MediaInfo.self, ttl: 12 * 3600, limit: 32)
  let related = list(MediaInfo.self, ttl: 3600, limit: 64)
  let shelves = list(MediaInfo.self, ttl: 15 * 60, limit: 24)
  let people = CoalescingCache<String, Person>(
    ttl: 86400, capacity: 96, renewsTTLOnAccess: false,
    ttlForValue: { MediaIdentifier.normalizedString($0.name) == nil ? nil : 86400 })
  let comments = CoalescingCache<String, DoubanCommentPage>(
    ttl: 1200, capacity: 32, renewsTTLOnAccess: false, ttlForValue: { $0.resolvedItems.isEmpty ? nil : 1200 })
  let reviews = CoalescingCache<String, DoubanReviewPage>(
    ttl: 1200, capacity: 32, renewsTTLOnAccess: false, ttlForValue: { $0.resolvedItems.isEmpty ? nil : 1200 })
  let discovery = list(DiscoverSourceDescriptor.self, ttl: 15 * 60, limit: 1)
  let recommendations = list(RecommendSourceDescriptor.self, ttl: 15 * 60, limit: 1)

  nonisolated struct LibraryKey: Hashable, Sendable {
    let server: MediaLibraryServer
    let libraryID: String
  }
  let filters = CoalescingCache<LibraryKey, MediaServerFilterOptions>(
    ttl: 21600, capacity: 64, renewsTTLOnAccess: false,
    ttlForValue: { $0.genres.isEmpty && $0.years.isEmpty ? nil : 21600 })

  // 表单间共享选项。规则创建、提交核对、后台估算继续使用各自的读取入口。
  private static func options<T: Sendable>(_ type: T.Type) -> CoalescingCache<String, [T]> {
    list(type, ttl: 5 * 60, limit: 1)
  }
  let clients = options(DownloaderConf.self)
  let downloads = options(DownloadDirectory.self)
  let storages = options(StorageConf.self)
  let sites = options(Site.self)
  let groups = options(FilterRuleGroup.self)
  /// 同时保留原始请求和作品身份，单部作品入库不打断其他页面的在途查询。
  nonisolated struct LibraryRequest<Payload: Hashable & Sendable>: Hashable, Sendable {
    let payload: Payload
    let query: MediaStatusQuery?
    let tmdbID: Int?

    init(_ payload: Payload, media: MediaInfo) {
      self.payload = payload
      query = MediaStatusQuery(media)
      tmdbID = media.tmdb_id
    }
  }
  let missing = CoalescingCache<LibraryRequest<Data>, [NotExistMediaInfo]>(
    ttl: 0, capacity: 1, cancelsAbandonedLoads: true, ttlForValue: { _ in nil })
  let existence = CoalescingCache<LibraryRequest<String>, MediaServerItemRef?>(
    ttl: 0, capacity: 1, cancelsAbandonedLoads: true, ttlForValue: { _ in nil })
  let statistics = CoalescingCache<String, Statistic>(ttl: 120, capacity: 1, renewsTTLOnAccess: false)
  let space = CoalescingCache<String, Storage>(ttl: 60, capacity: 1, renewsTTLOnAccess: false)

  func invalidateAll() {
    actors.invalidateAll()
    works.invalidateAll()
    related.invalidateAll()
    shelves.invalidateAll()
    people.invalidateAll()
    comments.invalidateAll()
    reviews.invalidateAll()
    groups.invalidateAll()
    invalidateAccountOptions()
  }

  /// 后端能力变化时重新核对目录和选项。规则读取前后都会核实权限，同协议下保留仍可用的在途结果。
  func invalidateAccountOptions() {
    discovery.invalidateAll()
    recommendations.invalidateAll()
    filters.invalidateAll()
    clients.invalidateAll()
    downloads.invalidateAll()
    storages.invalidateAll()
    sites.invalidateAll()
    groups.removeCachedValue(forKey: "groups")
    missing.invalidateAll()
    existence.invalidateAll()
    statistics.invalidateAll()
    space.invalidateAll()
  }
}
