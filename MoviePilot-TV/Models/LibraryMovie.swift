import Combine
import Foundation

/// 只随这次导航携带。服务器条目编号不参与普通详情的匹配、选源和持久化。
struct LibraryMovie: Hashable {
  let server: MediaLibraryServer
  let itemID: String?
  let card: MediaServerPlayItem
  let library: MediaLibrary?

  func hash(into hasher: inout Hasher) {
    hasher.combine(server)
    hasher.combine(card.id)
    hasher.combine(library?.id)
  }

  var isVideo: Bool { card.playbackKind == .video }
  var isSeries: Bool { card.type == "电视剧" }

  var playbackTarget: PlaybackTarget? {
    guard !isSeries, let itemID else { return nil }
    if isVideo { return .libraryVideo(LibraryVideo(server: server, id: itemID)) }
    return .serverItem(serverName: server.name, itemID: itemID, destination: server.destination, fileOnly: true)
  }
}

/// Video 也可能是电影的后续分卷，只有明确的独立视频入口才按原条目取流。
nonisolated struct LibraryVideo: Equatable, Sendable {
  let server: MediaLibraryServer
  let id: String

  @MainActor func verified(on connection: any MediaServerConnection) async throws -> ServerMediaItem {
    guard connection.serverName == server.name, let file = try await connection.item(id: id, timeout: nil),
      file.id == id, file.kind == .video, file.hasFile else { throw PlaybackError.notFound }
    return file
  }

  @MainActor func prepare(
    on connection: any MediaServerConnection, read: PlaybackProgressRead, pick: EpisodeFilePick?
  ) async throws -> PreparedPlayback {
    let file = ServerFileRef(server: server.name, itemID: id)
    guard pick == nil || pick?.file == file else { throw PlaybackError.notFound }
    let item = try await verified(on: connection)
    var plan = try await Self.plan(
      for: item, on: connection, scope: read.scope, preferredSourceID: pick?.versionID(for: file))
    plan.pick = pick
    var playback = try await plan.prepareStream(using: read)
    playback.playbackDestination = server.destination
    return playback
  }

  /// 首播与播放中换版都已核对原条目。续播点或换版位置由各自的调用方决定。
  @MainActor static func plan(
    for item: ServerMediaItem, on connection: any MediaServerConnection, scope: PlaybackScope, preferredSourceID: String?
  ) async throws -> PlaybackPlan {
    let versions = try await connection.playbackVersions(for: item, isPlayback: true)
    let selection = try await PlaybackPreparation.selectForPlayback(
      from: versions, item: item, on: connection, scope: scope, workTMDBID: nil, preferredSourceID: preferredSourceID)
    return PlaybackPlan(connection: connection, selection: selection)
  }
}

/// 仅共享设置。列表、识别历史、播放进度和服务器连接仍归当前账号所有。
@MainActor
final class LibraryMoviePreferences: ObservableObject {
  nonisolated deinit {}
  static let shared = LibraryMoviePreferences()
  let objectWillChange = ObservableObjectPublisher()
  private let defaults: UserDefaults
  private let detailKey = "defaultOpenLibraryDetail"

  init(defaults: UserDefaults = .standard) { self.defaults = defaults }

  var showsIndependentVideos: Bool {
    get { defaults.bool(forKey: "showIndependentVideos") }
    set {
      objectWillChange.send()
      defaults.set(newValue, forKey: "showIndependentVideos")
    }
  }

  var opensLibraryDetail: Bool {
    get { defaults.bool(forKey: detailKey) }
    set {
      objectWillChange.send()
      defaults.set(newValue, forKey: detailKey)
    }
  }

  private func key(_ library: MediaLibrary, baseURL: String) -> String {
    let fields = library.isFavorites ? [baseURL, "favorites"] : [baseURL, library.server.name, library.info.id]
    return "libraryRecognitionDisabled." + LibraryRecognitionHistory.digest(fields)
  }

  func recognizes(_ library: MediaLibrary, baseURL: String) -> Bool {
    !defaults.bool(forKey: key(library, baseURL: baseURL))
  }

  func setRecognition(_ enabled: Bool, for library: MediaLibrary, baseURL: String) {
    objectWillChange.send()
    let id = key(library, baseURL: baseURL)
    if enabled { defaults.removeObject(forKey: id) } else { defaults.set(true, forKey: id) }
  }
}
