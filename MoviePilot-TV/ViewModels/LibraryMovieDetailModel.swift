import Combine
import Foundation

/// 只读原条目。普通详情的预载、订阅和按名称匹配均不在这个模型中启动。
@MainActor
final class LibraryMovieDetailModel: ObservableObject {
  nonisolated deinit {}

  let movie: LibraryMovie
  private let api: APIService
  private let coordinator: PlaybackCoordinator
  @Published private(set) var detail: MoviePilotMediaItem?
  @Published private(set) var failed = false
  @Published private(set) var progress: PlaybackWatchState?
  @Published private(set) var hasReadProgress = false
  @Published private(set) var cast: [Person] = []
  @Published private(set) var crew: [Person] = []
  private var portraits: [Person.ID: String] = [:]
  private var observation: AnyCancellable?
  private(set) lazy var similar = Paginator<MediaInfo>.mediaSimilar(apiService: api) { [weak self] in
    self?.similarSource
  }

  init(api: APIService, movie: LibraryMovie) {
    self.api = api
    self.movie = movie
    coordinator = api.sessionScope.playbackCoordinator
    observation = similar.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }
  }

  var isCurrent: Bool {
    api.isValid && api.playbackAvailability.canReadMediaRows && coordinator.libraryMovieServer(movie) != nil
  }

  var title: String { detail?.title.nilIfBlank ?? movie.card.title }
  var year: String? { detail?.discMetadata.year?.nilIfBlank ?? movie.card.favoriteYear }
  var serverTMDBID: Int? {
    MediaIdentifier.validNumericIdentifier(detail?.tmdb_id?.nilIfBlank.flatMap(Int.init))
  }

  var presentation: MediaInfo {
    MediaInfo(tmdb_id: serverTMDBID, title: title, type: "电影", year: year, overview: detail?.overview)
  }

  var similarSource: MediaInfo? {
    guard isCurrent, api.accessPolicy.canViewDetails, let id = serverTMDBID else { return nil }
    if let library = movie.library, !LibraryMoviePreferences.shared.recognizes(library, baseURL: api.baseURL) { return nil }
    return MediaInfo(tmdb_id: id, source: "themoviedb", type: "电影")
  }

  func openTMDB(using handler: MediaActionHandler, source: MediaActionSource?) async -> MediaInfo? {
    guard isCurrent, api.requireDetailAccess() else { return nil }
    return await handler.getTMDBJumpTarget(
      for: presentation, useSharedMapping: false, refreshRecognition: true, source: source)
  }

  func load(refresh: Bool = false) async {
    guard isCurrent, detail == nil || refresh else { return }
    guard movie.itemID != nil, api.canBrowseLibrary(on: movie.server) else { return }
    do {
      let result = try await coordinator.libraryMovieDetail(movie, refresh: refresh)
      guard !Task.isCancelled, isCurrent else { return }
      detail = result
      failed = false
      setCredits(result.people)
    } catch {
      guard !Task.isCancelled, isCurrent else { return }
      failed = true
    }
  }

  var playbackTarget: PlaybackTarget? {
    guard isCurrent, let server = coordinator.libraryMovieServer(movie), server.isPlayable,
      HomeViewModel.inAppPlaybackItemID(
        movie.card, server: server.name, playableServers: [server.name], serverType: server.type,
        canRequestSuperUserEndpoints: api.canRequestSuperUserEndpoints, backendVersion: api.backendVersion) != nil
    else { return nil }
    return movie.playbackTarget
  }

  /// 详情按钮会一直留在屏幕上，需要读取真实状态并接收播放结束、手动标记的更新。
  var watchMarkTarget: WatchMarkTarget? {
    guard isCurrent, let item = FavoriteTarget(server: movie.server.name, itemID: movie.itemID,
      serverType: movie.card.serverType, destination: movie.server.destination) else { return nil }
    return .detail(item, kind: .movie, media: presentation)
  }

  func readProgress() async {
    guard let target = playbackTarget else { return }
    let decision = await coordinator.movieSelection(for: target)
    guard !Task.isCancelled, playbackTarget == target else { return }
    progress = decision?.watchState
    hasReadProgress = true
  }

  func files(onUpdate: @escaping @MainActor (MovieFileList) -> Void) async -> MovieFileList? {
    guard let target = playbackTarget else { return nil }
    return await coordinator.movieFileOptions(for: target, workTMDBID: serverTMDBID, onUpdate: onUpdate)
  }

  func playbackTarget(for choice: MoviePlaybackSheet.Choice?) -> PlaybackTarget? {
    guard let choice else { return playbackTarget }
    let file = choice.file
    guard playbackTarget != nil, file.destination == movie.server.destination,
      file.id.server == movie.server.name, file.id.itemID == movie.itemID, file.item.kind == .movie else { return nil }
    let expected = LibraryItemExpectation(mediaType: "电影", externalIDs: file.item.externalIDs)
    return .movieFile(file.target(expected: expected, pick: choice.pick), fallback: nil)
  }

  private func image(_ path: String?) -> URL? {
    api.getMediaServerPosterImageURL(image: path?.nilIfBlank, useCookies: detail?.useCookies ?? movie.card.use_cookies?.value)
  }

  func background(allowsRequests: Bool) -> MediaDetailBackgroundRequest {
    MediaDetailBackgroundRequest(
      configuration: api.imageConfigurationIdentity, backdropURL: image(detail?.backdrop) ?? image(detail?.thumb),
      posterURLs: [image(detail?.poster), movie.card.imageURLs(using: api).image].compactMap { $0 },
      allowsRequests: allowsRequests, hasResolvedDetail: true, detailFailed: failed)
  }

  func portrait(_ person: Person) -> URL? { image(portraits[person.id]) }

  private func setCredits(_ people: [MoviePilotMediaItem.Credit]) {
    var cast: [Person] = []
    var crew: [Person] = []
    portraits = [:]
    for (index, credit) in people.enumerated() {
      guard let name = credit.name.nilIfBlank else { continue }
      let type = credit.type?.nilIfBlank?.lowercased()
      let actor = ["actor", "actress", "cast", "gueststar", "演员"].contains(type ?? "actor")
      let job = ["director": "导演", "writer": "编剧", "producer": "制片人", "composer": "作曲"][type ?? ""]
      let person = Person(
        source: nil, raw_id: nil, name: name, latin_name: nil, character: actor ? credit.role : nil,
        job: actor ? nil : job ?? credit.role?.nilIfBlank ?? credit.type, roles: nil, profile_path: nil,
        original_name: nil, known_for_department: nil, place_of_birth: nil, popularity: nil,
        biography: nil, birthday: nil, also_known_as: nil, avatar: nil, images: nil, id: "credit-\(index)")
      portraits[person.id] = credit.image
      if actor { cast.append(person) } else { crew.append(person) }
    }
    self.cast = cast
    self.crew = crew
  }

  var credits: [DetailHeroCredit] {
    let groups = [("主演", cast), ("导演", crew.filter { $0.job == "导演" }), ("编剧", crew.filter { $0.job == "编剧" })]
    return groups.compactMap { label, people in
      guard !people.isEmpty else { return nil }
      return DetailHeroCredit(id: label, label: label, names: people.prefix(4).compactMap(\.name).joined(separator: "、"))
    }
  }

  var facts: [String] {
    var facts = [year, detail?.official_rating?.nilIfBlank].compactMap { $0 }
    if let ms = detail?.duration_ms, ms >= 60_000, ms < 1e12 {
      facts.append("\(Int(ms / 60_000)) 分钟")
    }
    if let rating = detail?.rating, (0...10).contains(rating) {
      facts.append(String(format: "%.1f 分", rating))
    }
    return facts + (detail?.genres.prefix(3).map { $0 } ?? [])
  }

  var source: [String] { [movie.server.name, movie.library?.name].compactMap { $0 } }

  var fileSummary: [String] {
    (detail?.media_sources ?? []).enumerated().map { index, source in
      let streams = source.streams.compactMap { $0 }
      var lines = [source.name?.nilIfBlank ?? "版本 \(index + 1)"]
      var info = [source.container?.uppercased()].compactMap { $0 }
      if let size = source.size, size > 0 { info.append(ByteCountFormatter.string(fromByteCount: size, countStyle: .file)) }
      if !info.isEmpty { lines.append(info.joined(separator: " · ")) }
      for stream in streams {
        let label = ["video": "视频", "audio": "音频", "subtitle": "字幕"][stream.type ?? ""]
        guard let label else { continue }
        var fields: [String] = []
        if let w = stream.width, let h = stream.height, w > 0, h > 0 { fields.append("\(w) × \(h)") }
        if let description = stream.display_title?.nilIfBlank {
          fields.append(description)
        } else {
          fields += [stream.language, stream.codec?.uppercased(), stream.channel_layout, stream.video_range].compactMap { $0?.nilIfBlank }
        }
        if !fields.isEmpty { lines.append(label + "  " + fields.joined(separator: " · ")) }
      }
      return lines.joined(separator: "\n")
    }
  }
}
