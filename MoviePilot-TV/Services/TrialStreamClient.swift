import Foundation

/// 只保留当前会话可用的资格和临时片源，不把播放票据写入下载回执。
@MainActor
final class TrialStreamClient {
  nonisolated deinit {}
  static let unavailableMessage = "暂时无法边下边播，仍会继续跟踪入库"

  enum Route: String {
    case capabilities, installed, status, open, handoff

    var endpoint: String {
      switch self {
      case .installed: "/plugin/?state=installed"
      // 老插件忽略未知查询参数。只有能在首帧前验证跳过的客户端才允许这项预测。
      case .status, .open: "/plugin/TrialStream/\(rawValue)?startup_skip=true"
      case .capabilities, .handoff: "/plugin/TrialStream/\(rawValue)"
      }
    }

    var semantics: RequestSemantics {
      switch self {
      case .capabilities, .installed: .read
      case .status, .handoff: .queryPost
      case .open: .mutation(method: "POST")
      }
    }
  }

  struct Target: Encodable, Hashable {
    let history_id: Int
    let subscription_id: Int
    let created_at: String
    let media_source: String
    let media_id: String
    let season: Int
    let episode: Int
    let episode_group: String?
    let downloader: String
    // 仅对声明支持季包的插件发送。旧接口拒绝额外字段。
    var season_packs: Bool? = nil
  }

  struct Offer: Identifiable, Equatable {
    let id = UUID()
    let key: String
    let target: Target
    let source: String
    let size: Int64
    let credential: UUID
    let snapshot: APIServiceSessionSnapshot
    var durationLimit: Int? = nil
  }

  struct Lease {
    let stream: TrialStream
    let sessionID: String
    let expires: Date
    let supportsHandoff: Bool
  }

  private struct Capabilities: Decodable {
    let plugin_version: String?
    let reason: String?
    let protocol_version: Int
    let enabled: Bool
    let eligible: Bool
    let downloaders: [String]
    let containers: [String]
    let season_packs: Bool?
  }

  struct Status: Decodable {
    let state: String
    let retry_after_s: Int
    let source_id: String?
    let size_bytes: Int64?
    let minimum_duration_s: Int?
    var completed_bytes: Int64? = nil
    var retryable: Bool? = nil
    var reason: String? = nil

    var filePercent: Double? {
      guard let size_bytes, size_bytes > 0, let completed_bytes, (0...size_bytes).contains(completed_bytes) else {
        return nil
      }
      return Double(completed_bytes) * 100 / Double(size_bytes)
    }

    func nextCheck(after now: Date) -> Date {
      let rejected = state == "unsupported" || state == "gone"
      if rejected && retryable == false { return .distantFuture }
      // 旧插件未区分临时读不到文件和永久不支持。降低频率继续确认，避免一次拒绝挡住整集。
      let delay = max(rejected && retryable == nil ? 15 : 1, min(30, retry_after_s))
      return now.addingTimeInterval(Double(delay))
    }

    // 只允许协议内的固定代号进入日志，不记录服务器原文、路径、下载标识或票据。
    private static let knownReasons: Set<String> = [
      "download_identity", "episode_receipt", "receipt_time", "history_missing", "task_owner",
      "append_identity", "append_ambiguous", "append_previous", "append_layout", "selection_version",
      "selection_ranges", "selection_missing", "selection_multiple", "pack_client", "downloader",
      "torrent_format", "torrent_size", "container", "file_path", "duplicate_path", "file_index",
      "file_order", "file_priority", "file_size", "piece_layout", "piece_size", "piece_count",
      "piece_hashes", "hash_count", "content_path", "content_root", "mount_path", "mount_configuration",
      "file_access", "task_time", "task_missing", "task_replaced", "layout_changed", "live_selection",
      "startup_probe", "shared_piece", "head_missing", "corrupt", "moving", "pending", "unavailable",
      "missing", "mismatch", "duration", "stalled", "availability", "sampling", "blocked", "fragmented",
      "buffering", "unsupported", "gone"
    ]

    func diagnostic(episodeMinutes: Int?) -> String {
      let code = reason.flatMap { Self.knownReasons.contains($0) ? $0 : nil } ?? "unspecified"
      switch state {
      case "startable": return fits(episodeMinutes: episodeMinutes) ? "startable" : "episode_duration"
      case "waiting": return "waiting / " + code
      case "gone", "unsupported": return state + " / " + code + (retryable == false ? "，停止轮询" : "，稍后重试")
      default: return "unknown_status"
      }
    }

    static func durationLimit(_ episodeMinutes: Int?) -> Int? {
      guard let episodeMinutes, (1...1440).contains(episodeMinutes) else { return nil }
      return episodeMinutes * 60
    }

    func fits(episodeMinutes: Int?) -> Bool {
      guard let minimum_duration_s, minimum_duration_s >= 0 else { return false }
      // 单集资料可能四舍五入。只能让插件的预测更保守，不能用元数据提前放行。
      return minimum_duration_s <= (Self.durationLimit(episodeMinutes) ?? Int.max)
    }
  }

  private struct Open: Encodable {
    let target: Target
    let source_id: String
    let request_id: String
    let session_id: String?
    let duration_limit_s: Int?
  }

  private struct Receipt: Decodable {
    let handoff: Bool?
    let source_id: String
    let session_id: String
    let size_bytes: Int64
    let video_stream_index: Int?
    let expires_at: Int64
    let ticket: String
  }

  enum Detection: Equatable {
    case checking, unknown, oldServer, administrator, unsupported, install, upgrade, configuration
    case available([String], seasonPacks: Bool = false)

    var title: String {
      switch self {
      case .checking: "正在检测"
      case .available: "已开启"
      case .unknown: "暂时没检测到"
      default: "未开启"
      }
    }

    var detail: String {
      switch self {
      case .checking: "正在检测 MoviePilot 和「边下边播」插件。"
      case .unknown: "暂时没检测到，请检查网络后按一下重试。"
      case .oldServer: "需要将 MoviePilot 升级到 3.4.1 或更高版本。"
      case .administrator: "需要使用 MoviePilot 管理员账号。"
      case .unsupported: "请使用「边下边播」插件支持的 MoviePilot 标准版。"
      case .install: "请在 MoviePilot 安装并启用「边下边播」插件。"
      case .upgrade: "请将 MoviePilot 的「边下边播」插件升级到 0.1.9 或更高版本。"
      case .configuration: "请打开 MoviePilot 的「边下边播」插件，按提示设置 qBittorrent 和目录映射。"
      case .available(_, let packs):
        "仅限自己新发起的 qBittorrent 单集试看。" + (packs ? "支持季包内单集。向原任务追加一集需要插件 0.1.13 或更高版本。" : "季包内单集需要插件 0.1.12 或更高版本。")
          + "预计下载跟得上时可提前播放。小段缺失会自动跳过，缺失较多时等待下载。"
      }
    }
  }

  private struct Installed: Decodable {
    let id: String
    let is_enabled: Bool?
    let plugin_version: String?
  }

  private var retryAfter: [Target: Date] = [:]
  private var lastDiagnostic: [Target: String] = [:]

  private func report(_ message: String, target: Target) {
    guard lastDiagnostic[target] != message else { return }
    lastDiagnostic[target] = message
    Logger.info("[边下边播] S\(target.season)E\(target.episode) \(message)")
  }
  private var requests: [String: Task<Void, Never>] = [:]
  private var generation = UUID()

  static func restriction(_ api: APIService) -> Detection? {
    guard api.isValid, api.session.canMaintainAccount, api.backendVersion.lastConfirmedForCredential != nil,
      let settings = api.settings else { return .unknown }
    guard api.backendVersion.supportsReadScope(since: "3.4.1") else { return .oldServer }
    guard api.canRequestSuperUserEndpoints else { return .administrator }
    return settings.edition == .standard ? nil : .unsupported
  }

  static func eligible(_ api: APIService) -> Bool { restriction(api) == nil }

  func reset(keepingUnsupported: Bool = false) {
    generation = UUID()
    lastDiagnostic.removeAll()
    retryAfter = keepingUnsupported ? retryAfter.filter { $0.value == .distantFuture } : [:]
    for task in requests.values { task.cancel() }
    requests.removeAll()
  }

  static func capability(_ data: Data) throws -> Detection {
    let caps = try JSONDecoder().decode(Capabilities.self, from: data)
    guard BackendVersion(caps.plugin_version).confirmedSupports("0.1.9") else { return .upgrade }
    guard caps.protocol_version == 1 else { return .unknown }
    if caps.reason == "unsupported" { return .unsupported }
    if caps.reason == "configuration" { return .configuration }
    guard caps.enabled else { return .install }
    guard caps.eligible, !caps.downloaders.isEmpty,
      !Set(caps.containers).isDisjoint(with: ["mp4", "mkv"]) else { return .unknown }
    return .available(caps.downloaders, seasonPacks: caps.season_packs == true)
  }

  /// nil 表示请求暂时失败，或账号、版本还在核实，没有新结论。
  static func detect(_ api: APIService, credential: UUID) async -> Detection? {
    if let reason = restriction(api) { return reason == .unknown ? nil : reason }
    do {
      do {
        return try capability(await api.trialPluginRequest(.capabilities, credential: credential))
      } catch APIError.httpStatus(404, _, _) {
        // 反代或插件加载异常也可能返回 404。只在实时安装清单能佐证时提示安装。
        let data = try await api.trialPluginRequest(.installed, credential: credential)
        let plugins = try JSONDecoder().decode([Installed].self, from: data)
        guard let plugin = plugins.first(where: { $0.id == "TrialStream" }),
          plugin.is_enabled != false else { return .install }
        let version = BackendVersion(plugin.plugin_version)
        if version.confirmed != nil, !version.confirmedSupports("0.1.9") { return .upgrade }
        // 服务器刚重启时，已启用的插件可能还没载入。
        return nil
      }
    } catch let error as APIError where error.isTemporary { return nil }
    catch { return .unknown }
  }

  func poll(
    _ api: APIService, key: String, target: Target, episodeMinutes: Int?, checkedAt: Date,
    update: @escaping @MainActor (Offer?, Status?) -> Void
  ) {
    guard requests[key] == nil, retryAfter[target] ?? .distantPast <= checkedAt else { return }
    let current = api.session.credentialID
    let epoch = generation
    requests[key] = Task { [weak self] in
      guard let self else { return }
      defer { if generation == epoch { requests[key] = nil } }
      do {
        // 偶尔一次超时或断线不撤下入口。入口另有有效期，连续失败时会自行过期。
        let body = try JSONEncoder().encode(target)
        let data = try await TrialStream.retry(for: 10) { timeout in
          try await api.trialPluginRequest(.status, body: body, credential: current, timeout: timeout)
        }
        guard generation == epoch, !Task.isCancelled else { return }
        let status = try JSONDecoder().decode(Status.self, from: data)
        retryAfter[target] = status.nextCheck(after: checkedAt)
        report(status.diagnostic(episodeMinutes: episodeMinutes), target: target)
        guard status.state == "startable", status.fits(episodeMinutes: episodeMinutes),
          let source = status.source_id, !source.isEmpty,
          let size = status.size_bytes, size > 0 else {
          update(nil, status.state == "waiting" || status.state == "startable" ? status : nil)
          return
        }
        update(Offer(key: key, target: target, source: source, size: size,
          credential: current, snapshot: api.sessionSnapshot(), durationLimit: Status.durationLimit(episodeMinutes)), status)
      } catch {
        guard generation == epoch, !Task.isCancelled else { return }
        retryAfter[target] = checkedAt.addingTimeInterval(10)
        if case APIError.httpStatus(let code, _, _) = error {
          report("查询失败 HTTP \(code)", target: target)
        } else {
          report(error is DecodingError ? "状态响应格式异常" : "查询失败，稍后重试", target: target)
        }
        update(nil, nil)
      }
    }
  }

  static func open(_ api: APIService, offer: Offer, renewing previous: Lease? = nil) async throws -> Lease {
    guard api.isSessionUnchanged(from: offer.snapshot) else { throw CancellationError() }
    let request = Open(target: offer.target, source_id: offer.source, request_id: UUID().uuidString,
      session_id: previous?.sessionID, duration_limit_s: previous == nil ? offer.durationLimit : nil)
    // 响应丢失时服务端可能已换票。整轮重试复用同一请求编号和会话，不再生成新票。
    let body = try JSONEncoder().encode(request)
    let data: Data
    if let previous {
      data = try await TrialStream.retry(for: min(TrialStream.renewalLead, previous.expires.timeIntervalSinceNow)) { timeout in
        try await withPlaybackCredential(api, offer) { credential in
          try await api.trialPluginRequest(.open, body: body, credential: credential, timeout: timeout)
        }
      }
    } else {
      // 只有明确标记为预测暂未通过且尚未签票的 409 才重试。失效的片源和其他拒绝立即退出。
      let deadline = ContinuousClock.now.advanced(by: .seconds(6))
      while true {
        try Task.checkCancellation()
        guard api.isSessionUnchanged(from: offer.snapshot) else { throw CancellationError() }
        let remaining = ContinuousClock.now.duration(to: deadline).seconds
        guard remaining > 0 else { throw URLError(.timedOut) }
        do {
          data = try await api.trialPluginRequest(.open, body: body, credential: offer.credential, timeout: min(5, remaining))
          break
        } catch APIError.httpStatus(409, _, let after?) {
          let delay = max(1, after.timeIntervalSinceNow)
          guard delay < ContinuousClock.now.duration(to: deadline).seconds else { throw URLError(.timedOut) }
          try await Task.sleep(for: .seconds(delay))
        }
      }
    }
    let receipt = try JSONDecoder().decode(Receipt.self, from: data)
    let expires = Date(timeIntervalSince1970: Double(receipt.expires_at))
    guard receipt.source_id == offer.source, !receipt.session_id.isEmpty, receipt.size_bytes == offer.size,
      previous == nil || (previous?.sessionID == receipt.session_id
        && previous?.stream.videoStreamIndex == receipt.video_stream_index),
      expires.timeIntervalSinceNow > 5, api.isSessionUnchanged(from: offer.snapshot),
      let url = URL(string: api.baseURL + "/api/v1/plugin/TrialStream"),
      let stream = TrialStream(endpoint: url, sourceID: offer.source, ticket: receipt.ticket,
        size: offer.size, videoStreamIndex: receipt.video_stream_index) else { throw URLError(.badServerResponse) }
    return Lease(stream: stream, sessionID: receipt.session_id, expires: expires,
      supportsHandoff: receipt.handoff == true)
  }

  /// 播放期间每次发请求和交付数据前核对。同账号自动续期后要重新核实账号和版本，这时按暂时断线等待。
  static func checkPlaying(_ api: APIService, _ offer: Offer) throws {
    guard api.isSessionUnchanged(from: offer.snapshot) else { throw CancellationError() }
    switch restriction(api) {
    case nil: return
    case .unknown?: throw DiscError.interrupted
    default: throw CancellationError()
    }
  }

  /// 续票和整理后的文件读取都可能跨过同账号自动续期。旧请求回来的时候，
  /// 新凭据可能已经核实完成。仅重试旧凭据的取消或认证失败，不掩盖校验错误。
  private static func withPlaybackCredential<T>(_ api: APIService, _ offer: Offer,
    request: (UUID) async throws -> T) async throws -> T {
    try Task.checkCancellation()
    try checkPlaying(api, offer)
    let credential = api.session.credentialID
    do {
      let result = try await request(credential)
      try Task.checkCancellation()
      try checkPlaying(api, offer)
      return result
    } catch {
      try Task.checkCancellation()
      guard error is CancellationError || (error as? URLError)?.code == .cancelled
        || (error as? DiscError) == .http(401) else { throw error }
      try checkPlaying(api, offer)
      guard api.session.credentialID != credential else { throw error }
      throw DiscError.interrupted
    }
  }

  static func handoff(_ api: APIService, offer: Offer, lease: Lease,
    at offset: Int64) async throws -> ProtectedVideoReader.TrialRead? {
    struct Query: Encodable {
      let target: Target
      let source_id: String
      let session_id: String
    }
    guard lease.supportsHandoff else { throw CancellationError() }
    let query = Query(target: offer.target, source_id: offer.source, session_id: lease.sessionID)
    let data = try await withPlaybackCredential(api, offer) { credential in
      try await api.trialPluginRequest(.handoff, body: JSONEncoder().encode(query), credential: credential)
    }
    guard let file = try await TrialFile.decode(data, source: offer.source, session: lease.sessionID, size: offer.size)
    else { return nil }
    try Task.checkCancellation()
    try checkPlaying(api, offer)
    let read: ProtectedVideoReader.TrialRead = { [weak api] offset in
      guard let api else { throw CancellationError() }
      try checkPlaying(api, offer)
      let data = try await file.read(at: offset) { range in
        try await DiscError.readingDisc(window: .seconds(10)) {
          try await withPlaybackCredential(api, offer) { credential in
            try await api.readTrialRange(file, range: range, credential: credential)
          }
        }
      }
      try Task.checkCancellation()
      try checkPlaying(api, offer)
      return data
    }
    // 先读断点所在分片并校验。原下载读取器在这期间仍能从临时搬移中自行恢复。
    var first: Data?
    do {
      first = try await read(offset)
    } catch DiscError.http(404), DiscError.http(500), DiscError.downloadRejected {
      // MP 3.4.1 把尚不可见的本地路径交给 FileResponse 时也可能返回 500。
      // 只在交接前等下一次检查，和等待整理记录共用时限。
      return nil
    }
    return { [weak api] next in
      try Task.checkCancellation()
      guard let api else { throw CancellationError() }
      try checkPlaying(api, offer)
      if let data = first {
        first = nil
        if next >= offset, next - offset < data.count { return data.dropFirst(Int(next - offset)) }
      }
      return try await read(next)
    }
  }
}

/// 主读取的 401 和提前续期共享一项任务，重载或退出时不允许旧回调替换新票。
@MainActor
final class TrialTicketSession {
  nonisolated deinit {}
  private let api: APIService
  private let offer: TrialStreamClient.Offer
  private(set) var lease: TrialStreamClient.Lease
  private var request: Task<Void, Error>?
  private var stopped = false
  private var transfer = TransferBudget()

  /// 持续搬移最多等十分钟。其中只有三十秒可以处于没有 qB 搬移确认的状态。
  /// 在途请求和更换路径都不重新计时。暂停或还有画面时仍提前找整理记录。
  struct TransferBudget {
    private var last: ContinuousClock.Instant?
    private var total: Duration = .zero
    private var unconfirmed: Duration = .zero
    private var confirmed = false

    mutating func update(at now: ContinuousClock.Instant, waiting: Bool, moving: Bool) throws {
      if waiting, let last, now > last {
        let delta = last.duration(to: now)
        total += delta
        if !confirmed { unconfirmed += delta }
      }
      last = waiting ? now : nil
      confirmed = moving
      if total >= .seconds(600) || unconfirmed >= .seconds(30) {
        throw URLError(.fileDoesNotExist)
      }
    }
  }

  private func checkTransfer(_ playback: TrialPlayback, at now: ContinuousClock.Instant) throws {
    guard let reason = playback.relocation else {
      transfer = TransferBudget()
      return
    }
    try transfer.update(at: now, waiting: playback.waitingForTransfer, moving: reason == .qbMoving)
  }

  private func watchTransfer(_ playback: TrialPlayback, from start: ContinuousClock.Instant,
    at now: ContinuousClock.Instant) async throws {
    while !stopped {
      try await Task.sleep(for: .milliseconds(250))
      try checkTransfer(playback, at: now.advanced(by: start.duration(to: .now)))
      if playback.relocation == nil, request == nil { return }
    }
  }

  init(api: APIService, offer: TrialStreamClient.Offer, lease: TrialStreamClient.Lease) {
    self.api = api
    self.offer = offer
    self.lease = lease
  }

  func bind(_ playback: TrialPlayback) {
    playback.player.trialRenewal = { [weak self, weak playback] sent in
      guard let self, let playback, sent["X-Trial-Ticket"] == self.lease.stream.ticket else { return }
      if let retry = playback.renewalRetry, retry > .now { return }
      try? await self.refresh(playback)
    }
  }

  func refresh(_ playback: TrialPlayback) async throws {
    guard !stopped, playback.player.trialRead == nil else { throw CancellationError() }
    if let request {
      try await request.value
      return
    }
    // 原票过期后不能再续，也不能用它读数据。仅允许用 MP 登录身份核对已整理文件。
    if lease.supportsHandoff, lease.expires <= Date() {
      guard lease.expires.timeIntervalSinceNow > -45 else { throw URLError(.timedOut) }
      playback.deferRenewalForTransfer(expires: lease.expires)
      return
    }
    let operation = Task { @MainActor in
      do {
        let next = try await TrialStreamClient.open(api, offer: offer, renewing: lease)
        try Task.checkCancellation()
        try playback.renew(next.stream)
        lease = next
      } catch APIError.httpStatus(409, _, _) where lease.supportsHandoff {
        // 整理可能先于下一次 Range。原票仍有效时给整理记录一点落库时间。
        playback.deferRenewalForTransfer(expires: lease.expires)
      }
    }
    request = operation
    defer { request = nil }
    try await operation.value
  }

  /// 和原来的一秒续期检查共用生命周期。正常下载和普通缺块不查整理历史。
  func maintain(_ playback: TrialPlayback, now: ContinuousClock.Instant = .now) async throws {
    guard !stopped else { return }
    if !isVerifyingAccount { try TrialStreamClient.checkPlaying(api, offer) }
    guard playback.player.trialRead == nil else { return }
    let start = ContinuousClock.now
    let renew = lease.expires.timeIntervalSinceNow < TrialStream.renewalLead
      && (playback.renewalRetry.map({ $0 <= now }) ?? true)
    try checkTransfer(playback, at: now)
    guard !isVerifyingAccount, renew || playback.relocation != nil else { return }

    // 从续期开始到新文件校验完成共用一个时钟，期间暂停、恢复或 qB 搬移状态都可能变化。
    try await withThrowingTaskGroup(of: Void.self) { group in
      group.addTask { try await self.updateSource(playback, renew: renew, from: start, at: now) }
      group.addTask { try await self.watchTransfer(playback, from: start, at: now) }
      defer { group.cancelAll() }
      do {
        _ = try await group.next()
      } catch {
        // 读取器和提前续期共用的请求不属于任务组。交接超时时也要唤醒等待者。
        request?.cancel()
        throw error
      }
    }
  }

  /// 同账号自动续期后，新凭据核实前不能发请求，已有票据仍可继续读数据。
  private var isVerifyingAccount: Bool {
    api.isSessionUnchanged(from: offer.snapshot) && TrialStreamClient.restriction(api) == .unknown
  }

  private func updateSource(_ playback: TrialPlayback, renew: Bool, from start: ContinuousClock.Instant,
    at now: ContinuousClock.Instant) async throws {
    try Task.checkCancellation()
    if renew { try await refresh(playback) }
    try Task.checkCancellation()
    try checkTransfer(playback, at: now.advanced(by: start.duration(to: .now)))
    guard playback.relocation != nil else { return }
    let waiting = playback.transferOffset
    // 续期可能在暂停或仍有缓冲时先发现文件消失，优先探测下一次取流的位置。
    guard lease.supportsHandoff, let offset = waiting ?? playback.nextOffset else { return }
    func stillNeeded() -> Bool {
      guard !stopped, playback.player.trialRead == nil else { return false }
      if let current = playback.transferOffset { return current == offset }
      return playback.renewalRetry != nil && waiting == nil
    }
    do {
      let prepared = try await TrialStreamClient.handoff(api, offer: offer, lease: lease, at: offset)
      try Task.checkCancellation()
      guard let read = prepared, stillNeeded() else { return }
      try checkTransfer(playback, at: now.advanced(by: start.duration(to: .now)))
      try TrialStreamClient.checkPlaying(api, offer)
      playback.useTrialFile(read)
    } catch {
      try Task.checkCancellation()
      guard stillNeeded() else { return }
      if DiscError.canRetryRead(error) { return }
      throw error
    }
  }

  func cancel() {
    stopped = true
    request?.cancel()
  }
}
