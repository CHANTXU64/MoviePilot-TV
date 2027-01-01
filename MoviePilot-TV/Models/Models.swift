import Combine
import Foundation

// MARK: - 通知名常量

extension Notification.Name {
  /// 订阅状态变更通知（新增/删除/编辑订阅后发送，首页和预加载缓存监听刷新）
  static let subscriptionDidUpdate = Notification.Name("subscriptionDidUpdate")
  /// 用户在保存订阅期间返回，保存最终成功后显示一次成功提示
  static let subscriptionSaveDidComplete = Notification.Name("subscriptionSaveDidComplete")
  /// 名称识别跳过去后核对出认错，已记进反向缓存；object 是记下它的 `APIService`，
  /// 核对信息见 `NameRecognitionCheck(rejectionNotification:from:)`。
  /// 还拿着这个识别结果的预载任务和首页卡片据此丢掉它，下次按下时重新识别。
  static let nameRecognitionRejected = Notification.Name("nameRecognitionRejected")
  /// 试看的一集入库可以播放了，且当时没有页面在显示它；object 是所属的 APIService
  static let episodeTrialDidBecomeReady = Notification.Name("episodeTrialDidBecomeReady")
  static let episodeTrialTrackingStopped = Notification.Name("episodeTrialTrackingStopped")
  /// 会话登出通知（主动登出或自动重连失败后发送，用于清理会话相关缓存）
  static let sessionDidLogout = Notification.Name("sessionDidLogout")
  /// 同一会话反复遇到无法明确归类的认证挑战，提示用户下次操作时会自动重试
  static let authenticationNeedsAttention = Notification.Name("authenticationNeedsAttention")
  /// 自动恢复会话被服务器跳转拦截、已停止重试，提示用户检查服务器地址或反向代理，修好后下次操作会自动重试
  static let sessionRecoveryBlocked = Notification.Name("sessionRecoveryBlocked")
  /// 分页连续失败达到上限，交由全局通知提示用户自行重试
  static let paginatorDidReachErrorLimit = Notification.Name("paginatorDidReachErrorLimit")
  /// 当前服务器和用户的默认搜索来源或站点发生变化
  static let searchDefaultsDidChange = Notification.Name("searchDefaultsDidChange")
}

/// 包装类型，用于处理 API 响应中多种格式的布尔值
/// 从 Bool、Int 或 String 解码，始终编码为 Bool
nonisolated struct FlexibleBool: Codable, Hashable, Sendable {
  let value: Bool

  init(_ value: Bool) {
    self.value = value
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      throw DecodingError.valueNotFound(
        Bool.self,
        DecodingError.Context(
          codingPath: decoder.codingPath,
          debugDescription: "期望布尔值，但发现为 null。"
        )
      )
    } else if let boolValue = try? container.decode(Bool.self) {
      self.value = boolValue
    } else if let intValue = try? container.decode(Int.self) {
      self.value = intValue != 0
    } else if let stringValue = try? container.decode(String.self) {
      let lower = stringValue.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
      if lower == "true" || lower == "1" || lower == "yes" || lower == "on" {
        self.value = true
      } else if lower == "false" || lower == "0" || lower == "no" || lower == "off" {
        self.value = false
      } else if lower.isEmpty || lower == "null" || lower == "none" {
        self.value = false
      } else if let intValue = Int(lower) {
        self.value = intValue != 0
      } else {
        self.value = false
      }
    } else {
      self.value = false
    }
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(value)
  }
}

nonisolated private struct JSONCodingKey: CodingKey {
  let stringValue: String
  let intValue: Int? = nil

  init(_ stringValue: String) {
    self.stringValue = stringValue
  }

  init?(stringValue: String) {
    self.init(stringValue)
  }

  init?(intValue: Int) {
    return nil
  }
}


nonisolated struct RecommendSourceDescriptor: Codable, Hashable, Sendable {
  let name: String
  let api_path: String
  let type: String
}

/// 包装类型，用于处理 API 响应中可能是 String 或 Int 的字段，统一转为 String。
/// 常见于 Plex 服务器中 ID 可能为数字的情况。如果是 nil 则保持为 nil。
nonisolated struct FlexibleString: Codable, Hashable, ExpressibleByStringLiteral, Sendable {
  let value: String

  init(_ value: String) {
    self.value = value
  }

  init(stringLiteral value: String) {
    self.value = value
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      throw DecodingError.valueNotFound(
        String.self,
        DecodingError.Context(
          codingPath: decoder.codingPath,
          debugDescription: "期望字符串值，但发现为 null。"
        )
      )
    } else if let stringValue = try? container.decode(String.self) {
      self.value = stringValue
    } else if let intValue = try? container.decode(Int.self) {
      self.value = String(intValue)
    } else if let doubleValue = try? container.decode(Double.self) {
      self.value = String(doubleValue)
    } else {
      self.value = ""
    }
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    try container.encode(value)
  }
}

/// 媒体库统计概览
struct Statistic: Codable {
  /// 电影总数
  var movie_count: Int = 0
  /// 电视剧总数
  var tv_count: Int = 0
  /// 电视剧总集数
  var episode_count: Int?

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    // 属性 `= 0` 不会成为合成 Decodable 的缺键默认值；这里显式按 0 兜底，
    // 避免单个统计字段缺键/null 让 Dashboard 统计/存储/下载器三连取整批失败。
    movie_count = try container.decodeIfPresent(Int.self, forKey: .movie_count) ?? 0
    tv_count = try container.decodeIfPresent(Int.self, forKey: .tv_count) ?? 0
    episode_count = try container.decodeIfPresent(Int.self, forKey: .episode_count)
  }
}

/// 存储空间信息
struct Storage: Codable {
  /// 总空间
  let total_storage: Int
  /// 已使用空间
  let used_storage: Int

  var percent: Double {
    guard total_storage > 0 else { return 0.0 }
    return Double(used_storage) / Double(total_storage)
  }
}

/// 下载器全局速度状态
struct DownloaderInfo: Codable {
  /// 下载速度
  var download_speed: Int = 0
  /// 上传速度
  var upload_speed: Int = 0
  /// 下载量
  var download_size: Int = 0
  /// 上传量
  var upload_size: Int = 0
  /// 剩余空间
  var free_space: Int = 0

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    // 同 Statistic：无下载器/离线/旧版本响应可能缺字段，逐项按 0 兜底而非整批解码失败。
    download_speed = try container.decodeIfPresent(Int.self, forKey: .download_speed) ?? 0
    upload_speed = try container.decodeIfPresent(Int.self, forKey: .upload_speed) ?? 0
    download_size = try container.decodeIfPresent(Int.self, forKey: .download_size) ?? 0
    upload_size = try container.decodeIfPresent(Int.self, forKey: .upload_size) ?? 0
    free_space = try container.decodeIfPresent(Int.self, forKey: .free_space) ?? 0
  }
}

struct RecognizeResponse: Codable {
  let media_info: MediaInfo?

  enum CodingKeys: String, CodingKey {
    case media_info
  }

  init(media_info: MediaInfo?) {
    self.media_info = media_info
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let raw = try container.decodeIfPresent(MediaInfoJSON.self, forKey: .media_info)
    self.media_info = raw.map(MediaInfo.init(json:))
  }
}

/// MARK: - 媒体详情相关模型

/// TMDB 单季基础元数据
nonisolated struct TmdbSeason: Codable, Identifiable, Hashable {
  struct ImageURLs: Hashable {
    let poster: URL?
  }

  /// 上映日期
  let air_date: String?
  /// 总集数
  let episode_count: Int?
  /// 季名称
  let name: String?
  /// 描述
  let overview: String?
  /// 海报
  let poster_path: String?
  /// 季号
  let season_number: Int?
  /// 评分
  let vote_average: Double?

  /// 图片 URL 在主线程按当前图片设置计算，避免后台 JSON 解码访问主线程 APIService。
  @MainActor func imageURLs(using apiService: APIService) -> ImageURLs {
    ImageURLs(
      poster: apiService.getSeasonPosterURL(
        posterPath: poster_path,
        mediaPosterPath: nil
      )
    )
  }

  var id: Int { season_number ?? 0 }

  /// 只有明确的非负季号可以读写订阅。0 是特别篇。
  var subscriptionSeason: Int? { MediaIdentifier.validSeason(season_number) }

  enum CodingKeys: String, CodingKey {
    case air_date, episode_count, name, overview, poster_path, season_number, vote_average
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    air_date = try container.decodeIfPresent(String.self, forKey: .air_date)
    episode_count = try container.decodeIfPresent(Int.self, forKey: .episode_count)
    name = try container.decodeIfPresent(String.self, forKey: .name)
    overview = try container.decodeIfPresent(String.self, forKey: .overview)
    poster_path = try container.decodeIfPresent(String.self, forKey: .poster_path)
    season_number = try container.decodeIfPresent(Int.self, forKey: .season_number)
    vote_average = try container.decodeIfPresent(Double.self, forKey: .vote_average)
  }
}

/// 媒体风格分类信息
struct MediaGenre: Codable, Hashable {
  /// ID: TMDB 通常为数字 (28), 豆瓣可能为字符串 ("剧情")
  let id: String?
  /// 名称
  let name: String?

  init(from decoder: Decoder) throws {
    // 纯字符串（如 "剧情"）
    if let container = try? decoder.singleValueContainer(),
      let stringValue = try? container.decode(String.self)
    {
      self.id = nil
      self.name = stringValue
      return
    }
    // 对象：豆瓣 {id: "剧情", name: "剧情"} 或 TMDB {id: 28, name: "Action"}
    if let container = try? decoder.container(keyedBy: CodingKeys.self) {
      if let intId = try? container.decodeIfPresent(Int.self, forKey: .id) {
        self.id = String(intId)
      } else {
        self.id = try? container.decodeIfPresent(String.self, forKey: .id)
      }
      self.name = try? container.decodeIfPresent(String.self, forKey: .name)
    } else {
      self.id = nil
      self.name = nil
    }
  }
}

/// 制片国家信息
struct ProductionCountry: Codable, Hashable {
  /// ISO 3166-1 代码（目前未使用，预留用于后续查表转换中文名）
  let iso_3166_1: String?
  /// 名称
  let name: String?

  init(from decoder: Decoder) throws {
    if let container = try? decoder.singleValueContainer(),
      let stringValue = try? container.decode(String.self)
    {
      self.iso_3166_1 = nil
      self.name = stringValue
      return
    }
    if let container = try? decoder.container(keyedBy: CodingKeys.self) {
      self.iso_3166_1 = try? container.decodeIfPresent(String.self, forKey: .iso_3166_1)
      self.name = try? container.decodeIfPresent(String.self, forKey: .name)
    } else {
      self.iso_3166_1 = nil
      self.name = nil
    }
  }
}

/// 核心媒体详情模型：汇聚多源元数据
nonisolated struct MediaInfoJSON: Decodable {
  let tmdb_id: Int?
  let douban_id: String?
  let bangumi_id: Int?
  let anilist_id: Int?
  let imdb_id: String?
  let tvdb_id: Int?
  let source: String?
  let mediaid_prefix: String?
  let media_id: String?
  let title: String?
  let original_title: String?
  let original_name: String?
  let names: [String]?
  let type: String?
  let year: String?
  let season: Int?
  let poster_path: String?
  let backdrop_path: String?
  let overview: String?
  let vote_average: Double?
  let popularity: Double?
  let season_info: [TmdbSeason]?
  let collection_id: Int?
  let directors: [Person]?
  let actors: [Person]?
  let episode_group: String?
  let runtime: Int?
  let release_date: String?
  let original_language: String?
  let production_countries: [ProductionCountry]?
  let genres: [MediaGenre]?
  let category: String?
  let subscribeShare: SubscribeShare?
  let rawPayload: [String: JSONValue]

  init(from decoder: Decoder) throws {
    rawPayload =
      (try? decoder.singleValueContainer().decode([String: JSONValue].self)) ?? [:]
    let container = try decoder.container(keyedBy: MediaInfo.CodingKeys.self)
    tmdb_id = try container.decodeIfPresent(Int.self, forKey: .tmdb_id)
    douban_id = try container.decodeIfPresent(String.self, forKey: .douban_id)
    bangumi_id = try container.decodeIfPresent(Int.self, forKey: .bangumi_id)
    anilist_id = try container.decodeIfPresent(Int.self, forKey: .anilist_id)
    imdb_id = try container.decodeIfPresent(String.self, forKey: .imdb_id)
    tvdb_id = try container.decodeIfPresent(Int.self, forKey: .tvdb_id)
    source =
      try container.decodeIfPresent(String.self, forKey: .media_source)
      ?? container.decodeIfPresent(String.self, forKey: .source)
    mediaid_prefix = try container.decodeIfPresent(String.self, forKey: .mediaid_prefix)
    media_id = try container.decodeIfPresent(String.self, forKey: .media_id)
    title = try container.decodeIfPresent(String.self, forKey: .title)
    original_title = try container.decodeIfPresent(String.self, forKey: .original_title)
    original_name = try container.decodeIfPresent(String.self, forKey: .original_name)
    names = try container.decodeIfPresent([String].self, forKey: .names)
    type = try container.decodeIfPresent(String.self, forKey: .type)
    year = try container.decodeIfPresent(String.self, forKey: .year)
    season = try container.decodeIfPresent(Int.self, forKey: .season)
    poster_path = try container.decodeIfPresent(String.self, forKey: .poster_path)
    backdrop_path = try container.decodeIfPresent(String.self, forKey: .backdrop_path)
    overview = try container.decodeIfPresent(String.self, forKey: .overview)
    vote_average = try container.decodeIfPresent(Double.self, forKey: .vote_average)
    popularity = try container.decodeIfPresent(Double.self, forKey: .popularity)
    season_info = try container.decodeIfPresent([TmdbSeason].self, forKey: .season_info)
    collection_id = try container.decodeIfPresent(Int.self, forKey: .collection_id)
    directors = try container.decodeIfPresent([Person].self, forKey: .directors)
    actors = try container.decodeIfPresent([Person].self, forKey: .actors)
    episode_group = try container.decodeIfPresent(String.self, forKey: .episode_group)
    runtime = try container.decodeIfPresent(Int.self, forKey: .runtime)
    release_date = try container.decodeIfPresent(String.self, forKey: .release_date)
    original_language = try container.decodeIfPresent(String.self, forKey: .original_language)
    production_countries = try container.decodeIfPresent(
      [ProductionCountry].self, forKey: .production_countries)
    genres = try container.decodeIfPresent([MediaGenre].self, forKey: .genres)
    category = try container.decodeIfPresent(String.self, forKey: .category)
    subscribeShare = try container.decodeIfPresent(SubscribeShare.self, forKey: .subscribeShare)
  }
}

/// 从豆瓣 / Bangumi / AniList 卡片打开 TMDB 详情页时带上的来源条目。
///
/// 只用于本机导航：不编码、不参与 `MediaInfo.id` 和相等判断，也不写回 `douban_id` /
/// `bangumi_id`。目标页据此直接使用来源条目，而不是再按名称识别一次。
nonisolated struct TMDBRouteOrigin: Equatable, Hashable {
  /// 来源站点：douban / bangumi / anilist。
  let source: String
  /// 来源原生 ID。
  let mediaID: String
  /// 来源条目的类型：映射返回的 type，或卡片自带的 type。
  let sourceType: String
  /// 这次导航目标的 TMDB 编号。
  let tmdbID: Int
  /// 这次导航目标的 TMDB 类型：movie / tv。
  let tmdbType: String
  /// 后端确认的 TMDB 季；整剧映射时为 nil。
  let tmdbSeason: Int?
  /// 来源条目自己明确带的季号；整剧卡片或电影为 nil。
  /// 整剧映射没有确认 TMDB 季时用它避免把第二季条目填到第一季。
  let sourceSeason: Int?
  /// 是否需要在完整详情应用后，用来源季再向后端确认一次 TMDB 季。
  /// 只有编号来自卡片自带的 tmdb_id、且来源季 ≥ 2 时为 true；映射目标已经带着季查过。
  let needsSeasonConfirmation: Bool

  init(
    source: String,
    mediaID: String,
    sourceType: String,
    tmdbID: Int,
    tmdbType: String,
    tmdbSeason: Int?,
    sourceSeason: Int? = nil,
    needsSeasonConfirmation: Bool = false
  ) {
    self.source = source
    self.mediaID = mediaID
    self.sourceType = sourceType
    self.tmdbID = tmdbID
    self.tmdbType = tmdbType
    self.tmdbSeason = tmdbSeason
    self.sourceSeason = sourceSeason
    self.needsSeasonConfirmation = needsSeasonConfirmation
  }

  var identity: MediaIdentity {
    MediaIdentity(source: source, mediaId: mediaID)
  }

  /// 豆瓣评论/推荐接口使用的媒体类型。映射给的是 movie/tv，卡片给的是“电影/电视剧”。
  var doubanMediaType: String? {
    Self.doubanMediaType(forSourceType: sourceType)
  }

  /// 来源侧类型换成豆瓣评论/推荐接口用的“电影/电视剧”；映射反查也用这一条。
  static func doubanMediaType(forSourceType sourceType: String) -> String? {
    switch sourceType.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
    case "movie", "电影": return "电影"
    case "tv", "电视剧", "剧集": return "电视剧"
    default: return nil
    }
  }

  /// 打开来源详情页时使用的展示类型。
  var displaySourceType: String {
    doubanMediaType ?? sourceType
  }

  /// 当前页的季能否直接使用来源条目。
  ///
  /// 电影始终可以；电视剧优先按后端确认的 TMDB 季精确匹配。没有确认季时，
  /// 只有来源本身没有明确季或明确是第 1 季，才沿用「第 1 季」的整剧规则；
  /// 来源明确是第 2 季及以后时，必须先拿到后端确认的 TMDB 季，不能直接使用。
  func canUseSourceSeason(_ season: Int?) -> Bool {
    switch tmdbType.lowercased() {
    case "movie":
      return true
    case "tv":
      guard let season, season >= 0 else { return false }
      if let tmdbSeason { return season == tmdbSeason }
      guard sourceSeason == nil || sourceSeason == 1 else { return false }
      return season == 1
    default:
      return false
    }
  }

  /// 后端确认 TMDB 季后的新来源信息；不改变来源身份和来源季。
  func confirmingTMDBSeason(_ season: Int) -> TMDBRouteOrigin {
    TMDBRouteOrigin(
      source: source,
      mediaID: mediaID,
      sourceType: sourceType,
      tmdbID: tmdbID,
      tmdbType: tmdbType,
      tmdbSeason: season,
      sourceSeason: sourceSeason,
      needsSeasonConfirmation: false
    )
  }
}

/// 首页「最近添加」卡片带来的「跳转媒体库」快照（只在本机导航时携带，不编码、不参与身份比较）。
/// 播放线索单独放在 `MediaInfo.libraryItemHint`，这里只用于跳转。
nonisolated struct LibraryJumpSnapshot: Hashable, Sendable {
  /// 卡片所在服务器名（MoviePilot 配置里的名字）。
  var server: String
  var serverType: MediaServerType?
  /// 卡片的入库条目编号：有 `item_id` 时用它，Plex 卡片用 `raw_id`。
  var itemID: String
  /// 卡片链接对应的精确深链。裸 `plex://` 只打开 App 首页，不算条目链接，这里是 nil。
  var appLink: URL?
  /// 详情页的 TMDB 目标就是从这张卡片的入库条目确认出来的，不是按同名识别猜的。
  var isConfirmedByNavigation: Bool

  /// 卡片对应的入库条目。
  var itemRef: MediaServerItemRef { MediaServerItemRef(itemID: itemID, server: server) }

  /// 这份快照是否就是入库查询给出的那条条目（服务器和编号都对得上）。
  func matches(_ ref: MediaServerItemRef) -> Bool {
    guard let server = ref.server else { return false }
    guard server == self.server else { return false }
    if serverType == .plex, let key = MediaServerType.plexRatingKey(itemID) {
      return MediaServerType.plexRatingKey(ref.itemID) == key
    }
    return ref.itemID == itemID
  }
}

nonisolated struct MediaInfo: Codable, Identifiable, Hashable {
  struct ImageURLs: Hashable {
    let poster: URL?
    /// 降尺寸海报加载失败时回退的原始海报 URL。
    let posterFallback: URL?
    let backdrop: URL?

    /// 详情背景目标：backdrop 优先，无则 poster；海报背景保留原图回退。
    var backgroundTarget: (url: URL?, fallbackURL: URL?, isPoster: Bool) {
      if let backdrop {
        return (backdrop, nil, false)
      }
      if let poster {
        return (poster, posterFallback, true)
      }
      return (nil, nil, false)
    }
  }

  /// TMDB ID
  let tmdb_id: Int?
  /// 豆瓣ID
  let douban_id: String?
  /// Bangumi ID
  let bangumi_id: Int?
  /// AniList ID
  let anilist_id: Int?
  /// IMDB ID
  let imdb_id: String?
  /// TVDB ID
  let tvdb_id: Int?
  /// 来源：themoviedb、douban、bangumi、anilist 或插件来源
  let source: String?
  /// 其它媒体ID前缀
  let mediaid_prefix: String?
  /// 其它媒体ID值
  let media_id: String?
  /// 媒体标题
  let title: String?
  /// 媒体原发行标题
  let original_title: String?
  /// 原名
  let original_name: String?
  /// 别名
  let names: [String]?
  /// 类型 电影、电视剧、合集
  let type: String?
  /// 年份
  let year: String?
  /// 季号
  let season: Int?
  /// 海报图片
  let poster_path: String?
  /// 背景图片
  let backdrop_path: String?
  /// 描述
  let overview: String?
  /// 评分
  let vote_average: Double?
  /// 流行度
  let popularity: Double?
  /// 季详情
  let season_info: [TmdbSeason]?
  /// 详情明确带有剧集组时，即使后续查询返回空列表，也不能判作无剧集组。
  var reportsEpisodeGroups: Bool {
    guard case .array(let groups) = rawPayload?["episode_groups"] else { return false }
    return !groups.isEmpty
  }

  /// TMDB 报告的常规季总数，缺失时无法据此判断季清单是否完整。
  var reportedSeasonCount: Int? {
    guard case .int(let count) = rawPayload?["number_of_seasons"], count > 0 else { return nil }
    return count
  }
  /// 合集ID
  let collection_id: Int?
  /// 导演
  let directors: [Person]?
  /// 演员
  let actors: [Person]?
  /// 剧集组
  let episode_group: String?
  /// 时长
  let runtime: Int?
  /// 媒体发行日期
  let release_date: String?
  /// 媒体原语种
  let original_language: String?
  /// 出品国
  let production_countries: [ProductionCountry]?
  /// 风格
  let genres: [MediaGenre]?
  /// 二级分类
  let category: String?
  /// 关联的原始订阅分享对象（如果适用）
  let subscribeShare: SubscribeShare?
  /// 从首页「最近添加」打开时，那张卡在媒体服务器上的条目（只在本机导航时带着，不编码、不参与身份比较）。
  /// 只携带可核对的服务器条目编号。入库查询暂时查不到时，详情页用它播放，起播前照常核对。
  var libraryItemHint: MediaServerItemRef? = nil
  /// 默认详情从来源卡片切到已确认的 TMDB 目标时，只沿用首帧按钮布局，不带入服务器条目。
  var sourceCardStatusQuery: MediaStatusQuery? = nil
  /// 上面这张卡片带来的「跳转媒体库」快照（只在本机导航时带着，不编码、不参与身份比较）。
  var libraryJumpSnapshot: LibraryJumpSnapshot? = nil
  /// 单集打开整剧时不能沿用单集的编号，但仍要记住卡片来自哪台服务器。只在本机导航时携带。
  enum LibrarySeriesHint: Sendable {
    case confirmed(String)
    case child(String)
  }
  var librarySeriesHint: LibrarySeriesHint? = nil
  var libraryMovie: LibraryMovie? = nil
  var libraryCardServer: String? = nil
  var libraryCardDestination: PlaybackServer.Destination? = nil
  /// 共享映射指定的 TMDB 季号，交给目标详情的剧集行选季。只在本机导航时携带。
  var tmdbSeasonHint: Int? = nil
  /// 这次导航来自哪个豆瓣 / Bangumi / AniList 条目（只在本机导航时携带，不编码）。
  /// 只有后端确认过关系（共享映射、按需查找）或编号直接来自条目本身的合法 `tmdb_id` 时才挂。
  var tmdbRouteOrigin: TMDBRouteOrigin? = nil
  /// 编号来自名称识别时带的核对信息（只在本机导航时携带，不编码、不参与身份比较）：
  /// 详情加载完按年份核对，明显不是同一部的记进反向缓存。不当作来源条目使用。
  var nameRecognitionCheck: NameRecognitionCheck? = nil
  /// Web 会把插件媒体对象直接作为 `media_in` 回传；保留未建模字段以免丢失插件契约。
  private let rawPayload: [String: JSONValue]?

  /// 稳定的内部标识符，在初始化时生成
  let id: String

  /// 预处理的无后缀标题
  let cleanedTitle: String?
  let cleanedOriginalTitle: String?
  let cleanedOriginalName: String?
  let cleanedNames: [String]?

  /// 标识当前媒体项是否为合集/系列
  let isCollection: Bool

  /// 图片 URL 在主线程按当前图片设置计算，避免后台 JSON 解码访问主线程 APIService。
  @MainActor func imageURLs(using apiService: APIService) -> ImageURLs {
    ImageURLs(
      poster: apiService.getPosterImageUrl(posterPath: poster_path),
      posterFallback: apiService.getPosterImageUrlOriginal(posterPath: poster_path),
      backdrop: apiService.getBackdropImageUrl(backdropPath: backdrop_path)
    )
  }

  /// 预编译的合集后缀正则表达式，避免重复创建提升性能
  nonisolated private static let collectionSuffixRegex = try? NSRegularExpression(
    pattern: "(（系列）|\\(系列\\)|\\s+collection)$", options: .caseInsensitive)

  var displayTypeText: String? {
    isCollection || Self.checkDisplaysAsCollection(type: type) ? "合集" : type
  }

  var shouldPreloadDetail: Bool {
    !isCollection
  }

  /// 兼容旧后端内嵌人物未携带 source 的载荷；只继承父媒体已明确声明的来源。
  var resolvedDirectors: [Person] {
    (directors ?? []).map { $0.resolvingRouteSource(fallback: source) }
  }

  enum CodingKeys: String, CodingKey {
    case tmdb_id, douban_id, bangumi_id, anilist_id, imdb_id, tvdb_id, source, media_source,
      mediaid_prefix, media_id, title,
      original_title, original_name, names,
      type, year, season, poster_path, backdrop_path,
      overview, vote_average, popularity, season_info, collection_id, directors, actors,
      episode_group, runtime, release_date, original_language, production_countries, genres,
      category, subscribeShare
  }

  init(
    tmdb_id: Int? = nil, douban_id: String? = nil, bangumi_id: Int? = nil,
    anilist_id: Int? = nil, imdb_id: String? = nil,
    tvdb_id: Int? = nil, source: String? = nil, mediaid_prefix: String? = nil,
    media_id: String? = nil,
    title: String? = nil, original_title: String? = nil, original_name: String? = nil,
    names: [String]? = nil,
    type: String? = nil, year: String? = nil, season: Int? = nil, poster_path: String? = nil,
    backdrop_path: String? = nil,
    overview: String? = nil, vote_average: Double? = nil, popularity: Double? = nil,
    season_info: [TmdbSeason]? = nil,
    collection_id: Int? = nil, directors: [Person]? = nil, actors: [Person]? = nil,
    episode_group: String? = nil, runtime: Int? = nil, release_date: String? = nil,
    original_language: String? = nil,
    production_countries: [ProductionCountry]? = nil, genres: [MediaGenre]? = nil,
    category: String? = nil,
    subscribeShare: SubscribeShare? = nil,
    rawPayload: [String: JSONValue]? = nil
  ) {
    self.tmdb_id = tmdb_id
    self.douban_id = douban_id
    self.bangumi_id = bangumi_id
    self.anilist_id = anilist_id
    self.imdb_id = imdb_id
    self.tvdb_id = tvdb_id
    self.source = source
    self.mediaid_prefix = mediaid_prefix
    self.media_id = media_id
    self.title = title
    self.original_title = original_title
    self.original_name = original_name
    self.names = names
    self.type = type
    self.year = year
    self.season = season
    self.poster_path = poster_path
    self.backdrop_path = backdrop_path
    self.overview = overview
    self.vote_average = vote_average
    self.popularity = popularity
    self.season_info = season_info
    self.collection_id = collection_id
    self.directors = directors
    self.actors = actors
    self.episode_group = episode_group
    self.runtime = runtime
    self.release_date = release_date
    self.original_language = original_language
    self.production_countries = production_countries
    self.genres = genres
    self.category = category
    self.subscribeShare = subscribeShare
    self.rawPayload = rawPayload

    self.id = Self.generateUniqueKey(
      source: source, type: type, season: season, tmdb_id: tmdb_id, imdb_id: imdb_id,
      tvdb_id: tvdb_id, douban_id: douban_id, bangumi_id: bangumi_id,
      anilist_id: anilist_id, mediaid_prefix: mediaid_prefix, media_id: media_id,
      title: title,
      subscribeShare: subscribeShare)

    self.isCollection = Self.checkIsCollection(type: type, collection_id: collection_id)

    let cleaned = Self.parseCleanedNames(
      isCollection: self.isCollection, title: title,
      original_title: original_title, original_name: original_name, names: names)
    self.cleanedTitle = cleaned.title
    self.cleanedOriginalTitle = cleaned.originalTitle
    self.cleanedOriginalName = cleaned.originalName
    self.cleanedNames = cleaned.names
  }

  init(json: MediaInfoJSON) {
    self.init(
      tmdb_id: json.tmdb_id,
      douban_id: json.douban_id,
      bangumi_id: json.bangumi_id,
      anilist_id: json.anilist_id,
      imdb_id: json.imdb_id,
      tvdb_id: json.tvdb_id,
      source: json.source,
      mediaid_prefix: json.mediaid_prefix,
      media_id: json.media_id,
      title: json.title,
      original_title: json.original_title,
      original_name: json.original_name,
      names: json.names,
      type: json.type,
      year: json.year,
      season: json.season,
      poster_path: json.poster_path,
      backdrop_path: json.backdrop_path,
      overview: json.overview,
      vote_average: json.vote_average,
      popularity: json.popularity,
      season_info: json.season_info,
      collection_id: json.collection_id,
      directors: json.directors,
      actors: json.actors,
      episode_group: json.episode_group,
      runtime: json.runtime,
      release_date: json.release_date,
      original_language: json.original_language,
      production_countries: json.production_countries,
      genres: json.genres,
      category: json.category,
      subscribeShare: json.subscribeShare,
      rawPayload: json.rawPayload
    )
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    tmdb_id = try container.decodeIfPresent(Int.self, forKey: .tmdb_id)
    douban_id = try container.decodeIfPresent(String.self, forKey: .douban_id)
    bangumi_id = try container.decodeIfPresent(Int.self, forKey: .bangumi_id)
    anilist_id = try container.decodeIfPresent(Int.self, forKey: .anilist_id)
    imdb_id = try container.decodeIfPresent(String.self, forKey: .imdb_id)
    tvdb_id = try container.decodeIfPresent(Int.self, forKey: .tvdb_id)
    source =
      try container.decodeIfPresent(String.self, forKey: .media_source)
      ?? container.decodeIfPresent(String.self, forKey: .source)
    mediaid_prefix = try container.decodeIfPresent(String.self, forKey: .mediaid_prefix)
    media_id = try container.decodeIfPresent(String.self, forKey: .media_id)
    title = try container.decodeIfPresent(String.self, forKey: .title)
    original_title = try container.decodeIfPresent(String.self, forKey: .original_title)
    original_name = try container.decodeIfPresent(String.self, forKey: .original_name)
    names = try container.decodeIfPresent([String].self, forKey: .names)
    type = try container.decodeIfPresent(String.self, forKey: .type)
    year = try container.decodeIfPresent(String.self, forKey: .year)
    season = try container.decodeIfPresent(Int.self, forKey: .season)
    poster_path = try container.decodeIfPresent(String.self, forKey: .poster_path)
    backdrop_path = try container.decodeIfPresent(String.self, forKey: .backdrop_path)
    overview = try container.decodeIfPresent(String.self, forKey: .overview)
    vote_average = try container.decodeIfPresent(Double.self, forKey: .vote_average)
    popularity = try container.decodeIfPresent(Double.self, forKey: .popularity)
    season_info = try container.decodeIfPresent([TmdbSeason].self, forKey: .season_info)
    collection_id = try container.decodeIfPresent(Int.self, forKey: .collection_id)
    directors = try container.decodeIfPresent([Person].self, forKey: .directors)
    actors = try container.decodeIfPresent([Person].self, forKey: .actors)
    episode_group = try container.decodeIfPresent(String.self, forKey: .episode_group)
    runtime = try container.decodeIfPresent(Int.self, forKey: .runtime)
    release_date = try container.decodeIfPresent(String.self, forKey: .release_date)
    original_language = try container.decodeIfPresent(String.self, forKey: .original_language)
    production_countries = try container.decodeIfPresent(
      [ProductionCountry].self, forKey: .production_countries)
    genres = try container.decodeIfPresent([MediaGenre].self, forKey: .genres)
    category = try container.decodeIfPresent(String.self, forKey: .category)
    subscribeShare = try container.decodeIfPresent(SubscribeShare.self, forKey: .subscribeShare)
    rawPayload =
      (try? decoder.singleValueContainer().decode([String: JSONValue].self)) ?? [:]

    self.id = Self.generateUniqueKey(
      source: source, type: type, season: season, tmdb_id: tmdb_id, imdb_id: imdb_id,
      tvdb_id: tvdb_id, douban_id: douban_id, bangumi_id: bangumi_id,
      anilist_id: anilist_id, mediaid_prefix: mediaid_prefix, media_id: media_id,
      title: title,
      subscribeShare: subscribeShare)

    self.isCollection = Self.checkIsCollection(type: type, collection_id: collection_id)

    let cleaned = Self.parseCleanedNames(
      isCollection: self.isCollection, title: title,
      original_title: original_title, original_name: original_name, names: names)
    self.cleanedTitle = cleaned.title
    self.cleanedOriginalTitle = cleaned.originalTitle
    self.cleanedOriginalName = cleaned.originalName
    self.cleanedNames = cleaned.names
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: JSONCodingKey.self)
    for (key, value) in rawPayload ?? [:] {
      try container.encode(value, forKey: JSONCodingKey(key))
    }

    func encode<T: Encodable>(_ value: T?, _ key: CodingKeys) throws {
      guard let value else { return }
      try container.encode(value, forKey: JSONCodingKey(key.stringValue))
    }

    try encode(tmdb_id, .tmdb_id)
    try encode(douban_id, .douban_id)
    try encode(bangumi_id, .bangumi_id)
    try encode(anilist_id, .anilist_id)
    try encode(imdb_id, .imdb_id)
    try encode(tvdb_id, .tvdb_id)
    try encode(source, .source)
    // v3 把 `media_source` + `media_id` 定义为成对身份：半对、空白或 `"0"` 都会被后端 422 拒绝。
    // 只有成对且值合法时才写出这两个键，否则整体省略，退化为“无身份”，由后端按标题/年份处理。
    let mediaIdentityPair = Self.encodableMediaIdentityPair(source: source, mediaId: media_id)
    try encode(mediaIdentityPair?.source, .media_source)
    try encode(mediaid_prefix, .mediaid_prefix)
    try encode(mediaIdentityPair?.mediaId, .media_id)
    try encode(title, .title)
    try encode(original_title, .original_title)
    try encode(original_name, .original_name)
    try encode(names, .names)
    try encode(type, .type)
    try encode(year, .year)
    try encode(season, .season)
    try encode(poster_path, .poster_path)
    try encode(backdrop_path, .backdrop_path)
    try encode(overview, .overview)
    try encode(vote_average, .vote_average)
    try encode(popularity, .popularity)
    try encode(season_info, .season_info)
    try encode(collection_id, .collection_id)
    try encode(directors, .directors)
    try encode(actors, .actors)
    try encode(episode_group, .episode_group)
    try encode(runtime, .runtime)
    try encode(release_date, .release_date)
    try encode(original_language, .original_language)
    try encode(production_countries, .production_countries)
    try encode(genres, .genres)
    try encode(category, .category)
    try encode(subscribeShare, .subscribeShare)
  }

  /// v3 认可的媒体身份对：来源与来源原生 ID 必须同时合法，否则整体视为“无身份”。
  /// 空白与 `"0"` 都不是合法的 `media_id`，提交它们只会换来 422。
  nonisolated private static func encodableMediaIdentityPair(
    source: String?,
    mediaId: String?
  ) -> (source: String, mediaId: String)? {
    guard let normalizedSource = MediaIdentifier.normalizedString(source),
      normalizedSource != "0",
      let normalizedMediaId = MediaIdentifier.truthySourceIdentifier(mediaId)
    else { return nil }
    return (normalizedSource, normalizedMediaId)
  }

  nonisolated private static func parseCleanedNames(
    isCollection: Bool, title: String?, original_title: String?,
    original_name: String?, names: [String]?
  ) -> (title: String?, originalTitle: String?, originalName: String?, names: [String]?) {
    if isCollection, let regex = collectionSuffixRegex {
      let cleanTitle =
        title.map {
          regex.stringByReplacingMatches(
            in: $0, options: [], range: NSRange($0.startIndex..., in: $0), withTemplate: ""
          ).trimmingCharacters(in: .whitespaces)
        } ?? title
      let cleanOriginalTitle =
        original_title.map {
          regex.stringByReplacingMatches(
            in: $0, options: [], range: NSRange($0.startIndex..., in: $0), withTemplate: ""
          ).trimmingCharacters(in: .whitespaces)
        } ?? original_title
      let cleanOriginalName =
        original_name.map {
          regex.stringByReplacingMatches(
            in: $0, options: [], range: NSRange($0.startIndex..., in: $0), withTemplate: ""
          ).trimmingCharacters(in: .whitespaces)
        } ?? original_name
      let cleanNames = names?.map {
        regex.stringByReplacingMatches(
          in: $0, options: [], range: NSRange($0.startIndex..., in: $0), withTemplate: ""
        ).trimmingCharacters(in: .whitespaces)
      }
      return (cleanTitle, cleanOriginalTitle, cleanOriginalName, cleanNames)
    } else {
      return (title, original_title, original_name, names)
    }
  }

  /// 参考 Vue 前端 dedupFields 去重 key
  /// 通过拼接多个核心 ID 字段生成唯一标识；没有任何 ID 时使用标题区分不同媒体
  /// 长度前缀用于区分 nil、空字符串与字段边界
  /// 用于在 UI 渲染前过滤重复项与生成 ID
  nonisolated private static func generateUniqueKey(
    source: String?, type: String?, season: Int?, tmdb_id: Int?,
    imdb_id: String?, tvdb_id: Int?, douban_id: String?, bangumi_id: Int?,
    anilist_id: Int?, mediaid_prefix: String?, media_id: String?,
    title: String?,
    subscribeShare: SubscribeShare? = nil
  ) -> String {
    if let subscribeShare {
      // F-078：只有**正**业务 ID 才算有效分享号 —— 0 与负数跟缺失同义。Web 端分享列表的
      // 卡片 key 用的是 `item.id || ...`，`0` 是假值同样落到兜底公式；而原来的 `??` 只认
      // nil，会让所有 0 号分享共用同一个 `share:0`，进而在
      // `deduplicateSubscriptionShareMedia` 里互相吞掉：两条不同的分享只剩第一条，
      // 用户看到的是列表平白少卡且没有任何提示。
      let shareId =
        subscribeShare.raw_id.flatMap { $0 > 0 ? String($0) : nil } ?? subscribeShare.id
      return "share:\(shareId)"
    }

    var parts: [String?] = [
      source,
      type,
      season.map { String($0) },
      tmdb_id.map { String($0) },
      imdb_id,
      tvdb_id.map { String($0) },
      douban_id,
      bangumi_id.map { String($0) },
      anilist_id.map { String($0) },
      mediaid_prefix,
      media_id,
    ]

    let hasIdentifier = tmdb_id != nil || imdb_id != nil || tvdb_id != nil
      || douban_id != nil || bangumi_id != nil || anilist_id != nil || media_id != nil
    if !hasIdentifier, let title = MediaIdentifier.normalizedString(title) {
      parts.append(title)
    }

    return parts.map { value in
      guard let value else { return "n" }
      return "s\(value.utf8.count):\(value)"
    }.joined(separator: "|")
  }

  /// 判断当前媒体项是否具备合集行为。
  /// 官方 Web 也以 collection_id 作为跳转合集页的依据；type 只参与展示文案。
  nonisolated static func checkIsCollection(type: String?, collection_id: Int?) -> Bool {
    return collection_id != nil
  }

  nonisolated private static func checkDisplaysAsCollection(type: String?) -> Bool {
    type == "合集" || type == "collection" || type == "系列"
  }

  /// 解析用于 API 请求的主媒体身份，严格遵循 Web 的来源优先级。
  /// - 对应前端: `getMediaSubscribeIdentity()` / `getMediaSubscribeId()` in `useMediaSubscribe.ts`
  /// - 选择规则: 优先匹配声明来源，未匹配时依次回退 TMDB、豆瓣、Bangumi、AniList。
  var identity: MediaIdentity? {
    MediaIdentifier.resolve(
      mediaIdPrefix: mediaid_prefix,
      source: source,
      mediaId: media_id,
      tmdbId: tmdb_id,
      doubanId: douban_id,
      bangumiId: bangumi_id,
      anilistId: anilist_id
    )
  }

  /// Web 详情页的演职员和推荐按 TMDB、豆瓣、Bangumi、AniList 字段顺序选择接口，
  /// 与订阅使用的主身份是两条独立规则。
  var auxiliaryContentIdentity: MediaIdentity? {
    MediaIdentifier.resolveAuxiliaryContent(
      tmdbId: tmdb_id,
      doubanId: douban_id,
      bangumiId: bangumi_id,
      anilistId: anilist_id
    )
  }

  /// 生成用于 API 请求的统一媒体键。
  var apiMediaId: String? {
    identity?.mediaKey
  }

  /// 分享卡的展示标题可能是分享说明，按片名搜索时优先使用原始媒体名称。
  var resourceSearchTitle: String? {
    MediaIdentifier.normalizedString(subscribeShare?.name) ?? MediaIdentifier.normalizedString(title)
  }

  var hasResourceSearchTarget: Bool { apiMediaId != nil || resourceSearchTitle != nil }

  nonisolated var canJumpToTMDB: Bool {
    if douban_id?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
      || (bangumi_id ?? 0) > 0
      || (anilist_id ?? 0) > 0
    {
      return true
    }

    let fallbackSource = (mediaid_prefix ?? source)?
      .trimmingCharacters(in: .whitespacesAndNewlines)
      .lowercased()
    let fallbackId = media_id?.trimmingCharacters(in: .whitespacesAndNewlines)
    return fallbackId?.isEmpty == false
      && (fallbackSource == "douban"
        || fallbackSource == "bangumi"
        || fallbackSource == "anilist")
  }

  /// 对 MediaInfo 数组去重，保留首次出现的元素
  /// 使用传入的 existingKeys 集合记录已存在的 key，实现跨分页或跨类别的去重
  static func deduplicate(_ items: [MediaInfo], existingKeys: inout Set<String>) -> [MediaInfo] {
    return items.filter { item in
      let key = item.id
      if existingKeys.contains(key) {
        return false  // 如果 key 已存在，则过滤掉
      }
      existingKeys.insert(key)  // 否则记录该 key 并保留元素
      return true
    }
  }

  static func deduplicateSubscriptionShareMedia(
    _ items: [MediaInfo],
    existingKeys: inout Set<String>
  ) -> [MediaInfo] {
    return items.filter { item in
      let key = item.id
      if existingKeys.contains(key) {
        return false
      }
      existingKeys.insert(key)
      return true
    }
  }

  /// 新建订阅的入口、查重权限与请求正文共用这个类型。只有缺失类型时才按电影处理。
  var subscriptionRequestType: String { type ?? "电影" }

  /// 判断媒体是否可以直接订阅，无需选择季。
  /// Web 只将明确的电视剧放入分季流程，合集不提供订阅入口；音乐走独立订阅链，TV 暂不跟进。
  var canDirectlySubscribe: Bool {
    !isCollection && type != "电视剧" && type != "音乐"
  }

  static func == (lhs: MediaInfo, rhs: MediaInfo) -> Bool {
    lhs.id == rhs.id
  }

  func hash(into hasher: inout Hasher) {
    hasher.combine(id)
  }
}

extension MediaInfo {
  /// 详情能否直接展示：后端可能返回 200 但 body 为空/残缺，解码后所有字段都是 nil，不能拿去填详情页。
  nonisolated var hasDisplayableDetail: Bool {
    title != nil || tmdb_id != nil || douban_id != nil
  }
}

struct DownloaderConf: Codable {
  /// 名称
  let name: String
  /// 类型 qbittorrent/transmission
  let type: String
  /// 是否启用
  let enabled: FlexibleBool?
}

/// 下载任务中关联的轻量级媒体信息
nonisolated struct DownloadingMediaInfo: Codable, Equatable {
  struct ImageURLs: Hashable {
    let image: URL?
  }

  let image: String?
  let title: String?
  let episode: String?
  let season: String?

  /// 图片 URL 在主线程按当前图片设置计算，避免后台 JSON 解码访问主线程 APIService。
  @MainActor func imageURLs(using apiService: APIService) -> ImageURLs {
    ImageURLs(image: apiService.getBackdropImageUrl(backdropPath: image))
  }

  enum CodingKeys: String, CodingKey {
    case image, title, episode, season
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    image = try container.decodeIfPresent(String.self, forKey: .image)
    title = try container.decodeIfPresent(String.self, forKey: .title)
    episode = try container.decodeIfPresent(String.self, forKey: .episode)
    season = try container.decodeIfPresent(String.self, forKey: .season)

  }
}

/// 实时下载任务详细信息
@MainActor
class DownloadingInfo: Codable, Identifiable, ObservableObject, Equatable {
  // 显式非隔离析构，避开 tvOS 18 的隔离析构回部署崩溃。
  nonisolated deinit {}

  static func == (lhs: DownloadingInfo, rhs: DownloadingInfo) -> Bool {
    lhs.id == rhs.id
  }

  // --- 身份属性 ---
  let id: String
  /// 哈希值
  let hash: String?
  // 下载用户 ID（Web 兼容字段，部分历史记录以用户名写入）
  let userid: String?
  // 下载用户名称
  let username: String?

  // --- 接口快照字段，为 UI 更新发布 ---
  /// 种子名称
  @Published var title: String?
  /// 识别后的名称
  @Published var name: String?
  /// 大小
  @Published var size: Int64?
  /// 当前选中文件的总大小。追加文件时会变，旧后端或下载器未提供时为空。
  @Published var selectedSize: Double?
  @Published private(set) var taskSettings: DownloadTaskValues
  /// 关联的媒体信息
  @Published var media: DownloadingMediaInfo?
  // 季集格式 (如 S01E01)
  @Published var season_episode: String?

  // --- 易变属性，为 UI 更新发布 ---
  /// 状态
  @Published var state: String?
  /// 下载进度
  @Published var progress: Double?
  /// 下载速度
  @Published var dlspeed: String?
  /// 上传速度
  @Published var upspeed: String?
  /// 剩余时间
  @Published var left_time: String?

  /// 后台只解码接口值，进入主线程后再创建可观察的下载任务。
  nonisolated struct Snapshot: Decodable, Sendable {
    let hash: String?
    let title: String?
    let name: String?
    let size: Int64?
    let selectedSize: Double?
    let taskSettings: DownloadTaskValues
    let media: DownloadingMediaInfo?
    let season_episode: String?
    let userid: String?
    let username: String?
    let state: String?
    let progress: Double?
    let dlspeed: String?
    let upspeed: String?
    let left_time: String?

    enum CodingKeys: String, CodingKey {
      case hash, title, name, state, progress, dlspeed, upspeed, size, left_time, media,
        season_episode, userid, username
      case selectedSize = "selected_size"
    }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)
      hash = try container.decodeIfPresent(String.self, forKey: .hash)
      title = try container.decodeIfPresent(String.self, forKey: .title)
      name = try container.decodeIfPresent(String.self, forKey: .name)
      size = try container.decodeIfPresent(Int64.self, forKey: .size)
      selectedSize = try? container.decodeIfPresent(Double.self, forKey: .selectedSize)
      taskSettings = try DownloadTaskValues(from: decoder)
      media = try container.decodeIfPresent(DownloadingMediaInfo.self, forKey: .media)
      season_episode = try container.decodeIfPresent(String.self, forKey: .season_episode)
      userid = try container.decodeIfPresent(String.self, forKey: .userid)
      username = try container.decodeIfPresent(String.self, forKey: .username)
      state = try container.decodeIfPresent(String.self, forKey: .state)
      progress = try container.decodeIfPresent(Double.self, forKey: .progress)
      dlspeed = try container.decodeIfPresent(String.self, forKey: .dlspeed)
      upspeed = try container.decodeIfPresent(String.self, forKey: .upspeed)
      left_time = try container.decodeIfPresent(String.self, forKey: .left_time)
    }
  }

  required convenience init(from decoder: Decoder) throws {
    try self.init(snapshot: Snapshot(from: decoder))
  }

  init(snapshot: Snapshot) {
    hash = snapshot.hash
    title = snapshot.title
    name = snapshot.name
    size = snapshot.size
    selectedSize = snapshot.selectedSize
    taskSettings = snapshot.taskSettings
    media = snapshot.media
    season_episode = snapshot.season_episode
    userid = snapshot.userid
    username = snapshot.username
    state = snapshot.state
    progress = snapshot.progress
    dlspeed = snapshot.dlspeed
    upspeed = snapshot.upspeed
    left_time = snapshot.left_time

    // 优先使用 hash 作为稳定标识符
    if let _hash = snapshot.hash, !_hash.isEmpty {
      id = "DownloadingInfo-\(_hash)-\(snapshot.username ?? "")"
    } else {
      // 备用方案：组合其他信息，确保稳定性
      let fallbackId =
        (snapshot.name ?? "") + (snapshot.title ?? "") + (snapshot.username ?? "")
        + (snapshot.size.map { String($0) } ?? "")
      if !fallbackId.isEmpty {
        id = "DownloadingInfo-\(fallbackId)"
      } else {
        // 最终备用，理论上不应发生
        id = "DownloadingInfo-\(UUID().uuidString)"
      }
    }
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: Snapshot.CodingKeys.self)
    try container.encode(hash, forKey: .hash)
    try container.encode(title, forKey: .title)
    try container.encode(name, forKey: .name)
    try container.encode(state, forKey: .state)
    try container.encode(progress, forKey: .progress)
    try container.encode(dlspeed, forKey: .dlspeed)
    try container.encode(upspeed, forKey: .upspeed)
    try container.encode(size, forKey: .size)
    try container.encodeIfPresent(selectedSize, forKey: .selectedSize)
    try taskSettings.encode(to: encoder)
    try container.encode(left_time, forKey: .left_time)
    try container.encode(media, forKey: .media)
    try container.encode(season_episode, forKey: .season_episode)
    try container.encode(userid, forKey: .userid)
    try container.encode(username, forKey: .username)
  }

  /// 更新同一下载任务的最新接口快照。
  func update(with other: DownloadingInfo) {
    if title != other.title { title = other.title }
    if name != other.name { name = other.name }
    if size != other.size { size = other.size }
    if selectedSize != other.selectedSize { selectedSize = other.selectedSize }
    if taskSettings != other.taskSettings { taskSettings = other.taskSettings }
    if media != other.media { media = other.media }
    if season_episode != other.season_episode { season_episode = other.season_episode }
    if state != other.state { state = other.state }
    if progress != other.progress { progress = other.progress }
    if dlspeed != other.dlspeed { dlspeed = other.dlspeed }
    if upspeed != other.upspeed { upspeed = other.upspeed }
    if left_time != other.left_time { left_time = other.left_time }
  }

  /// 卡片上的季集显示，如「第 1 季第 2 集」。取值顺序与 Web 一致：先用 media 的季、集，
  /// 两项都缺时退回 season_episode；电影或读不出季集时为 nil，调用方据此整段不显示。
  var seasonEpisodeDisplay: String? {
    let fromMedia = [media?.season, media?.episode]
      .compactMap { MediaIdentifier.normalizedString($0) }
      .joined(separator: " ")
    let raw = MediaIdentifier.normalizedString(fromMedia.isEmpty ? season_episode : fromMedia)
    return raw?.formattedSeasonEpisode()
  }
}

/// 种子/资源搜索结果详情
struct TorrentInfo: Codable {
  /// 站点ID
  let site: Int?
  /// 站点名称
  let site_name: String?
  /// 站点 Cookie
  var site_cookie: String? = nil
  /// 站点 User-Agent
  var site_ua: String? = nil
  /// 站点是否使用代理
  var site_proxy: Bool? = nil
  /// 站点优先级
  let site_order: Int?
  /// 站点指定的下载器
  var site_downloader: String? = nil
  /// 种子名称
  let title: String?
  /// 种子副标题
  let description: String?
  /// 种子链接
  let enclosure: String?
  // 详情页面
  let page_url: String?
  /// 种子大小
  let size: Int64
  /// 做种者
  let seeders: Int?
  /// 下载者
  let peers: Int?
  /// 发布时间
  let pubdate: String?
  /// 上传因子
  let uploadvolumefactor: Double
  /// 下载因子
  let downloadvolumefactor: Double
  /// 种子优先级
  let pri_order: Int?
  /// 种子标签
  let labels: [String]?
  /// 促销描述
  let volume_factor: String?
  var media_source: String? = nil
  var media_id: String? = nil
  var category: String? = nil
  var hit_and_run: Bool? = nil
  var freedate_diff: String? = nil

  var withoutMediaIdentity: Self {
    var copy = self
    copy.media_source = nil
    copy.media_id = nil
    return copy
  }

  /// 站点也会给半价和上传加倍返回促销时长，只有下载倍率为零才是免费。
  var promotionTimeLabel: String? {
    guard let duration = MediaIdentifier.normalizedString(freedate_diff) else { return nil }
    return downloadvolumefactor == 0 ? "搜索时免费剩余 \(duration)" : "搜索时促销剩余 \(duration)"
  }
}

/// 后端资源结果允许部分字段缺失或为 null；只在输入边界为本地非可空字段提供中性默认值。
extension TorrentInfo {
  private enum CodingKeys: String, CodingKey {
    case site, site_name, site_cookie, site_ua, site_proxy, site_order, site_downloader
    case title, description, enclosure, page_url, size, seeders, peers, pubdate
    case uploadvolumefactor, downloadvolumefactor, pri_order, labels, volume_factor
    case media_source, media_id, category, hit_and_run, freedate_diff
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    site = try container.decodeIfPresent(Int.self, forKey: .site)
    site_name = try container.decodeIfPresent(String.self, forKey: .site_name)
    site_cookie = try container.decodeIfPresent(String.self, forKey: .site_cookie)
    site_ua = try container.decodeIfPresent(String.self, forKey: .site_ua)
    site_proxy = try container.decodeIfPresent(FlexibleBool.self, forKey: .site_proxy)?.value
    site_order = try container.decodeIfPresent(Int.self, forKey: .site_order)
    site_downloader = try container.decodeIfPresent(String.self, forKey: .site_downloader)
    title = try container.decodeIfPresent(String.self, forKey: .title)
    description = try container.decodeIfPresent(String.self, forKey: .description)
    enclosure = try container.decodeIfPresent(String.self, forKey: .enclosure)
    page_url = try container.decodeIfPresent(String.self, forKey: .page_url)
    // 后端大小字段是浮点数；仅保留能精确表示为字节整数的值，异常或超范围时回落为 0。
    if let decodedSize = try? container.decode(Int64.self, forKey: .size) {
      size = decodedSize
    } else if let decodedSize = try? container.decode(Double.self, forKey: .size),
      let exactSize = Int64(exactly: decodedSize)
    {
      size = exactSize
    } else {
      size = 0
    }
    seeders = try container.decodeIfPresent(Int.self, forKey: .seeders)
    peers = try container.decodeIfPresent(Int.self, forKey: .peers)
    pubdate = try container.decodeIfPresent(String.self, forKey: .pubdate)
    // 缺失或异常的促销因子按无促销处理。
    uploadvolumefactor =
      (try? container.decodeIfPresent(Double.self, forKey: .uploadvolumefactor)) ?? 1
    downloadvolumefactor =
      (try? container.decodeIfPresent(Double.self, forKey: .downloadvolumefactor)) ?? 1
    pri_order = try container.decodeIfPresent(Int.self, forKey: .pri_order)
    labels = try container.decodeIfPresent([String].self, forKey: .labels)
    volume_factor = try container.decodeIfPresent(String.self, forKey: .volume_factor)
    media_source = try? container.decode(String.self, forKey: .media_source)
    media_id = try? container.decode(String.self, forKey: .media_id)
    category = try? container.decode(String.self, forKey: .category)
    hit_and_run = try? container.decode(FlexibleBool.self, forKey: .hit_and_run).value
    freedate_diff = try? container.decode(String.self, forKey: .freedate_diff)
  }
}

/// 媒体元数据解析结果
struct MetaInfo: Codable {
  /// 原标题（未经识别词转换）
  let title: String?
  /// 年份
  let year: String?
  /// 识别的制作组/字幕组
  let resource_team: String?
  /// 视频编码
  let video_encode: String?
  /// 识别的分辨率
  let resource_pix: String?
  /// 名称（自动中英文）
  let name: String
  /// 季集格式 (如 S01E01)
  let season_episode: String
  /// 副标题
  let subtitle: String?
  /// 流媒体平台
  let web_source: String?
  /// 资源类型+特效
  let edition: String?
  /// 总季数
  let total_season: Int?
  /// 总集数
  let total_episode: Int?
}

/// 保持现有调用方的非可空文本合同；缺失或异常文本在输入边界归一为空串。
extension MetaInfo {
  private enum CodingKeys: String, CodingKey {
    case title, year, resource_team, video_encode, resource_pix, name, season_episode
    case subtitle, web_source, edition, total_season, total_episode
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    title = try container.decodeIfPresent(String.self, forKey: .title)
    year = try container.decodeIfPresent(String.self, forKey: .year)
    resource_team = try container.decodeIfPresent(String.self, forKey: .resource_team)
    video_encode = try container.decodeIfPresent(String.self, forKey: .video_encode)
    resource_pix = try container.decodeIfPresent(String.self, forKey: .resource_pix)
    name = (try? container.decodeIfPresent(String.self, forKey: .name)) ?? ""
    season_episode =
      (try? container.decodeIfPresent(String.self, forKey: .season_episode)) ?? ""
    subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
    web_source = try container.decodeIfPresent(String.self, forKey: .web_source)
    edition = try container.decodeIfPresent(String.self, forKey: .edition)
    total_season = try container.decodeIfPresent(Int.self, forKey: .total_season)
    total_episode = try container.decodeIfPresent(Int.self, forKey: .total_episode)
  }
}

/// 站点配置信息
struct Site: Codable, Identifiable, Hashable {
  /// ID
  let id: Int
  /// 站点名称
  let name: String
  /// 站点主域名Key
  let domain: String?
  /// 站点地址
  let url: String?
  /// 下载器
  let downloader: String?
  /// 是否启用
  let is_active: FlexibleBool?
}

/// 搜索结果上下文：结合了媒体、种子、和元数据信息
struct Context: Codable, Identifiable {
  /// 媒体信息
  let media_info: MediaInfo?
  /// 种子信息
  let torrent_info: TorrentInfo?
  /// 元信息
  let meta_info: MetaInfo?
  var match_status: String? = nil
  /// 是否被软筛选过滤掉
  var isFilteredOut: Bool = false

  let id: String

  enum CodingKeys: String, CodingKey {
    case media_info, torrent_info, meta_info, match_status
  }

  init(media_info: MediaInfo? = nil, torrent_info: TorrentInfo? = nil, meta_info: MetaInfo? = nil) {
    self.media_info = media_info
    self.torrent_info = torrent_info
    self.meta_info = meta_info
    self.id = UUID().uuidString
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    media_info = try container.decodeIfPresent(MediaInfo.self, forKey: .media_info)
    torrent_info = try container.decodeIfPresent(TorrentInfo.self, forKey: .torrent_info)
    meta_info = try container.decodeIfPresent(MetaInfo.self, forKey: .meta_info)
    match_status = try? container.decode(String.self, forKey: .match_status)

    // 优先使用 page_url, pubdate, enclosure 组合作为稳定标识符
    let pageUrl = torrent_info?.page_url ?? ""
    let pubdate = torrent_info?.pubdate ?? ""
    let enclosure = torrent_info?.enclosure ?? ""
    if !pageUrl.isEmpty || !pubdate.isEmpty || !enclosure.isEmpty {
      self.id = "Context-\(pageUrl)-\(pubdate)-\(enclosure)"
    } else {
      self.id = UUID().uuidString
    }
  }
}

nonisolated struct MediaServerConf: Decodable, Equatable, Sendable {
  /// 名称
  let name: String
  /// 类型 emby/jellyfin/plex
  let type: String
  /// 是否启用
  let enabled: FlexibleBool?
  /// 连接配置；结构不符时按未配置处理，不影响服务器列表。
  let config: MediaServerConnectionConfig?

  init(name: String, type: String, enabled: FlexibleBool?, config: MediaServerConnectionConfig? = nil) {
    self.name = name
    self.type = type
    self.enabled = enabled
    self.config = config
  }

  private enum CodingKeys: String, CodingKey {
    case name, type, enabled, config
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    // 上游 schema 把 name/type 声明为可选：名称缺失、null 或类型不符就无法寻址，
    // 类型缺失、null 或类型不符就无法建立连接；都按坏数据处理，由
    // `MediaServerConfigList` 逐条丢弃，不影响同批其它服务器。
    guard
      let name = Self.requiredString(in: container, forKey: .name),
      let type = Self.requiredString(in: container, forKey: .type)
    else {
      throw DecodingError.dataCorrupted(
        DecodingError.Context(
          codingPath: container.codingPath, debugDescription: "媒体服务器配置缺少名称或类型"))
    }
    self.name = name
    self.type = type
    enabled = try container.decodeIfPresent(FlexibleBool.self, forKey: .enabled)
    config = try? container.decodeIfPresent(MediaServerConnectionConfig.self, forKey: .config)
  }

  /// 判空后返回原值：名称是 `/mediaserver/*` 的寻址键，类型用于建立连接，都不能被改写。
  ///
  /// 后端 `get_configs` 对名称和类型都只做真值判断，纯空白值仍会计入启用集合；播放层
  /// 用启用服务器数量决定是否核对条目 ID，不能按展示语义把这种服务器丢掉。纯空白类型
  /// 没有可用的后端模块实例，首页读取会跳过，播放层按不可播处理，但配置本身要保留。
  private static func requiredString(
    in container: KeyedDecodingContainer<CodingKeys>, forKey key: CodingKeys
  ) -> String? {
    let decoded: String?
    do {
      decoded = try container.decodeIfPresent(String.self, forKey: key)
    } catch {
      return nil
    }
    guard let decoded, !decoded.isEmpty else { return nil }
    return decoded
  }

  var isEnabled: Bool { enabled?.value ?? false }
}

/// `/system/setting/MediaServers` 的响应：`{"value":[...]}`。
/// 上游把 name/type 声明为可选，单条稀疏配置只丢自己，不能让整张表解不出来。
nonisolated struct MediaServerConfigList: Decodable, Sendable {
  let value: [MediaServerConf]

  private enum CodingKeys: String, CodingKey {
    case value
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    // 后端始终返回 `value` 键；未配置媒体服务器时是 `value: null`。缺键说明回包不是
    // 这个接口（或被代理换成了别的 JSON），不能静默当成“没有服务器”。
    guard container.contains(.value) else {
      throw DecodingError.keyNotFound(
        CodingKeys.value,
        DecodingError.Context(
          codingPath: container.codingPath, debugDescription: "媒体服务器配置缺少 value 键"))
    }
    let entries = try container.decodeIfPresent([LossyDecodable<MediaServerConf>].self, forKey: .value)
    // 刻意不用 `LossyDecodable.decodeArray`：它的“非空但全部无效即报错”适合条目列表；
    // 通用设置列表的空态合法，全部无效表示没有可用服务器，不是回包无法识别。
    value = (entries ?? []).compactMap(\.value)
  }
}

/// 媒体服务器类型（采用结构体模拟枚举，以保证向后兼容性）
nonisolated struct MediaServerType: RawRepresentable, Codable, Hashable, Equatable, Sendable {
  let rawValue: String
  init(rawValue: String) { self.rawValue = rawValue }

  static let emby = MediaServerType(rawValue: "emby")
  static let local = MediaServerType(rawValue: "local")
  static let jellyfin = MediaServerType(rawValue: "jellyfin")
  static let plex = MediaServerType(rawValue: "plex")
  static let trimemedia = MediaServerType(rawValue: "trimemedia")
  static let ugreen = MediaServerType(rawValue: "ugreen")
  static let zspace = MediaServerType(rawValue: "zspace")
  /// 后端在 Vyo 的库和条目里写的是这个名字。
  static let vyo = MediaServerType(rawValue: "mediavault")

  /// 入库记录和浏览接口可能用两种形式表示同一条目。其他服务器的原生编号不转换。
  func playbackItemID(_ id: String) -> String {
    self == .plex ? Self.plexRatingKey(id) ?? id : id
  }

  private static let plexMetadataPrefix = "/library/metadata/"

  /// 深链和收藏都接受完整的 Plex metadataKey，不能重复添加前缀。
  static func plexMetadataKey(_ key: String) -> String {
    key.hasPrefix(plexMetadataPrefix) ? key : plexMetadataPrefix + key
  }

  /// 播放请求和进度接口共用数字 ratingKey，深链仍可使用完整 metadataKey。
  static func plexRatingKey(_ value: String?) -> String? {
    guard let value = value?.nilIfBlank else { return nil }
    let key = value.hasPrefix(plexMetadataPrefix) ? String(value.dropFirst(plexMetadataPrefix.count)) : value
    guard !key.isEmpty, key.utf8.allSatisfy({ (48...57).contains($0) }) else { return nil }
    return key
  }
}

/// 媒体服务器最近播放/新增项
struct MediaServerPlayItem: Codable, Identifiable, Equatable {
  struct ImageURLs: Hashable {
    let image: URL?
  }

  let server: String?
  let favorite: Bool?
  let year: String?

  /// 最近添加可区分整剧、季和单集。继续观看没有 item_type 时，电视剧按单集处理。
  private(set) var item_type: String?

  /// MP 继续观看的电视剧条目指向单集，最近添加的同样字段不一定有这个含义。
  func favoriteSnapshot(continuing: Bool) -> Self {
    guard continuing, playbackKind == .unspecifiedTV else { return self }
    var snapshot = self
    snapshot.item_type = "Episode"
    return snapshot
  }

  nonisolated enum PlaybackKind: Equatable, Sendable { case movie, video, series, season, episode, unspecifiedTV }

  /// 这两类条目的编号直接指向作品，关闭应用内播放后仍可按编号读取刮削结果。
  var isMovieOrSeries: Bool { playbackKind == .movie || playbackKind == .series }

  var playbackKind: PlaybackKind? {
    switch (type, item_type?.nilIfBlank?.lowercased()) {
    case ("电影", nil), ("电影", "movie"): .movie
    case ("视频", "video"): .video
    case ("电视剧", "series"), ("电视剧", "show"): .series
    case ("电视剧", "season"): .season
    case ("电视剧", "episode"): .episode
    case ("电视剧", nil): .unspecifiedTV
    default: nil
    }
  }

  /// 接口给的服务器条目编号。SwiftUI 的 id 含类型前缀和编码，不可用于媒体服务器请求。
  var playbackItemID: String? { playbackItemID(for: serverType) }

  func playbackItemID(for serverType: MediaServerType?) -> String? {
    guard discHomeCard == nil else { return nil }
    let explicit = item_id?.value.nilIfBlank
    switch serverType {
    case .plex: return MediaServerType.plexRatingKey(explicit) ?? MediaServerType.plexRatingKey(raw_id?.value)
    case .jellyfin, .zspace: return explicit ?? raw_id?.value.nilIfBlank
    // 飞牛的最近添加和继续观看只在 id 里返回条目 GUID。
    case .trimemedia: return explicit ?? raw_id?.value.nilIfBlank
    default: return explicit
    }
  }

  /// 真实接口返回的原始 ID
  let raw_id: FlexibleString?
  /// 媒体服务器项目 ID
  let item_id: FlexibleString?
  /// 媒体服务器 ID
  let server_id: FlexibleString?
  /// SwiftUI 需要的稳定唯一表示符（按服务器类型和业务 ID 生成）
  let id: String
  /// 标题
  let title: String
  /// 副标题
  let subtitle: String?
  /// 类型
  let type: String?
  /// 海报
  let image: String?
  /// 链接
  let link: String?
  /// 图片是否需要Cookies
  let use_cookies: FlexibleBool?
  /// 媒体服务器类型
  let server_type: MediaServerType?
  var serverType: MediaServerType? { server_type.map { MediaServerType(rawValue: $0.rawValue.lowercased()) } }
  /// 已播放百分比（0…100），只有「继续观看」接口给；「最近添加」没有这个键。
  var percent: Double?
  /// 「已看」或「N 集未看」，只有浏览媒体库的条目给。
  var watchText: String?
  /// 缺失时不显示已看角标，长按仍可选择标为已看。
  var played: Bool?
  /// 首页读到条目时的服务器归属，只在本次会话内使用，不随接口数据编解码。
  var homeDestination: PlaybackServer.Destination?
  /// 浏览接口的原始归属，只在当前列表复核单季和单集，不进入首页协议。
  var browseSeriesID: String?
  var browseSeason: Int?
  var browseEpisode: Int?
  /// 只有季名或集名时，识别和搜索需先取得所属剧名。
  var needsSeriesTitle = false
  /// 本地投影只存在于继续观看行，不进入媒体服务器协议。
  var localDisc: LocalWatchPositions.Context?
  var discHomeCard: DiscHomeCard?
  var localDiscLabel: String? { localDisc.map { DiscEdition.title(forSaved: $0.label) } }

  /// 图片 URL 在主线程按当前图片设置计算，避免后台 JSON 解码访问主线程 APIService。
  /// `cardPosterPixelWidth` 只给卡片用；详情入口拿同一个 URL 当全屏背景兜底，不传，保持原图。
  @MainActor func imageURLs(cardPosterPixelWidth: Int? = nil, using apiService: APIService) -> ImageURLs {
    ImageURLs(
      image: apiService.getMediaServerPosterImageURL(
        image: image, useCookies: use_cookies?.value,
        cardPosterPixelWidth: cardPosterPixelWidth))
  }

  enum CodingKeys: String, CodingKey {
    case raw_id = "id"
    case item_id, item_type, server_id, title, subtitle, type, image, link, use_cookies, server_type, percent, server, favorite, year, played
  }

  private static func stableID(
    rawID: String?, itemID: String?, serverID: String?, link: String?,
    serverType: MediaServerType?
  ) -> String {
    func normalized(_ value: String?) -> String? {
      guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty
      else { return nil }
      return value
    }

    func encoded(_ value: String) -> String {
      "\(value.utf8.count):\(value)"
    }

    let prefix = "playitem-\(encoded(normalized(serverType?.rawValue) ?? ""))"
    if let rawID = normalized(rawID) {
      return "\(prefix)-raw-\(encoded(rawID))"
    }
    if let serverID = normalized(serverID), let itemID = normalized(itemID) {
      return "\(prefix)-pair-\(encoded(serverID))-\(encoded(itemID))"
    }
    if let link = normalized(link) {
      return "\(prefix)-link-\(encoded(link))"
    }
    return "\(prefix)-uuid-\(UUID().uuidString)"
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    server = try container.decodeIfPresent(String.self, forKey: .server)?.nilIfBlank
    favorite = try? container.decodeIfPresent(Bool.self, forKey: .favorite)
    year = (try? container.decodeIfPresent(FlexibleString.self, forKey: .year))?.value.nilIfBlank
    raw_id = try container.decodeIfPresent(FlexibleString.self, forKey: .raw_id)
    item_id = try container.decodeIfPresent(FlexibleString.self, forKey: .item_id)
    item_type = try? container.decodeIfPresent(String.self, forKey: .item_type)
    server_id = try container.decodeIfPresent(FlexibleString.self, forKey: .server_id)
    // 后端允许最近媒体没有标题；单项缺值不应让整个服务器列表解码失败。
    title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
    subtitle = try container.decodeIfPresent(String.self, forKey: .subtitle)
    type = try container.decodeIfPresent(String.self, forKey: .type)
    image = try container.decodeIfPresent(String.self, forKey: .image)
    link = try container.decodeIfPresent(String.self, forKey: .link)
    use_cookies = try container.decodeIfPresent(FlexibleBool.self, forKey: .use_cookies)
    server_type = try container.decodeIfPresent(MediaServerType.self, forKey: .server_type)
    // 进度只用来画角标：个别条目给不出数字时这一项不画，不拖垮整批条目。
    percent = try? container.decodeIfPresent(Double.self, forKey: .percent)
    watchText = nil
    played = try? container.decodeIfPresent(Bool.self, forKey: .played)

    self.id = Self.stableID(
      rawID: raw_id?.value,
      itemID: item_id?.value,
      serverID: server_id?.value,
      link: link,
      serverType: server_type
    )
  }

  /// 是不是同一部剧的另一集。剧集卡的 id 是单集的：看完一集后服务器换成下一集，id 跟着变。
  /// 后端不给剧的编号，各服务器剧集卡的标题都是剧名，只能按标题认；同名的两部剧会被当成一部，
  /// 所以只能用来决定卡排在哪、焦点给谁，不能用来判定是同一部作品。
  nonisolated func isOtherEpisode(ofSameShowAs other: MediaServerPlayItem) -> Bool {
    guard discHomeCard == nil, other.discHomeCard == nil,
      id != other.id, type == "电视剧", other.type == "电视剧", let showTitle else { return false }
    return showTitle == other.showTitle
  }

  /// 能用来认剧的剧名。Emby、Jellyfin、极空间适配器缺剧名时会把空值格式化成 "None"，和空标题一样认不出是哪部剧。
  private nonisolated var showTitle: String? {
    let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
    return title.isEmpty || title == "None" ? nil : title
  }

  /// 消失的卡由哪张新出现的同一部剧接替：按 `gone` 的顺序，各取 `arrivals` 里第一张还没被领走的同剧条目。
  /// 「继续观看」的排序和焦点都用它配对，同一次刷新里卡排在哪和焦点给谁一致。返回 消失的 id → 接替的条目。
  /// 两边的重复 id 都只算一次：同一张卡不会占两个位置。
  nonisolated static func episodeReplacements(
    gone: [MediaServerPlayItem], arrivals: [MediaServerPlayItem]
  ) -> [String: MediaServerPlayItem] {
    var claimedIDs = Set<String>()
    var replacements: [String: MediaServerPlayItem] = [:]
    for old in gone where !replacements.keys.contains(old.id) {
      if let replacement = arrivals.first(where: {
        !claimedIDs.contains($0.id) && $0.isOtherEpisode(ofSameShowAs: old)
      }) {
        claimedIDs.insert(replacement.id)
        replacements[old.id] = replacement
      }
    }
    return replacements
  }

  init(disc: DiscHomeCard, percent: Double) {
    id = disc.id
    title = disc.title
    subtitle = disc.label
    type = disc.media.type
    year = disc.media.year
    server = nil
    favorite = nil
    self.percent = percent
    discHomeCard = disc
    raw_id = nil
    item_id = nil
    item_type = nil
    server_id = nil
    server_type = nil
    image = nil
    link = nil
    use_cookies = nil
  }

  /// 不经解码构造：媒体库浏览条目的投影，以及 Preview、Mock。
  init(
    id: String, title: String, subtitle: String? = nil, type: String? = nil, image: String? = nil,
    link: String? = nil, use_cookies: FlexibleBool? = nil, server_type: MediaServerType? = nil,
    percent: Double? = nil, item_id: FlexibleString? = nil, item_type: String? = nil,
    server_id: FlexibleString? = nil, watchText: String? = nil,
    favorite: Bool? = nil, year: String? = nil, server: String? = nil
  ) {
    self.favorite = favorite
    self.year = year
    self.server = server
    self.raw_id = FlexibleString(id)
    self.item_id = item_id
    self.item_type = item_type
    self.server_id = server_id
    self.id = Self.stableID(
      rawID: id, itemID: item_id?.value, serverID: server_id?.value, link: link, serverType: server_type)
    self.title = title
    self.subtitle = subtitle
    self.type = type
    self.image = image
    self.link = link
    self.use_cookies = use_cookies
    self.server_type = server_type
    self.percent = percent
    self.watchText = watchText
  }
}

/// 数据转移/保存路径配置
struct TransferDirectoryConf: Codable, Hashable {
  /// 名称
  ///
  /// 后端 schema 是 `Optional[str]`，目录投影可能返回 null；名称不参与手动整理的
  /// 寻址，缺失时保留目录本身。
  let name: String?
  /// 存储
  ///
  /// 后端 schema 是 `Optional[str]`，目录投影可能缺这个键；保持可选避免整批目录
  /// 解码失败。缺省按本地存储处理（跨存储比较时视为 `local`）。
  let storage: String?
  /// 下载目录
  let download_path: String?
  /// 整理到媒体库目录
  let library_path: String?
  /// 存储
  let library_storage: String?
  /// 转移方式
  ///
  /// 后端 schema 是 `Optional[str]`，缺省表示沿用目录自身配置；保持非可选会让
  /// 一条没有该键的旧配置拖垮整个目录数组。
  let transfer_type: String?
  /// 是否刮削
  let scraping: FlexibleBool?
  /// 分类目录
  let library_category_folder: FlexibleBool?
  /// 类型目录
  let library_type_folder: FlexibleBool?
}

nonisolated struct FilterRuleGroup: Codable, Hashable {
  /// 名称
  let name: String
  /// 规则串：`>` 分隔的优先级层级，命中第一个层级决定种子顺序。
  let rule_string: String?
  /// 适用媒体类型：全部/电影/电视剧/音乐。
  let media_type: String?
  /// 适用媒体类别。
  let category: String?

  init(name: String, rule_string: String? = nil, media_type: String? = nil, category: String? = nil) {
    self.name = name
    self.rule_string = rule_string
    self.media_type = media_type
    self.category = category
  }
}

struct SubscribeRequest: Codable {
  /// 名称
  let name: String
  /// 类型
  let type: String
  /// 年份
  let year: String?
  /// TMDB ID
  let tmdbid: Int?
  /// 豆瓣ID
  let doubanid: String?
  /// Bangumi ID
  let bangumiid: Int?
  /// AniList ID
  let anilistid: Int?
  /// 统一媒体来源
  let media_source: String?
  /// 来源原生 ID
  let media_id: String?
  /// 媒体 ID fallback
  let mediaid: String?
  /// 季号
  let season: Int?
  /// 是否洗版，数字或者boolean
  let best_version: Int?
  /// 是否仅洗全集，数字或者boolean
  let best_version_full: Int?
  /// 剧集组
  let episode_group: String?

  init(
    name: String,
    type: String,
    year: String? = nil,
    tmdbid: Int? = nil,
    doubanid: String? = nil,
    bangumiid: Int? = nil,
    anilistid: Int? = nil,
    media_source: String? = nil,
    media_id: String? = nil,
    mediaid: String? = nil,
    season: Int? = nil,
    best_version: Int? = nil,
    best_version_full: Int? = nil,
    episode_group: String? = nil
  ) {
    self.name = name
    self.type = type
    self.year = year
    self.tmdbid = tmdbid
    self.doubanid = doubanid
    self.bangumiid = bangumiid
    self.anilistid = anilistid
    self.media_source = media_source
    self.media_id = media_id
    self.mediaid = mediaid
    self.season = season
    self.best_version = best_version
    self.best_version_full = best_version_full
    self.episode_group = episode_group
  }
}

/// 订阅最近一次搜索的执行状态，v3.0.0 起随订阅列表返回，搜完后一直保留到下一次搜索。只解码 TV 用到的字段。
/// 到了哪一步见 `outcome`。
nonisolated struct SubscribeExecutionStatus: Decodable, Hashable {
  let source: String?
  let batch_id: String?
  var state: String? = nil
  var phase: String? = nil
  var updated_at: String? = nil
  /// 排队或等站点时，下一次开始的时间。
  var next_run_at: String? = nil
  var error: String? = nil
  /// 这次搜索添加的下载数。旧版 MoviePilot 没有这个字段，缺失不等于 0。
  var submitted_count: Int? = nil
}

nonisolated struct Subscribe: Decodable, Identifiable, Hashable {
  struct ImageURLs: Hashable {
    let poster: URL?
  }

  /// 订阅ID
  var id: Int?
  /// 订阅名称
  var name: String
  /// 订阅年份
  var year: String?
  /// 订阅类型 电影/电视剧
  var type: String
  /// 搜索关键字
  var keyword: String?
  /// 季号
  var season: Int?
  /// 海报
  var poster: String?
  // 背景图
  var backdrop: String?
  /// 评分
  var vote: Double?
  /// 状态：N-新建 R-订阅中 P-待定 S-暂停
  var state: String?
  // 最后更新时间
  var last_update: String?
  /// 订阅用户
  var username: String?
  /// 创建时间
  var date: String?
  /// 总集数
  var total_episode: Int?
  /// 开始集数
  var start_episode: Int?
  /// 缺失集数
  var lack_episode: Int?
  /// 已完成集数，后端响应派生字段，保存订阅时不写回。
  var completed_episode: Int?
  /// 后端维护的已下载/状态附加信息；公共写入 DTO 不发送。
  var note: JSONValue?
  /// TMDB ID
  var tmdbid: Int?
  /// 豆瓣ID
  var doubanid: String?
  /// Bangumi ID
  var bangumiid: Int?
  /// AniList ID
  var anilistid: Int?
  /// 统一媒体来源
  var media_source: String?
  /// 来源原生 ID
  var media_id: String?
  /// 质量
  var quality: String?
  /// 分辨率
  var resolution: String?
  /// 特效
  var effect: String?
  /// 包含
  var include: String?
  /// 排除
  var exclude: String?
  /// 订阅站点
  var sites: [Int]?
  /// 下载器
  var downloader: String?
  /// 保存目录
  var save_path: String?
  /// 是否洗版 (后端返回 0/1 整数作为布尔值使用)
  var best_version: Int?
  /// 是否仅洗全集 (后端返回 0/1 整数作为布尔值使用)
  var best_version_full: Int?
  /// 当前洗版优先级，后端维护；公共写入 DTO 不发送。
  var current_priority: Int?
  /// 过滤规则组
  var filter_groups: [String]?
  /// 自定义识别词
  var custom_words: String?
  /// 描述
  var description: String?
  /// 用户可编辑的过滤规则配置；编辑保存时保留或更新。
  var filter: String?
  /// 自定义剧集组
  var episode_group: String?
  /// 使用 imdbid 搜索
  var search_imdbid: Int?
  /// 自定义媒体类别
  var media_category: String?

  /// 媒体ID标识 (如 tmdb:1234)
  var mediaid: String?
  /// 洗版订阅的剧集优先级状态；公共写入 DTO 不发送。
  var episode_priority: [String: Int]?
  /// 订阅列表附带的最近一次搜索状态（订阅详情不带）。搜索已被后端受理但 TV 丢失回执时，可从这里恢复批次。
  var execution_status: SubscribeExecutionStatus? = nil

  /// 定时搜索间隔（小时），nil 跟随系统设置
  var search_interval: Int?
  /// 音乐实体类型：recording 单曲、album 专辑
  var music_type: String?
  /// 专辑预期总曲目数
  var total_tracks: Int?
  /// 音乐音质等级
  var audio_quality: String?
  /// 音频格式正则
  var audio_format: String?
  /// 最低码率（bps）
  var min_bitrate: Int?
  /// 最低位深（bit）
  var min_bit_depth: Int?
  /// 最低采样率（Hz）
  var min_sample_rate: Int?
  /// 自定义媒体类别稳定标识
  var media_category_id: String?

  /// 图片 URL 在主线程按当前图片设置计算，避免后台 JSON 解码访问主线程 APIService。
  @MainActor func imageURLs(using apiService: APIService) -> ImageURLs {
    ImageURLs(poster: apiService.getSubscribePosterImageUrl(poster: poster))
  }

  enum CodingKeys: String, CodingKey {
    case id, name, year, type, keyword, season, poster, backdrop, state, last_update,
      vote, total_episode, start_episode, lack_episode, completed_episode, note, tmdbid, doubanid,
      bangumiid, anilistid, media_source, media_id,
      quality, resolution, effect, include, exclude, sites, downloader, save_path, best_version,
      best_version_full, current_priority, filter_groups, custom_words, description, filter,
      episode_group, search_imdbid, media_category, mediaid, episode_priority, username, date,
      search_interval, music_type, total_tracks, audio_quality, audio_format, min_bitrate,
      min_bit_depth, min_sample_rate, media_category_id, execution_status
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decodeIfPresent(Int.self, forKey: .id)
    name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
    year = try container.decodeIfPresent(String.self, forKey: .year)
    type = try container.decodeIfPresent(String.self, forKey: .type) ?? ""
    keyword = try container.decodeIfPresent(String.self, forKey: .keyword)
    season = try container.decodeIfPresent(Int.self, forKey: .season)
    poster = try container.decodeIfPresent(String.self, forKey: .poster)
    backdrop = try container.decodeIfPresent(String.self, forKey: .backdrop)
    vote = try container.decodeIfPresent(Double.self, forKey: .vote)
    state = try container.decodeIfPresent(String.self, forKey: .state)
    last_update = try container.decodeIfPresent(String.self, forKey: .last_update)
    username = try container.decodeIfPresent(String.self, forKey: .username)
    date = try container.decodeIfPresent(String.self, forKey: .date)
    total_episode = try container.decodeIfPresent(Int.self, forKey: .total_episode)
    start_episode = try container.decodeIfPresent(Int.self, forKey: .start_episode)
    lack_episode = try container.decodeIfPresent(Int.self, forKey: .lack_episode)
    completed_episode = try container.decodeIfPresent(Int.self, forKey: .completed_episode)
    if container.contains(.note) {
      note =
        try container.decodeNil(forKey: .note)
        ? .null
        : container.decode(JSONValue.self, forKey: .note)
    } else {
      note = nil
    }
    tmdbid = try container.decodeIfPresent(Int.self, forKey: .tmdbid)
    doubanid = try container.decodeIfPresent(String.self, forKey: .doubanid)
    bangumiid = try container.decodeIfPresent(Int.self, forKey: .bangumiid)
    anilistid = try container.decodeIfPresent(Int.self, forKey: .anilistid)
    media_source = try container.decodeIfPresent(String.self, forKey: .media_source)
    media_id = try container.decodeIfPresent(String.self, forKey: .media_id)
    quality = try container.decodeIfPresent(String.self, forKey: .quality)
    resolution = try container.decodeIfPresent(String.self, forKey: .resolution)
    effect = try container.decodeIfPresent(String.self, forKey: .effect)
    include = try container.decodeIfPresent(String.self, forKey: .include)
    exclude = try container.decodeIfPresent(String.self, forKey: .exclude)
    sites = try container.decodeIfPresent([Int].self, forKey: .sites)
    downloader = try container.decodeIfPresent(String.self, forKey: .downloader)
    save_path = try container.decodeIfPresent(String.self, forKey: .save_path)
    best_version = try container.decodeIfPresent(Int.self, forKey: .best_version)
    best_version_full = try container.decodeIfPresent(Int.self, forKey: .best_version_full)
    current_priority = try container.decodeIfPresent(Int.self, forKey: .current_priority)
    filter_groups = try container.decodeIfPresent([String].self, forKey: .filter_groups)
    custom_words = try container.decodeIfPresent(String.self, forKey: .custom_words)
    description = try container.decodeIfPresent(String.self, forKey: .description)
    filter = try container.decodeIfPresent(String.self, forKey: .filter)
    episode_group = try container.decodeIfPresent(String.self, forKey: .episode_group)
    search_imdbid = try container.decodeIfPresent(Int.self, forKey: .search_imdbid)
    media_category = try container.decodeIfPresent(String.self, forKey: .media_category)
    mediaid = try container.decodeIfPresent(String.self, forKey: .mediaid)
    episode_priority = try container.decodeIfPresent([String: Int].self, forKey: .episode_priority)
    execution_status = try? container.decodeIfPresent(SubscribeExecutionStatus.self, forKey: .execution_status)
    search_interval = try container.decodeIfPresent(Int.self, forKey: .search_interval)
    music_type = try container.decodeIfPresent(String.self, forKey: .music_type)
    total_tracks = try container.decodeIfPresent(Int.self, forKey: .total_tracks)
    audio_quality = try container.decodeIfPresent(String.self, forKey: .audio_quality)
    audio_format = try container.decodeIfPresent(String.self, forKey: .audio_format)
    min_bitrate = try container.decodeIfPresent(Int.self, forKey: .min_bitrate)
    min_bit_depth = try container.decodeIfPresent(Int.self, forKey: .min_bit_depth)
    min_sample_rate = try container.decodeIfPresent(Int.self, forKey: .min_sample_rate)
    media_category_id = try container.decodeIfPresent(String.self, forKey: .media_category_id)
  }

  /// 成员初始化器，用于手动创建订阅。
  init(
    id: Int? = nil, name: String, year: String? = nil, type: String, season: Int? = nil,
    poster: String? = nil, vote: Double? = nil, state: String? = nil, last_update: String? = nil,
    username: String? = nil, date: String? = nil,
    completed_episode: Int? = nil, note: JSONValue? = nil,
    tmdbid: Int? = nil, doubanid: String? = nil, bangumiid: Int? = nil,
    anilistid: Int? = nil, media_source: String? = nil, media_id: String? = nil,
    best_version: Int? = nil, best_version_full: Int? = nil, episode_group: String? = nil,
    backdrop: String? = nil, keyword: String? = nil, total_episode: Int? = nil,
    start_episode: Int? = nil, lack_episode: Int? = nil, quality: String? = nil,
    resolution: String? = nil, effect: String? = nil, include: String? = nil,
    exclude: String? = nil, sites: [Int]? = nil, downloader: String? = nil,
    save_path: String? = nil, filter_groups: [String]? = nil,
    custom_words: String? = nil, description: String? = nil,
    search_imdbid: Int? = nil, media_category: String? = nil, mediaid: String? = nil,
    episode_priority: [String: Int]? = nil, current_priority: Int? = nil, filter: String? = nil,
    search_interval: Int? = nil, music_type: String? = nil, total_tracks: Int? = nil,
    audio_quality: String? = nil, audio_format: String? = nil, min_bitrate: Int? = nil,
    min_bit_depth: Int? = nil, min_sample_rate: Int? = nil, media_category_id: String? = nil
  ) {
    self.id = id
    self.name = name
    self.year = year
    self.type = type
    self.season = season
    self.poster = poster
    self.vote = vote
    self.state = state
    self.last_update = last_update
    self.username = username
    self.date = date
    self.completed_episode = completed_episode
    self.note = note
    self.tmdbid = tmdbid
    self.doubanid = doubanid
    self.bangumiid = bangumiid
    self.anilistid = anilistid
    self.media_source = media_source
    self.media_id = media_id
    self.best_version = best_version
    self.best_version_full = best_version_full
    self.current_priority = current_priority
    self.episode_group = episode_group
    self.backdrop = backdrop
    self.keyword = keyword
    self.total_episode = total_episode
    self.start_episode = start_episode
    self.lack_episode = lack_episode
    self.quality = quality
    self.resolution = resolution
    self.effect = effect
    self.include = include
    self.exclude = exclude
    self.sites = sites
    self.downloader = downloader
    self.save_path = save_path
    self.filter_groups = filter_groups
    self.custom_words = custom_words
    self.description = description
    self.filter = filter
    self.search_imdbid = search_imdbid
    self.media_category = media_category
    self.mediaid = mediaid
    self.episode_priority = episode_priority
    self.search_interval = search_interval
    self.music_type = music_type
    self.total_tracks = total_tracks
    self.audio_quality = audio_quality
    self.audio_format = audio_format
    self.min_bitrate = min_bitrate
    self.min_bit_depth = min_bit_depth
    self.min_sample_rate = min_sample_rate
    self.media_category_id = media_category_id

  }

  /// 解析订阅记录的主媒体身份，严格遵循 Web 订阅卡片的来源优先级。
  /// - 对应前端: `getMediaId()` in `SubscribeCard.vue`
  /// - 选择规则: 优先 `media_source`/`media_id`，其次 TMDB、豆瓣、Bangumi、AniList，最后回退 `mediaid`。
  var identity: MediaIdentity? {
    MediaIdentifier.resolve(
      source: media_source,
      mediaId: media_id,
      tmdbId: MediaIdentifier.truthyNumericIdentifier(tmdbid),
      doubanId: doubanid,
      bangumiId: MediaIdentifier.truthyNumericIdentifier(bangumiid),
      anilistId: MediaIdentifier.truthyNumericIdentifier(anilistid),
      legacyMediaId: mediaid
    )
  }

  /// 生成用于订阅查询、取消和详情跳转的统一媒体键。
  var apiMediaId: String? {
    identity?.mediaKey
  }

  /// 生成新增订阅请求，完整保留当前订阅的来源身份与洗版设置。
  @MainActor var addRequest: SubscribeRequest {
    SubscribeRequest(
      name: name,
      type: type,
      year: year,
      tmdbid: tmdbid,
      doubanid: doubanid,
      bangumiid: bangumiid,
      anilistid: anilistid,
      media_source: identity?.source,
      media_id: identity?.mediaId,
      mediaid: mediaid,
      season: season,
      best_version: best_version,
      best_version_full: best_version_full,
      episode_group: episode_group
    )
  }

  func navigationMediaInfo() -> MediaInfo {
    let tmdbId = MediaIdentifier.validNumericIdentifier(tmdbid)
    let doubanId = MediaIdentifier.normalizedString(doubanid)
    let bangumiId = MediaIdentifier.validNumericIdentifier(bangumiid)
    let anilistId = MediaIdentifier.validNumericIdentifier(anilistid)
    let canonicalSource = MediaIdentifier.normalizeSource(media_source).flatMap {
      $0 == "0" ? nil : $0
    }
    let canonicalMediaId = MediaIdentifier.normalizedString(media_id).flatMap { id -> String? in
      guard Int(id).map({ $0 > 0 }) ?? true else { return nil }
      return id
    }
    let hasCanonicalIdentity = canonicalSource != nil && canonicalMediaId != nil
    let resolvedIdentity = MediaIdentifier.resolve(
      source: hasCanonicalIdentity ? canonicalSource : nil,
      mediaId: hasCanonicalIdentity ? canonicalMediaId : nil,
      tmdbId: tmdbId,
      doubanId: doubanId,
      bangumiId: bangumiId,
      anilistId: anilistId,
      legacyMediaId: mediaid
    )
    return MediaInfo(
      tmdb_id: tmdbId,
      douban_id: doubanId,
      bangumi_id: bangumiId,
      anilist_id: anilistId,
      imdb_id: nil,
      tvdb_id: nil,
      source: resolvedIdentity?.source,
      mediaid_prefix: nil,
      media_id: resolvedIdentity?.mediaId,
      title: name,
      original_title: nil,
      original_name: nil,
      names: nil,
      type: type,
      year: year,
      season: season,
      poster_path: nil,
      backdrop_path: nil,
      overview: description,
      vote_average: nil,
      popularity: nil,
      season_info: nil,
      collection_id: nil,
      directors: nil,
      actors: nil,
      episode_group: episode_group,
      runtime: nil,
      release_date: nil,
      original_language: nil,
      production_countries: nil,
      genres: nil,
      category: nil
    )
  }
}

/// 剧集分组信息（分季订阅逻辑）
nonisolated struct EpisodeGroup: Codable, Identifiable, Hashable, Sendable {
  let id: String
  let name: String
  let group_count: Int
  let episode_count: Int

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    if let idInt = try? container.decode(Int.self, forKey: .id) {
      self.id = String(idInt)
    } else {
      self.id = try container.decode(String.self, forKey: .id)
    }
    self.name = try container.decode(String.self, forKey: .name)
    self.group_count = try container.decode(Int.self, forKey: .group_count)
    self.episode_count = try container.decode(Int.self, forKey: .episode_count)
  }

  enum CodingKeys: String, CodingKey {
    case id, name, group_count, episode_count
  }
}

struct AddDownloadRequest: Codable {
  let torrent_in: TorrentInfo
  let downloader: String?
  let save_path: String?
  let media_in: MediaInfo?
  let tmdbid: Int?
  let doubanid: String?
  let bangumiid: Int?
  let anilistid: Int?
  let media_source: String?
  let media_id: String?
  /// 用户已确认「无法识别也继续下载」时为 true。其余情况保持 nil，合成的编码器会整个省略
  /// 这个键，旧版本后端和 v2 协议收到的请求体与改动前一致。
  var allow_unrecognized: Bool? = nil

  /// 确认后重发：其余字段原样保留，只补 `allow_unrecognized`。
  func allowingUnrecognizedMedia() -> AddDownloadRequest {
    var copy = self
    copy.allow_unrecognized = true
    return copy
  }
}

/// 演职人员模型
nonisolated struct Person: Codable, Identifiable, Hashable {
  struct ImageURLs: Hashable {
    let profile: URL?
  }

  /// 来源：themoviedb、douban、bangumi、anilist
  let source: String?
  /// ID
  let raw_id: String?
  /// 名称
  let name: String?
  /// 别名
  let latin_name: String?
  /// 角色
  var character: String?
  /// TMDB job
  var job: String?
  // douban
  // 角色
  let roles: [String]?
  /// themoviedb图片
  let profile_path: String?
  /// 原名
  let original_name: String?
  /// 部门
  let known_for_department: String?
  /// 出生地
  let place_of_birth: String?
  /// 热度
  let popularity: Double?
  /// 详情
  let biography: String?
  /// 生日
  let birthday: String?
  /// 别名
  let also_known_as: [String]?
  /// 图片
  let avatar: PersonAvatar?
  /// 图片资源（大图/常规），适用于豆瓣、Bangumi 平台
  let images: BangumiImages?

  // 计算属性作为 Identifiable 的 ID，保证稳定性
  let id: String

  /// 图片 URL 在主线程按当前图片设置计算，避免后台 JSON 解码访问主线程 APIService。
  @MainActor func imageURLs(using apiService: APIService) -> ImageURLs {
    ImageURLs(
      profile: apiService.getPersonImageURL(
        source: source,
        profilePath: profile_path,
        avatar: avatar,
        images: images
      )
    )
  }

  /// 人物排序、搜索准入和卡片渲染共用最终头像 URL。仅检查字段是否存在会误收
  /// TMDB 的空 `images`、豆瓣默认头像或只有 `large` 的 Bangumi 图片。
  /// 只认 `profile_path` 又会把其他来源实际能显示头像的人排到后面，甚至从最佳结果中排除。
  @MainActor func hasUsableProfileImage(using apiService: APIService) -> Bool {
    imageURLs(using: apiService).profile != nil
  }

  enum CodingKeys: String, CodingKey {
    case source
    case raw_id = "id"
    case name
    case latin_name
    case character
    case job
    case roles
    case profile_path
    case original_name
    case known_for_department
    case place_of_birth
    case popularity
    case biography
    case birthday
    case also_known_as
    case avatar
    case images
  }

  init(from decoder: Decoder) throws {
    // 性能优化：首先检查容器类型
    if let container = try? decoder.singleValueContainer(),
      let nameString = try? container.decode(String.self)
    {
      self.source = nil
      self.raw_id = nil
      self.name = nameString
      self.latin_name = nil
      self.character = nil
      self.job = nil
      self.roles = nil
      self.profile_path = nil
      self.original_name = nil
      self.known_for_department = nil
      self.place_of_birth = nil
      self.popularity = nil
      self.biography = nil
      self.birthday = nil
      self.also_known_as = nil
      self.avatar = nil
      self.images = nil
      self.id = "name-\(nameString)"
      return
    }

    let keyedContainer = try decoder.container(keyedBy: CodingKeys.self)
    self.source = try keyedContainer.decodeIfPresent(String.self, forKey: .source)

    // raw_id 兼容处理
    var parsedId: String? = nil
    if let idInt = try? keyedContainer.decode(Int.self, forKey: .raw_id) {
      parsedId = String(idInt)
    } else {
      parsedId = try keyedContainer.decodeIfPresent(String.self, forKey: .raw_id)
    }
    self.raw_id = parsedId

    self.name = try keyedContainer.decodeIfPresent(String.self, forKey: .name)
    self.latin_name = try keyedContainer.decodeIfPresent(String.self, forKey: .latin_name)
    self.character = try keyedContainer.decodeIfPresent(String.self, forKey: .character)
    self.job = try keyedContainer.decodeIfPresent(String.self, forKey: .job)
    self.roles = try keyedContainer.decodeIfPresent([String].self, forKey: .roles)
    self.profile_path = try keyedContainer.decodeIfPresent(String.self, forKey: .profile_path)
    self.original_name = try keyedContainer.decodeIfPresent(String.self, forKey: .original_name)
    self.known_for_department = try keyedContainer.decodeIfPresent(
      String.self, forKey: .known_for_department)
    self.place_of_birth = try keyedContainer.decodeIfPresent(String.self, forKey: .place_of_birth)
    self.popularity = try keyedContainer.decodeIfPresent(Double.self, forKey: .popularity)
    self.biography = try keyedContainer.decodeIfPresent(String.self, forKey: .biography)
    self.birthday = try keyedContainer.decodeIfPresent(String.self, forKey: .birthday)
    self.also_known_as = try keyedContainer.decodeIfPresent([String].self, forKey: .also_known_as)
    // 头像只是展示信息；无法识别的可选头像不能拖垮整个人物或媒体数组。
    self.avatar = try? keyedContainer.decodeIfPresent(PersonAvatar.self, forKey: .avatar)
    self.images = try keyedContainer.decodeIfPresent(BangumiImages.self, forKey: .images)

    // 恢复稳定的内部标识符逻辑
    if let pid = parsedId {
      self.id = "\(self.source ?? "unknown")-\(pid)"
    } else {
      self.id = "name-\(self.name ?? UUID().uuidString)"
    }

  }

  /// 成员初始化器，用于创建或修改演职人员实例。
  init(
    source: String?, raw_id: String?, name: String?, latin_name: String?,
    character: String?, job: String?, roles: [String]?, profile_path: String?,
    original_name: String?, known_for_department: String?, place_of_birth: String?,
    popularity: Double?, biography: String?, birthday: String?, also_known_as: [String]?,
    avatar: PersonAvatar?, images: BangumiImages?, id: String
  ) {
    self.source = source
    self.raw_id = raw_id
    self.name = name
    self.latin_name = latin_name
    self.character = character
    self.job = job
    self.roles = roles
    self.profile_path = profile_path
    self.original_name = original_name
    self.known_for_department = known_for_department
    self.place_of_birth = place_of_birth
    self.popularity = popularity
    self.biography = biography
    self.birthday = birthday
    self.also_known_as = also_known_as
    self.avatar = avatar
    self.images = images
    self.id = id

  }

  /// 按最终人物身份去重；`id` 已包含来源与原始 ID，可保留跨来源同号人物。
  static func deduplicate(_ items: [Person], existingIDs: inout Set<String>) -> [Person] {
    items.filter { existingIDs.insert($0.id).inserted }
  }

  /// 规范化人物详情路由来源；显式但不受支持的来源不会被父媒体覆盖。
  func resolvingRouteSource(fallback: String?) -> Person {
    let declaredSource = MediaIdentifier.normalizedString(source)
    let candidateSource = declaredSource == nil ? fallback : source
    guard let resolvedSource = Self.supportedRouteSource(candidateSource), source != resolvedSource
    else {
      return self
    }

    return Person(
      source: resolvedSource,
      raw_id: raw_id,
      name: name,
      latin_name: latin_name,
      character: character,
      job: job,
      roles: roles,
      profile_path: profile_path,
      original_name: original_name,
      known_for_department: known_for_department,
      place_of_birth: place_of_birth,
      popularity: popularity,
      biography: biography,
      birthday: birthday,
      also_known_as: also_known_as,
      avatar: avatar,
      images: images,
      id: raw_id.map { "\(resolvedSource)-\($0)" } ?? id
    )
  }

  /// 用人物详情补充展示字段，但始终保留入口人物的路由身份和已有数据。
  func mergingDetails(from detail: Person) -> Person {
    func nonEmpty(_ value: String?, fallback: String?) -> String? {
      guard let value, !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
        return fallback
      }
      return value
    }

    func nonEmpty(_ value: [String]?, fallback: [String]?) -> [String]? {
      guard let value, !value.isEmpty else { return fallback }
      return value
    }

    func usable(_ avatar: PersonAvatar?) -> PersonAvatar? {
      guard let avatar,
        !avatar.urlValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      else {
        return nil
      }
      return avatar
    }

    func usable(_ images: BangumiImages?) -> BangumiImages? {
      guard let images else { return nil }
      let values = [images.large, images.common, images.medium, images.small, images.grid]
      guard values.contains(where: { value in
        guard let value else { return false }
        return !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      }) else {
        return nil
      }
      return images
    }

    let mergedAvatar = usable(avatar) ?? usable(detail.avatar)

    let mergedImages = usable(images) ?? usable(detail.images)

    return Person(
      source: source,
      raw_id: raw_id,
      name: nonEmpty(detail.name, fallback: name),
      latin_name: nonEmpty(detail.latin_name, fallback: latin_name),
      character: nonEmpty(detail.character, fallback: character),
      job: nonEmpty(detail.job, fallback: job),
      roles: nonEmpty(detail.roles, fallback: roles),
      profile_path: nonEmpty(detail.profile_path, fallback: profile_path),
      original_name: nonEmpty(detail.original_name, fallback: original_name),
      known_for_department: nonEmpty(
        detail.known_for_department, fallback: known_for_department),
      place_of_birth: nonEmpty(detail.place_of_birth, fallback: place_of_birth),
      popularity: detail.popularity ?? popularity,
      biography: nonEmpty(detail.biography, fallback: biography),
      birthday: nonEmpty(detail.birthday, fallback: birthday),
      also_known_as: nonEmpty(detail.also_known_as, fallback: also_known_as),
      avatar: mergedAvatar,
      images: mergedImages,
      id: id
    )
  }

  private static func supportedRouteSource(_ source: String?) -> String? {
    guard let source = MediaIdentifier.normalizeSource(source) else { return nil }
    switch source {
    case "themoviedb", "douban", "bangumi", "anilist":
      return source
    default:
      return nil
    }
  }

  static func == (lhs: Person, rhs: Person) -> Bool {
    lhs.id == rhs.id
  }

  func hash(into hasher: inout Hasher) {
    hasher.combine(id)
  }
}

struct BangumiImages: Codable, Hashable {
  let large: String?
  let common: String?
  let medium: String?
  let small: String?
  let grid: String?

  enum CodingKeys: String, CodingKey {
    case large
    case common
    case medium
    case small
    case grid
  }

  init(large: String?, common: String?, medium: String?, small: String?, grid: String?) {
    self.large = large
    self.common = common
    self.medium = medium
    self.small = small
    self.grid = grid
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    self.large = try Self.decodeImageURL(from: container, forKey: .large)
    self.common = try Self.decodeImageURL(from: container, forKey: .common)
    self.medium = try Self.decodeImageURL(from: container, forKey: .medium)
    self.small = try Self.decodeImageURL(from: container, forKey: .small)
    self.grid = try Self.decodeImageURL(from: container, forKey: .grid)
  }

  private static func decodeImageURL(
    from container: KeyedDecodingContainer<CodingKeys>,
    forKey key: CodingKeys
  ) throws -> String? {
    if let stringValue = try? container.decodeIfPresent(String.self, forKey: key) {
      return stringValue
    }
    if let objectValue = try? container.decodeIfPresent(ImageObject.self, forKey: key) {
      return objectValue.url
    }
    return nil
  }

  private struct ImageObject: Codable, Hashable {
    let url: String?
  }
}

/// 演职人员头像数据源
nonisolated enum PersonAvatar: Codable, Hashable {
  case url(String)
  case object(normal: String)

  var urlValue: String {
    switch self {
    case .url(let url), .object(let url):
      return url
    }
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let urlString = try? container.decode(String.self) {
      self = .url(urlString)
    } else if let dict = try? container.decode([String: JSONValue].self),
      let url = ["normal", "large", "medium", "small", "url"]
        .compactMap({ dict[$0]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) })
        .first(where: { !$0.isEmpty })
    {
      // 豆瓣等来源可能在图片对象中混入 width/height；这里只读取已知 URL 字段。
      self = .object(normal: url)
    } else {
      throw DecodingError.typeMismatch(
        PersonAvatar.self,
        DecodingError.Context(
          codingPath: decoder.codingPath,
          debugDescription: "期望字符串或带有图片 URL 的对象"))
    }
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .url(let url):
      try container.encode(url)
    case .object(let normal):
      try container.encode(["normal": normal])
    }
  }
}

/// 资源搜索请求参数
struct ResourceSearchRequest: Hashable, Codable {
  let keyword: String
  let type: String?
  let area: String?
  let title: String?
  let year: String?
  let season: Int?
  let mediaInfo: MediaInfo?
  var sites: String?

  static func byTitle(for item: MediaInfo, sites: String?) -> Self? {
    guard let keyword = item.resourceSearchTitle else { return nil }
    return Self(keyword: keyword, type: item.type, area: nil, title: nil, year: nil,
      season: nil, mediaInfo: nil, sites: sites)
  }
}

/// 缺少的媒体库信息（检查分季状态时返回）
struct NotExistMediaInfo: Codable {
  /// 季
  let season: Int
  /// 剧集列表
  let episodes: [Int]
  /// 总集数
  let total_episode: Int
  /// 开始集
  let start_episode: Int
}

/// 系统环境变量
struct SystemEnv: Codable {
  let VERSION: String?
  var APP_EDITION: String?
}

/// 全局应用设置
struct GlobalSettings: Codable {
  var TMDB_IMAGE_DOMAIN: String?
  var BANGUMI_PROXY_ENABLE: FlexibleBool?
  var BANGUMI_IMAGE_DOMAIN: String?
  var BACKEND_VERSION: String?
  var APP_EDITION: String?
  var edition: MoviePilotEdition { MoviePilotEdition(APP_EDITION) }
  var isAiRedoEnabled: Bool { edition != .lite && AI_AGENT_ENABLE?.value == true }
  var FRONTEND_VERSION: String?
  var BACKEND_DEV: Bool?
  /// ⚠️ **注意：请勿直接使用此值！**
  /// 由于 tvOS 17.x 及更早版本存在 WEBP 图片解码的兼容性问题，
  /// 图片缓存是否启用以所属客户端的 `useImageCache` 为准。
  /// 该属性已集成了版本判断逻辑，可确保在旧版系统上自动禁用缓存。
  var GLOBAL_IMAGE_CACHE: FlexibleBool?
  var RECOGNIZE_SOURCE: String?
  var USER_UNIQUE_ID: String?
  var SUBSCRIBE_SHARE_MANAGE: FlexibleBool?
  var AI_AGENT_ENABLE: FlexibleBool?

  enum CodingKeys: String, CodingKey {
    case TMDB_IMAGE_DOMAIN
    case BANGUMI_PROXY_ENABLE
    case BANGUMI_IMAGE_DOMAIN
    case BACKEND_VERSION
    case APP_EDITION
    case FRONTEND_VERSION
    case BACKEND_DEV
    case GLOBAL_IMAGE_CACHE
    case RECOGNIZE_SOURCE
    case USER_UNIQUE_ID
    case SUBSCRIBE_SHARE_MANAGE
    case AI_AGENT_ENABLE
  }

  mutating func mergeUserSettings(_ userSettings: GlobalSettings) {
    BANGUMI_PROXY_ENABLE = userSettings.BANGUMI_PROXY_ENABLE ?? BANGUMI_PROXY_ENABLE
    BANGUMI_IMAGE_DOMAIN = userSettings.BANGUMI_IMAGE_DOMAIN ?? BANGUMI_IMAGE_DOMAIN
    RECOGNIZE_SOURCE = userSettings.RECOGNIZE_SOURCE ?? RECOGNIZE_SOURCE
    USER_UNIQUE_ID = userSettings.USER_UNIQUE_ID ?? USER_UNIQUE_ID
    SUBSCRIBE_SHARE_MANAGE = userSettings.SUBSCRIBE_SHARE_MANAGE ?? SUBSCRIBE_SHARE_MANAGE
    AI_AGENT_ENABLE = edition == .lite ? nil : userSettings.AI_AGENT_ENABLE ?? AI_AGENT_ENABLE
  }
}

/// 分季订阅请求参数
struct SubscribeSeasonRequest: Hashable, Codable {
  /// 收藏单季要用的媒体库剧集条目。
  enum FavoriteSeries: Hashable, Codable {
    /// 页面自己查入库情况。
    case lookup(sourceSeason: Int? = nil, child: FavoriteTarget? = nil)
    /// 详情页已经有结论，nil 表示不能收藏。
    case known(FavoriteTarget?)

    var target: FavoriteTarget? {
      if case .known(let target) = self { return target }
      return nil
    }
  }

  let mediaInfo: MediaInfo
  let initialSeason: Int?
  let initialEpisodeGroup: String?
  var seriesSource = FavoriteSeries.lookup()
}

struct MediaEpisodeGridRequest: Hashable, Codable {
  let mediaInfo: MediaInfo
  let tmdbID: Int
  let initialSeason: Int?
  let initialEpisodeGroup: String?
  let initialEpisodeOffset: Int?
  /// 详情页打开展开页时的按集播放和试看；没有应用内播放时为 nil。
  var playback: EpisodePlaybackSource? = nil
  /// 详情页的默认顺序季目录（见 `MediaDetailEpisodesView.defaultSeasons`），展开页和详情页的集列表行看到的季一样。
  var defaultSeasons: [TmdbSeason]? = nil
  var seriesSource = SubscribeSeasonRequest.FavoriteSeries.known(nil)
}

// MARK: - Transfer History Models

struct TransferHistoryResponse: Codable {
  let list: [TransferHistory]
  let total: Int
}

struct TransferHistory: Codable, Identifiable {
  // ID
  let id: Int
  // 标题
  let title: String?
  // 类型：电影、电视剧
  let type: String?
  private(set) var media_source: String? = nil
  private(set) var media_id: String? = nil
  // 季Sxx
  let seasons: String?
  // 集Exx
  let episodes: String?
  // 二级分类
  let category: String?
  // 源目录
  let src: String?
  // 目的目录
  let dest: String?
  // 源存储
  let src_storage: String?
  // 目标存储
  let dest_storage: String?
  // 转移模式link/copy/move/softlink/reflink/rclone_copy/rclone_move
  let mode: String?
  // 状态 1-成功，0-失败
  let status: FlexibleBool
  // 失败原因
  let errmsg: String?
  // 源文件项
  let src_fileitem: FileItem?
  // 目标文件项
  let dest_fileitem: FileItem?

  // 历史可能只有存储和路径。保留清理范围，但不把不完整的对象当作可提交的文件。
  struct SparseLocation: Decodable, Equatable {
    let path: String?
    let storage: String?
  }
  private(set) var sparseSource: SparseLocation? = nil
  private(set) var sparseDestination: SparseLocation? = nil
  var episode_format: String? = nil
  var episode_detail: String? = nil
  var episode_offset: String? = nil
  var episode_part: String? = nil
  // 日期
  let date: String?

  enum CodingKeys: String, CodingKey {
    case id, title, type, media_source, media_id, seasons, episodes, category, src, dest
    case src_storage, dest_storage, mode, status, errmsg, src_fileitem, dest_fileitem, date
    case episode_format, episode_detail, episode_offset, episode_part
  }
}

extension TransferHistory {
  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(Int.self, forKey: .id)
    title = try container.decodeIfPresent(String.self, forKey: .title)
    type = try container.decodeIfPresent(String.self, forKey: .type)
    media_source = try? container.decode(String.self, forKey: .media_source)
    media_id = (try? container.decode(FlexibleString.self, forKey: .media_id))?.value
    seasons = try container.decodeIfPresent(String.self, forKey: .seasons)
    episodes = try container.decodeIfPresent(String.self, forKey: .episodes)
    category = try container.decodeIfPresent(String.self, forKey: .category)
    src = try container.decodeIfPresent(String.self, forKey: .src)
    dest = try container.decodeIfPresent(String.self, forKey: .dest)
    src_storage = try container.decodeIfPresent(String.self, forKey: .src_storage)
    dest_storage = try container.decodeIfPresent(String.self, forKey: .dest_storage)
    mode = try container.decodeIfPresent(String.self, forKey: .mode)
    status = try container.decode(FlexibleBool.self, forKey: .status)
    errmsg = try container.decodeIfPresent(String.self, forKey: .errmsg)
    // Web 会保留稀疏历史行；嵌套文件项不可用时只降级该字段，不能拖垮整页。
    src_fileitem = try? container.decodeIfPresent(FileItem.self, forKey: .src_fileitem)
    dest_fileitem = try? container.decodeIfPresent(FileItem.self, forKey: .dest_fileitem)
    if src_fileitem == nil {
      sparseSource = try? container.decodeIfPresent(SparseLocation.self, forKey: .src_fileitem)
    }
    if dest_fileitem == nil {
      sparseDestination = try? container.decodeIfPresent(SparseLocation.self, forKey: .dest_fileitem)
    }
    episode_format = try? container.decodeIfPresent(String.self, forKey: .episode_format)
    episode_detail = try? container.decodeIfPresent(String.self, forKey: .episode_detail)
    episode_offset = try? container.decodeIfPresent(String.self, forKey: .episode_offset)
    episode_part = try? container.decodeIfPresent(String.self, forKey: .episode_part)
    date = try container.decodeIfPresent(String.self, forKey: .date)
  }

  /// ID 可能被 SQLite 复用；执行破坏性操作前用稳定记录字段确认仍是同一条历史。
  func hasSameMutationFingerprint(as other: TransferHistory) -> Bool {
    id == other.id
      && title == other.title
      && type == other.type
      && media_source == other.media_source
      && media_id == other.media_id
      && seasons == other.seasons
      && episodes == other.episodes
      && category == other.category
      && src == other.src
      && dest == other.dest
      && src_storage == other.src_storage
      && dest_storage == other.dest_storage
      && mode == other.mode
      && status == other.status
      && errmsg == other.errmsg
      && src_fileitem == other.src_fileitem
      && dest_fileitem == other.dest_fileitem
      && sparseSource == other.sparseSource
      && sparseDestination == other.sparseDestination
      && episode_format == other.episode_format
      && episode_detail == other.episode_detail
      && episode_offset == other.episode_offset
      && episode_part == other.episode_part
      && date == other.date
  }

  /// 列表卡片、详情标题与重新整理面板共用的季集显示，如「第 1 季第 2 集」「第 1 季第 2-5 集」。
  /// 非电视剧、或季集都读不出时为 nil，调用方据此整段不显示。
  var seasonEpisodeDisplay: String? {
    guard type == "电视剧" else { return nil }
    let text = [seasons, episodes]
      .compactMap { MediaIdentifier.normalizedString($0) }
      .joined(separator: " ")
    return text.isEmpty ? nil : text.formattedSeasonEpisode()
  }

  /// 重新整理时后端实际使用的源文件所在存储：成功且方式含 `move` 的记录改用目标侧文件
  /// （`app/api/endpoints/transfer.py` 的 `_resolve_manual_transfer_source_fileitems`），
  /// 其余记录仍用源侧文件。跨存储判断必须跟这条规则一致，否则同存储会被判成跨存储。
  private var usesDestinationForRedo: Bool { status.value && mode?.contains("move") == true }

  var redoSourceStorage: String? {
    usesDestinationForRedo
      ? redoDestinationStorage ?? src_storage
      : trimmedNonEmpty([src_fileitem?.storage, sparseSource?.storage, src_storage])
  }

  var redoSourcePath: String? {
    if usesDestinationForRedo { return redoDestinationPath }
    return [src_fileitem?.path, sparseSource?.path, src].compactMap { $0 }.first { !$0.isEmpty }
  }

  var redoDestinationStorage: String? {
    trimmedNonEmpty([dest_fileitem?.storage, sparseDestination?.storage, dest_storage])
  }

  private var redoDestinationPath: String? {
    [dest_fileitem?.path, sparseDestination?.path, dest].compactMap { $0 }.first { !$0.isEmpty }
  }

  /// 成功移动的目标已经成为本次源文件，后端不会把它当成旧产物删除。
  var redoCleanupPath: String? {
    usesDestinationForRedo ? nil : redoDestinationPath
  }

  /// 失败记录的后端失败原因：仅失败记录且 trim 后非空白才返回；成功记录与空白原因一律返回 nil。
  /// maxLength 非 nil 时截取前 maxLength 个字符（列表行概览用），nil 返回完整原因（详情页用）。
  func failureReason(maxLength: Int? = nil) -> String? {
    guard !status.value else { return nil }
    guard let reason = trimmedNonEmpty([errmsg]) else { return nil }
    guard let maxLength else { return reason }
    return String(reason.prefix(maxLength))
  }
}

struct FileItem: Codable, Equatable {
  // 文件名
  let name: String
  // 文件路径
  let path: String
  // 类型 dir/file
  let type: String
  // 文件大小
  let size: Int64?
  var storage: String? = nil
}

struct StorageConf: Codable, Hashable {
  /// 稳定实例 ID。MoviePilot v3.3.0 起同一类型可以配置多个实例，旧后端没有这个字段。
  var id: String? = nil
  let name: String
  let type: String

  /// 提交给后端的存储引用：优先实例 ID；旧后端缺 `id` 时回退类型别名（等于该类型的首实例）。
  var reference: String {
    if let id, !id.isEmpty { return id }
    return type
  }
}

/// 订阅分享
extension SubscribeShare {
  /// 面板标题和出错提示里用的名字：分享标题，没有（或只有空白）时用片名。
  var displayTitle: String? {
    MediaIdentifier.normalizedString(share_title) ?? MediaIdentifier.normalizedString(name)
  }

  /// 分享说明、关键词：去掉首尾空白，没有内容时为 nil。面板和「查看完整说明」用同一份。
  var displayComment: String? { MediaIdentifier.normalizedString(share_comment) }
  var displayKeyword: String? { MediaIdentifier.normalizedString(keyword) }

  /// 面板里列出的识别词原文：与 Web 一样保留每行（含注释行），只去掉空行和行首尾空白。
  var displayCustomWords: String? {
    let lines = (custom_words ?? "")
      .split(whereSeparator: \.isNewline)
      .map { $0.trimmingCharacters(in: .whitespaces) }
      .filter { !$0.isEmpty }
    return lines.isEmpty ? nil : lines.joined(separator: "\n")
  }
}

nonisolated struct SubscribeShare: Codable, Identifiable, Hashable {
  struct ImageURLs: Hashable {
    let poster: URL?
  }

  // 分享ID
  var id: String
  // 内部使用的分享ID
  let raw_id: Int?
  // 订阅ID
  let subscribe_id: Int?
  // 分享标题
  let share_title: String?
  // 分享说明
  let share_comment: String?
  // 分享人
  let share_user: String?
  // 分享人唯一ID
  let share_uid: String?
  // 订阅名称
  let name: String?
  // 订阅年份
  let year: String?
  // 订阅类型 电影/电视剧
  let type: String?
  // 搜索关键字
  let keyword: String?
  // TMDB ID
  let tmdbid: Int?
  // 豆瓣ID
  let doubanid: String?
  // Bangumi ID
  let bangumiid: Int?
  // AniList ID
  let anilistid: Int?
  // 统一媒体来源
  let media_source: String?
  // 来源原生 ID
  let media_id: String?
  // 音乐实体类型；影视分享通常为空，Fork 时按 Web 原样回传。
  let music_type: String?
  // 专辑总曲目数；影视分享通常为空。
  let total_tracks: Int?
  // 季号
  let season: Int?
  // 海报
  let poster: String?
  // 背景图
  let backdrop: String?
  // 评分
  let vote: Double?
  // 描述
  let description: String?
  // 过滤规则
  let filter: String?
  // 包含
  let include: String?
  // 排除
  let exclude: String?
  // 质量
  let quality: String?
  // 分辨率
  let resolution: String?
  // 特效
  let effect: String?
  // 音质等级正则；v3 分享对象可写，Fork 必须回传。
  let audio_quality: String?
  // 音频格式正则
  let audio_format: String?
  // 最低码率（bps）
  let min_bitrate: Int?
  // 最低位深（bit）
  let min_bit_depth: Int?
  // 最低采样率（Hz）
  let min_sample_rate: Int?
  // 总集数
  let total_episode: Int?
  // 时间
  let date: String?
  // 自定义识别词
  let custom_words: String?
  // 自定义媒体类别
  let media_category: String?
  // 自定义媒体类别稳定 ID；v3 分享对象可写，Fork 必须回传。
  let media_category_id: String?
  // 复用次数
  let count: Int?
  // 自定义剧集组
  let episode_group: String?

  /// 图片 URL 在主线程按当前图片设置计算，避免后台 JSON 解码访问主线程 APIService。
  @MainActor func imageURLs(using apiService: APIService) -> ImageURLs {
    ImageURLs(poster: apiService.getSubscribePosterImageUrl(poster: poster))
  }

  enum CodingKeys: String, CodingKey {
    case raw_id = "id"
    case subscribe_id, share_title, share_comment, share_user, share_uid, name, year, type, keyword,
      tmdbid,
      doubanid, bangumiid, anilistid, media_source, media_id, music_type, total_tracks, season, poster,
      backdrop, vote,
      description, filter, include, exclude,
      quality,
      resolution, effect, audio_quality, audio_format, min_bitrate, min_bit_depth, min_sample_rate,
      total_episode, date, custom_words, media_category, media_category_id, count,
      episode_group
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    raw_id = try container.decodeIfPresent(Int.self, forKey: .raw_id)
    subscribe_id = try container.decodeIfPresent(Int.self, forKey: .subscribe_id)
    share_title = try container.decodeIfPresent(String.self, forKey: .share_title)
    share_comment = try container.decodeIfPresent(String.self, forKey: .share_comment)
    share_user = try container.decodeIfPresent(String.self, forKey: .share_user)
    share_uid = try container.decodeIfPresent(String.self, forKey: .share_uid)
    name = try container.decodeIfPresent(String.self, forKey: .name)
    year = try container.decodeIfPresent(String.self, forKey: .year)
    type = try container.decodeIfPresent(String.self, forKey: .type)
    keyword = try container.decodeIfPresent(String.self, forKey: .keyword)
    tmdbid = try container.decodeIfPresent(Int.self, forKey: .tmdbid)
    doubanid = try container.decodeIfPresent(String.self, forKey: .doubanid)
    bangumiid = try container.decodeIfPresent(Int.self, forKey: .bangumiid)
    anilistid = try container.decodeIfPresent(Int.self, forKey: .anilistid)
    media_source = try container.decodeIfPresent(String.self, forKey: .media_source)
    media_id = try container.decodeIfPresent(String.self, forKey: .media_id)
    music_type = try container.decodeIfPresent(String.self, forKey: .music_type)
    total_tracks = try container.decodeIfPresent(Int.self, forKey: .total_tracks)
    season = try container.decodeIfPresent(Int.self, forKey: .season)
    poster = try container.decodeIfPresent(String.self, forKey: .poster)
    backdrop = try container.decodeIfPresent(String.self, forKey: .backdrop)
    vote = try container.decodeIfPresent(Double.self, forKey: .vote)
    description = try container.decodeIfPresent(String.self, forKey: .description)
    filter = try container.decodeIfPresent(String.self, forKey: .filter)
    include = try container.decodeIfPresent(String.self, forKey: .include)
    exclude = try container.decodeIfPresent(String.self, forKey: .exclude)
    quality = try container.decodeIfPresent(String.self, forKey: .quality)
    resolution = try container.decodeIfPresent(String.self, forKey: .resolution)
    effect = try container.decodeIfPresent(String.self, forKey: .effect)
    audio_quality = try container.decodeIfPresent(String.self, forKey: .audio_quality)
    audio_format = try container.decodeIfPresent(String.self, forKey: .audio_format)
    min_bitrate = try container.decodeIfPresent(Int.self, forKey: .min_bitrate)
    min_bit_depth = try container.decodeIfPresent(Int.self, forKey: .min_bit_depth)
    min_sample_rate = try container.decodeIfPresent(Int.self, forKey: .min_sample_rate)
    total_episode = try container.decodeIfPresent(Int.self, forKey: .total_episode)
    date = try container.decodeIfPresent(String.self, forKey: .date)
    custom_words = try container.decodeIfPresent(String.self, forKey: .custom_words)
    media_category = try container.decodeIfPresent(String.self, forKey: .media_category)
    media_category_id = try container.decodeIfPresent(String.self, forKey: .media_category_id)
    count = try container.decodeIfPresent(Int.self, forKey: .count)
    episode_group = try container.decodeIfPresent(String.self, forKey: .episode_group)

    // 生成稳定的标识符，防止 tvOS 焦点异常。
    //
    // F-078：只在拿到**正**业务 ID 时才由业务 ID 决定身份（与 `generateUniqueKey` 同款判断，
    // 0/负数不是有效分享号）。缺业务 ID 时走 `shareFallbackIdentity` 拼一个内容身份 ——
    // 不再把可变的 `share_title` 当成分，否则分享人改一次标题，同一条分享就换了身份：
    // 列表里旧卡销毁新卡重建（焦点跳走），复用订阅的 `pendingForkReceipt.shareID` 也随之下次
    // 对不上，用户再点一下会真的多建一个订阅。
    //
    // 内容身份仍然凑不出来（退化输入）时才退回 UUID：宁可让这条记录每次解码都算作新项 ——
    // 去重不生效、最多多出一张重复卡 —— 也不能让它与别的记录撞成同一身份而被去重静默吞掉。
    if let raw_id, raw_id > 0 {
      self.id = "Share-\(raw_id)"
    } else if let fallbackIdentity = Self.shareFallbackIdentity(
      media_source: media_source,
      media_id: media_id,
      tmdbid: tmdbid,
      doubanid: doubanid,
      bangumiid: bangumiid,
      anilistid: anilistid,
      name: name,
      type: type,
      season: season,
      share_uid: share_uid,
      subscribe_id: subscribe_id
    ) {
      self.id = fallbackIdentity
    } else {
      self.id = UUID().uuidString
    }

  }

  /// F-078：缺业务 ID 时的兜底身份，**固定槽位 + 长度前缀**编码。
  ///
  /// 每个字段各占一个槽，缺省写 `n`、有值写 `s<UTF-8 字节数>:<值>` —— 与同文件
  /// `generateUniqueKey` 同一口径。这样「值里含分隔符」和「字段缺省」都不会拼出同一个串，
  /// 槽位顺序则区分是哪个字段。**不能用 `joined(separator:)` 拼可变数量分量**：那样编码
  /// 不可逆，`media_source=mteam` + `media_id=42` 与光秃秃的 `media_id="mteam-42"` 会撞，
  /// 而撞了之后 `deduplicateSubscriptionShareMedia` 直接丢卡、`pendingForkReceipt.shareID`
  /// 还会把另一张卡当成同一条分享去复用错订阅。
  ///
  /// 三类**必须**靠这个身份分开的记录（前两类是外部审查点名的反例）：
  /// 无效媒体 ID 需让位给后面的有效标识（`tmdbid: 0` 不得被 `map(String.init)` 变成真值），
  /// 跨来源同号（不同站点各自从 1 编号）、同剧不同季。
  /// 媒体标识那一槽还**必须带字段名**：否则站点原生 ID `"9001"` 与 `tmdbid: 9001` 会拼成
  /// 同一个分量，两条本不相干的分享就撞上了。
  ///
  /// 必须同时有分享实例 `share_uid` 和正数 `subscribe_id`。本地订阅编号可跨实例重复，
  /// 自由填写的 `share_user` 也不唯一，不能替代实例身份。缺任意一项时退回 UUID，
  /// 接受跨页可能重复，避免不同分享被静默合并。
  ///
  /// `share_title` 不参与：分享人改一次标题不该换身份（旧卡销毁重建会让焦点跳走）。
  nonisolated private static func shareFallbackIdentity(
    media_source: String?,
    media_id: String?,
    tmdbid: Int?,
    doubanid: String?,
    bangumiid: Int?,
    anilistid: Int?,
    name: String?,
    type: String?,
    season: Int?,
    share_uid: String?,
    subscribe_id: Int?
  ) -> String? {
    guard
      let mediaSlot = firstValidMediaIdentity(
        media_id: media_id,
        tmdbid: tmdbid,
        doubanid: doubanid,
        bangumiid: bangumiid,
        anilistid: anilistid,
        name: name
      )
    else { return nil }

    // UID 是不透明文本，不套用数值媒体 ID 的 0/负数哨兵规则。
    guard let uid = normalizedText(share_uid),
      let subscribe = normalizedNumberIdentifier(subscribe_id)
    else { return nil }

    let slots: [String?] = [
      // 这两槽是内容固有属性（`"mteam"`、`"电影"` 这类），不是后端用数字表示「没有」的
      // 数值 ID 字段，故只做 trim 判空、不套哨兵规则。真出现 `"0"` 这种垃圾值时，
      // 让它成为独立身份（多一张看得见的卡）比当作缺失去合并（少一张看不见的卡）安全。
      normalizedText(media_source),
      normalizedText(type),
      mediaSlot,
      // 季号 0 是合法的（特典/电影），只有负数与缺失同义。
      season.flatMap { $0 >= 0 ? String($0) : nil },
      "u:\(uid)",
      subscribe,
    ]
    return "Share|" + slots.map(shareIdentitySlot).joined(separator: "|")
  }

  /// 固定槽位的一个分量：缺省 `n`，有值 `s<UTF-8 字节数>:<值>`。
  nonisolated private static func shareIdentitySlot(_ value: String?) -> String {
    guard let value else { return "n" }
    return "s\(value.utf8.count):\(value)"
  }

  /// 缺业务 ID 时用来拼身份的媒体标识：按 Web 兜底链的顺序取第一个**有效**值，
  /// 返回值**带上字段名**。
  ///
  /// 顺序对齐 `SubscribeShareView.vue` 的 key 链
  /// （`item.media_id || item.tmdbid || item.doubanid || item.bangumiid || item.anilistid || item.name`），
  /// 但与那行 `||` 有一处刻意不同：JS 靠 `0` 是假值自然穿透，Swift 的 `map(String.init)`
  /// 会把 `0` 变成真值字符串并就此选中，所以这里必须显式判有效性。
  ///
  /// `name` 排在最后且只在没有任何真实媒体 ID 时才生效 —— 它同样可被分享人改，
  /// 只是退化输入下聊胜于无。
  nonisolated private static func firstValidMediaIdentity(
    media_id: String?,
    tmdbid: Int?,
    doubanid: String?,
    bangumiid: Int?,
    anilistid: Int?,
    name: String?
  ) -> String? {
    let candidates: [(field: String, value: String?)] = [
      ("media_id", normalizedTextIdentifier(media_id)),
      ("tmdbid", normalizedNumberIdentifier(tmdbid)),
      ("doubanid", normalizedTextIdentifier(doubanid)),
      ("bangumiid", normalizedNumberIdentifier(bangumiid)),
      ("anilistid", normalizedNumberIdentifier(anilistid)),
      ("name", normalizedText(name)),
    ]
    guard let match = candidates.first(where: { $0.value != nil }), let value = match.value
    else { return nil }
    return "\(match.field):\(value)"
  }

  /// 数字型媒体 / 业务 ID：只有正数才算数，0 与负数同「没给」。
  nonisolated private static func normalizedNumberIdentifier(_ value: Int?) -> String? {
    guard let value, value > 0 else { return nil }
    return String(value)
  }

  /// 文本型字段：去空白后非空即可。
  nonisolated private static func normalizedText(_ value: String?) -> String? {
    guard
      let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
      !trimmed.isEmpty
    else { return nil }
    return trimmed
  }

  /// 文本型**媒体标识**：在 `normalizedText` 之上再排除数值形态的哨兵值（`"0"`、`"-1"`）。
  /// 后端用 0 表示「没有」，字符串字段拿不到类型信息，只能按形态判。
  /// 非数值文本（如站点原生 ID `"mteam-42"`、IMDb 号）原样保留。
  nonisolated private static func normalizedTextIdentifier(_ value: String?) -> String? {
    guard let trimmed = normalizedText(value) else { return nil }
    if let number = Int(trimmed), number <= 0 { return nil }
    return trimmed
  }

  /// 转换为 MediaInfo 以便在通用视图中复用
  @MainActor
  func toMediaInfo(includeShareMetadata: Bool = true, titleOverride: String? = nil) -> MediaInfo {
    var combinedOverview = ""
    if let comment = share_comment, !comment.isEmpty {
      combinedOverview += "💬 \(comment)"
    }
    if let user = share_user, !user.isEmpty {
      if !combinedOverview.isEmpty {
        combinedOverview += "\n"
      }
      combinedOverview += "👤 @\(user)"
    }

    let canonicalSource = MediaIdentifier.normalizeSource(media_source).flatMap {
      $0 == "0" ? nil : $0
    }
    let canonicalMediaId = MediaIdentifier.normalizedString(media_id).flatMap { id -> String? in
      guard Int(id).map({ $0 > 0 }) ?? true else { return nil }
      return id
    }
    let hasCanonicalIdentity = canonicalSource != nil && canonicalMediaId != nil

    return MediaInfo(
      tmdb_id: tmdbid,
      douban_id: doubanid,
      bangumi_id: bangumiid,
      anilist_id: anilistid,
      source: hasCanonicalIdentity ? canonicalSource : nil,
      media_id: hasCanonicalIdentity ? canonicalMediaId : nil,
      title: titleOverride ?? (includeShareMetadata ? (share_title ?? name) : (name ?? share_title)),
      type: type,
      year: year,
      season: season,
      poster_path: poster,
      backdrop_path: backdrop,
      overview: includeShareMetadata ? combinedOverview : description,
      vote_average: vote,
      popularity: Double(count ?? 0),  // 复用次数映射到 popularity
      subscribeShare: includeShareMetadata ? self : nil
    )
  }
}

struct ReorganizeForm: Codable, Equatable {
  // 文件项
  var fileitem: FileItem?
  // 批量文件项；仅在调用方实际提供多文件上下文时编码，并优先于 fileitem。
  var fileitems: [FileItem]?
  // 历史ID
  var logid: Int
  // 目标存储；nil 表示由后端自动决定。
  var target_storage: String?
  // 整理方式；nil 表示由后端自动决定。
  var transfer_type: String?
  // 目标路径；空白值编码为 null，以匹配 v2.13.2 手动整理接口语义。
  var target_path: String
  // 最小文件大小
  var min_filesize: Int
  // 刮削；nil 表示由后端自动决定。
  var scrape: Bool?
  // 复用历史识别信息
  var from_history: Bool
  // 类型
  var type_name: String?
  // TMDB ID
  var tmdbid: Int?
  // 豆瓣 ID
  var doubanid: String?
  // Bangumi ID
  var bangumiid: Int? = nil
  // AniList ID
  var anilistid: Int? = nil
  // 统一媒体来源
  var media_source: String? = nil
  // 来源原生 ID
  var media_id: String? = nil
  // 剧集组编号；空白值编码为 null。
  var episode_group: String?
  // 季号
  var season: Int?
  // 指定集数
  var episode_detail: String?
  // 自定义格式
  var episode_format: String?
  // 集数偏移
  var episode_offset: String?
  // 指定PART
  var episode_part: String?
  // 媒体库类型子目录
  var library_type_folder: Bool?
  // 媒体库类别子目录
  var library_category_folder: Bool?
  // 仅预览整理结果，不执行文件写入。
  var preview: Bool = false
  var reorganize: Bool? = nil

  enum CodingKeys: String, CodingKey {
    case fileitem, fileitems, logid, target_storage, transfer_type, target_path, min_filesize, scrape, from_history,
      type_name, tmdbid, doubanid, bangumiid, anilistid, media_source, media_id, episode_group,
      season, episode_detail, episode_format, episode_offset,
      episode_part, library_type_folder, library_category_folder, preview, reorganize
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)

    if let fileitems, !fileitems.isEmpty {
      try container.encode(fileitems, forKey: .fileitems)
    } else if let fileitem {
      try container.encode(fileitem, forKey: .fileitem)
    }

    try container.encode(logid, forKey: .logid)
    if let targetStorage = target_storage?.trimmingCharacters(in: .whitespacesAndNewlines),
      !targetStorage.isEmpty
    {
      try container.encode(targetStorage, forKey: .target_storage)
    } else {
      try container.encodeNil(forKey: .target_storage)
    }

    if let transferType = transfer_type?.trimmingCharacters(in: .whitespacesAndNewlines),
      !transferType.isEmpty
    {
      try container.encode(transferType, forKey: .transfer_type)
    } else {
      try container.encodeNil(forKey: .transfer_type)
    }

    if target_path.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      try container.encodeNil(forKey: .target_path)
    } else {
      try container.encode(target_path, forKey: .target_path)
    }

    try container.encode(min_filesize, forKey: .min_filesize)
    if let scrape {
      try container.encode(scrape, forKey: .scrape)
    } else {
      try container.encodeNil(forKey: .scrape)
    }
    try container.encode(from_history, forKey: .from_history)
    try container.encodeIfPresent(reorganize, forKey: .reorganize)
    try container.encodeIfPresent(type_name, forKey: .type_name)
    try container.encodeIfPresent(tmdbid, forKey: .tmdbid)
    try container.encodeIfPresent(doubanid, forKey: .doubanid)
    try container.encodeIfPresent(bangumiid, forKey: .bangumiid)
    try container.encodeIfPresent(anilistid, forKey: .anilistid)
    let normalizedMediaSource = media_source?.trimmingCharacters(in: .whitespacesAndNewlines)
    let normalizedMediaId = media_id?.trimmingCharacters(in: .whitespacesAndNewlines)
    if let normalizedMediaSource, !normalizedMediaSource.isEmpty,
      let normalizedMediaId, !normalizedMediaId.isEmpty
    {
      try container.encode(normalizedMediaSource, forKey: .media_source)
      try container.encode(normalizedMediaId, forKey: .media_id)
    }

    if let episodeGroup = episode_group?.trimmingCharacters(in: .whitespacesAndNewlines), !episodeGroup.isEmpty {
      try container.encode(episodeGroup, forKey: .episode_group)
    } else {
      try container.encodeNil(forKey: .episode_group)
    }

    try container.encodeIfPresent(season, forKey: .season)
    try container.encodeIfPresent(episode_detail, forKey: .episode_detail)
    try container.encodeIfPresent(episode_format, forKey: .episode_format)
    try container.encodeIfPresent(episode_offset, forKey: .episode_offset)
    try container.encodeIfPresent(episode_part, forKey: .episode_part)
    try container.encodeIfPresent(library_type_folder, forKey: .library_type_folder)
    try container.encodeIfPresent(library_category_folder, forKey: .library_category_folder)
    if preview {
      try container.encode(true, forKey: .preview)
    }
  }
}

nonisolated struct ManualTransferPreviewSummary: Codable, Hashable {
  let total: Int
  let success: Int
  let failed: Int
}

/// 手动整理预览的来源对象只投影用于寻址的存储域。
nonisolated struct ManualTransferPreviewSourceItem: Codable, Hashable {
  let storage: String?
}

nonisolated struct ManualTransferPreviewItem: Codable, Hashable {
  let source: String?
  let target: String?
  let target_dir: String?
  let success: Bool
  let message: String?
  let type: String?
  let title: String?
  let season: JSONValue?
  let episode: JSONValue?
  let episode_end: JSONValue?
  let part: JSONValue?
  let org_string: String?
  let apply_words: [String]?
  let resource_team: String?
  let customization: String?
  /// v3.1 起提供来源存储域，用于区分同路径的跨存储预览项。
  var source_storage: String? = nil
  var source_item: ManualTransferPreviewSourceItem? = nil
  var failure_stage: String? = nil
  var recovery_action: String? = nil
  var overwrite_skipped: Bool? = nil
}

nonisolated struct ManualTransferPreviewData: Codable, Hashable {
  var summary: ManualTransferPreviewSummary
  var items: [ManualTransferPreviewItem]
  var message: String?

  static let empty = ManualTransferPreviewData(
    summary: ManualTransferPreviewSummary(total: 0, success: 0, failed: 0),
    items: [],
    message: nil
  )
}

/// 资源搜索的流式响应事件 (SSE)
nonisolated struct SearchStreamEvent: Codable, @unchecked Sendable {
  let type: String? // "append", "replace", "done", "error"
  let text: String?
  let text_i18n: String?
  let value: Double?
  let enable: Bool?
  let total_items: Int?
  let items: [Context]?
  let message: String?
  let message_i18n: String?

  var sources: [ResourceSearchSource]? = nil
  var stage: String? = nil
  var replace_batch: Bool? = nil
  var batch_index: Int? = nil
  var batch_count: Int? = nil

  /// 统一错误文本选择器：逐项 trim 后优先 message_i18n，再回退 message。
  var localizedMessage: String? {
    trimmedNonEmpty([message_i18n, message])
  }
  
  // AI 重新整理进度使用的结构也类似，可以在需要时复用
  struct AiRedoData: Codable {
    let success: Bool?
    let error: String?
    let error_i18n: String?

    /// 统一错误文本选择器：逐项 trim 后优先 error_i18n，再回退 error。
    var localizedError: String? {
      trimmedNonEmpty([error_i18n, error])
    }
  }
  let data: AiRedoData?
}

/// 旧搜索保持预览顺序；最终分块独立收集，完整后才替换预览。
struct ResourceSearchResultCollector {
  private(set) var items: [Context] = []
  private var finalResultApplied = false
  private var pendingFinalItems: [Context] = []
  private var finalBatch = SearchReplaceBatchState<Context>()

  mutating func receive(_ event: SearchStreamEvent) throws {
    if event.replace_batch == true {
      guard !finalResultApplied else { return }
      if try finalBatch.receive(event, into: &pendingFinalItems) {
        items = pendingFinalItems
        pendingFinalItems = []
        finalResultApplied = true
      }
      return
    }
    if finalBatch.isPending,
      event.type == "append" || event.type == "replace" || event.type == "done"
    {
      throw ResourceSearchFailure.incompletePage
    }
    guard let eventItems = event.items else { return }
    switch event.type {
    case "append" where !finalResultApplied:
      items.insert(contentsOf: eventItems, at: 0)
    case "replace":
      items = eventItems
      finalResultApplied = true
    case "done" where !eventItems.isEmpty && !finalResultApplied:
      items = eventItems
      finalResultApplied = true
    default:
      break
    }
  }
}

// MARK: - 自定义过滤规则

/// 自定义过滤规则
/// - 对应后端: CustomFilterRules 配置项
/// - 应用场景: 在搜索资源后，根据用户在设置中选择的规则对结果进行前端过滤。
nonisolated struct CustomRule: Codable, Identifiable, Hashable {
  /// 规则ID
  let id: String
  /// 名称
  var name: String
  /// 包含 (正则表达式)，与后端一致支持单个字符串或列表；任一匹配即通过
  var include: [String]?
  /// 排除 (正则表达式)，与后端一致支持单个字符串或列表；任一匹配即排除
  var exclude: [String]?
  /// 大小 (MB)，格式: "min" 或 "min-max"
  var size_range: String?
  /// 做种人数，格式: "min" 或 "min-max"
  var seeders: String?
  /// 发布时间 (分钟)，格式: "min" 或 "min-max"
  var publish_time: String?

  init(
    id: String,
    name: String,
    include: [String]? = nil,
    exclude: [String]? = nil,
    size_range: String? = nil,
    seeders: String? = nil,
    publish_time: String? = nil
  ) {
    self.id = id
    self.name = name
    self.include = include
    self.exclude = exclude
    self.size_range = size_range
    self.seeders = seeders
    self.publish_time = publish_time
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decode(String.self, forKey: .id)
    name = try container.decode(String.self, forKey: .name)
    include = try Self.decodePatternList(from: container, forKey: .include)
    exclude = try Self.decodePatternList(from: container, forKey: .exclude)
    size_range = try container.decodeIfPresent(String.self, forKey: .size_range)
    seeders = try container.decodeIfPresent(String.self, forKey: .seeders)
    publish_time = try container.decodeIfPresent(String.self, forKey: .publish_time)
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(id, forKey: .id)
    try container.encode(name, forKey: .name)
    try container.encodeIfPresent(include, forKey: .include)
    try container.encodeIfPresent(exclude, forKey: .exclude)
    try container.encodeIfPresent(size_range, forKey: .size_range)
    try container.encodeIfPresent(seeders, forKey: .seeders)
    try container.encodeIfPresent(publish_time, forKey: .publish_time)
  }

  private static func decodePatternList(
    from container: KeyedDecodingContainer<CodingKeys>,
    forKey key: CodingKeys
  ) throws -> [String]? {
    if let list = try? container.decodeIfPresent([String].self, forKey: key) {
      return list
    }
    if let single = try container.decodeIfPresent(String.self, forKey: key) {
      // 与后端 `rule.get(...) or []` 一致：空字符串视为未配置（数组里的空串仍保留，后端按真实排除项处理）。
      return single.isEmpty ? nil : [single]
    }
    return nil
  }

  enum CodingKeys: String, CodingKey {
    case id, name, include, exclude, size_range, seeders, publish_time
  }
}

/// 对应 API 的返回格式：{ "data": { "value": [...] } }
struct CustomFilterRulesResponse: Codable {
  let value: [CustomRule]

  enum CodingKeys: String, CodingKey {
    case value
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let entries = try container.decodeIfPresent([LossyDecodable<CustomRule>].self, forKey: .value) ?? []
    value = Self.validRules(in: entries)
  }

  static func validRules(in entries: [LossyDecodable<CustomRule>]) -> [CustomRule] {
    var ids = Set<String>()
    var names = Set<String>()

    // 官方 Web 保存时拒绝空或重复身份；读取旧配置时静默忽略坏项。
    return entries.compactMap(\.value).filter { rule in
      let id = rule.id.trimmingCharacters(in: .whitespacesAndNewlines)
      let name = rule.name.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !id.isEmpty, !name.isEmpty, !ids.contains(id), !names.contains(name) else {
        return false
      }
      ids.insert(id)
      names.insert(name)
      return true
    }
  }
}
