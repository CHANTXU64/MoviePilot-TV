import Foundation

// 媒体库页浏览各台媒体服务器上的库：库列表、库里的条目、筛选项和浏览条件。

/// 媒体服务器上的一个库。
/// 回包里的 `server` 是适配器类型名，不是 MoviePilot 里的配置名，所以不解码；配置名用发请求时的那个（见 `MediaLibrary`）。
nonisolated struct MediaServerLibrary: Decodable, Hashable, Sendable {
  enum IndexState: String, Decodable, Sendable {
    case indexing, offline

    var label: String {
      switch self {
      case .indexing: "正在建立索引"
      case .offline: "目录离线"
      }
    }

    var episodeMessage: String {
      switch self {
      case .indexing: "本地媒体库正在建立索引，请稍后重新核对"
      case .offline: "本地媒体库目录离线，请在目录恢复后重新核对"
      }
    }
  }

  enum Kind: Hashable, Sendable {
    case movie, series, collection, mixed
  }

  let id: String
  let name: String
  let storageHints: [DiscPath]
  /// MoviePilot 的媒体类型文字：电影、电视剧、合集、音乐、未知。
  let type: String?
  private let reportedCount: Int?
  fileprivate(set) var includesVideos = false
  // MoviePilot 的数量只统计电影和剧集，包含独立视频的库按实际浏览结果判断是否为空。
  var itemCount: Int? { includesVideos ? nil : reportedCount }
  let indexState: IndexState?
  let serverType: MediaServerType?
  let serverID: String?
  let link: String?
  /// 库封面。Plex 和飞牛没有封面，只给 `posters`。
  let image: String?
  let posters: [String]
  let useCookies: Bool
  /// 能单独浏览这个库。绿联用「内部」方式连接时，后端的浏览接口不区分库，每个库读到的都是同一批内容；
  /// 这种方式的库没有 `item_id`，「媒体库服务」方式的都有。
  let canBrowse: Bool

  /// 音乐库不在这里浏览，为 nil。
  var kind: Kind? {
    switch type {
    case "电影": .movie
    case "电视剧": .series
    case "合集": .collection
    case "音乐": nil
    default: .mixed
    }
  }

  /// 首页「我的收藏」卡片：和普通库一起排序、开关，但服务器上没有这个库。
  let isFavorites: Bool

  static let favorites = MediaServerLibrary()

  private init() {
    id = "favorites"
    name = "我的收藏"
    storageHints = []
    type = nil
    reportedCount = nil
    indexState = nil
    serverType = nil
    serverID = nil
    link = nil
    image = nil
    posters = []
    useCookies = false
    canBrowse = false
    isFavorites = true
  }

  private enum CodingKeys: String, CodingKey {
    case id, name, path, type, item_count, index_state, server_type, server_id, item_id, link, image, image_list, use_cookies
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(FlexibleString.self, forKey: .id).value
    guard !id.isEmpty else {
      throw DecodingError.dataCorruptedError(forKey: .id, in: container, debugDescription: "媒体库编号为空")
    }
    name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
    type = try container.decodeIfPresent(String.self, forKey: .type)
    let paths = (try? container.decode([String?].self, forKey: .path)) ?? [try? container.decode(String.self, forKey: .path)]
    storageHints = paths.compactMap(DiscPath.init)
    reportedCount = try? container.decodeIfPresent(Int.self, forKey: .item_count)
    serverType = try container.decodeIfPresent(MediaServerType.self, forKey: .server_type)
      .map { MediaServerType(rawValue: $0.rawValue.lowercased()) }
    // 有的响应省略服务器类型，由请求所属的服务器判定。明确为外部库时忽略同名字段。
    indexState = serverType == nil || serverType == .local
      ? try? container.decode(IndexState.self, forKey: .index_state) : nil
    serverID = try container.decodeIfPresent(FlexibleString.self, forKey: .server_id)?.value
    link = try? container.decodeIfPresent(String.self, forKey: .link)
    image = (try? container.decodeIfPresent(String.self, forKey: .image))?.nilIfBlank
    posters = ((try? container.decodeIfPresent([String?].self, forKey: .image_list)) ?? [])
      .compactMap { $0?.nilIfBlank }
    useCookies = (try? container.decodeIfPresent(FlexibleBool.self, forKey: .use_cookies))?.value ?? false
    let itemID = (try? container.decodeIfPresent(FlexibleString.self, forKey: .item_id))?.value.nilIfBlank
    canBrowse = serverType != .ugreen || itemID != nil
    isFavorites = false
  }
}

/// 一台要浏览的媒体服务器。同名配置改指别的服务器后 `destination` 会变，库和条目编号都不能混用。
nonisolated struct MediaLibraryServer: Hashable, Sendable {
  /// MoviePilot 里的配置名，请求都用它。
  let name: String
  let destination: PlaybackServer.Destination
}

/// 媒体库页上的一个库：哪台服务器上的哪个库。
nonisolated struct MediaLibrary: Identifiable, Hashable, Sendable {
  let server: MediaLibraryServer
  let info: MediaServerLibrary

  /// 设置里的开关、顺序和浏览条件都按它保存。
  // 收藏卡片的偏好键固定，切换或重排服务器不改变开关和位置。
  var id: String { "\(isFavorites ? PlaybackServer.localName : server.name)|\(info.id)" }
  var name: String { info.name.nilIfBlank ?? "未命名的媒体库" }
  var isFavorites: Bool { info.isFavorites }
  var indexState: MediaServerLibrary.IndexState? {
    server.name == PlaybackServer.localName && !isFavorites ? info.indexState : nil
  }
  /// 首页那一行的标题。库名以英文或数字开头时隔一个空格。
  var latestTitle: String { name.first?.isASCII == true ? "最新 \(name)" : "最新\(name)" }

  func includingIndependentVideos(_ enabled: Bool) -> Self {
    var updated = info
    updated.includesVideos = enabled && info.kind == .mixed && !isFavorites
      && (info.serverType == .emby || info.serverType == .jellyfin)
    return Self(server: server, info: updated)
  }

  /// 飞牛的浏览接口不支持搜索、排序和筛选。
  var supportsFiltering: Bool { info.serverType != .trimemedia }

  /// 飞牛和 Vyo 只能按页码读，后端用「起点 ÷ 每页条数」算页码：起点不是每页条数的整数倍时，读到的是另一段。
  var readsWholePages: Bool { info.serverType == .trimemedia || info.serverType == .vyo }

  func countText(_ count: Int) -> String {
    "\(count.formatted()) \(info.kind == .collection ? "个合集" : "部")"
  }

  /// 只取影片本身，不把季、集和音乐混进海报墙。飞牛带上这个参数会把全部条目滤掉，只能取回来再挑。
  var itemTypes: String? {
    guard info.serverType != .trimemedia else { return nil }
    return switch info.kind {
    case .movie: "Movie"
    case .series: "Series"
    case .collection: "BoxSet"
    case .mixed, nil: info.includesVideos ? "Movie,Series,Video" : "Movie,Series"
    }
  }
}

/// 浏览媒体库得到的一个条目，只解码海报墙要用的字段。
nonisolated struct MediaServerBrowseItem: Decodable, Equatable, Sendable {
  let itemID: String
  let itemType: String?
  let isExtra: Bool
  let mediaType: String?
  let serverType: MediaServerType?
  let title: String
  let seriesName: String?
  let seriesID: String?
  let seasonNumber, episodeNumber: Int?
  let year: String?
  let poster: String?
  let playedFlag: Bool?
  var played: Bool { playedFlag == true }
  let unplayedCount: Int?
  let favorite: Bool?
  let server: String?
  let useCookies: Bool

  private enum CodingKeys: String, CodingKey {
    case server, favorite, item_id, item_type, media_type, server_type, title, series_name, year, poster, played, unplayed_count,
      use_cookies, series_id, season_number, episode_number, thumb, backdrop, extra_type, ExtraType
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    server = try container.decodeIfPresent(String.self, forKey: .server)?.nilIfBlank
    favorite = try? container.decodeIfPresent(Bool.self, forKey: .favorite)
    itemID = try container.decode(FlexibleString.self, forKey: .item_id).value
    guard !itemID.isEmpty else {
      throw DecodingError.dataCorruptedError(forKey: .item_id, in: container, debugDescription: "条目编号为空")
    }
    itemType = try container.decodeIfPresent(String.self, forKey: .item_type)
    mediaType = try container.decodeIfPresent(String.self, forKey: .media_type)
    serverType = try container.decodeIfPresent(MediaServerType.self, forKey: .server_type)
      .map { MediaServerType(rawValue: $0.rawValue.lowercased()) }
    title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
    seriesName = try? container.decodeIfPresent(String.self, forKey: .series_name)
    seriesID = try? container.decodeIfPresent(FlexibleString.self, forKey: .series_id)?.value.nilIfBlank
    seasonNumber = try? container.decodeIfPresent(Int.self, forKey: .season_number)
    episodeNumber = try? container.decodeIfPresent(Int.self, forKey: .episode_number)
    year = try container.decodeIfPresent(FlexibleString.self, forKey: .year)?.value.nilIfBlank
    isExtra = [CodingKeys.extra_type, .ExtraType].contains {
      (try? container.decode(String.self, forKey: $0))?.nilIfBlank != nil
    }
    let images: [CodingKeys] = itemType?.lowercased() == "video" ? [.poster, .thumb, .backdrop] : [.poster]
    poster = images.lazy.compactMap { (try? container.decode(String.self, forKey: $0))?.nilIfBlank }.first
    // 观看状态只用来画角标，给不出时不画。
    playedFlag = (try? container.decodeIfPresent(FlexibleBool.self, forKey: .played))?.value
    unplayedCount = try? container.decodeIfPresent(Int.self, forKey: .unplayed_count)
    useCookies = (try? container.decodeIfPresent(FlexibleBool.self, forKey: .use_cookies))?.value ?? false
  }

  static let playedText = "已看"

  var watchText: String? { Self.watchText(played: played, unplayedCount: unplayedCount) }

  static func watchText(played: Bool, unplayedCount: Int?) -> String? {
    if played { return playedText }
    guard let unplayedCount, unplayedCount > 0 else { return nil }
    return "\(unplayedCount) 集未看"
  }
}

/// 名称索引按 MP 的拼音和原始分页位置生成。跳转时还要复核条目编号。
nonisolated struct MediaLibraryNameIndex: Decodable, Sendable {
  static let minimumVersion = "v3.3.6"
  static let letters = "#ABCDEFGHIJKLMNOPQRSTUVWXYZ".map(String.init)

  struct Entry: Decodable, Identifiable, Sendable, Equatable {
    let letter: String
    let offset: Int
    let itemID: String
    var id: String { letter }

    private enum CodingKeys: String, CodingKey { case letter, offset, itemID = "item_id" }
  }

  let entries: [Entry]

  private enum CodingKeys: String, CodingKey { case entries }

  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    let rows = try LossyDecodable<Entry>.decodeArray(in: fields, forKey: .entries)
    var seen = Set<String>()
    entries = rows.filter { entry in
      Self.letters.contains(entry.letter)
        && entry.itemID.nilIfBlank != nil && entry.offset >= 0 && entry.offset <= Int.max - 100
        && seen.insert(entry.letter).inserted
    }
  }
}

/// 浏览媒体库的一页。
nonisolated struct MediaServerBrowsePage: Decodable, Sendable {
  let items: [MediaServerBrowseItem]
  let hasMore: Bool
  /// 下一页从哪里开始；这一页有条目被服务端去掉时，不等于起点加每页条数。
  let nextStartIndex: Int?

  private enum CodingKeys: String, CodingKey { case items, has_more, next_start_index }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    items = try LossyDecodable<MediaServerBrowseItem>.decodeArray(in: container, forKey: .items)
    hasMore = try container.decodeIfPresent(Bool.self, forKey: .has_more) ?? false
    nextStartIndex = try container.decodeIfPresent(Int.self, forKey: .next_start_index)
  }
}

/// 一个库能用的风格和年份。服务器读不到时 MoviePilot 也回空列表。
nonisolated struct MediaServerFilterOptions: Decodable, Equatable, Sendable {
  var genres: [String] = []
  var years: [Int] = []

  init() {}

  private enum CodingKeys: String, CodingKey { case genres, years }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    genres = try container.decodeIfPresent([String].self, forKey: .genres) ?? []
    years = try container.decodeIfPresent([Int].self, forKey: .years) ?? []
  }
}

/// 一个库的排序和筛选，每个库各记一份。搜索词不保存。
nonisolated struct MediaLibraryBrowseOptions: Codable, Hashable, Sendable {
  enum Sort: String, Codable, CaseIterable, Sendable {
    case dateAdded = "date_created"
    case releaseDate = "premiere_date"
    case rating
    case name

    var title: String {
      switch self {
      case .dateAdded: "最近添加"
      case .releaseDate: "上映日期"
      case .rating: "评分"
      case .name: "名称"
      }
    }

    /// 名称从 A 开始，其余从最新、最高开始。
    var defaultAscending: Bool { self == .name }
  }

  enum WatchState: String, Codable, CaseIterable, Sendable {
    case unplayed, played

    var title: String { self == .played ? "已看" : "未看" }
  }

  private(set) var sort: Sort = .dateAdded
  var isAscending = false
  var genre: String?
  var year: Int?
  var watchState: WatchState?

  var hasFilter: Bool { genre != nil || year != nil || watchState != nil }

  /// 换排序字段时方向跟着换成这个字段的默认方向。
  mutating func select(_ sort: Sort) {
    guard self.sort != sort else { return }
    self.sort = sort
    isAscending = sort.defaultAscending
  }
}

/// 一次浏览请求。
nonisolated struct MediaServerBrowseQuery: Hashable, Sendable {
  let server: MediaLibraryServer
  let libraryID: String
  /// 合集编号；有值时只取合集里的内容。
  var parentID: String?
  var itemTypes: String?
  var options = MediaLibraryBrowseOptions()
  var keyword: String?
  var startIndex = 0
  var limit: Int

  var params: [String: String?] {
    var params: [String: String?] = [
      "server": server.name, "library_id": libraryID,
      "sort_by": options.sort.rawValue, "sort_order": options.isAscending ? "asc" : "desc",
      "start_index": String(startIndex), "limit": String(limit),
    ]
    params["parent_id"] = parentID
    params["item_type"] = itemTypes
    params["genre"] = options.genre
    params["year"] = options.year.map(String.init)
    params["played_filter"] = options.watchState?.rawValue
    params["keyword"] = keyword
    return params
  }

  func indexParams(refresh: Bool) -> [String: String?] {
    var result = params
    for key in ["sort_by", "start_index", "limit", "parent_id"] { result.removeValue(forKey: key) }
    if refresh { result["refresh"] = "true" }
    return result
  }
}

/// 浏览页显示哪个库；给了合集时显示这个库里的一个合集。
nonisolated struct MediaLibraryBrowseRequest: Hashable, Sendable {
  let library: MediaLibrary
  let collectionID: String?

  init(library: MediaLibrary) {
    self.library = library
    collectionID = nil
  }

  init(library: MediaLibrary, collection: MediaServerPlayItem) {
    self.library = library
    collectionID = collection.item_id?.value
  }
}

extension MediaServerPlayItem {
  /// 飞牛的 Video 按电影处理。其他服务器保留原始类型，由所在库决定是否接收。
  nonisolated static func libraryItemType(_ raw: String?, server: MediaServerType?) -> String? {
    raw?.lowercased() == "video" && server == .trimemedia ? "Movie" : raw
  }

  /// 库里的条目按首页卡片的同一种条目处理，按下、跳转和补图共用一套规则。浏览接口不给服务器编号和链接，
  /// 用所在库的；条目编号同时当 `raw_id`，Plex 的条目深链要靠它。认不出的类型（文件夹、音乐）返回 nil。
  init?(_ item: MediaServerBrowseItem, in library: MediaServerLibrary) {
    var title = item.title
    var year = item.year
    let serverType = item.serverType ?? library.serverType
    let itemType = Self.libraryItemType(item.itemType, server: serverType)
    let mediaType: String
    switch itemType?.lowercased() {
    case "video":
      guard library.includesVideos, serverType == library.serverType, !item.isExtra else { return nil }
      mediaType = "视频"
    case "movie":
      mediaType = "电影"
    case "series", "show":
      mediaType = "电视剧"
    case "boxset":
      mediaType = "合集"
    case "season", "episode":
      title = item.seriesName?.nilIfBlank ?? item.title
      // 给的是这一季、这一集的年份，不能当成剧的首播年份去识别。
      year = nil
      mediaType = "电视剧"
    default: return nil
    }
    self.init(
      id: item.itemID, title: title, subtitle: year,
      type: mediaType, image: item.poster, link: library.link,
      use_cookies: FlexibleBool(item.useCookies), server_type: serverType,
      item_id: FlexibleString(item.itemID), item_type: itemType,
      server_id: library.serverID.map { FlexibleString($0) }, watchText: item.watchText,
      favorite: item.favorite, year: year, server: item.server)
    played = item.playedFlag
    if playbackKind == .season || playbackKind == .episode {
      needsSeriesTitle = item.seriesName?.nilIfBlank == nil
      browseSeriesID = item.seriesID
      browseSeason = item.seasonNumber
      if playbackKind == .episode { browseEpisode = item.episodeNumber }
    }
  }

  var isCollection: Bool { item_type?.lowercased() == "boxset" }

  /// 按编号去重，保留先出现的。
  static func unique(_ items: [MediaServerPlayItem]) -> [MediaServerPlayItem] {
    var seen = Set<String>()
    return items.filter { seen.insert($0.id).inserted }
  }
}
