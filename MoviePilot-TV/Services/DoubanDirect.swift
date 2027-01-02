import CryptoKit
import Foundation

/// 按 IMDb 编号搜豆瓣失败的原因。只进日志和测试，界面上不展示：调用方接着用后端按片名找。
nonisolated enum DoubanDirectError: Error, Equatable, Sendable {
  /// 非成功状态。搜得太密时豆瓣返回 403，要求登录。
  case status(Int)
  /// 收到了响应但结构认不出。
  case unreadable
  /// 连不上（超时、DNS、TLS）。
  case unreachable
}

/// 在本机直接用 IMDb 编号搜豆瓣条目。
///
/// 用的是后端按片名搜豆瓣的同一个客户端接口 `GET /api/v2/search/weixin`（`app/modules/douban/apiv2.py`）：
/// 搜索词写 IMDb 编号时，有对应条目就只返回那一条，没有就是空列表。不能经后端 `/media/search` 转一道，
/// 它会丢掉标题不含搜索词的结果。豆瓣老版 `POST api.douban.com/v2/movie/imdb/{tt}` 已经停用，
/// 后端的 `/douban/match` 里按 IMDb 查的那一步也是它。
///
/// 应用标识和签名密钥属于豆瓣客户端，取自 MoviePilot 开源代码，不是用户凭据。接口没有公开承诺，
/// 可能限流或下线，失败由调用方回落名称识别，不影响页面其他内容。
nonisolated final class DoubanDirectLookup: @unchecked Sendable {
  static let shared = DoubanDirectLookup()

  private static let apiKey = "0dad551ec0f84ed02907ff5c42e8ec70"
  private static let signingKey = "bf7dddc7c9cfe6f7"
  private static let host = "https://frodo.douban.com"
  private static let path = "/api/v2/search/weixin"
  /// 接口只认豆瓣客户端的 UA。
  private static let userAgent =
    "api-client/1 com.douban.frodo/7.18.0(230) Android/22 product/MI 9 vendor/Xiaomi model/MI 9 brand/Android  rom/miui6  network/wifi  platform/mobile nd/1"

  private let session: URLSession
  private let now: @Sendable () -> Date
  private let cache = DoubanDirectCache()

  /// - Parameter session: 测试用的会话；不传时自己建一个只带超时的临时会话。
  init(session: URLSession? = nil, now: @escaping @Sendable () -> Date = { Date() }) {
    if let session {
      self.session = session
    } else {
      let configuration = URLSessionConfiguration.ephemeral
      configuration.timeoutIntervalForRequest = 8
      configuration.timeoutIntervalForResource = 12
      self.session = URLSession(configuration: configuration)
    }
    self.now = now
  }

  /// IMDb 编号对应的豆瓣条目 ID。返回 nil 表示豆瓣没有对上的条目（未命中按短时间缓存）。
  func doubanID(forIMDbID imdbID: String) async throws -> String? {
    guard let normalized = DoubanDiscussionLookupPlan.normalizedIMDbID(imdbID) else { return nil }
    switch await cache.entry(for: normalized) {
    case .found(let doubanID): return doubanID
    case .missing: return nil
    case nil: break
    }
    let resolved = try await search(normalized)
    await cache.store(resolved.map(DoubanDirectCache.Entry.found) ?? .missing, for: normalized)
    return resolved
  }

  private func search(_ imdbID: String) async throws -> String? {
    guard let url = Self.searchURL(imdbID: imdbID, date: now()) else {
      throw DoubanDirectError.unreadable
    }
    var request = URLRequest(url: url)
    request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")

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
    guard (200..<300).contains(http.statusCode) else {
      throw DoubanDirectError.status(http.statusCode)
    }
    // 没有 `items` 的回包是错误说明，不能当成「没有条目」写进负缓存。
    guard let items = (try? JSONDecoder().decode(SearchPage.self, from: data))?.items else {
      throw DoubanDirectError.unreadable
    }
    let matches = Set(
      items.filter { DoubanDiscussionAvailability.normalizedMediaType($0.type_name) != nil }
        .compactMap { DoubanDiscussionAvailability.normalizedDoubanID($0.target?.id) })
    // 一个编号只该对上一条。出现多条说明豆瓣没按编号精确匹配，不猜，交给名称识别。
    return matches.count == 1 ? matches.first : nil
  }

  /// 签名规则同后端 `DoubanApi.__sign`：`方法&转义后的路径&日期` 做 HMAC-SHA1，日期和 `_ts` 一致。
  static func searchURL(imdbID: String, date: Date) -> URL? {
    guard let beijing = TimeZone(secondsFromGMT: 8 * 3600) else { return nil }
    let day = date.formatted(
      Date.ISO8601FormatStyle(timeZone: beijing).year().month().day().dateSeparator(.omitted))
    let message = "GET&\(path.replacingOccurrences(of: "/", with: "%2F"))&\(day)"
    let signature = HMAC<Insecure.SHA1>.authenticationCode(
      for: Data(message.utf8), using: SymmetricKey(data: Data(signingKey.utf8)))
    let query = [
      ("q", imdbID), ("start", "0"), ("count", "5"), ("os_rom", "android"), ("apiKey", apiKey),
      ("_ts", day), ("_sig", Data(signature).base64EncodedString()),
    ]
    // 签名里可能有 `+`，`URLQueryItem` 不转义它，服务端会读成空格。
    var components = URLComponents(string: host + path)
    components?.percentEncodedQuery = query.map { name, value in
      "\(name)=\(value.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? value)"
    }.joined(separator: "&")
    return components?.url
  }

  private struct SearchPage: Decodable {
    struct Item: Decodable {
      struct Target: Decodable { let id: String? }
      let type_name: String?
      let target: Target?
    }
    let items: [Item]?
  }
}

/// IMDb → 豆瓣编号的内存缓存：公开数据、不分账号，查到的存 7 天、没查到的存 1 小时。
/// 失败不写缓存，下次进入详情页还能再查。
actor DoubanDirectCache {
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

  init(capacity: Int = 512) {
    self.capacity = max(1, capacity)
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
    let now = Date()
    if records[key] == nil, records.count >= capacity {
      records = records.filter { $0.value.expiresAt > now }
      if records.count >= capacity, let oldest = records.min(by: { $0.value.expiresAt < $1.value.expiresAt }) {
        records.removeValue(forKey: oldest.key)
      }
    }
    let lifetime: TimeInterval = switch entry {
    case .found: 7 * 24 * 3600
    case .missing: 3600
    }
    records[key] = Record(entry: entry, expiresAt: now.addingTimeInterval(lifetime))
  }
}
