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

  /// 面板收起或片尾查询期间，只有同一文件从优先季补齐为完整目录时才沿用原选择。
  func continuesSelection(_ selected: Self) -> Bool {
    if self == selected { return true }
    guard selected.directory.partial, !directory.partial, series == selected.series, id == selected.id,
      let previous = selected.file, let current = file else { return false }
    return ServerEpisodeIndex.matchesSummary(previous, current.keepingEpisodes(of: previous))
  }

  /// 播放中补读的目录是新快照。MP 摘要可以缺单集编号，但不能推翻已经确认的范围或编号。
  @MainActor func matchesPlaying(_ playing: ServerMediaItem, on connection: any MediaServerConnection) -> Bool {
    guard let listed = file, listed.hasFile, playing.hasFile, playing.id == id,
      playing.kind == .episode, playing.seriesID == nil || playing.seriesID == series.id else { return false }
    var fresh = connection.playbackDetail(listed, matching: playing)
    guard fresh.episodeNumberEnd == playing.episodeNumberEnd else { return false }
    if fresh.isEpisodeSummary, fresh.tmdbEpisodeID == nil, playing.tmdbEpisodeID != nil {
      fresh.supplementEpisode(from: playing)
    }
    return ServerEpisodeIndex.matchesDirectFile(playing, fresh, matchedEpisode: false)
  }

  /// 选择时的文件必须仍在当前播放连接上，详情缺字段时只继承本人清单的归属。
  @MainActor func verified(on connection: any MediaServerConnection, scope: PlaybackScope) async throws -> ServerMediaItem {
    guard connection.serverName == series.server.name, let listed = file, listed.hasFile else {
      throw PlaybackError.episodeUnavailable("这一集已变化，请刷新后重新选择")
    }
    do {
      guard let raw = try await connection.item(id: id, timeout: nil),
        ServerEpisodeIndex.matchesDirectFile(listed, connection.playbackDetail(raw, matching: listed), matchedEpisode: false)
      else { throw PlaybackError.notFound }
      if let proxy = connection as? MoviePilotServerConnection {
        return try await proxy.client.verifiedDetail(raw, for: listed, refreshing: false)
      }
      var result = raw
      result.keepEpisodeIdentity(from: listed)
      return result
    } catch PlaybackError.notFound {
      // 选版和起播共用同一复核入口。临时网络错误不作废目录，也不自动改播替换后的文件。
      scope.libraryEpisodeChanged(self)
      throw PlaybackError.episodeUnavailable("这一集已变化，请刷新后重新选择")
    }
  }

  @MainActor func prepare(
    on connection: any MediaServerConnection, read: PlaybackProgressRead, pick: EpisodeFilePick? = nil,
    switchPosition: Double? = nil
  ) async throws -> PreparedPlayback {
    let item = try await verified(on: connection, scope: read.scope)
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
