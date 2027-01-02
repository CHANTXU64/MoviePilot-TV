import AetherEngine
import Foundation

/// 带请求头的文件和 Emby STRM 直链只给引擎字节，由本读取器负责每一跳的凭据与目标检查。
/// 解封装、预览和换轨各有读指针，共用本次载入的请求头。同步读取只发生在引擎的解封装线程。
nonisolated final class ProtectedVideoReader: NSObject, IOReader, URLSessionDataDelegate, @unchecked Sendable {
  typealias Renewal = @MainActor @Sendable ([String: String]) async -> Void
  typealias TrialRead = @MainActor @Sendable (Int64) async throws -> Data

  /// 主播放和辅助指针共用一轮认证。状态只在 Source.condition 内访问。
  private final class AuthorizationWait: @unchecked Sendable {
    let deadline: Date
    private let offset: Int64
    private var task: Task<Void, Never>?
    var active = false
    private var finishedAt: Date?

    init(offset: Int64, trial: Bool) {
      self.offset = offset
      // 试看遇到已轮换的旧票时要能等完同一轮提前续期。
      deadline = Date().addingTimeInterval(trial ? TrialStream.renewalLead + 5 : MediaServerHTTP.videoAuthorizationTimeout)
    }
    deinit { task?.cancel() }

    var finished: Bool { finishedAt != nil }

    /// 在途时所有指针一起等。失败后仅合并同一位置紧邻的探测，不拦截拖动到新位置的请求。
    func reusable(at offset: Int64) -> Bool {
      let now = Date()
      guard now < deadline else { return false }
      guard let finishedAt else { return true }
      return self.offset == offset && now.timeIntervalSince(finishedAt) < 2
    }

    func join(sent: [String: String], current: Bool, condition: NSCondition, renew: @escaping Renewal) {
      guard task == nil || (current && !active) else { return }
      // 等待旧头的读指针也跟随这次主动质询。只取消原等待者，不取消账号共享的恢复。
      task?.cancel()
      active = current
      finishedAt = nil
      task = Task { @MainActor [weak self] in
        guard !Task.isCancelled else { return }
        await renew(sent)
        condition.withLock {
          guard !Task.isCancelled, let self else { return }
          self.finishedAt = Date()
          condition.broadcast()
        }
      }
    }
  }

  /// 自定义 IOReader 不走引擎的 HTTP 缓存。只保存本次载入最近一段连续字节，
  /// 所有访问都在 Source.condition 下进行。读指针未命中时照常请求，不相互等待。
  private final class ByteWindow {
    private struct Representation: Equatable {
      let length: Int64
      let etag: String?
      let modified: String?
    }

    private var representation: Representation?
    var length: Int64? { representation?.length }
    private var bytes: Data
    private var range: Range<Int64> = 0..<0
    var capacity: Int { bytes.count }
    var isComplete: Bool { range.lowerBound == 0 && range.upperBound == length }
    let cookie: String?

    init(limit: Int, cookie: String?) {
      bytes = Data(count: limit)
      self.cookie = cookie
    }

    func accepts(_ response: HTTPURLResponse, length: Int64) -> Bool {
      // 弱 ETag 不能证明字节相同，但值变化或消失时也要停止复用。
      let current = Representation(length: length, etag: response.value(forHTTPHeaderField: "ETag"),
        modified: response.value(forHTTPHeaderField: "Last-Modified"))
      if let representation { return representation == current }
      representation = current
      return true
    }

    func append(_ data: Data, at offset: Int64) {
      let end = offset + Int64(data.count)
      let start = max(offset, end - Int64(bytes.count))
      let index = Int(start % Int64(bytes.count))
      let count = min(data.count, bytes.count)
      let first = min(count, bytes.count - index)
      bytes.replaceSubrange(index..<(index + first), with: data.suffix(count).prefix(first))
      if first < count { bytes.replaceSubrange(0..<(count - first), with: data.suffix(count - first)) }
      let previous = range.upperBound == offset ? range.lowerBound : offset
      range = max(previous, end - Int64(bytes.count))..<end
    }

    func read(at offset: Int64, into pointer: UnsafeMutablePointer<UInt8>, size: Int) -> Int? {
      guard range.contains(offset) else { return nil }
      let index = Int(offset % Int64(bytes.count))
      let count = min(size, bytes.count - index, Int(range.upperBound - offset))
      bytes.copyBytes(to: pointer, from: index..<(index + count))
      return count
    }
  }

  private final class Source {
    // STRM 直链可与 Emby 共用证书和地址。独立连接池让视频 Range 不与控制请求复用 HTTP/2 连接。
    private static let strmSession: URLSession = {
      let configuration = MediaServerHTTP.sharedSession.configuration
      configuration.urlCredentialStorage = nil
      return URLSession(configuration: configuration)
    }()

    var session: URLSession { strmPolicy == nil ? MediaServerHTTP.sharedSession : Self.strmSession }
    let url: URL
    let otherVersionSizes: Set<Int64>
    let condition = NSCondition()
    let readers = NSHashTable<ProtectedVideoReader>.weakObjects()
    let refused: Renewal?
    let strmPolicy: SourceOpenPolicy?
    let trialLength: Int64?
    var trialRead: TrialRead?
    var trialTransferExpiry: Date?
    // 任务可能在播放器换线路后才结束。只保留原载入的诊断，不回查新播放器。
    let diagnostics: PlaybackDiagnostics?
    var headers: [String: String]?
    var cookieVault: ResourceCookieVault?
    var isReady = true
    var window: ByteWindow?

    // 代理 Cookie 可以独立更新，不一定经过 update(headers:)。
    var readableWindow: ByteWindow? {
      guard let window else { return nil }
      if let cookieVault, cookieVault.isRevoked || cookieVault.cookieHeader(for: url) != window.cookie {
        self.window = nil
        return nil
      }
      return window
    }
    var renewal: AuthorizationWait?

    init(url: URL, headers: [String: String], cookieVault: ResourceCookieVault?, otherVersionSizes: Set<Int64>,
      strmPolicy: SourceOpenPolicy?, trialLength: Int64?, diagnostics: PlaybackDiagnostics?, refused: Renewal?) {
      self.trialLength = trialLength
      self.otherVersionSizes = otherVersionSizes
      self.strmPolicy = strmPolicy
      self.diagnostics = diagnostics
      self.url = url
      self.headers = headers
      self.cookieVault = cookieVault
      self.refused = refused
    }
  }

  private enum State {
    case idle
    case reading(URLSessionDataTask)
    case readingTrial(Task<Void, Never>)
    case renewing(sent: [String: String], AuthorizationWait?)
    case reconnecting(after: Date)
    case waitingForTrial(until: Date)
    case cancelled
  }

  /// 试看从第一个 Range 就能按已知长度重试，普通播放须先收到数据。退避和重连共用预算。
  private struct Recovery {
    static let delays: [TimeInterval] = [0, 0.5, 1, 2, 2.5, 3]
    static let budget: TimeInterval = 10
    var attempts = 0
    var deadline: Date?
    // 已读到数据后的起播续取只影响首帧前这次等待，不占用正常断流重连的次数和时限。
    var startupRetryDeadline: Date?
    var canRetryStartup: Bool { attempts == 0 && startupRetryDeadline == nil }
    var waitDeadline: Date? {
      guard let startupRetryDeadline else { return deadline }
      return min(deadline ?? startupRetryDeadline, startupRetryDeadline)
    }

    mutating func next(retryAfter: Date?) -> Date? {
      guard attempts < Self.delays.count else { return nil }
      let now = Date()
      let date = max(now.addingTimeInterval(Self.delays[attempts]), retryAfter ?? now)
      guard date < (waitDeadline ?? now.addingTimeInterval(Self.budget)) else { return nil }
      attempts += 1
      return date
    }
  }

  private let source: Source
  private let readRole: SourceNetworkDiagnostics.Role
  // 每个读指针独立计量。仅主播放指针通知界面，辅助指针不继承回调。
  private var onReconnect: (@MainActor @Sendable (Bool) -> Void)?

  func observeReconnections(_ observer: @escaping @MainActor @Sendable (Bool) -> Void) {
    condition.withLock { onReconnect = observer }
  }

  private var reconnecting = false {
    didSet {
      guard oldValue != reconnecting, let onReconnect else { return }
      DispatchQueue.main.async { [reconnecting] in onReconnect(reconnecting) }
    }
  }
  private var bytesReceived: Int64 = 0
  /// 只计本指针通过校验的响应正文，缓存命中不重复计入。
  var sourceBytesFetched: Int64 { condition.withLock { bytesReceived } }

  /// 请求已经发出，收到的字节都被取走，后面的还没到。放不动而积压时缓冲不会是空的。
  var isShortOfData: Bool {
    condition.withLock {
      switch state {
      case .reading, .readingTrial: return error == nil && buffer.isEmpty && position != length
      default: return false
      }
    }
  }
  private var condition: NSCondition { source.condition }
  let discImageProbeEnabled: Bool
  private let boundsInitialFetch: Bool
  // 起播期间只有主指针限时等待下一批字节。出画后仍由 Source 负责每一跳校验。
  private var openingSTRM: SourceOpenPolicy?
  private static let startupRangeBytes: Int64 = 32 << 20
  // 与 AetherEngine 的 resumedHeadFetchBytes 一致。自定义 IOReader 自行发送 Range。
  private static let resumedHeadBytes = 4 << 20
  private static let trialRangeBytes: Int64 = MPStorageTransfer.Video.maximumLength
  private var closed = false
  // 请求耗时在续期、重连或取消后仍会送达。只留计量信息，不延长任务及其认证头的生命周期。
  private struct RequestTrace {
    let id = UUID()
    let started = ContinuousClock.now
    var status: Int?
    var timedOut = false
  }
  private var traces: [Int: RequestTrace] = [:]
  private var state = State.idle
  private var task: URLSessionDataTask? {
    if case .reading(let task) = state { return task }
    return nil
  }
  private var authorizationWait: AuthorizationWait? {
    if case .renewing(_, let wait) = state { return wait }
    return nil
  }
  // 续期只比较本次使用的认证快照。跳出原站后整条跳转链都不能重新取得凭据，也不能触发原站续期。
  private var sentHeaders: [String: String]?
  private var retriedAuthorization = false
  private var receivedData = false
  // 重开后的第一个请求也已有可恢复的位置。首次打开和辅助指针保留原重连上限。
  private var resumingTrial = false
  private var recovery = Recovery()
  private var requestStart: Int64 = 0
  private var redirects = 0
  private var position: Int64 = 0
  private var length: Int64?
  private var responseEnd: Int64?
  private var seekable = true
  /// 首次 Range 得到 200 时保留原流。能装进首段缓存的小文件等字节到齐，其余单独确认偏移 1。
  private struct RangeCheck {
    let deadline: Date
    let probe: URLSessionDataTask?
    var redirects = 0
    var total: Int64?
  }
  private var rangeCheck: RangeCheck?
  private var buffer = Data()
  private var suspended = false
  struct TrialWait: Equatable, Sendable {
    enum Reason: String, Sendable {
      case pending, moving, qbMoving, gone, network

      var isRelocation: Bool { self == .moving || self == .qbMoving || self == .gone }

      init?(response: HTTPURLResponse) {
        switch (response.statusCode, response.value(forHTTPHeaderField: "X-Trial-State")) {
        case (410, "gone"): self = .gone
        case (503, "pending"): self = .pending
        case (503, "moving"): self = response.value(forHTTPHeaderField: "X-Trial-Move") == "qb" ? .qbMoving : .moving
        default: return nil
        }
      }
    }
    let reason: Reason
    let offset: Int64
    let began: ContinuousClock.Instant
    let blockedSince: ContinuousClock.Instant
    var retryAfter: Date?

    init(reason: Reason, offset: Int64, previous: Self? = nil, retryAfter: Date? = nil,
      now: ContinuousClock.Instant = .now) {
      // 同一字节仍在等待时，缺块与网络错误交替也不能重置回环请求的阻塞时长。
      let prior = previous.flatMap { $0.offset == offset ? $0 : nil }
      self.reason = reason
      self.offset = offset
      self.retryAfter = retryAfter
      began = prior.flatMap { $0.reason == reason ? $0.began : nil } ?? now
      blockedSince = prior?.blockedSince ?? now
    }
  }

  private var waiting: TrialWait?
  var trialWait: TrialWait? { condition.withLock { waiting } }
  /// 整理接续用的校验位置。预读到末尾时仍可核对最后一片，实际读取游标保持在 EOF。
  var nextTrialOffset: Int64? {
    condition.withLock {
      guard !closed, source.headers != nil, let size = source.trialLength, size > 0, position <= size else { return nil }
      return min(position + Int64(buffer.count), size - 1)
    }
  }

  private var error: PlaybackFailure?
  var failure: PlaybackFailure? { condition.withLock { error } }

  init(
    url: URL, headers: [String: String], cookieVault: ResourceCookieVault? = nil,
    probeDisc: Bool, otherVersionSizes: Set<Int64> = [], sharedByteLimit: Int = 0, boundsInitialFetch: Bool = false,
    strmPolicy: SourceOpenPolicy? = nil, trialLength: Int64? = nil, resumingTrial: Bool = false,
    diagnostics: PlaybackDiagnostics? = nil,
    refused: Renewal? = nil
  ) {
    source = Source(url: url, headers: headers, cookieVault: cookieVault, otherVersionSizes: otherVersionSizes,
      strmPolicy: strmPolicy, trialLength: trialLength, diagnostics: diagnostics, refused: refused)
    length = trialLength
    self.resumingTrial = resumingTrial
    readRole = PlaybackSourceSample.protectedRead
    openingSTRM = strmPolicy
    self.boundsInitialFetch = boundsInitialFetch
    if sharedByteLimit > 0, !headers.isEmpty || strmPolicy != nil {
      source.window = ByteWindow(limit: sharedByteLimit, cookie: cookieVault?.cookieHeader(for: url))
    }
    discImageProbeEnabled = trialLength == nil && probeDisc
    super.init()
    source.readers.add(self)
  }

  private init(copying reader: ProtectedVideoReader) {
    source = reader.source
    readRole = PlaybackSourceSample.protectedSideRead
    discImageProbeEnabled = reader.discImageProbeEnabled
    boundsInitialFetch = false
    length = reader.length
    super.init()
    source.readers.add(self)
  }

  func makeIndependentReader() -> IOReader? {
    condition.withLock {
      guard source.headers != nil, seekable else { return nil }
      return ProtectedVideoReader(copying: self)
    }
  }

  func didPresentFirstFrame() {
    condition.withLock {
      openingSTRM = nil
      recovery.startupRetryDeadline = nil
      condition.broadcast()
    }
  }

  /// 续票遇到整理冲突时没有新请求头。主读取原位等待，交接成功由 useTrialFile 唤醒。
  func deferTrialReaderForTransfer(expires: Date) {
    condition.withLock {
      guard source.trialLength != nil, source.headers != nil, source.trialRead == nil else { return }
      source.trialTransferExpiry = expires
      for reader in source.readers.allObjects where !reader.closed {
        guard case .renewing(let sent, _) = reader.state, sent == source.headers else { continue }
        reader.waitForTrial(.gone)
      }
      source.renewal = nil
      condition.broadcast()
    }
  }

  /// 主读取原位等待。辅助读取直接结束，不能清空主读取的共享字节或报告认证失败。
  private func waitForTrial(_ reason: TrialWait.Reason, retryAfter: Date? = nil) {
    guard readRole == PlaybackSourceSample.protectedRead else {
      closed = true
      stop()
      return
    }
    retriedAuthorization = false
    recovery = Recovery()
    reconnecting = false
    waiting = TrialWait(reason: reason, offset: position, previous: waiting)
    let now = Date()
    state = .waitingForTrial(until: max(now.addingTimeInterval(0.25), retryAfter ?? now.addingTimeInterval(1)))
  }

  /// 当前已收下的字节仍有效。所有游标在耗尽自己的缓冲后改读同一个已确认的整理文件。
  func useTrialFile(_ read: @escaping TrialRead) {
    condition.withLock {
      guard source.trialLength != nil, source.headers != nil, source.trialRead == nil else { return }
      source.trialRead = read
      source.trialTransferExpiry = nil
      source.window = nil
      source.renewal = nil
      for reader in source.readers.allObjects where !reader.closed {
        if case .cancelled = reader.state { continue }
        reader.task?.cancel()
        reader.state = .idle
        reader.suspended = false
        reader.responseEnd = nil
        reader.sentHeaders = nil
        reader.reconnecting = false
      }
      condition.broadcast()
    }
  }

  func update(headers: [String: String], isReady: Bool = true, cookieVault: ResourceCookieVault? = nil) {
    condition.withLock {
      guard source.headers != nil else { return }
      let ready = isReady && !headers.isEmpty
      if source.headers != headers {
        source.trialTransferExpiry = nil
        // 撤销旧头时，正在等待换票的指针还得跟随新库的首次质询。
        if !ready, let wait = source.renewal, !wait.finished { wait.active = false }
        else { source.renewal = nil }
      }
      if !isReady || source.headers != headers || source.cookieVault !== cookieVault {
        source.window = nil
      }
      source.headers = headers
      source.cookieVault = cookieVault
      source.isReady = ready
      condition.broadcast()
    }
  }

  func retire() {
    condition.withLock {
      source.window = nil
      source.headers = nil
      source.renewal = nil
      source.cookieVault = nil
      for reader in source.readers.allObjects { reader.stop() }
    }
  }

  func close() { condition.withLock { closed = true; stop() } }
  func cancel() { condition.withLock { stop() } }

  private func stop() {
    task?.cancel()
    if case .readingTrial(let read) = state { read.cancel() }
    if let check = rangeCheck {
      check.probe?.cancel()
      rangeCheck = nil
      if check.probe == nil { source.window = nil }
      length = nil
      seekable = true
      receivedData = false
    }
    let wait = authorizationWait
    waiting = nil
    state = .cancelled
    // 取消最后一个读取时解除等待。已经交付的失败仍供同一位置的其他探测复用。
    if let wait, source.renewal === wait, error == nil || !wait.finished,
      !source.readers.allObjects.contains(where: { $0.authorizationWait === wait })
    {
      source.renewal = nil
    }
    reconnecting = false
    sentHeaders = nil
    retriedAuthorization = false
    recovery = Recovery()
    buffer = Data()
    suspended = false
    responseEnd = nil
    condition.broadcast()
  }

  private func request(to url: URL, probingRange: Bool = false) -> URLRequest? {
    guard let headers = source.headers else { return nil }
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
    request.httpShouldHandleCookies = false
    request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
    if probingRange {
      // 只有不带请求头的 Emby STRM 直链使用补探，不修改主请求的认证快照。
      request.setValue("bytes=1-1", forHTTPHeaderField: "Range")
      return request
    }
    if sentHeaders != nil, MediaServerBaseURL.Origin(url) == MediaServerBaseURL.Origin(source.url) {
      sentHeaders = headers
      request.allHTTPHeaderFields = headers
      if let vault = source.cookieVault {
        request.setValue(vault.cookieHeader(for: url), forHTTPHeaderField: "Cookie")
      }
    } else {
      sentHeaders = nil
      // 网关签发的直链可能绑定 User-Agent。跳出原站只沿用这个公开标识。
      if let agent = headers.first(where: { $0.key.lowercased() == "user-agent" })?.value {
        request.setValue(agent, forHTTPHeaderField: "User-Agent")
      }
    }
    // 首次探测的重定向和凭据续期沿用同一范围。拿到文件长度后，回到开头也按正常播放读取。
    let bounded = source.strmPolicy != nil && !receivedData && recovery.attempts > 0 ? !boundsInitialFetch : boundsInitialFetch
    let range: String
    if let trialLength = source.trialLength {
      guard position < trialLength else { return nil }
      // 插件单次最多返回 4 MiB。显式限定区间，避免代理或暂停留下开放式连接。
      let last = min(position + Self.trialRangeBytes, trialLength) - 1
      range = "bytes=\(position)-\(last)"
    } else if bounded && position == 0 && length == nil {
      range = "bytes=0-\(Self.resumedHeadBytes - 1)"
    } else if openingSTRM != nil, recovery.canRetryStartup, let length, length - position > Self.startupRangeBytes {
      // 解封装器跳过大附件后，按引擎的 32 MiB 窗口取首段；重连和正常播放沿用开放范围。
      range = "bytes=\(position)-\(position + Self.startupRangeBytes - 1)"
    } else {
      range = "bytes=\(position)-"
    }
    request.setValue(range, forHTTPHeaderField: "Range")
    return request
  }

  private func checkRangeSupport(_ response: HTTPURLResponse, task: URLSessionDataTask, policy: SourceOpenPolicy) {
    // 若首包超时已经触发过补探，第二次请求只用剩余预算。
    let deadline = recovery.attempts > 0
      ? recovery.deadline ?? Date() : Date().addingTimeInterval(policy.sizeProbeTimeout)
    guard deadline > Date(), response.expectedContentLength != 0,
      (response.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity"
    else { return }
    // 已有响应头，补探期间原流仍在接收；不能在预算耗尽后再重发一次首段。
    recovery = Recovery(attempts: 1, deadline: max(deadline, recovery.deadline ?? deadline))
    if let length, length > 0, length <= Self.resumedHeadBytes,
      task.originalRequest?.value(forHTTPHeaderField: "Range") == "bytes=0-\(Self.resumedHeadBytes - 1)",
      let window = source.window, window.length == nil, length <= window.capacity,
      window.accepts(response, length: length) {
      rangeCheck = RangeCheck(deadline: deadline, probe: nil)
      return
    }
    guard length != 1, let url = response.url, let request = request(to: url, probingRange: true) else { return }
    let probe = source.session.dataTask(with: request)
    rangeCheck = RangeCheck(deadline: deadline, probe: probe)
    if source.diagnostics != nil { traces[probe.taskIdentifier] = RequestTrace() }
    probe.delegate = self
    probe.resume()
  }

  private func finishRangeCheck(total: Int64? = nil) {
    guard let check = rangeCheck else { return }
    rangeCheck = nil
    check.probe?.cancel()
    if let total, total >= position + Int64(buffer.count), length == nil || length == total {
      length = total
      responseEnd = total
      seekable = true
    } else if check.probe == nil {
      source.window = nil
    }
    condition.broadcast()
  }

  private func reconnect(retryAfter: Date? = nil) -> Bool {
    let offset = position + Int64(buffer.count)
    guard (receivedData && seekable) || source.trialLength != nil, offset != length else { return false }
    if source.trialLength != nil, readRole == PlaybackSourceSample.protectedRead,
      receivedData || resumingTrial || source.trialRead != nil {
      // 从尚未收到的第一个字节续取。暂时失联不代表分片缺失，不能触发跳段。
      let now = Date()
      let retry = retryAfter ?? now
      guard retry.timeIntervalSince(now) <= 300 else { return false }
      // 网络错误没有提供新的文件状态，不能中断同一断点的整理交接或重置其时限。
      if let current = waiting, current.offset == offset,
        current.reason == .network || (source.trialRead == nil && current.reason.isRelocation) {
        waiting?.retryAfter = retryAfter
      } else {
        waiting = TrialWait(reason: .network, offset: offset, previous: waiting, retryAfter: retryAfter)
      }
      recovery.deadline = nil
      recovery.attempts += 1
      let backoff = DiscError.retryDelay(recovery.attempts).seconds
      state = .waitingForTrial(until: max(now.addingTimeInterval(backoff), retry))
      condition.broadcast()
      return true
    }
    guard let after = recovery.next(retryAfter: retryAfter) else { return false }
    state = .reconnecting(after: after)
    condition.broadcast()
    return true
  }

  /// 首次探测和后续读取都在这里等待。只有新的调用可以复用取消后的指针，正在等待的调用立即退出。
  private func readTrial(_ read: @escaping TrialRead, at offset: Int64) {
    state = .readingTrial(Task { [weak self] in
      let result: Result<Data, Error>
      do { result = .success(try await read(offset)) }
      catch { result = .failure(error) }
      guard let self else { return }
      condition.withLock {
        guard !Task.isCancelled, case .readingTrial = state else { return }
        state = .idle
        // MP 整理文件一次读取的重试用尽后，主播放仍能等原断点。校验失败或撤权立即停止。
        if case .failure(let error) = result, readRole == PlaybackSourceSample.protectedRead,
          DiscError.canRetryRead(error), reconnect() { return }
        guard case .success(let data) = result, !data.isEmpty, let length, data.count <= length - offset else {
          fail(.sourceOpenFailed)
          return
        }
        recovery = Recovery()
        receivedData = true
        waiting = nil
        bytesReceived += Int64(data.count)
        buffer = data
        condition.broadcast()
      }
    })
  }

  private func waitForInput(probing: Bool) -> Bool {
    if case .cancelled = state { state = .idle }
    var readDeadline: Date?
    while !closed, error == nil, let headers = source.headers {
      if let check = rangeCheck {
        if check.deadline <= Date() { finishRangeCheck() }
        else { condition.wait(until: check.deadline) }
        continue
      }
      if probing ? length != nil || !seekable : !buffer.isEmpty || position == length { return true }
      switch state {
      case .cancelled:
        return false
      case .readingTrial:
        condition.wait()
      case .reading(let task):
        // 从解封装器真正缺字节时开始计时。响应头、其他指针唤醒和已缓存的播放时间都不算新数据。
        var deadline = position == requestStart ? recovery.waitDeadline : nil
        if let policy = openingSTRM, receivedData {
          let limit = readDeadline ?? Date().addingTimeInterval(policy.firstByteTimeout)
          readDeadline = limit
          deadline = min(deadline ?? limit, limit)
        }
        if let deadline {
          if deadline <= Date() {
            traces[task.taskIdentifier]?.timedOut = true
            record(.completed, task: task, errorCode: NSURLErrorTimedOut)
            if let policy = source.strmPolicy, recovery.canRetryStartup,
              !receivedData || (openingSTRM != nil && seekable) {
              // 首次无响应时换一种 Range；已交付过数据时从未读位置续取一次。
              task.cancel()
              readDeadline = nil
              let retryDeadline = Date().addingTimeInterval(policy.sizeProbeTimeout)
              if receivedData { recovery.startupRetryDeadline = retryDeadline }
              else { recovery = Recovery(attempts: 1, deadline: retryDeadline) }
              state = .idle
            } else {
              fail(.sourceOpenFailed, domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
            }
          } else { condition.wait(until: deadline) }
        } else {
          condition.wait()
        }
      case .renewing(let sent, let renewal):
        // 断线重连中的认证沿用该次重连剩余的时间，不能到期后再发一个注定失败的 Range。
        let deadline = min(renewal?.deadline ?? .distantFuture, recovery.waitDeadline ?? .distantFuture)
        if deadline <= Date() {
          fail(.sourceRefused, code: 401)
        } else if source.isReady, sent != headers {
          state = .idle
        } else if let renewal {
          if renewal.finished { fail(.sourceRefused, code: 401) }
          else { condition.wait(until: deadline) }
        } else if let renew = source.refused {
          // 与下一次读取共用同一把锁，迟到的 401 可直接使用新头。若新头又被撤销，加入真正的续期。
          let wait = source.renewal.flatMap { $0.reusable(at: requestStart) ? $0 : nil }
            ?? AuthorizationWait(offset: requestStart, trial: source.trialLength != nil)
          source.renewal = wait
          wait.join(sent: sent, current: sent == headers, condition: condition, renew: renew)
          state = .renewing(sent: sent, wait)
        } else {
          fail(.sourceRefused, code: 401)
        }
      case .waitingForTrial(let date):
        if date > Date() { condition.wait(until: date) }
        else { state = .idle }
      case .reconnecting(let date):
        reconnecting = true
        // 先耗尽缓冲再开始计时，暂停播放期间无需建立新连接。
        if recovery.deadline == nil { recovery.deadline = Date().addingTimeInterval(Recovery.budget) }
        if date > Date() { condition.wait(until: date) }
        else { state = .idle }
      case .idle:
        if let read = source.trialRead {
          readTrial(read, at: position)
          continue
        }
        // 交接宽限只允许查整理记录。保留断点，等新请求头、整理文件或取消来唤醒。
        if let expiry = source.trialTransferExpiry, expiry <= Date() {
          waitForTrial(.gone)
          if !closed { condition.wait() }
          continue
        }
        // 先交付已收到的字节。新请求从下一个未读字节开始，包括服务端主动缩短 Range 的情形。
        requestStart = position
        responseEnd = nil
        sentHeaders = headers
        redirects = 0
        guard let request = request(to: source.url) else { return false }
        let next = source.session.dataTask(with: request)
        if !receivedData, let policy = source.strmPolicy, recovery.deadline == nil {
          recovery.deadline = Date().addingTimeInterval(policy.firstByteTimeout)
        }
        state = .reading(next)
        if source.diagnostics != nil { traces[next.taskIdentifier] = RequestTrace() }
        next.delegate = self
        next.resume()
      }
    }
    return false
  }

  func read(_ pointer: UnsafeMutablePointer<UInt8>?, size: Int32) -> Int32 {
    guard let pointer, size > 0 else { return -1 }
    condition.lock()
    defer { condition.unlock() }
    if case .cancelled = state { state = .idle }
    if case .idle = state, !closed, error == nil, buffer.isEmpty, let window = source.readableWindow,
      let count = window.read(at: position, into: pointer, size: Int(size)) {
      length = window.length
      receivedData = true
      position += Int64(count)
      return Int32(count)
    }
    guard waitForInput(probing: false) else { return -1 }
    if buffer.isEmpty { return 0 }
    let count = min(Int(size), buffer.count)
    buffer.copyBytes(to: pointer, count: count)
    advance(count)
    return Int32(count)
  }

  private func advance(_ count: Int) {
    position += Int64(count)
    buffer.removeFirst(count)
    if buffer.isEmpty { buffer = Data() }
    else if buffer.startIndex >= 4 << 20 { buffer = Data(buffer) }
    if suspended, buffer.count < 1 << 20 {
      suspended = false
      task?.resume()
    }
  }

  func seek(offset: Int64, whence: Int32) -> Int64 {
    condition.lock()
    defer { condition.unlock() }
    guard !closed, source.headers != nil, error == nil else { return -1 }
    if length == nil { length = source.readableWindow?.length }
    let mode = whence & ~0x20000 // AVSEEK_FORCE
    // 引擎在第一次读之前用 SEEK_SET(0) 探测能否拖动。服务端忽略 Range 时只能顺序读取。
    let needsSize = mode == 0x10000 || mode == SEEK_END || (mode == SEEK_SET && offset == 0)
    if rangeCheck != nil || (length == nil && seekable && needsSize) {
      guard waitForInput(probing: true) else { return -1 }
    }
    if mode == 0x10000 { return length ?? -1 }
    guard seekable else { return -1 }
    let base: Int64
    switch mode {
    case SEEK_SET: base = 0
    case SEEK_CUR: base = position
    case SEEK_END: base = length ?? 0
    default: return -1
    }
    let (next, overflow) = base.addingReportingOverflow(offset)
    guard !overflow, next >= 0, next <= (length ?? .max) else { return -1 }
    if next >= position, next - position <= buffer.count {
      advance(Int(next - position))
    } else {
      stop()
      position = next
    }
    return position
  }

  /// 在 condition 内从当前请求提取数值。一次跳转链共用请求编号，重试和换 Range 各自重新计时。
  private func record(
    _ phase: SourceNetworkDiagnostics.Phase, task: URLSessionTask, status: Int? = nil, errorCode: Int? = nil,
    metrics: URLSessionTaskTransactionMetrics? = nil
  ) {
    guard let trace = traces[task.taskIdentifier], let diagnostics = source.diagnostics else { return }
    if phase == .completed, errorCode == NSURLErrorCancelled, trace.status != nil || trace.timedOut { return }
    func milliseconds(_ start: Date?, _ end: Date?) -> Int? {
      guard let start, let end else { return nil }
      return Int(max(0, end.timeIntervalSince(start)) * 1_000)
    }
    let sample = PlaybackSourceSample(
      context: diagnostics.context, requestID: trace.id, role: readRole, phase: phase,
      elapsed: Int(trace.started.duration(to: .now).microseconds / 1_000),
      status: phase == .metrics ? (metrics?.response as? HTTPURLResponse)?.statusCode : status ?? trace.status,
      errorCode: errorCode, bytes: task.countOfBytesReceived,
      dns: milliseconds(metrics?.domainLookupStartDate, metrics?.domainLookupEndDate),
      connect: milliseconds(metrics?.connectStartDate, metrics?.connectEndDate),
      tls: milliseconds(metrics?.secureConnectionStartDate, metrics?.secureConnectionEndDate),
      response: milliseconds(metrics?.requestStartDate, metrics?.responseStartDate),
      reused: metrics?.isReusedConnection)
    diagnostics.record(sample)
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
    condition.withLock {
      for transaction in metrics.transactionMetrics {
        record(.metrics, task: task, metrics: transaction)
      }
    }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
    newRequest proposed: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void
  ) {
    let next = condition.withLock { () -> URLRequest? in
      let probingRange = task === rangeCheck?.probe
      let hops = probingRange ? rangeCheck?.redirects ?? 0 : redirects
      guard source.trialLength == nil, task === self.task || probingRange, hops < 8,
        RequestRedirectPolicy.redirectStatusCodes.contains(response.statusCode),
        let url = proposed.url, MediaServerBaseURL.httpURL(url.absoluteString) != nil,
        source.strmPolicy == nil || EmbyMediaSource.directSTRMURL(url.absoluteString) != nil,
        url.user == nil, url.password == nil,
        response.url?.scheme?.lowercased() != "https" || url.scheme?.lowercased() == "https" else { return nil }
      if probingRange { rangeCheck?.redirects += 1 }
      else { source.window = nil; redirects += 1 }
      record(.redirect, task: task, status: response.statusCode)
      return request(to: url, probingRange: probingRange)
    }
    completionHandler(next)
  }

  /// 即使代理在重连、跳转或拖动后才换了文件，也不能把另一版本的字节交给原解码器。
  private func acceptsFileSize(_ size: Int64) -> Bool {
    guard source.otherVersionSizes.contains(size) else { return true }
    source.window = nil
    error = PlaybackFailure(kind: PlaybackFailureMessage.versionMismatchKind, message: "文件大小与所选版本不符")
    stop()
    return false
  }

  private func validatedRange(_ http: HTTPURLResponse, startingAt start: Int64) -> (last: Int64, total: Int64)? {
    guard http.statusCode == 206, let range = http.value(forHTTPHeaderField: "Content-Range"),
      let fields = range.wholeMatch(of: /(?i:bytes) (\d+)-(\d+)\/(\d+)/),
      Int64(fields.1) == start, let last = Int64(fields.2), let total = Int64(fields.3),
      last >= start, last < total, length == nil || length == total,
      http.expectedContentLength < 0 || http.expectedContentLength == last - start + 1
    else { return nil }
    return (last, total)
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
  ) {
    let accepted = condition.withLock {
      let probingRange = dataTask === rangeCheck?.probe
      guard dataTask === task || probingRange else { return false }
      defer { condition.broadcast() }
      guard let http = response as? HTTPURLResponse else {
        if probingRange { finishRangeCheck() } else { fail(.sourceOpenFailed) }
        return false
      }
      if source.trialLength != nil, let reason = TrialWait.Reason(response: http) {
        // 已标识的缺块和搬移不是网关故障，不进入通用重试、告警或失败回调。
        traces[dataTask.taskIdentifier] = nil
        waitForTrial(reason, retryAfter: APIService.retryDate(http))
        return false
      }
      if http.statusCode == 401, source.trialTransferExpiry != nil, sentHeaders == source.headers {
        // 迟到的辅助请求也可能在续期已转入整理等待后才被拒绝。
        traces[dataTask.taskIdentifier] = nil
        waitForTrial(.gone)
        return false
      }
      traces[dataTask.taskIdentifier]?.status = http.statusCode
      record(.response, task: dataTask)
      if probingRange {
        guard let range = validatedRange(http, startingAt: 1),
          (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity"
        else { finishRangeCheck(); return false }
        rangeCheck?.total = range.total
        return true
      }
      switch http.statusCode {
      case 206:
        guard let (last, total) = validatedRange(http, startingAt: position),
          source.trialLength == nil || (last < min(position + Self.trialRangeBytes, total)
            && http.expectedContentLength == last - position + 1
            && (http.value(forHTTPHeaderField: "Content-Encoding") ?? "identity").lowercased() == "identity")
        else { fail(.sourceFabricatesRanges); return false }
        guard acceptsFileSize(total) else { return false }
        // 响应表示或授权发生变化后，本次载入不再填充，避免迟到的旧请求重新写入。
        let encoding = http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity"
        if let window = source.window,
          encoding != "identity" || !window.accepts(http, length: total)
            || (source.cookieVault != nil && dataTask.originalRequest?.value(forHTTPHeaderField: "Cookie") != window.cookie) {
          source.window = nil
        }
        length = total
        responseEnd = last + 1
      case 200 where position == 0 && source.trialLength == nil:
        guard acceptsFileSize(http.expectedContentLength) else { return false }
        let initial = !receivedData && length == nil
        if source.strmPolicy != nil, let length, http.expectedContentLength >= 0, length != http.expectedContentLength {
          fail(.sourceFabricatesRanges)
          return false
        }
        if http.expectedContentLength >= 0 || source.strmPolicy == nil {
          length = http.expectedContentLength < 0 ? nil : http.expectedContentLength
        }
        responseEnd = length
        if initial || source.strmPolicy == nil { seekable = false }
        if initial, let policy = source.strmPolicy { checkRangeSupport(http, task: dataTask, policy: policy) }
        if rangeCheck == nil || rangeCheck?.probe != nil { source.window = nil }
      case 200:
        fail(.sourceFabricatesRanges)
        return false
      default:
        // 试看认证结果由换票、交接或失败统一处理，辅助指针等待期间保留共享窗口。
        if source.trialLength == nil || http.statusCode != 401 { source.window = nil }
        let retryable = source.trialLength != nil ? TrialStream.canRetry(status: http.statusCode)
          : [502, 503, 504].contains(http.statusCode)
        if retryable, source.trialLength == nil || http.value(forHTTPHeaderField: "X-Trial-State") == nil,
          reconnect(retryAfter: APIService.retryDate(http)) {
          return false
        }
        if http.statusCode == 401, !retriedAuthorization, let sentHeaders, source.refused != nil, let url = http.url,
          MediaServerBaseURL.Origin(url) == MediaServerBaseURL.Origin(source.url) {
          // 旧请求迟到的 401 只重读，不挑战刚换好的凭据。重试仍被拒绝时交给播放器。
          // 试看换票有独立时限，不能被之前的网络重连截短。
          if source.trialLength != nil { recovery = Recovery() }
          retriedAuthorization = true
          state = .renewing(sent: sentHeaders, nil)
          return false
        }
        fail(http.statusCode == 429 ? .sourceRateLimited : .sourceRefused, code: http.statusCode)
        return false
      }
      return true
    }
    completionHandler(accepted ? .allow : .cancel)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    condition.withLock {
      if let check = rangeCheck, dataTask === check.probe {
        if !data.isEmpty { finishRangeCheck(total: check.deadline > Date() ? check.total : nil) }
        return
      }
      guard dataTask === task else { return }
      if let responseEnd, data.count > responseEnd - position - Int64(buffer.count) {
        fail(.sourceFabricatesRanges)
        return
      }
      if !data.isEmpty {
        recovery.startupRetryDeadline = nil
        if source.strmPolicy != nil, !reconnecting, position == requestStart, buffer.isEmpty {
          recovery = Recovery()
        }
        waiting = nil
        bytesReceived += Int64(data.count)
        if reconnecting { reconnecting = false }
        source.window?.append(data, at: position + Int64(buffer.count))
        receivedData = true
        retriedAuthorization = false
      }
      buffer.append(data)
      if let check = rangeCheck, check.probe == nil, source.window?.isComplete == true {
        finishRangeCheck(total: length)
      }
      if source.trialLength == nil, !suspended, buffer.count >= 4 << 20 {
        suspended = true
        dataTask.suspend()
      }
      condition.broadcast()
    }
  }

  func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
    condition.withLock {
      defer { traces.removeValue(forKey: task.taskIdentifier) }
      let code = (error as? URLError)?.errorCode
      if task === rangeCheck?.probe {
        record(.completed, task: task, errorCode: code)
        finishRangeCheck()
        return
      }
      guard task === self.task else {
        if code == NSURLErrorCancelled { record(.completed, task: task, errorCode: code) }
        return
      }
      let end = position + Int64(buffer.count)
      let truncated = responseEnd.map { end < $0 } ?? false
      if error != nil || truncated { record(.completed, task: task, errorCode: code) }
      state = .idle
      suspended = false
      // 短连接只交付几个字节时沿用原预算，避免无限断线重连。
      if end - requestStart >= 1 << 20 { recovery = Recovery() }
      let transient: Bool
      if let error { transient = APIError.networkError(error).isTemporary }
      else { transient = truncated }
      if transient, reconnect() { return }
      if let error = error as? URLError {
        fail(MediaServerHTTP.certificateErrors.contains(error.code) ? .sourceCertificateRejected : .sourceOpenFailed,
          domain: NSURLErrorDomain, code: error.errorCode)
      } else if error != nil || truncated {
        fail(.sourceOpenFailed)
      } else {
        recovery = Recovery()
        reconnecting = false
        if length == nil { length = end }
      }
      condition.broadcast()
    }
  }

  private func fail(_ kind: PlaybackErrorKind, domain: String? = nil, code: Int? = nil) {
    source.window = nil
    error = PlaybackFailure(kind: kind.rawValue, underlyingDomain: domain, underlyingCode: code, message: kind.rawValue)
    stop()
  }
}
