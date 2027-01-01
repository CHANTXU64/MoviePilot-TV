import Foundation

struct LibraryTrailer: Equatable {
  struct Copy: Equatable {
    let id: String
    let strict: Bool
    let tmdbID: Int?

    init(_ item: ServerMediaItem, expected: LibraryItemExpectation) {
      id = item.id
      strict = expected.accepts(item, strict: true)
      tmdbID = item.externalID(for: "tmdb").flatMap(Int.init)
    }
  }

  let server: PlaybackServer
  let itemID: String
  let expected: LibraryItemExpectation
  let strict: Bool
  let file: ServerTrailerAdapter.File?
  var hasLocal: Bool { file != nil }
  var video: TrailerVideoID?
  var tmdbID: Int?
  var remainingCopies: [Copy] = []
  var remainingServers: [PlaybackServer.Destination] = []
}

struct TrailerRequest: Equatable {
  let title: TrailerTitle?
  let mediaTitle: String?
  let overview: String?
  private let kind: TrailerTitle.Kind
  let target: PlaybackTarget?
  let season: Int?

  init?(media: MediaInfo, season: Int?, target: PlaybackTarget?) {
    overview = media.overview?.nilIfBlank
    mediaTitle = media.title?.nilIfBlank ?? media.original_title?.nilIfBlank ?? media.original_name?.nilIfBlank
    let expected = LibraryItemExpectation(media: media)
    guard expected.kind == .movie || expected.kind == .series else { return nil }
    self.season = expected.kind == .series ? season : nil
    kind = expected.kind == .movie ? .movie : .tv
    title = TrailerTitle(kind: kind, tmdbID: expected.externalIDs["tmdb"].flatMap(Int.init), season: season)
    if case .libraryItem(_, let identity, _, _) = target, identity == expected {
      self.target = target
    } else {
      self.target = nil
    }
    guard title != nil || self.target != nil else { return nil }
  }

  @MainActor
  func discover(using api: APIService, store: TmdbLookupStore = .shared) async -> TrailerPlan? {
    let snapshot = api.sessionSnapshot()
    guard api.isValid, !Task.isCancelled else { return nil }
    var library: LibraryTrailer?
    if let target { library = await api.sessionScope.playbackCoordinator.trailerInfo(for: target) }
    guard api.isSessionUnchanged(from: snapshot), !Task.isCancelled else { return nil }
    let source: TrailerPlan.Source
    let isExtra = library?.file?.isExtra == true
    var video = library?.video
    if video == nil, library?.hasLocal != true || isExtra {
      video = await directVideo(using: api, tmdbID: library?.tmdbID, store: store)
    }
    if let library, library.hasLocal, !isExtra || video == nil {
      source = .local(isExtra: isExtra, fallback: { request in
        if let video = library.video { return video }
        var remote: LibraryTrailer?
        if let target = request.target, !library.remainingCopies.isEmpty || !library.remainingServers.isEmpty {
          remote = await api.sessionScope.playbackCoordinator.trailerInfo(for: target, after: library)
        }
        guard api.isSessionUnchanged(from: snapshot), !Task.isCancelled else { return nil }
        if let video = remote?.video { return video }
        return await request.directVideo(using: api, tmdbID: library.tmdbID ?? remote?.tmdbID, store: store)
      }) {
        guard let routes = await api.sessionScope.playbackCoordinator.localTrailer(library) else { return nil }
        return (routes, library.server.destination)
      }
    } else if let video {
      source = .youtube(video)
    } else {
      return nil
    }
    guard api.isSessionUnchanged(from: snapshot), !Task.isCancelled else { return nil }
    let fromLibrary = library?.video != nil || (library?.hasLocal == true && !isExtra)
    switch source {
    case .local: Logger.info(isExtra ? "[Trailer] 显示媒体库花絮" : "[Trailer] 显示媒体库本地预告片")
    case .youtube: Logger.info(fromLibrary ? "[Trailer] 显示媒体库提供的 YouTube 预告片" : "[Trailer] 显示 TMDB 提供的 YouTube 预告片")
    }
    return TrailerPlan(request: self, source: source, snapshot: snapshot,
      libraryDestination: fromLibrary ? library?.server.destination : nil)
  }

  @MainActor
  func directVideo(using api: APIService, tmdbID: Int?, store: TmdbLookupStore) async -> TrailerVideoID? {
    let resolved = title ?? TrailerTitle(kind: kind, tmdbID: tmdbID, season: season)
    guard let title = resolved, !Task.isCancelled, api.isValid, api.canRequestSuperUserEndpoints else { return nil }
    do {
      return try await store.trailer(for: title, access: nil)
    } catch TmdbDirectError.notCached {
      // 只在未查过时读取管理员配置。
    } catch { return nil }
    guard !Task.isCancelled, api.isValid, let access = try? await api.fetchTmdbAccess(),
      !Task.isCancelled, api.isValid else { return nil }
    return try? await store.trailer(for: title, access: access)
  }
}

/// 预告片用独立的花絮会话，不读取续播点、选轨记忆，也不向媒体库上报。
struct TrailerPlan: Identifiable {
  let id = UUID()
  var request: TrailerRequest
  let source: Source
  let snapshot: APIServiceSessionSnapshot
  var libraryDestination: PlaybackServer.Destination?
  #if MPTV_YOUTUBE_IN_APP
  var youtubeResolver: YouTubeTrailerResolver? = .appDefault
  var activeYouTubeResolver: YouTubeTrailerResolver? {
    PlaybackPreferences.forceYouTubeApp ? nil : youtubeResolver
  }
  #endif

  /// 只有直接交给外部 App 的预告片才跳过应用内播放器。
  var externalOnlyURL: URL? {
    guard case .youtube(let video) = source else { return nil }
    #if MPTV_YOUTUBE_IN_APP
    if activeYouTubeResolver != nil { return nil }
    #endif
    return video.appURL
  }

  /// 媒体库提供的是整剧预告片，剧集行补齐季号不影响它。TMDB 预告片和花絮兜底须按季重新判断。
  @MainActor
  func matching(_ current: TrailerRequest?, using api: APIService) -> Self? {
    guard let current, api.isSessionUnchanged(from: snapshot) else { return nil }
    if request == current { return self }
    guard let libraryDestination, let target = request.target, current.target == target,
      api.sessionScope.playbackCoordinator.isCurrentDestination(libraryDestination) else { return nil }
    var updated = self
    updated.request = current
    return updated
  }

  typealias LoadLocal = @MainActor () async -> ([PlaybackRoute], PlaybackServer.Destination?)?

  enum Source {
    case local(isExtra: Bool = false, fallback: @MainActor (TrailerRequest) async -> TrailerVideoID?, load: LoadLocal)
    case youtube(TrailerVideoID)
  }

  var isExtra: Bool {
    if case .local(let isExtra, _, _) = source { return isExtra }
    return false
  }

  var title: String { isExtra ? "花絮" : "预告片" }

  enum FileResult {
    case finished, cancelled, failedToStart, interrupted
  }

  enum Origin {
    case local(PlaybackServer.Destination?)
    #if MPTV_YOUTUBE_IN_APP
    case youtube(YouTubeTrailerResolver.Stream)
    #endif

    var destination: PlaybackServer.Destination? {
      switch self {
      case .local(let destination): destination
      #if MPTV_YOUTUBE_IN_APP
      case .youtube: nil
      #endif
      }
    }

    var duration: Double? {
      #if MPTV_YOUTUBE_IN_APP
      if case .youtube(let stream) = self { return stream.duration }
      #endif
      return nil
    }
  }

  enum Result: Equatable {
    case finished, cancelled, unavailable, interrupted
    case youtube(URL, inAppFailed: Bool = false)
  }

  @MainActor
  func canPlay(using api: APIService) -> Bool {
    api.isSessionUnchanged(from: snapshot) && api.playbackAvailability.isEnabled()
      && !api.sessionScope.playbackCoordinator.isBusy
  }

  /// 用户退出时不再试备用线路，也不跳出应用。
  @MainActor
  func play(
    using api: APIService,
    playFile: (PlaybackRoute, Origin) async -> FileResult
  ) async -> Result {
    func active() -> Bool { !Task.isCancelled && canPlay(using: api) }
    func attempt(_ route: PlaybackRoute, origin: Origin) async -> Result? {
      guard active() else { return .cancelled }
      let result = await playFile(route, origin)
      guard active() else { return .cancelled }
      switch result {
      case .finished: return .finished
      case .cancelled: return .cancelled
      case .interrupted: return .interrupted
      case .failedToStart: return nil
      }
    }
    guard active() else { return .cancelled }
    let video: TrailerVideoID
    switch source {
    case .youtube(let id):
      video = id
    case .local(let isExtra, let fallback, let load):
      if let (routes, destination) = await load() {
        for route in routes {
          if let result = await attempt(route, origin: .local(destination)) { return result }
        }
      }
      guard active() else { return .cancelled }
      if isExtra { return .unavailable }
      let id = await fallback(request)
      guard active() else { return .cancelled }
      guard let id else { return .unavailable }
      video = id
    }
    #if MPTV_YOUTUBE_IN_APP
    if let resolver = activeYouTubeResolver {
      if let stream = await resolver.resolve(video) {
        let route = PlaybackRoute(payload: .init(media: .url(stream.url)))
        if let result = await attempt(route, origin: .youtube(stream)) { return result }
      }
      guard active() else { return .cancelled }
      Logger.info("[Trailer] 应用内未能起播，尝试打开 YouTube")
      return .youtube(video.appURL, inAppFailed: true)
    }
    #endif
    return .youtube(video.appURL)
  }
}
