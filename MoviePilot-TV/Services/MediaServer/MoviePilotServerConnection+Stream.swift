import Foundation

extension MoviePilotServerConnection {
  struct StaleSource: Error {
    var message = "无法确认所选版本"
  }

  /// 外挂字幕的格式播放器放不放得了。片源的轨道列表和取流共用，列出来的才都能加载。
  nonisolated static func canPlaySidecar(id: String, codec: String?) -> Bool {
    !["smi", "sub", "idx"].contains((id as NSString).pathExtension.lowercased())
      && !["smi", "sami", "sub", "dvd", "dvb", "xsub"].contains(TrackFeatures.codec(codec ?? ""))
  }

  /// 将一次取流响应核对到选定的实际文件。这里决定哪些地址和附件可以交给播放器。
  @MainActor struct Stream {
    let info: MoviePilotStreamInfo
    let version: PlaybackVersion
    let client: MoviePilotMediaClient
    let base: String
    private var target: PlaybackServer { client.server }
    private var type: String { target.type.lowercased() }

    private func routeURL(_ raw: String) -> URL? {
      guard let url = MediaServerBaseURL.httpURL(raw), url.user == nil, url.password == nil, url.fragment == nil
      else { return nil }
      return url
    }

    /// 条目、服务器和所有业务参数均须吻合。只采纳经过核对的参数，不沿用响应中的主机、前缀或凭据。
    private func resource(
      _ address: String, base: String, path: String, extra: [String: String] = [:]
    ) -> URL? {
      guard let url = routeURL(address),
        let parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
        parts.percentEncodedPath.hasSuffix("/api/v1/mediaserver/" + path)
      else { return nil }
      var expected = extra.merging(["itemid": info.item_id, "server": target.name]) { _, value in value }
      // 本地库的流、外挂和章节图均按实际文件授权。播放会话号只用于观看记录。
      if target.isMoviePilotLocal {
        guard let source = version.uniqueSourceID, source == info.media_source_id else { return nil }
        expected["media_source_id"] = source
      }
      return MediaServerBaseURL.moviePilotResource(parts, path: path, expected: expected, base: base)
    }

    /// 只有上游实际取流地址可以独立指认文件。缺少文件编号的地址不提供身份依据。
    private enum SourceMatch { case matches, conflicts, unknown }

    private func sourceMatch(_ url: URL) -> SourceMatch {
      guard let source = version.uniqueSourceID else { return .unknown }
      let path = url.pathComponents
      switch type {
      case "emby", "jellyfin":
        guard path.count >= 3, path.suffix(3).first?.lowercased() == "videos",
          path.last?.lowercased() == "stream" else { return .unknown }
        guard path.dropLast().last == info.item_id else { return .conflicts }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        let ids = items.filter { $0.name.lowercased() == "mediasourceid" }
        guard !ids.isEmpty else { return .unknown }
        return ids.count == 1 && ids.first?.value == source ? .matches : .conflicts
      case "plex":
        guard let i = path.lastIndex(of: "parts"), i > 0, path[i - 1] == "library",
          path.indices.contains(i + 1) else { return .unknown }
        return path[i + 1] == source ? .matches : .conflicts
      default: return .unknown
      }
    }

    private func routes(strmOmission: inout STRMOmission?) throws -> [PlaybackRoute] {
      let multi = version.sources.count > 1
      // 已知 HLS 不接收凭据。其他带凭据的路由由 ProtectedVideoReader 提供字节。
      let hls = ["m3u8", "m3u", "hls"].contains(version.source.container?.lowercased() ?? "")
      let raw = info.playback_routes ?? []
      let candidates = raw.isEmpty
        ? [MoviePilotStreamInfo.Route(kind: "mp_proxy", url: info.content_url, priority: 100, requires_same_origin_auth: true, headers: nil)]
        : raw.compactMap(\.value)
      if !target.isMoviePilotLocal, version.source.isRemote || version.source.container?.lowercased() == "strm" {
        strmOmission = .noRoute
      }
      var seen = Set<URL>()
      var conflictingSource = false
      let routes: [PlaybackRoute] = try candidates.sorted { ($0.priority ?? 100) < ($1.priority ?? 100) }.compactMap { route in
        let url: URL
        var headers: [String: String] = [:]
        var credentials: PlaybackRoute.CredentialFactory?
        let kind: PlaybackRouteKind
        switch route.kind {
        case "mp_proxy":
          kind = .moviePilotProxy
          guard !multi || version.uniqueSourceID != nil, !hls, route.requires_same_origin_auth == true else { return nil }
          var params: [String: String] = [:]
          if !target.isMoviePilotLocal {
            params["media_source_id"] = version.uniqueSourceID
            params["play_session_id"] = info.play_session_id?.nilIfBlank
          }
          guard let proxy = resource(route.url, base: base, path: "stream", extra: params) else { return nil }
          url = proxy
          credentials = { [scope = client.scope] in MoviePilotResourceCookieKeeper(scope: scope, url: proxy) }
        case "strm_direct":
          kind = .strmDirect
          guard !target.isMoviePilotLocal, route.requires_same_origin_auth != true else {
            strmOmission = .sameOrigin
            return nil
          }
          guard !multi else { strmOmission = .ambiguousVersion; return nil }
          guard route.headers?.isEmpty != false else { strmOmission = .requiredHeaders; return nil }
          guard let direct = routeURL(route.url) else { strmOmission = .invalidTarget; return nil }
          url = direct
        case "server_lan", "server_wan":
          guard !target.isMoviePilotLocal, route.requires_same_origin_auth != true, let direct = routeURL(route.url) else { return nil }
          url = direct
          kind = .mediaServer
          let match = sourceMatch(url)
          if multi {
            if match == .conflicts { conflictingSource = true }
            guard match == .matches else { return nil }
          } else if match == .conflicts {
            // 文件被替换后 MP 仍可回显请求编号，并让代理退回新文件。旧详情里的唯一版本也须重新核对。
            throw StaleSource()
          }
          // 只接受已知的服务器认证头及公开的客户端标识。
          let allowed: Set<String> = [
            "authorization", "x-emby-token", "x-emby-authorization", "x-mediabrowser-token",
            "x-plex-token", "x-plex-client-identifier", "x-plex-product", "x-plex-version",
            "x-plex-platform", "x-plex-device", "x-plex-device-name", "x-plex-session-identifier", "user-agent",
          ]
          for (key, value) in route.headers ?? [:] where allowed.contains(key.lowercased()) {
            guard value.rangeOfCharacter(from: .controlCharacters) == nil,
              !headers.keys.contains(where: { $0.lowercased() == key.lowercased() })
            else { return nil }
            headers[key] = value
          }
          if !headers.isEmpty && (hls || ["m3u", "m3u8"].contains(url.pathExtension.lowercased())) { return nil }
        default: return nil
        }
        guard seen.insert(url).inserted else { return nil }
        return PlaybackRoute(
          kind: kind, payload: PlaybackPayload(media: .url(url), headers: headers),
          makeCredentials: credentials, sourceDescription: sourceDescription(kind))
      }
      if routes.contains(where: { $0.kind == .strmDirect }) { strmOmission = nil }
      guard multi, !target.isMoviePilotLocal else { return routes }
      // 同一清单中可单独核实的直连优先。若有任何一条明确指错版本，保留其余正确的直连，但不信代理回显。
      let verified = routes.filter { $0.kind == .mediaServer }
      if conflictingSource {
        guard !verified.isEmpty else { throw StaleSource() }
        return verified
      }
      return verified + routes.filter { $0.kind == .moviePilotProxy }
    }

    /// 代理可能回退到默认文件。只有完整字节数明确指向其他版本时才拒绝播放。
    private func otherVersionSizes(recheck: Bool) async throws -> Set<Int64> {
      guard let id = version.uniqueSourceID else { throw StaleSource() }
      // STRM 的大小可能来自指针文件，不能用它认定视频版本。
      func size(_ bytes: Int64?, remote: Bool, container: String?) -> Int64? {
        guard let bytes, bytes > 0, !remote, container?.lowercased() != "strm" else { return nil }
        return bytes
      }
      let sources: [(id: String, size: Int64?)]
      if recheck {
        guard let detail = try await client.detail(version.firstFileID, forceRefresh: true),
          let current = detail.item(partSourceID: version.item.partMediaSourceID, partSeconds: version.item.runtimeSeconds),
          current.hasFile, current.kind == version.item.kind, version.item.admitsDetail(current.keepingEpisodes(of: version.item)),
          let files = detail.media_sources else { throw StaleSource() }
        sources = files.map { ($0.id, size($0.size, remote: $0.direct_url?.nilIfBlank != nil, container: $0.container)) }
      } else {
        sources = version.sources.map { ($0.id, size($0.fileSize, remote: $0.isRemote, container: $0.container)) }
      }
      let unique = PlaybackVersionPolicy.UniqueIDs(ids: sources.map(\.id))
      guard let selected = unique[id] else { throw StaleSource() }
      guard let chosenSize = sources[selected].size else { return [] }
      return Set(sources.compactMap { source in
        guard unique[source.id] != nil, source.size != chosenSize else { return nil }
        return source.size
      })
    }

    /// 只有代理路由经过 MoviePilot，其余由电视直接连到媒体服务器或 STRM 里写的地址。
    private func sourceDescription(_ kind: PlaybackRouteKind) -> String {
      switch kind {
      case .moviePilotProxy: "经 MoviePilot 中转"
      case .strmDirect: "STRM 直链"
      case .mediaServer: "直连 \(type.capitalized)"
      }
    }

    private func sidecars() -> [ExternalSubtitle] {
      let tracks = version.source.tracks
      var seen = Set<String>()
      return (info.subtitles ?? []).compactMap(\.value).compactMap { subtitle in
        guard let id = subtitle.subtitle_id.nilIfBlank, !seen.contains(id),
          let url = resource(subtitle.url, base: base, path: "stream-subtitle", extra: ["subtitle_id": id])
        else { return nil }
        let matches = tracks.filter { $0.subtitleID == id }
        let track = matches.first
        guard matches.count <= 1, track?.isExternal != false else { return nil }
        if version.sources.count > 1, type == "plex" {
          // Plex 的 ms:plex:<流号> 直接引用服务器流，流号不同于 streams[].index。
          guard track != nil, id.hasPrefix("ms:plex:"),
            version.sources.filter({ $0.tracks.contains { $0.subtitleID == id } }).count == 1 else { return nil }
        } else if version.sources.count > 1, !target.isMoviePilotLocal {
          guard let index = track?.serverStreamIndex, id.hasPrefix("ms:\(version.source.id):\(index).") else { return nil }
        } else if track == nil {
          // 只保留本地同目录文件。媒体服务器代理的内嵌字幕即使有下载地址也不重复注册。
          guard !id.hasPrefix("ms:"), !id.contains("/"), !id.contains("\\") else { return nil }
        }
        let codec = track?.codec?.nilIfBlank
        guard MoviePilotServerConnection.canPlaySidecar(id: id, codec: codec) else { return nil }
        let format = EmbySubtitleFormat.hint(codec: codec, deliveryURL: id)
        let entry = ExternalSubtitle(
          url: url, title: track?.title ?? subtitle.title, language: track?.language ?? subtitle.language,
          isForced: track?.isForced == true, isDefault: track?.isDefault == true, headers: [:],
          formatHint: format, serverStreamIndex: track?.serverStreamIndex, delivery: .download(id: id))
        seen.insert(id)
        return entry
      }
    }

    private func illustratedChapters() -> [ServerChapter] {
      var list = version.source.chapters
      guard version.choice.index == 0 || target.isMoviePilotLocal else { return list }
      let chapters = (info.chapters ?? []).compactMap(\.value).filter { $0.preview_only != true }
      // 外部服务仅在单版本时可补章节，本地库的清单按选定文件生成。
      if list.isEmpty, version.sources.count == 1 || target.isMoviePilotLocal, version.uniqueSourceID != nil {
        list = MoviePilotMediaItem.serverChapters(chapters)
      }
      let images = Dictionary(grouping: chapters, by: \.start_ms)
      let starts = Dictionary(grouping: list, by: \.startSeconds)
      return list.map { chapter in
        guard starts[chapter.startSeconds]?.count == 1,
          let matches = images[(chapter.startSeconds * 1000).rounded()], matches.count == 1,
          let address = matches.first?.image_url,
          let index = URLComponents(string: address)?.queryItems?.first(where: { $0.name == "index" })?.value,
          let number = Int(index), number >= 0,
          let url = resource(address, base: base, path: "chapter-image", extra: ["index": index])
        else { return chapter }
        return ServerChapter(name: chapter.name, startSeconds: chapter.startSeconds, imageURL: url)
      }
    }

    private func checkTarget() throws {
      guard info.server == target.name, target.playbackItemID(info.item_id) == version.firstFileID,
        info.server_type == nil || info.server_type?.lowercased() == type, info.media_type == nil || info.media_type == "video"
      else { throw PlaybackError.notFound }
      if let id = version.uniqueSourceID, id != info.media_source_id { throw StaleSource() }
    }

    func discReporting() async throws -> PlaybackReporting? {
      try checkTarget()
      guard !target.isMoviePilotLocal, info.play_session_id?.nilIfBlank != nil,
        version.uniqueSourceID != nil, version.sources.count == 1 else { return nil }
      let (reporting, _) = try await reportingForPlayback(version)
      return version.canReportDisc(using: reporting) ? reporting : nil
    }

    func prepare() async throws -> PreparedStream {
      try checkTarget()
      var omission: STRMOmission?
      var candidates = try routes(strmOmission: &omission)
      guard !candidates.isEmpty else {
        if let omission { Logger.info("[Playback] 未取得可用线路，跳过 STRM 直链，\(omission.rawValue)") }
        if version.sources.count > 1 {
          if client.requiresPersonalBinding,
            !(info.playback_routes ?? []).contains(where: { ["server_lan", "server_wan"].contains($0.value?.kind) }) {
            throw StaleSource(message: "无法确认所选版本的播放地址。请尝试在 MoviePilot 网页绑定媒体服务器账号后重试。")
          }
          throw StaleSource()
        }
        throw PlaybackError.server("本次媒体流不可用")
      }
      if !target.isMoviePilotLocal, version.sources.count > 1, candidates.contains(where: { $0.kind == .moviePilotProxy }) {
        // 直连地址已核实版本时，备用代理沿用选版时的同一份详情。
        let sizes = try await otherVersionSizes(recheck: candidates.first?.kind == .moviePilotProxy)
        for i in candidates.indices where candidates[i].kind == .moviePilotProxy {
          candidates[i].payload.otherVersionSizes = sizes
        }
      }
      var result = version
      let external = sidecars()
      let ids = Set(external.compactMap(\.downloadID))
      result.sources[version.choice.index].tracks.removeAll { $0.isExternal && !ids.contains($0.subtitleID ?? "") }
      result.sources[version.choice.index].chapters = illustratedChapters()
      for i in candidates.indices { candidates[i].payload.externalSubtitles = external }
      let (reporting, notice) = try await reportingForPlayback(result)
      let resume = target.isMoviePilotLocal && !result.isExtra
        ? info.resume_position_ms?.value.flatMap { $0 >= 0 ? Double($0) / 1000 : nil } : nil
      return PreparedStream(
        version: result, reporting: reporting, primary: candidates[0], fallbacks: Array(candidates.dropFirst()),
        strmOmission: omission, manifestResumeSeconds: resume, progressNotice: notice)
    }

    private func reportingForPlayback(_ result: PlaybackVersion) async throws -> (PlaybackReporting, String?) {
      // 外部服务器按 MP 给的方式写进度。没绑定时 MP 会选一个用户，续播位置读的也是这个人。
      let syncs = !target.isMoviePilotLocal && ["session", "userdata"].contains(info.progress_sync_mode ?? "")
      // 清单没有标明远端账号。只给确实可播的正片查询绑定，后续上报持有这一份绑定。
      let personal = client.requiresPersonalBinding && syncs && !result.isExtra
      let bindingStatus: EmbyAccountBinding.Status?
      if personal, client.scope.apiService?.backendVersion.confirmedSupports(InAppPlaybackAvailability.moviePilotMinimumVersion) == true {
        bindingStatus = await client.scope.personalBindingStatus(for: target) ?? .unreadable
        try client.check()
      } else {
        bindingStatus = nil
      }
      let canReport = target.isMoviePilotLocal
        ? client.canWriteLocalProgress && info.progress_sync_mode == "userdata"
          && info.play_session_id?.nilIfBlank != nil && result.uniqueSourceID != nil
        : syncs && (!personal || bindingStatus?.hasKnownUser == true)
      let reporting: PlaybackReporting
      let notice: String?
      if !result.isExtra, canReport {
        reporting = .withProgress(ProgressReports(client: client, info: info, version: version))
        notice = nil
      } else {
        reporting = .independent(sessionID: info.play_session_id?.nilIfBlank, capabilities: [])
        if result.isExtra || (personal && bindingStatus == nil) {
          notice = nil
        } else if bindingStatus == .invalid {
          notice = EmbyServerConnection.bindingNotice(server: target.name, savesProgress: false)
        } else if personal {
          notice = type == "plex" ? "无法确认 Plex 账号绑定，本次不保存观看进度" : "无法确认媒体服务器账号绑定，本次不保存观看进度"
        } else {
          notice = "本次不保存观看进度"
        }
      }
      return (reporting, notice)
    }
  }
}
