import Foundation

/// 录像看到哪里。Dispatcharr 没有地方按人记，所以按 MoviePilot 账号存在本机。
@MainActor
struct DispatcharrWatchPositions {
  nonisolated struct Position: Codable, Sendable {
    let seconds: Double
    let duration: Double?

    var fraction: Double? { PlaybackResumePolicy.progressFraction(positionSeconds: seconds, durationSeconds: duration) }
  }

  let account: AccountDataScope
  /// 服务器地址。录像编号只在同一台服务器上有意义。
  let server: String

  private var saved: [String: [String: Position]] {
    account.decoded([String: [String: Position]].self, for: .liveTVRecordingPositions) ?? [:]
  }

  /// 按录像编号。只有能接着看的，刚开头和看完的不留。
  var all: [String: Position] { saved[server] ?? [:] }

  func record(_ progress: WatchProgress) {
    let seconds = progress.completed ? nil : PlaybackResumePolicy.resumePosition(
      positionSeconds: progress.positionSeconds, durationSeconds: progress.durationSeconds)
    var positions = all
    positions[progress.itemID] = seconds.map { Position(seconds: $0, duration: progress.durationSeconds) }
    save(positions, policy: .userIntent)
  }

  /// 服务器上已经没有的录像不再留着位置。
  func removeAll(except ids: Set<String>) {
    let positions = all
    let kept = positions.filter { ids.contains($0.key) }
    if kept.count < positions.count { save(kept, policy: .maintenance) }
  }

  private func save(_ positions: [String: Position], policy: AccountPreferenceWritePolicy) {
    var saved = saved
    saved[server] = positions.isEmpty ? nil : positions
    account.save(saved, for: .liveTVRecordingPositions, policy: policy)
  }
}

/// 用点播播放器播放 Dispatcharr 录好的一个文件，没有其他版本。
struct DispatcharrRecordingConnection: MediaServerConnection {
  let client: DispatcharrClient
  let file: ServerMediaItem
  let positions: DispatcharrWatchPositions

  let cacheIdentity = UUID()
  var serverName: String { "Dispatcharr" }
  var reportingIdentity: PlaybackReportingIdentity { .init(server: client.baseURL, userID: "") }
  var additionalPartsCache: AdditionalPartsCachePolicy { .independent }
  var filePreparation: PlaybackFilePreparation { .withContext }
  var capabilities: ConnectionCapabilities { [] }

  func item(id: String, timeout: TimeInterval?) async throws -> ServerMediaItem? { id == file.id ? file : nil }
  func items(ids: [String]) async throws -> [ServerMediaItem] { ids.contains(file.id) ? [file] : [] }
  func items(matching expected: LibraryItemExpectation, includingMediaSources: Bool) async throws -> [ServerMediaItem] { [] }
  func episodes(seriesID: String) async throws -> [ServerMediaItem] { [] }

  func playbackVersions(for item: ServerMediaItem, isPlayback: Bool) async throws -> PlaybackVersions {
    let url = try client.url("api/channels/recordings/\(file.id)/file/")
    let source = ServerMediaSource(id: file.id, itemID: file.id, container: "mkv", supportsDirectPlay: true)
    return PlaybackVersions(sources: [source]) { [client] preference in
      let version = PlaybackVersion(
        item: item, sources: [source], choice: .init(index: 0, role: .regular, reason: .serverOrder),
        preference: preference, firstFile: .primary)
      return PlaybackSelection(version: version) {
        PreparedStream(
          version: version, reporting: .independent(sessionID: nil, capabilities: .writesProgress),
          primary: PlaybackRoute(
            payload: PlaybackPayload(media: .url(url), headers: client.authorizationHeaders),
            sourceDescription: "Dispatcharr"),
          fallbacks: [])
      }
    }
  }

  func report(
    _ event: PlaybackReportEvent, for stream: PreparedStream, position: PlaybackReportPosition,
    isPaused: Bool, tracks: PlaybackTrackIndices
  ) async throws {}
  func finish(_ ending: PlaybackEnd) async {
    if let progress = ending.progress { positions.record(progress) }
  }
  func saveProgress(_ stream: PreparedStream, progress: WatchProgress, tracks: PlaybackTrackIndices) async {
    positions.record(progress)
  }
  func trickplayTileURL(itemID: String, width: Int, index: Int, mediaSourceID: String) -> URL? { nil }
}
