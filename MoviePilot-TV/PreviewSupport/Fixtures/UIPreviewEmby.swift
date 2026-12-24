#if DEBUG
  import Foundation

  /// 应用内播放直连的 Emby，以及 TV 端会访问的其他外部服务。播放走真实引擎，视频是随包的三分钟合成样片。
  nonisolated enum UIPreviewEmby {
    typealias JSON = [String: Any]

    static func reply(to request: UIPreviewRequest) -> UIPreviewReply? {
      let path = request.url.path(percentEncoded: false)
      guard request.url.absoluteString.hasPrefix(UIPreviewBackend.mediaServerURL) else {
        return external(request.url)
      }
      let parts = path.split(separator: "/").map(String.init)
      switch parts.first {
      case "System": return .json(["Id": "preview", "ServerName": "客厅 Emby", "Version": "4.9.1.0"])
      case "Users" where parts.count == 1:
        return .json([["Id": "u1", "Name": "admin", "Policy": ["IsAdministrator": true]]])
      case "Users" where request.method == "GET":
        if parts.count > 3 { return item(parts[3]).map { .json($0) } ?? .http(404, "Not Found") }
        return .json(["Items": find(request.query)])
      case "Shows": return .json(["Items": episodes(of: parts[1])])
      case "Items" where parts.last == "PlaybackInfo": return .json(playbackInfo(parts[1]))
      case "Videos" where parts.last == "AdditionalParts": return .json(["Items": []])
      case "Videos": return .file(sample, type: "video/x-matroska")
      case "Library" where request.method == "GET":
        return .json([["Id": "shows", "Name": "剧集", "Locations": ["/media/tv"], "SubFolders": [["Path": "/media/tv"]]]])
      default: return request.method == "GET" ? nil : .data(Data(), type: "text/plain", status: 204)
      }
    }

    private static var sample: URL { Bundle.main.url(forResource: "UIPreviewSample", withExtension: "mkv")! }
    private static let ticks = 180 * 10_000_000

    /// `693134`、`s95396` 或 `e95396-2-7`。
    private static func item(_ id: String) -> JSON? {
      let numbers = id.split(separator: "-").compactMap { Int($0.trimmingCharacters(in: .letters)) }
      guard let title = numbers.first.flatMap(UIPreviewLibrary.title) else { return nil }
      if numbers.count == 3 { return episode(of: title, numbers[1], numbers[2]) }
      var json: JSON = [
        "Id": title.itemID, "Name": title.title, "Type": title.isMovie ? "Movie" : "Series", "ProviderIds": ["Tmdb": "\(title.id)"],
        "Overview": title.overview, "PremiereDate": "\(title.date)T00:00:00.0000000Z", "CommunityRating": title.vote,
        "OfficialRating": "PG-13", "ImageTags": ["Primary": "1"], "BackdropImageTags": ["1"], "UserData": userData(position: 0.34),
      ]
      if title.isMovie {
        json["RunTimeTicks"] = ticks
        json["MediaSources"] = sources(title.itemID)
      }
      return json
    }

    private static func episode(of title: UIPreviewTitle, _ season: Int, _ number: Int) -> JSON {
      let id = title.episodeItemID(season, number)
      return [
        "Id": id, "Name": UIPreviewLibrary.episodeNames[(number - 1) % UIPreviewLibrary.episodeNames.count], "Type": "Episode",
        "IndexNumber": number, "ParentIndexNumber": season, "SeriesName": title.title, "SeriesId": title.itemID,
        "ProviderIds": ["Tmdb": "\(title.id * 1000 + season * 100 + number)"], "RunTimeTicks": ticks, "LocationType": "FileSystem",
        "PremiereDate": "\(UIPreviewLibrary.airDate(title, season, number))T00:00:00.0000000Z", "Overview": title.overview,
        "Path": "/media/tv/\(title.title)/S\(season)E\(number).mkv", "ImageTags": ["Primary": "1"], "MediaSources": sources(id),
        "UserData": number < 7 ? userData(played: true) : number == 7 ? userData(position: 0.62) : userData(),
      ]
    }

    /// 最后一季缺最后两集，和 MoviePilot 报的缺集一致。
    private static func episodes(of series: String) -> [JSON] {
      guard let title = Int(series.dropFirst()).flatMap(UIPreviewLibrary.title) else { return [] }
      return title.seasons.enumerated().flatMap { index, count in
        (1...(index == title.seasons.count - 1 && count >= 8 ? count - 3 : count)).map { episode(of: title, index + 1, $0) }
      }
    }

    private static func find(_ query: [String: String]) -> [JSON] {
      if let ids = query["Ids"] { return ids.split(separator: ",").compactMap { item(String($0)) } }
      let wanted = (query["AnyProviderIdEquals"] ?? "").split(separator: ",").compactMap { $0.split(separator: ".").last.map(String.init) }
      return UIPreviewLibrary.all.filter { wanted.contains("\($0.id)") && UIPreviewMoviePilot.inLibrary.contains($0.id) }
        .compactMap { item($0.itemID) }
    }

    private static func userData(played: Bool = false, position: Double = 0) -> JSON {
      ["Played": played, "PlaybackPositionTicks": Int(Double(ticks) * position), "PlayedPercentage": position * 100, "PlayCount": played ? 1 : 0]
    }

    private static func sources(_ id: String) -> [JSON] {
      func stream(_ type: String, _ index: Int, _ codec: String, _ more: JSON) -> JSON {
        (["Type": type, "Index": index, "Codec": codec] as JSON).merging(more) { $1 }
      }
      let streams = [
        stream("Video", 0, "h264", ["Width": 1920, "Height": 1080, "ExtendedVideoType": "None", "IsDefault": true]),
        stream("Audio", 1, "aac", ["Language": "chi", "Title": "国语", "Channels": 2, "IsDefault": true]),
        stream("Audio", 2, "aac", ["Language": "eng", "Title": "English 5.1", "Channels": 6]),
        stream("Subtitle", 3, "srt", ["Language": "chi", "Title": "简体中文", "IsDefault": true, "IsExternal": false]),
        stream("Subtitle", 4, "ass", ["Language": "chi", "Title": "简英双语", "IsExternal": false]),
        stream("Subtitle", 5, "srt", ["Language": "eng", "Title": "English", "IsExternal": false]),
      ]
      return ["1080p WEB-DL", "1080p BluRay"].enumerated().map { index, name in
        [
          "Id": "\(id)-v\(index)", "ItemId": id, "Name": name, "Container": "mkv", "Protocol": "File", "Path": "/media/\(id)-\(index).mkv",
          "RunTimeTicks": ticks, "Size": 1_663_423, "SupportsDirectPlay": true, "MediaStreams": streams,
          "Chapters": [("序章", 0), ("山脊", 30), ("海边", 75), ("歌声", 120), ("片尾", 160)].enumerated().map {
            ["Name": $1.0, "StartPositionTicks": $1.1 * 10_000_000, "ChapterIndex": $0, "ImageTag": "1"] as JSON
          },
        ]
      }
    }

    /// 没有媒体服务器密钥的账号经 MoviePilot 看片：同一批条目换成 MoviePilot 的字段名。
    static func viaMoviePilot(_ action: String, _ query: [String: String]) -> UIPreviewReply? {
      let id = query["itemid"] ?? ""
      let title = Int(id.trimmingCharacters(in: .letters)).flatMap(UIPreviewLibrary.title)
      switch action {
      case "detail": return item(id).map { .ok(moviePilotItem($0)) } ?? .http(404, "Not Found")
      case "seasons":
        return .ok((title?.seasons ?? []).indices.map {
          ["item_id": "\(id)-\($0 + 1)", "item_type": "season", "title": "第 \($0 + 1) 季", "series_id": id, "season_number": $0 + 1] as JSON
        })
      case "season-episodes":
        let season = query["season_id"]?.split(separator: "-").last.flatMap { Int($0) }
        return .ok(episodes(of: id).filter { $0["ParentIndexNumber"] as? Int == season }.map(moviePilotItem))
      case "stream-info":
        let source = query["media_source_id"] ?? "\(id)-v0"
        var address = URLComponents(string: "\(UIPreviewBackend.serverURL)/api/v1/mediaserver/stream")!
        address.queryItems = ["server": query["server"] ?? "", "itemid": id, "media_source_id": source, "play_session_id": "mp.preview"]
          .map { URLQueryItem(name: $0.key, value: $0.value) }
        // 绑定了自己的媒体服务器账号：先从局域网直接连服务器，连不上再经 MoviePilot 中转。
        let direct = "\(UIPreviewBackend.mediaServerURL)/Videos/\(id)/stream?Static=true&MediaSourceId=\(source)"
        return .ok([
          "item_id": id, "server": query["server"] ?? "", "server_type": "emby", "title": item(id)?["Name"] ?? "",
          "media_source_id": source, "play_session_id": "mp.preview", "progress_sync_mode": "session", "content_url": address.string!,
          "playback_routes": [
            ["kind": "server_lan", "url": direct, "headers": ["X-Emby-Token": "preview"], "priority": 20, "requires_same_origin_auth": false],
            ["kind": "mp_proxy", "url": address.string!, "headers": JSON(), "priority": 100, "requires_same_origin_auth": true],
          ] as [JSON],
        ])
      case "stream": return .file(sample, type: "video/x-matroska")
      case "progress": return .ok(["reported": true])
      default: return nil
      }
    }

    private static func moviePilotItem(_ item: JSON) -> JSON {
      let user = item["UserData"] as? JSON
      let position = user?["PlaybackPositionTicks"] as? Int ?? 0
      let pairs: [(String, Any?)] = [
        ("item_id", item["Id"]), ("item_type", (item["Type"] as? String)?.lowercased()), ("title", item["Name"]),
        ("series_id", item["SeriesId"]), ("series_name", item["SeriesName"]), ("overview", item["Overview"]),
        ("premiere_date", item["PremiereDate"]), ("season_number", item["ParentIndexNumber"]), ("episode_number", item["IndexNumber"]),
        ("tmdb_id", (item["ProviderIds"] as? JSON)?["Tmdb"]), ("duration_ms", 180_000), ("resume_position_ms", position / 10_000),
        ("played", user?["Played"]), ("can_play", true),
        ("media_sources", (item["MediaSources"] as? [JSON])?.map { source -> JSON in
          [
            "id": source["Id"]!, "name": source["Name"]!, "container": "mkv", "duration_ms": 180_000, "size": source["Size"]!,
            "streams": (source["MediaStreams"] as! [JSON]).map { stream in
              Dictionary(uniqueKeysWithValues: stream.compactMap { key, value in
                ["Type", "Index", "Codec", "Language", "Title", "Channels", "Width"].contains(key) ? (key.lowercased(), value) : nil
              })
            },
          ]
        }),
      ]
      return pairs.reduce(into: ["server": "客厅 Emby", "server_type": "emby"]) { $0[$1.0] = $1.1 }
    }

    private static func playbackInfo(_ id: String) -> JSON { ["MediaSources": sources(id), "PlaySessionId": "preview"] }

    /// 预览不访问真实网络。版本登记、更新检查和 TMDB/豆瓣直连都按“连不上”处理，正式代码本来就要能接受。
    private static func external(_ url: URL) -> UIPreviewReply? { .failure(.cannotConnectToHost) }
  }
#endif
