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
    var director = ""

    var cast: [UIPreviewPerson] { UIPreviewLibrary.casts[id] ?? [] }
    var crew: [UIPreviewPerson] { UIPreviewLibrary.directors.filter { $0.name == director } }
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
    static let byID = Dictionary(uniqueKeysWithValues: (all + shelvedMovies + shelvedShows).map { ($0.id, $0) })
    static let all = movies + shows

    static let movies: [UIPreviewTitle] = [
      .init(id: 693134, title: "沙丘2", original: "Dune: Part Two", date: "2024-02-27", vote: 8.2,
        genres: ["科幻", "冒险"], country: "美国", runtime: 167,
        overview: "家族覆灭之后，保罗在沙漠深处与弗雷曼人结盟。他学会骑乘沙虫，也学会用他们的语言谈论复仇。随着预言一步步应验，他必须在所爱之人与整个宇宙的命运之间作出选择，并设法阻止只有他自己才能预见的可怕未来。",
        collection: 726871, director: "丹尼斯·维伦纽瓦"),
      .init(id: 438631, title: "沙丘", original: "Dune", date: "2021-09-15", vote: 7.8, genres: ["科幻", "冒险"],
        country: "美国", runtime: 155, overview: "年轻的贵族继承人随家族前往宇宙中最危险的星球，那里出产驱动整个文明的香料。",
        collection: 726871, director: "丹尼斯·维伦纽瓦"),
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
      // 还没上映，日期跟着今天走。
      .init(id: 806704, title: "新蝙蝠侠2", original: "The Batman Part II", date: day(18), vote: 0, genres: ["动作", "犯罪"], country: "美国",
        runtime: 0, overview: "入冬以后，城市里接连出事，蒙面的侦探又接到一桩旧案。", director: "马特·里夫斯"),
    ]

    /// 只在媒体库里翻得到的片子，凑够往下翻和按首字母跳的内容。
    static let shelvedMovies = [
      shelved(278, "肖申克的救赎", "The Shawshank Redemption", 1994, 142, 8.7),
      shelved(238, "教父", "The Godfather", 1972, 175, 8.7),
      shelved(680, "低俗小说", "Pulp Fiction", 1994, 154, 8.5),
      shelved(550, "搏击俱乐部", "Fight Club", 1999, 139, 8.4),
      shelved(13, "阿甘正传", "Forrest Gump", 1994, 142, 8.5),
      shelved(603, "黑客帝国", "The Matrix", 1999, 136, 8.2),
      shelved(8392, "龙猫", "となりのトトロ", 1988, 86, 8.1),
      shelved(128, "幽灵公主", "もののけ姫", 1997, 134, 8.3),
      shelved(4935, "哈尔的移动城堡", "ハウルの動く城", 2004, 119, 8.4),
      shelved(194, "天使爱美丽", "Le Fabuleux Destin d'Amélie Poulain", 2001, 122, 7.9),
      shelved(313369, "爱乐之城", "La La Land", 2016, 129, 7.9),
      shelved(244786, "爆裂鼓手", "Whiplash", 2014, 107, 8.4),
      shelved(120467, "布达佩斯大饭店", "The Grand Budapest Hotel", 2014, 100, 8.0),
      shelved(329865, "降临", "Arrival", 2016, 116, 7.6),
      shelved(335984, "银翼杀手2049", "Blade Runner 2049", 2017, 164, 7.6),
      shelved(37165, "楚门的世界", "The Truman Show", 1998, 103, 8.1),
      shelved(597, "泰坦尼克号", "Titanic", 1997, 194, 7.9),
      shelved(51533, "让子弹飞", "让子弹飞", 2010, 132, 7.5),
      shelved(843, "花样年华", "花樣年華", 2000, 99, 8.1),
      shelved(11104, "重庆森林", "重慶森林", 1994, 103, 8.0),
      shelved(146, "卧虎藏龙", "臥虎藏龍", 2000, 120, 7.4),
      shelved(25538, "一一", "一一", 2000, 173, 7.9),
      shelved(354912, "寻梦环游记", "Coco", 2017, 105, 8.2),
      shelved(10681, "机器人总动员", "WALL·E", 2008, 98, 8.1),
      shelved(862, "玩具总动员", "Toy Story", 1995, 81, 8.0),
      shelved(269149, "疯狂动物城", "Zootopia", 2016, 109, 7.7),
      shelved(324857, "蜘蛛侠：平行宇宙", "Spider-Man: Into the Spider-Verse", 2018, 117, 8.4),
      shelved(582, "窃听风暴", "Das Leben der Anderen", 2006, 137, 8.0),
      shelved(10775, "无间道", "無間道", 2002, 101, 7.8),
      shelved(372058, "你的名字。", "君の名は。", 2016, 106, 8.5),
      shelved(637, "美丽人生", "La vita è bella", 1997, 116, 8.4),
      shelved(374720, "敦刻尔克", "Dunkirk", 2017, 107, 7.5),
      shelved(585, "怪兽电力公司", "Monsters, Inc.", 2001, 92, 7.8),
      shelved(14160, "飞屋环游记", "Up", 2009, 96, 8.0),
    ]

    static let shelvedShows = [
      shelved(1399, "权力的游戏", "Game of Thrones", 2011, 55, 8.5, seasons: [10, 10, 10, 10, 10, 10, 7, 6]),
      shelved(42009, "黑镜", "Black Mirror", 2011, 60, 8.3, seasons: [3, 4, 6, 6, 3, 5]),
      shelved(19885, "神探夏洛克", "Sherlock", 2010, 90, 8.5, seasons: [3, 3, 3, 4]),
      shelved(1668, "老友记", "Friends", 1994, 25, 8.4, seasons: [24, 24, 25, 24, 24, 25, 24, 24, 24, 18]),
      shelved(1429, "进击的巨人", "進撃の巨人", 2013, 24, 8.7, seasons: [25, 12, 22, 28], genre: "动画"),
      shelved(85937, "鬼灭之刃", "鬼滅の刃", 2019, 24, 8.6, seasons: [26, 18, 11, 8], genre: "动画"),
      shelved(95479, "咒术回战", "呪術廻戦", 2020, 24, 8.6, seasons: [24, 23], genre: "动画"),
      shelved(120089, "间谍过家家", "SPY×FAMILY", 2022, 24, 8.6, seasons: [25, 12], genre: "动画"),
    ]

    private static func shelved(
      _ id: Int, _ title: String, _ original: String, _ year: Int, _ runtime: Int, _ vote: Double, seasons: [Int] = [], genre: String = "剧情"
    ) -> UIPreviewTitle {
      .init(id: id, title: title, original: original, date: "\(year)-01-01", vote: vote, genres: [genre], country: "美国", runtime: runtime, overview: "",
        seasons: seasons)
    }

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
      // 第三季刚公布，只知道有第一集。
      .init(id: 119051, title: "星期三", original: "Wednesday", date: "2022-11-23", vote: 8.4, genres: ["喜剧", "奇幻"], country: "美国",
        runtime: 50, overview: "性格古怪的女孩转学到一所收留怪人的学校，发现镇上的命案和自己家有关。", seasons: [8, 8, 1], director: "蒂姆·波顿"),
    ]

    // MARK: - 入库和看到哪里

    /// 已经入库的片子。订阅、下载、整理记录和媒体服务器都照这里写：下载中的不在里面，整理成功的都在。
    static let inLibrary = Set([
      693134, 438631, 872585, 129, 496243, 10997, 842675, 95396, 126308, 204541, 209867, 87108, 37854, 125988, 136315, 94605, 100088,
    ] + (shelvedMovies + shelvedShows).map(\.id))

    /// 最后一季还没齐的剧：那一季入库了前几集。其余的季都是齐的。
    private static let lastSeason = [95396: 8, 126308: 7, 209867: 5, 37854: 57, 125988: 3, 136315: 3, 94605: 6, 100088: 0]

    /// 一季入库了前几集，没入库是 0。
    static func episodesInLibrary(_ title: UIPreviewTitle, season: Int) -> Int {
      guard inLibrary.contains(title.id), title.seasons.indices.contains(season - 1) else { return 0 }
      let count = title.seasons[season - 1]
      return season == title.seasons.count ? lastSeason[title.id] ?? count : count
    }

    /// 看到一半的电影，和正在看的剧看到了哪一集（之前的都看过）。
    static let watchingMovies: Set<Int> = [693134, 496243]
    static let watching: [Int: (season: Int, episode: Int)] = [95396: (2, 7), 126308: (1, 7), 37854: (21, 188)]
    /// 入库的都看完了。
    static let watched: Set<Int> = [129, 10997, 87108, 100088, 278, 13, 603, 8392, 37165, 51533, 146, 354912, 1668, 95479]

    static func isWatched(_ title: UIPreviewTitle, _ season: Int, _ episode: Int) -> Bool {
      watched.contains(title.id) || watching[title.id].map { (season, episode) < ($0.season, $0.episode) } == true
    }

    static func unwatchedEpisodes(_ title: UIPreviewTitle) -> Int {
      title.seasons.indices.reduce(0) { sum, index in
        sum + (0..<episodesInLibrary(title, season: index + 1)).count { !isWatched(title, index + 1, $0 + 1) }
      }
    }

    // MARK: - 演职员

    /// 演过两部的人只算一个。
    static let people = (casts.sorted { $0.key > $1.key }.flatMap(\.value) + directors).reduce(into: [UIPreviewPerson]()) { people, person in
      if !people.contains(where: { $0.id == person.id }) { people.append(person) }
    }

    private static func actor(_ id: Int, _ name: String, _ original: String, _ role: String) -> UIPreviewPerson {
      .init(id: id, name: name, original: original, role: role)
    }

    static let directors = Set(all.map(\.director)).subtracting([""]).sorted().enumerated().map { index, name in
      name == "丹尼斯·维伦纽瓦" ? actor(137_427, name, "Denis Villeneuve", "导演") : actor(910_000 + index, name, name, "导演")
    }

    /// 头像画成长发的，其余画成短发。2 是「妈妈」的账号。
    static let women: Set<Int> = [
      2, 505_710, 933_238, 1_373_737, 1639, 44_079, 900_102, 900_103, 900_104, 900_201, 900_203, 900_206, 900_302, 900_306, 900_403, 900_407,
      900_501, 900_503, 900_505, 900_701, 900_702, 900_801, 900_803, 900_806,
    ]

    private static let dune = [
      actor(1_190_668, "提莫西·查拉梅", "Timothée Chalamet", "保罗·厄崔迪"), actor(505_710, "赞达亚", "Zendaya", "契妮"),
      actor(933_238, "丽贝卡·弗格森", "Rebecca Ferguson", "杰西卡夫人"), actor(3810, "哈维尔·巴登", "Javier Bardem", "斯第尔格"),
      actor(16_851, "乔什·布洛林", "Josh Brolin", "哥尼·哈莱克"), actor(86_653, "奥斯汀·巴特勒", "Austin Butler", "菲德-罗萨·哈克南"),
      actor(1_373_737, "弗洛伦丝·皮尤", "Florence Pugh", "伊如兰公主"), actor(543_530, "戴夫·巴蒂斯塔", "Dave Bautista", "拉班"),
      actor(4690, "克里斯托弗·沃肯", "Christopher Walken", "帕迪沙皇帝"), actor(1639, "蕾雅·赛杜", "Léa Seydoux", "玛戈·芬林夫人"),
      actor(1640, "斯特兰·斯卡斯加德", "Stellan Skarsgård", "弗拉基米尔·哈克南男爵"), actor(44_079, "夏洛特·兰普林", "Charlotte Rampling", "圣母莫希阿姆"),
    ]

    /// 常打开的几部各有演员表，其余的片子不列演员。编号除《沙丘》外只求不重复。
    static let casts: [Int: [UIPreviewPerson]] = [
      693134: dune, 438631: dune.filter { ![86_653, 1_373_737, 4690, 1639].contains($0.id) },
      157336: [
        actor(900_101, "马修·麦康纳", "Matthew McConaughey", "库珀"), actor(900_102, "安妮·海瑟薇", "Anne Hathaway", "布兰德"),
        actor(900_103, "杰西卡·查斯坦", "Jessica Chastain", "墨菲"), actor(900_104, "麦肯吉·弗依", "Mackenzie Foy", "少年墨菲"),
        actor(900_105, "迈克尔·凯恩", "Michael Caine", "布兰德教授"), actor(900_106, "卡西·阿弗莱克", "Casey Affleck", "汤姆"),
        actor(900_107, "马特·达蒙", "Matt Damon", "曼恩博士"), actor(1_190_668, "提莫西·查拉梅", "Timothée Chalamet", "少年汤姆"),
      ],
      129: [
        actor(900_201, "柊瑠美", "柊瑠美", "荻野千寻"), actor(900_202, "入野自由", "入野自由", "白龙"),
        actor(900_203, "夏木真理", "夏木マリ", "汤婆婆／钱婆婆"), actor(900_204, "菅原文太", "菅原文太", "锅炉爷爷"),
        actor(900_205, "内藤刚志", "内藤剛志", "父亲"), actor(900_206, "泽口靖子", "沢口靖子", "母亲"),
        actor(900_207, "神木隆之介", "神木隆之介", "坊宝宝"),
      ],
      95396: [
        actor(900_301, "亚当·斯科特", "Adam Scott", "马克"), actor(900_302, "布丽特·洛厄", "Britt Lower", "海莉"),
        actor(900_303, "扎克·彻里", "Zach Cherry", "迪伦"), actor(900_304, "约翰·特托罗", "John Turturro", "欧文"),
        actor(900_305, "特拉梅尔·蒂尔曼", "Tramell Tillman", "米尔奇克"), actor(900_306, "帕特里夏·阿奎特", "Patricia Arquette", "科贝尔"),
        actor(4690, "克里斯托弗·沃肯", "Christopher Walken", "伯特"),
      ],
      126308: [
        actor(900_401, "真田广之", "真田広之", "吉井虎永"), actor(900_402, "科斯莫·贾维斯", "Cosmo Jarvis", "约翰·布莱克索恩"),
        actor(900_403, "泽井安娜", "Anna Sawai", "户田鞠子"), actor(900_404, "浅野忠信", "浅野忠信", "樫木薮重"),
        actor(900_405, "平岳大", "平岳大", "石堂和成"), actor(900_406, "西冈德马", "西岡徳馬", "户田广松"),
        actor(900_407, "二阶堂富美", "二階堂ふみ", "落叶夫人"),
      ],
      545611: [
        actor(900_501, "杨紫琼", "Michelle Yeoh", "秀莲"), actor(900_502, "关继威", "Ke Huy Quan", "威蒙德"),
        actor(900_503, "许玮伦", "Stephanie Hsu", "乔伊"), actor(900_504, "吴汉章", "James Hong", "公公"),
        actor(900_505, "杰米·李·柯蒂斯", "Jamie Lee Curtis", "迪尔德丽"),
      ],
      1_011_985: [
        actor(900_601, "彼得·塞勒斯", "Peter Sellers", "奇爱博士／总统"), actor(900_602, "乔治·C·斯科特", "George C. Scott", "特吉德森将军"),
        actor(900_603, "斯特林·海登", "Sterling Hayden", "里珀将军"), actor(900_604, "斯利姆·皮肯斯", "Slim Pickens", "康少校"),
      ],
      209867: [
        actor(900_701, "种崎敦美", "種﨑敦美", "芙莉莲"), actor(900_702, "市之濑加那", "市ノ瀬加那", "菲伦"),
        actor(900_703, "小林千晃", "小林千晃", "修塔尔克"), actor(900_704, "冈本信彦", "岡本信彦", "辛美尔"),
      ],
      37854: [
        actor(900_801, "田中真弓", "田中真弓", "蒙奇·D·路飞"), actor(900_802, "中井和哉", "中井和哉", "罗罗诺亚·索隆"),
        actor(900_803, "冈村明美", "岡村明美", "娜美"), actor(900_804, "山口胜平", "山口勝平", "乌索普"),
        actor(900_805, "平田广明", "平田広明", "山治"), actor(900_806, "大谷育江", "大谷育江", "乔巴"),
      ],
    ]

    // MARK: - 分集

    /// 正在更新的季：哪一集在离今天几天时播出，其余每周一集。订阅日历、分集列表和媒体服务器里的集都按它算。
    private static let airing: [Int: (season: Int, episode: Int, day: Int)] = [
      209867: (2, 7, 0), 125988: (2, 5, 0), 95396: (2, 10, 4), 100088: (2, 1, 3), 37854: (22, 59, 2), 94605: (2, 9, -3),
    ]

    /// 离今天几天播出；早就播完的季为 nil。
    static func airingDay(_ id: Int, _ season: Int, _ episode: Int) -> Int? {
      guard let plan = airing[id], plan.season == season else { return nil }
      return plan.day + (episode - plan.episode) * 7
    }

    /// 早就播完的季从首播那天起每周一集。
    static func airDate(_ title: UIPreviewTitle, _ season: Int, _ episode: Int) -> String {
      if let offset = airingDay(title.id, season, episode) { return day(offset) }
      let formatter = formatter("yyyy-MM-dd")
      let premiere = formatter.date(from: "\(title.seasonYear(season))\(title.date.dropFirst(4))")!
      return formatter.string(from: Calendar(identifier: .gregorian).date(byAdding: .day, value: (episode - 1) * 7, to: premiere)!)
    }

    static func episodeName(_ title: UIPreviewTitle, _ season: Int, _ episode: Int) -> String {
      let names = episodeNames[title.id]?[season] ?? []
      return names.indices.contains(episode - 1) ? names[episode - 1] : "第 \(episode) 集"
    }

    static func episodeOverview(_ episode: Int) -> String {
      let lines = [
        "一个意外的来客打乱了所有人的计划，留给他们的时间不多了。", "有人终于说出实情，也有人决定把秘密藏到最后。", "分头行动的几个人在同一个地方碰面，谁也没有先开口。",
        "旧的问题刚有了答案，新的麻烦又找上门来。", "一次看似平常的见面，让之前的约定全都作废。",
      ]
      return lines[episode % 5] + lines[(episode + 2) % 5] + lines[(episode + 4) % 5]
    }

    /// 有集名的季，其余的显示「第几集」。
    private static let episodeNames: [Int: [Int: [String]]] = [
      95396: [
        1: ["关于地狱的好消息", "半环", "永恒", "你是你自己", "光学与设计的阴险野蛮", "捉迷藏", "蔑视的爵士乐", "晚饭吃什么？", "我们之所以是我们"],
        2: ["你好，科贝尔女士", "再见，塞尔维格太太", "谁还活着？", "悲哀谷", "特洛伊的马", "阿提拉", "中阴", "甜蜜的硫酸", "下班之后", "冷港"],
      ],
      126308: [1: ["安针", "一仆二主", "明日复明日", "八重垣", "碎于拳", "柳世界的女人", "一炷香的时间", "生命的深渊", "赤天", "梦中之梦"]],
      125988: [2: ["工程师", "命令", "独自一人", "簧风琴", "下降", "路障", "潜水", "奎恩之书", "保障措施", "投身火海"]],
      100088: [2: ["未来的日子", "穿越山谷", "小径", "第一天", "感受她的爱", "代价", "交汇"]],
      94605: [2: ["沉重的王冠", "看着一切燃烧", "终于叫对了名字", "把小镇涂成蓝色", "水泡与岩床", "图案里藏着的讯息", "假装这是第一次", "杀戮是个循环", "指甲缝里的泥"]],
    ]

    /// 相对今天的日期，日历、历史和活动记录才总是新的。
    static func day(_ offset: Int) -> String { stamp(hours: Double(offset) * 24, format: "yyyy-MM-dd") }
    static func time(hoursAgo: Double) -> String { stamp(hours: -hoursAgo, format: "yyyy-MM-dd HH:mm:ss") }
    static func iso(hoursAgo: Double) -> String {
      Date(timeIntervalSinceNow: -hoursAgo * 3600).formatted(.iso8601)
    }

    private static func stamp(hours: Double, format: String) -> String {
      formatter(format).string(from: Date(timeIntervalSinceNow: hours * 3600))
    }

    private static func formatter(_ format: String) -> DateFormatter {
      let formatter = DateFormatter()
      formatter.locale = Locale(identifier: "en_US_POSIX")
      formatter.dateFormat = format
      return formatter
    }
  }
#endif
