import Foundation

/// 载入播放列表和节目单；测试换成替身。
nonisolated struct LiveTVLoader: Sendable {
  var playlist: @Sendable (_ url: URL) async throws -> LiveTVPlaylist
  /// 频道 → 节目。按给出的先后查各个节目单，前一个里有的频道不再查后一个。
  var guide: @Sendable (_ urls: [URL], _ channels: [LiveTVChannel], _ now: Date) async throws
    -> [String: [LiveTVProgram]]

  static let live = LiveTVLoader(playlist: loadPlaylist, guide: loadGuide)

  @concurrent
  private static func loadPlaylist(from url: URL) async throws -> LiveTVPlaylist {
    let (file, base) = try await LiveTVDownload.download(from: url, limit: LiveTVDownload.playlistLimit)
    defer { try? FileManager.default.removeItem(at: file) }
    return try M3UPlaylistParser.parse(Data(contentsOf: file), baseURL: base)
  }

  @concurrent
  private static func loadGuide(
    from urls: [URL], channels: [LiveTVChannel], now: Date
  ) async throws -> [String: [LiveTVProgram]] {
    var result: [String: [LiveTVProgram]] = [:]
    var failure: Error?
    for url in urls {
      let missing = channels.filter { result[$0.id] == nil }
      if missing.isEmpty { break }
      do {
        let file = try await LiveTVDownload.file(from: url, limit: LiveTVDownload.guideLimit)
        defer { try? FileManager.default.removeItem(at: file) }
        let unpacked = try LiveTVDownload.unpackingIfNeeded(file)
        defer { if unpacked != file { try? FileManager.default.removeItem(at: unpacked) } }
        result.merge(try programs(in: unpacked, for: missing, now: now)) { current, _ in current }
      } catch {
        try Task.checkCancellation()
        failure = error
        Logger.warning("[直播] 节目单载入失败：\(url.host() ?? "未知主机") \(error)")
      }
    }
    if result.isEmpty, let failure { throw failure }
    return result
  }

  static func programs(
    in file: URL, for channels: [LiveTVChannel], now: Date
  ) throws -> [String: [LiveTVProgram]] {
    let matcher = LiveTVGuideMatcher(channels: channels)
    let replayDays = channels.reduce(into: [:]) { $0[$1.id] = $1.replay?.rule.days }
    let guide = try XMLTVGuideParser.parse(
      contentsOf: file, window: LiveTVGuideWindow.range(at: now, replayDays: replayDays.values.max() ?? 0),
      wants: matcher.wants)
    var result: [String: [LiveTVProgram]] = [:]
    for (channelID, guideID) in matcher.matches(in: guide.channels) {
      let start = LiveTVGuideWindow.range(at: now, replayDays: replayDays[channelID] ?? 0).lowerBound
      let programs = guide.programs[guideID]?.filter { $0.end > start } ?? []
      if !programs.isEmpty { result[channelID] = programs }
    }
    return result
  }
}
