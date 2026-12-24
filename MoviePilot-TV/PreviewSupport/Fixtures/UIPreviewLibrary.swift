#if DEBUG
  import Foundation

  /// 预览用的一部片：各个接口的回包都从这里取，同一部片在首页、搜索、订阅和播放里保持一致。
  /// 片名是真实的，长短和语言才像平时看到的样子；简介和图片是为预览单独写、现画的。
  nonisolated struct UIPreviewTitle: Sendable {
    let id: Int
    let title: String
    let original: String
    let date: String
    let vote: Double
    let genres: [String]
    let country: String
    let runtime: Int
    let overview: String
    /// 每季的集数，空表示电影。
    var seasons: [Int] = []
    var collection: Int?
    var director = "丹尼斯·维伦纽瓦"
    var cast = UIPreviewLibrary.people.prefix(12).map(\.id)

    var isMovie: Bool { seasons.isEmpty }
    var type: String { isMovie ? "电影" : "电视剧" }
    var year: String { String(date.prefix(4)) }
    var doubanID: String { String(30_000_000 + id) }
    /// Emby 里的条目编号。
    var itemID: String { isMovie ? "\(id)" : "s\(id)" }

    func episodeItemID(_ season: Int, _ episode: Int) -> String { "e\(id)-\(season)-\(episode)" }
    func seasonYear(_ season: Int) -> Int { (Int(year) ?? 2020) + season - 1 }
  }

  nonisolated struct UIPreviewPerson: Sendable {
    let id: Int
    let name: String
    let original: String
    let role: String
  }

  nonisolated enum UIPreviewLibrary {
    static func title(_ id: Int) -> UIPreviewTitle? { byID[id] }
    static let byID = Dictionary(uniqueKeysWithValues: all.map { ($0.id, $0) })
    static let all = movies + shows

    static let movies: [UIPreviewTitle] = [
      .init(id: 693134, title: "沙丘2", original: "Dune: Part Two", date: "2024-02-27", vote: 8.2,
        genres: ["科幻", "冒险"], country: "美国", runtime: 167,
        overview: "家族覆灭之后，保罗在沙漠深处与弗雷曼人结盟。他学会骑乘沙虫，也学会用他们的语言谈论复仇。随着预言一步步应验，他必须在所爱之人与整个宇宙的命运之间作出选择，并设法阻止只有他自己才能预见的可怕未来。",
        collection: 726871),
      .init(id: 438631, title: "沙丘", original: "Dune", date: "2021-09-15", vote: 7.8, genres: ["科幻", "冒险"],
        country: "美国", runtime: 155, overview: "年轻的贵族继承人随家族前往宇宙中最危险的星球，那里出产驱动整个文明的香料。",
        collection: 726871),
      .init(id: 872585, title: "奥本海默", original: "Oppenheimer", date: "2023-07-19", vote: 8.1,
        genres: ["剧情", "历史"], country: "美国", runtime: 181,
        overview: "一位物理学家受命组建实验室，在荒漠里造出改变世界的武器，又在余生里反复追问自己做了什么。", director: "克里斯托弗·诺兰"),
      .init(id: 157336, title: "星际穿越", original: "Interstellar", date: "2014-11-05", vote: 8.5,
        genres: ["科幻", "剧情"], country: "美国", runtime: 169,
        overview: "地球上的作物接连枯死，一名前宇航员离开女儿，穿过土星旁的虫洞，为人类寻找新的家园。", director: "克里斯托弗·诺兰"),
      .init(id: 129, title: "千与千寻", original: "千と千尋の神隠し", date: "2001-07-20", vote: 8.5,
        genres: ["动画", "奇幻"], country: "日本", runtime: 125, overview: "搬家途中，十岁的女孩误入神明的浴场小镇，为了救回父母，她在那里找到一份工作。",
        director: "宫崎骏"),
      .init(id: 496243, title: "寄生虫", original: "기생충", date: "2019-05-30", vote: 8.5, genres: ["剧情", "惊悚"],
        country: "韩国", runtime: 133, overview: "一家四口都没有工作。长子拿着伪造的学历去富人家当家教，全家人的命运随之改变。", director: "奉俊昊"),
      .init(id: 10997, title: "霸王别姬", original: "霸王别姬", date: "1993-01-01", vote: 8.4, genres: ["剧情", "爱情"],
        country: "中国", runtime: 171, overview: "两个从小一起学戏的师兄弟，半个世纪里在台上台下纠缠不清。", director: "陈凯歌"),
      .init(id: 842675, title: "流浪地球2", original: "流浪地球2", date: "2023-01-22", vote: 7.3, genres: ["科幻", "灾难"],
        country: "中国", runtime: 173, overview: "太阳即将老化，人类在地球表面建造上万座发动机，准备带着家园离开。", director: "郭帆"),
      .init(id: 545611, title: "瞬息全宇宙", original: "Everything Everywhere All at Once", date: "2022-03-24", vote: 7.7,
        genres: ["动作", "科幻", "喜剧"], country: "美国", runtime: 140,
        overview: "报税当天，洗衣店老板娘发现自己是唯一能拯救多元宇宙的人。", director: "关家永"),
      .init(id: 27205, title: "盗梦空间", original: "Inception", date: "2010-07-15", vote: 8.4, genres: ["动作", "科幻"],
        country: "美国", runtime: 148, overview: "一名潜入他人梦境的窃贼接到相反的任务：把一个念头种进目标心里。", director: "克里斯托弗·诺兰"),
      .init(id: 155, title: "蝙蝠侠：黑暗骑士", original: "The Dark Knight", date: "2008-07-16", vote: 8.5,
        genres: ["动作", "犯罪"], country: "美国", runtime: 152, overview: "城市刚看到一点秩序，一个只想看世界燃烧的人出现了。",
        director: "克里斯托弗·诺兰"),
      .init(id: 1_011_985, title: "奇爱博士：我如何学会停止恐惧并爱上炸弹", original: "Dr. Strangelove or: How I Learned to Stop Worrying and Love the Bomb",
        date: "1964-01-29", vote: 8.1, genres: ["喜剧", "战争"], country: "英国", runtime: 95,
        overview: "一名将军擅自下令轰炸，会议室里的人试图在末日之前把飞机叫回来。", director: "斯坦利·库布里克"),
      .init(id: 976573, title: "疯狂元素城", original: "Elemental", date: "2023-06-14", vote: 7.6, genres: ["动画", "家庭"],
        country: "美国", runtime: 102, overview: "火元素的姑娘和水元素的小伙在同一座城市里相遇。", director: "彼得·孙"),
      .init(id: 1_226_578, title: "长安三万里", original: "长安三万里", date: "2023-07-08", vote: 7.9, genres: ["动画", "历史"],
        country: "中国", runtime: 168, overview: "", director: "谢君伟"),
    ]

    static let shows: [UIPreviewTitle] = [
      .init(id: 95396, title: "人生切割术", original: "Severance", date: "2022-02-17", vote: 8.4, genres: ["悬疑", "科幻"],
        country: "美国", runtime: 50,
        overview: "一家公司的员工自愿接受手术，把工作和生活的记忆彻底分开。上班的那个自己从没见过天空，下班的那个自己不知道白天做了什么。一位同事突然离职后，部门主管开始怀疑这层楼里究竟在生产什么。",
        seasons: [9, 10], director: "本·斯蒂勒"),
      .init(id: 1396, title: "绝命毒师", original: "Breaking Bad", date: "2008-01-20", vote: 8.9, genres: ["剧情", "犯罪"],
        country: "美国", runtime: 47, overview: "被确诊绝症的化学老师开始制毒，想给家人留下一笔钱。", seasons: [7, 13, 13, 13, 16],
        director: "文斯·吉里根"),
      .init(id: 126308, title: "幕府将军", original: "Shōgun", date: "2024-02-27", vote: 8.4, genres: ["剧情", "战争"],
        country: "美国", runtime: 58, overview: "一艘外国船漂到日本的渔村，船上的领航员卷进了五位大老的权力之争。", seasons: [10],
        director: "瑞秋·近藤"),
      .init(id: 204541, title: "三体", original: "三体", date: "2023-01-15", vote: 8.0, genres: ["科幻", "悬疑"], country: "中国",
        runtime: 45, overview: "多位科学家离奇离世，一名纳米专家在一款名为《三体》的游戏里寻找答案。", seasons: [30], director: "杨磊"),
      .init(id: 209867, title: "葬送的芙莉莲", original: "葬送のフリーレン", date: "2023-09-29", vote: 8.8, genres: ["动画", "奇幻"],
        country: "日本", runtime: 25, overview: "打倒魔王的旅程结束五十年后，长寿的精灵魔法使才开始想要了解人类。", seasons: [28, 10],
        director: "斋藤圭一郎"),
      .init(id: 87108, title: "切尔诺贝利", original: "Chernobyl", date: "2019-05-06", vote: 8.7, genres: ["剧情", "历史"],
        country: "英国", runtime: 65, overview: "爆炸发生之后，一位科学家和一位官员试图弄清楚谎言的代价。", seasons: [5], director: "约翰·瑞克"),
      .init(id: 100088, title: "最后生还者", original: "The Last of Us", date: "2023-01-15", vote: 8.6, genres: ["剧情", "冒险"],
        country: "美国", runtime: 59, overview: "文明崩塌二十年后，一名幸存者护送女孩穿越废墟般的国土。", seasons: [9, 7], director: "克雷格·麦辛"),
      .init(id: 94605, title: "双城之战", original: "Arcane", date: "2021-11-06", vote: 8.8, genres: ["动画", "动作"],
        country: "美国", runtime: 41, overview: "两座城市的矛盾日渐尖锐，一对姐妹站到了对立面。", seasons: [9, 9], director: "克里斯蒂安·林克"),
      .init(id: 37854, title: "海贼王", original: "ONE PIECE", date: "1999-10-20", vote: 8.7, genres: ["动画", "冒险"],
        country: "日本", runtime: 24, overview: "橡皮人少年出海寻找传说中的宝藏，路上结识了一群同伴。",
        seasons: [61, 16, 14, 39, 13, 52, 33, 35, 73, 45, 26, 14, 101, 58, 62, 50, 56, 55, 74, 14, 194, 60], director: "宇田钢之介"),
      .init(id: 125988, title: "羊毛战记", original: "Silo", date: "2023-05-04", vote: 8.2, genres: ["科幻", "悬疑"],
        country: "美国", runtime: 52, overview: "一万人住在地下筒仓里，没有人知道是谁建了它，也没有人知道外面是什么样子。", seasons: [10, 10],
        director: "格拉汉姆·尤斯特"),
      .init(id: 136315, title: "熊家餐馆", original: "The Bear", date: "2022-06-23", vote: 8.2, genres: ["喜剧", "剧情"],
        country: "美国", runtime: 34, overview: "名厨回到家乡，接手哥哥留下的一间快要倒闭的三明治店。", seasons: [8, 10, 10],
        director: "克里斯托弗·斯托勒"),
      .init(id: 220_102, title: "繁花", original: "繁花", date: "2023-12-27", vote: 7.9, genres: ["剧情"], country: "中国",
        runtime: 46, overview: "九十年代的上海，一个年轻人在股市和外贸的浪潮里起落。", seasons: [30], director: "王家卫"),
    ]

    static let people: [UIPreviewPerson] = [
      .init(id: 1_190_668, name: "提莫西·查拉梅", original: "Timothée Chalamet", role: "保罗·厄崔迪"),
      .init(id: 505_710, name: "赞达亚", original: "Zendaya", role: "契妮"),
      .init(id: 933_238, name: "丽贝卡·弗格森", original: "Rebecca Ferguson", role: "杰西卡夫人"),
      .init(id: 3810, name: "哈维尔·巴登", original: "Javier Bardem", role: "斯第尔格"),
      .init(id: 16_851, name: "乔什·布洛林", original: "Josh Brolin", role: "哥尼·哈莱克"),
      .init(id: 86_653, name: "奥斯汀·巴特勒", original: "Austin Butler", role: "菲德-罗萨·哈克南"),
      .init(id: 1_373_737, name: "弗洛伦丝·皮尤", original: "Florence Pugh", role: "伊如兰公主"),
      .init(id: 543_530, name: "戴夫·巴蒂斯塔", original: "Dave Bautista", role: "拉班"),
      .init(id: 4690, name: "克里斯托弗·沃肯", original: "Christopher Walken", role: "帕迪沙皇帝"),
      .init(id: 1639, name: "蕾雅·赛杜", original: "Léa Seydoux", role: "玛戈·芬林夫人"),
      .init(id: 1640, name: "斯特兰·斯卡斯加德", original: "Stellan Skarsgård", role: "弗拉基米尔·哈克南男爵"),
      .init(id: 44_079, name: "夏洛特·兰普林", original: "Charlotte Rampling", role: "圣母莫希阿姆"),
      .init(id: 137_427, name: "丹尼斯·维伦纽瓦", original: "Denis Villeneuve", role: "导演"),
      .init(id: 947, name: "汉斯·季默", original: "Hans Zimmer", role: "配乐"),
    ]

    /// 正在更新的季：哪一集在离今天几天时播出，其余每周一集。订阅日历、分集列表和媒体服务器里的集都按它算。
    private static let airing: [Int: (season: Int, episode: Int, day: Int)] = [
      209867: (2, 7, 0), 125988: (2, 5, 0), 95396: (2, 10, 4), 100088: (2, 1, 3), 37854: (22, 59, 2), 94605: (2, 9, -3),
    ]

    /// 离今天几天播出；早就播完的季为 nil。
    static func airingDay(_ id: Int, _ season: Int, _ episode: Int) -> Int? {
      guard let plan = airing[id], plan.season == season else { return nil }
      return plan.day + (episode - plan.episode) * 7
    }

    static func airDate(_ title: UIPreviewTitle, _ season: Int, _ episode: Int) -> String {
      airingDay(title.id, season, episode).map(day) ?? "\(title.seasonYear(season))\(title.date.dropFirst(4))"
    }

    static func person(named name: String) -> UIPreviewPerson? { people.first { $0.name == name } }

    static let episodeNames = [
      "关于地狱的好消息", "半环", "永恒", "你是你自己", "光学与设计的阴险野蛮", "捉迷藏", "蔑视的爵士乐", "合适的人选", "我们之所以是我们",
      "冷港", "漫长的一天", "没有寄出的信",
    ]

    /// 相对今天的日期，日历、历史和活动记录才总是新的。
    static func day(_ offset: Int) -> String { stamp(hours: Double(offset) * 24, format: "yyyy-MM-dd") }
    static func time(hoursAgo: Double) -> String { stamp(hours: -hoursAgo, format: "yyyy-MM-dd HH:mm:ss") }
    static func iso(hoursAgo: Double) -> String {
      Date(timeIntervalSinceNow: -hoursAgo * 3600).formatted(.iso8601)
    }

    private static func stamp(hours: Double, format: String) -> String {
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.dateFormat = format
      return formatter.string(from: Date(timeIntervalSinceNow: hours * 3600))
    }
  }
#endif
