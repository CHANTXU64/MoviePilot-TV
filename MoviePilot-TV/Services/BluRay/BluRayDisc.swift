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

/// 探测和播放必须使用同一份目录及字节快照。标题号只在这一次扫描内有意义。
nonisolated final class BluRayDisc: Sendable, Equatable {
  private let snapshot: DiscSnapshot
  private let target: VerifiedPlaybackTarget
  @MainActor func beginPlayback() { target.beginPlayback() }
  let titles: [TitleInfo]
  let main: TitleInfo
  let independent: Bool
  let timeline: String
  private let discID: String
  private let episodeRange: DiscEpisodeRange?

  func program(for version: PlaybackVersion) -> DiscEpisodeProgram? {
    guard let episodeRange, episodeRange.numbers.count > 1 else { return nil }
    return DiscEpisodeProgram(itemID: version.item.id, sourceID: version.uniqueSourceID, discID: discID, range: episodeRange)
  }
  let edition: DiscEdition
  let recheck: @MainActor @Sendable () async throws -> Void

  static func == (lhs: BluRayDisc, rhs: BluRayDisc) -> Bool { lhs === rhs }

  func makeReader() -> MoviePilotDiscDirectoryReader { MoviePilotDiscDirectoryReader(snapshot) }
  var durationSeconds: Double { main.durationSeconds }
  var revoked: Bool { !snapshot.lifetime.valid }
  func closeReaders() { snapshot.lifetime.closeReaders() }
  func revoke() { snapshot.lifetime.revoke() }
  deinit { revoke() }

  private init(snapshot: DiscSnapshot, titles: [TitleInfo], main: TitleInfo, fingerprint: Data,
    episodeRange: DiscEpisodeRange?, independent: Bool, target: VerifiedPlaybackTarget,
    recheck: @escaping @MainActor @Sendable () async throws -> Void) {
    self.snapshot = snapshot
    self.target = target
    self.titles = titles
    self.main = main
    let root = snapshot.files.values.first.flatMap { DiscPath.root($0.file.path, directory: false) }
    self.episodeRange = episodeRange
    discID = DiscMemory.digest([root?.value ?? "", fingerprint.base64EncodedString()]).base64EncodedString()
    edition = DiscEdition(root?.editionLabel)
    timeline = DiscMemory.digest([root?.value ?? "", fingerprint.base64EncodedString(),
      main.playlist ?? ""]).base64EncodedString()
    self.independent = independent
    self.recheck = recheck
  }

  @concurrent static func prepare(_ snapshot: DiscSnapshot, independent: Bool, target: VerifiedPlaybackTarget,
    selector: DiscEpisodeSelector? = nil, recheck: @escaping @MainActor @Sendable () async throws -> Void) async throws -> BluRayDisc {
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
      let main: TitleInfo
      var episodeRange: DiscEpisodeRange?
      if let selector {
        if let title = selector.automatic(probe.discTitles, complete: probe.discPlaylistInventory?.isComplete == true) {
          main = title
          episodeRange = selector.range
        } else {
          main = try await selector.choose(probe.discTitles, target: target)
        }
      } else {
        guard let id = probe.selectedDiscTitleID, let title = probe.discTitles.first(where: { $0.id == id }),
          title.durationSeconds.isFinite, title.durationSeconds > 0 else { throw DiscError.invalidTitle }
        main = title
      }
      try Task.checkCancellation()
      try await snapshot.prepareTitle(main)
      return BluRayDisc(snapshot: snapshot, titles: probe.discTitles, main: main,
        fingerprint: await DiscMemory.fingerprint(snapshot), episodeRange: episodeRange, independent: independent,
        target: target, recheck: recheck)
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
