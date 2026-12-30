import Foundation

/// 只对本人的指定单集核对旁车，不根据片名、整理记录或共享电影库猜测剧集文件。
enum EpisodeNFO {
  nonisolated static func eligible(_ item: ServerMediaItem, listedSeriesID: String? = nil) -> Bool {
    item.kind == .episode && item.hasFile && !item.hasMultipleParts && !item.isEpisodeSummary
      && (item.seriesID ?? listedSeriesID)?.nilIfBlank != nil && item.tmdbEpisodeID == nil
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
    let formats: Set<String> = ["mkv", "mp4", "m4v", "avi", "mov", "ts", "m2ts", "webm", "mpg", "mpeg", "wmv", "flv"]
    // 同名旁车也可能属于其他视频、链接或镜像，即使这些格式本身不参与补查。
    let siblings = formats.union(["strm", "iso", "img", "udf", "rm", "rmvb", "3gp", "3g2", "asf", "tp", "f4v",
      "mts", "mxf", "ogv", "vob", "m2t", "m2v", "divx", "bdmv"])
    let stem = (path.name as NSString).deletingPathExtension
    let ext = (path.name as NSString).pathExtension.lowercased()
    guard !stem.isEmpty, !["tvshow", "season", "movie", "index"].contains(stem.lowercased()),
      formats.contains(ext),
      let video = entries[path.name.lowercased()], video.isReadable, DiscPath(video.path) == path,
      let file = entries[stem.lowercased() + ".nfo"], file.isReadable, let size = file.size, size <= LocalNFO.limit,
      (file.name as NSString).deletingPathExtension.utf8.elementsEqual(stem.utf8)
    else { return nil }
    for other in entries.values where other.type == "file" && other != video {
      let name = other.name as NSString
      if siblings.contains(name.pathExtension.lowercased()), name.deletingPathExtension.lowercased() == stem.lowercased() {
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

  /// 不用整剧编号、合并范围或相邻版本的旁车替另一份文件作证。
  nonisolated static func canCheck(_ candidate: EpisodeFileCandidate, in index: ServerEpisodeIndex) -> Bool {
    guard let match = candidate.match, !candidate.remembered, match.hasNoContraryEvidence, !match.numberingConflict,
      candidate.coverage.isEmpty, index.numberMatches[candidate.item.id]?.count == 1 else { return false }
    return eligible(candidate.item, listedSeriesID: candidate.listedSeriesID)
  }

  nonisolated static func stillMatches(_ fresh: ServerMediaItem, candidate: EpisodeFileCandidate) -> Bool {
    let file = candidate.item
    guard eligible(fresh), fresh.id == file.id, fresh.seriesID == candidate.ownerID,
      let path = DiscPath(file.path), DiscPath(fresh.path) == path else { return false }
    return ServerEpisodeIndex.admit(fresh, as: EpisodeFileJudgement(
      file: file, tmdbEpisodeID: candidate.episode, listedSeriesID: candidate.listedSeriesID)) == .same
  }

  /// 只在面板主动核对时读取。所有命中都绑定到本服的具体文件，不改变索引或候选顺序。
  static func matchingFiles(
    _ candidates: [EpisodeFileCandidate], target: MoviePilotEpisode,
    on connection: any MediaServerConnection, scope: PlaybackScope
  ) async throws -> Set<String> {
    guard let owner = scope.apiService, owner.canReadDiscs, owner.supportsVerifiedStorageList,
      connection is EmbyServerConnection else { return [] }
    let result: Set<String>? = await PlaybackMetadataLookup.withinTimeout {
      try? await owner.readingDiscs { try await matching(candidates, target: target, on: connection, scope: scope, using: $0) }
    }
    try scope.check()
    try connection.validateForReading()
    return owner.canReadDiscs ? result ?? [] : []
  }

  private static func matching(
    _ candidates: [EpisodeFileCandidate], target: MoviePilotEpisode,
    on connection: any MediaServerConnection, scope: PlaybackScope, using api: APIService
  ) async throws -> Set<String>? {
    guard let roots = try? await api.discLibraries().compactMap(\.root), !roots.isEmpty else { return nil }
    var verifiedCopies = Set<String>()
    var matched = Set<String>()
    for candidate in candidates.prefix(4) {
      do {
        try scope.check()
        guard candidate.id.server == connection.serverName, candidate.episode == target.tmdbEpisodeID,
          let copy = candidate.ownerID else { continue }
        if !verifiedCopies.contains(copy) {
          guard let show = try await connection.item(id: copy, timeout: MediaServerHTTP.quickTimeout),
            show.kind == .series, show.id == copy, show.externalIDs["tmdb"] == String(candidate.series) else { continue }
          verifiedCopies.insert(copy)
        }
        guard let fresh = try await connection.item(id: candidate.id.itemID, timeout: MediaServerHTTP.quickTimeout),
          stillMatches(fresh, candidate: candidate),
          let nfo = try await read(file: fresh, using: api, connection: connection, roots: roots),
          matches(nfo, file: fresh, series: candidate.series, target: target) else { continue }
        matched.insert(fresh.id)
      } catch is CancellationError { return nil }
      catch { continue }
    }
    return matched
  }
}
