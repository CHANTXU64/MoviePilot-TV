import Foundation

nonisolated struct AppChangelogEntry: Identifiable, Equatable, Sendable {
  let version: String
  let releaseDate: String
  let compatibleMoviePilotVersion: String
  let highlights: [String]
  let updates: [String]
  let fixes: [String]
  let optimizations: [String]

  var id: String { version }
}

nonisolated enum AppChangelog {
  static let presentedVersionKey = "lastPresentedChangelogVersion"

  static let entries: [AppChangelogEntry] = [
    AppChangelogEntry(
      version: "v0.100.2",
      releaseDate: "2026-12-19",
      compatibleMoviePilotVersion: "v3.3.7",
      highlights: [
        "播放器新增自动选择音轨和字幕，默认显示简体中文字幕。",
        "支持 Emby 上的 STRM 文件，可以直接播放。",
      ],
      updates: [
        "播放设置新增音轨和字幕的语言偏好、字幕模式，起播自动选好；手动选过的音轨、字幕和版本会记住，可清除。需开启应用内播放。",
        "Emby 上的 STRM 文件和蓝光 ISO 可以直接播放，光盘的多个标题在播放时的设置菜单里切换。需要开启应用内播放。",
      ],
      fixes: [
        "重构会话与账号管理，修复登录过期、重新登录、切换账号或退出后，页面还显示上一个账号的数据或保存操作重复提交的问题。",
        "修复搜索失败时显示「未找到相关结果」、无法重试的问题。",
        "修复没有站点管理权限的账号在 MoviePilot v3.3.5 及以上读不到搜索站点的问题。",
      ],
      optimizations: [
        "自动选版本时会跳过标注为花絮、预告的短片，版本菜单里的短版本标出片长。",
        "设置页移除「刷新登录凭据」，登录过期后自动恢复。",
        "起播后的加载和较慢的跳转会显示进度，短暂卡顿不再闪。",
      ]
    ),
    AppChangelogEntry(
      version: "v0.100.1",
      releaseDate: "2026-12-12",
      compatibleMoviePilotVersion: "v3.3.3",
      highlights: [
        "支持 Emby 外挂字幕，可在字幕菜单里选择。",
        "新增「1080P 超分」和「无损环绕声」两项播放设置。",
      ],
      updates: [
        "播放器支持 Emby 上的外挂字幕，字幕菜单里可以像内嵌字幕一样选择和切换。",
        "设置 > 播放设置新增「1080P 超分」，把 1080P 影片放大到电视分辨率。需要 tvOS 26 及以上。",
        "设置 > 播放设置新增「无损环绕声」，蓝光音轨按无损多声道播放，需要接功放或支持 eARC 的回音壁。",
        "设置页「显示」新增「聚焦增强显示」，聚焦的卡片和记录行会描一圈白边；系统打开「增强对比度」时自动生效。",
        "播放页的「章节」「选集」标出正在播的一项，选集还显示这一集的已播放进度。",
        "开启读屏时，PGS 等图片字幕的文字会被朗读出来。",
      ],
      fixes: [
        "修复详情页和搜索结果加载更多失败后没有重试入口的问题，行尾会给出「重试」；推荐、探索、合集和人物页会自动重试。",
        "修复合集和人物页首次加载失败时只显示「暂无数据」、无法重试的问题。",
        "修复从详情页返回时「已订阅」翻回「订阅」、按钮一直转圈或豆瓣行闪成失败卡的问题。",
        "修复状态页在整理历史里上下移动后，顶部的 Tab 栏和搜索框回不来的问题。",
        "修复开着 Apple TV「匹配内容」时，声音先出来、画面随后才出现的问题。",
        "修复字幕延迟面板挡住底部字幕的问题。",
        "修复亮画面下播放控制条的按钮和滑杆看不清的问题。",
        "修复接近片尾时进度条被撑宽的问题。",
        "修复 4:3 等非 16:9 的章节截图把剧照卡撑高、左下角时间被切掉一半的问题。",
        "修复媒体服务器账号绑定失效时首页只说加载失败的问题，改为提示重新绑定。需要 MoviePilot v3.3.0 及以上。",
      ],
      optimizations: [
        "详情页和媒体库页里后到的行会淡入，下面的行平滑让位。",
        "首页加载失败时改在对应的行里说明原因，不再在页顶汇总。",
        "「首页媒体在应用内打开」开关已移除，「最近添加」改为在应用内播放可用时打开详情页。",
        "播放速度菜单改为 0.5、0.75、1、1.25、1.5、2 六档，原来的自定义倍速面板已移除。",
        "缓冲时控制条显示缓冲进度，不再只有一个转圈。",
        "播放失败时按原因给出具体说明，不再统一显示「播放器出错」。",
        "播放页的「音频偏移」「字幕偏移」改称「音频延迟」「字幕延迟」。",
        "设置里因版本或设备不可用的选项可以选中并写明原因，不再是一行点不到的文字。",
        "刷新登录信息的结果显示在按钮所在行，失败时写明原因和下一步。",
        "自动选版本时优先挑能硬件解码的同剪辑版本，播放更流畅。",
        "字幕下载成功后不再自动关闭，并说明要在 MoviePilot 里整理后才能看到。",
        "需要识别时屏幕正中显示「正在识别…」，不再只有一颗小转圈。",
      ]
    ),
    AppChangelogEntry(
      version: "v0.100.0",
      releaseDate: "2026-12-05",
      compatibleMoviePilotVersion: "v3.3.0",
      highlights: [
        "新增默认打开 TMDB 详情页，可看豆瓣短评和推荐。",
        "推荐页和探索页新增调整顺序，可按喜好排列内容。",
        "单集试看新增默认规则，优先挑选做种多、画质好的资源。",
        "设置页新增 App 更新提示，发现新版本时可前往下载。",
      ],
      updates: [
        "豆瓣、Bangumi、AniList 卡片默认打开 TMDB 详情。需要 MoviePilot v3.2.9 及以上。",
        "默认打开 TMDB 详情时，长按卡片可以打开原来源的详情页。",
        "设置 > 推荐页的「推荐页显示内容」改为「货架与顺序」，新增调整顺序。",
        "设置 > 探索页新增「数据源与顺序」，可以显示或隐藏数据源并调整顺序。",
        "探索页新增「设为默认」，把当前的来源和筛选保存为默认。",
        "推荐页和探索页没有内容时，可以直接打开对应的设置页。",
        "「短评」「影评」扩展到 TMDB 详情页，需要 MoviePilot v3.2.1 及以上。",
        "TMDB 详情页新增「豆瓣推荐」，顶部新增「豆瓣」按钮。",
        "从 Bangumi、AniList 卡片打开 TMDB 详情页时，显示该来源的推荐和跳转按钮。",
        "单集试看默认使用「TV试看优先」规则组，优先挑做种多、画质好的资源；选过自己规则组的账号沿用原设置。",
        "重新整理的目的存储改为按存储实例选择，跨存储时只提供复制和移动。需要 MoviePilot v3.3.0 及以上。",
        "设置页 Logo 下方显示当前连接的 MoviePilot 版本是否兼容。",
        "进入设置页会自动检查 App 新版本，有新版本时提示前往 GitHub 下载。",
      ],
      fixes: [
        "修复试看不能使用时按钮不显示的问题，按钮改为灰显并写明原因。",
        "修复在「下载任务」页删掉试看的下载后，试看没有立即结束的问题。",
        "修复试看下载或整理时间稍长就被判定「整理失败」的问题。",
        "修复季包试看在下载时不显示进度和剩余时间的问题。",
        "修复详情页头部「播放」偶尔一直等待、不开始也不说明的问题。",
        "修复媒体详情页刚打开时看不到播放和「跳转媒体库」按钮的问题。",
        "修复分季剧集详情页的订阅按钮一直转圈、加载完又重新转的问题。",
        "修复主屏卡片重新登录、切换服务器或调整权限后，按下只打开 App 的问题。",
        "修复主屏卡片过期或其他账号时按下没有反应的问题，改为撤下并提示正在更新。",
        "修复从主屏进入详情后，切到子页面或别的页签时画面被拉回推荐页的问题。",
        "修复首页「继续观看」看完一集后，下一集被挪到行尾的问题。",
        "修复首页卡片认成同名或不同年份的另一部影片、打开错误详情的问题。",
        "修复豆瓣和 TMDB 都有订阅时，取消订阅删掉另一条订阅的问题。",
        "修复按「TMDB」识别失败后没有提示、按钮像没反应的问题。",
      ],
      optimizations: [
        "媒体详情页背景改为海报占位加淡入，加载时不再露出底色；「等待背景海报加载」开关已移除。",
        "详情页第二页换行时整行滚到正中；横排行头只有标题随卡片上移。",
        "媒体详情页的元数据行标出来源（TMDB、豆瓣、Bangumi、AniList）。",
        "页面底色改为共用一张图，返回推荐页等页面时内存占用更低。",
        "试看的下载、整理和入库进度更新更及时。",
        "首页「继续观看」缺剧照时显示该条目的背景图。",
        "试看订阅规则去掉质量、分辨率、特效、关键词和自定义识别词，以前设过的值不再生效。",
        "MoviePilot 版本提示只在低于最低兼容版本时弹出，其余情况在设置页显示。",
        "设置页的「最新兼容 MoviePilot 版本」会随新验证的版本更新，不用升级 App。",
        "再次打开同一部片的详情、切回看过的季时直接显示。",
        "推荐页和探索页的列表加载失败时，页面会说明并可以原地重试。",
      ]
    ),
    AppChangelogEntry(
      version: "v0.99.1",
      releaseDate: "2026-11-26",
      compatibleMoviePilotVersion: "v3.2.14",
      highlights: [
        "兼容 MoviePilot 后端 v2.15.6 至 v3.2.14。",
      ],
      updates: [],
      fixes: [
        "修复进入媒体详情页时，标题和页面在加载过程中上移、跳动的问题。",
        "修复在媒体详情页从顶部页签下移时，直接翻到第二页、看不到简介和操作按钮的问题。",
        "修复没有下载管理权限时，下载页一直显示加载、不提示原因的问题（MoviePilot v3.2.11 及以上）。",
        "修复在 MoviePilot v3.2.12 及以上删除整理记录或 AI 重新整理时报错的问题。",
      ],
      optimizations: []
    ),
    AppChangelogEntry(
      version: "v0.99.0",
      releaseDate: "2026-11-21",
      compatibleMoviePilotVersion: "v3.2.9",
      highlights: [
        "兼容 MoviePilot 后端 v2.15.6 至 v3.2.9。",
        "新增应用内播放，可直接播放 Emby 上的电影和剧集。",
        "剧集详情新增单集卡片，可浏览每一集并按集播放。",
        "未入库的单集可以一键下载，入库后即可播放。",
        "媒体库页新增「继续观看」。",
      ],
      updates: [
        "应用内播放：媒体详情页、首页「最近添加」和「继续观看」可以直接播放 Emby 上的电影和剧集，需要管理员账号和 MoviePilot v3.2.6 及以上。有观看记录时接着播，进度同步回 Emby；一部片有多个版本时可以在播放中切换。",
        "播放界面参照 Apple TV App 设计，遥控器操作与系统播放器一致；支持 SRT、ASS、PGS 字幕、音轨切换、倍速、章节、选集和上一集 / 下一集，播完自动接下一集。开启 Apple TV「匹配内容」后，起播前会自动切换到片源的帧率和动态范围。",
        "章节优先使用 Emby 的章节，其次是文件内嵌章节，都没有时按每 10 分钟分段。",
        "媒体详情页新增单集卡片：可以浏览单集剧照、播出日期、时长和简介，多季或超过 10 集时可以展开成四列剧集网格。已入库的集直接按集播放。",
        "未入库的单集可以直接在卡片上选「试看」：自动订阅、搜索并下载这一集，显示下载、整理、入库进度，入库后提示可以播放，也可以随时取消。需要管理员账号和 MoviePilot v3.2.10 及以上；设置 > 订阅可以指定这类下载使用的站点、质量和下载设置。",
        "媒体库页新增媒体服务器「继续观看」行，可以选择服务器，按下直接续播；不能在 App 内播放时，跳转到对应的媒体服务器 App 或打开详情页。",
        "媒体详情页新增跳转媒体库的入口；豆瓣等来源的剧集可以分季订阅。",
      ],
      fixes: [
        "修复整理历史、下载任务卡片里季集显示成 S01 E10 的问题，统一显示为「1季 10集」。",
        "修复从 Apple TV 主屏 Top Shelf 进入详情页后，焦点弹回媒体库的问题。",
      ],
      optimizations: [
        "添加下载、订阅、重新整理等面板按 tvOS 原生方式重新设计，全 App 图标统一。",
        "站点、筛选、排序等选项改用系统菜单，多选筛选在菜单关闭后才生效，不再每勾一项就刷新。",
        "海报、人物、剧照卡片的聚焦效果统一，横排页头随聚焦卡片上移。",
        "页面背景改为仿 Apple TV App 的深色光晕。",
        "媒体详情页改为逐步加载，标题和按钮先出现，再补全内容。",
        "各页面加载状态与文案统一，资源搜索中可以取消。",
        "设置页新增「内存优化」，可选自动、开启、关闭。",
        "订阅移到独立的「订阅」页签。",
      ]
    ),
    AppChangelogEntry(
      version: "v0.4.2",
      releaseDate: "2026-11-03",
      compatibleMoviePilotVersion: "v3.2.3",
      highlights: [
        "兼容 MoviePilot 后端 v3.0.4 至 v3.2.3。",
        "媒体详情页新增豆瓣短评与影评。",
        "修复 Apple TV 主屏推荐在真机上无法更新、退回静态图的问题。",
      ],
      updates: [
        "媒体详情页新增「短评 / 影评」区块：MoviePilot v3.2.1 及以上、带豆瓣 ID 的电影和电视剧可以查看豆瓣短评与影评；默认显示短评，短评为空时自动显示影评。",
      ],
      fixes: [
        "修复 Apple TV 主屏推荐在真机上无法更新、退回静态图的问题。",
        "修复 Apple TV 真机无法保存本机日志的问题。",
        "修复豆瓣等非 TMDB 来源的媒体详情页按钮行过宽、TMDB 跳转按钮折成两行的问题。",
      ],
      optimizations: [
        "编辑已有订阅并修改身份（类型、来源、季或剧集组等）时，MoviePilot v3.2.0 及以上会在保存前提示进度、优先级和搜索状态会被清空，可以取消。",
        "媒体详情页的演员与职员合并为同一行，用胶囊切换，切换后按需加载。",
        "人物简介、版本更新历史、日志详情和整理历史详情改为统一的大屏阅读面板，长内容可以分页翻看。",
      ]
    ),
    AppChangelogEntry(
      version: "v0.4.1",
      releaseDate: "2026-10-23",
      compatibleMoviePilotVersion: "v3.1.9",
      highlights: [
        "兼容 MoviePilot 后端 v3.0.4 至 v3.1.9。",
        "新增字幕搜索与下载。",
        "手动整理支持引用链接。",
      ],
      updates: [
        "搜索页、媒体详情、首页长按和媒体菜单可以搜索字幕并下载。设置页可以单独选择字幕的默认搜索站点。搜索过程中可以停止并查看已收到的结果。",
        "手动整理在 MoviePilot v3.1.9 及以上可以选择引用链接，整理历史里也会显示。",
        "添加下载可以选择媒体类型。",
      ],
      fixes: [
        "修复 AI 整理在服务暂时不可用时只显示「AI 整理失败」、看不到具体原因的问题。",
      ],
      optimizations: []
    ),
    AppChangelogEntry(
      version: "v0.4.0",
      releaseDate: "2026-10-11",
      compatibleMoviePilotVersion: "v3.1.4",
      highlights: [
        "兼容 MoviePilot 后端 v3.1.4。",
        "新增 Apple TV 主屏推荐，支持直接进入影片详情。",
        "设置页新增本机日志查看。",
        "支持向后兼容已登记的 MoviePilot 版本，最低为 v3.0.4。",
      ],
      updates: [
        "Apple TV 主屏推荐支持选择推荐或探索来源，并独立配置探索筛选与排序。",
        "关键词和媒体详情资源搜索支持逐页继续加载，适用于 MoviePilot v3.1.2-1 及以上后端；支持停止搜索后浏览已有结果。",
        "设置页支持查看本机日志、按级别筛选和控制日志记录。",
      ],
      fixes: [
        "修复旧版资源搜索超过 48 条时结果可能被截断，以及大型流式预览无法正常接收的问题。",
        "修复订阅编辑中的类别、下载器和保存路径写回异常，保留未修改字段的原值。",
        "修复主屏推荐图片鉴权、刷新超时、缓存恢复及进入详情后的返回和焦点问题。",
        "修复推荐与探索筛选控件聚焦时被遮挡的问题。",
        "修复推荐插件英文分类识别，并保留本机来源开关设置。",
        "修复后端版本提示重复出现或展示过期信息的问题。",
        "修复 tvOS 18 上对象释放时的一类崩溃。",
        "修复自动续签的应用目标、Apple TV 设备和个人开发者团队识别，以及扩展签名检查问题。",
      ],
      optimizations: [
        "资源搜索增量处理已加载结果，减少继续分页时重复筛选的开销。",
        "状态页保持卡片布局稳定，显示加载状态，并在刷新失败时保留已有数据。",
        "优化账号切换和页面退出时的缓存、预载与图片任务清理。",
      ]
    ),
    AppChangelogEntry(
      version: "v0.3.9",
      releaseDate: "2026-09-18",
      compatibleMoviePilotVersion: "v3.0.4",
      highlights: [
        "兼容 MoviePilot 后端 v3.0.4。",
      ],
      updates: [],
      fixes: [
        "对齐 MoviePilot v3.0.4 的媒体数据、订阅编辑、站点与规则组保存等接口行为。",
        "修复搜索词空白和年份识别导致的最佳匹配排序异常。",
        "修复重复发起整理预览时可能展示旧结果的问题，并增强 SSE 进度连接恢复能力。",
        "修复状态页遇到后端可选字段缺失时整页无法刷新的问题。",
      ],
      optimizations: [
        "订阅设置支持折叠基础选项，减少配置页面的滚动负担。",
        "人物图片按实际显示尺寸下采样，改善详情页内存占用。",
        "完善缺图占位、国家/季信息与转移失败原因的显示。",
      ]
    ),
    AppChangelogEntry(
      version: "v0.3.8",
      releaseDate: "2026-08-27",
      compatibleMoviePilotVersion: "v2.15.6",
      highlights: [
        "紧急修复详情页焦点卡死、无法操作且只能重启 App 恢复的严重问题。",
      ],
      updates: [],
      fixes: [
        "修复 App 从后台返回后，详情页焦点卡在顶部 Tab 栏、无法下移到内容区的问题。",
        "修复详情页上移到顶部 Tab 栏后无法再次下移的问题，恢复正常浏览操作。",
      ],
      optimizations: []
    ),
    AppChangelogEntry(
      version: "v0.3.7",
      releaseDate: "2026-08-26",
      compatibleMoviePilotVersion: "v2.15.6",
      highlights: [
        "降低 77% 内存占用，减少 MoviePilot-TV 或其他 App 因内存压力被系统终止的情况。",
        "优化登录状态处理，网络波动或服务异常时不再轻易退出登录。",
      ],
      updates: [],
      fixes: [
        "修复登录状态误判、凭据恢复、特殊字符密码、版本提醒及账号切换后的权限和旧会话残留问题。",
        "修复探索来源插件筛选与 MoviePilot Web 不一致，以及聚合搜索、资源搜索、站点过滤、资源排序和卡片显示异常。",
        "修复详情与人物页面焦点、加载失败提示、转场海报、背景图片、空白占位图及页面返回恢复异常。",
        "修复订阅状态与取消反馈、剧集组加载、下载器重试和暂停继续状态，以及批量整理反馈、选择和轮询漏项问题。",
        "修复首页与状态页空态、媒体库轮询、分页失败提示、接口错误解析、后台数据解码及多来源媒体身份兼容问题。",
      ],
      optimizations: []
    ),
    AppChangelogEntry(
      version: "v0.3.6",
      releaseDate: "2026-08-12",
      compatibleMoviePilotVersion: "v2.15.6",
      highlights: [
        "兼容 MoviePilot 后端 v2.15.6。",
        "探索页兼容 MoviePilot 探索来源插件。",
        "支持 AniList 媒体来源。",
        "聚合搜索支持选择媒体来源并设置默认来源。",
        "新增手动整理预览功能。",
        "新增版本更新历史与升级提示。",
      ],
      updates: [
        "探索页兼容 MoviePilot 动态探索来源插件，并支持插件自定义筛选项。",
        "支持 AniList 媒体来源，并贯通探索、聚合搜索、详情跳转、人物详情和来源标识。",
        "聚合搜索支持选择 TMDB、豆瓣、Bangumi 和 AniList，并可设置默认搜索来源。",
        "手动整理支持预览整理前后的文件名和路径。",
        "媒体卡片支持直接取消订阅，电影详情可显示入库状态。",
        "人物详情支持多来源图片与简介。",
        "设置页新增版本更新历史；版本升级后显示本次更新摘要。",
      ],
      fixes: [
        "修复多来源订阅身份、状态刷新、菜单操作及保存返回流程中的异常。",
        "修复资源搜索、手动搜索和页面切换时过期结果覆盖当前内容的问题。",
        "修复下载器切换、任务删除、转移历史批量操作及 AI 重整可能操作错误对象的问题。",
        "修复账号切换后旧请求、权限、图片及页面缓存可能残留的问题。",
      ],
      optimizations: [
        "优化资源流式搜索进度、错误提示和普通请求回退。",
        "增强稀疏接口数据、失败响应及多来源媒体身份的处理稳定性。",
      ]
    ),
    AppChangelogEntry(
      version: "v0.3.5",
      releaseDate: "2026-07-22",
      compatibleMoviePilotVersion: "v2.14.6",
      highlights: [
        "兼容 MoviePilot 后端 v2.14.6。",
        "TMDB 详情跳转支持预加载，并在加载期间延续来源海报。",
        "修复 TMDB 识别、订阅状态和搜索加载的重要异常。",
      ],
      updates: [
        "TMDB 详情跳转支持预加载，并在加载期间延续来源海报。"
      ],
      fixes: [
        "修复 TMDB 识别失败后详情页持续加载的问题。",
        "修复订阅分享丢失 Bangumi ID、订阅状态刷新及搜索加载状态异常。",
      ],
      optimizations: [
        "同步 MoviePilot v2.14.6 兼容基线。"
      ]
    ),
    AppChangelogEntry(
      version: "v0.3.4",
      releaseDate: "2026-07-16",
      compatibleMoviePilotVersion: "v2.14.4",
      highlights: [
        "兼容 MoviePilot 后端 v2.14.4。",
        "修复详情页、列表与弹窗的焦点和状态反馈问题。",
        "修复分季取消订阅与 MoviePilot 行为不一致的问题。",
      ],
      updates: [],
      fixes: [
        "修复详情页、列表与弹窗的焦点和状态反馈问题。",
        "修复分季取消订阅与 MoviePilot v2.14.4 行为不一致的问题。",
      ],
      optimizations: [
        "适配 MoviePilot v2.14.4。"
      ]
    ),
    AppChangelogEntry(
      version: "v0.3.3",
      releaseDate: "2026-07-02",
      compatibleMoviePilotVersion: "v2.14.0",
      highlights: [
        "兼容 MoviePilot 后端 v2.14.0。",
        "修复部分电视剧无分季信息或加载失败时无法继续订阅的问题。",
      ],
      updates: [
        "适配 MoviePilot v2.14.0。"
      ],
      fixes: [
        "修复部分电视剧详情页无分季信息时的显示异常。",
        "修复分季信息加载失败时无法进入分季订阅的问题。",
      ],
      optimizations: []
    ),
    AppChangelogEntry(
      version: "v0.3.2",
      releaseDate: "2026-07-01",
      compatibleMoviePilotVersion: "v2.13.14",
      highlights: [
        "兼容 MoviePilot 后端 v2.13.14。",
        "重新设计设置页面，并新增 Apple TV 自动续签脚本。",
        "修复权限、异步页面状态与订阅流程中的多项重要问题。",
      ],
      updates: [
        "重新设计设置页面 UI。",
        "适配 MoviePilot v2.13.14。",
        "新增 Apple TV 自动续签脚本。",
      ],
      fixes: [
        "对齐 MoviePilot Web 权限规则，非超级用户不再访问或显示仅限超级用户的功能。",
        "修复下载、搜索、资源搜索和订阅中的旧请求覆盖当前页面状态问题。",
        "修复分季订阅、取消订阅确认、订阅缓存刷新和订阅分享去重问题。",
        "修复部分合集识别、人物图片解析和图片代理地址兼容问题。",
      ],
      optimizations: [
        "增强订阅状态、媒体详情和异步刷新过程的稳定性。"
      ]
    ),
    AppChangelogEntry(
      version: "v0.3.1",
      releaseDate: "2026-05-29",
      compatibleMoviePilotVersion: "v2.13.2",
      highlights: [
        "兼容 MoviePilot 后端 v2.13.2。",
        "优化手动整理、资源搜索和订阅状态同步。",
        "修复图片代理、搜索结束时机与订阅状态异常。",
      ],
      updates: [
        "适配 MoviePilot v2.13.2。",
        "优化手动整理、资源搜索和订阅状态同步。",
      ],
      fixes: [
        "修复部分图片代理地址被截断的问题。",
        "修复搜索完成后可能过早结束的问题。",
        "修复部分场景订阅状态不同步的问题。",
      ],
      optimizations: []
    ),
    AppChangelogEntry(
      version: "v0.3.0",
      releaseDate: "2026-05-02",
      compatibleMoviePilotVersion: "v2.10.9",
      highlights: [
        "兼容 MoviePilot 后端 v2.10.9。",
        "新增搜索过滤、默认站点、SSE 流式搜索和首页卡片快捷操作。",
        "显著优化页面渲染、详情加载和图片预取性能。",
        "修复页面返回焦点重置及部分详情页白屏问题。",
      ],
      updates: [
        "搜索过滤功能大幅增强，支持硬过滤（排除）与软过滤（置尾）组合规则。",
        "支持配置默认资源搜索站点，并在全局搜索中应用。",
        "首页“最近添加”卡片增加长按菜单，支持快速跳转、查看详情及搜索资源。",
        "适配 MoviePilot v2.10.9 批量 AI 整理接口。",
        "系统设置页面增加连接信息显示，包含后端地址、当前用户及版本。",
        "适配 SSE 流式搜索，显著提升资源搜索的响应速度。",
        "增加账号状态检测与手动刷新功能。",
      ],
      fixes: [
        "修复页面返回时焦点重置、部分详情页因 API 空数据导致白屏等问题。"
      ],
      optimizations: [
        "优化 SwiftUI 渲染性能，提升 UI 操作与滚动流畅度。",
        "优化详情页加载过渡动画及数据预加载逻辑，减少进入页面的等待感。",
        "改进搜索匹配逻辑。",
        "实现分页图片预取策略，优化列表滚动时的图片加载体验。",
        "针对 tvOS 26.0 至 26.4 调整 Sheet 组件样式与兼容性。",
        "扩大添加下载弹窗尺寸及标题描述的显示行数。",
        "优化轮询刷新逻辑，确保应用从后台唤醒后正常触发数据更新。",
      ]
    ),
    AppChangelogEntry(
      version: "v0.2.0",
      releaseDate: "2026-03-14",
      compatibleMoviePilotVersion: "v2.9.13",
      highlights: [
        "新增订阅分享、整理历史与手动整理功能。",
        "首页媒体支持直接播放，发现页新增热门订阅推荐。",
        "重构系统状态页面并提升稳定性。",
      ],
      updates: [
        "新增订阅分享浏览、搜索与复用功能。",
        "新增整理历史浏览与手动整理功能。",
        "首页媒体卡片支持直接跳转播放。",
        "发现页新增热门订阅推荐。",
      ],
      fixes: [],
      optimizations: [
        "重构系统状态页面，优化数据模型和稳定性。",
        "增强 UI 交互。",
        "优化首页、订阅页的卡片显示，订阅卡片增加更新时间。",
      ]
    ),
    AppChangelogEntry(
      version: "v0.1.2",
      releaseDate: "2026-03-09",
      compatibleMoviePilotVersion: "v2.9.13",
      highlights: [
        "优化下载任务页交互和刷新性能。",
        "改进搜索结果布局与流行趋势展示。",
      ],
      updates: [
        "搜索页根据最佳结果数量动态调整展示行数。",
        "流行趋势支持在全部内容和榜单中显示。",
      ],
      fixes: [
        "修复提交按钮在加载状态下的显示问题。",
        "修复下载任务行的部分交互问题。",
        "优化部分语言名称的简体中文翻译。",
      ],
      optimizations: [
        "优化下载任务页的 UI 刷新性能。"
      ]
    ),
    AppChangelogEntry(
      version: "v0.1.1",
      releaseDate: "2026-03-08",
      compatibleMoviePilotVersion: "v2.9.13",
      highlights: [
        "兼容 MoviePilot 后端 v2.9.13。",
        "统一分页加载并增加接口缓存，提升列表和详情加载性能。",
        "修复合集分页、分季缓存及详情页加载问题。",
      ],
      updates: [],
      fixes: [
        "修复详情页加载不完整、内容跳动与闪烁问题。",
        "修复合集详情页只显示第一页的问题。",
        "修复分季信息缓存错误。",
      ],
      optimizations: [
        "引入通用分页加载器，统一推荐、探索、搜索、人物及合集页面的数据加载。",
        "增加接口缓存并优化分季和详情页加载体验。",
        "增强分页重置、任务取消和加载状态的稳定性。",
      ]
    ),
    AppChangelogEntry(
      version: "v0.1.0",
      releaseDate: "2026-03-06",
      compatibleMoviePilotVersion: "v2.9.7",
      highlights: [
        "首次发布 MoviePilot Apple TV 原生客户端。",
        "支持媒体浏览、搜索、详情、订阅与 Siri Remote 快捷操作。",
      ],
      updates: [
        "发布首个基于 SwiftUI 的 MoviePilot Apple TV 原生客户端。",
        "支持媒体库、推荐、探索、聚合搜索及媒体、人物和合集详情。",
        "支持媒体订阅、资源搜索与添加下载。",
        "支持 Siri Remote 海报长按快捷操作和持久化登录。",
      ],
      fixes: [],
      optimizations: [
        "针对电视大屏与 Siri Remote 交互设计原生界面和详情加载流程。"
      ]
    ),
  ]

  static var latest: AppChangelogEntry? { entries.first }

  static func entry(for appVersion: String) -> AppChangelogEntry? {
    entries.first { $0.version == AppVersionInfo.displayAppVersion(shortVersion: appVersion) }
  }

  static func pendingUpdate(
    appVersion: String,
    defaults: UserDefaults = .standard
  ) -> AppChangelogEntry? {
    guard let current = entry(for: appVersion) else { return nil }
    guard let presentedVersion = defaults.string(forKey: presentedVersionKey) else {
      return current
    }
    guard presentedVersion != current.version else { return nil }
    guard
      AppVersionInfo.compareAppVersion(current.version, to: presentedVersion)
        == .orderedDescending
    else {
      return nil
    }
    return current
  }

  static func markPresented(
    _ entry: AppChangelogEntry,
    defaults: UserDefaults = .standard
  ) {
    defaults.set(entry.version, forKey: presentedVersionKey)
  }

  static func updateNoticeMessage(for entry: AppChangelogEntry) -> String {
    let highlights = entry.highlights.map { "• \($0)" }.joined(separator: "\n")
    return "\(highlights)\n\n完整更新日志请前往“设置 > 关于 > 版本更新历史”查看。"
  }
}
