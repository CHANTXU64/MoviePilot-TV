import Foundation

/// 只在选定实际文件后读取。清单里的绝对地址可能是反代背后的内部地址。
nonisolated struct MoviePilotStreamInfo: Decodable, Sendable {
  let item_id, content_url: String
  let server, server_type, media_type, media_source_id, play_session_id, progress_sync_mode: String?
  let resume_position_ms: LossyDecodable<Int>?
  let playback_routes: [LossyDecodable<Route>]?
  let subtitles: [LossyDecodable<Subtitle>]?
  let chapters: [LossyDecodable<MoviePilotMediaItem.Chapter>]?

  struct Route: Decodable, Sendable {
    let kind, url: String
    let priority: Int?
    let requires_same_origin_auth: Bool?
    let headers: [String: String]?
  }

  struct Subtitle: Decodable, Sendable {
    let subtitle_id, url: String
    let title, language: String?
  }
}
