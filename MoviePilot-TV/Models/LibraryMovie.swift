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
    return .serverItem(serverName: server.name, itemID: itemID, destination: server.destination, fileOnly: true)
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
