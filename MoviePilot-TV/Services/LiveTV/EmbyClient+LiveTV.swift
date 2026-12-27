// 看直播的请求和字段改自 Plozz：Sources/ProviderJellyfin/JellyfinClient.swift、JellyfinLiveTV.swift、JellyfinLiveTVDTOs.swift
// https://github.com/brandomoore/Plozz
// Copyright (c) 2026 Brandon Moore
// 预约录制的做法（先取服务器的默认设置，再提交回去）改自 Sodalite：Sodalite/Services/Jellyfin/JellyfinLiveTvService.swift
// https://github.com/superuser404notfound/Sodalite
// Copyright (C) 2026 Vincent Herbst
// 两者都按 GPL-3.0（附应用商店例外）提供，原文见仓库根目录的 LICENSE。
//
// 修改（CHANTXU64，2026-12）：
// - 改用本项目的 `EmbyClient` 发送请求，只保留 Emby 用到的部分，不请求转码。

import Foundation

nonisolated struct EmbyLiveTVPage: Decodable, Sendable {
  let items: [EmbyLiveTVItem]
  /// 这一页实际有多少条，翻页按它算。
  let count: Int
  let total: Int?

  private enum CodingKeys: String, CodingKey { case items = "Items", total = "TotalRecordCount" }

  init(from decoder: Decoder) throws {
    let fields = try decoder.container(keyedBy: CodingKeys.self)
    let entries = try fields.decode([LossyDecodable<EmbyLiveTVItem>].self, forKey: .items)
    items = entries.compactMap(\.value)
    count = entries.count
    total = try? fields.decodeIfPresent(Int.self, forKey: .total)
  }
}

/// 频道、节目、预约、录像共用一份，各自只填自己有的字段。
nonisolated struct EmbyLiveTVItem: Decodable, Sendable {
  struct UserData: Decodable, Sendable {
    let positionTicks: Int64?
    private enum CodingKeys: String, CodingKey { case positionTicks = "PlaybackPositionTicks" }
  }

  struct Tag: Decodable, Sendable {
    let name: String?
    private enum CodingKeys: String, CodingKey { case name = "Name" }
  }

  let id: String
  let name: String?
  let channelID: String?
  /// 「录整部剧」限定的频道。
  let channelIDs: [String]?
  let recordsAnyChannel: Bool?
  let channelName: String?
  let imageTags: [String: String]?
  /// 频道所属的分组。
  let tags: [Tag]?
  let startDate: String?
  let endDate: String?
  let overview: String?
  let episodeTitle: String?
  let genres: [String]?
  /// 预约和录像的状态。
  let status: String?
  let dateCreated: String?
  /// 录像的片长和当前用户看到的位置。
  let runTimeTicks: Int64?
  let userData: UserData?

  private enum CodingKeys: String, CodingKey {
    case id = "Id", name = "Name", channelID = "ChannelId", channelIDs = "ChannelIds"
    case recordsAnyChannel = "RecordAnyChannel", channelName = "ChannelName", imageTags = "ImageTags"
    case tags = "TagItems", startDate = "StartDate", endDate = "EndDate", overview = "Overview"
    case episodeTitle = "EpisodeTitle", genres = "Genres", status = "Status", dateCreated = "DateCreated"
    case runTimeTicks = "RunTimeTicks", userData = "UserData"
  }
}

nonisolated struct EmbyLiveTVSource: Decodable, Sendable {
  struct Stream: Decodable, Sendable {
    let type: String?
    private enum CodingKeys: String, CodingKey { case type = "Type" }
  }

  let id: String?
  let container: String?
  let supportsDirectPlay: Bool?
  let supportsDirectStream: Bool?
  /// 直播源自己的地址和要带的请求头。
  let transport: String?
  let path: String?
  let headers: [String: String]?
  let requiresOpening: Bool?
  let openToken: String?
  let liveStreamID: String?
  let streams: [Stream]?

  private enum CodingKeys: String, CodingKey {
    case id = "Id", container = "Container", supportsDirectPlay = "SupportsDirectPlay"
    case supportsDirectStream = "SupportsDirectStream", transport = "Protocol", path = "Path"
    case headers = "RequiredHttpHeaders", requiresOpening = "RequiresOpening", openToken = "OpenToken"
    case liveStreamID = "LiveStreamId", streams = "MediaStreams"
  }

  /// 直播源是 m3u8 时的原地址。服务器只会原样转发 m3u8 的文字，里面的分片用相对路径，经服务器播放会全部找不到，
  /// 要直接从直播源播放。
  var playlistURL: URL? {
    guard transport?.lowercased() == "http", ["hls", "m3u8"].contains(container?.lowercased()) else { return nil }
    return path.flatMap(MediaServerBaseURL.httpURL)
  }

  var isAudioOnly: Bool {
    let types = (streams ?? []).compactMap { $0.type?.lowercased() }
    return types.contains("audio") && !types.contains("video")
  }
}

nonisolated struct EmbyLiveTVPlaybackInfo: Decodable, Sendable {
  let sources: [EmbyLiveTVSource]?
  let playSessionID: String?
  let errorCode: String?

  private enum CodingKeys: String, CodingKey {
    case sources = "MediaSources", playSessionID = "PlaySessionId", errorCode = "ErrorCode"
  }
}

/// 这个 Emby 用户能不能看直播、管理录制。
nonisolated struct EmbyLiveTVPermissions: Decodable, Sendable {
  let canWatch: Bool
  let canRecord: Bool

  private enum CodingKeys: String, CodingKey { case policy = "Policy" }

  private struct Policy: Decodable {
    let isAdministrator: Bool?
    let access: Bool?
    let management: Bool?
    private enum CodingKeys: String, CodingKey {
      case isAdministrator = "IsAdministrator", access = "EnableLiveTvAccess", management = "EnableLiveTvManagement"
    }
  }

  init(from decoder: Decoder) throws {
    let policy = try decoder.container(keyedBy: CodingKeys.self).decode(Policy.self, forKey: .policy)
    canWatch = policy.access ?? true
    canRecord = policy.isAdministrator == true || policy.management == true
  }
}

extension EmbyClient {
  /// 请求用的是服务器密钥，服务器不会按用户拦截，要自己核对。
  func liveTVPermissions(userID: String) async throws -> EmbyLiveTVPermissions {
    let data = try await send(url(["Users", userID]))
    return try await Self.decode(EmbyLiveTVPermissions.self, from: data)
  }

  /// 读完一个直播列表的所有页。
  func liveTVItems(_ path: String, query: [String: String?] = [:]) async throws -> [EmbyLiveTVItem] {
    let limit = 1000
    var offset = 0
    var result: [EmbyLiveTVItem] = []
    while true {
      try Task.checkCancellation()
      let page = query.merging(["StartIndex": String(offset), "Limit": String(limit)]) { current, _ in current }
      let data = try await send(url(["LiveTv", path], query: page))
      let list = try await Self.decode(EmbyLiveTVPage.self, from: data)
      result += list.items
      offset += list.count
      // 没给总数时，一页没装满就是最后一页。
      if list.count == 0 || offset >= (list.total ?? (list.count < limit ? 0 : .max)) { return result }
    }
  }

  // MARK: 播放

  func liveTVPlaybackInfo(channelID: String, userID: String) async throws -> EmbyLiveTVPlaybackInfo {
    let target = try url(
      ["Items", channelID, "PlaybackInfo"],
      query: [
        "UserId": userID, "IsPlayback": "true", "AutoOpenLiveStream": "false", "EnableDirectPlay": "true",
        "EnableDirectStream": "true", "EnableTranscoding": "false", "MaxStreamingBitrate": "200000000",
      ])
    let data = try await send(target, semantics: .queryPost, body: .object(["DeviceProfile": Self.liveTVProfile]))
    return try await Self.decode(EmbyLiveTVPlaybackInfo.self, from: data)
  }

  /// 让服务器打开一路直播，会占用一个调谐器。
  func openLiveStream(
    channelID: String, userID: String, openToken: String, playSessionID: String?
  ) async throws -> EmbyLiveTVSource {
    nonisolated struct Response: Decodable, Sendable {
      let source: EmbyLiveTVSource
      private enum CodingKeys: String, CodingKey { case source = "MediaSource" }
    }
    var body: [String: JSONValue] = [
      "OpenToken": .string(openToken), "UserId": .string(userID),
      // Emby 的条目编号是数字，这个接口不接受字符串。
      "ItemId": Int(channelID).map(JSONValue.int) ?? .string(channelID),
      "MaxStreamingBitrate": .int(200_000_000), "EnableDirectPlay": .bool(true), "EnableDirectStream": .bool(true),
      "DeviceProfile": Self.liveTVProfile,
    ]
    if let playSessionID { body["PlaySessionId"] = .string(playSessionID) }
    // 服务器要先连上直播源、看清格式才答复。
    let data = try await send(
      url(["LiveStreams", "Open"]), semantics: .mutation(method: "POST"), body: .object(body), timeout: 40)
    return try await Self.decode(Response.self, from: data).source
  }

  func closeLiveStream(id: String) async throws {
    _ = try await send(
      url(["LiveStreams", "Close"], query: ["LiveStreamId": id]), semantics: .mutation(method: "POST"),
      timeout: Self.quickTimeout)
  }

  func liveStreamURL(channelID: String, source: EmbyLiveTVSource) throws -> URL {
    // 有的服务器给一串候选格式，用第一个。
    let container = source.container?.lowercased().split(separator: ",").first.map(String.init)
    return try url(
      [source.isAudioOnly ? "Audio" : "Videos", channelID, container.map { "stream.\($0)" } ?? "stream"],
      query: [
        "Static": "true", "MediaSourceId": source.id, "DeviceId": deviceID, "LiveStreamId": source.liveStreamID,
      ])
  }

  private static var liveTVProfile: JSONValue { deviceProfile(directPlay: ["Video", "Audio"]) }

  // MARK: 录制

  /// 服务器给这个节目准备好的预约，提前量、优先级等都按服务器的设置。
  func timerDefaults(programID: String) async throws -> [String: JSONValue] {
    let data = try await send(url(["LiveTv", "Timers", "Defaults"], query: ["ProgramId": programID]))
    guard case .object(let fields) = try await Self.decode(JSONValue.self, from: data) else {
      throw EmbyClientError.invalidResponse
    }
    return fields
  }

  func createTimer(_ fields: [String: JSONValue], series: Bool) async throws {
    _ = try await send(
      url(["LiveTv", series ? "SeriesTimers" : "Timers"]), semantics: .mutation(method: "POST"), body: .object(fields))
  }

  func deleteTimer(id: String, series: Bool) async throws {
    _ = try await send(
      url(["LiveTv", series ? "SeriesTimers" : "Timers", id]), semantics: .mutation(method: "DELETE"))
  }

  func deleteLiveRecording(id: String) async throws {
    _ = try await send(url(["LiveTv", "Recordings", id]), semantics: .mutation(method: "DELETE"))
  }
}
