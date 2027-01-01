#if DEBUG
  import SwiftUI

  /// 场景清单。一个画面只留一个场景；只有错误码或原因不同、画面相同的不重复加。
  extension UIPreviewScene {
    static let all: [Self] = accountScenes + homeScenes + subscriptionScenes + browseScenes + searchScenes + detailScenes
      + episodeScenes + playbackScenes + statusScenes + settingsScenes + sheetScenes
    /// 目录里列的全部：`all` 加上从它挑出来的文档配图。
    static let catalog = all + docs

    private typealias Server = UIPreviewMoviePilot

    private static let failed = UIPreviewReply.http(500, "Internal Server Error")
    private static let empty = UIPreviewReply.json([])

    private static func version(_ version: String) -> UIPreviewReply { .ok(Server.globalSettings(version: version)) }

    // MARK: - 打开与账号

    private static let signIn: [UIPreviewStep] = [.type("admin", into: "用户名"), .type("preview", into: "密码"), .press("登录")]
    private static let family = ["妈妈", "小朋友", "admin"]

    /// 兼容清单说当前版本从 v3.4.1 起不兼容，新版本已经发布。
    private static let newerApp: KeyValuePairs<String, UIPreviewReply> = {
      let current = AppVersionInfo.currentAppVersion().replacing("v", with: "")
      return [
        "/CHANTXU64/MoviePilot-TV/main/compatibility.json": .json(["segments": [
          ["tvVersion": "99.0.0", "compatibleMoviePilotVersions": ["v3.4.0", "v3.4.1"]],
          ["tvVersion": current, "incompatibleMoviePilotFrom": "v3.4.1", "compatibleMoviePilotVersions": ["v3.4.0"]],
        ]]),
        "/repos/CHANTXU64/MoviePilot-TV/releases/latest": .json([
          "tag_name": "v99.0.0", "assets": [["name": "MoviePilot-TV.ipa", "state": "uploaded"]],
        ]),
      ]
    }()

    private static let accountScenes: [Self] = [
      .init("account.login", .account, "第一次打开：登录", .launch, accounts: []),
      .init("account.loginRejected", .account, "登录：密码错误", .launch, accounts: [], ["POST /login/access-token": .http(401, "用户名或密码错误")], steps: signIn),
      .init("account.loginMFA", .account, "登录：账号开了两步验证", .launch, accounts: [],
        ["POST /login/access-token": .http(401, "需要双重验证", headers: ["X-MFA-Required": "true"])], steps: signIn),
      .init("account.loginWaiting", .account, "登录中", .launch, accounts: [], ["POST /login/access-token": .never], steps: signIn),
      Self("account.plaintext", .account, "钥匙串不能用：问要不要明文保存", .launch, accounts: [], steps: signIn).withBrokenKeychain(),
      .init("account.picker", .account, "打开时选择账号", .launch, accounts: family) { _ in
        UserDefaults.standard.set(true, forKey: SessionManager.selectAtLaunchKey)
      },
      Self("account.pickerSignedOut", .account, "选择账号：有账号要重新登录", .launch, accounts: family) { _ in
        UserDefaults.standard.set(true, forKey: SessionManager.selectAtLaunchKey)
      }.signedOut("妈妈"),
      .init("account.scanLogin", .account, "登录：扫码登录的说明", .launch, accounts: [], steps: [.press("扫码登录")]),
      .init("account.serverUnbound", .account, "登录后：还没绑定媒体服务器账号", .launch, accounts: [],
        ["/mediaserver/account-bindings": .ok([["server": server, "server_type": "emby", "status": "unbound"]])],
        steps: [.type("妈妈", into: "用户名"), .type("preview", into: "密码"), .press("登录"), .see("知道了")]),
      .init("account.add", .account, "添加账号", .accountForm(.add(defaultServerURL: UIPreviewBackend.serverURL))),
      .init("account.slowStartup", .account, "打开时核对账号很慢", .launch, ["/user/current": .never]),
      .init("account.expired", .account, "登录已失效", .launch,
        ["/user/current": .http(401, "token 已失效"), "POST /login/access-token": .http(401, "用户名或密码错误")]),
      .init("account.limited", .account, "权限很少的账号", .launch, accounts: ["小朋友"]),
      .init("account.oldBackend", .account, "MoviePilot 版本过低", .launch, ["/system/global*": version("v2.1.0")]),
      .init("account.updateAvailable", .account, "MoviePilot 升级后不兼容，提醒更新 App", .launch, newerApp, steps: [.see("建议更新")]),
    ]

    // MARK: - 媒体库

    private static let twoServers: KeyValuePairs<String, UIPreviewReply> = ["/mediaserver/clients": .json(Server.twoServers), "/system/setting/MediaServers": .ok(["value": Server.twoServers])]
    /// 从标签栏往下三次，停在「我的媒体库」的第一个库上。
    private static let toLibraries = UIPreviewStep.move(.down, times: 3)

    private static let byName: [UIPreviewStep] = [toLibraries, .press("电影"), .menu("排序"), .press("名称")]
    /// 设置里打开了「默认打开媒体库详情」。
    private static let opensLibraryDetail: (AccountDataScope) -> Void = { _ in LibraryMoviePreferences.shared.opensLibraryDetail = true }

    private static let libraryMovie: [UIPreviewStep] = [toLibraries, .press("电影"), .press("沙丘2")]
    private static let libraryShow: [UIPreviewStep] = [toLibraries, .press("剧集"), .press("人生切割术")]
    private static let homeVideos: KeyValuePairs<String, UIPreviewReply> = ["/mediaserver/library": .json(Server.libraries + [Server.familyLibrary])]
    /// 设置里打开了「显示独立视频」，混合内容的库也列出来。
    private static let showsVideos: (AccountDataScope) -> Void = { _ in LibraryMoviePreferences.shared.showsIndependentVideos = true }

    private static let homeScenes: [Self] = [
      .init("home", .home, "媒体库", .tab(.home)),
      .init("home.libraries", .home, "我的媒体库", .tab(.home), steps: [toLibraries]),
      .init("home.libraryRows", .home, "每个库最近添加的内容", .tab(.home), steps: [.move(.down, times: 6)]),
      .init("home.continueMenu", .home, "继续观看：长按菜单", .tab(.home), steps: [.move(.down), .menu("人生切割术")]),
      .init("home.latestMenu", .home, "最近添加：长按菜单", .tab(.home), steps: [.move(.down, times: 2), .menu("三体")]),
      .init("home.recognizing", .home, "正在识别媒体信息", .tab(.home), ["/Users/*": .never, "/media/*": .never],
        steps: [.move(.down, times: 2), .press("三体")]),
      .init("home.loading", .home, "加载中", .tab(.home), ["/mediaserver/*": .never]),
      .init("home.empty", .home, "没有媒体服务器", .tab(.home), ["/mediaserver/*": empty, "/system/setting/MediaServers": .ok(["value": []])]),
      .init("home.failure", .home, "加载失败", .tab(.home), ["/mediaserver/*": failed]),
      .init("home.rowFailure", .home, "只有一行加载失败", .tab(.home), ["/mediaserver/latest": failed]),
      .init("home.bindingInvalid", .home, "媒体服务器账号绑定已失效", .tab(.home), ["/mediaserver/playing": Server.invalidBinding]),
      .init("home.librariesFailure", .home, "媒体库列表加载失败", .tab(.home), ["/mediaserver/library": failed], steps: [toLibraries]),
      .init("home.servers", .home, "多台媒体服务器", .tab(.home), twoServers),
      .init("home.serversLibraries", .home, "多台媒体服务器：我的媒体库", .tab(.home), twoServers, steps: [.move(.down, times: 5)]),
      .init("home.localServer", .home, "MoviePilot 本地库：正在建立索引、目录离线", .tab(.home), [
        "/mediaserver/clients": .json(Server.withLocalServer), "/system/setting/MediaServers": .ok(["value": Server.withLocalServer]),
      ], steps: [.move(.down, times: 6)]),
      .init("home.favorites", .home, "我的收藏", .tab(.home), steps: [toLibraries, .press("我的收藏")]),
      .init("home.favoritesEmpty", .home, "我的收藏：还没有收藏", .tab(.home), ["/mediaserver/favorites": empty], steps: [toLibraries, .press("我的收藏")]),
      .init("home.library", .home, "浏览一个库", .tab(.home), steps: [toLibraries, .press("电影")]),
      .init("home.libraryMenu", .home, "浏览一个库：风格筛选", .tab(.home), steps: [toLibraries, .press("电影"), .menu("风格")]),
      .init("home.libraryNames", .home, "浏览一个库：按名称排序，可以按首字母跳", .tab(.home), steps: byName),
      .init("home.libraryShows", .home, "浏览剧集库：标出没看的集数", .tab(.home), steps: [toLibraries, .press("剧集"), .move(.down)]),
      .init("home.libraryEmpty", .home, "浏览一个库：没有内容", .tab(.home), ["/mediaserver/browse": .json(["items": [], "has_more": false])],
        steps: [toLibraries, .press("动画")]),
      .init("home.libraryFailure", .home, "浏览一个库：加载失败", .tab(.home), ["/mediaserver/browse": failed], steps: [toLibraries, .press("动画")]),
      .init("home.collection", .home, "库里的一个合集", .tab(.home), steps: [toLibraries, .press("电影"), .press("沙丘（系列）")]),
      .init("home.movieDetail", .home, "媒体库里的一部电影", .tab(.home), steps: libraryMovie, prepare: opensLibraryDetail),
      .init("home.movieFiles", .home, "媒体库里的一部电影：演职员、文件信息", .tab(.home),
        steps: libraryMovie + [.wait(1), .move(.down, times: 2)], prepare: opensLibraryDetail),
      .init("home.movieOptions", .home, "媒体库里的一部电影：播放选项", .tab(.home), steps: libraryMovie + [.press("播放选项")], prepare: opensLibraryDetail),
      .init("home.discGuide", .home, "媒体库里的一部电影：去哪里找蓝光原盘", .tab(.home),
        steps: libraryMovie + [.press("播放选项"), .press("查找蓝光原盘")], prepare: { opensLibraryDetail($0); showsDiscSearch($0) }),
      .init("home.showDetail", .home, "媒体库里的一部剧", .tab(.home), steps: libraryShow, prepare: opensLibraryDetail),
      .init("home.showEpisodes", .home, "媒体库里的一部剧：集列表", .tab(.home), steps: libraryShow + [.wait(1), .move(.down)], prepare: opensLibraryDetail),
      .init("home.episodePanel", .home, "媒体库里的一集：播放选项", .tab(.home),
        steps: libraryShow + [.wait(1), .move(.down), .menu("中阴"), .press("详情")], prepare: opensLibraryDetail),
      .init("home.videos", .home, "浏览一个有独立视频的库", .tab(.home), homeVideos, steps: [toLibraries, .press("家庭录像")], prepare: showsVideos),
      .init("home.videoDetail", .home, "一个独立视频", .tab(.home), homeVideos, steps: [toLibraries, .press("家庭录像"), .press("海边的周末")], prepare: showsVideos),
    ]

    // MARK: - 订阅

    private static func subscription(_ id: Int) -> Any { Server.subscriptionList.first { $0["id"] as? Int == id }! }

    /// 去掉今天播出的《葬送的芙莉莲》和《羊毛战记》。
    private static let notAiringToday = Server.subscriptionList.filter { ![1, 6].contains($0["id"] as! Int) }

    private static let subscriptionScenes: [Self] = [
      .init("subscriptions", .subscriptions, "订阅", .tab(.subscriptions)),
      .init("subscriptions.second", .subscriptions, "订阅：往下一屏", .tab(.subscriptions), steps: [.move(.down, times: 4)]),
      .init("subscriptions.type", .subscriptions, "按类型筛选", .tab(.subscriptions), steps: [.menu("类型")]),
      .init("subscriptions.subscriber", .subscriptions, "按订阅者筛选", .tab(.subscriptions), steps: [.menu("订阅者")]),
      .init("subscriptions.group", .subscriptions, "只看没有合适资源的", .tab(.subscriptions), steps: [.press("没有合适资源")]),
      .init("subscriptions.menu", .subscriptions, "长按菜单", .tab(.subscriptions), steps: [.move(.down, times: 3), .menu("羊毛战记")]),
      .init("subscriptions.cancel", .subscriptions, "取消订阅确认", .tab(.subscriptions),
        steps: [.move(.down, times: 3), .menu("羊毛战记"), .press("取消订阅")]),
      .init("subscriptions.reset", .subscriptions, "重置订阅确认", .tab(.subscriptions),
        steps: [.move(.down, times: 3), .menu("羊毛战记"), .press("重置订阅")]),
      .init("subscriptions.notice", .subscriptions, "右上角的提示：操作没做成", .tab(.subscriptions), ["/subscribe/search/*": .offline],
        steps: [.move(.down, times: 3), .menu("羊毛战记"), .press("搜索订阅")]),
      .init("subscriptions.loading", .subscriptions, "加载中", .tab(.subscriptions), ["/subscribe/": .never]),
      .init("subscriptions.empty", .subscriptions, "没有订阅", .tab(.subscriptions), ["/subscribe/": empty, "/subscribe/history*": empty]),
      .init("subscriptions.failure", .subscriptions, "加载失败", .tab(.subscriptions), ["/subscribe/": failed]),
      .init("subscriptions.stale", .subscriptions, "刷新失败，显示旧数据", .tab(.subscriptions), ["GET /subscribe/": .afterFirst(.offline)],
        steps: [.wait(11)]),
      .init("subscriptions.oldBackend", .subscriptions, "旧版 MoviePilot：没有日历", .tab(.subscriptions), ["/system/global*": version("v3.0.4")]),

      .init("subscriptions.calendar", .subscriptions, "日历", .tab(.subscriptions), steps: [.segment("日历")]),
      .init("subscriptions.calendarShelf", .subscriptions, "日历：焦点在海报上", .tab(.subscriptions), steps: [.segment("日历"), .move(.down, times: 3)]),
      .init("subscriptions.calendarNoneToday", .subscriptions, "日历：今天没有更新", .tab(.subscriptions), ["/subscribe/": .json(notAiringToday)],
        steps: [.segment("日历"), .move(.down, times: 3)]),
      .init("subscriptions.calendarLoading", .subscriptions, "日历：第一次读取", .tab(.subscriptions), ["/subscribe/calendar": .never], steps: [.segment("日历")]),
      .init("subscriptions.calendarEmpty", .subscriptions, "日历：没有更新", .tab(.subscriptions), ["/subscribe/calendar": .json(["items": [], "total": 0])], steps: [.segment("日历")]),
      .init("subscriptions.calendarFailure", .subscriptions, "日历：加载失败", .tab(.subscriptions), ["/subscribe/calendar": failed], steps: [.segment("日历")]),
      .init("subscriptions.calendarNone", .subscriptions, "日历：还没有订阅", .tab(.subscriptions), ["/subscribe/": empty], steps: [.segment("日历")]),

      .init("subscriptions.history", .subscriptions, "历史", .tab(.subscriptions), steps: [.segment("历史")]),
      .init("subscriptions.historyTrials", .subscriptions, "历史：试看", .tab(.subscriptions), steps: [.segment("历史"), .press("试看")]),
      .init("subscriptions.historyMenu", .subscriptions, "历史：长按菜单", .tab(.subscriptions), steps: [.segment("历史"), .move(.down, times: 2), .menu("三体")]),
      .init("subscriptions.historyDelete", .subscriptions, "历史：删除记录确认", .tab(.subscriptions),
        steps: [.segment("历史"), .move(.down, times: 2), .menu("三体"), .press("删除记录")]),
      .init("subscriptions.historyEmpty", .subscriptions, "历史：没有记录", .tab(.subscriptions), ["/subscribe/history*": empty], steps: [.segment("历史")]),
      .init("subscriptions.historyFailure", .subscriptions, "历史：加载失败", .tab(.subscriptions), ["/subscribe/history*": failed], steps: [.segment("历史")]),

      .init("subscriptions.statusMissing", .subscriptions, "状态：播出了还没下到", .tab(.subscriptions), steps: [.press("羊毛战记")]),
      .init("subscriptions.statusFailed", .subscriptions, "状态：搜索失败", .tab(.subscriptions), steps: [.press("奇爱博士：我如何学会停止恐惧并爱上炸弹")]),
      .init("subscriptions.statusSearching", .subscriptions, "状态：搜索中", .tab(.subscriptions), steps: [.press("双城之战")]),
      .init("subscriptions.statusDownloading", .subscriptions, "状态：下载中", .tab(.subscriptions), steps: [.press("人生切割术")]),
      .init("subscriptions.statusToday", .subscriptions, "状态：今天更新", .tab(.subscriptions), steps: [.move(.down, times: 4), .press("葬送的芙莉莲")]),
      .init("subscriptions.statusPaused", .subscriptions, "状态：已暂停", .tab(.subscriptions), steps: [.press("熊家餐馆")]),
      .init("subscriptions.statusPending", .subscriptions, "状态：待定，新一季还没有集信息", .tab(.subscriptions), steps: [.press("星期三")]),
      .init("subscriptions.statusLong", .subscriptions, "状态：六十集的季", .tab(.subscriptions), steps: [.press("海贼王")]),
      .init("subscriptions.statusNew", .subscriptions, "状态：刚订阅，还没有活动", .tab(.subscriptions), ["/subscribe/5/activity": .json(["items": []])], steps: [.press("最后生还者")]),
      .init("subscriptions.statusActivityFailure", .subscriptions, "状态：最近活动加载失败", .tab(.subscriptions), ["/subscribe/6/activity": failed], steps: [.press("羊毛战记")]),
      .init("subscriptions.statusHistory", .subscriptions, "状态：已完成的订阅", .tab(.subscriptions), steps: [.segment("历史"), .press("三体")]),

      .init("subscriptions.season", .subscriptions, "分季订阅",
        .page { $0.push(SubscribeSeasonRequest(mediaInfo: media(1396), initialSeason: nil, initialEpisodeGroup: nil)) }),
      .init("subscriptions.seasonDetail", .subscriptions, "分季订阅：一季的简介",
        .page { $0.push(SubscribeSeasonRequest(mediaInfo: media(1396), initialSeason: 1, initialEpisodeGroup: nil)) }, steps: [.press("第 1 季")]),
      .init("subscriptions.seasonGroup", .subscriptions, "分季订阅：选剧集组",
        .page { $0.push(SubscribeSeasonRequest(mediaInfo: media(37854), initialSeason: nil, initialEpisodeGroup: nil)) }, steps: [.menu("剧集组")]),
    ]

    // MARK: - 推荐与探索

    private static let hideAll: (AccountPreferenceID, [String]) -> (AccountDataScope) -> Void = { key, ids in
      { data in _ = data.save(Dictionary(uniqueKeysWithValues: ids.map { ($0, false) }), for: key) }
    }

    private static let browseScenes: [Self] = [
      .init("recommend", .browse, "推荐", .tab(.recommend)),
      .init("recommend.second", .browse, "推荐：焦点在海报上", .tab(.recommend), steps: [.move(.down, times: 4)]),
      .init("recommend.menu", .browse, "推荐：长按菜单", .tab(.recommend), steps: [.move(.down, times: 3), .menu("三体")]),
      .init("recommend.loading", .browse, "推荐：加载中", .tab(.recommend), ["/recommend/*": .never, "/anilist/*": .never]),
      .init("recommend.failure", .browse, "推荐：加载失败", .tab(.recommend), ["/recommend/*": .offline, "/anilist/*": .offline]),
      .init("recommend.none", .browse, "推荐：没有启用的货架", .tab(.recommend), ["/recommend/source": empty], prepare: hideAll(.recommendVisibility, RecommendViewModel.allShelves.map(\.id))),
      .init("explore", .browse, "探索", .tab(.explore)),
      .init("explore.menu", .browse, "探索：筛选菜单", .tab(.explore), steps: [.menu("风格")]),
      .init("explore.douban", .browse, "探索：豆瓣", .tab(.explore), steps: [.segment("豆瓣")]),
      .init("explore.shares", .browse, "探索：订阅分享", .tab(.explore), steps: [.segment("订阅分享")]),
      .init("explore.empty", .browse, "探索：没有结果", .tab(.explore), ["/discover/tmdb*": empty]),
      .init("explore.failure", .browse, "探索：加载失败", .tab(.explore), ["/discover/*": .offline]),
      .init("explore.sourceFailure", .browse, "探索：来源列表加载失败", .tab(.explore), ["/discover/source": .offline]),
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
    private static let subtitleSearch = Opening.page { $0.push(subtitleRequest) }
    private static let recentTerms: (AccountDataScope) -> Void = { data in
      for term in ["人生切割术", "奥本海默", "沙丘"] { data.recordSearch(term) }
    }

    private static let searchScenes: [Self] = [
      .init("search", .search, "搜索：还没输入", .tab(.search)),
      .init("search.results", .search, "搜索：结果", .tab(.search), steps: [.type("沙丘")]),
      .init("search.empty", .search, "搜索：没有结果", .tab(.search), steps: [.type("不存在的片名")]),
      .init("search.failure", .search, "搜索：都失败", .tab(.search), ["/media/search": .offline, "/subscribe/shares": .offline], steps: [.type("沙丘")]),
      .init("search.partial", .search, "搜索：订阅分享失败", .tab(.search), ["/subscribe/shares": .offline], steps: [.type("沙丘")]),
      .init("search.trendingFailure", .search, "搜索：热门内容加载失败", .tab(.search), ["/recommend/*": .offline]),
      .init("search.recent", .search, "搜资源：最近搜索", .tab(.search), steps: [.segment("资源")], prepare: recentTerms),
      .init("search.sites", .search, "搜资源：选站点", .tab(.search), steps: [.segment("资源"), .menu("默认")]),
      .init("search.resources", .search, "搜资源：结果", .tab(.search), steps: [.segment("资源"), .type("沙丘"), .press("搜索资源")]),
      .init("search.subtitles", .search, "搜字幕：结果", .tab(.search), steps: [.segment("字幕"), .type("沙丘"), .press("搜索字幕")]),

      .init("resource", .search, "资源结果", resourceSearch),
      .init("resource.sort", .search, "资源结果：排序菜单", resourceSearch, steps: [.menu("默认")]),
      .init("resource.filter", .search, "资源结果：筛选菜单", resourceSearch, steps: [.menu("站点")]),
      .init("resource.searching", .search, "资源：还在搜索", resourceSearch, ["/search/*": Server.unfinishedSearch]),
      .init("resource.partial", .search, "资源：部分站点失败", resourceSearch, ["/search/*": Server.partlyFailedSearch]),
      .init("resource.empty", .search, "资源：没有结果", resourceSearch, ["/search/*": Server.emptySearch]),
      .init("resource.failure", .search, "资源：搜索失败", resourceSearch, ["/search/*": .offline]),
      .init("subtitle", .search, "字幕结果", subtitleSearch),
      .init("subtitle.searching", .search, "字幕：还在搜索", subtitleSearch, ["/search/subtitle/*": .stream([["type": "progress", "text": "正在搜索字幕 …", "value": 40]], ends: false)]),
      .init("subtitle.empty", .search, "字幕：没有结果", subtitleSearch, ["/search/subtitle/*": .stream([["type": "done", "items": [], "value": 100]])]),
      .init("subtitle.failure", .search, "字幕：搜索失败", subtitleSearch, ["/search/subtitle/*": .offline]),
    ]

    // MARK: - 详情

    private static let sparse: [String: Any] = ["tmdb_id": 1_226_578, "source": "themoviedb", "type": "电影", "title": "长安三万里", "year": "2023"]

    private static let fromDouban = Opening.page { $0.push(decode(Server.media(UIPreviewLibrary.title(693134)!, from: "douban")) as MediaInfo) }
    private static let showsDiscSearch: (AccountDataScope) -> Void = { _ in
      UserDefaults.standard.set(PlaybackPreferences.DiscSearchMode.show.rawValue, forKey: PlaybackPreferences.discSearchModeKey)
    }
    private static let searchMissingDisc: [UIPreviewStep] = [.press("播放选项"), .press("查找蓝光原盘"), .see("没有找到这部片的蓝光原盘")]
    private static let notOnTMDB: KeyValuePairs<String, UIPreviewReply> = [
      "/media/recognize*": .json([String: Any]()), "/media/mapping*": .json(NSNull()), "/media/search": empty,
    ]

    private static let detailScenes: [Self] = [
      .init("detail.movie", .detail, "电影：已入库", detail(693134)),
      .init("detail.movieRows", .detail, "电影：演员、短评", detail(693134), steps: [.move(.down)]),
      .init("detail.movieShelves", .detail, "电影：推荐", detail(693134), steps: [.move(.down, times: 4)]),
      .init("detail.reviews", .detail, "电影：影评", detail(693134), steps: [.move(.down), .press("影评")]),
      .init("detail.comment", .detail, "读一条短评", detail(693134), steps: [.move(.down, times: 2), .press("节奏比想象中慢")]),
      .init("detail.review", .detail, "读一篇影评", detail(693134), steps: [.move(.down), .press("影评"), .press("没有人能选择自己的命运")]),
      .init("detail.commentsFailure", .detail, "短评加载失败", detail(693134), ["/douban/interests*": .offline], steps: [.move(.down)]),
      .init("detail.searchMenu", .detail, "搜索菜单", detail(693134), steps: [.menu("搜索")]),
      .init("detail.searchTitles", .detail, "搜索菜单：选站点", detail(693134), steps: [.menu("搜索"), .press("搜索资源")]),
      .init("detail.links", .detail, "打开其他详情页的菜单", detail(693134), steps: [.menu("打开其他详情页")]),
      .init("detail.playbackOptions", .detail, "电影：播放选项", detail(693134), steps: [.press("播放选项")]),
      .init("detail.playbackVersions", .detail, "电影：选文件版本", detail(693134), steps: [.press("播放选项"), .menu("视频")]),
      .init("detail.disc", .detail, "没入库的电影：找到的蓝光原盘", detail(157336), steps: [.press("蓝光原盘"), .press("查找蓝光原盘"), .see("找到 1 张")], prepare: showsDiscSearch),
      .init("detail.discFiles", .detail, "已入库的电影：再加上找到的蓝光原盘", detail(693134), steps: [.press("播放选项"), .press("查找蓝光原盘"), .see("找到 2 张")], prepare: showsDiscSearch),
      .init("detail.discPicker", .detail, "没入库的电影：选一张蓝光原盘", detail(27205),
        steps: [.press("蓝光原盘"), .press("查找蓝光原盘"), .see("找到 2 张"), .menu("选择蓝光原盘")], prepare: showsDiscSearch),
      .init("detail.discMissing", .detail, "没找到蓝光原盘", detail(872585), steps: searchMissingDisc, prepare: showsDiscSearch),
      .init("detail.discFolder", .detail, "手动指定蓝光原盘的目录", detail(872585), steps: searchMissingDisc + [.press("手动指定目录")], prepare: showsDiscSearch),
      .init("detail.movieMissing", .detail, "电影：没入库", detail(157336)),
      .init("detail.unsubscribe", .detail, "取消订阅确认", detail(157336), steps: [.press("已订阅")]),
      .init("detail.bright", .detail, "电影：浅色背景", detail(129)),
      .init("detail.longTitle", .detail, "电影：片名很长", detail(1_011_985)),
      .init("detail.sparse", .detail, "电影：没有简介和图片", .page { $0.push(decode(sparse) as MediaInfo) },
        ["/media/1226578": .json(sparse), "/tmdb/*": empty, "/douban/*": empty]),
      .init("detail.show", .detail, "剧集：两季，缺最后几集", detail(95396)),
      .init("detail.showRows", .detail, "剧集：集列表和分季", detail(95396), steps: [.move(.down)]),
      .init("detail.showManySeasons", .detail, "剧集：二十多季", detail(37854), steps: [.move(.down)]),
      .init("detail.seasonMenu", .detail, "剧集：选季", detail(37854), steps: [.move(.down), .menu("季")]),
      .init("detail.showAiring", .detail, "剧集：还有没播的集", detail(209867), steps: [.move(.down)]),
      .init("detail.douban", .detail, "从豆瓣打开", fromDouban),
      .init("detail.doubanNotFound", .detail, "没识别出 TMDB 信息", fromDouban, notOnTMDB, steps: [.press("TMDB")]),
      .init("detail.loading", .detail, "加载中", detail(693134), ["/media/*": .never]),
      .init("detail.retrying", .detail, "网络断开，正在重试", detail(693134), ["/media/*": .offline], steps: [.see("正在重试")]),
      .init("detail.failure", .detail, "加载失败", detail(693134), ["/media/*": .http(404, "没有找到媒体信息")], steps: [.see("请返回后重试")]),
      .init("detail.limited", .detail, "没有搜索和订阅权限", detail(693134), accounts: ["访客"], steps: [.press("继续使用")]),
      .init("detail.collection", .detail, "系列", .page {
        $0.push(decode(["tmdb_id": 726871, "collection_id": 726871, "source": "themoviedb", "type": "合集", "title": "沙丘（系列）",
          "poster_path": UIPreviewArtwork.url(.poster, "693134"), "backdrop_path": UIPreviewArtwork.url(.backdrop, "693134")]) as MediaInfo)
      }),
      .init("detail.person", .detail, "人物", person),
      .init("detail.personBiography", .detail, "人物：完整简介", person, steps: [.press("母亲曾是百老汇舞者")]),
    ]

    private static let person = Opening.page {
      $0.push(decode(["id": "1190668", "source": "themoviedb", "name": "提莫西·查拉梅", "profile_path": "/person-1190668.jpg"]) as Person)
    }

    // MARK: - 单集与试看

    /// 《幕府将军》只入库了前七集，也没有订阅：第八集起可以试看。
    private static let shogun = detail(126308)
    /// 移到剧集那一排。等「继续播放」查到看到哪一集再移，那一排才停在第七集。
    private static let toEpisodes: [UIPreviewStep] = [.see("第 1 季第 7 集"), .move(.down)]
    private static let openEpisode: [UIPreviewStep] = toEpisodes + [.press("生命的深渊")]
    private static let startTrial: [UIPreviewStep] = openEpisode + [.press("试看"), .wait(6)]
    private static let toTrialSubscription: [UIPreviewStep] = startTrial + [.tab(.subscriptions), .wait(1), .move(.down, times: 3)]
    /// App 登录后自动添加的规则组读不回来，就是在网页端被删掉的样子。
    private static let trialRuleDeleted: KeyValuePairs<String, UIPreviewReply> = ["/system/setting/UserFilterRuleGroups": .ok(["value": []])]
    /// 按下试看以后才查到这次添加的下载。
    private static let trialAdded = UIPreviewReply.afterFirst(.json(Server.trialDownloads))
    /// 第一次查到正在整理，再查时已经整理完。
    private static func trialOrganized(succeeded: Bool) -> KeyValuePairs<String, UIPreviewReply> {
      [
        "/history/download": trialAdded, "/transfer/queue": .onlyFirst(.json(Server.trialQueue)),
        "/history/transfer": Server.trialTransfer(succeeded: succeeded),
      ]
    }

    private static let episodeScenes: [Self] = [
      .init("episodes", .episodes, "全部剧集", .page {
        $0.push(MediaEpisodeGridRequest(mediaInfo: media(95396), tmdbID: 95396, initialSeason: 2, initialEpisodeGroup: nil, initialEpisodeOffset: nil))
      }),
      .init("episodes.menu", .episodes, "一集的长按菜单", shogun, steps: toEpisodes + [.menu("生命的深渊")]),
      .init("episodes.panel", .episodes, "一集：可以试看", shogun, steps: openEpisode),
      .init("episodes.panelPlayable", .episodes, "一集：可以播放", shogun, steps: toEpisodes + [.menu("一炷香的时间"), .press("详情")]),
      .init("episodes.panelVersions", .episodes, "一集：选文件版本", shogun, steps: toEpisodes + [.menu("一炷香的时间"), .press("详情"), .menu("视频")]),
      .init("episodes.panelDisc", .episodes, "一集：没找到蓝光原盘", shogun,
        steps: toEpisodes + [.menu("一炷香的时间"), .press("详情"), .press("查找蓝光原盘"), .see("没有找到这一集的蓝光原盘")], prepare: showsDiscSearch),
      .init("episodes.panelSubscribed", .episodes, "一集：这一季已有订阅，不能试看", detail(95396), steps: [.see("第 2 季第 7 集"), .move(.down), .press("下班之后")]),
      .init("episodes.panelUpcoming", .episodes, "一集：还没播出", detail(209867), ["/subscribe/": empty, "/subscribe/media/*": .json([String: Any]())], steps: [.move(.down), .press("第 2 季"), .move(.down, times: 2), .move(.right, times: 6), .press("第 8 集")]),
      .init("episodes.panelLimited", .episodes, "一集：普通账号不能试看", shogun, accounts: ["妈妈"], steps: openEpisode),
      .init("episodes.trialSearching", .episodes, "试看：正在搜索资源", shogun, steps: startTrial),
      .init("episodes.trialNothing", .episodes, "试看：没找到资源", shogun, ["/subscribe/execution/batches/*": .json([
        "batch_id": Server.searchBatchID, "state": "completed", "total_count": 1, "finished_count": 1, "download_counts": [String: Any](),
      ])], steps: startTrial),
      .init("episodes.trialDownloading", .episodes, "试看：下载中", shogun, ["/history/download": trialAdded, "/download/": .json(Server.trialTask)], steps: startTrial),
      .init("episodes.trialPanel", .episodes, "试看：下载中的面板", shogun, ["/history/download": .json(Server.trialDownloads), "/download/": .json(Server.trialTask)], steps: openEpisode),
      .init("episodes.trialOrganizing", .episodes, "试看：整理中", shogun, ["/history/download": trialAdded, "/transfer/queue": .json(Server.trialQueue)], steps: startTrial),
      .init("episodes.trialLibrary", .episodes, "试看：等待入库", shogun, trialOrganized(succeeded: true), steps: startTrial),
      .init("episodes.trialFailed", .episodes, "试看：整理失败", shogun, trialOrganized(succeeded: false), steps: startTrial),
      .init("episodes.trialSubscription", .episodes, "试看中的订阅卡片", shogun, steps: toTrialSubscription),
      .init("episodes.trialCancel", .episodes, "取消试看确认", shogun, steps: toTrialSubscription + [.press("幕府将军")]),
      .init("episodes.trialRuleDeleted", .episodes, "试看：规则组被删了", shogun, trialRuleDeleted, steps: startTrial),
      .init("episodes.serverFailure", .episodes, "媒体服务器读不到", shogun, ["/Shows/*": .offline, "/Users/*": .offline], steps: [.move(.down)]),
    ]

    // MARK: - 播放

    private static let server = "客厅 Emby"

    private static func play(_ id: Int) -> Opening {
      .play { $0.play(.serverItem(serverName: server, itemID: "\(id)"), media: media(id)) }
    }

    /// 《幕府将军》第一季的一集。第七集上次看到六成，接着播；前六集已看完，从头播。
    private static func playEpisode(_ number: Int = 7) -> Opening {
      .play { $0.play(.serverEpisode(serverName: server, itemID: UIPreviewLibrary.title(126308)!.episodeItemID(1, number))) }
    }

    /// 播起来以后叫出控制条，再打开「…」菜单里的一项。
    private static func more(_ name: String) -> [UIPreviewStep] { [.wait(4), .player(), .menu("菜单"), .press(name)] }

    /// 画面上只留面板，不让字幕挡在中间。
    private static let noSubtitles: (AccountDataScope) -> Void = { data in
      var settings = TrackSettings()
      settings.mode = .off
      _ = TrackMemoryStore(accountData: data).saveSettings(settings)
    }

    /// 第七集是在这台 Apple TV 上试看来的，这一季还没提醒过订阅。
    private static let triedEpisode: (AccountDataScope) -> Void = { data in
      let season = EpisodeTrialRequest.seasonKey(tmdbID: 126308, season: 1, episodeGroup: nil)
      let key = EpisodeTrialRequest.key(seasonKey: season, episodeID: 126308 * 1000 + 107, episodeNumber: 7)
      let reminder = EpisodeTrialSubscribeReminder(seasonKey: season, episodeKeys: [key])
      UserDefaults.standard.set(
        try! JSONEncoder().encode([reminder]), forKey: EpisodeTrialStorage.key(for: data.searchAccount!, slot: .reminders))
    }

    private static let playbackScenes: [Self] = [
      .init("player.movie", .playback, "播放中：画面和字幕", play(693134), steps: [.wait(9)]),
      .init("player.controls", .playback, "播放控制条", playEpisode(), steps: [.wait(4), .player()]),
      .init("player.subtitles", .playback, "字幕菜单", playEpisode(), steps: [.wait(4), .player(), .menu("字幕")]),
      .init("player.audio", .playback, "音频菜单", playEpisode(), steps: [.wait(4), .player(), .menu("音频")], prepare: noSubtitles),
      .init("player.versions", .playback, "版本菜单", playEpisode(), steps: [.wait(4), .player(), .menu("版本")], prepare: noSubtitles),
      .init("player.subtitleStyle", .playback, "字幕菜单：文本样式", playEpisode(), steps: [.wait(4), .player(), .menu("字幕"), .press("文本样式")]),
      .init("player.more", .playback, "更多菜单", playEpisode(), steps: [.wait(4), .player(), .menu("菜单")], prepare: noSubtitles),
      .init("player.scale", .playback, "更多菜单：画面比例", playEpisode(), steps: more("画面比例"), prepare: noSubtitles),
      .init("player.speed", .playback, "更多菜单：播放速度", playEpisode(), steps: more("播放速度"), prepare: noSubtitles),
      .init("player.seriesSkip", .playback, "更多菜单：本剧片头片尾", playEpisode(), steps: more("本剧片头片尾"), prepare: noSubtitles),
      .init("player.subtitleDelay", .playback, "调整字幕延迟", playEpisode(), steps: more("字幕延迟")),
      .init("player.skipIntro", .playback, "片头：连按两下跳过", playEpisode(1), steps: [.played(8.5)]),
      .init("player.playNext", .playback, "片尾：连按两下播下一集", playEpisode(6), steps: [.wait(4), .seek(3458), .played(3461)]),
      .init("player.scrub", .playback, "拖动进度条", playEpisode(), steps: [.wait(20), .scrub(-12), .wait(4)], prepare: noSubtitles),
      .init("player.trialReminder", .playback, "试看过半：提醒订阅这一季", playEpisode(), steps: [.played(2158.2)], prepare: triedEpisode),
      .init("player.trailer", .playback, "预告片", detail(693134), steps: [.press("预告片"), .wait(5)]),
      .init("player.info", .playback, "简介面板", playEpisode(), steps: [.wait(4), .player("简介")], prepare: noSubtitles),
      .init("player.chapters", .playback, "章节面板", playEpisode(), steps: [.wait(4), .player("章节")], prepare: noSubtitles),
      .init("player.mediaDetail", .playback, "媒体信息面板：详细", playEpisode(), steps: [.wait(4), .player("媒体信息"), .press("详细")], prepare: noSubtitles),
      .init("player.queue", .playback, "选集面板", playEpisode(), steps: [.wait(6), .player("选集")], prepare: noSubtitles),
      .init("player.media", .playback, "媒体信息面板", playEpisode(), steps: [.wait(4), .player("媒体信息")], prepare: noSubtitles),
      .init("player.slow", .playback, "起播很慢", play(693134), ["/Videos/*": .never]),
      .init("player.failure", .playback, "视频打不开", play(693134), ["/Videos/*": failed], steps: [.see("无法播放")]),
      .init("player.interrupted", .playback, "播放中断", play(693134), accounts: ["爸爸"], ["/Videos/*": .cutOff(0.47)], steps: [.see("播放中断")]),
      .init("player.versionFailure", .playback, "换版本没成功，切回原来的", play(693134), ["/Videos/*?693134-v1": failed],
        steps: [.wait(4), .player(), .menu("版本"), .press("1080p BluRay")]),
      .init("player.bindingInvalid", .playback, "Emby 账号绑定已失效", play(693134), ["/mediaserver/account-bindings": .ok([
        ["server": server, "server_type": "emby", "status": "invalid", "remote_username": "admin"],
      ])]),
    ]

    // MARK: - 状态

    private static let selectTransfers: [UIPreviewStep] = [.move(.down, times: 6), .select, .move(.down), .select]

    private static let statusScenes: [Self] = [
      .init("status", .status, "状态", .tab(.status)),
      .init("status.history", .status, "整理历史", .tab(.status), steps: [.move(.down, times: 6)]),
      .init("status.deleteDownload", .status, "删除下载确认", .tab(.status), steps: [.move(.down, times: 2), .press("删除")]),
      .init("status.historyDetail", .status, "一条整理记录的详情", .sheet(over: .tab(.status)) { _ in
        AnyView(TransferHistoryDetailSheet(item: decode(Server.transfers[2]), storageDict: ["local": "本地"]))
      }),
      .init("status.deleteHistory", .status, "删除整理记录确认", .tab(.status), steps: [.move(.down, times: 6), .press("删除")]),
      .init("status.batch", .status, "选中几条整理记录", .tab(.status), steps: selectTransfers),
      .init("status.batchDelete", .status, "批量删除整理记录确认", .tab(.status), steps: selectTransfers + [.press("删除")]),
      .init("status.loading", .status, "加载中", .tab(.status), ["/dashboard/*": .never, "/download/*": .never, "/history/*": .never]),
      .init("status.empty", .status, "没有任务和记录", .tab(.status), ["/download/": empty, "/history/transfer": .ok(["list": [], "total": 0])]),
      .init("status.failure", .status, "加载失败", .tab(.status), ["/dashboard/*": .offline, "/download/*": .offline, "/history/*": .offline]),
      .init("status.member", .status, "不是管理员的账号", .tab(.status), accounts: ["爸爸"]),
      .init("status.denied", .status, "没有下载管理权限", .tab(.status), accounts: ["爸爸"], ["/download/": .http(403, "用户权限不足")]),
    ]

    // MARK: - 设置

    private static let sampleLogs: (AccountDataScope) -> Void = { _ in
      try? FileManager.default.removeItem(at: PersistentLogStore.defaultDirectory())
      Logger.warning("[Emby] 客厅 Emby 连接超时，稍后重试")
      Logger.error("[Emby] 客厅 Emby 读取失败：服务器暂时不可用（502），剧集列表先显示上次的内容")
    }

    /// 从设置首页一层层按进去。
    private static func rows(_ names: String...) -> [UIPreviewStep] { names.map(UIPreviewStep.press) }

    private static let addDiscMapping: [UIPreviewStep] = rows("播放", "蓝光目录映射") + [
      .type("/media/movies", into: "媒体服务器目录"), .type("/media/movie", into: "MoviePilot 目录"), .press("添加"), .see("目录可读取"),
    ]

    private static let settingsScenes: [Self] = [
      .init("settings", .settings, "设置", .tab(.system)),
      .init("settings.limited", .settings, "设置：权限很少", .tab(.system), accounts: ["小朋友"], steps: [.press("继续使用")]),
      .init("settings.updated", .settings, "更新后第一次打开设置", .tab(.system)) { _ in
        UserDefaults.standard.removeObject(forKey: AppChangelog.presentedVersionKey)
      },
      .init("settings.accounts", .settings, "账号", .tab(.system), accounts: family, steps: rows("admin")),
      .init("settings.accountMenu", .settings, "账号：长按菜单", .tab(.system), accounts: family, steps: rows("admin") + [.menu("小朋友")]),
      .init("settings.logout", .settings, "退出登录确认", .tab(.system), accounts: family, steps: rows("admin", "退出登录")),
      .init("settings.removeAccount", .settings, "移除账号确认", .tab(.system), accounts: family, steps: rows("admin", "移除此账号")),
      Self("settings.accountSignedOut", .settings, "账号：重新登录", .tab(.system), accounts: family, steps: rows("admin", "妈妈")).signedOut("妈妈"),

      .init("settings.topShelf", .settings, "Apple TV 主屏", .tab(.system), steps: rows("Apple TV 主屏")),
      .init("settings.topShelfRecommendations", .settings, "Apple TV 主屏：选货架", .tab(.system), steps: rows("Apple TV 主屏", "推荐")),
      .init("settings.topShelfExplore", .settings, "Apple TV 主屏：探索条件", .tab(.system), steps: rows("Apple TV 主屏", "探索")),
      .init("settings.topShelfSources", .settings, "Apple TV 主屏：探索数据源", .tab(.system), steps: rows("Apple TV 主屏", "探索", "数据源")),

      .init("settings.playback", .settings, "播放", .tab(.system), steps: rows("播放")),
      .init("settings.playbackPreferences", .settings, "播放偏好", .tab(.system), steps: rows("播放偏好")),
      .init("settings.playbackLanguage", .settings, "播放偏好：选语言", .tab(.system), steps: rows("播放偏好") + [.menu("首选字幕语言")]),
      .init("settings.discMapping", .settings, "蓝光目录映射", .tab(.system), steps: rows("播放", "蓝光目录映射")),
      .init("settings.discMappingAdded", .settings, "蓝光目录映射：添加好了", .tab(.system), steps: addDiscMapping),
      .init("settings.discMappingDelete", .settings, "蓝光目录映射：删除确认", .tab(.system), steps: addDiscMapping + [.menu("/media/movies →"), .press("删除")]),
      .init("settings.clearPlaybackMemory", .settings, "清除播放记忆确认", .tab(.system), steps: rows("播放", "清除播放记忆")),

      .init("settings.library", .settings, "媒体库", .tab(.system), steps: rows("媒体库")),
      .init("settings.libraries", .settings, "媒体库与顺序", .tab(.system), steps: rows("媒体库", "媒体库与顺序")),
      .init("settings.librariesServers", .settings, "媒体库与顺序：多台服务器", .tab(.system), twoServers, steps: rows("媒体库", "媒体库与顺序")),
      .init("settings.recognition", .settings, "影视信息识别", .tab(.system), steps: rows("媒体库", "影视信息识别")),

      .init("settings.display", .settings, "页面与显示", .tab(.system), steps: rows("页面与显示")),
      .init("settings.recommendation", .settings, "推荐页货架与顺序", .tab(.system), steps: rows("页面与显示", "推荐页货架与顺序")),
      .init("settings.sorting", .settings, "推荐页货架与顺序：调整顺序", .tab(.system), steps: rows("页面与显示", "推荐页货架与顺序", "调整顺序")),
      .init("settings.sortingReset", .settings, "恢复默认顺序确认", .tab(.system), steps: rows("页面与显示", "推荐页货架与顺序", "调整顺序", "恢复默认顺序")) {
        _ = $0.save(Array(RecommendViewModel.allShelves.map(\.id).reversed()), for: .recommendOrder)
      },
      .init("settings.explore", .settings, "探索页数据源与顺序", .tab(.system), steps: rows("页面与显示", "探索页数据源与顺序")),
      .init("settings.detail", .settings, "详情页", .tab(.system), steps: rows("详情页")),

      .init("settings.search", .settings, "搜索与订阅", .tab(.system), steps: rows("搜索与订阅")),
      .init("settings.mediaSources", .settings, "默认搜索来源", .tab(.system), steps: rows("搜索与订阅", "默认搜索来源")),
      .init("settings.sites", .settings, "资源搜索站点", .tab(.system), steps: rows("搜索与订阅", "默认搜索站点")),
      .init("settings.sitesFailure", .settings, "资源搜索站点：加载失败", .tab(.system), ["/site/*": .offline, "/system/setting/public/IndexerSites": .offline],
        steps: rows("搜索与订阅", "默认搜索站点")),
      .init("settings.filter", .settings, "硬过滤", .tab(.system), steps: rows("搜索与订阅", "硬过滤")),
      .init("settings.trialRule", .settings, "试看订阅规则", .tab(.system), steps: rows("搜索与订阅", "试看订阅规则")),
      .init("settings.trialRuleDeleted", .settings, "试看订阅规则：规则组被删了", .tab(.system), trialRuleDeleted, steps: rows("搜索与订阅", "试看订阅规则")),

      .init("settings.about", .settings, "关于", .tab(.system), steps: rows("关于")),
      .init("settings.appInfo", .settings, "APP 信息", .tab(.system), steps: rows("关于", "APP 信息")),
      .init("settings.changelog", .settings, "版本更新历史", .tab(.system), steps: rows("关于", "版本更新历史")),
      .init("settings.changelogDetail", .settings, "版本更新历史：一个版本", .tab(.system), steps: rows("关于", "版本更新历史", AppChangelog.entries[0].version)),
      .init("settings.licenses", .settings, "第三方软件许可", .tab(.system), steps: rows("关于", "第三方软件许可")),
      .init("settings.licenseDetail", .settings, "第三方软件许可：全文", .tab(.system), steps: rows("关于", "第三方软件许可", "Kingfisher")),
      .init("settings.logs", .settings, "日志", .tab(.system), steps: rows("关于", "查看日志"), prepare: sampleLogs),
      .init("settings.logDetail", .settings, "日志：一条详情", .tab(.system), steps: rows("关于", "查看日志", "读取失败"), prepare: sampleLogs),
      .init("settings.logExport", .settings, "扫码导出日志", .tab(.system), steps: rows("关于", "查看日志", "扫码导出日志") + [.wait(3)], prepare: sampleLogs),
      .init("settings.advanced", .settings, "高级", .tab(.system), steps: rows("关于", "高级")),
      .init("settings.memory", .settings, "内存优化", .tab(.system), steps: rows("关于", "高级", "内存优化")),
    ]

    // MARK: - 面板

    private static func resource(_ index: Int) -> Context { decode(Server.torrents[index]) }

    private static let subscribeMovie = Opening.sheet(over: detail(545611)) { service in
      AnyView(SubscribeSheet(apiService: service, subscribe: decode([
        "name": "瞬息全宇宙", "year": "2022", "type": "电影", "tmdbid": 545611, "media_source": "themoviedb", "media_id": "545611",
        "poster": UIPreviewArtwork.url(.poster, "545611"),
      ]), isNewSubscription: true))
    }

    private static let addDownload = Opening.sheet(over: resourceSearch) { service in
      let context = resource(0)
      return AnyView(AddDownloadSheet(apiService: service, torrent: context.torrent_info!, media: context.media_info, meta: context.meta_info))
    }

    private static let unrecognizedDownload = Opening.sheet(over: resourceSearch) { service in
      AnyView(AddDownloadSheet(apiService: service, torrent: resource(5).torrent_info!))
    }

    private static let editSubscription = Opening.sheet(over: .tab(.subscriptions)) { service in
      AnyView(SubscribeSheet(apiService: service, subscribe: decode(subscription(6)), isNewSubscription: false))
    }

    private static let manualSearch = Opening.sheet(over: .tab(.status)) { AnyView(ManualMediaSearchSheet(apiService: $0, source: .themoviedb, onSelect: { _, _ in })) }

    private static let reorganize = Opening.sheet(over: .tab(.status)) { service in
      AnyView(ReorganizeSheet(
        apiService: service, records: [decode(Server.transfers[2])], sourceSession: service.sessionSnapshot(),
        validateBeforeSubmit: { nil }, onDone: {}))
    }

    private static let sheetScenes: [Self] = [
      .init("sheet.download", .sheets, "添加下载", addDownload),
      .init("sheet.downloadPicker", .sheets, "添加下载：选下载器", addDownload, steps: [.menu("下载器")]),
      .init("sheet.downloadFailure", .sheets, "添加下载：没添加成功", addDownload, ["POST /download/*": .rejected("下载器连接失败")], steps: [.press("下载")]),
      .init("sheet.downloadUnrecognized", .sheets, "添加下载：没识别出影片", unrecognizedDownload),
      .init("sheet.downloadConfirm", .sheets, "添加下载：没识别出影片，问要不要继续", unrecognizedDownload,
        ["POST /download/*": .json(["success": false, "message": "无法识别媒体信息", "data": ["requires_confirmation": true]])], steps: [.press("下载")]),
      .init("sheet.subscribe", .sheets, "新增订阅", subscribeMovie),
      .init("sheet.subscribeSettings", .sheets, "新增订阅：全部设置", subscribeMovie, steps: [.press("订阅设置")]),
      .init("sheet.subscribeSaveFailure", .sheets, "新增订阅：没保存成功", subscribeMovie, ["PUT /subscribe/": .rejected("目标媒体身份已有订阅，当前修改已取消")], steps: [.press("订阅")]),
      .init("sheet.subscribeEdit", .sheets, "编辑订阅", editSubscription),
      .init("sheet.subscribeSeasonChange", .sheets, "编辑订阅：换季要确认", editSubscription, steps: [.menu("指定季"), .press("第 1 季"), .press("保存")]),
      .init("sheet.fork", .sheets, "复用别人的订阅", .sheet(over: .tab(.explore)) { service in
        AnyView(ForkSubscribeSheet(share: decode(Server.shareForSheet()), onFork: { _ in }, subscriptionHandler: SubscriptionHandler(apiService: service)))
      }),
      .init("sheet.reorganize", .sheets, "重新整理", reorganize),
      .init("sheet.reorganizePreview", .sheets, "重新整理：预览结果", reorganize, steps: [.press("预览")]),
      .init("sheet.subtitle", .sheets, "下载字幕", .sheet(over: subtitleSearch) { service in
        AnyView(SubtitleDownloadSheet(viewModel: SubtitleDownloadViewModel(
          subtitle: decode(Server.subtitleItems[1]), request: subtitleRequest, apiService: service)))
      }),
      .init("sheet.manualSearch", .sheets, "查询媒体 ID", manualSearch),
      .init("sheet.manualSearchResults", .sheets, "查询媒体 ID：结果", manualSearch, steps: [.type("沙丘", into: "片名"), .press("搜索")]),
    ]
  }
#endif
