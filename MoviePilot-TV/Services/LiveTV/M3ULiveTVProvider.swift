import Foundation

/// 用户自己填的播放列表和节目单。频道地址可以直接播放，没有服务器替它录制。
@MainActor
struct M3ULiveTVProvider: LiveTVProvider {
  let address: LiveTVPlaylistAddress
  var loader: LiveTVLoader = .live

  func channels() async throws -> LiveTVPlaylist {
    guard let url = address.playlistURL, address.guide.nilIfBlank == nil || address.guideURL != nil else {
      throw LiveTVSourceError.invalidAddress
    }
    return try await loader.playlist(url)
  }

  func guide(for playlist: LiveTVPlaylist, now: Date) async throws -> [String: [LiveTVProgram]]? {
    let urls = address.guideURL.map { [$0] } ?? playlist.guideURLs
    return urls.isEmpty ? nil : try await loader.guide(urls, playlist.channels, now)
  }

  func open(_ channel: LiveTVChannel, streamAt index: Int) async throws -> LiveTVLease {
    guard channel.streams.indices.contains(index) else { throw LiveTVSourceError.invalidAddress }
    let stream = channel.streams[index]
    guard let url = stream.url else { throw LiveTVSourceError.invalidAddress }
    return LiveTVLease(url: url, headers: stream.headers)
  }
}
