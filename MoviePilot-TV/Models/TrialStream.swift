import Foundation

/// 一次已核实的打开回执。端点来自 TV 上配置的插件根地址，不接受服务端返回的任意 URL。
nonisolated struct TrialStream: Sendable {
  static let renewalLead: TimeInterval = 45
  let endpoint: URL
  let sourceID: String
  let ticket: String
  let size: Int64
  /// 没有可靠的容器流编号时仍可顺序播放，但不能跨缺口。
  let videoStreamIndex: Int?

  init?(endpoint: URL, sourceID: String, ticket: String, size: Int64, videoStreamIndex: Int?) {
    guard MediaServerBaseURL.httpURL(endpoint.absoluteString) != nil,
      endpoint.user == nil, endpoint.password == nil, endpoint.query == nil, endpoint.fragment == nil,
      size > 0, !sourceID.isEmpty, !ticket.isEmpty, ticket.utf8.allSatisfy({ (33...126).contains($0) })
    else { return nil }
    self.endpoint = endpoint
    self.sourceID = sourceID
    self.ticket = ticket
    self.size = size
    self.videoStreamIndex = videoStreamIndex
  }

  var payload: PlaybackPayload {
    PlaybackPayload(media: .url(endpoint.appendingPathComponent("stream")), origin: .trial(length: size),
      headers: ["X-Trial-Ticket": ticket])
  }

  struct Query: Encodable, Sendable {
    let source_id: String
    let offset_bytes: Int64
    let playable_until_ms: Int64
    let video_stream_index: Int
    let audio_stream_index: Int?
    let max_skip_ms: Int64
  }

  struct Reply: Decodable, Sendable {
    enum State: String, Decodable { case filled, candidate, waiting }
    let state: State
    let source_id: String?
    let offset_bytes: Int64?
    let resume_ms: Int64?

    func candidate(for query: Query) -> Int64? {
      guard state == .candidate, source_id == query.source_id, offset_bytes == query.offset_bytes,
        let resume_ms, resume_ms > query.playable_until_ms,
        resume_ms - query.playable_until_ms <= query.max_skip_ms else { return nil }
      return resume_ms
    }
  }

  private final class NoRedirect: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
      newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
      completionHandler(nil)
    }
  }

  private static let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.urlCredentialStorage = nil
    config.httpCookieStorage = nil
    config.urlCache = nil
    return URLSession(configuration: config, delegate: NoRedirect(), delegateQueue: nil)
  }()

  static func canRetry(status: Int) -> Bool {
    [408, 429, 502, 503, 504].contains(status)
  }

  /// 续票受旧票有效期限制。原位探测由播放会话控制，换票、撤权和退出都由下一次检查处理。
  @MainActor static func retry<T>(for seconds: TimeInterval? = nil,
    _ operation: (TimeInterval) async throws -> T) async throws -> T {
    let deadline = seconds.map { ContinuousClock.now.advanced(by: .seconds($0)) }
    var attempt = 0
    while true {
      try Task.checkCancellation()
      let timeout = deadline.map { ContinuousClock.now.duration(to: $0).seconds } ?? 300
      guard timeout > 0 else { throw URLError(.timedOut) }
      do { return try await operation(min(5, timeout)) }
      catch {
        try Task.checkCancellation()
        var delay = DiscError.retryDelay(attempt + 1)
        if case APIError.httpStatus(let status, _, let after) = error {
          guard canRetry(status: status) else { throw error }
          if let after {
            let wait = after.timeIntervalSinceNow
            guard wait < timeout else { throw error }
            if wait > 0 { delay = max(delay, .seconds(wait)) }
          }
        } else if error as? DiscError != .interrupted && !DiscError.transientNetwork(error) { throw error }
        let wake = ContinuousClock.now.advanced(by: delay)
        if let deadline, wake >= deadline { throw error }
        attempt += 1
        try await Task.sleep(until: wake, clock: .continuous)
      }
    }
  }

  /// 旧读取器已退役后，只探测原缺失的一个字节。禁止从下一段取数冒充补齐。
  func retryDelay(at offset: Int64, minimum: Int64 = 1, timeout: TimeInterval = 5,
    onWait: @MainActor @Sendable (ProtectedVideoReader.TrialWait.Reason) -> Void = { _ in }
  ) async throws -> TimeInterval? {
    guard offset >= 0, offset < size else { throw URLError(.badURL) }
    var request = URLRequest(url: endpoint.appendingPathComponent("stream"), timeoutInterval: timeout)
    request.setValue(ticket, forHTTPHeaderField: "X-Trial-Ticket")
    request.setValue("bytes=\(offset)-\(offset)", forHTTPHeaderField: "Range")
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    let (bytes, response) = try await Self.session.bytes(for: request)
    defer { bytes.task.cancel() }
    guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
    if http.statusCode == 401 { throw URLError(.userAuthenticationRequired) }
    if let reason = ProtectedVideoReader.TrialWait.Reason(response: http) {
      await onWait(reason)
      let seconds = APIService.retryDate(http)?.timeIntervalSinceNow ?? 1
      guard seconds <= 300 else { throw URLError(.badServerResponse) }
      return max(0.25, seconds)
    }
    if http.statusCode != 206, http.value(forHTTPHeaderField: "X-Trial-State") == nil {
      throw APIError.httpStatus(statusCode: http.statusCode, message: nil, retryAfter: APIService.retryDate(http))
    }
    guard http.statusCode == 206, http.expectedContentLength == 1,
      http.value(forHTTPHeaderField: "Content-Range") == "bytes \(offset)-\(offset)/\(size)",
      (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity"
    else { throw URLError(.badServerResponse) }
    var iterator = bytes.makeAsyncIterator()
    guard try await iterator.next() != nil else { throw URLError(.cannotDecodeContentData) }
    // 连续长度仅作何时重开的提示。实际读取仍由插件逐片校验，老插件沿用单字节判断。
    if let raw = http.value(forHTTPHeaderField: "X-Trial-Contiguous-Bytes") {
      guard let ready = Int64(raw), ready >= 0, ready <= size - offset else { throw URLError(.badServerResponse) }
      if ready < min(minimum, size - offset) {
        await onWait(.pending)
        return 1
      }
    }
    return nil
  }

  func candidate(offset: Int64, bufferedMS: Int64, audio: Int?, limitMS: Int64) async throws -> Int64? {
    guard let videoStreamIndex, videoStreamIndex >= 0, (1...10_000).contains(limitMS), bufferedMS >= 0,
      offset >= 0, offset < size else { return nil }
    let query = Query(source_id: sourceID, offset_bytes: offset, playable_until_ms: bufferedMS,
      video_stream_index: videoStreamIndex, audio_stream_index: audio, max_skip_ms: limitMS)
    var request = URLRequest(url: endpoint.appendingPathComponent("gap"), timeoutInterval: 2)
    request.httpMethod = RequestSemantics.queryPost.httpMethod
    request.setValue(ticket, forHTTPHeaderField: "X-Trial-Ticket")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(query)
    let (bytes, response) = try await Self.session.bytes(for: request)
    defer { bytes.task.cancel() }
    let status = (response as? HTTPURLResponse)?.statusCode
    if status == 401 { throw URLError(.userAuthenticationRequired) }
    guard status == 200 else { return nil }
    var data = Data()
    for try await byte in bytes {
      guard data.count < 16_384 else { return nil }
      data.append(byte)
    }
    try Task.checkCancellation()
    return try JSONDecoder().decode(Reply.self, from: data).candidate(for: query)
  }
}

/// 只累计正常出画时经过的时间。候选落点仅用于预检，最终按实际展示的位置扣减。
nonisolated struct TrialSkipBudget {
  private var played: Int64 = 0
  private var skips: [(at: Int64, duration: Int64)] = []
  private(set) var count = 0
  private(set) var totalMS: Int64 = 0

  mutating func advance(by milliseconds: Int64) {
    guard milliseconds > 0 else { return }
    played += milliseconds
    skips.removeAll { played - $0.at >= 60_000 }
  }

  var remainingMS: Int64 {
    guard skips.count < 2 else { return 0 }
    return min(10_000, 15_000 - skips.reduce(0) { $0 + $1.duration })
  }

  func allows(from: Int64, to: Int64) -> Bool {
    from >= 0 && to > from && to - from <= remainingMS
  }

  mutating func commit(from: Int64, to: Int64) -> Bool {
    guard allows(from: from, to: to) else { return false }
    skips.append((played, to - from))
    count += 1
    totalMS += to - from
    return true
  }
}
