import Foundation

/// 豆瓣 IMDb 反查失败的原因。只进日志和测试，界面上不展示：拿不到豆瓣条目就整块不显示。
nonisolated enum DoubanDirectError: Error, Equatable, Sendable {
  /// 豆瓣拒绝了全部 apikey（响应 `code: 104`）。
  case invalidKey
  /// 其它非成功状态。
  case status(Int)
  /// 收到了响应但结构认不出。
  case unreadable
  /// 连不上（超时、DNS、TLS）。
  case unreachable
}

/// IMDb 编号在本机直连豆瓣反查豆瓣条目。
///
/// MoviePilot 后端只在内部链路里做「IMDb → 豆瓣」（`DoubanChain.match_doubaninfo`），HTTP 层没有入口，
/// 所以 TMDB 详情页要拿豆瓣 ID 只能由 TV 端直接请求豆瓣。这里用的是豆瓣老版 v2 接口
/// `POST https://api.douban.com/v2/movie/imdb/{tt}`：表单里带 `apikey` 即可，不需要 Frodo 的 `_sig` 签名
/// （后端 `app/modules/douban/apiv2.py` 的 `imdbid()` 走的也是这条）。
///
/// key 是豆瓣客户端的应用标识，由本项目直接对这条接口实测可用（电影、剧集都验证过），不是本项目私有。
/// `0ab215a8…` 是 MoviePilot 后端走同一接口时用的 `_api_key2`（`app/modules/douban/apiv2.py`），放在最后兜底。
/// 豆瓣某天让某个 key 失效时按顺序换下一个；接口本身可能限流或下线，失败由调用方回落名称识别，不影响页面其他内容。
nonisolated final class DoubanDirectLookup: @unchecked Sendable {
  static let shared = DoubanDirectLookup()

  /// 已验证可用的豆瓣 apikey。豆瓣返回 `code: 104`（invalid_apikey）时按顺序换下一个。
  static let defaultAPIKeys = [
    "054022eaeae0b00e0fc068c0c0a2102a",
    "0ac44ae016490db2204ce0a042db2916",
    "0ab215a8b1977939201640fa14c66bab",
  ]

  /// 豆瓣这个老接口只认浏览器 UA，用 App 自己的 UA 会 403。
  private static let userAgent =
    "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/138.0.0.0 Safari/537.36"

  private static let endpoint = "https://api.douban.com/v2/movie/imdb/"

  private let session: URLSession
  private let apiKeys: [String]
  private let cache = DoubanDirectCache()

  /// - Parameter session: 测试用的会话；不传时自己建一个只带超时和 UA 的临时会话。
  init(session: URLSession? = nil, apiKeys: [String] = DoubanDirectLookup.defaultAPIKeys) {
    if let session {
      self.session = session
    } else {
      let configuration = URLSessionConfiguration.ephemeral
      configuration.timeoutIntervalForRequest = 8
      configuration.timeoutIntervalForResource = 12
      self.session = URLSession(configuration: configuration)
    }
    self.apiKeys = apiKeys
  }

  /// IMDb 编号对应的豆瓣条目 ID。返回 nil 表示豆瓣确认没有这一条（未命中按短时间缓存）。
  func doubanID(forIMDbID imdbID: String) async throws -> String? {
    guard let normalized = DoubanDiscussionLookupPlan.normalizedIMDbID(imdbID) else { return nil }
    switch await cache.entry(for: normalized) {
    case .found(let doubanID): return doubanID
    case .missing: return nil
    case nil: break
    }
    // 同一个 IMDb ID 的在途反查合并成一次：后到的调用等前一次的结果，
    // 避免先发后到的 404 把另一次已经拿到的命中覆盖成未命中。
    let resolved = try await cache.resolve(for: normalized) {
      try await self.request(normalized)
    }
    try Task.checkCancellation()
    await cache.store(resolved.map(DoubanDirectCache.Entry.found) ?? .missing, for: normalized)
    return resolved
  }

  /// 依次用每个 key 请求；只有「key 被拒」才换下一个，网络失败直接抛给调用方回落。
  private func request(_ imdbID: String) async throws -> String? {
    guard !apiKeys.isEmpty else { throw DoubanDirectError.invalidKey }
    var lastError: DoubanDirectError = .invalidKey
    for key in apiKeys {
      do {
        return try await perform(imdbID: imdbID, apiKey: key)
      } catch let error as DoubanDirectError where error == .invalidKey {
        lastError = error
        continue
      }
    }
    throw lastError
  }

  private func perform(imdbID: String, apiKey: String) async throws -> String? {
    guard let url = URL(string: Self.endpoint + imdbID) else {
      throw DoubanDirectError.unreadable
    }
    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
    request.httpBody = Data("apikey=\(apiKey)".utf8)

    let data: Data
    let response: URLResponse
    do {
      (data, response) = try await session.data(for: request)
    } catch is CancellationError {
      throw CancellationError()
    } catch let error as URLError where error.code == .cancelled {
      throw CancellationError()
    } catch {
      throw DoubanDirectError.unreachable
    }
    guard let http = response as? HTTPURLResponse else { throw DoubanDirectError.unreadable }
    // 豆瓣拒绝 key 时状态码不一定是 4xx：任何状态码下都先按 invalid_apikey 处理，才能换下一个 key。
    if Self.isInvalidKey(data) { throw DoubanDirectError.invalidKey }
    guard (200..<300).contains(http.statusCode) else {
      if http.statusCode == 404 { return nil }
      throw DoubanDirectError.status(http.statusCode)
    }
    guard let payload = try? JSONDecoder().decode(Subject.self, from: data) else {
      throw DoubanDirectError.unreadable
    }
    // 200 但没有合法的豆瓣 ID：结构认不出，不能当成「确认没有」写进负缓存。
    guard let doubanID = payload.doubanID else { throw DoubanDirectError.unreadable }
    return doubanID
  }

  /// 豆瓣拒绝 key 时返回 `{"msg":"invalid_apikey","code":104}`。
  private static func isInvalidKey(_ data: Data) -> Bool {
    struct Failure: Decodable { let code: Int? }
    guard let failure = try? JSONDecoder().decode(Failure.self, from: data) else { return false }
    return failure.code == 104
  }

  /// 老接口把豆瓣条目 ID 写在 `id` 里，形态是 `https://api.douban.com/movie/1292052`。
  private struct Subject: Decodable {
    let id: String?

    var doubanID: String? {
      guard let id, let match = id.firstMatch(of: #/(\d+)$/#) else { return nil }
      return String(match.output.1)
    }
  }
}

/// IMDb → 豆瓣编号的内存缓存：公开数据、不分账号，查到的存 7 天、没查到的存 1 小时。
/// 失败不写缓存，下次进入详情页还能再查。
private actor DoubanDirectCache {
  enum Entry: Sendable {
    case found(String)
    case missing
  }

  private struct Record {
    let entry: Entry
    let expiresAt: Date
  }

  private let capacity: Int
  private var records: [String: Record] = [:]
  private var inFlight: [String: Task<String?, Error>] = [:]

  init(capacity: Int = 512) {
    self.capacity = capacity
  }

  /// 同一个键的在途请求只发一次，其他调用等同一个结果。
  func resolve(
    for key: String,
    load: @escaping @Sendable () async throws -> String?
  ) async throws -> String? {
    if let task = inFlight[key] { return try await task.value }
    let task = Task { try await load() }
    inFlight[key] = task
    defer { inFlight[key] = nil }
    return try await task.value
  }

  func entry(for key: String) -> Entry? {
    guard let record = records[key] else { return nil }
    guard record.expiresAt > Date() else {
      records.removeValue(forKey: key)
      return nil
    }
    return record.entry
  }

  func store(_ entry: Entry, for key: String) {
    if records.count >= capacity { records.removeAll(keepingCapacity: true) }
    let lifetime: TimeInterval = switch entry {
    case .found: 7 * 24 * 3600
    case .missing: 3600
    }
    records[key] = Record(entry: entry, expiresAt: Date().addingTimeInterval(lifetime))
  }
}
