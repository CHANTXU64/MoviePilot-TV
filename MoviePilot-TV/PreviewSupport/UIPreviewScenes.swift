#if DEBUG
  import SwiftUI

  /// 场景清单。一个画面只留一个场景；只有错误码或原因不同、画面相同的不重复加。
  extension UIPreviewScene {
    static let all = accountScenes + homeScenes + subscriptionScenes + browseScenes + searchScenes + detailScenes
      + episodeScenes + playbackScenes + statusScenes + settingsScenes + sheetScenes

    private typealias Server = UIPreviewMoviePilot

    private static let failed = UIPreviewReply.http(500, "Internal Server Error")
    private static let empty = UIPreviewReply.json([])

    private static func version(_ version: String) -> UIPreviewReply { .ok(Server.globalSettings(version: version)) }

    // MARK: - 打开与账号

    private static let signIn: [UIPreviewStep] = [.type("admin", into: "用户名"), .type("preview", into: "密码"), .press("登录")]
    private static let family = ["妈妈", "小朋友", "admin"]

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
      .init("account.add", .account, "添加账号", .accountForm(.add(defaultServerURL: UIPreviewBackend.serverURL))),
      .init("account.slowStartup", .account, "打开时核对账号很慢", .launch, ["/user/current": .never]),
      .init("account.expired", .account, "登录已失效", .launch,
        ["/user/current": .http(401, "token 已失效"), "POST /login/access-token": .http(401, "用户名或密码错误")]),
      .init("account.limited", .account, "权限很少的账号", .launch, accounts: ["小朋友"]),
      .init("account.oldBackend", .account, "MoviePilot 版本过低", .launch, ["/system/global*": version("v2.1.0")]),
    ]

    // MARK: - 媒体库

    private static let twoServers: KeyValuePairs<String, UIPreviewReply> = ["/mediaserver/clients": .json(Server.twoServers), "/system/setting/MediaServers": .ok(["value": Server.twoServers])]
    /// 从标签栏往下三次，停在「我的媒体库」的第一个库上。
    private static let toLibraries = UIPreviewStep.move(.down, times: 3)

    private static let homeScenes: [Self] = [
      .init("home", .home, "媒体库", .tab(.home)),
      .init("home.libraries", .home, "我的媒体库和每个库的最新内容", .tab(.home), steps: [toLibraries]),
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
      .init("home.library", .home, "浏览一个库", .tab(.home), steps: [toLibraries, .press("电影")]),
      .init("home.libraryMenu", .home, "浏览一个库：风格筛选", .tab(.home), steps: [toLibraries, .press("电影"), .menu("风格")]),
      .init("home.libraryEmpty", .home, "浏览一个库：没有内容", .tab(.home), ["/mediaserver/browse": .json(["items": [], "has_more": false])],
        steps: [toLibraries, .press("动画")]),
      .init("home.libraryFailure", .home, "浏览一个库：加载失败", .tab(.home), ["/mediaserver/browse": failed], steps: [toLibraries, .press("动画")]),
      .init("home.collection", .home, "库里的一个合集", .tab(.home), steps: [toLibraries, .press("电影"), .press("沙丘（系列）")]),
    ]

    // MARK: - 订阅

    private static func subscription(_ id: Int) -> Any { Server.subscriptionList.first { $0["id"] as? Int == id }! }

    /// 去掉今天播出的《葬送的芙莉莲》和《羊毛战记》。
    private static let notAiringToday = Server.subscriptionList.filter { ![1, 6].contains($0["id"] as! Int) }

    private static let subscriptionScenes: [Self] = [
      .init("subscriptions", .subscriptions, "订阅", .tab(.subscriptions)),
      .init("subscriptions.second", .subscriptions, "订阅：往下一屏", .tab(.subscriptions), steps: [.move(.down, times: 4)]),
      .init("subscriptions.type", .subscriptions, "按类型筛选", .tab(.subscriptions), steps: [.menu("类型")]),
      .init("subscriptions.group", .subscriptions, "只看没有合适资源的", .tab(.subscriptions), steps: [.press("没有合适资源")]),
      .init("subscriptions.menu", .subscriptions, "长按菜单", .tab(.subscriptions), steps: [.move(.down, times: 3), .menu("羊毛战记")]),
      .init("subscriptions.cancel", .subscriptions, "取消订阅确认", .tab(.subscriptions),
        steps: [.move(.down, times: 3), .menu("羊毛战记"), .press("取消订阅")]),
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
      .init("subscriptions.historyMenu", .subscriptions, "历史：长按菜单", .tab(.subscriptions), steps: [.segment("历史"), .move(.down, times: 3), .menu("三体")]),
      .init("subscriptions.historyDelete", .subscriptions, "历史：删除记录确认", .tab(.subscriptions),
        steps: [.segment("历史"), .move(.down, times: 3), .menu("三体"), .press("删除记录")]),
      .init("subscriptions.historyEmpty", .subscriptions, "历史：没有记录", .tab(.subscriptions), ["/subscribe/history*": empty], steps: [.segment("历史")]),
      .init("subscriptions.historyFailure", .subscriptions, "历史：加载失败", .tab(.subscriptions), ["/subscribe/history*": failed], steps: [.segment("历史")]),

      .init("subscriptions.statusMissing", .subscriptions, "状态：播出了还没下到", .tab(.subscriptions), steps: [.press("羊毛战记")]),
      .init("subscriptions.statusFailed", .subscriptions, "状态：搜索失败", .tab(.subscriptions), steps: [.press("奇爱博士：我如何学会停止恐惧并爱上炸弹")]),
      .init("subscriptions.statusSearching", .subscriptions, "状态：搜索中", .tab(.subscriptions), steps: [.press("双城之战")]),
      .init("subscriptions.statusDownloading", .subscriptions, "状态：下载中", .tab(.subscriptions), steps: [.press("人生切割术")]),
      .init("subscriptions.statusToday", .subscriptions, "状态：今天更新", .tab(.subscriptions), steps: [.move(.down, times: 4), .press("葬送的芙莉莲")]),
      .init("subscriptions.statusPaused", .subscriptions, "状态：已暂停", .tab(.subscriptions), steps: [.press("熊家餐馆")]),
      .init("subscriptions.statusPending", .subscriptions, "状态：待定的电影", .tab(.subscriptions), steps: [.press("盗梦空间")]),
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
      .init("recommend.menu", .browse, "推荐：长按菜单", .tab(.recommend), steps: [.move(.down, times: 3), .menu("盗梦空间")]),
      .init("recommend.loading", .browse, "推荐：加载中", .tab(.recommend), ["/recommend/*": .never, "/anilist/*": .never]),
      .init("recommend.failure", .browse, "推荐：加载失败", .tab(.recommend), ["/recommend/*": .offline, "/anilist/*": .offline]),
      .init("recommend.none", .browse, "推荐：没有启用的货架", .tab(.recommend), ["/recommend/source": empty], prepare: hideAll(.recommendVisibility, RecommendViewModel.allShelves.map(\.id))),
      .init("explore", .browse, "探索", .tab(.explore)),
      .init("explore.menu", .browse, "探索：筛选菜单", .tab(.explore), steps: [.menu("风格")]),
      .init("explore.douban", .browse, "探索：豆瓣", .tab(.explore), steps: [.segment("豆瓣")]),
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

    private static let fromDouban = Opening.page { $0.push(decode(Server.doubanMedia(UIPreviewLibrary.title(693134)!)) as MediaInfo) }
    private static let notOnTMDB: KeyValuePairs<String, UIPreviewReply> = [
      "/media/recognize*": .json([String: Any]()), "/media/mapping*": .ok(NSNull()), "/media/search": empty,
    ]

    private static let detailScenes: [Self] = [
      .init("detail.movie", .detail, "电影：已入库", detail(693134)),
      .init("detail.movieRows", .detail, "电影：演员、短评", detail(693134), steps: [.move(.down)]),
      .init("detail.movieShelves", .detail, "电影：推荐和类似", detail(693134), steps: [.move(.down, times: 4)]),
      .init("detail.reviews", .detail, "电影：影评", detail(693134), steps: [.move(.down), .press("影评")]),
      .init("detail.comment", .detail, "读一条短评", detail(693134), steps: [.move(.down, times: 2), .press("节奏比想象中慢")]),
      .init("detail.review", .detail, "读一篇影评", detail(693134), steps: [.move(.down), .press("影评"), .press("预言是最残酷的牢笼")]),
      .init("detail.commentsFailure", .detail, "短评加载失败", detail(693134), ["/douban/interests*": .offline], steps: [.move(.down)]),
      .init("detail.searchMenu", .detail, "搜索菜单", detail(693134), steps: [.menu("搜索")]),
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
      .init("detail.doubanOnly", .detail, "从豆瓣打开：没有 TMDB 信息", fromDouban, notOnTMDB),
      .init("detail.doubanNotFound", .detail, "没识别出 TMDB 信息", fromDouban, notOnTMDB, steps: [.press("TMDB")]),
      .init("detail.loading", .detail, "加载中", detail(693134), ["/media/*": .never]),
      .init("detail.failure", .detail, "加载失败", detail(693134), ["/media/*": .offline]),
      .init("detail.limited", .detail, "没有搜索和订阅权限", detail(693134), accounts: ["访客"], steps: [.press("继续使用")]),
      .init("detail.collection", .detail, "系列", .page {
        $0.push(decode(["tmdb_id": 726871, "collection_id": 726871, "source": "themoviedb", "type": "合集", "title": "沙丘（系列）",
          "poster_path": UIPreviewArtwork.url(.poster, "693134"), "backdrop_path": UIPreviewArtwork.url(.backdrop, "693134")]) as MediaInfo)
      }),
      .init("detail.person", .detail, "人物", person),
      .init("detail.personBiography", .detail, "人物：完整简介", person, steps: [.press("从小在剧场里长大")]),
    ]

    private static let person = Opening.page {
      $0.push(decode(["id": "1190668", "source": "themoviedb", "name": "提莫西·查拉梅", "profile_path": "/person-1190668.jpg"]) as Person)
    }

    // MARK: - 单集与试看

    /// 《幕府将军》只入库了前七集，也没有订阅：第八集起可以试看。
    private static let shogun = detail(126308)
    private static let openEpisode: [UIPreviewStep] = [.move(.down), .press("合适的人选")]
    private static let startTrial: [UIPreviewStep] = openEpisode + [.press("试看"), .wait(6)]
    /// 从详情页回到标签栏，左移一格到「订阅」，再往下到最后一行。
    private static let toTrialSubscription: [UIPreviewStep] = startTrial + [.move(.up, times: 3), .move(.left), .wait(1), .move(.down, times: 3)]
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
      .init("episodes.menu", .episodes, "一集的长按菜单", shogun, steps: [.move(.down), .menu("合适的人选")]),
      .init("episodes.panel", .episodes, "一集：可以试看", shogun, steps: openEpisode),
      .init("episodes.panelPlayable", .episodes, "一集：可以播放", shogun, steps: [.move(.down), .menu("蔑视的爵士乐"), .press("详情")]),
      .init("episodes.panelSubscribed", .episodes, "一集：这一季已有订阅，不能试看", detail(95396), steps: [.move(.down), .press("第 9 集")]),
      .init("episodes.panelUpcoming", .episodes, "一集：还没播出", detail(209867), ["/subscribe/": empty, "/subscribe/media/*": .json([String: Any]())], steps: [.move(.down), .press("合适的人选")]),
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

    private static let playEpisode = Opening.play {
      $0.play(.serverEpisode(serverName: server, itemID: UIPreviewLibrary.title(95396)!.episodeItemID(2, 7)))
    }

    private static let playbackScenes: [Self] = [
      .init("player.movie", .playback, "播放电影", play(693134)),
      .init("player.episode", .playback, "播放一集", playEpisode),
      .init("player.controls", .playback, "播放控制条", playEpisode, steps: [.wait(4), .player()]),
      .init("player.subtitles", .playback, "字幕菜单", playEpisode, steps: [.wait(4), .player(), .menu("字幕")]),
      .init("player.audio", .playback, "音频菜单", playEpisode, steps: [.wait(4), .player(), .menu("音频")]),
      .init("player.versions", .playback, "版本菜单", playEpisode, steps: [.wait(4), .player(), .menu("版本")]),
      .init("player.subtitleStyle", .playback, "字幕菜单：文本样式", playEpisode, steps: [.wait(4), .player(), .menu("字幕"), .press("文本样式")]),
      .init("player.more", .playback, "更多菜单", playEpisode, steps: [.wait(4), .player(), .menu("菜单")]),
      .init("player.info", .playback, "简介面板", playEpisode, steps: [.wait(4), .player("简介")]),
      .init("player.chapters", .playback, "章节面板", playEpisode, steps: [.wait(4), .player("章节")]),
      .init("player.mediaDetail", .playback, "媒体信息面板：详细", playEpisode, steps: [.wait(4), .player("媒体信息"), .press("详细")]),
      .init("player.queue", .playback, "选集面板", playEpisode, steps: [.wait(6), .player("选集")]),
      .init("player.media", .playback, "媒体信息面板", playEpisode, steps: [.wait(4), .player("媒体信息")]),
      .init("player.slow", .playback, "起播很慢", play(693134), ["/Videos/*": .never]),
      .init("player.failure", .playback, "视频打不开", play(693134), ["/Videos/*": failed]),
      .init("player.interrupted", .playback, "播放中断（约半分钟后）", play(693134), accounts: ["爸爸"], ["/Videos/*": .cutOff(0.55)]),
      .init("player.versionFailure", .playback, "换版本没成功，切回原来的", play(693134), ["/Videos/*?693134-v1": failed],
        steps: [.wait(4), .player(), .menu("版本"), .press("1080p BluRay")]),
      .init("player.bindingInvalid", .playback, "Emby 账号绑定已失效", play(693134), ["/mediaserver/account-bindings": .ok([
        ["server": server, "server_type": "emby", "status": "invalid", "remote_username": "admin"],
      ])]),
    ]

    // MARK: - 状态

    private static let statusScenes: [Self] = [
      .init("status", .status, "状态", .tab(.status)),
      .init("status.history", .status, "整理历史", .tab(.status), steps: [.move(.down, times: 6)]),
      .init("status.deleteDownload", .status, "删除下载确认", .tab(.status), steps: [.move(.down, times: 2), .press("删除")]),
      .init("status.historyDetail", .status, "一条整理记录的详情", .sheet { _ in
        AnyView(TransferHistoryDetailSheet(item: decode(Server.transfers[2]), storageDict: ["local": "本地"]))
      }),
      .init("status.deleteHistory", .status, "删除整理记录确认", .tab(.status), steps: [.move(.down, times: 6), .press("删除")]),
      .init("status.loading", .status, "加载中", .tab(.status), ["/dashboard/*": .never, "/download/*": .never, "/history/*": .never]),
      .init("status.empty", .status, "没有任务和记录", .tab(.status), ["/download/": empty, "/history/transfer": .ok(["list": [], "total": 0])]),
      .init("status.failure", .status, "加载失败", .tab(.status), ["/dashboard/*": .offline, "/download/*": .offline, "/history/*": .offline]),
      .init("status.member", .status, "不是管理员的账号", .tab(.status), accounts: ["爸爸"]),
      .init("status.denied", .status, "没有下载管理权限", .tab(.status), accounts: ["爸爸"], ["/download/*": .http(403, "用户权限不足")]),
    ]

    // MARK: - 设置

    private static let sampleLogs: (AccountDataScope) -> Void = { _ in
      Logger.warning("[Emby] 客厅 Emby 连接超时，稍后重试")
      Logger.error("[Emby] 客厅 Emby 读取失败：服务器暂时不可用（502），剧集列表先显示上次的内容")
    }

    private static let settingsScenes: [Self] = [
      .init("settings", .settings, "设置", .tab(.system)),
      .init("settings.second", .settings, "设置：往下一屏", .tab(.system), steps: [.move(.down, times: 9)]),
      .init("settings.bottom", .settings, "设置：最下面", .tab(.system), steps: [.move(.down, times: 26)]),
      .init("settings.limited", .settings, "设置：权限很少", .tab(.system), accounts: ["小朋友"], steps: [.press("继续使用")]),
      .init("settings.updated", .settings, "更新后第一次打开设置", .tab(.system)) { _ in
        UserDefaults.standard.removeObject(forKey: AppChangelog.presentedVersionKey)
      },
      .init("settings.accounts", .settings, "账号", .settings(.accounts), accounts: family),
      .init("settings.accountMenu", .settings, "账号：长按菜单", .settings(.accounts), accounts: family, steps: [.menu("小朋友")]),
      .init("settings.logout", .settings, "退出登录确认", .settings(.accounts), accounts: family, steps: [.press("退出登录")]),
      .init("settings.removeAccount", .settings, "移除账号确认", .settings(.accounts), accounts: family, steps: [.press("移除此账号")]),
      Self("settings.accountSignedOut", .settings, "账号：重新登录", .settings(.accounts), accounts: family, steps: [.press("妈妈")]).signedOut("妈妈"),
      .init("settings.playback", .settings, "播放", .settings(.playback)),
      .init("settings.playbackLanguage", .settings, "播放：选语言", .settings(.playback), steps: [.menu("首选字幕语言")]),
      .init("settings.clearTracks", .settings, "播放：清除选轨记忆确认", .settings(.playback), steps: [.press("清除选轨记忆")]),
      .init("settings.libraries", .settings, "媒体库", .settings(.mediaLibraries)),
      .init("settings.librariesServers", .settings, "媒体库：多台服务器", .settings(.mediaLibraries), twoServers),
      .init("settings.recommendation", .settings, "推荐内容", .settings(.recommendation)),
      .init("settings.sorting", .settings, "推荐内容：调整顺序", .settings(.recommendation), steps: [.press("调整顺序")]),
      .init("settings.sortingReset", .settings, "推荐内容：恢复默认顺序确认", .settings(.recommendation), steps: [.press("调整顺序"), .press("恢复默认顺序")]) {
        _ = $0.save(Array(RecommendViewModel.allShelves.map(\.id).reversed()), for: .recommendOrder)
      },
      .init("settings.explore", .settings, "探索内容", .settings(.exploreContent)),
      .init("settings.topShelf", .settings, "主屏推荐", .settings(.topShelfSelection)),
      .init("settings.topShelfRecommendations", .settings, "主屏推荐：选货架", .settings(.topShelfRecommendations)),
      .init("settings.topShelfExplore", .settings, "主屏推荐：探索条件", .settings(.topShelfExplore)),
      .init("settings.topShelfSources", .settings, "主屏推荐：探索数据源", .settings(.topShelfExploreSources)),
      .init("settings.mediaSources", .settings, "搜索数据源", .settings(.mediaSourceSelection)),
      .init("settings.sites", .settings, "搜索站点", .settings(.siteSelection)),
      .init("settings.sitesFailure", .settings, "搜索站点：加载失败", .settings(.siteSelection), ["/site/*": .offline, "/system/setting/public/IndexerSites": .offline]),
      .init("settings.filter", .settings, "过滤规则", .settings(.hardFilter)),
      .init("settings.memory", .settings, "内存优化", .settings(.memoryOptimization)),
      .init("settings.changelog", .settings, "更新日志", .settings(.changelog)),
      .init("settings.changelogDetail", .settings, "更新日志：一个版本", .settings(.changelog), steps: [.press("v0.100.1")]),
      .init("settings.appInfo", .settings, "APP 信息", .tab(.system), steps: [.press("APP 信息")]),
      .init("settings.licenses", .settings, "许可", .settings(.licenses)),
      .init("settings.licenseDetail", .settings, "许可：全文", .settings(.licenses), steps: [.press("Kingfisher")]),
      .init("settings.logs", .settings, "日志", .settings(.logs), prepare: sampleLogs),
      .init("settings.logDetail", .settings, "日志：一条详情", .settings(.logs), steps: [.press("读取失败")], prepare: sampleLogs),
      .init("settings.trialRule", .settings, "试看订阅规则", .tab(.system), steps: [.press("试看订阅规则")]),
      .init("settings.trialRuleDeleted", .settings, "试看订阅规则：规则组被删了", .tab(.system), trialRuleDeleted, steps: [.press("试看订阅规则")]),
    ]

    // MARK: - 面板

    private static func resource(_ index: Int) -> Context { decode(Server.torrents[index]) }

    private static let subscribeMovie = Opening.sheet { service in
      AnyView(SubscribeSheet(apiService: service, subscribe: decode([
        "name": "沙丘2", "year": "2024", "type": "电影", "tmdbid": 693134, "media_source": "themoviedb", "media_id": "693134",
        "poster": UIPreviewArtwork.url(.poster, "693134"),
      ]), isNewSubscription: true))
    }

    private static let addDownload = Opening.sheet { service in
      let context = resource(0)
      return AnyView(AddDownloadSheet(apiService: service, torrent: context.torrent_info!, media: context.media_info, meta: context.meta_info))
    }

    private static let unrecognizedDownload = Opening.sheet { service in
      AnyView(AddDownloadSheet(apiService: service, torrent: resource(5).torrent_info!))
    }

    private static let editSubscription = Opening.sheet { service in
      AnyView(SubscribeSheet(apiService: service, subscribe: decode(subscription(6)), isNewSubscription: false))
    }

    private static let manualSearch = Opening.sheet { AnyView(ManualMediaSearchSheet(apiService: $0, source: .themoviedb, onSelect: { _, _ in })) }

    private static let reorganize = Opening.sheet { service in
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
      .init("sheet.subscribeFailure", .sheets, "新增订阅：准备失败", subscribeMovie, ["POST /subscribe/": .rejected("该媒体已存在订阅")]),
      .init("sheet.subscribeSaveFailure", .sheets, "新增订阅：没保存成功", subscribeMovie, ["PUT /subscribe/": .rejected("保存路径不存在")], steps: [.press("订阅")]),
      .init("sheet.subscribeEdit", .sheets, "编辑订阅", editSubscription),
      .init("sheet.subscribeSeasonChange", .sheets, "编辑订阅：换季要确认", editSubscription, steps: [.menu("指定季"), .press("第 1 季"), .press("保存")]),
      .init("sheet.fork", .sheets, "复用别人的订阅", .sheet { service in
        AnyView(ForkSubscribeSheet(share: decode(Server.shareForSheet()), onFork: { _ in }, subscriptionHandler: SubscriptionHandler(apiService: service)))
      }),
      .init("sheet.reorganize", .sheets, "重新整理", reorganize),
      .init("sheet.reorganizePreview", .sheets, "重新整理：预览结果", reorganize, steps: [.press("预览")]),
      .init("sheet.subtitle", .sheets, "下载字幕", .sheet { service in
        AnyView(SubtitleDownloadSheet(viewModel: SubtitleDownloadViewModel(
          subtitle: decode(Server.subtitleItems[1]), request: subtitleRequest, apiService: service)))
      }),
      .init("sheet.manualSearch", .sheets, "查询媒体 ID", manualSearch),
      .init("sheet.manualSearchResults", .sheets, "查询媒体 ID：结果", manualSearch, steps: [.type("沙丘", into: "片名"), .press("搜索")]),
    ]
  }
#endif
