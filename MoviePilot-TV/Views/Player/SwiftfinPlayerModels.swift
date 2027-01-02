import Foundation
import Observation
import SwiftUI

// 移植自 Swiftfin 的播放界面读取的是 Jellyfin SDK 的数据类型（BaseItemDto、ChapterInfo、BaseItemPerson、MediaStream…）。
// 这里按同名提供只含界面用到成员的适配类型，移植文件不用改类型名；数据来自与服务器无关的 `ServerMediaItem`、`ServerMediaSource`。
// 目前只填播放本身已有的数据（标题、季集号、片长、章节、播放器读到的音轨字幕、可选的版本）。演职员、片源详情
// 等元数据暂不接入。片头片尾直接读取当前文件的服务器数据。
// 从详情页按集播放时，标题、季集号用 MoviePilot 集列表的，上一集/下一集和同季列表也按它走（见 `UserSession`）；
// 其他入口（首页“最近添加”、整剧从第一集播）没有集列表，队列为空。

// MARK: - 条目

nonisolated enum BaseItemKind: String {
  case audio, audioBook, book, boxSet, episode, liveTvProgram, movie, musicAlbum, musicVideo
  case photo, photoAlbum, playlist, program, recording, season, series, trailer, tvProgram, video
  case person, other

  init(_ kind: ServerMediaItem.Kind) {
    switch kind {
    case .movie: self = .movie
    case .video: self = .video
    case .episode: self = .episode
    case .series: self = .series
    case .other: self = .other
    }
  }

  var preferredPosterDisplayType: PosterDisplayType {
    switch self {
    case .episode, .musicVideo, .video, .program, .tvProgram, .liveTvProgram, .recording: .landscape
    case .audio, .musicAlbum, .photo, .photoAlbum, .playlist: .square
    default: .portrait
    }
  }
}

nonisolated enum MediaType {
  case video
  case audio
}

/// 直播节目信息。直连播放没有直播，恒为 nil。
nonisolated struct ProgramInfo {
  let id: String?
  let displayTitle: String
  let overview: String?
}

/// Jellyfin trickplay 图集参数。目前恒为空（接入点见 `JellyfinClient.trickplayTileURL`）。
nonisolated struct TrickplayInfo {
  let width: Int?
  let height: Int?
  let tileWidth: Int?
  let tileHeight: Int?
  let interval: Int?
}

/// 与 Jellyfin `BaseItemDto` 同名的条目适配。
nonisolated struct BaseItemDto: Identifiable {
  var id: String?
  var name: String?
  var type: BaseItemKind?
  var overview: String?
  var premiereDate: Date?
  var runTimeTicks: Int?
  var officialRating: String?
  var communityRating: Double?
  var genres: [String]?
  var indexNumber: Int?
  var parentIndexNumber: Int?
  var seriesName: String?
  var seriesID: String?
  var seasonID: String?
  var seasonName: String?
  var mediaType: MediaType?
  var mediaSources: [PlaybackMediaSourceInfo]?
  var people: [BaseItemPerson]?
  /// 竖版海报、横版缩略图地址（不带密钥）。
  var portraitImageURL: URL?
  var landscapeImageURL: URL?
  /// 从详情页按集播放时，MoviePilot 集列表里的这一集和它所在那一季的列表；换集时随条目交给协调器。
  var queuedEpisode: QueuedEpisode?
  var libraryEpisode: LibraryQueuedEpisode?
  var playbackItemID: String? { queuedEpisode?.discProgram?.itemID ?? id }

  // 直播、节目、附加内容相关，直连播放不出现。
  var currentProgram: ProgramInfo? { nil }
  var trickplay: [String: [String: TrickplayInfo]]? { nil }
  var startDate: Date? { nil }
  var endDate: Date? { nil }
  var channelName: String? { nil }
  var extraType: String? { nil }
  var isLiveStream: Bool { false }
  var canBeRecorded: Bool { false }

  init(id: String?) {
    self.id = id
  }

  /// 播放界面的条目：标题、季集号、简介、日期、评分和图片都取 `metadata`（MoviePilot 为准，缺的项用媒体服务器的，
  /// 见 `PlaybackMetadata`），与播放界面标题同一份来源。演职员暂不接入；章节不在条目上，见 `MediaSession.chapters`。
  /// 按集播放时带上队列用的剧集、季标识；其他条目不带，播放界面的队列为空。
  init(item: ServerMediaItem, metadata: PlaybackMetadata, episode: QueuedEpisode? = nil) {
    id = item.id
    type = BaseItemKind(item.kind)
    runTimeTicks = item.runtimeSeconds.map(Self.ticks(seconds:))
    apply(metadata)
    if let episode {
      queuedEpisode = episode
      if let program = episode.discProgram { id = program.queueID(episode.episode) }
      seriesID = String(episode.context.tmdbID)
      seasonID = UserSession.queueSeasonID(episode.episode.seasonNumber)
    }
  }

  /// 只携带本次从详情页选中的集信息，不能用作媒体库身份或连播队列。
  init(trial metadata: PlaybackMetadata) {
    self.init(id: nil)
    type = .episode
    apply(metadata, trial: true)
    if seriesName == nil, name == nil { name = seasonEpisodeLabel ?? episodeLocator }
  }

  private mutating func apply(_ metadata: PlaybackMetadata, trial: Bool = false) {
    if type == .episode, let title = metadata.title,
      PlaybackTitles.isPlaceholderEpisodeName(title, episodeNumber: metadata.episodeNumber)
    {
      // 试看工具栏另有季集号。正式播放的信息面板仍用季集号代替占位集名。
      name = trial ? nil : metadata.playerTitles(isEpisode: true).primary
    } else {
      name = metadata.title
    }
    indexNumber = metadata.episodeNumber
    parentIndexNumber = metadata.seasonNumber
    seriesName = metadata.seriesName
    overview = metadata.overview
    premiereDate = Self.day(metadata.premiereDate)
    communityRating = metadata.communityRating
    officialRating = metadata.officialRating
    portraitImageURL = metadata.posterURL
    landscapeImageURL = metadata.thumbnailURL
  }

  /// 正在播的条目。片长按所播文件（所选片源的，见 `PlaybackDuration`），信息面板、选集里的当前一集都读这份；
  /// 起播后播放器读出的时长由 `MediaSession.runtime` 给出。
  @MainActor
  static func playback(_ prepared: PreparedPlayback) -> BaseItemDto {
    var dto = BaseItemDto(item: prepared.item, metadata: prepared.metadata, episode: prepared.isManualOnly ? nil : prepared.episode)
    if let entry = prepared.libraryEpisode { dto.attachLibrary(entry) }
    dto.runTimeTicks = prepared.durationSeconds(playerSeconds: nil).map(Self.ticks(seconds:))
    return dto
  }

  private mutating func attachLibrary(_ entry: LibraryQueuedEpisode) {
    libraryEpisode = entry
    seriesID = "library-" + entry.series.id
    let season = entry.directory.row(containing: entry.id)?.season
    seasonID = season.flatMap { entry.directory.seasons.firstIndex(of: $0) }.map { "library-season-\($0)" }
  }

  static func library(_ item: ServerMediaItem, in directory: LibraryEpisodeDirectory) -> BaseItemDto {
    var dto = BaseItemDto(item: item, metadata: item.metadata)
    dto.attachLibrary(.init(directory: directory, id: item.id))
    return dto
  }

  nonisolated static func ticks(seconds: Double) -> Int { Int(seconds * 10_000_000) }

  /// 选集列表、上一集和下一集里的一集：信息来自集列表，缺的项用服务器条目的。剧照地址按当前的图片设置生成
  /// （开了图片缓存时走 MoviePilot 的图片代理，要带会话加载，见 `PosterImage`）。
  @MainActor
  static func playback(_ item: ServerMediaItem, episode: QueuedEpisode, api: APIService) -> BaseItemDto {
    BaseItemDto(
      item: item, metadata: PlaybackMetadataLookup.metadata(for: episode, api: api).filling(item.metadata), episode: episode)
  }

  /// `yyyy-MM-dd` 开头的日期（服务器的带时间，只取日期部分），按本地日历的那一天。
  static func day(_ value: String?) -> Date? {
    guard let value, value.count >= 10 else { return nil }
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.dateFormat = "yyyy-MM-dd"
    return formatter.date(from: String(value.prefix(10)))
  }

  // MARK: 与 Swiftfin 的 BaseItemDto 扩展相同的派生值

  var displayTitle: String {
    name ?? .emptyDash
  }

  var runtime: Duration? {
    guard let ticks = runTimeTicks, ticks > 0 else { return nil }
    return Duration.ticks(ticks)
  }

  var seasonEpisodeLabel: String? {
    guard let seasonNo = parentIndexNumber, let episodeNo = indexNumber else { return nil }
    return L10n.seasonAndEpisode(String(seasonNo), String(episodeNo))
  }

  var episodeLocator: String? {
    guard let episodeNo = indexNumber else { return nil }
    return L10n.episodeNumber(episodeNo)
  }

  var parentTitle: String? {
    switch type {
    case .episode, .season: seriesName
    default: nil
    }
  }

  /// 片长文字（如「2小时 5分钟」）。
  static func runTimeLabel(seconds: Double) -> String? {
    let formatter = DateComponentsFormatter()
    formatter.unitsStyle = .abbreviated
    formatter.allowedUnits = [.hour, .minute]
    return formatter.string(from: seconds)
  }

  var premiereDateLabel: String? {
    guard let premiereDate else { return nil }
    let formatter = DateFormatter()
    formatter.dateStyle = .medium
    return formatter.string(from: premiereDate)
  }

  var premiereDateYear: String? {
    guard let premiereDate else { return nil }
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy"
    return formatter.string(from: premiereDate)
  }

  /// 合并同一人的多个幕后职务，与 Swiftfin 相同。
  var mergedPeople: [BaseItemPerson]? {
    guard let people else { return nil }
    let crew = Dictionary(grouping: people.filter(\.isCrew), by: \.id)
    var seen: Set<String> = []
    return people.compactMap { person in
      guard person.isCrew, let id = person.id, let credits = crew[id], credits.count > 1 else {
        return person
      }
      guard seen.insert(id).inserted else { return nil }
      var roles: [String] = []
      for role in credits.compactMap(\.role) where !role.isEmpty && !roles.contains(role) {
        roles.append(role)
      }
      var merged = person
      merged.role = roles.isEmpty ? nil : roles.joined(separator: " / ")
      return merged
    }
  }

  func posterSubtitle(using field: Any? = nil) -> String? { nil }
}

nonisolated extension BaseItemDto: Hashable {
  static func == (lhs: BaseItemDto, rhs: BaseItemDto) -> Bool { lhs.id == rhs.id }
  func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

extension BaseItemDto: Poster {

  typealias Environment = Empty

  var preferredPosterDisplayType: PosterDisplayType {
    type?.preferredPosterDisplayType ?? .portrait
  }

  var subtitle: String? {
    switch type {
    case .episode: seasonEpisodeLabel
    default: nil
    }
  }

  /// 海报没图时的占位，和 App 其他页面的媒体类型图标一致；播放器用不到的类型（音乐等）显示通用缺图占位。
  var systemImage: String {
    switch type {
    case .movie, .video: AppSymbol.movie
    case .series, .season, .episode, .program: AppSymbol.tv
    case .boxSet: AppSymbol.collection
    case .person: AppSymbol.person
    default: AppSymbol.imagePlaceholder
    }
  }

  var posterLabel: some View {
    BaseItemDtoPosterLabel(item: self)
  }

  func imageSources(for displayType: PosterDisplayType, environment: Empty) -> [ImageSource] {
    let url = displayType == .landscape ? landscapeImageURL ?? portraitImageURL : portraitImageURL ?? landscapeImageURL
    return url.map { [ImageSource(url: $0)] } ?? []
  }
}

// MARK: - 演职员

nonisolated enum PersonKind: String, CaseIterable {
  case unknown, actor, director, composer, writer, guestStar, producer

  /// 与 Swiftfin `PersonKind.supportedCases` 相同。
  static var supportedCases: [PersonKind] { [.actor, .director, .writer, .producer] }

  var isSupported: Bool { Self.supportedCases.contains(self) }
}

/// 与 Jellyfin `BaseItemPerson` 同名的演职员适配。
nonisolated struct BaseItemPerson: Hashable, Identifiable {
  var id: String?
  var name: String?
  var role: String?
  var type: PersonKind?
  var imageURL: URL?

  var displayTitle: String {
    name ?? .emptyDash
  }

  var isCrew: Bool {
    type == .director || type == .writer || type == .producer
  }

  /// 幕后职务原样显示；演员有多个角色名时只取第一个（与 Swiftfin 相同）。
  var displayRole: String? {
    guard let role else { return nil }
    guard !isCrew else { return role }
    let split = role.split(separator: "/")
    guard split.count > 1, let firstRole = split.first?.trimmingCharacters(in: .whitespaces),
      let lastRole = split.last?.trimmingCharacters(in: .whitespaces)
    else { return role }
    var final = firstRole
    if let open = lastRole.lastIndex(of: "("), let close = lastRole.lastIndex(of: ")"), open < close {
      final.append(" \(lastRole[open...close])")
    }
    return final
  }
}

extension BaseItemPerson: Poster {

  typealias Environment = Empty

  var preferredPosterDisplayType: PosterDisplayType { .portrait }

  var subtitle: String? { displayRole }

  var systemImage: String { AppSymbol.person }

  var posterLabel: some View {
    VStack(alignment: .leading, spacing: 2) {
      Text(displayTitle)
        .font(.footnote)
        .lineLimit(1)
      Text(displayRole ?? .space)
        .font(.caption)
        .fontWeight(.medium)
        .foregroundStyle(.secondary)
        .lineLimit(1)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  func imageSources(for displayType: PosterDisplayType, environment: Empty) -> [ImageSource] {
    imageURL.map { [ImageSource(url: $0)] } ?? []
  }
}

// MARK: - 章节

/// 与 Jellyfin `ChapterInfo` 同名的章节适配。
nonisolated struct ChapterInfo: Hashable {
  let name: String?
  let startSeconds: Duration?
  let imageURL: URL?
  let discChapterID: Int?
  let isGenerated: Bool

  init(_ chapter: ServerChapter) {
    name = chapter.name
    startSeconds = chapter.navigationStart
    imageURL = chapter.imageURL
    discChapterID = chapter.discChapterID
    isGenerated = chapter.isGenerated
  }

  /// 各段已按起点排序，保留原文件的章节编号和截图。
  static func fullInfo(
    _ chapters: [ServerChapter], placeholderSymbol: String, partNumber: Int?,
    currentFileID: String, segment: PlaybackTimeline.Segment?
  ) -> [ChapterInfo.FullInfo] {
    let suffix = partNumber.map { " · \(TranslationHelper.currentLanguage == .en ? "Part" : L10n.part) \($0)" }
    return chapters.map {
      ChapterInfo.FullInfo(
        chapterInfo: ChapterInfo($0), imageSource: $0.imageURL.map { ImageSource(url: $0) },
        systemImage: placeholderSymbol, currentFileID: currentFileID, segment: segment, titleSuffix: suffix)
    }
  }
}

/// 播放界面当前的章节（见 `MediaSession.chapters`）。
enum PlaybackChapterList {
  /// 服务器没有章节，播放器还在读文件：「章节」照样显示，先转圈，让用户知道会有章节可跳。
  case loading
  /// 空表示不显示「章节」。
  case chapters([ChapterInfo.FullInfo])

  var loaded: [ChapterInfo.FullInfo] {
    if case .chapters(let chapters) = self { return chapters }
    return []
  }

  var isLoading: Bool {
    if case .loading = self { return true }
    return false
  }

  var isShown: Bool { isLoading || !loaded.isEmpty }
}

// MARK: - 片源与流

nonisolated enum MediaStreamType {
  case video, audio, subtitle, other
}

/// 与 Jellyfin `MediaStream` 同名的轨道适配。`index` 是播放器的轨道编号（文件里的流序号，播放器用它切换）；
/// 只放菜单要用的字段，码率、声道等参数见 `PlaybackMediaInfo`。
nonisolated struct MediaStream: Hashable {
  var index: Int?
  var type: MediaStreamType = .other
  var displayTitle: String?
  var codec: String?
}

/// 对应 Jellyfin `MediaSourceInfo` 的片源适配（工程里已有同名的 MoviePilot 类型，改名为 `PlaybackMediaSourceInfo`）。
nonisolated struct PlaybackMediaSourceInfo: Identifiable, Hashable {
  var id: String?
  var name: String?
  var container: String?
  var fileSize: Int64?
  /// 短版本（多半是花絮）标在名字后面的片长，见 `MediaSession.versions(of:)`。
  var lengthNote: String?

  /// 记录片源 ID、版本名、容器和文件大小。
  init(source: ServerMediaSource) {
    id = source.id
    name = source.name
    container = source.container
    fileSize = source.fileSize
  }

  var displayTitle: String {
    let parts = [trimmedNonEmpty([name]), lengthNote].compactMap { $0 }
    return parts.isEmpty ? .emptyDash : parts.joined(separator: " · ")
  }
}

// MARK: - 队列条目与播放意图

/// 与 Swiftfin `ItemEntry` 同名：队列里的一项。
nonisolated struct ItemEntry: Identifiable, Hashable {

  struct ID: Hashable, Sendable {
    let itemID: String
    let occurrence: String?
  }

  let id: ID
  let snapshot: BaseItemDto

  init(item: BaseItemDto, occurrence: String? = nil) {
    id = ID(itemID: item.id ?? "", occurrence: occurrence)
    snapshot = item
  }

  var itemID: String { id.itemID }

  static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
  func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

extension ItemEntry: Poster {

  typealias Environment = Empty

  var displayTitle: String { snapshot.displayTitle }
  var systemImage: String { snapshot.systemImage }
  var subtitle: String? { snapshot.subtitle }
  var preferredPosterDisplayType: PosterDisplayType { snapshot.preferredPosterDisplayType }

  func posterAccessibility(configuration: PosterConfiguration) -> PosterAccessibility {
    snapshot.posterAccessibility(configuration: configuration)
  }

  func imageSources(for displayType: PosterDisplayType, environment: Empty) -> [ImageSource] {
    snapshot.imageSources(for: displayType, environment: environment)
  }

  var posterLabel: some View { snapshot.posterLabel }
}

/// 与 Swiftfin `MediaPlaybackConfiguration` 同名的播放配置（只含界面用到的字段）。
struct MediaPlaybackConfiguration: Equatable {
  var startSeconds: Duration?
  private(set) var mediaSourceID: String?

  mutating func selectMediaSource(id: String?) {
    mediaSourceID = id
  }
}

/// 与 Swiftfin `PlaybackIntent` 同名：要播放的条目及配置。
struct PlaybackIntent {
  let entry: ItemEntry
  var queue: (any MediaPlayerQueue)?
  var configuration: MediaPlaybackConfiguration

  var item: BaseItemDto { entry.snapshot }

  init(item: BaseItemDto, configuration: MediaPlaybackConfiguration = .init(), queue: (any MediaPlayerQueue)? = nil) {
    entry = ItemEntry(item: item)
    self.queue = queue
    self.configuration = configuration
  }
}

// MARK: - 用户会话

nonisolated enum UserSessionError: Error {
  case missingCurrentSession
}

/// 一个方向上的相邻集。
enum AdjacentEpisode {
  /// `skippedMissing`：中间跳过了还不在服务器上的集，播完时要重新确认。
  case episode(BaseItemDto, skippedMissing: Bool)
  /// 不能接着播的原因：在别的服务器上、无法确认、还不在媒体服务器上。
  case unavailable(String)
  /// 这一方向没有集了。
  case none
}

/// 与 Swiftfin `UserSession` 同名：当前播放会话的服务器连接与队列数据。
/// 上一集、下一集和同季列表按 MoviePilot 集列表走，只在当前服务器上找（见 `EpisodeNavigator`）。
@MainActor
@Observable
final class UserSession {
  nonisolated deinit {}

  nonisolated private static let queueSeasonPrefix = "moviepilot-season-"

  /// 队列面板按季取集用的季标识。
  nonisolated static func queueSeasonID(_ season: Int) -> String { "\(queueSeasonPrefix)\(season)" }

  nonisolated private static func season(fromQueueSeasonID id: String) -> Int? {
    guard id.hasPrefix(queueSeasonPrefix) else { return nil }
    return Int(id.dropFirst(queueSeasonPrefix.count))
  }

  /// 播放界面持有会话，这里不延长它的生命周期。
  @ObservationIgnored private weak var session: PlaybackSession?

  init(session: PlaybackSession?) {
    self.session = session
  }

  /// 同一季里能在当前服务器上播的集（队列面板）。
  func seasonEpisodes(seriesID: String, seasonID: String) async throws -> [BaseItemDto] {
    if let session, let entry = session.playback.libraryEpisode,
      let current = entry.directory.row(containing: entry.id) {
      let dto = BaseItemDto.playback(session.playback)
      guard dto.seriesID == seriesID, dto.seasonID == seasonID else { return [] }
      return entry.directory.rows.compactMap { row in
        guard row.season == current.season, row.item.hasFile else { return nil }
        let item = row.id == current.id ? entry.file ?? row.item : row.item
        return .library(item, in: entry.directory)
      }
    }
    guard let session, let queue = session.episodeQueue, let context = session.episode?.context,
      let season = Self.season(fromQueueSeasonID: seasonID)
    else { return [] }
    return try await session.scope.withAPI { api in
      try await queue.playableEpisodes(inSeason: season, from: session.playback).map {
        let episode = $0.queued(in: context)
        return BaseItemDto.playback($0.item, episode: episode, api: api)
      }
    }
  }

  /// 正在播的 `itemID` 在 `direction` 方向的相邻集。会话已换成别的条目时返回 `.none`，由调用方按新条目重新取。
  /// `refresh` 时重新读服务器和集列表（播完一集要接着播时），播放期间刚入库的集也能找到。
  func adjacentEpisode(
    _ direction: EpisodeNavigator.Direction, itemID: String, refresh: Bool = false
  ) async throws -> AdjacentEpisode {
    guard let session, session.playback.queueItemID == itemID, let queue = session.episodeQueue else { return .none }
    if let entry = session.playback.libraryEpisode {
      let directory = refresh ? try await queue.queueDirectory(entry.series, refresh: true) : entry.directory
      guard !Task.isCancelled, let current = session.playback.libraryEpisode, current.continuesSelection(entry)
      else { return .none }
      if refresh {
        var playing = session.item
        if let listed = current.file { playing.keepEpisodeIdentity(from: listed) }
        let updated = LibraryQueuedEpisode(directory: directory, id: itemID)
        guard updated.matchesPlaying(playing, on: session.connection) else {
          return .unavailable("当前分集已变化，请重新选择")
        }
      }
      guard let next = try directory.neighbor(direction, of: itemID) else { return .none }
      return .episode(.library(next.item, in: directory), skippedMissing: next.recheck)
    }
    guard let context = session.episode?.context else { return .none }
    switch try await queue.adjacentEpisode(direction, from: session.playback, refresh: refresh) {
    case .play(let entry, let skippedMissing):
      return try await session.scope.withAPI { api in
        let episode = entry.queued(in: context)
        return .episode(BaseItemDto.playback(entry.item, episode: episode, api: api), skippedMissing: skippedMissing)
      }
    case .stop(let reason):
      return .unavailable(reason)
    case .missing:
      return direction == .next ? .unavailable(EpisodeNavigator.nextMissingMessage) : .none
    case .end:
      return .none
    }
  }
}

/// 与 Swiftfin 的 `JellyfinClient` 同名：拖动预览图用到的图集地址，由当前服务器的连接提供。
struct JellyfinClient {
  let connection: any MediaServerConnection

  func trickplayTileURL(itemID: String, width: Int, index: Int, mediaSourceID: String) -> URL? {
    connection.trickplayTileURL(itemID: itemID, width: width, index: index, mediaSourceID: mediaSourceID)
  }
}
