import Foundation

/// 读取和选版不需要播放会话。
struct MoviePilotConnector: Sendable {
  typealias StreamLoader = @MainActor @Sendable (
    MoviePilotMediaClient, PlaybackVersion, MoviePilotMediaItem.Source
  ) async throws -> PreparedStream
  let stream: StreamLoader?
  init(stream: StreamLoader? = nil) { self.stream = stream }

  @MainActor func connect(
    server: PlaybackServer, scope: PlaybackScope, validate: @escaping @MainActor @Sendable () throws -> Void
  ) throws -> MoviePilotServerConnection {
    let client = MoviePilotMediaClient(server: server, scope: scope, validate: validate)
    try client.check()
    guard let api = scope.apiService, let url = URL(string: api.baseURL) else { throw APIError.invalidURL }
    let identity = PlaybackReportingIdentity(
      server: url, userID: api.currentUserName ?? "", namespace: server.name, destination: server.destination)
    return MoviePilotServerConnection(client: client, reportingIdentity: identity, stream: stream)
  }
}

struct MoviePilotServerConnection: MediaServerConnection {
  var client: MoviePilotMediaClient
  let reportingIdentity: PlaybackReportingIdentity
  let stream: MoviePilotConnector.StreamLoader?
  var panelRead: PlaybackPanelRead? { client.panelRead }
  var additionalPartsCache: AdditionalPartsCachePolicy { .derivedFromItem }
  var filePreparation: PlaybackFilePreparation { .itemOnly }
  func validateForReading() throws { try client.check() }

  func downloadSubtitle(_ track: ExternalSubtitle, limit: Int) async throws -> BoundedFileDownload.File {
    try await client.downloadSubtitle(track, limit: limit)
  }

  var serverName: String { client.server.name }
  var cacheIdentity: UUID { client.server.identity }
  // v3.3.2 至 v3.3.7 的季集列表没有单集外部编号，也没有按外部编号搜索和批量读条目的接口。
  var capabilities: ConnectionCapabilities { [] }

  func item(id: String, timeout: TimeInterval?) async throws -> ServerMediaItem? {
    try await client.detail(id, timeout: timeout)?.item()
  }

  func items(ids: [String], includingMediaSources: Bool) async throws -> [ServerMediaItem] { [] }

  func searchItems(
    matching expected: LibraryItemExpectation, includingMediaSources: Bool
  ) async throws -> ServerItemSearch { .init() }

  func episodes(seriesID: String) async throws -> ServerEpisodeRead {
    try await client.episodes(seriesID: seriesID)
  }

  func additionalParts(itemID: String, sourceID: String?) async throws -> [PlaybackPart] {
    guard let sourceID, let detail = try await client.detail(itemID), let main = detail.item(), main.hasMultipleParts,
      let parts = detail.orderedParts, detail.primarySourceID(first: parts.first) == sourceID
    else { return [] }
    var result: [PlaybackPart] = []
    for part in parts.dropFirst() {
      guard let id = part.item_id, let file = try await client.detail(id, timeout: MediaServerHTTP.quickTimeout) else { return [] }
      let sources = file.media_sources ?? []
      let seconds = part.duration_ms.flatMap { $0 > 0 ? $0 / 1000 : nil }
      guard let source = part.media_source_id?.nilIfBlank ?? (sources.count == 1 ? sources.first?.id.nilIfBlank : nil),
        let item = file.item(partSourceID: source, partSeconds: seconds),
        item.hasFile, item.kind == .other || item.kind == main.kind,
        item.seriesID == nil || main.seriesID == nil || item.seriesID == main.seriesID,
        item.seasonNumber == nil || main.seasonNumber == nil || item.seasonNumber == main.seasonNumber,
        item.episodeNumber == nil || main.episodeNumber == nil || item.episodeNumber == main.episodeNumber
      else { return [] }
      var segment = PlaybackPart(item)
      if let index = PlaybackVersionPolicy.UniqueIDs(ids: sources.map(\.id))[source] {
        segment.chapterPreview = .init(sourceID: source, server: file.chapters(for: sources[index], at: index))
      }
      result.append(segment)
    }
    return result
  }

  func playbackVersions(for item: ServerMediaItem, isPlayback: Bool) async throws -> PlaybackVersions {
    try await versions(for: item, excluding: [])
  }

  func selectFallbackVersion(
    for item: ServerMediaItem, excluding: Set<String>
  ) async throws -> PlaybackSelection? {
    let versions = try await versions(for: item, excluding: excluding)
    do { return try versions.select(.automatic) }
    catch PlaybackError.unsupported(.noSource), PlaybackError.unsupported(.ambiguousSource) { return nil }
  }

  private func versions(
    for item: ServerMediaItem, excluding: Set<String>, refreshing: Bool = false
  ) async throws -> PlaybackVersions {
    guard let detail = try await client.detail(item.id, forceRefresh: refreshing),
      let rawItem = detail.item(partSourceID: item.partMediaSourceID, partSeconds: item.runtimeSeconds), rawItem.hasFile,
      item.kind == .other || item.kind == rawItem.kind else { throw PlaybackError.notFound }
    let fresh = try await client.verifiedDetail(rawItem, for: item, refreshing: refreshing)
    let raw = detail.media_sources ?? []
    let candidates = detail.candidates
    let sources = detail.sources(for: fresh, candidates: candidates)
    return PlaybackVersions(sources: sources, detail: fresh) { preference in
      var preference = preference
      if case .automatic = preference, let source = item.partMediaSourceID, excluding.isEmpty {
        preference = .manual(source)
      }
      let choice: PlaybackVersionPolicy.Choice
      if raw.isEmpty {
        guard excluding.isEmpty else { throw PlaybackError.unsupported(.noSource) }
        switch preference {
        case .automatic, .remembered, .fallback(""):
          choice = .init(index: 0, role: .regular, reason: .serverOrder)
        case .manual, .fallback:
          throw PlaybackVersions.selectionError(.noSource, for: preference, in: sources)
        }
      } else {
        let firstDiscID = PlaybackVersionPolicy.firstDiscID(for: fresh, in: sources)
        switch PlaybackVersionPolicy.choose(from: candidates, preference: preference, excluding: excluding, firstDiscID: firstDiscID) {
        case .failure(let reason): throw PlaybackVersions.selectionError(reason, for: preference, in: sources)
        case .success(let value): choice = value
        }
      }
      let selected = sources[choice.index]
      var resolved = fresh
      if case .fallback = preference, item.firstFileID == fresh.id, detail.matches(item.parts, for: selected) {
        resolved.partList = item.partList
      }
      if !excluding.isEmpty { preference = .fallback(selected.id) }
      let version = PlaybackVersion(
        item: resolved, sources: sources, choice: choice, preference: preference, firstFile: .primary)
      return PlaybackSelection(version: version) {
        try client.check()
        if let stream, !raw.isEmpty {
          let result = try await stream(client, version, raw[choice.index])
          try client.check()
          return result
        }
        do {
          return try await loadStream(version)
        } catch let stale as StaleSource {
          guard !refreshing else { throw PlaybackError.server(stale.message) }
          let refreshed = try await versions(for: fresh, excluding: excluding, refreshing: true)
          let replacement = try refreshed.select(version.preference)
          // 旧片源仍在时，顺序变化不能消除清单里的身份冲突。手选、重开仍须命中原文件。
          switch version.preference {
          case .manual, .fallback: throw PlaybackError.server(stale.message)
          case .automatic, .remembered: break
          }
          guard !refreshed.sources.contains(where: { $0.id == selected.id }) else {
            throw PlaybackError.server(stale.message)
          }
          throw PlaybackSelection.Changed(selection: replacement)
        }
      }
    }
  }

  /// 中转可能在交付播放地址之前就拒绝蓝光原流。只有该接口的 404/501 可以触发目录恢复。
  struct FolderStreamUnavailable: Error { var triedDirectory = false }

  private func loadStream(_ version: PlaybackVersion) async throws -> PreparedStream {
    let info: MoviePilotStreamInfo
    do {
      info = try await client.streamInfo(for: version)
    } catch APIError.httpStatus(let status, _, _) where (status == 404 || status == 501)
      && version.source.isBluRayFolder
      && (client.scope.apiService?.canOfferDiscSearch == true || !version.discAlternatives.isEmpty) {
      throw FolderStreamUnavailable()
    } catch APIError.httpStatus(404, _, _) {
      throw StaleSource()
    } catch APIError.httpStatus(501, _, _) {
      throw PlaybackError.server("本次媒体流不可用")
    }
    try client.check()
    guard let api = client.scope.apiService else { throw CancellationError() }
    let manifest = Stream(info: info, version: version, client: client, base: api.baseURL)
    return try await manifest.prepare()
  }

  func trickplayTileURL(itemID: String, width: Int, index: Int, mediaSourceID: String) -> URL? { nil }
}

nonisolated extension MoviePilotMediaItem {
  /// 选版和补读可能用到两次详情。两次都必须能在完整列表中唯一确认首段片源。
  fileprivate func primarySourceID(first: Part?) -> String? {
    let files = media_sources ?? []
    guard let id = first?.media_source_id?.nilIfBlank ?? (files.count == 1 ? files.first?.id : nil),
      PlaybackVersionPolicy.UniqueIDs(ids: files.map(\.id))[id] != nil else { return nil }
    return id
  }

  /// 重开首段时用新详情核对顺序和每段片源，不能仅凭首段相同就沿用整份列表。
  fileprivate func matches(_ loaded: [PlaybackPart], for source: ServerMediaSource) -> Bool {
    guard let parts = orderedParts, parts.count == loaded.count, source.itemID == item_id,
      loaded.first?.id == item_id, loaded.first?.selectedSourceID == source.id else { return false }
    return zip(parts.dropFirst(), loaded.dropFirst()).allSatisfy { entry, part in
      guard let id = entry.media_source_id?.nilIfBlank else { return false }
      return entry.item_id == part.id && id == part.mediaSourceID
    }
  }

  fileprivate var candidates: [PlaybackVersionPolicy.Candidate] {
    let files = media_sources ?? []
    let unique = PlaybackVersionPolicy.UniqueIDs(ids: files.map(\.id))
    let plex = server_type?.lowercased() == "plex"
    let local = server_type?.lowercased() == "local"
    return files.enumerated().map { offset, source in
      let video = source.streams.lazy.compactMap { $0 }.first { $0.type == "video" }
      let remote = source.direct_url?.nilIfBlank != nil
      let unsupported: PlaybackUnsupported?
      if source.id.nilIfBlank == nil {
        unsupported = .noSource
      } else if unique[source.id] != offset {
        unsupported = .ambiguousSource
      } else if local && source.container?.lowercased() == "hls" {
        unsupported = .unsupportedFormat
      } else {
        unsupported = nil
      }
      return .init(
        id: source.id, seconds: source.duration_ms.flatMap { $0 > 0 ? $0 / 1000 : nil },
        hint: plex ? .ordinary : .init(name: source.name, container: source.container), isRemote: remote,
        isISO: ServerMediaSource.discImageFormat(source.container) != nil, isUnresolvedSTRM: source.container?.lowercased() == "strm",
        width: video?.width, range: video?.range, rangeKey: video?.range?.rawValue,
        decode: PlaybackVersionPolicy.videoDecode(codec: video?.codec, profile: nil, isInterlaced: nil),
        unsupported: unsupported)
    }
  }

  func mainRuntime(_ seconds: Double) -> Double? {
    guard media_sources?.contains(where: { $0.duration_ms == duration_ms }) == true else { return seconds }
    let versions = candidates
    guard versions.contains(where: { $0.seconds == seconds && $0.hint == .extra }) else { return seconds }
    let selected = (try? PlaybackVersionPolicy.choose(from: versions).get()).flatMap { versions[$0.index].seconds }
    switch PlaybackVersionPolicy.itemRuntimeUse(
      seconds, selected: selected, in: versions.map { ($0.seconds, $0.hint, $0.unsupported) })
    {
    case .item: return seconds
    case .selected: return selected
    case .unknown: return nil
    }
  }

  static func serverChapters(_ list: [Chapter]?) -> [ServerChapter] {
    (list ?? []).compactMap { chapter in
      guard chapter.preview_only != true, chapter.start_ms >= 0 else { return nil }
      return ServerChapter(name: chapter.title, startSeconds: chapter.start_ms / 1000)
    }
  }

  fileprivate func chapters(for source: Source, at index: Int) -> [ServerChapter] {
    let list = source.chapters?.isEmpty == false ? source.chapters : (index == 0 ? chapters : nil)
    return Self.serverChapters(list)
  }

  fileprivate func sources(for item: ServerMediaItem, candidates: [PlaybackVersionPolicy.Candidate]) -> [ServerMediaSource] {
    let first = orderedParts?.first
    let owner = primarySourceID(first: first)
    if candidates.isEmpty {
      // 默认流没有可记忆的版本编号，也不能据此认领分卷。
      return [ServerMediaSource(id: "", itemID: item.id, chapters: Self.serverChapters(chapters))]
    }
    // MoviePilot 原样转发 Plex 的码率，单位是千比特，和接口写明的比特不符，不拿来显示。
    let hasBitrate = server_type?.lowercased() != "plex"
    return zip(media_sources ?? [], candidates).enumerated().map { offset, pair in
      let (source, candidate) = pair
      // MP 不提供每个版本自己的条目 ID。只使用能由首段明确指认的版本，绝不把媒体源 ID 当成条目 ID。
      let belongs = owner == source.id
      // MP 可能用容器名填补空版本名，它不属于可跨集记忆的备注。
      let name = source.name?.lowercased() == source.container?.lowercased() ? nil : source.name
      let version = PlaybackVersionPolicy.versionName(
        name: name, container: source.container, width: candidate.width, range: candidate.range)
      let video = source.streams.lazy.compactMap { $0 }.first { $0.type == "video" }
      var result = ServerMediaSource(
        id: source.id, itemID: belongs && (!item.hasMultipleParts || first != nil) ? item.id : nil,
        name: version.name, container: source.container,
        unsupportedReason: candidate.unsupported, isRemote: candidate.isRemote, runtimeSeconds: candidate.seconds,
        fileSize: source.size,
        chapters: chapters(for: source, at: offset),
        streams: source.streams.map { stream in
          // 不明流可能是外挂，不能据此推算后续内嵌流的播放器序号。
          guard let stream else { return ServerStream(index: nil, type: nil, isExternal: true) }
          return ServerStream(index: stream.index, type: stream.type, isExternal: stream.is_external == true)
        },
        tracks: source.streams.enumerated().compactMap { $0.element?.track(position: $0.offset, hasBitrate: hasBitrate) },
        versionHint: candidate.hint, versionLabel: version.label,
        videoWidth: candidate.width, dynamicRange: candidate.range,
        video: video.map {
          .init(codec: $0.codec, width: $0.width, height: $0.height, bitrate: hasBitrate ? $0.bitrate : nil)
        })
      result.discHint.rawName = source.name
      result.discHint.image = ServerMediaSource.discImageFormat(inPath: source.direct_url) != nil
      return result
    }
  }
}

private nonisolated extension MoviePilotMediaItem.Stream {
  var range: PlaybackVersionPolicy.DynamicRange? {
    switch video_range?.lowercased() {
    case "sdr": .sdr
    case "hdr": .hdr
    case "hdr10": .hdr10
    case "hdr10+", "hdr10plus": .hdr10Plus
    case "hlg": .hlg
    case "dolby vision", "dolbyvision": .dolbyVision
    default: nil
    }
  }

  func track(position: Int, hasBitrate: Bool) -> ServerTrack? {
    guard (type == "audio" && is_external != true) || type == "subtitle" else { return nil }
    if is_external == true {
      guard let id = subtitle_id?.nilIfBlank, MoviePilotServerConnection.canPlaySidecar(id: id, codec: codec)
      else { return nil }
    }
    var track = ServerTrack(
      kind: type == "audio" ? .audio : .subtitle, serverStreamIndex: index, position: position,
      codec: codec, language: language, title: title?.nilIfBlank, channels: channels,
      isDefault: is_default == true, isForced: is_forced, isExternal: is_external == true,
      channelLayout: channel_layout, bitrate: hasBitrate ? bitrate : nil)
    track.subtitleID = subtitle_id?.nilIfBlank
    return track
  }
}
