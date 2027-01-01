#if MPTV_YOUTUBE_IN_APP
import Foundation

/// 播放时向 YouTube 请求匿名的 Apple HLS 播放清单。
/// 每次点击使用独立的访客信息，不读应用账号、Cookie 或媒体库配置。
nonisolated struct YouTubeTrailerResolver: Sendable {
  #if TESTING
  static let appDefault: Self? = nil
  #else
  static let appDefault: Self? = Self()
  #endif

  private static let origin = URL(string: "https://www.youtube.com")!
  private let session: URLSession

  init(configuration: URLSessionConfiguration = .ephemeral) {
    let config = configuration.copy() as! URLSessionConfiguration
    config.httpCookieStorage = nil
    config.httpShouldSetCookies = false
    config.urlCredentialStorage = nil
    config.httpAdditionalHeaders = nil
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalCacheData
    config.timeoutIntervalForRequest = 3
    config.timeoutIntervalForResource = 4
    session = URLSession(configuration: config)
  }

  private struct Visitor: Decodable {
    struct Context: Decodable { let visitorData: String }
    let responseContext: Context
  }

  private struct Player: Decodable {
    struct Status: Decodable { let status: String }
    struct Video: Decodable {
      let videoId: String
      let isLiveContent: Bool?
      let lengthSeconds: LossyDecodable<String>?
    }
    struct Streams: Decodable { let hlsManifestUrl: String? }
    let playabilityStatus: Status
    let videoDetails: Video?
    let streamingData: Streams?
    let captions: LossyDecodable<YouTubeTrailerCaptions>?
  }

  struct Stream: Sendable {
    let url: URL
    let duration: Double?
    let loadCaptions: @Sendable (TrackSettings.Subtitle) async -> YouTubeTrailerCaptions.Result
  }

  @MainActor
  func resolve(_ video: TrailerVideoID) async -> Stream? {
    await PlaybackMetadataLookup.withinTimeout(.seconds(5)) {
      do {
        return try await fetchManifest(for: video)
      } catch {
        if !Task.isCancelled { Logger.warning("[Trailer] YouTube 播放信息请求失败") }
        return nil
      }
    }
  }

  @concurrent
  private func fetchManifest(for video: TrailerVideoID) async throws -> Stream? {
    let context: Visitor = try await query("visitor_id")
    let visitor = context.responseContext.visitorData
    guard (1...4096).contains(visitor.utf8.count), visitor.utf8.allSatisfy({ (33...126).contains($0) }) else { return nil }
    let player: Player = try await query("player", video: video, visitor: visitor)
    guard player.playabilityStatus.status == "OK", player.videoDetails?.videoId == video.value,
      player.videoDetails?.isLiveContent != true, let raw = player.streamingData?.hlsManifestUrl,
      let url = URL(string: raw, encodingInvalidCharacters: false),
      url.scheme == "https", url.host() == "manifest.googlevideo.com",
      url.user == nil, url.password == nil, url.port == nil, url.fragment == nil,
      url.path(percentEncoded: true).hasPrefix("/api/manifest/hls_variant/"), url.pathExtension == "m3u8"
    else {
      Logger.info("[Trailer] YouTube 未提供可直接播放的 HLS 预告片")
      return nil
    }
    let duration = player.videoDetails?.lengthSeconds?.value.flatMap(UInt32.init).map(Double.init)
    return Stream(url: url, duration: duration) { [captions = player.captions] preference in
      guard let captions else { return .unavailable }
      guard let tracks = captions.value else { return .failed }
      return await tracks.load(for: video, preference: preference, using: self)
    }
  }

  private func query<Response: Decodable & Sendable>(
    _ endpoint: String, video: TrailerVideoID? = nil, visitor: String? = nil
  ) async throws -> Response {
    try Task.checkCancellation()
    let url = Self.origin.appending(path: "youtubei/v1/\(endpoint)")
      .appending(queryItems: [URLQueryItem(name: "prettyPrint", value: "false")])
    var request = URLRequest(url: url)
    let semantics = RequestSemantics.queryPost
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue(Self.origin.absoluteString, forHTTPHeaderField: "Origin")
    // Apple 播放配置返回带音轨的自适应清单，避免依赖单独的音视频轨和脚本。
    let version = "1.02"
    request.setValue("101", forHTTPHeaderField: "X-YouTube-Client-Name")
    request.setValue(version, forHTTPHeaderField: "X-YouTube-Client-Version")
    request.setValue(visitor, forHTTPHeaderField: "X-Goog-Visitor-Id")
    var client = ["clientName": "VISIONOS", "clientVersion": version, "hl": "en"]
    client["visitorData"] = visitor
    var body: [String: Any] = ["context": ["client": client]]
    body["videoId"] = video?.value
    request.httpBody = try JSONSerialization.data(withJSONObject: body)
    return try await read(request, semantics: semantics)
  }

  func read<Response: Decodable & Sendable>(
    _ template: URLRequest, semantics: RequestSemantics
  ) async throws -> Response {
    try Task.checkCancellation()
    var request = template
    request.httpMethod = semantics.httpMethod
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue("MoviePilot-TV/1.0 (tvOS)", forHTTPHeaderField: "User-Agent")
    let redirect = RequestRedirectDelegate(
      template: request, semantics: semantics, boundary: .mediaServer(baseURL: Self.origin),
      credentials: { _ in [:] }, mayRedirect: { false })
    let (data, response) = try await session.data(for: request, delegate: redirect)
    try Task.checkCancellation()
    guard redirect.failure(for: response) == nil, (response as? HTTPURLResponse)?.statusCode == 200,
      response.url == request.url else { throw URLError(.badServerResponse) }
    return try JSONDecoder().decode(Response.self, from: data)
  }
}
#endif
