#if DEBUG
  import UIKit

  /// README 和功能文档的配图，按文档的顺序排。画面都是场景清单里已有的，这里只挑出来、起文件名和写图注，画面变了不用改两处。
  /// 不收会带出这台电脑的画面，例如扫码导出日志时屏幕上是真实的局域网地址。
  /// `python3 scripts/ui-preview-shots.py --docs` 截成 `<文件名>.jpg`，图注写进同一处的 `README.md`，都放在仓库外的 `../MoviePilot-TV-文档配图`。
  extension UIPreviewScene {
    /// 详情页打开时焦点停在哪个按钮，要看谁先加载好；先右移一格，左移就一定动得了。
    private static let toFirstButton: [UIPreviewStep] = [.move(.right), .move(.left, times: 4)]

    static let docs: [Self] = [
      chapter("登录和账号", [
        .init("login", "第一次打开时登录 MoviePilot", "account.login"),
        .init("serverUnbound", "登录后提醒绑定媒体服务器账号", "account.serverUnbound"),
        .init("accountPicker", "打开时选择谁在看", "account.picker"),
        .init("accounts", "设置里的账号管理", "settings.accounts"),
        .init("accountAdd", "再添加一个账号", "account.add"),
        .init("accountLimited", "权限少的账号只看到能用的页面", "account.limited"),
        .init("appUpdate", "MoviePilot 升级后提醒更新 App", "account.updateAvailable"),
      ]),
      chapter("Apple TV 主屏", [
        .init("topShelf", "主屏上方的推荐", "home", then: [.wait(10)]),
        .init("settingsTopShelf", "选择主屏显示哪个货架", "settings.topShelf"),
        .init("settingsTopShelfExplore", "主屏也可以显示探索条件的结果", "settings.topShelfExplore"),
      ]),
      chapter("媒体库", [
        .init("home", "首页的继续观看和最近添加", "home", then: [.move(.down)]),
        .init("continueMenu", "长按卡片打开菜单", "home.continueMenu"),
        .init("libraries", "我的媒体库", "home.libraries"),
        .init("libraryRows", "每个库最近添加的内容", "home.libraryRows"),
        .init("library", "浏览一个库", "home.library"),
        .init("libraryNames", "按名称排序，再按首字母跳", "home.libraryNames", then: [.move(.down), .move(.right, times: 4)]),
        .init("favorites", "我的收藏", "home.favorites"),
        .init("serversLibraries", "几台媒体服务器一起显示", "home.serversLibraries"),
        .init("localServer", "MoviePilot 自带的本地媒体库", "home.localServer"),
        .init("homeVideos", "家庭录像这类独立视频", "home.videos"),
        .init("libraryMovie", "媒体库里的一部电影", "home.movieDetail"),
        .init("libraryShow", "媒体库里的一部剧", "home.showDetail"),
        .init("settingsLibrary", "媒体库设置", "settings.library"),
        .init("settingsLibraries", "选择显示哪些库和顺序", "settings.libraries"),
        .init("settingsRecognition", "影视信息识别", "settings.recognition"),
      ]),
      chapter("影片详情", [
        .init("movie", "电影详情", "detail.movie", then: toFirstButton),
        .init("movieRows", "演员和短评", "detail.movieRows"),
        .init("show", "剧集详情", "detail.show", then: toFirstButton),
        .init("showRows", "集列表和分季", "detail.showRows", then: [.move(.down)]),
        .init("episodes", "一季的全部剧集", "episodes"),
        .init("links", "打开豆瓣、媒体库等其他详情页", "detail.links"),
        .init("review", "读一篇影评", "detail.review"),
        .init("person", "演职员", "detail.person", then: [.move(.down)]),
        .init("collection", "系列电影", "detail.collection", then: [.move(.down)]),
        .init("settingsDetail", "详情页设置", "settings.detail"),
      ]),
      chapter("播放", [
        .init("playbackOptions", "播放前选版本、音频和字幕", "detail.playbackOptions"),
        .init("episodePanel", "一集的详情和播放选项", "episodes.panelPlayable"),
        .init("player", "播放控制条", "player.controls"),
        .init("playerSubtitles", "切换字幕", "player.subtitles", then: [.press("轨道")]),
        .init("subtitleStyle", "字幕样式", "player.subtitleStyle"),
        .init("playerAudio", "切换音频", "player.audio"),
        .init("playerVersions", "切换版本", "player.versions"),
        .init("playerMenu", "更多播放设置", "player.more"),
        .init("playerScale", "调整画面比例", "player.scale"),
        .init("playerSpeed", "播放速度", "player.speed"),
        .init("subtitleDelay", "调整字幕延迟", "player.subtitleDelay"),
        .init("scrub", "拖动进度条时预览画面", "player.scrub"),
        .init("skipIntro", "连按两下播放键跳过片头", "player.skipIntro"),
        .init("playNext", "片尾连按两下播放下一集", "player.playNext"),
        .init("seriesSkip", "这部剧单独设置片头片尾", "player.seriesSkip"),
        .init("playerInfo", "简介", "player.info"),
        .init("playerChapters", "章节", "player.chapters"),
        .init("playerEpisodes", "选集", "player.queue"),
        .init("playerMediaInfo", "媒体信息", "player.media"),
        .init("trailer", "详情页的「预告片」", "detail.movie", then: toFirstButton + [.move(.right, times: 5)]),
        .init("playerFailure", "视频打不开时说明原因", "player.failure"),
        .init("playerInterrupted", "播放中断时可以重试", "player.interrupted"),
        .init("settingsPlaybackPreferences", "播放偏好", "settings.playbackPreferences"),
      ]),
      chapter("蓝光文件夹", [
        .init("discSearch", "没入库的电影也能找到蓝光原盘", "detail.disc"),
        .init("discFiles", "找到的蓝光原盘加进「文件」", "detail.discFiles", then: [.menu("文件")]),
        .init("discPicker", "找到几张时选一张", "detail.discPicker"),
        .init("discFolder", "没找到时手动指定目录", "detail.discFolder"),
        .init("discEpisode", "一集的面板里也能查找", "episodes.panelDisc"),
        .init("discMapping", "蓝光目录映射", "settings.discMappingAdded"),
      ]),
      chapter("试看单集", [
        .init("trialPanel", "没入库的一集可以试看", "episodes.panel"),
        .init("trialDownloading", "试看的下载进度", "episodes.trialDownloading", then: [.move(.right)]),
        .init("trialSubscription", "试看中的订阅", "episodes.trialSubscription"),
        .init("trialCancel", "取消试看", "episodes.trialCancel"),
        .init("trialReminder", "看过半时提醒订阅这一季", "player.trialReminder"),
        .init("settingsTrialRule", "试看订阅规则", "settings.trialRule"),
      ]),
      chapter("订阅", [
        .init("subscriptions", "全部订阅", "subscriptions", then: [.move(.down, times: 3)]),
        .init("subscriptionStatus", "一个订阅现在怎么样", "subscriptions.statusMissing"),
        .init("subscriptionMenu", "长按订阅打开菜单", "subscriptions.menu"),
        .init("calendar", "更新日历", "subscriptions.calendarShelf"),
        .init("subscriptionHistory", "订阅历史", "subscriptions.history", then: [.move(.down, times: 3)]),
        .init("subscribeSeasons", "分季订阅", "subscriptions.season", then: [.move(.down)]),
        .init("subscribe", "新增订阅", "sheet.subscribe"),
        .init("subscribeSettings", "订阅设置", "sheet.subscribeSettings"),
        .init("subscribeEdit", "编辑订阅", "sheet.subscribeEdit"),
        .init("unsubscribe", "取消订阅", "detail.unsubscribe"),
        .init("fork", "复用别人的订阅", "sheet.fork"),
      ]),
      chapter("发现影片", [
        .init("recommend", "推荐", "recommend", then: [.move(.down, times: 3)]),
        .init("explore", "探索", "explore", then: [.move(.down, times: 3)]),
        .init("exploreFilter", "按风格筛选", "explore.menu"),
        .init("exploreShares", "别人分享的订阅", "explore.shares", then: [.move(.down, times: 3)]),
        .init("settingsShelves", "调整推荐页的货架和顺序", "settings.sorting"),
      ]),
      chapter("搜索和下载", [
        .init("search", "搜索影片", "search.results"),
        .init("searchRecent", "最近搜索", "search.recent"),
        .init("searchResources", "直接搜资源", "search.resources"),
        .init("searchMenu", "从详情页搜索资源和字幕", "detail.searchTitles"),
        .init("resources", "资源搜索结果", "resource"),
        .init("resourceFilter", "筛选资源", "resource.filter"),
        .init("download", "添加下载", "sheet.download"),
        .init("subtitles", "字幕搜索结果", "subtitle"),
        .init("subtitleDownload", "下载字幕", "sheet.subtitle"),
        .init("settingsSites", "默认搜索站点", "settings.sites"),
      ]),
      chapter("状态和整理", [
        .init("status", "存储空间和下载任务", "status", then: [.move(.down)]),
        .init("transferHistory", "整理历史", "status.history"),
        .init("transferDetail", "一条整理记录的详情", "status.historyDetail"),
        .init("transferBatch", "一次处理几条整理记录", "status.batch"),
        .init("reorganize", "重新整理", "sheet.reorganize"),
        .init("reorganizePreview", "先预览整理结果", "sheet.reorganizePreview"),
      ]),
      chapter("设置", [
        .init("settings", "设置首页", "settings", then: [.move(.down)]),
        .init("settingsSearch", "搜索与订阅", "settings.search"),
        .init("settingsLogs", "日志", "settings.logs"),
      ]),
    ].flatMap { $0 }

    /// 一张配图：文件名、图注、用哪个场景，以及走到那个场景以后再多点的几步。
    private struct Figure {
      let name: String
      let caption: String
      let source: String
      let steps: [UIPreviewStep]

      init(_ name: String, _ caption: String, _ source: String, then steps: [UIPreviewStep] = []) {
        (self.name, self.caption, self.source, self.steps) = (name, caption, source, steps)
      }
    }

    private static func chapter(_ name: String, _ figures: [Figure]) -> [Self] {
      figures.map { figure in
        guard let scene = all.first(where: { $0.id == figure.source }) else { fatalError("文档配图用了不存在的场景：\(figure.source)") }
        return scene.figure(figure.name, figure.caption, chapter: name, then: figure.steps)
      }
    }
  }
#endif
