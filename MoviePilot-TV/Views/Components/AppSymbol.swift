/// 整个 App 使用的 SF Symbols 图标，全部从这里取。
///
/// 规则：同一个意思在所有地方（卡片、菜单、详情页、Sheet、状态页）只用一个图标；同一个意思出现在不同位置时，
/// 写成指向另一个常量的别名并注明理由（如 `season = tv`）。不同意思可以共用一个图标（如 `language` 与 `subtitleOffset`）。
/// 卡片上看到的图标，点开的 Sheet 里也是同一个。新增图标先在这里加一项，不要在视图里直接写图标名。
nonisolated enum AppSymbol {
  // MARK: 底部标签页

  static let tabHome = "play.tv"
  /// 「订阅」页，也是页内分段的「订阅」。
  static let tabSubscriptions = "bookmark"
  static let tabLiveTV = "antenna.radiowaves.left.and.right"
  static let tabRecommend = "sparkles.tv"
  static let tabExplore = "safari"
  static let tabStatus = "slider.horizontal.3"
  static let tabSettings = "gear"

  // MARK: 媒体类型与分类

  static let movie = "film"
  static let bluRayDisc = "opticaldisc"
  /// 电视剧；季（含「第 1 季第 3 集」这类季集合写）也用它。
  static let tv = "tv"
  static let collection = "rectangle.stack"
  static let person = "person.fill"
  /// 类型未知时的缺图占位。
  static let imagePlaceholder = "photo"
  static let allCategories = "square.grid.2x2"
  static let anime = "sparkles"
  static let chart = "chart.bar"
  static let otherCategory = "square.stack"

  // MARK: 操作

  static let search = "magnifyingglass"
  /// 打开详情（菜单项、按钮）。状态类的「提示信息」用实心的 `info`，右上角提示条除外（`noticeInfo`）。
  static let details = "info.circle"
  /// 订阅：订阅后会自动下载、可以观看，用加号表示「加进来」。爱心只表示收藏。
  static let subscribe = "plus.circle"
  /// 收藏媒体库里的影片、季和单集。
  static let favorite = "heart"
  static let favorited = "heart.fill"
  static let unfavorite = "heart.slash"
  /// 在 MoviePilot 上添加试看规则组。
  static let addFilterGroup = "plus.circle"
  static let unsubscribe = "minus.circle"
  static let removeFromContinueWatching = "minus.circle"
  static let addDiscMapping = "plus.circle"
  static let editDiscMapping = "pencil"
  static let discMappingDirectory = "folder"
  static let removeDiscMapping = "minus.circle"
  /// 洗版：已经有一份，再换成更好的版本，用向上的箭头表示「升级」。
  static let bestVersion = "arrow.up.circle"
  /// 已订阅就是「已加进来」：和操作成功同一个对勾。
  static let subscribed = success
  static let forkSubscription = "document.on.document"
  static let editSubscription = "pencil"
  static let resetSubscription = "arrow.counterclockwise"
  static let pause = "pause.circle"
  static let resume = "play.circle"
  static let download = "arrow.down.circle"
  static let logExport = "qrcode"
  static let scanLogin = "qrcode"
  static let delete = "trash"
  static let retry = "arrow.clockwise"
  static let watched = "checkmark.circle.fill"
  static let unwatched = "checkmark.circle"
  static let save = "checkmark"
  static let searchSubtitles = "captions.bubble"
  static let reorganize = "folder.badge.gearshape"
  static let aiReorganize = "wand.and.stars"
  /// 应用内播放影片；订阅的“恢复”用 `resume`，两者不混用。
  static let play = "play.fill"
  static let trailer = "movieclapper"
  /// 遥控器上的播放/暂停键。
  static let playPauseButton = "playpause.fill"
  static let openInLibrary = "arrow.up.right.square"
  static let link = "link"
  static let filter = "line.3.horizontal.decrease.circle"
  static let filterActive = "line.3.horizontal.decrease.circle.fill"
  static let sortAscending = "chevron.up"
  static let sortDescending = "chevron.down"
  /// 排序、筛选和搜索恢复成默认：和订阅的「重置」同一个图标。
  static let resetFilters = resetSubscription

  // MARK: 信息

  /// 季属于电视剧，和电视剧同一个图标。
  static let season = tv
  /// 集数、集数范围、剧集数。
  static let episodes = "list.number"
  /// 时间、日期（发布时间、首播日期、分享时间）。
  static let time = "clock"
  /// 时长（单集时长）。
  static let duration = "timer"
  static let size = "internaldrive"
  static let site = "globe"
  /// 搜索来源、媒体数据源。
  static let mediaSource = "server.rack"
  /// 播放中断时说明的版本、分段和所在服务器；版本和分段也用于播放界面的「版本」按钮和「…」菜单里的「分段」。
  static let playbackVersion = movie
  static let playbackPart = collection
  static let playbackServer = mediaSource
  /// 入库状态（已入库、部分缺失、缺失）。
  static let libraryStatus = "film.stack"
  static let language = "character.bubble"
  static let rating = "star.fill"
  static let ratingHalf = "star.leadinghalf.filled"
  /// 下载数、下载速度；做种、上传用 `uploads`。
  static let downloads = "arrow.down"
  static let uploads = "arrow.up"
  static let transferTotal = "arrow.up.arrow.down"
  /// 复用次数这类热度。
  static let popularity = "flame"
  static let downloader = "square.and.arrow.down"
  static let resolution = "4k.tv"
  /// 订阅方式只在不是普通订阅时标出来，就是洗版。
  static let subscribeMode = bestVersion
  static let progress = "checklist"
  static let transferMode = "arrow.right.doc.on.clipboard"
  static let account = "person.crop.circle"
  /// 不限订阅者。
  static let everyone = "person.2.fill"
  /// 没有图标的插件。
  static let plugin = "puzzlepiece.extension"
  /// 所有账号共用的设置。
  static let sharedByAccounts = "person.2.badge.gearshape.fill"
  static let addAccount = "person.crop.circle.badge.plus"
  static let signOut = "rectangle.portrait.and.arrow.right"
  /// 切换到另一个账号：和播放中切换版本同一个图标。
  static let switchAccount = switchVersion
  /// 整理预览里的「全部」合计。
  static let allItems = "sum"

  // MARK: 状态

  static let subscriptionActive = "dot.radiowaves.left.and.right"
  static let subscriptionPaused = pause
  static let subscriptionPending = "hourglass"
  /// 单集试看用的临时订阅。
  static let subscriptionTrial = "ticket"
  /// 没有搜到能下载的资源：和搜索没有结果同一个意思。
  static let subscriptionNoResource = noResults
  /// 排队等着搜索。
  static let subscriptionQueued = time
  /// 知道哪天更新或上映。
  static let subscriptionUpcoming = "calendar"
  /// 订阅页分段的「日历」：按更新日期排，和「知道哪天更新」同一个图标。
  static let subscriptionCalendar = subscriptionUpcoming
  /// 订阅页分段的「历史」。
  static let subscriptionHistory = "clock.arrow.circlepath"
  /// 日历卡片上「已下载」、历史卡片上「已完成」的对勾。
  static let subscriptionObtained = save
  /// 还在等资源：订阅生效中，和「订阅中」同一个意思。
  static let subscriptionWaiting = subscriptionActive
  /// 正在加载（如详情页按季订阅按钮在等季信息）。
  static let loading = "ellipsis.circle"
  /// 正在检查、正在核对这类要等一会儿的状态说明：静态的转圈图标，不加动画（会一直闪）。
  static let checking = "progress.indicator"
  /// 对勾表示「是 / 已完成」。
  static let success = "checkmark.circle.fill"
  static let failure = "xmark.circle.fill"
  /// 警告，也用于「没加载出来」这类可以重试的失败。
  static let warning = "exclamationmark.triangle.fill"
  /// 提示信息；和成功、失败、警告一样用实心，右上角提示条除外。
  static let info = "info.circle.fill"
  /// 右上角提示条里的四种状态：用空心，免得一整块颜色比文字还抢眼。
  static let noticeInfo = "info.circle"
  static let noticeSuccess = "checkmark.circle"
  static let noticeWarning = "exclamationmark.triangle"
  static let noticeFailure = "xmark.circle"
  static let empty = "tray"
  static let noComments = "text.bubble"
  static let noResults = "doc.text.magnifyingglass"

  // MARK: 电视直播

  /// 频道没有台标时的占位。
  static let liveTV = tv
  /// 收藏频道；影片没有收藏，只有订阅。
  static let favorite = "star"
  static let favorited = rating
  static let removeFavorite = "star.slash"
  static let channelList = "list.bullet"
  /// 直播页的「录像」。
  static let recordings = "recordingtape"
  static let replay = subscriptionHistory
  static let record = "record.circle"
  static let recordSeries = "record.circle.fill"
  static let stopRecording = "stop.circle"
  static let stopRecordingSeries = "stop.circle.fill"
  /// 同一个频道的另一个播放地址：和切换版本同一个图标。
  static let liveStream = switchVersion

  // MARK: 播放器（沿用 Swiftfin 播放界面的图标）

  /// 进度条时间旁的暂停标记，同 Apple TV App（圆圈里两道竖线），与「暂停」同一个图标。
  static let playbackPaused = pause
  static let returnToLive = skipSegment
  /// 跳过片头、片尾等片段；上一集、下一集用 `previousItem` / `nextItem`。
  static let skipSegment = "forward.end.alt.fill"
  static let seriesSkip = "slider.horizontal.3"
  /// 电影详情页起播前改选文件、版本和轨道。
  static let playbackOptions = "film.stack"
  static let nextItem = "forward.end.fill"
  static let previousItem = "backward.end.fill"
  static let nextChapter = "forward.frame.fill"
  static let previousChapter = "backward.frame.fill"
  /// 按住左右键快进、快退时，进度条时间旁的方向提示。
  static let fastForward = "forward.fill"
  static let rewind = "backward.fill"
  /// 音频、字幕偏移的增减。
  static let decrease = "minus"
  static let increase = "plus"
  /// 音轨（语言、声道）选择。喇叭像音量；按钮本身是圆的，不用带圈的 `waveform.circle`。
  static let audioTrack = "waveform"
  static let audioOffset = "waveform.path"
  /// 已选字幕；没选字幕时用 `subtitlesOff`。
  static let subtitlesOn = "captions.bubble.fill"
  /// 没选字幕：和「搜索字幕」同一个图标，都表示字幕。
  static let subtitlesOff = searchSubtitles
  /// 字幕时间偏移：带字母的气泡，和字幕轨的 `captions.bubble` 区分开；与字幕语言 `language` 同一个图标。
  static let subtitleOffset = "character.bubble"
  static let pictureInPicture = "pip.enter"
  static let exitPictureInPicture = "pip.exit"
  static let playbackSpeed = "speedometer"
  static let videoScale = "aspectratio"
  /// 更多播放操作；带圈的省略号已是 `loading`，这里用不带圈的。
  static let playerMenu = "ellipsis"
  static let closePlayer = "xmark"
  /// 播放中断后改播同一部片的其他版本。
  static let switchVersion = "arrow.left.arrow.right"
  /// 收起播放器底部面板；`chevron.down` 已是 `sortDescending`。
  static let collapsePanel = "chevron.compact.down"
  /// 跳到系统设置等其他 App：和「跳转媒体库」同一个图标。
  static let openExternal = openInLibrary

  // MARK: 控件

  /// 开关打开、多选已勾选：和操作成功同一个对勾。
  static let selected = success
  static let unselected = "circle"
  static let disclosure = "chevron.right"
  static let menuDisclosure = "chevron.up.chevron.down"
  /// 按钮点开是一组操作（详情页头部的搜索、链接）；从几个值里选一个的菜单用 `menuDisclosure`。
  static let actionMenuDisclosure = "chevron.up"
  /// 排序模式里可以拿起移动的行；拿起后换成 `reorderMoving`。
  static let reorderHandle = "line.3.horizontal"
  /// 已拿起、上下滑动移动位置：和传输总量同一个上下箭头。
  static let reorderMoving = transferTotal
  /// 把当前浏览条件设为默认；已是默认时换成实心的 `isDefault`。
  static let setDefault = "pin"
  static let isDefault = "pin.fill"
  static let arrowRight = "arrow.right"
}
