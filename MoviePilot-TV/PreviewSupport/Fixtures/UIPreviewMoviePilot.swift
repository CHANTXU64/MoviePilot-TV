#if DEBUG
  import Foundation
  import Synchronization

  /// MoviePilot 接口的默认回包，字段照 v3.4.1 的真实格式写，由正式代码自己解码。
  nonisolated enum UIPreviewMoviePilot {
    // 回包都是只读常量。`Any` 不满足 `Sendable`，所以下面的常量标 `nonisolated(unsafe)`。
    typealias JSON = [String: Any]
    private typealias Library = UIPreviewLibrary

    static let version = "v3.4.1"
    static let sites: [(id: Int, name: String)] = [(1, "示例站 A"), (2, "示例站 B"), (3, "示例站 C"), (4, "示例站 D"), (5, "示例站 E"), (6, "示例站 F")]

    private static let countryCodes = ["日本": "JP", "中国": "CN", "韩国": "KR", "英国": "GB", "法国": "FR"]

    // MARK: - 路由

    static func reply(to request: UIPreviewRequest) -> UIPreviewReply? {
      guard let endpoint = request.endpoint else { return nil }
      let parts = endpoint.split(separator: "/").map(String.init)
      let page = request.query["page"].flatMap(Int.init) ?? 1
      switch parts.first {
      case "login", "user", "plugin", "system", "widget", "rule", "site", "storage", "transfer":
        return administration(parts, request)
      case "dashboard", "download", "history": return activity(parts, request)
      case "mediaserver": return mediaServer(parts, request)
      case "subscribe": return subscribe(parts, request)
      case "search": return search(parts, request)
      case "media": return media(parts, request)
      case "tmdb": return tmdb(parts, page: page)
      case "douban": return douban(parts, request)
      case "recommend", "discover", "anilist", "bangumi":
        if parts.last == "source" { return .ok(parts[0] == "recommend" ? pluginShelves : pluginSources) }
        if parts.contains("credits") { return .json(page == 1 ? credits(lookUp(in: parts)?.cast ?? [], as: "character") : []) }
        return .json(shelf(for: endpoint + (request.query["mtype"] ?? ""), page: page))
      default: return nil
      }
    }

    private static let pluginShelves = [["name": "插件推荐", "api_path": "plugin/preview/hot", "type": "电影"]]
    private nonisolated(unsafe) static let pluginSources: [JSON] = []

    // MARK: - 账号、系统和设置

    static func login(_ name: String, administrator: Bool = true, id: Int = 1, permissions: JSON = [:]) -> JSON {
      [
        "access_token": "preview-\(name)", "token_type": "bearer", "super_user": administrator, "user_id": id,
        "user_name": name, "avatar": UIPreviewArtwork.url(.avatar, "\(id)"), "permissions": permissions,
      ]
    }

    private nonisolated(unsafe) static let users: [String: (id: Int, administrator: Bool, permissions: JSON)] = [
      "admin": (1, true, [:]),
      "妈妈": (2, false, ["discovery": true, "search": true, "subscribe": true, "manage": false]),
      "爸爸": (5, false, ["discovery": true, "search": true, "subscribe": true, "manage": true]),
      "访客": (4, false, ["discovery": true, "search": false, "subscribe": false, "manage": false]),
      "小朋友": (3, false, ["discovery": false, "search": false, "subscribe": false, "manage": false]),
    ]

    private static func signedInUser(
      _ request: UIPreviewRequest
    ) -> (name: String, user: (id: Int, administrator: Bool, permissions: JSON)) {
      let name = request.headers["Authorization"]?.replacing("Bearer preview-", with: "") ?? "admin"
      return (name, users[name] ?? (1, true, [:]))
    }

    private static func administration(_ parts: [String], _ request: UIPreviewRequest) -> UIPreviewReply? {
      switch parts.joined(separator: "/") {
      case "login/access-token":
        let form = URLComponents(string: "?" + String(decoding: request.body, as: UTF8.self))?.queryItems
        let name = form?.first { $0.name == "username" }?.value ?? "admin"
        guard let user = users[name] else { return .http(401, "用户名或密码错误") }
        return .json(login(name, administrator: user.administrator, id: user.id, permissions: user.permissions))
      case "user/current":
        let (name, user) = signedInUser(request)
        return .json([
          "id": user.id, "name": name, "is_superuser": user.administrator, "permissions": user.permissions,
          "avatar": UIPreviewArtwork.url(.avatar, "\(user.id)"),
        ])
      case "user":
        return .json(users.sorted { $0.value.id < $1.value.id }.map {
          ["id": $0.value.id, "name": $0.key, "is_superuser": $0.value.administrator, "avatar": UIPreviewArtwork.url(.avatar, "\($0.value.id)")] as JSON
        })
      case "plugin": return .json([])
      case "widget/context":
        return .ok([
          "version": 1, "owner": String(repeating: "a1b2c3d\(signedInUser(request).user.id)", count: 4), "availableContents": [],
        ])
      case "system/global", "system/global/user": return .ok(globalSettings)
      case "system/env":
        return .ok([
          "VERSION": version, "TMDB_API_KEY": "preview", "TMDB_API_DOMAIN": "api.themoviedb.org", "TMDB_LOCALE": "zh",
        ])
      case "system/setting/MediaServers": return .ok(["value": mediaServers])
      case "system/setting/public/IndexerSites": return .ok(["value": [1, 2, 3]])
      case "system/setting/public/Storages": return .ok(["value": [["name": "本地", "type": "local"], ["name": "115网盘", "type": "u115"]]])
      case "system/setting/public/Directories": return .ok(["value": directories])
      case "storage/directories": return .json(directories)
      case "storage/list", "storage/agent/list": return .json(UIPreviewDisc.list(request.body))
      case "system/setting/public/DefaultTvSubscribeConfig": return .ok(["value": JSON()])
      case "system/setting/SubscribeFilterRuleGroups": return .ok(["value": ["4K 优先"]])
      case "rule/custom" where request.method == "POST", "rule/groups" where request.method == "POST":
        addedRules.withLock { $0[parts[1], default: []].append(request.body) }
        return .ok()
      case "system/setting/CustomFilterRules": return .ok(["value": customRules + added("custom")])
      case "system/setting/UserFilterRuleGroups": return .ok(["value": ruleGroups + added("groups")])
      case "rule/custom": return .ok(["rules": customRules + added("custom")])
      case "rule/groups": return .ok(["rule_groups": ruleGroups + added("groups")])
      case "site": return .json(siteList)
      case "site/rss": return .json(siteList)
      case "transfer/queue": return .json([])
      case "transfer/manual": return .ok(transferPreview)
      case "system/runscheduler": return .ok()
      default: return request.method == "GET" ? nil : .ok()
      }
    }

    static func globalSettings(version: String) -> JSON {
      globalSettings.merging(["BACKEND_VERSION": version]) { $1 }
    }

    private nonisolated(unsafe) static let globalSettings: JSON = [
      "TMDB_IMAGE_DOMAIN": "image.tmdb.org", "BANGUMI_PROXY_ENABLE": false, "BACKEND_VERSION": version,
      "FRONTEND_VERSION": version, "GLOBAL_IMAGE_CACHE": false, "RECOGNIZE_SOURCE": "themoviedb",
      "USER_UNIQUE_ID": "preview", "SUBSCRIBE_SHARE_MANAGE": true, "AI_AGENT_ENABLE": true,
    ]

    private nonisolated(unsafe) static let mediaServers: [JSON] = [
      ["name": "客厅 Emby", "type": "emby", "enabled": true,
        "config": ["host": UIPreviewBackend.mediaServerURL, "apikey": "preview", "username": "admin"]]
    ]
    private nonisolated(unsafe) static let directories: [JSON] = [
      ["name": "电影", "storage": "local", "download_path": "/downloads/movie/", "library_path": "/media/movie/",
        "library_storage": "local", "transfer_type": "link", "scraping": true],
      ["name": "剧集", "storage": "local", "download_path": "/downloads/tv/", "library_path": "/media/tv/",
        "library_storage": "local", "transfer_type": "link", "scraping": true],
    ]
    private nonisolated(unsafe) static let customRules: [JSON] = [
      ["id": "4KDV", "name": "4K 杜比视界", "include": ["2160p.*(DV|DoVi)"]],
      ["id": "CNSUB", "name": "中文字幕", "include": ["中字|简中|双语"]],
      ["id": "NOSMALL", "name": "排除过小文件", "size_range": "1000-100000"],
    ]
    private nonisolated(unsafe) static let ruleGroups: [JSON] = [
      ["name": "4K 优先", "rule_string": "4KDV & CNSUB > 4KDV > CNSUB", "media_type": "", "category": ""],
      ["name": "动画", "rule_string": "CNSUB", "media_type": "电视剧", "category": "日番"],
    ]
    private nonisolated(unsafe) static let siteList: [JSON] = sites.map {
      ["id": $0.id, "name": $0.name, "domain": "site\($0.id).preview", "url": "https://site\($0.id).preview/", "is_active": true]
    }
    private nonisolated(unsafe) static let transferPreview: JSON = [
      "summary": ["total": 2, "success": 1, "failed": 1],
      "items": [
        ["source": "/downloads/tv/Severance.S02E01.2160p.mkv", "target": "/media/tv/人生切割术 (2022)/Season 2/人生切割术 - S02E01.mkv",
          "success": true, "type": "电视剧", "title": "人生切割术", "season": 2, "episode": 1],
        ["source": "/downloads/tv/Severance.S02.Extras.mkv", "success": false, "message": "未识别到集数"],
      ],
    ]

    // MARK: - 首页的媒体服务器

    private static func mediaServer(_ parts: [String], _ request: UIPreviewRequest) -> UIPreviewReply? {
      switch parts.dropFirst().first {
      case "clients": return .json(mediaServers)
      case "account-bindings":
        return .ok([["server": "客厅 Emby", "server_type": "emby", "status": "bound", "remote_username": signedInUser(request).name]])
      case "latest": return .json([204541, 693134, 129, 87108, 872585, 209867, 842675, 438631, 496243, 10997].compactMap(latest))
      case "playing":
        return .json([
          playing(95396), playing(693134), playing(126308), playing(37854), playing(496243),
        ].compactMap { $0 })
      case "library" where request.query["server"] == secondServer:
        return .json([library("films", "纪录片", "电影", 58), library("music", "演唱会", "电影", 23)])
      case "library" where request.query["server"] == localServer:
        // 内置本地库第一次扫描没做完、硬盘没挂上时，列表里只有这两种提示。
        return .json([("films", "纪录片", "indexing"), ("music", "演唱会", "offline")].map { id, name, state in
          ["id": "local-\(id)", "item_id": "local-\(id)", "name": name, "type": "电影", "server_type": "local", "index_state": state] as JSON
        })
      case "library": return .json(libraries)
      case "browse" where parts.last == "index": return .ok(["entries": nameIndex(request.query)])
      case "browse": return .json(request.query["parent_id"] == nil ? browse(request.query) : collection)
      case "favorites" where parts.last == "status": return .ok(isFavorite(request.query["item_id"] ?? ""))
      case "favorites": return .json(request.query["page"] ?? "1" == "1" ? favorites : [])
      case "favorite":
        let body = (try? JSONSerialization.jsonObject(with: request.body) as? JSON) ?? [:]
        let id = "\(body["item_id"] ?? "")", isOn = body["favorite"] as? Bool == true
        favoriteIDs.withLock { isOn ? $0.insert(id, at: 0) : $0.removeAll { $0 == id } }
        return .ok(isOn)
      case "played":
        let body = (try? JSONSerialization.jsonObject(with: request.body) as? JSON) ?? [:]
        return .ok(body["played"] as? Bool == true)
      case "episodes":
        guard let title = Int(parts[2].dropFirst()).flatMap(Library.title), let season = parts.last.flatMap(Int.init) else { return .ok() }
        return .ok(Dictionary(uniqueKeysWithValues: (0..<Library.episodesInLibrary(title, season: season)).map {
          ("\($0 + 1)", title.episodeItemID(season, $0 + 1))
        }))
      case "filters": return .json(["genres": ["动画", "剧情", "科幻", "悬疑", "犯罪"], "years": [2024, 2023, 2022, 2021, 2019]])
      case "exists": return .ok(["item": exists(request.query)])
      case "play": return .ok(["url": "emby://items/preview/\(parts.last ?? "")", "item_id": parts.last ?? "", "server_id": "preview"])
      case "notexists": return .json(missingSeasons(in: request.body))
      case let action?:
        return UIPreviewEmby.viaMoviePilot(action, request.query) ?? (request.method == "GET" ? nil : .ok())
      case nil: return nil
      }
    }

    static let secondServer = "书房 Jellyfin"
    nonisolated(unsafe) static let twoServers: [JSON] = mediaServers + [
      ["name": secondServer, "type": "jellyfin", "enabled": true, "config": ["host": "http://192.168.1.21:8096", "apikey": "preview"]]
    ]
    private static let localServer = "MoviePilot Local"
    /// 再加上 MoviePilot 自带的本地媒体库。
    nonisolated(unsafe) static let withLocalServer: [JSON] = mediaServers + [["name": localServer, "type": "local", "enabled": true]]
    static let invalidBinding = UIPreviewReply.http(403, "媒体服务器账号绑定已失效，请重新绑定")

    private static func image(_ item: String, _ kind: String = "Primary") -> String {
      "\(UIPreviewBackend.mediaServerURL)/Items/\(item)/Images/\(kind)"
    }

    private static func latest(_ id: Int) -> JSON? {
      guard let title = Library.title(id) else { return nil }
      return [
        "id": title.itemID, "item_id": title.itemID, "server_id": "preview", "title": title.title, "subtitle": title.year,
        "type": title.type, "item_type": title.isMovie ? "Movie" : "Series", "image": image(title.itemID),
        "link": "\(UIPreviewBackend.mediaServerURL)/web/index.html#!/item?id=\(title.itemID)", "server_type": "emby",
        "year": title.year, "favorite": isFavorite(title.itemID), "played": Library.watched.contains(title.id),
      ]
    }

    /// 正在看的电影，或正在看的剧看到的那一集。
    private static func playing(_ id: Int) -> JSON? {
      guard var item = latest(id), let title = Library.title(id) else { return nil }
      item["percent"] = UIPreviewEmby.watchedPercent(title)
      guard let (season, episode) = Library.watching[id] else {
        item["image"] = image(title.itemID, "Backdrop")
        return item
      }
      let itemID = title.episodeItemID(season, episode)
      return item.merging([
        "id": itemID, "item_id": itemID, "item_type": "Episode", "subtitle": "S\(season):\(episode) - \(Library.episodeName(title, season, episode))",
        "image": image(itemID), "favorite": isFavorite(itemID),
      ]) { $1 }
    }

    private static let defaultFavorites = ["693134", "s209867", "129", "s95396", "872585", "e126308-1-4", "s204541"]
    /// 在场景里收藏和取消收藏的条目，最近收藏的在最前。
    private static let favoriteIDs = Mutex<[String]>(defaultFavorites)
    private static func isFavorite(_ id: String) -> Bool { favoriteIDs.withLock { $0.contains(id) } }

    private static var favorites: [JSON] {
      favoriteIDs.withLock { $0 }.compactMap { id in
        let numbers = id.split(separator: "-").compactMap { Int($0.trimmingCharacters(in: .letters)) }
        guard let title = numbers.first.flatMap(Library.title), var item = latest(title.id) else { return nil }
        if numbers.count == 3 {
          item.merge([
            "id": id, "item_id": id, "item_type": "Episode", "title": Library.episodeName(title, numbers[1], numbers[2]), "image": image(title.itemID),
            "played": Library.isWatched(title, numbers[1], numbers[2]),
            "subtitle": "\(title.title) · S\(numbers[1])E\(numbers[2])",
          ]) { $1 }
        }
        item["server"] = "客厅 Emby"
        item["favorite"] = true
        return item
      }
    }

    private static func library(_ id: String, _ name: String, _ type: String, _ count: Int) -> JSON {
      [
        "id": id, "item_id": id, "server_id": "preview", "name": name, "type": type, "item_count": count, "server_type": "emby",
        "link": "\(UIPreviewBackend.mediaServerURL)/web/index.html#!/videos?parentId=\(id)", "image": UIPreviewArtwork.url(.library, id),
      ]
    }

    static var familyLibrary: JSON { library("family", "家庭录像", "未知", UIPreviewEmby.videos.count + 2) }
    static var libraries: [JSON] {
      [library("movies", "电影", "电影", 1286), library("shows", "剧集", "电视剧", 342), library("anime", "动画", "电视剧", 97)]
    }

    /// 一个库里的全部条目，按请求的顺序排好。
    private static func browseItems(_ query: [String: String]) -> [JSON] {
      let library = query["library_id"] ?? "movies"
      let source =
        switch library {
        case "shows": (Library.shows + Library.shelvedShows).filter { !$0.genres.contains("动画") }
        case "anime": (Library.shows + Library.shelvedShows).filter { $0.genres.contains("动画") }
        case "family": Library.movies.filter { [129, 10997].contains($0.id) }
        default: Library.movies + Library.shelvedMovies
        }
      var items: [JSON] = source.filter { Library.inLibrary.contains($0.id) }.map { title in
        [
          "item_id": title.itemID, "item_type": title.isMovie ? "Movie" : "Series",
          "media_type": title.type, "server_type": "emby", "server": "客厅 Emby", "title": title.title, "year": title.year,
          "poster": image(title.itemID), "played": Library.watched.contains(title.id), "unplayed_count": Library.unwatchedEpisodes(title),
          "favorite": isFavorite(title.itemID),
        ]
      }
      // 设置里打开「显示独立视频」后，混合内容的库才会要 Video。
      if library == "family", query["item_type"]?.contains("Video") == true {
        items = UIPreviewEmby.videos.map {
          ["item_id": $0.id, "item_type": "Video", "server_type": "emby", "server": "客厅 Emby", "title": $0.title, "thumb": image($0.id), "played": false]
        } + items
      }
      if library == "movies" {
        items.insert(["item_id": "c726871", "item_type": "BoxSet", "server_type": "emby", "title": "沙丘（系列）", "poster": image("438631")], at: 2)
      }
      if let played = query["played_filter"] { items = items.filter { ($0["played"] as? Bool == true) == (played == "played") } }
      if let keyword = query["keyword"] { items = items.filter { ($0["title"] as! String).contains(keyword) } }
      if query["sort_by"] == "name" { items.sort { pinyin($0) < pinyin($1) } }
      return query["sort_by"] == "name" && query["sort_order"] == "desc" ? items.reversed() : items
    }

    private static func pinyin(_ item: JSON) -> String {
      (item["title"] as! String).applyingTransform(.mandarinToLatin, reverse: false)!.applyingTransform(.stripDiacritics, reverse: false)!.uppercased()
    }

    private static func browse(_ query: [String: String]) -> JSON {
      let start = query["start_index"].flatMap(Int.init) ?? 0
      let items = browseItems(query)
      let page = items.dropFirst(start).prefix(query["limit"].flatMap(Int.init) ?? 30)
      return ["items": Array(page), "has_more": start + page.count < items.count, "next_start_index": start + page.count]
    }

    private static func nameIndex(_ query: [String: String]) -> [JSON] {
      var letters: Set<Character> = []
      return browseItems(query.merging(["sort_by": "name"]) { $1 }).enumerated().compactMap { offset, item in
        let letter = pinyin(item).first!
        guard letters.insert(letter).inserted else { return nil }
        return ["letter": "\(letter)", "offset": offset, "item_id": item["item_id"]!]
      }
    }

    private static var collection: JSON {
      let items: [JSON] = Library.movies.filter { $0.collection == 726871 }.map {
        ["item_id": $0.itemID, "item_type": "Movie", "media_type": "电影", "server_type": "emby", "title": $0.title, "year": $0.year,
          "poster": image($0.itemID), "played": Library.watched.contains($0.id)]
      }
      return ["items": items, "has_more": false]
    }

    private static func exists(_ query: [String: String]) -> JSON {
      guard let title = (query["media_id"] ?? query["tmdbid"]).flatMap(lookUp), Library.inLibrary.contains(title.id) else { return [:] }
      return ["id": title.itemID, "server": "客厅 Emby"]
    }

    private static func missingSeasons(in body: Data) -> [JSON] {
      let media = try? JSONSerialization.jsonObject(with: body) as? JSON
      let raw = media?["tmdb_id"] ?? media?["tmdbid"] ?? media?["media_id"]
      guard let title = Int("\(raw ?? 0)").flatMap(Library.title) else { return [] }
      return title.seasons.enumerated().compactMap { index, count in
        let have = Library.episodesInLibrary(title, season: index + 1)
        guard have < count else { return nil }
        // 空列表表示整季都没有。
        return ["season": index + 1, "episodes": have == 0 ? [] : Array(have + 1...count), "total_episode": count, "start_episode": 1]
      }
    }

    // MARK: - 片子

    static func media(_ title: UIPreviewTitle, detailed: Bool = false) -> JSON {
      var json: JSON = [
        "source": "themoviedb", "media_source": "themoviedb", "media_id": "\(title.id)", "tmdb_id": title.id,
        "title": title.title, "original_title": title.original, "type": title.type, "year": title.year,
        "poster_path": UIPreviewArtwork.url(.poster, "\(title.id)"), "backdrop_path": UIPreviewArtwork.url(.backdrop, "\(title.id)"),
        "overview": title.overview, "vote_average": title.vote, "release_date": title.date,
      ]
      if !title.isMovie { json["number_of_seasons"] = title.seasons.count }
      guard detailed else { return json }
      json["douban_id"] = title.doubanID
      json["runtime"] = title.runtime
      json["genres"] = title.genres.enumerated().map { ["id": $0.offset, "name": $0.element] }
      json["production_countries"] = [["iso_3166_1": countryCodes[title.country] ?? "US", "name": title.country]]
      json["directors"] = title.crew.map { ["id": $0.id, "name": $0.name, "job": "Director", "profile_path": "/person-\($0.id).jpg"] }
      json["actors"] = Array(credits(title.cast, as: "character").prefix(4))
      if !title.isMovie { json["season_info"] = seasons(of: title) }
      return json
    }

    /// 豆瓣、Bangumi 和 AniList 的条目只有自己的编号，没有 TMDB 的，要另外识别。
    static func media(_ title: UIPreviewTitle, from source: String, detailed: Bool = false) -> JSON {
      var json = media(title, detailed: detailed)
      guard source != "themoviedb" else { return json }
      let id: Any = source == "douban" ? title.doubanID : title.id
      json["tmdb_id"] = nil
      json["douban_id"] = nil
      return json.merging(["source": source, "media_source": source, "media_id": "\(id)", "\(source)_id": id]) { $1 }
    }

    /// 编号可能带来源（`douban:30693134`），豆瓣的编号另算。
    private static func lookUp(_ raw: String) -> UIPreviewTitle? {
      guard let number = raw.split(separator: ":").last.flatMap({ Int($0) }) else { return nil }
      return Library.title(number) ?? Library.title(number - 30_000_000)
    }

    /// 地址里带的片子编号。
    private static func lookUp(in parts: [String]) -> UIPreviewTitle? { parts.lazy.compactMap(lookUp).first }

    static func seasons(of title: UIPreviewTitle) -> [JSON] {
      title.seasons.enumerated().map { index, count in
        [
          "air_date": Library.airDate(title, index + 1, 1), "episode_count": count, "name": "第 \(index + 1) 季",
          "overview": index == 0 ? title.overview : "", "poster_path": "/poster-\(title.id).jpg", "season_number": index + 1,
          "vote_average": title.vote - Double(index) * 0.1,
        ]
      }
    }

    static func episodes(of title: UIPreviewTitle, season: Int) -> [JSON] {
      guard title.seasons.indices.contains(season - 1) else { return [] }
      let count = title.seasons[season - 1]
      return (1...count).map { number in
        let isUpcoming = (Library.airingDay(title.id, season, number) ?? -1) > 0
        return [
          "id": title.id * 1000 + season * 100 + number, "episode_number": number, "season_number": season,
          "name": Library.episodeName(title, season, number), "overview": isUpcoming ? "" : Library.episodeOverview(number),
          "still_path": isUpcoming ? NSNull() : "/still-\(title.id)-\(season)-\(number).jpg",
          "air_date": Library.airDate(title, season, number),
          "runtime": title.runtime, "vote_average": isUpcoming ? 0 : title.vote - Double(number % 4) * 0.1,
        ]
      }
    }

    private static func media(_ parts: [String], _ request: UIPreviewRequest) -> UIPreviewReply? {
      let query = request.query
      switch parts.dropFirst().first {
      case "status":
        let cards = (try? JSONSerialization.jsonObject(with: request.body) as? [JSON]) ?? []
        return .ok(cards.map { card -> JSON in
          guard let title = (card["media_id"] as? String).flatMap(lookUp), Library.inLibrary.contains(title.id) else { return ["item_id": NSNull(), "subscribed": false] }
          return ["item_id": title.itemID, "server": "客厅 Emby", "subscribed": false]
        })
      case "source": return .ok([
        ["name": "TheMovieDb", "media_source": "themoviedb", "media_types": ["电影", "电视剧"]],
        ["name": "豆瓣", "media_source": "douban", "media_types": ["电影", "电视剧"]],
        ["name": "Bangumi", "media_source": "bangumi", "media_types": ["电视剧"]],
      ])
      case "search": return .json(searchMedia(query))
      case "recognize":
        let title = Library.byID.values.first { $0.title == query["title"] } ?? Library.movies[0]
        return .json(["media_info": media(title, detailed: true)])
      case "mapping":
        // 查询已有关系的参数在地址里，按下「TMDB」时查找的在正文里。
        let body = (try? JSONSerialization.jsonObject(with: request.body) as? JSON) ?? query
        guard let id = body["media_id"].map({ "\($0)" }), let title = lookUp(id) else { return .json(NSNull()) }
        return .json([
          "media_source": body["media_source"] ?? "", "media_id": id, "type": title.type, "season": NSNull(),
          "tmdb_id": title.id, "tmdb_type": title.isMovie ? "movie" : "tv", "tmdb_season": NSNull(),
        ])
      case "seasons":
        let title = query["media_id"].flatMap(lookUp) ?? Library.byID.values.first { $0.title == query["title"] }
        return .json(title.map(seasons) ?? [])
      case "groups":
        return .json(parts.last == "37854" ? [["id": "group-arc", "name": "按篇章", "group_count": 12, "episode_count": 1100]] : [])
      case "group": return .json(Library.title(37854).map(seasons) ?? [])
      case let id?:
        guard let title = lookUp(id) else { return .http(404, "没有找到媒体信息") }
        let source = query["media_source"] ?? id.split(separator: ":").dropLast().first.map(String.init) ?? "themoviedb"
        return .json(media(title, from: source == "tmdb" ? "themoviedb" : source, detailed: true))
      default: return nil
      }
    }

    /// 每个货架的内容不同，但每次打开都一样。
    private static func shelf(for path: String, page: Int) -> [JSON] {
      guard page <= 3 else { return [] }
      let origin = ["douban", "bangumi", "anilist"].first(where: path.contains) ?? "themoviedb"
      let source =
        if path.contains("movie") || path.contains("showing") { Library.movies }
        else if ["bangumi", "anilist"].contains(origin) { (Library.shows + Library.shelvedShows).filter { $0.genres.contains("动画") } }
        else if path.contains("tv") { Library.shows }
        else { Library.all }
      let offset = path.unicodeScalars.reduce(page) { $0 + Int($1.value) } % source.count
      return (source[offset...] + source[..<offset]).map { media($0, from: origin) }
    }

    private static func credits(_ people: [UIPreviewPerson], as field: String) -> [JSON] {
      people.map {
        ["id": "\($0.id)", "source": "themoviedb", "name": $0.name, "original_name": $0.original, field: $0.role, "profile_path": "/person-\($0.id).jpg"]
      }
    }

    private static func tmdb(_ parts: [String], page: Int) -> UIPreviewReply? {
      let id = parts.lazy.compactMap { Int($0) }.first ?? 0
      switch parts.dropFirst().first {
      case "recommend", "similar":
        return .json(shelf(for: parts[1] + (Library.title(id)?.isMovie == false ? "tv" : "movie"), page: page))
      case "credits": return .json(page == 1 ? credits(lookUp(in: parts)?.cast ?? [], as: "character") : [])
      case "collection": return .json(page == 1 ? Library.movies.filter { $0.collection == id }.map { media($0) } : [])
      case "person":
        if parts.contains("credits") {
          let works = Library.all.filter { ($0.cast + $0.crew).contains { $0.id == id } }
          return .json(page == 1 ? works.map { media($0) } : [])
        }
        guard let person = Library.people.first(where: { $0.id == id }) else { return .http(404, "没有找到人物信息") }
        let more: JSON = id == 1_190_668 ? ["birthday": "1995-12-27", "place_of_birth": "美国纽约", "biography": chalamet] : [:]
        return .json([
          "id": "\(person.id)", "source": "themoviedb", "name": person.name, "original_name": person.original,
          "profile_path": "/person-\(person.id).jpg", "known_for_department": person.role == "导演" ? "Directing" : "Acting",
          "also_known_as": [person.original],
        ].merging(more) { $1 })
      default:
        guard let title = Library.title(id), let season = parts.last.flatMap(Int.init), parts.count == 3 else { return nil }
        return .json(episodes(of: title, season: season))
      }
    }

    private static let chalamet = """
      提莫西·查拉梅，演员，1995 年出生于美国纽约，母亲曾是百老汇舞者。他在拉瓜迪亚艺术高中学习表演，早年出演过电视剧《国土安全》。

      2014 年，他在《星际穿越》里饰演少年汤姆。2017 年凭《请以你的名字呼唤我》获得奥斯卡最佳男主角提名，同年出演《伯德小姐》。此后参演《小妇人》《法兰西特派》《旺卡》，并在《沙丘》系列中饰演保罗·厄崔迪。

      2024 年，他在《无名小辈》里饰演鲍勃·迪伦，再次获得奥斯卡最佳男主角提名。
      """

    private static func douban(_ parts: [String], _ request: UIPreviewRequest) -> UIPreviewReply? {
      let start = request.query["start"].flatMap(Int.init) ?? 0
      let author = { (name: String, id: Int) -> JSON in ["id": "\(id)", "name": name, "avatar": UIPreviewArtwork.url(.avatar, "\(id)")] }
      switch parts.dropFirst().first {
      case "comments", "interests":
        let texts = [
          "开场十分钟就把人拉进去，后面一点没松劲。", "配乐一响就起鸡皮疙瘩。", "节奏比想象中慢，但结尾把所有铺垫都收回来了。看完只想马上再看一遍，也想推荐给身边每一个人。",
          "视觉满分，感情线略薄。", "三刷，每次都能看到新的细节。",
        ]
        let items: [JSON] = (start..<min(start + 10, 24)).map {
          ["id": "c\($0)", "comment": texts[$0 % texts.count], "rating": Double($0 % 3 + 3), "vote_count": 1200 - $0 * 37,
            "create_time": Library.time(hoursAgo: Double($0) * 30), "author": author("影迷\($0 + 1)号", 100 + $0)]
        }
        return .ok(["start": start, "count": items.count, "total": 24, "items": items])
      case "reviews":
        let items: [JSON] = (start..<min(start + 10, 8)).map {
          ["id": "r\($0)", "title": ["没有人能选择自己的命运", "说到底是一个关于相信的故事", "为什么我不喜欢这个结局"][$0 % 3],
            "abstract": """
              它真正讲的不是英雄，而是人们为什么需要英雄。镜头一次次拉远，让人物变成画面里的一个黑点，我们才意识到他要对抗的东西有多大。

              最打动我的是几场安静的戏。没有配乐，也没有解释，两个人只是坐着，把该说的话说完。后面所有的选择都从这里来。

              节奏确实不快，有几段可以更短。但等到最后，前面埋下的每一处细节都有了着落，回头再看，那些慢下来的地方反而最值得。
              """,
            "rating": Double($0 % 2 + 4), "useful_count": 860 - $0 * 50, "create_time": Library.time(hoursAgo: Double($0) * 50),
            "author": author("长评作者\($0 + 1)", 200 + $0)]
        }
        return .ok(["start": start, "count": items.count, "total": 8, "items": items])
      case "credits", "recommend": return .json(parts[1] == "credits" ? credits(lookUp(in: parts)?.cast ?? [], as: "character") : shelf(for: "douban", page: 1))
      default: return nil
      }
    }

    // MARK: - 搜索

    private static func searchMedia(_ query: [String: String]) -> [JSON] {
      guard (query["page"].flatMap(Int.init) ?? 1) == 1 else { return [] }
      let keyword = query["title"] ?? ""
      func matches(_ values: String...) -> Bool { values.contains { $0.localizedCaseInsensitiveContains(keyword) } }
      switch query["type"] {
      case "person":
        return credits(Library.people.filter { matches($0.name, $0.original) }, as: "character")
      case "collection":
        guard matches("沙丘（系列）") else { return [] }
        return [[
          "source": "themoviedb", "title": "沙丘（系列）", "type": "合集", "collection_id": 726871, "tmdb_id": 726871,
          "poster_path": UIPreviewArtwork.url(.poster, "693134"), "backdrop_path": UIPreviewArtwork.url(.backdrop, "693134"),
          "overview": "沙漠星球上的权力、信仰与生存。",
        ]]
      default:
        let hits = Library.all.filter { matches($0.title, $0.original) }
        return hits.map { media($0) }
      }
    }

    private static func search(_ parts: [String], _ request: UIPreviewRequest) -> UIPreviewReply? {
      if parts.contains("subtitle") { return subtitles(isStream: parts.last == "stream") }
      let page = request.query["page"].flatMap(Int.init) ?? 0
      guard parts.last == "stream" else { return .ok(torrents) }
      return finishedSearch(page == 0 ? torrents : [], page: page, sources: sites.prefix(3).map { ($0.id, $0.name, nil) })
    }

    /// 最后一包 `replace` 带齐结果和每个站点的情况，之后的 `done` 只表示结束。
    private static func finishedSearch(
      _ items: [JSON], page: Int = 0, sources: [(id: Int, name: String, error: String?)]
    ) -> UIPreviewReply {
      .stream([
        ["type": "progress", "text": "正在搜索 示例站 A …", "value": 20],
        ["type": "append", "items": Array(items.prefix(2)), "text": "示例站 A 搜索完成，返回 2 条资源", "value": 50],
        [
          "type": "replace", "items": items, "total_items": items.count, "value": 100,
          "sources": sources.map {
            ["source": "\($0.id)", "site_name": $0.name, "page": page, "can_continue": page == 0 && $0.id == 1, "error": $0.error ?? NSNull()] as JSON
          },
        ],
        ["type": "done", "total_items": items.count, "value": 100],
      ])
    }

    /// 搜索一直没结束的样子：已到的结果和进度停在画面上。
    static var unfinishedSearch: UIPreviewReply {
      .stream(
        [
          ["type": "progress", "text": "正在搜索 示例站 A …", "value": 20],
          ["type": "append", "items": Array(torrents.prefix(2)), "text": "示例站 A 搜索完成，返回 2 条资源", "value": 45],
        ], ends: false)
    }

    static var partlyFailedSearch: UIPreviewReply {
      finishedSearch(Array(torrents.prefix(3)), sources: [(1, "示例站 A", nil), (2, "示例站 B", "站点登录已失效"), (3, "示例站 C", "连接超时")])
    }

    static var emptySearch: UIPreviewReply { finishedSearch([], sources: [(2, "示例站 B", nil), (3, "示例站 C", nil)]) }

    nonisolated(unsafe) static let torrents: [JSON] = {
      let releases: [(String, String, String, Int64, Int, String, [String])] = [
        ("Dune.Part.Two.2024.2160p.UHD.BluRay.REMUX.DV.HDR.HEVC.TrueHD.7.1.Atmos-HarborHD", "沙丘2 / 沙丘：第二部 | 原盘 杜比视界 次世代音轨 内封简繁英字幕", "REMUX", 82_300_000_000, 214, "免费", ["中字", "杜比视界"]),
        ("Dune.Part.Two.2024.2160p.WEB-DL.DDP5.1.Atmos.DV.H.265-LanternWEB", "沙丘2 | 内封简中字幕", "WEB-DL", 25_600_000_000, 986, "2X免费", ["中字"]),
        ("Dune.Part.Two.2024.1080p.BluRay.x265.10bit.DTS-HD.MA.7.1-PaperBoat", "沙丘2 | 国英双语 简英双字", "BluRay", 14_200_000_000, 422, "50%", ["国语", "中字"]),
        ("Dune.Part.Two.2024.1080p.WEB-DL.DDP5.1.H.264-MapleWEB", "沙丘2", "WEB-DL", 8_900_000_000, 77, "普通", []),
        ("[沙丘2].Dune.Part.Two.2024.2160p.UHD.Blu-ray.HEVC.TrueHD.7.1-HarborHD", "沙丘2 | DIY 简繁字幕 菜单修改 全花絮 双层 100G 原盘", "BluRay", 96_700_000_000, 31, "免费", ["DIY", "中字"]),
        ("Dune.Part.Two.2024.720p.HDTV.x264-QuietTV", "", "HDTV", 3_100_000_000, 0, "普通", []),
      ]
      return releases.enumerated().map { index, item in
        let site = sites[index % 3]
        let factor = ["免费": 0.0, "2X免费": 0.0, "50%": 0.5][item.5] ?? 1
        return [
          "media_info": media(Library.movies[0]),
          "meta_info": [
            "title": item.0, "name": "沙丘2", "year": "2024", "season_episode": "", "subtitle": item.1, "edition": item.2,
            "resource_pix": item.0.contains("2160p") ? "2160p" : item.0.contains("1080p") ? "1080p" : "720p",
            "resource_team": item.0.split(separator: "-").last.map(String.init) ?? "",
            "video_encode": item.0.contains("HEVC") || item.0.contains("265") ? "H265" : "H264",
          ],
          "torrent_info": [
            "site": site.id, "site_name": site.name, "site_order": site.id, "title": item.0, "description": item.1,
            "enclosure": "https://site\(site.id).preview/download/\(index)", "page_url": "https://site\(site.id).preview/details/\(index)",
            "size": item.3, "seeders": item.4, "peers": item.4 / 6, "pubdate": Library.time(hoursAgo: Double(index * 40 + 3)),
            "uploadvolumefactor": item.5.hasPrefix("2X") ? 2.0 : 1.0, "downloadvolumefactor": factor, "volume_factor": item.5,
            "pri_order": 100 - index, "labels": item.6,
          ],
        ]
      }
    }()

    nonisolated(unsafe) static let subtitleItems: [JSON] = [
      ["site": 1, "site_name": "示例站 A", "title": "沙丘2 简体中文 官方字幕", "description": "Dune.Part.Two.2024.2160p.WEB-DL.DDP5.1.Atmos.DV.H.265-LanternWEB", "language": "简体中文", "size": 126_000, "grabs": 2380, "uploader": "字幕组", "subtitle_id": "1"],
      ["site": 1, "site_name": "示例站 A", "title": "沙丘2 简英双语特效字幕", "description": "Dune.Part.Two.2024.2160p.UHD.BluRay.REMUX", "language": "简英双语", "size": 1_860_000, "grabs": 964, "uploader": "特效组", "subtitle_id": "2"],
      ["site": 2, "site_name": "示例站 B", "title": "Dune Part Two 2024 English SDH", "description": "", "language": "英语", "size": 98_000, "grabs": 12, "uploader": "", "subtitle_id": "3"],
    ].enumerated().map { index, item in
      (item as JSON).merging(
        ["enclosure": "https://site1.preview/subtitle/\(index)", "pubdate": Library.time(hoursAgo: Double(index * 90 + 5))]) { $1 }
    }

    private static func subtitles(isStream: Bool) -> UIPreviewReply {
      guard isStream else { return .ok(subtitleItems) }
      return .stream([
        ["type": "progress", "text": "正在搜索字幕 …", "value": 40],
        ["type": "done", "items": subtitleItems, "total_items": subtitleItems.count, "value": 100],
      ])
    }

    // MARK: - 订阅

    private struct Subscription {
      let id: Int
      let title: Int
      var season: Int?
      var state = "R"
      /// 已下载的集，不写就是已入库的那几集。
      var have: [Int]?
      var total = 0
      var execution: JSON?
      var user = "admin"
      var more: JSON = [:]
    }

    private static func search(_ state: String, _ more: JSON = [:]) -> JSON {
      ["source": "scheduled", "batch_id": "b1", "state": state, "updated_at": Library.iso(hoursAgo: 1)].merging(more) { $1 }
    }

    /// 每种状态至少一条，订阅页一打开就都看得到。《葬送的芙莉莲》第 6 集下完了，但没整理成功，所以还没入库。
    private nonisolated(unsafe) static let subscriptions: [Subscription] = [
      .init(id: 1, title: 209867, season: 2, have: Array(1...6), total: 10, execution: search("completed", ["submitted_count": 1])),
      .init(id: 2, title: 95396, season: 2, total: 10),
      .init(id: 3, title: 157336),
      .init(id: 4, title: 136315, season: 3, state: "S", total: 10, user: "妈妈"),
      .init(id: 5, title: 100088, season: 2, state: "N", total: 7),
      .init(id: 6, title: 125988, season: 2, total: 10, execution: search("completed", ["submitted_count": 0])),
      .init(id: 7, title: 119051, season: 3, state: "P", total: 1),
      .init(id: 8, title: 37854, season: 22, total: 60),
      .init(id: 9, title: 1_011_985, execution: search("failed", ["error": "站点连接超时"]), user: "妈妈"),
      .init(id: 10, title: 94605, season: 2, total: 9, execution: search("running", ["phase": "searching"])),
      .init(id: 11, title: 220_102, season: 1, total: 30,
        execution: search("running", ["phase": "waiting_site_budget", "next_run_at": Library.iso(hoursAgo: -0.5)])),
      .init(id: 12, title: 806704),
      .init(id: 13, title: 872585, more: ["best_version": 1, "current_priority": 60]),
    ]

    /// 多少小时以前订阅的。
    private static func age(of id: Int) -> Double { [5, 11, 99].contains(id) ? 0.2 : Double(id * 60) }

    private static func json(_ item: Subscription) -> JSON {
      let title = Library.title(item.title)!
      var json: JSON = [
        "id": item.id, "name": title.title, "year": title.year, "type": title.type, "tmdbid": title.id, "media_source": "themoviedb",
        "media_id": "\(title.id)", "poster": UIPreviewArtwork.url(.poster, "\(title.id)"),
        "backdrop": UIPreviewArtwork.url(.backdrop, "\(title.id)"), "vote": title.vote, "description": title.overview,
        "state": item.state, "username": item.user, "date": Library.time(hoursAgo: age(of: item.id)),
        "last_update": Library.time(hoursAgo: Double(item.id)), "sites": [1, 2], "best_version": 0, "search_imdbid": 0,
        "filter_groups": ["4K 优先"], "resolution": "2160p",
      ]
      if let season = item.season {
        json["season"] = season
        json["total_episode"] = item.total
        json["start_episode"] = 1
        let have = item.have ?? Array((1...item.total).prefix(Library.episodesInLibrary(title, season: season)))
        json["lack_episode"] = item.total - have.count
        json["note"] = have
      }
      if let execution = item.execution { json["execution_status"] = execution }
      return json.merging(item.more) { $1 }
    }

    nonisolated(unsafe) static let subscriptionList: [JSON] = subscriptions.map(json)

    /// 在场景里新建、改过或删掉（nil）的订阅，按编号记。App 改完会马上读回来核对。
    private static let edits = Mutex<[Int: Data?]>([:])

    /// 在场景里添加的过滤规则（custom）和规则组（groups）。试看可用时 App 登录后会自动添加试看规则组。
    private static let addedRules = Mutex<[String: [Data]]>([:])

    private static func added(_ kind: String) -> [JSON] {
      addedRules.withLock { $0[kind] ?? [] }.map {
        var json = try! JSONSerialization.jsonObject(with: $0) as! JSON
        // 新增自定义规则时叫 `rule_id`，读回来叫 `id`。
        if let id = json["rule_id"] { json["id"] = id }
        return json
      }
    }

    static func forgetEdits() {
      edits.withLock { $0 = [:] }
      addedRules.withLock { $0 = [:] }
      favoriteIDs.withLock { $0 = defaultFavorites }
    }

    private static var currentSubscriptions: [JSON] {
      let edits = edits.withLock { $0 }
      let changed = edits.compactMapValues { $0 }.mapValues { try! JSONSerialization.jsonObject(with: $0) as! JSON }
      let original = subscriptionList.filter { edits[$0["id"] as! Int] == nil }
      return (original + changed.values).sorted { ($0["id"] as! Int) < ($1["id"] as! Int) }
    }

    /// 改完的订阅；`change` 返回 nil 表示删除。
    private static func edit(_ id: Int, _ change: (JSON) -> JSON?) {
      let json = change(currentSubscriptions.first { $0["id"] as? Int == id } ?? ["id": id])
      edits.withLock { [data = json.map(UIPreviewReply.encoded)] in $0[id] = .some(data) }
    }

    private static func subscribe(_ parts: [String], _ request: UIPreviewRequest) -> UIPreviewReply? {
      let tail = parts.dropFirst()
      switch tail.first {
      case nil:
        guard request.method != "GET" else { return .json(currentSubscriptions) }
        let body = (try? JSONSerialization.jsonObject(with: request.body) as? JSON) ?? [:]
        let id = body["id"] as? Int ?? 99
        guard request.method == "POST" else {
          edit(id) { $0.merging(body) { $1 } }
          return .ok(["id": id])
        }
        // MoviePilot 识别出影片后自己补上海报、简介等，App 不用传。
        var added: JSON = ["id": id, "state": "N", "username": signedInUser(request).name, "date": Library.time(hoursAgo: 0)]
        if let title = (body["media_id"] as? String).flatMap(Int.init).flatMap(Library.title) {
          added.merge([
            "poster": UIPreviewArtwork.url(.poster, "\(title.id)"), "backdrop": UIPreviewArtwork.url(.backdrop, "\(title.id)"),
            "vote": title.vote, "description": title.overview,
          ]) { $1 }
        }
        edit(id) { [added] in $0.merging(body) { $1 }.merging(added) { $1 } }
        return .ok(["id": id])
      case "status":
        edit(Int(tail.last!) ?? 0) { $0.merging(["state": request.query["state"] ?? "R"]) { $1 } }
        return .ok()
      case "calendar":
        // App 分几段日期分别读，每段只给落在里面的。
        let days = (request.query["start"] ?? "")...(request.query["end"] ?? "9999")
        let items = calendar.filter { days.contains($0["date"] as! String) }
        return .json(["items": items, "total": items.count])
      case "history" where request.method == "GET":
        return .json(request.query["page"] == "1" ? history(isMovie: tail.last?.removingPercentEncoding == "电影") : [])
      case "shares":
        let name = request.query["name"] ?? ""
        let rows = shares.filter { name.isEmpty || ($0["share_title"] as! String).contains(name) }
        return .json(request.query["page"] ?? "1" == "1" ? rows : [])
      case "files": return .ok(["subscribe": currentSubscriptions.first { "\($0["id"]!)" == tail.last } ?? [:], "episodes": JSON()])
      case "search":
        return .ok(["batch_id": searchBatchID, "batch_ids": [searchBatchID], "single": true, "target_count": 1])
      case "fork": return .ok(["id": 1])
      case "execution":
        return .json(["batch_id": searchBatchID, "state": "running", "total_count": 1, "finished_count": 0, "download_counts": JSON()])
      case "media" where request.method == "GET":
        let season = request.query["season"].flatMap(Int.init)
        return .json(currentSubscriptions.first {
          "\($0["tmdbid"] ?? 0)" == tail.last && (season == nil || $0["season"] as? Int == season)
        } ?? [:])
      case let id?:
        if tail.last == "activity" { return .json(["items": activity(of: id)]) }
        if request.method == "DELETE" { edit(Int(id) ?? 0) { _ in nil } }
        guard request.method == "GET" else { return .ok() }
        return .json(currentSubscriptions.first { "\($0["id"]!)" == id } ?? [:])
      }
    }

    /// 试看只认 32 位十六进制的批次号。
    static let searchBatchID = String(repeating: "a1b2c3d4", count: 4)

    static func shareForSheet() -> JSON { shares[0] }

    private nonisolated(unsafe) static let shares: [JSON] = [(95396, "2", "追更专用：只要 4K 杜比视界"), (204541, "1", "央视版，排除 4K 重制"), (693134, "", "UHD 原盘"), (37854, "22", "")]
      .enumerated().map { index, item in
        let title = Library.title(item.0)!
        var json: JSON = [
          "id": index + 1, "subscribe_id": index + 100, "share_title": title.title + (item.1.isEmpty ? "" : " 第 \(item.1) 季"),
          "share_comment": item.2, "share_user": ["老王", "字幕搬运工", "NAS 玩家", "匿名"][index], "share_uid": "u\(index)",
          "name": title.title, "year": title.year, "type": title.type, "tmdbid": title.id, "media_source": "themoviedb", "media_id": "\(title.id)",
          "poster": UIPreviewArtwork.url(.poster, "\(title.id)"), "backdrop": UIPreviewArtwork.url(.backdrop, "\(title.id)"),
          "vote": title.vote, "description": title.overview, "include": "2160p", "exclude": "HDTV", "resolution": "2160p",
          "date": Library.time(hoursAgo: Double(index * 30 + 4)), "count": 1280 / (index + 1),
        ]
        if let season = Int(item.1) {
          json["season"] = season
          json["total_episode"] = title.seasons[season - 1]
        }
        return json
      }

    private nonisolated(unsafe) static let calendar: [JSON] = subscriptions.flatMap { item -> [JSON] in
      guard let season = item.season, let title = Library.title(item.title) else { return [] }
      return (1...item.total).compactMap { number in
        Library.airingDay(item.title, season, number).map { day in
          ["date": Library.day(day), "subscribe": ["id": item.id], "episodes": [["episode_number": number, "name": Library.episodeName(title, season, number)]]]
        }
      }
    } + [["date": Library.day(18), "subscribe": ["id": 12]]]

    private static func activity(of id: String) -> [JSON] {
      func event(_ kind: String, _ status: String, _ hoursAgo: Double, _ counts: JSON = [:], _ details: JSON = [:]) -> JSON {
        ["event_id": "\(kind)-\(hoursAgo)", "kind": kind, "status": status, "started_at": Library.iso(hoursAgo: hoursAgo),
          "counts": counts, "details": details]
      }
      let number = Int(id) ?? 0, age = age(of: number)
      let created = (age > 1 ? [event("updated", "completed", age - 1)] : []) + [event("created", "completed", age)]
      let unsuitable = event("search", "completed", 5, ["related": 12, "submitted": 0, "sites": 6],
        ["reason": "匹配到 12 个相关资源，均未通过过滤条件：不符合优先级过滤规则（8）；不符合订阅的分辨率（4）"])
      let checks = [1.5, 2.5, 3.5].map { event("refresh", "empty", $0, ["related": 0]) }
      let submitted = event("search", "completed", 30, ["related": 9, "qualified": 3, "submitted": 1, "sites": 6])
      let failed = event("search", "failed", 28, [:], ["reason": "站点连接超时"])
      // 历史里已完成的：最后一次搜到资源以后就结束了。
      if number >= 200 {
        let finished = finishedAge(of: number % 10)
        return [event("search", "completed", finished + 2, ["related": 9, "submitted": 1, "sites": 6]), event("created", "completed", finished + 200)]
      }
      switch id {
      case "5", "11", "99": return created
      case "6": return checks + [unsuitable, submitted] + created
      case "9": return [failed] + created
      case "4": return [event("status", "completed", 20, [:], ["changes": [["field": "state", "before": "R", "after": "S"]]]), submitted] + created
      default: return checks + [submitted, failed] + created
      }
    }

    private static func history(isMovie: Bool) -> [JSON] {
      (isMovie ? [693134, 872585, 129, 496243] : [209867, 204541, 87108]).enumerated().map { index, id in
        let title = Library.title(id)!
        let item = Subscription(id: (isMovie ? 200 : 210) + index, title: id, season: isMovie ? nil : 1, total: title.seasons.first ?? 0)
        return json(item).merging(["date": Library.time(hoursAgo: finishedAge(of: index))]) { $1 }
      } + (isMovie ? [] : [trialRecord])
    }

    /// 历史里第几条是多少小时以前完成的。
    private static func finishedAge(of index: Int) -> Double { Double(index * 40 + 3) }

    /// 试看下完以后留在历史里的临时订阅：先试看了《三体》第一集，后来才订阅整季。
    private static var trialRecord: JSON {
      json(Subscription(id: 220, title: 204541, season: 1, have: [1], total: 1)).merging([
        "start_episode": 1, "filter": EpisodeTrialTemporarySubscription.markerPrefix + "preview", "date": Library.time(hoursAgo: 260),
      ]) { $1 }
    }

    // MARK: - 单集试看

    /// 《幕府将军》第 8 集正在试看时各处的记录：按下「试看」会接上已有的下载，不用真的搜一遍。
    private static let trialHash = "trial0008"
    private nonisolated(unsafe) static let trialEpisode: JSON = [
      "media_source": "themoviedb", "media_id": "126308", "title": "幕府将军", "type": "电视剧", "seasons": "S01", "episodes": "E08",
      "download_hash": trialHash, "date": Library.time(hoursAgo: 0.1),
    ]
    nonisolated(unsafe) static let trialDownloads: [JSON] = [trialEpisode.merging([
      "id": 900, "note": ["confirmed_selection": ["version": 3, "downloaders": ["qBittorrent": [[1, 8]]]]],
    ]) { $1 }]
    nonisolated(unsafe) static let trialTask: [JSON] = [[
      "hash": trialHash, "title": "Shogun.2024.S01E08.2160p.WEB-DL.DDP5.1.Atmos.DV.H.265-LanternWEB", "name": "幕府将军", "state": "downloading",
      "progress": 46.0, "dlspeed": "18.2M", "upspeed": "0B", "size": 7_800_000_000, "left_time": "3分52秒", "season_episode": "S01E08",
      "username": "admin", "media": ["image": UIPreviewArtwork.url(.backdrop, "126308"), "title": "幕府将军", "season": "S01", "episode": "E08"],
    ]]
    nonisolated(unsafe) static let trialQueue: [JSON] = [[
      "media": ["media_source": "themoviedb", "media_id": "126308"], "season": 1,
      "tasks": [["downloader": "qBittorrent", "download_hash": trialHash, "state": "running", "meta": ["begin_season": 1, "episode_list": [8]]]],
    ]]
    static func trialTransfer(succeeded: Bool) -> UIPreviewReply {
      let record = trialEpisode.merging(["id": 901, "status": succeeded, "errmsg": succeeded ? "" : "目标磁盘空间不足"]) { $1 }
      return .ok(["list": [record], "total": 1])
    }

    // MARK: - 状态页

    private static func activity(_ parts: [String], _ request: UIPreviewRequest) -> UIPreviewReply? {
      switch parts.joined(separator: "/") {
      case "dashboard/statistic": return .json(["movie_count": 1286, "tv_count": 342, "episode_count": 9731])
      case "dashboard/storage": return .json(["total_storage": 48_000_000_000_000, "used_storage": 37_200_000_000_000])
      case "dashboard/downloader":
        return .json(["download_speed": 38_400_000, "upload_speed": 5_200_000, "download_size": 812_000_000_000, "upload_size": 2_640_000_000_000, "free_space": 10_800_000_000_000])
      case "download/clients": return .json([["name": "qBittorrent", "type": "qbittorrent", "enabled": true], ["name": "Transmission", "type": "transmission", "enabled": true]])
      case "download/paths": return .ok(directories.map { ["name": $0["name"]!, "storage": "local", "download_path": $0["download_path"]!, "save_path": $0["download_path"]!] })
      case "download": return .json(request.query["name"] == "Transmission" ? [] : downloads)
      case "history/download": return .json([])
      case "history/transfer" where request.method == "GET":
        let title = request.query["title"] ?? ""
        let list = request.query["page"] ?? "1" == "1" ? transfers.filter { title.isEmpty || ($0["title"] as? String) == title } : []
        return .ok(["list": list, "total": list.count])
      default: return request.method == "GET" ? nil : .ok()
      }
    }

    private nonisolated(unsafe) static let downloads: [JSON] = [
      ["hash": "d1", "title": "Severance.S02E09.2160p.WEB-DL.DDP5.1.Atmos.DV.HDR.H.265-LanternWEB", "name": "人生切割术", "state": "downloading", "progress": 63.4, "dlspeed": "28.6M", "upspeed": "1.2M", "size": 9_600_000_000, "left_time": "2分5秒", "season_episode": "S02E09", "username": "admin", "media": ["image": UIPreviewArtwork.url(.backdrop, "95396"), "title": "人生切割术", "season": "S02", "episode": "E09"]],
      ["hash": "d2", "title": "Interstellar.2014.2160p.UHD.BluRay.REMUX.HDR.HEVC.DTS-HD.MA.5.1-HarborHD", "name": "星际穿越", "state": "downloading", "progress": 8.0, "dlspeed": "9.8M", "upspeed": "0B", "size": 74_500_000_000, "left_time": "1时56分3秒", "username": "admin", "media": ["image": UIPreviewArtwork.url(.backdrop, "157336"), "title": "星际穿越"]],
      ["hash": "d3", "title": "One.Piece.S22E58.1080p.WEB-DL.AAC2.0.H.264", "name": "海贼王", "state": "paused", "progress": 41.0, "dlspeed": "0B", "upspeed": "0B", "size": 1_400_000_000, "left_time": "", "season_episode": "S22E58", "username": "妈妈", "media": ["image": UIPreviewArtwork.url(.backdrop, "37854"), "title": "海贼王", "season": "S22", "episode": "E58"]],
    ]

    nonisolated(unsafe) static let transfers: [JSON] = [(95396, "S02", "E08", true, ""), (693134, "", "", true, ""), (209867, "S02", "E06", false, "未识别到媒体信息"), (126308, "S01", "E01-E07", true, ""), (10997, "", "", false, "目标文件已存在，且大小相同"), (37854, "S22", "E57", true, "")]
      .enumerated().map { index, item in
        let title = Library.title(item.0)!
        let release = title.original.replacing(":", with: "").replacing(" ", with: ".")
        let name = [release, item.1 + item.2, "2160p.WEB-DL.mkv"].filter { !$0.isEmpty }.joined(separator: ".")
        let source = "/downloads/\(title.isMovie ? "movie" : "tv")/\(name)"
        let target = "/media/\(title.isMovie ? "movie" : "tv")/\(title.title) (\(title.year))/\(name)"
        // 没识别出影片的记录只有从文件名读到的信息。
        let isRecognized = item.4 != "未识别到媒体信息"
        let category = title.isMovie ? "外语电影" : title.id == 37854 ? "日番" : "欧美剧"
        return [
          "id": index + 1, "title": isRecognized ? title.title : title.original, "type": title.type, "seasons": item.1, "episodes": item.2,
          "category": isRecognized ? category : NSNull(),
          "src": source, "dest": item.3 ? target : NSNull(), "src_storage": "local", "dest_storage": item.3 ? "local" : NSNull(), "mode": "link", "status": item.3,
          "errmsg": item.4, "date": Library.time(hoursAgo: Double(index * 9 + 1)),
          "media_source": isRecognized ? "themoviedb" : NSNull(), "media_id": isRecognized ? "\(title.id)" : NSNull(),
          "src_fileitem": ["name": name, "path": source, "type": "file", "size": [8_940_000_000, 23_600_000_000, 1_420_000_000, 46_300_000_000, 12_800_000_000, 960_000_000][index], "storage": "local"],
        ]
      }
  }
#endif
