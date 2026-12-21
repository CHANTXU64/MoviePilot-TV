import Combine
import Foundation

extension MoviePilotServerConnection {
  /// 会话、同步约定与序号属于取流结果，同一连接可能先后或同时准备多个文件。
  @MainActor final class ProgressReports: PlaybackProgressReporting {
    nonisolated deinit {}
    private enum Mode: String { case session, userdata }
    private let mode: Mode
    private let client: MoviePilotMediaClient
    private let itemID: String
    private let sourceID: String?
    private let binding: PlaybackScope.Binding
    let sessionID: String
    private var sequence = 0
    private var authorization = UUID()
    private var writeConditions: AnyCancellable?
    @Published private var stopped = false

    var progressNotices: AnyPublisher<String?, Never> {
      $stopped.combineLatest(binding.$loss)
        .map { stopped, loss in
          if loss == .changed { return "账号绑定已变更，后续观看进度将不再保存" }
          return stopped || loss != nil ? "账号绑定已失效，后续观看进度将不再保存" : nil
        }
        .removeDuplicates()
        .eraseToAnyPublisher()
    }

    init?(client: MoviePilotMediaClient, info: MoviePilotStreamInfo, version: PlaybackVersion) {
      guard let mode = Mode(rawValue: info.progress_sync_mode ?? ""), !version.isExtra else { return nil }
      self.mode = mode
      self.client = client
      itemID = version.firstFileID
      sourceID = version.uniqueSourceID ?? info.media_source_id?.nilIfBlank
      sessionID = info.play_session_id?.nilIfBlank ?? UUID().uuidString
      binding = client.scope.binding(for: client.server)
      writeConditions = client.scope.apiService?.automaticWriteConditionsChanged.sink { [weak self] in
        guard let self, !self.hasWriteAccess else { return }
        self.authorization = UUID()
      }
    }

    private var hasWriteAccess: Bool {
      guard let api = client.scope.apiService else { return false }
      return api.session.canMaintainAccount
        && api.backendVersion.confirmedSupports(InAppPlaybackAvailability.moviePilotMinimumVersion)
    }

    var writeAuthorization: UUID? {
      guard !stopped, binding.loss == nil, hasWriteAccess, (try? client.validate()) != nil else { return nil }
      return authorization
    }

    func send(
      _ event: PlaybackReportEvent, progress: WatchProgress, isPaused: Bool, tracks: PlaybackTrackIndices
    ) async {
      guard let authorization = writeAuthorization, progress.itemID == itemID,
        let position = Self.milliseconds(progress.positionSeconds) else { return }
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
        let receipt: ApiResponse<ProgressReceipt> = try await write(
          "/mediaserver/progress", body: request, authorization: authorization)
        // MP 可能已经用服务器默认令牌重报。即使本次失败或仍显示 session，也不能继续写。
        if mode == .session, receipt.data?.needs_account_bind == true { stopped = true }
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
      guard event == .stopped, progress.completed, mode == .session, writeAuthorization == authorization, !binding.unbound,
        ["emby", "jellyfin", "plex"].contains(client.server.type.lowercased()) else { return }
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
    await reports.send(event, progress: progress, isPaused: isPaused, tracks: tracks)
  }

  func finish(_ ending: PlaybackEnd) async {
    guard case .withProgress(let reports) = ending.stream.reporting, let progress = ending.progress else { return }
    await reports.send(.stopped, progress: progress, isPaused: true, tracks: ending.tracks)
  }

  func saveProgress(_ stream: PreparedStream, progress: WatchProgress, tracks: PlaybackTrackIndices) async {
    guard case .withProgress(let reports) = stream.reporting else { return }
    await reports.send(.progress(.pause), progress: progress, isPaused: true, tracks: tracks)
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
    let reported, needs_account_bind: Bool?
    let play_session_id: String?
  }

  func markPlayed(authorization: UUID) async throws {
    struct Played: Encodable {
      let server, item_id: String
      let played: Bool
    }
    let result: ApiResponse<Bool> = try await write(
      "/mediaserver/played", body: Played(server: client.server.name, item_id: itemID, played: true),
      authorization: authorization, requiresBinding: true)
    guard result.success == true, result.data == true else { throw APIError.invalidResponse("已看状态未确认") }
  }

  /// 背景写入不触发主动补核，也不能自动重发。保留失败回执里的绑定信息。
  private func write<Body: Encodable, Result: Decodable>(
    _ path: String, body: Body, authorization: UUID, requiresBinding: Bool = false
  ) async throws -> ApiResponse<Result> {
    try await SessionOperation.$isBackground.withValue(true) {
      try await client.scope.withAPI { api in
        let data = try await api.bearerRequest(
          semantics: .mutation(method: "POST"), body: JSONEncoder().encode(body), timeoutInterval: 15
        ) {
          guard writeAuthorization == authorization, !requiresBinding || !binding.unbound else { throw CancellationError() }
          return path
        }
        return try JSONDecoder().decode(ApiResponse<Result>.self, from: data)
      }
    }
  }
}
