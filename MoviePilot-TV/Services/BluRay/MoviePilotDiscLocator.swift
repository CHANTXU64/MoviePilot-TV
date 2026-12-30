import CryptoKit
import Foundation

/// 只有定位期的未命中允许回到选中版本的原播放通道。
struct DiscLookupMiss: Error {
  let reason: DiscError
  var confirmedAbsent = false

  static func classify(_ error: Error) throws -> Self {
    if error is CancellationError { throw CancellationError() }
    let failure = DiscError.sanitized(error)
    switch failure {
    case .http(403), .http(404), .mapping, .unavailable: return Self(reason: failure)
    default: throw failure
    }
  }
}

nonisolated struct DiscMemory: Codable, Equatable, Sendable {
  struct Key: Codable, Equatable, Sendable {
    let server, type, item, source: String
    let instance, owner: String?
  }
  let key: Key
  let ids: [String: String]
  let location: Data
  let fingerprint: Data
  var bookmark: Data?
  var originalMapping: Data?
  var nfo: DiscNFOAnchor?
  var historyTitle: String?

  private func context(profile: String, edition: String) -> Data {
    var fields = [profile, key.server, key.type, key.item, key.source, key.instance ?? "", key.owner ?? "",
      location.base64EncodedString(), fingerprint.base64EncodedString(), edition, originalMapping?.base64EncodedString() ?? "", nfo?.rawValue ?? ""]
    if let historyTitle { fields += ["historyTitle", historyTitle] }
    for id in ids.keys.sorted() { fields += [id, ids[id] ?? ""] }
    return Self.digest(fields)
  }

  mutating func seal(_ root: DiscPath, secret: Data, profile: String, edition: String, mapped: DiscPath? = nil) throws {
    originalMapping = mapped.map { Self.digest([$0.value]) }
    guard secret.count == 32, !profile.isEmpty, location == Self.digest([root.value]) else { throw DiscError.memory }
    bookmark = try AES.GCM.seal(Data(root.value.utf8), using: SymmetricKey(data: secret),
      authenticating: context(profile: profile, edition: edition)).combined
    guard bookmark != nil else { throw DiscError.memory }
  }

  func root(secret: Data, profile: String, edition: String, mapped: DiscPath?) -> DiscPath? {
    guard let bookmark, secret.count == 32, !profile.isEmpty, let box = try? AES.GCM.SealedBox(combined: bookmark),
      let bytes = try? AES.GCM.open(box, using: SymmetricKey(data: secret),
        authenticating: context(profile: profile, edition: edition)),
      let path = DiscPath(String(data: bytes, encoding: .utf8)), Self.digest([path.value]) == location,
      mapped.map({ Self.digest([$0.value]) }) == originalMapping else { return nil }
    return path
  }

  static func editionKey(for source: ServerMediaSource, additionalIDs: [String: String]) -> String {
    var fields = [source.discHint.rawName ?? source.name ?? "", source.itemID ?? "",
      source.container ?? "", source.fileSize.map(String.init) ?? "", source.discHint.path ?? ""]
    for key in additionalIDs.keys.sorted() { fields += [key, additionalIDs[key] ?? ""] }
    return digest(fields).base64EncodedString()
  }

  @MainActor static func bookmarkSecret(in account: AccountDataScope) throws -> Data {
    if let data = try account.readData(for: .bluRayBookmarkKey) {
      guard let existing = try? JSONDecoder().decode(Data.self, from: data), existing.count == 32 else { throw DiscError.memory }
      return existing
    }
    let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
    guard account.save(secret, for: .bluRayBookmarkKey) else { throw DiscError.memory }
    return secret
  }

  static func digest(_ fields: [String]) -> Data {
    var hash = SHA256()
    for field in fields {
      hash.update(data: Data("\(field.utf8.count):".utf8))
      hash.update(data: Data(field.utf8))
    }
    return Data(hash.finalize())
  }

  @concurrent static func fingerprint(_ snapshot: DiscSnapshot) async -> Data {
    var hash = SHA256()
    for key in snapshot.files.keys.sorted() {
      guard let entry = snapshot.files[key] else { continue }
      let file = entry.file
      hash.update(data: digest([key, file.fileid ?? "", String(file.size ?? 0),
        file.modify_time_ns ?? String(file.modify_time ?? 0), file.change_time_ns ?? ""]))
      if let bytes = entry.bytes { hash.update(data: bytes) }
    }
    return Data(hash.finalize())
  }
}

@MainActor
final class VerifiedPlaybackTarget {
  nonisolated deinit {}
  let scope: PlaybackScope
  private(set) var connection: any MediaServerConnection

  func beginPlayback() {
    if let emby = connection as? EmbyServerConnection { connection = emby.forPlayback() }
  }
  let version: PlaybackVersion
  let item: ServerMediaItem
  let ids: [String: String]
  let additionalIDs: [String: String]
  let explicit: Bool
  let offersOriginal: Bool
  let pickerHost: DiscPicker.Host
  let memoryKey: DiscMemory.Key?
  private(set) var movieRoots = Set<DiscPath>()
  private(set) var work: DiscWork?
  private(set) var episodeSelector: DiscEpisodeSelector?

  fileprivate static func local(work: DiscWork, episode: MoviePilotEpisode?, connection: DiscLibraryConnection,
    scope: PlaybackScope, additionalIDs: [String: String] = [:]) -> VerifiedPlaybackTarget {
    let item = work.item(for: episode)
    let target = VerifiedPlaybackTarget(scope: scope, connection: connection, version: PlaybackVersion(discOnly: item),
      item: item, ids: work.ids, additionalIDs: additionalIDs, explicit: false, pickerHost: .player, memoryKey: nil, offersOriginal: false)
    target.work = work
    return target
  }

  private init(scope: PlaybackScope, connection: any MediaServerConnection, version: PlaybackVersion,
    item: ServerMediaItem, ids: [String: String], additionalIDs: [String: String], explicit: Bool,
    pickerHost: DiscPicker.Host, memoryKey: DiscMemory.Key?, offersOriginal: Bool) {
    self.scope = scope
    self.connection = connection
    self.version = version
    self.item = item
    self.ids = ids
    self.additionalIDs = additionalIDs
    self.explicit = explicit
    self.offersOriginal = offersOriginal
    self.pickerHost = pickerHost
    self.memoryKey = memoryKey
  }

  var edition: DiscEdition {
    guard !version.sources.isEmpty else { return DiscEdition(nil) }
    return version.source.discEdition
  }

  private static func key(_ version: PlaybackVersion, on connection: any MediaServerConnection,
    scope: PlaybackScope) async -> DiscMemory.Key? {
    guard let source = version.uniqueSourceID, !version.isExtra,
      version.source.discHint.permitsFolder(container: version.source.container, remote: version.source.isRemote)
    else { return nil }
    let mp = connection as? MoviePilotServerConnection
    let type = mp?.client.server.type.lowercased() ?? "emby"
    // 只持久化具有媒体源原生编号的连接，Vyo 等可能按列表下标生成编号。
    guard ["emby", "jellyfin"].contains(type) else { return nil }
    var instance = connection.serverID.map { LibraryRecognitionHistory.digest([$0]) }
    var owner = [mp == nil ? "direct" : "mp", connection.reportingIdentity.userID]
    if let mp {
      let known = scope.cachedLibraryInstances(for: .init(name: mp.serverName, destination: mp.client.server.destination))
      guard known.count <= 1 else { return nil }
      instance = known.first
      if mp.client.requiresPersonalBinding {
        guard let status = await scope.personalBindingStatus(for: mp.client.server),
          status == .bound || status == .unbound, let binding = scope.latestBinding(for: connection.serverName),
          binding.isReadable else { return nil }
        owner += [status.rawValue, binding.remote_username ?? "", String(binding.updated_at ?? 0)]
      }
    }
    return .init(server: connection.serverName, type: type, item: version.item.id, source: source,
      instance: instance, owner: LibraryRecognitionHistory.digest(owner))
  }

  static func fresh(_ requested: ServerMediaItem, connection: any MediaServerConnection,
    automaticCopy: Bool = false) async throws -> ServerMediaItem {
    try connection.validateForReading()
    let item: ServerMediaItem?
    if let mp = connection as? MoviePilotServerConnection {
      // can_play 描述媒体服务器的单流能力。这里仍须由本人成功读取电影详情。
      item = try await mp.client.detail(requested.id, forceRefresh: true)?.item()
    } else {
      item = try await connection.item(id: requested.id, timeout: nil)
    }
    try connection.validateForReading()
    if item == nil, automaticCopy { throw PlaybackError.notFound }
    guard let item, item.id == requested.id, item.kind == .movie, requested.kind == .movie,
      !item.discMetadata.denied, let ids = item.discMetadata.identities(item.externalIDs),
      let expected = requested.discMetadata.identities(requested.externalIDs),
      expected.allSatisfy({ ids[$0.key] == $0.value }) else { throw DiscError.scope }
    return item
  }

  /// MP 的单集详情可能没有整剧编号，初次查找和选盘后都只从本人当前季列表补齐。
  static func freshEpisode(_ original: ServerMediaItem, connection: any MediaServerConnection) async throws -> ServerMediaItem {
    try connection.validateForReading()
    let current: ServerMediaItem?
    if let mp = connection as? MoviePilotServerConnection {
      guard let raw = try await mp.client.detail(original.id, forceRefresh: true)?.item() else { throw DiscError.changed }
      do { current = try await mp.client.verifiedDetail(raw, for: original, refreshing: true) }
      catch PlaybackError.notFound { throw DiscError.changed }
    } else {
      current = try await connection.item(id: original.id, timeout: nil)
    }
    try connection.validateForReading()
    guard let item = current, item.kind == .episode, item.id == original.id,
      item.seriesID == original.seriesID, item.seasonNumber == original.seasonNumber,
      item.episodeNumber == original.episodeNumber, item.episodeNumberEnd == original.episodeNumberEnd,
      item.path == original.path, !item.discMetadata.denied,
      original.externalIDs.allSatisfy({ item.externalIDs[$0.key] == $0.value }) else { throw DiscError.changed }
    return item
  }

  /// 按集入口已经核对过文件。这里重新核对本人可见的单集与整剧，代读只接受所选媒体源给出的精确目录。
  static func episodeDisc(_ version: PlaybackVersion, connection: any MediaServerConnection,
    scope: PlaybackScope, queued: QueuedEpisode?, host: DiscPicker.Host, fromQueue: Bool) async throws -> BluRayDisc? {
    let original = version.item
    guard original.kind == .episode, !version.isExtra, version.source.isBluRayFolder,
      queued?.isManualOnly != true, let owner = scope.apiService, owner.canOfferDiscSearch,
      let number = queued?.episode.episodeNumber ?? original.episodeNumber, number > 0,
      let season = queued?.episode.seasonNumber ?? original.seasonNumber else { return nil }
    try connection.validateForReading()
    let item = try await freshEpisode(original, connection: connection)
    try scope.check()
    let series = await PlaybackMetadataLookup.seriesItem(for: item, on: connection, scope: scope)
    try scope.check()
    let ids = series?.externalIDs ?? [:]
    let verifiedCopy = series.flatMap { queued?.context.verifiesCopy($0) }
    guard verifiedCopy != false else { throw DiscError.changed }
    let work = series.flatMap { DiscWork(series: $0, season: item.seasonNumber ?? season, group: queued?.context.episodeGroup) }
    // 只有已核实的同剧副本才能用详情页编号排除错盘。补充编号不参与认领原盘或授权代读。
    let expected = verifiedCopy == true ? queued?.context.expected : nil
    let additional = expected?.externalIDs.filter { work?.ids[$0.key] == nil } ?? [:]
    let target = Self(scope: scope, connection: connection, version: version, item: item, ids: ids,
      additionalIDs: additional, explicit: false, pickerHost: host, memoryKey: nil, offersOriginal: true)
    try await target.verifySelection(on: item)
    target.work = work
    let path = DiscPath.root(version.source.discHint.path, directory: true)
    let range = DiscEpisodeRange.forSource(item, name: version.source.name, path: path, season: season,
      grouped: queued?.context.episodeGroup != nil)
    if let range, !range.numbers.contains(number) { return nil }
    target.episodeSelector = DiscEpisodeSelector(number: number, range: range,
      runtime: queued?.episode.runtimeMinutes.map { Double($0) * 60 }, fromQueue: fromQueue)
    if owner.canReadLocalDisc {
      if let path {
        let access = DiscAccess(api: owner, owner: owner, target: target, proxy: nil, shared: [],
          settings: owner.verifiedDiscSettings, verify: {})
        let mapped = try access.settings.mapped(path, server: connection.serverName)
        let libraries = try await access.mountLibraries()
        let pinned = access.settings.hasMapping(for: path, server: connection.serverName)
        let paths = [mapped] + (pinned ? [path] : []) + path.remapped(under: libraries).filter { $0 != mapped }
        var valid = [MoviePilotDiscDirectoryLoader]()
        for root in paths where root == mapped || target.work != nil {
          if let loader = try? await access.episodeLoader(at: root, target: target, in: libraries, selected: root == mapped) {
            valid.append(loader)
            if root == mapped { break }
          }
          try scope.check()
          try connection.validateForReading()
        }
        if !valid.isEmpty {
          if valid.count == 1, let loader = valid.first, !pinned || loader.root == mapped {
            return try await prepareEpisode(loader, target: target)
          }
          guard !fromQueue else { throw DiscError.changed }
          let selected = try await target.chooseRoot(valid.map(\.root), partial: false)
          return try await prepareEpisode(valid[selected], target: target)
        }
      }
      guard let series, let work = DiscWork(series: series, season: season, group: queued?.context.episodeGroup) else { return nil }
      let inventory = try await MoviePilotDiscLocator.inventory(work, scope: scope, search: false, additionalIDs: target.additionalIDs)
      let entries = inventory.entries.filter { entry in
        entry.verified && (entry.range?.numbers.contains(number) ?? false) &&
          !version.source.discEdition.conflicts(with: DiscEdition(entry.root.editionLabel))
      }
      guard !entries.isEmpty else { return nil }
      let match: DiscInventory.Entry
      if entries.count == 1, !inventory.partial, let first = entries.first,
        let range, first.range == range, version.source.discEdition.identifies(DiscEdition(first.root.editionLabel)) {
        match = first
      } else {
        guard !fromQueue else { return nil }
        match = entries[try await target.chooseRoot(entries.map(\.root), partial: inventory.partial)]
      }
      let access = DiscAccess(api: owner, owner: owner, target: target, proxy: nil, shared: [],
        settings: owner.verifiedDiscSettings, verify: {})
      target.work = work
      guard let loader = try await MoviePilotDiscDirectoryLoader.locate(match.root, access: access) else { return nil }
      target.episodeSelector = DiscEpisodeSelector(number: number, range: match.range, runtime: target.episodeSelector?.runtime, fromQueue: fromQueue)
      return try await prepareEpisode(loader, target: target)
    }
    guard path != nil, !ids.isEmpty, let proxy = owner.adminSessionProxy else { return nil }
    return try await proxy.prepareBluRayPlayback(for: target)
  }

  private func chooseRoot(_ paths: [DiscPath], partial: Bool) async throws -> Int {
    let options = paths.enumerated().map { index, root in
      let label = DiscEdition(root.editionLabel).displayLabel(for: root.editionLabel)
      return DiscPicker.Option(id: UUID(), label: "原盘 \(index + 1) · \(label)", canRemember: false)
    }
    let answer = try await scope.discPicker.choose(options, partial: partial, host: pickerHost, canUseOriginal: true)
    if answer.original { throw DiscLookupMiss(reason: .missing) }
    guard let index = options.firstIndex(where: { $0.id == answer.id }) else { throw CancellationError() }
    try await revalidate()
    return index
  }

  static func prepareEpisode(_ loader: MoviePilotDiscDirectoryLoader, target: VerifiedPlaybackTarget) async throws -> BluRayDisc {
    guard let selector = target.episodeSelector else { throw DiscError.invalidTitle }
    let snapshot = try await loader.load()
    return try await BluRayDisc.prepare(snapshot, independent: true, target: target, selector: selector) {
      try await target.revalidate()
      let roots = try await loader.access.mountLibraries()
      guard let current = try await loader.access.episodeLoader(at: loader.root, target: target, in: roots),
        try await DiscMemory.fingerprint(current.load()) == DiscMemory.fingerprint(snapshot) else { throw DiscError.changed }
    }
  }

  static func resolve(_ version: PlaybackVersion, connection: any MediaServerConnection,
    scope: PlaybackScope, explicit: Bool, pickerHost: DiscPicker.Host, expected: LibraryItemExpectation?, offersOriginal: Bool = false) async throws -> BluRayDisc? {
    guard version.item.kind == .movie, !version.isExtra, let owner = scope.apiService else { return nil }
    if !explicit, version.uniqueSourceID == nil, version.sources.count != 1 { return nil }
    if !explicit && !version.source.isBluRayFolder {
      guard let id = version.uniqueSourceID,
        owner.accountData.decoded([DiscMemory].self, for: .bluRayMemory)?.contains(where: {
          $0.key.server == connection.serverName && $0.key.item == version.item.id && $0.key.source == id
        }) == true else { return nil }
    }
    let key = owner.discAccount != nil ? await key(version, on: connection, scope: scope) : nil
    if !explicit && !version.source.isBluRayFolder {
      guard let key, owner.accountData.decoded([DiscMemory].self, for: .bluRayMemory)?.contains(where: {
        $0.key == key
      }) == true else { return nil }
    }
    if key == nil { await DiscWatchProgress.checkBinding(on: connection, scope: scope) }
    try scope.check()
    let item = try await fresh(version.item, connection: connection)
    try scope.check()
    guard let ids = item.discMetadata.identities(item.externalIDs),
      expected?.accepts(item, strict: false) != false else { throw DiscError.scope }
    // 只补媒体库没有返回的来源。代读、自动选盘和记忆资格仍只看本人查到的编号。
    let additional = expected?.externalIDs.filter { ids[$0.key] == nil } ?? [:]
    let target = Self(scope: scope, connection: connection, version: version, item: item,
      ids: ids, additionalIDs: additional, explicit: explicit, pickerHost: pickerHost, memoryKey: key, offersOriginal: offersOriginal)
    do {
      if explicit, version.sources.isEmpty, let emby = connection as? EmbyServerConnection {
        target.movieRoots = try await emby.movieDiscRoots(for: item)
        try scope.check()
        try connection.validateForReading()
      } else if owner.canOfferDiscSearch, !version.sources.isEmpty {
        try await target.verifySelection(on: item)
      }
      if owner.canReadLocalDisc {
        return try await MoviePilotDiscLocator.prepare(target, using: owner)
      }
      guard owner.canOfferDiscSearch, let proxy = owner.adminSessionProxy
      else { throw DiscLookupMiss(reason: .unavailable) }
      return try await proxy.prepareBluRayPlayback(for: target)
    } catch let miss as DiscLookupMiss {
      if offersOriginal { return nil }
      if explicit { throw miss.reason }
      if !version.source.isBluRayFolder { return nil }
      throw miss
    } catch is CancellationError { throw CancellationError() }
    catch let error as DiscError { throw error }
    catch let error as MediaServerError { throw error }
    catch { throw DiscError.sanitized(error) }
  }

  func revalidate(checkingMovieRoots: Bool = false) async throws {
    try scope.check()
    if work != nil, let local = connection as? DiscLibraryConnection {
      try local.validateForReading()
      return
    }
    if item.kind == .episode {
      try scope.check()
      try connection.validateForReading()
      let current = try await Self.freshEpisode(item, connection: connection)
      guard current.externalIDs == item.externalIDs else { throw DiscError.changed }
      if !ids.isEmpty {
        guard let series = await PlaybackMetadataLookup.seriesItem(for: current, on: connection, scope: scope),
          series.externalIDs == ids,
          work == nil || series.discMetadata.identities(series.externalIDs) == work?.ids else { throw DiscError.changed }
      }
      try await verifySelection(on: current)
      return
    }
    let current = try await Self.fresh(item, connection: connection)
    guard current.discMetadata.identities(current.externalIDs) == ids else { throw DiscError.changed }
    if explicit, version.sources.isEmpty, let emby = connection as? EmbyServerConnection {
      let roots = try await emby.movieDiscRoots(for: current)
      try scope.check()
      try connection.validateForReading()
      if checkingMovieRoots, roots != movieRoots { throw DiscError.changed }
    }
    if !version.sources.isEmpty { try await verifySelection(on: current) }
  }

  private func verifySelection(on current: ServerMediaItem) async throws {
    let list = try await connection.playbackVersions(for: current, isPlayback: false)
    let selected: Int?
    if let id = version.uniqueSourceID { selected = PlaybackVersionPolicy.UniqueIDs(list.sources)[id] }
    else { selected = list.sources.count == 1 && list.sources[0].id == version.source.id ? 0 : nil }
    guard current.hasMultipleParts == version.item.hasMultipleParts, list.sources.count == version.sources.count,
      PlaybackVersion.separateDisc(item: current, sources: list.sources) == version.isSeparateDisc,
      let index = selected,
      list.sources[index].runtimeSeconds == version.source.runtimeSeconds,
      list.sources[index].discHint == version.source.discHint, list.sources[index].container == version.source.container,
      list.sources[index].isRemote == version.source.isRemote, list.sources[index].itemID == version.source.itemID,
      list.sources[index].fileSize == version.source.fileSize else { throw DiscError.changed }
    try scope.check()
  }
}

extension DiscError {
  nonisolated static func sanitized(_ error: Error) -> Self {
    switch error {
    case let reason as DiscError: reason
    case APIError.httpStatus(let code, _, _), APIError.confirmedForbidden(let code, _),
      APIError.authenticationChallenge(let code, _): .http(code)
    case APIError.unauthorized, APIError.credentialsRejected: .http(401)
    default: .interrupted
    }
  }
}

@MainActor
struct MoviePilotDiscLocator {
  private struct Candidate {
    let id = UUID()
    let loader: MoviePilotDiscDirectoryLoader
    let edition: DiscEdition
    let exact: Bool
    var remapped = false
    var suggested = false
    var remembered = false
    var nfo: DiscNFOAnchor?
    var historyTitle: String?
    var location: Data { DiscMemory.digest([loader.root.value]) }
    var origin: String {
      if remembered { return "已记忆的位置" }
      if nfo == .history { return "整理记录" }
      if nfo == .named { return "目录同名" }
      if nfo == .tagged { return "目录编号" }
      if nfo == .entered { return suggested ? "目录同名" : "手动核实" }
      if nfo == .mount || nfo == .identifiedMount { return "自动匹配" }
      if nfo != nil { return "NFO" }
      if remapped { return "自动匹配" }
      return exact ? "当前版本" : "整理记录"
    }
  }

  /// 仅在枚举尚未选中的目录时隔离单个候选失败。已选盘、会话和授权的错误仍须上抛。
  private struct Discovery {
    var partial = false
    var denied = false

    mutating func skip(_ error: Error) throws {
      try Task.checkCancellation()
      switch DiscError.sanitized(error) {
      case .http(403): denied = true
      case .http(404), .malformed: break
      default: throw error
      }
      partial = true
    }
  }

  private let target: VerifiedPlaybackTarget
  private let access: DiscAccess
  private let owner: APIService
  private let history: APIService?
  private let readerData: AccountDataScope
  private let bookmarkScope: String?
  private let delegated: Bool

  static func prepare(_ target: VerifiedPlaybackTarget, using api: APIService, proxy: AdminSessionProxy? = nil,
    verify: @escaping @MainActor () throws -> Void = {}) async throws -> BluRayDisc {
    guard let owner = target.scope.apiService else { throw CancellationError() }
    let delegated = proxy != nil
    let settings = api.canRequestSuperUserEndpoints ? api.verifiedDiscSettings : DiscSettings()
    var shared = Set<DiscPath>()
    var libraries = Set<DiscPath>()
    if delegated {
      guard api.canRequestSuperUserEndpoints, !target.ids.isEmpty, !target.edition.conflict,
        api.baseURL == owner.baseURL else { throw DiscLookupMiss(reason: .unavailable) }
      let trusted = Set(settings.trustedRoots.compactMap(DiscPath.init))
      let current: [DiscLibrary]
      do { current = try await api.discLibraries() }
      catch { throw try DiscLookupMiss.classify(error) }
      try target.scope.check()
      try verify()
      let configured = Set(current.compactMap(\.root))
      shared = trusted.intersection(configured)
      libraries = settings.trustedRoots.isEmpty ? configured : shared
      guard !libraries.isEmpty else { throw DiscLookupMiss(reason: .unavailable) }
    }
    let access = DiscAccess(api: api, owner: owner, target: target, proxy: proxy,
      shared: shared, libraries: libraries, settings: settings, verify: verify)
    if target.item.kind == .episode {
      guard delegated, let path = DiscPath.root(target.version.source.discHint.path, directory: true),
        target.version.source.isBluRayFolder, target.episodeSelector != nil else { throw DiscError.unavailable }
      let root = try settings.mapped(path, server: target.connection.serverName)
      guard let loader = try await access.episodeLoader(at: root, target: target, in: libraries) else { throw DiscError.missing }
      return try await VerifiedPlaybackTarget.prepareEpisode(loader, target: target)
    }
    let history = owner.accessPolicy.canViewHistory ? owner : (delegated && api.accessPolicy.canViewHistory ? api : nil)
    let identity = owner.discAccount.flatMap { member in
      api.discAccount.map { reader in LibraryRecognitionHistory.digest([member, reader]) }
    }
    let locator = Self(target: target, access: access, owner: owner, history: history,
      readerData: api.accountData, bookmarkScope: identity, delegated: delegated)
    return try await locator.prepare()
  }

  /// 只有用户发起的查找才允许在具体目标之外枚举媒体库。
  static func inventory(_ work: DiscWork, scope: PlaybackScope, search: Bool = true,
    additionalIDs: [String: String] = [:]) async throws -> DiscInventory {
    guard let api = scope.apiService, api.canReadLocalDisc else { throw DiscError.unavailable }
    let connection = try DiscLibraryConnection(scope: scope)
    let target = VerifiedPlaybackTarget.local(work: work, episode: nil, connection: connection, scope: scope,
      additionalIDs: additionalIDs)
    let access = DiscAccess(api: api, owner: api, target: target, proxy: nil, shared: [],
      settings: api.verifiedDiscSettings, verify: {})
    let libraries = try await access.nfoLibraries()
    guard !libraries.isEmpty else { throw DiscError.missing }
    var history = [DiscInventory.Entry]()
    var historyIncomplete = false
    if api.accessPolicy.canViewHistory {
      do {
        let records = try await records(for: work, scope: scope, api: api, refresh: search)
        historyIncomplete = records.partial
        history = records.rows.compactMap { row in
          guard let root = row.root, row.matches(ids: work.ids, title: work.titles.first,
            year: work.year, allowTitle: true, additionalIDs: target.additionalIDs, mediaType: work.type),
            libraries.contains(where: { root.inside($0) }) else { return nil }
          guard let record = DiscSearchStore.Record(row), record.season == work.season, record.group == work.group else { return nil }
          let range = record.range
          return .init(root: root, range: range, verified: !work.ids.isEmpty)
        }
      } catch {
        try scope.check()
        try connection.validateForReading()
        if error is CancellationError { throw error }
        historyIncomplete = true
      }
    }
    let result = try await access.nfoFinder(for: target).inventory(work: work, libraries: libraries,
      history: history, hints: scope.libraryHints(for: work), search: search)
    try connection.validateForReading()
    return DiscInventory(work: work, entries: result.entries, partial: result.partial || historyIncomplete)
  }

  private static func records(for work: DiscWork, scope: PlaybackScope, api: APIService,
    refresh: Bool) async throws -> (rows: [DiscHistory], partial: Bool) {
    try await scope.discRecords.value(for: work.historyKey, forceRefresh: refresh, validate: { try scope.check() }) {
      var records = [DiscHistory]()
      var terms = (work.titles.map { $0 + "*" } + work.titles).map { ($0, 1) }
      let budget = TransferRecordQuery.Budget(10)
      var ids = Set<Int>()
      var partial = false
      while !terms.isEmpty, await budget.take() {
        let (name, page) = terms.removeFirst()
        try scope.check()
        let batch = try await api.transferHistoryPage(DiscHistory.Page.self, page: page, count: 100, title: name, status: true)
        for row in batch.list where row.root != nil {
          if let id = row.id, !ids.insert(id).inserted { continue }
          records.append(row)
        }
        if batch.list.count == 100, batch.total.map({ page * 100 < $0 }) ?? true {
          terms.append((name, page + 1))
        } else if let total = batch.total, total != (page - 1) * 100 + batch.list.count {
          partial = true
        }
      }
      try scope.check()
      return (records, partial || !terms.isEmpty)
    }
  }

  static func open(_ inventory: DiscInventory, episode: QueuedEpisode?, connection: DiscLibraryConnection,
    scope: PlaybackScope, fromQueue: Bool) async throws -> BluRayDisc {
    let work = inventory.work
    try connection.validateForReading()
    guard let api = scope.apiService else { throw CancellationError() }
    if let episode {
      guard episode.context.expected.externalIDs == work.ids, episode.context.episodeGroup == work.group else { throw DiscError.changed }
    }
    let target = VerifiedPlaybackTarget.local(work: work, episode: episode?.episode, connection: connection, scope: scope)
    let access = DiscAccess(api: api, owner: api, target: target, proxy: nil, shared: [],
      settings: api.verifiedDiscSettings, verify: {})
    let options = inventory.candidates(for: episode?.episode)
    guard let first = options.first else { throw DiscError.missing }
    let chosen: DiscInventory.Entry
    let saved = fromQueue || inventory.resume != nil ? nil
      : scope.discSearch.preferred(in: inventory, episode: episode?.episode, api: api)
    var picked = false
    if let saved {
      chosen = saved.entry
    } else if options.count == 1, first.verified || inventory.singleCandidate, !inventory.partial {
      chosen = first
    } else {
      guard !fromQueue else { throw DiscError.changed }
      let choices = options.enumerated().map { index, entry in
        let label = DiscEdition(entry.root.editionLabel).displayLabel(for: entry.root.editionLabel)
        let range = entry.range.map { " · 第 " + $0.numbers.map(String.init).joined(separator: "、") + " 集" } ?? ""
        return DiscPicker.Option(id: UUID(), label: "原盘 \(index + 1) · \(label)\(range)", canRemember: false)
      }
      let decision = try await scope.discPicker.choose(choices, partial: inventory.partial, host: .player)
      guard let index = choices.firstIndex(where: { $0.id == decision.id }) else { throw CancellationError() }
      chosen = options[index]
      picked = true
    }
    func reload() async throws -> DiscSnapshot {
      try connection.validateForReading()
      let roots = Set(try await access.nfoLibraries())
      guard roots.contains(where: { chosen.root.inside($0) }) else { throw DiscError.changed }
      if episode != nil {
        guard let loader = try await access.episodeLoader(at: chosen.root, target: target, in: roots)
        else { throw DiscError.changed }
        return try await loader.load()
      }
      guard let loader = try await MoviePilotDiscDirectoryLoader.locate(chosen.root, access: access),
        try await access.inspectMount(chosen.root, target: target, libraries: roots, loaded: loader) != .rejected
      else { throw DiscError.changed }
      return try await loader.load()
    }
    let snapshot = try await reload()
    let selector = episode?.episode.episodeNumber.map { number in
      DiscEpisodeSelector(number: number, range: chosen.range, runtime: episode?.episode.runtimeMinutes.map { Double($0) * 60 }, fromQueue: fromQueue)
    }
    let disc = try await BluRayDisc.prepare(snapshot, independent: true, target: target, selector: selector,
      resume: inventory.resume) {
      guard try await DiscMemory.fingerprint(reload()) == DiscMemory.fingerprint(snapshot) else { throw DiscError.changed }
    }
    try connection.validateForReading()
    if let saved, saved.discID != disc.discID {
      scope.discSearch.saveChoice(in: inventory, episode: episode?.episode, entry: chosen, discID: nil, api: api)
      throw DiscError.changed
    }
    try connection.confirm(chosen, discID: disc.discID, range: disc.episodeRange, fromQueue: fromQueue)
    if picked, !work.ids.isEmpty,
      !scope.discSearch.saveChoice(in: inventory, episode: episode?.episode, entry: chosen, discID: disc.discID, api: api) {
      Logger.warning("[Playback] 未能保存本地原盘选择")
    }
    return disc
  }

  private func roots(named alias: String? = nil) async throws -> (paths: [DiscPath], partial: Bool) {
    guard let history else { return ([], false) }
    var names: [String] = []
    for title in [target.item.name, target.item.discMetadata.originalTitle] {
      if let title = title?.nilIfBlank, !names.contains(title) { names.append(title) }
    }
    if let alias { names = [alias] }
    let terms = names.map { $0 + "*" } + names.map { $0.contains("*") || $0.contains("?") ? "*\($0)*" : $0 }
    var queue = terms.map { ($0, 1) }
    let budget = TransferRecordQuery.Budget(10)
    var ids = Set<Int>()
    var paths: [DiscPath] = []
    var partial = false
    let item = target.item
    let year = item.discMetadata.year ?? item.premiereDate.map { String($0.prefix(4)) }
    while !queue.isEmpty, await budget.take() {
      let (term, page) = queue.removeFirst()
      try target.scope.check()
      let batch = try await history.transferHistoryPage(DiscHistory.Page.self, page: page, count: 100, title: term, status: true)
      for record in batch.list {
        if let id = record.id, !ids.insert(id).inserted { continue }
        guard let root = record.root, !paths.contains(root),
          record.matches(ids: target.ids, title: item.name, year: year, allowTitle: !delegated,
            additionalIDs: target.additionalIDs) else { continue }
        if delegated, let year, let recorded = record.year, year != recorded { continue }
        let edition = DiscEdition(root.editionLabel)
        guard !target.edition.conflicts(with: edition) else { continue }
        if paths.count >= 16 { partial = true; continue }
        // 整理历史已通过本人电影的外部编号核对。自动代读还要求盘号或剪辑一致。
        if delegated {
          guard target.edition.identifies(edition) || access.allows(root) else { continue }
          do {
            let evidence = try await access.inspectMount(root, target: target, libraries: access.mountLibraries())
            guard evidence != .rejected else { continue }
          } catch let error as DiscError where error == .http(403) || error == .http(404) || error == .malformed {
            partial = true
            continue
          }
          access.authorizeVerifiedDisc(root)
        }
        if access.allows(root) { paths.append(root) }
      }
      if let total = batch.total, (page - 1) * 100 + batch.list.count < total, batch.list.count < 100 { partial = true }
      if batch.list.count == 100, batch.total.map({ page * 100 < $0 }) ?? true { queue.append((term, page + 1)) }
    }
    return (paths, partial || !queue.isEmpty)
  }

  private var editionKey: String {
    DiscMemory.editionKey(for: target.version.source, additionalIDs: target.additionalIDs)
  }

  // 代读密钥只进入读盘方的账号分区。切换管理员后不能解开另一位管理员确认的路径。
  private func sealedMemory(for candidate: Candidate, key: DiscMemory.Key, fingerprint: Data) throws -> DiscMemory {
    guard let profile = bookmarkScope else { throw DiscError.memory }
    var record = DiscMemory(key: key, ids: target.ids, location: candidate.location, fingerprint: fingerprint)
    record.nfo = candidate.nfo
    record.historyTitle = candidate.historyTitle
    let secret = try DiscMemory.bookmarkSecret(in: readerData)
    do { try record.seal(candidate.loader.root, secret: secret, profile: profile, edition: editionKey, mapped: mappedSource()) }
    catch { throw DiscError.memory }
    return record
  }

  private func mappedSource() throws -> DiscPath? {
    let version = target.version
    let mapped: DiscPath?
    if !version.sources.isEmpty, version.source.isBluRayFolder,
      let path = DiscPath.root(version.source.discHint.path, directory: true) {
      mapped = try access.settings.mapped(path, server: target.connection.serverName)
    } else { mapped = nil }
    return mapped
  }

  private func forget(_ invalid: DiscMemory) {
    guard access.lifetime.valid,
      let current = owner.accountData.decoded([DiscMemory].self, for: .bluRayMemory), current.contains(invalid) else { return }
    owner.accountData.save(current.filter { $0 != invalid }, for: .bluRayMemory, policy: .maintenance)
  }

  /// 直达路径、本人整理记录和旧书签可能没有 NFO 锚点，也必须排除当前目录的明确反证。
  private func movieLoader(_ root: DiscPath, anchor: DiscNFOAnchor?, selected: Bool = true) async throws -> MoviePilotDiscDirectoryLoader? {
    if delegated, root == (try mappedSource()) {
      return try await access.exactMovieLoader(at: root, target: target)
    }
    guard let loader = try await MoviePilotDiscDirectoryLoader.locate(root, access: access, selected: selected) else { return nil }
    if anchor == nil {
      var libraries = Set<DiscPath>()
      if delegated || root.possibleMovieParent != nil {
        do { libraries = try await access.mountLibraries() }
        catch {
          try target.scope.check()
          try target.connection.validateForReading()
          // 本人已获准读取盘根。库列表暂时不可用时只核对盘内元数据。
          guard !delegated, Self.temporaryCheckFailure(error) else { throw error }
        }
      }
      guard try await access.inspectMount(root, target: target, libraries: libraries, loaded: loader) != .rejected
      else { return nil }
    }
    return loader
  }

  private func locate(saved: DiscMemory?) async throws -> (candidates: [Candidate], partial: Bool) {
    let mapped = try mappedSource()
    let direct = try target.movieRoots.map { try access.settings.mapped($0, server: target.connection.serverName) }
      + [mapped].compactMap { $0 }
    let originals = Array(target.movieRoots) + [DiscPath.root(target.version.source.discHint.path, directory: true)].compactMap { $0 }
    let pinned = originals.contains { access.settings.hasMapping(for: $0, server: target.connection.serverName) }
    let paths = Set(direct).filter { !target.edition.conflicts(with: DiscEdition($0.editionLabel)) }
      .sorted { $0.value < $1.value }
    // 旧书签不能授予新的目录访问权。先检查它是否仍在本次可推导的同片路径中。
    var possibleSavedMounts = Set<DiscPath>()
    if saved != nil, !paths.isEmpty, !pinned {
      let libraries = try await access.mountLibraries()
      possibleSavedMounts = Set(paths.flatMap { $0.remapped(under: libraries) })
    }
    var candidates: [Candidate] = []
    var seen = Set<DiscPath>()
    func add(_ root: DiscPath, exact: Bool, remapped: Bool = false, remembered: Bool = false, nfo: DiscNFOAnchor? = nil) async throws {
      guard seen.insert(root).inserted else { return }
      let edition = DiscEdition(root.editionLabel)
      guard !target.edition.conflicts(with: edition),
        let loader = try await movieLoader(root, anchor: nfo, selected: exact || remembered) else { return }
      candidates.append(Candidate(loader: loader, edition: edition, exact: exact, remapped: remapped,
        remembered: remembered, nfo: nfo, historyTitle: remembered ? saved?.historyTitle : nil))
    }
    var previousSearch: (paths: [DiscPath], partial: Bool)?
    if let saved, let profile = bookmarkScope,
      let secret = readerData.decoded(Data.self, for: .bluRayBookmarkKey),
      let root = saved.root(secret: secret, profile: profile, edition: editionKey, mapped: mapped), !pinned || paths.contains(root) {
      var eligible = root == mapped || access.allows(root)
      if delegated, saved.nfo == .history || (saved.nfo == nil && !eligible) {
        // 无论原版本是普通文件还是蓝光，书签本身都不能授予权限。按原片名重新查证编号与版本。
        let search = try await roots(named: saved.historyTitle)
        if saved.historyTitle == nil { previousSearch = search }
        eligible = search.paths.contains(root) && access.allows(root)
      } else if possibleSavedMounts.contains(root) || saved.nfo == .mount || saved.nfo == .identifiedMount {
        let evidence = try await access.inspectMount(root, target: target, libraries: access.mountLibraries())
        eligible = possibleSavedMounts.contains(root) && (evidence == .identified
          || (!delegated && saved.nfo != .identifiedMount && evidence == .unmarked))
        if eligible { access.authorizeVerifiedDisc(root) }
      } else if saved.nfo == .history {
        eligible = false
      } else if eligible, let anchor = saved.nfo {
        let finder = access.nfoFinder(for: target)
        let roots = try await access.nfoLibraries()
        eligible = try await finder.confirm(root, anchor: anchor, libraries: roots)
        if !eligible, !finder.partial, roots.contains(where: { root.inside($0) }) {
          try target.scope.check()
          forget(saved)
        }
      }
      if eligible {
        do { try await add(root, exact: mapped == root, remembered: true, nfo: saved.nfo) }
        catch {
          try target.scope.check()
          guard DiscError.sanitized(error) == .http(404) else { throw error }
        }
        if !candidates.isEmpty { return (candidates, false) }
        forget(saved)
      }
    }
    if !target.explicit, !target.version.source.isBluRayFolder { return ([], false) }
    var scan = Discovery()
    for root in paths where !delegated || root == mapped {
      do { try await add(root, exact: root == mapped) }
      catch { try target.scope.check(); try scan.skip(error) }
    }
    if !candidates.isEmpty { return (candidates, scan.partial) }
    // 管理员指定的映射限定代读范围。本人可读时允许找其他候选，但不得自动换库。
    if pinned && delegated { throw DiscError.mapping }
    if !paths.isEmpty {
      do {
        let libraries = try await access.mountLibraries()
        // MP 对挂载点之外的原路径也回 403。该路径不能阻止在已核实的库内继续查找。
        if !libraries.isEmpty, !paths.contains(where: { path in libraries.contains(where: { path.inside($0) }) }) {
          scan.denied = false
        }
        let sourcePaths = pinned ? originals : paths
        let guesses = Set(sourcePaths.flatMap { $0.remapped(under: libraries) } + (pinned ? originals : []))
          .subtracting(seen).sorted { $0.value < $1.value }
        var mappedScan = Discovery(partial: guesses.count > 16)
        for root in guesses.prefix(16) {
          guard !target.edition.conflicts(with: DiscEdition(root.editionLabel)) else { continue }
          do {
            let evidence = try await access.inspectMount(root, target: target, libraries: libraries)
            guard evidence != .rejected else { seen.insert(root); continue }
            // 本人可读时允许无旁车的完整同名路径；代读须另有编号证据，整理历史在下一步独立核对。
            if delegated, evidence != .identified { continue }
            access.authorizeVerifiedDisc(root)
            try await add(root, exact: false, remapped: true, nfo: evidence == .identified ? .identifiedMount : .mount)
          } catch { try target.scope.check(); try mappedScan.skip(error) }
        }
        if !candidates.isEmpty { return (candidates, pinned || mappedScan.partial) }
        // 猜测的目录不存在时 MP 也可能回 403，不能挡住其他库的路径选项。
        scan.partial = scan.partial || mappedScan.partial
        if delegated { scan.denied = scan.denied || mappedScan.denied }
      } catch { try target.scope.check(); try scan.skip(error) }
    }
    let found: (paths: [DiscPath], partial: Bool)
    if let previousSearch { found = previousSearch }
    else { found = try await roots() }
    // 其他挂载点没查完不影响已找到的明确整理记录，但不能用空结果清除版本记忆。
    let incompleteMounts = scan.partial
    scan.partial = pinned || found.partial
    for root in found.paths {
      do { try await add(root, exact: false, nfo: delegated ? .history : nil) }
      catch {
        try target.scope.check()
        try scan.skip(error)
      }
    }
    if !candidates.isEmpty { return (candidates, scan.partial) }
    // 不要求用户先输入路径。弱匹配只在本人有文件读取权时作为最后的选项，不自动播放。
    if !delegated, !paths.isEmpty, !scan.denied {
      let libraries = try await access.mountLibraries()
      let guesses = Set(paths.flatMap { $0.possibleLocations(under: libraries) }).subtracting(seen)
      if guesses.count > 16 { scan.partial = true }
      var suggestions = Discovery()
      for root in guesses.sorted(by: { $0.value < $1.value }).prefix(16) {
        do {
          guard let candidate = try await enteredCandidate(at: root, suggested: true) else { continue }
          candidates.append(candidate)
        } catch { try target.scope.check(); try suggestions.skip(error) }
      }
      scan.partial = scan.partial || suggestions.partial
    }
    if candidates.isEmpty && scan.denied { throw DiscError.http(403) }
    return (candidates, scan.partial || (candidates.isEmpty && incompleteMounts))
  }

  private func prepare() async throws -> BluRayDisc {
    let memory = owner.accountData.decoded([DiscMemory].self, for: .bluRayMemory) ?? []
    let saved = target.explicit ? nil : memory.first { $0.key == target.memoryKey && $0.ids == target.ids }
    let candidates: [Candidate]
    let partial: Bool
    do {
      (candidates, partial) = try await locate(saved: saved)
    } catch {
      throw try DiscLookupMiss.classify(error)
    }
    if candidates.isEmpty, target.offersOriginal || !target.explicit {
      let complete = !partial && !delegated && history != nil && target.item.name?.nilIfBlank != nil
      throw DiscLookupMiss(reason: partial ? .incompleteSearch : .missing, confirmedAbsent: complete)
    }
    if candidates.isEmpty {
      // 只有存在可操作的补查范围才打断自动播放。被拒绝、无库、无可用身份仍走原通道。
      guard target.version.source.isBluRayFolder || target.explicit && !target.ids.isEmpty,
        !delegated || history != nil && target.edition.label != nil,
        !((try? await access.mountLibraries()) ?? []).isEmpty else {
        try target.scope.check()
        throw DiscLookupMiss(reason: partial ? .incompleteSearch : .missing)
      }
    }
    if !target.explicit, !target.version.source.isBluRayFolder, saved == nil {
      throw DiscLookupMiss(reason: .missing)
    }
    let certain = candidates.filter {
      $0.remapped || ($0.nfo == .tagged && target.edition.identifies($0.edition)) || (!$0.suggested && ($0.nfo == nil || $0.nfo == .history) && ($0.exact || target.edition.identifies($0.edition)))
    }
    let selected: Candidate
    var remember = false
    var preloaded: DiscSnapshot?
    var confirmed = false
    if !target.explicit, let saved, let match = candidates.first(where: \.remembered) {
      let snapshot = try await match.loader.load()
      let fingerprint = await DiscMemory.fingerprint(snapshot)
      try target.scope.check()
      guard access.lifetime.valid else { throw DiscError.scope }
      let current = owner.accountData.decoded([DiscMemory].self, for: .bluRayMemory) ?? []
      guard current.contains(saved) else { throw CancellationError() }
      if fingerprint == saved.fingerprint {
        selected = match
        confirmed = true
        preloaded = snapshot
      } else {
        forget(saved)
        (selected, remember) = try await prompt(candidates, partial: partial)
      }
    } else if !target.explicit, saved == nil, !partial, let only = certain.first, candidates.count == 1,
      only.exact || (!target.ids.isEmpty && target.version.source.isBluRayFolder) {
      selected = only
      confirmed = true
    } else {
      (selected, remember) = try await prompt(candidates, partial: partial)
    }
    if target.explicit || !confirmed { try await target.revalidate(checkingMovieRoots: !target.movieRoots.isEmpty) }
    let snapshot: DiscSnapshot
    if let preloaded {
      snapshot = preloaded
    } else if target.explicit || !confirmed {
      try await access.confirmLibrary(selected.loader.root)
      try await access.confirmNFO(selected.nfo, root: selected.loader.root, target: target)
      guard let fresh = try await movieLoader(selected.loader.root, anchor: selected.nfo)
      else { throw DiscError.changed }
      snapshot = try await fresh.load()
    } else { snapshot = try await selected.loader.load() }
    // 记住的是选盘意图，不能因此把单流的进度升级成整盘进度。
    let numberedCopy = selected.edition.number != nil && !selected.exact && !target.edition.identifies(selected.edition)
    let independent = target.version.isSeparateDisc || numberedCopy
      || selected.remapped || (selected.nfo != nil && selected.nfo != .history) || (!selected.exact && (!confirmed || selected.remembered || selected.edition.cut != target.edition.cut))
    let disc = try await BluRayDisc.prepare(snapshot, independent: independent, target: target) {
      [target, access, root = selected.loader.root, nfo = selected.nfo] in
      try await target.revalidate(checkingMovieRoots: !target.movieRoots.isEmpty)
      try await access.confirmNFO(nfo, root: root, target: target)
      guard let loader = try await self.movieLoader(root, anchor: nfo) else { throw DiscError.changed }
      let current = try await loader.load()
      guard await DiscMemory.fingerprint(current) == DiscMemory.fingerprint(snapshot) else { throw DiscError.changed }
    }
    try target.scope.check()
    guard access.lifetime.valid else { throw DiscError.scope }
    if remember, let key = target.memoryKey {
      let fingerprint = await DiscMemory.fingerprint(snapshot)
      try target.scope.check()
      guard access.lifetime.valid else { throw DiscError.scope }
      var current = owner.accountData.decoded([DiscMemory].self, for: .bluRayMemory) ?? []
      current.removeAll { $0.key == key }
      current.append(try sealedMemory(for: selected, key: key, fingerprint: fingerprint))
      guard owner.accountData.save(Array(current.suffix(128)), for: .bluRayMemory) else {
        throw DiscError.memory
      }
    }
    return disc
  }

  private static func temporaryCheckFailure(_ error: Error) -> Bool {
    if let api = error as? APIError { return api.isTemporary && api.temporaryFailure != .throttled }
    if let server = error as? MediaServerError {
      switch server.reason {
      case .unreachable, .serverError, .status(408): return true
      default: return false
      }
    }
    if let url = error as? URLError { return APIError.networkError(url).isTemporary }
    return false
  }

  private func enteredCandidate(at path: DiscPath, suggested: Bool) async throws -> Candidate? {
    let edition = DiscEdition(path.editionLabel)
    guard !delegated, !target.edition.conflicts(with: edition),
      let loader = try await MoviePilotDiscDirectoryLoader.locate(path, access: access) else { return nil }
    let libraries = try await access.nfoLibraries()
    guard try await access.nfoFinder(for: target).confirm(path, anchor: .entered, libraries: libraries) else { return nil }
    return Candidate(loader: loader, edition: edition, exact: false, suggested: suggested, nfo: .entered)
  }

  private func supplement(_ text: String, excluding candidates: [Candidate]) async throws -> [Candidate] {
    try await target.revalidate(checkingMovieRoots: true)
    let known = Set(candidates.map { $0.loader.root })
    if !delegated {
      guard let path = DiscPath.root(text, directory: true),
        try await access.mountLibraries().contains(where: { path.inside($0) }) else { throw DiscError.mapping }
      guard !known.contains(path), let match = try await enteredCandidate(at: path, suggested: false) else { return [] }
      return [match]
    }
    // 代读时只接受片名。影片编号、盘号和读取范围必须由服务端数据提供。
    guard !text.contains("/"), !text.contains("\\"), !text.contains("*"), !text.contains("?"),
      text.count <= 200 else { throw DiscError.mapping }
    let found = try await roots(named: text)
    var matches = [Candidate]()
    for path in found.paths where !known.contains(path) {
      guard let loader = try await MoviePilotDiscDirectoryLoader.locate(path, access: access, selected: false) else { continue }
      matches.append(Candidate(loader: loader, edition: DiscEdition(path.editionLabel), exact: false, nfo: .history, historyTitle: text))
    }
    return matches
  }

  private func prompt(_ candidates: [Candidate], partial: Bool) async throws -> (Candidate, Bool) {
    var available = candidates
    var incomplete = partial
    var feedback: String?
    while true {
      try target.scope.check()
      guard access.lifetime.valid else { throw DiscError.scope }
      let options = available.enumerated().map { index, entry in
        let summary = entry.edition.displayLabel(for: entry.loader.root.editionLabel)
        let parts = [summary, access.label(for: entry.loader.root), "\(entry.origin) \(index + 1)"]
        let label = parts.compactMap { $0 }.joined(separator: " · ")
        return DiscPicker.Option(id: entry.id, label: label,
          canRemember: target.memoryKey != nil && bookmarkScope != nil && !target.ids.isEmpty)
      }
      let decision = try await target.scope.discPicker.choose(options, partial: incomplete, host: target.pickerHost,
        input: delegated ? (history == nil ? nil : .movieName) : .localFolder,
        canUseOriginal: target.offersOriginal || (!target.explicit && target.version.source.isBluRayFolder), feedback: feedback)
      feedback = nil
      if decision.original {
        try await target.revalidate()
        throw DiscLookupMiss(reason: .missing)
      }
      if let text = decision.text {
        do {
          let extra = try await supplement(text, excluding: available)
          available += extra
          if extra.isEmpty { feedback = "未找到其他与这部电影和版本相符的原盘，请核对后重试。" }
        } catch is CancellationError { throw CancellationError() }
        catch {
          try target.scope.check()
          guard access.lifetime.valid else { throw DiscError.scope }
          if Self.temporaryCheckFailure(error) {
            try target.connection.validateForReading()
            incomplete = true
            feedback = "本次核对暂时失败，请重试或选择已有版本。"
            continue
          }
          switch DiscError.sanitized(error) {
          case .mapping, .malformed, .http(404), .http(403): feedback = "无法核实这个位置，请检查输入或选择已有版本。"
          default: throw error
          }
        }
        continue
      }
      if let chosen = available.first(where: { $0.id == decision.id }) { return (chosen, decision.remember) }
      throw CancellationError()
    }
  }
}
