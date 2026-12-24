#if DEBUG
  import SwiftUI

  /// 一个预览场景：在默认的假服务器上，哪些回包不同、用谁登录、打开到哪里。
  /// 不在这里拼界面；要看的画面必须由正式代码自己走到。
  struct UIPreviewScene: Identifiable {
    enum Group: String, CaseIterable {
      case account = "打开与账号"
      case home = "媒体库"
      case subscriptions = "订阅"
      case browse = "推荐与探索"
      case search = "搜索"
      case detail = "详情"
      case playback = "播放"
      case status = "状态"
      case settings = "设置"
      case sheets = "面板"
    }

    enum Opening {
      /// 停在 App 自己决定的第一个画面。
      case launch
      case tab(ContentViewModel.Tab)
      case settings(SystemSettingsPage)
      case page((ImageNavigationCoordinator) -> Void)
      case accountForm(AccountSignInView.Mode)
      case play((PlaybackCoordinator) -> Void)
      case sheet((APIService) -> AnyView)
    }

    let id: String
    let group: Group
    let title: String
    let opening: Opening
    /// 依次登录，最后一个是当前账号。
    var accounts = ["admin"]
    var overrides: [UIPreviewOverride] = []
    /// 登录之后、重新打开之前要改的本机设置。
    var prepare: () -> Void = {}

    init(
      _ id: String, _ group: Group, _ title: String, _ opening: Opening, accounts: [String] = ["admin"],
      _ overrides: KeyValuePairs<String, UIPreviewReply> = [:], prepare: @escaping () -> Void = {}
    ) {
      self.id = id
      self.group = group
      self.title = title
      self.opening = opening
      self.accounts = accounts
      self.overrides = overrides.map { UIPreviewOverride(pattern: $0.key, reply: $0.value) }
      self.prepare = prepare
    }

    static let all = accounts + home + subscriptions + browse + search + detail + playback + status + settings + sheets

    /// 用正式模型解码夹具，字段写错时直接停在这里。
    static func decode<Value: Decodable>(_ json: Any) -> Value {
      try! JSONDecoder().decode(Value.self, from: UIPreviewReply.encoded(json))
    }

    static func media(_ id: Int) -> MediaInfo { decode(UIPreviewMoviePilot.media(UIPreviewLibrary.title(id)!)) }

    private static func detail(_ id: Int) -> Opening { .page { $0.push(media(id)) } }

    private static let oldVersion = UIPreviewReply.ok(UIPreviewMoviePilot.globalSettings(version: "v2.1.0"))

    // MARK: - 打开与账号

    private static let accounts: [Self] = [
      .init("account.login", .account, "第一次打开：登录", .launch, accounts: []),
      .init("account.loginRejected", .account, "登录：密码错误（输入后提交）", .launch, accounts: [], ["POST /login/access-token": .http(401, "用户名或密码错误")]),
      .init("account.loginOffline", .account, "登录：连不上服务器（输入后提交）", .launch, accounts: [], ["POST /login/access-token": .offline]),
      .init("account.picker", .account, "打开时选择账号", .launch, accounts: ["妈妈", "小朋友", "admin"],
        prepare: { UserDefaults.standard.set(true, forKey: SessionManager.selectAtLaunchKey) }),
      .init("account.add", .account, "添加账号", .accountForm(.add(defaultServerURL: UIPreviewBackend.serverURL))),
      .init("account.slowStartup", .account, "打开时核对账号很慢", .launch, ["/user/current": .never]),
      .init("account.expired", .account, "登录已失效", .launch,
        ["/user/current": .http(401, "token 已失效"), "POST /login/access-token": .http(401, "用户名或密码错误")]),
      .init("account.limited", .account, "权限很少的账号", .launch, accounts: ["小朋友"]),
      .init("account.oldBackend", .account, "MoviePilot 版本过低", .launch, ["/system/global*": oldVersion]),
    ]

    // MARK: - 媒体库

    private static let home: [Self] = [
      .init("home", .home, "媒体库（选一个库可浏览全部）", .tab(.home)),
      .init("home.loading", .home, "加载中", .tab(.home), ["/mediaserver/*": .never]),
      .init("home.empty", .home, "没有媒体服务器", .tab(.home), ["/mediaserver/*": .json([]), "/system/setting/MediaServers": .ok(["value": []])]),
      .init("home.failure", .home, "加载失败", .tab(.home), ["/mediaserver/*": .http(500, "Internal Server Error")]),
      .init("home.libraryEmpty", .home, "库里没有内容（选一个库）", .tab(.home), ["/mediaserver/browse": .json(["items": [], "has_more": false])]),
    ]

    // MARK: - 订阅

    private static let subscriptions: [Self] = [
      .init("subscriptions", .subscriptions, "订阅", .tab(.subscriptions)),
      .init("subscriptions.loading", .subscriptions, "加载中", .tab(.subscriptions), ["/subscribe/": .never]),
      .init("subscriptions.empty", .subscriptions, "没有订阅", .tab(.subscriptions), ["/subscribe/": .json([]), "/subscribe/history*": .json([])]),
      .init("subscriptions.failure", .subscriptions, "加载失败", .tab(.subscriptions), ["/subscribe/": .http(500, "Internal Server Error")]),
      .init("subscriptions.season", .subscriptions, "分季订阅",
        .page { $0.push(SubscribeSeasonRequest(mediaInfo: media(1396), initialSeason: nil, initialEpisodeGroup: nil)) }),
    ]

    // MARK: - 推荐与探索

    private static let browse: [Self] = [
      .init("recommend", .browse, "推荐", .tab(.recommend)),
      .init("recommend.loading", .browse, "推荐：加载中", .tab(.recommend), ["/recommend/*": .never, "/anilist/*": .never]),
      .init("recommend.failure", .browse, "推荐：加载失败", .tab(.recommend), ["/recommend/*": .offline, "/anilist/*": .offline]),
      .init("explore", .browse, "探索", .tab(.explore)),
      .init("explore.empty", .browse, "探索：没有结果", .tab(.explore), ["/discover/tmdb*": .json([])]),
      .init("explore.failure", .browse, "探索：加载失败", .tab(.explore), ["/discover/*": .offline]),
    ]

    // MARK: - 搜索

    private static let resourceSearch = Opening.page {
      $0.push(ResourceSearchRequest(
        keyword: "themoviedb:693134", type: "电影", area: "title", title: "沙丘2", year: "2024", season: nil, mediaInfo: media(693134),
        sites: nil))
    }
    private static let subtitleRequest = SubtitleSearchRequest(
      kind: .media(source: "themoviedb", mediaId: "693134", type: "电影", season: nil, episode: nil), sites: nil,
      displayTitle: "沙丘2", mediaInfo: media(693134))

    private static let search: [Self] = [
      .init("search", .search, "搜索（输入“沙丘”有结果）", .tab(.search)),
      .init("search.failure", .search, "搜索：都失败（输入任意片名）", .tab(.search), ["/media/search": .offline, "/subscribe/shares": .offline]),
      .init("resource", .search, "资源结果", resourceSearch),
      .init("resource.searching", .search, "资源：还在搜索", resourceSearch, ["/search/*": UIPreviewMoviePilot.unfinishedSearch]),
      .init("resource.partial", .search, "资源：部分站点失败", resourceSearch, ["/search/*": UIPreviewMoviePilot.partlyFailedSearch]),
      .init("resource.empty", .search, "资源：没有结果", resourceSearch, ["/search/*": UIPreviewMoviePilot.emptySearch]),
      .init("resource.failure", .search, "资源：搜索失败", resourceSearch, ["/search/*": .offline]),
      .init("subtitle", .search, "字幕结果", .page { $0.push(subtitleRequest) }),
      .init("subtitle.empty", .search, "字幕：没有结果", .page { $0.push(subtitleRequest) }, ["/search/subtitle/*": .stream([["type": "done", "items": [], "value": 100]])]),
    ]

    // MARK: - 详情

    private static let detail: [Self] = [
      .init("detail.movie", .detail, "电影：已入库", detail(693134)),
      .init("detail.movieMissing", .detail, "电影：没入库", detail(157336)),
      .init("detail.bright", .detail, "电影：浅色背景", detail(129)),
      .init("detail.longTitle", .detail, "电影：片名很长", detail(1_011_985)),
      .init("detail.sparse", .detail, "电影：没有简介和图片", .page {
        $0.push(decode(["tmdb_id": 1_226_578, "source": "themoviedb", "type": "电影", "title": "长安三万里", "year": "2023"]) as MediaInfo)
      }, ["/media/1226578": .json(["tmdb_id": 1_226_578, "source": "themoviedb", "type": "电影", "title": "长安三万里", "year": "2023"]),
        "/tmdb/*": .json([]), "/douban/*": .json([])]),
      .init("detail.show", .detail, "剧集：两季，缺最后几集", detail(95396)),
      .init("detail.showManySeasons", .detail, "剧集：二十多季", detail(37854)),
      .init("detail.showAiring", .detail, "剧集：还有没播的集", detail(209867)),
      .init("detail.loading", .detail, "加载中", detail(693134), ["/media/*": .never]),
      .init("detail.failure", .detail, "加载失败", detail(693134), ["/media/*": .offline]),
      .init("detail.limited", .detail, "没有搜索和订阅权限", detail(693134), accounts: ["访客"]),
      .init("detail.collection", .detail, "系列", .page {
        $0.push(decode(["tmdb_id": 726871, "collection_id": 726871, "source": "themoviedb", "type": "合集", "title": "沙丘（系列）",
          "poster_path": UIPreviewArtwork.url(.poster, "693134"), "backdrop_path": UIPreviewArtwork.url(.backdrop, "693134")]) as MediaInfo)
      }),
      .init("detail.person", .detail, "人物", .page {
        $0.push(decode(["id": "1190668", "source": "themoviedb", "name": "提莫西·查拉梅", "profile_path": "/person-1190668.jpg"]) as Person)
      }),
      .init("detail.episodes", .detail, "全部剧集", .page {
        $0.push(MediaEpisodeGridRequest(mediaInfo: media(95396), tmdbID: 95396, initialSeason: 2, initialEpisodeGroup: nil, initialEpisodeOffset: nil))
      }),
    ]

    // MARK: - 播放

    private static let server = "客厅 Emby"

    private static func play(_ id: Int) -> Opening {
      .play { $0.play(.serverItem(serverName: server, itemID: "\(id)"), media: media(id)) }
    }

    private static let playEpisode = Opening.play {
      $0.play(.serverEpisode(serverName: server, itemID: UIPreviewLibrary.title(95396)!.episodeItemID(2, 7)))
    }

    private static let playback: [Self] = [
      .init("player.movie", .playback, "播放电影", play(693134)),
      .init("player.episode", .playback, "播放一集", playEpisode),
      .init("player.slow", .playback, "起播很慢", play(693134), ["/Videos/*": .never]),
      .init("player.failure", .playback, "视频打不开", play(693134), ["/Videos/*": .http(500, "Internal Server Error")]),
    ]

    // MARK: - 状态

    private static let status: [Self] = [
      .init("status", .status, "状态", .tab(.status)),
      .init("status.loading", .status, "加载中", .tab(.status), ["/dashboard/*": .never, "/download/*": .never, "/history/*": .never]),
      .init("status.empty", .status, "没有任务和记录", .tab(.status), ["/download/": .json([]), "/history/transfer": .ok(["list": [], "total": 0])]),
      .init("status.failure", .status, "加载失败", .tab(.status), ["/dashboard/*": .offline, "/download/*": .offline, "/history/*": .offline]),
    ]

    // MARK: - 设置

    private static let settings: [Self] = [
      .init("settings", .settings, "设置", .tab(.system)),
      .init("settings.limited", .settings, "设置：权限很少", .tab(.system), accounts: ["小朋友"]),
      .init("settings.updated", .settings, "更新后第一次打开设置", .tab(.system),
        prepare: { UserDefaults.standard.removeObject(forKey: AppChangelog.presentedVersionKey) }),
      .init("settings.accounts", .settings, "账号", .settings(.accounts), accounts: ["妈妈", "小朋友", "admin"]),
      .init("settings.connection", .settings, "连接信息", .settings(.connection)),
      .init("settings.playback", .settings, "播放", .settings(.playback)),
      .init("settings.libraries", .settings, "媒体库", .settings(.mediaLibraries)),
      .init("settings.recommendation", .settings, "推荐内容", .settings(.recommendation)),
      .init("settings.explore", .settings, "探索内容", .settings(.exploreContent)),
      .init("settings.topShelf", .settings, "主屏推荐", .settings(.topShelfSelection)),
      .init("settings.mediaSources", .settings, "搜索数据源", .settings(.mediaSourceSelection)),
      .init("settings.sites", .settings, "搜索站点", .settings(.siteSelection)),
      .init("settings.sitesFailure", .settings, "搜索站点：加载失败", .settings(.siteSelection), ["/site/*": .offline, "/system/setting/public/IndexerSites": .offline]),
      .init("settings.filter", .settings, "过滤规则", .settings(.hardFilter)),
      .init("settings.memory", .settings, "内存优化", .settings(.memoryOptimization)),
      .init("settings.changelog", .settings, "更新日志", .settings(.changelog)),
      .init("settings.licenses", .settings, "许可", .settings(.licenses)),
      .init("settings.logs", .settings, "日志", .settings(.logs)),
    ]

    // MARK: - 面板

    private static func resource(_ index: Int) -> Context { decode(UIPreviewMoviePilot.torrents[index]) }

    private static let sheets: [Self] = [
      .init("sheet.download", .sheets, "添加下载", .sheet { service in
        let context = resource(0)
        return AnyView(AddDownloadSheet(apiService: service, torrent: context.torrent_info!, media: context.media_info, meta: context.meta_info))
      }),
      .init("sheet.downloadUnrecognized", .sheets, "添加下载：没识别出影片", .sheet { service in
        AnyView(AddDownloadSheet(apiService: service, torrent: resource(5).torrent_info!))
      }),
      .init("sheet.subscribe", .sheets, "新增订阅", .sheet { service in
        AnyView(SubscribeSheet(apiService: service, subscribe: decode([
          "name": "沙丘2", "year": "2024", "type": "电影", "tmdbid": 693134, "media_source": "themoviedb", "media_id": "693134",
          "poster": UIPreviewArtwork.url(.poster, "693134"),
        ]), isNewSubscription: true))
      }),
      .init("sheet.subscribeEdit", .sheets, "编辑订阅", .sheet { service in
        AnyView(SubscribeSheet(apiService: service, subscribe: decode(UIPreviewMoviePilot.subscriptionList[0]), isNewSubscription: false))
      }),
      .init("sheet.fork", .sheets, "复用别人的订阅", .sheet { service in
        AnyView(ForkSubscribeSheet(share: decode(UIPreviewMoviePilot.shareForSheet()), onFork: { _ in }, subscriptionHandler: SubscriptionHandler(apiService: service)))
      }),
      .init("sheet.reorganize", .sheets, "重新整理", .sheet { service in
        AnyView(ReorganizeSheet(
          apiService: service, records: [decode(UIPreviewMoviePilot.transfers[2])], sourceSession: service.sessionSnapshot(),
          validateBeforeSubmit: { nil }, onDone: {}))
      }),
      .init("sheet.subtitle", .sheets, "下载字幕", .sheet { service in
        AnyView(SubtitleDownloadSheet(viewModel: SubtitleDownloadViewModel(
          subtitle: decode(UIPreviewMoviePilot.subtitleItems[1]), request: subtitleRequest, apiService: service)))
      }),
      .init("sheet.manualSearch", .sheets, "查询媒体 ID", .sheet { AnyView(ManualMediaSearchSheet(apiService: $0, source: .themoviedb, onSelect: { _, _ in })) }),
      .init("sheet.trialRule", .sheets, "试看订阅规则", .sheet { AnyView(EpisodeTrialRuleSheet(service: $0.sessionScope.episodeTrial, apiService: $0)) }),
    ]
  }
#endif
