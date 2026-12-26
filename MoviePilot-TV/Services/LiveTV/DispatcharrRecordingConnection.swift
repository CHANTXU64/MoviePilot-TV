import Foundation

/// 用点播播放器播放 Dispatcharr 录好的一个文件。没有其他版本，服务器也不记观看进度。
struct DispatcharrRecordingConnection: MediaServerConnection {
  let client: DispatcharrClient
  let file: ServerMediaItem

  let cacheIdentity = UUID()
  var serverName: String { "Dispatcharr" }
  var reportingIdentity: PlaybackReportingIdentity { .init(server: client.baseURL, userID: "") }
  var additionalPartsCache: AdditionalPartsCachePolicy { .independent }
  var filePreparation: PlaybackFilePreparation { .withContext }
  var capabilities: ConnectionCapabilities { [] }
  var usesUserData: Bool { false }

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
          version: version, reporting: .independent(sessionID: nil, capabilities: []),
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
  func finish(_ ending: PlaybackEnd) async {}
  func saveProgress(_ stream: PreparedStream, progress: WatchProgress, tracks: PlaybackTrackIndices) async {}
  func trickplayTileURL(itemID: String, width: Int, index: Int, mediaSourceID: String) -> URL? { nil }
}
