import Foundation

/// Dispatcharr 的接口。按 v0.35 的接口说明和实际返回写，没有沿用其他客户端的代码。
@MainActor
struct DispatcharrClient {
  let baseURL: URL
  let apiKey: String
  var session: URLSession = MediaServerHTTP.sharedSession

  var authorizationHeaders: [String: String] { ["X-API-Key": apiKey] }

  /// Dispatcharr 的路径都以斜杠结尾，少了会跳转，写入请求跳转后会丢掉内容。
  func url(_ path: String, query: [String: String?] = [:]) throws -> URL {
    guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
      throw LiveTVSourceError.invalidAddress
    }
    components.percentEncodedPath += "/" + path
    appendPercentEncodedQueryParams(to: &components, params: query)
    guard let url = components.url else { throw LiveTVSourceError.invalidAddress }
    return url
  }

  func get<T: Decodable & Sendable>(
    _ type: T.Type, _ path: String, query: [String: String?] = [:], timeout: TimeInterval? = nil
  ) async throws -> T {
    try await Self.decode(type, from: send(path, query: query, semantics: .read, timeout: timeout))
  }

  @concurrent
  private nonisolated static func decode<T: Decodable & Sendable>(_ type: T.Type, from data: Data) async throws -> T {
    do {
      return try JSONDecoder().decode(type, from: data)
    } catch {
      throw LiveTVSourceError.server("这个地址返回的不是 Dispatcharr 的数据，请检查地址和端口")
    }
  }

  @discardableResult
  func send(
    _ path: String, query: [String: String?] = [:], semantics: RequestSemantics, body: JSONValue? = nil,
    timeout: TimeInterval? = nil
  ) async throws -> Data {
    try Task.checkCancellation()
    var request = URLRequest(url: try url(path, query: query))
    request.httpMethod = semantics.httpMethod
    if let timeout { request.timeoutInterval = timeout }
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    for (name, value) in authorizationHeaders { request.setValue(value, forHTTPHeaderField: name) }
    if let body {
      request.setValue("application/json", forHTTPHeaderField: "Content-Type")
      request.httpBody = try JSONEncoder().encode(body)
    }
    let redirect = RequestRedirectDelegate(
      template: request, semantics: semantics, boundary: .mediaServer(baseURL: baseURL),
      credentials: { [authorizationHeaders] _ in authorizationHeaders })
    let response: URLResponse
    let data: Data
    do {
      (data, response) = try await session.data(for: request, delegate: redirect)
    } catch let error as URLError {
      if error.code == .cancelled { throw CancellationError() }
      if let failure = redirect.failure(on: error) { throw LiveTVSourceError.server(failure.message) }
      if MediaServerHTTP.certificateErrors.contains(error.code) {
        throw LiveTVSourceError.server("https 证书不受信任，请换受信任的证书或改用内网地址")
      }
      throw semantics.isMutation ? LiveTVSourceError.unconfirmed : .unreachable
    }
    try Task.checkCancellation()
    if let failure = redirect.failure(for: response) { throw LiveTVSourceError.server(failure.message) }
    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
    guard !(200..<300).contains(status) else { return data }
    throw switch status {
    case 401: LiveTVSourceError.server("API Key 不正确或已失效")
    case 403: LiveTVSourceError.server(
      semantics.isMutation ? "这个 API Key 所属的用户没有录制权限" : "这个 API Key 所属的用户没有权限")
    case 404: LiveTVSourceError.notFound
    default: LiveTVSourceError.refused(status: status)
    }
  }
}

// MARK: - 返回的数据

/// 数组里坏掉的单条丢掉，不影响其他的。
nonisolated struct DispatcharrList<Element: Decodable & Sendable>: Decodable, Sendable {
  let items: [Element]
  let isComplete: Bool

  init(from decoder: Decoder) throws {
    let entries = try decoder.singleValueContainer().decode([LossyDecodable<Element>].self)
    items = try LossyDecodable<Element>.validValues(entries)
    isComplete = items.count == entries.count
  }
}

nonisolated struct DispatcharrChannel: Decodable, Sendable {
  let id: Int
  let uuid: String
  let name: String
  let logoID: Int?
  let number: Double?
  let guideID: Int?
  let groupID: Int?

  private enum CodingKeys: String, CodingKey {
    case id, uuid, name, logoID = "logo_id", number = "channel_number", guideID = "epg_data_id"
    case groupID = "channel_group_id"
  }
}

/// 频道能不能回看。频道列表的简版里没有，要另外问。
nonisolated struct DispatcharrReplay: Decodable, Sendable {
  let id: Int
  /// 0.28 之前的版本没有这一项。
  let isAvailable: Bool?
  let days: Int?

  private enum CodingKeys: String, CodingKey { case id, isAvailable = "is_catchup", days = "catchup_days" }
}

nonisolated struct DispatcharrGroup: Decodable, Sendable {
  let id: Int
  let name: String
}

/// 节目单里的一个频道。
nonisolated struct DispatcharrGuideChannel: Decodable, Sendable {
  let id: Int
  let tvgID: String?

  let sourceID: Int?
  private enum CodingKeys: String, CodingKey { case id, tvgID = "tvg_id", sourceID = "epg_source" }
}

nonisolated struct DispatcharrGuide: Decodable, Sendable {
  let data: DispatcharrList<DispatcharrProgram>
}

/// 节目搜索的一页。
nonisolated struct DispatcharrProgramPage: Decodable, Sendable {
  let results: DispatcharrList<DispatcharrProgram>
  let next: String?
}

nonisolated struct DispatcharrProgram: Decodable, Sendable {
  let id: String?
  let tvgID: String?
  let title: String?
  let subtitle: String?
  let overview: String?
  let start: String?
  let end: String?
  let guideSourceID: Int?

  private enum CodingKeys: String, CodingKey {
    case id, title, tvgID = "tvg_id", subtitle = "sub_title", overview = "description", start = "start_time"
    case end = "end_time", guideSourceID = "epg_source_id"
  }

  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    // 节目单里的编号是数字，临时补出来的节目是字符串。
    id = (try? fields.decode(Int.self, forKey: .id)).map(String.init) ?? (try? fields.decode(String.self, forKey: .id))
    tvgID = try fields.decodeIfPresent(String.self, forKey: .tvgID)
    title = try fields.decodeIfPresent(String.self, forKey: .title)
    subtitle = try fields.decodeIfPresent(String.self, forKey: .subtitle)
    overview = try fields.decodeIfPresent(String.self, forKey: .overview)
    start = try fields.decodeIfPresent(String.self, forKey: .start)
    end = try fields.decodeIfPresent(String.self, forKey: .end)
    guideSourceID = try? fields.decodeIfPresent(Int.self, forKey: .guideSourceID)
  }
}

nonisolated struct DispatcharrRecording: Decodable, Sendable {
  struct Details: Decodable, Sendable {
    let status: String?
    /// 录下的内容已经整理成能播放的文件。
    let hasFile: Bool?
    let workingDirectory: String?
    let program: DispatcharrProgram?
    /// 电视上单独预约的，不是按「录整部剧」排的。服务器原样保存，自己不用。
    let isSingle: Bool?

    private enum CodingKeys: String, CodingKey {
      case status, hasFile = "remux_success", workingDirectory = "_hls_dir", program, isSingle = "tv_single"
    }
  }

  let id: Int
  let channel: Int?
  let start: String?
  let end: String?
  let details: Details?

  private enum CodingKeys: String, CodingKey {
    case id, channel, start = "start_time", end = "end_time", details = "custom_properties"
  }
}

nonisolated struct DispatcharrSeriesRules: Decodable, Sendable {
  struct Rule: Decodable, Sendable {
    let tvgID: String
    let title: String?
    let titleMode: String?
    let channelID: Int?
    let guideSourceID: Int?

    private enum CodingKeys: String, CodingKey {
      case guideSourceID = "epg_source_id"
      case tvgID = "tvg_id", title, titleMode = "title_mode", channelID = "channel_id"
    }
  }

  let rules: DispatcharrList<Rule>
}
