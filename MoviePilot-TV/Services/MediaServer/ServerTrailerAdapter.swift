import Foundation

/// 仅补查 MoviePilot 详情未提供的预告片。主条目始终由当前账号经 MoviePilot 确认。
struct ServerTrailerAdapter {
  enum File: Equatable {
    case emby
    case jellyfin(user: String, id: String)
    case plex(part: String, isExtra: Bool)

    var isExtra: Bool {
      if case .plex(_, let isExtra) = self { return isExtra }
      return false
    }
  }

  struct Match {
    let file: File?
    let video: TrailerVideoID?
    let route: PlaybackRoute?
  }

  let client: MoviePilotMediaClient
  let config: MediaServerConnectionConfig
  let session: URLSession

  func lookup(
    item: ServerMediaItem, expected: LibraryItemExpectation, remoteOnly: Bool = false, verifying file: File? = nil
  ) async throws -> Match? {
    guard let token = config.apiKey, !token.contains("\""), !token.contains("\\"),
      token.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
    let type = MediaServerType(rawValue: client.server.type.lowercased())
    let binding: EmbyAccountBinding?
    if type == .jellyfin {
      guard await client.scope.personalBindingStatus(for: client.server)?.hasKnownUser == true,
        let current = client.scope.latestBinding(for: client.server.name)
      else { return nil }
      binding = current
    } else {
      guard type == .plex, !remoteOnly else { return nil }
      binding = nil
    }

    for base in config.candidateBaseURLs where base.user == nil && base.password == nil {
      let headers = type == .plex ? ["X-Plex-Token": token] : ["Authorization": "MediaBrowser Token=\"\(token)\""]
      let server = Server(base: base, headers: headers, session: session, client: client, binding: binding)
      do {
        let match: Match?
        if type == .jellyfin {
          match = try await server.jellyfin(
            item, expected: expected, configuredUser: config.username, remoteOnly: remoteOnly, verifyingLocal: file != nil)
          guard server.hasCurrentBinding else { return nil }
        } else {
          match = try await server.plex(item)
        }
        try client.check()
        // 仅在收到有效回包且归属仍然成立时，才判断点播的文件是否消失或被替换。
        if let file, match?.file != file { throw PlaybackError.notFound }
        return match
      } catch let error as URLError where [.cannotConnectToHost, .cannotFindHost, .timedOut, .dnsLookupFailed,
                                         .networkConnectionLost, .notConnectedToInternet].contains(error.code) {
        try client.check()
      }
    }
    return nil
  }

  private struct Server {
    let base: URL
    let headers: [String: String]
    let session: URLSession
    let client: MoviePilotMediaClient
    let binding: EmbyAccountBinding?

    var hasCurrentBinding: Bool {
      guard let binding else { return true }
      return client.scope.binding(for: client.server).hasKnownUser
        && client.scope.latestBinding(for: client.server.name) == binding
    }

    func get<T: Decodable & Sendable>(_ path: String) async throws -> T {
      try client.check()
      guard hasCurrentBinding else { throw CancellationError() }
      guard let url = MediaServerBaseURL.resolve(path, under: base) else { throw URLError(.badURL) }
      var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: MediaServerHTTP.quickTimeout)
      request.allHTTPHeaderFields = headers
      request.setValue("application/json", forHTTPHeaderField: "Accept")
      let redirect = RequestRedirectDelegate(
        template: request, semantics: .freshRead, boundary: .mediaServer(baseURL: base), credentials: { [headers] _ in headers })
      let (data, response) = try await session.data(for: request, delegate: redirect)
      try client.check()
      guard redirect.failure(for: response) == nil, let http = response as? HTTPURLResponse
      else { throw URLError(.badServerResponse) }
      if http.statusCode == 404, path != "Users" { throw PlaybackError.notFound }
      guard http.statusCode == 200 else { throw URLError(.badServerResponse) }
      return try await Self.decode(data)
    }

    @concurrent
    nonisolated private static func decode<T: Decodable & Sendable>(_ data: Data) async throws -> T {
      try JSONDecoder().decode(T.self, from: data)
    }

    func route(_ path: String) -> PlaybackRoute? {
      guard let url = MediaServerBaseURL.resolve(path, under: base) else { return nil }
      return PlaybackRoute(payload: .init(media: .url(url), headers: headers))
    }

    func jellyfin(
      _ item: ServerMediaItem, expected: LibraryItemExpectation, configuredUser: String?, remoteOnly: Bool,
      verifyingLocal: Bool
    ) async throws -> Match? {
      guard let binding, let id = Self.jellyfinID(item.id) else { return nil }
      let users: [LossyDecodable<EmbyUser>] = try await get("Users")
      guard let account = EmbyPlaybackAccount(
        users: try LossyDecodable.validValues(users), preferredNames: [client.scope.apiService?.currentUserName, configuredUser],
        binding: binding, previous: nil), account.usesUserData, let user = Self.jellyfinID(account.userID) else { return nil }
      let detail: EmbyItem = try await get("Items/\(id)?userId=\(user)")
      let parent = detail.serverItem()
      guard Self.jellyfinID(detail.id) == id, !parent.discMetadata.denied,
        expected.accepts(parent, strict: false) else { return nil }
      let remote = Match(file: nil, video: detail.remoteTrailer, route: nil)
      if remoteOnly || detail.localTrailerCount == 0 { return remote }
      let trailers: [EmbyItem]
      do {
        let entries: [LossyDecodable<EmbyItem>] = try await get("Items/\(id)/LocalTrailers?userId=\(user)")
        trailers = try LossyDecodable.validValues(entries)
      } catch {
        try client.check()
        // 首次发现可以只提供远程预告。复核本地文件时，读失败不能当成列表为空。
        if verifyingLocal { throw error }
        return remote
      }
      for entry in trailers {
        guard entry.type == "Trailer" || entry.type == "Video",
          entry.locationType?.lowercased() != "virtual", !entry.serverItem().discMetadata.denied,
          let extra = Self.jellyfinID(entry.id), extra != id else { continue }
        return Match(file: .jellyfin(user: user, id: extra), video: detail.remoteTrailer,
          route: route("Videos/\(extra)/stream?static=true"))
      }
      return remote
    }

    static func jellyfinID(_ raw: String) -> String? {
      let hex = raw.replacingOccurrences(of: "-", with: "").lowercased()
      guard hex.utf8.count == 32, hex.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
        hex.contains(where: { $0 != "0" }) else { return nil }
      return hex
    }

    func plex(_ item: ServerMediaItem) async throws -> Match? {
      guard let id = MediaServerType.plexRatingKey(item.id), id != "0" else { return nil }
      let result: PlexExtras = try await get("library/metadata/\(id)/extras")
      // 先遍历全部候选。花絮只取制作相关内容，排除删减片段和正片节选。
      let order = ["trailer", "behindTheScenes", "featurette", "interview"]
      var best: (rank: Int, match: Match)?
      for clip in try LossyDecodable.validValues(result.MediaContainer.Metadata ?? []) {
        guard clip.type == "clip", let rank = order.firstIndex(of: clip.subtype), rank < (best?.rank ?? order.count),
          clip.ratingKey?.value != id, clip.guid?.lowercased().hasPrefix("iva://") != true else { continue }
        for media in clip.Media ?? [] {
          guard let parts = media.value?.Part, parts.count == 1, let part = parts.first,
            let key = part.key, let partID = part.id?.value,
            key.range(of: #"^/library/parts/[0-9]+/(?:[0-9]+/)?file\.[a-zA-Z0-9]{1,8}\z"#, options: .regularExpression) != nil,
            key.split(separator: "/")[2] == partID, !["m3u8", "m3u", "hls"].contains((key as NSString).pathExtension.lowercased()),
            let route = route(key)
          else { continue }
          let match = Match(file: .plex(part: key, isExtra: rank > 0), video: nil, route: route)
          if rank == 0 { return match }
          best = (rank, match)
          break
        }
      }
      return best?.match
    }
  }

  nonisolated private struct PlexExtras: Decodable, Sendable {
    let MediaContainer: Container
    struct Container: Decodable, Sendable {
      let Metadata: [LossyDecodable<Clip>]?
    }
    struct Clip: Decodable, Sendable {
      let type, subtype: String
      let ratingKey: FlexibleString?
      let guid: String?
      let Media: [LossyDecodable<Source>]?
    }
    struct Source: Decodable, Sendable {
      let Part: [PartInfo]
    }
    struct PartInfo: Decodable, Sendable {
      let id: FlexibleString?
      let key: String?
    }
  }
}
