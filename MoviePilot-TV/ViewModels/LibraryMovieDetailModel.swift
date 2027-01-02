import Combine
import Foundation

/// 只读原条目。普通详情的预载、订阅和按名称匹配均不在这个模型中启动。
@MainActor
final class LibraryMovieDetailModel: ObservableObject {
  nonisolated deinit {}

  let movie: LibraryMovie
  private let api: APIService
  private let coordinator: PlaybackCoordinator
  @Published private(set) var detail: MoviePilotMediaItem? {
    didSet { recheckOnReturn = detail.map(coordinator.needsTransferCheck) ?? false }
  }
  // 离页期间复核期限也可能结束。回页时仍要核实一次当时未确认的快照。
  private var recheckOnReturn = false
  @Published private(set) var failed = false
  @Published private(set) var standalone: ServerMediaItem?
  @Published private(set) var directory: LibraryEpisodeDirectory?
  @Published private var seriesResolutionError: String?
  @Published private var directoryError: String?
  var episodeError: String? { seriesResolutionError ?? directoryError }
  private var completedRevision = 0
  @Published var progressRevision = 0
  @Published private(set) var contentRevision = 0
  var detailRevision: Int { contentRevision + (movie.isSeries ? progressRevision : 0) }
  @Published private var pendingProgressChange: WatchStateChange?
  var waitingForReports: Bool { pendingProgressChange != nil }
  private var directoryRevision = 0
  private(set) var requestedSeason: LibraryEpisodeDirectory.Season?
  private(set) var requestedEpisode: String?
  private var seriesTitle: String?
  private var mediaType: String { movie.isSeries ? "电视剧" : "电影" }
  var seriesID: String? { standalone == nil ? directory?.series.id ?? detail?.item_id : nil }
  var headerCard: MediaServerPlayItem? {
    guard movie.isSeries, standalone == nil else { return movie.card }
    guard let id = seriesID else { return nil }
    if id == movie.itemID, movie.card.playbackKind == .series { return movie.card }
    return MediaServerPlayItem(id: id, title: title, type: mediaType, server_type: movie.card.serverType,
      item_id: FlexibleString(id), item_type: "Series", server: movie.server.name)
  }
  @Published private(set) var progress: PlaybackWatchState?
  @Published private(set) var hasReadProgress = false
  @Published private(set) var cast: [Person] = []
  @Published private(set) var crew: [Person] = []
  private var portraits: [Person.ID: String] = [:]
  private var observations = Set<AnyCancellable>()
  private(set) lazy var similar = Paginator<MediaInfo>.mediaSimilar(apiService: api) { [weak self] in
    self?.similarSource
  }

  init(api: APIService, movie: LibraryMovie) {
    self.api = api
    self.movie = movie
    coordinator = api.sessionScope.playbackCoordinator
    similar.objectWillChange.sink { [weak self] in self?.objectWillChange.send() }.store(in: &observations)
    api.sessionScope.libraryContentChanges.sink { [weak self] change in
      guard let self, change.concernsLibraryItem(
        type: movie.isVideo ? "video" : (movie.isSeries ? "tv" : "movie"), detail: detail
      ) else { return }
      contentRevision += 1
    }.store(in: &observations)
    coordinator.changedLibraryEpisodes.sink { [weak self] entry in
      guard let self, directory?.series == entry.series, directory?.file(entry.id) != nil else { return }
      directory = nil
      directoryError = "分集已变化，请重新读取媒体库详情"
      // 复用详情页的刷新任务。当前页立即重读，被覆盖的页面在重新激活时重读。
      progressRevision += 1
    }.store(in: &observations)
    coordinator.watchStateChanging.sink { [weak self] change in
      guard let self, automaticallySelectsEpisode, concerns(change) else { return }
      pendingProgressChange = change
    }.store(in: &observations)
    coordinator.watchStateUpdates.sink { [weak self] change in
      guard let self, change == pendingProgressChange || concerns(change) else { return }
      progressRevision += 1
      if change == pendingProgressChange { pendingProgressChange = nil }
    }.store(in: &observations)
  }

  private func concerns(_ change: WatchStateChange) -> Bool {
    guard change.serverName == nil || change.serverName == movie.server.name else { return false }
    return change.concerns(tmdbID: serverTMDBID, itemID: seriesID ?? movie.itemID)
  }

  var isCurrent: Bool {
    api.isValid && api.playbackAvailability.canReadMediaRows && coordinator.libraryMovieServer(movie) != nil
  }

  var title: String {
    if standalone != nil { return seriesTitle ?? movie.card.title }
    return detail?.title.nilIfBlank ?? seriesTitle ?? movie.card.title
  }
  var year: String? { detail?.discMetadata.year?.nilIfBlank ?? movie.card.favoriteYear }
  var serverTMDBID: Int? {
    guard !movie.isVideo, standalone == nil else { return nil }
    return MediaIdentifier.validNumericIdentifier(detail?.tmdb_id?.nilIfBlank.flatMap(Int.init))
  }

  var presentation: MediaInfo {
    MediaInfo(tmdb_id: serverTMDBID, title: title, type: mediaType, year: year, overview: detail?.overview)
  }

  var similarSource: MediaInfo? {
    guard isCurrent, api.accessPolicy.canViewDetails, let id = serverTMDBID else { return nil }
    if let library = movie.library, !LibraryMoviePreferences.shared.recognizes(library, baseURL: api.baseURL) { return nil }
    return MediaInfo(tmdb_id: id, source: "themoviedb", type: mediaType)
  }

  func offersDiscSearchGuide(for episode: MoviePilotEpisode? = nil) -> Bool {
    guard isCurrent, api.accessPolicy.canViewDetails, coordinator.offersDiscSearch,
      !movie.isVideo, standalone == nil, movie.isSeries == (episode != nil) else { return false }
    let release = movie.isSeries ? episode?.airDate : detail?.premiere_date
    return EpisodeEntry.notAiredDate(release) == nil
  }

  func openTMDB(using handler: MediaActionHandler, source: MediaActionSource?) async -> MediaInfo? {
    guard isCurrent, api.requireDetailAccess() else { return nil }
    let media = presentation
    let session = api.sessionSnapshot()
    let history = api.sessionScope.libraryRecognition
    // 只有同一目标、同一条目、完全相同的识别输入才与卡片共享历史。文件编号不能替代整剧编号。
    let input = headerCard.map { LibraryRecognitionInput($0) }
    var key: String?
    var match: Int?
    if serverTMDBID == nil, !movie.isVideo, standalone == nil, let input, !input.id.isEmpty,
      input.title == media.title, input.year == media.year, input.type == media.type,
      let namespace = coordinator.recognitionNamespace(for: movie.server) {
      let candidate = input.key(namespace)
      key = candidate
      if let id = history.match(candidate, account: api.accountData), !history.shouldCheck(candidate) {
        let rejected = await api.rejectedRecognitionTargets(for: input.origin)
        guard !Task.isCancelled, api.isSessionUnchanged(from: session), isCurrent,
          serverTMDBID == nil, api.accessPolicy.canViewDetails else { return nil }
        if rejected.contains(where: { $0.id == id && $0.type == MediaTitleMatching.mediaKind(input.type) }) {
          history.forgetMatch(candidate, account: api.accountData)
        } else if history.match(candidate, account: api.accountData) == id {
          match = id
        }
      }
    }
    let result = await handler.getTMDBJumpTarget(
      for: media, targetTmdbId: match, useSharedMapping: false, retryRecognitionMiss: true, source: source)
    guard !Task.isCancelled, api.isSessionUnchanged(from: session), isCurrent,
      serverTMDBID == media.tmdb_id, title == media.title, year == media.year else { return nil }
    if match == nil, let key, let id = result?.tmdb_id {
      history.record(id, key: key, account: api.accountData)
    }
    return result
  }

  var loadingEpisodes: Bool {
    movie.isSeries && standalone == nil && directory == nil && episodeError == nil
  }

  var needsBrowseUpgrade: Bool {
    movie.isSeries && !canPlayEpisodes && api.backendVersion.readable != nil
      && api.playbackAvailability.allowsLibraryAccess && !api.playbackAvailability.canBrowseLibraries
  }

  var problem: String? { episodeError ?? (failed ? "媒体库详情读取失败" : nil) }

  /// 同一个播放或重试事件只强刷一次。离开时取消的读取留给下次激活补齐。
  func load(revision: Int) async {
    let started = detailRevision
    await load(refresh: revision != completedRevision)
    if !Task.isCancelled, isCurrent, started == detailRevision, problem == nil { completedRevision = revision }
  }

  func load(refresh: Bool = false) async {
    if movie.isSeries {
      await loadSeries(refresh: refresh)
      return
    }
    guard isCurrent, detail == nil || refresh || recheckOnReturn else { return }
    guard movie.itemID != nil, api.canBrowseLibrary(on: movie.server) else { return }
    let started = contentRevision
    do {
      let result = try await coordinator.libraryMovieDetail(movie, refresh: refresh)
      guard !Task.isCancelled, isCurrent, started == contentRevision else { return }
      detail = result
      failed = false
      setCredits(result.people)
    } catch {
      guard !Task.isCancelled, isCurrent, started == contentRevision else { return }
      failed = true
    }
  }

  /// 季、集入口只认服务器给出的所属剧。单集的 TMDB ID 不能用来查整剧。
  private func loadSeries(refresh: Bool) async {
    guard isCurrent, !waitingForReports else { return }
    let started = detailRevision
    let canBrowse = api.canBrowseLibrary(on: movie.server)
    // 返回仍在整理的作品时走共享缓存核实，避免页面本身无限期保留排队时的快照。
    if !refresh, !recheckOnReturn {
      if standalone != nil { return }
      if let directory, !directory.partial {
        if detail == nil, canBrowse {
          await loadSeriesInfo(directory.series.id, known: nil, canBrowse: true, refresh: false)
        }
        return
      }
    }
    directoryError = nil
    guard let id = movie.itemID, let server = coordinator.libraryMovieServer(movie) else {
      seriesResolutionError = "服务器没有提供可用的剧集编号"
      return
    }
    if needsBrowseUpgrade {
      seriesResolutionError = "浏览剧集需要 MoviePilot \(InAppPlaybackAvailability.libraryBrowseMinimumVersion) 或更高版本"
      return
    }
    seriesResolutionError = nil
    let kind = movie.card.playbackKind
    var series = kind == .series ? id : movie.card.browseSeriesID?.nilIfBlank
    var number = movie.card.browseSeason
    var seasonID = kind == .season ? id : nil
    var episodeID = kind == .episode ? id : nil
    var parent: MoviePilotMediaItem?
    if series == nil {
      if canBrowse, let actual = try? await coordinator.libraryMovieDetail(movie, refresh: refresh) {
        guard !Task.isCancelled, isCurrent, started == detailRevision else { return }
        let type = actual.item_type.lowercased()
        guard kind == .unspecifiedTV || (type == "season" && kind == .season) || (type == "episode" && kind == .episode)
        else { seriesResolutionError = "媒体条目已变化，请重新打开"; return }
        if type == "series" {
          series = id
          parent = actual
        } else {
          series = actual.series_id?.nilIfBlank
          seriesTitle = actual.series_name?.nilIfBlank
          if type == "episode", series == nil, let file = actual.item() {
            directory = nil
            standalone = file
            detail = actual
            failed = false
            setCredits(actual.people)
            return
          }
          seasonID = type == "season" ? id : actual.season_id
          number = actual.season_number
          episodeID = type == "episode" ? id : nil
        }
      } else if let file = await coordinator.libraryCardItem(server: server, itemID: id) {
        guard !Task.isCancelled, isCurrent, started == detailRevision else { return }
        if file.kind == .series, kind == .unspecifiedTV { series = id }
        if file.kind == .episode, kind != .season {
          series = file.seriesID
          seriesTitle = file.seriesName
          if series == nil {
            directory = nil
            standalone = file
            detail = nil
            failed = false
            setCredits([])
            return
          }
          number = file.seasonNumber
          episodeID = id
        }
      }
    }
    guard !Task.isCancelled, isCurrent, started == detailRevision else { return }
    guard let series else { seriesResolutionError = "无法确定所属剧集，请重试"; return }
    let ref = LibrarySeries(server: movie.server, id: series)
    if standalone != nil || (seriesID != nil && seriesID != series) {
      standalone = nil
      detail = nil
      directory = nil
      setCredits([])
    }
    // 整剧的展示资料和集目录独立加载。获取简介失败时仍能选集。
    async let metadata: Void = loadSeriesInfo(series, known: parent, canBrowse: canBrowse, refresh: refresh)
    let anchor = LibraryEpisodeDirectory.Season(id: seasonID, number: number)
    requestedEpisode = episodeID
    requestedSeason = seasonID == nil && number == nil ? nil : anchor
    do {
      let result = try await coordinator.libraryDirectory(
        ref, preferredSeason: number, anchor: kind == .season ? anchor : nil, refresh: refresh
      ) { [weak self] preview in
        guard let self, directory?.partial != false, isCurrent, !waitingForReports,
          started == detailRevision else { return }
        directory = preview
      }
      guard !Task.isCancelled, isCurrent, !waitingForReports, started == detailRevision else { return }
      directoryRevision = started
      directory = result
      if requestedEpisode != nil, result.file(id) == nil { directoryError = "所选分集已不在当前目录中" }
      else if kind == .season, anchoredSeason == nil { directoryError = "所选季已不在当前目录中" }
      else if !result.gaps.isEmpty { directoryError = "部分剧集读取失败，请重试" }
    } catch {
      guard !Task.isCancelled, isCurrent, !waitingForReports, started == detailRevision else { return }
      directoryError = "剧集读取失败，请重试"
    }
    await metadata
  }

  private func loadSeriesInfo(_ id: String, known: MoviePilotMediaItem?, canBrowse: Bool, refresh: Bool) async {
    guard canBrowse else { return }
    let started = contentRevision
    var result = known
    if result == nil { result = try? await coordinator.libraryMovieDetail(movie, itemID: id, refresh: refresh) }
    guard !Task.isCancelled, isCurrent, started == contentRevision else { return }
    guard let result, result.item()?.kind == .series else { failed = true; return }
    failed = false
    detail = result
    setCredits(result.people)
  }

  var initialSeason: LibraryEpisodeDirectory.Season? {
    guard let directory else { return nil }
    if let requestedEpisode, let row = directory.row(containing: requestedEpisode) { return row.season }
    if let anchoredSeason { return anchoredSeason }
    return directory.continuation.flatMap { directory.row(containing: $0.id)?.season } ?? directory.rows.first?.season ?? directory.seasons.first
  }

  private var anchoredSeason: LibraryEpisodeDirectory.Season? {
    guard let requestedSeason else { return nil }
    return directory?.matchingSeason(requestedSeason)
  }

  private var automaticallySelectsEpisode: Bool {
    movie.isSeries && standalone == nil && requestedEpisode == nil && movie.card.playbackKind != .episode
  }

  /// 旧目录仍可手动选集。只有写回后的新目录才能重新决定整剧或单季的播放目标。
  var needsEpisodeProgress: Bool {
    automaticallySelectsEpisode && (waitingForReports || directoryRevision != detailRevision)
  }

  var heroEpisode: ServerMediaItem? {
    needsEpisodeProgress ? nil : episodeHint
  }

  var episodeHint: ServerMediaItem? {
    if let standalone { return standalone }
    guard let directory else { return nil }
    if let requestedEpisode { return directory.file(requestedEpisode) }
    guard !directory.partial else { return nil }
    guard movie.card.playbackKind == .season else { return directory.continuation }
    guard let season = anchoredSeason else { return nil }
    return directory.continuation(in: season)
  }

  var canPlayEpisodes: Bool {
    guard isCurrent, let server = coordinator.libraryMovieServer(movie), server.isPlayable,
      api.playbackAvailability.offers(mediaType: mediaType) else { return false }
    return server.type.lowercased() != MediaServerType.trimemedia.rawValue ||
      api.backendVersion.supportsReading(InAppPlaybackAvailability.trimemediaStreamMinimumVersion)
  }

  func episodeTarget(_ id: String, pick: EpisodeFilePick? = nil) -> PlaybackTarget? {
    guard canPlayEpisodes, let directory, directory.file(id)?.hasFile == true else { return nil }
    return .libraryEpisode(.init(directory: directory, id: id), pick: pick)
  }

  func playbackTarget(for selected: LibraryQueuedEpisode, pick: EpisodeFilePick?) -> PlaybackTarget? {
    guard let directory, LibraryQueuedEpisode(directory: directory, id: selected.id).continuesSelection(selected)
    else { return nil }
    return episodeTarget(selected.id, pick: pick)
  }

  func canAddEpisodeFavorite(_ id: String) -> Bool {
    guard let directory, !directory.partial, directoryRevision == detailRevision else { return false }
    return directory.file(id) != nil
  }

  func episodeWatchMarkTarget(_ item: FavoriteTarget, selection: EpisodeFileSelection?) -> WatchMarkTarget? {
    guard let directory, !directory.partial, let file = directory.file(item.itemID) else { return nil }
    guard episodeTarget(file.id) != nil else { return .libraryEpisode(item, file: file) }
    guard let selection, selection.details.file == ServerFileRef(server: item.server, itemID: file.id),
      let id = selection.watchMarkItemID else { return nil }
    return .libraryEpisode(item, file: file, versionItemID: id)
  }

  /// 版本还没读完时，先按这份文件占住「标为已看」的位置。
  func pendingEpisodeWatchMarkTarget(_ item: FavoriteTarget) -> WatchMarkTarget? {
    guard let directory, !directory.partial, let file = directory.file(item.itemID) else { return nil }
    return .libraryEpisode(item, file: file)
  }

  var playbackTarget: PlaybackTarget? {
    if let standalone {
      guard canPlayEpisodes, standalone.hasFile else { return nil }
      return .standaloneEpisode(movie.server, standalone)
    }
    if movie.isSeries { return heroEpisode.flatMap { episodeTarget($0.id) } }
    guard isCurrent, let server = coordinator.libraryMovieServer(movie), server.isPlayable,
      HomeViewModel.inAppPlaybackItemID(
        movie.card, server: server.name, playableServers: [server.name], serverType: server.type,
        canRequestSuperUserEndpoints: api.canRequestSuperUserEndpoints, backendVersion: api.backendVersion) != nil
    else { return nil }
    return movie.playbackTarget
  }

  private var awaitingDetail: Bool {
    // 确定所属剧后，目录读取失败不代表并行加载的整剧资料已经返回。
    detail == nil && standalone == nil && !failed && seriesResolutionError == nil
      && movie.itemID != nil && api.canBrowseLibrary(on: movie.server)
  }

  /// 等详情首次返回后再核对版本，避免按钮在读取过程中换成另一份作品身份。
  var watchMarkTarget: WatchMarkTarget? {
    guard isCurrent, !awaitingDetail,
      let item = FavoriteTarget(server: movie.server.name, itemID: movie.isSeries && standalone == nil ? seriesID : movie.itemID,
      serverType: movie.card.serverType, destination: movie.server.destination) else { return nil }
    if movie.isVideo { return WatchMarkTarget(item: item, kind: .video) }
    if let standalone { return .libraryEpisode(item, file: standalone) }
    return .detail(item, kind: movie.isSeries ? .series : .movie, media: presentation)
  }

  func readProgress() async {
    guard !movie.isSeries else { return }
    guard let target = playbackTarget else { return }
    let state: PlaybackWatchState?
    if case .libraryVideo(let video, _) = target {
      state = try? await coordinator.libraryVideoProgress(video)
    } else {
      state = await coordinator.movieSelection(for: target)?.watchState
    }
    guard !Task.isCancelled, playbackTarget == target else { return }
    progress = state
    hasReadProgress = true
  }

  func files(onUpdate: @escaping @MainActor (MovieFileList) -> Void) async -> MovieFileList? {
    guard let target = playbackTarget else { return nil }
    return await coordinator.movieFileOptions(for: target, workTMDBID: serverTMDBID, onUpdate: onUpdate)
  }

  func confirmVideoPlayback(_ video: LibraryVideo, pick: EpisodeFilePick?) -> PlaybackTarget? {
    guard playbackTarget == .libraryVideo(video) else {
      coordinator.inform(PlaybackPreferences.isInAppPlaybackEnabled
        ? "播放来源已变化，请重新打开详情页" : PlaybackError.message(for: PlaybackError.disabledInSettings))
      return nil
    }
    return .libraryVideo(video, pick: pick)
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
      allowsRequests: allowsRequests, hasResolvedDetail: !awaitingDetail, detailFailed: failed)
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
        source: nil, raw_id: nil, name: name, latin_name: nil, character: actor ? credit.role?.nilIfBlank : nil,
        job: actor ? nil : job ?? credit.role?.nilIfBlank ?? credit.type?.nilIfBlank, roles: nil, profile_path: nil,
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
    if let rating = detail?.rating, rating > 0, rating <= 10 {
      facts.append(String(format: "%.1f 分", rating))
    }
    return facts + (detail?.genres.prefix(3).map { $0 } ?? [])
  }

  var source: [String] { [movie.server.name, movie.library?.name].compactMap { $0 } }

  func informationBlocks(includingMetadata: Bool) -> [ReadingBlock] {
    var blocks: [ReadingBlock] = []
    if includingMetadata {
      blocks.append(.field("媒体库", source.joined(separator: " · ")))
      if !facts.isEmpty { blocks.append(.field(movie.isVideo ? "视频" : "影片", facts.joined(separator: " · "))) }
    }
    if let overview = detail?.overview { blocks += ReadingSheetLayout.paragraphs(overview).map { ReadingBlock($0) } }
    for summary in fileSummary {
      if !blocks.isEmpty { blocks.append(.divider) }
      blocks += ReadingSheetLayout.paragraphs(summary).map { ReadingBlock($0) }
    }
    return blocks
  }

  var fileSummary: [String] {
    guard !movie.isSeries || standalone != nil else { return [] }
    return (detail?.media_sources ?? []).enumerated().map { index, source in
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
