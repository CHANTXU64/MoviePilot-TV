import Combine
import SwiftUI

#if TESTING
nonisolated struct LibraryHeroFocusKey: PreferenceKey {
  static let defaultValue: DetailHeaderButton? = nil
  static func reduce(value: inout DetailHeaderButton?, nextValue: () -> DetailHeaderButton?) {
    value = nextValue() ?? value
  }
}
#endif

struct LibraryMovieDetailView: View {
  @EnvironmentObject private var navigation: ImageNavigationCoordinator
  @EnvironmentObject private var handler: MediaActionHandler
  @EnvironmentObject private var notifications: NotificationManager
  @Environment(\.scenePhase) private var phase
  @Environment(\.playbackFocusHandoff) private var handoff
  @ObservedObject private var api: APIService
  @ObservedObject private var imageLifecycle: PageImageLifecycle
  @StateObject private var model: LibraryMovieDetailModel
  @State private var subscriptionHandler: SubscriptionHandler
  private let routeID: UUID
  private let allowsRequests: Bool

  @FocusState private var button: DetailHeaderButton?
  @FocusState private var accessory: DetailHeaderAccessory?
  @FocusState private var focusedRow: String?
  @State private var contentPage = false
  @State private var selection = MediaDetailCreditKind.cast
  @State private var showsOptions = false
  @State private var episodeSheet: EpisodeSheet?
  @State private var afterOptions: OptionsAction?
  @State private var reading: Reading?

  private enum OptionsAction {
    case play(PlaybackTarget, returningTo: PlaybackFocusTarget?)
    case openTMDB
  }

  private struct EpisodeSheet: Identifiable {
    let id: String
    let focus: PlaybackFocusTarget
  }

  @State private var retry = 0
  @State private var retrying = false
  @State private var tmdbTask: Task<Void, Never>?

  private struct Reading: Identifiable {
    let id = UUID()
    let title: String
    let blocks: [ReadingBlock]
  }

  init(api: APIService, movie: LibraryMovie, routeID: UUID, imageLifecycle: PageImageLifecycle, allowsRequests: Bool) {
    self.api = api
    self.routeID = routeID
    self.imageLifecycle = imageLifecycle
    self.allowsRequests = allowsRequests
    _model = StateObject(wrappedValue: LibraryMovieDetailModel(api: api, movie: movie))
    _subscriptionHandler = State(initialValue: SubscriptionHandler(apiService: api))
  }

  private var coordinator: PlaybackCoordinator { api.sessionScope.playbackCoordinator }
  private var isForeground: Bool {
    allowsRequests && phase == .active && imageLifecycle.phase == .active
  }
  private var active: Bool { isForeground && model.isCurrent }

  private var card: LibraryCardFocus? {
    model.headerCard.map { LibraryCardFocus(item: $0, server: model.movie.server.name, origin: model.movie.server.destination) }
  }

  private var creditKind: MediaDetailCreditKind? {
    .resolved(selected: selection, hasCast: !model.cast.isEmpty, hasCrew: !model.crew.isEmpty, isCastSettled: true)
  }

  private var showsSimilar: Bool { model.similarSource != nil && DetailMediaShelf.shows(model.similar) }

  private var showsEpisodes: Bool { model.movie.isSeries && model.standalone == nil }

  private var layout: DetailContentLayout {
    var rows: [String] = showsEpisodes ? ["episodes"] : []
    if creditKind != nil { rows.append("credits") }
    if !model.fileSummary.isEmpty { rows.append("files") }
    if showsSimilar { rows.append("similar") }
    return DetailContentLayout(rows: rows)
  }

  private struct ProgressRead: Equatable {
    let target: PlaybackTarget
    let revision: Int
  }

  private var progressRead: ProgressRead? {
    guard active, !model.movie.isSeries, let target = model.playbackTarget else { return nil }
    return ProgressRead(target: target, revision: model.progressRevision)
  }

  private func retryLoading() {
    guard active, !retrying else { return }
    if accessory == .retry { button = model.playbackTarget == nil ? .otherInfo : .play }
    retrying = true
    retry += 1
  }

  var body: some View {
    let revision = retry + (model.movie.isSeries ? model.progressRevision : 0)
    DetailPageShell(
      routeID: routeID, imageLifecycle: imageLifecycle, background: model.background(allowsRequests: allowsRequests),
      allowsRequests: allowsRequests, isHeaderLoading: model.loadingEpisodes,
      isContentLoading: false, title: model.title,
      showsContentPage: $contentPage, focusedButton: $button, focusedAccessory: $accessory, focusedRow: $focusedRow,
      preferredButton: { showsPlayButton ? .play : .otherInfo },
      showsPlayButton: showsPlayButton,
      hasPlaybackOptions: playbackOptionsTarget != nil,
      canReturnToPlay: { showsPlayButton },
      contentLayout: { layout }
    ) {
      hero
    } rows: { page in
      rows(page)
    }
    .task(id: active && !model.waitingForReports ? revision : nil) {
      guard active, !model.waitingForReports else { return }
      await model.load(revision: revision)
      if !Task.isCancelled { retrying = false }
    }
    .task(id: progressRead) {
      if progressRead != nil { await model.readProgress() }
    }
    .task(id: active ? model.similarSource?.tmdb_id : nil) {
      guard active, model.similarSource != nil, model.similar.items.isEmpty else { return }
      await model.similar.refresh()
    }
    .task(id: active ? card?.favoriteTarget(using: api)?.requestID : nil) {
      if active, let target = card?.favoriteTarget(using: api) {
        await api.sessionScope.favorites.refresh(target)
      }
    }
    .onReceive(coordinator.libraryCatalogChanges) { _ in model.objectWillChange.send() }
    .onReceive(coordinator.discSearch.changes) { _ in model.objectWillChange.send() }
    .onReceive(NotificationCenter.default.publisher(for: PlaybackPreferences.inAppPlaybackDidChangeNotification)) { _ in
      model.progressRevision += 1
    }
    .onChange(of: active) { _, active in
      if !active { cancelRequests() }
    }
    .onChange(of: showsPlayButton) { _, visible in
      guard !visible, button == .play, active, navigation.topEntryID == routeID else { return }
      button = .otherInfo
    }
    #if TESTING
    .preference(key: LibraryHeroFocusKey.self, value: button)
    #endif
    .onDisappear { cancelRequests() }
    .onReceive(api.navigationResets) { _ in
      subscriptionHandler.cancelPresentation()
      subscriptionHandler = SubscriptionHandler(apiService: api)
    }
    .mediaSubscriptionAlerts(using: subscriptionHandler)
    .sheet(item: $episodeSheet, onDismiss: finishOptions) { sheet in
      LibraryEpisodeOptions(model: model, api: api, play: { target in
        afterOptions = .play(target, returningTo: sheet.focus)
        episodeSheet = nil
      }, fileID: sheet.id, onOpenDiscDetail: openDiscDetail)
    }
    .sheet(item: $reading) { content in
      ReadingSheet(title: content.title, blocks: content.blocks)
    }
    .sheet(isPresented: $showsOptions, onDismiss: finishOptions) { movieOptions }
  }

  @ViewBuilder
  private var movieOptions: some View {
    // 面板跟随入页时的原条目，播放权限或目录刷新只影响能否起播。
    if case .libraryVideo(let video, _) = model.movie.playbackTarget {
      LibraryVideoOptions(video: video, model: model, api: api) { target in
        afterOptions = .play(target, returningTo: nil)
        showsOptions = false
      }
    } else {
      let guide: (() -> Void)? = model.offersDiscSearchGuide() ? { openDiscDetail() } : nil
      MoviePlaybackSheet(
        movie: model.presentation, resumes: model.progress?.resumes == true, header: nil,
        loadFiles: { await model.files(onUpdate: $0) }, setPreferred: nil, watchMarks: api.sessionScope.watchMarks,
        onPlay: { choice in
          showsOptions = false
          guard let target = model.playbackTarget(for: choice) else {
            coordinator.inform("播放来源已变化，请重新打开详情页")
            return
          }
          afterOptions = .play(target, returningTo: nil)
        }, onOpenDiscDetail: guide)
    }
  }

  private func openDiscDetail() {
    afterOptions = .openTMDB
    episodeSheet = nil
    showsOptions = false
  }

  private func finishOptions() {
    defer { afterOptions = nil }
    switch afterOptions {
    case .play(let target, let focus): play(target, returningTo: focus)
    case .openTMDB: openTMDB()
    case nil: break
    }
  }

  private func cancelRequests() {
    retrying = false
    tmdbTask?.cancel()
    tmdbTask = nil
    model.similar.cancel()
  }

  private var waitingForEpisode: Bool {
    showsEpisodes && model.canPlayEpisodes && (model.episodeError == nil || model.waitingForReports) &&
      (model.needsEpisodeProgress || model.directory == nil || model.directory?.partial == true) && model.playbackTarget == nil
  }

  private var showsPlayButton: Bool { waitingForEpisode || model.playbackTarget != nil }

  private var playbackOptionsTarget: PlaybackTarget? {
    model.standalone == nil ? model.playbackTarget : nil
  }

  private var hero: some View {
    DetailHero(
      title: model.title, primaryFacts: model.facts, overview: model.detail?.overview,
      secondaryFacts: model.source + [retrying ? "正在重试…" : model.problem].compactMap { $0 },
      credits: model.credits, isLoading: false, isFailed: model.failed, statusMessage: nil, isVerifyingSignIn: false
    ) {
      HStack(spacing: 20) {
        if showsPlayButton {
          Button {
            if let target = model.playbackTarget { play(target) }
            else { coordinator.inform(model.needsEpisodeProgress ? "正在读取进度" : "正在读取剧集") }
          } label: {
            HeroPlayButtonLabel(label: playLabel, checkingLibrary: waitingForEpisode)
          }
          .accessibilityLabel(playLabel?.accessibilityLabel ?? (waitingForEpisode ? "正在读取剧集" : "播放"))
          .focused($button, equals: .play)
        }
        if let target = playbackOptionsTarget {
          Button {
            if case .libraryEpisode(let entry, _) = target {
              episodeSheet = EpisodeSheet(id: entry.id, focus: .detailHeader(routeID: routeID))
            } else { showsOptions = true }
          } label: {
            Image(systemName: AppSymbol.playbackOptions)
          }
          .buttonBorderShape(.circle)
          .accessibilityLabel("播放选项")
          .focused($accessory, equals: .playbackOptions)
        }
        // 收藏和「已看」读到后才出现，排在它们前面，位置才不会变。
        Button(action: showInformation) { Image(systemName: AppSymbol.details) }
          .buttonBorderShape(.circle)
          .accessibilityLabel(model.movie.isVideo ? "视频信息" : "影片信息")
          .focused($button, equals: .otherInfo)
        favorite
        if let target = model.watchMarkTarget {
          WatchMarkButton(marks: api.sessionScope.watchMarks, target: target, compact: true, disabled: !active,
            prepareSave: { notifications.detailSuccess(on: navigation, routeID: routeID) })
            .focused($accessory, equals: .watchMark)
        }
        if api.accessPolicy.canViewDetails, model.isCurrent {
          Button(action: openTMDB) {
            Label("TMDB", systemImage: AppSymbol.link)
          }
          .accessibilityHint("手动识别并打开 TMDB 详情")
          .focused($accessory, equals: .links)
        }
        if (model.problem != nil || retrying) && !model.needsBrowseUpgrade {
          Button(action: retryLoading) { LoadingIcon(systemImage: AppSymbol.retry, isLoading: retrying) }
            .disabled(!active || retrying)
            .buttonBorderShape(.circle)
            .accessibilityLabel("重新读取媒体库详情")
            .focused($accessory, equals: .retry)
        }
      }
      .foregroundStyle(.primary)
    }
  }

  private var playLabel: HeroPlayLabel? {
    if model.needsEpisodeProgress {
      return HeroPlayLabel(title: "正在读取进度", accessibilityLabel: "正在读取进度")
    }
    guard let file = model.heroEpisode else {
      return MediaDetailView.heroPlayLabel(isReady: model.hasReadProgress, seriesAction: nil,
        movieProgress: model.progress?.fraction, resumesMovie: model.progress?.resumes == true)
    }
    let action = file.watchState.resumes ? "继续播放" : "播放"
    let number = model.directory?.row(containing: file.id)?.season.number ?? file.seasonNumber
    let season = number.map { $0 == 0 ? "特别篇" : "第 \($0) 季" }
    let episode = file.episodeNumber.map { "第 \($0) 集" } ?? file.name?.nilIfBlank
    let title = [action, season, episode].compactMap { $0 }.joined(separator: " ")
    return HeroPlayLabel(title: title, progress: file.watchState.fraction, accessibilityLabel: title)
  }

  @ViewBuilder
  private var favorite: some View {
    if let target = card?.favoriteTarget(using: api),
      let action = api.sessionScope.favorites.presentation(of: target, listed: model.headerCard?.favorite) {
      Button {
        let favorites = api.sessionScope.favorites
        let onSaved = notifications.detailSuccess(on: navigation, routeID: routeID)
        Task {
          guard active, card?.favoriteTarget(using: api)?.requestID == target.requestID else { return }
          let problem = await favorites.perform(action, on: target, card: model.headerCard) {
            if active { onSaved($0) }
          }
          if let problem, active {
            notifications.show(message: problem, type: .error)
          }
        }
      } label: {
        LoadingIcon(systemImage: action.systemImage, isLoading: action.isLoading)
      }
      .buttonBorderShape(.circle)
      .accessibilityLabel(action.title)
      .focused($accessory, equals: .favorite)
    }
  }

  @ViewBuilder
  private func rows(_ page: DetailPageRows) -> some View {
    if showsEpisodes {
      page.row("episodes") { header in
        LibraryEpisodeShelf(model: model, ownerID: routeID, showsHeader: header, active: active,
          retry: retryLoading, play: { play($0, returningTo: $1) },
          options: { episodeSheet = EpisodeSheet(id: $0, focus: $1) })
      }
    }
    if let creditKind {
      page.row("credits") { header in
        DetailCreditsRow(
          cast: model.cast, crew: model.crew, kind: creditKind, selection: $selection, castTail: .none,
          showsHeader: header, loadMoreCast: { _ in }, onRetryCast: {},
          onOpen: { person in
            let job = person.job ?? person.character ?? "演员"
            reading = Reading(title: person.name ?? job, blocks: [.field(model.title, job)])
          }, serverPortrait: model.portrait)
      }
    }
    if !model.fileSummary.isEmpty {
      page.row("files") { header in
        VStack(alignment: .leading, spacing: 20) {
          if header { Text("文件信息").font(.callout.bold()).foregroundStyle(.secondary).padding(.leading, 89) }
          FocusedCardScrollView(inset: 81) {
            HStack(spacing: 40) {
              ForEach(Array(model.fileSummary.enumerated()), id: \.offset) { _, summary in
                Button {
                  reading = Reading(title: model.title, blocks: ReadingSheetLayout.paragraphs(summary).map { ReadingBlock($0) })
                } label: {
                  Text(summary).font(.caption).lineLimit(5).multilineTextAlignment(.leading)
                    .frame(width: 500, height: 220, alignment: .topLeading)
                }
              }
            }
            .padding(.horizontal, 81)
            .padding(.vertical, 30)
          }
          .scrollClipDisabled()
          .focusSection()
        }
      }
    }
    if showsSimilar {
      page.row("similar") { header in
        DetailMediaShelf(
          title: "类似", paginator: model.similar,
          subscriptionHandler: subscriptionHandler,
          tail: .resolve(isLoadingMore: model.similar.isLoadingMore, hasError: model.similar.hasError),
          onRetry: { model.similar.startRetryAfterError() }, showsHeader: header,
          imageConfigurationIdentity: api.imageConfigurationIdentity,
          onTap: { navigation.push($0, loadingPosterURL: $0.imageURLs(using: api).poster) })
      }
    }
  }

  private func showInformation() {
    reading = Reading(title: model.title, blocks: model.informationBlocks(includingMetadata: true))
  }

  private func play(_ selected: PlaybackTarget, returningTo focus: PlaybackFocusTarget? = nil) {
    guard isForeground, navigation.topEntryID == routeID else { return }
    let target: PlaybackTarget
    if case .libraryVideo(let video, let pick) = selected {
      guard let current = model.confirmVideoPlayback(video, pick: pick) else { return }
      target = current
    } else if case .libraryEpisode(let entry, let pick) = selected {
      guard model.isCurrent else { return }
      guard let current = model.playbackTarget(for: entry, pick: pick) else {
        coordinator.inform("剧集已变化，请重新选择")
        return
      }
      target = current
    } else {
      guard model.playbackTarget != nil else { return }
      target = selected
    }
    handoff.play(returningTo: focus ?? .detailHeader(routeID: routeID), on: coordinator) {
      coordinator.play(target, media: model.movie.isSeries || model.movie.isVideo ? nil : model.presentation)
    }
  }

  private func openTMDB() {
    guard active, navigation.topEntryID == routeID, tmdbTask == nil else { return }
    let token = navigation.sourceToken()
    let source = MediaActionSource(coordinator: navigation, token: token)
    tmdbTask = Task {
      defer { if !Task.isCancelled { tmdbTask = nil } }
      guard let target = await model.openTMDB(using: handler, source: source), !Task.isCancelled else { return }
      navigation.push(target, loadingPosterURL: model.movie.card.imageURLs(using: api).image, ifCurrent: token)
    }
  }
}
