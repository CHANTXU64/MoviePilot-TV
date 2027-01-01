#if DEBUG
  import Foundation

  /// 应用内播放直连的 Emby，以及 TV 端会访问的其他外部服务。播放走真实引擎，视频是随包的两段样片，
  /// 画面用 `UIPreviewPainter` 的沙漠和海上画成，声音和字幕相同。
  nonisolated enum UIPreviewEmby {
    typealias JSON = [String: Any]
    private typealias Library = UIPreviewLibrary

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
        if parts.last == "LocalTrailers" { return .json([item("t" + parts[3])].compactMap { $0 }) }
        if parts.count > 3 { return item(parts[3]).map { .json($0) } ?? .http(404, "Not Found") }
        return .json(["Items": find(request.query)])
      case "Shows": return .json(["Items": episodes(of: parts[1])])
      case "Items" where parts.last == "PlaybackInfo": return .json(playbackInfo(parts[1]))
      case "Videos" where parts.last == "AdditionalParts": return .json(["Items": []])
      case "Videos": return .file(sample(for: parts[1]).url, type: "video/x-matroska")
      case "Library" where request.method == "GET":
        return .json([["Id": "shows", "Name": "剧集", "Locations": ["/media/tv"], "SubFolders": [["Path": "/media/tv"]]]])
      default: return request.method == "GET" ? nil : .data(Data(), type: "text/plain", status: 204)
      }
    }

    /// 两段样片，每段实际只有几分钟画面，按章节摊开到一整部片那么长：每章开头和续播位置有画面，中间是空的。
    private struct Sample {
      let file: String
      let chapters: [Int]
      let resume: Int
      static let sea = Self(file: "UIPreviewSampleSea", chapters: [0, 760, 2121, 2830, 3460], resume: 2158)
      static let dunes = Self(file: "UIPreviewSample", chapters: [0, 3375, 5520, 7890, 10000], resume: 3406)
      var url: URL { Bundle.main.url(forResource: file, withExtension: "mkv")! }
    }

    /// 混合内容的库里不属于任何影片的视频。
    static let videos = [(id: "v1", title: "2024 年春节", minutes: 38), (id: "v2", title: "海边的周末", minutes: 12), (id: "v3", title: "毕业典礼", minutes: 64)]

    /// 剧集放海上那段，电影和预告片放沙漠。
    private static func sample(for item: String) -> Sample { item.hasPrefix("e") ? .sea : .dunes }
    private static let second = 10_000_000
    private static let trailerTicks = 70 * second

    /// 播到样片里有画面的位置；比样片短很多的片子只播了开头。
    private static func resumeTicks(_ title: UIPreviewTitle) -> Int {
      let resume = (title.isMovie ? Sample.dunes : .sea).resume
      return (title.runtime * 60 > resume + 120 ? resume : 40) * second
    }

    /// 看到一半的片子看了百分之几。
    static func watchedPercent(_ title: UIPreviewTitle) -> Double { Double(resumeTicks(title)) / Double(title.runtime * 60 * second) * 100 }

    /// `693134`、`s95396`、`s95396-2`、`e95396-2-7`，预告片是 `t693134`，独立的视频是 `v1`。
    private static func item(_ id: String) -> JSON? {
      if let video = videos.first(where: { $0.id == id }) {
        let ticks = video.minutes * 60 * second
        return ["Id": id, "Name": video.title, "Type": "Video", "LocationType": "FileSystem", "Path": "/media/family/\(video.title).mkv", "RunTimeTicks": ticks,
          "ImageTags": ["Primary": "1"], "MediaSources": Array(sources(id, ticks).prefix(1)), "UserData": userData(ticks)]
      }
      let numbers = id.split(separator: "-").compactMap { Int($0.trimmingCharacters(in: .letters)) }
      guard let title = numbers.first.flatMap(Library.title) else { return nil }
      if numbers.count == 3 { return episode(of: title, numbers[1], numbers[2]) }
      if numbers.count == 2 {
        return ["Id": id, "Name": "第 \(numbers[1]) 季", "Type": "Season", "SeriesId": title.itemID, "SeriesName": title.title, "ParentIndexNumber": numbers[1],
          "UserData": userData(1)]
      }
      if id.hasPrefix("t") {
        return ["Id": id, "Name": "\(title.title) 预告片", "Type": "Trailer", "LocationType": "FileSystem", "RunTimeTicks": trailerTicks,
          "ImageTags": ["Primary": "1"], "MediaSources": Array(sources(id, trailerTicks).prefix(1)), "UserData": userData(trailerTicks)]
      }
      let ticks = title.runtime * 60 * second
      var json: JSON = [
        "Id": title.itemID, "Name": title.title, "Type": title.isMovie ? "Movie" : "Series", "ProviderIds": ["Tmdb": "\(title.id)"],
        "Overview": title.overview, "PremiereDate": "\(title.date)T00:00:00.0000000Z", "CommunityRating": title.vote,
        "OfficialRating": "PG-13", "ImageTags": ["Primary": "1"], "BackdropImageTags": ["1"],
        "RunTimeTicks": ticks,
        "UserData": userData(ticks, played: Library.watched.contains(title.id), position: Library.watchingMovies.contains(title.id) ? resumeTicks(title) : 0),
      ]
      if title.isMovie {
        json["MediaSources"] = sources(title.itemID, ticks)
        json["LocalTrailerCount"] = 1
      }
      return json
    }

    private static func episode(of title: UIPreviewTitle, _ season: Int, _ number: Int) -> JSON {
      let id = title.episodeItemID(season, number), ticks = title.runtime * 60 * second
      return [
        "Id": id, "Name": Library.episodeName(title, season, number), "Type": "Episode",
        "IndexNumber": number, "ParentIndexNumber": season, "SeriesName": title.title, "SeriesId": title.itemID,
        "ProviderIds": ["Tmdb": "\(title.id * 1000 + season * 100 + number)"], "RunTimeTicks": ticks, "LocationType": "FileSystem",
        "PremiereDate": "\(Library.airDate(title, season, number))T00:00:00.0000000Z", "Overview": Library.episodeOverview(number),
        "Path": "/media/tv/\(title.title)/S\(season)E\(number).mkv", "ImageTags": ["Primary": "1"], "MediaSources": sources(id, ticks),
        "UserData": userData(
          ticks, played: Library.isWatched(title, season, number),
          position: Library.watching[title.id].map { $0 == (season, number) } == true ? resumeTicks(title) : 0),
      ]
    }

    private static func episodes(of series: String) -> [JSON] {
      guard let title = Int(series.dropFirst()).flatMap(Library.title) else { return [] }
      return title.seasons.indices.flatMap { index in
        (0..<Library.episodesInLibrary(title, season: index + 1)).map { episode(of: title, index + 1, $0 + 1) }
      }
    }

    private static func find(_ query: [String: String]) -> [JSON] {
      if let ids = query["Ids"] { return ids.split(separator: ",").compactMap { item(String($0)) } }
      let wanted = (query["AnyProviderIdEquals"] ?? "").split(separator: ",").compactMap { $0.split(separator: ".").last.map(String.init) }
      return Library.byID.values.filter { wanted.contains("\($0.id)") && Library.inLibrary.contains($0.id) }
        .compactMap { item($0.itemID) }
    }

    private static func userData(_ ticks: Int, played: Bool = false, position: Int = 0) -> JSON {
      ["Played": played, "PlaybackPositionTicks": position, "PlayedPercentage": Double(position) / Double(ticks) * 100, "PlayCount": played ? 1 : 0]
    }

    private static func sources(_ id: String, _ ticks: Int) -> [JSON] {
      func stream(_ type: String, _ index: Int, _ codec: String, _ more: JSON) -> JSON {
        (["Type": type, "Index": index, "Codec": codec] as JSON).merging(more) { $1 }
      }
      let streams = [
        stream("Video", 0, "h264", [
          "Width": 1920, "Height": 1080, "ExtendedVideoType": "None", "VideoRange": "SDR", "DisplayTitle": "1080p H264", "IsDefault": true,
        ]),
        stream("Audio", 1, "aac", ["Language": "chi", "Title": "国语", "Channels": 2, "DisplayTitle": "Chinese AAC stereo (默认)", "IsDefault": true]),
        stream("Audio", 2, "aac", ["Language": "eng", "Title": "English 5.1", "Channels": 6, "DisplayTitle": "English AAC 5.1"]),
        stream("Subtitle", 3, "srt", ["Language": "chi", "Title": "简体中文", "DisplayTitle": "Chinese Simplified (默认 SRT)", "IsDefault": true, "IsExternal": false]),
        stream("Subtitle", 4, "ass", ["Language": "chi", "Title": "简英双语", "DisplayTitle": "Chinese Simplified (ASS)", "IsExternal": false]),
        stream("Subtitle", 5, "srt", ["Language": "eng", "Title": "English", "DisplayTitle": "English (SRT)", "IsExternal": false]),
      ]
      // 《幕府将军》做过片头片尾检测，标记和普通章节放在一起。
      let markers: [(String, Int, String)] = id.hasPrefix("e126308-")
        ? [("", 10, "IntroStart"), ("", 74, "IntroEnd"), ("", 3460, "CreditsStart")] : []
      let chapters = zip(["序章", "山脊", "海边", "歌声", "片尾"], sample(for: id).chapters).filter { $0.1 * second < ticks }
        .map { ($0.0, $0.1, "Chapter") } + markers
      return ["1080p WEB-DL", "1080p BluRay"].enumerated().map { index, name in
        [
          "Id": "\(id)-v\(index)", "ItemId": id, "Name": name, "Container": "mkv", "Protocol": "File", "Path": "/media/\(id)-\(index).mkv",
          "RunTimeTicks": ticks, "Size": index == 0 ? 4_830_000_000 : 11_260_000_000, "SupportsDirectPlay": true, "MediaStreams": streams,
          "Chapters": chapters.enumerated().map {
            ["Name": $1.0, "StartPositionTicks": $1.1 * second, "MarkerType": $1.2, "ChapterIndex": $0, "ImageTag": "1"] as JSON
          },
        ]
      }
    }

    /// 没有媒体服务器密钥的账号经 MoviePilot 看片：同一批条目换成 MoviePilot 的字段名。
    static func viaMoviePilot(_ action: String, _ query: [String: String]) -> UIPreviewReply? {
      let id = query["itemid"] ?? ""
      let title = Int(id.trimmingCharacters(in: .letters)).flatMap(Library.title)
      switch action {
      case "detail": return item(id).map { .ok(moviePilotItem($0)) } ?? .http(404, "Not Found")
      case "seasons":
        return .ok((title?.seasons ?? []).indices.map {
          ["item_id": "\(id)-\($0 + 1)", "item_type": "season", "title": "第 \($0 + 1) 季", "series_id": id, "season_number": $0 + 1] as JSON
        })
      case "season-episodes":
        let season = query["season"].flatMap(Int.init) ?? query["season_id"]?.split(separator: "-").last.flatMap { Int($0) }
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
      case "stream": return .file(sample(for: id).url, type: "video/x-matroska")
      case "progress": return .ok(["reported": true])
      default: return nil
      }
    }

    private static func moviePilotItem(_ item: JSON) -> JSON {
      let user = item["UserData"] as? JSON
      let position = user?["PlaybackPositionTicks"] as? Int ?? 0
      let id = item["Id"] as! String, isEpisode = item["Type"] as? String == "Episode"
      let title = id.split(separator: "-").first.flatMap { Int($0.trimmingCharacters(in: .letters)) }.flatMap(Library.title)
      let images = "\(UIPreviewBackend.mediaServerURL)/Items/\(id)/Images"
      let pairs: [(String, Any?)] = [
        ("item_id", item["Id"]), ("item_type", (item["Type"] as? String)?.lowercased()), ("title", item["Name"]),
        ("series_id", item["SeriesId"]), ("series_name", item["SeriesName"]), ("overview", item["Overview"]),
        ("premiere_date", (item["PremiereDate"] as? String).map { String($0.prefix(10)) }), ("season_number", item["ParentIndexNumber"]), ("episode_number", item["IndexNumber"]),
        ("tmdb_id", (item["ProviderIds"] as? JSON)?["Tmdb"]), ("duration_ms", milliseconds(item["RunTimeTicks"])), ("resume_position_ms", position / 10_000),
        ("original_title", isEpisode ? nil : title?.original), ("year", title?.year), ("rating", item["CommunityRating"]),
        ("official_rating", item["OfficialRating"]), ("genres", isEpisode ? nil : title?.genres),
        ("poster", isEpisode ? nil : "\(images)/Primary"), ("backdrop", isEpisode ? nil : "\(images)/Backdrop"),
        ("thumb", isEpisode ? "\(images)/Primary" : nil), ("people", isEpisode ? nil : title.map(people)),
        ("played", user?["Played"]), ("can_play", true),
        ("media_sources", (item["MediaSources"] as? [JSON])?.map { source -> JSON in
          [
            "id": source["Id"]!, "name": source["Name"]!, "container": "mkv", "duration_ms": milliseconds(source["RunTimeTicks"])!, "size": source["Size"]!,
            "streams": (source["MediaStreams"] as! [JSON]).map { stream -> JSON in
              let names = ["DisplayTitle": "display_title", "VideoRange": "video_range", "IsDefault": "is_default", "IsExternal": "is_external"]
              return Dictionary(uniqueKeysWithValues: stream.filter { $0.key != "ExtendedVideoType" }.map { (names[$0.key] ?? $0.key.lowercased(), $0.value) })
            },
          ]
        }),
      ]
      return pairs.reduce(into: ["server": "客厅 Emby", "server_type": "emby"]) { $0[$1.0] = $1.1 }
    }

    private static func milliseconds(_ ticks: Any?) -> Int? { (ticks as? Int).map { $0 / 10_000 } }

    private static func people(of title: UIPreviewTitle) -> [JSON] {
      title.cast.map {
        ["name": $0.name, "role": $0.role, "type": "Actor", "image": UIPreviewArtwork.url(.person, "\($0.id)")]
      } + title.crew.map { ["name": $0.name, "type": "Director", "image": UIPreviewArtwork.url(.person, "\($0.id)")] }
    }

    private static func playbackInfo(_ id: String) -> JSON { ["MediaSources": item(id)?["MediaSources"] ?? [], "PlaySessionId": "preview"] }

    /// 预览不访问真实网络。版本登记、更新检查和 TMDB/豆瓣直连都按“连不上”处理，正式代码本来就要能接受。
    private static func external(_ url: URL) -> UIPreviewReply? { .failure(.cannotConnectToHost) }
  }
#endif
