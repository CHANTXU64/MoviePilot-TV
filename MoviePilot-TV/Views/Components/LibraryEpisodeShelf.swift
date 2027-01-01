import SwiftUI

/// 服务器的季可以同号或没有季号。选季控件使用当次目录的下标，保留位置时用原始季身份。
struct LibraryEpisodeShelf: View {
  @ObservedObject var model: LibraryMovieDetailModel
  let ownerID: UUID
  let showsHeader: Bool
  let active: Bool
  let retry: () -> Void
  let play: (PlaybackTarget, PlaybackFocusTarget) -> Void
  let options: (String, PlaybackFocusTarget) -> Void

  @State private var selected: LibraryEpisodeDirectory.Season?
  @State private var pageStart: Int?
  @State private var restore = PlaybackFocusRestore<EpisodeRowFocus>()
  @FocusState private var focus: EpisodeRowFocus?
  @FocusState private var focusedSeason: Int?
  private let pageSize = 50

  var body: some View {
    let directory = model.directory
    let seasons = directory?.seasons ?? []
    let season = selected.flatMap { seasons.contains($0) ? $0 : nil } ?? model.initialSeason
    let rows = directory?.rows.filter { $0.season == season } ?? []
    let episodes = rows.enumerated().map { MoviePilotEpisode(library: $0.element, index: $0.offset) }
    let hint = model.episodeHint.flatMap { directory?.row(containing: $0.id)?.id }
    let index = hint.flatMap { id in episodes.firstIndex { $0.id == id } } ?? 0
    let start = min(pageStart ?? (index / pageSize * pageSize), max(0, (episodes.count - 1) / pageSize * pageSize))
    let page = episodes[start..<min(episodes.count, start + pageSize)]
    let choices = seasons.enumerated().map { offset, value in
      EpisodeSeasonOption(id: offset, title: directory?.titles[value]?.nilIfBlank ??
        value.number.map { $0 == 0 ? "特别篇" : "第 \($0) 季" } ?? "未编号季 \(offset + 1)", number: value.number)
    }
    EpisodeShelf(
      seasons: choices, season: season.flatMap { seasons.firstIndex(of: $0) },
      content: page.isEmpty ? status : .episodes(page),
      groupID: season.map { "\($0.id ?? "")|\($0.number.map(String.init) ?? "")" },
      hintedEpisodeID: hint, showsHeader: showsHeader, hasControls: episodes.count > pageSize,
      focus: $focus, focusedSeason: $focusedSeason,
      onSelectSeason: { index in
        guard seasons.indices.contains(index) else { return }
        selected = seasons[index]
        pageStart = nil
      }, onBrowse: { _ in selected = season; pageStart = start }
    ) {
      if episodes.count > pageSize {
        EpisodePageRangePicker(episodes: episodes, pageSize: pageSize, offset: start) {
          selected = season
          pageStart = $0
        }
      }
    } card: { episode, loadsImage in
      card(episode, row: rows[episode.index], loadsImage: loadsImage)
    }
    .playbackFocusReturn(
      $restore, focused: focus, focus: $focus, isEnabled: active,
      canRestore: { target in
        guard case .episode(let id) = target else { return false }
        return page.contains { $0.id == id }
      }, match: { target in
        guard case .libraryEpisode(let owner, let id) = target, owner == ownerID else { return nil }
        return .episode(id)
      })
  }

  private var status: EpisodeShelfContent {
    if model.loadingEpisodes { return .status(.loading("正在读取剧集"), retry: nil) }
    if let error = model.episodeError { return .status(.failed(error), retry: model.needsBrowseUpgrade ? nil : retry) }
    return .status(.empty("这一季暂无剧集"), retry: nil)
  }

  private func card(_ episode: MoviePilotEpisode, row: LibraryEpisodeDirectory.Row, loadsImage: Bool) -> some View {
    let file = row.item
    let destination = PlaybackFocusTarget.libraryEpisode(ownerID: ownerID, id: row.id)
    let target = model.episodeTarget(file.id)
    let show = { options(file.id, destination) }
    let start = {
      if let target { play(target, destination) } else { show() }
    }
    return EpisodeCard(
      episode: episode, stillURL: file.thumbnailURL, stillSize: EpisodeCardLayout.stillSize,
      loadsImage: loadsImage, status: target == nil ? nil : .playable, watchProgress: file.watchState.fraction,
      accessibilityStatus: file.watchState.completed ? "已看" : nil,
      onSelect: row.copies.filter(\.hasFile).count > 1 ? show : start, onPlayPause: start,
      onShowDetails: show, onFocus: nil)
      .focused($focus, equals: .episode(episode.id))
  }
}

struct LibraryVideoOptions: View {
  let video: LibraryVideo
  @ObservedObject var model: LibraryMovieDetailModel
  let api: APIService
  let play: (PlaybackTarget) -> Void
  @State private var selection: EpisodeFileSelection?
  @State private var failed = false
  @FocusState private var focusesPlay: Bool

  var body: some View {
    ReadingSheet(
      title: model.title, blocks: model.informationBlocks(includingMetadata: false),
      focusesBodyByDefault: false, size: .expanded, minimumReadingHeight: 160
    ) {
      SheetActionButton(title: model.progress?.resumes == true ? "继续播放" : "播放",
        systemImage: AppSymbol.play, loadingTitle: "", isLoading: false, focus: $focusesPlay) {
        play(.libraryVideo(video, pick: selection?.pick))
      }
    } footer: {
      if let visible = selection {
        EpisodeFileSection(selection: Binding(get: { visible }, set: { selection = $0 }))
      } else if failed {
        Text("无法读取版本和轨道，可尝试直接播放").font(.caption)
      } else {
        PlaybackFileLoading(message: "正在读取版本和轨道")
      }
    }
    .defaultFocus($focusesPlay, true)
    .task(id: video) {
      do {
        let details = try await api.sessionScope.playbackCoordinator.libraryVideoOptions(video)
        if !Task.isCancelled { selection = EpisodeFileSelection(details) }
      } catch {
        if !Task.isCancelled { failed = true }
      }
    }
  }
}

/// 面板只允许在本集的副本中选择文件，版本、音轨和字幕沿用普通详情控件。
struct LibraryEpisodeOptions: View {
  @Environment(\.dismiss) private var dismiss
  @ObservedObject var model: LibraryMovieDetailModel
  let api: APIService
  let play: (PlaybackTarget) -> Void
  @State var fileID: String
  var onOpenDiscDetail: (() -> Void)? = nil
  @State private var selection: EpisodeFileSelection?
  @State private var failed = false
  @FocusState private var focusesPlay: Bool
  @FocusState private var focusesFavorite: Bool

  var body: some View {
    if let directory = model.directory, let row = directory.row(containing: fileID), let file = directory.file(fileID) {
      options(row: row, file: file)
    } else {
      ReadingSheet(title: model.title, blocks: [ReadingBlock("这一集已不在当前目录中")])
    }
  }

  private func options(row: LibraryEpisodeDirectory.Row, file: ServerMediaItem) -> some View {
    let episode = MoviePilotEpisode(library: row, index: 0, selectedFile: file)
    let copies = row.copies.filter(\.hasFile)
    let item = FavoriteTarget(server: model.movie.server.name, itemID: file.id,
      serverType: model.movie.card.serverType, destination: model.movie.server.destination)
    let saved = model.movie.library?.isFavorites == true && model.movie.itemID == file.id
    let status = item.map { api.sessionScope.favorites.status(of: $0) }
    let missing = saved && status == .missing
    let pick = selection?.details.file.itemID == file.id ? selection?.pick : nil
    let target = missing ? nil : model.episodeTarget(file.id, pick: pick)
    return ReadingSheet(
      title: episode.cardTitle, blocks: EpisodeActionSheet.blocks(for: episode),
      focusesBodyByDefault: target == nil && !missing, size: target == nil ? .compact : .expanded,
      minimumReadingHeight: target == nil ? nil : 160
    ) {
      VStack(alignment: .leading, spacing: 20) {
        Text(model.title).font(.headline).lineLimit(2)
        if let label = episode.episodeLabel { Text(label).foregroundStyle(.secondary) }
        Spacer(minLength: 24)
        if let target {
          SheetActionButton(title: file.watchState.resumes ? "继续播放" : "播放",
            systemImage: AppSymbol.play, loadingTitle: "", isLoading: false, focus: $focusesPlay) { play(target) }
          if let onOpenDiscDetail, model.offersDiscSearchGuide(for: episode) {
            LibraryDiscSearchButton(isEpisode: true, openTMDB: onOpenDiscDetail)
          }
        }
        if let item {
          let verified = model.canAddEpisodeFavorite(file.id)
          if verified || saved {
            SheetFavoriteButton(favorites: api.sessionScope.favorites, itemID: item, target: "这一集",
              allowsRemovingMissing: saved, allowsAdding: verified, focus: $focusesFavorite)
          }
          let mark = model.episodeWatchMarkTarget(item, selection: selection)
          // 换文件的那一刻选择还是旧文件的，也算没读完。
          let isReading = selection?.details.file.itemID != file.id && !failed
          if !missing, let shown = mark ?? (isReading ? model.pendingEpisodeWatchMarkTarget(item) : nil) {
            WatchMarkButton(marks: api.sessionScope.watchMarks, target: shown, waitingForDetail: mark == nil)
          }
        }
      }
    } footer: {
      VStack(alignment: .leading, spacing: 16) {
        if copies.count > 1 {
          ShelfMenuPicker(title: "播放文件", selection: $fileID, options: copies.enumerated().map { index, copy in
            PickerOption(title: "\(index + 1) · \(copy.path?.nilIfBlank ?? copy.name ?? copy.id)", value: copy.id)
          })
        }
        if target != nil, let visible = selection, visible.details.file.itemID == file.id {
          EpisodeFileSection(selection: Binding(get: { visible }, set: { selection = $0 }))
        } else if target != nil, failed {
          Text("无法读取版本和轨道，可尝试直接播放").font(.caption)
        } else if target != nil {
          PlaybackFileLoading(message: "正在读取版本和轨道")
        }
      }
      .padding(.top, 24)
    }
    .defaultFocus(missing ? $focusesFavorite : $focusesPlay, true)
    .onChange(of: status) { previous, current in
      guard saved else { return }
      if current == .missing { focusesFavorite = true }
      if previous == .missing, current == .known(false) { dismiss() }
    }
    .task(id: target == nil ? nil : file.id) {
      selection = nil
      failed = false
      guard case .libraryEpisode(let entry, _) = target else { return }
      do {
        let result = try await api.sessionScope.playbackCoordinator.libraryEpisodeOptions(entry)
        if !Task.isCancelled { selection = EpisodeFileSelection(result) }
      } catch {
        if !Task.isCancelled { failed = true }
      }
    }
  }
}
