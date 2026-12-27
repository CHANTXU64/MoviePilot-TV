import Foundation

/// 只对本人的指定单集核对旁车，不根据片名、整理记录或共享电影库猜测剧集文件。
enum EpisodeNFO {
  nonisolated static func eligible(_ item: ServerMediaItem) -> Bool {
    item.kind == .episode && item.hasFile && !item.hasMultipleParts && !item.isEpisodeSummary
      && item.seriesID?.nilIfBlank != nil && item.tmdbEpisodeID == nil
      && item.seasonNumber != nil && item.episodeNumber != nil
      && (item.episodeNumberEnd == nil || item.episodeNumberEnd == item.episodeNumber)
      && DiscPath(item.path) != nil
  }

  nonisolated static func matches(_ nfo: LocalNFO, file: ServerMediaItem, series: Int, target: MoviePilotEpisode) -> Bool {
    guard eligible(file), let id = target.tmdbEpisodeID, id > 0, id != series,
      nfo.ids["tmdb"] == String(id), nfo.season == nil || nfo.season == file.seasonNumber,
      nfo.episode == nil || nfo.episode == file.episodeNumber,
      file.externalIDs.allSatisfy({ nfo.ids[$0.key] == nil || nfo.ids[$0.key] == $0.value })
    else { return false }
    for date in [file.premiereDate, nfo.aired] {
      if case .differs = AirDateCheck.compare(server: date, moviePilot: target.airDate) { return false }
    }
    return true
  }

  /// 同一目录有同名不同扩展名的多个视频时，旁车的归属不明确。
  nonisolated static func sidecar(for path: DiscPath, in entries: [String: DiscFileItem]) -> DiscFileItem? {
    let formats: Set<String> = ["mkv", "mp4", "m4v", "avi", "mov", "ts", "m2ts", "webm", "mpg", "mpeg", "wmv", "flv", "strm", "iso"]
    let stem = (path.name as NSString).deletingPathExtension
    let ext = (path.name as NSString).pathExtension.lowercased()
    guard !stem.isEmpty, !["tvshow", "season", "movie", "index"].contains(stem.lowercased()),
      formats.contains(ext), ext != "strm", ext != "iso",
      let video = entries[path.name.lowercased()], video.isReadable, DiscPath(video.path) == path,
      let file = entries[stem.lowercased() + ".nfo"], file.isReadable, let size = file.size, size <= LocalNFO.limit,
      (file.name as NSString).deletingPathExtension.utf8.elementsEqual(stem.utf8)
    else { return nil }
    for other in entries.values where other.type == "file" && other != video {
      let name = other.name as NSString
      if formats.contains(name.pathExtension.lowercased()), name.deletingPathExtension.lowercased() == stem.lowercased() {
        return nil
      }
    }
    return file
  }

  private static func read(file: ServerMediaItem, using api: APIService, connection: any MediaServerConnection,
    roots: [DiscPath]) async throws -> LocalNFO? {
    guard let source = DiscPath(file.path) else { return nil }
    let video = try api.verifiedDiscSettings.mapped(source, server: connection.serverName)
    guard let directory = DiscPath((video.value as NSString).deletingLastPathComponent),
      roots.contains(where: { video.inside($0) }) else { return nil }
    try connection.validateForReading()
    let items = try await api.localStorageItems(.directory(directory), verified: true)
    let entries = try DiscAccess.children(items, in: directory)
    guard let nfo = sidecar(for: video, in: entries) else { return nil }
    let bytes = try await api.readDiscFile(nfo) { _ in
      try connection.validateForReading()
      let current = try await api.localStorageItems(nfo, verified: true)
      guard current.count == 1, current[0].sameFile(as: nfo), api.canReadLocalDisc,
        try api.verifiedDiscSettings.mapped(source, server: connection.serverName) == video else { throw DiscError.changed }
      try connection.validateForReading()
    }
    guard Int64(bytes.count) == nfo.size else { return nil }
    return await LocalNFO.decode(bytes, kind: .episode)
  }

  /// 只核对已按本剧集表匹配到的指定集。浏览整季和已有可靠依据的文件不请求旁车。
  static func supplement(_ index: ServerEpisodeIndex, target: MoviePilotEpisode, series: Int,
    on connection: any MediaServerConnection, scope: PlaybackScope) async throws -> ServerEpisodeIndex {
    guard let api = scope.apiService, api.canReadLocalDisc, connection is EmbyServerConnection,
      let id = target.tmdbEpisodeID else { return index }
    let candidates = index.uncertainEpisodes(tmdbEpisodeID: id).filter {
      eligible($0.item) && $0.match.hasNoContraryEvidence && !$0.match.numberingConflict
        && index.numberMatches[$0.item.id]?.count == 1 && index.coverageByFile[$0.item.id] == nil
    }
    guard !candidates.isEmpty else { return index }
    let updated: ServerEpisodeIndex? = await PlaybackMetadataLookup.withinTimeout {
      guard let roots = try? await api.discLibraries().compactMap(\.root), !roots.isEmpty else { return nil }
      for candidate in candidates.prefix(4) {
        let file = candidate.item
        do {
          try scope.check()
          guard let copy = file.seriesID,
            let show = try await connection.item(id: copy, timeout: MediaServerHTTP.quickTimeout),
            show.kind == .series, show.id == copy, show.externalIDs["tmdb"] == String(series),
            let fresh = try await connection.item(id: file.id, timeout: MediaServerHTTP.quickTimeout),
            eligible(fresh), ServerEpisodeIndex.recheck(fresh, recorded: file, tmdbEpisodeID: id, basis: .sidecar) == .same,
            let nfo = try await read(file: file, using: api, connection: connection, roots: roots),
            matches(nfo, file: fresh, series: series, target: target) else { continue }
          try scope.check()
          try connection.validateForReading()
          return index.confirmingSidecar(file, for: id)
        } catch is CancellationError { return nil }
        catch { continue }
      }
      return nil
    }
    try scope.check()
    try connection.validateForReading()
    return api.canReadLocalDisc ? updated ?? index : index
  }
}
