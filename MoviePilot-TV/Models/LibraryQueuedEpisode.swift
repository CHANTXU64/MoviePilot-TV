import Foundation

/// 一次队列只采用一种集目录，TMDB 的试看、订阅和剧集组不会接收到服务器编号。
nonisolated enum PlaybackEpisodeContext: Equatable, Sendable {
  case moviePilot(QueuedEpisode)
  case library(LibraryQueuedEpisode)
}

nonisolated struct LibraryQueuedEpisode: Equatable, Sendable {
  let directory: LibraryEpisodeDirectory
  let id: String
  var series: LibrarySeries { directory.series }
  var file: ServerMediaItem? { directory.file(id) }

  func matches(_ current: ServerMediaItem, playingOn connection: (any MediaServerConnection)? = nil) -> Bool {
    guard let listed = file, listed.hasFile, current.hasFile, current.id == id,
      current.kind == .episode, current.seriesID == nil || current.seriesID == series.id else { return false }
    // 续播和片尾刷新时，MP 目录比正在播的文件更新。只在核对时忽略新补的范围，找下一集仍用完整目录。
    if connection is MoviePilotServerConnection {
      return ServerEpisodeIndex.matchesDirectFile(listed.keepingEpisodes(of: current), current, matchedEpisode: false)
    }
    return ServerEpisodeIndex.matchesDirectFile(listed, current.keepingEpisodes(of: listed), matchedEpisode: false)
  }

  /// 选择时的文件必须仍在当前播放连接上，详情缺字段时只继承本人清单的归属。
  @MainActor func verified(on connection: any MediaServerConnection) async throws -> ServerMediaItem {
    guard connection.serverName == series.server.name, let listed = file, listed.hasFile,
      let raw = try await connection.item(id: id, timeout: nil), matches(raw) else {
      throw PlaybackError.episodeUnavailable("这一集已变化，请刷新后重新选择")
    }
    if let proxy = connection as? MoviePilotServerConnection {
      return try await proxy.client.verifiedDetail(raw, for: listed, refreshing: false)
    }
    var result = raw
    result.keepEpisodeIdentity(from: listed)
    return result
  }

  @MainActor func prepare(
    on connection: any MediaServerConnection, read: PlaybackProgressRead, pick: EpisodeFilePick? = nil,
    switchPosition: Double? = nil
  ) async throws -> PreparedPlayback {
    let item = try await verified(on: connection)
    let file = ServerFileRef(server: connection.serverName, itemID: id)
    guard pick == nil || pick?.file == file else { throw PlaybackError.notFound }
    var plan = try await PlaybackPreparation.prepare(
      item, on: connection, read: read, preferredSourceID: pick?.versionID(for: file))
    plan.pick = pick
    let transition = switchPosition.map {
      PlaybackTransition.switchingItem(to: plan.selection.version, position: $0)
    } ?? .resume
    var result = try await plan.prepareStream(using: read, for: transition)
    guard result.item.id == id else { throw PlaybackError.notFound }
    result.queueContext = .library(self)
    result.playbackDestination = series.server.destination
    return result
  }
}
