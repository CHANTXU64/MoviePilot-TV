import Foundation

/// 非 TMDB 来源到 TMDB 的映射关系（`GET /media/mapping`、`POST /media/mapping/match`）。
///
/// 后端在未命中或未启用共享识别时返回 `data: null`；解码后为 `nil`。
nonisolated struct MediaMapping: Codable, Equatable, Sendable {
  let media_source: String
  let media_id: String
  let type: String
  let season: Int?
  let tmdb_id: Int
  let tmdb_type: String
  let tmdb_season: Int?
}

extension MediaMapping {
  /// 回包是否确实描述请求的那条关系：回显的来源和编号一致、TMDB 编号和类型合法；
  /// 回显了季号时必须等于请求的季号（回显季号为空是整剧关系，上游同样接受）。
  ///
  /// 目标页跳转和确认关系缓存共用这一条校验，避免两处规则分叉。
  nonisolated static func acceptsEcho(
    _ mapping: MediaMapping,
    source: String,
    mediaID: String,
    mediaType: String,
    requestedSeason: Int?
  ) -> Bool {
    if let echoed = mapping.season, let requestedSeason, echoed != requestedSeason {
      return false
    }
    return mapping.media_source == source
      && mapping.media_id == mediaID
      && mapping.type == mediaType
      && mapping.tmdb_id > 0
      && (mapping.tmdb_type == "movie" || mapping.tmdb_type == "tv")
  }

  /// 正查是否能把回包里的 `tmdb_season` 当选季提示：整剧请求没有来源季要确认；明确请求某一季时，回显季号必须等于它。
  /// 只用于正向跳转。反查要求见 `hasSeasonEvidence`。
  nonisolated static func confirmsSourceSeason(
    _ mapping: MediaMapping, requestedSeason: Int?
  ) -> Bool {
    requestedSeason == nil || mapping.season == requestedSeason
  }

  /// 剧集映射能当作「已确认 TMDB 季」用的季号：负值按缺失处理。
  ///
  /// 「字段存在」不等于「后端确认了这一季」：反查和缓存登记只认合法季号，
  /// 否则脏数据会被当成某一季的确认关系。
  nonisolated var confirmedTMDBSeason: Int? {
    tmdb_type == "tv" ? MediaIdentifier.validSeason(tmdb_season) : nil
  }

  /// 反查分季关系是否有分季证据：剧集回包必须自己带来源季和 TMDB 季。
  /// 后端可以从标题推断 `tmdb_season`，整剧匹配回退时也可能保留这个季号；
  /// 它只能当正查的选季提示，不能拿来选中某一季的豆瓣条目。电影不需要分季证据。
  nonisolated static func hasSeasonEvidence(_ mapping: MediaMapping) -> Bool {
    mapping.tmdb_type == "tv" && mapping.season != nil && mapping.confirmedTMDBSeason != nil
  }
}
