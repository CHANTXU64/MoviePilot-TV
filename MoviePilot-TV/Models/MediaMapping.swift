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
}
