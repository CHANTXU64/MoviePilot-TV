import AetherEngine
import Foundation

extension DiscError {
  nonisolated static func probeFailure(_ error: Error, fallback: DiscError) -> DiscError {
    guard let probe = error as? ProbeError else { return fallback }
    switch probe {
    case .inputLimit, .packetLimit, .packetSizeLimit: return .probeLimit
    case .timedOut: return .probeTimeout
    case .sourceBusy: return .interrupted
    default: return fallback
    }
  }
}

extension DiscSnapshot {
  nonisolated fileprivate var discRoot: DiscPath? {
    files.values.first.flatMap { DiscPath.root($0.file.path, directory: false) }
  }

  nonisolated func timeline(fingerprint: Data, playlist: String?) -> String {
    DiscMemory.digest([discRoot?.value ?? "", fingerprint.base64EncodedString(), playlist ?? ""]).base64EncodedString()
  }

  nonisolated func resumedTitle(_ selection: DiscHomeBookmark.Selection, in titles: [TitleInfo],
    fingerprint: Data) throws -> TitleInfo {
    let matches = titles.filter { $0.playlist == selection.playlist }
    guard matches.count == 1, let title = matches.first, title.durationSeconds.isFinite, title.durationSeconds > 0,
      timeline(fingerprint: fingerprint, playlist: title.playlist) == selection.timeline else { throw DiscError.changed }
    return title
  }
}

/// 探测和播放必须使用同一份目录及字节快照。标题号只在这一次扫描内有意义。
nonisolated final class BluRayDisc: Sendable, Equatable {
  private let snapshot: DiscSnapshot
  private let access: DiscAccess
  @MainActor func beginPlayback() { access.target.beginPlayback() }
  @MainActor private(set) var selectionNotice: String?

  @MainActor func selectionNotSaved() {
    selectionNotice = "没能记住这次的选择，下次播放要重新选"
    Logger.warning("[Playback] 未能保存蓝光选择")
  }
  #if TESTING
    var accessForTesting: DiscAccess { access }
  #endif
  let titles: [TitleInfo]
  let main: TitleInfo
  let independent: Bool
  let timeline: String
  let discID: String
  let episodeRange: DiscEpisodeRange?

  func program(for version: PlaybackVersion) -> DiscEpisodeProgram? {
    guard let episodeRange, episodeRange.numbers.count > 1 else { return nil }
    return DiscEpisodeProgram(itemID: version.item.id, sourceID: version.uniqueSourceID, discID: discID, range: episodeRange)
  }
  let edition: DiscEdition
  let recheck: @MainActor @Sendable () async throws -> Void

  static func == (lhs: BluRayDisc, rhs: BluRayDisc) -> Bool { lhs === rhs }

  func makeReader() -> MoviePilotDiscDirectoryReader { MoviePilotDiscDirectoryReader(snapshot) }
  @MainActor var selectedMovie: (DiscWork, DiscInventory.Entry)? {
    guard access.target.item.kind == .movie, let inventory = access.target.inventory, let root = snapshot.discRoot,
      let entry = inventory.entries.first(where: { $0.root == root }) else { return nil }
    return (inventory.work, entry)
  }
  var durationSeconds: Double { main.durationSeconds }
  var revoked: Bool { !snapshot.lifetime.valid }
  var canReturn: Bool { snapshot.lifetime.canReturn }
  func closeReaders() { snapshot.lifetime.closeReaders() }
  func revoke() { snapshot.lifetime.revoke() }
  deinit { revoke() }

  private init(snapshot: DiscSnapshot, titles: [TitleInfo], main: TitleInfo, fingerprint: Data,
    episodeRange: DiscEpisodeRange?, independent: Bool, access: DiscAccess,
    recheck: @escaping @MainActor @Sendable () async throws -> Void) {
    self.snapshot = snapshot
    self.access = access
    self.titles = titles
    self.main = main
    let root = snapshot.discRoot
    self.episodeRange = episodeRange
    discID = DiscMemory.digest([root?.value ?? "", fingerprint.base64EncodedString()]).base64EncodedString()
    edition = DiscEdition(root?.editionLabel)
    timeline = snapshot.timeline(fingerprint: fingerprint, playlist: main.playlist)
    self.independent = independent
    self.recheck = recheck
  }

  @concurrent static func prepare(_ snapshot: DiscSnapshot, independent: Bool, access: DiscAccess,
    selector: DiscEpisodeSelector? = nil, resume: DiscHomeBookmark.Selection? = nil,
    recheck: @escaping @MainActor @Sendable () async throws -> Void) async throws -> BluRayDisc {
    let cancellation = ProbeCancellation()
    let reader = MoviePilotDiscDirectoryReader(snapshot)
    return try await withTaskCancellationHandler {
      defer { reader.close() }
      try Task.checkCancellation()
      let probe: SourceProbe
      do {
        probe = try AetherEngine.probe(source: .custom(reader),
          limits: ProbeLimits(maxInputBytes: 64 * 1024 * 1024, timeBudget: 35), cancellation: cancellation)
      } catch {
        try Task.checkCancellation()
        throw reader.failure.error ?? DiscError.probeFailure(error, fallback: .invalidTitle)
      }
      try Task.checkCancellation()
      guard snapshot.lifetime.valid else { throw DiscError.scope }
      if let failure = reader.failure.error { throw failure }
      let fingerprint = await DiscMemory.fingerprint(snapshot)
      try Task.checkCancellation()
      let main: TitleInfo
      var episodeRange: DiscEpisodeRange?
      var choice: DiscEpisodeSelector.Choice?
      let complete = !snapshot.incompletePlaylists && probe.discPlaylistInventory?.isComplete == true
      let automatic = selector?.automatic(probe.discTitles, complete: complete)
      // 关联电影的目录可以换盘。先用旧播放列表名比较指纹，避免把标题缺失或重名当成换盘。
      let replacement: DiscHomeBookmark.Selection?
      if let resume, selector == nil, complete,
        snapshot.timeline(fingerprint: fingerprint, playlist: resume.playlist) != resume.timeline,
        await access.target.inventory?.resume == resume {
        replacement = resume
      } else { replacement = nil }
      if let resume, replacement == nil {
        main = try snapshot.resumedTitle(resume, in: probe.discTitles, fingerprint: fingerprint)
        if automatic?.id == main.id { episodeRange = selector?.queueRange }
      } else if snapshot.incompletePlaylists {
        guard selector?.fromQueue != true else { throw DiscError.interrupted }
        let titles = probe.discTitles.filter { $0.durationSeconds.isFinite && $0.durationSeconds > 0 && $0.playlist != nil }
        let selected = try await DiscEpisodeSelector.prompt(selector?.ranked(titles) ?? titles, for: selector?.displayNumber ?? selector?.number,
          closest: selector?.closest(in: titles), access: access, incomplete: true)
        main = selected.title
      } else if let selector {
        let selected = try await selector.choose(probe.discTitles, access: access, fingerprint: fingerprint,
          root: snapshot.discRoot, automatic: automatic)
        choice = selected
        main = selected.title
        if automatic?.id == main.id { episodeRange = selector.queueRange }
      } else {
        guard let id = probe.selectedDiscTitleID, let title = probe.discTitles.first(where: { $0.id == id }),
          title.durationSeconds.isFinite, title.durationSeconds > 0 else { throw DiscError.invalidTitle }
        main = title
      }
      try Task.checkCancellation()
      try await snapshot.prepareTitle(main)
      try Task.checkCancellation()
      let disc = BluRayDisc(snapshot: snapshot, titles: probe.discTitles, main: main,
        fingerprint: fingerprint, episodeRange: episodeRange, independent: independent || snapshot.incompletePlaylists,
        access: access, recheck: recheck)
      if let replacement { try await access.confirmMovieReplacement(of: replacement, with: disc) }
      do { try await choice?.save(using: access) }
      catch DiscError.memory { await disc.selectionNotSaved() }
      return disc
    } onCancel: {
      cancellation.cancel()
      reader.close()
    }
  }

  func needsMeasurement(_ id: Int) throws -> Bool {
    guard let title = titles.first(where: { $0.id == id }) else { throw DiscError.invalidTitle }
    return try !snapshot.unresolved(title).isEmpty
  }

  func prepareTitle(_ id: Int) async throws {
    guard let title = titles.first(where: { $0.id == id }) else { throw DiscError.invalidTitle }
    try await snapshot.prepareTitle(title)
  }

  func title(id: Int?) throws -> TitleInfo {
    guard snapshot.lifetime.valid else { throw DiscError.scope }
    guard let title = titles.first(where: { $0.id == (id ?? main.id) }) else { throw DiscError.invalidTitle }
    try snapshot.validate(title)
    return title
  }

  func verify(_ actual: TitleInfo?, expected: TitleInfo) throws {
    guard snapshot.lifetime.valid else { throw DiscError.scope }
    guard let actual, expected.id == actual.id, expected.playlist == actual.playlist, actual.clips == expected.clips
    else { throw DiscError.changed }
    try snapshot.validate(actual)
  }
}
