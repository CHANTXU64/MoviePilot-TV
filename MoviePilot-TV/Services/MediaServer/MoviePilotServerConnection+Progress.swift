import Combine
import Foundation

extension MoviePilotMediaClient {
  var canWriteLocalProgress: Bool {
    guard server.isMoviePilotLocal, let api = scope.apiService else { return false }
    return api.supportsLocalMediaServer && api.session.canMaintainAccount
      && api.backendVersion.confirmedSupports(APIService.localMediaServerMinimumVersion)
  }
}

extension MoviePilotServerConnection {
  /// 会话、同步约定与序号属于取流结果，同一连接可能先后或同时准备多个文件。
  @MainActor final class ProgressReports: PlaybackProgressReporting {
    nonisolated deinit {}
    private let client: MoviePilotMediaClient
    private let itemID: String
    private let sourceID: String?
    private let binding: PlaybackScope.Binding
    private var resumedAt: ContinuousClock.Instant?
    let sessionID: String
    let hasServerSession: Bool
    private let canRetryStop: Bool
    private var sequence = 0
    private var authorization = UUID()
    private var writeConditions: AnyCancellable?
    private enum StopReason { case invalid, unconfirmed, localSession }
    @Published private var stopped: StopReason?

    var progressNotices: AnyPublisher<String?, Never> {
      $stopped.combineLatest(binding.$loss)
        .map { stopped, loss in
          if stopped == .localSession { return "本地媒体库无法继续保存本次观看进度" }
          if loss == .changed { return "账号绑定已变更，后续观看进度将不再保存" }
          if stopped == .unconfirmed, loss == nil { return "无法确认媒体服务器账号绑定，后续观看进度将不再保存" }
          return stopped != nil || loss != nil ? "账号绑定已失效，后续观看进度将不再保存" : nil
        }
        .removeDuplicates()
        .eraseToAnyPublisher()
    }

    init(client: MoviePilotMediaClient, info: MoviePilotStreamInfo, version: PlaybackVersion) {
      self.client = client
      itemID = version.firstFileID
      sourceID = version.uniqueSourceID ?? info.media_source_id?.nilIfBlank
      let serverSession = info.play_session_id?.nilIfBlank
      hasServerSession = serverSession != nil
      // 外部服务器的 userdata 按条目覆盖位置，序号只能在同一次取流内去重。
      canRetryStop = serverSession != nil && (client.server.isMoviePilotLocal || info.progress_sync_mode == "session")
      sessionID = serverSession ?? UUID().uuidString
      binding = client.scope.binding(for: client.server)
      writeConditions = client.scope.apiService?.automaticWriteConditionsChanged.sink { [weak self] in
        guard let self, !self.hasWriteAccess else { return }
        self.authorization = UUID()
      }
    }

    private var hasWriteAccess: Bool {
      if client.server.isMoviePilotLocal { return hasServerSession && sourceID != nil && client.canWriteLocalProgress }
      guard let api = client.scope.apiService else { return false }
      return api.session.canMaintainAccount
        && api.backendVersion.confirmedSupports(InAppPlaybackAvailability.moviePilotMinimumVersion)
    }

    var writeAuthorization: UUID? {
      guard stopped == nil, binding.loss == nil, !client.requiresPersonalBinding || binding.hasKnownUser,
        hasWriteAccess, (try? client.validate()) != nil else { return nil }
      return authorization
    }

    func playbackResumed() {
      resumedAt = .now
    }

    private var needsBindingCheck: Bool {
      let latest = [resumedAt, client.scope.returnedToForegroundAt].compactMap { $0 }.max()
      return binding.needsCheck(after: latest)
    }

    /// 进度队列串行执行。恢复、结束和过期后的第一笔写入先核对绑定，旧流不能接管新绑定。
    private func verifyBinding(for event: PlaybackReportEvent, authorization: UUID) async -> Bool {
      guard client.requiresPersonalBinding else { return true }
      guard event == .stopped || needsBindingCheck else { return true }
      let status = await SessionOperation.$isBackground.withValue(true) {
        await client.scope.personalBindingStatus(for: client.server)
      }
      guard !Task.isCancelled, writeAuthorization == authorization else { return false }
      guard status?.hasKnownUser == true, client.scope.binding(for: client.server) === binding else {
        stopped = .unconfirmed
        return false
      }
      // 等待核对时可能再次恢复播放，较早发出的查询不能放行新一轮写入。
      return !needsBindingCheck
    }

    func send(
      _ event: PlaybackReportEvent, progress: WatchProgress, isPaused: Bool, tracks: PlaybackTrackIndices,
      ending: PlaybackEnd? = nil
    ) async {
      // `/played` 只接受绑定账号。没绑定时已到片尾就按片长上报，由 MP 记为看完。
      let marksByPosition = event == .stopped && progress.completed && client.requiresPersonalBinding && !binding.hasPersonalBinding
      guard let authorization = writeAuthorization, progress.itemID == itemID,
        let position = Self.milliseconds(marksByPosition ? progress.durationSeconds ?? progress.positionSeconds : progress.positionSeconds),
        await verifyBinding(for: event, authorization: authorization) else { return }
      let duration = progress.durationSeconds.flatMap(Self.milliseconds)
      sequence += 1
      let request = ProgressRequest(
        server: client.server.name, item_id: itemID, media_source_id: sourceID,
        play_session_id: sessionID, seq: sequence, event_name: event.name, state: event.state(isPaused: isPaused),
        is_paused: isPaused, position_ms: position, duration_ms: duration.flatMap { $0 > 0 ? $0 : nil },
        audio_stream_index: tracks.audio, subtitle_stream_index: tracks.subtitle,
        client_id: PlaybackDevice.id, device_name: "Apple TV", app_version: AppVersionInfo.currentAppVersion(),
        play_method: "DirectPlay")
      do {
        let credential = client.scope.apiService?.session.credentialID
        let receipt: ApiResponse<ProgressReceipt> = try await PlaybackEnd.write(ending: canRetryStop ? ending : nil) { retry in
          if retry {
            guard writeAuthorization == authorization,
              await verifyBinding(for: event, authorization: authorization),
              credential == client.scope.apiService?.session.credentialID, ending?.canRetry() == true
            else { throw CancellationError() }
          }
          return try await write("/mediaserver/progress", body: request, authorization: authorization)
        }
        if client.server.isMoviePilotLocal {
          // 新设备取流会替换当前会话。MP 仍可能返回 200，但已拒收旧会话的心跳。
          guard receipt.success == true, receipt.data?.mode == "userdata",
            receipt.data?.reported == true, receipt.data?.play_session_id == sessionID else {
            stopped = .localSession
            return
          }
          // MP 在接收 stopped 时自行判定完播。额外调用 played 会覆盖其他设备的新会话。
          return
        }
        // MP 可能已经用服务器默认令牌重报。即使本次失败或仍显示 session，也不能继续写。
        // 没绑定时回执一直带这个标记，只表示建议绑定。
        if binding.hasPersonalBinding, receipt.data?.needs_account_bind == true { stopped = .invalid }
        guard receipt.success == true, receipt.data?.reported == true,
          receipt.data?.play_session_id == nil || receipt.data?.play_session_id == sessionID else {
          Logger.warning("[Playback] 媒体服务器未确认本次进度上报")
          return
        }
      } catch is CancellationError {
        return
      } catch {
        Logger.warning("[Playback] 播放进度写入未确认")
        return
      }
      guard event == .stopped, progress.completed, writeAuthorization == authorization,
        client.requiresPersonalBinding, binding.hasPersonalBinding else { return }
      do {
        try await markPlayed(authorization: authorization)
      } catch is CancellationError {
      } catch APIError.confirmedForbidden {
        Logger.info("[Playback] 媒体服务器未授权标记已看")
      } catch {
        Logger.warning("[Playback] 标记已看未获确认")
      }
    }

    private nonisolated static func milliseconds(_ seconds: Double) -> Int? {
      guard seconds.isFinite, seconds >= 0 else { return nil }
      return Int(exactly: (seconds * 1000).rounded())
    }
  }

  func report(
    _ event: PlaybackReportEvent, for stream: PreparedStream, position: PlaybackReportPosition,
    isPaused: Bool, tracks: PlaybackTrackIndices
  ) async throws {
    guard case .withProgress(let reports) = stream.reporting, case .progress(let progress) = position else { return }
    await reports.send(event, progress: progress, isPaused: isPaused, tracks: tracks, ending: nil)
  }

  func finish(_ ending: PlaybackEnd) async {
    guard case .withProgress(let reports) = ending.stream.reporting, let progress = ending.progress else { return }
    await reports.send(.stopped, progress: progress, isPaused: true, tracks: ending.tracks, ending: ending)
  }

  func saveProgress(_ stream: PreparedStream, progress: WatchProgress, tracks: PlaybackTrackIndices) async {
    guard case .withProgress(let reports) = stream.reporting else { return }
    await reports.send(.progress(.pause), progress: progress, isPaused: true, tracks: tracks, ending: nil)
  }
}

private extension PlaybackReportEvent {
  var name: String {
    switch self {
    case .start: "Start"
    case .progress(let name): name.rawValue
    case .stopped: "Stop"
    }
  }

  func state(isPaused: Bool) -> String {
    switch self {
    case .start: "started"
    case .progress: isPaused ? "paused" : "playing"
    case .stopped: "stopped"
    }
  }
}

private extension MoviePilotServerConnection.ProgressReports {
  nonisolated struct ProgressRequest: Encodable {
    let server, item_id: String
    let media_source_id: String?
    let play_session_id: String
    let seq: Int
    let event_name, state: String
    let is_paused: Bool
    let position_ms: Int
    let duration_ms, audio_stream_index, subtitle_stream_index: Int?
    let client_id, device_name, app_version, play_method: String
  }

  nonisolated struct ProgressReceipt: Decodable {
    let mode: String?
    let reported, needs_account_bind: Bool?
    let play_session_id: String?
  }

  func markPlayed(authorization: UUID) async throws {
    let result: ApiResponse<Bool> = try await write(
      "/mediaserver/played", body: MediaPlayedRequest(server: client.server.name, item_id: itemID, played: true),
      authorization: authorization)
    guard result.success == true, result.data == true else { throw APIError.invalidResponse("已看状态未确认") }
  }

  /// 背景写入不触发主动补核。保留失败回执里的绑定信息。
  private func write<Body: Encodable, Result: Decodable>(
    _ path: String, body: Body, authorization: UUID
  ) async throws -> ApiResponse<Result> {
    try await SessionOperation.$isBackground.withValue(true) {
      try await client.scope.withAPI { api in
        let data = try await api.bearerRequest(
          semantics: .mutation(method: "POST"), body: JSONEncoder().encode(body), timeoutInterval: 15
        ) {
          guard writeAuthorization == authorization else { throw CancellationError() }
          return path
        }
        return try JSONDecoder().decode(ApiResponse<Result>.self, from: data)
      }
    }
  }
}
