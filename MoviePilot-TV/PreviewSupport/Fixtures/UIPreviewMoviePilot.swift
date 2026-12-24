#if DEBUG
  import Foundation
  import Synchronization

  /// MoviePilot 接口的默认回包，字段照 v3.3.7 的真实格式写，由正式代码自己解码。
  nonisolated enum UIPreviewMoviePilot {
    // 回包都是只读常量。`Any` 不满足 `Sendable`，所以下面的常量标 `nonisolated(unsafe)`。
    typealias JSON = [String: Any]
    private typealias Library = UIPreviewLibrary

    static let version = "v3.3.7"
    static let sites: [(id: Int, name: String)] = [(1, "观众"), (2, "馒头"), (3, "朋友"), (4, "彩虹岛"), (5, "家园"), (6, "天空")]

    private static let countryCodes = ["日本": "JP", "中国": "CN", "韩国": "KR", "英国": "GB", "法国": "FR"]

    // MARK: - 路由

    static func reply(to request: UIPreviewRequest) -> UIPreviewReply? {
      guard let endpoint = request.endpoint else { return nil }
      let parts = endpoint.split(separator: "/").map(String.init)
      let page = request.query["page"].flatMap(Int.init) ?? 1
      switch parts.first {
      case "login", "user", "system", "widget", "rule", "site", "storage", "transfer":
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
        if parts.contains("credits") { return .json(page == 1 ? credits(crew: false) : []) }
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
        let (name, user) = signedInUser(request)
        return .ok([["server": "客厅 Emby", "server_type": "emby", "status": user.administrator ? "builtin" : "bound", "remote_username": name]])
      case "latest": return .json([204541, 693134, 129, 87108, 872585, 209867, 842675, 1_011_985, 496243, 10997].compactMap(latest))
      case "playing":
        return .json([
          playing(95396, 2, 7, percent: 62), playing(693134, percent: 34), playing(126308, 1, 4, percent: 8),
          playing(37854, 21, 188, percent: 91), playing(1_011_985, percent: 50),
        ].compactMap { $0 })
      case "library" where request.query["server"] == secondServer:
        return .json([library("films", "纪录片", "电影", 58), library("music", "演唱会", "电影", 23)])
      case "library": return .json([library("movies", "电影", "电影", 1286), library("shows", "剧集", "电视剧", 342), library("anime", "动画", "电视剧", 97)])
      case "browse": return .json(request.query["parent_id"] == nil ? browse(request.query) : collection)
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
      ]
    }

    private static func playing(_ id: Int, _ season: Int? = nil, _ episode: Int? = nil, percent: Double) -> JSON? {
      guard var item = latest(id), let title = Library.title(id) else { return nil }
      item["percent"] = percent
      guard let season, let episode else {
        item["image"] = image(title.itemID, "Backdrop")
        return item
      }
      let itemID = title.episodeItemID(season, episode)
      item["id"] = itemID
      item["item_id"] = itemID
      item["item_type"] = "Episode"
      item["subtitle"] = "S\(season):\(episode) - \(episodeName(episode))"
      item["image"] = image(itemID)
      return item
    }

    private static func library(_ id: String, _ name: String, _ type: String, _ count: Int) -> JSON {
      [
        "id": id, "item_id": id, "server_id": "preview", "name": name, "type": type, "item_count": count, "server_type": "emby",
        "link": "\(UIPreviewBackend.mediaServerURL)/web/index.html#!/videos?parentId=\(id)", "image": UIPreviewArtwork.url(.library, id),
      ]
    }

    private static func browse(_ query: [String: String]) -> JSON {
      let isMovies = !(query.values.contains("shows") || query.values.contains("anime"))
      let start = query["start_index"].flatMap(Int.init) ?? 0
      let source = isMovies ? Library.movies : Library.shows
      let total = 60
      let items: [JSON] = (start..<min(start + 30, total)).map { index in
        if isMovies, index == 2 {
          return ["item_id": "c726871", "item_type": "BoxSet", "server_type": "emby", "title": "沙丘（系列）", "poster": image("438631")]
        }
        let title = source[index % source.count]
        return [
          "item_id": index < source.count ? title.itemID : "\(title.itemID)-\(index)", "item_type": isMovies ? "Movie" : "Series",
          "media_type": title.type, "server_type": "emby", "title": title.title, "year": title.year, "poster": image(title.itemID),
          "played": index % 4 == 1, "unplayed_count": isMovies || index % 4 == 1 ? 0 : index % 7 + 1,
        ]
      }
      return ["items": items, "has_more": start + 30 < total, "next_start_index": start + items.count]
    }

    private static var collection: JSON {
      let items: [JSON] = Library.movies.filter { $0.collection == 726871 }.map {
        ["item_id": $0.itemID, "item_type": "Movie", "media_type": "电影", "server_type": "emby", "title": $0.title, "year": $0.year,
          "poster": image($0.itemID), "played": $0.id == 438631]
      }
      return ["items": items, "has_more": false]
    }

    /// 编号为奇数位的片当作还没入库，详情页两种样子都看得到。
    private static func exists(_ query: [String: String]) -> JSON {
      let id = query.values.lazy.compactMap { value in Library.all.first { value.hasSuffix("\($0.id)") } }.first
      guard let id, inLibrary.contains(id.id) else { return [:] }
      return ["id": id.itemID, "server": "客厅 Emby"]
    }

    static let inLibrary: Set<Int> = [
      693134, 872585, 129, 496243, 10997, 842675, 1_011_985, 95396, 126308, 204541, 209867, 87108, 37854,
    ]

    private static func missingSeasons(in body: Data) -> [JSON] {
      let media = try? JSONSerialization.jsonObject(with: body) as? JSON
      let raw = media?["tmdb_id"] ?? media?["tmdbid"] ?? media?["media_id"]
      guard let id = Int("\(raw ?? 0)"), let title = Library.title(id) else { return [] }
      return title.seasons.enumerated().compactMap { index, count in
        // 最后一季缺后半季，其余都在；没入库的剧整季缺。
        if inLibrary.contains(id), index < title.seasons.count - 1 || count < 8 { return nil }
        let missing = inLibrary.contains(id) ? Array((count - 2)...count) : []
        return ["season": index + 1, "episodes": missing, "total_episode": count, "start_episode": 1]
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
      json["directors"] = [["id": 137_427, "name": title.director, "job": "Director", "profile_path": "/person-137427.jpg"]]
      json["actors"] = Array(credits(crew: false).prefix(4))
      if !title.isMovie { json["season_info"] = seasons(of: title) }
      return json
    }

    /// 豆瓣条目里没有 TMDB 编号，要另外识别。
    static func doubanMedia(_ title: UIPreviewTitle, detailed: Bool = false) -> JSON {
      var json = media(title, detailed: detailed)
      json.merge(["source": "douban", "media_source": "douban", "media_id": title.doubanID, "douban_id": title.doubanID]) { $1 }
      json["tmdb_id"] = nil
      return json
    }

    static func seasons(of title: UIPreviewTitle) -> [JSON] {
      title.seasons.enumerated().map { index, count in
        [
          "air_date": "\(title.seasonYear(index + 1))\(title.date.dropFirst(4))", "episode_count": count, "name": "第 \(index + 1) 季",
          "overview": index == 0 ? title.overview : "", "poster_path": "/poster-\(title.id).jpg", "season_number": index + 1,
          "vote_average": title.vote - Double(index) * 0.1,
        ]
      }
    }

    private static func episodeName(_ number: Int) -> String { Library.episodeNames[(number - 1) % Library.episodeNames.count] }

    static func episodes(of title: UIPreviewTitle, season: Int) -> [JSON] {
      guard title.seasons.indices.contains(season - 1) else { return [] }
      let count = title.seasons[season - 1]
      return (1...count).map { number in
        let isUpcoming = (Library.airingDay(title.id, season, number) ?? -1) > 0
        return [
          "id": title.id * 1000 + season * 100 + number, "episode_number": number, "season_number": season,
          "name": number % 9 == 0 ? "第 \(number) 集" : episodeName(number),
          "overview": isUpcoming ? "" : "这一集里，旧的问题有了答案，新的麻烦也找上门来。\(title.overview)",
          "still_path": isUpcoming ? NSNull() : "/still-\(title.id)-\(season)-\(number).jpg",
          "air_date": Library.airDate(title, season, number),
          "runtime": title.runtime, "vote_average": isUpcoming ? 0 : title.vote - Double(number % 4) * 0.1,
        ]
      }
    }

    private static func media(_ parts: [String], _ request: UIPreviewRequest) -> UIPreviewReply? {
      let query = request.query
      switch parts.dropFirst().first {
      case "source": return .ok([
        ["name": "TheMovieDb", "media_source": "themoviedb", "media_types": ["电影", "电视剧"]],
        ["name": "豆瓣", "media_source": "douban", "media_types": ["电影", "电视剧"]],
        ["name": "Bangumi", "media_source": "bangumi", "media_types": ["电视剧"]],
      ])
      case "search": return .json(searchMedia(query))
      case "recognize", "mapping":
        let title = Library.all.first { $0.title == query["title"] } ?? Library.movies[0]
        return .json(["media_info": media(title, detailed: true)])
      case "seasons":
        let title = Library.all.first { "\($0.id)" == query["media_id"] || $0.title == query["title"] }
        return .json(title.map(seasons) ?? [])
      case "groups":
        return .json(parts.last == "37854" ? [["id": "group-arc", "name": "按篇章", "group_count": 12, "episode_count": 1100]] : [])
      case "group": return .json(Library.title(37854).map(seasons) ?? [])
      case let id?:
        let number = id.split(separator: ":").last.map(String.init) ?? id
        guard let title = Library.all.first(where: { "\($0.id)" == number || $0.doubanID == number }) else { return .http(404, "没有找到媒体信息") }
        return .json(number == title.doubanID ? doubanMedia(title, detailed: true) : media(title, detailed: true))
      default: return nil
      }
    }

    /// 每个货架的内容不同，但每次打开都一样。
    private static func shelf(for path: String, page: Int) -> [JSON] {
      guard page <= 3 else { return [] }
      let source =
        if path.contains("movie") || path.contains("showing") { Library.movies }
        else if path.contains("tv") || path.contains("bangumi") || path.contains("anilist") { Library.shows }
        else { Library.all }
      let offset = path.unicodeScalars.reduce(page) { $0 + Int($1.value) } % source.count
      return (source[offset...] + source[..<offset]).map { media($0) }
    }

    private static func credits(crew: Bool) -> [JSON] {
      Library.people.filter { ["导演", "配乐"].contains($0.role) == crew }.map {
        [
          "id": "\($0.id)", "source": "themoviedb", "name": $0.name, "original_name": $0.original,
          crew ? "job" : "character": $0.role, "profile_path": "/person-\($0.id).jpg",
        ]
      }
    }

    private static func tmdb(_ parts: [String], page: Int) -> UIPreviewReply? {
      let id = parts.lazy.compactMap { Int($0) }.first ?? 0
      switch parts.dropFirst().first {
      case "recommend", "similar":
        return .json(shelf(for: parts[1] + (Library.title(id)?.isMovie == false ? "tv" : "movie"), page: page))
      case "credits": return .json(page == 1 ? credits(crew: parts.last == "crew") + (parts.last == "crew" ? [] : credits(crew: true)) : [])
      case "collection": return .json(page == 1 ? Library.movies.filter { $0.collection == id }.map { media($0) } : [])
      case "person":
        if parts.contains("credits") { return .json(shelf(for: "person", page: page)) }
        guard let person = Library.people.first(where: { $0.id == id }) else { return .http(404, "没有找到人物信息") }
        return .json([
          "id": "\(person.id)", "source": "themoviedb", "name": person.name, "original_name": person.original,
          "profile_path": "/person-\(person.id).jpg", "birthday": "1995-12-27", "place_of_birth": "美国纽约",
          "known_for_department": "Acting", "also_known_as": [person.original],
          "biography": String(repeating: "从小在剧场里长大，十几岁开始出演电视剧，后来凭一部独立电影被更多观众认识。此后既演商业大片，也继续和新导演合作。", count: 5),
        ])
      default:
        guard let title = Library.title(id), let season = parts.last.flatMap(Int.init), parts.count == 3 else { return nil }
        return .json(episodes(of: title, season: season))
      }
    }

    private static func douban(_ parts: [String], _ request: UIPreviewRequest) -> UIPreviewReply? {
      let start = request.query["start"].flatMap(Int.init) ?? 0
      let author = { (name: String, id: Int) -> JSON in ["id": "\(id)", "name": name, "avatar": UIPreviewArtwork.url(.avatar, "\(id)")] }
      switch parts.dropFirst().first {
      case "comments", "interests":
        let texts = [
          "比第一部更完整，沙漠里的每一场戏都值得在大银幕上看。", "配乐一响就起鸡皮疙瘩。", "节奏比想象中慢，但最后四十分钟把所有铺垫都收回来了。看完只想马上再看一遍，也想把原著翻出来重读。",
          "视觉满分，感情线略薄。", "三刷，每次都能看到新的细节。",
        ]
        let items: [JSON] = (start..<min(start + 10, 24)).map {
          ["id": "c\($0)", "comment": texts[$0 % texts.count], "rating": Double($0 % 3 + 3), "vote_count": 1200 - $0 * 37,
            "create_time": Library.time(hoursAgo: Double($0) * 30), "author": author("影迷\($0 + 1)号", 100 + $0)]
        }
        return .ok(["start": start, "count": items.count, "total": 24, "items": items])
      case "reviews":
        let items: [JSON] = (start..<min(start + 10, 8)).map {
          ["id": "r\($0)", "title": ["预言是最残酷的牢笼", "一部关于相信的电影", "为什么我不喜欢这个结局"][$0 % 3],
            "abstract": String(repeating: "影片真正讲的不是英雄，而是人们为什么需要英雄。镜头一次次拉远，让人物变成沙丘上的一个黑点。", count: 6),
            "rating": Double($0 % 2 + 4), "useful_count": 860 - $0 * 50, "create_time": Library.time(hoursAgo: Double($0) * 50),
            "author": author("长评作者\($0 + 1)", 200 + $0)]
        }
        return .ok(["start": start, "count": items.count, "total": 8, "items": items])
      case "credits", "recommend": return .json(parts[1] == "credits" ? credits(crew: false) : shelf(for: "douban", page: 1))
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
        return credits(crew: false).filter { matches($0["name"] as! String, $0["original_name"] as! String) }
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
        ["type": "progress", "text": "正在搜索 观众 …", "value": 20],
        ["type": "append", "items": Array(items.prefix(2)), "text": "观众 搜索完成，返回 2 条资源", "value": 50],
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
          ["type": "progress", "text": "正在搜索 观众 …", "value": 20],
          ["type": "append", "items": Array(torrents.prefix(2)), "text": "观众 搜索完成，返回 2 条资源", "value": 45],
        ], ends: false)
    }

    static var partlyFailedSearch: UIPreviewReply {
      finishedSearch(Array(torrents.prefix(3)), sources: [(1, "观众", nil), (2, "馒头", "站点登录已失效"), (3, "朋友", "连接超时")])
    }

    static var emptySearch: UIPreviewReply { finishedSearch([], sources: [(2, "馒头", nil), (3, "朋友", nil)]) }

    nonisolated(unsafe) static let torrents: [JSON] = {
      let releases: [(String, String, String, Int64, Int, String, [String])] = [
        ("Dune.Part.Two.2024.2160p.UHD.BluRay.REMUX.DV.HDR.HEVC.TrueHD.7.1.Atmos-FraMeSToR", "沙丘2 / 沙丘：第二部 | 原盘 杜比视界 次世代音轨 内封简繁英字幕", "REMUX", 82_300_000_000, 214, "免费", ["中字", "杜比视界"]),
        ("Dune.Part.Two.2024.2160p.WEB-DL.DDP5.1.Atmos.DV.H.265-FLUX", "沙丘2 | 内封简中字幕", "WEB-DL", 25_600_000_000, 986, "2X免费", ["中字"]),
        ("Dune.Part.Two.2024.1080p.BluRay.x265.10bit.DTS-HD.MA.7.1-WiKi", "沙丘2 | 国英双语 简英双字", "BluRay", 14_200_000_000, 422, "50%", ["国语", "中字"]),
        ("Dune.Part.Two.2024.1080p.WEB-DL.DDP5.1.H.264-CMCT", "沙丘2", "WEB-DL", 8_900_000_000, 77, "普通", []),
        ("[沙丘2].Dune.Part.Two.2024.2160p.UHD.Blu-ray.HEVC.TrueHD.7.1-BeyondHD", "沙丘2 | DIY 简繁字幕 菜单修改 全花絮 双层 100G 原盘", "BluRay", 96_700_000_000, 31, "免费", ["DIY", "中字"]),
        ("Dune.Part.Two.2024.720p.HDTV.x264-HDCTV", "", "HDTV", 3_100_000_000, 0, "普通", []),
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
      ["site": 1, "site_name": "观众", "title": "沙丘2 简体中文 官方字幕", "description": "Dune.Part.Two.2024.2160p.WEB-DL.DDP5.1.Atmos.DV.H.265-FLUX", "language": "简体中文", "size": 126_000, "grabs": 2380, "uploader": "字幕组", "subtitle_id": "1"],
      ["site": 1, "site_name": "观众", "title": "沙丘2 简英双语特效字幕", "description": "Dune.Part.Two.2024.2160p.UHD.BluRay.REMUX", "language": "简英双语", "size": 1_860_000, "grabs": 964, "uploader": "特效组", "subtitle_id": "2"],
      ["site": 2, "site_name": "馒头", "title": "Dune Part Two 2024 English SDH", "description": "", "language": "英语", "size": 98_000, "grabs": 12, "uploader": "", "subtitle_id": "3"],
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
      /// 已下载的集。
      var have: [Int] = []
      var total = 0
      var execution: JSON?
      var user = "admin"
      var more: JSON = [:]
    }

    private static func search(_ state: String, _ more: JSON = [:]) -> JSON {
      ["source": "scheduled", "batch_id": "b1", "state": state, "updated_at": Library.iso(hoursAgo: 1)].merging(more) { $1 }
    }

    /// 每种状态至少一条，订阅页一打开就都看得到。
    private nonisolated(unsafe) static let subscriptions: [Subscription] = [
      .init(id: 1, title: 209867, season: 2, have: Array(1...6), total: 10, execution: search("completed", ["submitted_count": 1])),
      .init(id: 2, title: 95396, season: 2, have: Array(1...8), total: 10),
      .init(id: 3, title: 157336),
      .init(id: 4, title: 136315, season: 3, state: "S", have: [1, 2, 3], total: 10, user: "妈妈"),
      .init(id: 5, title: 100088, season: 2, state: "N", total: 7),
      .init(id: 6, title: 125988, season: 2, have: [1, 2, 3], total: 10, execution: search("completed", ["submitted_count": 0])),
      .init(id: 7, title: 27205, state: "P"),
      .init(id: 8, title: 37854, season: 22, have: Array(1...57), total: 60),
      .init(id: 9, title: 1_011_985, execution: search("failed", ["error": "站点连接超时"]), user: "妈妈"),
      .init(id: 10, title: 94605, season: 2, have: Array(1...6), total: 9, execution: search("running", ["phase": "searching"])),
      .init(id: 11, title: 220_102, season: 1, total: 30,
        execution: search("running", ["phase": "waiting_site_budget", "next_run_at": Library.iso(hoursAgo: -0.5)])),
      .init(id: 12, title: 155),
      .init(id: 13, title: 872585, more: ["best_version": 1, "current_priority": 60]),
    ]

    private static func json(_ item: Subscription) -> JSON {
      let title = Library.title(item.title)!
      var json: JSON = [
        "id": item.id, "name": title.title, "year": title.year, "type": title.type, "tmdbid": title.id, "media_source": "themoviedb",
        "media_id": "\(title.id)", "poster": UIPreviewArtwork.url(.poster, "\(title.id)"),
        "backdrop": UIPreviewArtwork.url(.backdrop, "\(title.id)"), "vote": title.vote, "description": title.overview,
        "state": item.state, "username": item.user, "date": Library.time(hoursAgo: Double(item.id * 60)),
        "last_update": Library.time(hoursAgo: Double(item.id)), "sites": [1, 2], "best_version": 0, "search_imdbid": 0,
        "filter_groups": ["4K 优先"], "resolution": "2160p",
      ]
      if let season = item.season {
        json["season"] = season
        json["total_episode"] = item.total
        json["start_episode"] = 1
        json["lack_episode"] = item.total - item.have.count
        json["note"] = item.have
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
      guard let season = item.season else { return [] }
      return (1...item.total).compactMap { number in
        Library.airingDay(item.title, season, number).map { day in
          ["date": Library.day(day), "subscribe": ["id": item.id], "episodes": [["episode_number": number, "name": episodeName(number)]]]
        }
      }
    } + [["date": Library.day(18), "subscribe": ["id": 12]]]

    private static func activity(of id: String) -> [JSON] {
      func event(_ kind: String, _ status: String, _ hoursAgo: Double, _ counts: JSON = [:], _ details: JSON = [:]) -> JSON {
        ["event_id": "\(kind)-\(hoursAgo)", "kind": kind, "status": status, "started_at": Library.iso(hoursAgo: hoursAgo),
          "counts": counts, "details": details]
      }
      let created = [event("updated", "completed", 119), event("created", "completed", 120)]
      let unsuitable = event("search", "completed", 5, ["related": 12, "submitted": 0, "sites": 6],
        ["reason": "匹配到 12 个相关资源，均未通过过滤条件：不符合优先级过滤规则（8）；不符合订阅的分辨率（4）"])
      let checks = [1.5, 2.5, 3.5].map { event("refresh", "empty", $0, ["related": 0]) }
      let submitted = event("search", "completed", 30, ["related": 9, "qualified": 3, "submitted": 1, "sites": 6])
      let failed = event("search", "failed", 28, [:], ["reason": "站点连接超时"])
      switch id {
      case "5", "11", "99": return [event("created", "completed", 0.2)]
      case "6": return checks + [unsuitable, submitted] + created
      case "9": return [failed] + created
      case "4": return [event("status", "completed", 20, [:], ["changes": [["field": "state", "before": "R", "after": "S"]]]), submitted] + created
      default: return checks + [submitted, failed] + created
      }
    }

    private static func history(isMovie: Bool) -> [JSON] {
      (isMovie ? [693134, 872585, 129, 496243] : [126308, 204541, 87108]).enumerated().map { index, id in
        let title = Library.title(id)!
        let total = title.seasons.first ?? 0
        let item = Subscription(
          id: 200 + index, title: id, season: isMovie ? nil : 1, have: total > 0 ? Array(1...total) : [], total: total)
        return json(item).merging(["date": Library.time(hoursAgo: Double(index * 40 + 3))]) { $1 }
      }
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
      "hash": trialHash, "title": "Shogun.2024.S01E08.2160p.DSNP.WEB-DL.DDP5.1.Atmos.DV.H.265-FLUX", "name": "幕府将军", "state": "downloading",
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
      ["hash": "d1", "title": "Severance.S02E09.2160p.ATVP.WEB-DL.DDP5.1.Atmos.DV.HDR.H.265-FLUX", "name": "人生切割术", "state": "downloading", "progress": 63.4, "dlspeed": "28.6M", "upspeed": "1.2M", "size": 9_600_000_000, "left_time": "2分5秒", "season_episode": "S02E09", "username": "admin", "media": ["image": UIPreviewArtwork.url(.backdrop, "95396"), "title": "人生切割术", "season": "S02", "episode": "E09"]],
      ["hash": "d2", "title": "Interstellar.2014.2160p.UHD.BluRay.REMUX.HDR.HEVC.DTS-HD.MA.5.1-FraMeSToR", "name": "星际穿越", "state": "downloading", "progress": 8.0, "dlspeed": "9.8M", "upspeed": "0B", "size": 74_500_000_000, "left_time": "1时56分3秒", "username": "admin", "media": ["image": UIPreviewArtwork.url(.backdrop, "157336"), "title": "星际穿越"]],
      ["hash": "d3", "title": "One.Piece.S22E58.1080p.CR.WEB-DL.AAC2.0.H.264", "name": "海贼王", "state": "paused", "progress": 41.0, "dlspeed": "0B", "upspeed": "0B", "size": 1_400_000_000, "left_time": "", "season_episode": "S22E58", "username": "妈妈", "media": ["image": UIPreviewArtwork.url(.backdrop, "37854"), "title": "海贼王", "season": "S22", "episode": "E58"]],
    ]

    nonisolated(unsafe) static let transfers: [JSON] = [(95396, "S02", "E08", true, ""), (693134, "", "", true, ""), (209867, "S02", "E06", false, "未识别到媒体信息"), (126308, "S01", "E01-E10", true, ""), (10997, "", "", false, "目标文件已存在，且大小相同"), (37854, "S22", "E57", true, "")]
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
          "src_fileitem": ["name": name, "path": source, "type": "file", "size": 9_600_000_000, "storage": "local"],
        ]
      }
  }
#endif
