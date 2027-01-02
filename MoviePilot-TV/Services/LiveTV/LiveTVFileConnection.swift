import Foundation

/// 用点播播放器播放一个地址已知的节目：Dispatcharr 录好的文件，或频道的回看。没有其他版本。
struct LiveTVFileConnection: MediaServerConnection {
  let serverName: String
  let server: URL
  let file: ServerMediaItem
  let url: URL
  let headers: [String: String]
  var container: String?
  var isM3UReplay = false
  /// 看到哪里存在本机。nil 表示不记。
  var recordProgress: (@MainActor (WatchProgress) -> Void)?

  let cacheIdentity = UUID()
  var reportingIdentity: PlaybackReportingIdentity { .init(server: server, userID: "") }
  var additionalPartsCache: AdditionalPartsCachePolicy { .independent }
  var filePreparation: PlaybackFilePreparation { .withContext }
  var capabilities: ConnectionCapabilities { [] }

  func item(id: String, timeout: TimeInterval?) async throws -> ServerMediaItem? { id == file.id ? file : nil }
  func items(ids: [String], includingMediaSources: Bool) async throws -> [ServerMediaItem] {
    ids.contains(file.id) ? [file] : []
  }
  func searchItems(matching expected: LibraryItemExpectation, includingMediaSources: Bool) async throws -> ServerItemSearch {
    ServerItemSearch()
  }
  func episodes(seriesID: String) async throws -> ServerEpisodeRead { ServerEpisodeRead(items: []) }

  func playbackVersions(for item: ServerMediaItem, isPlayback: Bool) async throws -> PlaybackVersions {
    let source = ServerMediaSource(id: file.id, itemID: file.id, container: container, supportsDirectPlay: true)
    return PlaybackVersions(sources: [source]) { [serverName, url, headers, isM3UReplay, recordsProgress = recordProgress != nil] preference in
      let version = PlaybackVersion(
        item: item, sources: [source], choice: .init(index: 0, role: .regular, reason: .serverOrder),
        preference: preference, firstFile: .primary)
      return PlaybackSelection(version: version) {
        PreparedStream(
          version: version,
          reporting: .independent(sessionID: nil, capabilities: recordsProgress ? .writesProgress : []),
          primary: PlaybackRoute(
            payload: PlaybackPayload(media: .url(url), headers: headers, isM3UReplay: isM3UReplay), sourceDescription: serverName),
          fallbacks: [])
      }
    }
  }

  func report(
    _ event: PlaybackReportEvent, for stream: PreparedStream, position: PlaybackReportPosition,
    isPaused: Bool, tracks: PlaybackTrackIndices
  ) async throws {}
  func finish(_ ending: PlaybackEnd) async {
    if let progress = ending.progress { recordProgress?(progress) }
  }
  func saveProgress(_ stream: PreparedStream, progress: WatchProgress, tracks: PlaybackTrackIndices) async {
    recordProgress?(progress)
  }
  func trickplayTileURL(itemID: String, width: Int, index: Int, mediaSourceID: String) -> URL? { nil }
}

extension LiveTVFile {
  /// 地址里有起止时间，每次播放时现拼：正在播的节目能看到的长度一直在变。
  static func replay(of program: LiveTVProgram, on channel: LiveTVChannel, id: String) throws -> LiveTVFile {
    guard let replay = channel.replay, let url = replay.rule.url(for: program, liveURL: replay.url),
      MediaServerBaseURL.httpURL(url.absoluteString) != nil
    else {
      throw LiveTVSourceError.notFound
    }
    let sameOrigin = MediaServerBaseURL.Origin(url) == MediaServerBaseURL.Origin(replay.url)
    let headers = sameOrigin ? replay.headers : replay.headers.filter { $0.key.lowercased() == "user-agent" }
    let item = ServerMediaItem(id: id, kind: .movie, name: program.title, overview: program.overview)
    return LiveTVFile(
      connection: LiveTVFileConnection(
        serverName: channel.name, server: url, file: item, url: url, headers: headers, isM3UReplay: true),
      item: item)
  }
}
